<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/logo-dark.svg">
    <img src="docs/assets/logo-light.svg" alt="nib" width="96">
  </picture>
</p>

<h1 align="center">nib</h1>

<p align="center"><strong>A coding agent without compromise.</strong></p>
<p align="center">Quality. Performance. Extreme lightness.<br>Built for a future where humans and AI work as peers.</p>
<p align="center">English | <a href="README.zh-CN.md">中文</a></p>

One static binary, with a complete toolchain, persistent sessions, and a terminal interface. Written in Zig, with an embedded JavaScript engine. No Node.js or Python runtime, no resident daemon.

| **4.16 MiB** | **5.65 MiB** | **8.91 MiB** |
| :---: | :---: | :---: |
| Idle full-screen TUI RSS | Binary size | PSS after three working Turns |

<sub>Default ReleaseFast build at <code>68f0c1b</code>, Linux x86-64. <a href="docs/benchmarks.md#linux-memory-iteration">Measurement details</a>.</sub>

## Install

Linux (x86_64, arm64) and macOS (Apple silicon):

```sh
curl -fsSL https://raw.githubusercontent.com/yyydddkkk/nib-code/main/install.sh | sh
```

```sh
cd your-project
nib
```

Use `/provider` to sign in and `/model` to choose a model. Codex, Claude, OpenAI, DeepSeek, Grok, or [your own endpoint](docs/providers.md).

<details>
<summary>Windows preview, updates, and source builds</summary>

Windows x64 preview (PowerShell):

```powershell
irm https://raw.githubusercontent.com/yyydddkkk/nib-code/main/install.ps1 | iex
```

Installs to `%LOCALAPPDATA%\nib\bin`. Add that directory to your user `PATH` or run `nib.exe` by its full path. See [preview limitations](docs/windows-cli-preview.md).

On Linux and macOS, nib installs to `~/.local/bin`. `nib update` upgrades in place. `NIB_VERSION` pins a release; `NIB_INSTALL_DIR` changes the directory.

From source (Zig 0.17): `zig build -Doptimize=ReleaseFast --prefix ~/.local`. For daily development, [install `nib-dev` from local `dev`](docs/developing.md).

</details>

## Why nib

**Programmable execution.** The model writes JavaScript to compose tools in a Run. Read, decide, edit, and verify in one Step, with concurrency where useful. Give models capabilities, not predefined workflows.

**Extreme lightness.** Treat memory, CPU, startup time, binary size, and tokens as resources worth saving. Reduce waste, not capability.

**Clean context.** Keep prompts short. Skills, plugins, MCP, and hooks are opt-in; third-party context is not injected merely because an extension is installed.

**Equal partnership.** Work with an agent that can exercise independent judgment. See what it actually reads, changes, and runs; intervene as needed. The interface derives facts from execution, rather than asking the model to narrate them.

### A Run

```text
  ▎ Fix the addition function and verify it.

   read math.js
   edit 1 file
     math.js  +1 −1
   bash b1 test "$(cat math.js)" = "export const add = (a, b) => a + b;" · <1s

 Fixed the addition operator in math.js. The check passes.
```

<sub>Excerpt from a nib 0.34.0 TUI capture with a local mock provider and real file and shell tools.</sub>

One script, one work unit. Click the operation or press Ctrl+O to inspect the Run; file rows open actual diffs. A separate model request for every tool is unnecessary.

## Performance

We measure the full agent, not only startup. We also measure prompt overhead and task execution. The following are recorded baselines; versions and measurement conditions are stated alongside the results.

### Memory

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/bench-memory-dark.svg">
  <img src="docs/assets/bench-memory-light.svg" alt="Ten idle full-screen TUIs: nib ReleaseFast 43.6 MB total RSS; other agents use historical measurements." width="880">
</picture>

Ten idle full-screen nib instances use **43.6 MB total RSS** (decimal MB). Other agents' measurements are historical. The default Fast build uses 8.91 MiB PSS after three working Turns; an optional mixed build uses 7.11 MiB, with some slower rendering and parsing paths. PSS apportions shared resident pages.

