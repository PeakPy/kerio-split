//! Physical underlay interface discovery, socket binding, and direct UDP DNS
//! resolution so `keriosplit-vpn` can connect cleanly even when another VPN
//! (Karing, Streisand, V2Box, Clash, WireGuard, OpenVPN, sing-box, etc.) owns
//! the system default route or intercepts DNS with Fake-IPs.

use anyhow::{anyhow, bail, Context, Result};
use ring::rand::{SecureRandom, SystemRandom};
use std::net::{IpAddr, Ipv4Addr, SocketAddr, SocketAddrV4};
use std::path::Path;
use std::process::Command;
use tokio::net::{lookup_host, TcpSocket, TcpStream, UdpSocket};
use tokio::time::{timeout, Duration};

const FALLBACK_PUBLIC_DNS: [Ipv4Addr; 4] = [
    Ipv4Addr::new(1, 1, 1, 1),
    Ipv4Addr::new(8, 8, 8, 8),
    Ipv4Addr::new(9, 9, 9, 9),
    Ipv4Addr::new(4, 2, 2, 4),
];

/// Active physical network underlay beneath any overlay VPN tunnel.
#[derive(Debug, Clone)]
pub struct Underlay {
    /// OS interface name (e.g. `en0` on macOS, `eth0`/`wlan0` on Linux, adapter name on Windows).
    pub interface: String,
    /// OS interface index (`if_nametoindex` on Unix, `InterfaceIndex` on Windows).
    pub if_index: u32,
    /// Discovered IPv4 router/gateway on this physical interface, if any.
    #[allow(dead_code)]
    pub gateway: Option<Ipv4Addr>,
    /// True when another VPN/tunnel currently owns the primary default route or `0/1` hijack.
    pub external_vpn_active: bool,
    /// Non-loopback, non-Fake-IP DNS servers configured on the physical interface.
    pub dns_servers: Vec<Ipv4Addr>,
}

/// Returns true if `name` looks like a virtual/tunnel/overlay interface rather than a physical NIC.
pub fn is_tunnel_interface(name: &str) -> bool {
    let lower = name.trim().to_ascii_lowercase();
    if lower.is_empty() {
        return true;
    }
    const PREFIXES: &[&str] = &[
        "utun", "tun", "tap", "ppp", "ipsec", "gif", "stf", "lo", "kvnet", "kerio", "wg",
        "tailscale", "ts", "zt", "feth", "bridge", "awdl", "llw", "anpi", "docker", "br-",
        "veth", "virbr", "cni", "flannel", "kube", "sing", "wintun", "wireguard", "vethernet",
    ];
    PREFIXES.iter().any(|p| lower.starts_with(p))
}

/// Returns true if `ip` is loopback, unspecified, or in a common VPN Fake-IP pool
/// (`198.18.0.0/15`, `198.20.0.0/16`, `240.0.0.0/4`) used by sing-box/Karing/Clash/V2Box.
pub fn is_fake_or_unusable_server_ip(ip: Ipv4Addr) -> bool {
    let o = ip.octets();
    if ip.is_unspecified() || ip.is_broadcast() || ip.is_multicast() {
        return true;
    }
    // RFC 2544 benchmarking (Clash/sing-box Fake-IP default)
    if o[0] == 198 && (o[1] == 18 || o[1] == 19) {
        return true;
    }
    // Karing / sing-box Fake-IP pool (198.20.0.0/16)
    if o[0] == 198 && o[1] == 20 {
        return true;
    }
    // Reserved Class E (used by some proxy TUNs for Fake-IP)
    if o[0] >= 240 {
        return true;
    }
    false
}

fn is_usable_underlay_dns(ip: Ipv4Addr) -> bool {
    let o = ip.octets();
    if ip.is_loopback() || is_fake_or_unusable_server_ip(ip) {
        return false;
    }
    // Exclude sing-box / Streisand default TUN address block (172.19.0.0/16)
    if o[0] == 172 && o[1] == 19 {
        return false;
    }
    true
}

/// Discover the physical network underlay.
///
/// `preferred`:
/// - `Some("none")` / `Some("off")` disables underlay binding entirely (`None`).
/// - `Some(iface)` forces binding to that specific interface name.
/// - `None` or `Some("auto")` auto-detects the primary physical NIC.
pub fn discover_underlay(preferred: Option<&str>) -> Option<Underlay> {
    if let Some(raw) = preferred.map(str::trim).filter(|s| !s.is_empty()) {
        if raw.eq_ignore_ascii_case("none") || raw.eq_ignore_ascii_case("off") {
            return None;
        }
        if !raw.eq_ignore_ascii_case("auto") {
            return discover_explicit_underlay(raw);
        }
    }
    discover_auto_underlay()
}

// ---------------------------------------------------------------------------
// Platform-specific discovery
// ---------------------------------------------------------------------------

#[cfg(target_os = "macos")]
fn if_name_to_index(name: &str) -> u32 {
    let Ok(c) = std::ffi::CString::new(name) else {
        return 0;
    };
    unsafe { libc::if_nametoindex(c.as_ptr()) }
}

#[cfg(target_os = "macos")]
fn discover_explicit_underlay(iface: &str) -> Option<Underlay> {
    let idx = if_name_to_index(iface);
    if idx == 0 {
        return None;
    }
    let netstat = run_cmd_stdout("/usr/sbin/netstat", &["-rn", "-f", "inet"]).unwrap_or_default();
    let parsed = parse_macos_netstat(&netstat);
    let gw = parsed
        .phys_defaults
        .iter()
        .find(|(i, _)| i == iface)
        .map(|(_, g)| *g)
        .or_else(|| scutil_router_for_iface(iface));
    let dns = collect_macos_underlay_dns(iface);
    Some(Underlay {
        interface: iface.to_string(),
        if_index: idx,
        gateway: gw,
        external_vpn_active: parsed.external_vpn_active,
        dns_servers: dns,
    })
}

