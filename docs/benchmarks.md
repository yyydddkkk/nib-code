# Data

## Linux memory iteration

Final cumulative comparison against the installed 0.32.4 release, using the source at `68f0c1b`. Linux x86-64, Zig 0.17.0, 4 KiB pages, stripped static musl builds. The candidate is not a published release. All data below are medians in KiB unless labeled otherwise.

| Measurement | 0.32.4 release | Development ReleaseFast | Development mixed |
| --- | ---: | ---: | ---: |
| Binary bytes | 5,918,240 | 5,919,600 | 3,823,128 |
| Idle 140×40 RSS | 4,432 | 4,260 | 3,644 |
| Idle anonymous memory | 1,112 | 876 | 996 |
| Ten idle TUI RSS | 44,304 | 42,584 | 36,404 |
| Ten idle TUI PSS | 14,418 | 12,114 | 12,573 |
| Idle 283×73 RSS | 6,248 | 5,556 | 4,940 |
| Short post-Turn PSS | 9,056 | 9,128 | 7,280 |
| Short sampled peak agent RSS | 13,816 | 13,812 | 10,504 |
| Short sampled peak whole-tree RSS | 25,652 | 25,652 | 22,312 |
| Resumed post-Turn PSS | 8,968 | 8,744 | 6,824 |
| Wide post-Turn PSS | 10,004 | 9,352 | 7,444 |
| Ten idle Lite RSS (default link layout) | 5,224 | 5,148 | 8,008 |

Single and ten-instance idle metrics use five alternating trials in clean signed-out PTYs, sampled two seconds after readiness. Working metrics use seven alternating trials and verified loopback HTTPS, running the real UI and tools with deterministic mock replies. The short workload includes shell and concurrent subagent processes; the resumed and wide workloads restore 100 and 60 Turns respectively. PSS apportions shared resident pages; RSS sums can double-count them. Post-Turn values are taken after five seconds, and active peaks are samples at approximately 5 ms, not kernel-recorded maxima. See [full-agent memory](full-agent-memory.md).

The default Fast build reduced idle anonymous memory by 21%, and ten-instance idle PSS by 16%. Short working PSS was essentially unchanged. Mixed uses ReleaseSmall for the Zig application and ReleaseFast for QuickJS; it reduces working memory but increases CPU costs in some paths (wide render median 19.47 → 40.02 ms in this batch). Mixed also has higher ten-instance idle PSS and Lite RSS than Fast. It is an optional build, not a replacement for the default. No feature or limit was removed.

Reproduce with a retained release binary and builds from the measured source:

```sh
zig build -Dtarget=x86_64-linux-musl -Doptimize=ReleaseFast -Dstrip=true --prefix zig-out/fast
zig build -Dtarget=x86_64-linux-musl -Doptimize=ReleaseSmall -Dqjs-optimize=ReleaseFast -Dstrip=true --prefix zig-out/mixed
python3 scripts/idle_memory.py release=/path/to/nib-0.32.4 fast=zig-out/fast/bin/nib mixed=zig-out/mixed/bin/nib --json-out zig-out/idle.json
python3 scripts/full_agent_memory.py release=/path/to/nib-0.32.4 fast=zig-out/fast/bin/nib mixed=zig-out/mixed/bin/nib --json-out zig-out/work.json
```

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/bench-linux-memory-dark.svg">
  <img src="assets/bench-linux-memory-light.svg" alt="Linux full-agent memory in MiB: release 0.32.4, development Fast and mixed builds. Idle RSS 4.33, 4.16, 3.56; working PSS 8.84, 8.91, 7.11." width="880">
</picture>

Raw trials: [idle](benchmarks/linux-memory-idle.json), [working](benchmarks/linux-memory-working.json). See [memory experiments](memory-experiments.md) for independent per-change comparisons, including unsuccessful prototypes. The comparisons have different workloads and baselines; their savings cannot be added together.

## Historical full-screen resource usage

| Release | Installed size | Idle RSS | Total RSS of 10 idle instances |
| --- | ---: | ---: | ---: |
| nib 0.30.1 (Linux x86-64, static) | 6.9 MB | 4.9 MB | 49.5 MB |

