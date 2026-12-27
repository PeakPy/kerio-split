//! Windows Wintun TUN implementation (dynamically loads `wintun.dll` via Win32 LoadLibraryW).

use anyhow::{bail, Context, Result};
use std::ffi::c_void;
use std::net::Ipv4Addr;
use std::process::Command;
use std::ptr;
use std::sync::Arc;
use tokio::time::{sleep, Duration};

type HModule = *mut c_void;
type Handle = *mut c_void;
type WintunAdapterHandle = *mut c_void;
type WintunSessionHandle = *mut c_void;

type FnCreateAdapter =
    unsafe extern "system" fn(*const u16, *const u16, *const [u8; 16]) -> WintunAdapterHandle;
type FnCloseAdapter = unsafe extern "system" fn(WintunAdapterHandle);
type FnStartSession = unsafe extern "system" fn(WintunAdapterHandle, u32) -> WintunSessionHandle;
type FnEndSession = unsafe extern "system" fn(WintunSessionHandle);
type FnGetReadWaitEvent = unsafe extern "system" fn(WintunSessionHandle) -> Handle;
type FnReceivePacket = unsafe extern "system" fn(WintunSessionHandle, *mut u32) -> *const u8;
type FnReleaseReceivePacket = unsafe extern "system" fn(WintunSessionHandle, *const u8);
type FnAllocateSendPacket = unsafe extern "system" fn(WintunSessionHandle, u32) -> *mut u8;
type FnSendPacket = unsafe extern "system" fn(WintunSessionHandle, *const u8);

extern "system" {
    fn LoadLibraryW(name: *const u16) -> HModule;
    fn GetProcAddress(module: HModule, name: *const u8) -> *const c_void;
    fn FreeLibrary(module: HModule) -> i32;
    fn WaitForSingleObject(handle: Handle, millis: u32) -> u32;
}

struct WintunApi {
    module: HModule,
    adapter: WintunAdapterHandle,
    session: WintunSessionHandle,
    read_event: Handle,
    close_adapter: FnCloseAdapter,
    end_session: FnEndSession,
    receive_packet: FnReceivePacket,
    release_receive_packet: FnReleaseReceivePacket,
    allocate_send_packet: FnAllocateSendPacket,
    send_packet: FnSendPacket,
}

unsafe impl Send for WintunApi {}
unsafe impl Sync for WintunApi {}

impl Drop for WintunApi {
    fn drop(&mut self) {
        unsafe {
            if !self.session.is_null() {
                (self.end_session)(self.session);
            }
            if !self.adapter.is_null() {
                (self.close_adapter)(self.adapter);
            }
            if !self.module.is_null() {
                FreeLibrary(self.module);
            }
        }
    }
}

fn wide_null(s: &str) -> Vec<u16> {
    s.encode_utf16().chain(std::iter::once(0)).collect()
}

unsafe fn load_sym<T>(module: HModule, name: &[u8]) -> Result<T> {
    let p = GetProcAddress(module, name.as_ptr());
    if p.is_null() {
        bail!(
            "wintun.dll missing symbol {}",
            String::from_utf8_lossy(name)
        );
    }
    Ok(std::mem::transmute_copy(&p))
}

pub struct WindowsTun {
    api: Arc<WintunApi>,
    name: String,
}

