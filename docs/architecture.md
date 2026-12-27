# Architecture

Kerio Split is a **standalone Kerio Control VPN client and split-tunnel manager**. It implements the Kerio Control VPN wire protocol directly in Rust (`vpn-core/` → `keriosplit-vpn`) and applies native split routes without installing full-tunnel `0/1` hijack routes.

Flow:

1. Probe and pin the Kerio Control server's TLS certificate SHA-256 fingerprint (`keriosplit-vpn probe-cert`).
2. Establish a direct Kerio Control VPN tunnel (`keriosplit-vpn connect`: TLS control on TCP 4090 + AES-128-GCM data on UDP 4090) and bring up a native TUN interface (`utun` on macOS, `kerio0` on Linux, Wintun on Windows).
3. Detect the live tunnel via `BuiltIn/state.json` (plus optional fallback for System VPN / OpenVPN).
4. Apply only your configured `vpnRoutes` / `bypassRoutes` — LAN and general internet stay local (or route via your optional Outbound VPN).

## Tree

| Path | Role |
| --- | --- |
| `vpn-core/` | Cross-platform Rust Kerio Control VPN protocol engine (`keriosplit-vpn`: TLS, AES-128-GCM, utun/tun/wintun) |
| `docs/protocol-spec.md` | Clean-room Kerio Control VPN v1–v4 wire protocol specification |
| `config/` | Shared JSON example (`config.example.json`) |
| `core/keriosplit/` | Shared Python CLI + config + dry-run engine |
| `platforms/macos/` | Shipping SwiftUI app + Keychain credentials + passwordless `keriosplit-ctl` helper |
| `platforms/linux/` | `ip route` adapter + Docker smoke |
| `platforms/windows/` | CLI package (WinAPI route adapter in progress; `keriosplit-vpn` supports Wintun directly) |

## macOS (shipping)

```text
App (SwiftUI + macOS Keychain)
  → BuiltInKerioManager / HelperService
  → keriosplit-ctl (NOPASSWD sudoers, installed once)
  → split-tunnel.sh
      ├── vpn-start / vpn-stop → keriosplit-vpn (root utun, AES-128-GCM, BuiltIn/state.json)
      ├── apply / restore / guard → native BSD split routes
      └── outbound-start / outbound-stop → optional sing-box outbound TUN
```

## Shared CLI

```bash
PYTHONPATH=core:platforms/linux:platforms/windows \
  python3 -m keriosplit status --platform dry-run
```

## Config

Runtime (macOS):
- Routes & options: `~/Library/Application Support/KerioSplit/Config/config.json`
- Server profiles (no passwords): `~/Library/Application Support/KerioSplit/Config/kerio-profiles.json`
- Passwords: macOS Login Keychain (`dev.ehsanakbari.KerioSplit.vpn`)

Example: [`config/config.example.json`](../config/config.example.json)

See also [protocol-spec.md](protocol-spec.md) and [not-a-kerio-client.md](not-a-kerio-client.md).