The installed size is for the extracted, stripped binary from the checksum-verified release archive. Single-instance and ten-instance idle RSS are medians from five trials each, sampled two seconds after launch with clean, signed-out TUIs in 140×40 PTYs and no model requests. The ten-instance measurement sums each trial's RSS from Linux `/proc/<pid>/smaps_rollup`; shared resident pages can be counted in more than one process. Values use decimal MB. Terminal size matters: the same 0.30.1 binary measured 8.6 MB per idle instance at 283×73. The [full-screen memory chart](assets/bench-memory-light.svg) instead uses the development ReleaseFast ten-instance RSS from the Linux iteration above (43.6 MB), alongside the historical values for the other agents below.

## Lite startup memory

**Ten concurrent idle `nib --lite` instances: 1,552 KiB (1.59 MB) total RSS.** The measurement is the median of five trials on Linux x86-64, using the stripped ReleaseFast musl build with `-Dlite-layout=true`. Each process ran signed out in an isolated 140×40 PTY, with no typed input or model requests. RSS was sampled one second after all ten prompts appeared; summed RSS can count shared pages more than once. This is a startup measurement of an experimental build, not the default release or the memory used during a Turn.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/bench-lite-subpixel-dark.svg">
  <img src="assets/bench-lite-subpixel-light.svg" alt="Ten idle instances at true linear scale: nib Lite 1.59 MB, pi 1,134 MB, Codex CLI 1,164 MB, prime-agent 1,460 MB, Claude Code 1,750 MB, pi with extensions 1,984 MB, dsh 5,459 MB. An inset magnifies the Lite bar 100 times." width="820">
</picture>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/bench-lite-waffle-dark.svg">
  <img src="assets/bench-lite-waffle-light.svg" alt="A waffle grid shows Claude Code's average idle RSS as about 1,101 Lite units. Scaled nested squares compare dsh, Claude Code, and Lite." width="820">
</picture>

The subpixel chart uses the ten-instance totals. Its inset enlarges the Lite bar's width 100× without altering the main scale. The waffle and nested squares use per-instance averages derived from those same totals. Their ratios show RSS equivalence, not how many processes can actually run in a memory budget. The other agents' measurements are historical; the comparison covers the listed agents, not every coding agent.

