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

## Phase 3: directory filter pruning

The walker now rejects nonmatching basename-only file names before copying
and sorting directory entries. For slash-containing patterns, a literal
complete-directory prefix allows unrelated subtrees to be skipped. Brace
expansion and escaped separators disable prefix pruning. For searches rooted
at the ignore-rule top, the two relative path representations share storage.
The final matcher, ignore rules, deny paths, symlink policy and depth-first
name order are unchanged; directory-inclusive walks do not prune directories
on a file filter. Explicit single-file roots retain their existing behavior.

Two 100-Run-per-arm repetitions with reversed binary order, extended warm
fixtures on ext4, CPUs 0–3. Cells are unprobed Run P50/P95/P99 (ms); calls/s.
Raw and summary reports: `/tmp/nib-search-phase3-{before,after}-{a,b}/`.

| Workload | Before A | After A | Before B | After B |
| --- | ---: | ---: | ---: | ---: |
| grep_small_miss | 1.090/1.431/1.586; 890.8 | 1.077/1.313/1.426; 927.1 | 1.079/1.356/1.426; 906.7 | 1.080/1.356/1.662; 893.0 |
| glob_large_all | 2.062/2.496/2.768; 471.2 | 1.904/2.436/2.755; 513.3 | 1.986/2.432/3.016; 490.2 | 1.970/2.471/2.846; 497.9 |
| glob_large_limited | 0.574/0.736/0.806; 1727.5 | 0.553/0.676/0.702; 1797.0 | 0.549/0.685/0.753; 1780.6 | 0.560/0.696/0.855; 1757.4 |
| glob_many_prefix | 5.247/5.849/6.187; 187.6 | 0.593/0.735/0.812; 1684.2 | 5.154/5.803/6.101; 192.4 | 0.595/0.745/0.809; 1671.0 |
| grep_many_prefix_miss | 4.876/5.568/5.813; 201.4 | 0.825/1.098/1.238; 1169.1 | 5.096/7.394/8.327; 182.4 | 0.827/1.066/1.159; 1174.5 |
| glob_many_name_miss | 5.562/6.368/6.608; 178.2 | 3.178/3.606/3.993; 311.0 | 5.736/7.100/8.220; 169.8 | 3.209/3.666/4.020; 307.8 |
| grep_many_miss | 19.468/21.427/22.659; 50.7 | 22.859/29.402/30.780; 42.8 | 19.772/21.827/25.318; 49.9 | 22.743/28.486/30.432; 42.9 |
| grep_many_limited | 7.759/8.387/8.621; 128.3 | 7.101/9.247/9.510; 136.5 | 7.820/8.512/9.373; 126.5 | 7.052/9.183/9.532; 137.1 |
| glob_many_all | 13.784/14.854/16.612; 71.8 | 13.464/14.672/18.842; 72.9 | 13.816/14.796/16.590; 71.6 | 13.484/14.776/16.369; 73.2 |

For the 10k-file prefix query, entries visited fall from 10,316 to 348;
traced walk median in repetition B falls from 4.059 to 0.134 ms for glob.
The complete Run is about 8.7x faster. Root-wide limited grep still enumerates
all candidates; prefix pruning is not a substitute for streaming enumeration.

There is a repeatable regression in the mixed suite for the exhaustive 10k-file
miss (roughly 15–17% higher Run median and higher tails). Two narrower variants
that retained the old path allocation order, with and without early basename
filtering, also showed the mixed-suite regression; their reports are at
`/tmp/nib-search-phase3-v{2,3}-*/`. In an isolated miss-only ABBA measurement,
Run medians were 18.973, 19.101, 19.028 and 19.524 ms respectively; P95s were
19.930, 19.832, 19.787 and 22.354 ms. Thus the isolated query does not reproduce
the regression. The cause of the mixed-workload sensitivity remains open;
allocator history is a hypothesis, not established attribution. Keep the
original pruning variant for its demonstrated selective-query improvements
and retain the mixed suite as a guard for the next streaming experiment.
Do not claim a universal search speedup.

Validation: 824 unit tests passed (1 skipped), file e2e 12/12, at-file e2e,
Python benchmark statistics 5/5, ReleaseFast build. The differential walk test
compares filtered walks with an unfiltered ordered reference across nested
roots, ignore rules, denied files, braces, classes, escaped separators,
limits and directory-inclusive mode.

## Phases 4–6: incremental scanning, line materialization and worker budget

The ordered walker now accepts a sink. Grep scans the first 64 candidates,
then batches of up to 2,048 if more are needed. Each batch is collected in
walk order before enumeration resumes. Once the limit is reached, a further
candidate marks the result conservatively truncated and stops the walk.
The candidate/result-slot arrays are bounded; paths still reside in the search
arena, so exhaustive enumeration is not yet constant-memory. The walker and
scanner do not overlap; this deliberately avoids a cross-thread producer queue.

Line tables now extend only through the last matched line and requested
following context, including the lookahead newline. This avoids indexing the
unmatched tail of large files. It preserves byte columns, Unicode and CRLF
handling; the actual matching and file-size limit are unchanged.

