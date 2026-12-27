//! Native macOS `utun` kernel control socket implementation.

use anyhow::{anyhow, bail, Context, Result};
use std::ffi::CStr;
use std::io;
use std::net::Ipv4Addr;
use std::os::unix::io::{AsRawFd, RawFd};
use std::process::Command;
use tokio::io::unix::AsyncFd;

const PF_SYSTEM: libc::c_int = 32;
const SYSPROTO_CONTROL: libc::c_int = 2;
const AF_SYS_CONTROL: u16 = 2;
const UTUN_OPT_IFNAME: libc::c_int = 2;
// _IOWR('N', 3, struct ctl_info) where sizeof(struct ctl_info) == 100 (0x64)
const CTLIOCGINFO: libc::c_ulong = 0xc064_4e03;
const UTUN_CONTROL_NAME: &[u8] = b"com.apple.net.utun_control\0";
const AF_INET_HDR: [u8; 4] = [0x00, 0x00, 0x00, libc::AF_INET as u8];

#[repr(C)]
struct CtlInfo {
    ctl_id: u32,
    ctl_name: [u8; 96],
}

#[repr(C)]
struct SockaddrCtl {
    sc_len: u8,
    sc_family: u8,
    ss_sysaddr: u16,
    sc_id: u32,
    sc_unit: u32,
    sc_reserved: [u32; 5],
}

struct OwnedFd(RawFd);

impl AsRawFd for OwnedFd {
    fn as_raw_fd(&self) -> RawFd {
        self.0
    }
}

impl Drop for OwnedFd {
    fn drop(&mut self) {
        if self.0 >= 0 {
            unsafe {
                libc::close(self.0);
            }
        }
    }
}

pub struct MacOsTun {
    fd: AsyncFd<OwnedFd>,
    name: String,
}

impl MacOsTun {
    pub fn open(local_ip: Ipv4Addr, netmask: Ipv4Addr, gateway: Ipv4Addr, mtu: u16) -> Result<Self> {
        let raw = unsafe { libc::socket(PF_SYSTEM, libc::SOCK_DGRAM, SYSPROTO_CONTROL) };
        if raw < 0 {
            return Err(io::Error::last_os_error())
                .context("socket(PF_SYSTEM, SOCK_DGRAM, SYSPROTO_CONTROL) failed (need root)");
        }
        let owned = OwnedFd(raw);

        let mut info = CtlInfo {
            ctl_id: 0,
            ctl_name: [0u8; 96],
        };
        info.ctl_name[..UTUN_CONTROL_NAME.len()].copy_from_slice(UTUN_CONTROL_NAME);

        let rc = unsafe { libc::ioctl(owned.0, CTLIOCGINFO, &mut info) };
        if rc < 0 {
            return Err(io::Error::last_os_error()).context("ioctl(CTLIOCGINFO) failed");
        }

        let addr = SockaddrCtl {
            sc_len: std::mem::size_of::<SockaddrCtl>() as u8,
            sc_family: libc::AF_SYSTEM as u8,
            ss_sysaddr: AF_SYS_CONTROL,
            sc_id: info.ctl_id,
            sc_unit: 0, // kernel picks next available utunN
            sc_reserved: [0; 5],
        };

        let rc = unsafe {
            libc::connect(
                owned.0,
                &addr as *const SockaddrCtl as *const libc::sockaddr,
                std::mem::size_of::<SockaddrCtl>() as libc::socklen_t,
            )
        };
        if rc < 0 {
            return Err(io::Error::last_os_error())
                .context("connect(utun_control) failed (need root privileges)");
        }

        let mut name_buf = [0u8; 64];
        let mut name_len = name_buf.len() as libc::socklen_t;
        let rc = unsafe {
            libc::getsockopt(
                owned.0,
                SYSPROTO_CONTROL,
                UTUN_OPT_IFNAME,
                name_buf.as_mut_ptr() as *mut libc::c_void,
                &mut name_len,
            )
        };
        if rc < 0 {
            return Err(io::Error::last_os_error()).context("getsockopt(UTUN_OPT_IFNAME) failed");
        }
        let name = CStr::from_bytes_until_nul(&name_buf)
            .map_err(|_| anyhow!("invalid utun ifname"))?
            .to_string_lossy()
            .into_owned();

        // Set non-blocking for tokio AsyncFd
        let flags = unsafe { libc::fcntl(owned.0, libc::F_GETFL, 0) };
        if flags < 0 {
            return Err(io::Error::last_os_error()).context("fcntl(F_GETFL) failed");
        }
        if unsafe { libc::fcntl(owned.0, libc::F_SETFL, flags | libc::O_NONBLOCK) } < 0 {
            return Err(io::Error::last_os_error()).context("fcntl(F_SETFL, O_NONBLOCK) failed");
        }

        // Configure IPv4 address + netmask + MTU (no 0/1 hijack!)
        let status = Command::new("/sbin/ifconfig")
            .args([
                &name,
                "inet",
                &local_ip.to_string(),
                &gateway.to_string(),
                "netmask",
                &netmask.to_string(),
                "mtu",
                &mtu.to_string(),
                "up",
            ])
            .status()
            .context("failed to execute /sbin/ifconfig")?;
        if !status.success() {
            bail!("/sbin/ifconfig failed bringing up {}", name);
        }

        // Route the VPN subnet itself through this utun so gateway/DNS on subnet work immediately.
        let prefix = u32::from(netmask).count_ones();
        let net = Ipv4Addr::from(u32::from(local_ip) & u32::from(netmask));
        let subnet_cidr = format!("{}/{}", net, prefix);
        let _ = Command::new("/sbin/route")
            .args(["-n", "delete", "-net", &subnet_cidr])
            .output();
        let _ = Command::new("/sbin/route")
            .args(["-n", "add", "-net", &subnet_cidr, "-interface", &name])
            .output();

        // SAFETY: `owned` is a newly created, exclusively owned non-blocking utun fd.
        let fd = unsafe { AsyncFd::register(owned) }.context("AsyncFd::register failed")?;
        Ok(Self { fd, name })
    }

