#!/usr/bin/env python3
"""Populated-screen memory probe: python3 scripts/fullscreen.py [--turns N] [--size COLSxROWS] LABEL=BINARY...

Linux only. Resumes a synthetic Session of N turns in a PTY, scrolls, types, then reports
RSS, anonymous and peak (VmHWM) KiB plus a hash of the terminal output with durations masked.
Unlike an empty-screen sample right after the first frame, this fills the screen buffers, so
changes that only save memory on blank cells cannot look like a win. Equal hashes for two
binaries mean they drew the same bytes for the same input. See docs/memory-experiments.md.
"""
import argparse
import fcntl
import hashlib
import json
import os
from pathlib import Path
import pty
import re
import select
import struct
import subprocess
import sys
import tempfile
import termios
import time

BOOT = 'import fcntl, os, sys, termios; fcntl.ioctl(0, termios.TIOCSCTTY, 0); os.execv(sys.argv[1], sys.argv[1:])'
KEYS = [b'\x1b[5~'] * 6 + [b'\x1b[6~'] * 2 + [b'/he', b'\x7f' * 3, 'hello w\u00f6rld \u4e16\u754c'.encode()]


def session_log(turns):
    messages = [{'role': 'system', 'content': 'System'}]
    for i in range(turns):
        messages.append({'role': 'user', 'content': f'question {i} ' + 'word ' * (i % 17)})
        messages.append({'role': 'assistant', 'content': (
            f'answer {i}: ```py\nprint({i})\n```\n' + '- item \u00e9 \u4e16\u754c \U0001f600\n' * (i % 5 + 1)
            + 'lorem ipsum dolor sit amet ' * (i % 9))})
    return json.dumps({'provider': 'codex', 'from': 0, 'messages': messages}) + '\n'


def status_kib(path, *keys):
    values = {}
    for line in Path(path).read_text().splitlines():
        name, _, rest = line.partition(':')
        if name in keys:
            values[name] = int(rest.split()[0])
    return [values[key] for key in keys]


def run(binary, cols, rows, turns):
    with tempfile.TemporaryDirectory() as scratch:
        home = Path(scratch)
        sid = 'b' * 32
        (home / 'nib/sessions').mkdir(parents=True)
        (home / 'nib/sessions' / f'{sid}.jsonl').write_text(session_log(turns))
        project = home / 'project'
        project.mkdir()
        master, slave = pty.openpty()
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack('HHHH', rows, cols, 0, 0))
        env = {'HOME': scratch, 'NIB_HOME': scratch + '/nib', 'TERM': 'xterm-256color', 'LANG': 'C.UTF-8', 'PATH': '/usr/bin:/bin'}
        child = subprocess.Popen([sys.executable, '-c', BOOT, binary, '--resume', sid], cwd=project, env=env,
                                 stdin=slave, stdout=slave, stderr=slave, start_new_session=True)
        os.close(slave)
        output = b''

        def pump(seconds):
            nonlocal output
            end = time.monotonic() + seconds
            while time.monotonic() < end:
                if select.select([master], [], [], 0.05)[0]:
                    try:
                        output += os.read(master, 65536)
                    except OSError:
                        return

        try:
            pump(2.0)
            for key in KEYS:
                os.write(master, key)
                pump(0.3)
            pump(0.5)
            rss, anonymous = status_kib(f'/proc/{child.pid}/smaps_rollup', 'Rss', 'Anonymous')
            (peak,) = status_kib(f'/proc/{child.pid}/status', 'VmHWM')
        finally:
            child.kill()
            child.wait()
            os.close(master)
        return rss, anonymous, peak, output


def main():
    parser = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    parser.add_argument('binaries', nargs='+', metavar='LABEL=BINARY')
    parser.add_argument('--turns', type=int, default=60, help='history length; 60 fills a large terminal')
    parser.add_argument('--size', default='283x73', help='COLSxROWS of the PTY')
    args = parser.parse_args()
    cols, rows = map(int, args.size.split('x'))
    for spec in args.binaries:
        label, _, binary = spec.partition('=')
        if not binary:
            parser.error(f'{spec!r} is not LABEL=BINARY')
        rss, anonymous, peak, output = run(str(Path(binary).resolve()), cols, rows, args.turns)
        masked = re.sub(rb'\d+(\.\d+)?(ms|s)\b', b'T', output)
        print(f'{label} rss={rss} anonymous={anonymous} peak={peak} output_bytes={len(output)} hash={hashlib.sha1(masked).hexdigest()[:12]}')


if __name__ == '__main__':
    main()