#[cfg(target_os = "macos")]
fn discover_auto_underlay() -> Option<Underlay> {
    let netstat = run_cmd_stdout("/usr/sbin/netstat", &["-rn", "-f", "inet"]).unwrap_or_default();
    let parsed = parse_macos_netstat(&netstat);

    let (iface, gw) = if let Some((i, g)) = parsed.phys_defaults.first() {
        (i.clone(), Some(*g))
    } else if let Some((i, g)) = scutil_first_physical_ipv4() {
        (i, g)
    } else {
        return None;
    };

    let idx = if_name_to_index(&iface);
    if idx == 0 {
        return None;
    }
    let dns = collect_macos_underlay_dns(&iface);
    Some(Underlay {
        interface: iface,
        if_index: idx,
        gateway: gw,
        external_vpn_active: parsed.external_vpn_active,
        dns_servers: dns,
    })
}

#[cfg(target_os = "macos")]
fn scutil_first_physical_ipv4() -> Option<(String, Option<Ipv4Addr>)> {
    let keys_out = run_cmd_with_stdin("/usr/sbin/scutil", "list State:/Network/Service/.*/IPv4\n")?;
    for line in keys_out.lines() {
        let Some(key) = line.split_whitespace().last() else {
            continue;
        };
        if !key.starts_with("State:/Network/Service/") {
            continue;
        }
        let Some(dict) = run_cmd_with_stdin("/usr/sbin/scutil", &format!("show {}\n", key)) else {
            continue;
        };
        let mut iface = String::new();
        let mut router: Option<Ipv4Addr> = None;
        for l in dict.lines() {
            let trimmed = l.trim();
            if let Some(rest) = trimmed.strip_prefix("InterfaceName :") {
                iface = rest.trim().to_string();
            } else if let Some(rest) = trimmed.strip_prefix("Router :") {
                router = rest.trim().parse::<Ipv4Addr>().ok();
            }
        }
        if !iface.is_empty() && !is_tunnel_interface(&iface) && router.is_some() {
            return Some((iface, router));
        }
    }
    None
}

#[cfg(target_os = "macos")]
fn scutil_router_for_iface(target_iface: &str) -> Option<Ipv4Addr> {
    let keys_out = run_cmd_with_stdin("/usr/sbin/scutil", "list State:/Network/Service/.*/IPv4\n")?;
    for line in keys_out.lines() {
        let Some(key) = line.split_whitespace().last() else {
            continue;
        };
        if !key.starts_with("State:/Network/Service/") {
            continue;
        }
        let Some(dict) = run_cmd_with_stdin("/usr/sbin/scutil", &format!("show {}\n", key)) else {
            continue;
        };
        let mut iface = String::new();
        let mut router: Option<Ipv4Addr> = None;
        for l in dict.lines() {
            let trimmed = l.trim();
            if let Some(rest) = trimmed.strip_prefix("InterfaceName :") {
                iface = rest.trim().to_string();
            } else if let Some(rest) = trimmed.strip_prefix("Router :") {
                router = rest.trim().parse::<Ipv4Addr>().ok();
            }
        }
        if iface == target_iface && router.is_some() {
            return router;
        }
    }
    None
}

#[cfg(target_os = "macos")]
fn collect_macos_underlay_dns(iface: &str) -> Vec<Ipv4Addr> {
    let mut out = Vec::new();
    let mut push_unique = |ip: Ipv4Addr| {
        if is_usable_underlay_dns(ip) && !out.contains(&ip) {
            out.push(ip);
        }
    };

    // 1. User-configured Setup DNS + DHCP State DNS for the service matching `iface`.
    if let Some(keys_out) =
        run_cmd_with_stdin("/usr/sbin/scutil", "list State:/Network/Service/.*/IPv4\n")
    {
        for line in keys_out.lines() {
            let Some(key) = line.split_whitespace().last() else {
                continue;
            };
            let Some(uuid) = key
                .strip_prefix("State:/Network/Service/")
                .and_then(|s| s.strip_suffix("/IPv4"))
            else {
                continue;
            };
            let Some(dict) = run_cmd_with_stdin("/usr/sbin/scutil", &format!("show {}\n", key))
            else {
                continue;
            };
            let matches_iface = dict.lines().any(|l| {
                l.trim()
                    .strip_prefix("InterfaceName :")
                    .map(|v| v.trim() == iface)
                    .unwrap_or(false)
            });
            if !matches_iface {
                continue;
            }
            for prefix in ["Setup:/Network/Service/", "State:/Network/Service/"] {
                let dns_key = format!("{}{}/DNS", prefix, uuid);
                if let Some(dns_dict) =
                    run_cmd_with_stdin("/usr/sbin/scutil", &format!("show {}\n", dns_key))
                {
                    for dl in dns_dict.lines() {
                        if let Some((_, val)) = dl.split_once(':') {
                            if let Ok(ip) = val.trim().parse::<Ipv4Addr>() {
                                push_unique(ip);
                            }
                        }
                    }
                }
            }
        }
    }

    // 2. DHCP packet option directly from ipconfig (fast fallback).
    if let Some(raw) = run_cmd_stdout("/usr/sbin/ipconfig", &["getoption", iface, "domain_name_server"]) {
        for tok in raw.split(|c: char| c.is_whitespace() || c == ',') {
            if let Ok(ip) = tok.trim().parse::<Ipv4Addr>() {
                push_unique(ip);
            }
        }
    }

    out
}

#[cfg(target_os = "linux")]
fn if_name_to_index(name: &str) -> u32 {
    let Ok(c) = std::ffi::CString::new(name) else {
        return 0;
    };
    unsafe { libc::if_nametoindex(c.as_ptr()) }
}

