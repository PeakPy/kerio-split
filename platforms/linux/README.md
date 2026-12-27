# Linux

CLI route engine for Kerio Split (`ip route`).

**Early preview.** Automated Docker smoke exists; real Kerio + production hosts are **not** covered enough yet. Please run it and [report results](https://github.com/PeakPy/kerio-split/issues/new/choose) (distro, kernel, Kerio client version, apply/restore outcome).

## Release archive

From [Releases](https://github.com/PeakPy/kerio-split/releases) download `keriosplit-*-linux-x86_64.tar.gz` (or `-aarch64`; includes `bin/keriosplit-vpn`), or build:

```bash
make release-linux
```

## Quick test (no root, no Docker)

From repo root:

```bash
PYTHONPATH=core:platforms/linux:platforms/windows \
  python3 -m keriosplit apply --platform dry-run -v
```

Unit tests:

```bash
make test-core
```

## Docker smoke (real `ip route`, fake tunnel)

```bash
make test-linux-docker
```

This does **not** install Kerio VPN Client. It creates a dummy `kvnet0`, fakes full-tunnel hijack routes, runs `apply` / `restore`, and checks the routing table.

## Direct Kerio VPN on Linux (no `kerio-kvc` needed)

Build the native Rust engine (`vpn-core/`) which opens `/dev/net/tun` (`kerio0`) directly:

```bash
make build-vpn-core
./vpn-core/target/release/keriosplit-vpn probe-cert --server vpn.company.com --port 4090
KERIO_VPN_PASSWORD='...' sudo -E ./vpn-core/target/release/keriosplit-vpn connect \
  --server vpn.company.com \
  --username alice \
  --cert-sha256 "AA:BB:..." \
  --routes 192.168.70.0/24
```

You can also use the Python split-route CLI against an active `kerio0` / `kvnet0` tunnel:

```bash
sudo ./bin/keriosplit apply --config /path/to/config.json -v
```
