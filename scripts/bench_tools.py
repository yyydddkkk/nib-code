#!/usr/bin/env python3
"""Benchmark real local tools with synthetic files, no model or network."""

import argparse
import collections
import hashlib
import json
import math
import os
from pathlib import Path
import subprocess
import tempfile
import time

from bench_scheduler import environment, ROOT

TREE_SIZES = {"small": (64, 4096), "large": (1024, 16384)}
EXTENDED_TREE_SIZES = {"many": (10000, 4096), "big": (64, 4 * 1024 * 1024)}
SEARCH_TIMES = ("walk_ns", "compile_ns", "scan_wall_ns", "collect_ns", "worker_init_ns",
                "read_ns", "match_ns", "materialize_ns")
SEARCH_COUNTS = ("entries_visited", "files_listed", "workers", "files_scanned", "bytes_read")
MIB = 1024 * 1024


def file_name(tree, index):
    return f"tree-{tree}/d{index // 32:03}/f{index:04}.zig"


def fixtures(work, extended=False):
    sizes = TREE_SIZES | (EXTENDED_TREE_SIZES if extended else {})
    for tree, (count, size) in sizes.items():
        root = work / f"tree-{tree}"
        root.mkdir()
        (root / ".git").mkdir()
        (root / ".gitignore").write_text("ignored/\n")
        (root / "ignored").mkdir()
        (root / "ignored/bad.zig").write_text("BENCH_MISSING_TOKEN\nBENCH_COMMON\n")
        for i in range(count):
            path = work / file_name(tree, i)
            path.parent.mkdir(exist_ok=True)
            prefix = b"BENCH_COMMON\n"
            if i == count - 1:
                prefix += f"BENCH_RARE_{i:04}\n".encode()
            line = b"const example_value = 12345;\n"
            padding = (line * math.ceil((size - len(prefix)) / len(line)))[:size - len(prefix)]
            path.write_bytes(prefix + padding)
    for size in (256 * 1024, MIB):
        for i in range(8 if size < MIB else 1):
            (work / f"payload-{size}-{i}.txt").write_bytes(bytes([65 + i]) * size)


def workload(name, tool, args, check, calls=1, recorded=False):
    code = (
        f"const invoke=async i=>{{const r=await tools.{tool}({args});"
        f"__benchReceived(i);if(!({check}))throw Error('wrong result '+i);}};"
        f"await Promise.all(Array.from({{length:{calls}}},(_,i)=>invoke(i))); true"
    )
    return dict(name=name, tool=tool, calls=calls, recorded=recorded, code=code)


