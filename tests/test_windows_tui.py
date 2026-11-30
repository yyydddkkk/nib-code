"""Drive nib through Windows ConPTY; no real provider or credentials are used."""

import base64
import ctypes
from ctypes import wintypes
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
from queue import Empty, Queue
import select
import signal
import struct
import sys
import tempfile
from threading import Thread
import time

import pyte
from winpty import Backend, PtyProcess


class Model(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        prompt = next(m['content'] for m in reversed(request['messages']) if m['role'] == 'user')
        if request.get('tools'):
            self.server.prompts.put(prompt)
            self.server.turns += 1
            answer = f'mock-answer-{self.server.turns}'
        else:
            answer = 'No reply'  # Draft prediction is not a submitted Turn.
        choice = {'index': 0, 'delta': {'content': answer}, 'finish_reason': 'stop'}
        body = ('data: ' + json.dumps({'choices': [choice]}) + '\n\ndata: [DONE]\n\n').encode()
        self.send_response(200)
        self.send_header('Content-Type', 'text/event-stream')
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)


class Terminal:
    def __init__(self, exe, cwd, env):
        self.process = PtyProcess.spawn([str(exe)], cwd=str(cwd), env=env, dimensions=(30, 96),
                                        backend=Backend.ConPTY)
        self.screen = pyte.Screen(96, 30)
        self.stream = pyte.Stream(self.screen)
        self.output = ''

    def pump(self):
        if select.select([self.process.fileobj], [], [], 0.1)[0]:
            try:
                text = self.process.read(16384)
            except EOFError:
                return
            self.output += text
            self.stream.feed(text)

    def wait(self, condition, label):
        end = time.monotonic() + 15
        while time.monotonic() < end:
            self.pump()
            if condition():
                return
            if not self.process.isalive():
                break
        self.fail(label)

    def fail(self, label):
        raise AssertionError((label, '\n'.join(self.screen.display), self.output[-6000:]))

    def shown(self, text):
        self.wait(lambda: any(text in row for row in self.screen.display), text)

    def send(self, text):
        self.process.write(text)

    def resize(self, rows, cols):
        self.screen.resize(rows, cols)
        self.process.setwinsize(rows, cols)

    def stop(self):
        if self.process.isalive():
            self.process.kill(signal.SIGTERM)
        self.process.close(force=True)


def set_clipboard(fmt, data):
    user32 = ctypes.WinDLL('user32', use_last_error=True)
    kernel32 = ctypes.WinDLL('kernel32', use_last_error=True)

    def api(dll, name, result, *args):
        fn = getattr(dll, name)
        fn.restype = result
        fn.argtypes = args
        return fn

    handle, dword = wintypes.HANDLE, wintypes.DWORD
    create_window = api(user32, 'CreateWindowExW', handle, dword, wintypes.LPCWSTR, wintypes.LPCWSTR,
                        dword, *([ctypes.c_int] * 4), handle, handle, handle, ctypes.c_void_p)
    destroy_window = api(user32, 'DestroyWindow', wintypes.BOOL, handle)
    open_clipboard = api(user32, 'OpenClipboard', wintypes.BOOL, handle)
    set_data = api(user32, 'SetClipboardData', handle, wintypes.UINT, handle)
    register = api(user32, 'RegisterClipboardFormatW', wintypes.UINT, wintypes.LPCWSTR)
    alloc = api(kernel32, 'GlobalAlloc', handle, wintypes.UINT, ctypes.c_size_t)
    lock = api(kernel32, 'GlobalLock', ctypes.c_void_p, handle)
    unlock = api(kernel32, 'GlobalUnlock', wintypes.BOOL, handle)
    free = api(kernel32, 'GlobalFree', handle, handle)

    owner = create_window(0, 'STATIC', 'nib clipboard test', 0, 0, 0, 0, 0, None, None, None, None)
    assert owner, ctypes.WinError(ctypes.get_last_error())
    try:
        until = time.monotonic() + 5
        while not open_clipboard(owner):
            if time.monotonic() >= until:
                raise ctypes.WinError(ctypes.get_last_error())
            time.sleep(0.05)
        try:
            assert user32.EmptyClipboard()
            if fmt is None:
                return
            if isinstance(fmt, str):
                fmt = register(fmt)
                assert fmt
            memory = alloc(0x42, len(data))  # GMEM_MOVEABLE | GMEM_ZEROINIT
            assert memory
            try:
                ptr = lock(memory)
                assert ptr
                ctypes.memmove(ptr, data, len(data))
                unlock(memory)
                assert set_data(fmt, memory)
                memory = None  # Windows owns it after SetClipboardData succeeds.
            finally:
                if memory:
                    free(memory)
        finally:
            assert user32.CloseClipboard()
    finally:
        destroy_window(owner)


