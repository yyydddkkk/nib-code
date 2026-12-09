"""Mouse selection, scrolling and user cards through a PTY. Run after zig build."""
import base64
import contextlib
import fcntl
import signal
import struct
import termios
import os
from pathlib import Path
import re
import shlex
import shutil
import test_interjections
import tempfile
from unittest.mock import patch

from test_interjections import Terminal, Reply, fixture, finished, history, screen, wait_for


def mouse(button, col, row, release=False):
    return f"\x1b[<{button};{col + 1};{row + 1}{'m' if release else 'M'}"


def clipboard(terminal, start):
    def copied():
        output = terminal.read()[start:]
        matches = re.findall(rb"\x1b\]52;c;([A-Za-z0-9+/=]*)\x1b\\", output)
        return base64.b64decode(matches[-1]).decode() if matches else None
    return wait_for(copied, "OSC 52 clipboard")


@contextlib.contextmanager
def terminal_fixture(tmp, reply, environment=None):
    env = {key: value for key, value in os.environ.items()
           if key not in ("DISPLAY", "WAYLAND_DISPLAY")}
    with patch.dict(os.environ, env, clear=True):
        with fixture(tmp, [reply], environment=environment) as (terminal, home, _):
            terminal.send("mouse test\r")
            wait_for(lambda: finished(home, reply.text), "committed reply")
            terminal.until(b"line-079")
            yield terminal


def test_history_ignores_incomplete_record(tmp):
    sessions = tmp / "sessions"
    sessions.mkdir(parents=True)
    path = sessions / ("a" * 32 + ".jsonl")
    complete = b'{"from":0,"messages":[{"content":"done"}]}\n'
    path.write_bytes(complete + b'{"from":1,"messages":[{"content":"partial')
    assert history(tmp) == [{"content": "done"}]
    path.write_bytes(complete + b'{"from":1,"messages":[{"content":"next"}]}\n')
    assert history(tmp) == [{"content": "done"}, {"content": "next"}]


def test_left_drag_does_not_copy(tmp):
    reply = Reply("\n".join(f"- line-{i:03}" for i in range(80)))
    with terminal_fixture(tmp, reply) as terminal:
        start = len(terminal.read())
        terminal.send(mouse(0, 1, 20) + mouse(32, 8, 20) + mouse(0, 8, 20, release=True)
                      + "after selection")
        assert b"\x1b]52;c;" not in terminal.wait_frame("after selection")[start:]


def test_cross_screen_selection(tmp):
    reply = Reply("\n".join(f"- line-{i:03}" for i in range(80)))
    with terminal_fixture(tmp, reply) as terminal:
        for reverse in (True, False):
            if not reverse:
                terminal.send(mouse(64, 1, 1) * 10)
            start = len(terminal.read())
            terminal.send(mouse(0, 1, 20 if reverse else 1)
                          + mouse(64 if reverse else 65, 1, 10) * 8
                          + mouse(32, 8, 1 if reverse else 24)
                          + mouse(0, 8, 1 if reverse else 24, release=True)
                          + mouse(0, 8, 1 if reverse else 24)
                          + mouse(0, 8, 1 if reverse else 24, release=True))
            copied = clipboard(terminal, start)
            lines = re.findall(r"line-(\d{3})", copied)
            numbers = list(map(int, lines))
            assert len(numbers) > 32, copied
            assert numbers == list(range(numbers[0], numbers[-1] + 1)), copied
            assert "history" not in copied and "Message nib" not in copied, copied
            assert terminal.child.poll() is None


def test_scrollbar_drag(tmp):
    reply = Reply("\n".join(f"- line-{i:03}" for i in range(80)))
    with terminal_fixture(tmp, reply) as terminal:
        def view():
            return screen(terminal.read(), 120, 32)

        def thumb():
            return [i for i, row in enumerate(view()) if row.endswith('▐')]

        terminal.wait_turn('line-079')
        wait_for(lambda: thumb() and any('line-079' in row for row in view()), 'bottom thumb')
        rows = thumb()
        assert 1 <= len(rows) <= 3
        terminal.send(mouse(0, 119, rows[0]) + mouse(32, 119, 0) + mouse(0, 119, 0, release=True))
        wait_for(lambda: thumb() and thumb()[0] == 0 and any('mouse test' in row for row in view()), 'drag to top')
        terminal.send(mouse(0, 119, 0) + mouse(32, 118, 14))
        wait_for(lambda: thumb() and thumb()[0] == 14, 'drag to middle outside margin')
        terminal.send(mouse(32, 118, 31) + mouse(0, 118, 31, release=True))
        wait_for(lambda: any('line-079' in row for row in view()), 'drag to bottom')
        assert terminal.child.poll() is None


