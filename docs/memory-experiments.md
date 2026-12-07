# Memory experiments

Local experiments on TUI and full-agent memory. The idle experiments date to 2026-12-01 and did not ship. They used Zig 0.17.0 and `-Doptimize=ReleaseSmall` on Linux x86-64 musl; later sections name their own build settings.

## Summary

- **The idle cost on 0.30.0 is the screen buffers, not code or stacks.** libvaxis 0.6.0 allocates two dense cell arrays (the live `Screen` and the previous frame in `InternalScreen`). A `Cell` is 136 bytes, so a 283x73 terminal is 20,659 cells, about 2.7 MiB per array and 5.4 MiB together. They are memset at start, so all of it is resident. Idle anonymous memory on 0.29.0 and 0.30.0 is 5,464 KiB.
- **Sparse screen buffers cut an empty screen by 4.6 MiB but are not a general win.** Once the screen is full of text they use about 0.5 MiB *more* than the dense arrays. Not proposed for a release.
- **Link-order experiments (v4, v5) are real but unverified on 0.30.0 and not reproducible in-tree.** They only reduce file-backed pages touched at startup.
- **Source tweaks (v3, v6) were worth about nothing.** Do not repeat them.
- 0.29.0 to 0.30.0 changed idle memory by 12 KiB, inside noise.

## Method

Harness: `bench-idle.py`. Fresh process in a 283x73 PTY, signed out, sample taken after the first frame; seven or more runs per binary, run order rotated. Binaries are private copies; cold runs drop that file's page cache (`POSIX_FADV_DONTNEED`), warm runs read it first and check with `mincore`. Report Rss, Anonymous, and the `r--p` / `r-xp` image mappings from `smaps`.

Limits that matter for reading any result:

