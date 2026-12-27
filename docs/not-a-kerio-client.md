# Built-in Kerio Control VPN Client (Clean-Room Implementation)

Earlier versions of Kerio Split acted only as a split-routing wrapper around the official Kerio Control VPN Client because GFI does not publish a wire specification for the proprietary Kerio VPN protocol.

Starting with `vpn-core/` (`keriosplit-vpn`), Kerio Split now includes a **clean-room, open-source Rust implementation** of the Kerio Control VPN wire protocol (versions 1–4, TCP/UDP port **4090**, TLS control channel + **AES-128-GCM** UDP data channel).

**You no longer need the official Kerio Control VPN Client installed** — nor macOS Accessibility / System Events automation.

## Protocol & Security Properties

Full wire-protocol specification: [protocol-spec.md](protocol-spec.md).

| Property | Implementation |
| --- | --- |
| Control plane | TCP `4090` over TLS (`rustls`), binary framing (`0x4B`, LE length, opcode) |
| Server authentication | Mandatory **SHA-256** (or legacy MD5) leaf certificate fingerprint pinning before sending credentials (`probe-cert` → user verification → pin) |
| Data plane | UDP `4090`, **AES-128-GCM** exclusively (12-byte random IV, 16-byte tag, 64-packet replay window, dual-slot seamless key rotation) |
| Credentials | macOS login Keychain (`KeychainHelper.swift`); passed to root `keriosplit-vpn` via an ephemeral `0600` config file unlinked immediately on read (`--ephemeral-config`) |
| Tunnel interfaces | Native `utun` on macOS, `/dev/net/tun` (`kerio0`) on Linux, `wintun.dll` on Windows |
| Split tunneling | Native — `keriosplit-vpn` never installs full-tunnel `0.0.0.0/1` + `128.0.0.0/1` hijack routes; only configured VPN routes are routed into the tunnel |

## Alternative Backends Still Supported

If your Kerio Control appliance also exposes standard VPN protocols, Kerio Split still supports:

1. **Built-in Kerio VPN (default)** — direct connection via `keriosplit-vpn`
2. **macOS System VPN (L2TP/IPsec / IKEv2)** — via `scutil --nc`
3. **OpenVPN (`.ovpn`)** — exported from Kerio Control 9.5+ user portal (`:4081`)

