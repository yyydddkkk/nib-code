#!/usr/bin/env python3
"""Exercise the local --lite prototype and measure its Linux PTY footprint."""

import argparse
from contextlib import contextmanager, ExitStack
import fcntl
import os
from pathlib import Path
import pty
import select
import signal
from statistics import median
import struct
import subprocess
import sys
import tempfile
import termios
import time

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'tests'))
from mock_providers import Mock

BOOT = 'import fcntl, os, sys, termios; fcntl.ioctl(0, termios.TIOCSCTTY, 0); os.execv(sys.argv[1], sys.argv[1:])'
PROMPT = b'nib > '
KEYS = ('Rss', 'Pss', 'Anonymous')


class Terminal:
    def __init__(self, process, fd):
        self.process = process
        self.fd = fd
        self.pending = b''

    def until(self, needle, timeout=10):
        deadline = time.monotonic() + timeout
        while needle not in self.pending:
            if not select.select([self.fd], [], [], max(0, deadline - time.monotonic()))[0]:
                raise AssertionError((needle, self.pending[-2048:]))
            self.pending += os.read(self.fd, 65536)
        seen, self.pending = self.pending.split(needle, 1)
        return seen + needle

    def send(self, line):
        os.write(self.fd, line)


@contextmanager
def launch(binary, args, directory, env, cols, rows):
    master, slave = pty.openpty()
    child = None
    try:
        try:
            fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack('HHHH', rows, cols, 0, 0))
            if '--lite' in args:
                attrs = termios.tcgetattr(slave)
                attrs[0] &= ~getattr(termios, 'IUTF8', 0x4000)
                attrs[6][termios.VERASE] = b'\x7f'
                termios.tcsetattr(slave, termios.TCSANOW, attrs)
            child = subprocess.Popen([sys.executable, '-c', BOOT, str(binary), *args], cwd=directory, env=env,
                                     stdin=slave, stdout=slave, stderr=slave, start_new_session=True)
        finally:
            os.close(slave)
        yield Terminal(child, master)
    finally:
        if child is not None:
            if child.poll() is None:
                os.killpg(child.pid, signal.SIGKILL)
            child.wait()
        os.close(master)


def memory(pid):
    fields = {}
    for line in Path(f'/proc/{pid}/smaps_rollup').read_text().splitlines()[1:]:
        key, _, value = line.partition(':')
        if key in KEYS:
            fields[key] = int(value.split()[0])
    return tuple(fields[key] for key in KEYS)


def children(pid):
    return [int(value) for value in Path(f'/proc/{pid}/task/{pid}/children').read_text().split()]


def await_request(mock, count):
    deadline = time.monotonic() + 5
    while len(mock.requests) < count:
        assert time.monotonic() < deadline, mock.errors
        time.sleep(0.01)


