//! Async Kerio Control VPN session state machine (control + data channels).

use crate::crypto::{is_icmp_redirect, CipherState};
use crate::protocol::{
    build_q_ipconfig, build_q_keychange, build_udp_connect, describe_err_code,
    err_code_from_payload, parse_ok_flags, parse_r_ipconfig, parse_routes, parse_udp_packet,
    recv_control, send_control, IpConfig, UdpPacket, DEFAULT_CEP_SECONDS, MAX_PROTO_VERSION,
    MSG_ERR, MSG_OK, MSG_PASS, MSG_Q_IPCONFIG, MSG_Q_KEEPALIVE, MSG_Q_KEYCHANGE, MSG_ROUTES,
    MSG_R_IPCONFIG, MSG_R_KEEPALIVE, MSG_R_KEYCHANGE, MSG_SECRET_RECEIVED, MSG_USER, MSG_VERSION,
    UDP_KEEPALIVE_PKT,
};
use crate::tls::{connect_tls, CertInfo, VerifyMode};
use crate::tun::{TunDevice, DEFAULT_MTU};
use crate::underlay::{
    connect_tcp, create_udp_socket, discover_underlay, lookup_system_ipv4, resolve_server_ipv4,
    Underlay,
};
use anyhow::{anyhow, bail, Context, Result};
use serde::{Deserialize, Serialize};
use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::path::{Path, PathBuf};
use std::time::{Instant, SystemTime, UNIX_EPOCH};
use tokio::sync::watch;
use tokio::time::{interval, timeout, Duration, MissedTickBehavior};

const CONNECT_TIMEOUT: Duration = Duration::from_secs(15);
const UNDERLAY_FAST_CONNECT_TIMEOUT: Duration = Duration::from_secs(8);
const HANDSHAKE_STEP_TIMEOUT: Duration = Duration::from_secs(15);
const UDP_CONNECT_RETRY: Duration = Duration::from_secs(3);
const UDP_CONNECT_TOTAL_TIMEOUT: Duration = Duration::from_secs(21);
const UDP_KEEPALIVE_INTERVAL: Duration = Duration::from_secs(5);
const UDP_WATCHDOG_TIMEOUT: Duration = Duration::from_secs(33);
const TCP_KEEPALIVE_INTERVAL: Duration = Duration::from_secs(60);
const TCP_WATCHDOG_TIMEOUT: Duration = Duration::from_secs(120);

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ConnectConfig {
    pub server: String,
    #[serde(default = "default_port")]
    pub port: u16,
    pub username: String,
    #[serde(default)]
    pub password: String,
    /// Pinned SHA-256 (or legacy MD5) fingerprint of the Kerio server's leaf certificate.
    #[serde(default)]
    pub cert_fingerprint: String,
    #[serde(default)]
    pub insecure_skip_verify: bool,
    #[serde(default = "default_mtu")]
    pub mtu: u16,
    /// Optional path to write live JSON session state (atomic replace).
    #[serde(default)]
    pub state_file: Option<PathBuf>,
    /// Optional split CIDRs to install directly (when running standalone CLI).
    #[serde(default)]
    pub routes: Vec<String>,
    #[serde(default)]
    pub apply_routes: bool,
    /// Physical underlay interface to bind transport sockets to (`"auto"` = bypass other VPNs, `"none"` = system default).
    #[serde(default)]
    pub bind_interface: Option<String>,
}

fn default_port() -> u16 {
    crate::protocol::DEFAULT_PORT
}

fn default_mtu() -> u16 {
    DEFAULT_MTU
}

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct RuntimeState {
    pub pid: u32,
    pub state: String,
    pub server: String,
    pub port: u16,
    pub server_ip: String,
    #[serde(default)]
    pub underlay_interface: String,
    pub interface: String,
    pub local_ip: String,
    pub netmask: String,
    pub gateway: String,
    pub dns: Vec<String>,
    pub dns_suffix: String,
    pub server_routes: Vec<String>,
    pub server_requests_full_tunnel: bool,
    pub proto_version: u8,
    pub cipher: String,
    pub cert_sha256: String,
    pub cert_md5: String,
    pub cert_subject: String,
    pub totp_url: String,
    pub error: String,
    pub tx_bytes: u64,
    pub rx_bytes: u64,
    pub tx_packets: u64,
    pub rx_packets: u64,
    #[serde(default)]
    pub last_udp_rx_at: u64,
    pub updated_at: u64,
}

impl RuntimeState {
    fn new(cfg: &ConnectConfig) -> Self {
        Self {
            pid: std::process::id(),
            state: "connecting".into(),
            server: cfg.server.clone(),
            port: cfg.port,
            cipher: "AES-128-GCM".into(),
            updated_at: unix_now(),
            ..Default::default()
        }
    }

    pub fn write_atomic(&mut self, path: Option<&Path>) {
        self.updated_at = unix_now();
        let Some(p) = path else { return };
        if let Some(parent) = p.parent() {
            let _ = std::fs::create_dir_all(parent);
        }
        let tmp = p.with_extension("json.tmp");
        if let Ok(json) = serde_json::to_string_pretty(self) {
            if std::fs::write(&tmp, json).is_ok() {
                let _ = std::fs::rename(&tmp, p);
            }
        }
    }
}

