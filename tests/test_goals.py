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
from test_interjections import Terminal, wait_for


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
            reply(self, "chat_completions", code, text)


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
        self.requests = []
        self.reviews = []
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
        if user == "start":
            if messages[-1]["role"] == "tool":
                return None, "Handed off"
            return "await tools.goal(" + json.dumps(self.plan) + ")", ""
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
        self.assertEqual(len(self.requests), 8)
        self.assertEqual(self.requests.count("start"), 2)
        self.assertEqual(self.requests.count("other"), 1)
        self.assertFalse((self.cwd / "result").exists())
        for name in ("one", "two"):
            self.assertEqual((self.base / name / "result").read_text(), "ok")

    def test_failed_check_resumes_child_without_waking_parent(self):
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
        self.assertEqual(len(self.requests), 4)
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
        self.child = None
        self.actions["continue task"] = dict(resume="batch", task="one", prompt="use option B")
        self.term.send("continue task\r")
        self.term.wait_turn("Action processed")
        wait_for(lambda: self.state()["results"][0]["attempts"] == 2, "second attempt")
        resumed = self.outcome()
        self.assertEqual(resumed["state"], "completed", resumed)
        self.assertEqual(result["coordinator"], resumed["coordinator"])
        self.assertEqual(result["deadline_ms"], resumed["deadline_ms"])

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
        self.assertTrue(any((self.base / name / ".git").exists() for name in ("one", "two")))


if __name__ == "__main__":
    unittest.main(verbosity=2)
