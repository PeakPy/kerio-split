//! `keriosplit-vpn` — Clean-room Kerio Control VPN protocol client CLI.

mod client;
mod crypto;
mod protocol;
mod tls;
mod tun;
mod underlay;

use anyhow::{anyhow, bail, Context, Result};
use client::{run_client, ConnectConfig};
use std::io::Read;
use std::path::PathBuf;
use tokio::sync::watch;
use tokio::time::Duration;

const VERSION: &str = env!("CARGO_PKG_VERSION");

#[tokio::main]
async fn main() {
    if let Err(err) = real_main().await {
        eprintln!("[keriosplit-vpn] ERROR: {:#}", err);
        std::process::exit(1);
    }
}

async fn real_main() -> Result<()> {
    let args: Vec<String> = std::env::args().skip(1).collect();
    if args.is_empty() {
        print_usage();
        bail!("missing subcommand");
    }

    match args[0].as_str() {
        "version" | "--version" | "-V" => {
            println!("keriosplit-vpn {}", VERSION);
            Ok(())
        }
        "-h" | "--help" | "help" => {
            print_usage();
            Ok(())
        }
        "probe-cert" => cmd_probe_cert(&args[1..]).await,
        "connect" => cmd_connect(&args[1..]).await,
        other => {
            print_usage();
            bail!("unknown subcommand '{}'", other);
        }
    }
}

fn print_usage() {
    eprintln!(
        "keriosplit-vpn {}\n\
         Usage:\n\
         \x20 keriosplit-vpn probe-cert --server HOST [--port 4090] [--timeout 10] [--bind-interface auto|IFACE|none]\n\
         \x20 keriosplit-vpn connect --config FILE\n\
         \x20 keriosplit-vpn connect --server HOST [--port 4090] --username USER [--password-stdin | KERIO_VPN_PASSWORD] --cert-sha256 FP [--state-file PATH] [--routes CIDR,...] [--bind-interface auto|IFACE|none]\n\
         \x20 keriosplit-vpn version",
        VERSION
    );
}

async fn cmd_probe_cert(args: &[String]) -> Result<()> {
    let mut server = String::new();
    let mut port: u16 = protocol::DEFAULT_PORT;
    let mut timeout_secs: u64 = 10;
    let mut bind_interface: Option<String> = None;

    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--server" | "-s" => {
                i += 1;
                server = args.get(i).cloned().ok_or_else(|| anyhow!("--server needs value"))?;
            }
            "--port" | "-p" => {
                i += 1;
                port = args
                    .get(i)
                    .ok_or_else(|| anyhow!("--port needs value"))?
                    .parse()
                    .context("invalid --port")?;
            }
            "--timeout" => {
                i += 1;
                timeout_secs = args
                    .get(i)
                    .ok_or_else(|| anyhow!("--timeout needs value"))?
                    .parse()
                    .context("invalid --timeout")?;
            }
            "--bind-interface" | "-b" => {
                i += 1;
                bind_interface = Some(
                    args.get(i)
                        .cloned()
                        .ok_or_else(|| anyhow!("--bind-interface needs value"))?,
                );
            }
            other => bail!("unknown flag for probe-cert: {}", other),
        }
        i += 1;
    }

    if server.trim().is_empty() {
        bail!("--server is required");
    }
    let (host, parsed_port) = split_host_port(&server, port);
    let info = tls::probe_certificate(
        &host,
        parsed_port,
        Duration::from_secs(timeout_secs),
        bind_interface.as_deref(),
    )
    .await?;
    println!("{}", serde_json::to_string_pretty(&info)?);
    Ok(())
}