def workloads(extended=False):
    rows = []
    sizes = TREE_SIZES | (EXTENDED_TREE_SIZES if extended else {})
    for tree, (count, _) in sizes.items():
        path = f"tree-{tree}"
        common = json.dumps([file_name(tree, i) for i in range(32)])
        all_paths = json.dumps([file_name(tree, i) for i in range(count)])
        prefix_index = count // 64 * 32
        prefix = f"d{prefix_index // 32:03}/**/*.zig"
        prefix_paths = json.dumps([file_name(tree, i) for i in range(prefix_index, prefix_index + 32)])
        rows.extend([
            workload(f"glob_{tree}_prefix", "glob",
                     json.dumps(dict(pattern=prefix, path=path, limit=count)),
                     f"!r.truncated && JSON.stringify(r.paths)===JSON.stringify({prefix_paths})"),
            workload(f"grep_{tree}_prefix_miss", "grep",
                     json.dumps(dict(pattern="BENCH_MISSING_TOKEN", path=path, glob=prefix, literal=True)),
                     "r.matches.length===0 && !r.truncated"),
            workload(f"glob_{tree}_name_miss", "glob",
                     json.dumps(dict(pattern="*.missing", path=path, limit=count)),
                     "!r.truncated && r.paths.length===0"),
            workload(f"grep_{tree}_miss", "grep",
                     json.dumps(dict(pattern="BENCH_MISSING_TOKEN", literal=True, path=path, glob="*.zig")),
                     "r.matches.length===0 && !r.truncated"),
            workload(f"grep_{tree}_rare_regex", "grep",
                     json.dumps(dict(pattern="^BENCH_RARE_[0-9]{4}$", path=path, glob="*.zig")),
                     f"r.matches.length===1 && !r.truncated && r.matches[0].path==={json.dumps(file_name(tree, count - 1))}"
                     f" && r.matches[0].line===2 && r.matches[0].text==='BENCH_RARE_{count - 1:04}'"),
            workload(f"grep_{tree}_limited", "grep",
                     json.dumps(dict(pattern="BENCH_COMMON", literal=True, path=path, glob="*.zig", limit=32)),
                     f"r.truncated && JSON.stringify(r.matches.map(m=>m.path))===JSON.stringify({common})"
                     " && r.matches.every(m=>m.line===1 && m.text==='BENCH_COMMON')"),
            workload(f"glob_{tree}_all", "glob",
                     json.dumps(dict(pattern="*.zig", path=path, limit=count)),
                     f"!r.truncated && JSON.stringify(r.paths)===JSON.stringify({all_paths})"),
            workload(f"glob_{tree}_limited", "glob",
                     json.dumps(dict(pattern="*.zig", path=path, limit=32)),
                     f"r.truncated && JSON.stringify(r.paths)===JSON.stringify({common})"),
        ])
    rows.extend([
        workload("grep_single_literal", "grep",
                 '{pattern:"BENCH_COMMON",literal:true,path:"tree-small/d000/f0000.zig"}',
                 "r.matches.length===1 && r.matches[0].line===1 && !r.truncated"),
        workload("grep_large_regex_no_prefilter", "grep",
                 '{pattern:"(?:BENCH_RARE_[0-9]{4})$",path:"tree-large",glob:"*.zig"}',
                 "r.matches.length===1 && r.matches[0].text==='BENCH_RARE_1023' && !r.truncated"),
        workload("grep_large_regex_alternation", "grep",
                 '{pattern:"(?:MISSING_TOKEN|BENCH_RARE_[0-9]{4})$",path:"tree-large",glob:"*.zig"}',
                 "r.matches.length===1 && r.matches[0].text==='BENCH_RARE_1023' && !r.truncated"),
        workload("grep_large_regex_suffix", "grep",
                 '{pattern:"[a-z]+.*example_value",path:"tree-large",glob:"*.zig",limit:32}',
                 "r.matches.length===32 && r.matches.every(m=>m.text.includes('example_value')) && r.truncated"),
        workload("grep_small_concurrent8", "grep",
                 '{pattern:"BENCH_MISSING_TOKEN",literal:true,path:"tree-small",glob:"*.zig"}',
                 "r.matches.length===0 && !r.truncated", calls=8),
        workload("glob_small_concurrent8", "glob",
                 '{pattern:"*.zig",path:"tree-small",limit:64}',
                 "r.paths.length===64 && !r.truncated && r.paths.every(p=>p.endsWith('.zig'))", calls=8),
        workload("bash_builtin", "bash", '{command:":"}', "r.exit_code===0 && r.output===''"),
        workload("bash_external", "bash", '{command:"/bin/echo bench"}',
                 "r.exit_code===0 && r.output==='bench\\n'"),
        workload("bash_concurrent8", "bash", '{command:"printf %s "+i}',
                 "r.exit_code===0 && r.output===String(i)", calls=8),
    ])
    for recorded in (False, True):
        suffix = "record" if recorded else "no_record"
        for size, calls in ((256 * 1024, 1), (MIB, 1), (256 * 1024, 8)):
            rows.append(workload(f"read_{size}_x{calls}_{suffix}", "read",
                                 f'{{path:"payload-{size}-"+i+".txt",limit:1}}',
                                 f"r.next_offset===null && r.text===String.fromCharCode(65+i).repeat({size})",
                                 calls=calls, recorded=recorded))
        rows.append(workload(f"bash_output_1m_{suffix}", "bash",
                             '{command:"cat payload-1048576-0.txt"}',
                             "r.exit_code===0 && r.output==='A'.repeat(1048576)", recorded=recorded))
    return rows


def distribution(values):
    values = sorted(values)
    if not values:
        raise ValueError("empty distribution")
    return dict(n=len(values), **{
        f"p{p}_ms": values[math.ceil(len(values) * p / 100) - 1] / 1e6
        for p in (50, 95, 99)
    })


