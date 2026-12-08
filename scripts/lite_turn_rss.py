"""Process-tree memory probe for one Linux Lite Turn over local HTTPS."""

from collections import defaultdict
from contextlib import contextmanager, nullcontext
import os
from pathlib import Path
import shutil
import ssl
from statistics import median
import subprocess
import sys
import tempfile
import threading
import time

from lite_rss import KEYS, Mock, PROMPT, launch, memory

CA_BUNDLES = (
    '/etc/ssl/certs/ca-certificates.crt',
    '/etc/pki/tls/certs/ca-bundle.crt',
    '/etc/ssl/ca-bundle.pem',
    '/etc/ssl/cacert.pem',
    '/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem',
    '/etc/ssl/cert.pem',
)
INTERVAL = 0.005
RUN = '''const r = await tools.bash({command: "sleep 0.5; printf probe-shell"});
if (r.exit_code !== 0 || r.output !== "probe-shell") throw Error(JSON.stringify(r));
await tools.write({path: "proof.txt", content: "probe-ok"});'''
BOOT = '''
import os, sys
pid_file, cgroup_procs, binary = sys.argv[1:]
with open(pid_file, 'w') as f:
    f.write(str(os.getpid()))
if cgroup_procs:
    with open(cgroup_procs, 'w') as f:
        f.write(str(os.getpid()))
os.execv(binary, [binary, '--lite'])
'''


def local_tls(directory, openssl, bundle_path):
    def make(*args):
        subprocess.run([openssl, *args], cwd=directory, check=True, capture_output=True)

    make('req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '1', '-subj', '/CN=Lite RSS Probe CA',
         '-keyout', 'ca.key', '-out', 'ca.crt')
    make('req', '-new', '-newkey', 'rsa:2048', '-nodes', '-subj', '/CN=127.0.0.1',
         '-keyout', 'server.key', '-out', 'server.csr')
    (directory / 'server.ext').write_text('subjectAltName=IP:127.0.0.1\nextendedKeyUsage=serverAuth\n')
    make('x509', '-req', '-days', '1', '-in', 'server.csr', '-CA', 'ca.crt', '-CAkey', 'ca.key',
         '-set_serial', '1', '-extfile', 'server.ext', '-out', 'server.crt')
    ca = directory / 'bundle.pem'
    ca.write_bytes(bundle_path.read_bytes() + b'\n' + (directory / 'ca.crt').read_bytes())
    tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    tls.load_cert_chain(directory / 'server.crt', directory / 'server.key')
    return tls, ca


@contextmanager
def memory_cgroup(parent):
    if parent is None:
        yield None
        return
    if 'memory' not in (parent / 'cgroup.subtree_control').read_text().split():
        raise ValueError(f'{parent}: memory controller is not delegated to child cgroups')
    group = Path(tempfile.mkdtemp(prefix='nib-lite-rss-', dir=parent))
    try:
        with (group / 'memory.peak').open('r+', buffering=1) as peak:
            yield group / 'cgroup.procs', peak
    finally:
        group.rmdir()


def descendants(root):
    seen, pending = set(), [root]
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


def tree_memory(root, cgroup_procs):
    pids = descendants(root) if cgroup_procs is None else map(int, cgroup_procs.read_text().split())
    snapshots = []
    for pid in pids:
        try:
            snapshots.append(memory(pid))
        except (FileNotFoundError, ProcessLookupError, KeyError):
            # The process exited or shed its address space before smaps was read.
            pass
    return tuple(map(sum, zip(*snapshots))), len(snapshots)


