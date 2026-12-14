"""Automatic whole-Run yielding, against local mocks without real credentials."""
import contextlib
from mock_http import ThreadingHTTPServer, is_prediction
import http.server
import json
import os
import re
from pathlib import Path
import shlex
import signal
import subprocess
import sys
import tempfile
import threading
import time
import unittest

from mock_agent import reply
from redaction_fixtures import SYNTHETIC_TOKEN, assert_no_token
from test_agent import alive
from test_agent_reuse import system
from test_interjections import Terminal, screen
from test_llm import wait_for

ROOT = Path(__file__).resolve().parents[1]
BIN = ROOT / "zig-out/bin/nib"


class Mock(ThreadingHTTPServer):
    daemon_threads = True

    def __init__(self, cwd):
        self.cwd = cwd
        self.requests = []
        self.case = "overlap"
        self.provider = "chat_completions"
        self.release = threading.Event()
        self.followup = threading.Event()
        super().__init__(("127.0.0.1", 0), Handler)


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_GET(self):
        self.server.release.wait(10)
        body = b"wait-result"
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        with contextlib.suppress(BrokenPipeError, ConnectionResetError):
            self.wfile.write(body)

    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if is_prediction(request):
            return self.send_error(400)
        index = len(self.server.requests)
        self.server.requests.append(request)
        case = self.server.case
        if case == "request-failure":
            self.send_response(400)
            self.end_headers()
            self.wfile.write(b'{"error":{"message":"mock refused request"}}')
            return
        if case == "stream-failure":
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.end_headers()
            event = {"type": "error", "code": "cyber_policy", "message": "mock request flagged"}
            self.wfile.write(("event: error\ndata: " + json.dumps(event) + "\n\n").encode())
            return
        code = None
        if case.startswith("replace-"):
            mode = case.removeprefix("replace-")
            delay = "30" if mode in ("run", "bash", "detached") else ".4"
            command = "echo $$ >> workers.pid; if [ ! -e started ]; then touch started; sleep " + delay + "; fi; printf checked"
            if mode == "cancel":
                command = "echo $$ >> workers.pid; sleep 30"
            if index == 0:
                options = dict(command=command)
                if mode in ("bash", "detached"):
                    options["background"] = True
                if mode == "detached":
                    options["detached"] = True
                code = ("await tools.write({path:'source.txt',content:'before'}); "
                        "const r=await tools.bash(" + json.dumps(options) + "); "
                        "console.log('await-resolved',r); r")
            elif index == 1:
                wait_for(lambda: (self.server.cwd / ("workers.pid" if mode == "cancel" else "started")).exists())
                change = ""
                if mode != "unchanged":
                    change = "await tools.write({path:'source.txt',content:" + json.dumps("before" if mode == "noop" else "after") + "}); "
                if mode == "different":
                    command += " "
                code = change + "await tools.bash(" + json.dumps(dict(command=command)) + ")"
            elif mode == "cancel":
                self.server.followup.set()
                self.server.release.wait(10)
        elif case == "repair":
            if index == 0:
                code = {"base": "1:0", "edits": [
                    {"old_text": "await tools.sleep(200); throw new Error('late-failure🙂')", "new_text": "'repaired'"}]}
        elif case in ("summary-changes", "summary-bash"):
            if index == 0:
                noisy = "console.log('noise'.repeat(8000)); "
                if case == "summary-changes":
                    code = ('await tools.write({path:"confirmed.txt", content:"applied"}); '
                            'await tools.sleep(200); ' + noisy
                            + 'await tools.edit({path:"fixture.txt", old_text:"absent", new_text:"unexpected"})')
                else:
                    code = ('await tools.sleep(0); '
                            'const [passed, failed, late] = await Promise.all([tools.bash({command:"exit 0"}), '
                            'tools.bash({command:"exit 7"}), tools.bash({command:"sleep 5", timeout_ms:500})]); '
                            'if (passed.exit_code !== 0 || failed.exit_code !== 7 || !late.timed_out) throw Error("bad result"); '
                            + noisy)
            elif index == 1:
                code = "await tools.wait(['r1'])"
        elif case in ("fold-failure", "wait-failure"):
            if index == 0:
                code = "await tools.sleep(200); throw new Error('late-failure🙂')"
            elif index == 1:
                if case == "fold-failure":
                    time.sleep(.5)
                    code = "'independent-result'"
                else:
                    code = "await tools.wait(['r1'])"
        elif case == "done":
            pass
        elif case.startswith("bash-metadata-"):
            if index == 0:
                mode = case.removeprefix("bash-metadata-")
                command = "cat fixture.txt; " + ("sleep 20" if mode == "timeout" else f"exit {mode}")
                opts = dict(command=command, background=True, timeout_ms=1000 if mode == "timeout" else 15000)
                code = ("const {id} = await tools.bash(" + json.dumps(opts) + "); "
                        "const {results} = await tools.wait([id]); const {kind, ok, bash, output} = results[0]; "
                        "await tools.write({path:'wait-result.json',content:JSON.stringify({kind,ok,bash,output})}); "
                        "await tools.wait([id])")
        elif case.startswith("user-wait-"):
            if index == 0:
                status = int(case.removeprefix("user-wait-"))
                command = ("while [ ! -e release-worker ]; do sleep .02; done; sleep .2; "
                           f"printf complete > artifact; cat fixture.txt; exit {status}")
                code = "await tools.bash(" + json.dumps(dict(command=command, background=True)) + ")"
            elif index == 1:
                code = "await tools.write({path:'expected',content:'complete'})"
            elif index == 2:
                code = ("await tools.write({path:'release-worker',content:''}); "
                        "await tools.wait(['b1'])")
            elif index == 3:
                code = "await tools.bash({command:'cmp expected artifact && printf verified'})"
        elif case == "scoped-overlap":
            if index == 0:
                code = {"cwd": "scoped", "code": (
                    "await tools.sleep(250); "
                    "await tools.write({path:'late.txt',content:'scoped'}); "
                    "const r = await tools.bash({command:'cat late.txt'}); "
                    "if (r.exit_code || r.output !== 'scoped') throw Error(JSON.stringify(r)); "
                    "await tools.bash({background:true,command:'while [ ! -e ../ready ]; do sleep .02; done; cat late.txt > bash.txt'});")}
            elif index == 1:
                code = "await tools.write({path:'ready',content:'unscoped'})"
        elif case == "wait-then-slow":
            if index == 0:
                code = ("const {id} = await tools.bash({command:'sleep .3; printf first',background:true}); "
                        "const {results} = await tools.wait([id]); "
                        "if (!results[0].output.includes('first')) throw new Error('missing result'); "
                        "await tools.bash({command:'sleep .3; printf second'})")
        elif case == "resume":
            code = "await tools.sleep(150); 'resumed-result'" if index == 0 else None
        elif case in ("single-pending", "single-pending-slow", "two-pending"):
            if index == 0:
                code = {
                    "single-pending": "const r = await tools.bash({command: 'sleep 0.08'}); r.exit_code",
                    "single-pending-slow": "const r = await tools.bash({command: 'sleep 0.3'}); r.exit_code",
                    "two-pending": "const rs = await Promise.all([tools.bash({command:'sleep 0.4'}), tools.bash({command:'sleep 0.4'})]); rs.map(r => r.exit_code)",
                }[case]
        elif index == 0:
            if case in ("wait", "empty-wait", "stop-reason"):
                script = ("import sys, urllib.request; print('stdout-before', flush=True); "
                          "print(urllib.request.urlopen(" + repr(f"http://127.0.0.1:{self.server.server_port}/work") + ").read().decode(), flush=True); "
                          "print('stderr-after', file=sys.stderr)")
                code = "await tools.bash(" + json.dumps({"command": shlex.join([sys.executable, "-c", script])}) + ")"
            elif case == "timeout":
                code = ("const r = await tools.bash({command: 'echo $$ > worker.pid; echo before; sleep 30; echo after', "
                        "timeout_ms: 500}); if (!r.timed_out || r.exit_code !== null) throw new Error('expected timeout'); r")
            elif case == "recovery":
                code = "await tools.write({path:'changed.txt',content:'partial work'}); await tools.bash({command:'echo $$ > worker.pid; sleep 30'})"
            elif case in ("cancel", "crash", "stop", "wait-cancel"):
                command = "echo $$ > worker.pid; sleep 30; echo should-not-finish"
                code = "const r=await tools.bash(" + json.dumps({"command": command}) + "); if(r.exit_code!==null) throw new Error('stop did not kill command'); r"
            elif case == "limit":
                code = "await tools.sleep(220); console.log('limit-result')"
            elif case == "reject":
                code = "await tools.sleep(200); throw new Error('late failure')"
            elif case == "budget":
                code = ("console.log('prefix-before-yield'); await tools.sleep(200); "
                        "const r = await tools.read({path:'fixture.txt'}); console.log(r.text); 'tail-result'")
            elif case == "multiple":
                code = "await tools.sleep(400); await tools.write({path:'first.txt',content:'first'}); 'first-result'"
            elif case == "slots":
                code = "await tools.sleep(2000); 'slot-result'"
            elif case in ("fold", "wait-tool", "wait-ids"):
                code = "await tools.bash(" + json.dumps({"command": "sleep .2; printf bash-result"}) + ")"
            else:
                command = "sleep .45; printf bash-result"
                code = ("console.log('before-yield'); const r=await tools.bash(" + json.dumps({"command": command}) + "); "
                        "if(r.exit_code!==0) throw new Error('await result changed'); "
                        "await tools.write({path:'late.txt',content:r.output}); console.log('after-yield'); r")
        elif case in ("cancel", "crash"):
            self.server.followup.set()
            self.server.release.wait(10)
        elif case == "empty-wait" and index == 1:
            code = "console.log('')"
        elif case == "stop-reason" and index == 1:
            code = "for(const reason of [undefined,'  ']) {try {await tools.stop({id:'r1',reason}); throw new Error('accepted missing reason')} catch(e) {if(!String(e).includes('nonempty reason')) throw e}}"
        elif case == "stop" and index == 1:
            code = "await tools.stop({id:'r1',reason:'mock requested cancellation'})"
        elif case == "multiple" and index == 1:
            code = "await tools.sleep(180); await tools.write({path:'second.txt',content:'second'}); 'second-result'"
        elif case == "slots" and index < 9:
            code = "await tools.sleep(2000); 'slot-result'"
        elif case == "fold" and index == 1:
            time.sleep(.6)
            code = "await tools.write({path:'independent.txt',content:'done while waiting'}); 'independent-result'"
        elif case == "wait-cancel" and index == 1:
            code = "await tools.wait()"
        elif case == "wait-tool" and index == 1:
            code = "await tools.wait()"
        elif case == "wait-ids" and index == 1:
            code = "const none = await tools.wait(['r9']); const r = await tools.wait(['r1']); console.log(JSON.stringify({none, ids: r.results.map(x => x.id)}))"
        elif case == "overlap" and index == 1:
            code = "await tools.write({path:'independent.txt',content:'done while waiting'}); 'independent-result'"
        if index > 0 and case not in ("cancel", "crash", "resume"):
            self.server.followup.set()
        with contextlib.suppress(BrokenPipeError, ConnectionResetError):
            reply(self, self.server.provider, code, "Waiting." if case == "wait" and index == 1 else "done" if code is None else "working")


class BackgroundRunTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.cwd = Path(self.tmp.name)
        self.home = self.cwd / "home"
        self.home.mkdir()
        self.config()
        self.server = Mock(self.cwd)
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        self.env = dict(os.environ, NIB_HOME=str(self.home), NIB_PROVIDER="chat_completions",
                        NIB_API_KEY="mock", NIB_RECORD="on", NIB_MODEL="mock",
                        NIB_BASE_URL=f"http://127.0.0.1:{self.server.server_port}")

    def tearDown(self):
        self.server.release.set()
        self.server.shutdown()
        self.server.server_close()
        self.thread.join()
        self.tmp.cleanup()

    def config(self, extra="", background_after_ms=50):
        (self.home / "config.toml").write_text(f"[limits]\nrun_background_after_ms = {background_after_ms}\n" + extra)

    def launch(self, *args):
        return subprocess.Popen([str(BIN), "ask", "--json", "initial", *args], cwd=self.cwd,
                                env=self.env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)

    def finish(self, process, ok=True, torn=False):
        stdout, stderr = process.communicate(timeout=15)
        self.assertEqual(process.returncode == 0, ok, stdout + stderr)
        self.assertEqual(stderr, "")
        events = [json.loads(line) for line in stdout.splitlines()]
        session = events[0]["start"]["session_id"]
        rows = []
        for line in (self.home / "sessions" / (session + ".jsonl")).read_text().splitlines():
            if not line:
                continue
            try:
                rows.append(json.loads(line))
            except json.JSONDecodeError:
                if not torn:
                    raise
        if torn:
            self.assertTrue(any(r.get("repair") for r in rows))
        return events, rows, session

    def results(self, rows):
        return [m for r in rows for m in r.get("messages", []) if m.get("background_kind") == "run"]

    def test_changed_command_supersedes_explicit_bash_and_automatic_run(self):
        for mode in ("run", "bash"):
            with self.subTest(mode=mode):
                self.server.case = "replace-" + mode
                self.server.requests.clear()
                for name in ("started", "workers.pid"):
                    (self.cwd / name).unlink(missing_ok=True)
                _, rows, session = self.finish(self.launch())
                lifecycle = [r["bash"] for r in rows if "bash" in r]
                replaced = [r for r in lifecycle if r["state"] == "superseded"]
                self.assertEqual(len(replaced), 1)
                self.assertEqual((replaced[0]["id"], replaced[0]["superseded_by"]), ("b1", "b2"))
                self.assertLess(replaced[0]["elapsed_ms"], 3000)
                messages = [m for r in rows for m in r.get("messages", []) if m.get("source") == "background"]
                old = next(m for m in messages if m.get("background_kind") == ("run" if mode == "run" else "bash"))
                self.assertTrue(old["background_ok"])
                self.assertIn('"superseded_by":"b2"', old["content"])
                self.assertNotIn('"error"', old["content"])
                if mode == "run":
                    self.assertIn("await-resolved", old["content"])
                    self.assertNotIn("Bash:", old["content"])
                    self.assertTrue(old["background_run"]["calls"][1]["ok"])
                for pid in (self.cwd / "workers.pid").read_text().splitlines():
                    wait_for(lambda: not alive(int(pid)))
                stats = json.loads(subprocess.check_output([sys.executable, str(ROOT / "scripts/stats.py"), str(self.home / "sessions" / (session + ".jsonl")), "--json"]))
                self.assertEqual(stats["bash_superseded"], 1)
                self.assertEqual(stats["overall"]["runs_failed"], 0)

    def test_cancel_after_supersession_cleans_both_process_groups(self):
        self.server.case = "replace-cancel"
        process = self.launch()
        self.addCleanup(process.wait, timeout=5)
        self.addCleanup(process.kill)
        self.assertTrue(self.server.followup.wait(5))
        wait_for(lambda: (self.cwd / "workers.pid").exists() and len((self.cwd / "workers.pid").read_text().splitlines()) == 2)
        pids = [int(pid) for pid in (self.cwd / "workers.pid").read_text().splitlines()]
        wait_for(lambda: not alive(pids[0]))
        process.send_signal(signal.SIGINT)
        stdout, _ = process.communicate(timeout=5)
        self.server.release.set()
        for pid in pids:
            wait_for(lambda: not alive(pid))
        session = json.loads(stdout.splitlines()[0])["start"]["session_id"]
        rows = [json.loads(line) for line in (self.home / "sessions" / (session + ".jsonl")).read_text().splitlines()]
        self.assertEqual(sum(r.get("bash", {}).get("state") == "superseded" for r in rows), 1)
        self.assertEqual(sum(r.get("bash", {}).get("state") == "finished" for r in rows), 2)

    def test_unchanged_noop_different_and_detached_are_not_superseded(self):
        for mode in ("unchanged", "noop", "different", "detached"):
            with self.subTest(mode=mode):
                self.server.case = "replace-" + mode
                self.server.requests.clear()
                for name in ("started", "workers.pid"):
                    (self.cwd / name).unlink(missing_ok=True)
                _, rows, _ = self.finish(self.launch())
                self.assertFalse(any(r.get("bash", {}).get("state") == "superseded" for r in rows))
                if mode != "detached":
                    old = self.results(rows)[0]
                    self.assertTrue(old["background_ok"])
                    self.assertIn('"exit_code":0', old["content"])
                for pid in (self.cwd / "workers.pid").read_text().splitlines():
                    wait_for(lambda: not alive(int(pid)))

    def test_empty_runs_wait_and_missing_stop_reason_keeps_work(self):
        for case in ("empty-wait", "stop-reason"):
            with self.subTest(case=case):
                self.server.case = case
                self.server.requests.clear()
                self.server.release.clear()
                self.server.followup.clear()
                previous = set((self.home / "sessions").glob("*.jsonl"))
                process = self.launch()
                wait_for(self.server.followup.is_set)
                log = lambda: [json.loads(line) for f in (self.home / "sessions").glob("*.jsonl")
                               if ".calls." not in f.name and f not in previous for line in f.read_text().splitlines()]
                wait_for(lambda: any(m.get("waiting") for r in log() for m in r.get("messages", [])))
                self.assertEqual(len(self.server.requests), 3 if case == "stop-reason" else 2)
                self.assertIsNone(process.poll())
                self.server.release.set()
                _, rows, _ = self.finish(process)
                self.assertTrue(self.results(rows)[0]["background_ok"])
                self.assertIn("wait-result", self.results(rows)[0]["content"])
                self.assertEqual(len(self.server.requests), 4 if case == "stop-reason" else 3)

    def assert_overlap(self):
        self.env["NIB_RECORD"] = "on"
        events, rows, session = self.finish(self.launch())
        results = self.results(rows)
        self.assertEqual(len(results), 1)
        result = results[0]
        self.assertTrue(result["background_ok"])
        self.assertIn("before-yield\nafter-yield", result["content"])
        self.assertIn('"exit_code":0', result["content"])
        self.assertIn("bash-result", result["content"])
        completion = result["background_run"]
        execution = completion["execution"]
        self.assertGreater(execution["start_ms_epoch"], 0)
        self.assertGreaterEqual(execution["end_ms_epoch"], execution["start_ms_epoch"])
        self.assertAlmostEqual(execution["end_ms_epoch"] - execution["start_ms_epoch"], completion["run_ms"], delta=100)
        self.assertEqual((completion["step"], completion["run_index"]), (1, 0))
        self.assertEqual([c["path"] for c in completion["changes"]], ["late.txt"])
        self.assertEqual([c["name"] for c in completion["calls"]], ["bash", "write"])
        self.assertEqual(completion["tool_bytes"], sum(c["result_bytes"] for c in completion["calls"]))
        runs = [e["run_end"] for e in events if "run_end" in e]
        self.assertIn("continuing in background as r1", runs[0]["output"])
        self.assertIn("Captured output is preserved", runs[0]["output"])
        self.assertIn("Unclaimed results arrive automatically as messages", runs[0]["output"])
        self.assertIn("await tools.wait()", runs[0]["output"])
        self.assertNotIn("before-yield", runs[0]["output"])
        self.assertEqual(runs[0]["changes"], [])
        self.assertEqual([c["path"] for c in runs[1]["changes"]], ["independent.txt"])
        self.assertEqual((self.cwd / "late.txt").read_text(), "bash-result")
        self.assertLess((self.cwd / "independent.txt").stat().st_mtime_ns, (self.cwd / "late.txt").stat().st_mtime_ns)
        lifecycle = [e["background"] for e in events if "background" in e and e["background"]["kind"] == "run"]
        self.assertEqual([e["state"] for e in lifecycle], ["started", "finished"])
        self.assertEqual(events[-1]["end"]["text"], "done")
        replayed = subprocess.run([str(BIN), "replay", session, "--all", "--json"], cwd=self.cwd,
                                  env=self.env, capture_output=True, text=True, timeout=5)
        self.assertEqual(replayed.returncode, 0, replayed.stdout + replayed.stderr)
        replay_report = json.loads(replayed.stdout)
        self.assertEqual(replay_report["divergences"], 0, replay_report)
        self.assertEqual(replay_report["undetermined"], 0, replay_report)
        self.assertEqual(replay_report["matched"], 2, replay_report)
        report = json.loads(subprocess.check_output(["python3", str(ROOT / "scripts/stats.py"), str(self.home / "sessions"), "--json"]))
        self.assertEqual(report["background_runs"]["background_calls"], 1)
        self.assertGreaterEqual(report["background_runs"]["background_steps"]["median"], 1)

    def test_background_run_and_bash_keep_their_run_directory(self):
        self.server.case = "scoped-overlap"
        scoped = self.cwd / "scoped"
        scoped.mkdir()
        events, rows, _ = self.finish(self.launch())
        ends = [e["run_end"] for e in events if "run_end" in e]
        self.assertEqual(len(ends), 2, ends)
        self.assertIn("background_id", ends[0])
        self.assertEqual(ends[0]["cwd"], str(scoped.resolve()))
        self.assertNotIn("cwd", ends[1])
        self.assertEqual((self.cwd / "ready").read_text(), "unscoped")
        self.assertEqual((scoped / "late.txt").read_text(), "scoped")
        self.assertEqual((scoped / "bash.txt").read_text(), "scoped")
        self.assertFalse((self.cwd / "late.txt").exists())
        self.assertFalse((self.cwd / "bash.txt").exists())
        self.assertTrue(self.results(rows)[0]["background_ok"])

    def test_overlap_keeps_await_console_changes_and_replay(self):
        self.assert_overlap()

    def test_single_pending_tool_waits_past_the_threshold(self):
        self.server.case = "single-pending"
        events, _, _ = self.finish(self.launch())
        notices = [e["run_end"]["output"] for e in events if "run_end" in e]
        self.assertTrue(notices)
        self.assertFalse(any("continuing in background" in output for output in notices))

    def test_single_pending_tool_still_backgrounds_after_the_grace(self):
        self.server.case = "single-pending-slow"
        events, _, _ = self.finish(self.launch())
        self.assertTrue(any("continuing in background" in e["run_end"]["output"] for e in events if "run_end" in e))

    def test_two_pending_tools_keep_the_configured_threshold(self):
        self.server.case = "two-pending"
        events, _, _ = self.finish(self.launch())
        self.assertTrue(any("continuing in background" in e["run_end"]["output"] for e in events if "run_end" in e))

    def use_codex(self):
        self.server.provider = "codex"
        auth = self.cwd / "auth"
        auth.mkdir()
        (auth / "auth.json").write_text(json.dumps({"tokens": {
            "access_token": "fake", "account_id": "fake", "refresh_token": "fake", "id_token": "fake"}}))
        self.env.update(NIB_PROVIDER="codex", NIB_MODEL="gpt-6.1-sol", CODEX_HOME=str(auth))

    def test_codex_overlap_keeps_await_console_changes_and_replay(self):
        self.use_codex()
        self.assert_overlap()

    def test_no_independent_work_waits_without_model_requests_or_final_text(self):
        self.server.case = "wait"
        process = self.launch()
        try:
            self.assertTrue(self.server.followup.wait(5))
            def waiting_step():
                for path in (self.home / "sessions").glob("*.jsonl"):
                    if path.name.endswith(".calls.jsonl"):
                        continue
                    rows = [json.loads(line) for line in path.read_text().splitlines()]
                    if any(m.get("waiting") for r in rows for m in r.get("messages", [])):
                        return rows
            wait_for(waiting_step)
            self.assertIsNone(process.poll())
            self.assertEqual(len(self.server.requests), 2)
        finally:
            self.server.release.set()
        events, rows, _ = self.finish(process)
        self.assertEqual(len(self.server.requests), 3)
        self.assertEqual([e["notice"] for e in events if "notice" in e], ["Waiting."])
        self.assertFalse(any(e.get("delta", {}).get("text") == "Waiting." for e in events))
        self.assertEqual(events[-1]["end"]["text"], "done")
        messages = self.server.requests[-1]["messages"]
        self.assertEqual(messages[-2]["content"], "Waiting.")
        completion = json.loads(messages[-1]["content"].split("\n", 1)[1].removeprefix("result: "))
        self.assertEqual(completion, {"exit_code": 0, "output": "stdout-before\nwait-result\nstderr-after\n"})
        self.assertFalse([c for r in rows for c in r.get("calls", [])])
        self.assertEqual([c["name"] for c in self.results(rows)[0]["background_run"]["calls"]], ["bash"])
        self.assertNotIn("stdout-before", next(e["run_end"]["output"] for e in events if "run_end" in e))
        self.assertNotIn("waiting", messages[-2])

    def finished_records(self, rows):
        return [d["event"] for r in rows for d in r.get("deliveries", [])
                if d["event"]["state"] == "finished"]

    def test_user_delivery_inserts_a_user_message(self):
        self.server.case = "fold"
        self.env["NIB_TUNE"] = "delivery=user"
        _, rows, _ = self.finish(self.launch())
        final = self.server.requests[-1]["messages"]
        self.assertEqual(len([m for m in final if m["role"] == "user"]), 2)
        self.assertNotIn("bash-result", final[-2]["content"])
        self.assertIn("bash-result", final[-1]["content"])
        self.assertEqual(len(self.results(rows)), 1)

    def test_tool_delivery_folds_results_into_the_next_tool_message(self):
        self.server.case = "fold"
        self.env["NIB_TUNE"] = "delivery=tool"
        events, rows, _ = self.finish(self.launch())
        for request in self.server.requests:
            self.assertEqual(len([m for m in request["messages"] if m["role"] == "user"]), 1)
        content = self.server.requests[-1]["messages"][-1]["content"]
        self.assertEqual(self.server.requests[-1]["messages"][-1]["role"], "tool")
        self.assertLess(content.index("independent-result"), content.index("[background run r1 finished]"))
        self.assertIn("bash-result", content)
        self.assertEqual(self.results(rows), [])
        self.assertEqual([r["id"] for r in self.finished_records(rows)], ["r1"])
        finished = [e["background"] for e in events if e.get("background", {}).get("state") == "finished"]
        self.assertEqual([e["id"] for e in finished], ["r1"])
        registration = next(e["run_end"]["output"] for e in events if "run_end" in e)
        self.assertIn("appended to a later Run's output", registration)
        self.assertIn("await tools.wait()", registration)
        self.assertNotIn("reply briefly without tools", registration)
        self.assertEqual(events[-1]["end"]["text"], "done")

    def test_tool_delivery_wait_returns_results_once_and_is_not_backgrounded(self):
        self.server.case = "wait-tool"
        self.env["NIB_TUNE"] = "delivery=tool"
        events, rows, _ = self.finish(self.launch())
        prompt = system(self.server.requests[0])
        self.assertIn("async wait(", prompt)
        self.assertIn("call `await tools.wait()`", prompt)
        final = self.server.requests[-1]["messages"]
        self.assertEqual([m["content"] for m in final if m["role"] == "user"][1:], [])
        self.assertEqual(final[-1]["role"], "tool")
        self.assertIn('"results":[{"id":"r1","kind":"run"', final[-1]["content"])
        self.assertEqual("".join(m["content"] for m in final[1:] if m["role"] != "assistant").count("bash-result"), 1)
        runs = [e["run_end"] for e in events if "run_end" in e]
        self.assertEqual(len(runs), 2)
        self.assertNotIn("continuing in background", runs[1]["output"])
        self.assertIsNone(runs[1].get("background_id"))
        self.assertEqual(runs[1]["tool_summary"]["counts"], [{"name": "wait", "count": 1}])
        detail, = runs[1]["tool_summary"]["files"]
        self.assertEqual((detail["tool"], detail["path"]), ("wait", "all pending"))
        self.assertGreaterEqual(detail["duration_ms"], 0)
        self.assertEqual([e["background"]["state"] for e in events if e.get("background", {}).get("kind") == "run"], ["started", "finished"])
        self.assertEqual([r["id"] for r in self.finished_records(rows)], ["r1"])
        self.assertEqual(self.results(rows), [])
        waited = next(r for r in rows if r.get("deliveries"))
        self.assertEqual([c["name"] for c in waited["calls"]], ["wait"])
        self.assertEqual(waited["deliveries"][0]["via"], "wait")
        self.assertEqual(waited["output_bytes"], len(final[-1]["content"].encode()))
        self.assertEqual(rows[-1]["output_bytes"], 0)

    def failing_tool_delivery(self, case):
        self.server.case = case
        self.server.requests.clear()
        self.env["NIB_TUNE"] = "delivery=tool"
        _, rows, session = self.finish(self.launch())
        received = self.server.requests[-1]["messages"][-1]
        self.assertEqual(received["role"], "tool")
        self.assertIn("Source: 1:0", received["content"])
        path = self.home / "sessions" / f"{session}.jsonl"
        return rows, session, path

    def test_failed_tool_delivery_can_rerun(self):
        for case in ("fold-failure", "wait-failure"):
            with self.subTest(case=case):
                rows, session, path = self.failing_tool_delivery(case)
                delivery_step = next(i for i, r in enumerate(rows) if any(
                    m["role"] == "tool" and "Source: 1:0" in m["content"] for m in r["messages"]))
                path.write_bytes(b"".join(path.read_bytes().splitlines(keepends=True)[:delivery_step + 1]))
                self.server.case = "repair"
                self.server.requests.clear()
                self.finish(self.launch("--resume", session))
                output = self.server.requests[-1]["messages"][-1]["content"]
                self.assertIn("repaired", output)

    def test_folded_runs_replay_their_own_output(self):
        _, session, _ = self.failing_tool_delivery("fold-failure")
        result = subprocess.run([str(BIN), "replay", session, "--all", "--json"], cwd=self.cwd,
                                env=self.env, capture_output=True, text=True, timeout=5)
        report = json.loads(result.stdout)
        self.assertEqual((report["matched"], report["divergences"], report["undetermined"]),
                         (2, 0, 0), report)

    def test_legacy_folded_run_completion_is_readable(self):
        rows, session, path = self.failing_tool_delivery("fold-failure")
        legacy = []
        for row in rows:
            deliveries = row.pop("deliveries", [])
            for result in row.get("run_results", []):
                result.pop("output", None)
            for delivery in deliveries:
                completion = delivery["event"]["completion"]
                completion.pop("source_reference")
                launch = next(r["source"] for r in legacy if r.get("source", {}).get("step") == 1)
                legacy.append({"source": dict(launch, failed=True), "messages": [], "from": 0})
            legacy.append(row)
            legacy += [{"background": d["event"], "messages": [], "from": 0} for d in deliveries]
        path.write_text("".join(json.dumps(row) + "\n" for row in legacy))
        result = subprocess.run([str(BIN), "replay", session, "--all", "--json"], cwd=self.cwd,
                                env=self.env, capture_output=True, text=True, timeout=5)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(json.loads(result.stdout)["matched"], 2)
        self.server.case = "repair"
        self.server.requests.clear()
        self.finish(self.launch("--resume", session))
        self.assertIn("repaired", self.server.requests[-1]["messages"][-1]["content"])

    def test_resume_after_fold_commit(self):
        rows, session, path = self.failing_tool_delivery("fold-failure")
        lines = path.read_bytes().splitlines(keepends=True)
        folded_index, folded = next((i, r) for i, r in enumerate(rows)
                                    if any(m["role"] == "tool" and "[background run r1 finished]" in m["content"]
                                           for m in r["messages"]))
        tool = next(m for m in folded["messages"] if m["role"] == "tool")
        delivered_bytes = len(tool["content"].split("\n\n[background", 1)[1].encode()) + len("[background")
        end = folded_index + 1
        for tail in (b"", lines[end][:32], lines[end].rstrip(b"\n")):
            with self.subTest(torn_bytes=len(tail)):
                path.write_bytes(b"".join(lines[:end]) + tail)
                self.server.case = "done"
                self.server.requests.clear()
                events, resumed, _ = self.finish(self.launch("--resume", session), torn=bool(tail))
                content = "\n".join(m.get("content") or "" for m in self.server.requests[0]["messages"][1:])
                self.assertEqual(content.count("Source: 1:0"), 1)
                self.assertNotIn("lost: process ended", content)
                self.assertFalse([e["background"] for e in events if e.get("background", {}).get("id") == "r1"])
                self.assertEqual([r["output_bytes"] for r in resumed[end:] if "model_ms" in r], [delivered_bytes])
                self.assertEqual([d["event"]["id"] for r in resumed for d in r.get("deliveries", [])], ["r1"])
                self.server.requests.clear()
                _, again, _ = self.finish(self.launch("--resume", session), torn=bool(tail))
                self.assertEqual(again[-1]["output_bytes"], 0)

    def test_tool_delivery_wait_by_id_reports_tasks_that_are_not_pending(self):
        self.server.case = "wait-ids"
        self.env["NIB_TUNE"] = "delivery=tool"
        events, rows, _ = self.finish(self.launch())
        run = [e["run_end"] for e in events if "run_end" in e][1]
        output = run["output"]
        self.assertEqual([f["path"] for f in run["tool_summary"]["files"]], ["r9", "r1"])
        self.assertIn('"none":{"ok":true,"results":[],"not_pending":["r9"]}', output)
        self.assertIn('"ids":["r1"]', output)

    def test_slow_tool_after_wait_can_background(self):
        self.server.case = "wait-then-slow"
        events, rows, _ = self.finish(self.launch())
        run = next(e["run_end"] for e in events if "run_end" in e)
        self.assertEqual(run["background_id"], "r1")
        self.assertIn("second", self.results(rows)[0]["content"])

    def test_tool_delivery_wait_is_canceled_with_the_turn(self):
        self.server.case = "wait-cancel"
        self.env["NIB_TUNE"] = "delivery=tool"
        process = self.launch()
        self.addCleanup(process.wait, timeout=5)
        self.addCleanup(process.kill)
        wait_for(lambda: len(self.server.requests) == 2 and (self.cwd / "worker.pid").exists())
        time.sleep(.5)
        self.assertIsNone(process.poll())
        pid = int((self.cwd / "worker.pid").read_text())
        process.send_signal(signal.SIGINT)
        process.communicate(timeout=10)
        wait_for(lambda: not alive(pid))

    def test_codex_user_delivery_waits_by_id_then_verifies(self):
        self.use_codex()
        (self.cwd / "fixture.txt").write_text("worker-result: " + SYNTHETIC_TOKEN)
        for status in (0, 7):
            with self.subTest(status=status):
                self.server.case = f"user-wait-{status}"
                self.server.requests.clear()
                (self.cwd / "release-worker").unlink(missing_ok=True)
                events, rows, _ = self.finish(self.launch())
                prompt = system(self.server.requests[0])
                self.assertEqual(rows[0]["tuning"]["delivery"], "user")
                self.assertIn("async wait(ids)", prompt)
                self.assertIn("call `await tools.wait()`", prompt)
                self.assertEqual(len(self.server.requests), 5)
                runs = [e["run_end"] for e in events if "run_end" in e]
                self.assertEqual(len(runs), 4)
                self.assertIsNone(runs[2].get("background_id"))
                result = json.loads(runs[2]["output"].removeprefix("result: "))
                waited, = result["results"]
                self.assertEqual((waited["id"], waited["kind"], waited["ok"]), ("b1", "bash", status == 0))
                self.assertEqual(waited["bash"], {"exit_code": status, "timed_out": False})
                self.assertEqual(json.loads(waited["output"]), {"exit_code": status, "output": "worker-result: [REDACTED]"})
                self.assertEqual(json.loads(runs[3]["output"].removeprefix("result: ")),
                                 {"exit_code": 0, "output": "verified"})
                final = self.server.requests[-1]["input"]
                self.assertEqual(sum(item.get("role") == "user" for item in final), 1)
                self.assertEqual(sum(item.get("output", "").count("worker-result") for item in final), 1)
                delivery, = [d for row in rows for d in row.get("deliveries", [])]
                self.assertEqual((delivery["via"], delivery["event"]["id"]), ("wait", "b1"))
                finished, = [e["background"] for e in events if e.get("background", {}).get("state") == "finished"]
                self.assertEqual(finished["id"], "b1")
                self.assertFalse(any(m.get("waiting") for row in rows for m in row.get("messages", [])))
                self.assertEqual(events[-1]["end"]["text"], "done")
                assert_no_token(self, json.dumps(events), json.dumps(rows), json.dumps(final))

    def test_bash_wait_metadata_survives_truncation(self):
        raw = "head: " + SYNTHETIC_TOKEN + "\n" + "界" * 14000 + "\ntail\n"
        (self.cwd / "fixture.txt").write_text(raw)
        self.env["NIB_TUNE"] = "delivery=tool"
        # Keep this Run in the foreground: the result file must be written before ask exits.
        self.config(background_after_ms=30000)
        for mode in ("0", "7", "timeout"):
            with self.subTest(mode=mode):
                self.server.case = f"bash-metadata-{mode}"
                self.server.requests.clear()
                (self.cwd / "wait-result.json").unlink(missing_ok=True)
                events, rows, _ = self.finish(self.launch())
                path = self.cwd / "wait-result.json"
                self.assertTrue(path.exists(), f"mode {mode} did not write {path}")
                result = json.loads(path.read_text())
                self.assertEqual((result["kind"], result["ok"]), ("bash", mode == "0"))
                bash = result["bash"]
                self.assertIs(bash["timed_out"], mode == "timeout")
                self.assertEqual(bash["exit_code"], None if mode == "timeout" else int(mode))
                if mode == "timeout":
                    self.assertGreaterEqual(bash["elapsed_ms"], 1000)
                    heading = f"timed out after {bash['elapsed_ms']} ms"
                else:
                    self.assertNotIn("elapsed_ms", bash)
                    heading = f"exit_code: {mode}"
                output = result["output"]
                self.assertTrue(output.startswith(heading + "\n\n"), output[:200])
                self.assertIn("head: [REDACTED]", output)
                self.assertIn("bytes omitted", output)
                self.assertIn("tail", output)
                self.assertIn(f"[full output: {bash['output_path']}]", output)
                self.assertLess(len(output.encode()), 32 * 1024)
                saved = Path(bash["output_path"]).read_text()
                self.assertEqual(saved, heading + "\n\n" + raw.replace(SYNTHETIC_TOKEN, "[REDACTED]"))
                assert_no_token(self, output, saved)
                delivery, = [d for row in rows for d in row.get("deliveries", [])]
                self.assertEqual((delivery["via"], delivery["event"]["id"]), ("wait", "b1"))
                run, = [e["run_end"] for e in events if "run_end" in e]
                self.assertEqual(json.loads(run["output"].removeprefix("result: ")),
                                 {"ok": True, "results": [], "not_pending": ["b1"]})

    def test_tool_delivery_falls_back_to_a_user_message_when_the_model_waits_by_replying(self):
        self.server.case = "wait"
        self.env["NIB_TUNE"] = "delivery=tool"
        process = self.launch()
        try:
            self.assertTrue(self.server.followup.wait(5))
            wait_for(lambda: len(self.server.requests) == 2)
            time.sleep(.2)
            self.assertEqual(len(self.server.requests), 2)
        finally:
            self.server.release.set()
        events, rows, _ = self.finish(process)
        messages = self.server.requests[-1]["messages"]
        self.assertEqual((messages[-2]["role"], messages[-2]["content"]), ("assistant", "Waiting."))
        self.assertEqual(messages[-1]["role"], "user")
        self.assertIn("wait-result", messages[-1]["content"])
        self.assertEqual(len(self.results(rows)), 1)

    def test_completed_resume_does_not_redeliver_results(self):
        _, _, session = self.finish(self.launch())
        self.server.case = "resume"
        self.server.requests.clear()
        _, rows, _ = self.finish(self.launch("--resume", session))
        results = self.results(rows)
        self.assertEqual([r["background_id"] for r in results], ["r1", "r2"])
        self.assertFalse(any("lost: process ended" in r["content"] for r in results))

    def test_step_limit_waits_for_delivery_without_extra_request(self):
        self.server.case = "limit"
        self.config("max_steps = 1\n")
        events, rows, _ = self.finish(self.launch(), ok=False)
        self.assertEqual(len(self.server.requests), 1)
        self.assertIn("limit-result", self.results(rows)[0]["content"])
        self.assertIn("waited for background tasks: run r1", events[-1]["error"]["message"])

    def test_late_failure_and_console_budget(self):
        (self.cwd / "fixture.txt").write_text("start: " + SYNTHETIC_TOKEN + " " + "x" * 40000)
        for case in ("reject", "budget"):
            with self.subTest(case=case):
                self.server.case = case
                self.server.requests.clear()
                events, rows, _ = self.finish(self.launch())
                result = self.results(rows)[0]
                self.assertEqual(result["background_ok"], case == "budget")
                output = result["background_run"]["output"]
                self.assertLessEqual(len(output.encode()), 32 * 1024)
                if case == "reject":
                    self.assertIn("late failure", output)
                else:
                    self.assertIn("prefix-before-yield", output)
                    self.assertIn("tail-result", output)
                    self.assertIn("omitted", output)
                    self.assertIn("start: [REDACTED]", output)
                    artifact = Path(re.search(r"\[full output: ([^\]]+)\]", output)[1]).read_text()
                    self.assertIn("start: [REDACTED]", artifact)
                    assert_no_token(self, json.dumps(events), json.dumps(rows), json.dumps(self.server.requests), artifact)

    def test_automatic_run_summaries_survive_truncation_and_wait(self):
        self.env["NIB_TUNE"] = "delivery=tool"
        (self.cwd / "fixture.txt").write_text("original")
        for case, ok, summary in (
            ("summary-changes", False, 'Confirmed file changes (write/edit):\n- created "confirmed.txt"'),
            ("summary-bash", True, "Bash: 3 commands completed; bash #2 exit 7, bash #3 timed out."),
        ):
            with self.subTest(case=case):
                self.server.case = case
                self.server.requests.clear()
                _, rows, session = self.finish(self.launch())
                event, = self.finished_records(rows)
                self.assertEqual(event["id"], "r1")
                completion = event["completion"]
                self.assertIs(completion["ok"], ok)
                self.assertEqual(completion["completion_summary"], summary)
                self.assertTrue(completion["output"].startswith(summary + "\n"))
                self.assertIn("bytes omitted", completion["output"])
                self.assertIn("[full output:", completion["output"])
                received = self.server.requests[-1]["messages"][-1]["content"]
                self.assertIn(f'"kind":"run","ok":{json.dumps(ok)}', received)
                self.assertIn(json.dumps(summary)[1:-1], received)
                replay = subprocess.run([str(BIN), "replay", session, "--all", "--json"], cwd=self.cwd,
                                        env=self.env, capture_output=True, text=True, timeout=5)
                report = json.loads(replay.stdout)
                self.assertEqual((report["matched"], report["divergences"]), (2, 0), report)
        self.assertEqual((self.cwd / "confirmed.txt").read_text(), "applied")
        self.assertEqual((self.cwd / "fixture.txt").read_text(), "original")

    def test_multiple_runs_keep_changes_separate(self):
        self.server.case = "multiple"
        _, rows, _ = self.finish(self.launch())
        results = self.results(rows)
        self.assertEqual({r["background_id"] for r in results}, {"r1", "r2"})
        for result in results:
            expected = "first.txt" if result["background_id"] == "r1" else "second.txt"
            self.assertEqual([c["path"] for c in result["background_run"]["changes"]], [expected])

    def test_background_run_limit_keeps_ninth_run_foreground(self):
        self.server.case = "slots"
        events, rows, _ = self.finish(self.launch())
        starts = [e["background"] for e in events if e.get("background", {}).get("kind") == "run" and e["background"]["state"] == "started"]
        self.assertEqual(len(starts), 8)
        self.assertEqual(len(self.results(rows)), 8)
        runs = [e["run_end"]["output"] for e in events if "run_end" in e]
        self.assertIn("slot-result", runs[8])
        self.assertNotIn("continuing in background", runs[8])

    def test_stop_by_id_delivers_canceled_result(self):
        self.server.case = "stop"
        _, rows, _ = self.finish(self.launch())
        result = self.results(rows)[0]
        self.assertFalse(result["background_ok"])
        self.assertIn("run canceled", result["content"])
        self.assertFalse(alive(int((self.cwd / "worker.pid").read_text())))

    def test_explicit_bash_timeout_still_applies_after_run_yields(self):
        self.server.case = "timeout"
        events, rows, _ = self.finish(self.launch())
        self.assertIn("continuing in background as r1", next(e["run_end"]["output"] for e in events if "run_end" in e))
        result = self.results(rows)[0]
        self.assertTrue(result["background_ok"])  # The Run inspected the timed-out command and completed.
        summary, payload = result["background_run"]["output"].split("\n", 1)
        self.assertEqual(summary, "Bash: 1 command completed; bash #0 timed out.")
        payload = json.loads(payload.removeprefix("result: "))
        self.assertIs(payload["timed_out"], True)
        self.assertGreaterEqual(payload["elapsed_ms"], 500)
        self.assertEqual(payload["output"], "before\n")
        self.assertFalse(alive(int((self.cwd / "worker.pid").read_text())))

    def test_cancel_cleans_process_and_resume_marks_lost(self):
        for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGKILL):
            with self.subTest(sig=sig):
                self.server.case = "crash" if sig == signal.SIGKILL else "cancel"
                self.server.requests.clear()
                self.server.followup.clear()
                self.server.release.clear()
                process = self.launch()
                self.assertTrue(self.server.followup.wait(5))
                pid = int((self.cwd / "worker.pid").read_text())
                process.send_signal(sig)
                stdout, _ = process.communicate(timeout=5)
                self.server.release.set()
                session = json.loads(stdout.splitlines()[0])["start"]["session_id"]
                if sig == signal.SIGKILL:
                    # SIGKILL cannot run Session cleanup; remove the orphan fixture ourselves.
                    with contextlib.suppress(ProcessLookupError):
                        os.killpg(pid, signal.SIGKILL)
                else:
                    self.assertFalse(alive(pid))
                self.server.case = "resume"
                self.server.requests.clear()
                _, rows, _ = self.finish(self.launch("--resume", session))
                results = self.results(rows)
                self.assertEqual(results[0]["background_id"], "r1")
                self.assertIn("lost: process ended", results[0]["content"])
                self.assertEqual(results[-1]["background_id"], "r2")
                self.assertIn("resumed-result", results[-1]["content"])

    def test_tui_cancellation_reports_files_even_without_run_result(self):
        self.server.case = "recovery"
        (self.home / "config.toml").write_text("[limits]\nrun_background_after_ms = 100000\n")
        terminal = Terminal(self.cwd, self.env)
        try:
            terminal.send("initial\r")
            wait_for(lambda: (self.cwd / "worker.pid").exists())
            terminal.send("\x1b")
            terminal.until(b"type continue to resume")
            self.assertIn(b"edited: changed.txt", terminal.output)
            self.assertIn(b"bash changes untracked", terminal.output)
            self.assertEqual((self.cwd / "changed.txt").read_text(), "partial work")
            wait_for(lambda: not alive(int((self.cwd / "worker.pid").read_text())))
        finally:
            terminal.close()

    def test_tui_request_failure_does_not_claim_file_changes(self):
        self.server.case = "request-failure"
        terminal = Terminal(self.cwd, self.env)
        try:
            terminal.send("initial\r")
            terminal.until(b"The provider request failed.")
            terminal.wait_frame("mock refused request")
            terminal.until(b"provider request failed")
            self.assertNotIn(b"model connection/request failed", terminal.output)
            terminal.until(b"type continue to resume")
            self.assertIn(b"no recorded edit/write changes", terminal.output)
            self.assertNotIn(b"edited:", terminal.output)
        finally:
            terminal.close()

    def test_tui_provider_stream_failure_shows_reason_and_recovers(self):
        self.use_codex()
        self.server.case = "stream-failure"
        self.env["NIB_CODEX_TRANSPORT"] = "sse"
        terminal = Terminal(self.cwd, self.env)
        try:
            terminal.send("initial\r")
            terminal.wait_frame("cyber_policy: mock request flagged")
            terminal.until(b"type continue to resume")
            self.assertNotIn(b"model connection/request failed", terminal.output)
            self.assertEqual(len(self.server.requests), 1)
            self.server.case = "stream-recovered"
            terminal.send("continue\r")
            terminal.until(b"done")
            self.assertEqual(len(self.server.requests), 2)
        finally:
            terminal.close()

    def test_tui_tasks_and_stop_during_model_request(self):
        self.server.case = "cancel"
        terminal = Terminal(self.cwd, self.env)
        try:
            terminal.send("initial\r")
            self.assertTrue(self.server.followup.wait(5))
            pid = int((self.cwd / "worker.pid").read_text())
            terminal.send("/tasks\r")
            terminal.wait_frame("per-tool deadlines")
            terminal.send("/stop r1\r")
            terminal.until(b"stopped by user")
            wait_for(lambda: not alive(pid))
            paths = [p for p in (self.home / "sessions").glob("*.jsonl") if not p.name.endswith(".calls.jsonl")]
            rows = [json.loads(line) for line in paths[0].read_text().splitlines()]
            self.assertIn({"id": "r1", "reason": "user requested stop", "stopped": True},
                          [r["task_stop"] for r in rows if "task_stop" in r])
            self.assertTrue(alive(terminal.child.pid))
        finally:
            self.server.release.set()
            terminal.close()

    def test_escape_cancels_background_run_in_tui(self):
        self.server.case = "cancel"
        terminal = Terminal(self.cwd, self.env)
        try:
            terminal.send("initial\r")
            self.assertTrue(self.server.followup.wait(5))
            terminal.send("/tasks\r")
            terminal.wait_frame("r1 Run")
            pid = int((self.cwd / "worker.pid").read_text())
            terminal.send("\x1b")
            wait_for(lambda: screen(terminal.read(), 120, 32)[-1].startswith("╰"))
            self.assertTrue(alive(pid))
            terminal.send("\x1b")
            wait_for(lambda: not alive(pid))
            terminal.wait_frame("Canceled")
        finally:
            self.server.release.set()
            terminal.close()

    def test_small_run_stays_foreground(self):
        (self.home / "config.toml").write_text("[limits]\nrun_background_after_ms = 1000\n")
        _, rows, _ = self.finish(self.launch())
        self.assertEqual(self.results(rows), [])


if __name__ == "__main__":
    unittest.main()
