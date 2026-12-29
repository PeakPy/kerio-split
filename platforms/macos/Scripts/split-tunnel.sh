#!/bin/bash
# Kerio Control split-tunnel engine for macOS.
# Reads config JSON (vpn routes, bypass routes, options).
#
# Usage: sudo ./Scripts/split-tunnel.sh capture|apply|restore|status
set -euo pipefail

REPO="$(cd "$(dirname "$0")/../../.." && pwd)"
REAL_HOME="${SUDO_USER:+$(eval echo "~${SUDO_USER}")}"
REAL_HOME="${REAL_HOME:-$HOME}"
SUPPORT="${REAL_HOME}/Library/Application Support/KerioSplit"
STATE_DIR="$SUPPORT"
FALLBACK="${REAL_HOME}/.kerio-split"

if [[ "$(id -u)" -eq 0 && -n "${SUDO_USER:-}" ]]; then
  mkdir -p "$SUPPORT/Config" "$SUPPORT/Scripts" 2>/dev/null || true
  chown -R "${SUDO_USER}:staff" "$SUPPORT" 2>/dev/null || true
  chmod -R u+rwX "$SUPPORT" 2>/dev/null || true
fi

if [[ ! -d "$STATE_DIR" ]] || { [[ "$(id -u)" -ne 0 ]] && [[ ! -w "$STATE_DIR" ]]; }; then
  STATE_DIR="$FALLBACK"
fi
mkdir -p "$STATE_DIR"
STATE_FILE="$STATE_DIR/saved-routes.env"

CONFIG_FILE="${KERIOSPLIT_CONFIG:-}"
if [[ -z "$CONFIG_FILE" ]]; then
  for c in \
    "$SUPPORT/Config/config.json" \
    "$FALLBACK/Config/config.json" \
    "$(cd "$(dirname "$0")/.." && pwd)/Config/config.json" \
    "$(cd "$(dirname "$0")/.." && pwd)/Config/config.example.json" \
    "$REPO/config/config.json" \
    "$REPO/config/config.example.json"
  do
    if [[ -f "$c" ]]; then CONFIG_FILE="$c"; break; fi
  done
fi

# Legacy targets.txt still supported if no JSON
TARGETS_TXT="$SUPPORT/Config/targets.txt"
[[ -f "$TARGETS_TXT" ]] || TARGETS_TXT="$(cd "$(dirname "$0")/.." && pwd)/Config/targets.txt"
[[ -f "$TARGETS_TXT" ]] || TARGETS_TXT="$REPO/config/targets.txt"

log() { echo "[KerioSplit] $*"; }
die() { echo "[KerioSplit] ERROR: $*" >&2; exit 1; }
need_root() { [[ "$(id -u)" -eq 0 ]] || die "run with sudo"; }

json_list() {
  local key="$1"
  /usr/bin/python3 - "$CONFIG_FILE" "$key" <<'PY' 2>/dev/null || true
import json, sys
path, key = sys.argv[1], sys.argv[2]
try:
    with open(path) as f:
        data = json.load(f)
except Exception:
    sys.exit(0)
items = data.get(key) or []
for item in items:
    s = str(item).strip()
    if s and not s.startswith("#"):
        print(s)
PY
}

json_opt_bool() {
  local key="$1" default="${2:-true}"
  /usr/bin/python3 - "$CONFIG_FILE" "$key" "$default" <<'PY' 2>/dev/null || echo "$default"
import json, sys
path, key, default = sys.argv[1], sys.argv[2], sys.argv[3].lower() == "true"
try:
    with open(path) as f:
        data = json.load(f)
    opts = data.get("options") or {}
    val = opts.get(key, default)
    print("true" if val else "false")
except Exception:
    print("true" if default else "false")
PY
}

json_dns() {
  /usr/bin/python3 - "$CONFIG_FILE" <<'PY' 2>/dev/null || true
import json, sys
try:
    with open(sys.argv[1]) as f:
        data = json.load(f)
    for d in (data.get("options") or {}).get("customDns") or []:
        print(str(d).strip())
except Exception:
    pass
PY
}

json_opt_str() {
  local key="$1"
  /usr/bin/python3 - "$CONFIG_FILE" "$key" <<'PY' 2>/dev/null || true
import json, sys
path, key = sys.argv[1], sys.argv[2]
try:
    with open(path) as f:
        data = json.load(f)
    opts = data.get("options") or {}
    val = str(opts.get(key) or "").strip()
    if val:
        print(val)
except Exception:
    pass
PY
}

json_ignore_ifaces() {
  /usr/bin/python3 - "$CONFIG_FILE" <<'PY' 2>/dev/null || true
import json, sys
try:
    with open(sys.argv[1]) as f:
        data = json.load(f)
    for d in (data.get("options") or {}).get("ignoreInterfaces") or []:
        s = str(d).strip()
        if s:
            print(s)
except Exception:
    pass
PY
}

