# Kerio Control VPN Wire Protocol Specification (Clean-Room Interoperability)

This document describes the wire protocol implemented by `keriosplit-vpn` (`vpn-core/`) to establish native VPN tunnels to Kerio Control appliances without requiring the official closed-source Kerio Control VPN Client.

## Overview

Kerio Control VPN uses a dual-channel architecture on **TCP and UDP port 4090** (configurable):

1. **Control Channel (TCP/TLS):** Handles server certificate verification (fingerprint pinning), protocol version negotiation (v1–v4), username/password authentication (with optional 2FA/TOTP redirect flag), IP/DNS/secret assignment, route announcements, keepalives, and symmetric key rotation.
2. **Data Channel (UDP):** Encapsulates IPv4 packets inside a minimal Ethernet-type prefix (`0x0800`) encrypted with **AES-128-GCM** (Kerio Control 9.2.8+), with dual-slot zero-downtime rekeying and a 64-packet sliding-window replay guard.

---

## 1. Control Channel Framing (TCP over TLS)

Every control message sent over the TLS stream uses a 4-byte header:

```text
+--------+--------------------+----------+----------------------+
| 0x4B   | total_len (u16 LE) | msg_type | payload (len - 4 B)  |
+--------+--------------------+----------+----------------------+
  1 byte        2 bytes          1 byte       variable (>= 1 B)
```

- Magic byte: `0x4B` (`'K'`)
- `total_len`: unsigned 16-bit **little-endian** total message size including the 4-byte header. Valid range: `5 ..= 64000` (`0x0005 ..= 0xFA00`).
- `msg_type`: 1-byte message opcode.

### Message Opcodes

| Opcode | Name | Direction | Payload |
| --- | --- | --- | --- |
| `0x01` | `USER` | C → S | Null-terminated UTF-8 username (`username\0`) |
| `0x02` | `PASS` | C → S | Null-terminated UTF-8 password (`password\0`) |
| `0x03` | `OK` | S → C | Optional TLV flags `{u8 type, u16be len, bytes[len]}*` + trailing `0x00` byte |
| `0x04` | `ERR` | S → C | 1-byte error code (e.g. `0xE2` duplicate session, `0x9A`/`0x9B` config/cipher error) |
| `0x05` | `Q_IPCONFIG` | C → S | Initial cipher config + client metadata (V1 for proto ≤ 2, V2 for proto ≥ 3) |
| `0x06` | `R_IPCONFIG` | S → C | Assigned IP/mask/DNS/WINS/flags + 128-byte UDP connect secret (V1/V2/V3) |
| `0x07` | `SECRET_RECEIVED` | S → C | Confirms server received the client's UDP `CONNECT` secret |
| `0x08` | `Q_KEYCHANGE` | C → S | New cipher slot & AES-128-GCM key for key rotation |
| `0x09` | `R_KEYCHANGE` | S → C | Confirms server installed new key; client promotes slot to primary |
| `0x0A` | `Q_KEEPALIVE` | C → S | 1 byte `0x00` (sent every 60 s) |
| `0x0B` | `R_KEEPALIVE` | S → C | 1 byte `0x00` (resets 120 s TCP timeout) |
| `0x0C` | `Q_ROUTES` | C → S | 1 byte `0x00` (requests route push) |
| `0x13` | `ROUTES` | S → C | `u8 flags`, `u8 count`, `count × {u32be network, u32be netmask}` |
| `0x16` | `VERSION` | C ↔ S | 1-byte protocol version (`1..=4`; client advertises `4`) |

---

## 2. Handshake Sequence

1. **TCP + TLS:** Connect to `host:port` (default `4090`). Perform TLS handshake and verify the leaf X.509 certificate against the pinned **SHA-256** (or legacy MD5) fingerprint **before sending any credentials**.
2. **Version Negotiation:**
   - Client sends `VERSION (0x16)` with payload `[0x04]`.
   - Server replies `VERSION (0x16)` with negotiated `proto_version` (`1..=4`).
3. **Authentication:**
   - Client sends `USER (0x01)` with `username\0`. Expect `OK (0x03)`.
   - Client sends `PASS (0x02)` with `password\0`. Expect `OK (0x03)` (or `ERR (0x04)` on bad credentials).
   - If the `OK` reply to `PASS` contains TLV flag `type = 1`, its UTF-8 value is the 2FA/TOTP verification URL.