fn unix_now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

#[allow(async_fn_in_trait)]
pub trait PacketIo {
    fn interface_name(&self) -> &str;
    async fn read_ipv4(&self, buf: &mut [u8]) -> Result<usize>;
    async fn write_ipv4(&self, pkt: &[u8]) -> Result<()>;
    fn add_route(&self, _cidr: &str, _gateway: Ipv4Addr) -> Result<()> {
        Ok(())
    }
    fn del_route(&self, _cidr: &str) {}
}

impl PacketIo for TunDevice {
    fn interface_name(&self) -> &str {
        self.name()
    }
    async fn read_ipv4(&self, buf: &mut [u8]) -> Result<usize> {
        TunDevice::read_ipv4(self, buf).await
    }
    async fn write_ipv4(&self, pkt: &[u8]) -> Result<()> {
        TunDevice::write_ipv4(self, pkt).await
    }
    fn add_route(&self, cidr: &str, gateway: Ipv4Addr) -> Result<()> {
        TunDevice::add_route(self, cidr, gateway)
    }
    fn del_route(&self, cidr: &str) {
        TunDevice::del_route(self, cidr)
    }
}

pub async fn run_client(
    cfg: ConnectConfig,
    shutdown_rx: watch::Receiver<bool>,
) -> Result<()> {
    let mtu = if cfg.mtu >= 576 { cfg.mtu } else { DEFAULT_MTU };
    run_session(
        cfg,
        shutdown_rx,
        move |ip_cfg| TunDevice::open(ip_cfg.local_ip, ip_cfg.netmask, ip_cfg.gateway, mtu),
    )
    .await
}

pub async fn run_session<F, IO>(
    cfg: ConnectConfig,
    mut shutdown_rx: watch::Receiver<bool>,
    open_io: F,
) -> Result<()>
where
    F: FnOnce(&IpConfig) -> Result<IO>,
    IO: PacketIo,
{
    let state_path = cfg.state_file.clone();
    let mut rt = RuntimeState::new(&cfg);
    rt.write_atomic(state_path.as_deref());

    let result = run_session_inner(&cfg, &mut rt, state_path.as_deref(), &mut shutdown_rx, open_io).await;
    if let Err(ref err) = result {
        rt.state = "error".into();
        rt.error = format!("{:#}", err);
        rt.write_atomic(state_path.as_deref());
    } else {
        rt.state = "stopped".into();
        rt.error.clear();
        rt.write_atomic(state_path.as_deref());
    }
    result
}