iface_ignored() {
  local ifc="$1" ign
  while IFS= read -r ign; do
    [[ -z "$ign" ]] && continue
    [[ "$ifc" == "$ign" ]] && return 0
  done < <(json_ignore_ifaces)
  return 1
}

is_cidr_or_ip() {
  [[ "$1" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(/[0-9]+)?$ ]]
}

# Domain / FQDN / wildcard suffix (*.corp.example) — not an IP/CIDR.
is_domain() {
  local d="$1"
  is_cidr_or_ip "$d" && return 1
  [[ "$d" =~ ^(\*\.)?[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]]
}

# Resolve A records for a domain (wildcard → apex). Empty on failure.
resolve_domain_ips() {
  local raw="$1" d ips
  d="${raw#\*.}"
  d="${d%.}"
  [[ -n "$d" ]] || return 1
  ips=""
  if command -v dig >/dev/null 2>&1; then
    ips="$(dig +short A "$d" 2>/dev/null | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' || true)"
  fi
  if [[ -z "$ips" ]] && command -v host >/dev/null 2>&1; then
    ips="$(host -t A "$d" 2>/dev/null | awk '/has address/{print $NF}' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' || true)"
  fi
  if [[ -z "$ips" ]]; then
    ips="$(dscacheutil -q host -a name "$d" 2>/dev/null | awk '/ip_address:/{print $2}' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' || true)"
  fi
  [[ -n "$ips" ]] || return 1
  printf '%s\n' $ips
}

add_host_route() {
  local mode="$1" ip="$2" gw="$3" ifc="$4" lan_gw="$5"
  route -n delete -host "$ip" >/dev/null 2>&1 || true
  if [[ "$mode" == vpn ]]; then
    route -n add -host "$ip" "$gw" >/dev/null 2>&1 || route -n add -host "$ip" -interface "$ifc" >/dev/null 2>&1 || return 1
  else
    [[ -n "$lan_gw" ]] || return 1
    route -n add -host "$ip" "$lan_gw" >/dev/null 2>&1 || return 1
  fi
  return 0
}

add_route_list() {
  local mode="$1" gw="$2" ifc="$3"  # mode: vpn|bypass
  local t lan_gw ip resolved
  lan_gw="$(lan_default_gateway || true)"
  while IFS= read -r t; do
    [[ -z "$t" ]] && continue
    if is_cidr_or_ip "$t"; then
      if [[ "$t" == */* ]]; then
        route -n delete -net "$t" >/dev/null 2>&1 || true
        if [[ "$mode" == vpn ]]; then
          route -n add -net "$t" "$gw" >/dev/null 2>&1 || route -n add -net "$t" -interface "$ifc" >/dev/null 2>&1 || die "failed net $t"
          log "VPN  $t"
        else
          [[ -n "$lan_gw" ]] || die "no LAN gateway for bypass"
          route -n add -net "$t" "$lan_gw" >/dev/null 2>&1 || die "failed bypass net $t"
          log "BYPASS $t → $lan_gw"
        fi
      else
        if add_host_route "$mode" "$t" "$gw" "$ifc" "$lan_gw"; then
          if [[ "$mode" == vpn ]]; then log "VPN  $t"; else log "BYPASS $t → $lan_gw"; fi
        else
          die "failed host $t"
        fi
      fi
      continue
    fi

    if is_domain "$t"; then
      resolved="$(resolve_domain_ips "$t" || true)"
      if [[ -z "$resolved" ]]; then
        log "domain $t — no A record yet (outbound/DNS will still match suffix)"
        continue
      fi
      for ip in $resolved; do
        if add_host_route "$mode" "$ip" "$gw" "$ifc" "$lan_gw"; then
          if [[ "$mode" == vpn ]]; then
            log "VPN  $t → $ip"
          else
            log "BYPASS $t → $ip via $lan_gw"
          fi
        else
          log "skip failed host $ip ($t)"
        fi
      done
      # Persist for restore cleanup
      {
        echo "RESOLVED_${mode}_$(echo "$t" | tr -c 'A-Za-z0-9._-' '_')='$(echo "$resolved" | tr '\n' ' ' | sed 's/[[:space:]]*$//')'"
      } >> "$STATE_FILE" 2>/dev/null || true
      continue
    fi

    log "skip invalid: $t"
  done
}

remove_route_list() {
  local t ip key saved
  while IFS= read -r t; do
    [[ -z "$t" ]] && continue
    if is_cidr_or_ip "$t"; then
      if [[ "$t" == */* ]]; then
        route -n delete -net "$t" >/dev/null 2>&1 || true
      else
        route -n delete -host "$t" >/dev/null 2>&1 || true
      fi
      log "removed $t"
      continue
    fi
    if is_domain "$t"; then
      key="$(echo "$t" | tr -c 'A-Za-z0-9._-' '_')"
      saved="$(state_get "RESOLVED_vpn_${key}")"
      [[ -z "$saved" ]] && saved="$(state_get "RESOLVED_bypass_${key}")"
      if [[ -z "$saved" ]]; then
        saved="$(resolve_domain_ips "$t" 2>/dev/null | tr '\n' ' ' || true)"
      fi
      for ip in $saved; do
        [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || continue
        route -n delete -host "$ip" >/dev/null 2>&1 || true
      done
      log "removed domain $t"
      continue
    fi
    route -n delete -host "$t" >/dev/null 2>&1 || true
    log "removed $t"
  done
}

read_vpn_routes() {
  if [[ -n "${CONFIG_FILE:-}" && -f "$CONFIG_FILE" ]]; then
    local list
    list="$(json_list vpnRoutes)"
    if [[ -n "$list" ]]; then
      printf '%s\n' "$list"
      return 0
    fi
  fi
  # Legacy fallback
  if [[ -f "$TARGETS_TXT" ]]; then
    awk '/^[[:space:]]*#/ {next} /^[[:space:]]*$/ {next} { if ($1 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(\/[0-9]+)?$/) print $1 }' "$TARGETS_TXT"
  fi
}

read_bypass_routes() {
  [[ -n "${CONFIG_FILE:-}" && -f "$CONFIG_FILE" ]] || return 0
  json_list bypassRoutes
}

scutil_lan_field() {
  local want="$1" k dict ifc gw
  while IFS= read -r k; do
    [[ -n "$k" ]] || continue
    dict="$(scutil <<< "show $k" 2>/dev/null || true)"
    ifc="$(printf '%s\n' "$dict" | awk -F' : ' '/^[[:space:]]*InterfaceName :/{print $2; exit}')"
    gw="$(printf '%s\n' "$dict" | awk -F' : ' '/^[[:space:]]*Router :/{print $2; exit}')"
    if [[ "$ifc" =~ ^en[0-9]+$ && "$gw" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      if [[ "$want" == "gw" ]]; then echo "$gw"; else echo "$ifc"; fi
      return 0
    fi
  done < <(scutil <<< "list State:/Network/Service/.*/IPv4" 2>/dev/null | awk '{print $NF}')
  return 1
}

lan_default_gateway() {
  local gw
  gw="$(netstat -rn -f inet 2>/dev/null | awk '$1=="default" && $4 ~ /^en[0-9]+$/ && $2 ~ /^[0-9]+\./ { print $2; exit }')"
  if [[ -n "$gw" ]]; then echo "$gw"; return 0; fi
  scutil_lan_field gw
}
lan_default_interface() {
  local ifc
  ifc="$(netstat -rn -f inet 2>/dev/null | awk '$1=="default" && $4 ~ /^en[0-9]+$/ && $2 ~ /^[0-9]+\./ { print $4; exit }')"
  if [[ -n "$ifc" ]]; then echo "$ifc"; return 0; fi
  scutil_lan_field ifc
}
primary_default_interface() {
  netstat -rn -f inet 2>/dev/null | awk '$1=="default" { print $4; exit }'
}
vpn_fulltunnel_gateway() {
  netstat -rn -f inet 2>/dev/null | awk '$1=="0/1" { print $2; exit }'
}
vpn_fulltunnel_interface() {
  netstat -rn -f inet 2>/dev/null | awk '$1=="0/1" { print $4; exit }'
}

BEFORE_DEFAULT_GW=""; BEFORE_DEFAULT_IF=""; BEFORE_IFACES=""
BEFORE_DNS_SERVICE=""; BEFORE_DNS=""; VPN_IF=""; VPN_GW=""

state_get() {
  local key="$1" line val
  [[ -f "$STATE_FILE" ]] || return 0
  line="$(grep -E "^${key}=" "$STATE_FILE" 2>/dev/null | tail -1 || true)"
  [[ -n "$line" ]] || return 0
  val="${line#*=}"
  if [[ "$val" == \'*\' ]]; then val="${val:1:${#val}-2}"
  elif [[ "$val" == \"*\" ]]; then val="${val:1:${#val}-2}"; fi
  printf '%s' "$val"
}

load_state() {
  BEFORE_DEFAULT_GW="$(state_get BEFORE_DEFAULT_GW)"
  BEFORE_DEFAULT_IF="$(state_get BEFORE_DEFAULT_IF)"
  BEFORE_IFACES="$(state_get BEFORE_IFACES)"
  BEFORE_DNS_SERVICE="$(state_get BEFORE_DNS_SERVICE)"
  BEFORE_DNS="$(state_get BEFORE_DNS)"
  VPN_IF="$(state_get VPN_IF)"
  VPN_GW="$(state_get VPN_GW)"
}

primary_network_service() {
  local ifc="$1"
  networksetup -listallhardwareports 2>/dev/null | awk -v dev="$ifc" '
    /^Hardware Port:/ { port=$0; sub(/^Hardware Port: /,"",port) }
    /^Device:/ && $2==dev { print port; exit }
  '
}

builtin_vpn_field() {
  local field="$1"
  local state_json="$SUPPORT/BuiltIn/state.json"
  [[ -f "$state_json" ]] || return 1
  /usr/bin/python3 - "$state_json" "$field" <<'PY' 2>/dev/null || true
import json, os, sys
path, field = sys.argv[1], sys.argv[2]
try:
    with open(path) as f:
        data = json.load(f)
    if data.get("state") != "connected":
        sys.exit(0)
    pid = int(data.get("pid") or 0)
    if pid > 0:
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            sys.exit(0)
        except PermissionError:
            pass
    val = str(data.get(field) or "").strip()
    if val:
        print(val)
except Exception:
    pass
PY
}

detect_vpn_interface() {
  local pinned builtin_if from_route ifc inet
  # Built-in keriosplit-vpn engine state takes top precedence when live so a stale
  # auto-pin (e.g. utun4 now owned by another VPN) never hijacks our routes.
  builtin_if="$(builtin_vpn_field interface || true)"
  if [[ -n "$builtin_if" ]] && ! iface_ignored "$builtin_if"; then
    if ifconfig "$builtin_if" 2>/dev/null | grep -q 'inet '; then
      echo "$builtin_if"; return 0
    fi
  fi
  pinned="$(json_opt_str kerioInterface || true)"
  if [[ -n "$pinned" ]]; then
    if ifconfig "$pinned" 2>/dev/null | grep -q 'inet '; then
      echo "$pinned"; return 0
    fi
    log "pinned iface $pinned has no IPv4 — falling back to auto-detect"
  fi
  # Prefer saved VPN_IF from last apply if still up and not ignored
  load_state
  if [[ -n "${VPN_IF:-}" ]] && ! iface_ignored "$VPN_IF"; then
    if ifconfig "$VPN_IF" 2>/dev/null | grep -q 'inet '; then
      echo "$VPN_IF"; return 0
    fi
  fi
  from_route="$(vpn_fulltunnel_interface || true)"
  if [[ -n "$from_route" ]] && ! iface_ignored "$from_route"; then
    echo "$from_route"; return 0
  fi
  for ifc in $(ifconfig -l); do
    case "$ifc" in utun*|kvnet*|kerio*) ;; *) continue ;; esac
    iface_ignored "$ifc" && continue
    inet="$(ifconfig "$ifc" 2>/dev/null | awk '/inet /{print $2; exit}')"
    [[ -n "$inet" ]] || continue
    # Never treat built-in outbound TUN (172.19.0.0/30) as Kerio.
    case "$inet" in 172.19.0.*) continue ;; esac
    if [[ -n "${BEFORE_IFACES:-}" && " ${BEFORE_IFACES} " != *" $ifc "* ]]; then
      echo "$ifc"; return 0
    fi
  done
  for ifc in $(ifconfig -l); do
    case "$ifc" in utun*|kvnet*|kerio*) ;; *) continue ;; esac
    iface_ignored "$ifc" && continue
    inet="$(ifconfig "$ifc" 2>/dev/null | awk '/inet /{print $2; exit}')"
    [[ -n "$inet" ]] || continue
    case "$inet" in 172.19.0.*) continue ;; esac
    echo "$ifc"; return 0
  done
  return 1
}

detect_vpn_gateway() {
  local pinned builtin_gw gw ifc inet
  builtin_gw="$(builtin_vpn_field gateway || true)"
  if [[ -n "$builtin_gw" ]]; then
    echo "$builtin_gw"; return 0
  fi
  pinned="$(json_opt_str kerioGateway || true)"
  if [[ -n "$pinned" ]]; then
    echo "$pinned"; return 0
  fi
  gw="$(vpn_fulltunnel_gateway || true)"
  [[ -n "$gw" ]] && { echo "$gw"; return 0; }
  load_state
  if [[ -n "${VPN_GW:-}" ]]; then
    echo "$VPN_GW"; return 0
  fi
  ifc="$(detect_vpn_interface || true)"
  [[ -n "$ifc" ]] || return 1
  inet="$(ifconfig "$ifc" 2>/dev/null | awk '/inet /{print $2; exit}')"
  [[ -n "$inet" ]] || return 1
  echo "${inet%.*}.1"
}

save_before_state() {
  local gw ifc ifaces dns svc stamp
  gw="$(lan_default_gateway || true)"
  ifc="$(lan_default_interface || true)"
  ifaces="$(ifconfig -l)"
  svc="$(primary_network_service "${ifc:-en0}" || true)"
  dns=""
  if [[ -n "$svc" ]]; then
    dns="$(networksetup -getdnsservers "$svc" 2>/dev/null | tr '\n' ' ' | sed 's/[[:space:]]*$//')"
    case "$dns" in There*) dns="" ;; esac
  fi
  stamp="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  cat > "$STATE_FILE" <<EOF
BEFORE_DEFAULT_GW='${gw}'
BEFORE_DEFAULT_IF='${ifc}'
BEFORE_IFACES='${ifaces}'
BEFORE_DNS_SERVICE='${svc}'
BEFORE_DNS='${dns}'
SAVED_AT='${stamp}'
EOF
  [[ -n "${SUDO_USER:-}" ]] && chown "${SUDO_USER}" "$STATE_FILE" 2>/dev/null || true
  log "saved LAN state gw=$gw if=$ifc"
}

ensure_state() {
  # Only trust the saved snapshot while split is applied; otherwise the network may have changed.
  if [[ -f "$STATE_FILE" ]] && grep -q "^APPLIED_AT=" "$STATE_FILE" 2>/dev/null \
     && grep -q "^BEFORE_DEFAULT_GW='" "$STATE_FILE" 2>/dev/null; then
    load_state
    [[ -n "$BEFORE_DEFAULT_GW" ]] && return 0
  fi
  save_before_state
  load_state
}

delete_full_tunnel_hijack() {
  local vpn_gw="$1" vpn_if="$2" hijack_if hijack_gw
  hijack_if="$(vpn_fulltunnel_interface || true)"
  hijack_gw="$(vpn_fulltunnel_gateway || true)"

  # Never strip 0/1 + 128/1 belonging to a DIFFERENT (external) VPN tunnel.
  if [[ -n "$hijack_if" && -n "$vpn_if" && "$hijack_if" != "$vpn_if" && "$hijack_gw" != "$vpn_gw" ]]; then
    log "kept external VPN 0/1 route on $hijack_if (Kerio is $vpn_if)"
    return 0
  fi

  local removed=0
  if [[ -n "$vpn_gw" ]]; then
    route -n delete -net 0.0.0.0/1 "$vpn_gw" >/dev/null 2>&1 && removed=1 || true
    route -n delete -net 128.0.0.0/1 "$vpn_gw" >/dev/null 2>&1 && removed=1 || true
  fi
  if [[ -n "$vpn_if" ]]; then
    route -n delete -net 0.0.0.0/1 -interface "$vpn_if" >/dev/null 2>&1 && removed=1 || true
    route -n delete -net 128.0.0.0/1 -interface "$vpn_if" >/dev/null 2>&1 && removed=1 || true
    route -n delete default -ifscope "$vpn_if" >/dev/null 2>&1 || true
  fi
  if [[ -n "$hijack_if" && ( "$hijack_if" == "$vpn_if" || "$hijack_gw" == "$vpn_gw" ) ]]; then
    route -n delete -net 0.0.0.0/1 >/dev/null 2>&1 && removed=1 || true
    route -n delete -net 128.0.0.0/1 >/dev/null 2>&1 && removed=1 || true
  fi
  if [[ "$removed" -eq 1 ]]; then
    log "removed full-tunnel hijack"
  fi
}

restore_lan_default() {
  local vpn_if="${1:-}"
  load_state
  local primary_if
  primary_if="$(primary_default_interface || true)"
  # If another VPN (not Kerio) owns the primary default route, preserve dual-VPN coexistence.
  if [[ -n "$primary_if" && "$primary_if" != "$vpn_if" && ! "$primary_if" =~ ^en[0-9]+$ ]]; then
    log "external VPN default on $primary_if preserved"
    return 0
  fi
  # The live LAN gateway wins: a saved one goes stale after switching Wi-Fi / hotspot.
  local gw
  gw="$(lan_default_gateway || true)"
  gw="${gw:-${BEFORE_DEFAULT_GW:-}}"
  [[ -n "$gw" ]] || die "cannot find LAN gateway"
  if ! netstat -rn -f inet | awk -v g="$gw" '$1=="default" && $2==g && $4 ~ /^en/ { found=1 } END{ exit !found }'; then
    route -n add default "$gw" 2>/dev/null || route -n change default "$gw" 2>/dev/null || true
    log "LAN default → $gw"
  else
    log "LAN default OK → $gw"
  fi
}

apply_dns() {
  load_state
  local svc="${BEFORE_DNS_SERVICE:-}"
  [[ -n "$svc" ]] || svc="$(primary_network_service "$(lan_default_interface || echo en0)" || true)"
  [[ -n "$svc" ]] || return 0

  local custom
  custom="$(json_dns | tr '\n' ' ' | xargs 2>/dev/null || true)"
  if [[ -n "$custom" ]]; then
    # shellcheck disable=SC2086
    networksetup -setdnsservers "$svc" $custom 2>/dev/null || true
    log "DNS on $svc → $custom"
    return 0
  fi

  # Built-in keriosplit-vpn never alters macOS Wi-Fi DNS, so avoid unnecessary
  # DNS resets that could disturb an active external VPN's resolver.
  if [[ -n "$(builtin_vpn_field interface || true)" ]]; then
    return 0
  fi

  restore_saved_dns "$svc"
}

# Put the DNS servers captured before the first apply back on the service (DHCP when empty).
restore_saved_dns() {
  local svc="$1" dns="${BEFORE_DNS:-}" cleaned="" ip
  [[ -n "$svc" ]] || return 0
  for ip in $dns; do
    case "$ip" in
      There|aren\'t|any|DNS|Servers|set|on*|172.16.*) continue ;;
      *) cleaned="$cleaned $ip" ;;
    esac
  done
  cleaned="$(echo "$cleaned" | xargs 2>/dev/null || true)"
  if [[ -z "$cleaned" ]]; then
    networksetup -setdnsservers "$svc" Empty 2>/dev/null || true
    log "DNS on $svc → DHCP"
  else
    # shellcheck disable=SC2086
    networksetup -setdnsservers "$svc" $cleaned 2>/dev/null || true
    log "DNS on $svc → $cleaned"
  fi
}

cmd_capture() { save_before_state; }

cmd_status() {
  echo "config: $CONFIG_FILE"
  echo "state:  $STATE_FILE"
  echo "LAN:    $(lan_default_gateway || echo ?) via $(lan_default_interface || echo ?)"
  echo "VPN:    if=$(detect_vpn_interface || echo none) gw=$(detect_vpn_gateway || echo none)"
  echo "hijack: $(vpn_fulltunnel_gateway >/dev/null && echo yes || echo no)"
  echo "vpnRoutes:"
  read_vpn_routes | sed 's/^/  /' || true
  echo "bypassRoutes:"
  read_bypass_routes | sed 's/^/  /' || true
  echo
  netstat -rn -f inet | head -40
}

cmd_apply() {
  need_root
  ensure_state
  load_state

  local vpn_if vpn_gw
  vpn_if="$(detect_vpn_interface || true)"
  vpn_gw="$(detect_vpn_gateway || true)"
  [[ -n "$vpn_if" ]] || die "Kerio VPN interface not found — connect Kerio first"
  [[ -n "$vpn_gw" ]] || die "Kerio VPN gateway not found"
  log "iface=$vpn_if gateway=$vpn_gw config=$CONFIG_FILE"

  if [[ "$(json_opt_bool removeFullTunnel true)" == "true" ]]; then
    delete_full_tunnel_hijack "$vpn_gw" "$vpn_if"
  fi
  if [[ "$(json_opt_bool restoreLanDefault true)" == "true" ]]; then
    restore_lan_default "$vpn_if"
  fi
  if [[ "$(json_opt_bool restoreLanDns true)" == "true" ]]; then
    apply_dns
  fi

  # Clear previous managed routes then re-add
  remove_route_list < <(read_vpn_routes; read_bypass_routes) || true
  grep -v -E "^RESOLVED_" "$STATE_FILE" > "${STATE_FILE}.tmp" 2>/dev/null || true
  mv "${STATE_FILE}.tmp" "$STATE_FILE"
  add_route_list vpn "$vpn_gw" "$vpn_if" < <(read_vpn_routes)
  add_route_list bypass "$vpn_gw" "$vpn_if" < <(read_bypass_routes)

  local stamp
  stamp="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  grep -E "^BEFORE_|^SAVED_AT=|^RESOLVED_" "$STATE_FILE" > "${STATE_FILE}.tmp" || true
  {
    echo "VPN_IF='${vpn_if}'"
    echo "VPN_GW='${vpn_gw}'"
    echo "APPLIED_AT='${stamp}'"
    echo "CONFIG_FILE='${CONFIG_FILE}'"
  } >> "${STATE_FILE}.tmp"
  mv "${STATE_FILE}.tmp" "$STATE_FILE"
  [[ -n "${SUDO_USER:-}" ]] && chown "${SUDO_USER}" "$STATE_FILE" 2>/dev/null || true

  log "split tunnel applied"
  echo "---- verify ----"
  echo -n "1.1.1.1 → "; route -n get 1.1.1.1 2>/dev/null | awk '/interface:/{print $2}'
  echo -n "hijack 0/1: "
  netstat -rn -f inet | awk -v vif="$vpn_if" '$1=="0/1" && $4==vif {print "yes"; found=1; exit} END{if(!found) print "no"}'
}

cmd_restore() {
  need_root
  remove_route_list < <(read_vpn_routes; read_bypass_routes) || true
  load_state
  local was_applied=0
  grep -q "^APPLIED_AT=" "$STATE_FILE" 2>/dev/null && was_applied=1
  local primary_if live_gw
  primary_if="$(primary_default_interface || true)"
  live_gw="$(lan_default_gateway || true)"
  live_gw="${live_gw:-${BEFORE_DEFAULT_GW:-}}"
  # Never overwrite an active external VPN's default route on restore.
  if [[ -z "$primary_if" || "$primary_if" == "${VPN_IF:-}" ]]; then
    if [[ -n "$live_gw" ]] && ! netstat -rn -f inet 2>/dev/null | awk -v g="$live_gw" '$1=="default" && $2==g && $4 ~ /^en/ { f=1 } END{ exit !f }'; then
      route -n add default "$live_gw" >/dev/null 2>&1 || route -n change default "$live_gw" >/dev/null 2>&1 || true
    fi
  fi
  local custom_dns
  custom_dns="$(json_dns | tr '\n' ' ' | xargs 2>/dev/null || true)"
  if [[ "$was_applied" -eq 1 && "$(json_opt_bool restoreLanDns true)" == "true" && -n "${BEFORE_DNS_SERVICE:-}" ]]; then
    if [[ -n "$custom_dns" || -z "$(builtin_vpn_field interface || true)" ]]; then
      restore_saved_dns "$BEFORE_DNS_SERVICE"
    fi
  fi
  # Clear applied marker so the app no longer thinks split is ON.
  if [[ -f "$STATE_FILE" ]]; then
    grep -v -E "^APPLIED_AT=" "$STATE_FILE" > "${STATE_FILE}.tmp" 2>/dev/null || true
    mv "${STATE_FILE}.tmp" "$STATE_FILE"
    [[ -n "${SUDO_USER:-}" ]] && chown "${SUDO_USER}" "$STATE_FILE" 2>/dev/null || true
  fi
  log "managed routes removed"
}

# netstat prints destinations shortened (192.168.70.0/24 → 192.168.70/24); compare exactly.
route_in_table() {
  local t="$1" ip pfx short
  ip="${t%%/*}"
  pfx=32
  [[ "$t" == */* ]] && pfx="${t##*/}"
  # netstat drops trailing zero octets: 10.20.0.0/30 → "10.20/30", 127.0.0.0/8 → "127".
  short="$ip"
  while [[ "$short" == *.0 ]]; do short="${short%.0}"; done
  netstat -rn -f inet 2>/dev/null | awk -v k1="$short/$pfx" -v k2="$t" -v k3="$ip" -v k4="$short" -v p="$pfx" \
    '$1==k1 || $1==k2 || ($1==k3 && p==32) || ($1==k4 && p<32) { f=1 } END{ exit !f }'
}

# Re-assert vpnRoutes only (no DNS/default churn). Used by route guard.
cmd_guard() {
  need_root
  load_state
  [[ -n "$(state_get APPLIED_AT)" ]] || die "split not applied — nothing to guard"

  local vpn_if vpn_gw
  vpn_if="$(detect_vpn_interface || true)"
  vpn_gw="$(detect_vpn_gateway || true)"
  [[ -n "$vpn_if" && -n "$vpn_gw" ]] || die "Kerio tunnel not found for guard"

  local t missing_list=""
  while IFS= read -r t; do
    [[ -z "$t" ]] && continue
    is_cidr_or_ip "$t" || continue
    route_in_table "$t" || missing_list+="${t}"$'\n'
  done < <(read_vpn_routes)

  if [[ -z "$missing_list" ]]; then
    log "guard: vpn routes OK"
    echo "guard=ok"
    return 0
  fi

  log "guard: re-adding missing vpn routes via $vpn_if ($vpn_gw)"
  add_route_list vpn "$vpn_gw" "$vpn_if" < <(printf '%s' "$missing_list")
  echo "guard=repaired iface=$vpn_if gw=$vpn_gw"
}

# --- Built-in outbound (sing-box TUN) — requires root for auto_route ---
cmd_outbound_start() {
  need_root
  local bin="${1:-}"
  local cfg="${2:-}"
  [[ -n "$bin" && -x "$bin" ]] || die "outbound-start: binary missing or not executable: ${bin:-?}"
  [[ -n "$cfg" && -f "$cfg" ]] || die "outbound-start: config missing: ${cfg:-?}"

  local outdir="$SUPPORT/Outbound"
  mkdir -p "$outdir"

  cmd_outbound_stop >/dev/null 2>&1 || true

  nohup "$bin" run -c "$cfg" >"$outdir/sing-box.log" 2>&1 &
  local pid=$!
  echo "$pid" >"$outdir/sing-box.pid"
  # Drop ownership so the app can read logs / pid later
  if [[ -n "${SUDO_USER:-}" ]]; then
    chown "${SUDO_USER}:staff" "$outdir/sing-box.pid" "$outdir/sing-box.log" 2>/dev/null || true
  fi

  sleep 0.35
  if kill -0 "$pid" 2>/dev/null; then
    log "outbound: running pid=$pid"
    echo "outbound=running pid=$pid"
    return 0
  fi

  echo "outbound=failed" >&2
  if [[ -f "$outdir/sing-box.log" ]]; then
    # Strip ANSI so the app can show a clean error
    /usr/bin/sed -E 's/\x1B\[[0-9;]*[A-Za-z]//g' "$outdir/sing-box.log" | tail -n 30 >&2 || true
  fi
  rm -f "$outdir/sing-box.pid"
  exit 1
}

cmd_outbound_stop() {
  need_root
  local outdir="$SUPPORT/Outbound"
  local pidfile="$outdir/sing-box.pid"
  local cfg="$outdir/sing-box.json"

  if [[ -f "$pidfile" ]]; then
    local pid
    pid="$(tr -d '[:space:]' <"$pidfile" 2>/dev/null || true)"
    if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
      kill "$pid" 2>/dev/null || true
      sleep 0.35
      kill -9 "$pid" 2>/dev/null || true
    fi
    rm -f "$pidfile"
  fi
  # Belt-and-suspenders: match our config path only
  if [[ -f "$cfg" ]]; then
    pkill -f "sing-box run -c ${cfg}" 2>/dev/null || true
  fi
  echo "outbound=stopped"
}

# --- Built-in Kerio Control VPN engine (keriosplit-vpn) — requires root for utun ---
cmd_vpn_start() {
  need_root
  local bin="${1:-}"
  local cfg="${2:-}"
  [[ -n "$bin" && -x "$bin" ]] || die "vpn-start: binary missing or not executable: ${bin:-?}"
  [[ -n "$cfg" && -f "$cfg" ]] || die "vpn-start: config missing: ${cfg:-?}"

  local vpndir="$SUPPORT/BuiltIn"
  mkdir -p "$vpndir"
  chmod 700 "$vpndir" 2>/dev/null || true

  cmd_vpn_stop --keep-config >/dev/null 2>&1 || true

  chmod 600 "$cfg" 2>/dev/null || true
  local state_json="$vpndir/state.json"
  local logfile="$vpndir/keriosplit-vpn.log"
  local pidfile="$vpndir/keriosplit-vpn.pid"
  rm -f "$state_json" "$logfile"

  (
    umask 022
    nohup "$bin" connect --config "$cfg" --ephemeral-config --state-file "$state_json" >"$logfile" 2>&1 &
    echo $! >"$pidfile"
  )
  local pid
  pid="$(tr -d '[:space:]' <"$pidfile" 2>/dev/null || true)"
  if [[ -n "${SUDO_USER:-}" ]]; then
    chown "${SUDO_USER}:staff" "$vpndir" "$pidfile" "$logfile" 2>/dev/null || true
  fi

  sleep 0.35
  if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
    if [[ -n "${SUDO_USER:-}" && -f "$state_json" ]]; then
      chown "${SUDO_USER}:staff" "$state_json" 2>/dev/null || true
    fi
    log "vpn: running pid=$pid"
    echo "vpn=running pid=$pid"
    return 0
  fi

  echo "vpn=failed" >&2
  if [[ -f "$logfile" ]]; then
    tail -n 30 "$logfile" >&2 || true
  fi
  rm -f "$pidfile" "$cfg"
  exit 1
}

cmd_vpn_stop() {
  need_root
  local keep_cfg=0
  [[ "${1:-}" == "--keep-config" ]] && keep_cfg=1
  local vpndir="$SUPPORT/BuiltIn"
  local pidfile="$vpndir/keriosplit-vpn.pid"
  local state_json="$vpndir/state.json"
  local runtime_cfg="$vpndir/runtime-config.json"

  if [[ -f "$pidfile" ]]; then
    local pid
    pid="$(tr -d '[:space:]' <"$pidfile" 2>/dev/null || true)"
    if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
      kill "$pid" 2>/dev/null || true
      local tries=0
      while kill -0 "$pid" 2>/dev/null && [[ "$tries" -lt 15 ]]; do
        sleep 0.1
        tries=$((tries + 1))
      done
      if kill -0 "$pid" 2>/dev/null; then
        kill -9 "$pid" 2>/dev/null || true
      fi
    fi
    rm -f "$pidfile"
  fi
  pkill -f "keriosplit-vpn connect" 2>/dev/null || true
  if [[ "$keep_cfg" -eq 0 ]]; then
    rm -f "$runtime_cfg"
  fi
  if [[ -n "${SUDO_USER:-}" && -f "$state_json" ]]; then
    chown "${SUDO_USER}:staff" "$state_json" 2>/dev/null || true
  fi
  echo "vpn=stopped"
}

main() {
  case "${1:-}" in
    capture) cmd_capture ;;
    apply) cmd_apply ;;
    restore) cmd_restore ;;
    status) cmd_status ;;
    guard) cmd_guard ;;
    outbound-start) shift; cmd_outbound_start "$@" ;;
    outbound-stop) cmd_outbound_stop ;;
    vpn-start) shift; cmd_vpn_start "$@" ;;
    vpn-stop) cmd_vpn_stop ;;
    *) echo "Usage: sudo $0 capture|apply|restore|status|guard|outbound-start|outbound-stop|vpn-start|vpn-stop"; exit 1 ;;
  esac
}

main "$@"
