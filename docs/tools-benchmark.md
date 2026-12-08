# Real-tool benchmark

This benchmark exercises the actual `Tools` dispatch, RunScope, QuickJS bridge,
scheduler, file search engines, read and Bash tools, and optional Recorder.
There is no model, mock tool, HTTP server, provider key, or production change.
The standalone executable is built only by the explicit `bench-tools` step;
the instrumentation is compiled out of normal nib builds.

## Run

On Linux or macOS with Zig 0.17, Python 3.11+, Bash and workspace isolation
available:

```sh
python3 tests/test_bench_tools.py
python3 scripts/bench_tools.py --samples 100 --warmups 10 --output /tmp/nib-tools-bench
```

The runner builds ReleaseFast; it pins itself and its descendants to the first
four allowed logical CPUs on Linux (override with `--cpus 0,1,2,3`). It creates
a synthetic workspace and isolated HOME/NIB_HOME under `.zig-cache`; it does
not use the developer's repositories, configuration or credentials. Override
the storage location with `--fixture-dir`. The Bash tool uses the actual
workspace jail and process helpers; unavailable workspace isolation fails the
benchmark rather than silently measuring an unsandboxed command. The harness
uses its own executable as the helper, so its startup image is not identical
to the released nib binary.

For a correctness smoke run use `--samples 2 --warmups 1`; repeat
`--workload NAME` to select cases from the table or the source. All selected
cases run in both probe modes, and the order rotates each round. Each case
gets 100 measured Runs per mode by default. Warmups validate correctness but
are discarded. CI compiles the harness and checks the Python statistics and
fixture tests; it does not use timing assertions.

## Fixed workloads

| Case | Input | Expected result |
| --- | --- | --- |
| grep small / large miss | 64 × 4 KiB / 1,024 × 16 KiB Zig files | No matches; exhaustive literal scan |
| grep small / large rare regex | Same, one anchored match in last file | Exactly one match |
| grep small / large limited | Same, one common match in every file | First 32 matches, truncated |
| glob small / large all | Same tree | All 64 / 1,024 sorted paths |
| glob small / large limited | Same tree | First 32 sorted paths, truncated |
| grep / glob small concurrent8 | Eight small miss / all queries enqueued together | Eight valid complete results |
| bash builtin | `:` | Exit 0, empty output |
| bash external | `/bin/echo bench` | Exit 0, exact output |
| bash concurrent8 | Eight distinct printf commands | Exit 0 and exact output for each |
| read 256 KiB / 1 MiB × 1 | One complete long ASCII line | Entire text, EOF |
| read 256 KiB × 8 | Eight distinct files, enqueued together | Entire 2 MiB in JS |
| bash output 1 MiB | Read the 1 MiB fixture with cat | Exit 0, entire output |

The last four cases run with recording off and on. Each recorded Run starts
with a new recording file, and each result within it is distinct. This
measures fresh-result recording, not the cheaper cross-Run duplicate case.
The Recorder's existing 1 MiB **encoded-result** cap applies: a 1 MiB payload
plus JSON wrapper exceeds that cap, but the complete result still reaches JS.
The recorder still hashes the full result and writes/syncs the recorded data.
The temporary recording is deleted after each measured interval.

Search trees include an ignored directory containing a false match, and glob
and grep validate order and truncation. File sets are deterministic, and the
read/Bash result checks compare the entire string. The first warmup may fault
pages into memory; measured Runs reuse the same files. This is a warm,
repeated-workload experiment, not a controlled cold-storage benchmark.

## Clocks and metrics

All native timings use the monotonic awake clock, in nanoseconds; quantiles
are nearest rank, converted to milliseconds at reporting time.

- **Run latency** (probe off): before optional recorder begin through
  QuickJS eval/teardown and optional recorder finish, including script
  validation, result delivery, worker drain and file write/sync. Excludes
  process startup, fixture generation, scope cleanup, recorder disposal,
  recording deletion, and report serialization.
