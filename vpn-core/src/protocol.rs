//! Kerio Control VPN wire protocol framing and message codecs (v1–v4).

use anyhow::{bail, ensure, Context, Result};
use std::net::Ipv4Addr;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};

pub const MAGIC: u8 = 0x4B; // 'K'
pub const MAX_MSG_LEN: usize = 0xFA00; // 64000
pub const MIN_MSG_LEN: usize = 5;

pub const DEFAULT_PORT: u16 = 4090;
pub const DEFAULT_CEP_SECONDS: u16 = 3600;
pub const MAX_PROTO_VERSION: u8 = 4;

// Control message opcodes
pub const MSG_USER: u8 = 0x01;
pub const MSG_PASS: u8 = 0x02;
pub const MSG_OK: u8 = 0x03;
pub const MSG_ERR: u8 = 0x04;
pub const MSG_Q_IPCONFIG: u8 = 0x05;
pub const MSG_R_IPCONFIG: u8 = 0x06;
pub const MSG_SECRET_RECEIVED: u8 = 0x07;
pub const MSG_Q_KEYCHANGE: u8 = 0x08;
pub const MSG_R_KEYCHANGE: u8 = 0x09;
pub const MSG_Q_KEEPALIVE: u8 = 0x0A;
pub const MSG_R_KEEPALIVE: u8 = 0x0B;
#[allow(dead_code)]
pub const MSG_Q_ROUTES: u8 = 0x0C;
pub const MSG_ROUTES: u8 = 0x13;
pub const MSG_VERSION: u8 = 0x16;

// Cipher identifiers
#[allow(dead_code)]
pub const CIPHER_BLOWFISH: u8 = 0x00;
pub const CIPHER_AES_GCM: u8 = 0x01;

// AES-128-GCM config parameters
pub const AES_KEY_LEN: usize = 16;
pub const AES_IV_LEN: usize = 12;
pub const AES_TAG_LEN: usize = 16;

// UDP packet types
pub const UDP_PKT_DATA: u8 = 0x00;
pub const UDP_PKT_CONNECT: u8 = 0x01;
pub const UDP_PKT_KEEPALIVE: u8 = 0x02;
pub const UDP_CONNECT_LEN: usize = 133; // 5-byte header + 128-byte secret
pub const UDP_KEEPALIVE_LEN: usize = 5;

// ROUTES flags bitmask
pub const ROUTE_FLAG_START: u8 = 0x01;
pub const ROUTE_FLAG_END: u8 = 0x02;
#[allow(dead_code)]
pub const ROUTE_FLAG_SAFE_LAN: u8 = 0x04;
pub const ROUTE_FLAG_DEFAULT: u8 = 0x08;

// Known server ERR codes
pub const ERR_CIPHER_UNSUPPORTED: u8 = 0x9B;
pub const ERR_IPCONFIG_FAILED: u8 = 0x9A;
pub const ERR_DUPLICATE_CONN: u8 = 0xE2;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ControlMessage {
    pub msg_type: u8,
    pub payload: Vec<u8>,
}

impl ControlMessage {
    pub fn encode(&self) -> Result<Vec<u8>> {
        let total_len = self.payload.len() + 4;
        ensure!(
            (MIN_MSG_LEN..=MAX_MSG_LEN).contains(&total_len),
            "control message length {} out of valid range [{}..={}]",
            total_len,
            MIN_MSG_LEN,
            MAX_MSG_LEN
        );
        let mut buf = Vec::with_capacity(total_len);
        buf.push(MAGIC);
        buf.extend_from_slice(&(total_len as u16).to_le_bytes());
        buf.push(self.msg_type);
        buf.extend_from_slice(&self.payload);
        Ok(buf)
    }
}

pub async fn send_control<W: AsyncWrite + Unpin>(
    writer: &mut W,
    msg_type: u8,
    payload: &[u8],
) -> Result<()> {
    let msg = ControlMessage {
        msg_type,
        payload: payload.to_vec(),
    };
    let wire = msg.encode()?;
    writer.write_all(&wire).await.context("TLS control write failed")?;
    writer.flush().await.context("TLS control flush failed")?;
    Ok(())
}

