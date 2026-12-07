<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/logo-dark.svg">
    <img src="docs/assets/logo-light.svg" alt="nib" width="96">
  </picture>
</p>

<h1 align="center">nib</h1>

<p align="center">English | <a href="README.zh-CN.md">中文</a></p>

**A complete coding agent, built to stay small.**

One static binary with tools, persistent sessions and a terminal interface. No Node.js or Python runtime, no resident daemon.

nib works in Runs: the model writes one JavaScript script that reads, edits and checks your project in a single step. The interface shows what actually happened instead of asking the model to describe it again.

On Linux x86-64, the current development build uses **4.16 MiB idle RSS** in the full-screen TUI; the optional size-optimized build uses **7.11 MiB PSS after three working Turns**. [Measurements and the work behind them](#memory-from-idle-to-real-work).

## Install

Linux (x86_64, arm64) and macOS (Apple silicon):

```sh
curl -fsSL https://raw.githubusercontent.com/yyydddkkk/nib-code/main/install.sh | sh
```

Installs to `~/.local/bin`. `nib update` upgrades in place. `NIB_VERSION` pins a release, `NIB_INSTALL_DIR` changes the directory.

Windows x64 preview (run in PowerShell):

```powershell
irm https://raw.githubusercontent.com/yyydddkkk/nib-code/main/install.ps1 | iex
```

Installs to `%LOCALAPPDATA%\nib\bin`. Add that directory to your user `PATH`, or run `nib.exe` by its full path. See the [Windows preview](docs/windows-cli-preview.md) for platform limitations.

From source (Zig 0.17): `zig build -Doptimize=ReleaseFast --prefix ~/.local`

For daily development without replacing stable `nib`, [install `nib-dev` from local `dev`](docs/developing.md).

## Use

Ctrl+S or `/simple` toggles between Normal and the quieter Simple view.

Optional sandboxed `after_edit` and `turn_end` commands: [hooks](docs/config.md#hooks).

```sh
cd your-project
nib                          # interactive TUI
nib ask                      # type one request at nib >, then return to the shell
nib ask 'explain the entry points'
nib -c                       # continue the last session here
```

Run `nib`, then `/provider` to sign in; `/model` picks a model. Codex, Claude, OpenAI, DeepSeek, Grok or [your own endpoint](docs/providers.md).

Enter sends, Shift+Enter adds a line, Esc cancels. Type `/` for commands: `/provider`, `/model`, `/effort`, `/undo`, `/tasks`, `/skills`, `/status`. `@` completes file paths.

Use `/btw <question>` to ask a separate, tool-free question while a Turn runs. Esc closes the side panel without interrupting the Turn.

`/mcp` turns on MCP servers from config.toml. [Plugins](docs/plugins.md) bundle skills, commands and MCP servers: `nib plugin install <path-or-git-url>`, then `/plugins on <name>`. Installed plugins are off by default.

With no prompt argument, `nib ask` reads one line from a terminal and prints only the final answer or error. A temporary status line updates on stderr while it works. If your shell has no `n` command, `alias n='nib ask'` gives you a shorter entry point.

On Linux x86-64, `nib --lite` opens an experimental line interface with normal terminal scrollback, without changing the default TUI. [Commands, measurements, and porting notes →](docs/lite.md)

Project conventions go in `AGENTS.md`; personal ones in `~/.nib/AGENTS.md`.

## A Run

```text
  Run · edit 2 files · bash
    src/grep.zig +38 −9 · src/tools.zig +2 −1
    read src/grep.zig · read src/tools.zig · grep src
    └─ b1 zig build test · 1s · completed ✓ exit 0

  1 Run · 2 steps · 41s · 6.6k tokens
```

One block per script: what changed, what was read, what ran. Click a Run to see its diff, result and script; Ctrl+O opens the latest.

## Safety

nib runs model-written code with your permissions, like you would. bash refuses obviously destructive commands; `[sandbox] mode = "workspace"` limits writes to the project, temp dirs and build caches (Landlock on Linux, sandbox-exec on macOS). Commit before you start. Sessions are logged locally in `~/.nib/sessions` (mode 0600). Full tool arguments/results are not recorded by default; set `NIB_RECORD=on` to enable [offline replay](docs/replay.md).

## Memory: from idle to real work

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/bench-linux-memory-dark.svg">
  <img src="docs/assets/bench-linux-memory-light.svg" alt="Full-agent Linux memory in MiB: 0.32.4 release, development Fast, and mixed. Idle RSS 4.33, 4.16, 3.56; working PSS 8.84, 8.91, 7.11." width="880">
</picture>

| Linux x86-64, MiB | 0.32.4 release | Development Fast | Development mixed |
| --- | ---: | ---: | ---: |
| Binary size | 5.64 | 5.65 | 3.65 |
| One idle full-screen TUI RSS | 4.33 | 4.16 | **3.56** |
| Ten idle TUIs, total PSS | 14.08 | **11.83** | 12.28 |
| PSS after three working Turns | 8.84 | 8.91 | **7.11** |
| Sampled peak agent RSS | 13.49 | 13.49 | **10.26** |
| Wide terminal, post-Turn PSS with history | 9.77 | 9.13 | **7.27** |

Medians of five idle and seven working trials. The working probe reads, searches, edits, runs a shell and delegates to a concurrent subagent over loopback HTTPS, independent of model speed. PSS apportions shared resident pages; peak RSS is sampled. Development means the unreleased source build at `68f0c1b`. Fast remains the default; mixed uses ReleaseSmall for the application and ReleaseFast for QuickJS, trading some rendering and parsing speed for working memory. [Data and reproduction →](docs/benchmarks.md#linux-memory-iteration)

### Small is a process, not a single trick

We measure idle and working Sessions, long history, reconnects and large outputs rather than optimize startup alone. Tools, history, images and rendering remain intact.

- **Keep fewer copies:** scope Run arguments, source-log serialization and streaming JSON to their actual lifetimes. Three large-script Turns retain about 1 MiB less memory afterward.
- **Reduce peaks without dropping history:** encode Chat Completions image history one message at a time, cutting sampled peak RSS from 20.5 to 11.0 MiB. Releasing the uploaded body saves another roughly 4 MiB while waiting for the model.
- **Make every screen cell count:** inline short graphemes and pack style flags without reducing color fidelity. A wide-terminal scroll test emitted the same 56,910 bytes with 756 KiB less RSS across two separate iterations.
- **Measure trade-offs:** test ReleaseSmall, mixed optimization and unused alternate signal stacks. Keep Fast as the default, record slower paths and experiments that did not pay off. Ordinary short-session Fast steady-state memory is essentially unchanged.

[Memory experiments →](docs/memory-experiments.md) · [Full-agent measurement protocol →](docs/full-agent-memory.md)

### Ten idle full-screen TUIs

Development Fast uses **43.6 MB** total RSS for ten instances (not Lite). Other agents retain their historical measurements; they were not re-tested. Decimal MB preserves the historical chart's units.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/bench-memory-dark.svg">
  <img src="docs/assets/bench-memory-light.svg" alt="Ten idle full-screen instances: nib development Fast 43.6 MB total RSS; other agents are historical measurements." width="880">
</picture>

## Historical benchmarks

### Experimental Lite: ten idle instances

**Ten idle nib Lite instances: 1.59 MB total RSS.** Measured at startup on Linux x86-64 with the experimental linker layout. Other agents retain their historical measurements. [Measurement details →](docs/benchmarks.md#lite-startup-memory)

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/bench-lite-subpixel-dark.svg">
  <img src="docs/assets/bench-lite-subpixel-light.svg" alt="Ten idle instances at true linear scale: nib Lite 1.59 MB, pi 1,134 MB, Codex CLI 1,164 MB, prime-agent 1,460 MB, Claude Code 1,750 MB, pi with extensions 1,984 MB, and dsh 5,459 MB. An inset magnifies the Lite bar 100 times." width="820">
</picture>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/bench-lite-waffle-dark.svg">
  <img src="docs/assets/bench-lite-waffle-light.svg" alt="A waffle grid shows Claude Code's per-instance average as about 1,101 Lite units. Scaled nested squares compare dsh, Claude Code, and Lite." width="820">
</picture>

**During a Turn:** Lite starts a short-lived worker instead of keeping a daemon. In a local HTTPS tool test, sampled RSS for the full process tree reached about 20 MiB with either layout. [Active memory measurements →](docs/benchmarks.md#lite-memory-during-a-turn)


### Prompt length

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/bench-prompt-dark.svg">
  <img src="docs/assets/bench-prompt-light.svg" alt="Prompt tokens: nib 0.19.0 shared only 1,493. Historical full counts for other agents: pi clean 1,282; pi with everyday extensions 2,417; dsh 6,236; prime-agent 8,891; Codex CLI 10,260; Claude Code 11,275." width="880">
</picture>

**nib 0.19.0's shared prompt is 1,493 tokens**, including the common tool API but excluding model profiles and request tool definitions. Other agents show historical full fixed-prompt counts, measured on a different basis. [Full fixed input by model family →](docs/benchmarks.md#current-prompt-footprint)

### Same-model comparison: Codex CLI

**12% faster · 44% cheaper · 32% fewer requests · 20/20 passed**

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/bench-versus-dark.svg">
  <img src="docs/assets/bench-versus-light.svg" alt="nib vs Codex CLI on the same model: wall time 128 s vs 144 s; cost per task $0.044 vs $0.079; requests 13 vs 19; input tokens 192k vs 623k." width="880">
</picture>

*Task benchmark: Nov 2026 · gpt-6.1-terra, medium · 20 runs vs Codex CLI 0.166.0 at API prices.*


## More

[Principles](docs/principles.md) · [Docs](docs/README.md) · [Providers](docs/providers.md) · [Config](docs/config.md) · [Releases](docs/releases/) · [MIT](LICENSE)