- It measures an **empty screen right after the first frame**, the best case for anything that saves memory on blank cells. Always add a populated-screen run (`scripts/fullscreen.py`, #224: resumes a session of N turns, scrolls, types, samples RSS, and hashes the terminal output so behavior changes are visible).
- Warm RSS drifts by tens of KiB between batches even with all pages cached. Compare variants only inside one batch, with the baseline in that batch.
- First-frame time is about 1.02 s everywhere because of the terminal capability probe timeout; it says nothing about code speed.

## Results

### 0.29.0 vs 0.30.0 vs the local libvaxis fork (empty screen, median KiB)

| | 0.29.0 | 0.30.0 | v2 (local fork) |
| --- | ---: | ---: | ---: |
| Cold RSS | 7576 | 7588 | 2712 |
| Warm RSS | 8084 | 8092 | 3232 |
| Anonymous | 5464 | 5464 | 608 |

The experiment trees v2 to v6 were all built on a local libvaxis fork (`SparseCells`, `PagedLoop`) that never reached `main`. Their baseline of about 600 KiB anonymous was already 4.8 MiB below `main`; this is why early "v2 to v6" numbers do not transfer to a release build.

### Sparse screen buffers ported to 0.30.0 (branch `perf/sparse-screen`)

Empty screen, median KiB: cold RSS 7588 to 2964, warm RSS 8088 to 3444, anonymous 5464 to 812. All 783 unit tests and the 37 e2e scripts in AGENTS.md pass; terminal output bytes were identical to `main` in 7 configurations.

Populated screen (`scripts/fullscreen.py`, resumed session, RSS KiB):

| Terminal / history | main | sparse |
| --- | ---: | ---: |
| 283x73, 1 turn | 7708 | 3780 |
| 283x73, 3 turns | 7752 | 4412 |
| 283x73, 8 turns | 7848 | 6476 |
| 283x73, 60 turns (full) | 8292 | 8848 |
| 120x40, 3 turns | 3992 | 3968 |
| 120x40, 60 turns | 4512 | 5392 |
| 80x24, 60 turns | 3804 | 4288 |

Tiles hold 16 cells and the previous-frame cells carry their own small strings, so a mostly occupied screen costs more than a dense array. The port is 5 vendored libvaxis files (`third_party/vaxis/`) applied over the pinned dependency in `build.zig`; every libvaxis update needs a manual merge. The `PagedQueue` part of the fork was not ported. About 200 KiB of anonymous memory separates this port from the fork and is unexplained: the event queue buffer is 512 x 208 B = 104 KiB inline in `Loop` on the main thread stack, and only touched pages count, so it cannot account for all of it.

### Link order (v4 text, v5 rodata)

Measured on the 0.29.0-based fork tree, 283x73 empty screen, median KiB:

| | v3 | v4 function order | v5 + rodata page order |
| --- | ---: | ---: | ---: |
| Cold RSS | 2624 | 1544 | 1412 |
| Warm RSS | 3080 | 2356 | 1452 |
| Anonymous | 604 | 608 | 604 |

These only change which file pages are touched during startup; anonymous memory does not move. Process: link once with `-Dmemory-sections=true -Dstrip=false` and `--verbose-link`, trace first function entries with a ptrace profiler in fresh, repo, resumed and signed-in scenarios, relink with `--symbol-ordering-file`, then probe which `.rodata` pages are read and order those input sections. Needs the exact link command, a symbols build matching the final binary, and redoing everything after any source or Zig change. Not tried on 0.30.0; extrapolating the v4 data, expect roughly 1 MiB less cold RSS, which is a guess.

Two lessons from v6: the rodata orderer must skip sections over about 32 KiB (a page that overlaps a 104 KB string table or a 1 MB constant otherwise drags the whole section to the front and makes the result worse than v5), and regenerating the orders after any rebuild is mandatory because `__func_NNN` suffixes change.

### Things that did not matter

- Thread stacks: the three worker threads touch 4 to 8 KiB each. Pages above their 16 MiB stack mappings are TLS and allocator blocks merged into the same VMA, already counted as allocations. Signal stacks are 256 KiB virtual per thread but only touched pages are resident.
- Main thread stack held 112 to 120 KiB resident with about 10 KB of nonzero data, from `main.run` inlining the CLI subcommands. `@call(.never_inline, ...)` on the subcommand entry points and `tui.run` fixed that on the 0.29.0 fork tree (about 24 KiB anonymous). On 0.30.0 the frame only moves into `tui.run` (377 KB to 362 KB), the saving is about 30 KiB anonymous, and warm RSS got worse in the same batch (8284 to 8848 KiB, an image-mapping shift). Dropped.
- v3 changes (parse TOML once, direct root log header encoding): no measurable idle effect.
- `Session` is 3.3 KB, `App` 16 KB, `PagedLoop(Event)` 8 KB. Not the cause of anything.

## Dense cells with out-of-line metadata (0.31.0)

The compact-cell prototype keeps dense grids and leaves the public `Cell` unchanged. The live backing cell drops from 136 to 56 bytes on x86-64; the previous-frame backing cell drops from 128 to 72 bytes. Grapheme slices and widths stay intact, and the previous frame still owns its grapheme bytes. Live cells with links or images carry their complete metadata out of line; previous-frame hyperlink bytes are owned and allocated only on use. The delta for the dense arrays alone is 136 bytes per terminal cell, before optional backing allocations.

Measured with the [full-agent HTTPS probe](full-agent-memory.md), stripped ReleaseFast Linux x86-64 musl, Zig 0.17.0, seven interleaved trials per build per scenario. Values are KiB. Deltas are medians of paired observations, not differences of the marginal medians.

| Scenario | Post-Turn agent PSS, baseline → compact | Paired PSS delta | Sampled peak agent RSS, baseline → compact |
| --- | ---: | ---: | ---: |
| Short | 10,928 → 10,124 | −832 | 18,852 → 18,156 |
| Resumed | 11,088 → 10,496 | −596 | 12,348 → 11,956 |
| Wide | 13,420 → 11,092 | −2,340 | 14,468 → 12,176 |

A second batch gave a short PSS delta of −432 KiB and a wide delta of −2,336 KiB. The short median time to the final rendered answer stayed within 1.3 ms of baseline in both batches. The wide edit Turn took 27.22 → 32.46 ms in the first batch and 25.89 → 37.61 ms in the second. This end-to-end signal prompted the phase breakdown below. The 60-Turn 283×73 terminal-output probe emitted identical masked bytes for both builds in one comparison.

### Wide Turn latency attribution

Temporary instrumentation on both builds recorded monotonic timestamps around TUI layout, libvaxis diff and final flush. The same HTTPS probe also timestamped mock request arrival and final SSE write, and read request and Run durations from the Session log. The instrumentation was not included in shipped code or in the final memory comparison.

Seven interleaved trials per build at 283×73, median milliseconds. Frame sums include frames from submission through the rendered answer (18 frames in the median trial for all three builds). Intervals overlap across threads and medians are not additive.

| Phase | Original | Compact v1 | Compact with diff fast path |
| --- | ---: | ---: | ---: |
| Submit to rendered answer | 23.91 | 28.19 | 22.12 |
| Submit to first request received by the mock | 15.89 | 19.87 | 13.50 |
| Tool reply sent by mock to follow-up request received | 6.58 | 6.36 | 6.34 |
| Final reply sent by mock to answer observed in PTY | 1.58 | 1.96 | 1.72 |
| TUI frame preparation and layout, sum | 3.30 | 3.74 | 3.89 |
| libvaxis frame diff, sum | 7.47 | 10.05 | 4.58 |
| libvaxis diff per keypress-triggered frame | 0.421 | 0.468 | 0.232 |

The largest measured change was before the first request, where typing generated most of the frames. On v1 the diff expanded every dense cell into a full `Cell` even if it would skip painting it. Comparing the compact records in place and expanding only cells with metadata or cells that need painting removed the observed rendering regression without touching cell capacity, image positioning, or the link ownership rules. This measures the original workload and does not establish a general speedup.

Without instrumentation, the full-agent comparison measured these medians (KiB). The wide edit Turn was 22.40 → 22.22 ms; the candidate's slowest of seven was 39.70 ms versus 26.57 ms for baseline. The identical median does not rule out a tail regression.

| Scenario | Post-Turn agent PSS, baseline → fast | Paired PSS delta | Sampled peak agent RSS, baseline → fast |
| --- | ---: | ---: | ---: |
| Short | 10,704 → 10,260 | −552 | 18,664 → 18,308 |
| Resumed | 11,076 → 10,520 | −408 | 12,532 → 11,956 |
| Wide | 13,432 → 11,296 | −2,340 | 14,520 → 12,176 |

In a second uninstrumented batch, the wide edit Turn was 28.72 → 21.85 ms (maximum 47.71 → 27.07 ms) and wide paired PSS fell 2,336 KiB. Short paired PSS fell only 252 KiB in that batch, below the 512 KiB engineering threshold. Treat this as a repeatable wide-screen improvement, not a large short-session win. The 283×73 populated-screen probe again emitted identical masked terminal output.

## Tool argument progress storage (0.32.0 reference)

Every Step used to reserve space for 65 streams of 1,024 timestamp/byte-count pairs in `Session.runSteps`, even for text-only replies. The initialized slot array also produced a large constant in the Linux executable. The candidate grows each stream's progress buffer on demand, frees samples on retry or WebSocket fallback, and preserves the 1,024-point sampling cap and the 32-point log representation.

Measured with the full-agent HTTPS probe, Zig 0.17.0, stripped ReleaseFast Linux x86-64 musl, seven interleaved trials per binary and scenario. The 0.32.0 reference was built from the release tree with the same flags. Values are KiB; paired deltas are medians of per-trial differences.

| Scenario | Post-Turn agent PSS, reference → candidate | Paired PSS delta (range) | Sampled peak agent RSS, reference → candidate |
| --- | ---: | ---: | ---: |
| Short | 10,128 → 9,144 | −908 (−1,572 to −244) | 18,112 → 14,028 |
| Resumed | 10,496 → 9,532 | −968 (−1,180 to −788) | 11,952 → 9,700 |
| Wide | 11,072 → 9,908 | −1,160 (−1,392 to −920) | 11,992 → 10,096 |

An earlier batch before the WebSocket fallback cleanup gave paired deltas of −724, −1,328 and −952 KiB, respectively. In the final batch, short whole-tree peak RSS fell from 29,864 to 25,732 KiB. Short peak agent anonymous memory fell from 6,644 to 4,584 KiB, but five-second post-Turn anonymous memory was nearly unchanged (3,688 to 3,664 KiB). The executable shrank from 6,916,400 to 5,851,008 bytes, mostly in read-only data. The 140×40 fresh startup RSS rose from 4,524 to 4,652 KiB; this is a Turn memory improvement, not an across-the-board idle improvement. Median time to the rendered answer did not grow by more than 0.2 ms for any Turn in the final batch; seven trials do not rule out a tail regression.

## Session restore: JSON parse scratch

A separate arena for the temporary JSON value tree is reused across records and released when replay ends. The typed record uses the original allocator; restored messages, legacy reasoning and tuning keys do not borrow from scratch. This experiment leaves the input file buffer unchanged.

Measured on macOS 27.0 arm64 (Mac17,3, 16 KiB pages), native stripped ReleaseFast with Zig 0.17.0, against `fb7da64`. The local adapter uses the full-screen TUI workload with verified loopback HTTPS and samples the macOS physical footprint, not Linux PSS. The additional long case restores a 2.11 MiB JSONL file committed by nib over 64 mock Turns, then edits and verifies a file in two new Turns. Values are paired differences in KiB from seven alternating pairs per batch.

| Scenario | Agent footprint five seconds after the final reply | Repeat | Sampled peak agent footprint |
| --- | ---: | ---: | ---: |
| Long | −3,456 | −3,472 | −3,456 |
| Short | −16 | — | −16 |
| Resumed (100 Turns) | +128 | 0 | +128 |
| Wide | −48 | — | −48 |

An identical-binary long batch gave a post-Turn median delta of 0 KiB (range −224 to +176). Long restore-ready footprint fell 2,784 and 2,816 KiB. Paired median latency shifts for the two new Turns were within 0.5 ms in both batches; one first-Turn tail outlier did not repeat. The original resumed scenario's +128 KiB did not repeat. The benefit is specific to larger logs. Releasing only the input buffer in a separate experiment saved 320 and 240 KiB post-Turn and increased the restore-ready footprint, so that change was not retained.

## Responses encoding after a long restore

An instrumented run of the same 64-Turn workload measured these allocations for the first full Responses request. Counts are requested bytes, not resident memory; arena capacity includes slack and is not additive with the allocations inside it. WebSocket payload construction was not profiled.

| Part | Size |
| --- | ---: |
| Retained history roles, content and reasoning (before encoding) | 2.03 MiB |
| Decoded reasoning and normalized replay items, all 64 messages / largest message | 2.59 MiB / 41.6 KiB |
| Serialized input, used / capacity at final serialization | 1.03 MiB / 1.11 MiB |
| Tool definitions, parsing and serialization | 4.8 KiB |
| Final request body, outside the encoder arena | 1.03 MiB |
| Encoder arena capacity, including growth and unused space | 6.47 MiB |
| CA DER payload / TLS connection buffers / SSE response buffer | 165 / 58 / 64 KiB |

Each compatible reasoning message now uses a separate reusable scratch arena, reset once its items have been serialized. History, the final body and its encoding, tool definitions, and connection behavior are unchanged. The uninstrumented comparison uses the Session restore scratch change as its baseline, with the same Mac, local HTTPS mock, and seven alternating pairs per batch described above.

| Scenario | Paired post-Turn footprint delta, KiB | Repeat | Paired sampled peak agent footprint delta, KiB |
| --- | ---: | ---: | ---: |
| Long | −6,016 (−6,464 to −5,728) | −5,856 (−6,016 to −5,776) | −6,000 |
| Short | +96 | — | +112 |
| Resumed (100 Turns) | −48 | — | −48 |
| Wide | +96 | — | +96 |

The long-workload paired median time to the rendered answer shifted by −0.04/+0.55 ms for the first/follow-up Turn and −1.58/+0.03 ms on repeat. The process-footprint change includes allocator page reuse and is not a count of bytes removed from the JSON. Do not generalize the large-history result to small requests, other protocols or Linux PSS.

## Responses encoding: one request buffer

On top of per-message reasoning scratch, the first long request still overlapped a 1,165,101-byte input buffer with a 1,076,632-byte final body. The input writer's arena held 1,974,194 bytes at that point, including capacity left by buffer growth. The encoder now writes the same JSON directly into the owned request buffer instead of copying a separate serialized input. It preserves the final non-null system message as top-level instructions for older models, and the original developer-message order for newer models.

Same Mac and loopback HTTPS workload, seven alternating pairs per batch. The mock captured lengths and SHA-256 hashes of the raw request bodies: all 56 long-workload main request comparisons matched, including order. Physical footprint paired medians, in KiB:

| Scenario | Agent five seconds after the final reply | Sampled peak agent | Long repeat: post-Turn / peak |
| --- | ---: | ---: | ---: |
| Long | −2,448 | −2,400 | −2,320 / −2,320 |
| Short | −112 | −144 | — |
| Resumed (100 Turns) | −192 | −192 | — |
| Wide | −208 | −208 | — |

Long first/follow-up render latency paired medians shifted −0.49/+0.56 ms in the first batch and −0.58/−0.20 ms in the repeat. This is a long Responses SSE measurement; it does not characterize the separate WebSocket payload and continuation buffers.

## Codex WebSocket continuation (0.32.1 reference)

Linux x86-64, 4 KiB pages, stripped ReleaseFast musl, commit `ce808ba`. Both labels pointed to an independent copy of the same installed binary, run in seven alternating pairs against verified loopback WSS. The 140×40 TUI restores a 2,133,882-byte synthetic JSONL with 64 Turns and opaque reasoning, then runs two more Turns. Each WebSocket request is held 80 ms after receipt to make the outstanding allocation overlap observable. Memory values in the table are median KiB (agent only), not allocations or kernel high-water marks.

| Phase | WebSocket payload bytes | Input items | Agent RSS while waiting for reply | Agent peak RSS in phase window |
| --- | ---: | ---: | ---: | ---: |
| First full request | 2,112,341 | 193 | 20,496 | 20,496 |
| Tool result delta | 1,505 | 1 | 20,580 | 24,368 |
| Next Turn delta, socket closed by mock | 1,415 | 1 | 20,652 | 22,576 |
| Reconnect and resend full input | 2,112,743 | 197 | 22,136 | 22,136 |

Restore-ready RSS was 9,020 KiB, overall sampled peak RSS was 25,936 KiB, and RSS/PSS five seconds after the second answer were 14,456/14,448 KiB. The same-binary repeat gave paired PSS deltas of +12 KiB post-Turn (−64 to +156) and −92 KiB for the sampled peak (−368 to +396). Phase windows can include the previous response's completion and the build and upload of the next request. The largest observed sample gap was 147 ms, so short spikes can be missed even with a 5 ms nominal cadence.

A separate diagnostic build recorded lengths and arena capacity at the JSON boundaries; the instrumentation was not used for the RSS/PSS comparison. Values are bytes, and arena growth includes spare capacity, not just decoded data:

| Boundary | First full | Tool delta | Reconnect full |
| --- | ---: | ---: | ---: |
| Full Responses request body | 2,112,260 | 2,112,544 | 2,112,662 |
| Serialized prior input prefix retained before payload construction | 0 | 2,111,153 | 0 |
| Payload arena capacity after parsing the current full body | 3,788,330 | 3,788,330 | 3,788,330 |
| Extra arena capacity incurred by parsing the previous prefix | 0 | 2,412,844 | 0 |
| Total payload arena capacity after serialization | 9,244,218 | 6,201,174 | 9,244,218 |

The separate arena in `remember` reaches 3,788,330 bytes before building the next serialized prefix, while the payload arena is still live. A small wire delta is not a small local request.

### Release the payload arena after sending

The request frame is flushed synchronously. The payload arena is now released before receiving the response and building the next retained prefix. The original full request body stays live for response processing and retry. No JSON encoding or prefix comparison changed.

Same 64-Turn WSS workload and Linux build settings as the reference, two batches of seven interleaved pairs. Values are paired medians of candidate minus reference in KiB:

| Agent memory metric | First batch | Repeat |
| --- | ---: | ---: |
| First full request, RSS while waiting | −7,652 | −7,644 |
| Tool result delta, RSS while waiting | −4,288 | −4,284 |
| Reconnect full request, RSS while waiting | −7,640 | −7,684 |
| Overall sampled peak RSS | −3,848 (−4,204 to −3,456) | −3,928 (−4,336 to −3,004) |
| Five-second post-Turn PSS | +36 | −40 |

In the first batch, the overall sampled peak RSS medians were 26,004 and 22,160 KiB. The first full-request phase peak did not fall (−4 and +4 KiB paired); the allocations are still needed during encoding and sending. This is an active peak improvement, not a post-Turn PSS win. All 56 paired request payload hashes matched across the four phases. Median paired time to the rendered edit answer shifted by −24.34/+8.55 ms between batches; the Turn with forced reconnect shifted by +13.27/+14.46 ms, about 2–3% of the reference Turn time including the mock holds. The probe does not isolate allocator cleanup time from network and scheduling noise.

### Count input bytes in the final frame

Payload construction no longer serializes the input array into a separate buffer just to log its length. It records the writer offsets around that array in the final frame. The full request body and both decoded JSON trees are otherwise unchanged.

Same workload and build settings, now against the payload lifetime change above. Two batches of seven interleaved pairs, values in KiB (paired medians unless noted):

| Agent memory metric | First batch | Repeat |
| --- | ---: | ---: |
| First full-request phase peak RSS | −2,148 | −2,168 |
| Reconnect full-request phase peak RSS | −2,096 | −2,144 |
| Overall sampled peak RSS | −1,896 (−2,008 to −1,600) | −1,868 (−2,112 to −1,540) |
| Five-second post-Turn PSS | +96 | +24 |

In the first batch the overall peak RSS medians were 22,096 and 20,220 KiB. The delta phase peaks did not shift in a consistent direction. All 56 paired payload hashes matched, including the first full request and reconnect. Paired median time to the rendered edit answer shifted −12.17/−8.82 ms; the forced-reconnect Turn shifted −14.43/+0.04 ms. Neither result establishes a general latency change.

### Compare the retained prefix one item at a time

The retained prefix is still JSON. Continuation compares each old item with the already decoded current input, reusing a scratch arena sized for one item rather than keeping a second full tree. Object key order is ignored, array order is significant, and the first mismatch still selects the same full-request fallback.

Same workload and build settings, against the single-frame serialization change above. Two batches of seven interleaved pairs, paired medians in KiB:

| Agent memory metric | First batch | Repeat |
| --- | ---: | ---: |
| Tool-result delta phase peak RSS | −1,364 (−2,104 to −1,196) | −1,800 (−2,088 to −1,212) |
| Next-Turn delta phase peak RSS | −1,748 (−2,108 to −1,164) | −1,528 (−2,032 to −1,232) |
| Overall sampled peak RSS | −380 (−612 to 0) | −532 (−736 to +112) |
| Five-second post-Turn PSS | +196 | −120 |

The first full-request phase peak rose by 64/60 KiB, and the reconnect full-request phase was nearly unchanged (0/−96 KiB). The reconnect still sets the candidate's overall peak in both batches, so this is evidence for the incremental path, not a material whole-workload or post-Turn win. All 56 paired request payload hashes matched. Paired median edit Turn latency shifted −1.12/+18.23 ms; the forced-reconnect Turn shifted −2.31/+0.85 ms. The edit Turn slowdown did not repeat; the tool-result delta arrived slightly earlier in both batches (−2.98/−0.89 ms).

### Skip decoding the old input when saving the next prefix (not retained)

The probe now runs separately with healthy continuation (one connection, a full first request and two deltas) and forced reconnect. The experimental build scanned the encoded request for its input array, then copied that array and appended normalized output without decoding the input into a second JSON tree. It still retained a complete serialized prefix.

With healthy continuation, the item-wise prefix comparison build and its preceding changes together reduced median sampled peak RSS from 24,396 to 18,540 KiB against 0.32.1 (paired median −5,892 KiB, range −6,112 to −5,348, seven pairs). Post-Turn PSS shifted −36 KiB; all 21 paired payload hashes matched.

Against the item-wise prefix comparison build, two batches of seven interleaved pairs per mode:

| Mode | Paired change in sampled peak agent RSS (KiB) | Paired change in five-second post-Turn PSS (KiB) | Paired change in final Turn render latency (ms) |
| --- | ---: | ---: | ---: |
| Healthy | +24 / +16 | +52 / +12 | −12.50 / −11.34 |
| Reconnect | −4 / −116 | −36 / +92 | −13.08 / −11.06 |

All 98 paired wire payload hashes matched. Removing this decode did not move the sampled memory peak or consistently reduce retained memory. Parsing the last response can occur between samples, so this does not prove its transient allocations were negligible. The repeated final Turn latency reduction is a separate lead, not a memory result; the experimental product change was not retained.

### Healthy continuation: encode versus decode

A separate Linux ReleaseFast diagnostic build sampled its own `smaps_rollup` immediately before and after encoding, decoding, sending the frame, and retaining the new prefix. Same 64-Turn healthy workload, seven interleaved pairs against the uninstrumented item-wise prefix build. All 21 paired payload hashes matched. Instrumentation shifted the externally sampled overall peak by a paired median +24 KiB (range −24 to +48). Stage readings are boundary snapshots, not continuous peaks inside the allocator.

Agent RSS medians, in KiB:

| Boundary | First full request | Tool result delta | Next Turn delta |
| --- | ---: | ---: | ---: |
| Before encoding | 9,840 | 14,200 | 14,296 |
| Encoder buffers live | 11,948 | 16,316 | 16,416 |
| Before WebSocket decode | 12,772 | 16,280 | 16,380 |
| After decoding the current full request | 14,932 | 18,432 | 18,532 |
| While comparing the retained prefix | — | 18,468 | 18,568 |
| Frame sent, payload arena still live | 18,272 | 18,460 | 18,560 |
| After freeing the payload arena | 12,784 | 16,304 | 16,404 |
| Next prefix allocated, `remember` decode still live | 17,012 | 18,528 | 18,568 |
| After `remember` | 14,860 | 16,376 | 16,416 |

For the two deltas, encoding added 2,116/2,120 KiB (paired medians), almost all accounted for by the owned full request. The final writer had 2,177,039 bytes of capacity, versus 14,556 and 77,682 bytes in the general and reasoning scratch arenas. WebSocket decoding then added another 2,152/2,156 KiB while the encoded body and roughly 2.01 MiB retained prefix were still live. Its arena capacity was 3,788,330 bytes. Prefix comparison added just 36 KiB at the sampled boundary (76,468 bytes of scratch arena capacity). Arena capacities are not RSS and must not be added to the resident deltas.

The encoder alone did not set the healthy continuation peak. Both the pre-send decode and the later `remember` decode reached about 18.13 MiB at the next-Turn boundaries, at different times. This explains why removing only the latter did not move the outer workload peak. The first full request also incurred a large frame buffer, but had no retained prefix yet.

### Reuse the serialized input in both WebSocket paths

The Responses encoder records the input array's boundaries while writing the full request. The WebSocket code scans and compares one current item and one prior item at a time, then uses the serialized suffix for a delta or the whole input for a full frame. After a reply it retains that input plus normalized output without decoding the current request again. SSE still receives the same encoder output.

Same Linux 64-Turn workload, two batches of seven interleaved pairs per mode against the previous item-wise comparison build. Changes are paired medians:

| Mode | Overall sampled peak agent RSS (KiB) | Five-second post-Turn PSS (KiB) | Final Turn render latency (ms) |
| --- | ---: | ---: | ---: |
| Healthy | −2,028 / −2,000 | +144 / +112 | −17.09 / −15.93 |
| Reconnect | −3,336 / −3,328 | +104 / +72 | −23.26 / −19.04 |

The healthy tool-result delta phase peak was down 2,112/2,088 KiB, and the first full phase peak was down 3,440/3,432 KiB. All 98 paired payload hashes matched across both modes. These are peak and local-fixture latency improvements; retained memory did not improve.

In a direct seven-pair comparison against the installed 0.32.1 reference, sampled peak RSS fell from 24,260 to 16,436 KiB in healthy mode and from 25,824 to 16,536 KiB with reconnect. The paired reductions were 7,804 and 9,408 KiB, respectively.

### Five-second retained memory: restored log and continuation prefix

The send-path work removed transient peaks, not the saved continuation data or restored history. A separate build sampled PSS during normal teardown. In seven interleaved healthy-mode pairs, the diagnostic shifted five-second PSS by a paired median +4 KiB. Phase deltas below are measured inside the diagnostic process, after shutdown has begun. They identify resident pages released at each boundary; they are not a sum that reconstructs the five-second sample.

| Teardown boundary | Paired PSS decrease (KiB) |
| --- | ---: |
| Free TUI transcript | 152 |
| Free serialized continuation prefix (2,111,422 bytes) and its metadata | 2,064 |
| Close WebSocket | 28 |
| Free Session arena (4,802,706 bytes of capacity) | 4,220 |

Session restore kept the 2,133,882-byte JSONL input in the same arena as the owned typed records. The input is now separately allocated and freed after replay and any repair writes. Restored messages, tuning and continuation state are unchanged. This does not reduce the memory required while reading the log. Against the before-change build, seven interleaved pairs per batch:

| Mode | Restore-ready RSS (KiB, before → after) | Five-second PSS paired delta (KiB) | Sampled peak RSS paired delta (KiB) |
| --- | ---: | ---: | ---: |
| Healthy | 8,904 → 6,824 | −2,116 | −2,084 |
| Healthy repeat | 8,900 → 6,820 | −2,072 | −2,100 |
| Reconnect | 8,900 → 6,824 | −2,200 | −2,140 |

All 70 paired request payload hashes matched; the probe also checked tool execution, previous response IDs, and full resend after a WebSocket close. These savings are for restoring a large log, not starting a fresh Session.

### Borrow byte-identical reasoning from Session history

In the 64-Turn fixture, 2,100,726 of the 2,111,422 serialized prefix bytes were reasoning item spans already present verbatim in restored history. The candidate borrows only spans verified byte-for-byte against the encoder output and only when the caller guarantees that the reasoning bytes outlive the prefix. Other items stay owned. Full and delta frames still come from the current request. Prefix comparison uses exact byte equality for matching borrowed items and falls back to structural comparison when their bytes differ, preserving key-order independence and the first mismatch index.

Against the raw-log release change, two batches of seven interleaved pairs per mode. Changes are paired medians:

| Mode | Five-second post-Turn PSS (KiB) | Overall sampled peak RSS (KiB) | First / final Turn latency (ms) |
| --- | ---: | ---: | ---: |
| Healthy | −1,992 / −1,808 | −1,572 / −1,596 | +1.34 / +5.70; +21.14 / −2.66 |
| Reconnect | −1,784 / −1,932 | +56 / +64 | +17.24 / +11.49; +17.41 / +23.48 |

All 98 paired payload hashes matched. Restore-ready RSS in healthy mode increased by 132/140 KiB. This is a retained-memory win for this history. The initial uninstrumented reconnect batches showed a latency cost; the phase experiment below tested whether it was in nib or the mock.

### Attribute reconnect latency before changing nib

Instrumented the builds before and after borrowing the prefix, then ran two interleaved batches of seven pairs with the original mock and two more with `--tcp-nodelay` on the mock only. The original mock writes each TLS WebSocket event separately. Two further seven-pair runs used both original (uninstrumented) executables with the mock setting enabled. All 168 paired request payload hashes matched, including the full resend, and the continuation and reconnect assertions passed.

| Phase | Observation |
| --- | --- |
| Track reusable reasoning spans | 0.08–0.13 ms median per request in the candidate |
| Build the stale delta payload, including prefix comparison | Paired median 7.6–13.4 ms faster in the original mock; 6.7–15.7 ms faster with TCP_NODELAY |
| Process Close and schedule immediate retry | Cleanup and retry gap each about 0.1–0.2 ms; no retry backoff |
| Encode, handshake, build and send the full retry | No single phase explained the earlier 11–23 ms end-to-end difference; individual paired median shifts were within 5.7 ms in all four instrumented batches |
| Wait for the tool-result delta reply, including the 80 ms hold | About 80.5 → 121 ms with the original mock; about 80.5 ms for both builds with TCP_NODELAY |
| Final reconnect Turn, uninstrumented and TCP_NODELAY | Paired render latency −14.20 / −7.94 ms; both ranges crossed zero |

The approximately 40 ms wait difference was sensitive to TCP coalescing in the mock, not to prefix bookkeeping or retry scheduling. The initial reconnect slowdown did not reproduce under the control; this does not prove faster production reconnects. With uninstrumented executables and TCP_NODELAY, five-second PSS still fell 1,940/1,752 KiB, while sampled reconnect peak RSS was flat to slightly higher (paired +0/+168 KiB). No product code or socket defaults changed in this experiment.

### Write the WebSocket frame from slices

Three diagnostic reconnect trials showed a 2,112,662-byte encoded body live alongside a 2,112,743-byte frame payload. Reconnect RSS rose from 12,476 to 14,540 KiB at frame construction and dropped to 12,480 KiB after sending and freeing the frame. The incremental frame was only 1,415 bytes.

The candidate writes the same single masked frame from slices of the encoded request and its JSON envelope. It fills the same 4 KiB masking buffer across slice boundaries and flushes once. Continuation and retry logic are unchanged.

Seven interleaved pairs per batch, with mock-only TCP_NODELAY. Values below are paired medians, candidate minus reference:

| Mode | First full phase peak RSS (KiB) | Overall sampled peak RSS (KiB) | Five-second PSS (KiB) | Final Turn render latency (ms) |
| --- | ---: | ---: | ---: | ---: |
| Reconnect | −2,060 | −2,056 | +8 | +5.37 |
| Reconnect repeat | −2,072 | −2,060 | +204 | −4.89 |
| Healthy | −2,064 | −288 | −40 | −1.67 |

The full-resend phase peak dropped by the same 2,056/2,060 KiB in the two reconnect batches. Overall reconnect peak medians were 14,784 to 12,580 KiB and 14,608 to 12,668 KiB. On a healthy connection the smaller delta phases still set the overall peak. The change does not reduce retained memory, and latency did not shift consistently. All 77 paired request payload hashes matched.

### Healthy continuation and remaining five-second PSS

A second healthy-mode seven-pair batch confirmed the frame-slice change: first full phase peak −2,064 KiB again, tool delta −4 KiB and next-Turn delta −16 KiB (paired medians). The overall sampled peak changed −460 KiB (first batch −288), and five-second PSS changed −24 KiB (first batch −40). Both healthy batches matched all 42 paired request hashes. Median final Turn latency shifted −1.67/+1.11 ms across the two batches.

Normal shutdown with the frame-slice build attributed the remaining resident pages. In seven interleaved healthy-mode pairs the diagnostic shifted five-second PSS by +96 KiB (range −256 to +208); all 21 paired payload hashes matched. Teardown deltas reflect resident page releases, not the total bytes each subsystem uses.

| Boundary | PSS decrease (KiB) |
| --- | ---: |
| Transcript | 136 |
| Terminal rendering | 704 |
| Saved continuation prefix and metadata (13,795 owned bytes) | 0 |
| WebSocket close | 28 |
| Session arena (2,569,082 bytes of capacity) | 2,144 |
| Main HTTP client | 292 |

The active history itself contains 2,111,591 reasoning bytes that must be available to form the same request. The prefix already borrows these bytes; evicting the prefix or reconnecting on idle is not a good retained-memory target.

A separate, same-binary test added `--discarded-turns 64`, a synthetic append-only log with 64 older Turns overwritten by the final 64. The two cases had 2,133,882/4,267,547 file bytes but identical live history. In seven interleaved pairs, longer log five-second PSS increased from 10,356 to 12,692 KiB (paired +2,292, range +2,076 to +2,408); restore-ready RSS increased by a paired +2,144 KiB. All 21 paired payload hashes matched and the same connection/delta checks passed. The diagnostic repeat matched another 21 payload hashes and freed 4,280 versus 2,144 KiB of PSS when the Session arena was destroyed. Both diagnostic groups retained the same reasoning, text and prefix byte counts. This isolates superseded replay records in the arena, not live reasoning or transport state.

## Reclaim superseded restore history (0.32.2 reference)

Replay parses each record into reusable scratch, copies persistent metadata separately, and owns restored messages in a history arena. When a record replaces history, replay copies only the preserved prefix into a new arena and releases the old one. Validation still visits every committed record, and task IDs, background recovery, and log repair still follow the original sequence. The history arena remains alive for the Session so existing fork snapshots and continuation references keep their lifetimes. This does not reclaim messages discarded by compaction during a running Session.

Native stripped ReleaseFast, Zig 0.17.0, macOS 27.0 arm64 (16 KiB pages), against `v0.32.2` (`65c8a64`). The local macOS adapter uses the existing verified loopback WSS/HTTPS workloads and samples physical footprint, not Linux PSS. Seven alternating pairs per batch. The overwritten case restores 64 discarded and 64 retained Turns, each with 32 KiB of reasoning, then executes the two healthy WebSocket probe Turns. The identical-binary control had a five-second paired footprint delta of −128 KiB (range −592 to +1,072), and restore-ready delta of 0 KiB (range −16 to +16).

| Scenario | Restore-ready footprint paired delta (KiB) | Five-second footprint paired delta (KiB) | Sampled peak agent RSS paired delta (KiB) |
| --- | ---: | ---: | ---: |
| Overwritten | −1,392 | −1,360 (−3,456 to −208) | −1,376 |
| Overwritten repeat | −1,376 | −1,296 (−2,656 to −1,264) | −1,312 |
| Plain 64-Turn WSS | +64 | +48 | +32 |
| Short | 0 | +96 | −96 |
| Resumed (100 Turns) | +368 | +96 | +96 |
| Wide | +80 | −80 | −80 |

Overwritten post-Turn footprint medians were 19,265 → 17,729 and 18,833 → 17,521 KiB. All 63 paired WSS payload hashes matched (overwritten, repeat and plain). Paired edit/follow-up render latency shifts were +0.21/+1.42 ms and +2.77/+2.01 ms in the overwritten batches; the ranges crossed zero. The ordinary resumed scenario has a restore-ready cost of about 368 KiB, not a retained-memory win. Linux PSS and restore-time peak memory remain unmeasured for this change.

## Live compaction and page-backed history (after restore reclamation)

New message payloads and Run results use the history arena, separate from Session metadata. After a successful compaction, once the borrowed WebSocket prefix has been cleared, copy the retained history and pending input into a new arena. Skip reclamation while background work may borrow history through a fork snapshot. The transcript and log remain intact. A failed allocation leaves the old arena usable. Compaction's summary request uses temporary storage.

A local macOS full-screen HTTPS Codex SSE probe starts a fresh Session, sends nine Turns (seven replies carry 256 KiB of deterministic opaque reasoning each), and invokes `/compact` twice, before Turns 5 and 9. Both builds must produce each reply, commit both summaries, and send identical conversation inputs. Same host and compiler as above, against `23c78be`, seven alternating pairs per batch. A first prototype using the general allocator reclaimed arena capacity but did not lower process footprint: final paired delta −32 KiB, first post-compaction delta +656 KiB. The general allocator retains freed pages for reuse. The next candidate uses the page allocator for the history arena, allowing the old mappings to be released directly.

| Boundary | Reference → page-backed candidate footprint (KiB) | Paired delta | Repeat paired delta |
| --- | ---: | ---: | ---: |
| Fresh ready | 2,656 → 2,656 | 0 | 0 |
| Before first compaction | 9,697 → 9,297 | −352 | −496 |
| After first compaction | 9,905 → 8,337 | −1,456 | −1,648 |
| Before second compaction | 11,185 → 9,713 | −1,424 | −1,488 |
| After second compaction | 11,249 → 8,961 | −2,256 | −2,320 |
| Five seconds after final Turn | 11,409 → 9,169 | −2,416 (−3,120 to −2,096) | −2,464 (−3,120 to −2,368) |

Final RSS medians were 14,336 → 12,144 KiB and 14,352 → 11,792 KiB on repeat. Settled samples are not a measurement of the active peak during encoding or compaction. All 154 paired conversation-input hashes matched across the two page-backed batches (excluding system/developer input, which contains per-Session paths). Paired median render latency shifts across all eleven actions were within 2.2 ms in both batches.

The same seven-pair guardrail workloads (short, resumed, wide, plain WSS, overwritten WSS) had paired five-second footprint changes of +144, +48, −80, 0 and −672 KiB respectively; all 42 paired WSS payload hashes matched. The page-backed candidate also reduced overwritten-history restore-ready footprint by 816 KiB, from 10,640 to 9,824 KiB. These are macOS results, not Linux PSS. A later compaction is needed to reclaim storage when background work prevented reclamation at an earlier one.

## Run source lookup (after live compaction)

`Log.findSource` read the entire log and retained both its typed records and the replay index in the caller's history arena every time a Run was repaired. The lookup now uses a temporary page-backed arena and copies only the matched source out of it. It still uses the same replay validation for committed failures and background completions; it does not yet reduce the transient cost of parsing the log.

Same macOS host and build settings, against `6450ecb`. A local full-screen HTTPS Chat Completions probe restores 64 Turns with 32 KiB opaque reasoning per Turn, then runs three Turns, each with a failed JavaScript Run, a successful `rerun` that writes a file, and a final answer. The probe checks all three files and compares conversation inputs (excluding the system message). Seven alternating pairs per batch, KiB:

| Boundary | Reference → candidate footprint | Paired delta | Repeat paired delta |
| --- | ---: | ---: | ---: |
| Restore ready | 7,712 → 7,728 | +16 | +16 |
| After first repair Turn | 23,185 → 14,513 | −8,688 | −8,640 |
| After second repair Turn | 35,153 → 17,745 | −17,424 | −17,376 |
| Five seconds after third repair Turn | 44,353 → 18,033 | −26,272 (−26,528 to −25,808) | −26,304 (−26,656 to −26,080) |

Sampled peak footprint medians were 44,497 → 26,193 and 44,497 → 26,225 KiB. Final RSS medians were 47,952 → 21,632 and 47,984 → 21,632 KiB. All 126 paired conversation-input hashes matched. Paired median render latency shifts for all three Turns were within 2.7 ms in both batches. These savings apply to repeated Run repairs on a long log, not ordinary successful Turns. All 35 replay E2E tests passed, including scoped repairs and delayed background completion.

## Run source lookup: bounded record scratch

The source search and shared Run index loader now reuse scratch for one JSONL record at a time. Only source and Run index fields that must survive the record are copied to the output arena, including background completion output and summary. The full input file is still buffered, and the entire log is still validated. This bounds the size of the temporary JSON trees by the largest record, not the number of records.

Same macOS repair workload as above, against `b504ad9`, two batches of seven alternating pairs. Values in KiB:

| Agent metric | Reference → candidate (first batch medians) | Paired delta (range) | Repeat paired delta (range) |
| --- | ---: | ---: | ---: |
| Sampled peak footprint | 25,473 → 20,417 | −5,344 (−5,952 to −4,544) | −5,712 (−6,784 to −5,200) |
| Sampled peak RSS | 29,056 → 23,968 | −5,376 (−5,968 to −4,560) | −5,760 (−6,816 to −5,216) |
| Five-second footprint | 18,065 → 18,145 | +224 (−272 to +304) | −144 (−368 to +336) |

All 126 paired conversation-input hashes matched. Paired median latency shifts for the three Turns were within 2.2 ms in both batches. The retained-memory decrease in a single smoke trial did not reproduce. This is an active-peak improvement, not a five-second footprint win. The full input buffer and the index of unrelated Runs remain possible peak targets.

## Stream committed Session log records

Session restore and both passes of Run source lookup now read from an 8 KiB file buffer. A reusable line writer handles records that cross the buffer boundary; complete lines already in the buffer are borrowed directly. The shared replay parser still validates every committed record and retains the same Run index. The reader counts bytes through EOF, including an unterminated tail, but only returns newline-committed records. Restore uses that offset and tail flag for the existing repair protocol. Slice-based replay callers use the same parser. This removes the full file buffer from restore and source lookup, not the active message history or Run index; the offline replay CLI and Lite index callers still have their own full-file reads.

Same macOS repair workload and build settings, against `e2181e1`, with 512 overwritten Turns prepended to the retained 64. The log is 19,000,608 bytes (18.12 MiB); live reasoning and the three new repair Turns are unchanged in size. Seven alternating pairs per batch. The following physical footprint and RSS figures are KiB; peaks are sampled during the three new Turns, not during restore itself.

| Agent metric | Reference → candidate (first batch medians) | Paired delta (range) | Repeat paired delta (range) |
| --- | ---: | ---: | ---: |
| Restore-ready footprint | 24,688 → 6,144 | −18,544 (−18,592 to −18,528) | −18,576 (−18,576 to −18,544) |
| Five-second footprint | 36,641 → 18,113 | −18,528 (−18,848 to −18,160) | −18,592 (−18,736 to −18,288) |
| Sampled peak footprint | 55,393 → 18,305 | −37,088 (−37,360 to −36,720) | −37,120 (−37,344 to −36,928) |
| Sampled peak RSS | 58,912 → 21,872 | −37,040 (−37,312 to −36,672) | −37,072 (−37,296 to −36,880) |

Restore-ready latency paired medians shifted +0.79/−0.55 ms (including terminal probing). The three repair Turn latencies shifted +3.08/+4.09/+2.97 ms in the first batch and +1.35/−1.27/−1.56 ms in the repeat. All 126 paired conversation-input hashes matched and every repair file was written. On the original 2,112,441-byte plain log, seven pairs gave −2,064 KiB restore-ready footprint, −2,080 KiB sampled peak footprint and −16 KiB five-second footprint; all 63 paired inputs matched.

Guardrails using the same seven-pair full-screen workloads: ordinary resumed and wide five-second footprint shifted −288 and +80 KiB; plain WSS and overwritten WSS shifted 0 and −4,064 KiB. All 42 paired WSS payload hashes matched. Paired median render latencies shifted by at most 1.2 ms. No claim is made about Linux PSS or a constant total footprint for arbitrarily large logs: live messages, the Run index, and the largest record still determine memory requirements.

## Retain only the selected Run during source lookup

The shared Run parser now has a selected-key mode. It validates the same records and resolves source existence for other Runs but copies only the requested Run's code, output and completion metadata. Source state uses a map keyed by Step and Run rather than a list of complete source records. In selected mode, non-target entries retain only their key and failure flag, not their source text. Full replay still builds the full Run index. The remaining key map is proportional to the number of distinct source keys, not the total tool output bytes.

Same macOS settings, against `0b876e0`. The 19,064,062-byte log replaces 512 old Runs (each with a 32 KiB tool result) with 64 retained Turns, then executes three repair Turns. Two seven-pair batches:

| Agent metric | Reference → candidate (first batch medians, KiB) | Paired delta (range) | Repeat paired delta (range) |
| --- | ---: | ---: | ---: |
| Sampled peak footprint | 35,217 → 18,545 | −16,704 (−16,928 to −16,256) | −16,656 (−16,752 to −16,320) |
| Sampled peak RSS | 38,768 → 22,176 | −16,624 (−16,848 to −16,192) | −16,576 (−16,672 to −16,240) |
| Five-second footprint | 18,305 → 18,321 | −64 (−240 to +400) | 0 (−272 to +384) |

All 126 paired conversation-input hashes matched. Median paired render latency shifts stayed within 1.8 ms. An ordinary 64-Turn repair log had a −64 KiB paired peak footprint change and −16 KiB five-second change, with all 63 hashes matching. This is a peak reduction specific to logs containing large historical Run outputs, not a steady-state improvement.

### Log-size scaling

Three alternating pairs per size with the same retained history and 32 KiB discarded Run results. This is an exploratory scaling check, not a second seven-pair acceptance test. Values are median sampled peak footprint and RSS in KiB:

| Log bytes | Discarded Runs | Peak footprint, reference → candidate | Peak RSS, reference → candidate |
| ---: | ---: | ---: | ---: |
| 10,587,979 | 256 | 27,009 → 18,577 | 30,576 → 22,224 |
| 52,970,310 | 1,536 | 69,729 → 19,713 | 73,264 → 23,344 |
| 103,831,878 | 3,072 | 121,489 → 21,937 | 124,992 → 25,568 |

All 81 paired conversation-input hashes matched. At the largest size, paired median latency shifts were +14.73/+19.18/+27.18 ms on roughly 600 ms Turns, a possible 2–5% cost that needs more trials before attributing it to the implementation. At the two smaller sizes paired median shifts were within 4 ms. The candidate grows slightly with log size; it is not constant-memory, and the probe does not measure the restore peak. The seed has no source records for the discarded Runs, so it isolates the retained results rather than the remaining source-key map.

## Responses event scratch (not retained)

A candidate reset a temporary JSON arena after each SSE/WebSocket event and copied only finalized output items into the reply arena. A local variation of the live compaction probe sent 256 reasoning-summary deltas before each large reasoning item. Two seven-pair active-sampling batches against `5edfd03` showed paired peak footprint changes of −160 and −304 KiB, and five-second changes of −144 and −240 KiB. Both peak ranges crossed zero (−432 to +224 and −2,144 to +48 KiB). Conversation inputs matched. This is below the 512 KiB engineering threshold, so the product change was discarded before the cumulative comparison.

## Cumulative 0.32.2 comparison

Direct comparison of `v0.32.2` (`65c8a64`) with `5edfd03`, not a sum of intermediate experiments. Native stripped ReleaseFast, Zig 0.17.0, macOS 27.0 arm64, seven alternating pairs per scenario. Default full-screen TUI and verified loopback HTTPS/WSS. Values below are marginal medians in KiB, except the paired column. The compaction peak is a settled-sample maximum only, as in its original probe; other peaks are sampled during Turns, not kernel-recorded maxima or restore peaks.

| Scenario | Restore-ready footprint | Five-second footprint | Paired five-second delta | Sampled peak agent RSS |
| --- | ---: | ---: | ---: | ---: |
| Short | 2,656 → 2,656 | 6,849 → 6,945 | +16 | 15,824 → 15,792 |
| Resumed (100 Turns) | 4,672 → 4,784 | 7,537 → 7,777 | +224 | 11,248 → 11,504 |
| Wide | 5,440 → 5,504 | 7,841 → 7,809 | +48 | 11,552 → 11,536 |
| Plain WSS (64 Turns) | 7,760 → 5,680 | 12,737 → 12,705 | −64 | 16,448 → 16,432 |
| Overwritten WSS (64+64 Turns) | 12,032 → 5,680 | 19,121 → 12,721 | −6,512 | 22,848 → 16,448 |
| Live compaction (9 Turns, 2 compactions) | 2,656 → 2,656 | 10,817 → 8,353 | −2,336 | 13,808 → 12,032 (settled) |
| Repair (19.06 MB log, 512 discarded Runs, 3 repairs) | 43,152 → 6,368 | 291,537 → 18,305 | −273,232 | 295,136 → 22,144 |

Repair sampled peak footprint was 291,649 → 18,513 KiB (paired −273,136, range −273,312 to −272,880). The paired five-second range was −273,408 to −272,960 KiB. The extreme reference growth is specific to repeated lookup on a large log; it does not describe typical 0.32.2 usage. All 182 paired request comparisons matched (42 exact WSS payload hashes, 77 compaction and 63 repair conversation-input hashes). The short probe verified real tool and subagent work. Paired median render latency changes across all seven workloads were within 4.3 ms; repair restore-ready time shifted +1.12 ms. No material improvement is claimed for short working Sessions or idle startup, or for Linux PSS. The main result is that stale history and repeated repair no longer retain entire logs and unrelated Run outputs.

## Anthropic request storage (0.32.3 reference)

Messages encoding built the request in an arena and duplicated the final body into a separately owned allocation. The first candidate uses an independent allocating writer and transfers ownership of its buffer. The second resets encoding scratch after each historical message (and after each result in a grouped tool-result message). Parsed signed blocks, tool arguments and image data are consumed before reset. The encoder still parses and serializes signed history, with identical JSON and cache breakpoints; a byte-exact unit test covers escaped reasoning and signatures across messages.

Native stripped ReleaseFast, Zig 0.17.0, macOS 27 arm64. A full-screen TUI restores a 2,123,951-byte synthetic committed log with 64 retained user/assistant pairs, each with 32 KiB of signed-thinking text, then sends three further text-only Turns over verified loopback HTTPS. Each request must contain all 64 thinking blocks. The probe checks committed answers and hashes the complete parsed request, including signed history and cache controls. Samples are taken while waiting for each committed answer and during the settle intervals; restore-time peaks are not measured. Seven alternating pairs per batch. Figures are KiB of agent physical footprint (not Linux PSS).

| Candidate vs preceding build | Sampled peak, reference → candidate | Paired peak delta | Repeat paired peak delta | Five-second paired delta / repeat |
| --- | ---: | ---: | ---: | ---: |
| Single request buffer vs 0.32.3 | 19,297 → 15,409 | −3,920 | −3,536 | −3,856 / −3,520 |
| Per-message scratch vs single buffer | 15,537 → 12,945 | −2,624 | −2,768 | −2,624 / −2,768 |

The direct comparison of both changes against 0.32.3:

| Workload | Restore-ready footprint | Five-second footprint | Sampled peak footprint | Sampled peak RSS |
| --- | ---: | ---: | ---: | ---: |
| 64 retained Turns | 5,632 → 5,648 | 19,249 → 12,913 | 19,265 → 12,961 | 22,016 → 15,696 |
| Short (one seed pair, no thinking history) | 2,640 → 2,640 | 5,409 → 5,345 | 5,425 → 5,361 | 8,160 → 8,080 |

Long-history paired peak and five-second deltas were −6,336 KiB (range −7,616 to −3,856) and −6,352 KiB (−7,616 to −3,824). The peak footprint reduction is 32.7%; short-session differences are within noise. The single-buffer short guardrail also showed no material change. All 147 paired full-request hashes across the seven batches matched. Median paired submission-to-commit latency shifts were within 1.5 ms, but the final batch overlapped local test execution and had individual long-history shifts up to +15.6 ms. These are not render latency measurements or evidence of improved tail latency. The savings apply to Anthropic Messages request construction, not Codex or general startup.

## Anthropic response scratch and interruption buffers

Anthropic stream parsing now resets JSON scratch after each event. Only content-block start events are parsed into reply-lifetime storage; stop reasons are copied before resetting scratch. The original block objects, including unknown fields and signed thinking, are retained. Session partial-response capture now accumulates reasoning only for Chat Completions with reasoning enabled, the only protocol that commits partial reasoning on interruption. Text capture and emitted reasoning deltas are unchanged for every protocol.

Same macOS setup as the preceding request experiment, starting with a single seed pair without reasoning. Three Turns each stream 256 (128 KiB) or 1,024 (512 KiB) thinking deltas of 512 bytes plus a signature and a short final answer. The local probe checks every committed thinking block, signature and answer and hashes each subsequent full parsed request. Seven alternating pairs per batch. Values are KiB of agent footprint.

| Candidate vs preceding build | Thinking per Turn | Sampled peak, reference → candidate | Paired peak delta | Five-second paired delta |
| --- | ---: | ---: | ---: | ---: |
| Event scratch | 128 KiB | 7,137 → 6,417 | −656 | −656 |
| Event scratch repeat | 128 KiB | 7,153 → 6,449 | −592 | −512 |
| Skip unused partial reasoning | 128 KiB | 6,385 → 6,017 | −496 | −496 |
| Skip unused partial reasoning | 512 KiB | 11,697 → 9,425 | −2,272 | −2,208 |
| Skip unused partial reasoning repeat | 512 KiB | 11,649 → 9,585 | −2,064 | −2,064 |
| Both changes vs request-only candidate | 128 KiB | 7,137 → 6,193 | −976 | −912 |

Direct combined comparison five-second footprint was 7,089 → 6,145 KiB; sampled peak RSS 9,856 → 8,912 KiB. All 126 paired requests matched across the six batches. Paired median submission-to-commit latency shifts stayed within 1 ms. The partial-reasoning change has a small short-thinking benefit and a repeatable larger gain for long thinking streams. It does not alter the full reasoning returned by the provider or the cancellation history policy. These are synthetic Anthropic HTTPS measurements, not a claim of equivalent savings on all protocols.

## Stream Session log writes (not retained)

A candidate serialized each new record directly into an 8 KiB positional file writer instead of allocating a complete encoded line. On the 512 KiB thinking-stream workload above, two seven-pair batches against the partial-reasoning candidate gave paired peak footprint deltas of −96 and +48 KiB, and five-second deltas of −96 and +64 KiB. All 42 paired full-request hashes and committed replies matched. The active samples did not show a repeatable process-memory benefit; the change was discarded rather than introduce a different partial-write path.

## Session discovery scratch

`Log.list`, used by `nib -c` and the resume menu, parsed the first records of every candidate Session into the caller's long-lived arena. Even though it kept only an ID, path, timestamp and short preview, all inspected messages remained allocated. Listing now parses each record in a reusable page-backed arena and copies only the preview into the summary allocator. Record selection, ordering and preview truncation are unchanged.

Same native macOS arm64 setup. The local probe creates 256 older Session logs in the current project, each with a 16 KiB system message and 32 KiB thinking text in the first Turn, plus one newer short Session. Total seed bytes: 12,710,363. Start the full-screen TUI with `-c`, require the latest Session's known answer, and execute three text-only Turns over verified loopback HTTPS. Compare against the preceding partial-reasoning candidate, two seven-pair batches. Values are KiB.

| Metric | Reference → candidate (first batch medians) | Paired delta | Repeat paired delta |
| --- | ---: | ---: | ---: |
| Restore-ready footprint | 32,848 → 2,800 | −30,048 | −30,064 |
| Five-second footprint | 35,393 → 5,601 | −29,728 | −29,920 |
| Sampled peak footprint after restore | 35,457 → 5,601 | −29,744 | −29,936 |
| Sampled peak RSS after restore | 38,224 → 8,400 | −29,712 | −29,904 |

All 42 paired full-request hashes matched. Paired median restore-ready latency shifted −1.93 and −0.84 ms (including the terminal capability probe); paired median submission-to-commit shifts were within 0.3 ms. This result concerns discovery among many logs, not explicit-ID resume or a fresh Session. Restore-time peak memory is not measured. The retained discovery overhead no longer scales with all inspected record payloads, but summary storage still scales with the number of matching Sessions. A regression test checks that listing eight large logs retains less than one record's payload in the summary arena.

## Transfer TUI Run result ownership (not retained)

A candidate transferred the event queue's owned foreground Run result into the Transcript rather than copying it into another ArrayList. A seven-pair full-screen Chat Completions HTTPS probe sent three Runs with 60 KiB of console output each and verified complete output in each follow-up request. Paired peak footprint changed by −96 KiB (range −416 to +480), five-second footprint by −192 KiB (−480 to +384). All 42 parsed request hashes matched. The measured saving was insufficient to justify another ownership path, so the prototype was discarded.

## Foreground Run output formatting scratch

Foreground Run result formatting previously used the Session history arena for temporary artifact construction, intermediate display strings and reference suffixes. Arena frees do not reclaim most intermediate allocations. Formatting now uses a scoped arena backed by the history arena's child allocator, copies only the final model-visible output into history, and releases scratch before emitting the Run-end event. Artifact contents, output limit and repair reference are unchanged.

Same macOS arm64 setup. Three foreground Runs each log 1 MiB of deterministic text, with the default 16 KiB model-visible output limit. The full-screen HTTPS probe verifies the head and tail, the exact saved artifact contents, and all six conversation requests after normalizing per-Session artifact paths. Two batches of seven alternating pairs against `a05d960`. Values are KiB.

| Metric | Reference → candidate (first batch medians) | Paired delta | Repeat paired delta |
| --- | ---: | ---: | ---: |
| After first Turn | 11,281 → 10,241 | −1,040 | −864 |
| After second Turn | 14,129 → 12,081 | −2,080 | −2,080 |
| Five-second footprint | 15,585 → 12,513 | −2,912 | −2,928 |
| Sampled peak footprint | 15,697 → 13,393 | −2,304 | −2,464 |
| Sampled peak RSS | 19,184 → 16,880 | −2,304 | −2,464 |

All 84 paired request hashes matched; paired median submission-to-commit latency shifts stayed within 0.5 ms. The seven-pair short, resumed and wide guardrail workloads had five-second paired footprint shifts of +64, 0 and −16 KiB, and sampled peak shifts of +160, 0 and −16 KiB respectively. Paired median render latency shifts stayed within 0.6 ms. This is primarily a saving for artifact-sized Run output, not ordinary short Turns. A regression test verifies that rendering a 1 MiB console artifact adds less than 512 KiB of retained history arena capacity. The background completion formatter has its own lifetime and was not changed.

## Responses stream event scratch (Linux 0.32.4 reference)

Responses SSE and WebSocket events previously shared a reply-lifetime JSON arena. Transient deltas, metadata and completion events now use reusable scratch; only completed output items are decoded into reply-lifetime storage. The last event type has its own reusable buffer so errors can still identify the preceding event after scratch is reset.

Linux x86-64, 4 KiB pages, stripped ReleaseFast musl candidate compared with the installed 0.32.4 release. Three new text-only Turns in a 140×40 TUI over verified loopback HTTPS, each streaming 1,024 reasoning-summary deltas of 498 bytes followed by the complete reasoning item and a final answer. The probe checks every prior reasoning item in each subsequent request, committed answers and identical conversation-input hashes. Two batches of seven alternating pairs; values in KiB of agent PSS.

| Metric | First batch medians | Paired delta (range) | Repeat paired delta (range) |
| --- | ---: | ---: | ---: |
| Sampled peak | 12,640 → 11,356 | −1,192 (−1,776 to −76) | −744 (−2,104 to −104) |
| Five-second post-Turn | 9,884 → 9,368 | −516 (−1,132 to −96) | −256 (−952 to +108) |

All 42 paired conversation-input hashes matched. The repeat confirms the active peak reduction, not a five-second reduction of at least 512 KiB. In the ordinary full-agent short, resumed and wide workload, paired five-second PSS changes were −16, −220 and 0 KiB; paired median render latency changes were within 3.1 ms. Retain this as a long-stream peak improvement, not a general steady-state reduction. Raw local probe and results are in `zig-out/responses_stream_memory.py`, `zig-out/responses-stream-first.json`, `zig-out/responses-stream.json` and `zig-out/responses-guardrail.json` in the Linux memory worktree.

## Linux release signal stack and size-optimized build

A short-workload `smaps` snapshot after `3e26490` showed approximately 5,552 KiB of read-only/executable image pages and 3,756 KiB of anonymous pages. Zig 0.17 reserves a 256 KiB thread-local alternate signal stack even in ReleaseFast, where its default segfault handler is disabled. Linux builds now omit that unused stack only when the default handler is disabled; Debug and ReleaseSafe retain it. The musl ELF TLS segment shrank from 262,212 to 68 bytes. Not all reserved TLS pages are resident.

Two seven-pair full-agent HTTPS batches against `3e26490` gave paired five-second PSS deltas of −192/−252 KiB for short, −44/−60 for resumed and −240/−60 for wide. This is a small cumulative saving, not a 512 KiB standalone improvement.

On the same source, compare stripped x86-64 Linux musl ReleaseFast and ReleaseSmall builds. No features or limits removed. Two seven-pair batches, PSS and peak RSS in KiB:

| Workload | Five-second PSS, first batch | Paired PSS delta / repeat | Sampled peak RSS, first batch |
| --- | ---: | ---: | ---: |
| Short | 9,204 → 7,088 | −2,212 / −2,160 | 13,992 → 10,500 |
| Resumed | 8,972 → 6,528 | −2,436 / −2,248 | 9,396 → 6,968 |
| Wide | 10,068 → 7,816 | −2,256 / −2,260 | 10,292 → 8,072 |

Binary bytes: 5,921,936 → 3,522,984. Wide render latency increased from 25.66 to 36.72 ms and from 18.94 to 31.82 ms on repeat; short tool Turns also took a few milliseconds longer. This is a build-mode trade-off, not an equivalent-performance source improvement. Five-trial signed-out idle comparison against the original `3e26490` Fast build: single 140×40 RSS 4,436 → 3,772 KiB; ten-instance total RSS 44,356 → 37,744 KiB but PSS 14,493 → 14,721 KiB. Ten Lite instances likewise regressed in RSS (5,184 → 7,780 KiB). Keep ReleaseFast as the default release setting; the local ReleaseSmall build is useful for exploring the working-memory floor. Debug unit tests and ReleaseSmall Lite, TUI streaming and stream idle E2E passed. Local raw results: `zig-out/signal-stack*.json`, `zig-out/release-small*.json`.

## Mixed optimization (Linux)

The largest remaining short-workload resident mapping is executable code. `-Dqjs-optimize` permits compiling the C QuickJS library independently of the Zig application without changing the default build. Compare stripped x86-64 Linux musl binaries from the signal-stack change, alternating seven trials each in the same full-agent HTTPS workload. PSS and sampled peak RSS medians in KiB:

| App / QuickJS / vaxis | Binary bytes | Short PSS / peak RSS | Resumed PSS | Wide PSS | Wide render ms |
| --- | ---: | ---: | ---: | ---: | ---: |
| Fast / Fast / Fast | 5,921,936 | 9,280 / 13,988 | 8,968 | 10,064 | 20.16 |
| Small / Small / Small | 3,522,984 | 7,068 / 10,464 | 6,708 | 7,812 | 29.99 |
| Small / Fast / Fast | 3,828,920 | 7,260 / 10,512 | 7,056 | 8,160 | 42.75 |
| Fast / Small / Fast | 5,622,000 | 8,784 / 13,620 | 8,696 | 9,788 | 19.29 |

The vaxis-only override was exploratory and is not retained: it did not recover wide rendering latency. A second seven-pair batch comparing Fast, Small and Small with only QuickJS Fast gave short PSS medians 9,232 / 7,016 / 7,200; resumed 8,980 / 6,728 / 7,056; wide 10,068 / 7,816 / 8,148. The paired Small-with-QuickJS-Fast delta against Fast was −1,984 KiB short, −1,928 resumed and −1,920 wide. Wide render latency was 18.34 / 23.13 / 26.17 ms, respectively.

A separate ten-sample warm CLI JS comparison (same outputs, alternating binaries, includes process startup) gave arithmetic loop medians of 154.26 / 189.24 / 140.63 ms and JSON parse loop medians of 86.53 / 121.95 / 100.88 ms for Fast, Small and Small with QuickJS Fast. The mixed build retains interpreter arithmetic speed in this sample but does not recover all parser or application throughput. Thus it is a local build option, not a replacement default or an equivalent-performance memory win.

```sh
zig build -Dtarget=x86_64-linux-musl -Doptimize=ReleaseSmall -Dqjs-optimize=ReleaseFast -Dstrip=true
```

Local raw data: `zig-out/mixed-builds.json`, `zig-out/mixed-qjs-fast.json`, `zig-out/build-cpu.json`.

## Chat Completions request image scratch (Linux)

The Chat Completions encoder accumulated all historical wire messages and their image bytes, base64 strings and data URLs before serializing the request. Encode each message into the final writer instead, resetting the temporary arena after every message or contiguous tool-result group. Tool images still appear in one synthetic user message after the group, in the original order.

Linux x86-64, stripped ReleaseFast musl, against the signal-stack build. A 140×40 TUI restores six historical user/assistant pairs with one 512 KiB synthetic PNG-header attachment per user, then sends three text-only Turns to a verified loopback Chat Completions HTTPS mock. The text guardrail restores one pair without images. The probe checks the six encoded attachments on each request, committed answers and complete parsed request hashes. Samples target 5 ms from submission through the committed reply and final five-second settle. Two seven-pair batches; RSS in KiB:

| Workload | Sampled peak, first batch | Paired peak delta (range) | Repeat paired peak delta (range) | Paired five-second delta / repeat |
| --- | ---: | ---: | ---: | ---: |
| Image history | 21,028 → 11,276 | −9,752 (−10,568 to −8,356) | −9,356 (−10,060 to −8,120) | +188 / −196 |
| Text | 7,168 → 7,208 | −12 (−260 to +168) | +160 (−224 to +216) | +188 / +184 |

All 84 paired parsed request hashes matched. This is a 46% sampled active-peak improvement for historical image requests, not a steady-state win. Text-only post-Turn RSS increased by about 0.18 MiB in both batches. The unit fixture also verifies multiple tool images in one group followed by another user image. Local raw data: `zig-out/chat_image_memory.py`, `zig-out/chat-images-first.json`, `zig-out/chat-images.json`.

## Run argument and source-record scratch (Linux)

Run argument parsing and patch reconstruction used the long-lived history arena, while source log writes serialized into that same allocator. Scope the argument parser, source lookup and intermediate patch strings to the Run. Retain only the resolved rerun source and existing history fields; source-record serialization uses the general allocator. Background jobs already copy their execution inputs before launch.

Linux x86-64 stripped ReleaseFast musl, against `ad1ac0f`. Restore a short Session and drive three foreground Runs through a verified loopback HTTPS Responses mock; each long Run has 120 KiB of valid JavaScript comment text containing escaped characters and a small verified console output. The short guardrail has the same work with a single comment line. Two seven-pair batches; RSS in KiB:

| Workload | Five-second RSS, first batch | Paired five-second delta (range) | Repeat paired delta (range) | Paired peak delta / repeat |
| --- | ---: | ---: | ---: | ---: |
| Large scripts | 11,872 → 10,768 | −1,328 (−1,676 to −900) | −1,004 (−1,436 to −776) | −1,328 / −1,016 |
| Short scripts | 8,752 → 8,748 | −64 (−384 to +316) | −96 (−308 to +296) | +88 / −148 |

All 168 paired request hashes matched. The mock checks the Run output on every follow-up and the probe checks committed answers. This reduces retained memory from long scripts without a measurable short-script regression. Debug unit tests, replay, background Run and agent fork E2E passed. Local raw data: `zig-out/run_scratch_memory.py`, `zig-out/run-scratch-first.json`, `zig-out/run-scratch.json`.

## HTTP upload body lifetime (Linux)

Chat Completions and Anthropic Messages release the encoded request immediately after upload, including the Chat Completions early-response error path. Responses SSE releases it after upload except for Codex, which retains it until a successful response head to preserve the 401 credential-refresh resend. WebSocket continuation is unchanged.

Linux x86-64 stripped ReleaseFast musl, against `0abc8c7`. Extend the six-image Chat Completions workload above with 128 reasoning deltas of 498 bytes per reply. The first seven-pair batch holds each reply for 80 ms; the second holds it for 120 ms and records RSS while waiting after the mock has received and parsed the complete request. In the second batch median waiting-phase RSS was 11,248 → 7,064 KiB (paired −4,180 KiB), versus 7,060 → 6,980 KiB for text-only. Overall peak paired changes in the two batches were −264/+468 KiB for images and 0/−68 KiB for text. Five-second paired changes were −104/−16 and −208/−16 KiB. This reduces the memory held during model wait/response, not the peak of request encoding or settled memory. All 84 paired request hashes matched. Unit tests, provider E2E, Codex SSE including credential refresh, and stream idle E2E passed. Local data: `zig-out/upload-lifetime-first.json`, `zig-out/upload-lifetime.json`, `zig-out/upload_lifetime.py`.

## Compact current and previous-frame graphemes (Linux)

The previous-frame cache now stores graphemes up to one pointer width inline; longer graphemes use individually owned allocations, released when replaced. The current screen flattens the borrowed grapheme slice and width into the cell so the width shares existing tail padding. No text or style fields are removed. A regression test exercises long emoji clusters, same/different length replacements, empty cells and ownership.

Linux x86-64 stripped ReleaseFast musl against `c6f58eb`. An inline-only prototype gave paired short/resumed/wide five-second PSS changes of −12/+104/−264 KiB. The combined layout produced the following seven-pair batches (KiB):

| Workload | Five-second PSS, first batch | Paired delta / repeat | Ready RSS, first batch |
| --- | ---: | ---: | ---: |
| Short | 9,296 → 9,000 | −316 / −56 | 4,516 → 4,388 |
| Resumed | 8,968 → 8,840 | −136 / −132 | 5,552 → 5,424 |
| Wide | 10,120 → 9,668 | −596 / −448 | 6,632 → 6,204 |

Five signed-out idle trials: single 140×40 RSS 4,404 → 4,340 KiB; 10-instance PSS 14,173 → 12,965 KiB; 283×73 RSS 6,220 → 5,872 KiB. The populated-screen scroll/paste probe emitted identical 56,910 terminal bytes (hash `afc634e12cb5`) with RSS 6,716 → 6,272 KiB. Short working-memory savings are small; the occupied wide-screen and multi-instance idle reductions justify the layout change, not a general 512 KiB post-Turn win. Unit tests, TUI mouse, TUI streaming and image E2E passed. Local raw data: `zig-out/inline-grapheme.json`, `zig-out/compact-grapheme.json`, `zig-out/compact-grapheme-repeat.json`, `zig-out/compact-grapheme-idle.json`.

## Pack stored cell style flags (Linux)

Both terminal frame caches store the same three full colors but pack underline and SGR flags into 16 bits. The render comparison uses the packed flags directly; the public Cell representation is unchanged. The round-trip test covers all underline types, every SGR flag, indexed colors and exact RGB values.

Linux x86-64 stripped ReleaseFast musl against `4b2ade5`, two seven-pair batches. Paired five-second PSS deltas were −100/+56 KiB short, −84/−100 resumed and −308/−320 wide. Wide peak RSS medians were 9,916 → 9,540 and 9,860 → 9,540 KiB. Wide render medians shifted 19.92 → 17.98 and 21.21 → 19.07 ms; no general speedup is claimed.

Five signed-out idle trials: single 140×40 RSS 4,344 → 4,260 KiB, anonymous 960 → 876 KiB; ten-instance total PSS 12,958 → 12,114 KiB; 283×73 RSS 5,876 → 5,560 KiB. The populated-screen probe again produced 56,910 identical terminal bytes, RSS 6,272 → 5,960 KiB. Combined with the preceding grapheme layout, occupied wide-screen RSS is 756 KiB lower than the original two-step reference (separate batches). This is a fixed screen-size saving, not a material short-workload post-Turn improvement. Unit tests, TUI mouse, TUI streaming and image E2E passed. Local data: `zig-out/packed-style.json`, `zig-out/packed-style-repeat.json`, `zig-out/packed-style-idle.json`.

## Open leads

1. Measure sustained compaction with background Runs that borrow history, and reclaim when the last borrower is finished rather than waiting for another compaction. Attribute remaining steady-state memory after compaction (especially allocator retention outside the history arena) and measure active peaks separately.
2. The full encoded request is still needed to compare the prefix and support a full resend; it is an active-peak target, not a post-Turn saving.
3. Find the ~200 KiB anonymous gap between the sparse port (812) and the fork (608). `PagedQueue` is one candidate; use `alloc-trace.py` from the archive on both binaries instead of guessing.
4. If link ordering is ever wanted, first measure it on a current `main` build; only then decide whether the pipeline belongs in `scripts/` with a CI check that fails when the order file goes stale.

## Where things are

- Branch `perf/sparse-screen` (local, one WIP commit on top of 0.30.0): the port, `third_party/vaxis/README.md` explains the API differences.
- A local archive outside the repo holds the profiling scripts (`bench-idle.py`, `trace-startup.py`, `relink.py`, rodata profilers, stack and allocation probes), raw JSON results, the link-order files, and diffs of the fork against upstream libvaxis and against 0.29.0. It is not published; recreate from the method above if it is lost.
