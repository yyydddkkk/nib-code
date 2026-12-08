#!/usr/bin/env python3
"""Compare complete nib TUI builds on Linux with a fixed HTTPS tool workload."""

import argparse
from collections import defaultdict
import hashlib
import itertools
import json
import os
from pathlib import Path
import platform
import select
import shutil
from statistics import median
import subprocess
import sys
import tempfile
import time

from fullscreen import session_log
from lite_rss import KEYS, Mock, launch, memory
from memory_tls import CA_BUNDLES, local_tls

INTERVAL = 0.005
SETTLE = 5.0
READY = b'Ask about this project'
SID = 'b' * 32
SCENARIOS = {'short': (140, 40, 0, 3), 'resumed': (140, 40, 100, 1), 'wide': (283, 73, 60, 1)}
PROMPTS = ('Inspect the fixture', 'Edit the fixture', 'Verify the fixture')
OUTPUTS = ('Surveycomplete', 'Changecomplete', 'Checkcomplete')
TOOLS = (
    ('READVERIFIED', '''const r = await tools.read({path:"sample.txt"});
const g = await tools.grep({path:".",pattern:"sample-original"});
if (r.text.trim() !== "sample-original" || !g.matches.length) throw Error("read/search mismatch");
console.log("READVERIFIED");'''),
    ('EDITVERIFIED', '''await tools.edit({path:"sample.txt",old_text:"sample-original",new_text:"sample-updated"});
console.log("EDITVERIFIED");'''),
    ('TESTVERIFIED', '''const [shell, agent] = await Promise.all([
tools.bash({command:'sleep 0.4; test "$(cat sample.txt)" = sample-updated && printf shell-verified'}),
tools.agent({prompt:"Verify delegated work"})]);
if (shell.exit_code !== 0 || shell.output !== "shell-verified" ||
    !agent.ok || !agent.text.includes("Delegationcomplete")) throw Error("verification mismatch");
console.log("TESTVERIFIED");'''),
)
BOOT = """
import os, sys
pid_file, binary, *args = sys.argv[1:]
with open(pid_file, 'w') as f:
    f.write(str(os.getpid()))
os.execv(binary, [binary, *args])
"""


def process_ids(root):
    pending, seen = [root], set()
    while pending:
        pid = pending.pop()
        if pid in seen:
            continue
        seen.add(pid)
        for path in Path(f'/proc/{pid}/task').glob('*/children'):
            try:
                pending.extend(map(int, path.read_text().split()))
            except (FileNotFoundError, ProcessLookupError):
                pass
    return seen


def tree_memory(root, binary):
    snapshots = defaultdict(list)
    executables = set()
    for pid in sorted(process_ids(root)):
        try:
            path = f'/proc/{pid}/exe'
            exe = Path(path).stat()
            name = os.readlink(path)
            values = memory(pid)
        except (FileNotFoundError, ProcessLookupError, KeyError):
            continue
        executables.add(Path(name).name)
        kind = 'agent' if pid == root or (exe.st_dev, exe.st_ino) == binary else 'external'
        snapshots[kind].append(values)
    if not snapshots['agent']:
        raise RuntimeError('nib disappeared during memory sampling')
    snapshots['tree'] = snapshots['agent'] + snapshots['external']
    return {
        'memory_kib': {k: dict(zip(KEYS, map(sum, zip(*v)))) if v else dict.fromkeys(KEYS, 0)
                       for k, v in snapshots.items()},
        'counts': {k: len(v) for k, v in snapshots.items()},
        'executables': sorted(executables),
    }


def peaks(samples):
    return {kind: {field: max(s['memory_kib'][kind][field] for s in samples) for field in KEYS}
            for kind in ('agent', 'external', 'tree')}