#[cfg(target_os = "linux")]
fn discover_explicit_underlay(iface: &str) -> Option<Underlay> {
    let idx = if_name_to_index(iface);
    if idx == 0 {
        return None;
    }
    let main_routes = run_cmd_stdout("ip", &["-4", "route", "show"]).unwrap_or_default();
    let all_defaults =
        run_cmd_stdout("ip", &["-4", "route", "show", "table", "all", "default"]).unwrap_or_default();
    let parsed = parse_linux_routes(&main_routes, &all_defaults);
    let gw = parsed
        .phys_defaults
        .iter()
        .find(|(i, _)| i == iface)
        .map(|(_, g)| *g);
    let dns = collect_linux_underlay_dns(iface);
    Some(Underlay {
        interface: iface.to_string(),
        if_index: idx,
        gateway: gw,
        external_vpn_active: parsed.external_vpn_active,
        dns_servers: dns,
    })
}

#[cfg(target_os = "linux")]
fn discover_auto_underlay() -> Option<Underlay> {
    let main_routes = run_cmd_stdout("ip", &["-4", "route", "show"]).unwrap_or_default();
    let all_defaults =
        run_cmd_stdout("ip", &["-4", "route", "show", "table", "all", "default"]).unwrap_or_default();
    let parsed = parse_linux_routes(&main_routes, &all_defaults);
    let (iface, gw) = parsed.phys_defaults.first()?.clone();
    let idx = if_name_to_index(&iface);
    if idx == 0 {
        return None;
    }
    let dns = collect_linux_underlay_dns(&iface);
    Some(Underlay {
        interface: iface,
        if_index: idx,
        gateway: Some(gw),
        external_vpn_active: parsed.external_vpn_active,
        dns_servers: dns,
    })
}

#[cfg(target_os = "linux")]
fn collect_linux_underlay_dns(iface: &str) -> Vec<Ipv4Addr> {
    let mut out = Vec::new();
    let mut push_unique = |ip: Ipv4Addr| {
        if is_usable_underlay_dns(ip) && !out.contains(&ip) {
            out.push(ip);
        }
    };
    if let Some(raw) = run_cmd_stdout("resolvectl", &["dns", iface]) {
        for tok in raw.split_whitespace() {
            if let Ok(ip) = tok.parse::<Ipv4Addr>() {
                push_unique(ip);
            }
        }
    }
    if let Ok(resolv) = std::fs::read_to_string("/etc/resolv.conf") {
        for line in resolv.lines() {
            let trimmed = line.trim();
            if let Some(rest) = trimmed.strip_prefix("nameserver") {
                if let Some(tok) = rest.split_whitespace().next() {
                    if let Ok(ip) = tok.parse::<Ipv4Addr>() {
                        push_unique(ip);
                    }
                }
            }
        }
    }
    out
}

#[cfg(target_os = "windows")]
fn discover_explicit_underlay(iface: &str) -> Option<Underlay> {
    discover_windows_underlay(Some(iface))
}

#[cfg(target_os = "windows")]
fn discover_auto_underlay() -> Option<Underlay> {
    discover_windows_underlay(None)
}

#[cfg(target_os = "windows")]
fn discover_windows_underlay(preferred: Option<&str>) -> Option<Underlay> {
    // Locale-independent PowerShell query for active IPv4 default routes + interface metadata.
    let ps_script = r#"
$routes = Get-NetRoute -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object { $_.DestinationPrefix -in @('0.0.0.0/0','0.0.0.0/1','128.0.0.0/1') }
$adapters = @{}
Get-NetAdapter -ErrorAction SilentlyContinue | ForEach-Object { $adapters[$_.ifIndex] = $_ }
$dns = @{}
Get-DnsClientServerAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue | ForEach-Object { $dns[$_.InterfaceIndex] = $_.ServerAddresses }
$out = $routes | Sort-Object @{Expression={ $_.RouteMetric + $_.InterfaceMetric }} | ForEach-Object {
  $a = $adapters[$_.ifIndex]
  [PSCustomObject]@{
    prefix = $_.DestinationPrefix
    nextHop = $_.NextHop
    ifIndex = [int]$_.ifIndex
    alias = $_.InterfaceAlias
    desc = if ($a) { $a.InterfaceDescription } else { '' }
    dns = if ($dns[$_.ifIndex]) { @($dns[$_.ifIndex]) } else { @() }
  }
}
@($out) | ConvertTo-Json -Compress
"#;
    let raw = run_cmd_stdout(
        "powershell",
        &["-NoProfile", "-NonInteractive", "-Command", ps_script],
    )?;
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    let rows: Vec<serde_json::Value> = if trimmed.starts_with('[') {
        serde_json::from_str(trimmed).ok()?
    } else {
        vec![serde_json::from_str(trimmed).ok()?]
    };

    let is_win_vpn = |alias: &str, desc: &str| -> bool {
        if is_tunnel_interface(alias) {
            return true;
        }
        let d = format!("{} {}", alias, desc).to_ascii_lowercase();
        ["wintun", "wireguard", "tap-windows", "openvpn", "kerio", "sing-box", "tun", "vpn", "tailscale", "zerotier", "loopback"]
            .iter()
            .any(|k| d.contains(k))
    };

    let mut external_vpn_active = false;
    let mut first_default_checked = false;
    let mut chosen: Option<Underlay> = None;

    for row in &rows {
        let prefix = row.get("prefix").and_then(|v| v.as_str()).unwrap_or("");
        let alias = row.get("alias").and_then(|v| v.as_str()).unwrap_or("");
        let desc = row.get("desc").and_then(|v| v.as_str()).unwrap_or("");
        let if_index = row.get("ifIndex").and_then(|v| v.as_u64()).unwrap_or(0) as u32;
        let next_hop = row
            .get("nextHop")
            .and_then(|v| v.as_str())
            .and_then(|s| s.parse::<Ipv4Addr>().ok());
        let vpn_like = is_win_vpn(alias, desc);

        if prefix == "0.0.0.0/1" || prefix == "128.0.0.0/1" {
            if vpn_like {
                external_vpn_active = true;
            }
            continue;
        }
        if prefix != "0.0.0.0/0" {
            continue;
        }
        if !first_default_checked {
            first_default_checked = true;
            if vpn_like {
                external_vpn_active = true;
            }
        }
        let matches = if let Some(pref) = preferred {
            alias.eq_ignore_ascii_case(pref) || pref == if_index.to_string()
        } else {
            !vpn_like
        };
        if chosen.is_none() && matches && if_index > 0 {
            let mut dns_servers = Vec::new();
            if let Some(arr) = row.get("dns").and_then(|v| v.as_array()) {
                for v in arr {
                    if let Some(ip) = v.as_str().and_then(|s| s.parse::<Ipv4Addr>().ok()) {
                        if is_usable_underlay_dns(ip) && !dns_servers.contains(&ip) {
                            dns_servers.push(ip);
                        }
                    }
                }
            }
            chosen = Some(Underlay {
                interface: alias.to_string(),
                if_index,
                gateway: next_hop.filter(|ip| !ip.is_unspecified()),
                external_vpn_active: false,
                dns_servers,
            });
        }
    }

    if let Some(mut u) = chosen {
        u.external_vpn_active = external_vpn_active;
        Some(u)
    } else {
        None
    }
}