[Full working-memory data](docs/benchmarks.md#linux-memory-iteration) · [Memory experiments](docs/memory-experiments.md) · [Experimental Lite](docs/benchmarks.md#lite-startup-memory)

### Context

**1,882–2,039 tokens** of estimated fixed input per request across five model fixtures in nib 0.19.0, including the actual request tool definitions. The shared prompt alone is 1,493 tokens. No project instructions, history, or enabled extensions in these fixtures.

[Full prompt footprint and counting method](docs/benchmarks.md#current-prompt-footprint)

### Same-model task execution

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/bench-versus-dark.svg">
  <img src="docs/assets/bench-versus-light.svg" alt="nib vs Codex CLI: 128 vs 144 seconds, $0.044 vs $0.079 per task, 13 vs 19 requests, 192k vs 623k input tokens." width="880">
</picture>

**12% faster · 44% lower cost · 32% fewer requests · both 20/20 passed.** Historical comparison, November 2026: nib from the 0.4 period vs Codex CLI 0.166.0, gpt-6.1-terra, medium effort, four tasks repeated five times, API pricing. [Results and methodology](docs/benchmarks.md#comparison-with-codex-cli).

## Design philosophy

<table>
  <tr>
    <td>01 · Quality and performance</td>
    <td>06 · Mechanisms over rules</td>
  </tr>
  <tr>
    <td>02 · Trust and partnership</td>
    <td>07 · Agent-first code</td>
  </tr>
  <tr>
    <td>03 · Extreme lightness</td>
    <td>08 · Measure, don't guess</td>
  </tr>
  <tr>
    <td>04 · Independent judgment</td>
    <td>09 · Simplicity and restraint</td>
  </tr>
  <tr>
    <td>05 · Context purity</td>
    <td>10 · Faith in the future</td>
  </tr>
</table>

> Today's patch may be tomorrow's shackle.

We do not chase trends. We believe intelligence will grow, and that people and AI can grow together. [Read our design philosophy](docs/principles.md).

## Capabilities

| Area | Capabilities |
| :--- | :--- |
| Execution | JavaScript Runs, concurrent tools, background tasks, subagents |
| Sessions | Resume, context compaction, [offline replay](docs/replay.md) |
| Interaction | TUI, CLI, images, interjections, [undo](docs/undo.md) |
| Models | [Providers](docs/providers.md), custom endpoints, model selection, reasoning effort |
| Extensions | [Skills](docs/skills.md), [plugins](docs/plugins.md), [MCP](docs/mcp.md), [hooks](docs/config.md#hooks) — opt-in |
| Control | Local session logs, optional workspace write sandbox, explicit updates |

### Everyday use

```sh
nib                          # interactive TUI
nib ask 'explain the entry points'
nib ask                      # read one request, then return to the shell
nib -c                       # resume the last session in this directory
```

Enter sends, Shift+Enter adds a line, Esc cancels the current Turn, `@` completes file paths. Agents in separate Git worktrees keep running after Esc. Use `/tasks` to check progress, `/stop a1` to stop one agent, or `/stop all` to stop the Turn, tasks and Goals in this Session. Ctrl+S or `/simple` toggles between Normal and Simple. Type `/` for commands; `/help` lists keys. Use `/btw <question>` for a separate, tool-free question while a Turn runs.

Project conventions go in `AGENTS.md`; personal ones in `~/.nib/AGENTS.md`. An experimental [Lite line interface](docs/lite.md) is available on Linux x86-64.

## Safety

nib runs model-written code with your permissions. Bash refuses obviously destructive commands, but this is not complete isolation. On Linux and macOS, opt in to `[sandbox] mode = "workspace"` to limit writes to the project, temp dirs, and build caches. Commit before you start. `/undo` covers nib's edit/write tools, not arbitrary shell side effects.

Sessions are logged locally in `~/.nib/sessions` (mode 0600 on Unix). Full tool arguments and results are not recorded by default; `NIB_RECORD=on` enables [offline replay](docs/replay.md). No telemetry or background update checks. [Configuration](docs/config.md).

## More

[Documentation](docs/README.md) · [Design philosophy](docs/principles.md) · [Benchmarks](docs/benchmarks.md) · [Providers](docs/providers.md) · [Configuration](docs/config.md) · [Releases](docs/releases/) · [MIT](LICENSE)
