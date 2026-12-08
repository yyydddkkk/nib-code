#!/usr/bin/env python3
"""Measure full-screen Codex WebSocket continuation on Linux with a verified local WSS mock."""

import argparse
import base64
import errno
import hashlib
import http.server
import json
import os
from pathlib import Path
import platform
import re
import select
import shutil
import socket
from statistics import median
import struct
import subprocess
import sys
import tempfile
import threading
import time
import traceback

from full_agent_memory import BOOT, INTERVAL, READY, SETTLE, SID, peaks, spread, tree_memory
from lite_rss import launch
from memory_tls import CA_BUNDLES, local_tls

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'tests'))
from mock_http import ThreadingHTTPServer, is_prediction
from test_codex_websocket import frame, receive

PHASES = {'reconnect': ('first_full', 'tool_delta', 'stale_delta', 'reconnect_full'),
          'healthy': ('first_full', 'tool_delta', 'next_delta')}
HOLD = 0.08
MODEL = 'gpt-6.1-terra'
PROMPTS = ('Edit the fixture', 'Verify the fixture')
ANSWERS = (b'Changecomplete', b'Checkcomplete')
CODE = '''await tools.edit({path:"sample.txt",old_text:"sample-original",new_text:"sample-updated"});
console.log("Editverified");'''


