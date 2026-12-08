"""Exercise the experimental Linux x86-64 line interface with a local provider."""

import platform
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'scripts'))
from lite_rss import trial


if __name__ == '__main__':
    if sys.platform != 'linux' or platform.machine() != 'x86_64':
        print('Lite smoke test skipped: requires Linux x86-64')
    else:
        binary = ROOT / 'zig-out/bin/nib'
        trial(binary, 140, 40, binary, check_timing=False)
        print('Lite smoke test passed')