async fn run_session_inner<F, IO>(
    cfg: &ConnectConfig,
    rt: &mut RuntimeState,
    state_path: Option<&Path>,
    shutdown_rx: &mut watch::Receiver<bool>,
    open_io: F,
) -> Result<()>
where
    F: FnOnce(&IpConfig) -> Result<IO>,
    IO: PacketIo,
{
    let verify_mode = if cfg.insecure_skip_verify {
        VerifyMode::InsecureSkipVerify
    } else {
        VerifyMode::Pinned(cfg.cert_fingerprint.clone())
    };
    let underlay = discover_underlay(cfg.bind_interface.as_deref());
    let is_auto_bind = cfg
        .bind_interface
        .as_deref()
        .map(|s| s.trim().is_empty() || s.trim().eq_ignore_ascii_case("auto"))
        .unwrap_or(true);
    let allow_fallback = is_auto_bind
        && underlay
            .as_ref()
            .map(|u| u.external_vpn_active)
            .unwrap_or(false);

    let (server_ip, remote_addr, mut tls, cert_info, active_underlay) =
        establish_control_channel(cfg, rt, state_path, verify_mode, underlay, allow_fallback)
            .await?;

    rt.cert_sha256 = cert_info.sha256.clone();
    rt.cert_md5 = cert_info.md5.clone();
    rt.cert_subject = cert_info.subject.clone();
    rt.state = "authenticating".into();
    rt.write_atomic(state_path);
    eprintln!(
        "[keriosplit-vpn] TLS verified (SHA-256: {})",
        cert_info.sha256
    );

    // 1. VERSION negotiation
    send_control(&mut tls, MSG_VERSION, &[MAX_PROTO_VERSION]).await?;
    let ver_msg = timeout(HANDSHAKE_STEP_TIMEOUT, recv_control(&mut tls))
        .await
        .map_err(|_| anyhow!("timed out waiting for VERSION"))??;
    if ver_msg.msg_type != MSG_VERSION || ver_msg.payload.len() != 1 {
        bail!(
            "unexpected VERSION reply: type=0x{:02X} len={}",
            ver_msg.msg_type,
            ver_msg.payload.len()
        );
    }
    let proto_version = ver_msg.payload[0];
    if proto_version == 0 || proto_version > MAX_PROTO_VERSION {
        bail!(
            "unsupported Kerio VPN protocol version {} (supported 1..={})",
            proto_version,
            MAX_PROTO_VERSION
        );
    }
    rt.proto_version = proto_version;
    eprintln!("[keriosplit-vpn] negotiated protocol v{}", proto_version);

    // 2. USER
    let user_c = crate::protocol::encode_c_string(&cfg.username);
    send_control(&mut tls, MSG_USER, &user_c).await?;
    let user_ack = timeout(HANDSHAKE_STEP_TIMEOUT, recv_control(&mut tls))
        .await
        .map_err(|_| anyhow!("timed out waiting for USER OK"))??;
    if user_ack.msg_type == MSG_ERR {
        let code = err_code_from_payload(&user_ack.payload).unwrap_or(0);
        bail!("username rejected: {}", describe_err_code(code));
    }
    if user_ack.msg_type != MSG_OK {
        bail!("unexpected reply to USER: 0x{:02X}", user_ack.msg_type);
    }

    // 3. PASS
    let pass_c = crate::protocol::encode_c_string(&cfg.password);
    send_control(&mut tls, MSG_PASS, &pass_c).await?;
    let pass_ack = timeout(HANDSHAKE_STEP_TIMEOUT, recv_control(&mut tls))
        .await
        .map_err(|_| anyhow!("timed out waiting for PASS OK"))??;
    if pass_ack.msg_type == MSG_ERR {
        bail!("authentication failed — invalid username or password");
    }
    if pass_ack.msg_type != MSG_OK {
        bail!("unexpected reply to PASS: 0x{:02X}", pass_ack.msg_type);
    }
    let user_flags = parse_ok_flags(&pass_ack.payload);
    if let Some(url) = user_flags.totp_verify_url {
        rt.totp_url = url.clone();
        rt.write_atomic(state_path);
        eprintln!("[keriosplit-vpn] 2FA/TOTP verification URL reported: {}", url);
    }

    // 4. Q_IPCONFIG -> R_IPCONFIG (slot 0, AES-128-GCM)
    let mut cipher = CipherState::new();
    let initial_key = cipher.random_key()?;
    cipher.configure_slot(0, &initial_key, true)?;
    let q_ip_payload = build_q_ipconfig(proto_version, DEFAULT_CEP_SECONDS, 0, &initial_key);
    send_control(&mut tls, MSG_Q_IPCONFIG, &q_ip_payload).await?;

    let r_ip_msg = timeout(HANDSHAKE_STEP_TIMEOUT, recv_control(&mut tls))
        .await
        .map_err(|_| anyhow!("timed out waiting for R_IPCONFIG"))??;
    if r_ip_msg.msg_type == MSG_ERR {
        let code = err_code_from_payload(&r_ip_msg.payload).unwrap_or(0);
        bail!("IP configuration rejected: {}", describe_err_code(code));
    }
    if r_ip_msg.msg_type != MSG_R_IPCONFIG {
        bail!("unexpected reply to Q_IPCONFIG: 0x{:02X}", r_ip_msg.msg_type);
    }
    let ip_cfg = parse_r_ipconfig(proto_version, &r_ip_msg.payload)?;
    eprintln!(
        "[keriosplit-vpn] assigned {}/{} gw={} cep={}s",
        ip_cfg.local_ip, ip_cfg.netmask, ip_cfg.gateway, ip_cfg.cep_seconds
    );

    // 5. Bind UDP socket (pinned to physical underlay when active) & establish UDP tunnel
    let udp_underlay = active_underlay.as_ref().filter(|_| !server_ip.is_loopback());
    let udp = create_udp_socket(udp_underlay)?;
    udp.connect(remote_addr)
        .await
        .with_context(|| format!("UDP connect to {} failed", remote_addr))?;

    let connect_pkt = build_udp_connect(&ip_cfg.secret);
    udp.send(&connect_pkt).await.context("initial UDP CONNECT send failed")?;

    let mut connect_retry = interval(UDP_CONNECT_RETRY);
    connect_retry.set_missed_tick_behavior(MissedTickBehavior::Skip);
    connect_retry.tick().await; // consume immediate tick
    let connect_deadline = tokio::time::sleep(UDP_CONNECT_TOTAL_TIMEOUT);
    tokio::pin!(connect_deadline);

    loop {
        tokio::select! {
            _ = shutdown_rx.changed() => {
                if *shutdown_rx.borrow() {
                    return Ok(());
                }
            }
            _ = &mut connect_deadline => {
                bail!("UDP CONNECT not received — UDP port {} may be blocked", cfg.port);
            }
            _ = connect_retry.tick() => {
                let _ = udp.send(&connect_pkt).await;
            }
            msg_res = recv_control(&mut tls) => {
                let msg = msg_res?;
                match msg.msg_type {
                    MSG_SECRET_RECEIVED => {
                        eprintln!("[keriosplit-vpn] UDP tunnel established (SECRET_RECEIVED)");
                        break;
                    }
                    MSG_ERR => {
                        let code = err_code_from_payload(&msg.payload).unwrap_or(0);
                        bail!("UDP connect failed: {}", describe_err_code(code));
                    }
                    other => {
                        bail!("unexpected control message 0x{:02X} while awaiting SECRET_RECEIVED", other);
                    }
                }
            }
        }
    }

    // 6. Open TUN interface (no 0/1 hijack!)
    let io = open_io(&ip_cfg)?;
    let iface_name = io.interface_name().to_string();
    let mut applied_routes: Vec<String> = Vec::new();
    if cfg.apply_routes {
        for r in &cfg.routes {
            if io.add_route(r, ip_cfg.gateway).is_ok() {
                applied_routes.push(r.clone());
            }
        }
    }

    rt.state = "connected".into();
    rt.interface = iface_name.clone();
    rt.local_ip = ip_cfg.local_ip.to_string();
    rt.netmask = ip_cfg.netmask.to_string();
    rt.gateway = ip_cfg.gateway.to_string();
    rt.dns = [ip_cfg.dns1, ip_cfg.dns2]
        .into_iter()
        .flatten()
        .map(|ip| ip.to_string())
        .collect();
    rt.dns_suffix = ip_cfg.dns_suffix.clone();
    rt.last_udp_rx_at = unix_now();
    rt.error.clear();
    rt.write_atomic(state_path);
    eprintln!(
        "[keriosplit-vpn] tunnel UP on {} ({})",
        iface_name, ip_cfg.local_ip
    );

    // 7. Steady-state full-duplex event loop
    let cep_half_secs = (ip_cfg.cep_seconds / 2).max(30) as u64;
    let mut udp_keepalive_tick = interval(UDP_KEEPALIVE_INTERVAL);
    udp_keepalive_tick.set_missed_tick_behavior(MissedTickBehavior::Skip);
    let mut tcp_keepalive_tick = interval(TCP_KEEPALIVE_INTERVAL);
    tcp_keepalive_tick.set_missed_tick_behavior(MissedTickBehavior::Skip);
    let mut watchdog_tick = interval(Duration::from_secs(2));
    watchdog_tick.set_missed_tick_behavior(MissedTickBehavior::Skip);
    let mut rekey_tick = interval(Duration::from_secs(cep_half_secs));
    rekey_tick.set_missed_tick_behavior(MissedTickBehavior::Skip);
    rekey_tick.tick().await; // skip immediate rekey

    let mut last_udp_tx = Instant::now();
    let mut last_udp_rx = Instant::now();
    let mut last_tcp_rx = Instant::now();
    let mut pending_rekey_slot: Option<u8> = None;
    let mut staged_routes: Vec<String> = Vec::new();

    let mut tun_buf = vec![0u8; 4096];
    let mut udp_buf = vec![0u8; 8192];

    let loop_res: Result<()> = loop {
        tokio::select! {
            _ = shutdown_rx.changed() => {
                if *shutdown_rx.borrow() {
                    eprintln!("[keriosplit-vpn] shutdown signal received");
                    break Ok(());
                }
            }
            // Outbound: TUN -> encrypt -> UDP
            tun_res = io.read_ipv4(&mut tun_buf) => {
                let n = tun_res?;
                let pkt = &tun_buf[..n];
                if is_icmp_redirect(pkt) {
                    continue;
                }
                if let Ok(wire) = cipher.encode_udp_data(pkt, proto_version) {
                    if udp.send(&wire).await.is_ok() {
                        last_udp_tx = Instant::now();
                        rt.tx_packets += 1;
                        rt.tx_bytes += n as u64;
                    }
                }
            }
            // Inbound: UDP -> decrypt -> TUN
            udp_res = udp.recv(&mut udp_buf) => {
                let n = match udp_res {
                    Ok(n) => n,
                    Err(e) => {
                        eprintln!("[keriosplit-vpn] UDP recv error: {}", e);
                        continue;
                    }
                };
                match parse_udp_packet(&udp_buf[..n]) {
                    Ok(UdpPacket::Data { slot, payload }) => {
                        last_udp_rx = Instant::now();
                        rt.last_udp_rx_at = unix_now();
                        match cipher.decode_udp_data(slot, payload, proto_version) {
                            Ok(Some(ipv4)) => {
                                rt.rx_packets += 1;
                                rt.rx_bytes += ipv4.len() as u64;
                                if let Err(e) = io.write_ipv4(&ipv4).await {
                                    eprintln!("[keriosplit-vpn] TUN write error: {}", e);
                                }
                            }
                            Ok(None) => {}
                            Err(e) => {
                                eprintln!("[keriosplit-vpn] UDP decrypt drop (slot {}): {}", slot, e);
                            }
                        }
                    }
                    Ok(UdpPacket::Keepalive) => {
                        last_udp_rx = Instant::now();
                        rt.last_udp_rx_at = unix_now();
                    }
                    Ok(UdpPacket::Connect { .. }) => {
                        last_udp_rx = Instant::now();
                        rt.last_udp_rx_at = unix_now();
                    }
                    Err(_) => {}
                }
            }
            // Control channel messages
            ctrl_res = recv_control(&mut tls) => {
                let msg = match ctrl_res {
                    Ok(m) => m,
                    Err(e) => break Err(e).context("control channel closed"),
                };
                last_tcp_rx = Instant::now();
                match msg.msg_type {
                    MSG_R_KEEPALIVE => {}
                    MSG_R_KEYCHANGE => {
                        if let Some(new_slot) = pending_rekey_slot.take() {
                            cipher.set_primary(new_slot)?;
                            eprintln!("[keriosplit-vpn] key rotation complete -> slot {}", new_slot);
                        }
                    }
                    MSG_ROUTES => {
                        if let Ok(rm) = parse_routes(&msg.payload) {
                            if rm.is_start() {
                                staged_routes.clear();
                                rt.server_requests_full_tunnel = rm.requests_default_route();
                            }
                            for entry in &rm.routes {
                                staged_routes.push(entry.to_cidr());
                            }
                            if rm.is_end() {
                                rt.server_routes = staged_routes.clone();
                                rt.write_atomic(state_path);
                            }
                        }
                    }
                    MSG_ERR => {
                        let code = err_code_from_payload(&msg.payload).unwrap_or(0);
                        break Err(anyhow!("server closed session: {}", describe_err_code(code)));
                    }
                    _ => {}
                }
            }
            // UDP keepalive every 5s when idle
            _ = udp_keepalive_tick.tick() => {
                if last_udp_tx.elapsed() >= UDP_KEEPALIVE_INTERVAL {
                    let _ = udp.send(&UDP_KEEPALIVE_PKT).await;
                    last_udp_tx = Instant::now();
                }
            }
            // TCP keepalive every 60s
            _ = tcp_keepalive_tick.tick() => {
                if let Err(e) = send_control(&mut tls, MSG_Q_KEEPALIVE, &[0x00]).await {
                    break Err(e).context("TCP keepalive send failed");
                }
            }
            // Periodic key rotation (CEP / 2)
            _ = rekey_tick.tick() => {
                if pending_rekey_slot.is_none() {
                    let next_slot = cipher.next_slot();
                    let new_key = cipher.random_key()?;
                    cipher.configure_slot(next_slot, &new_key, false)?;
                    let payload = build_q_keychange(next_slot, &new_key);
                    send_control(&mut tls, MSG_Q_KEYCHANGE, &payload).await?;
                    pending_rekey_slot = Some(next_slot);
                    eprintln!("[keriosplit-vpn] initiated key rotation -> slot {}", next_slot);
                }
            }
            // Watchdogs + packet-count rekey check + periodic stats flush
            _ = watchdog_tick.tick() => {
                if last_udp_rx.elapsed() > UDP_WATCHDOG_TIMEOUT {
                    break Err(anyhow!("UDP tunnel timed out (no packets received for {}s)", UDP_WATCHDOG_TIMEOUT.as_secs()));
                }
                if last_tcp_rx.elapsed() > TCP_WATCHDOG_TIMEOUT {
                    break Err(anyhow!("TCP control channel timed out (no response for {}s)", TCP_WATCHDOG_TIMEOUT.as_secs()));
                }
                if pending_rekey_slot.is_none() && cipher.needs_rekey() {
                    let next_slot = cipher.next_slot();
                    let new_key = cipher.random_key()?;
                    cipher.configure_slot(next_slot, &new_key, false)?;
                    let payload = build_q_keychange(next_slot, &new_key);
                    send_control(&mut tls, MSG_Q_KEYCHANGE, &payload).await?;
                    pending_rekey_slot = Some(next_slot);
                }
                rt.write_atomic(state_path);
            }
        }
    };

    for r in &applied_routes {
        io.del_route(r);
    }

    loop_res
}