def test_background_report_and_user_card(tmp):
    reply = Reply("\n".join(f"- line-{i:03}" for i in range(80)))
    with terminal_fixture(tmp, reply, {"TERM_PROGRAM": "xterm", "NO_COLOR": ""}) as terminal:
        terminal.send(mouse(64, 1, 1) * 40)
        def card():
            lines = screen(terminal.read(), 120, 32)
            if not lines[0].endswith("▐"):
                return None
            card_rows = [row.removesuffix("▐").rstrip() for row in lines[:3]]
            return card_rows if card_rows[1] == " ▎ mouse test" else None

        assert wait_for(card, "three-row user card") == [" ▎", " ▎ mouse test", " ▎"]
        for color in ("0000/0000/0000", "ffff/ffff/ffff"):
            start = len(terminal.read())
            terminal.send(f"\x1b]11;rgb:{color}\x1b\\")
            wait_for(lambda: len(terminal.read()) > start, "theme redraw")
            assert terminal.child.poll() is None
        start = len(terminal.read())
        terminal.send(mouse(0, 3, 1) + mouse(32, 12, 1) + mouse(0, 12, 1, release=True)
                      + mouse(2, 12, 1) + mouse(2, 12, 1, release=True)
                      + mouse(0, 12, 1) + mouse(0, 12, 1, release=True))
        copied = clipboard(terminal, start)
        assert copied == "mouse test", repr(copied)
        start = len(terminal.read())
        terminal.send(mouse(0, 3, 0) + mouse(32, 12, 2) + mouse(0, 12, 2, release=True)
                      + mouse(0, 12, 2) + mouse(0, 12, 2, release=True))
        copied = clipboard(terminal, start)
        assert copied == " ▎ mouse test", repr(copied)


def test_apple_terminal_uses_default_background(tmp):
    reply = Reply('answer marker\n\n```zig\nconst text = "code marker";\n```')
    env = {"TERM_PROGRAM": "Apple_Terminal", "COLORTERM": "truecolor", "NO_COLOR": ""}
    with fixture(tmp, [reply], environment=env) as (terminal, _, __):
        terminal.send("\x1b]11;rgb:0000/0000/0000\x1b\\\x1b[?997;1n")
        terminal.send("prompt marker\r")
        terminal.wait_turn("answer marker")
        output = terminal.wait_frame("code marker")
        assert any("prompt marker" in row for row in screen(output, 120, 32))
        assert b"\x1b[36m" in output
        assert not re.search(rb"\x1b\[48[:;]2[:;]", output), output

        terminal.send("/he")
        output = terminal.wait_frame("/help")
        assert b"\x1b[7m" in output, output
        assert not re.search(rb"\x1b\[48[:;]2[:;]", output), output


def test_apple_terminal_wide_text_survives_width_probe(tmp):
    reply = Reply("Answer 中文回复 end\n\n纯中文的一行。")
    env = {"TERM_PROGRAM": "Apple_Terminal"}
    # The shifted cursor report looks like OSC 66 support; Terminal.app drops its payload.
    with fixture(tmp, [reply], environment=env, startup_reply="\x1b[1;2R\x1b[?1;2c") as (terminal, _, __):
        terminal.send("Prompt 中文输入 end\r")
        terminal.wait_turn("Answer")
        output = terminal.read()
        assert b"\x1b]66;w=2;" not in output, "Wide text must not be wrapped in OSC 66"
        lines = "\n".join(screen(output, 120, 32))
        for text in ("Prompt 中文输入 end", "Answer 中文回复 end", "纯中文的一行。"):
            assert text in lines, lines