pub async fn recv_control<R: AsyncRead + Unpin>(reader: &mut R) -> Result<ControlMessage> {
    // Sync to magic byte 0x4B, matching CommunicationObjectOut::receiveMessage.
    let mut b = [0u8; 1];
    loop {
        reader
            .read_exact(&mut b)
            .await
            .context("TLS control stream closed")?;
        if b[0] == MAGIC {
            break;
        }
    }
    let mut hdr = [0u8; 3];
    reader
        .read_exact(&mut hdr)
        .await
        .context("TLS control header truncated")?;
    let total_len = u16::from_le_bytes([hdr[0], hdr[1]]) as usize;
    ensure!(
        (MIN_MSG_LEN..=MAX_MSG_LEN).contains(&total_len),
        "invalid control message length {}",
        total_len
    );
    let msg_type = hdr[2];
    let payload_len = total_len - 4;
    let mut payload = vec![0u8; payload_len];
    reader
        .read_exact(&mut payload)
        .await
        .context("TLS control payload truncated")?;
    Ok(ControlMessage { msg_type, payload })
}

pub fn encode_aes_config_blob(key: &[u8; AES_KEY_LEN]) -> [u8; 19] {
    let mut out = [0u8; 19];
    out[0] = AES_KEY_LEN as u8; // 16
    out[1] = AES_IV_LEN as u8; // 12
    out[2] = AES_TAG_LEN as u8; // 16
    out[3..19].copy_from_slice(key);
    out
}

