<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/logo-dark.svg">
    <img src="docs/assets/logo-light.svg" alt="nib" width="96">
  </picture>
</p>

<h1 align="center">nib</h1>

<p align="center">English | <a href="README.zh-CN.md">中文</a></p>

A small, focused, quiet coding agent.

nib works in Runs: the model writes one JavaScript script that reads, edits and checks your project in a single step.

## Numbers

### Memory: ten idle instances

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/bench-memory-dark.svg">
  <img src="docs/assets/bench-memory-light.svg" alt="Total idle RSS for ten instances: nib 0.30.1 49.5 MB; pi clean 1,134 MB; Codex CLI 1,164 MB; prime-agent 1,460 MB; Claude Code 1,750 MB; pi with extensions 1,984 MB; dsh 5,459 MB." width="880">
</picture>

**nib 0.30.1:** 6.9 MB static Linux x86-64 binary · 4.9 MB idle RSS in a 140×40 terminal · no runtime dependencies. Other agents retain their historical figures. [Measurement details →](docs/benchmarks.md#current-nib-resource-usage)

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

## More

[Principles](docs/principles.md) · [Docs](docs/README.md) · [Providers](docs/providers.md) · [Config](docs/config.md) · [Releases](docs/releases/) · [MIT](LICENSE)