def active_trial(binary, cols, rows, tls, namespace, cgroup_parent):
    with tempfile.TemporaryDirectory(prefix='nib-lite-turn-') as directory:
        home = Path(directory)
        env = dict(HOME=directory, NIB_HOME=directory + '/nib', TERM='xterm-256color', LANG='C.UTF-8',
                   PATH='/usr/bin:/bin', NIB_PROVIDER='openai', NIB_MODEL='gpt-6.2-sol')
        mock = Mock('responses', custom_run=True, code=RUN, tls=tls)
        env.update(OPENAI_API_KEY=mock.key, NIB_BASE_URL=mock.url)
        reply_phase = 'first_request_until_mock_replies'
        serve = mock.serve

        def delayed_reply(handler, body):
            nonlocal reply_phase
            first = len(mock.requests) == 1
            if not first:
                reply_phase = 'after_mock_receives_followup'
            time.sleep(0.2)
            if first:
                reply_phase = 'run_and_followup_request'
            return serve(handler, body)

        mock.serve = delayed_reply
        try:
            with memory_cgroup(cgroup_parent) as group:
                cgroup_procs, peak = group or (None, None)
                pid_file = home / 'pid'
                bwrap, *options = namespace
                args = [*options, sys.executable, '-c', BOOT, str(pid_file),
                        str(cgroup_procs) if cgroup_procs else '', str(binary)]
                with launch(bwrap, args, directory, env, cols, rows) as term:
                    term.until(PROMPT)
                    root = int(pid_file.read_text())
                    time.sleep(1)
                    before = memory(root)
                    if peak is not None:
                        # The reset is tied to the open file description used for the read.
                        peak.write('0\n')
                        peak.flush()
                    samples = defaultdict(list)
                    stamps = []
                    failures = []
                    stop = threading.Event()

                    def sample():
                        try:
                            while not stop.is_set():
                                start = time.monotonic()
                                phase = reply_phase
                                values, count = tree_memory(root, cgroup_procs)
                                if count:
                                    stamps.append(start)
                                    samples['whole_turn'].append((values, count))
                                    if phase == reply_phase:
                                        samples[phase].append((values, count))
                                    if count > 2:
                                        samples['tool_descendants_live'].append((values, count))
                                stop.wait(max(0, INTERVAL - (time.monotonic() - start)))
                        except Exception as error:
                            failures.append(error)

                    worker = threading.Thread(target=sample)
                    term.send(b'Measure one local tool turn.\n')
                    worker.start()
                    try:
                        output = term.until(b'mock answer')
                        term.until(PROMPT)
                        if peak is not None:
                            peak.seek(0)
                            cgroup_peak = int(peak.read()) / 1024
                    finally:
                        stop.set()
                        worker.join()
                    if failures:
                        raise failures[0]
                    after = memory(root)
                    assert not mock.errors and len(mock.requests) == 2, mock.errors
                    proof = home / 'proof.txt'
                    assert b'Run 1' in output and proof.is_file() and proof.read_text() == 'probe-ok', output
                    assert descendants(root) == {root}
                    assert samples['tool_descendants_live'], samples.keys()
                    for phase in ('first_request_until_mock_replies', 'run_and_followup_request',
                                  'after_mock_receives_followup'):
                        assert samples[phase], samples.keys()
        finally:
            mock.close()
    result = {'startup_idle': dict(zip(KEYS, before)), 'post_turn_idle': dict(zip(KEYS, after))}
    for phase, readings in sorted(samples.items()):
        result[phase + '_sampled_max'] = dict(zip(KEYS, map(max, zip(*(values for values, _ in readings)))))
    if cgroup_parent is not None:
        result['whole_turn_cgroup_peak'] = {'charged': cgroup_peak}
    result['sampling'] = dict(count=len(stamps), max_processes=max(count for _, count in samples['whole_turn']),
                              max_gap_ms=round(max(b - a for a, b in zip(stamps, stamps[1:])) * 1000, 2))
    return result


def measure(binary, cols, rows, trials, cgroup_parent):
    openssl = shutil.which('openssl')
    bwrap = shutil.which('bwrap')
    bundle_path = next((Path(p) for p in CA_BUNDLES if Path(p).is_file()), None)
    if not (openssl and bwrap and bundle_path):
        raise SystemExit('--active-turn requires openssl, bubblewrap, and a system CA bundle')
    try:
        with tempfile.TemporaryDirectory(prefix='nib-lite-tls-') as directory:
            tls, ca = local_tls(Path(directory), openssl, bundle_path)
            namespace = [bwrap, '--die-with-parent', '--bind', '/', '/', '--dev-bind', '/dev', '/dev',
                         '--ro-bind', str(ca), str(bundle_path), '--']
            runs = [active_trial(binary, cols, rows, tls, namespace, cgroup_parent) for _ in range(trials)]
    except subprocess.CalledProcessError as error:
        raise SystemExit(f'Could not make TLS fixture: {error.stderr.decode(errors="replace")}') from error
    except (OSError, ValueError) as error:
        raise SystemExit(f'Lite Turn probe failed: {error}') from error
    print(f'{binary}: {trials} trial(s), {cols}x{rows} PTY, local HTTPS, memory in KiB')
    for phase in runs[0]:
        fields = {k: [run[phase][k] for run in runs] for k in runs[0][phase]}
        medians = {k: median(values) for k, values in fields.items()}
        print(f'{phase}: median={medians}; trials={fields}')
    if cgroup_parent is None:
        print('No cgroup peak measured; sampled maxima can miss short-lived allocations and processes.')
