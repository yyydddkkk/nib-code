"""CLI argument errors and one-line terminal input."""
import json
import os
from pathlib import Path
import select
import signal
import subprocess
import sys
import tempfile
import time
import unittest

from mock_providers import Mock

BIN = Path(__file__).resolve().parents[1] / "zig-out/bin/nib"


class CliTests(unittest.TestCase):
    def test_help_without_configuration(self):
        with tempfile.TemporaryDirectory() as directory:
            env = dict(os.environ, NIB_PROVIDER="invalid", NIB_HOME=directory)
            for args in (["--help"], ["-h"], ["ask", "--help"]):
                result = subprocess.run([str(BIN), *args], env=env, capture_output=True, text=True, timeout=5)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn("Usage:", result.stdout)
                self.assertIn("Ctrl+O", result.stdout)
                self.assertEqual(result.stderr, "")
            for args in (["--x"], ["ask", "--x"], ["ask", "prompt", "--x"]):
                result = subprocess.run([str(BIN), *args], env=env, capture_output=True, text=True, timeout=5)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(result.stderr, "nib: Unknown option: --x · run nib --help\n")

    def test_machine_error_code_stays_stable(self):
        result = subprocess.run([str(BIN), "ask", "--json"], capture_output=True, text=True, timeout=5)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(json.loads(result.stdout)["error"]["message"], "MissingPrompt")
        self.assertEqual(result.stderr, "")

    def test_missing_prompt_with_nonterminal_input(self):
        result = subprocess.run([str(BIN), "ask"], input="ignored\n", capture_output=True, text=True, timeout=5)
        self.assertEqual(result.returncode, 1)
        self.assertEqual(result.stdout, "")
        self.assertIn("Missing prompt", result.stderr)

    @unittest.skipUnless(os.name == "posix", "requires byte-valued argv and a PTY")
    def test_invalid_prompt_utf8(self):
        with tempfile.TemporaryDirectory() as directory:
            env = dict(os.environ, NIB_PROVIDER="invalid", NIB_HOME=directory)
            for args, stdin in [([b"bad\xff"], b""), ([b"-"], b"bad\xff")]:
                with self.subTest(args=args):
                    result = subprocess.run([str(BIN), "ask", *args], env=env, input=stdin, capture_output=True, timeout=5)
                    self.assertEqual(result.returncode, 1)
                    self.assertEqual(result.stdout, b"")
                    self.assertEqual(result.stderr, b"nib: Prompt is not valid UTF-8\n")
            with TerminalAsk(directory, env) as term:
                term.until(b"nib > ")
                term.send(b"bad\xff\n")
                self.assertEqual(term.finish(1), b"")
                self.assertIn(b"nib: Prompt is not valid UTF-8", term.screen)

    @unittest.skipUnless(sys.platform.startswith("linux") or sys.platform == "darwin", "requires IUTF8")
    def test_terminal_utf8_erase_and_restore(self):
        import termios

        iutf8 = getattr(termios, "IUTF8", 0x4000)
        with tempfile.TemporaryDirectory() as directory:
            mock = Mock("responses", custom_run=True)
            self.addCleanup(mock.close)
            env = {k: v for k, v in os.environ.items() if not k.startswith(("NIB_", "OPENAI_"))}
            env.update(HOME=directory, NIB_HOME=directory, NIB_PROVIDER="openai", NIB_MODEL="gpt-6.2-sol",
                       OPENAI_API_KEY=mock.key, NIB_BASE_URL=mock.url, TERM="dumb")
            for sig in (None, signal.SIGINT, signal.SIGTERM):
                with self.subTest(sig=sig), TerminalAsk(directory, env, clear_iflag=iutf8) as term:
                    term.until(b"nib > ")
                    self.assertTrue(termios.tcgetattr(term.master)[0] & iutf8)
                    if sig is None:
                        term.send("中文错".encode() + b"\x7f" + "测试 again\n".encode())
                        self.assertIn(b"mock answer", term.finish(0))
                    else:
                        term.child.send_signal(sig)
                        self.assertEqual(term.finish(-sig), b"")
                    self.assertEqual(termios.tcgetattr(term.master), term.initial_attrs)
            self.assertFalse(mock.errors, mock.errors)
            self.assertEqual(len(mock.requests), 1)
            users = [m["content"] for m in mock.requests[0][2]["input"] if m["role"] == "user"]
            self.assertEqual(users, ["中文测试 again"])

    @unittest.skipUnless(os.name == "posix", "requires a PTY")
    def test_terminal_prompt(self):
        with tempfile.TemporaryDirectory() as directory:
            env = dict(os.environ, NIB_PROVIDER="invalid", NIB_HOME=directory)
            for text, status in [(b" \n", 0), (b"\x04", 0), (b"a request\n", 1)]:
                with self.subTest(text=text):
                    with TerminalAsk(directory, env) as term:
                        term.until(b"nib > ")
                        term.send(text)
                        stdout = term.finish(status)
                        self.assertEqual(stdout, b"")
                        self.assertEqual(b"nib:" in term.screen, status != 0)
                        self.assertNotIn(b"\x1b[2K", term.screen)

    @unittest.skipUnless(os.name == "posix", "requires a PTY")
    def test_terminal_ask_status_and_final_answer(self):
        with tempfile.TemporaryDirectory() as directory:
            mock = Mock("chat_completions")
            self.addCleanup(mock.close)

            def serve(h, body):
                def event(delta, reason=None):
                    response = {"choices": [{"delta": delta, "finish_reason": reason}]}
                    h.wfile.write(("data: " + json.dumps(response) + "\n\n").encode())
                    h.wfile.flush()

                h.send_response(200)
                h.send_header("Content-Type", "text/event-stream")
                h.end_headers()
                if any(m.get("role") == "tool" for m in body["messages"]):
                    event({"content": "Final answer.\n"}, "stop")
                else:
                    time.sleep(0.6)
                    event({"content": "intermediate model text"})
                    code = 'console.log((await tools.bash({command: "sleep 4 && echo hidden output"})).output);'
                    event({"tool_calls": [{"index": 0, "id": "call_1", "function": {
                        "name": "run", "arguments": json.dumps({"code": code}),
                    }}]}, "tool_calls")
                h.wfile.write(b"data: [DONE]\n\n")

            mock.serve = serve
            prefixes = ("NIB_", "DEEPSEEK_")
            env = {k: v for k, v in os.environ.items() if not k.startswith(prefixes)}
            env.update(HOME=directory, NIB_HOME=str(Path(directory) / "nib"), NIB_PROVIDER="deepseek",
                       DEEPSEEK_API_KEY=mock.key, NIB_BASE_URL=mock.url, TERM="xterm-256color")
            with TerminalAsk(directory, env) as term:
                term.until(b"nib > ")
                term.send(b"count it once\n")
                term.until(b"Waiting for model")
                term.until(b"Running script")
                term.until(b"Running command")
                self.assertEqual(term.finish(0), b"Final answer.\n")
                self.assertTrue(term.screen.endswith(b"\r\x1b[2K"), term.screen)
                self.assertNotIn(b"intermediate model text", term.screen)
                self.assertNotIn(b"hidden output", term.screen)
                self.assertNotIn(b"turn:", term.screen)
            self.assertFalse(mock.errors, mock.errors)
            self.assertEqual(len(mock.requests), 2)
            users = [m["content"] for m in mock.requests[0][2]["messages"] if m["role"] == "user"]
            self.assertEqual(users, ["count it once"])

            with TerminalAsk(directory, env) as term:
                term.until(b"nib > ")
                term.send(b"cancel me\n")
                term.until(b"Running script")
                term.child.send_signal(signal.SIGINT)
                self.assertEqual(term.finish(1), b"")
                self.assertIn(b"\r\x1b[2Knib:", term.screen)


