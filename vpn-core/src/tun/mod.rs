//! Cross-platform Layer-3 TUN abstraction (macOS utun, Linux /dev/net/tun, Windows Wintun).

use anyhow::Result;
use std::net::Ipv4Addr;

#[cfg(target_os = "macos")]
mod macos;
#[cfg(target_os = "linux")]
mod linux;
#[cfg(target_os = "windows")]
mod windows;

pub const DEFAULT_MTU: u16 = 1400;

pub struct TunDevice {
    #[cfg(target_os = "macos")]
    inner: macos::MacOsTun,
    #[cfg(target_os = "linux")]
    inner: linux::LinuxTun,
    #[cfg(target_os = "windows")]
    inner: windows::WindowsTun,
}

impl TunDevice {
    pub fn open(local_ip: Ipv4Addr, netmask: Ipv4Addr, gateway: Ipv4Addr, mtu: u16) -> Result<Self> {
        #[cfg(target_os = "macos")]
        {
            Ok(Self {
                inner: macos::MacOsTun::open(local_ip, netmask, gateway, mtu)?,
            })
        }
        #[cfg(target_os = "linux")]
        {
            Ok(Self {
                inner: linux::LinuxTun::open(local_ip, netmask, gateway, mtu)?,
            })
        }
        #[cfg(target_os = "windows")]
        {
            Ok(Self {
                inner: windows::WindowsTun::open(local_ip, netmask, gateway, mtu)?,
            })
        }
    }

    pub fn name(&self) -> &str {
        self.inner.name()
    }

    /// Reads one raw IPv4 packet (skips IPv6 or non-IPv4 frames).
    pub async fn read_ipv4(&self, buf: &mut [u8]) -> Result<usize> {
        self.inner.read_ipv4(buf).await
    }

    /// Writes one raw IPv4 packet to the virtual interface.
    pub async fn write_ipv4(&self, pkt: &[u8]) -> Result<()> {
        self.inner.write_ipv4(pkt).await
    }

    /// Optionally adds split routes (used in standalone CLI mode; macOS app uses split-tunnel.sh).
    pub fn add_route(&self, cidr: &str, gateway: Ipv4Addr) -> Result<()> {
        self.inner.add_route(cidr, gateway)
    }

    pub fn del_route(&self, cidr: &str) {
        self.inner.del_route(cidr)
    }
}
