# Lite line interface

`nib --lite` is experimental and available on Linux x86-64. `nib` without `--lite` still opens the full-screen TUI. Both use the same configuration, credentials, and session files.

```sh
nib --lite                       # Start a new session
nib --lite -c                    # Continue this directory's latest session
nib --lite --resume SESSION_ID   # Resume a specific session
```

Lite prints lines into the terminal's normal scrollback. Enter sends, Ctrl+C cancels an active Turn, and Ctrl+D at an empty prompt exits. Esc does not cancel and Ctrl+Z does not suspend at the prompt. The first request and any subsequent change to provider, model, effort, or the effective Fast setting print a one-line announcement. `Fast requested` describes the outgoing priority request, not server confirmation. The temporary status line uses the same delay and timer as interactive `nib ask` and disappears when output starts.

| Command | Result |
| --- | --- |
| `/help` | List Lite commands. |
| `/status` | Read the local provider, model, effort and Fast configuration without a model request. |
| `/run N` | Print saved output for Run N in this session, including the saved full-output file when applicable. This never executes a script. |
| `/quit` | Exit Lite. |

Successes print one line per Run; failures include the error. Lite has no full-screen transcript, inline images, or TUI menus. A new worker runs each Turn and restores the session from disk. Lite does not keep provider connections or live background task state between Turns.

## Linux x86-64 measurement

The default build does not use the experimental linker layout. To reproduce it with Zig 0.17.0 and a stripped, statically linked ReleaseFast build:

```sh
zig build -Dtarget=x86_64-linux-musl -Doptimize=ReleaseFast -Dstrip=true --prefix zig-out/lite-baseline
zig build -Dtarget=x86_64-linux-musl -Doptimize=ReleaseFast -Dstrip=true -Dlite-layout=true --prefix zig-out/lite-layout
python3 scripts/lite_rss.py zig-out/lite-baseline/bin/nib --trials 5
python3 scripts/lite_rss.py zig-out/lite-layout/bin/nib --trials 5
python3 scripts/lite_rss.py zig-out/lite-layout/bin/nib --startup-instances 10 --trials 5
```

The probe uses 140×40 PTYs with isolated homes and a loopback mock provider. Startup RSS is sampled one second after `nib >` without typing. It also measures the parent and worker during a Turn (the summed RSS can double-count shared pages), and the parent after the worker exits. The Linux x86-64 experiment reached **156–160 KiB** at startup and **476–480 KiB** after a Turn across local test batches on one host; these are not CI thresholds or release guarantees. For before/after comparisons, measure both binaries on the same machine with the same terminal size and workload.

`src/main.zig` checks `--lite` before it initializes the normal CLI environment. `src/cli/lite.zig` owns the input loop and re-execs `nib` as a worker per Turn or command. A short pipe carries the session ID and banner fingerprint back to the parent; the worker streams output directly to the terminal. `src/cli/lite_runs.zig` shares the read-only run-log parser with replay, and `src/cli/turn_activity.zig` owns the common `ask`/Lite timer. `scripts/lite-layout.ld` groups the startup constants and code in the ELF file. Its musl section and object names can change on a Zig upgrade; an unmatched rule can link successfully, so rerun the baseline and layout probes after upgrading. Do not carry the linker script over to another target.

## Apple silicon handoff

Lite is not implemented on macOS in this change. For a port and measurement on an M5:

1. Start by getting the existing arm64 TUI and `nib ask` baseline on the actual Mac: `zig build -Dtarget=aarch64-macos -Doptimize=ReleaseFast -Dstrip=true`. Keep the compiler version, macOS version, terminal size, CPU architecture, signing state, and binary path with the measurements. Use native arm64, not Rosetta.
2. Keep the parent/worker contract and reuse the worker-side session, status, and Run code. Replace Linux-specific `/proc/self/exe` resolution, raw syscalls, PTY/termios setup, and ELF section attributes behind a platform boundary. On macOS, resolve the absolute current executable (for example via `_NSGetExecutablePath`), use Darwin termios, and prefer `posix_spawn` file actions for passing the prompt pipe and Turn-state descriptor. Preserve process-group Ctrl+C, close the unneeded pipe ends, and restore terminal settings on all exit paths. Start with the normal linker rather than trying to translate `lite-layout.ld`.
3. Adapt `scripts/lite_rss.py` before using it on macOS: it currently uses Linux `/proc/<pid>/smaps_rollup` and `/proc` child enumeration. Use `ps -o rss= -p PID` for RSS in KiB and `vmmap -summary PID` to investigate file-backed versus private mappings. Record physical footprint separately if collected; it is not RSS. Measure startup one second after the prompt with no input, during a controlled mock Turn with a Run, and after the worker exits. Run at least five trials per variant; report medians and variability. Compare macOS variants on the same machine, not absolute macOS versus Linux RSS.
4. Verify CJK editing and terminal restoration, streaming and cancellation, resuming the same session, and `/run N` without model requests or repeated side effects. If the startup footprint is worth tuning further, inspect Mach-O segments with `otool -l` and resident mappings with `vmmap` before changing linker ordering. ELF section names, musl startup symbols, and Linux's observed 64 KiB mapping behavior do not transfer to Mach-O, dyld, or the Mac's VM page size.
