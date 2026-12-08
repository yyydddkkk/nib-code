# Search performance experiments

The goal is lower local search latency and bounded resource use without changing
the tool result contract or adding a runtime dependency. The reference design is
ripgrep's [ignore](https://github.com/BurntSushi/ripgrep/tree/master/crates/ignore)
and [grep-searcher](https://github.com/BurntSushi/ripgrep/tree/master/crates/searcher)
separation, with [memchr](https://github.com/BurntSushi/memchr) as a reference for
literal search. [Zoekt](https://github.com/sourcegraph/zoekt/blob/main/doc/design.md)
is an indexed alternative, not the current design: worktrees can change between
any two queries.

## Phase 0: attribution

The real-tool benchmark now records internal search phases only in its traced
arm. The production build compiles the probes out. The outer clock definitions
and original fixture cases remain unchanged.

- Walk: root resolution, ignore rules, directory enumeration, sorting, listing.
  Entries visited counts directory entries returned by the iterator, including
  entries in the last directory whose names were enumerated but not consumed.
  Files listed counts candidates emitted by the walk.
- Compile: parent regex engine initialization, source preparation, compilation.
- Scan wall: worker dispatch through join.
- Collect: final ordered result assembly, excluding tool JSON encoding.
- Worker init, read, match and materialize: **sums of elapsed intervals across
  workers**. They overlap in wall time and must not be added to scan wall.
  Worker init excludes parent compile and scratch allocation. Read includes
  open/allocation; files scanned counts attempted reads; bytes read counts
  successful full buffers, not disk I/O or bytes actually examined by a matcher.
  Match includes binary checks, prefilter and decoding; materialize covers
  line tables, clipping and context.
- All timing summaries use nearest-rank P50/P95/P99 in milliseconds; counts
  report min/mean/max per call. No probes run in the throughput arm.

The extended fixtures (`--extended`) add 10,000 × 4 KiB files and 64 × 4 MiB
files, separating directory overhead from data volume. Single-file literal and
regex without the current prefilter shortcut are part of the default suite.
Cold-cache, RSS, more varied encoding and directory fixtures remain future
measurement work; do not treat these warm-cache results as universal.

```sh
python3 scripts/bench_tools.py --samples 100 --warmups 10 --output /tmp/nib-search
python3 scripts/bench_tools.py --extended --samples 100 --warmups 10 --output /tmp/nib-search-extended
python3 scripts/bench_search_reference.py --output /tmp/nib-search-rg.json
```

The optional ripgrep reference uses the same compatible fixtures and validates
the result set, but measures **fresh processes** with stdout capture, JSON
events for grep and paths for glob. It uses four threads, hidden paths enabled,
and honors the fixture ignore file. It does not implement nib's global ordered
limit, JS result schema, or sandbox behavior; it excludes limited cases. Do
not interpret the numbers as a like-for-like engine speed comparison.

### Baseline

2026-12-07, Linux, Core 5 220H, Zig 0.17, ReleaseFast, CPUs 0–3, ext4, warm
fixtures. Two repetitions of ten selected cases, 100 Runs per probe arm,
10 warmups. Raw logs and full summaries:
`/tmp/nib-search-phase0-{a,b}/` on the measurement host.

Selected **traced** phase medians from repetition B (ms):

| Workload | Host | Walk | Compile | Scan wall | Worker init sum | Read sum | Match sum | Materialize sum | Mean files scanned |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Single literal | .079 | .005 | .019 | .012 | 0 | .006 | .002 | .003 | 1 |
| Small miss | .433 | .048 | .013 | .319 | .066 | .172 | .072 | 0 | 64 |
| Large miss | 3.305 | .587 | .016 | 2.631 | .088 | 5.202 | 3.993 | 0 | 1024 |
| Large rare regex | 4.776 | .665 | .020 | 4.024 | .104 | 5.615 | 8.242 | .013 | 1024 |
| Large regex without prefilter | 83.329 | .719 | .028 | 82.517 | .113 | 5.907 | 321.956 | .013 | 1024 |
| Large limited | 1.337 | .660 | .019 | .581 | .099 | .206 | .256 | .638 | 34.88 |
| Large glob all | .663 | .581 | 0 | 0 | 0 | 0 | 0 | 0 | 0 |

The small literal compilation and per-worker runtime setup are avoidable.
For limited queries the full walk lists 1,024 files even though only about
35 are scanned. The largest observed issue is the regex whose mandatory
literal is not extracted by the present shortcut: both repetitions show
roughly 80–83 ms call medians vs 4.7–4.9 ms for the prefilted rare regex.
Ripgrep's optional reference on this fixture had a 6.33 ms process median
(raw sample report `/tmp/nib-search-reference.json`). The two engines use
different regex semantics, so a broader prefilter must be conservative,
with a fallback to QuickJS. This is a reason to prioritize prefilter
analysis before a new regex engine or index.

A 10-Run-per-arm extended smoke measurement (not enough for a reliable P99)
found a 5.51 ms walk median for the 10k-file limited query, despite scanning
only 34 files on average. The 256 MiB limited query instead spent 195 ms
summed across workers building snippets/line tables. Raw data:
`/tmp/nib-search-extended/`. These are independent candidates for the walker
and line-materialization experiments.

## Next experiments

1. Skip regex initialization for case-sensitive literal searches; leave
   matching, Unicode, columns and ordering unchanged.
2. Extend conservative required-literal analysis and measure both regex
   arms. Do not assume a regex is a literal based only on its spelling.
3. Reduce directory allocation and prune provably irrelevant subtrees.
4. Stream ordered file candidates into bounded scan work. Stop only after
   the ordered prefix reaches the limit; preserve current truncation behavior.
5. Evaluate shared worker budgets and scratch reuse only after measuring
   concurrent workloads. No persistent content index or cache yet.

Use repeated probe-off Run timings for performance decisions, with traced
phases for attribution. Do not optimize based on a single run or compare
timings from different fixture configurations as an A/B result.