impl WindowsTun {
    pub fn open(local_ip: Ipv4Addr, netmask: Ipv4Addr, gateway: Ipv4Addr, mtu: u16) -> Result<Self> {
        let dll = wide_null("wintun.dll");
        let module = unsafe { LoadLibraryW(dll.as_ptr()) };
        if module.is_null() {
            bail!("wintun.dll not found — place wintun.dll next to keriosplit-vpn.exe");
        }

        let create_adapter: FnCreateAdapter = unsafe { load_sym(module, b"WintunCreateAdapter\0")? };
        let close_adapter: FnCloseAdapter = unsafe { load_sym(module, b"WintunCloseAdapter\0")? };
        let start_session: FnStartSession = unsafe { load_sym(module, b"WintunStartSession\0")? };
        let end_session: FnEndSession = unsafe { load_sym(module, b"WintunEndSession\0")? };
        let get_read_event: FnGetReadWaitEvent =
            unsafe { load_sym(module, b"WintunGetReadWaitEvent\0")? };
        let receive_packet: FnReceivePacket =
            unsafe { load_sym(module, b"WintunReceivePacket\0")? };
        let release_receive_packet: FnReleaseReceivePacket =
            unsafe { load_sym(module, b"WintunReleaseReceivePacket\0")? };
        let allocate_send_packet: FnAllocateSendPacket =
            unsafe { load_sym(module, b"WintunAllocateSendPacket\0")? };
        let send_packet: FnSendPacket = unsafe { load_sym(module, b"WintunSendPacket\0")? };

        let name = "KerioSplit".to_string();
        let w_name = wide_null(&name);
        let w_type = wide_null("KerioSplit VPN");
        let adapter = unsafe { create_adapter(w_name.as_ptr(), w_type.as_ptr(), ptr::null()) };
        if adapter.is_null() {
            unsafe { FreeLibrary(module) };
            bail!("WintunCreateAdapter failed (run as Administrator)");
        }

        // 4 MiB ring buffer
        let session = unsafe { start_session(adapter, 0x0040_0000) };
        if session.is_null() {
            unsafe {
                close_adapter(adapter);
                FreeLibrary(module);
            }
            bail!("WintunStartSession failed");
        }
        let read_event = unsafe { get_read_event(session) };

        let api = Arc::new(WintunApi {
            module,
            adapter,
            session,
            read_event,
            close_adapter,
            end_session,
            receive_packet,
            release_receive_packet,
            allocate_send_packet,
            send_packet,
        });

        let st = Command::new("netsh")
            .args([
                "interface",
                "ip",
                "set",
                "address",
                &format!("name={}", name),
                "static",
                &local_ip.to_string(),
                &netmask.to_string(),
            ])
            .status()
            .context("netsh set address failed")?;
        if !st.success() {
            bail!("netsh failed assigning {}/{} to {}", local_ip, netmask, name);
        }
        let _ = Command::new("netsh")
            .args([
                "interface",
                "ipv4",
                "set",
                "subinterface",
                &name,
                &format!("mtu={}", mtu),
                "store=active",
            ])
            .status();
        let _ = gateway;

        Ok(Self { api, name })
    }

    pub fn name(&self) -> &str {
        &self.name
    }

    pub async fn read_ipv4(&self, buf: &mut [u8]) -> Result<usize> {
        loop {
            let api = self.api.clone();
            let maybe = tokio::task::spawn_blocking(move || {
                let mut sz: u32 = 0;
                let ptr = unsafe { (api.receive_packet)(api.session, &mut sz) };
                if !ptr.is_null() {
                    let slice = unsafe { std::slice::from_raw_parts(ptr, sz as usize) };
                    let data = slice.to_vec();
                    unsafe { (api.release_receive_packet)(api.session, ptr) };
                    return Some(data);
                }
                unsafe {
                    WaitForSingleObject(api.read_event, 200);
                }
                None
            })
            .await
            .context("Wintun read task failed")?;

            if let Some(pkt) = maybe {
                if pkt.len() >= 20 && (pkt[0] >> 4) == 4 && pkt.len() <= buf.len() {
                    buf[..pkt.len()].copy_from_slice(&pkt);
                    return Ok(pkt.len());
                }
            } else {
                sleep(Duration::from_millis(1)).await;
            }
        }
    }

    pub async fn write_ipv4(&self, pkt: &[u8]) -> Result<()> {
        if pkt.len() < 20 || (pkt[0] >> 4) != 4 {
            return Ok(());
        }
        unsafe {
            let dst = (self.api.allocate_send_packet)(self.api.session, pkt.len() as u32);
            if !dst.is_null() {
                ptr::copy_nonoverlapping(pkt.as_ptr(), dst, pkt.len());
                (self.api.send_packet)(self.api.session, dst);
            }
        }
        Ok(())
    }

    pub fn add_route(&self, cidr: &str, gateway: Ipv4Addr) -> Result<()> {
        let (net, mask) = cidr_to_net_mask(cidr)?;
        let st = Command::new("route")
            .args([
                "ADD",
                &net.to_string(),
                "MASK",
                &mask.to_string(),
                &gateway.to_string(),
            ])
            .status()
            .context("route ADD failed")?;
        if !st.success() {
            bail!("route ADD {} failed", cidr);
        }
        Ok(())
    }

    pub fn del_route(&self, cidr: &str) {
        if let Ok((net, mask)) = cidr_to_net_mask(cidr) {
            let _ = Command::new("route")
                .args(["DELETE", &net.to_string(), "MASK", &mask.to_string()])
                .output();
        }
    }
}

fn cidr_to_net_mask(cidr: &str) -> Result<(Ipv4Addr, Ipv4Addr)> {
    if let Some((ip_s, pfx_s)) = cidr.split_once('/') {
        let ip: Ipv4Addr = ip_s.parse()?;
        let pfx: u32 = pfx_s.parse()?;
        let mask_u = if pfx == 0 {
            0
        } else {
            u32::MAX.checked_shl(32 - pfx).unwrap_or(0)
        };
        Ok((ip, Ipv4Addr::from(mask_u)))
    } else {
        Ok((cidr.parse()?, Ipv4Addr::new(255, 255, 255, 255)))
    }
}