def test_click_and_ctrl_o_open_single_runs(tmp):
    replies = [Reply("first", code="/* script-one */ await tools.bash({command: 'echo out-one'}); 'ret-one'"), Reply("first-done"),
               Reply("second", code="/* script-two */ await tools.bash({command: 'echo out-two'}); 'ret-two'"), Reply("second-done")]
    with fixture(tmp, replies) as (terminal, home, _):
        for prompt, text in (("one", "first-done"), ("two", "second-done")):
            terminal.send(prompt + "\r")
            terminal.wait_turn(text)

        def view():
            return "\n".join(screen(terminal.read(), 120, 32))

        def click(text):
            row = next(i for i, line in enumerate(view().splitlines()) if text in line)
            terminal.send(mouse(0, 10, row) + mouse(0, 10, row, release=True))

        def output(text):
            return any(line.strip() == text for line in view().splitlines())

        assert "Details" not in view() and "Script" not in view()
        click("echo out-one")
        wait_for(lambda: output("out-one"), "first bash output opened")
        assert not output("out-two")
        click("echo out-two")
        wait_for(lambda: output("out-two"), "second bash output opened")
        assert output("out-one")
        click("echo out-one")
        wait_for(lambda: not output("out-one"), "first command closed independently")
        assert output("out-two")
        terminal.send("\x0f")
        wait_for(lambda: "Result ·" in view(), "latest Run details opened by Ctrl+O")
        click("Script")
        wait_for(lambda: "script-two" in view(), "latest Script opened separately")
        terminal.send("\x0f")
        wait_for(lambda: "script-two" not in view(), "latest Run details closed")
        assert terminal.child.poll() is None


def test_long_bash_heading_sticks_and_collapses(tmp):
    reply = Reply(code="await tools.bash({command: 'seq 100 179'})")
    with fixture(tmp, [reply, Reply('done reading')]) as (terminal, _, __):
        terminal.send("long output\r")
        terminal.wait_turn("done reading")

        def view():
            return screen(terminal.read(), 120, 32)

        row = next(i for i, line in enumerate(view()) if 'seq 100 179' in line)
        terminal.send(mouse(0, 10, row) + mouse(0, 10, row, release=True))
        wait_for(lambda: any('Show full output' in line for line in view()), "output preview opened")
        assert any(line.strip(' ▐') == '100' for line in view()), view()
        assert any(line.strip(' ▐') == '179' for line in view()), view()
        assert not any(line.strip(' ▐') == '130' for line in view()), view()
        row = next(i for i, line in enumerate(view()) if 'Show full output' in line)
        terminal.send(mouse(0, 10, row) + mouse(0, 10, row, release=True))
        terminal.send(mouse(65, 1, 10) * 8)
        wait_for(lambda: 'seq 100 179' in view()[0] and any('130' in line for line in view()), "sticky command heading")
        terminal.send(mouse(65, 1, 10) * 5)
        wait_for(lambda: 'seq 100 179' in view()[0] and any('145' in line for line in view()), "heading remains while output scrolls")
        terminal.send(mouse(0, 10, 0) + mouse(0, 10, 0, release=True))
        wait_for(lambda: not any(line.strip(' ▐') == '145' for line in view()) and any('done reading' in line for line in view()), "sticky heading collapses output")
        assert sum('seq 100 179' in line for line in view()) == 1


def test_edit_run_shows_only_diff(tmp):
    code = ('/* edit-script-marker */ console.log(await tools.edit('
            '{path: "sample.txt", old_text: "before-edit", new_text: "after-edit"}));')
    replies = [Reply("editing", code=code), Reply("edit-done")]
    with fixture(tmp, replies) as (terminal, home, _):
        (tmp / "sample.txt").write_text("before-edit\n")
        terminal.send("edit the file\r")
        terminal.wait_turn("edit-done")

        def view():
            return "\n".join(screen(terminal.read(), 120, 32))

        shown = view()
        assert "sample.txt" in shown and "Changes" not in shown and "file changed" not in shown, shown
        assert "after-edit" not in shown and "before-edit" not in shown, shown
        row = next(i for i, line in enumerate(shown.split("\n")) if "sample.txt" in line)
        terminal.send(mouse(0, 10, row) + mouse(0, 10, row, release=True))
        wait_for(lambda: "after-edit" in view(), "edit diff opened")
        for simple in (False, True):
            if simple:
                terminal.send("\x13")
                wait_for(lambda: "context " not in view(), "simple mode")
            shown = view()
            assert "before-edit" in shown and "after-edit" in shown, shown
            assert "Result" not in shown and "Script" not in shown, shown
            assert "replaced" not in shown and "edit-script-marker" not in shown, shown
        assert (tmp / "sample.txt").read_text() == "after-edit\n"
        run = next(message for message in history(home) if message["role"] == "tool")
        assert run["run_changed_files"] == 1, run