def trial(binary, cols, rows, tui_binary, *, check_timing=True):
    with tempfile.TemporaryDirectory() as directory:
        env = {'HOME': directory, 'NIB_HOME': directory + '/nib', 'TERM': 'xterm-256color', 'LANG': 'C.UTF-8', 'PATH': '/usr/bin:/bin'}
        result = {}
        with launch(tui_binary, [], directory, env, cols, rows) as term:
            term.until(b'/provider to sign in')
            time.sleep(1)
            result['tui_signed_out'] = memory(term.process.pid)
        with launch(binary, ['--lite'], directory, env, cols, rows) as term:
            term.until(PROMPT)
            time.sleep(1)
            result['lite_signed_out'] = memory(term.process.pid)
            assert not children(term.process.pid)
            term.send(b'/status\n')
            assert b'Sign-in required' in term.until(PROMPT)
            term.send(b'no configured provider\n')
            assert b'No provider' in term.until(PROMPT)
            term.send(b'\x04')
            assert term.process.wait(timeout=5) == 0
            flags = termios.tcgetattr(term.fd)[3]
            assert flags & termios.ICANON and flags & termios.ECHO
        with launch(binary, ['--lite'], directory, env, cols, rows) as term:
            term.until(PROMPT)
            term.send(b'\x03')
            assert term.process.wait(timeout=5) == -signal.SIGINT
            flags = termios.tcgetattr(term.fd)[3]
            assert flags & termios.ICANON and flags & termios.ECHO

        env['NIB_HOME'] = directory + '/signed-in-nib'
        mock = Mock('responses', custom_run=True, code='await tools.sleep(1200); await tools.write({path:"proof.txt",content:"initial"}); console.log("lite tool output");')
        serve = mock.serve

        def delay_first_request(handler, body):
            if len(mock.requests) == 1:
                time.sleep(0.60)
            return serve(handler, body)

        mock.serve = delay_first_request
        try:
            env.update(NIB_PROVIDER='openai', OPENAI_API_KEY=mock.key, NIB_MODEL='gpt-6.2-sol', NIB_BASE_URL=mock.url)
            home = Path(env['NIB_HOME'])
            home.mkdir()
            settings = home / 'config.toml'
            settings.write_text('effort = "medium"\n')
            with launch(binary, ['--lite'], directory, env, cols, rows) as term:
                term.until(PROMPT)
                pid = term.process.pid
                time.sleep(1)
                result['lite_before_turn'] = memory(pid)
                term.send(b'/help\n')
                help_text = term.until(PROMPT)
                assert all(k in help_text for k in (b'/help', b'/status', b'/run N', b'/quit')), help_text
                term.send(b'/status\n')
                status = term.until(PROMPT)
                assert all(k in status for k in (b'Provider: openai', b'Model: gpt-6.2-sol', b'Effort: medium', b'Fast: not supported')), status
                assert not mock.requests and not (home / 'sessions').exists() and not children(pid)
                flags = termios.tcgetattr(term.fd)[3]
                assert not flags & (termios.ICANON | termios.ECHO)
                redraw = b'\r\x1b[6C\x1b[K'
                term.send('聂 馕'.encode())
                term.until(redraw + '聂 馕'.encode())
                term.send(b'\x7f\x7f\x7f' + '你坏'.encode() + b'\x7f' + '好\n'.encode())
                shown = term.until(b'Running script...')
                assert redraw + redraw + '你'.encode() in shown, shown
                assert redraw + '你好'.encode() in shown and b'Waiting for model... \xc2\xb7 ' in shown, shown
                banner = 'openai · gpt-6.2-sol · effort medium'.encode()
                assert shown.count(banner) == 1 and shown.index(banner) < shown.index(b'Waiting for model...'), shown
                time.sleep(0.15)
                (worker,) = children(pid)
                result['lite_during_turn'] = tuple(sum(pair) for pair in zip(memory(pid), memory(worker)))
                shown = term.until(b'mock answer')
                if check_timing:
                    assert b'Running script... \xc2\xb7 1s' in shown, shown
                assert b'\r\x1b[2KRun 1' in shown, shown
                assert b'Run 1' in shown and b'write' in shown and b'lite tool output' not in shown, shown
                assert b'\r\n\r\nnib > ' in term.until(PROMPT)
                assert not children(pid)
                result['lite_after_turn'] = memory(pid)
                proof = Path(directory) / 'proof.txt'
                assert proof.read_text() == 'initial'
                proof.write_text('do not rerun')
                requests = len(mock.requests)
                term.send(b'/run 1\n')
                assert b'lite tool output' in term.until(PROMPT)
                term.send(b'/run 999\n')
                assert b'No such Run' in term.until(PROMPT)
                assert len(mock.requests) == requests and proof.read_text() == 'do not rerun'
                term.send(b'second request\n')
                quick = term.until(b'mock answer')
                assert banner not in quick, quick
                term.until(PROMPT)
                settings.write_text('effort = "high"\n')
                term.send(b'/status\n')
                assert b'Effort: high' in term.until(PROMPT)
                term.send(b'changed effort request\n')
                changed = term.until(b'mock answer')
                new_banner = 'openai · gpt-6.2-sol · effort high'.encode()
                assert changed.count(new_banner) == 1 and changed.index(new_banner) < changed.index(b'mock answer'), changed
                term.until(PROMPT)
                term.send(b'/quit\n')
                assert term.process.wait(timeout=5) == 0

            logs = list((Path(env['NIB_HOME']) / 'sessions').glob('*.jsonl'))
            assert len(logs) == 1, logs
            with launch(binary, ['--lite', '--resume', logs[0].stem], directory, env, cols, rows) as term:
                term.until(PROMPT)
                term.send(b'/run 1\n')
                assert b'lite tool output' in term.until(PROMPT)
                term.send(b'third request\n')
                term.until(b'mock answer')
                term.until(PROMPT)
                term.send(b'\x04')
                assert term.process.wait(timeout=5) == 0

            with launch(binary, ['--lite', '-c'], directory, env, cols, rows) as term:
                term.until(PROMPT)
                term.send(b'/run 1\n')
                assert b'lite tool output' in term.until(PROMPT)
                term.send(b'fourth request\n')
                term.until(b'mock answer')
                term.until(PROMPT)
                term.send(b'/quit\n')
                assert term.process.wait(timeout=5) == 0

            assert not mock.errors, mock.errors
            users = [msg['content'] for msg in mock.requests[-1][2]['input'] if msg.get('role') == 'user']
            assert users == ['你好', 'second request', 'changed effort request', 'third request', 'fourth request'], users

            with launch(binary, ['--lite'], directory, env, cols, rows) as term:
                term.until(PROMPT)
                requests = len(mock.requests)
                term.send(b'cancel this turn\n')
                await_request(mock, requests + 1)
                time.sleep(0.1)
                term.send(b'\x03')
                assert b'mock answer' not in term.until(PROMPT)
                assert not children(term.process.pid)
                term.send(b'/quit\n')
                assert term.process.wait(timeout=5) == 0
            mock.code = 'console.log("hidden pre-error log"); throw new Error("lite failure");'
            with launch(binary, ['--lite'], directory, env, cols, rows) as term:
                term.until(PROMPT)
                term.send(b'run a failing script\n')
                shown = term.until(PROMPT)
                assert b'Run 1 \xc2\xb7 failed' in shown and b'Error: lite failure' in shown, shown
                assert b'hidden pre-error log' not in shown, shown
                term.send(b'/run 1\n')
                shown = term.until(PROMPT)
                assert b'hidden pre-error log' in shown and b'Error: lite failure' in shown, shown
                term.send(b'/quit\n')
                assert term.process.wait(timeout=5) == 0

            mock.code = 'console.log("head" + ".".repeat(10000) + "MID_FULL_OUTPUT" + ".".repeat(10000) + "tail");'
            with launch(binary, ['--lite'], directory, env, cols, rows) as term:
                term.until(PROMPT)
                term.send(b'run a large script\n')
                shown = term.until(PROMPT)
                assert b'Run 1' in shown and b'MID_FULL_OUTPUT' not in shown, shown[:250]
                term.send(b'/run 1\n')
                shown = term.until(PROMPT)
                expected = b'head' + b'.' * 10000 + b'MID_FULL_OUTPUT' + b'.' * 10000 + b'tail'
                assert expected in shown, (len(shown), shown[:250])
                term.send(b'/quit\n')
                assert term.process.wait(timeout=5) == 0
        finally:
            mock.close()
    return result


