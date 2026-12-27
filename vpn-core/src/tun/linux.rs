//! Native Linux `/dev/net/tun` (IFF_TUN | IFF_NO_PI) implementation.

use anyhow::{bail, Context, Result};
use std::ffi::CStr;
use std::io;
use std::net::Ipv4Addr;
use std::os::unix::io::{AsRawFd, RawFd};
use std::process::Command;
use tokio::io::unix::AsyncFd;

const TUNSETIFF: libc::c_ulong = 0x4004_54ca;
const IFF_TUN: libc::c_short = 0x0001;
const IFF_NO_PI: libc::c_short = 0x1000;

#[repr(C)]
struct IfReq {
    ifr_name: [u8; libc::IFNAMSIZ],
    ifr_flags: libc::c_short,
    _pad: [u8; 22],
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

pub struct LinuxTun {
    fd: AsyncFd<OwnedFd>,
    name: String,
}

impl LinuxTun {
    pub fn open(local_ip: Ipv4Addr, netmask: Ipv4Addr, _gateway: Ipv4Addr, mtu: u16) -> Result<Self> {
        let path = b"/dev/net/tun\0";
        let raw = unsafe { libc::open(path.as_ptr() as *const libc::c_char, libc::O_RDWR) };
        if raw < 0 {
            return Err(io::Error::last_os_error())
                .context("open(/dev/net/tun) failed (need root / CAP_NET_ADMIN)");
        }
        let owned = OwnedFd(raw);

        let mut ifr = IfReq {
            ifr_name: [0u8; libc::IFNAMSIZ],
            ifr_flags: IFF_TUN | IFF_NO_PI,
            _pad: [0u8; 22],
        };
        let pattern = b"kerio%d";
        ifr.ifr_name[..pattern.len()].copy_from_slice(pattern);

        let rc = unsafe { libc::ioctl(owned.0, TUNSETIFF, &mut ifr) };
        if rc < 0 {
            return Err(io::Error::last_os_error()).context("ioctl(TUNSETIFF) failed");
        }
        let name = CStr::from_bytes_until_nul(&ifr.ifr_name)
            .map(|c| c.to_string_lossy().into_owned())
            .unwrap_or_else(|_| "kerio0".into());

        let flags = unsafe { libc::fcntl(owned.0, libc::F_GETFL, 0) };
        if flags < 0 {
            return Err(io::Error::last_os_error()).context("fcntl(F_GETFL) failed");
        }
        if unsafe { libc::fcntl(owned.0, libc::F_SETFL, flags | libc::O_NONBLOCK) } < 0 {
            return Err(io::Error::last_os_error()).context("fcntl(F_SETFL, O_NONBLOCK) failed");
        }

        let prefix = u32::from(netmask).count_ones();
        let addr_cidr = format!("{}/{}", local_ip, prefix);
        let st1 = Command::new("ip")
            .args(["addr", "replace", &addr_cidr, "dev", &name])
            .status()
            .context("failed to run `ip addr replace`")?;
        if !st1.success() {
            bail!("`ip addr replace {} dev {}` failed", addr_cidr, name);
        }
        let st2 = Command::new("ip")
            .args(["link", "set", "dev", &name, "mtu", &mtu.to_string(), "up"])
            .status()
            .context("failed to run `ip link set up`")?;
        if !st2.success() {
            bail!("`ip link set dev {} up` failed", name);
        }

        // SAFETY: `owned` is a newly opened, exclusively owned non-blocking /dev/net/tun fd.
        let fd = unsafe { AsyncFd::register(owned) }.context("AsyncFd::register failed")?;
        Ok(Self { fd, name })
    }

    pub fn name(&self) -> &str {
        &self.name
    }

    pub async fn read_ipv4(&self, buf: &mut [u8]) -> Result<usize> {
        loop {
            let mut guard = self.fd.readable().await?;
            match guard.try_io(|inner| {
                let n = unsafe {
                    libc::read(
                        inner.as_raw_fd(),
                        buf.as_mut_ptr() as *mut libc::c_void,
                        buf.len(),
                    )
                };
                if n < 0 {
                    Err(io::Error::last_os_error())
                } else {
                    Ok(n as usize)
                }
            }) {
                Ok(Ok(n)) => {
                    if n >= 20 && (buf[0] >> 4) == 4 {
                        return Ok(n);
                    }
                }
                Ok(Err(e)) => return Err(e).context("tun read failed"),
                Err(_would_block) => continue,
            }
        }
    }

    pub async fn write_ipv4(&self, pkt: &[u8]) -> Result<()> {
        if pkt.len() < 20 || (pkt[0] >> 4) != 4 {
            return Ok(());
        }
        loop {
            let mut guard = self.fd.writable().await?;
            match guard.try_io(|inner| {
                let n = unsafe {
                    libc::write(
                        inner.as_raw_fd(),
                        pkt.as_ptr() as *const libc::c_void,
                        pkt.len(),
                    )
                };
                if n < 0 {
                    Err(io::Error::last_os_error())
                } else {
                    Ok(n as usize)
                }
            }) {
                Ok(Ok(_)) => return Ok(()),
                Ok(Err(e)) => return Err(e).context("tun write failed"),
                Err(_would_block) => continue,
            }
        }
    }

    pub fn add_route(&self, cidr: &str, _gateway: Ipv4Addr) -> Result<()> {
        let dest = if cidr.contains('/') {
            cidr.to_string()
        } else {
            format!("{}/32", cidr)
        };
        let status = Command::new("ip")
            .args(["route", "replace", &dest, "dev", &self.name])
            .status()
            .context("failed to run `ip route replace`")?;
        if !status.success() {
            bail!("`ip route replace {} dev {}` failed", dest, self.name);
        }
        Ok(())
    }

    pub fn del_route(&self, cidr: &str) {
        let dest = if cidr.contains('/') {
            cidr.to_string()
        } else {
            format!("{}/32", cidr)
        };
        let _ = Command::new("ip")
            .args(["route", "del", &dest, "dev", &self.name])
            .output();
    }
}