def test_mixed_run_orders_edit_and_bash(tmp):
    code = ('await tools.read({path:"sample.txt"}); await tools.grep({pattern:"before",path:"."});'
            'await tools.edit({path:"sample.txt",old_text:"before",new_text:"after"});'
            'await tools.bash({command:"printf first-output"}); await tools.bash({command:"printf second-output"});')
    with fixture(tmp, [Reply("editing", code=code), Reply("mixed-done")]) as (terminal, _, __):
        (tmp / "sample.txt").write_text("before\n")
        terminal.send("edit and test\r")
        terminal.wait_turn("mixed-done")

        def view():
            return "\n".join(screen(terminal.read(), 120, 32))

        def click(text):
            row = next(i for i, line in enumerate(view().splitlines()) if text in line)
            terminal.send(mouse(0, 10, row) + mouse(0, 10, row, release=True))

        def output(text):
            return any(line.strip() == text for line in view().splitlines())

        shown = view()
        assert shown.index("read sample.txt") < shown.index("grep before") < shown.index("edit 1 file") < shown.index("sample.txt", shown.index("edit 1 file")) < shown.index("bash") < shown.index("printf first-output") < shown.index("printf second-output"), shown
        assert not any(mark in shown for mark in ("Details", "▸", "▾", "├─", "└─")), shown
        click("grep before")
        wait_for(lambda: "Result ·" in view(), "operation heading opens Run result")
        click("grep before")
        wait_for(lambda: "Result ·" not in view(), "operation heading closes Run result")
        click("printf second-output")
        wait_for(lambda: output("second-output"), "second command output")
        assert not output("first-output"), view()
        click("+1")
        wait_for(lambda: "+after" in view(), "file diff")
        assert output("second-output")
        click("printf first-output")
        wait_for(lambda: output("first-output"), "first command output")
        assert output("second-output")


def test_interleaved_edits(tmp):
    code = ('await tools.edit({path:"a.txt",old_text:"old-a",new_text:"new-a"});'
            'await tools.read({path:"b.txt"});'
            'await tools.edit({path:"./b.txt",old_text:"old-b",new_text:"new-b"});'
            'await tools.bash({command:"printf verified"});')
    with fixture(tmp, [Reply("editing", code=code), Reply("interleaved-done")]) as (terminal, _, __):
        (tmp / "a.txt").write_text("old-a\n")
        (tmp / "b.txt").write_text("old-b\n")
        terminal.send("interleaved edits\r")
        terminal.wait_turn("interleaved-done")

        def view():
            return "\n".join(screen(terminal.read(), 120, 32))

        shown = view()
        first = shown.index("edit 1 file")
        second = shown.index("edit 1 file", first + 1)
        assert first < shown.index("a.txt", first) < shown.index("read b.txt") < second < shown.index("b.txt", second) < shown.index("printf verified"), shown
        row = next(i for i, line in enumerate(shown.splitlines()) if "b.txt" in line and "+1" in line)
        terminal.send(mouse(0, 10, row) + mouse(0, 10, row, release=True))
        wait_for(lambda: "+new-b" in view(), "second edit diff")
        assert "+new-a" not in view(), view()


