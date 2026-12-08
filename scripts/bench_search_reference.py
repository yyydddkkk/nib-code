#!/usr/bin/env python3
"""Measure ripgrep processes on the real-tool benchmark's compatible search cases."""

import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import time

from bench_tools import TREE_SIZES, ROOT, distribution, environment, file_name, fixtures


def cases():
    for tree, (count, _) in TREE_SIZES.items():
        root = f"tree-{tree}"
        base = ["--no-config", "--hidden", "--glob", "*.zig", "--threads", "4"]
        yield f"grep_{tree}_miss", base + ["--json", "-F", "BENCH_MISSING_TOKEN", root], []
        yield f"grep_{tree}_rare_regex", base + ["--json", "^BENCH_RARE_[0-9]{4}$", root], [
            (file_name(tree, count - 1), 2, f"BENCH_RARE_{count - 1:04}")]
        yield f"glob_{tree}_all", base + ["--files", root], [file_name(tree, i) for i in range(count)]
    yield "grep_large_regex_no_prefilter", base + [
        "--json", "(?:BENCH_RARE_[0-9]{4})$", "tree-large"], [
            (file_name("large", 1023), 2, "BENCH_RARE_1023")]


def validate(process, name, expected):
    if name.startswith("glob"):
        actual = sorted(process.stdout.decode().splitlines())
        code = 0
    else:
        actual = []
        for line in process.stdout.splitlines():
            row = json.loads(line)
            if row["type"] == "match":
                data = row["data"]
                actual.append((data["path"]["text"], data["line_number"], data["lines"]["text"].rstrip("\n")))
        actual.sort()
        code = 0 if expected else 1
    if process.returncode != code or actual != expected:
        raise RuntimeError(f"{name}: unexpected ripgrep result (exit {process.returncode})")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--samples", type=int, default=100)
    parser.add_argument("--warmups", type=int, default=10)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--cpus", help="Linux logical CPUs; default: first four allowed CPUs")
    args = parser.parse_args()
    if args.samples < 1 or args.warmups < 0:
        parser.error("invalid sample or warmup count")
    if hasattr(os, "sched_setaffinity"):
        cpus = {int(x) for x in args.cpus.split(",")} if args.cpus else set(sorted(os.sched_getaffinity(0))[:4])
        os.sched_setaffinity(0, cpus)
    elif args.cpus:
        parser.error("--cpus requires sched_setaffinity")
    rg = shutil.which("rg")
    if not rg:
        parser.error("ripgrep is required for this optional reference")
    before = environment()
    workloads = list(cases())
    timings = {name: [] for name, _, _ in workloads}
    fixture_dir = ROOT / ".zig-cache"
    fixture_dir.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="nib-search-reference-", dir=fixture_dir) as tmp:
        root = Path(tmp)
        work, home = root / "work", root / "home"
        work.mkdir()
        home.mkdir()
        fixtures(work)
        env = {"PATH": os.defpath, "HOME": str(home), "LC_ALL": "C"}
        version = subprocess.check_output([rg, "--version"], env=env, text=True)
        for round in range(args.samples + args.warmups):
            for offset in range(len(workloads)):
                name, command, expected = workloads[(round + offset) % len(workloads)]
                start = time.monotonic_ns()
                process = subprocess.run([rg, *command], cwd=work, env=env, capture_output=True)
                elapsed = time.monotonic_ns() - start
                validate(process, name, expected)
                if round >= args.warmups:
                    timings[name].append(elapsed)
        filesystem = subprocess.check_output(["df", "-T" if os.uname().sysname == "Linux" else "-P", tmp],
                                             text=True, env=env)
    result = dict(
        version=version, before=before, after=environment(), filesystem=filesystem,
        samples=args.samples, warmups=args.warmups,
        workloads=[dict(name=name, command=command, process=distribution(timings[name]),
                        calls_per_second=len(timings[name]) * 1e9 / sum(timings[name]),
                        samples_ns=timings[name]) for name, command, _ in workloads])
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(result, indent=2) + "\n")
    for row in result["workloads"]:
        print(row["name"], row["process"])


if __name__ == "__main__":
    main()