class TerminalAsk:
    def __init__(self, cwd, env, clear_iflag=0):
        import errno
        import pty
        import termios

        self.eio = errno.EIO
        self.master, slave = pty.openpty()
        try:
            if clear_iflag:
                self.initial_attrs = termios.tcgetattr(slave)
                self.initial_attrs[0] &= ~clear_iflag
                self.initial_attrs[6][termios.VERASE] = b"\x7f"
                termios.tcsetattr(slave, termios.TCSANOW, self.initial_attrs)
            self.child = subprocess.Popen([str(BIN), "ask"], cwd=cwd, env=env, stdin=slave,
                                          stderr=slave, stdout=subprocess.PIPE)
        finally:
            os.close(slave)
        self.screen = bytearray()
        self.eof = False

    def __enter__(self):
        return self

    def __exit__(self, *_):
        if self.child.poll() is None:
            self.child.kill()
        self.child.communicate(timeout=5)
        os.close(self.master)

    def send(self, text):
        os.write(self.master, text)

    def until(self, text):
        deadline = time.monotonic() + 12
        while not self.eof and (text is None or text not in self.screen):
            if not select.select([self.master], [], [], max(0, deadline - time.monotonic()))[0]:
                break
            try:
                chunk = os.read(self.master, 8192)
            except OSError as err:
                if err.errno != self.eio:
                    raise
                chunk = b""
            self.eof = not chunk
            self.screen.extend(chunk)
        assert self.eof if text is None else text in self.screen, self.screen

    def finish(self, code):
        self.until(None)
        stdout, _ = self.child.communicate(timeout=5)
        assert self.child.returncode == code, (self.child.returncode, self.screen)
        return stdout


if __name__ == "__main__":
    unittest.main()