def test_interleaved_same_file_fallback(tmp):
    code = ('await tools.edit({path:"a.txt",old_text:"old",new_text:"middle"});'
            'await tools.read({path:"a.txt"});'
            'await tools.edit({path:"a.txt",old_text:"middle",new_text:"new"});'
            'await tools.bash({command:"printf verified"});')
    with fixture(tmp, [Reply("editing", code=code), Reply("fallback-done")]) as (terminal, _, __):
        (tmp / "a.txt").write_text("old\n")
        terminal.send("change same file twice\r")
        terminal.wait_turn("fallback-done")
        shown = "\n".join(screen(terminal.read(), 120, 32))
        assert shown.index("edit 1 file") < shown.index("a.txt") < shown.index("read a.txt") < shown.index("printf verified"), shown
        assert shown.count("+2") >= 1, shown


def test_caught_edit_failure_keeps_result_and_script(tmp):
    code = ('await tools.edit({path:"sample.txt",old_text:"before",new_text:"after"});'
            'try { await tools.edit({path:"sample.txt",old_text:"missing",new_text:"unused"}); }'
            'catch (e) { console.log("caught-edit-error", e.message); }')
    with fixture(tmp, [Reply("editing", code=code), Reply("caught-edit-done")]) as (terminal, _, __):
        (tmp / "sample.txt").write_text("before\n")
        terminal.send("edit the file\r")
        terminal.wait_turn("caught-edit-done")
        def view():
            return "\n".join(screen(terminal.read(), 120, 32))
        wait_for(lambda: "sample.txt" in view() and "caught-edit-error" in view(), "caught edit details visible")
        shown = view()
        assert "Result" in shown and "Script" in shown and "caught-edit-error" in shown, shown


def test_reload(tmp):
    binary = tmp.with_name(tmp.name + "-nib")
    original = test_interjections.BIN
    shutil.copy2(original, binary)
    first = Reply("before reload", gated=True)
    second = Reply("after reload")
    with patch.object(test_interjections, "BIN", binary), fixture(tmp, [first, second]) as (terminal, home, _):
        pid = terminal.child.pid
        terminal.send("first question\r")
        assert first.received.wait(5)
        terminal.send("/reload\r")
        terminal.wait_frame("Turn running")
        terminal.send("\x1b")
        first.release.set()
        terminal.wait_turn(first.text)
        session = next((home / "sessions").glob("?" * 32 + ".jsonl"))
        marker = tmp / "reloaded"
        replacement = binary.with_suffix(".new")
        replacement.write_text(f"#!/bin/sh\nprintf '%s' \"$*\" > {shlex.quote(str(marker))}\nexec {shlex.quote(str(original))} \"$@\"\n")
        replacement.chmod(0o755)
        os.replace(replacement, binary)
        start = len(terminal.read())
        terminal.send("\r")
        wait_for(marker.exists, "replacement binary invoked")
        assert marker.read_text() == "--resume " + session.stem
        def restored():
            output = terminal.read()[start:]
            return b"Ask about this project" in output and any(first.text in row for row in screen(output, 120, 32))
        wait_for(restored, "reloaded terminal frame")
        assert terminal.child.pid == pid and terminal.child.poll() is None
        terminal.send("second question\r")
        terminal.wait_turn(second.text)
        assert any(m.get("content") == first.text for m in second.messages), second.messages
        assert list((home / "sessions").glob("?" * 32 + ".jsonl")) == [session]


def test_continue_restores_bash_rows(tmp):
    replies = [Reply(code="await tools.bash({command:'echo first'}); await tools.bash({command:'exit 7'})"),
               Reply("first done"), Reply(code="await tools.bash({command:'echo second'})"), Reply("second done")]
    with fixture(tmp, replies) as (terminal, _, env):
        for prompt, answer in (("one", "first done"), ("two", "second done")):
            terminal.send(prompt + "\r")
            terminal.wait_turn(answer)
        expected = ["b1 echo first", "b2 exit 7", "b3 echo second"]
        live = screen(terminal.read(), 120, 32)
        for text in expected:
            assert any(text in row for row in live), live
        terminal.close()
        restarted = Terminal(tmp, env, args=("-c",))
        try:
            restored = screen(restarted.wait_frame("second done"), 120, 32)
            for text in expected:
                row = next(row for row in restored if text in row)
                live_row = next(row for row in live if text in row)
                assert row.rstrip(" ▐") == live_row.rstrip(" ▐"), (live, restored)
        finally:
            restarted.close()