See [Lite measurement instructions](lite.md#linux-x86-64-measurement) to reproduce the build and measurement.

## Lite memory during a Turn

Two stripped, statically linked Linux x86-64 musl builds from `v0.31.0` with Zig 0.17.0, differing only in `-Dlite-layout`. The workload is a fresh Lite session in a 140×40 PTY, with a local HTTPS Responses mock and one QuickJS Run that executes a shell command and writes a file. Values are medians of five trials in KiB.

| Measurement | Default layout | Experimental layout |
| --- | ---: | ---: |
| Startup idle RSS | 412 | 152 |
| Largest sampled process-tree RSS during the Turn | 20,448 | 19,924 |
| Largest sampled process-tree PSS during the Turn | 11,989 | 11,807 |
| Post-Turn idle RSS | 672 | 412 |

The largest samples in both builds occurred with shell-tool descendants alive. Samples sum the Lite process, worker, and tool descendants at roughly 5 ms intervals. RSS can count shared pages more than once; PSS apportions them across processes mapping them. This local run had no delegated memory cgroup, so it did not measure the kernel-recorded cgroup peak and may have missed short spikes. The experimental layout reduced cold idle RSS by 63%, but the sampled Turn maxima changed by less than 3% on this workload. See the [HTTPS probe](lite.md#active-turn-over-https) for reproduction steps.

## Current prompt footprint

Last measured on nib 0.19.0: the **shared prompt is 1,493 tokens**. It includes the common system instructions and JavaScript tool API, but not selected strategy variants, patches, endpoint-only tool text, or outer request-tool definitions. It is a measure of shared text, not a request total.

| Example | Family → Profile | System | Request tool definitions | Total fixed input |
| --- | --- | ---: | ---: | ---: |
| Codex / GPT-6.2 Sol | GPT → `codex` | 1,827 | 212 | 2,039 |
| Anthropic / Claude Sonnet 5.5 | Claude → `claude` | 1,784 | 201 | 1,985 |
| DeepSeek / DeepSeek Flash | DeepSeek → `deepseek` | 1,804 | 203 | 2,007 |
| Custom Chat Completions / Gemini fixture | Gemini → `default` | 1,687 | 203 | 1,890 |
| Custom Chat Completions / unknown-model fixture | Unknown → `default` | 1,679 | 203 | 1,882 |

These are offline `o200k_base` estimates (not billed usage). The fixtures use cwd `/work`, default limits, no project or global instructions, no history, and no enabled extensions. The tool definitions are taken from the actual protocol encoders. The two custom fixtures exercise routing without implying native service support. The chart below shows nib’s shared-only count alongside the other agents’ historical full counts. The chart does not compare full request overhead on an equal basis.

```sh
zig build prompt-footprint | uv run --no-project --with tiktoken==0.14.0 python scripts/prompt_footprint.py
```

## Historical resource usage

| Agent | Version | Installed size | Idle RSS | Total RSS of 10 idle instances | Fixed prompt per request, ≈tokens |
| --- | --- | ---: | ---: | ---: | ---: |
| nib | 0.9.0 (release, static) | 6 MB | 4.8 MB | 47 MB | 2.3k |
| pi (clean) | 1.4.0 | 108 MB + Node (121 MB) | 124 MB | 1,134 MB | 1.3k |
| pi (everyday extensions) | 1.4.0 | 620 MB + Node | 358 MB | 1,984 MB | 2.4k |
| Codex CLI | 0.166.0 | 305 MB | 275 MB | 1,164 MB | 10.3k |
| Claude Code | 2.1.319 | 324 MB | 174 MB | 1,750 MB | 11.3k |
| prime-agent | 0.10.2 | 63 MB + Python worker | 335 MB | 1,460 MB | 8.9k |
| dsh | dst TUI 0.16.1 | 141 MB + Node | 544 MB | 5,459 MB | 6.2k |

*Measured locally in November 2026, idle TUI in a 140×40 terminal, no model requests; fixed prompts include system and tool definitions. nib re-measured at 0.9.0 under the same conditions (0.5.0 reproduces 3.8 MB / 38 MB there).*

## Prompt sizes as reported

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/bench-prompt-dark.svg">
  <img src="assets/bench-prompt-light.svg" alt="Prompt tokens: nib 0.19.0 shared only 1,493. Historical full counts for other agents: pi clean 1,282; pi with everyday extensions 2,417; dsh 6,236; prime-agent 8,891; Codex CLI 10,260; Claude Code 11,275." width="880">
</picture>

*nib 0.19.0 shows only its shared prompt and common tool API, excluding model profiles and request tool definitions. Other agents retain their November 2026 full fixed-prompt counts.*

## Comparison with Codex CLI

| Metric | nib | Codex CLI | Difference |
| --- | ---: | ---: | ---: |
| Wall time (median) | 128 s | 144 s | 12% faster |
| Cost per task (API prices) | $0.044 | $0.079 | 44% lower |
| Model requests (median) | 13 | 19 | 32% fewer |
| Input tokens per task | 192k | 623k | 69% fewer |
| Tasks passed | 20/20 | 20/20 | — |

*November 2026, gpt-6.1-terra, medium, 4 tasks run 5 times each; nib build from the 0.4 period, codex-cli 0.166.0.*

### Cost per task

| Task | nib | Codex CLI |
| --- | ---: | ---: |
| timers | $0.052 | $0.109 |
| bash-amp | $0.029 | $0.062 |
| grep-column | $0.038 | $0.054 |
| console-tail | $0.059 | $0.090 |

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/bench-cost-dark.svg">
  <img src="assets/bench-cost-light.svg" alt="Cost comparison per task: timers $0.052 / $0.109; bash-amp $0.029 / $0.062; grep-column $0.038 / $0.054; console-tail $0.059 / $0.090 (nib / Codex CLI)." width="880">
</picture>

*Same comparison runs, USD at API prices; each task uses an average close to the median.*

## How measured

- Same model, gpt-6.1-terra, medium effort; 4 tasks run 5 times each, 20 runs total.
- Record wall time, API cost, model requests, input tokens, and tasks passed.
- Measure installed size and idle RSS locally; measure total RSS of 10 instances separately.
- Fixed prompts count system and tool definitions carried by each request.
- Source: [benchmarks/data.json](benchmarks/data.json); run `python3 scripts/charts.py` to regenerate the full-screen, Linux memory, prompt and same-model light/dark SVGs. The Linux charts also read the cumulative raw samples linked above.