- **Call latency** (probe on): scheduler enqueue to the first native
  acknowledgement in the JS continuation, before correctness checks.
  Includes scheduler queueing, host execution, result decoding and optional
  per-call recording, but not the final Run-level recorder write/sync.
- **Host latency**: immediately around the actual native tool call.
  **Bridge latency**: result conversion and promise settlement.
  **Record settlement**: per-call encoding/hashing; **record finish**:
  the final write/sync.
- **Throughput**: total completed calls divided by the sum of unprobed Run
  wall durations. Result MiB/s is the sum of native encoded tool result
  bytes divided by that same interval, not bytes scanned or disk bandwidth.
  It is batch throughput, not the inverse of a concurrent call percentile.

The same `__benchReceived` callback exists in both probe arms. With probes off
it is a no-op; production builds omit it. The summary retains traced Run
quantiles separately to expose observer sensitivity. Call samples inside a
batch are correlated; a P99 over 800 calls from 100 eight-call Runs is not
800 independent Runs. No rates are inferred by summing overlapping latencies.

The harness excludes model requests, Session log/transcript formatting, and
TUI work. Bash includes real shell launch, sandbox setup, output collection
and process cleanup, but not the Session's separate Bash event logging. It
does not measure the time to complete a user task.

Outputs:

- `raw.jsonl`: every measured Run's times, byte counts, and, for traced Runs,
  each call's native stage timestamps.
- `summary.json`: P50/P95/P99 and sample counts for each interval, calls/s,
  result MiB/s, recording bytes, source/build/CPU/affinity/filesystem metadata,
  generated workload manifest and raw-data checksum.
- Terminal table: calls/s, result MiB/s, Run and call P50/P95/P99.

Keep the same fixture location, build settings, workload, affinity and
thermal/load conditions when comparing versions. A raw result is not a
performance regression threshold.

## Baseline: 2026-12-07

Intel Core 5 220H, Linux 7.0.0-42, Zig 0.17.0, ReleaseFast; affinity
0–3, governor `powersave` (400 MHz–4.9 GHz, not frequency-locked), ext4 on NVMe
for both fixtures and recording, workspace sandbox active. One-minute load
was 2.24 before and 2.35 after the run. Source base `a9ae10b`, with the
benchmark-only changes in the working tree. Both probe modes ran 100 measured
Runs per case after 10 warmups: 4,600 measured Runs and 11,600 completed tool
calls in total. The native run plus reporting took 29.4 seconds, excluding
the build and fixture creation.

Full [JSON summary](measurements/tools-native-2026-12-07.json) retains the source
hashes and all distributions. Raw data is at
`/tmp/nib-tools-bench-baseline/raw.jsonl` on the measurement host; rerun the
command above to regenerate it. These are one-host baseline observations,
not a claimed improvement or a cross-agent comparison.