#[cfg(not(any(target_os = "macos", target_os = "linux", target_os = "windows")))]
fn discover_explicit_underlay(_iface: &str) -> Option<Underlay> {
    None
}

#[cfg(not(any(target_os = "macos", target_os = "linux", target_os = "windows")))]
fn discover_auto_underlay() -> Option<Underlay> {
    None
}

// ---------------------------------------------------------------------------
// Route table parsers (pure functions, unit-tested on all platforms)
// ---------------------------------------------------------------------------

#[derive(Debug, Default)]
struct ParsedRoutes {
    external_vpn_active: bool,
    phys_defaults: Vec<(String, Ipv4Addr)>,
}

#[allow(dead_code)]
fn parse_macos_netstat(text: &str) -> ParsedRoutes {
    let mut out = ParsedRoutes::default();
    let mut saw_first_default = false;

    for line in text.lines() {
        let parts: Vec<&str> = line.split_whitespace().collect();
        if parts.len() < 4 {
            continue;
        }
        let dest = parts[0];
        let gw = parts[1];
        let iface = parts[3];

        if dest == "0/1" || dest == "128.0/1" {
            if is_tunnel_interface(iface) {
                out.external_vpn_active = true;
            }
            continue;
        }
        if dest != "default" {
            continue;
        }
        if !saw_first_default {
            saw_first_default = true;
            if is_tunnel_interface(iface) {
                out.external_vpn_active = true;
            }
        }
        if !is_tunnel_interface(iface) {
            if let Ok(gw_ip) = gw.parse::<Ipv4Addr>() {
                if !gw_ip.is_unspecified() && !out.phys_defaults.iter().any(|(i, _)| i == iface) {
                    out.phys_defaults.push((iface.to_string(), gw_ip));
                }
            }
        }
    }
    out
}

#[allow(dead_code)]
fn parse_linux_routes(main_routes: &str, all_defaults: &str) -> ParsedRoutes {
    let mut out = ParsedRoutes::default();
    let mut saw_first_default = false;

    for line in main_routes.lines() {
        let parts: Vec<&str> = line.split_whitespace().collect();
        if parts.is_empty() {
            continue;
        }
        let dest = parts[0];
        let dev = parts
            .windows(2)
            .find(|w| w[0] == "dev")
            .map(|w| w[1])
            .unwrap_or("");
        let via = parts
            .windows(2)
            .find(|w| w[0] == "via")
            .and_then(|w| w[1].parse::<Ipv4Addr>().ok());

        if dest == "0.0.0.0/1" || dest == "128.0.0.0/1" {
            if is_tunnel_interface(dev) {
                out.external_vpn_active = true;
            }
            continue;
        }
        if dest == "default" {
            if !saw_first_default {
                saw_first_default = true;
                if is_tunnel_interface(dev) {
                    out.external_vpn_active = true;
                }
            }
            if !dev.is_empty() && !is_tunnel_interface(dev) {
                if let Some(gw) = via {
                    if !out.phys_defaults.iter().any(|(i, _)| i == dev) {
                        out.phys_defaults.push((dev.to_string(), gw));
                    }
                }
            }
        }
    }

    for line in all_defaults.lines() {
        let parts: Vec<&str> = line.split_whitespace().collect();
        if parts.first().copied() != Some("default") {
            continue;
        }
        let dev = parts
            .windows(2)
            .find(|w| w[0] == "dev")
            .map(|w| w[1])
            .unwrap_or("");
        let via = parts
            .windows(2)
            .find(|w| w[0] == "via")
            .and_then(|w| w[1].parse::<Ipv4Addr>().ok());
        if !dev.is_empty() && !is_tunnel_interface(dev) {
            if let Some(gw) = via {
                if !out.phys_defaults.iter().any(|(i, _)| i == dev) {
                    out.phys_defaults.push((dev.to_string(), gw));
                }
            }
        }
    }
    out
}

// ---------------------------------------------------------------------------
// Socket binding to physical underlay
// ---------------------------------------------------------------------------

#[cfg(target_os = "macos")]
const IP_BOUND_IF: libc::c_int = 25;

