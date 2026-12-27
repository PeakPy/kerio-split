//! Dual-slot AES-128-GCM data-plane cipher and 64-packet replay window.

use crate::protocol::{AES_IV_LEN, AES_KEY_LEN, AES_TAG_LEN, MAGIC, UDP_PKT_DATA};
use anyhow::{bail, ensure, Result};
use ring::aead::{Aad, LessSafeKey, Nonce, UnboundKey, AES_128_GCM};
use ring::rand::{SecureRandom, SystemRandom};

pub const ETHER_TYPE_IPV4: [u8; 2] = [0x08, 0x00];
pub const REKEY_PACKET_THRESHOLD: u32 = 0x0200_0000;
const REPLAY_WINDOW_SIZE: u32 = 64;

/// Matches `vpncore::PacketId`: 64-entry sliding ring window rejecting duplicates,
/// packets older than `last_id - 63`, ID `0`, and IDs `>= u32::MAX - 63`.
#[derive(Debug, Clone)]
pub struct ReplayWindow {
    seen: [bool; 64],
    last_id: u32,
}

impl Default for ReplayWindow {
    fn default() -> Self {
        Self::new()
    }
}

impl ReplayWindow {
    pub fn new() -> Self {
        Self {
            seen: [false; 64],
            last_id: 0,
        }
    }

    pub fn last_id(&self) -> u32 {
        self.last_id
    }

    pub fn check_and_record(&mut self, id: u32) -> bool {
        // Reject near-overflow IDs (`cmn w1, #0x40` -> id >= 0xFFFF_FFC0)
        if id >= u32::MAX - (REPLAY_WINDOW_SIZE - 1) {
            return false;
        }
        // Reject IDs strictly older than the 64-packet window (and ID == 0 when last_id == 0)
        if id.wrapping_add(REPLAY_WINDOW_SIZE) <= self.last_id {
            return false;
        }
        if id == self.last_id {
            return false;
        }
        if id < self.last_id {
            let idx = (id & 0x3F) as usize;
            if self.seen[idx] {
                return false;
            }
            self.seen[idx] = true;
            return true;
        }

        // id > self.last_id: advance window
        let diff = id - self.last_id;
        if diff >= REPLAY_WINDOW_SIZE {
            self.seen = [false; 64];
        } else {
            for step in 1..diff {
                let clear_idx = ((self.last_id + step) & 0x3F) as usize;
                self.seen[clear_idx] = false;
            }
        }
        self.seen[(id & 0x3F) as usize] = true;
        self.last_id = id;
        true
    }
}

struct CipherSlot {
    key: LessSafeKey,
    send_packet_id: u32,
    replay: ReplayWindow,
}

pub struct CipherState {
    slots: [Option<CipherSlot>; 2],
    primary: u8,
    rng: SystemRandom,
}

impl CipherState {
    pub fn new() -> Self {
        Self {
            slots: [None, None],
            primary: 0,
            rng: SystemRandom::new(),
        }
    }

    pub fn random_key(&self) -> Result<[u8; AES_KEY_LEN]> {
        let mut key = [0u8; AES_KEY_LEN];
        self.rng
            .fill(&mut key)
            .map_err(|_| anyhow::anyhow!("CSPRNG failed generating AES key"))?;
        Ok(key)
    }

    pub fn configure_slot(
        &mut self,
        slot: u8,
        raw_key: &[u8; AES_KEY_LEN],
        make_primary: bool,
    ) -> Result<()> {
        ensure!(slot <= 1, "invalid cipher slot {}", slot);
        let unbound = UnboundKey::new(&AES_128_GCM, raw_key)
            .map_err(|_| anyhow::anyhow!("invalid AES-128-GCM key"))?;
        self.slots[slot as usize] = Some(CipherSlot {
            key: LessSafeKey::new(unbound),
            send_packet_id: 0,
            replay: ReplayWindow::new(),
        });
        if make_primary {
            self.primary = slot;
        }
        Ok(())
    }

    pub fn set_primary(&mut self, slot: u8) -> Result<()> {
        ensure!(slot <= 1, "invalid cipher slot {}", slot);
        ensure!(
            self.slots[slot as usize].is_some(),
            "cannot promote unconfigured cipher slot {}",
            slot
        );
        self.primary = slot;
        Ok(())
    }

    #[allow(dead_code)]
    pub fn primary_slot(&self) -> u8 {
        self.primary
    }

    pub fn next_slot(&self) -> u8 {
        self.primary ^ 1
    }

    pub fn needs_rekey(&self) -> bool {
        if let Some(s) = &self.slots[self.primary as usize] {
            s.send_packet_id > REKEY_PACKET_THRESHOLD
                || s.replay.last_id() > REKEY_PACKET_THRESHOLD
        } else {
            false
        }
    }