| Workload | Calls/s | Result MiB/s | Call P50 / P95 / P99 (ms) | Run P50 / P95 / P99 (ms) |
| --- | ---: | ---: | ---: | ---: |
| `grep_small_miss` | 771.5 | 0.02 | 0.605 / 0.920 / 0.999 | 1.235 / 1.646 / 2.143 |
| `grep_small_rare_regex` | 1110.1 | 0.12 | 0.530 / 0.728 / 0.841 | 0.860 / 1.279 / 1.460 |
| `grep_small_limited` | 1109.2 | 2.71 | 0.507 / 0.751 / 0.835 | 0.861 / 1.181 / 1.383 |
| `glob_small_all` | 2063.6 | 3.58 | 0.133 / 0.197 / 0.258 | 0.456 / 0.636 / 0.807 |
| `glob_small_limited` | 2335.9 | 2.06 | 0.117 / 0.183 / 0.255 | 0.405 / 0.579 / 0.778 |
| `grep_large_miss` | 266.6 | 0.01 | 3.672 / 5.668 / 6.145 | 3.573 / 4.776 / 6.008 |
| `grep_large_rare_regex` | 149.5 | 0.02 | 6.380 / 8.929 / 10.150 | 5.922 / 9.845 / 12.683 |
| `grep_large_limited` | 382.9 | 0.93 | 1.834 / 2.311 / 2.404 | 2.560 / 3.305 / 3.507 |
| `glob_large_all` | 391.5 | 10.72 | 1.014 / 1.246 / 1.335 | 2.571 / 3.118 / 3.295 |
| `glob_large_limited` | 1451.0 | 1.28 | 0.228 / 0.353 / 0.377 | 0.679 / 0.872 / 0.917 |
| `grep_small_concurrent8` | 1904.5 | 0.06 | 2.944 / 3.827 / 4.264 | 4.095 / 5.127 / 6.127 |
| `glob_small_concurrent8` | 6173.1 | 10.72 | 0.712 / 0.884 / 1.056 | 1.226 / 1.665 / 2.007 |
| `bash_builtin` | 230.0 | 0.01 | 2.923 / 3.708 / 4.131 | 4.306 / 4.863 / 5.940 |
| `bash_external` | 227.3 | 0.01 | 4.143 / 4.977 / 5.104 | 4.311 / 5.086 / 5.317 |
| `bash_concurrent8` | 625.9 | 0.02 | 11.877 / 17.064 / 19.954 | 12.219 / 16.730 / 18.888 |
| `read_262144_x1_no_record` | 407.9 | 101.98 | 0.763 / 1.002 / 1.083 | 2.405 / 2.855 / 3.657 |
| `read_1048576_x1_no_record` | 164.0 | 164.01 | 2.103 / 2.658 / 2.851 | 5.996 / 7.176 / 9.097 |
| `read_262144_x8_no_record` | 891.8 | 222.97 | 5.280 / 8.759 / 10.306 | 8.795 / 10.438 / 11.474 |
| `bash_output_1m_no_record` | 90.7 | 90.66 | 7.529 / 8.310 / 8.775 | 10.929 / 12.146 / 12.459 |
| `read_262144_x1_record` | 112.6 | 28.15 | 1.071 / 1.302 / 1.447 | 8.780 / 9.613 / 10.083 |
| `read_1048576_x1_record` | 86.7 | 86.68 | 3.970 / 6.342 / 9.445 | 11.056 / 13.758 / 21.315 |
| `read_262144_x8_record` | 409.9 | 102.48 | 6.868 / 12.133 / 13.738 | 18.977 / 23.002 / 25.935 |
| `bash_output_1m_record` | 56.4 | 56.44 | 9.926 / 12.657 / 14.609 | 17.408 / 19.688 / 25.249 |

Observations worth investigating in a separate optimization experiment:

- The exhaustive 16 MiB literal miss consumes about 3.7 ms per call, while
  the rare anchored regex consumes 6.4 ms and has a 10.2 ms P99. The limited
  search is faster; measure enumeration, scan and matching separately before
  attributing the difference to a specific phase.
- Eight small grep calls overlap but do not scale by eight: batch throughput
  is 1,905 calls/s vs 772 for single-call miss Runs. Eight small glob calls
  achieve 6,173 calls/s vs 2,064. Both changes in throughput include amortized
  Run overhead; these are not isolated search-engine scaling factors.
- The sandboxed Bash no-op Run has a 4.306 ms median; an external echo is
  4.311 ms. This is a local synthetic startup baseline, not the expected
  latency of arbitrary user commands.
- Eight 256 KiB reads deliver 223 MiB/s with recording off, 102 MiB/s with
  fresh recording on. The recorded Run median is 18.977 ms vs 8.795 ms off;
  the direct recorder finish median is 5.703 ms on this disk. The 1 MiB Bash
  output also sees an appreciable recording cost. None of these intervals
  should be attributed to thread creation alone.

No production optimization is included in this experiment.
