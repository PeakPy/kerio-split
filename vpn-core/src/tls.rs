//! TLS transport with strict SHA-256 / legacy MD5 certificate pinning and
//! lightweight X.509 certificate metadata inspection (zero OpenSSL dependency).

use anyhow::{anyhow, Context, Result};
use ring::digest;
use rustls::client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier};
use rustls::crypto::{verify_tls12_signature, verify_tls13_signature, CryptoProvider};
use rustls::{DigitallySignedStruct, Error as TlsError, SignatureScheme};
use rustls_pki_types::{CertificateDer, ServerName, UnixTime};
use serde::{Deserialize, Serialize};
use std::net::IpAddr;
use std::sync::{Arc, Mutex};
use tokio::net::TcpStream;
use tokio::time::{timeout, Duration};
use tokio_rustls::client::TlsStream;
use tokio_rustls::TlsConnector;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct CertInfo {
    pub sha256: String,
    pub md5: String,
    pub subject: String,
    pub issuer: String,
    pub not_before: String,
    pub not_after: String,
}

#[derive(Debug, Clone)]
pub enum VerifyMode {
    /// Capture peer certificate info without failing on pin (used by `probe-cert`).
    Probe,
    /// Require leaf certificate SHA-256 or MD5 fingerprint to match pinned value.
    Pinned(String),
    /// Allow connection without a pin (explicit CLI opt-in only).
    InsecureSkipVerify,
}

#[derive(Debug)]
struct PinningVerifier {
    mode: VerifyMode,
    provider: Arc<CryptoProvider>,
    observed: Arc<Mutex<Option<CertInfo>>>,
}