#[cfg(target_os = "macos")]
fn bind_raw_fd(fd: std::os::unix::io::RawFd, underlay: &Underlay) -> Result<()> {
    let idx: libc::c_uint = underlay.if_index;
    if idx == 0 {
        bail!("invalid interface index 0 for {}", underlay.interface);
    }
    let rc = unsafe {
        libc::setsockopt(
            fd,
            libc::IPPROTO_IP,
            IP_BOUND_IF,
            (&idx as *const libc::c_uint) as *const libc::c_void,
            std::mem::size_of::<libc::c_uint>() as libc::socklen_t,
        )
    };
    if rc != 0 {
        return Err(std::io::Error::last_os_error())
            .with_context(|| format!("setsockopt(IP_BOUND_IF, {}) failed", underlay.interface));
    }
    Ok(())
}

#[cfg(target_os = "linux")]
fn bind_raw_fd(fd: std::os::unix::io::RawFd, underlay: &Underlay) -> Result<()> {
    let c_name = std::ffi::CString::new(underlay.interface.as_str())
        .context("interface name contains NUL")?;
    let rc = unsafe {
        libc::setsockopt(
            fd,
            libc::SOL_SOCKET,
            libc::SO_BINDTODEVICE,
            c_name.as_ptr() as *const libc::c_void,
            c_name.as_bytes_with_nul().len() as libc::socklen_t,
        )
    };
    if rc != 0 {
        let err = std::io::Error::last_os_error();
        if err.kind() == std::io::ErrorKind::PermissionDenied {
            // Unprivileged commands (e.g. probe-cert without root/CAP_NET_RAW) fall back unbound.
            return Ok(());
        }
        return Err(err)
            .with_context(|| format!("setsockopt(SO_BINDTODEVICE, {}) failed", underlay.interface));
    }
    Ok(())
}

#[cfg(all(unix, not(any(target_os = "macos", target_os = "linux"))))]
fn bind_raw_fd(_fd: std::os::unix::io::RawFd, _underlay: &Underlay) -> Result<()> {
    Ok(())
}

#[cfg(target_os = "windows")]
mod win_sock {
    use super::Underlay;
    use anyhow::{bail, Context, Result};
    use std::os::windows::io::AsRawSocket;

    const IPPROTO_IP: i32 = 0;
    const IP_UNICAST_IF: i32 = 31;

    #[link(name = "ws2_32")]
    extern "system" {
        fn setsockopt(
            s: usize,
            level: i32,
            optname: i32,
            optval: *const u8,
            optlen: i32,
        ) -> i32;
    }

    pub fn bind_raw_socket<S: AsRawSocket>(sock: &S, underlay: &Underlay) -> Result<()> {
        if underlay.if_index == 0 {
            bail!("invalid interface index 0 for {}", underlay.interface);
        }
        // WinSock IP_UNICAST_IF expects the IPv4 interface index in network byte order.
        let idx_be: u32 = underlay.if_index.to_be();
        let rc = unsafe {
            setsockopt(
                sock.as_raw_socket() as usize,
                IPPROTO_IP,
                IP_UNICAST_IF,
                (&idx_be as *const u32) as *const u8,
                std::mem::size_of::<u32>() as i32,
            )
        };
        if rc != 0 {
            return Err(std::io::Error::last_os_error()).with_context(|| {
                format!(
                    "setsockopt(IP_UNICAST_IF, {}) failed",
                    underlay.interface
                )
            });
        }
        Ok(())
    }
}

/// Bind a `tokio::net::TcpSocket` to `underlay` (no-op for loopback targets).
pub fn bind_tcp_socket(sock: &TcpSocket, underlay: &Underlay) -> Result<()> {
    #[cfg(unix)]
    {
        use std::os::unix::io::AsRawFd;
        bind_raw_fd(sock.as_raw_fd(), underlay)
    }
    #[cfg(target_os = "windows")]
    {
        win_sock::bind_raw_socket(sock, underlay)
    }
    #[cfg(not(any(unix, target_os = "windows")))]
    {
        let _ = (sock, underlay);
        Ok(())
    }
}

/// Create a UDP socket optionally bound to `underlay` (for direct DNS or VPN data tunnel).
pub fn create_udp_socket(underlay: Option<&Underlay>) -> Result<UdpSocket> {
    let std_udp = std::net::UdpSocket::bind("0.0.0.0:0")
        .context("failed to bind local UDP socket")?;
    std_udp
        .set_nonblocking(true)
        .context("failed to set UDP socket nonblocking")?;
    if let Some(u) = underlay {
        #[cfg(unix)]
        {
            use std::os::unix::io::AsRawFd;
            bind_raw_fd(std_udp.as_raw_fd(), u)?;
        }
        #[cfg(target_os = "windows")]
        {
            win_sock::bind_raw_socket(&std_udp, u)?;
        }
    }
    UdpSocket::from_std(std_udp).context("failed to register UDP socket with tokio")
}

/// Open a TCP stream to `remote_addr`, optionally bound to `underlay`.
pub async fn connect_tcp(
    remote_addr: SocketAddr,
    underlay: Option<&Underlay>,
    wait: Duration,
) -> Result<TcpStream> {
    let use_underlay = underlay.filter(|_| !remote_addr.ip().is_loopback());
    let fut = async {
        match (remote_addr, use_underlay) {
            (SocketAddr::V4(_), Some(u)) => {
                let sock = TcpSocket::new_v4().context("failed to create IPv4 TCP socket")?;
                bind_tcp_socket(&sock, u)?;
                sock.connect(remote_addr)
                    .await
                    .with_context(|| {
                        format!(
                            "TCP connect to {} via {} failed",
                            remote_addr, u.interface
                        )
                    })
            }
            _ => TcpStream::connect(remote_addr)
                .await
                .with_context(|| format!("TCP connect to {} failed", remote_addr)),
        }
    };
    timeout(wait, fut)
        .await
        .map_err(|_| anyhow!("TCP connect to {} timed out", remote_addr))?
}

// ---------------------------------------------------------------------------
// Direct underlay DNS resolution (RFC 1035 UDP A query, bypasses Fake-IP DNS)
// ---------------------------------------------------------------------------

