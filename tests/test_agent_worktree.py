"""Worktree-bound subagents with local providers and real Git checkouts."""
import json
import subprocess
import unittest

from test_agent_reuse import AgentFixture, agent, completions, settled, system
from test_llm import records


class WorktreeTests(AgentFixture, unittest.TestCase):
    provider = "chat_completions"

    def git(self, *args):
        subprocess.run(["git", "-C", self.cwd, *args], env=self.env, check=True, capture_output=True)

    def checkout(self):
        self.git("init", "-q")
        self.git("-c", "user.name=test", "-c", "user.email=test@example.com",
                 "commit", "--allow-empty", "-qm", "base")
        self.git("worktree", "add", "-qb", "feature", "../feature tree")
        return self.tmp / "feature tree"

    def test_handoff_survives_compaction_resume_and_removed_checkout(self):
        tree = self.checkout()
        second = self.tmp / "other"
        self.git("worktree", "add", "-qb", "other", str(second))
        self.env["NIB_CONTEXT_WINDOW"] = "12000"
        first = agent("seed", worktree={"use": str(tree)})
        other = agent("new", worktree={"use": str(second)})
        mock = self.mock(self.script("await " + first, "await " + other, "await tools.handoff({})"))
        events = self.finish(self.start())
        parent = events[0]["start"]["session_id"]
        _, _, page = self.outputs(events)
        a, b = page["tasks"]
        base = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=self.cwd, env=self.env, text=True).strip()
        for task in (a, b):
            self.assertFalse(task["busy"])
            self.assertEqual(task["integration"], "unknown")
            self.assertEqual(task["observed"]["base_revision"], base)
            self.assertEqual(task["observed"]["revision"], base)
            self.assertEqual(task["observed"]["outcome"], "done")
            self.assertIsInstance(task["observed"]["result_ref"], int)
        self.assertTrue(a["observed"]["dirty"])
        self.assertFalse(b["observed"]["dirty"])
        (self.cwd / "child-note.txt").write_bytes((tree / "child-note.txt").read_bytes())
        self.git("add", "child-note.txt")
        self.git("-c", "user.name=test", "-c", "user.email=test@example.com", "commit", "-qm", "integrate first")
        dest = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=self.cwd, env=self.env, text=True).strip()
        receipt = dict(id="a1", result_ref=a["observed"]["result_ref"], integrated_at=dest)
        self.git("worktree", "remove", str(second))
        mock.parent = self.script("await tools.handoff(" + json.dumps(receipt) + ")",
                                  '"x".repeat(30000)', None, "await tools.handoff({})")
        events = self.finish(self.resume_parent(parent))
        self.assertTrue(any("compacted context:" in e.get("notice", "") for e in events),
                        [e.get("notice") for e in events])
        after_compaction = self.outputs([e for e in events if "run_end" in e][-1:])[0]
        self.assertEqual(after_compaction["tasks"][0]["integration"], dest)
        self.assertEqual(after_compaction["tasks"][1], b)
        self.assertFalse(mock.errors, mock.errors)
        mock.parent = self.script("await tools.handoff({})")
        resumed = self.finish(self.resume_parent(parent))
        restored, = self.outputs(resumed)
        self.assertEqual(restored, after_compaction)
        self.assertNotIn("session", json.dumps(restored))
        self.assertFalse(any("background" in e or "progress" in e for e in resumed))
        self.assertEqual(len(mock.observed("child:new")), 1)
        self.assertEqual(len(mock.observed("child:seed")), 2)
        mock.parent = self.script("await " + agent("next", "a1"),
                                  "await " + settled("tools.handoff(" + json.dumps(receipt) + ")"),
                                  "await tools.handoff({id:'a1'})")
        _, stale, latest = self.outputs(self.finish(self.resume_parent(parent)))
        self.assertFalse(stale["resolved"])
        self.assertIn("StaleAgentResult", stale["error"])
        self.assertEqual(latest["tasks"][0]["integration"], "unknown")
        mock.parent = self.script("await tools.handoff({})")
        fresh, = self.outputs(self.finish(self.start()))
        self.assertEqual(fresh["tasks"], [])

    def test_handoff_does_not_consume_background_completion(self):
        mock = self.mock(self.script("await " + agent("new", background=True),
                                     "await tools.wait(['a1'])", "await tools.handoff({id:'a1'})"))
        events = self.finish(self.start())
        parent = events[0]["start"]["session_id"]
        _, waited, history = self.outputs(events)
        delivered = len(waited["results"]) + len(completions(mock.observed("initial")[-1]["messages"]))
        self.assertEqual(delivered, 1)
        self.assertEqual(history["tasks"][0]["observed"]["outcome"], "done")
        mock.parent = self.script("await tools.handoff({})", "await tools.wait(['a1'])")
        events = self.finish(self.resume_parent(parent))
        restored, waited = self.outputs(events)
        self.assertEqual(restored, history)
        self.assertEqual(waited["results"], [])
        self.assertEqual(waited["not_pending"], ["a1"])
        self.assertFalse(any("background" in e for e in events))
        self.assertEqual(len(mock.observed("child:new")), 1)

    def test_worktree_create_parallel_from_pinned_base_without_implicit_reuse(self):
        self.checkout()
        self.git("tag", "base")
        (self.cwd / "uncommitted").write_text("parent")
        self.git("-c", "user.name=test", "-c", "user.email=test@example.com",
                 "commit", "--allow-empty", "-qm", "later")

        def create(name, branch, base="base", prompt="forbidden"):
            return agent(prompt, worktree={"create": "../" + name, "branch": branch, "base": base})

        tasks = [create(name, "feat/" + name, prompt="seed") for name in ("one", "two")]
        invalid = [create("one", "feat/third"), create("three", "feat/two"),
                   create("four", "feat/four", "missing"), create("five", "--force")]
        mock = self.mock(self.script("await Promise.all([" + ",".join(tasks) + "])",
                                     "await Promise.all([" + ",".join(map(settled, invalid)) + "])"))
        results, rejected = self.outputs(self.finish(self.start()))
        self.assertEqual(len(results), len(tasks))
        for name, result in zip(("one", "two"), results):
            tree = self.tmp / name
            self.assertTrue(result["ok"], result)
            self.assertEqual(result["worktree"], str(tree.resolve()))
            self.assertFalse((tree / "uncommitted").exists())
            self.assertEqual((tree / "child-note.txt").read_text(), "kept\n")
            refs = subprocess.check_output(["git", "-C", tree, "rev-parse", "HEAD", "base", "feat/" + name],
                                           env=self.env, text=True).splitlines()
            self.assertEqual(len(set(refs)), 1)
        for result in rejected:
            self.assertFalse(result["resolved"], result)
        for name in ("three", "four", "five"):
            self.assertFalse((self.tmp / name).exists())
        self.assertFalse((self.cwd / "child-note.txt").exists())
        self.assertFalse(mock.observed("child:forbidden"))
        self.assertFalse(mock.errors, mock.errors)

    def test_worktree_uses_checkout_instructions_and_survives_parent_resume(self):
        tree = self.checkout()
        self.env["NIB_SANDBOX"] = "workspace"
        (self.home / "config.toml").write_text(f'[sandbox]\nwritable = ["{tree}"]\n')
        (self.cwd / "AGENTS.md").write_text("parent-only-instruction")
        (tree / "AGENTS.md").write_text("child-only-instruction")
        (self.cwd / "other").mkdir()
        call = agent("seed", worktree={"use": "../feature tree"})
        mock = self.mock(self.script({"cwd": "other", "code": "await " + call}))
        events = self.finish(self.start())
        parent = events[0]["start"]["session_id"]
        first, = self.outputs(events)
        self.assert_result(first)
        self.assertEqual(first["worktree"], str(tree.resolve()))
        self.assertFalse((self.cwd / "child-note.txt").exists())
        self.assertEqual((tree / "child-note.txt").read_text(), "kept\n")
        original = system(mock.observed("child:seed")[0]["body"])
        self.assertIn("child-only-instruction", original)
        self.assertNotIn("parent-only-instruction", original)
        child = self.child_log(parent)
        self.assertEqual(records(child)[0]["cwd"], str(tree.resolve()))
        self.git("-C", str(tree), "-c", "user.name=test", "-c", "user.email=test@example.com",
                 "commit", "--allow-empty", "-qm", "advance branch")
        mock.parent = self.script("await " + agent("next", "a1", background=True))
        self.finish(self.resume_parent(parent))
        done, = completions(mock.observed("initial")[-1]["messages"])
        self.assert_result(done)
        self.assertEqual(done["worktree"], first["worktree"])
        self.assert_history(mock, "next", ["seed"])
        wrong = self.finish(self.start("--resume", child.stem, "child:forbidden"), ok=False)
        self.assertIn("WorktreeMismatch", wrong[-1]["error"]["message"])
        self.git("-C", str(tree), "checkout", "-qb", "different")
        mock.parent = self.script("await " + agent("forbidden", "a1"))
        changed, = self.outputs(self.finish(self.resume_parent(parent)))
        self.assertIn("WorktreeChanged", changed["error"])
        self.assertFalse(mock.observed("child:forbidden"))
        self.assertFalse(mock.errors, mock.errors)

    def test_worktree_rejects_same_path_replaced_after_parent_restart(self):
        tree = self.checkout()
        mock = self.mock(self.script("await " + agent("new", worktree={"use": str(tree)})))
        events = self.finish(self.start())
        self.assert_result(self.outputs(events)[0])
        original = self.tmp / "original"
        tree.rename(original)
        tree.mkdir()
        (tree / ".git").write_bytes((original / ".git").read_bytes())
        mock.parent = self.script("await " + agent("forbidden", "a1"))
        result, = self.outputs(self.finish(self.resume_parent(events[0]["start"]["session_id"])))
        self.assert_failure(result)
        self.assertIn("WorktreeChanged", result["error"])
        self.assertFalse(mock.observed("child:forbidden"))
        self.assertFalse(mock.errors, mock.errors)

    def test_worktree_rejects_invalid_or_conflicting_targets_before_registration(self):
        tree = self.checkout()
        self.git("init", "-q", "../foreign")
        (tree / "src").mkdir()
        target = {"use": str(tree)}
        calls = [agent("forbidden", worktree={"use": path}) for path in
                 ("", ".", "../missing", "../foreign", "../feature tree/src")]
        calls += [agent("forbidden", worktree=target, fork=True),
                  agent("forbidden", "a1", worktree=target), agent("forbidden", worktree=None)]
        mock = self.mock(self.script("await Promise.all([" + ",".join(map(settled, calls)) + "])",
                                     "await " + agent("new")))
        invalid, fresh = self.outputs(self.finish(self.start()))
        for result in invalid:
            self.assertFalse(result["resolved"], result)
        self.assert_result(fresh)
        self.assertNotIn("worktree", fresh)
        self.assertFalse(mock.observed("child:forbidden"))
        self.assertFalse(mock.errors, mock.errors)

    def test_worktree_excludes_concurrent_delegation_across_parents(self):
        tree = self.checkout()
        target = {"use": str(tree)}
        mock = self.mock(self.script("await " + agent("hold", worktree=target)))
        first = self.start()
        self.assertTrue(mock.holding.wait(5), mock.errors)
        mock.parent = self.script("await " + agent("forbidden", worktree=target))
        busy, = self.outputs(self.finish(self.start()))
        self.assert_failure(busy)
        self.assertIn("WorktreeBusy", busy["error"])
        mock.release.set()
        self.assert_result(self.outputs(self.finish(first))[0])
        mock.parent = self.script("await " + agent("new", worktree=target))
        self.assert_result(self.outputs(self.finish(self.start()))[0])
        self.assertFalse(mock.observed("child:forbidden"))
        self.assertFalse(mock.errors, mock.errors)


if __name__ == "__main__":
    unittest.main(verbosity=2)
