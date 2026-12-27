# Windows

Built-in Kerio VPN client (`keriosplit-vpn.exe`, Wintun) plus the shared CLI (dry-run). The Python route engine is still a stub; the VPN client installs its own routes.

**Early preview.** This port has **not** been tested enough on real Windows + Kerio setups. Please try the archive (even dry-run) and [send feedback](https://github.com/PeakPy/kerio-split/issues/new/choose) — OS build, Python version, and any errors.

## Release archive

From [Releases](https://github.com/PeakPy/kerio-split/releases) download `keriosplit-*-windows.zip`, or build:

```bash
make release-windows
```

Inside the archive:

```bat
set PYTHONPATH=%CD%\lib
python -m keriosplit ping --platform dry-run
```

## Can we test with Docker on a Mac?

**No.** Docker Desktop on macOS only runs **Linux** containers. Windows containers need a Windows host/VM.

## Lightweight options on Apple Silicon

| Option | Size / notes |
| --- | --- |
| [UTM](https://mac.getutm.app/) + Windows 11 ARM | Real Windows; best for Kerio Client + routes |
| Parallels / VMware Fusion | Same idea, paid |
| Cloud Windows ARM/x64 VM | If local disk is tight |

Use `--platform dry-run` to validate shared config/CLI; use `keriosplit-vpn.exe` for the actual tunnel.

## Direct Kerio VPN on Windows (`wintun.dll`)

`vpn-core/` supports Windows natively via `wintun.dll` (no official Kerio VPN Client required):

1. Build on Windows with `cargo build --release --manifest-path vpn-core/Cargo.toml`
2. Place official `wintun.dll` (matching your CPU arch) next to `keriosplit-vpn.exe`
3. Run from an elevated prompt:

```bat
keriosplit-vpn.exe probe-cert --server vpn.company.com --port 4090
set KERIO_VPN_PASSWORD=...
keriosplit-vpn.exe connect --server vpn.company.com --username alice --cert-sha256 "AA:BB:..." --routes 192.168.70.0/24
```

## Shared tests (on macOS)

```bash
make test-core
```