/// Resolve `host` to an IPv4 address.
///
/// When `underlay` reports an active external VPN (or when system DNS returns a
/// Fake-IP such as `198.18.0.0/15` or `198.20.0.0/16`), resolves via a direct
/// UDP DNS `A` query bound to the physical underlay interface.
pub async fn resolve_server_ipv4(
    host: &str,
    port: u16,
    underlay: Option<&Underlay>,
) -> Result<(Ipv4Addr, bool)> {
    let trimmed = host.trim();
    if let Ok(ip) = trimmed.parse::<Ipv4Addr>() {
        return Ok((ip, false));
    }
    if trimmed.eq_ignore_ascii_case("localhost") {
        return Ok((Ipv4Addr::LOCALHOST, false));
    }

    // Check hosts file first so static overrides always work.
    if let Some(ip) = lookup_hosts_file(trimmed) {
        if !is_fake_or_unusable_server_ip(ip) {
            return Ok((ip, false));
        }
    }

    // If an external VPN is active and we have a physical underlay, bypass the
    // external VPN's DNS directly (avoids both Fake-IP and foreign GeoDNS).
    if let Some(u) = underlay {
        if u.external_vpn_active {
            if let Ok(ip) = resolve_via_underlay_dns(trimmed, u).await {
                return Ok((ip, true));
            }
        }
    }

    // System DNS lookup
    let sys_ip = lookup_system_ipv4(trimmed, port).await;
    match sys_ip {
        Ok(ip) if !is_fake_or_unusable_server_ip(ip) => Ok((ip, false)),
        Ok(fake_ip) => {
            // System DNS returned a Fake-IP (e.g. Karing/Clash/sing-box 198.20.x.x / 198.18.x.x)
            if let Some(u) = underlay {
                if let Ok(real_ip) = resolve_via_underlay_dns(trimmed, u).await {
                    eprintln!(
                        "[keriosplit-vpn] bypassed Fake-IP DNS ({}) -> {} via {}",
                        fake_ip, real_ip, u.interface
                    );
                    return Ok((real_ip, true));
                }
            }
            Ok((fake_ip, false))
        }
        Err(err) => {
            if let Some(u) = underlay {
                if !u.external_vpn_active {
                    if let Ok(ip) = resolve_via_underlay_dns(trimmed, u).await {
                        return Ok((ip, true));
                    }
                }
            }
            Err(err)
        }
    }
}

pub async fn lookup_system_ipv4(host: &str, port: u16) -> Result<Ipv4Addr> {
    if let Ok(ip) = host.trim().parse::<Ipv4Addr>() {
        return Ok(ip);
    }
    let addrs = lookup_host((host.trim(), port))
        .await
        .with_context(|| format!("DNS lookup failed for {}", host))?;
    for a in addrs {
        if let IpAddr::V4(v4) = a.ip() {
            return Ok(v4);
        }
    }
    bail!("no IPv4 address resolved for {}", host)
}

async fn resolve_via_underlay_dns(host: &str, underlay: &Underlay) -> Result<Ipv4Addr> {
    // Phase 1: physical interface's DHCP / configured DNS servers (handles internal corporate DNS).
    if !underlay.dns_servers.is_empty() {
        if let Ok(ip) =
            query_dns_servers_parallel(host, &underlay.dns_servers, underlay, Duration::from_millis(900))
                .await
        {
            return Ok(ip);
        }
    }
    // Phase 2: public resolvers directly over physical underlay (bypasses external VPN TUN & Fake-IP).
    let mut phase2: Vec<Ipv4Addr> = Vec::new();
    for ip in FALLBACK_PUBLIC_DNS {
        if !underlay.dns_servers.contains(&ip) {
            phase2.push(ip);
        }
    }
    if phase2.is_empty() {
        phase2.extend_from_slice(&FALLBACK_PUBLIC_DNS);
    }
    query_dns_servers_parallel(host, &phase2, underlay, Duration::from_secs(3)).await
}

async fn query_dns_servers_parallel(
    host: &str,
    servers: &[Ipv4Addr],
    underlay: &Underlay,
    total_wait: Duration,
) -> Result<Ipv4Addr> {
    if servers.is_empty() {
        bail!("no DNS servers provided");
    }
    let mut tx_id_bytes = [0u8; 2];
    let rng = SystemRandom::new();
    let _ = rng.fill(&mut tx_id_bytes);
    let tx_id = u16::from_be_bytes(tx_id_bytes);
    let query = build_dns_a_query(host, tx_id)?;

    let sock = create_udp_socket(Some(underlay))?;
    let mut sent = 0usize;
    for &srv in servers {
        let dest = SocketAddr::V4(SocketAddrV4::new(srv, 53));
        if sock.send_to(&query, dest).await.is_ok() {
            sent += 1;
        }
    }
    if sent == 0 {
        bail!("failed to send DNS query over {}", underlay.interface);
    }

    let deadline = tokio::time::Instant::now() + total_wait;
    let mut buf = [0u8; 1500];
    let mut replies = 0usize;
    loop {
        let now = tokio::time::Instant::now();
        if now >= deadline {
            bail!("underlay DNS lookup for {} timed out on {}", host, underlay.interface);
        }
        let rem = deadline - now;
        match timeout(rem, sock.recv_from(&mut buf)).await {
            Ok(Ok((n, _from))) => {
                replies += 1;
                if let Ok(ips) = parse_dns_a_response(&buf[..n], tx_id) {
                    if let Some(ip) = ips.into_iter().find(|ip| !is_fake_or_unusable_server_ip(*ip)) {
                        return Ok(ip);
                    }
                }
                if replies >= sent {
                    bail!("no valid A record for {} from underlay DNS", host);
                }
            }
            Ok(Err(e)) => {
                replies += 1;
                if replies >= sent {
                    bail!("underlay DNS recv error: {}", e);
                }
            }
            Err(_) => {
                bail!("underlay DNS lookup for {} timed out on {}", host, underlay.interface);
            }
        }
    }
}