    /// Encrypts a raw IPv4 packet into a complete Kerio UDP DATA datagram:
    /// `[0x4B, 0x00, 0x00, slot, iv(12), tag(16), ciphertext]`.
    pub fn encode_udp_data(&mut self, ipv4_packet: &[u8], proto_version: u8) -> Result<Vec<u8>> {
        let slot_idx = self.primary;
        let slot = self.slots[slot_idx as usize]
            .as_mut()
            .ok_or_else(|| anyhow::anyhow!("primary cipher slot {} not configured", slot_idx))?;

        let mut iv = [0u8; AES_IV_LEN];
        self.rng
            .fill(&mut iv)
            .map_err(|_| anyhow::anyhow!("CSPRNG failed generating AES-GCM IV"))?;

        // Plaintext = [0x08, 0x00] + IPv4 + [u32be packet_id if proto >= 2]
        let extra_id = if proto_version >= 2 { 4 } else { 0 };
        let pt_len = 2 + ipv4_packet.len() + extra_id;

        // Allocate full UDP datagram buffer: 4B UDP header + 12B IV + 16B Tag + pt_len
        let mut out = Vec::with_capacity(4 + AES_IV_LEN + AES_TAG_LEN + pt_len);
        out.push(MAGIC);
        out.push(0x00);
        out.push(UDP_PKT_DATA);
        out.push(slot_idx);
        out.extend_from_slice(&iv);
        out.extend_from_slice(&[0u8; AES_TAG_LEN]); // placeholder for tag at [16..32]
        out.extend_from_slice(&ETHER_TYPE_IPV4);
        out.extend_from_slice(ipv4_packet);
        if proto_version >= 2 {
            slot.send_packet_id = slot.send_packet_id.wrapping_add(1);
            if slot.send_packet_id == 0 {
                slot.send_packet_id = 1;
            }
            out.extend_from_slice(&slot.send_packet_id.to_be_bytes());
        }

        let nonce = Nonce::assume_unique_for_key(iv);
        let tag = slot
            .key
            .seal_in_place_separate_tag(nonce, Aad::empty(), &mut out[4 + AES_IV_LEN + AES_TAG_LEN..])
            .map_err(|_| anyhow::anyhow!("AES-128-GCM encryption failed"))?;
        out[4 + AES_IV_LEN..4 + AES_IV_LEN + AES_TAG_LEN].copy_from_slice(tag.as_ref());
        Ok(out)
    }

    /// Decrypts a UDP DATA payload (starting AFTER the 4-byte UDP header) and returns the raw IPv4 packet.
    /// Returns `Ok(None)` if the packet is a replay duplicate, non-IPv4, or an ICMP redirect.
    pub fn decode_udp_data(
        &mut self,
        slot_idx: u8,
        encrypted: &[u8],
        proto_version: u8,
    ) -> Result<Option<Vec<u8>>> {
        ensure!(slot_idx <= 1, "invalid cipher slot {}", slot_idx);
        let min_len = AES_IV_LEN + AES_TAG_LEN + 2 + if proto_version >= 2 { 4 } else { 0 };
        ensure!(
            encrypted.len() >= min_len,
            "UDP DATA payload too short ({} < {})",
            encrypted.len(),
            min_len
        );

        let slot = self.slots[slot_idx as usize]
            .as_mut()
            .ok_or_else(|| anyhow::anyhow!("cipher slot {} not configured", slot_idx))?;

        let mut iv = [0u8; AES_IV_LEN];
        iv.copy_from_slice(&encrypted[..AES_IV_LEN]);
        let tag = &encrypted[AES_IV_LEN..AES_IV_LEN + AES_TAG_LEN];
        let ct = &encrypted[AES_IV_LEN + AES_TAG_LEN..];

        // ring::aead::open_in_place expects ciphertext || tag
        let mut work = Vec::with_capacity(ct.len() + AES_TAG_LEN);
        work.extend_from_slice(ct);
        work.extend_from_slice(tag);

        let nonce = Nonce::assume_unique_for_key(iv);
        let plain = slot
            .key
            .open_in_place(nonce, Aad::empty(), &mut work)
            .map_err(|_| anyhow::anyhow!("AES-128-GCM authentication failed"))?;

        let mut body_len = plain.len();
        if proto_version >= 2 {
            if body_len < 6 {
                bail!("decrypted payload too short for PacketId");
            }
            let pid = u32::from_be_bytes([
                plain[body_len - 4],
                plain[body_len - 3],
                plain[body_len - 2],
                plain[body_len - 1],
            ]);
            if !slot.replay.check_and_record(pid) {
                return Ok(None);
            }
            body_len -= 4;
        }

        if body_len < 22 || plain[0..2] != ETHER_TYPE_IPV4 {
            return Ok(None);
        }
        let ipv4 = &plain[2..body_len];
        if is_icmp_redirect(ipv4) {
            return Ok(None);
        }
        Ok(Some(ipv4.to_vec()))
    }
}