def seed_history(directory, cwd, turns, long_history):
    path = directory / f'{SID}.jsonl'
    directory.mkdir(parents=True)
    record = json.loads(session_log(turns))
    record.update(cwd=str(cwd), provider='openai', service='openai')
    if long_history:
        for i, msg in enumerate(record['messages']):
            if msg['role'] == 'assistant':
                msg['content'] += '\n' + ''.join(
                    f'History {i}/{j}: checked source files and verified the expected result.\n'
                    for j in range(32))
    record['messages'][-1]['content'] += '\n\nRestoredmemoryfixture'
    path.write_text(json.dumps(record) + '\n')
    return path.stat().st_size


class Workload(Mock):
    def __init__(self, tls, indices, turns):
        self.indices = indices
        self.turns = turns
        self.events = []
        self.tool_calls = set()
        super().__init__('responses', custom_run=True, tls=tls)

    def serve(self, h, body):
        assert h.path == '/responses', h.path
        items = body['input']
        users = [m['content'] for m in items if m.get('role') == 'user']
        assert users, items
        code = None
        if users[-1] == 'Verify delegated work':
            self.events.append('delegate')
            time.sleep(0.25)
            answer = 'Delegationcomplete'
        else:
            index = PROMPTS.index(users[-1])
            assert index in self.indices, users[-1]
            call_id = f'call_memory_{index}'
            token, script = TOOLS[index]
            results = [m['output'] for m in items if m.get('call_id') == call_id
                       and m.get('type') == 'custom_tool_call_output']
            if not results:
                assert index not in self.tool_calls, ('duplicate tool call', index)
                assert all(prompt in users for prompt in PROMPTS[:index]) or self.turns
                if self.turns:
                    assert any(isinstance(user, str) and user.startswith('question 0 ') for user in users), 'missing restored history'
                self.tool_calls.add(index)
                self.events.append(f'call-{index}')
                code = script
            else:
                assert token in str(results[-1]), ('unexpected tool result', results)
                self.events.append(f'answer-{index}')
            answer = OUTPUTS[index]

        h.send_response(200)
        h.send_header('Content-Type', 'text/event-stream')
        h.end_headers()

        def event(value):
            h.wfile.write(('data: ' + json.dumps(value) + '\n\n').encode())
            h.wfile.flush()

        if code is None:
            item = {'type': 'message', 'id': 'msg_memory', 'role': 'assistant', 'status': 'completed',
                    'content': [{'type': 'output_text', 'text': answer, 'annotations': []}]}
            event({'type': 'response.output_text.delta', 'delta': answer, 'output_index': 0})
        else:
            item = {'type': 'custom_tool_call', 'id': f'ctc_memory_{index}', 'call_id': call_id,
                    'name': 'run', 'input': code}
        event({'type': 'response.output_item.added', 'output_index': 0, 'item': item})
        event({'type': 'response.output_item.done', 'output_index': 0, 'item': item})
        event({'type': 'response.completed', 'response': {'id': 'response-memory', 'status': 'completed',
                                                          'usage': {'input_tokens': 100, 'output_tokens': 10}}})


