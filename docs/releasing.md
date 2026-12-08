# Releasing

Stable releases batch useful changes that have already passed PR CI and merged. For daily use without publishing a release, [install `nib-dev` from local `dev`](developing.md).

1. Bump only `.version` in `build.zig.zon` to a stable `X.Y.Z` version (no leading zeros).
2. Add `docs/releases/<version>.md`: start with `# nib <version>` and the English notes, then `---`, then `# nib <version>（中文）` and the same notes in Chinese.
3. Open a metadata-only PR and wait for the [lightweight CI gate](ci.md#release-metadata) to pass. Mixed application or dependency changes take full CI, so land those separately first.
4. After the metadata PR merges, and only with maintainer approval, push tag `v<version>` on the intended `main` commit containing that version and those notes. Merging by itself does not publish a release.

The release workflow checks the tag against the package version, builds stripped Linux (static musl, x86_64 and arm64) and macOS (Apple silicon) binaries, and tests the installer on each platform. It also builds the Windows x64 preview and runs the offline ConPTY TUI, CLI, and process-tree smoke tests against the unzipped executable on Windows. `SHA256SUMS` covers all four archives. The Windows zip contains only `nib.exe`; the release job also exercises the PowerShell installer and self-updater. See the [preview limitations](windows-cli-preview.md). A release is published as latest only after the checks pass. Re-running the workflow replaces assets on an existing release.

The installer verifies SHA-256 by default. `NIB_SKIP_VERIFY=1` disables verification. For local testing, set `NIB_DOWNLOAD_BASE=file:///absolute/path/to/assets` and `NIB_INSTALL_DIR` to a temporary directory.

`nib update [version]` uses the same release assets and checksum verification as the installer, replacing the executable in place. It honors `NIB_DOWNLOAD_BASE` and `NIB_SKIP_VERIFY=1`. HTTP and HTTPS proxies use the standard HTTP client environment settings. Updates run only on request. On Linux and macOS, running Sessions keep using their own executable image for internal tool helpers and child agents, even after the installed binary is replaced. Linux uses `/proc/self/exe`; macOS pins the executable by hard link (or copies it if hard links are unavailable) under `$NIB_HOME/executables/`. Each process holds a lease lock on its private directory, removes it on normal exit, and sweeps abandoned directories on subsequent Session startup. Live processes' pins are not removed. New processes launched from the installation path use the new version.
