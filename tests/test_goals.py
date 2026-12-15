"""Interactive Goal handoff and continuation, real worktrees, local HTTP only."""
import contextlib
import http.server
import json
import os
from pathlib import Path
import subprocess
import tempfile
import threading
import unittest

from mock_agent import reply
from mock_http import ThreadingHTTPServer, is_prediction
from test_interjections import Terminal, wait_for, screen


def task(name, **extra):
    return dict(id=name, prompt="implement " + name, check="test -f result",
                worktree=dict(create="../" + name, branch="feat/" + name, base="HEAD"), **extra)


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if is_prediction(body):
            return self.send_error(400)
        with contextlib.suppress(BrokenPipeError, ConnectionResetError):
            code, text = self.server.case.respond(body["messages"])
            user = next(m["content"] for m in reversed(body["messages"]) if m["role"] == "user")
            pause = self.server.case.stream_gate if user == "ordinary child" or user.startswith("Goal: ") and code else None
            reply(self, "chat_completions", code, text, pause=pause)


class GoalTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.base = Path(tmp.name).resolve()
        self.cwd = self.base / "project"
        self.cwd.mkdir()
        self.home = self.base / "state"
        for args in (("init", "-q"), ("-c", "commit.gpgsign=false", "-c", "user.name=Test",
                                      "-c", "user.email=test@example.com", "commit", "-qm", "base", "--allow-empty")):
            subprocess.run(["git", *args], cwd=self.cwd, check=True)
        self.plan = dict(id="batch", objective="implement fixes", acceptance="all checks pass",
                         tasks=[task("one"), task("two")])
        self.gate = threading.Event()
        self.stream_gate = None
        self.requests = []
        self.reports = []
        self.finish_parent = threading.Event()
        self.addCleanup(self.finish_parent.set)
        self.reviews = []
        self.review_gate = None
        self.child = None
        self.actions = {}
        self.action_results = {}
        self.decisions = []
        self.lock = threading.Lock()
        mock = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        mock.case = self
        thread = threading.Thread(target=mock.serve_forever, daemon=True)
        thread.start()
        self.addCleanup(thread.join)
        self.addCleanup(mock.server_close)
        self.addCleanup(mock.shutdown)
        self.env = {k: v for k, v in os.environ.items() if not k.startswith(("NIB_", "CODEX_", "OPENAI_"))}
        self.env.update(NIB_HOME=str(self.home), HOME=str(self.base), NIB_PROVIDER="chat_completions",
                        NIB_API_KEY="mock", NIB_BASE_URL=f"http://127.0.0.1:{mock.server_port}", TERM="xterm-256color")
        self.term = Terminal(self.cwd, self.env)
        self.addCleanup(self.term.close)
        self.addCleanup(self.gate.set)

    def respond(self, messages):
        user = next(m["content"] for m in reversed(messages) if m["role"] == "user")
        with self.lock:
            self.requests.append(user)
        if user.startswith("[Goal batch · "):
            self.reports.append(json.loads(user.split("\n", 1)[1]))
            return None, "Parent received the Goal result"
        if user.startswith("[background agent "):
            return None, "Result received"
        if user == "observe background":
            if messages[-1]["role"] == "user":
                return "await tools.agent({prompt:'ordinary child', background:true})", ""
            self.finish_parent.wait(30)
            return None, "Observed"
        if user == "background delegate":
            if messages[-1]["role"] == "tool":
                self.finish_parent.wait(20)
                return None, "Observed"
            return ("await tools.agent({prompt:'ordinary child',background:true,"
                    "worktree:{create:'child',branch:'feat/child',base:'HEAD'}});"
                    "await tools.agent({prompt:'shared child',background:true})"), ""
        if user == "shared child":
            self.gate.wait(20)
            return None, "Shared response"
        if user == "delegate":
            if messages[-1]["role"] == "tool":
                return None, "Delegation finished"
            return "await tools.agent({title:'Check portability',prompt:'ordinary child',worktree:{create:'child',branch:'feat/child',base:'HEAD'}})", ""
        if user == "ordinary child":
            self.gate.wait(10)
            return None, "Child response"
        if user in ("start", "/goal start"):
            if messages[-1]["role"] == "tool":
                return None, "Handed off"
            return "await tools.goal(" + json.dumps(self.plan) + ")", ""
        if user == "busy parent":
            self.finish_parent.wait(10)
            return "await tools.read({path:'parent-file'})", ""
        if user == "interrupt me":
            self.gate.wait(10)
            return None, "should be canceled"
        if user == "other":
            return None, "Unrelated answer"
        if user in self.actions:
            if messages[-1]["role"] == "tool":
                self.action_results[user] = messages[-1]["content"]
                return None, "Action processed"
            return "await tools.goal(" + json.dumps(self.actions[user]) + ")", ""
        if user.startswith("Goal: "):
            if messages[-1]["role"] == "tool":
                return None, "implemented"
            self.gate.wait(10)
            if self.child:
                return self.child(user)
            return "await tools.write({path:'result',content:'ok'})", ""
        self.reviews.append(json.loads(user))
        if self.review_gate is not None:
            self.review_gate.wait(20)
        if self.decisions:
            return None, json.dumps(self.decisions.pop(0))
        return None, json.dumps(dict(action="accept", message="Verified all tasks"))

    def state(self):
        paths = list((self.home / "goals").glob("*/batch/state.json"))
        return json.loads(paths[0].read_text()) if paths else {}

    def outcome(self):
        return wait_for(lambda: (r if (r := self.state()).get("state") not in (None, "running") else None),
                        "Goal finished")

    def launch(self):
        self.term.send("start\r")
        self.term.wait_turn("Handed off")
        wait_for(lambda: self.state(), "Goal registered")

    def click(self, text):
        rows = screen(self.term.wait_frame(text), 120, 32)
        y = next(i + 1 for i, row in enumerate(rows) if text in row)
        self.term.send(f"\x1b[<0;6;{y}M\x1b[<0;6;{y}m")

    def test_live_tree_child_view_and_return(self):
        self.stream_gate = threading.Event()
        self.addCleanup(self.stream_gate.set)
        self.launch()
        self.gate.set()
        frame = screen(self.term.wait_frame('Agents · 2 running'), 120, 32)
        self.assertTrue(any('Agents · 2 running' in row and row.rstrip().endswith('Shift+←') for row in frame))
        self.assertFalse(any('goal:batch/two' in row for row in frame))
        self.term.send('draft text')
        self.term.wait_frame('draft text')
        self.term.send('\x1b[1;2D')
        self.term.wait_frame('goal:batch/two · running')
        self.term.wait_frame('Live prefix:')
        self.term.send('\x1b[B')
        self.term.wait_frame('goal:batch/one · running')
        self.term.send('\x1b[A')
        self.term.wait_frame('goal:batch/two · running')
        self.click('● one')
        self.term.wait_frame('goal:batch/one · running')
        self.term.send('\r')
        wait_for(lambda: screen(self.term.read(), 120, 32)[0].startswith('  one'), 'full-screen title')
        full = screen(self.term.wait_frame('goal:batch/one · running'), 120, 32)
        self.assertNotIn(str(self.base), '\n'.join(full))
        self.term.send('\x1b')
        self.term.wait_frame('● two')
        self.term.wait_frame('Live prefix:')
        self.stream_gate.set()
        self.term.wait_frame('implemented')
        self.assertEqual(self.outcome()['state'], 'completed')
        self.term.wait_frame('Goal batch · 2/2 verified · completed')
        self.term.send('\x1b')
        self.term.wait_frame('draft text')
        output = self.term.wait_frame('Verified all tasks')
        self.assertNotIn('goal:batch/two', '\n'.join(screen(output, 120, 32)))
        self.term.wait_frame('Agents · 2 completed')
        self.term.send('\x15/agent goal:batch/one\r')
        self.term.wait_frame('goal:batch/one · completed')
        self.term.wait_frame('implemented')
        self.term.send('\x1b')
        self.term.wait_frame('Handed off')
        self.term.wait_turn("Parent received the Goal result")
        self.assertEqual(len(self.requests), 8)
        self.assertEqual(len(self.reports), 1)
        self.assertEqual([r["id"] for r in self.reports[0]["tasks"]], ["one", "two"])
        for report in self.reports[0]["tasks"]:
            self.assertEqual(report["summary"], "implemented")
            self.assertEqual(report["state"], "verified")
            self.assertIn("exit 0", report["check"])
            self.assertEqual(report["worktree"], str(self.base / report["id"]))

    def test_goal_status_is_detail_not_an_agent(self):
        self.review_gate = threading.Event()
        self.addCleanup(self.review_gate.set)
        self.decisions.append(dict(action='blocked', message='Needs review'))
        self.plan['tasks'] = [task('one'), task('two', after=['one'])]
        self.gate.set()
        def child(user):
            if 'Task two:' in user:
                self.finish_parent.wait(20)
            return 'await tools.write({path:"result",content:"ok"})', ''

        self.child = child
        self.launch()
        self.term.wait_frame('Agents · 1 running · 1 completed')
        self.term.send('\x1b[1;2D')
        frame = screen(self.term.wait_frame('Goal batch · 1/2 verified · running'), 120, 32)
        self.assertIn('● two', frame[3][:38])
        self.assertIn('feat/two', frame[4][:38])
        self.assertIn('Goal batch · 1/2 verified · running', frame[3][40:])
        self.finish_parent.set()
        self.term.wait_frame('Goal batch · 2/2 verified · reviewing')
        self.review_gate.set()
        self.term.wait_frame('Goal batch · 2/2 verified · blocked')
        self.term.wait_frame('2 completed')
        self.term.send('\x1b[1;2C')
        frame = screen(self.term.wait_frame('Shift+←'), 120, 32)
        self.assertFalse(any('verified' in row for row in frame if 'Shift+←' in row))
        self.term.wait_turn('Parent received the Goal result')

    def test_idle_agents_bar_and_running_first(self):
        self.term.send('delegate\r')
        wait_for(lambda: 'ordinary child' in self.requests, 'ordinary agent started')
        self.gate.set()
        self.term.wait_turn('Delegation finished')
        self.gate.clear()
        self.launch()
        main = screen(self.term.wait_frame('Agents · 2 running · 1 completed'), 120, 32)
        self.assertNotIn('goal:batch/', next(row for row in main if 'Shift+←' in row))
        self.term.send('\x1b[1;2D')
        frame = screen(self.term.wait_frame('goal:batch/two · running'), 120, 32)
        self.assertIn('● two', frame[3][:38])
        self.assertIn('feat/two', frame[4][:38])
        self.assertIn('● one', frame[5][:38])
        self.assertIn('Recent', frame[8][:38])
        self.assertIn('✓ Check portability', frame[10][:38])
        wait_for(lambda: screen(self.term.read(), 120, 32)[3][:38] != frame[3][:38], 'elapsed time advances')
        self.gate.set()
        frame = screen(self.term.wait_frame('3 completed'), 120, 32)
        self.assertNotIn('Recent', '\n'.join(frame))
        self.assertIn('✓ Check portability', frame[5][:38])
        self.term.wait_frame('goal:batch/two · completed · took')
        self.term.send('\x1b[1;2C')
        self.term.wait_turn('Parent received the Goal result')

    def test_agents_bar_refreshes_while_parent_waits_for_model(self):
        self.term.send('observe background\r')
        wait_for(lambda: self.requests.count('observe background') == 2, 'parent request stalled')
        self.term.wait_frame('Agents · 1 running')
        self.gate.set()
        frame = screen(self.term.wait_frame('Agents · 1 completed'), 120, 32)
        i = next(i for i, row in enumerate(frame) if 'Agents · 1 completed' in row)
        self.assertFalse(frame[i - 1].strip(), frame)
        self.assertIn('Waiting for model', frame[i + 1])
        self.finish_parent.set()
        self.term.wait_turn('Result received')

    def test_agents_page_observes_stream_without_sending_input(self):
        self.stream_gate = threading.Event()
        self.addCleanup(self.stream_gate.set)
        self.gate.set()
        self.term.send('delegate\r')
        self.click('Agents · 1 running')
        frame = screen(self.term.wait_frame('Live prefix:'), 120, 32)
        self.assertIn('Check portability', frame[0][40:])
        self.assertIn('feat/child', frame[4][:38])
        self.term.send('ignored text\r')
        self.term.wait_frame('read-only')
        self.stream_gate.set()
        frame = screen(self.term.wait_frame('Live prefix: Child response'), 120, 32)
        self.assertEqual(sum(row.count('Live prefix:') for row in frame), 1)
        self.assertFalse(any('Mock agent step.' in row for row in frame))
        self.assertFalse(any('verified ·' in row for row in frame))
        self.term.send('\x1b[1;2C')
        self.term.wait_turn('Delegation finished')
        self.term.wait_frame('Agents · 1 completed')
        self.term.send('/agents\r')
        self.term.wait_frame('a1 · completed · took')
        self.term.wait_frame('Live prefix: Child response')
        self.term.send('\x1b[1;2C')
        self.term.wait_frame('Delegation finished')
        self.assertEqual(len(self.requests), 3)

    def test_ordinary_worktree_child_and_parent_keep_running(self):
        self.term.send('delegate\r')
        wait_for(lambda: 'ordinary child' in self.requests, 'ordinary agent started')
        self.click('a1 [child]')
        self.term.wait_frame('a1 · running')
        self.term.wait_frame('feat/child')
        self.gate.set()
        self.term.wait_frame('Child response')
        self.term.send('\x1b')
        self.term.wait_turn('Delegation finished')
        self.term.send('/agent a1\r')
        self.term.wait_frame('Child response')
        self.term.send('\x1b')
        self.term.wait_frame('Delegation finished')
        self.assertEqual(len(self.requests), 3)
        self.assertEqual(len(list((self.home / 'worktrees').glob('project-*/child/.git'))), 1)
        self.assertFalse((self.cwd / 'child').exists())

    def interrupt_delegation(self, prompt):
        self.term.send(prompt + "\r")
        wait_for(lambda: "ordinary child" in self.requests, "child started")
        if prompt == "background delegate":
            wait_for(lambda: "shared child" in self.requests, "shared child started")
        self.term.send("\x1b")
        self.term.wait_frame("Canceled")
        self.term.send("/tasks\r")
        self.term.wait_frame("a1 agent · running")

    def test_esc_hands_off_foreground_worktree_agent(self):
        self.interrupt_delegation("delegate")
        self.term.send("other\r")
        self.term.wait_turn("Unrelated answer")
        self.gate.set()
        self.term.wait_frame("completed")
        self.term.send("other\r")
        self.term.wait_turn("Result received")
        self.term.send("other\r")
        wait_for(lambda: self.requests.count("other") == 2, "next request")
        results = [r for r in self.requests if r.startswith("[background agent a1 finished]")]
        self.assertEqual(len(results), 1)
        self.assertEqual(json.loads(results[0].split("\n", 1)[1])["text"], "Child response")
        self.assertEqual(self.requests.count("ordinary child"), 1)

    def test_esc_preserves_background_worktree_until_explicit_stop(self):
        self.interrupt_delegation("background delegate")
        self.term.wait_frame("1 canceled")
        self.term.send("/stop a1\r")
        self.term.wait_frame("a1: stopped by user")
        self.term.send("/tasks\r")
        self.term.wait_frame("a1 agent · canceled")

    def test_stop_all_includes_handed_off_worktree(self):
        self.launch()
        self.interrupt_delegation("delegate")
        self.term.send("/stop all\r")
        self.term.wait_frame("Stop requested for all Session tasks")
        self.assertEqual(self.outcome()["state"], "canceled")
        self.term.wait_frame("canceled")
        self.term.send("/tasks\r")
        self.term.wait_frame("a1 agent · canceled")

    def test_handoff_leaves_interactive_session_available(self):
        self.launch()
        wait_for(lambda: sum(r.startswith("Goal: ") for r in self.requests) == 2, "concurrent children")
        self.term.send("other\r")
        self.term.wait_turn("Unrelated answer")
        self.assertEqual(self.state()["state"], "running")
        self.gate.set()
        result = self.outcome()
        self.assertEqual(result["state"], "completed", result)
        self.assertEqual(len(self.reviews), 1)
        self.term.wait_turn("Parent received the Goal result")
        self.assertEqual(len(self.requests), 9)
        self.assertEqual(self.requests.count("start"), 2)
        self.assertEqual(self.requests.count("other"), 1)
        self.assertFalse((self.cwd / "result").exists())
        for name in ("one", "two"):
            self.assertEqual((self.base / name / "result").read_text(), "ok")

    def test_failed_check_resumes_child_and_reports_only_after_review(self):
        self.plan["tasks"] = [task("one")]
        self.child = lambda prompt: (("await tools.write({path:'result',content:'fixed'})", "")
                                     if "Follow-up:" in prompt else (None, "I am done"))
        self.gate.set()
        self.launch()
        result = self.outcome()
        self.assertEqual(result["state"], "completed", result)
        self.assertEqual(result["results"][0]["agent"], "a1")
        self.assertEqual(result["results"][0]["attempts"], 2)
        self.assertEqual(result["reviews"], 1)
        self.term.wait_turn("Parent received the Goal result")
        self.assertEqual(len(self.reports), 1)
        self.assertEqual(self.requests.count("start"), 2)

    def test_repeated_failed_check_stops_and_never_claims_success(self):
        self.plan["tasks"] = [task("one")]
        self.child = lambda _: (None, "done")
        self.gate.set()
        self.launch()
        result = self.outcome()
        self.assertEqual(result["state"], "blocked", result)
        self.assertEqual(result["results"][0]["attempts"], 2)
        self.assertFalse(self.reviews)

    def test_request_budget_is_shared_by_all_tasks_and_review(self):
        self.plan["max_requests"] = 2
        self.gate.set()
        self.launch()
        result = self.outcome()
        self.assertEqual(result["state"], "blocked", result)
        self.term.wait_turn("Parent received the Goal result")
        self.assertEqual(len(self.requests), 5)
        self.assertIn("budget", self.reports[0]["message"].lower())
        self.assertFalse(self.reviews)

    def test_dirty_predecessor_never_launches_dependent_checkout(self):
        second = task("two", after=["one"])
        second["worktree"]["base"] = "@task:one"
        self.plan["tasks"] = [task("one"), second, task("other")]
        self.gate.set()
        self.launch()
        result = self.outcome()
        self.assertEqual(result["state"], "blocked", result)
        self.assertIn("uncommitted", result["message"])
        self.assertFalse((self.base / "two").exists())
        self.assertTrue((self.base / "other/result").exists())
        self.assertFalse(self.reviews)

    def test_review_can_correct_a_task_but_not_expand_scope(self):
        self.plan["tasks"] = [task("one")]
        self.decisions.append(dict(action="retry", task="one", message="correct the implementation"))
        self.gate.set()
        self.launch()
        result = self.outcome()
        self.assertEqual(result["state"], "completed", result)
        self.assertEqual(result["reviews"], 2)
        self.assertEqual(result["results"][0]["attempts"], 2)
        self.assertEqual(self.requests.count("start"), 2)

    def test_clean_revision_handoff_and_integration(self):
        second = task("two", after=["one"])
        second["worktree"]["base"] = "@task:one"
        integration = task("combined", after=["one", "two"], integrate=True)
        integration["worktree"]["base"] = "@task:two"
        self.plan["tasks"] = [task("one"), second, integration]
        def implement(prompt):
            if "Task combined:" in prompt:
                return None, "both changes are present"
            cmd = ("echo ok >> result && git add result && git -c commit.gpgsign=false "
                   "-c user.name=test -c user.email=test@example.com commit -qm task")
            return "await tools.bash(" + json.dumps(dict(command=cmd)) + ")", ""
        self.child = implement
        self.gate.set()
        self.launch()
        result = self.outcome()
        self.assertEqual(result["state"], "completed", result)
        first, second, combined = result["results"]
        self.assertEqual(first["report"]["revision"], second["base"])
        self.assertEqual(second["report"]["revision"], combined["base"])
        self.assertEqual((self.base / "combined/result").read_text().splitlines(), ["ok", "ok"])
        self.assertEqual(len(self.reviews), 1)

    def test_blocker_continues_only_after_explicit_follow_up(self):
        self.plan["tasks"] = [task("one")]
        self.child = lambda _: (None, "BLOCKED: need a decision")
        self.gate.set()
        self.launch()
        result = self.outcome()
        self.assertEqual(result["state"], "blocked", result)
        self.term.wait_frame("need a decision")
        self.term.wait_turn("Parent received the Goal result")
        self.child = None
        self.actions["continue task"] = dict(resume="batch", task="one", prompt="use option B")
        self.term.send("continue task\r")
        self.term.wait_turn("Action processed")
        wait_for(lambda: self.state()["results"][0]["attempts"] == 2, "second attempt")
        resumed = self.outcome()
        self.assertEqual(resumed["state"], "completed", resumed)
        self.assertEqual(result["coordinator"], resumed["coordinator"])
        self.assertEqual(result["deadline_ms"], resumed["deadline_ms"])

    def test_goal_command_is_one_shot(self):
        self.plan["tasks"] = [task("one")]
        self.plan["tasks"][0]["worktree"]["create"] = "one"
        self.term.send("/goal start\r")
        self.term.wait_turn("Handed off")
        self.term.wait_frame('Agents · 1 running')
        self.term.send('\x1b[1;2D')
        self.term.wait_frame('feat/one')
        self.term.send('\x1b[1;2C')
        self.assertFalse(self.reports)
        self.gate.set()
        self.term.wait_turn("Parent received the Goal result")
        self.term.send("other\r")
        self.term.wait_turn("Unrelated answer")
        self.assertEqual(self.requests.count("/goal start"), 2)
        self.assertEqual(len(self.reports), 1)
        self.assertEqual(len(list((self.home / "worktrees").glob("project-*/one/result"))), 1)
        record = self.state()
        data = (self.home / "sessions" / (record["owner"] + ".jsonl")).read_text()
        messages = [m for row in data.splitlines() for m in json.loads(row).get("messages", [])]
        self.assertEqual(len([m for m in messages if m.get("source") == "goal"]), 1)
        self.assertFalse(any(m.get("interjection") for m in messages))

    def test_goal_result_reaches_busy_parent_at_next_step(self):
        self.launch()
        (self.cwd / "parent-file").write_text("unchanged")
        self.term.send("busy parent\r")
        wait_for(lambda: "busy parent" in self.requests, "model started")
        self.gate.set()
        self.term.wait_frame("Verified all tasks")
        self.assertFalse(self.reports)
        self.finish_parent.set()
        self.term.wait_turn("Parent received the Goal result")
        self.assertEqual(len(self.reports), 1)
        self.assertEqual(self.requests.count("busy parent"), 1)
        data = (self.home / "sessions" / (self.state()["owner"] + ".jsonl")).read_text()
        steps = [r["turn_step"] for r in map(json.loads, data.splitlines()) if "model_ms" in r]
        self.assertEqual(steps[-2:], [1, 2])

    def test_goal_result_waits_for_owner_session(self):
        self.launch()
        owner = self.state()["owner"]
        self.term.send("/new\r")
        self.term.wait_frame("new session")
        self.gate.set()
        self.assertEqual(self.outcome()["state"], "completed")
        self.term.send("other\r")
        self.term.wait_turn("Unrelated answer")
        self.assertFalse(self.reports)
        self.term.send("/resume " + owner + "\r")
        self.term.wait_turn("Parent received the Goal result")
        self.assertEqual(len(self.reports), 1)

    def test_goal_survives_canceling_an_unrelated_turn(self):
        self.launch()
        self.term.send("interrupt me\r")
        wait_for(lambda: "interrupt me" in self.requests, "second Turn")
        self.term.send("\x1b")
        self.term.wait_frame("Canceled")
        self.gate.set()
        self.assertEqual(self.outcome()["state"], "completed")

    def test_goal_list_status_and_duplicate_launch(self):
        self.launch()
        self.term.send("/tasks\r")
        self.term.wait_frame("goal:batch")
        self.actions["inspect"] = {"status": "batch"}
        self.actions["duplicate"] = self.plan
        for action in self.actions:
            self.term.send(action + "\r")
            wait_for(lambda: self.action_results.get(action), "goal tool response")
        self.assertIn('"state":"running"', self.action_results["inspect"])
        self.assertIn("GoalAlreadyExists", self.action_results["duplicate"])
        self.gate.set()
        result = self.outcome()
        self.assertEqual(result["state"], "completed", result)
        self.assertEqual(len(self.reviews), 1)

    def test_missing_integration_is_not_a_pass(self):
        combined = task("combined", after=["one", "two"], integrate=True)
        combined["check"] = "true"
        self.plan.update(tasks=[task("one"), task("two"), combined], max_attempts=1)
        def implement(prompt):
            if "Task combined:" in prompt:
                return None, "merged"
            cmd = ("echo ok > result && git add result && git -c commit.gpgsign=false "
                   "-c user.name=test -c user.email=test@example.com commit -qm task")
            return "await tools.bash(" + json.dumps(dict(command=cmd)) + ")", ""
        self.child = implement
        self.gate.set()
        self.launch()
        result = self.outcome()
        self.assertEqual(result["state"], "blocked", result)
        self.assertIn("Integration did not", result["message"])
        self.assertFalse(self.reviews)

    def test_explicit_stop_retains_checkouts(self):
        self.launch()
        wait_for(lambda: any(r.startswith("Goal: ") for r in self.requests), "child running")
        self.term.send("/stop goal:batch\r")
        result = self.outcome()
        self.assertEqual(result["state"], "canceled", result)
        self.term.wait_frame("Goal batch · canceled")
        self.term.send("other\r")
        self.term.wait_turn("Unrelated answer")
        self.assertFalse(self.reports)
        self.assertTrue(any((self.base / name / ".git").exists() for name in ("one", "two")))


if __name__ == "__main__":
    unittest.main(verbosity=2)