def trial(binary, scenario, tls, namespace):
    cols, rows, turns, count = SCENARIOS[scenario]
    indices = range(count) if not turns else [1]
    stat = binary.stat()
    identity = (stat.st_dev, stat.st_ino)
    with tempfile.TemporaryDirectory(prefix='nib-full-memory-') as temp:
        home = Path(temp)
        work = home / 'project'
        work.mkdir()
        proof = work / 'sample.txt'
        proof.write_text('sample-original\n')
        sessions = home / 'nib' / 'sessions'
        seed_bytes = seed_history(sessions, work, turns, scenario == 'resumed') if turns else 0
        pid_path = home / 'pid'
        mock = Workload(tls, indices, turns)
        env = dict(HOME=temp, NIB_HOME=temp + '/nib', TERM='xterm-256color', LANG='C.UTF-8',
                   PATH='/usr/bin:/bin', NIB_PROVIDER='openai', NIB_MODEL='gpt-6.2-sol',
                   OPENAI_API_KEY=mock.key, NIB_BASE_URL=mock.url)
        output = bytearray()
        samples, gaps, turn_ms = [], [], []
        try:
            bwrap, *options = namespace
            args = [*options, sys.executable, '-c', BOOT, str(pid_path), str(binary)]
            if turns:
                args += ['--resume', SID]
            with launch(bwrap, args, work, env, cols, rows) as term:
                def drain(timeout):
                    if select.select([term.fd], [], [], max(0, timeout))[0]:
                        try:
                            output.extend(os.read(term.fd, 65536))
                        except OSError as error:
                            raise RuntimeError(f'TUI closed: {bytes(output[-1600:])!r}') from error

                last = None

                def sample():
                    nonlocal last
                    stamp = time.monotonic()
                    samples.append(tree_memory(root, identity))
                    if last is not None:
                        gaps.append(stamp - last)
                    last = stamp
                    return stamp

                def until(marker, sampling=False):
                    start = time.monotonic()
                    while marker not in output:
                        stamp = time.monotonic()
                        if mock.errors or stamp - start > 20:
                            raise RuntimeError(f'waiting for {marker!r}: {mock.errors}; {bytes(output[-1600:])!r}')
                        if sampling:
                            stamp = sample()
                        drain(INTERVAL - (time.monotonic() - stamp))
                    return time.monotonic() - start

                until(READY)
                if turns:
                    until(b'Restoredmemoryfixture')
                root = int(pid_path.read_text())
                assert b'\x1b[?1049h' in output, 'not the full-screen TUI'
                settle = time.monotonic() + 1
                while time.monotonic() < settle:
                    drain(settle - time.monotonic())
                ready = tree_memory(root, identity)
                for index in indices:
                    term.send(PROMPTS[index].encode() + b'\r')
                    elapsed = until(OUTPUTS[index].encode(), sampling=True)
                    turn_ms.append(round(elapsed * 1000, 2))
                settle = time.monotonic() + SETTLE
                while time.monotonic() < settle:
                    stamp = sample()
                    drain(min(settle - stamp, INTERVAL - (time.monotonic() - stamp)))
                after = tree_memory(root, identity)

                files = list(sessions.glob('*.jsonl'))
                parent = sessions / f'{SID}.jsonl' if turns else next(
                    file for file in files if not json.loads(file.read_text().splitlines()[0]).get('parent_session_id'))
                logged = parent.read_text()
                assert all(OUTPUTS[i] in logged for i in indices), 'missing committed answer'
                assert proof.read_text() == 'sample-updated\n', 'edit missing'
                expected = [event for i in indices for event in
                            ([f'call-{i}', 'delegate', f'answer-{i}'] if i == 2 else [f'call-{i}', f'answer-{i}'])]
                assert not mock.errors and mock.events == expected, (mock.events, mock.errors)
                assert not after['counts']['external'], after
                if not turns:
                    assert any(s['counts']['agent'] > 1 for s in samples), 'no live subagent sample'
                    assert any(s['counts']['external'] > 0 for s in samples), 'no live shell sample'
                return {'ready_kib': ready['memory_kib'], 'post_turn_kib': after['memory_kib'],
                        'sampled_peak_kib': peaks(samples), 'turn_ms': turn_ms, 'seed_bytes': seed_bytes,
                        'samples': len(samples), 'max_gap_ms': round(1000 * max(gaps), 2),
                        'max_agents': max(s['counts']['agent'] for s in samples),
                        'peak_processes': max(s['counts']['tree'] for s in samples),
                        'executables': sorted({name for s in samples for name in s['executables']})}
        finally:
            mock.close()


def spread(values):
    return {'median': median(values), 'min': min(values), 'max': max(values)}