pub fn encode_c_string(s: &str) -> Vec<u8> {
    let mut v = s.as_bytes().to_vec();
    v.push(0);
    v
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct UserFlags {
    pub totp_verify_url: Option<String>,
}

/// Parses TLV flags inside an `OK` (0x03) payload (excluding the trailing 0x00 terminator).
pub fn parse_ok_flags(payload: &[u8]) -> UserFlags {
    let mut flags = UserFlags::default();
    if payload.len() < 4 {
        return flags;
    }
    let data = &payload[..payload.len() - 1];
    let mut pos = 0usize;
    while pos + 3 <= data.len() {
        let ftype = data[pos];
        let flen = u16::from_be_bytes([data[pos + 1], data[pos + 2]]) as usize;
        pos += 3;
        if pos + flen > data.len() {
            break;
        }
        if ftype == 1 {
            let raw = &data[pos..pos + flen];
            let trimmed = raw
                .iter()
                .position(|&c| c == 0)
                .map(|i| &raw[..i])
                .unwrap_or(raw);
            if let Ok(s) = std::str::from_utf8(trimmed) {
                if !s.is_empty() {
                    flags.totp_verify_url = Some(s.to_string());
                }
            }
        }
        pos += flen;
    }
    flags
}

pub fn err_code_from_payload(payload: &[u8]) -> Option<u8> {
    payload.last().copied()
}

pub fn describe_err_code(code: u8) -> String {
    match code {
        ERR_DUPLICATE_CONN => "duplicate VPN connection on server (0xE2)".into(),
        ERR_CIPHER_UNSUPPORTED => {
            "server rejected AES-128-GCM cipher (legacy Kerio < 9.2.8?) (0x9B)".into()
        }
        ERR_IPCONFIG_FAILED => "server IP configuration / pool error (0x9A)".into(),
        other => format!("server returned ERR code 0x{:02X} ({})", other, other),
    }
}

/// Builds the `Q_IPCONFIG` (0x05) payload for protocol version `proto_version`.
pub fn build_q_ipconfig(
    proto_version: u8,
    cep: u16,
    cipher_slot: u8,
    aes_key: &[u8; AES_KEY_LEN],
) -> Vec<u8> {
    let aes_blob = encode_aes_config_blob(aes_key);
    if proto_version <= 2 {
        let mut out = Vec::with_capacity(4 + aes_blob.len());
        out.extend_from_slice(&cep.to_be_bytes());
        out.push(CIPHER_AES_GCM);
        out.push(cipher_slot);
        out.extend_from_slice(&aes_blob);
        out
    } else {
        // _VpnMessageQIpConfig_V2: 141-byte fixed header + 19-byte AES config = 160 bytes
        let mut out = vec![0u8; 0x8D + aes_blob.len()];
        out[0..2].copy_from_slice(&cep.to_be_bytes());
        out[2] = CIPHER_AES_GCM;
        out[3] = cipher_slot;
        // Client version (compatible with Kerio Control 9.4.5 build 8629)
        out[4] = 9;
        out[5] = 4;
        out[6] = 5;
        out[7..9].copy_from_slice(&8629u16.to_be_bytes());
        // OS code (big-endian u32: 1=Windows, 2=Linux, 3=macOS)
        let os_code: u32 = if cfg!(target_os = "macos") {
            3
        } else if cfg!(target_os = "linux") {
            2
        } else {
            1
        };
        out[9..13].copy_from_slice(&os_code.to_be_bytes());
        let os_name = if cfg!(target_os = "macos") {
            b"macOS (KerioSplit)" as &[u8]
        } else if cfg!(target_os = "linux") {
            b"Linux (KerioSplit)" as &[u8]
        } else {
            b"Windows (KerioSplit)" as &[u8]
        };
        let copy_len = os_name.len().min(127);
        out[13..13 + copy_len].copy_from_slice(&os_name[..copy_len]);
        out[0x8D..0x8D + aes_blob.len()].copy_from_slice(&aes_blob);
        out
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct IpConfig {
    pub local_ip: Ipv4Addr,
    pub netmask: Ipv4Addr,
    pub gateway: Ipv4Addr,
    pub cep_seconds: u16,
    pub dns1: Option<Ipv4Addr>,
    pub dns2: Option<Ipv4Addr>,
    pub dns_suffix: String,
    pub wins1: Option<Ipv4Addr>,
    pub wins2: Option<Ipv4Addr>,
    pub flags: u8,
    pub secret: [u8; 128],
}

fn read_ipv4(b: &[u8]) -> Ipv4Addr {
    Ipv4Addr::new(b[0], b[1], b[2], b[3])
}

/// Kerio replaces `127.0.0.1` DNS/WINS entries with the tunnel gateway `(local_ip & netmask) | 0.0.0.1`.
fn normalize_server_ip(ip: Ipv4Addr, gw: Ipv4Addr) -> Option<Ipv4Addr> {
    if ip.is_unspecified() {
        None
    } else if ip == Ipv4Addr::LOCALHOST {
        Some(gw)
    } else {
        Some(ip)
    }
}

pub fn compute_gateway(local_ip: Ipv4Addr, netmask: Ipv4Addr) -> Ipv4Addr {
    let ip_u = u32::from(local_ip);
    let mask_u = u32::from(netmask);
    Ipv4Addr::from((ip_u & mask_u) | 1)
}

pub fn parse_r_ipconfig(proto_version: u8, payload: &[u8]) -> Result<IpConfig> {
    let expected = match proto_version {
        0..=2 => 0x92, // 146
        3 => 0x19A,    // 410
        _ => 0x19B,    // 411
    };
    ensure!(
        payload.len() == expected,
        "R_IPCONFIG (proto v{}) invalid length: got {}, expected {}",
        proto_version,
        payload.len(),
        expected
    );

    let local_ip = read_ipv4(&payload[0..4]);
    let netmask = read_ipv4(&payload[4..8]);
    let gateway = compute_gateway(local_ip, netmask);
    let cep_seconds = u16::from_be_bytes([payload[8], payload[9]]);
    let dns1 = normalize_server_ip(read_ipv4(&payload[10..14]), gateway);
    let dns2 = normalize_server_ip(read_ipv4(&payload[14..18]), gateway);

    let (dns_suffix, wins1, wins2, flags, secret_slice) = if proto_version <= 2 {
        (String::new(), None, None, 0u8, &payload[0x12..0x92])
    } else {
        let raw_suffix = &payload[0x12..0x112];
        let nul = raw_suffix
            .iter()
            .position(|&c| c == 0)
            .unwrap_or(raw_suffix.len());
        let suffix = String::from_utf8_lossy(&raw_suffix[..nul]).to_string();
        let w1 = normalize_server_ip(read_ipv4(&payload[0x112..0x116]), gateway);
        let w2 = normalize_server_ip(read_ipv4(&payload[0x116..0x11A]), gateway);
        if proto_version == 3 {
            (suffix, w1, w2, 0u8, &payload[0x11A..0x19A])
        } else {
            (suffix, w1, w2, payload[0x11A], &payload[0x11B..0x19B])
        }
    };

    let mut secret = [0u8; 128];
    secret.copy_from_slice(secret_slice);

    Ok(IpConfig {
        local_ip,
        netmask,
        gateway,
        cep_seconds,
        dns1,
        dns2,
        dns_suffix,
        wins1,
        wins2,
        flags,
        secret,
    })
}

pub fn build_q_keychange(cipher_slot: u8, aes_key: &[u8; AES_KEY_LEN]) -> Vec<u8> {
    let aes_blob = encode_aes_config_blob(aes_key);
    let mut out = Vec::with_capacity(2 + aes_blob.len());
    out.push(CIPHER_AES_GCM);
    out.push(cipher_slot);
    out.extend_from_slice(&aes_blob);
    out
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RouteEntry {
    pub network: Ipv4Addr,
    pub netmask: Ipv4Addr,
}

impl RouteEntry {
    pub fn prefix_len(&self) -> u8 {
        u32::from(self.netmask).count_ones() as u8
    }

    pub fn to_cidr(&self) -> String {
        format!("{}/{}", self.network, self.prefix_len())
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RoutesMessage {
    pub flags: u8,
    pub routes: Vec<RouteEntry>,
}

impl RoutesMessage {
    pub fn is_start(&self) -> bool {
        (self.flags & ROUTE_FLAG_START) != 0
    }
    pub fn is_end(&self) -> bool {
        (self.flags & ROUTE_FLAG_END) != 0
    }
    #[allow(dead_code)]
    pub fn safe_lan(&self) -> bool {
        (self.flags & ROUTE_FLAG_SAFE_LAN) != 0
    }
    pub fn requests_default_route(&self) -> bool {
        (self.flags & (ROUTE_FLAG_START | ROUTE_FLAG_DEFAULT))
            == (ROUTE_FLAG_START | ROUTE_FLAG_DEFAULT)
    }
}

pub fn parse_routes(payload: &[u8]) -> Result<RoutesMessage> {
    ensure!(payload.len() >= 2, "ROUTES message too short ({})", payload.len());
    let flags = payload[0];
    let count = payload[1] as usize;
    let expected = 2 + count * 8;
    ensure!(
        payload.len() == expected,
        "ROUTES message invalid structure: len {}, count {} (expected {})",
        payload.len(),
        count,
        expected
    );
    let mut routes = Vec::with_capacity(count);
    for i in 0..count {
        let off = 2 + i * 8;
        routes.push(RouteEntry {
            network: read_ipv4(&payload[off..off + 4]),
            netmask: read_ipv4(&payload[off + 4..off + 8]),
        });
    }
    Ok(RoutesMessage { flags, routes })
}

pub fn build_udp_connect(secret: &[u8; 128]) -> [u8; UDP_CONNECT_LEN] {
    let mut pkt = [0u8; UDP_CONNECT_LEN];
    pkt[0] = MAGIC;
    pkt[1] = 0x00;
    pkt[2] = UDP_PKT_CONNECT;
    pkt[3] = 0x00;
    pkt[4] = 0x00;
    pkt[5..133].copy_from_slice(secret);
    pkt
}

pub const UDP_KEEPALIVE_PKT: [u8; UDP_KEEPALIVE_LEN] = [MAGIC, 0x00, UDP_PKT_KEEPALIVE, 0x00, 0x00];

pub enum UdpPacket<'a> {
    Data { slot: u8, payload: &'a [u8] },
    Connect { #[allow(dead_code)] secret: &'a [u8; 128] },
    Keepalive,
}

pub fn parse_udp_packet(buf: &[u8]) -> Result<UdpPacket<'_>> {
    ensure!(buf.len() >= 5, "UDP packet too short ({})", buf.len());
    ensure!(buf[0] == MAGIC, "invalid UDP magic 0x{:02X}", buf[0]);
    match buf[2] {
        UDP_PKT_DATA => Ok(UdpPacket::Data {
            slot: buf[3],
            payload: &buf[4..],
        }),
        UDP_PKT_CONNECT => {
            ensure!(
                buf.len() >= UDP_CONNECT_LEN,
                "UDP CONNECT too short ({})",
                buf.len()
            );
            let secret: &[u8; 128] = buf[5..133].try_into().unwrap();
            Ok(UdpPacket::Connect { secret })
        }
        UDP_PKT_KEEPALIVE => Ok(UdpPacket::Keepalive),
        other => bail!("unknown UDP packet type 0x{:02X}", other),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn control_message_roundtrip_little_endian_length() {
        let msg = ControlMessage {
            msg_type: MSG_VERSION,
            payload: vec![4],
        };
        let wire = msg.encode().unwrap();
        assert_eq!(wire, vec![0x4B, 0x05, 0x00, 0x16, 0x04]);
    }

    #[test]
    fn q_ipconfig_v2_layout_matches_wire_spec() {
        let key = [0xAA; 16];
        let payload = build_q_ipconfig(4, 3600, 0, &key);
        assert_eq!(payload.len(), 0x8D + 19);
        assert_eq!(&payload[0..2], &3600u16.to_be_bytes());
        assert_eq!(payload[2], CIPHER_AES_GCM);
        assert_eq!(payload[3], 0);
        assert_eq!(&payload[4..7], &[9, 4, 5]);
        assert_eq!(&payload[7..9], &8629u16.to_be_bytes());
        assert_eq!(payload[0x8D], 16);
        assert_eq!(payload[0x8E], 12);
        assert_eq!(payload[0x8F], 16);
        assert_eq!(&payload[0x90..0xA0], &key);
    }

    #[test]
    fn r_ipconfig_v3_and_localhost_dns_rewrite() {
        let mut p = vec![0u8; 0x19B];
        p[0..4].copy_from_slice(&[10, 88, 12, 45]);
        p[4..8].copy_from_slice(&[255, 255, 255, 0]);
        p[8..10].copy_from_slice(&1800u16.to_be_bytes());
        p[10..14].copy_from_slice(&[127, 0, 0, 1]); // rewritten to 10.88.12.1
        p[14..18].copy_from_slice(&[1, 1, 1, 1]);
        p[0x12..0x1B].copy_from_slice(b"corp.lan\0");
        p[0x11A] = 0x05;
        p[0x11B..0x19B].fill(0x5C);

        let cfg = parse_r_ipconfig(4, &p).unwrap();
        assert_eq!(cfg.local_ip, Ipv4Addr::new(10, 88, 12, 45));
        assert_eq!(cfg.netmask, Ipv4Addr::new(255, 255, 255, 0));
        assert_eq!(cfg.gateway, Ipv4Addr::new(10, 88, 12, 1));
        assert_eq!(cfg.cep_seconds, 1800);
        assert_eq!(cfg.dns1, Some(Ipv4Addr::new(10, 88, 12, 1)));
        assert_eq!(cfg.dns2, Some(Ipv4Addr::new(1, 1, 1, 1)));
        assert_eq!(cfg.dns_suffix, "corp.lan");
        assert_eq!(cfg.flags, 0x05);
        assert_eq!(cfg.secret, [0x5C; 128]);
    }

    #[test]
    fn ok_flags_extracts_totp_url() {
        let url = b"https://fw.example.com:4081/totp";
        let mut payload = Vec::new();
        payload.push(0x01);
        payload.extend_from_slice(&(url.len() as u16).to_be_bytes());
        payload.extend_from_slice(url);
        payload.push(0x00); // terminator
        let flags = parse_ok_flags(&payload);
        assert_eq!(
            flags.totp_verify_url.as_deref(),
            Some("https://fw.example.com:4081/totp")
        );
    }

    #[test]
    fn routes_parser_handles_entries_and_flags() {
        let mut payload = vec![ROUTE_FLAG_START | ROUTE_FLAG_END | ROUTE_FLAG_DEFAULT, 2];
        payload.extend_from_slice(&[192, 168, 70, 0, 255, 255, 255, 0]);
        payload.extend_from_slice(&[10, 20, 0, 0, 255, 255, 0, 0]);
        let msg = parse_routes(&payload).unwrap();
        assert!(msg.is_start());
        assert!(msg.is_end());
        assert!(msg.requests_default_route());
        assert_eq!(msg.routes.len(), 2);
        assert_eq!(msg.routes[0].to_cidr(), "192.168.70.0/24");
        assert_eq!(msg.routes[1].to_cidr(), "10.20.0.0/16");
    }

    #[test]
    fn udp_connect_and_keepalive_packets() {
        let secret = [0x33u8; 128];
        let pkt = build_udp_connect(&secret);
        assert_eq!(pkt.len(), 133);
        match parse_udp_packet(&pkt).unwrap() {
            UdpPacket::Connect { secret: s } => assert_eq!(s, &secret),
            _ => panic!("expected Connect"),
        }
        assert!(matches!(
            parse_udp_packet(&UDP_KEEPALIVE_PKT).unwrap(),
            UdpPacket::Keepalive
        ));
    }
}