4. **Cipher & IP Configuration (`Q_IPCONFIG` → `R_IPCONFIG`):**
   - Client generates a random 16-byte AES-128 key for slot `0`.
   - AES config blob (19 bytes): `[0x10 (keyLen=16), 0x0C (ivLen=12), 0x10 (tagLen=16), key[16]]`.
   - **`Q_IPCONFIG` V1 (`proto <= 2`, 23-byte payload):**
     - `[0..2]` `cep` (`u16be`, default `3600` seconds)
     - `[2]` `cipher_type` (`0x01` = AES-128-GCM)
     - `[3]` `cipher_slot` (`0x00`)
     - `[4..23]` 19-byte AES config blob
   - **`Q_IPCONFIG` V2 (`proto >= 3`, 160-byte payload):**
     - `[0..4]` same as V1 (`cep`, `cipher_type`, `cipher_slot`)
     - `[4..7]` client version `major`, `minor`, `patch` (`u8` each)
     - `[7..9]` client build (`u16be`)
     - `[9..13]` OS code (`u32be`: `3` = macOS, `2` = Linux, `1` = Windows)
     - `[13..141]` 128-byte null-terminated zero-padded OS description string
     - `[141..160]` 19-byte AES config blob
   - **`R_IPCONFIG` (`0x06`):**
     - Common header `[0..18]`: `local_ip[4]`, `netmask[4]`, `cep (u16be)`, `dns1[4]`, `dns2[4]`.
       - Note: if `dns1`, `dns2`, `wins1`, or `wins2` equals `127.0.0.1`, it maps to `(local_ip & netmask) | 0.0.0.1`.
     - **V1 (`proto <= 2`, 146 bytes):** `[18..146]` `secret[128]`.
     - **V2 (`proto == 3`, 410 bytes):** `[18..274]` `dns_suffix[256]`, `[274..278]` `wins1[4]`, `[278..282]` `wins2[4]`, `[282..410]` `secret[128]`.
     - **V3 (`proto >= 4`, 411 bytes):** same as V2 plus `[282]` `flags (u8)` and `[283..411]` `secret[128]`.
5. **UDP Tunnel Establishment:**
   - Client binds a UDP socket and sends the 133-byte UDP `CONNECT` packet containing `secret[128]` to `server_ip:port` every **3 seconds** until the server sends TCP `SECRET_RECEIVED (0x07)` (or `ERR 0xE2` on duplicate session).
6. **Steady State:**
   - Server pushes `ROUTES (0x13)` announcements:
     - `flags` bit `0x01`: start route sync; bit `0x02`: end route sync; bit `0x04`: safe LAN; bit `0x08`: default-route flag (full tunnel requested by server).
     - `keriosplit-vpn` records server routes in its state JSON without installing full-tunnel hijack routes (`0/1`, `128.0/1`).
   - TCP keepalive: send `Q_KEEPALIVE (0x0A)` every **60 s**; disconnect if no TCP message received for **120 s**.
   - Key rotation: every `cep / 2` seconds (or when `send_packet_id > 0x0200_0000`), generate a new 16-byte key in the alternate slot (`slot ^ 1`), install it as secondary (able to decrypt immediately), and send `Q_KEYCHANGE (0x08)` with payload `[0x01, next_slot, 0x10, 0x0C, 0x10, new_key[16]]`. When `R_KEYCHANGE (0x09)` arrives, promote `next_slot` to primary for outbound encryption.

---

## 3. Data Channel Format (UDP)

Every UDP datagram begins with a 3-byte prefix:

- Byte `0`: `0x4B` (`'K'`)
- Byte `1`: `0x00`
- Byte `2`: packet type (`0x00` = DATA, `0x01` = CONNECT, `0x02` = KEEPALIVE)

### `CONNECT` (`type = 0x01`, 133 bytes)
```text
4B 00 01 00 00 | secret[128]
```

### `KEEPALIVE` (`type = 0x02`, 5 bytes)
```text
4B 00 02 00 00
```
Sent every **5 seconds** if no outbound UDP data packet was sent. If no inbound UDP data or keepalive arrives for **33 seconds**, the data tunnel is considered stale.

### `DATA` (`type = 0x00`)
```text
+------+------+------+------+----------+-----------+-------------------+
| 0x4B | 0x00 | 0x00 | slot | IV (12B) | Tag (16B) | Ciphertext        |
+------+------+------+------+----------+-----------+-------------------+
```

- `slot`: `0x00` or `0x01` (selects active cipher key slot).
- Cipher: **AES-128-GCM** with 12-byte random IV/nonce, 16-byte tag, and **empty AAD**.
- Plaintext layout:
  ```text
  +-------------+-----------------------+-----------------------------+
  | 0x08  0x00  | Raw IPv4 Packet       | PacketId (u32 BE, proto>=2) |
  +-------------+-----------------------+-----------------------------+
  ```
- `0x08 0x00` is the Ethernet II EtherType for IPv4 (MAC addresses are omitted on the wire).
- `PacketId`: monotonic 32-bit big-endian counter starting at `1` per cipher slot; verified on receive against a 64-packet sliding replay window (packets with ID `0` or `>= 0xFFFF_FFC0` or duplicate/too-old IDs are dropped).
- ICMP Redirect packets (IPv4 protocol 1, ICMP type 5) are dropped in both directions.