/// Drops IPv4 ICMP Redirect (protocol 1, ICMP type 5), matching official client behavior.
pub fn is_icmp_redirect(ipv4: &[u8]) -> bool {
    if ipv4.len() < 20 {
        return false;
    }
    if (ipv4[0] >> 4) != 4 {
        return false;
    }
    let ihl = ((ipv4[0] & 0x0F) as usize) * 4;
    if ihl < 20 || ipv4.len() <= ihl {
        return false;
    }
    ipv4[9] == 1 && ipv4[ihl] == 5
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample_ipv4_udp_packet() -> Vec<u8> {
        let mut pkt = vec![0u8; 28];
        pkt[0] = 0x45; // IPv4, IHL=5
        pkt[2..4].copy_from_slice(&28u16.to_be_bytes());
        pkt[8] = 64; // TTL
        pkt[9] = 17; // UDP
        pkt[12..16].copy_from_slice(&[10, 0, 0, 2]);
        pkt[16..20].copy_from_slice(&[10, 0, 0, 1]);
        pkt
    }

    #[test]
    fn aes_gcm_roundtrip_and_wire_layout() {
        let mut tx = CipherState::new();
        let mut rx = CipherState::new();
        let key = tx.random_key().unwrap();
        tx.configure_slot(0, &key, true).unwrap();
        rx.configure_slot(0, &key, true).unwrap();

        let ip = sample_ipv4_udp_packet();
        let wire = tx.encode_udp_data(&ip, 4).unwrap();
        assert_eq!(wire[0], MAGIC);
        assert_eq!(wire[1], 0x00);
        assert_eq!(wire[2], UDP_PKT_DATA);
        assert_eq!(wire[3], 0x00);
        // 4 (hdr) + 12 (iv) + 16 (tag) + 2 (ethertype) + 28 (ip) + 4 (packet_id) = 66
        assert_eq!(wire.len(), 66);

        let decoded = rx.decode_udp_data(wire[3], &wire[4..], 4).unwrap().unwrap();
        assert_eq!(decoded, ip);

        // Replay of exact same datagram must be dropped
        assert_eq!(rx.decode_udp_data(wire[3], &wire[4..], 4).unwrap(), None);
    }

    #[test]
    fn dual_slot_key_rotation_allows_in_flight_packets() {
        let mut a = CipherState::new();
        let mut b = CipherState::new();
        let k0 = a.random_key().unwrap();
        a.configure_slot(0, &k0, true).unwrap();
        b.configure_slot(0, &k0, true).unwrap();

        let ip = sample_ipv4_udp_packet();
        let old_pkt = a.encode_udp_data(&ip, 4).unwrap();

        // Install new key on slot 1 as secondary on both sides, then promote on A
        let k1 = a.random_key().unwrap();
        a.configure_slot(1, &k1, false).unwrap();
        b.configure_slot(1, &k1, false).unwrap();
        a.set_primary(1).unwrap();

        let new_pkt = a.encode_udp_data(&ip, 4).unwrap();
        assert_eq!(old_pkt[3], 0);
        assert_eq!(new_pkt[3], 1);

        // B can decrypt both new (slot 1) and delayed old (slot 0) packets seamlessly
        assert_eq!(
            b.decode_udp_data(new_pkt[3], &new_pkt[4..], 4)
                .unwrap()
                .unwrap(),
            ip
        );
        assert_eq!(
            b.decode_udp_data(old_pkt[3], &old_pkt[4..], 4)
                .unwrap()
                .unwrap(),
            ip
        );
    }

    #[test]
    fn replay_window_handles_out_of_order_and_rejects_old() {
        let mut rw = ReplayWindow::new();
        assert!(!rw.check_and_record(0));
        assert!(rw.check_and_record(1));
        assert!(!rw.check_and_record(1));
        assert!(rw.check_and_record(10));
        assert!(rw.check_and_record(5));
        assert!(!rw.check_and_record(5));
        assert!(rw.check_and_record(100));
        assert!(!rw.check_and_record(36)); // 36 + 64 == 100 -> too old
        assert!(rw.check_and_record(37)); // within 64 window
        assert!(!rw.check_and_record(u32::MAX - 10)); // near overflow rejected
    }

    #[test]
    fn drops_icmp_redirect() {
        let mut pkt = vec![0u8; 28];
        pkt[0] = 0x45;
        pkt[9] = 1; // ICMP
        pkt[20] = 5; // Redirect
        assert!(is_icmp_redirect(&pkt));
        pkt[20] = 8; // Echo request
        assert!(!is_icmp_redirect(&pkt));
    }
}
