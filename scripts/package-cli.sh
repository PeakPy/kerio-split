#!/usr/bin/env bash
# Build portable CLI archives for Linux and Windows (shared core + OS adapter).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERSION="$(tr -d '[:space:]' < "$ROOT/VERSION")"
DIST="${DIST_DIR:-$ROOT/dist}"
TARGET="${1:-all}"
# Optional: prebuilt keriosplit-vpn binaries to bundle (CI sets these).
VPN_BIN_LINUX="${VPN_BIN_LINUX:-}"
VPN_BIN_WINDOWS="${VPN_BIN_WINDOWS:-}"
# Optional archive suffix, e.g. "-x86_64" / "-aarch64".
ARCH_SUFFIX="${ARCH_SUFFIX:-}"

mkdir -p "$DIST"

stage_common() {
  local stage="$1"
  mkdir -p "$stage/lib" "$stage/bin" "$stage/config"
  cp -R "$ROOT/core/keriosplit" "$stage/lib/"
  cp "$ROOT/config/config.example.json" "$stage/config/"
  find "$stage/lib" -type d -name '__pycache__' -prune -exec rm -rf {} + 2>/dev/null || true
  find "$stage/lib" -type f -name '*.pyc' -delete 2>/dev/null || true
}

write_python_launcher() {
  local path="$1"
  local default_platform="$2"
  cat > "$path" <<EOF
#!/usr/bin/env python3
"""Kerio Split CLI launcher (portable archive)."""
from __future__ import annotations

import os
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path[:0] = [str(ROOT / "lib")]

os.environ.setdefault("KERIOSPLIT_PLATFORM", "${default_platform}")
if "KERIOSPLIT_CONFIG" not in os.environ:
    example = ROOT / "config" / "config.example.json"
    if example.is_file():
        os.environ["KERIOSPLIT_CONFIG"] = str(example)

from keriosplit.cli import main

raise SystemExit(main())
EOF
  chmod +x "$path"
}

package_linux() {
  local name="keriosplit-${VERSION}-linux${ARCH_SUFFIX}"
  local stage="$DIST/${name}"
  rm -rf "$stage" "$DIST/${name}.tar.gz"
  stage_common "$stage"
  cp -R "$ROOT/platforms/linux/keriosplit_linux" "$stage/lib/"
  cp "$ROOT/platforms/linux/README.md" "$stage/README.md"
  write_python_launcher "$stage/bin/keriosplit" "linux"
  if [[ -n "$VPN_BIN_LINUX" && -f "$VPN_BIN_LINUX" ]]; then
    cp "$VPN_BIN_LINUX" "$stage/bin/keriosplit-vpn"
    chmod +x "$stage/bin/keriosplit-vpn"
  fi
  cat > "$stage/INSTALL.txt" <<TXT
Kerio Split ${VERSION} — Linux CLI

Requires: Python 3.9+, iproute2 (ip), root for apply/restore.

  export PATH="\$PWD/bin:\$PATH"
  keriosplit ping
  sudo keriosplit apply --config ./config/config.example.json -v
  sudo keriosplit restore
  keriosplit status

Built-in Kerio Control VPN client (if bin/keriosplit-vpn is present):

  bin/keriosplit-vpn probe-cert --server vpn.example.com
  printf '%s' "\$PASS" | sudo bin/keriosplit-vpn connect --server vpn.example.com \\
    --username USER --password-stdin --cert-sha256 FINGERPRINT

Independent open-source client; not affiliated with GFI/Kerio.
TXT
  tar -C "$DIST" -czf "$DIST/${name}.tar.gz" "$name"
  rm -rf "$stage"
  echo "Linux archive: $DIST/${name}.tar.gz"
}

package_windows() {
  local name="keriosplit-${VERSION}-windows${ARCH_SUFFIX}"
  local stage="$DIST/${name}"
  rm -rf "$stage" "$DIST/${name}.zip" "$DIST/${name}.tar.gz"
  stage_common "$stage"
  cp -R "$ROOT/platforms/windows/keriosplit_windows" "$stage/lib/"
  cp "$ROOT/platforms/windows/README.md" "$stage/README.md"
  write_python_launcher "$stage/bin/keriosplit" "windows"
  if [[ -n "$VPN_BIN_WINDOWS" && -f "$VPN_BIN_WINDOWS" ]]; then
    cp "$VPN_BIN_WINDOWS" "$stage/bin/keriosplit-vpn.exe"
  fi
  cat > "$stage/bin/keriosplit.cmd" <<'TXT'
@echo off
setlocal
set "ROOT=%~dp0.."
set "PYTHONPATH=%ROOT%\lib;%PYTHONPATH%"
if not defined KERIOSPLIT_PLATFORM set KERIOSPLIT_PLATFORM=windows
if not defined KERIOSPLIT_CONFIG set KERIOSPLIT_CONFIG=%ROOT%\config\config.example.json
python -m keriosplit %*
TXT
  cat > "$stage/INSTALL.txt" <<TXT
Kerio Split ${VERSION} — Windows CLI (preview)

Shared config/CLI (dry-run only on Windows for now):

  set PYTHONPATH=%CD%\\lib
  python -m keriosplit ping --platform dry-run

Built-in Kerio Control VPN client (run from an Administrator prompt):

  1. Download wintun.dll (https://www.wintun.net/) and put it next to bin\\keriosplit-vpn.exe
  2. bin\\keriosplit-vpn.exe probe-cert --server vpn.example.com
  3. bin\\keriosplit-vpn.exe connect --server vpn.example.com --username USER --cert-sha256 FINGERPRINT

Independent open-source client; not affiliated with GFI/Kerio.
TXT
  (
    cd "$DIST"
    python3 -m zipfile -c "${name}.zip" "$name"
    echo "Windows archive: $DIST/${name}.zip"
  )
  rm -rf "$stage"
}

case "$TARGET" in
  linux) package_linux ;;
  windows) package_windows ;;
  all)
    package_linux
    package_windows
    ;;
  *)
    echo "usage: $0 [linux|windows|all]" >&2
    exit 2
    ;;
esac