def aggregate(stream, cases, samples):
    expected = {w["name"]: w for w in cases}
    groups = collections.defaultdict(list)
    seen = set()
    conditions = None
    for line in stream:
        row = json.loads(line)
        if row["kind"] == "conditions":
            if conditions is not None:
                raise ValueError("duplicate conditions")
            conditions = row
            continue
        key = (row["workload"], row["traced"])
        identity = (*key, row["round"])
        w = expected.get(key[0])
        if (row["kind"] != "run" or w is None or type(key[1]) is not bool
                or identity in seen or not 0 <= row["round"] < samples
                or row["calls"] != w["calls"] or row["run_ns"] <= 0
                or not 0 < row["eval_ns"] <= row["run_ns"]
                or row["before_eval_ns"] < 0 or row["record_finish_ns"] < 0
                or row["before_eval_ns"] + row["eval_ns"] + row["record_finish_ns"] != row["run_ns"]
                or row["result_bytes"] <= 0 or (row["record_bytes"] > 0) != w["recorded"]
                or len(row["slots"]) != (w["calls"] if key[1] else 0)):
            raise ValueError(f"invalid sample: {identity}")
        for slot in row["slots"]:
            keys = ["enqueued", "tool_begin", "tool_end"]
            if w["recorded"]:
                keys += ["record_begin", "record_end"]
            keys += ["bridge_begin", "bridge_end", "received"]
            stages = [slot[k] for k in keys]
            if stages[0] <= 0 or stages != sorted(stages) or stages[-1] - stages[0] > row["eval_ns"]:
                raise ValueError(f"invalid call stages: {identity}")
            if w["tool"] in ("grep", "glob"):
                search = slot["search"]
                if (any(type(search[k]) is not int or search[k] < 0 for k in SEARCH_TIMES + SEARCH_COUNTS)
                        or search["walk_ns"] <= 0
                        or search["files_scanned"] > search["files_listed"]
                        or search["walk_ns"] + search["compile_ns"] + search["scan_wall_ns"] + search["collect_ns"]
                        > slot["tool_end"] - slot["tool_begin"]):
                    raise ValueError(f"invalid search stages: {identity}")
        seen.add(identity)
        groups[key].append(row)
    if conditions is None or len(seen) != len(cases) * samples * 2:
        raise ValueError("incomplete samples")
    results = []
    for w in cases:
        name = w["name"]
        off = groups[name, False]
        on = groups[name, True]
        slots = [slot for row in on for slot in row["slots"]]
        seconds = sum(r["run_ns"] for r in off) / 1e9
        results.append(dict(
            workload=name, tool=w["tool"], calls_per_run=w["calls"], recorded=w["recorded"],
            calls_per_second=sum(r["calls"] for r in off) / seconds,
            result_mib_per_second=sum(r["result_bytes"] for r in off) / MIB / seconds,
            result_bytes_per_run=sum(r["result_bytes"] for r in off) / samples,
            record_bytes_per_run=sum(r["record_bytes"] for r in off) / samples,
            run=distribution([r["run_ns"] for r in off]),
            traced_run=distribution([r["run_ns"] for r in on]),
            call=distribution([s["received"] - s["enqueued"] for s in slots]),
            host=distribution([s["tool_end"] - s["tool_begin"] for s in slots]),
            bridge=distribution([s["bridge_end"] - s["bridge_begin"] for s in slots]),
            search={**{k: distribution([s["search"][k] for s in slots]) for k in SEARCH_TIMES},
                    **{k: dict(min=min(s["search"][k] for s in slots),
                               mean=sum(s["search"][k] for s in slots) / len(slots),
                               max=max(s["search"][k] for s in slots)) for k in SEARCH_COUNTS}}
            if w["tool"] in ("grep", "glob") else None,
            record_settle=distribution([s["record_end"] - s["record_begin"] for s in slots]) if w["recorded"] else None,
            record_finish=distribution([r["record_finish_ns"] for r in off]) if w["recorded"] else None,
        ))
    return dict(harness=conditions, workloads=results)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--samples", type=int, default=100)
    parser.add_argument("--warmups", type=int, default=10)
    parser.add_argument("--output", type=Path, default=Path("/tmp/nib-tools-bench"))
    parser.add_argument("--fixture-dir", type=Path, default=ROOT / ".zig-cache")
    parser.add_argument("--cpus", help="Linux logical CPUs; default: first four allowed CPUs")
    parser.add_argument("--workload", action="append", help="exact workload name; repeat to select several")
    parser.add_argument("--extended", action="store_true", help="include 10k small files and 256 MiB in 64 files")
    parser.add_argument("--binary", type=Path, help="reuse an existing ReleaseFast bench-tools executable")
    args = parser.parse_args()
    if args.samples < 1 or args.warmups < 0:
        parser.error("samples must be positive and warmups nonnegative")
    if hasattr(os, "sched_setaffinity"):
        cpus = {int(x) for x in args.cpus.split(",")} if args.cpus else set(sorted(os.sched_getaffinity(0))[:4])
        os.sched_setaffinity(0, cpus)
    elif args.cpus:
        parser.error("--cpus requires sched_setaffinity")
    cases = workloads(args.extended)
    if args.workload:
        if set(args.workload) - {w["name"] for w in cases}:
            parser.error("unknown workload")
        cases = [w for w in cases if w["name"] in args.workload]
    args.output.mkdir(parents=True, exist_ok=True)
    args.fixture_dir.mkdir(parents=True, exist_ok=True)
    raw = args.output / "raw.jsonl"
    # Do not leave an earlier successful summary beside partial data from a failed run.
    report = args.output / "summary.json"
    report.unlink(missing_ok=True)
    build = None
    if args.binary is None:
        build = ["zig", "build", "bench-tools", "-Doptimize=ReleaseFast"]
        subprocess.run(build, cwd=ROOT, check=True)
    binary = (args.binary or ROOT / "zig-out/bin/bench-tools").resolve()
    binary_sha256 = hashlib.sha256(binary.read_bytes()).hexdigest()
    before = environment()
    with tempfile.TemporaryDirectory(prefix="nib-tools-bench-", dir=args.fixture_dir.resolve()) as tmp:
        root = Path(tmp)
        work, home = root / "work", root / "home"
        work.mkdir()
        home.mkdir()
        fixtures(work, args.extended)
        manifest = root / "manifest.json"
        manifest.write_text(json.dumps(cases))
        env = {"PATH": os.defpath, "HOME": str(home), "NIB_HOME": str(home),
               "TMPDIR": str(root), "LC_ALL": "C"}
        command = [str(binary), str(manifest), str(root / "calls.jsonl"), str(home),
                   str(args.samples), str(args.warmups)]
        filesystem = subprocess.check_output(["df", "-T" if os.uname().sysname == "Linux" else "-P", tmp],
                                             text=True, env=env)
        start = time.monotonic_ns()
        with raw.open("w") as stream:
            subprocess.run(command, cwd=work, env=env, stdout=stream, check=True)
        elapsed = time.monotonic_ns() - start
    with raw.open() as stream:
        result = aggregate(stream, cases, args.samples)
    with raw.open("rb") as stream:
        raw_sha = hashlib.file_digest(stream, "sha256").hexdigest()
    result["conditions"] = dict(
        before=before, after=environment(), build=build, command=command, binary_sha256=binary_sha256,
        samples=args.samples, warmups=args.warmups, fixture_filesystem=filesystem,
        fixture_tree_sizes=TREE_SIZES | (EXTENDED_TREE_SIZES if args.extended else {}), manifest=cases, run_and_report_ns=elapsed,
        raw_sha256=raw_sha,
        harness_sha256=hashlib.sha256((ROOT / "src/bench_tools.zig").read_bytes()).hexdigest(),
        runner_sha256=hashlib.sha256(Path(__file__).read_bytes()).hexdigest(),
    )
    report.write_text(json.dumps(result, indent=2) + "\n")
    print(f"Raw data: {raw}\nSummary: {report}\nSandbox: {result['harness']['sandbox']}")
    print(f"{'Workload':35} {'calls/s':>10} {'MiB/s':>9} {'Run p50/p95/p99 (ms)':>29} {'Call p50/p95/p99 (ms)':>29}")
    for row in result["workloads"]:
        def show(key):
            return "/".join(f"{row[key][f'p{p}_ms']:.3f}" for p in (50, 95, 99))
        print(f"{row['workload']:35} {row['calls_per_second']:10.1f} {row['result_mib_per_second']:9.2f} "
              f"{show('run'):>29} {show('call'):>29}")


if __name__ == "__main__":
    main()