def history_records(turns, reasoning_bytes, retained):
    for i in range(turns):
        answer = f'Checked source files and verified expected result {i}.'
        if retained and i == turns - 1:
            answer += ' Restoredmemoryfixture'
        # Non-secret, deterministic bytes; opaque reasoning is replayed, not interpreted by nib.
        blob = base64.b64encode(hashlib.shake_128((str(i) if retained else f'discarded-{i}').encode()).digest((reasoning_bytes + 3) // 4 * 3))
        reasoning = {'type': 'reasoning', 'id': f'rs-{i}', 'encrypted_content': blob[:reasoning_bytes].decode()}
        item = {'type': 'message', 'role': 'assistant', 'phase': 'final_answer',
                'content': [{'type': 'output_text', 'text': answer}]}
        yield dict(model=MODEL, **{'from': 1 + 2 * i}, messages=[
            {'role': 'user', 'content': f'History question {i}'},
            {'role': 'assistant', 'content': answer, 'phase': 'final_answer',
             'reasoning': {'provider': 'codex', 'model': MODEL, 'includes_output': True,
                           'data': json.dumps([reasoning, item], separators=(',', ':'))}},
        ])


def seed(sessions, project, turns, reasoning_bytes, discarded_turns=0):
    sessions.mkdir(parents=True)
    messages = [{'role': 'system', 'content': 'Work on files in this project.'}]
    records = [dict(cwd=str(project), provider='codex', model=MODEL, messages=messages)]
    records.extend(history_records(discarded_turns, reasoning_bytes, retained=False))
    records.extend(history_records(turns, reasoning_bytes, retained=True))
    path = sessions / f'{SID}.jsonl'
    path.write_text(''.join(json.dumps(record) + '\n' for record in records))
    return path


class Mock(ThreadingHTTPServer):
    daemon_threads = True

    def __init__(self, tls, turns, reasoning_bytes, proof, mode, tcp_nodelay):
        self.turns, self.reasoning_bytes, self.proof = turns, reasoning_bytes, proof
        self.mode = mode
        self.tcp_nodelay = tcp_nodelay
        self.phases = PHASES[mode]
        self.connections = 0
        self.requests = []
        self.replies = {}
        self.errors = []
        self.first_input = None
        self.tool_input = None
        super().__init__(('127.0.0.1', 0), Handler)
        self.socket = tls.wrap_socket(self.socket, server_side=True)
        self.thread = threading.Thread(target=self.serve_forever, kwargs={'poll_interval': 0.05})
        self.thread.start()

    def handle_error(self, request, client_address):
        self.errors.append(traceback.format_exc())

    def close(self):
        self.shutdown()
        self.server_close()
        self.thread.join()


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'

    def setup(self):
        if self.server.tcp_nodelay:
            self.request.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        super().setup()

    def log_message(self, *_):
        pass

    def event(self, kind, **fields):
        self.wfile.write(frame(json.dumps(dict(type=kind, **fields)).encode()))
        self.wfile.flush()

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers['content-length'])))
        if is_prediction(body):
            self.send_error(400)
            return
        raise AssertionError(f'unexpected Session SSE request: {self.path}')

    def do_GET(self):
        server = self.server
        assert self.path == '/codex/responses', self.path
        assert self.headers['authorization'] == 'Bearer fake-ws-access'
        assert self.headers['chatgpt-account-id'] == 'fake-ws-account'
        assert self.headers['OpenAI-Beta'] == 'responses_websockets=2026-02-06'
        accept = base64.b64encode(hashlib.sha1((self.headers['Sec-WebSocket-Key'] +
                                  '258EAFA5-E914-47DA-95CA-C5AB0DC85B11').encode()).digest()).decode()
        server.connections += 1
        conn = server.connections
        self.send_response(101)
        self.send_header('Upgrade', 'websocket')
        self.send_header('Connection', 'Upgrade')
        self.send_header('Sec-WebSocket-Accept', accept)
        self.send_header('x-codex-turn-state', 'fixture-turn')
        self.end_headers()
        self.close_connection = True
        while True:
            opcode, payload = receive(self.rfile)
            received = time.monotonic()
            if opcode is None or opcode == 8:
                return
            assert opcode == 1, opcode
            body = json.loads(payload)
            items = body['input']
            previous = body.get('previous_response_id')
            index = len(server.requests)
            assert index < len(server.phases)
            phase = server.phases[index]
            assert body['type'] == 'response.create' and body['model'] == MODEL
            tool = dict(type='custom_tool_call', call_id='call-edit', name='run', input=CODE)
            user = {'role': 'user', 'content': PROMPTS[index >= 2]}
            if index == 0:
                assert conn == 1 and previous is None and items[-1] == user
                history = [item for item in items if item.get('type') == 'reasoning']
                assert len(history) == server.turns and all(len(it['encrypted_content']) == server.reasoning_bytes for it in history)
                assert [it['id'] for it in history] == [f'rs-{i}' for i in range(server.turns)]
                server.first_input = items
            elif index == 1:
                assert conn == 1 and previous == 'resp-0'
                assert len(items) == 1 and items[0].get('call_id') == 'call-edit'
                assert items[0]['type'] == 'custom_tool_call_output' and 'Editverified' in items[0]['output']
                assert server.proof.read_text() == 'sample-updated\n'
                server.tool_input = items
            elif index == 2:
                assert conn == 1 and previous == 'resp-1' and items == [user]
            else:
                assert conn == 2 and previous is None
                assert items == server.first_input + [tool] + server.tool_input + [
                    {'role': 'assistant', 'content': ANSWERS[0].decode(), 'phase': 'final_answer'}, user]
            server.requests.append(dict(phase=phase, at=received, bytes=len(payload), items=len(items),
                                        sha256=hashlib.sha256(payload).hexdigest(), connection=conn))
            time.sleep(max(0, HOLD - (time.monotonic() - received)))
            if phase == 'stale_delta':
                server.replies[phase] = time.monotonic()
                self.wfile.write(frame(struct.pack('!H', 1000), opcode=8))
                self.wfile.flush()
                return

            response_id = f'resp-{index}'
            item = dict(tool, id='fc-edit', status='completed') if index == 0 else {
                'type': 'message', 'role': 'assistant', 'phase': 'final_answer', 'id': f'msg-{index}',
                'status': 'completed', 'content': [{'type': 'output_text', 'text': ANSWERS[index >= 2].decode()}],
            }
            self.event('response.created', response=dict(id=response_id, status='in_progress'))
            self.event('response.output_item.added', output_index=0, item=item)
            if index == 0:
                self.event('response.custom_tool_call_input.delta', output_index=0, delta=CODE)
            else:
                self.event('response.output_text.delta', output_index=0, delta=item['content'][0]['text'])
            self.event('response.output_item.done', output_index=0, item=item)
            server.replies[phase] = time.monotonic()
            self.event('response.completed', response=dict(id=response_id, status='completed', output=[item],
                       usage=dict(input_tokens=300000, output_tokens=20)))


