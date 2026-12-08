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

## Phase 1: literal matching without regex setup

Case-sensitive literal searches no longer create a parent QuickJS regex
runtime, compile escaped text, or allocate worker regex runtimes/capture
scratch. The existing byte finder, binary check, line/context extraction,
ordering and limits remain unchanged. Case-insensitive literal and all
regex searches retain the existing matcher.

Two 100-Run-per-arm repetitions before and after, same ten workloads and
CPU affinity, warm local ext4 data. Raw reports at
`/tmp/nib-search-phase{0,1}-{a,b}/`. The cells show **unprobed Run
P50/P95/P99 in ms; calls/s**.

| Workload | Before A | After A | Before B | After B |
| --- | ---: | ---: | ---: | ---: |
| grep_small_miss | 0.844/0.943/1.071; 1169 | 0.816/0.927/1.033; 1213 | 0.900/1.088/1.199; 1090 | 0.829/1.003/1.156; 1187 |
| grep_small_limited | 0.840/0.924/1.142; 1170 | 0.794/0.954/1.080; 1237 | 0.895/1.040/1.201; 1104 | 0.802/0.915/1.022; 1230 |
| grep_large_miss | 3.520/4.473/4.609; 278 | 3.484/3.787/4.375; 283 | 3.663/4.454/4.616; 268 | 3.525/3.728/4.311; 281 |
| grep_large_rare_regex | 4.498/5.040/5.976; 218 | 4.644/5.245/5.559; 212 | 4.771/6.075/6.919; 203 | 4.767/5.864/6.564; 204 |
| grep_large_limited | 1.949/2.284/2.354; 506 | 1.951/2.343/2.475; 504 | 2.050/2.414/2.833; 482 | 1.970/2.448/2.723; 495 |
| glob_large_all | 2.042/2.318/2.457; 485 | 2.065/2.435/2.513; 475 | 2.127/2.438/2.632; 464 | 2.127/2.489/2.718; 465 |
| glob_large_limited | 0.571/0.724/0.740; 1771 | 0.577/0.730/0.810; 1708 | 0.578/0.714/0.758; 1709 | 0.596/0.738/0.806; 1668 |
| grep_single_literal | 0.455/0.547/0.591; 2154 | 0.416/0.538/0.587; 2310 | 0.450/0.571/0.640; 2143 | 0.436/0.540/0.577; 2269 |
| grep_large_regex_no_prefilter | 84.844/91.092/94.292; 12 | 94.107/99.213/102.771; 11 | 89.047/95.571/97.294; 11 | 94.087/99.929/102.752; 11 |
| grep_small_concurrent8 | 3.960/4.318/4.579; 2007 | 3.862/4.537/4.871; 2040 | 4.197/4.950/6.154; 1853 | 3.881/4.649/5.489; 2017 |

The traces confirm literal compile and worker initialization intervals are
now zero. Small limited and single-file literal Runs improve in both
repetitions; large scans change little. Concurrent small miss throughput
increases modestly. The non-prefiltered regex control became roughly 6–11%
slower in these sequential measurements, and unrelated glob tails also vary.
The experiments were not interleaved between binaries; the sampled load and
frequency are not controlled. Do not attribute the regex difference to this
change without an interleaved comparison. The direct evidence is the removed
setup work, not a broad throughput claim.

Validation: 821 unit tests passed (1 skipped), file e2e 12/12, sandbox e2e
15/15, scheduler benchmark tests 3/3, Python benchmark statistics 5/5 and
scheduler statistics 3/3. ReleaseFast production build passed.

## Phase 2: conservative regex prefilter

`regex_prefilter.zig` extracts the longest proven mandatory ASCII substring
from concatenation, ordinary and noncapturing groups, and positive-minimum
quantifiers. Optional atoms do not contribute their literal; alternatives
contribute no candidate unless a mandatory literal occurs outside them.
Unsupported syntax (including lookaround, backreferences, inline modifiers,
non-ASCII pattern bytes and excessive nesting) falls back to the previous
anchored-prefix shortcut when applicable, otherwise to unfiltered QuickJS.
Case-insensitive queries remain unfiltered. QuickJS still compiles and verifies
all candidate files; the analyzer does not replace the regex engine.

Two 100-Run-per-arm repetitions with the before/after binaries in reversed
order, using the same six workloads. The final build includes the compatible
anchored-prefix fallback added after those repetitions; a further 100-Run
measurement checked it. All timings are unprobed Run P50/P95/P99 (ms); calls/s.
The historical `no_prefilter` workload name denotes the case the old shortcut
could not analyze, not a switch disabling the new analyzer.

| Workload | Before A | After A | Before B | After B | Final |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| grep_small_miss | 0.825/0.969/0.990; 1198.6 | 0.889/1.000/1.085; 1129.4 | 0.887/1.091/1.115; 1102.2 | 0.955/1.117/1.241; 1032.7 | 0.790/0.929/0.987; 1231.5 |
| grep_large_miss | 3.514/3.847/4.439; 280.5 | 3.638/4.403/4.646; 269.9 | 3.744/4.531/4.823; 263.2 | 3.981/4.796/4.882; 240.6 | 3.405/4.270/4.368; 287.5 |
| grep_large_rare_regex | 4.548/5.207/5.853; 216.5 | 4.606/4.867/5.977; 215.8 | 4.814/6.022/6.678; 204.2 | 4.951/6.326/6.648; 191.0 | 4.424/5.631/5.860; 220.7 |
| grep_large_regex_no_prefilter | 90.731/93.744/95.956; 11.0 | 5.272/6.045/6.589; 187.2 | 96.195/101.911/103.368; 10.4 | 5.515/6.909/7.148; 173.4 | 5.178/6.054/6.298; 190.3 |
| grep_large_regex_alternation | 133.884/136.841/138.809; 7.5 | 127.150/133.381/134.921; 7.8 | 142.358/153.123/155.902; 7.0 | 139.947/167.831/170.693; 6.9 | 141.758/144.806/146.908; 7.0 |
| grep_large_regex_suffix | 1.733/1.884/1.954; 572.0 | 1.819/1.974/2.072; 542.1 | 1.862/2.046/2.201; 529.3 | 1.944/2.163/2.662; 506.4 | 1.658/1.762/1.824; 598.0 |

The newly filtered rare regex improves roughly 17x in both repetitions.
Alternation with no shared mandatory literal remains slow; no claim is made
that arbitrary regex searches are faster. Controls varied across runs, and
repetition B overlapped local correctness tests, so small differences and tail
regressions there cannot be attributed to the analyzer. The final standalone
measurement confirms the dominant improvement. Raw and summary files are at
`/tmp/nib-search-phase2-{before-a,after-a,before-b,after-b,final}/`.
The runner now accepts `--binary` and records its SHA-256 for reproducible
comparisons; for supplied binaries the environment's commit/diff describe
the runner checkout, not necessarily the binary source.

Validation: 823 unit tests passed (1 skipped), including a differential
necessary-substring check against QuickJS over generated patterns and both
byte and UTF-16 input, file e2e 12/12, sandbox e2e 15/15, Python benchmark
statistics 5/5, and ReleaseFast builds. Next: reduce directory work on limited
queries, then avoid full line-table construction when only early matches are
needed. Alternation-aware multi-literal filtering remains a separate experiment.