def exercise_clipboard(t, prompts):
    png = base64.b64decode('iVBORw0KGgoAAAANSUhEUgAAAAIAAAADCAIAAAA2iEnWAAAAEElEQVR4nGP4z8AARAwoFABE0AX7pM/egAAAAABJRU5ErkJggg==')
    dib = struct.pack('<IiiHHIIiiII', 40, 2, 3, 1, 24, 0, 24, 0, 0, 0, 0)
    dib += b'\x00\x00\xff\x00\xff\x00\x00\x00' * 3

    try:
        set_clipboard(None, b'')
        t.send('\x19')
        t.shown('No image in clipboard')
        for turn, (fmt, data, key) in enumerate((('PNG', png, '\x19'), (8, dib, '\x1b[200~\x1b[201~')), 4):
            set_clipboard(fmt, data)
            draft = f'clipboard-{turn} [Image #1]'
            t.send(f'clipboard-{turn} ' + key)
            t.shown(draft)
            t.send('\r')
            content = prompts.get(timeout=10)
            assert content[0]['text'] == draft, content
            part = content[1]
            assert part['type'] == 'image_url', part
            prefix, encoded = part['image_url']['url'].split(',', 1)
            actual = base64.b64decode(encoded)
            assert prefix == 'data:image/png;base64' and actual.startswith(b'\x89PNG\r\n\x1a\n')
            assert struct.unpack_from('>II', actual, 16) == (2, 3)
            if fmt == 'PNG':
                assert actual.startswith(png)
            t.shown(f'mock-answer-{turn}')
    finally:
        set_clipboard(None, b'')
    print('Windows TUI: PNG and DIB clipboard images attached and sent', flush=True)


def exercise(t, prompts, clipboard):
    def submitted(expected):
        actual = prompts.get(timeout=10)
        assert actual == expected, (expected, actual)

    t.shown('mock-windows-model')
    t.send('typing-xyz\x7f\x1b[DQ')
    t.shown('typing-xQy')
    t.send('\r')
    submitted('typing-xQy')
    t.shown('mock-answer-1')
    print('Windows TUI: typing, Backspace, Left and Enter passed', flush=True)

    t.send('\x1b[200~paste-first 中文\r\npaste-second\x1b[201~')
    t.shown('paste-first 中文')
    t.shown('paste-second')
    try:
        raise AssertionError(('paste submitted before Enter', prompts.get(timeout=0.5)))
    except Empty:
        pass
    t.send('\r')
    submitted('paste-first 中文\npaste-second')
    t.shown('mock-answer-2')
    print('Windows TUI: Unicode multiline paste stayed in the editor until Enter', flush=True)

    draft = 'resize-start-' + 'a' * 43 + '-resize-end'
    t.send(draft)
    t.shown(draft)
    t.resize(18, 44)
    t.wait(lambda: any('resize-start' in row for row in t.screen.display) and
           any('resize-end' in row and 'resize-start' not in row for row in t.screen.display),
           'draft reflow after shrink')
    t.send('X')
    t.shown('resize-endX')
    t.resize(30, 96)
    t.shown(draft + 'X')
    t.send('\r')
    submitted(draft + 'X')
    t.shown('mock-answer-3')
    print('Windows TUI: shrink, edit, grow and submit passed', flush=True)

    if clipboard:
        exercise_clipboard(t, prompts)

    t.send('\x03')
    t.shown('press ctrl+c again to quit')
    t.send('\x03')
    t.wait(lambda: not t.process.isalive(), 'clean exit')
    assert t.process.exitstatus == 0, t.process.exitstatus
    assert '\x1b[?1049l' in t.output, repr(t.output[-300:])
    print('Windows TUI: exited and left the alternate screen', flush=True)


def main(exe, clipboard):
    env = {k: v for k, v in os.environ.items() if not k.upper().startswith(
        ('NIB_', 'OPENAI_', 'DEEPSEEK_', 'CODEX_'))}
    with tempfile.TemporaryDirectory(prefix='nib tui 测试 ') as directory, \
            ThreadingHTTPServer(('127.0.0.1', 0), Model) as server:
        cwd = Path(directory)
        env.update(NIB_PROVIDER='chat_completions', NIB_API_KEY='mock', NIB_MODEL='mock-windows-model',
                   NIB_CONTEXT_WINDOW='128000', NIB_HOME=str(cwd / 'home'), CODEX_HOME=str(cwd / 'codex'),
                   NIB_BASE_URL=f'http://127.0.0.1:{server.server_port}', TERM='xterm-256color')
        if clipboard:
            home = cwd / 'home'
            home.mkdir()
            (home / 'config.toml').write_text(
                '[providers.site]\nprotocol = "chat_completions"\n'
                f'base_url = "{env["NIB_BASE_URL"]}"\n'
                'model = "mock-windows-model"\ncontext_window = 128000\nvision = true\n',
                encoding='utf-8',
            )
            env['NIB_PROVIDER'] = 'site'
        server.prompts = Queue()
        server.turns = 0
        thread = Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            terminal = Terminal(exe, cwd, env)
            try:
                exercise(terminal, server.prompts, clipboard)
            finally:
                terminal.stop()
        finally:
            server.shutdown()
            thread.join()


if __name__ == '__main__':
    main(Path(sys.argv[1]).resolve(strict=True), '--clipboard' in sys.argv[2:])