def trial(binary, tls, namespace, turns, reasoning_bytes, mode, collect_shutdown, tcp_nodelay, discarded_turns):
    identity = (binary.stat().st_dev, binary.stat().st_ino)
    with tempfile.TemporaryDirectory(prefix='nib-ws-memory-') as temp:
        home = Path(temp)
        project = home / 'project'
        project.mkdir()
        proof = project / 'sample.txt'
        proof.write_text('sample-original\n')
        auth = home / 'auth'
        auth.mkdir()
        (auth / 'auth.json').write_text(json.dumps({'tokens': {'access_token': 'fake-ws-access',
                                                             'account_id': 'fake-ws-account'}}))
        nib_home = home / 'nib'
        log = seed(nib_home / 'sessions', project, turns, reasoning_bytes, discarded_turns)
        (nib_home / 'config.toml').write_text('[limits]\nstream_idle_timeout_s = 10\n')
        seed_bytes = log.stat().st_size
        mock = Mock(tls, turns, reasoning_bytes, proof, mode, tcp_nodelay)
        env = dict(HOME=temp, NIB_HOME=str(nib_home), CODEX_HOME=str(auth), TERM='xterm-256color',
                   LANG='C.UTF-8', PATH='/usr/bin:/bin', NIB_PROVIDER='codex', NIB_MODEL=MODEL,
                   NIB_BASE_URL=f'https://127.0.0.1:{mock.server_port}')
        output = bytearray()
        samples = []
        pid_path = home / 'pid'
        try:
            bwrap, *options = namespace
            args = [*options, sys.executable, '-c', BOOT, str(pid_path), str(binary), '--resume', SID]
            with launch(bwrap, args, project, env, 140, 40) as term:
                shutting_down = False

                def drain(timeout):
                    if select.select([term.fd], [], [], max(0, timeout))[0]:
                        try:
                            output.extend(os.read(term.fd, 65536))
                        except OSError as error:
                            if not shutting_down or error.errno != errno.EIO:
                                raise

                def until(marker, root=None):
                    deadline = time.monotonic() + 20
                    while marker not in output:
                        stamp = time.monotonic()
                        if mock.errors or stamp >= deadline:
                            raise RuntimeError(f'waiting for {marker!r}: {mock.errors}; {bytes(output[-1200:])!r}')
                        if root is not None:
                            samples.append((stamp, tree_memory(root, identity)))
                        drain(INTERVAL - (time.monotonic() - stamp))
                    return time.monotonic()

                def settle(seconds, root=None):
                    deadline = time.monotonic() + seconds
                    while (stamp := time.monotonic()) < deadline:
                        if mock.errors:
                            raise RuntimeError(mock.errors)
                        if root is not None:
                            samples.append((stamp, tree_memory(root, identity)))
                        delay = deadline - stamp
                        drain((min(delay, INTERVAL) if root is not None else delay) - (time.monotonic() - stamp))

                until(READY)
                until(b'Restoredmemoryfixture')
                root = int(pid_path.read_text())
                assert b'\x1b[?1049h' in output, 'not the full-screen TUI'
                settle(1)
                ready = tree_memory(root, identity)['memory_kib']
                submitted, rendered = [], []
                for prompt, answer in zip(PROMPTS, ANSWERS, strict=True):
                    submitted.append(time.monotonic())
                    term.send(prompt.encode() + b'\r')
                    rendered.append(until(answer, root))
                settle(SETTLE, root)
                after = tree_memory(root, identity)['memory_kib']
                reconnect = mode == 'reconnect'
                assert [r['phase'] for r in mock.requests] == list(mock.phases)
                assert mock.connections == (2 if reconnect else 1) and set(mock.replies) == set(mock.phases)
                records = [json.loads(line) for line in log.read_text().splitlines()]
                steps = [r for r in records if r.get('transport') == 'websocket' and 'model_ms' in r]
                assert [r['incremental'] for r in steps] == [False, True, not reconnect], steps
                assert steps[0]['full_reason'] == 'first_request'
                attempts = steps[-1]['model_attempts']
                if reconnect:
                    assert steps[-1]['full_reason'] == 'reconnect'
                    assert len(attempts) == 2 and attempts[0]['error_name'] == 'WebSocketClosed', attempts
                else:
                    assert len(attempts) == 1 and 'full_reason' not in steps[-1], steps[-1]
                assert proof.read_text() == 'sample-updated\n'
                assert all(any(m.get('content') == a.decode() for r in records
                               for m in r.get('messages', [])) for a in ANSWERS)
                starts = [submitted[0], mock.replies['first_full'], submitted[1]]
                if reconnect:
                    starts.append(mock.replies['stale_delta'])
                phases = {}
                for request, start in zip(mock.requests, starts, strict=True):
                    phase = request['phase']
                    hold = [s for stamp, s in samples if request['at'] <= stamp < mock.replies[phase]]
                    active = [s for stamp, s in samples if start <= stamp < mock.replies[phase]]
                    assert hold, (phase, 'missed hold window')
                    phases[phase] = {k: v for k, v in request.items() if k != 'at'}
                    phases[phase].update(hold_kib=peaks(hold), active_kib=peaks(active), hold_samples=len(hold),
                                         start_to_receive_ms=round(1000 * (request['at'] - start), 2))
                if collect_shutdown:
                    shutting_down = True
                    term.send(b'\x04')
                    deadline = time.monotonic() + 5
                    while term.process.poll() is None and time.monotonic() < deadline:
                        drain(INTERVAL)
                    assert term.process.poll() == 0, bytes(output[-1200:])
                    drain(0)
                diagnostics = [line.decode() for line in re.findall(rb'WSMEM (?:payload|remember|phase [a-z_]+)(?: [0-9]+)+', output)]
                timings = [(name.decode(), int(ns)) for name, ns in re.findall(rb'WSTIME ([a-z_]+) ([0-9]+)', output)]
                return dict(seed_bytes=seed_bytes, ready_kib=ready, post_kib=after, diagnostics=diagnostics, timings=timings,
                            sampled_peak_kib=peaks([s for _, s in samples]), phases=phases,
                            turn_ms=[round(1000 * (r - s), 2) for s, r in zip(submitted, rendered, strict=True)],
                            max_sample_gap_ms=round(1000 * max(
                                b - a for (a, _), (b, _) in zip(samples, samples[1:])), 2))
        finally:
            mock.close()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('binaries', nargs='+', metavar='LABEL=PATH')
    parser.add_argument('--trials', type=int, default=7)
    parser.add_argument('--mode', choices=PHASES, default='reconnect')
    parser.add_argument('--tcp-nodelay', action='store_true', help='disable TCP write coalescing on the mock socket')
    parser.add_argument('--collect-shutdown', action='store_true', help='quit normally after the post-Turn sample')
    parser.add_argument('--turns', type=int, default=64)
    parser.add_argument('--discarded-turns', type=int, default=0, help='seed an overwritten history prefix in the JSONL log')
    parser.add_argument('--reasoning-bytes', type=int, default=32768)
    parser.add_argument('--json-out', type=Path, required=True)
    args = parser.parse_args()
    if min(args.trials, args.turns, args.reasoning_bytes) < 1:
        parser.error('trials, turns and reasoning bytes must be positive')
    if args.discarded_turns < 0:
        parser.error('discarded turns must not be negative')
    bins = {}
    for spec in args.binaries:
        label, sep, path = spec.partition('=')
        if not sep or not label or label in bins or not Path(path).is_file():
            parser.error(f'expected unique LABEL=PATH to an existing binary, got {spec!r}')
        bins[label] = Path(path).resolve()
    bundle = next((Path(p) for p in CA_BUNDLES if Path(p).is_file()), None)
    bwrap, openssl = shutil.which('bwrap'), shutil.which('openssl')
    if platform.system() != 'Linux' or not (bundle and bwrap and openssl):
        parser.error('requires Linux, OpenSSL, Bubblewrap and a system CA bundle')
    data = dict(schema=1, mode=args.mode, mock_tcp_nodelay=args.tcp_nodelay, host=platform.platform(), page_bytes=os.sysconf('SC_PAGE_SIZE'),
                cols=140, rows=40, turns=args.turns, reasoning_bytes=args.reasoning_bytes, discarded_turns=args.discarded_turns,
                mock_hold_ms=1000 * HOLD, sample_interval_ms=1000 * INTERVAL, post_delay_s=SETTLE, binaries={
                    label: dict(version=subprocess.check_output([p, '--version'], text=True).strip(),
                                sha256=hashlib.sha256(p.read_bytes()).hexdigest(), trials=[])
                    for label, p in bins.items()})
    with tempfile.TemporaryDirectory(prefix='nib-ws-tls-') as temp:
        tls, ca = local_tls(Path(temp), openssl, bundle)
        namespace = [bwrap, '--die-with-parent', '--bind', '/', '/', '--dev-bind', '/dev', '/dev',
                     '--ro-bind', str(ca), str(bundle), '--']
        for i in range(args.trials):
            for label in (bins if i % 2 == 0 else reversed(bins)):
                print(f'{label} {i + 1}/{args.trials}', file=sys.stderr, flush=True)
                data['binaries'][label]['trials'].append(trial(bins[label], tls, namespace, args.turns, args.reasoning_bytes, args.mode, args.collect_shutdown, args.tcp_nodelay, args.discarded_turns))
    for label, result in data['binaries'].items():
        runs = result['trials']
        print(label)
        for phase in PHASES[args.mode]:
            rows = [r['phases'][phase] for r in runs]
            print(phase, f"{median(r['bytes'] for r in rows):g} bytes on wire",
                  'hold agent RSS/PSS KiB',
                  [median(r['hold_kib']['agent'][k] for r in rows) for k in ('Rss', 'Pss')])
        print('ready/post/peak agent RSS/PSS KiB',
              [[median(r[phase]['agent'][k] for r in runs) for k in ('Rss', 'Pss')]
               for phase in ('ready_kib', 'post_kib', 'sampled_peak_kib')])
    ref = data['binaries'][next(iter(bins))]['trials']
    for label in list(bins)[1:]:
        runs = data['binaries'][label]['trials']
        print(label, 'paired post/peak agent PSS/RSS KiB',
              [[spread([b[stat]['agent'][k] - a[stat]['agent'][k] for a, b in zip(ref, runs, strict=True)])
                for k in ('Pss', 'Rss')] for stat in ('post_kib', 'sampled_peak_kib')])
    args.json_out.parent.mkdir(parents=True, exist_ok=True)
    args.json_out.write_text(json.dumps(data, indent=2) + '\n')


if __name__ == '__main__':
    main()
