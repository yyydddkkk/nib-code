#!/usr/bin/env python3
"""Measure idle Linux TUI and Lite process memory in isolated PTYs."""

import argparse
from contextlib import ExitStack
import hashlib
import json
import os
from pathlib import Path
import platform
import select
import subprocess
import tempfile
import time

from full_agent_memory import spread
from lite_rss import KEYS, launch, memory


def trial(binary, cols, rows, count, lite):
    with ExitStack() as stack:
        terms = []
        for _ in range(count):
            home = stack.enter_context(tempfile.TemporaryDirectory(prefix='nib-idle-'))
            env = dict(HOME=home, NIB_HOME=home + '/nib', TERM='xterm-256color',
                       LANG='C.UTF-8', PATH='/usr/bin:/bin')
            terms.append(stack.enter_context(launch(binary, ['--lite'] if lite else [], home, env, cols, rows)))
        for term in terms:
            term.until(b'nib > ' if lite else b'/provider to sign in')
        end = time.monotonic() + 2
        while time.monotonic() < end:
            readable, _, _ = select.select([term.fd for term in terms], [], [], max(0, end - time.monotonic()))
            for fd in readable:
                os.read(fd, 65536)
        return dict(zip(KEYS, map(sum, zip(*(memory(term.process.pid) for term in terms)))))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('binaries', nargs='+', metavar='LABEL=PATH')
    parser.add_argument('--trials', type=int, default=5)
    parser.add_argument('--json-out', type=Path, required=True)
    args = parser.parse_args()
    if platform.system() != 'Linux' or args.trials < 1:
        parser.error('requires Linux and positive --trials')
    binaries = {}
    for spec in args.binaries:
        label, sep, path = spec.partition('=')
        if not sep or not label or label in binaries or not Path(path).is_file():
            parser.error(f'expected unique LABEL=PATH, got {spec!r}')
        binaries[label] = Path(path).resolve()
    data = dict(host=platform.platform(), units='KiB', trials=args.trials, settle_s=2, binaries={})
    for label, binary in binaries.items():
        data['binaries'][label] = dict(version=subprocess.check_output([binary, '--version'], text=True).strip(),
                                       bytes=binary.stat().st_size, sha256=hashlib.sha256(binary.read_bytes()).hexdigest(), scenarios={})
    for name, cols, rows, count, lite in [('tui-140x40', 140, 40, 1, False), ('tui-140x40-x10', 140, 40, 10, False),
                                         ('tui-283x73', 283, 73, 1, False), ('lite-140x40-x10', 140, 40, 10, True)]:
        runs = {label: [] for label in binaries}
        for i in range(args.trials):
            for label in (binaries if i % 2 == 0 else reversed(binaries)):
                runs[label].append(trial(binaries[label], cols, rows, count, lite))
        for label, samples in runs.items():
            summary = {key: spread([s[key] for s in samples]) for key in KEYS}
            data['binaries'][label]['scenarios'][name] = dict(trials=samples, summary=summary)
            print(label, name, summary, flush=True)
    args.json_out.parent.mkdir(parents=True, exist_ok=True)
    args.json_out.write_text(json.dumps(data, indent=2) + '\n')


if __name__ == '__main__':
    main()