async fn establish_control_channel(
    cfg: &ConnectConfig,
    rt: &mut RuntimeState,
    state_path: Option<&Path>,
    verify_mode: VerifyMode,
    underlay: Option<Underlay>,
    allow_fallback: bool,
) -> Result<(
    Ipv4Addr,
    SocketAddr,
    tokio_rustls::client::TlsStream<tokio::net::TcpStream>,
    CertInfo,
    Option<Underlay>,
)> {
    let primary_timeout = if allow_fallback {
        UNDERLAY_FAST_CONNECT_TIMEOUT
    } else {
        CONNECT_TIMEOUT
    };

    let primary = async {
        let (server_ip, bypassed_dns) =
            resolve_server_ipv4(&cfg.server, cfg.port, underlay.as_ref()).await?;
        let remote_addr = SocketAddr::new(IpAddr::V4(server_ip), cfg.port);
        let active_underlay = if server_ip.is_loopback() {
            None
        } else {
            underlay.clone()
        };

        rt.server_ip = server_ip.to_string();
        rt.underlay_interface = active_underlay
            .as_ref()
            .map(|u| u.interface.clone())
            .unwrap_or_default();
        rt.state = "connecting".into();
        rt.write_atomic(state_path);

        if let Some(ref u) = active_underlay {
            let mode_note = if u.external_vpn_active || bypassed_dns {
                "bypassing external VPN"
            } else {
                "direct underlay"
            };
            eprintln!(
                "[keriosplit-vpn] connecting to {} ({}) via {} ({})",
                cfg.server, remote_addr, u.interface, mode_note
            );
        } else {
            eprintln!(
                "[keriosplit-vpn] connecting to {} ({})",
                cfg.server, remote_addr
            );
        }

        let tcp = connect_tcp(remote_addr, active_underlay.as_ref(), primary_timeout).await?;
        let _ = tcp.set_nodelay(true);

        rt.state = "verifying_cert".into();
        rt.write_atomic(state_path);
        let (tls, cert_info) =
            connect_tls(tcp, &cfg.server, verify_mode.clone(), primary_timeout).await?;
        Ok::<_, anyhow::Error>((server_ip, remote_addr, tls, cert_info, active_underlay))
    }
    .await;

    match primary {
        Ok(ok) => Ok(ok),
        Err(primary_err) if allow_fallback => {
            let msg = format!("{:#}", primary_err);
            // Never silently bypass a TLS certificate pin mismatch.
            if msg.contains("TLS verification failed") || msg.contains("fingerprint mismatch") {
                return Err(primary_err);
            }
            if let Some(ref u) = underlay {
                eprintln!(
                    "[keriosplit-vpn] direct underlay via {} failed ({}); retrying via system route...",
                    u.interface, msg
                );
            }
            let fallback = async {
                let server_ip = lookup_system_ipv4(&cfg.server, cfg.port).await?;
                let remote_addr = SocketAddr::new(IpAddr::V4(server_ip), cfg.port);
                rt.server_ip = server_ip.to_string();
                rt.underlay_interface.clear();
                rt.state = "connecting".into();
                rt.write_atomic(state_path);
                eprintln!(
                    "[keriosplit-vpn] connecting to {} ({}) via system route",
                    cfg.server, remote_addr
                );
                let tcp = connect_tcp(remote_addr, None, CONNECT_TIMEOUT).await?;
                let _ = tcp.set_nodelay(true);
                rt.state = "verifying_cert".into();
                rt.write_atomic(state_path);
                let (tls, cert_info) =
                    connect_tls(tcp, &cfg.server, verify_mode, CONNECT_TIMEOUT).await?;
                Ok::<_, anyhow::Error>((server_ip, remote_addr, tls, cert_info, None))
            }
            .await;
            fallback.map_err(|fb_err| {
                anyhow!(
                    "{:#} (system-route fallback also failed: {:#})",
                    primary_err,
                    fb_err
                )
            })
        }
        Err(err) => Err(err),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::protocol::{
        ROUTE_FLAG_DEFAULT, ROUTE_FLAG_END, ROUTE_FLAG_START, UDP_PKT_DATA,
    };
    use rustls_pki_types::{CertificateDer, PrivateKeyDer, PrivatePkcs8KeyDer};
    use std::sync::Arc;
    use tokio::net::{TcpListener, UdpSocket};
    use tokio::sync::{mpsc, Mutex as AsyncMutex};
    use tokio_rustls::TlsAcceptor;

    struct MockTun {
        rx_from_app: AsyncMutex<mpsc::Receiver<Vec<u8>>>,
        tx_to_app: mpsc::Sender<Vec<u8>>,
    }

    impl PacketIo for MockTun {
        fn interface_name(&self) -> &str {
            "utun99"
        }
        async fn read_ipv4(&self, buf: &mut [u8]) -> Result<usize> {
            let mut rx = self.rx_from_app.lock().await;
            match rx.recv().await {
                Some(pkt) => {
                    let n = pkt.len().min(buf.len());
                    buf[..n].copy_from_slice(&pkt[..n]);
                    Ok(n)
                }
                None => std::future::pending().await,
            }
        }
        async fn write_ipv4(&self, pkt: &[u8]) -> Result<()> {
            let _ = self.tx_to_app.send(pkt.to_vec()).await;
            Ok(())
        }
    }

    fn generate_test_cert() -> (CertificateDer<'static>, PrivateKeyDer<'static>) {
        use std::sync::atomic::{AtomicUsize, Ordering};
        static SEQ: AtomicUsize = AtomicUsize::new(0);
        let n = SEQ.fetch_add(1, Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!("keriosplit-test-{}-{}", std::process::id(), n));
        let _ = std::fs::create_dir_all(&dir);
        let key_path = dir.join("key.der");
        let cert_path = dir.join("cert.der");
        let status = std::process::Command::new("openssl")
            .args([
                "req",
                "-x509",
                "-newkey",
                "ec",
                "-pkeyopt",
                "ec_paramgen_curve:prime256v1",
                "-nodes",
                "-subj",
                "/CN=127.0.0.1/O=KerioSplitTest",
                "-days",
                "1",
                "-outform",
                "DER",
                "-out",
                cert_path.to_str().unwrap(),
                "-keyout",
                dir.join("key.pem").to_str().unwrap(),
            ])
            .output()
            .expect("openssl req failed");
        assert!(status.status.success(), "openssl req stderr: {}", String::from_utf8_lossy(&status.stderr));

        let status2 = std::process::Command::new("openssl")
            .args([
                "pkcs8",
                "-topk8",
                "-nocrypt",
                "-in",
                dir.join("key.pem").to_str().unwrap(),
                "-outform",
                "DER",
                "-out",
                key_path.to_str().unwrap(),
            ])
            .output()
            .expect("openssl pkcs8 failed");
        assert!(status2.status.success());

        let cert_der = std::fs::read(&cert_path).unwrap();
        let key_der = std::fs::read(&key_path).unwrap();
        let _ = std::fs::remove_dir_all(&dir);
        (
            CertificateDer::from(cert_der),
            PrivateKeyDer::Pkcs8(PrivatePkcs8KeyDer::from(key_der)),
        )
    }

    #[tokio::test]
    async fn full_kerio_v4_handshake_data_and_routes_loopback() {
        let (cert_der, key_der) = generate_test_cert();
        let cert_info = crate::tls::inspect_cert(cert_der.as_ref());

        #[allow(deprecated)]
        let server_tls_cfg = rustls::ServerConfig::builder_with_provider(Arc::new(
            rustls::crypto::ring::default_provider(),
        ))
        .with_safe_default_protocol_versions()
        .unwrap()
        .with_no_client_auth()
        .with_single_cert(vec![cert_der], key_der)
        .unwrap();
        let acceptor = TlsAcceptor::from(Arc::new(server_tls_cfg));

        // Bind matching TCP + UDP port on 127.0.0.1
        let tcp_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = tcp_listener.local_addr().unwrap().port();
        let udp_srv = UdpSocket::bind(("127.0.0.1", port)).await.unwrap();

        let expected_secret = [0xABu8; 128];
        let (srv_stop_tx, mut srv_stop_rx) = watch::channel(false);

        // Spawn mock Kerio Control VPN Server
        let srv_task = tokio::spawn(async move {
            let (tcp, _) = tcp_listener.accept().await.unwrap();
            let mut tls = acceptor.accept(tcp).await.unwrap();

            // 1. VERSION
            let v = recv_control(&mut tls).await.unwrap();
            assert_eq!(v.msg_type, MSG_VERSION);
            assert_eq!(v.payload, vec![4]);
            send_control(&mut tls, MSG_VERSION, &[4]).await.unwrap();

            // 2. USER
            let u = recv_control(&mut tls).await.unwrap();
            assert_eq!(u.msg_type, MSG_USER);
            assert_eq!(u.payload, b"alice\0");
            send_control(&mut tls, MSG_OK, &[0x00]).await.unwrap();

            // 3. PASS
            let p = recv_control(&mut tls).await.unwrap();
            assert_eq!(p.msg_type, MSG_PASS);
            assert_eq!(p.payload, b"s3cr3t\0");
            send_control(&mut tls, MSG_OK, &[0x00]).await.unwrap();

            // 4. Q_IPCONFIG -> extract AES-128 key, reply R_IPCONFIG V3
            let qip = recv_control(&mut tls).await.unwrap();
            assert_eq!(qip.msg_type, MSG_Q_IPCONFIG);
            assert_eq!(qip.payload.len(), 0x8D + 19);
            assert_eq!(qip.payload[2], 1); // AES-GCM
            let slot = qip.payload[3];
            assert_eq!(slot, 0);
            assert_eq!(&qip.payload[0x8D..0x90], &[16, 12, 16]);
            let mut key = [0u8; 16];
            key.copy_from_slice(&qip.payload[0x90..0xA0]);

            let mut srv_cipher = CipherState::new();
            srv_cipher.configure_slot(0, &key, true).unwrap();

            let mut rip = vec![0u8; 0x19B];
            rip[0..4].copy_from_slice(&[10, 99, 0, 2]);
            rip[4..8].copy_from_slice(&[255, 255, 255, 0]);
            rip[8..10].copy_from_slice(&3600u16.to_be_bytes());
            rip[10..14].copy_from_slice(&[127, 0, 0, 1]);
            rip[0x12..0x1C].copy_from_slice(b"corp.test\0");
            rip[0x11B..0x19B].copy_from_slice(&expected_secret);
            send_control(&mut tls, MSG_R_IPCONFIG, &rip).await.unwrap();

            // 5. Wait for UDP CONNECT with matching 128-byte secret
            let mut ubuf = [0u8; 2048];
            let (n, peer) = udp_srv.recv_from(&mut ubuf).await.unwrap();
            match parse_udp_packet(&ubuf[..n]).unwrap() {
                UdpPacket::Connect { secret } => assert_eq!(secret, &expected_secret),
                _ => panic!("expected UDP CONNECT"),
            }
            send_control(&mut tls, MSG_SECRET_RECEIVED, &[0x00]).await.unwrap();

            // 6. Push ROUTES message
            let mut routes_payload = vec![ROUTE_FLAG_START | ROUTE_FLAG_END | ROUTE_FLAG_DEFAULT, 1];
            routes_payload.extend_from_slice(&[192, 168, 70, 0, 255, 255, 255, 0]);
            send_control(&mut tls, MSG_ROUTES, &routes_payload).await.unwrap();

            // 7. Receive one encrypted UDP DATA packet from client, decrypt, and echo back
            let (n, _) = udp_srv.recv_from(&mut ubuf).await.unwrap();
            assert_eq!(ubuf[2], UDP_PKT_DATA);
            let decrypted = srv_cipher
                .decode_udp_data(ubuf[3], &ubuf[4..n], 4)
                .unwrap()
                .unwrap();
            let reply = srv_cipher.encode_udp_data(&decrypted, 4).unwrap();
            udp_srv.send_to(&reply, peer).await.unwrap();

            // Keep control TLS stream open until the test finishes assertions and signals stop
            let _ = srv_stop_rx.changed().await;
            drop(tls);
        });

        let (tun_in_tx, tun_in_rx) = mpsc::channel::<Vec<u8>>(8);
        let (tun_out_tx, mut tun_out_rx) = mpsc::channel::<Vec<u8>>(8);
        let state_file = std::env::temp_dir().join(format!(
            "keriosplit-state-{}.json",
            std::process::id()
        ));

        let (shutdown_tx, shutdown_rx) = watch::channel(false);
        let cfg = ConnectConfig {
            server: "127.0.0.1".into(),
            port,
            username: "alice".into(),
            password: "s3cr3t".into(),
            cert_fingerprint: cert_info.sha256.clone(),
            insecure_skip_verify: false,
            mtu: 1400,
            state_file: Some(state_file.clone()),
            routes: vec![],
            apply_routes: false,
            bind_interface: None,
        };

        let cli_task = tokio::spawn(async move {
            run_session(cfg, shutdown_rx, move |_ip| {
                Ok(MockTun {
                    rx_from_app: AsyncMutex::new(tun_in_rx),
                    tx_to_app: tun_out_tx,
                })
            })
            .await
        });

        // Inject a synthetic IPv4 UDP packet through the mock TUN
        let mut sample_ip = vec![0u8; 32];
        sample_ip[0] = 0x45;
        sample_ip[2..4].copy_from_slice(&32u16.to_be_bytes());
        sample_ip[8] = 64;
        sample_ip[9] = 17;
        sample_ip[12..16].copy_from_slice(&[10, 99, 0, 2]);
        sample_ip[16..20].copy_from_slice(&[192, 168, 70, 10]);
        sample_ip[28..32].copy_from_slice(b"PING");

        tun_in_tx.send(sample_ip.clone()).await.unwrap();

        // Expect decrypted echo back on mock TUN
        let echoed = timeout(Duration::from_secs(5), tun_out_rx.recv())
            .await
            .unwrap()
            .unwrap();
        assert_eq!(echoed, sample_ip);

        // Give ROUTES message a moment to flush to state.json
        tokio::time::sleep(Duration::from_millis(100)).await;
        let state_txt = std::fs::read_to_string(&state_file).unwrap();
        let st: RuntimeState = serde_json::from_str(&state_txt).unwrap();
        assert_eq!(st.state, "connected");
        assert_eq!(st.local_ip, "10.99.0.2");
        assert_eq!(st.gateway, "10.99.0.1");
        assert_eq!(st.dns, vec!["10.99.0.1"]);
        assert_eq!(st.server_routes, vec!["192.168.70.0/24"]);
        assert!(st.server_requests_full_tunnel);

        // Clean shutdown
        let _ = shutdown_tx.send(true);
        let _ = srv_stop_tx.send(true);
        cli_task.await.unwrap().unwrap();
        srv_task.await.unwrap();
        let _ = std::fs::remove_file(&state_file);
    }

    #[tokio::test]
    async fn rejects_mismatched_certificate_before_sending_credentials() {
        let (cert_der, key_der) = generate_test_cert();
        #[allow(deprecated)]
        let server_tls_cfg = rustls::ServerConfig::builder_with_provider(Arc::new(
            rustls::crypto::ring::default_provider(),
        ))
        .with_safe_default_protocol_versions()
        .unwrap()
        .with_no_client_auth()
        .with_single_cert(vec![cert_der], key_der)
        .unwrap();
        let acceptor = TlsAcceptor::from(Arc::new(server_tls_cfg));
        let tcp_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = tcp_listener.local_addr().unwrap().port();

        let srv_task = tokio::spawn(async move {
            let (tcp, _) = tcp_listener.accept().await.unwrap();
            // Client must abort TLS handshake before any app data is sent
            assert!(acceptor.accept(tcp).await.is_err());
        });

        let (_tx, rx) = mpsc::channel::<Vec<u8>>(1);
        let (out_tx, _out_rx) = mpsc::channel::<Vec<u8>>(1);
        let (_sh_tx, sh_rx) = watch::channel(false);
        let cfg = ConnectConfig {
            server: "127.0.0.1".into(),
            port,
            username: "alice".into(),
            password: "never-sent".into(),
            cert_fingerprint: "00:11:22:33:44:55:66:77:88:99:AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99:AA:BB:CC:DD:EE:FF".into(),
            insecure_skip_verify: false,
            mtu: 1400,
            state_file: None,
            routes: vec![],
            apply_routes: false,
            bind_interface: None,
        };

        let res = run_session(cfg, sh_rx, move |_| {
            Ok(MockTun {
                rx_from_app: AsyncMutex::new(rx),
                tx_to_app: out_tx,
            })
        })
        .await;
        assert!(res.is_err());
        let err = format!("{:#}", res.unwrap_err());
        assert!(
            err.contains("fingerprint mismatch") || err.contains("TLS"),
            "unexpected error: {}",
            err
        );
        srv_task.await.unwrap();
    }
}
