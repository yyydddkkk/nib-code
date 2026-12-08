# Full-agent memory

The goal is the smallest coding agent that can do real work. This loop measures memory, not model ability. Use a deterministic workload that verifies the work was done, and retain the behavioral tests for the features touched by each change. Never tune the product for the fixture.

## What counts

Use nib's default full-screen interface in a fresh, isolated home, with normal feature implementations. No Lite frontend, signed-out shortcut, reduced history, disabled rendering, or measurement-only cleanup. Every process doing agent work counts: the UI, engine, request workers, runtime helpers, daemons and subagents. A process does not become free by moving its work behind another executable or socket.

Project shells, test runners, compilers and services are reported separately and included in the process-tree total. Treat optional MCP servers as a separate workload and account for them explicitly. The default workload does not enable opt-in features. This does not remove images, MCP, replay, provider support, or the other features from the build. Run the existing feature tests when changing their paths.

The current probe is nib-specific: it walks descendants of every thread, counts the root and processes running the same executable inode as agent memory, and records all observed executable names. It sees nib subagents today. A new helper binary, escaped descendant or external daemon requires an explicit change to accounting before comparing results. This classifier is not a generic comparator for other agents.

## Workloads and metrics

All three workloads use verified loopback HTTPS and fake provider credentials. They drive the real TUI and request encoder, consume streamed Responses, run QuickJS tools, and check the resulting file, logged answers and provider requests. No real model is called.

| Scenario | PTY | Workload |
| --- | --- | --- |
| `short` | 140×40 | Three new Turns: read and search, edit, then verify with a shell and a concurrent nib subagent. The probe checks it actually sees both kinds of descendants. |
| `resumed` | 140×40 | Restore 100 synthetic Turns with multiline history and run an edit Turn. Check that the restored history reaches the provider. |
| `wide` | 283×73 | Restore 60 synthetic Turns that fill the terminal and run an edit Turn. This guards changes that help blank cells but regress populated screens. |

- **Primary:** median total agent PSS five seconds after the final answer appears. Publish RSS next to it. PSS apportions shared resident pages; summing RSS can count a shared page twice.
- **Guardrails:** agent and whole-tree sampled peak RSS/PSS, `resumed` and `wide` post-Turn memory, and per-Turn time to the rendered answer. Record anonymous memory and the observed sample gap for diagnosis. Samples cover the first submission through the final five-second settling window and target 5 ms. They are not a kernel peak and can miss short spikes and short-lived processes.
- **Diagnostic only:** process memory after the first frame, and executable bytes on disk. Neither is a result for an agent that has done work.

## Codex WebSocket continuation

`scripts/codex_ws_memory.py` is a separate Linux probe for the default full-screen TUI and verified loopback WSS. It restores a deterministic synthetic 64-Turn log with opaque reasoning (about 2 MiB), edits a file, then starts a verification Turn. It checks that the tool result is sent as a one-item delta. The default `--mode reconnect` forces the next incremental request to fail with a WebSocket Close frame so nib reconnects and sends full input. `--mode healthy` instead completes that incremental request on the existing connection. Use `--discarded-turns N` to prepend synthetic Turns that the log later overwrites, without changing the final live history or request bodies. It verifies the retained history, reconstructed full input, edit, and committed answers. Diagnostic builds can emit `WSMEM` lines, including `WSMEM phase <name> <RSS KiB> <PSS KiB> <anonymous KiB> <a> <b> <c>` boundary samples with phase-specific byte counters. The probe stores these separately from its normal process samples. Use `--collect-shutdown` to exit normally after the final sample and capture teardown markers from a diagnostic build. The probe also records `WSTIME <phase> <nanoseconds>` markers. For latency checks, compare with `--tcp-nodelay` on both labels to control for the mock's small TLS writes; the option changes only the mock socket and is recorded in the output.

```sh
python3 scripts/codex_ws_memory.py reference=/path/to/nib repeat=/path/to/nib \
  --json-out zig-out/ws-baseline-aa.json
```

It reports wire bytes and hashes, per-phase sampled peaks, restore-ready and five-second post-Turn memory, and the overall sampled peak. The mock holds each request for 80 ms so the outstanding buffers can be sampled; full request upload, mock decoding and the artificial hold all affect latency. Use this as a different workload, not as a direct comparison against the SSE numbers. See [the 0.32.1 reference](memory-experiments.md#codex-websocket-continuation-0321-reference).

## Initial reference

Zig 0.17.0, nib 0.31.0 (commit `0ef523b`), stripped ReleaseFast x86-64 Linux musl, Linux 7.0.0-42 with 4 KiB pages. Both labels pointed to the **same binary**. Seven trials per label, medians in KiB. The reference values are observations, not absolute per-build gates.

| Scenario | Reference post-agent PSS / RSS | Reference active peak agent / tree RSS | Repeat minus reference: paired post-agent PSS median (range) |
| --- | ---: | ---: | ---: |
| Short | 10,876 / 10,884 | 18,888 / 30,704 | +176 (−208 to +784) |
| Resumed | 11,156 / 11,164 | 12,596 / 12,596 | −16 (−496 to +196) |
| Wide | 13,436 / 13,444 | 14,348 / 14,348 | −4 (−424 to +224) |

## Iteration loop

1. Build the reference and candidate from separate worktrees on the same host with identical compiler, target, optimization and strip settings. Keep the binaries and JSON together. Run the reference against itself before declaring a regression threshold.
2. Read the workload and executable inventory, then compare seven interleaved trials per build and scenario. Keep the per-trial data, ranges, executable hashes, versions, and host details. Use the same file-cache conditions and avoid concurrent loads. Do not compare absolute memory from unrelated machines or batches.
3. Pick one allocation or mapping to remove. Check corresponding unit and end-to-end tests and keep all intended behavior. Retain the change as a measured memory win only if the primary median falls by at least **512 KiB** and the direction repeats in a second batch. This is an engineering threshold, not a confidence interval: the first identical-binary batch moved the short-workload paired median by 176 KiB, with individual pairs moving by up to 784 KiB. Recalibrate on a different host or fixture. Subthreshold changes can accumulate but are not individually claimed.
4. Review longer history, occupied screens, active peaks and next-Turn latency against the same-batch reference ranges. A repeatable regression outside the reference range is a trade-off, not a clean win. If memory is released by doing more initialization later, include the next Turn in the measurement. Record the outcome before using an accepted candidate as the next reference.

```sh
# Run in each worktree, then retain the resulting binaries under different paths.
zig build -Dtarget=x86_64-linux-musl -Doptimize=ReleaseFast -Dstrip=true

# From the worktree containing the comparator:
python3 scripts/full_agent_memory.py reference=/path/to/reference/nib \
  candidate=/path/to/candidate/nib --json-out zig-out/memory-comparison.json
```

Linux only. Requires Python 3, OpenSSL, Bubblewrap with mount namespace support, and a normal system CA bundle. Only the benchmarked children see the temporary test CA; the host's trust store is not changed. `--trials 1 --scenarios short` is a smoke test, not a comparison. Keep PSS/RSS labels and the workload when publishing results. “The smallest coding agent that can do real work” is a goal; a measured claim names the versions, scope and agents actually tested.