async fn cmd_connect(args: &[String]) -> Result<()> {
    let mut config_path: Option<PathBuf> = None;
    let mut server = String::new();
    let mut port: u16 = protocol::DEFAULT_PORT;
    let mut username = String::new();
    let mut password_stdin = false;
    let mut cert_fp = String::new();
    let mut insecure_skip_verify = false;
    let mut state_file: Option<PathBuf> = None;
    let mut routes: Vec<String> = Vec::new();
    let mut apply_routes = false;
    let mut mtu: u16 = tun::DEFAULT_MTU;
    let mut bind_interface: Option<String> = None;

    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--config" | "-c" => {
                i += 1;
                config_path = Some(PathBuf::from(
                    args.get(i).ok_or_else(|| anyhow!("--config needs value"))?,
                ));
            }
            "--server" | "-s" => {
                i += 1;
                server = args.get(i).cloned().ok_or_else(|| anyhow!("--server needs value"))?;
            }
            "--port" | "-p" => {
                i += 1;
                port = args
                    .get(i)
                    .ok_or_else(|| anyhow!("--port needs value"))?
                    .parse()
                    .context("invalid --port")?;
            }
            "--username" | "-u" => {
                i += 1;
                username = args
                    .get(i)
                    .cloned()
                    .ok_or_else(|| anyhow!("--username needs value"))?;
            }
            "--password-stdin" => {
                password_stdin = true;
            }
            "--cert-sha256" | "--cert-fingerprint" => {
                i += 1;
                cert_fp = args
                    .get(i)
                    .cloned()
                    .ok_or_else(|| anyhow!("--cert-sha256 needs value"))?;
            }
            "--insecure-skip-verify" => {
                insecure_skip_verify = true;
            }
            "--state-file" => {
                i += 1;
                state_file = Some(PathBuf::from(
                    args.get(i)
                        .ok_or_else(|| anyhow!("--state-file needs value"))?,
                ));
            }
            "--routes" => {
                i += 1;
                let raw = args.get(i).ok_or_else(|| anyhow!("--routes needs value"))?;
                routes.extend(
                    raw.split(',')
                        .map(|s| s.trim().to_string())
                        .filter(|s| !s.is_empty()),
                );
                apply_routes = true;
            }
            "--apply-routes" => {
                apply_routes = true;
            }
            "--mtu" => {
                i += 1;
                mtu = args
                    .get(i)
                    .ok_or_else(|| anyhow!("--mtu needs value"))?
                    .parse()
                    .context("invalid --mtu")?;
            }
            "--bind-interface" | "-b" => {
                i += 1;
                bind_interface = Some(
                    args.get(i)
                        .cloned()
                        .ok_or_else(|| anyhow!("--bind-interface needs value"))?,
                );
            }
            "--ephemeral-config" => {
                // handled below
            }
            other => bail!("unknown flag for connect: {}", other),
        }
        i += 1;
    }

    let ephemeral_config = args.iter().any(|a| a == "--ephemeral-config");

    let mut cfg = if let Some(path) = config_path {
        let txt = std::fs::read_to_string(&path)
            .with_context(|| format!("failed to read config {}", path.display()))?;
        if ephemeral_config {
            let _ = std::fs::remove_file(&path);
        }
        let mut parsed = serde_json::from_str::<ConnectConfig>(&txt)
            .with_context(|| format!("invalid JSON in {}", path.display()))?;
        if let Some(sf) = state_file {
            parsed.state_file = Some(sf);
        }
        if let Some(bi) = bind_interface {
            parsed.bind_interface = Some(bi);
        }
        parsed
    } else {
        let (host, p) = split_host_port(&server, port);
        ConnectConfig {
            server: host,
            port: p,
            username,
            password: String::new(),
            cert_fingerprint: cert_fp,
            insecure_skip_verify,
            mtu,
            state_file,
            routes,
            apply_routes,
            bind_interface,
        }
    };

    if cfg.password.is_empty() {
        if password_stdin {
            let mut s = String::new();
            std::io::stdin().read_to_string(&mut s)?;
            cfg.password = s.trim_end_matches(&['\r', '\n'][..]).to_string();
        } else if let Ok(env_pw) = std::env::var("KERIO_VPN_PASSWORD") {
            cfg.password = env_pw;
        }
    }

    if cfg.server.trim().is_empty() {
        bail!("server is required");
    }
    if cfg.username.trim().is_empty() {
        bail!("username is required");
    }

    let (shutdown_tx, shutdown_rx) = watch::channel(false);
    tokio::spawn(async move {
        let _ = wait_shutdown_signal().await;
        let _ = shutdown_tx.send(true);
    });

    run_client(cfg, shutdown_rx).await
}

async fn wait_shutdown_signal() -> Result<()> {
    #[cfg(unix)]
    {
        use tokio::signal::unix::{signal, SignalKind};
        let mut sigterm = signal(SignalKind::terminate())?;
        let mut sigint = signal(SignalKind::interrupt())?;
        tokio::select! {
            _ = sigterm.recv() => {}
            _ = sigint.recv() => {}
        }
        Ok(())
    }
    #[cfg(not(unix))]
    {
        tokio::signal::ctrl_c().await?;
        Ok(())
    }
}

fn split_host_port(raw: &str, default_port: u16) -> (String, u16) {
    let s = raw.trim();
    if let Some((h, p)) = s.rsplit_once(':') {
        if !h.contains(':') {
            if let Ok(port_num) = p.parse::<u16>() {
                return (h.trim().to_string(), port_num);
            }
        }
    }
    (s.to_string(), default_port)
}