/// Build an RFC 1035 standard UDP DNS query for `QTYPE=A, QCLASS=IN`.
pub fn build_dns_a_query(host: &str, tx_id: u16) -> Result<Vec<u8>> {
    let trimmed = host.trim().trim_end_matches('.');
    if trimmed.is_empty() || trimmed.len() > 253 {
        bail!("invalid DNS hostname '{}'", host);
    }
    let mut pkt = Vec::with_capacity(64);
    pkt.extend_from_slice(&tx_id.to_be_bytes());
    pkt.extend_from_slice(&0x0100u16.to_be_bytes()); // RD=1, standard query
    pkt.extend_from_slice(&1u16.to_be_bytes()); // QDCOUNT=1
    pkt.extend_from_slice(&0u16.to_be_bytes()); // ANCOUNT
    pkt.extend_from_slice(&0u16.to_be_bytes()); // NSCOUNT
    pkt.extend_from_slice(&0u16.to_be_bytes()); // ARCOUNT

    for label in trimmed.split('.') {
        if label.is_empty() || label.len() > 63 {
            bail!("invalid DNS label '{}' in '{}'", label, host);
        }
        pkt.push(label.len() as u8);
        pkt.extend_from_slice(label.as_bytes());
    }
    pkt.push(0); // root terminator
    pkt.extend_from_slice(&1u16.to_be_bytes()); // QTYPE = A
    pkt.extend_from_slice(&1u16.to_be_bytes()); // QCLASS = IN
    Ok(pkt)
}

/// Parse all IPv4 `A` records from an RFC 1035 DNS response matching `expected_tx_id`.
pub fn parse_dns_a_response(pkt: &[u8], expected_tx_id: u16) -> Result<Vec<Ipv4Addr>> {
    if pkt.len() < 12 {
        bail!("DNS packet truncated ({} bytes)", pkt.len());
    }
    let tx_id = u16::from_be_bytes([pkt[0], pkt[1]]);
    if tx_id != expected_tx_id {
        bail!("DNS tx_id mismatch");
    }
    let flags = u16::from_be_bytes([pkt[2], pkt[3]]);
    if (flags & 0x8000) == 0 {
        bail!("DNS packet is not a response");
    }
    let rcode = flags & 0x000F;
    if rcode != 0 {
        bail!("DNS error RCODE={}", rcode);
    }
    let qdcount = u16::from_be_bytes([pkt[4], pkt[5]]) as usize;
    let ancount = u16::from_be_bytes([pkt[6], pkt[7]]) as usize;

    let mut pos = 12usize;
    for _ in 0..qdcount {
        pos = skip_dns_name(pkt, pos)?;
        if pos + 4 > pkt.len() {
            bail!("DNS question truncated");
        }
        pos += 4; // QTYPE + QCLASS
    }

    let mut out = Vec::new();
    for _ in 0..ancount {
        pos = skip_dns_name(pkt, pos)?;
        if pos + 10 > pkt.len() {
            bail!("DNS answer header truncated");
        }
        let rtype = u16::from_be_bytes([pkt[pos], pkt[pos + 1]]);
        let rclass = u16::from_be_bytes([pkt[pos + 2], pkt[pos + 3]]);
        let rdlen = u16::from_be_bytes([pkt[pos + 8], pkt[pos + 9]]) as usize;
        pos += 10;
        if pos + rdlen > pkt.len() {
            bail!("DNS answer rdata truncated");
        }
        if rtype == 1 && rclass == 1 && rdlen == 4 {
            out.push(Ipv4Addr::new(
                pkt[pos],
                pkt[pos + 1],
                pkt[pos + 2],
                pkt[pos + 3],
            ));
        }
        pos += rdlen;
    }
    Ok(out)
}

fn skip_dns_name(pkt: &[u8], mut pos: usize) -> Result<usize> {
    let mut jumps = 0usize;
    loop {
        if pos >= pkt.len() {
            bail!("DNS name out of bounds");
        }
        let b = pkt[pos];
        if b == 0 {
            return Ok(pos + 1);
        }
        if (b & 0xC0) == 0xC0 {
            if pos + 2 > pkt.len() {
                bail!("DNS compression pointer truncated");
            }
            return Ok(pos + 2);
        }
        if (b & 0xC0) != 0 {
            bail!("unsupported DNS label bits 0x{:02X}", b);
        }
        let len = b as usize;
        pos += 1 + len;
        jumps += 1;
        if jumps > 128 {
            bail!("DNS name too deep");
        }
    }
}

fn lookup_hosts_file(host: &str) -> Option<Ipv4Addr> {
    #[cfg(windows)]
    let path = {
        let root = std::env::var("SystemRoot").unwrap_or_else(|_| r"C:\Windows".into());
        Path::new(&root)
            .join("System32")
            .join("drivers")
            .join("etc")
            .join("hosts")
    };
    #[cfg(not(windows))]
    let path = Path::new("/etc/hosts").to_path_buf();

    let text = std::fs::read_to_string(path).ok()?;
    parse_hosts_entry(&text, host)
}

fn parse_hosts_entry(text: &str, host: &str) -> Option<Ipv4Addr> {
    for raw_line in text.lines() {
        let line = raw_line.split('#').next().unwrap_or("").trim();
        if line.is_empty() {
            continue;
        }
        let mut parts = line.split_whitespace();
        let Some(ip_str) = parts.next() else {
            continue;
        };
        let Ok(ip) = ip_str.parse::<Ipv4Addr>() else {
            continue;
        };
        if parts.any(|alias| alias.eq_ignore_ascii_case(host)) {
            return Some(ip);
        }
    }
    None
}

