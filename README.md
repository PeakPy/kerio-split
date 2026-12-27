# Kerio Split

<img src="assets/branding/banner-hero.png" alt="Kerio Split" width="100%">

**Direct, open-source Kerio Control VPN client and split-tunnel manager.**

Kerio Split connects **directly** to Kerio Control VPN servers (TCP/UDP `4090`, TLS control + **AES-128-GCM** data) via a built-in clean-room Rust engine (`vpn-core/` → `keriosplit-vpn`) and routes **only the networks you configure** through the VPN — no official Kerio Control VPN Client and no macOS Accessibility permissions required.

| | |
| --- | --- |
| **What it is** | Standalone Kerio Control VPN client + split-tunnel router ([protocol spec](docs/protocol-spec.md)) |
| **Security** | Mandatory SHA-256 certificate pinning, AES-128-GCM only, macOS Keychain passwords |
| **Platforms** | macOS · Linux · Windows |
| **License** | [MIT](LICENSE) |

[![CI](https://github.com/PeakPy/kerio-split/actions/workflows/ci.yml/badge.svg)](https://github.com/PeakPy/kerio-split/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/PeakPy/kerio-split)](https://github.com/PeakPy/kerio-split/releases)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

---

## Platforms at a glance

| Platform | Deliverable | Maturity | Notes |
| --- | --- | --- | --- |
| **macOS** | Native SwiftUI app + bundled `keriosplit-vpn` | **Stable** | Direct native `utun` Kerio VPN + split routes + macOS Keychain + optional sing-box outbound |
| **Linux** | `keriosplit-vpn` (`/dev/net/tun`) + CLI (`ip route`) | **Preview** | Direct standalone VPN (`kerio0`) with `--routes` split routing; no `kerio-kvc` needed |
| **Windows** | `keriosplit-vpn` (`wintun.dll`) + CLI | **Preview** | Direct Wintun VPN engine in `vpn-core/`; Python CLI route adapter stub |

Same config shape on every OS: [`config/config.example.json`](config/config.example.json).

macOS also offers **Outbound** (built-in sing-box or external V2Box/Clash), Kerio **pin/ignore**, **server-pushed route import**, and **route guard** so a second VPN does not steal corporate CIDRs.

---

## Download

Get the latest build from **[Releases](https://github.com/PeakPy/kerio-split/releases)**.

| File | Use on |
| --- | --- |
| `KerioSplit.pkg` / `KerioSplit.dmg` | macOS (Apple Silicon) |
| `KerioSplit-Uninstall.pkg` | macOS removal |
| `keriosplit-*-linux.tar.gz` | Linux |
| `keriosplit-*-windows.zip` | Windows |

---

## macOS

Native app for macOS 13+ (arm64) — **no official Kerio Control VPN Client required**.

1. Install the `.pkg` (unsigned builds: right-click → **Open**)
2. Launch **Kerio Split** → **Install route helper** (one admin password)
3. Open **Settings → Built-in Kerio Control VPN**, enter Server, Username, Password (saved in macOS Keychain), click **Check certificate** → **Trust & pin SHA-256**, and **Save profile**
4. Click **Connect All** — opens the direct AES-128-GCM `utun` tunnel and applies only your VPN routes

Runtime config:
- `~/Library/Application Support/KerioSplit/Config/config.json`
- `~/Library/Application Support/KerioSplit/Config/kerio-profiles.json` (passwords stay in Keychain)

Build from source (requires Rust toolchain + Xcode Command Line Tools):

```bash
make build           # compiles vpn-core + dist/KerioSplit.app
make release-macos   # builds pkg + uninstall + DMG
open dist/KerioSplit.pkg
```

Details: [platforms/macos](platforms/macos)

---

## Standalone `keriosplit-vpn` CLI (macOS / Linux / Windows)

Build the cross-platform Rust VPN engine directly:

```bash
make build-vpn-core
make test-vpn-core

# 1. Inspect & verify server TLS certificate fingerprint
./vpn-core/target/release/keriosplit-vpn probe-cert --server vpn.company.com --port 4090

# 2. Connect directly with pinned SHA-256 and native split routes (no official Kerio client!)
KERIO_VPN_PASSWORD='...' sudo -E ./vpn-core/target/release/keriosplit-vpn connect \
  --server vpn.company.com \
  --username alice \
  --cert-sha256 "AA:BB:CC:..." \
  --routes 192.168.70.0/24,10.10.0.0/16
```

- **macOS:** creates a native `utunX` interface and installs only the specified `--routes`.
- **Linux:** creates a native `kerio0` interface via `/dev/net/tun` and applies routes via `ip route`.
- **Windows:** place `wintun.dll` beside `keriosplit-vpn.exe` and run elevated; creates a native Wintun adapter (`KerioSplit`) and applies split routes via `route add`.

---

## Linux & Windows Split CLI

The Python split-route CLI also continues to work alongside `keriosplit-vpn` (or any existing tunnel):

```bash
make test-core
make test-linux-docker
```

Docs: [platforms/linux/README.md](platforms/linux/README.md) · [platforms/windows/README.md](platforms/windows/README.md) · [docs/ports.md](docs/ports.md)

---

## Architecture & Repo Layout

```text
vpn-core/                 Rust Kerio Control VPN client (TLS/UDP 4090, AES-128-GCM, utun/tun/wintun)
core/keriosplit/          Shared Python config, CLI, dry-run engine
platforms/macos/          SwiftUI app + Keychain + helper packaging
platforms/linux/          iproute2 adapter + Docker smoke
platforms/windows/        Windows CLI adapter
config/                   Example config.json
docs/protocol-spec.md     Clean-room Kerio Control VPN v1–v4 wire specification
```

Architecture: [docs/architecture.md](docs/architecture.md) · Protocol details: [docs/protocol-spec.md](docs/protocol-spec.md)

---

## How it works

```text
Kerio Split (SwiftUI + macOS Keychain / CLI)
        ↓  TLS 4090 (pinned SHA-256) + UDP 4090 (AES-128-GCM)
Built-in keriosplit-vpn engine
        ↓  native utun / kerio0 / Wintun (no 0/1 hijack)
Split route engine
        ↓  install ONLY your VPN + bypass CIDRs
Done — corporate networks use Kerio, everything else stays local (or uses Outbound)
```

---

## Contributing

- Branches: `main` (stable / releases), `develop` (integration)
- macOS packaging and Linux/Windows CLI: see [CONTRIBUTING.md](CONTRIBUTING.md)
- Port feedback template: [Issues](https://github.com/PeakPy/kerio-split/issues/new/choose)
- Security: [SECURITY.md](SECURITY.md)

```bash
make help
make release-all    # macOS pkg/DMG + Linux tar.gz + Windows zip
```

---

## License

[MIT](LICENSE) © Ehsan Akbari

Kerio® is a trademark of its owners. This project is not affiliated with GFI / Kerio.