    pub fn name(&self) -> &str {
        &self.name
    }

    pub async fn read_ipv4(&self, buf: &mut [u8]) -> Result<usize> {
        let mut frame = vec![0u8; buf.len() + 4];
        loop {
            let mut guard = self.fd.readable().await?;
            match guard.try_io(|inner| {
                let n = unsafe {
                    libc::read(
                        inner.as_raw_fd(),
                        frame.as_mut_ptr() as *mut libc::c_void,
                        frame.len(),
                    )
                };
                if n < 0 {
                    Err(io::Error::last_os_error())
                } else {
                    Ok(n as usize)
                }
            }) {
                Ok(Ok(n)) => {
                    if n <= 4 {
                        continue;
                    }
                    // macOS utun prepends 4-byte AF header (network byte order)
                    if frame[0..4] != AF_INET_HDR {
                        continue;
                    }
                    let ip_len = n - 4;
                    if ip_len < 20 || (frame[4] >> 4) != 4 {
                        continue;
                    }
                    buf[..ip_len].copy_from_slice(&frame[4..n]);
                    return Ok(ip_len);
                }
                Ok(Err(e)) => return Err(e).context("utun read failed"),
                Err(_would_block) => continue,
            }
        }
    }

    pub async fn write_ipv4(&self, pkt: &[u8]) -> Result<()> {
        if pkt.len() < 20 || (pkt[0] >> 4) != 4 {
            return Ok(());
        }
        let mut frame = Vec::with_capacity(4 + pkt.len());
        frame.extend_from_slice(&AF_INET_HDR);
        frame.extend_from_slice(pkt);

        loop {
            let mut guard = self.fd.writable().await?;
            match guard.try_io(|inner| {
                let n = unsafe {
                    libc::write(
                        inner.as_raw_fd(),
                        frame.as_ptr() as *const libc::c_void,
                        frame.len(),
                    )
                };
                if n < 0 {
                    Err(io::Error::last_os_error())
                } else {
                    Ok(n as usize)
                }
            }) {
                Ok(Ok(_)) => return Ok(()),
                Ok(Err(e)) if e.raw_os_error() == Some(libc::ENOBUFS) => return Ok(()),
                Ok(Err(e)) => return Err(e).context("utun write failed"),
                Err(_would_block) => continue,
            }
        }
    }

    pub fn add_route(&self, cidr: &str, gateway: Ipv4Addr) -> Result<()> {
        let is_net = cidr.contains('/');
        let kind = if is_net { "-net" } else { "-host" };
        let _ = Command::new("/sbin/route")
            .args(["-n", "delete", kind, cidr])
            .output();
        let ok = Command::new("/sbin/route")
            .args(["-n", "add", kind, cidr, &gateway.to_string()])
            .status()
            .map(|s| s.success())
            .unwrap_or(false);
        if !ok {
            let status = Command::new("/sbin/route")
                .args(["-n", "add", kind, cidr, "-interface", &self.name])
                .status()
                .context("failed to execute /sbin/route")?;
            if !status.success() {
                bail!("failed to add route {} via {}", cidr, self.name);
            }
        }
        Ok(())
    }

    pub fn del_route(&self, cidr: &str) {
        let kind = if cidr.contains('/') { "-net" } else { "-host" };
        let _ = Command::new("/sbin/route")
            .args(["-n", "delete", kind, cidr])
            .output();
    }
}