#[allow(dead_code)]
fn run_cmd_stdout(bin: &str, args: &[&str]) -> Option<String> {
    let out = Command::new(bin).args(args).output().ok()?;
    if !out.status.success() {
        return None;
    }
    Some(String::from_utf8_lossy(&out.stdout).into_owned())
}

#[allow(dead_code)]
fn run_cmd_with_stdin(bin: &str, stdin_text: &str) -> Option<String> {
    use std::io::Write;
    use std::process::Stdio;
    let mut child = Command::new(bin)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .ok()?;
    if let Some(mut stdin) = child.stdin.take() {
        let _ = stdin.write_all(stdin_text.as_bytes());
    }
    let out = child.wait_with_output().ok()?;
    if !out.status.success() {
        return None;
    }
    Some(String::from_utf8_lossy(&out.stdout).into_owned())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fake_ip_detection_matches_vpn_pools_not_rfc1918() {
        assert!(is_fake_or_unusable_server_ip(Ipv4Addr::new(198, 20, 0, 16)));
        assert!(is_fake_or_unusable_server_ip(Ipv4Addr::new(198, 18, 0, 1)));
        assert!(is_fake_or_unusable_server_ip(Ipv4Addr::new(198, 19, 255, 42)));
        assert!(is_fake_or_unusable_server_ip(Ipv4Addr::new(240, 0, 0, 5)));
        // Real corporate private & public IPs must NOT be treated as Fake-IP
        assert!(!is_fake_or_unusable_server_ip(Ipv4Addr::new(10, 20, 30, 40)));
        assert!(!is_fake_or_unusable_server_ip(Ipv4Addr::new(192, 168, 1, 1)));
        assert!(!is_fake_or_unusable_server_ip(Ipv4Addr::new(203, 0, 113, 5)));
    }

    #[test]
    fn parse_macos_netstat_detects_external_vpn_and_scoped_en0() {
        let sample = "\
Routing tables

Internet:
Destination        Gateway            Flags               Netif Expire
default            link#24            UCSg                utun6
default            192.168.3.1        UGScIg                en0
127                127.0.0.1          UCS                   lo0
192.168.3          link#12            UCS                   en0
";
        let parsed = parse_macos_netstat(sample);
        assert!(parsed.external_vpn_active);
        assert_eq!(
            parsed.phys_defaults,
            vec![("en0".to_string(), Ipv4Addr::new(192, 168, 3, 1))]
        );
    }

    #[test]
    fn parse_macos_netstat_detects_clean_lan() {
        let sample = "\
Destination        Gateway            Flags               Netif Expire
default            192.168.3.1        UGScg                 en0
";
        let parsed = parse_macos_netstat(sample);
        assert!(!parsed.external_vpn_active);
        assert_eq!(
            parsed.phys_defaults,
            vec![("en0".to_string(), Ipv4Addr::new(192, 168, 3, 1))]
        );
    }

    #[test]
    fn parse_linux_routes_detects_hijack_and_eth0() {
        let main = "\
0.0.0.0/1 dev tun0 scope link
128.0.0.0/1 dev tun0 scope link
default via 192.168.1.1 dev eth0 proto dhcp metric 100
";
        let parsed = parse_linux_routes(main, "");
        assert!(parsed.external_vpn_active);
        assert_eq!(
            parsed.phys_defaults,
            vec![("eth0".to_string(), Ipv4Addr::new(192, 168, 1, 1))]
        );
    }

    #[test]
    fn dns_query_and_response_roundtrip_with_cname_and_compression() {
        let q = build_dns_a_query("vpn.example.com", 0xBEEF).unwrap();
        assert_eq!(&q[0..2], &[0xBE, 0xEF]);
        // Build a synthetic DNS response containing question + CNAME + A record (compressed names)
        let mut resp = q.clone();
        resp[2] = 0x81; // QR=1, RD=1
        resp[3] = 0x80; // RA=1, RCODE=0
        resp[6] = 0x00;
        resp[7] = 0x02; // ANCOUNT=2
        // Answer 1: CNAME (pointer to 0x000C) -> "gw.example.com"
        resp.extend_from_slice(&[0xC0, 0x0C]);
        resp.extend_from_slice(&5u16.to_be_bytes()); // CNAME
        resp.extend_from_slice(&1u16.to_be_bytes()); // IN
        resp.extend_from_slice(&60u32.to_be_bytes()); // TTL
        let cname_rdata = [2, b'g', b'w', 0xC0, 0x10]; // gw.<pointer to example.com>
        resp.extend_from_slice(&(cname_rdata.len() as u16).to_be_bytes());
        resp.extend_from_slice(&cname_rdata);
        // Answer 2: A record -> 10.20.30.40
        resp.extend_from_slice(&[0xC0, 0x0C]);
        resp.extend_from_slice(&1u16.to_be_bytes()); // A
        resp.extend_from_slice(&1u16.to_be_bytes()); // IN
        resp.extend_from_slice(&60u32.to_be_bytes()); // TTL
        resp.extend_from_slice(&4u16.to_be_bytes()); // RDLENGTH=4
        resp.extend_from_slice(&[10, 20, 30, 40]);

        let ips = parse_dns_a_response(&resp, 0xBEEF).unwrap();
        assert_eq!(ips, vec![Ipv4Addr::new(10, 20, 30, 40)]);
    }

    #[test]
    fn hosts_file_lookup_matches_case_insensitively() {
        let sample = "\
# comment
127.0.0.1 localhost
203.0.113.42 vpn.corp.example vpn # inline comment
";
        assert_eq!(
            parse_hosts_entry(sample, "VPN.CORP.EXAMPLE"),
            Some(Ipv4Addr::new(203, 0, 113, 42))
        );
        assert_eq!(parse_hosts_entry(sample, "missing.example"), None);
    }
}