The initial batching experiment recreated threads for each batch, yielding a
large limited-query gain but exhaustive-query regressions (`/tmp/nib-search-phase4-*`).
The second variant reused threads and scratch within each query and added
partial line materialization (`/tmp/nib-search-final-*`); it still had small
query and large exhaustive overhead. The retained implementation uses the
caller as a scanner and shares a process-wide nonblocking budget of seven
additional scan threads. Each query reuses its own workers, regex contexts,
scratch and arena capacity across batches; if no reservation is available,
the caller scans without waiting for another query. Thus eight simultaneous
callers can use at most 15 scan threads rather than 64 dedicated scan threads.
There is no persistent cross-query worker pool, no index, and no file cache.

The walk probe now excludes sink time to avoid double counting scan/collect
intervals. Files listed counts emitted candidates, including a final candidate
used solely to establish truncation. Worker count reports actual per-query
workers, not batch dispatches. The benchmark uses the same fixtures and outer
clock boundaries as before.

Two reversed-order 100-Run-per-arm comparisons with phase 3, extended warm
fixtures, CPUs 0–3. Cells are unprobed Run P50/P95/P99 (ms); calls/s.
Raw and summary data: `/tmp/nib-search-p6-{before,after}-{a,b}/`.

| Workload | Before A | After A | Before B | After B |
| --- | ---: | ---: | ---: | ---: |
| grep_small_miss | 0.803/0.933/1.009; 1236.2 | 0.796/0.924/1.059; 1228.9 | 0.836/1.004/1.155; 1164.8 | 0.825/0.994/1.104; 1179.6 |
| grep_large_miss | 3.499/4.411/4.517; 279.1 | 3.569/4.317/4.543; 275.2 | 3.633/4.386/4.762; 269.5 | 3.632/4.514/4.900; 268.6 |
| grep_large_rare_regex | 4.740/5.810/7.106; 205.4 | 4.778/5.996/7.089; 203.3 | 5.011/6.568/7.161; 194.7 | 4.897/5.697/6.817; 200.1 |
| grep_large_limited | 1.863/2.116/2.318; 529.5 | 1.107/1.440/1.562; 874.2 | 1.932/2.314/2.503; 507.4 | 1.139/1.465/2.883; 828.3 |
| grep_many_prefix_miss | 0.991/1.224/1.304; 983.7 | 0.930/1.181/1.741; 1017.6 | 1.061/1.277/1.329; 937.0 | 0.970/1.162/1.363; 1013.7 |
| grep_many_miss | 19.272/20.680/20.881; 51.9 | 19.414/22.913/25.131; 51.0 | 19.819/21.898/24.214; 49.8 | 19.856/25.048/26.191; 49.2 |
| grep_many_limited | 6.372/7.170/7.494; 154.5 | 1.177/1.381/1.575; 833.1 | 6.695/7.506/8.215; 148.2 | 1.201/1.450/1.536; 815.8 |
| glob_many_all | 12.584/14.065/15.935; 78.5 | 13.235/14.744/19.625; 74.3 | 13.112/15.406/18.905; 75.1 | 13.525/15.937/20.173; 71.9 |
| grep_big_miss | 33.658/37.994/41.212; 29.3 | 33.094/37.548/38.469; 29.8 | 34.297/41.424/42.927; 28.5 | 33.953/38.076/40.571; 29.1 |
| grep_big_limited | 75.992/78.883/80.997; 13.2 | 25.463/28.142/29.962; 38.6 | 78.913/86.185/87.227; 12.6 | 26.455/29.135/30.844; 37.5 |
| grep_large_regex_no_prefilter | 5.036/5.866/6.171; 196.1 | 5.254/6.217/6.777; 186.3 | 5.273/6.337/7.053; 185.9 | 5.279/6.241/6.959; 184.8 |
| grep_small_concurrent8 | 3.643/4.136/4.682; 2185.1 | 2.603/3.226/3.471; 2995.3 | 3.685/4.274/5.565; 2115.4 | 2.666/3.221/3.598; 2932.4 |

In repetition B the 10k-file limited query lists 10000 vs 65 candidates; the walk median is 5.104 vs 0.184 ms. The large-file limited query's summed materialization median is 210.759 vs 0.030 ms. The concurrent small grep throughput improves about 38%; exhaustive medians are close to baseline, but some tails (notably 10k miss) remain worse. Do not claim all regressions have been eliminated.

The staged approach is retained instead of introducing a persistent global
pool or index: its main gains are reproducible and the additional complexity
of those designs has not been justified. Cold-cache and peak RSS experiments,
true overlapping enumeration, alternation-aware prefiltering and remaining
mixed-workload tails are deferred, not claimed as completed improvements.

Validation: 827 unit tests passed (1 skipped), file e2e 12/12, sandbox e2e
15/15, at-file e2e, Python benchmark statistics 5/5, ReleaseFast production
build. Added tests for ordered multi-batch results, cancellation and worker
reservation release, and bounded line/context materialization.