def startup_total(binary, cols, rows, count):
    with tempfile.TemporaryDirectory() as directory, ExitStack() as stack:
        terminals = []
        for i in range(count):
            home = Path(directory) / str(i)
            home.mkdir()
            env = {'HOME': str(home), 'NIB_HOME': str(home / 'nib'), 'TERM': 'xterm-256color',
                   'LANG': 'C.UTF-8', 'PATH': '/usr/bin:/bin'}
            terminals.append(stack.enter_context(launch(binary, ['--lite'], home, env, cols, rows)))
        for term in terminals:
            term.until(PROMPT)
        time.sleep(1)
        assert all(not children(term.process.pid) for term in terminals)
        return sum(memory(term.process.pid)[0] for term in terminals)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('binary', type=Path)
    parser.add_argument('--tui-binary', type=Path, help='Compare a standalone frontend with a full nib binary')
    parser.add_argument('--trials', type=int, default=5)
    parser.add_argument('--size', default='140x40')
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument('--startup-instances', type=int, help='Measure summed startup RSS of concurrent signed-out Lite instances')
    mode.add_argument('--active-turn', action='store_true', help='Measure the full process tree during a local HTTPS tool Turn')
    parser.add_argument('--cgroup-parent', type=Path, help='Delegated cgroup v2 directory with the memory controller enabled')
    args = parser.parse_args()
    cols, rows = map(int, args.size.split('x'))
    if args.trials < 1 or (args.startup_instances is not None and args.startup_instances < 1):
        parser.error('trial and instance counts must be positive')
    if args.cgroup_parent is not None and not args.active_turn:
        parser.error('--cgroup-parent requires --active-turn')
    if args.active_turn:
        from lite_turn_rss import measure
        measure(args.binary.resolve(), cols, rows, args.trials, args.cgroup_parent)
        return
    if args.startup_instances is not None:
        samples = [startup_total(args.binary.resolve(), cols, rows, args.startup_instances) for _ in range(args.trials)]
        rss = median(samples)
        print(f'{args.startup_instances} idle Lite instances: {rss:g} KiB ({rss * 1024 / 1_000_000:.2f} MB); RSS trials in KiB: {samples}')
        return
    results = [trial(args.binary.resolve(), cols, rows, (args.tui_binary or args.binary).resolve()) for _ in range(args.trials)]
    for phase in results[0]:
        samples = [run[phase] for run in results]
        print(f'{phase}: {dict(zip(KEYS, map(median, zip(*samples))))} KiB; trials={samples}')


if __name__ == '__main__':
    main()