def test_simple_mode(tmp):
    replies = [Reply("working", code="/* simple-script */ await tools.bash({command: 'echo done'}); 'done'"), Reply("simple-done"), Reply("second-done")]
    with fixture(tmp, replies) as (terminal, home, env):
        terminal.send("check\r")
        terminal.wait_turn("simple-done")

        terminal.send("again\r")
        terminal.wait_turn("second-done")
        fcntl.ioctl(terminal.master, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 160, 0, 0))
        os.kill(terminal.child.pid, signal.SIGWINCH)

        def view():
            return "\n".join(screen(terminal.read(), 160, 40))

        wait_for(lambda: "╭" + "─" * 158 + "╮" in view(), "resized normal frame")
        wait_for(lambda: "· default · context " in view(), "normal input metadata")
        terminal.send("/effort high\r")
        wait_for(lambda: any(line.startswith("╰") and "· high · context " in line for line in view().split("\n")), "updated effort on input border")
        wait_for(lambda: "effort: high" in view(), "effort confirmation below input")
        terminal.send("\x1b")
        wait_for(lambda: "· high · context " in view().split("\n")[39], "dismissed effort confirmation")
        terminal.send("\x13")
        wait_for(lambda: (home / "config.toml").exists() and 'ui = "simple"' in (home / "config.toml").read_text(), "Ctrl+S persistence")
        wait_for(lambda: "Ask about" not in view() and "tokens" not in view(), "Simple framed input")
        lines = view().split("\n")
        assert lines[37] == "╭" + "─" * 158 + "╮", view()
        assert lines[38] == "│" + " " * 158 + "│", view()
        assert lines[39] == "╰" + "─" * 158 + "╯", view()
        assert lines[:3] == [" ▎", " ▎ check", " ▎"], view()
        assert "tokens" not in view() and "mock" not in view(), view()
        row = next(i for i, line in enumerate(view().split("\n")) if "echo done" in line)
        terminal.send(mouse(0, 15, row) + mouse(0, 15, row, release=True))
        wait_for(lambda: any(line.strip() == "done" for line in view().splitlines()), "bash opens by click")
        assert "Result ·" not in view() and "Script" not in view(), view()
        terminal.send("\x0f")
        wait_for(lambda: "Result ·" in view(), "Run result opens by Ctrl+O")
        assert "simple-script" not in view(), view()
        row = next(i for i, line in enumerate(view().split("\n")) if "Script" in line)
        terminal.send(mouse(0, 5, row) + mouse(0, 5, row, release=True))
        wait_for(lambda: "simple-script" in view(), "Script opens by click")
        terminal.send("/simple\r")
        wait_for(lambda: "Ask about" in view(), "command returns to normal")
        assert "simple-script" in view(), view()
        terminal.send("\x13")
        wait_for(lambda: "Ask about" not in view(), "key returns to Simple")
        assert "simple-script" in view(), view()
        terminal.close()
        with patch.object(Terminal, "until", lambda *args, **kwargs: None):
            restarted = Terminal(tmp, env)
        try:
            restarted.until("╭".encode())
            restored = "\n".join(screen(restarted.read(), 120, 32))
            assert "╭" in restored and "Ask about" not in restored, restored
        finally:
            restarted.close()


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="nib-tui-mouse-") as directory:
        for test in (test_history_ignores_incomplete_record, test_left_drag_does_not_copy, test_cross_screen_selection,
                     test_scrollbar_drag, test_background_report_and_user_card, test_apple_terminal_uses_default_background,
                     test_apple_terminal_wide_text_survives_width_probe, test_click_and_ctrl_o_open_single_runs,
                     test_long_bash_heading_sticks_and_collapses, test_edit_run_shows_only_diff, test_mixed_run_orders_edit_and_bash, test_interleaved_edits,
                     test_interleaved_same_file_fallback, test_caught_edit_failure_keeps_result_and_script,
                     test_reload, test_continue_restores_bash_rows, test_simple_mode):
            test(Path(directory) / test.__name__)
            print(test.__name__ + ": ok")