def summarize(runs):
    result = {}
    for phase in ('ready_kib', 'post_turn_kib', 'sampled_peak_kib'):
        result[phase] = {}
        for kind in ('agent', 'external', 'tree'):
            result[phase][kind] = {}
            for field in KEYS:
                values = [r[phase][kind][field] for r in runs]
                result[phase][kind][field] = spread(values)
    result['turn_ms'] = [spread(values) for values in zip(*(r['turn_ms'] for r in runs), strict=True)]
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('binaries', nargs='+', metavar='LABEL=PATH')
    parser.add_argument('--trials', type=int, default=7)
    parser.add_argument('--scenarios', nargs='+', choices=SCENARIOS, default=list(SCENARIOS))
    parser.add_argument('--json-out', type=Path)
    args = parser.parse_args()
    if args.trials < 1:
        parser.error('--trials must be positive')
    binaries = {}
    for spec in args.binaries:
        label, sep, path = spec.partition('=')
        if not sep or not label or label in binaries or not Path(path).is_file():
            parser.error(f'expected unique LABEL=PATH to an existing binary, got {spec!r}')
        binaries[label] = Path(path).resolve()

    openssl, bwrap = shutil.which('openssl'), shutil.which('bwrap')
    bundle = next((Path(p) for p in CA_BUNDLES if Path(p).is_file()), None)
    if platform.system() != 'Linux' or not (openssl and bwrap and bundle):
        parser.error('requires Linux, OpenSSL, Bubblewrap with mount namespaces, and a system CA bundle')
    data = {'schema': 1, 'host': platform.platform(), 'page_bytes': os.sysconf('SC_PAGE_SIZE'),
            'sample_interval_ms': INTERVAL * 1000, 'post_turn_delay_s': SETTLE, 'binaries': {},
            'scenarios': {s: dict(zip(('cols', 'rows', 'restored_turns', 'tool_turns'), SCENARIOS[s])) for s in args.scenarios}}
    for label, binary in binaries.items():
        data['binaries'][label] = {'version': subprocess.check_output([binary, '--version'], text=True).strip(),
                                   'sha256': hashlib.sha256(binary.read_bytes()).hexdigest(),
                                   'bytes_on_disk': binary.stat().st_size, 'scenarios': {}}

    with tempfile.TemporaryDirectory(prefix='nib-memory-tls-') as temp:
        tls, ca = local_tls(Path(temp), openssl, bundle)
        namespace = [bwrap, '--die-with-parent', '--bind', '/', '/', '--dev-bind', '/dev', '/dev',
                     '--ro-bind', str(ca), str(bundle), '--']
        for scenario in args.scenarios:
            runs = {label: [] for label in binaries}
            for n in range(args.trials):
                order = list(binaries) if n % 2 == 0 else list(reversed(binaries))
                for label in order:
                    print(f'{scenario}: {label} {n + 1}/{args.trials}', file=sys.stderr, flush=True)
                    runs[label].append(trial(binaries[label], scenario, tls, namespace))
            for label, samples in runs.items():
                summary = summarize(samples)
                data['binaries'][label]['scenarios'][scenario] = {'summary': summary, 'trials': samples}
                idle = summary['post_turn_kib']['agent']
                peak = summary['sampled_peak_kib']
                print(f'{scenario} {label}: post-agent PSS {idle["Pss"]["median"]:g}, '
                      f'RSS {idle["Rss"]["median"]:g}; peak RSS agent {peak["agent"]["Rss"]["median"]:g}, '
                      f'tree {peak["tree"]["Rss"]["median"]:g} KiB', flush=True)
            reference = next(iter(runs))
            values = [r['post_turn_kib']['agent']['Pss'] for r in runs[reference]]
            for label, samples in itertools.islice(runs.items(), 1, None):
                delta = [r['post_turn_kib']['agent']['Pss'] - before
                         for r, before in zip(samples, values, strict=True)]
                comparison = {'reference': reference, 'post_agent_pss_delta_kib': spread(delta)}
                data['binaries'][label]['scenarios'][scenario]['comparison'] = comparison
                print(f'{scenario} {label} vs {reference}: paired post-agent PSS delta '
                      f'{median(delta):+g} KiB (range {min(delta):+g} to {max(delta):+g})', flush=True)
    if args.json_out:
        args.json_out.parent.mkdir(parents=True, exist_ok=True)
        args.json_out.write_text(json.dumps(data, indent=2) + '\n')


if __name__ == '__main__':
    main()
