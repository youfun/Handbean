# Handbean MyGo desktop shell

Shared Go/MyGo host for the experimental Windows amd64 and Debian/Linux amd64 desktop packages. Windows uses the system WebView2 runtime; Linux uses GTK 3 and WebKitGTK 4.1. Both hosts start the same bundled Phoenix release and share backend ownership, port, logging, navigation, and shutdown behavior.

Experimental status appears only in artifact filenames. The application name, `com.youfun.handbean` identifier, Debian `handbean` package, and existing user-data paths remain stable.

## Layout

- `main.go`: application/window lifecycle and missing WebView guidance.
- `internal/core`: platform launch plans and navigation policy.
- `internal/backend`: shared backend lifecycle plus platform process-tree handling.
- `internal/shell`: MyGo resource, user-data, runtime, and log paths.
- `scripts/fetch_web_release.ps1` and `scripts/build_app.ps1`: Windows import/package flow.
- `scripts/fetch_web_release.sh` and `scripts/build_app.sh`: Linux import/package flow.
- `resources/handbean-web/`: imported OTP release; generated and ignored.

Linux starts `bin/handbean` in its own process group with `Pdeathsig=SIGTERM`. Quit first runs the release `stop` RPC, then uses bounded `SIGTERM`/`SIGKILL` process-group cleanup. Windows keeps its existing `cmd.exe` and `taskkill /T /F` behavior. A shell attached to an explicitly configured existing Handbean port never signals that backend.

MyGo owns platform application paths: `%AppData%`-style paths on Windows and XDG paths on Linux. The shared Handbean database and persisted secret retain the release-compatible `~/.handbean` locations.

## Build

Windows, from PowerShell at the repository root:

```powershell
./scripts/windows/build_gui.ps1
```

Output:

- `desktop/mygo/Handbean-windows-amd64-experimental.zip`
- `desktop/mygo/Handbean-windows-amd64-experimental.zip.sha256`

Debian/Linux amd64, with the repository tool versions and `patchelf` installed:

```bash
bash scripts/linux/build_gui.sh
```

Output:

- `desktop/mygo/Handbean-linux-amd64-experimental.tar.gz`
- `desktop/mygo/Handbean-linux-amd64-experimental.tar.gz.sha256`
- `desktop/mygo/Handbean-linux-amd64-experimental.deb`
- `desktop/mygo/Handbean-linux-amd64-experimental.deb.sha256`

The Linux builder isolates Mix build/dependency paths and preserves native artifacts produced by another host. Import validates SHA-256, archive paths, symlink containment, launcher/version metadata, and permissions before replacing an existing payload. Package verification checks Debian identity/dependencies, Linux amd64 ELF headers, bundled ERTS/NIFs, unresolved dynamic libraries, and checksum sidecars.

For a published Web release only, set `HANDBEAN_WEB_TAR` and run `scripts/fetch_web_release.sh`, then `scripts/build_app.sh` from this directory.

## Verify

```bash
go test ./...
```

On Debian, install the generated package with `sudo apt install ./Handbean-linux-amd64-experimental.deb`. Confirm `/usr/bin/handbean`, `/opt/handbean`, the desktop entry, Web UI startup, LiveView connection, and owned-backend cleanup on quit. An explicitly attached backend must remain running. Removing the package must not remove per-user Handbean data.

The experimental Linux target is currently amd64 only. Linux CI runner integration, signing, auto-update, and additional architectures are deferred.
