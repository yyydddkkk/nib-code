"""Run balanced E2E groups concurrently on one runner, with one log per script."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import json
from pathlib import Path
import re
import subprocess
import sys
import time

from ci_matrix import MACOS_GROUPS


def load_groups(matrix):
    groups = [entry['test'].split() for entry in json.loads(matrix)['include']]
    if not 1 <= len(groups) <= MACOS_GROUPS or not all(groups):
        raise ValueError(f'Expected one to {MACOS_GROUPS} nonempty groups')
    tests = [test for group in groups for test in group]
    if len(tests) != len(set(tests)):
        raise ValueError('Duplicate e2e test')
    if not all(re.fullmatch(r'tests/test_\w+\.py', test) and Path(test).is_file() for test in tests):
        raise ValueError('Invalid or missing e2e test')
    return groups


def run_group(tests, logs):
    failed = []
    for test in tests:
        print(f'Running {test}', flush=True)
        started = time.monotonic()
        log = logs / (Path(test).name + '.log')
        with log.open('wb') as output:
            result = subprocess.run([sys.executable, '-B', '-u', test],
                                    stdout=output, stderr=subprocess.STDOUT)
        print(f'Duration: {test} {time.monotonic() - started:.1f}s', flush=True)
        if result.returncode:
            failed.append((test, result.returncode, log))
    return failed


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('matrix')
    args = parser.parse_args()
    try:
        groups = load_groups(args.matrix)
    except (ValueError, KeyError, TypeError, AttributeError) as error:
        parser.error(str(error))

    logs = Path('e2e-logs')
    logs.mkdir(exist_ok=True)
    with ThreadPoolExecutor(max_workers=len(groups)) as pool:
        results = list(pool.map(lambda group: run_group(group, logs), groups))
    failed = [failure for result in results for failure in result]
    for test, status, log in failed:
        print(f'FAIL: {test} (exit {status})\n{log.read_text(errors="replace")}', flush=True)
    print(f'{sum(map(len, groups))} scripts, {len(failed)} failed ({len(groups)} groups)', flush=True)
    return bool(failed)


if __name__ == '__main__':
    sys.exit(main())