impl ServerCertVerifier for PinningVerifier {
    fn verify_server_cert(
        &self,
        end_entity: &CertificateDer<'_>,
        _intermediates: &[CertificateDer<'_>],
        _server_name: &ServerName<'_>,
        _ocsp_response: &[u8],
        _now: UnixTime,
    ) -> std::result::Result<ServerCertVerified, TlsError> {
        let info = inspect_cert(end_entity.as_ref());
        if let Ok(mut guard) = self.observed.lock() {
            *guard = Some(info.clone());
        }

        match &self.mode {
            VerifyMode::Probe | VerifyMode::InsecureSkipVerify => {
                Ok(ServerCertVerified::assertion())
            }
            VerifyMode::Pinned(expected) => {
                let want = normalize_hex(expected);
                let got_sha = normalize_hex(&info.sha256);
                let got_md5 = normalize_hex(&info.md5);
                if want.is_empty() {
                    return Err(TlsError::General(format!(
                        "UNTRUSTED_CERT:{}",
                        info.sha256
                    )));
                }
                let matched = (want.len() == 64 && ct_eq(want.as_bytes(), got_sha.as_bytes()))
                    || (want.len() == 32 && ct_eq(want.as_bytes(), got_md5.as_bytes()));
                if matched {
                    Ok(ServerCertVerified::assertion())
                } else {
                    Err(TlsError::General(format!(
                        "CERT_MISMATCH:expected={} got_sha256={} got_md5={}",
                        expected, info.sha256, info.md5
                    )))
                }
            }
        }
    }

    fn verify_tls12_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> std::result::Result<HandshakeSignatureValid, TlsError> {
        verify_tls12_signature(
            message,
            cert,
            dss,
            &self.provider.signature_verification_algorithms,
        )
    }

    fn verify_tls13_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> std::result::Result<HandshakeSignatureValid, TlsError> {
        verify_tls13_signature(
            message,
            cert,
            dss,
            &self.provider.signature_verification_algorithms,
        )
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        self.provider
            .signature_verification_algorithms
            .supported_schemes()
    }
}

fn ct_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for (x, y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

pub fn normalize_hex(s: &str) -> String {
    s.chars()
        .filter(|c| c.is_ascii_hexdigit())
        .map(|c| c.to_ascii_uppercase())
        .collect()
}

pub fn format_colon_hex(bytes: &[u8]) -> String {
    bytes
        .iter()
        .map(|b| format!("{:02X}", b))
        .collect::<Vec<_>>()
        .join(":")
}

pub fn server_name_for_host(host: &str) -> Result<ServerName<'static>> {
    if let Ok(ip) = host.parse::<IpAddr>() {
        return Ok(ServerName::IpAddress(ip.into()));
    }
    ServerName::try_from(host.to_string())
        .map_err(|_| anyhow!("invalid TLS server hostname '{}'", host))
}

pub async fn connect_tls(
    tcp: TcpStream,
    host: &str,
    mode: VerifyMode,
    handshake_timeout: Duration,
) -> Result<(TlsStream<TcpStream>, CertInfo)> {
    #[allow(deprecated)]
    let provider = Arc::new(rustls::crypto::ring::default_provider());
    let observed = Arc::new(Mutex::new(None));
    let verifier = Arc::new(PinningVerifier {
        mode,
        provider: provider.clone(),
        observed: observed.clone(),
    });

    let config = rustls::ClientConfig::builder_with_provider(provider)
        .with_safe_default_protocol_versions()
        .context("failed to configure TLS protocol versions")?
        .dangerous()
        .with_custom_certificate_verifier(verifier)
        .with_no_client_auth();

    let connector = TlsConnector::from(Arc::new(config));
    let sni = server_name_for_host(host)?;

    let res = timeout(handshake_timeout, connector.connect(sni, tcp))
        .await
        .map_err(|_| anyhow!("TLS handshake timed out"))?;

    match res {
        Ok(stream) => {
            let info = observed
                .lock()
                .ok()
                .and_then(|g| g.clone())
                .ok_or_else(|| anyhow!("server did not present a TLS certificate"))?;
            Ok((stream, info))
        }
        Err(e) => {
            let obs = observed.lock().ok().and_then(|g| g.clone());
            if let Some(info) = obs {
                Err(anyhow!(
                    "TLS verification failed: {} (server SHA-256: {}, subject: {})",
                    e,
                    info.sha256,
                    info.subject
                ))
            } else {
                Err(anyhow!("TLS handshake failed: {}", e))
            }
        }
    }
}

pub async fn probe_certificate(
    host: &str,
    port: u16,
    wait: Duration,
    bind_interface: Option<&str>,
) -> Result<CertInfo> {
    let underlay = crate::underlay::discover_underlay(bind_interface);
    let allow_fallback = underlay
        .as_ref()
        .map(|u| u.external_vpn_active)
        .unwrap_or(false)
        && bind_interface
            .map(|s| s.trim().is_empty() || s.trim().eq_ignore_ascii_case("auto"))
            .unwrap_or(true);
    let primary_wait = if allow_fallback {
        wait.min(Duration::from_secs(6))
    } else {
        wait
    };

    let primary = async {
        let (ip, _) = crate::underlay::resolve_server_ipv4(host, port, underlay.as_ref()).await?;
        let remote = std::net::SocketAddr::new(IpAddr::V4(ip), port);
        let tcp = crate::underlay::connect_tcp(remote, underlay.as_ref(), primary_wait).await?;
        let (_tls, info) = connect_tls(tcp, host, VerifyMode::Probe, primary_wait).await?;
        Ok::<CertInfo, anyhow::Error>(info)
    }
    .await;

    match primary {
        Ok(info) => Ok(info),
        Err(primary_err) if allow_fallback => {
            let fallback = async {
                let ip = crate::underlay::lookup_system_ipv4(host, port).await?;
                let remote = std::net::SocketAddr::new(IpAddr::V4(ip), port);
                let tcp = crate::underlay::connect_tcp(remote, None, wait).await?;
                let (_tls, info) = connect_tls(tcp, host, VerifyMode::Probe, wait).await?;
                Ok::<CertInfo, anyhow::Error>(info)
            }
            .await;
            fallback.map_err(|_| primary_err)
        }
        Err(err) => Err(err),
    }
}

pub fn inspect_cert(der: &[u8]) -> CertInfo {
    let sha = digest::digest(&digest::SHA256, der);
    let sha256 = format_colon_hex(sha.as_ref());
    let md5 = format_colon_hex(&md5_digest(der));
    let (subject, issuer, not_before, not_after) = parse_x509_summary(der)
        .unwrap_or_else(|| ("(unknown)".into(), "(unknown)".into(), String::new(), String::new()));
    CertInfo {
        sha256,
        md5,
        subject,
        issuer,
        not_before,
        not_after,
    }
}

// ---------------------------------------------------------------------------
// Minimal ASN.1 DER X.509 summary parser (Subject, Issuer, Validity)
// ---------------------------------------------------------------------------

fn read_tlv(input: &[u8]) -> Option<(u8, &[u8], &[u8])> {
    if input.len() < 2 {
        return None;
    }
    let tag = input[0];
    let first = input[1];
    let (len, hdr_len) = if (first & 0x80) == 0 {
        (first as usize, 2usize)
    } else {
        let count = (first & 0x7F) as usize;
        if count == 0 || count > 4 || input.len() < 2 + count {
            return None;
        }
        let mut l = 0usize;
        for &b in &input[2..2 + count] {
            l = (l << 8) | (b as usize);
        }
        (l, 2 + count)
    };
    if input.len() < hdr_len + len {
        return None;
    }
    Some((tag, &input[hdr_len..hdr_len + len], &input[hdr_len + len..]))
}

fn parse_x509_summary(der: &[u8]) -> Option<(String, String, String, String)> {
    // Certificate ::= SEQUENCE { tbsCertificate, signatureAlgorithm, signatureValue }
    let (tag, cert_body, _) = read_tlv(der)?;
    if tag != 0x30 {
        return None;
    }
    let (tbs_tag, mut tbs, _) = read_tlv(cert_body)?;
    if tbs_tag != 0x30 {
        return None;
    }
    // Optional [0] version
    let (t0, _, rest0) = read_tlv(tbs)?;
    if t0 == 0xA0 {
        tbs = rest0;
    }
    // serialNumber
    let (_, _, rest) = read_tlv(tbs)?;
    // signature
    let (_, _, rest) = read_tlv(rest)?;
    // issuer
    let (iss_tag, iss_body, rest) = read_tlv(rest)?;
    let issuer = if iss_tag == 0x30 {
        parse_dn(iss_body)
    } else {
        String::new()
    };
    // validity
    let (val_tag, val_body, rest) = read_tlv(rest)?;
    let (not_before, not_after) = if val_tag == 0x30 {
        parse_validity(val_body)
    } else {
        (String::new(), String::new())
    };
    // subject
    let (sub_tag, sub_body, _) = read_tlv(rest)?;
    let subject = if sub_tag == 0x30 {
        parse_dn(sub_body)
    } else {
        String::new()
    };
    Some((subject, issuer, not_before, not_after))
}

fn parse_dn(mut body: &[u8]) -> String {
    let mut parts = Vec::new();
    while let Some((set_tag, mut set_body, rest)) = read_tlv(body) {
        body = rest;
        if set_tag != 0x31 {
            continue;
        }
        while let Some((seq_tag, seq_body, srest)) = read_tlv(set_body) {
            set_body = srest;
            if seq_tag != 0x30 {
                continue;
            }
            if let Some((oid_tag, oid, vrest)) = read_tlv(seq_body) {
                if oid_tag == 0x06 {
                    if let Some((_, val, _)) = read_tlv(vrest) {
                        let label = match oid {
                            [0x55, 0x04, 0x03] => Some("CN"),
                            [0x55, 0x04, 0x0A] => Some("O"),
                            [0x55, 0x04, 0x0B] => Some("OU"),
                            [0x55, 0x04, 0x06] => Some("C"),
                            _ => None,
                        };
                        if let Some(k) = label {
                            let s = String::from_utf8_lossy(val);
                            parts.push(format!("{}={}", k, s));
                        }
                    }
                }
            }
        }
    }
    if parts.is_empty() {
        "(unnamed)".into()
    } else {
        parts.join(", ")
    }
}

fn parse_validity(body: &[u8]) -> (String, String) {
    let first = read_tlv(body);
    let Some((t1, v1, rest)) = first else {
        return (String::new(), String::new());
    };
    let second = read_tlv(rest);
    let nb = format_asn1_time(t1, v1);
    let na = second
        .map(|(t2, v2, _)| format_asn1_time(t2, v2))
        .unwrap_or_default();
    (nb, na)
}

fn format_asn1_time(tag: u8, bytes: &[u8]) -> String {
    let s = String::from_utf8_lossy(bytes);
    if tag == 0x17 && s.len() >= 12 {
        // UTCTime: YYMMDDHHMMSSZ
        let yy: u32 = s[0..2].parse().unwrap_or(0);
        let year = if yy >= 50 { 1900 + yy } else { 2000 + yy };
        format!(
            "{:04}-{}-{} {}:{}:{}Z",
            year,
            &s[2..4],
            &s[4..6],
            &s[6..8],
            &s[8..10],
            &s[10..12]
        )
    } else if tag == 0x18 && s.len() >= 14 {
        // GeneralizedTime: YYYYMMDDHHMMSSZ
        format!(
            "{}-{}-{} {}:{}:{}Z",
            &s[0..4],
            &s[4..6],
            &s[6..8],
            &s[8..10],
            &s[10..12],
            &s[12..14]
        )
    } else {
        s.into_owned()
    }
}

// ---------------------------------------------------------------------------
// RFC 1321 MD5 (for displaying/matching legacy Kerio MD5 cert fingerprints)
// ---------------------------------------------------------------------------

pub fn md5_digest(input: &[u8]) -> [u8; 16] {
    const S: [u32; 64] = [
        7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 5, 9, 14, 20, 5, 9, 14, 20, 5,
        9, 14, 20, 5, 9, 14, 20, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 6, 10,
        15, 21, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21,
    ];
    const K: [u32; 64] = [
        0xd76aa478, 0xe8c7b756, 0x242070db, 0xc1bdceee, 0xf57c0faf, 0x4787c62a, 0xa8304613,
        0xfd469501, 0x698098d8, 0x8b44f7af, 0xffff5bb1, 0x895cd7be, 0x6b901122, 0xfd987193,
        0xa679438e, 0x49b40821, 0xf61e2562, 0xc040b340, 0x265e5a51, 0xe9b6c7aa, 0xd62f105d,
        0x02441453, 0xd8a1e681, 0xe7d3fbc8, 0x21e1cde6, 0xc33707d6, 0xf4d50d87, 0x455a14ed,
        0xa9e3e905, 0xfcefa3f8, 0x676f02d9, 0x8d2a4c8a, 0xfffa3942, 0x8771f681, 0x6d9d6122,
        0xfde5380c, 0xa4beea44, 0x4bdecfa9, 0xf6bb4b60, 0xbebfbc70, 0x289b7ec6, 0xeaa127fa,
        0xd4ef3085, 0x04881d05, 0xd9d4d039, 0xe6db99e5, 0x1fa27cf8, 0xc4ac5665, 0xf4292244,
        0x432aff97, 0xab9423a7, 0xfc93a039, 0x655b59c3, 0x8f0ccc92, 0xffeff47d, 0x85845dd1,
        0x6fa87e4f, 0xfe2ce6e0, 0xa3014314, 0x4e0811a1, 0xf7537e82, 0xbd3af235, 0x2ad7d2bb,
        0xeb86d391,
    ];

    let mut msg = input.to_vec();
    let bit_len = (input.len() as u64).wrapping_mul(8);
    msg.push(0x80);
    while (msg.len() % 64) != 56 {
        msg.push(0);
    }
    msg.extend_from_slice(&bit_len.to_le_bytes());

    let (mut a0, mut b0, mut c0, mut d0) =
        (0x67452301u32, 0xefcdab89u32, 0x98badcfeu32, 0x10325476u32);

    for chunk in msg.chunks_exact(64) {
        let mut m = [0u32; 16];
        for (i, w) in m.iter_mut().enumerate() {
            *w = u32::from_le_bytes([
                chunk[i * 4],
                chunk[i * 4 + 1],
                chunk[i * 4 + 2],
                chunk[i * 4 + 3],
            ]);
        }
        let (mut a, mut b, mut c, mut d) = (a0, b0, c0, d0);
        for i in 0..64 {
            let (f, g) = match i {
                0..=15 => ((b & c) | ((!b) & d), i),
                16..=31 => ((d & b) | ((!d) & c), (5 * i + 1) % 16),
                32..=47 => (b ^ c ^ d, (3 * i + 5) % 16),
                _ => (c ^ (b | (!d)), (7 * i) % 16),
            };
            let tmp = d;
            d = c;
            c = b;
            let sum = a.wrapping_add(f).wrapping_add(K[i]).wrapping_add(m[g]);
            b = b.wrapping_add(sum.rotate_left(S[i]));
            a = tmp;
        }
        a0 = a0.wrapping_add(a);
        b0 = b0.wrapping_add(b);
        c0 = c0.wrapping_add(c);
        d0 = d0.wrapping_add(d);
    }

    let mut out = [0u8; 16];
    out[0..4].copy_from_slice(&a0.to_le_bytes());
    out[4..8].copy_from_slice(&b0.to_le_bytes());
    out[8..12].copy_from_slice(&c0.to_le_bytes());
    out[12..16].copy_from_slice(&d0.to_le_bytes());
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn md5_rfc1321_vectors() {
        assert_eq!(hex::encode(md5_digest(b"")), "d41d8cd98f00b204e9800998ecf8427e");
        assert_eq!(
            hex::encode(md5_digest(b"abc")),
            "900150983cd24fb0d6963f7d28e17f72"
        );
        assert_eq!(
            hex::encode(md5_digest(b"message digest")),
            "f96b697d7cb7938d525a2f31aaf161d0"
        );
    }

    #[test]
    fn normalize_hex_handles_colons_and_case() {
        assert_eq!(normalize_hex("aa:bb:CC 12"), "AABBCC12");
    }
}
