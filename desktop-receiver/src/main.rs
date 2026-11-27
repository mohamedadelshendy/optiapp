use std::net::{IpAddr, SocketAddr, UdpSocket as StdUdpSocket};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant};

use chrono::Local;
use clap::Parser;
use serde::Deserialize;
use tokio::fs::{self, OpenOptions};
use tokio::io::{AsyncReadExt, AsyncWriteExt, BufWriter};
use tokio::net::{TcpListener, TcpStream, UdpSocket};
use tokio::sync::watch;

const MAGIC: &[u8; 4] = b"OPTI";
const PROTOCOL_VERSION: u8 = 1;
const DISCOVERY_PING: &str = "DISCOVER_CAPTURE_SERVER";
const MAX_FILE_SIZE_BYTES: u64 = 200 * 1024 * 1024; // 200 MiB safety ceiling
const MAX_DIR_OVERRIDE_LEN: usize = 1024;
const IO_TIMEOUT: Duration = Duration::from_secs(30);
const BUFFER_CAPACITY: usize = 64 * 1024;

#[derive(Parser, Debug)]
#[command(
    name = "desktop-receiver",
    version,
    about = "Offline local Wi-Fi Hotspot image receiver with UDP auto-discovery"
)]
struct Cli {
    /// Directory where received photos will be stored
    #[arg(short = 'o', long = "output-dir")]
    output_dir: Option<PathBuf>,

    /// TCP port for high-speed image transfer
    #[arg(short = 'p', long = "tcp-port")]
    tcp_port: Option<u16>,

    /// UDP port for hotspot auto-discovery responder
    #[arg(short = 'u', long = "udp-port")]
    udp_port: Option<u16>,

    /// Optional path to a TOML config file (defaults to ./config.toml if present)
    #[arg(short = 'c', long = "config")]
    config: Option<PathBuf>,
}

#[derive(Debug, Deserialize, Default)]
struct FileConfig {
    output_dir: Option<PathBuf>,
    tcp_port: Option<u16>,
    udp_port: Option<u16>,
}

#[derive(Debug, Clone)]
struct AppConfig {
    output_dir: PathBuf,
    tcp_port: u16,
    udp_port: u16,
}

impl AppConfig {
    fn default_output_dir() -> PathBuf {
        #[cfg(windows)]
        {
            PathBuf::from(r"C:\Users\QS\Desktop\detectmoney\my_photos")
        }
        #[cfg(not(windows))]
        {
            PathBuf::from("./Captured_Photos")
        }
    }

    fn load(cli: Cli) -> Result<Self, String> {
        let file_cfg = load_config_file(cli.config.as_deref())?;

        let output_dir = cli
            .output_dir
            .or(file_cfg.output_dir)
            .unwrap_or_else(Self::default_output_dir);
        let tcp_port = cli.tcp_port.or(file_cfg.tcp_port).unwrap_or(8080);
        let udp_port = cli.udp_port.or(file_cfg.udp_port).unwrap_or(8888);

        if tcp_port == 0 || udp_port == 0 {
            return Err("TCP and UDP ports must be non-zero".to_string());
        }

        Ok(Self {
            output_dir,
            tcp_port,
            udp_port,
        })
    }
}

fn load_config_file(explicit_path: Option<&Path>) -> Result<FileConfig, String> {
    let candidate = match explicit_path {
        Some(path) => {
            if !path.exists() {
                return Err(format!("Config file not found: {}", path.display()));
            }
            Some(path.to_path_buf())
        }
        None => {
            let cwd_cfg = PathBuf::from("config.toml");
            if cwd_cfg.exists() {
                Some(cwd_cfg)
            } else {
                std::env::current_exe()
                    .ok()
                    .and_then(|exe| exe.parent().map(|p| p.join("config.toml")))
                    .filter(|p| p.exists())
            }
        }
    };

    let Some(path) = candidate else {
        return Ok(FileConfig::default());
    };

    let raw = std::fs::read_to_string(&path)
        .map_err(|e| format!("Failed to read config file {}: {e}", path.display()))?;
    toml::from_str::<FileConfig>(&raw)
        .map_err(|e| format!("Failed to parse config file {}: {e}", path.display()))
}

#[tokio::main]
async fn main() {
    let cli = Cli::parse();
    let config = match AppConfig::load(cli) {
        Ok(cfg) => cfg,
        Err(err) => {
            eprintln!("[ERROR] Configuration error: {err}");
            std::process::exit(1);
        }
    };

    if let Err(err) = fs::create_dir_all(&config.output_dir).await {
        eprintln!(
            "[ERROR] Failed to create output directory '{}': {err}",
            config.output_dir.display()
        );
        std::process::exit(1);
    }

    let udp_socket = match UdpSocket::bind(("0.0.0.0", config.udp_port)).await {
        Ok(sock) => sock,
        Err(err) => {
            eprintln!(
                "[ERROR] Failed to bind UDP discovery port {}: {err}",
                config.udp_port
            );
            std::process::exit(1);
        }
    };

    let tcp_listener = match TcpListener::bind(("0.0.0.0", config.tcp_port)).await {
        Ok(listener) => listener,
        Err(err) => {
            eprintln!(
                "[ERROR] Failed to bind TCP receiver port {}: {err}",
                config.tcp_port
            );
            std::process::exit(1);
        }
    };

    print_banner(&config);

    let (shutdown_tx, shutdown_rx) = watch::channel(false);
    let shared_config = Arc::new(config);

    let udp_handle = tokio::spawn(run_udp_discovery(
        udp_socket,
        shared_config.tcp_port,
        shutdown_rx.clone(),
    ));
    let tcp_handle = tokio::spawn(run_tcp_receiver(
        tcp_listener,
        shared_config.clone(),
        shutdown_rx,
    ));

    if let Err(err) = tokio::signal::ctrl_c().await {
        eprintln!("[WARN] Failed to listen for Ctrl+C: {err}");
    }
    println!("\n[SHUTDOWN] Stopping desktop-receiver...");
    let _ = shutdown_tx.send(true);

    let _ = tokio::join!(udp_handle, tcp_handle);
    println!("[SHUTDOWN] Clean exit.");
}

fn print_banner(config: &AppConfig) {
    let local_ip = detect_primary_ipv4()
        .map(|ip| ip.to_string())
        .unwrap_or_else(|| "unknown".to_string());

    println!("============================================================");
    println!("  OptiCapture Desktop Receiver v{}", env!("CARGO_PKG_VERSION"));
    println!("============================================================");
    println!("  UDP Discovery : 0.0.0.0:{}", config.udp_port);
    println!("  TCP Transfer  : 0.0.0.0:{}", config.tcp_port);
    println!("  Detected IP   : {local_ip}");
    println!("  Output Folder : {}", config.output_dir.display());
    println!("  Status        : READY (Press Ctrl+C to stop)");
    println!("============================================================");
}

fn detect_primary_ipv4() -> Option<IpAddr> {
    let socket = StdUdpSocket::bind("0.0.0.0:0").ok()?;
    socket.connect("192.168.137.1:80").ok()?;
    socket.local_addr().ok().map(|addr| addr.ip())
}

async fn run_udp_discovery(
    socket: UdpSocket,
    tcp_port: u16,
    mut shutdown: watch::Receiver<bool>,
) {
    let mut buf = [0u8; 1024];
    let reply_payload = tcp_port.to_string();

    loop {
        tokio::select! {
            _ = shutdown.changed() => {
                if *shutdown.borrow() {
                    break;
                }
            }
            recv_res = socket.recv_from(&mut buf) => {
                match recv_res {
                    Ok((len, peer)) => {
                        let msg = String::from_utf8_lossy(&buf[..len]);
                        let trimmed = msg.trim();
                        if trimmed.eq_ignore_ascii_case(DISCOVERY_PING) {
                            match socket.send_to(reply_payload.as_bytes(), peer).await {
                                Ok(_) => {
                                    println!(
                                        "[DISCOVERY] Ping from {peer} -> replied TCP port {reply_payload}"
                                    );
                                }
                                Err(err) => {
                                    eprintln!(
                                        "[DISCOVERY] Failed to reply to {peer}: {err}"
                                    );
                                }
                            }
                        }
                    }
                    Err(err) => {
                        eprintln!("[DISCOVERY] UDP receive error: {err}");
                    }
                }
            }
        }
    }
}

async fn run_tcp_receiver(
    listener: TcpListener,
    config: Arc<AppConfig>,
    mut shutdown: watch::Receiver<bool>,
) {
    loop {
        tokio::select! {
            _ = shutdown.changed() => {
                if *shutdown.borrow() {
                    break;
                }
            }
            accept_res = listener.accept() => {
                match accept_res {
                    Ok((stream, peer)) => {
                        let cfg = config.clone();
                        tokio::spawn(async move {
                            if let Err(err) = handle_client(stream, peer, &cfg).await {
                                eprintln!("[TRANSFER] Error from {peer}: {err}");
                            }
                        });
                    }
                    Err(err) => {
                        eprintln!("[TCP] Accept error: {err}");
                    }
                }
            }
        }
    }
}

async fn handle_client(
    mut stream: TcpStream,
    peer: SocketAddr,
    config: &AppConfig,
) -> Result<PathBuf, String> {
    let start = Instant::now();
    let _ = stream.set_nodelay(true);
    println!("[CONNECT] Incoming connection from {peer}");

    // Read fixed 7-byte prefix: 4-byte magic + 1-byte version + 2-byte dir_len
    let mut prefix = [0u8; 7];
    tokio::time::timeout(IO_TIMEOUT, stream.read_exact(&mut prefix))
        .await
        .map_err(|_| "Timed out reading protocol header".to_string())?
        .map_err(|e| format!("Failed reading protocol header: {e}"))?;

    if &prefix[0..4] != MAGIC {
        let _ = send_error_and_flush(&mut stream, "ERR:INVALID_MAGIC").await;
        return Err("Invalid protocol magic bytes".to_string());
    }

    let version = prefix[4];
    if version != PROTOCOL_VERSION {
        let _ = send_error_and_flush(&mut stream, "ERR:UNSUPPORTED_VERSION").await;
        return Err(format!("Unsupported protocol version {version}"));
    }

    let dir_len = u16::from_be_bytes([prefix[5], prefix[6]]) as usize;
    if dir_len > MAX_DIR_OVERRIDE_LEN {
        let _ = send_error_and_flush(&mut stream, "ERR:DIR_TOO_LONG").await;
        return Err(format!("Directory override exceeds {MAX_DIR_OVERRIDE_LEN} bytes"));
    }

    let target_dir = if dir_len > 0 {
        let mut dir_bytes = vec![0u8; dir_len];
        tokio::time::timeout(IO_TIMEOUT, stream.read_exact(&mut dir_bytes))
            .await
            .map_err(|_| "Timed out reading target directory".to_string())?
            .map_err(|e| format!("Failed reading target directory: {e}"))?;
        let raw_dir = String::from_utf8(dir_bytes)
            .map_err(|_| "Target directory is not valid UTF-8".to_string())?;
        let trimmed = raw_dir.trim();
        if trimmed.is_empty() {
            config.output_dir.clone()
        } else {
            PathBuf::from(trimmed)
        }
    } else {
        config.output_dir.clone()
    };

    let mut size_buf = [0u8; 8];
    tokio::time::timeout(IO_TIMEOUT, stream.read_exact(&mut size_buf))
        .await
        .map_err(|_| "Timed out reading file size".to_string())?
        .map_err(|e| format!("Failed reading file size: {e}"))?;

    let file_size = u64::from_be_bytes(size_buf);
    if file_size == 0 || file_size > MAX_FILE_SIZE_BYTES {
        let _ = send_error_and_flush(&mut stream, "ERR:INVALID_SIZE").await;
        return Err(format!("Invalid file size: {file_size} bytes"));
    }

    fs::create_dir_all(&target_dir)
        .await
        .map_err(|e| format!("Failed to create target directory '{}': {e}", target_dir.display()))?;

    let (dest_path, file) = create_unique_capture_file(&target_dir).await?;
    let mut writer = BufWriter::with_capacity(BUFFER_CAPACITY, file);

    let mut limited_reader = (&mut stream).take(file_size);
    let copied = tokio::time::timeout(
        Duration::from_secs(120),
        tokio::io::copy(&mut limited_reader, &mut writer),
    )
    .await
    .map_err(|_| "Timed out receiving image bytes".to_string())?
    .map_err(|e| format!("Failed streaming image bytes to disk: {e}"))?;

    if copied != file_size {
        let _ = fs::remove_file(&dest_path).await;
        let _ = send_error_and_flush(&mut stream, "ERR:TRUNCATED").await;
        return Err(format!(
            "Incomplete transfer: expected {file_size} bytes, got {copied} bytes"
        ));
    }

    writer
        .flush()
        .await
        .map_err(|e| format!("Failed flushing file '{}': {e}", dest_path.display()))?;

    let file_name = dest_path
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("capture.jpg");
    let ack = format!("OK:{file_name}\n");
    stream
        .write_all(ack.as_bytes())
        .await
        .map_err(|e| format!("Failed sending ACK: {e}"))?;
    stream
        .flush()
        .await
        .map_err(|e| format!("Failed flushing ACK: {e}"))?;

    let elapsed = start.elapsed();
    let secs = elapsed.as_secs_f64().max(0.000_001);
    let size_kb = (copied as f64) / 1024.0;
    let size_mb = size_kb / 1024.0;
    let speed_mb_s = size_mb / secs;

    println!(
        "[SAVED] {} | {:.0} KB ({:.2} MB) | {:.1} ms ({:.2} MB/s) | from {}",
        dest_path.display(),
        size_kb,
        size_mb,
        elapsed.as_secs_f64() * 1000.0,
        speed_mb_s,
        peer
    );

    Ok(dest_path)
}

async fn send_error_and_flush(stream: &mut TcpStream, msg: &str) -> std::io::Result<()> {
    stream.write_all(msg.as_bytes()).await?;
    stream.write_all(b"\n").await?;
    stream.flush().await
}

async fn create_unique_capture_file(dir: &Path) -> Result<(PathBuf, fs::File), String> {
    let stamp = Local::now().format("%Y%m%d_%H%M%S_%3f").to_string();

    for attempt in 0u32..1000 {
        let filename = if attempt == 0 {
            format!("capture_{stamp}.jpg")
        } else {
            format!("capture_{stamp}_{attempt}.jpg")
        };
        let path = dir.join(filename);
        match OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&path)
            .await
        {
            Ok(file) => return Ok((path, file)),
            Err(err) if err.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(err) => {
                return Err(format!(
                    "Failed creating output file '{}': {err}",
                    path.display()
                ));
            }
        }
    }

    Err("Exhausted unique filename attempts".to_string())
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::AsyncBufReadExt;

    fn build_packet(dir_override: &str, payload: &[u8]) -> Vec<u8> {
        let dir_bytes = dir_override.as_bytes();
        let mut packet = Vec::with_capacity(4 + 1 + 2 + dir_bytes.len() + 8 + payload.len());
        packet.extend_from_slice(MAGIC);
        packet.push(PROTOCOL_VERSION);
        packet.extend_from_slice(&(dir_bytes.len() as u16).to_be_bytes());
        packet.extend_from_slice(dir_bytes);
        packet.extend_from_slice(&(payload.len() as u64).to_be_bytes());
        packet.extend_from_slice(payload);
        packet
    }

    #[tokio::test]
    async fn udp_discovery_replies_with_tcp_port() {
        let server_sock = UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let server_addr = server_sock.local_addr().unwrap();
        let (tx, rx) = watch::channel(false);

        let task = tokio::spawn(run_udp_discovery(server_sock, 8080, rx));

        let client_sock = UdpSocket::bind("127.0.0.1:0").await.unwrap();
        client_sock
            .send_to(DISCOVERY_PING.as_bytes(), server_addr)
            .await
            .unwrap();

        let mut buf = [0u8; 64];
        let (len, _) = tokio::time::timeout(Duration::from_secs(2), client_sock.recv_from(&mut buf))
            .await
            .expect("discovery response timeout")
            .unwrap();

        assert_eq!(std::str::from_utf8(&buf[..len]).unwrap(), "8080");

        let _ = tx.send(true);
        let _ = task.await;
    }

    #[tokio::test]
    async fn tcp_receiver_saves_timestamped_jpeg_and_sends_ack() {
        let temp_root = std::env::temp_dir().join(format!(
            "optiapp_test_{}_{}",
            std::process::id(),
            Local::now().timestamp_nanos_opt().unwrap_or(0)
        ));
        let default_dir = temp_root.join("default_photos");

        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let (tx, rx) = watch::channel(false);

        let cfg = Arc::new(AppConfig {
            output_dir: default_dir.clone(),
            tcp_port: addr.port(),
            udp_port: 8888,
        });

        let task = tokio::spawn(run_tcp_receiver(listener, cfg, rx));

        let fake_jpeg = vec![0xFF, 0xD8, 0xFF, 0xE0, 0x11, 0x22, 0x33, 0xFF, 0xD9];
        let packet = build_packet("", &fake_jpeg);

        let mut client = TcpStream::connect(addr).await.unwrap();
        client.write_all(&packet).await.unwrap();
        client.flush().await.unwrap();

        let mut reader = tokio::io::BufReader::new(client);
        let mut ack = String::new();
        tokio::time::timeout(Duration::from_secs(2), reader.read_line(&mut ack))
            .await
            .expect("ack timeout")
            .unwrap();

        assert!(ack.starts_with("OK:capture_"), "unexpected ack: {ack}");
        assert!(ack.trim_end().ends_with(".jpg"));

        let saved_name = ack.trim_end().strip_prefix("OK:").unwrap();
        let saved_path = default_dir.join(saved_name);
        let saved_bytes = tokio::fs::read(&saved_path).await.unwrap();
        assert_eq!(saved_bytes, fake_jpeg);

        let _ = tx.send(true);
        let _ = task.await;
        let _ = std::fs::remove_dir_all(&temp_root);
    }

    #[tokio::test]
    async fn tcp_receiver_honors_target_folder_override() {
        let temp_root = std::env::temp_dir().join(format!(
            "optiapp_override_{}_{}",
            std::process::id(),
            Local::now().timestamp_nanos_opt().unwrap_or(0)
        ));
        let default_dir = temp_root.join("default_photos");
        let override_dir = temp_root.join("custom_photos");

        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let (tx, rx) = watch::channel(false);

        let cfg = Arc::new(AppConfig {
            output_dir: default_dir.clone(),
            tcp_port: addr.port(),
            udp_port: 8888,
        });

        let task = tokio::spawn(run_tcp_receiver(listener, cfg, rx));

        let fake_jpeg = vec![0xFF, 0xD8, 0xAA, 0xBB, 0xFF, 0xD9];
        let packet = build_packet(&override_dir.to_string_lossy(), &fake_jpeg);

        let mut client = TcpStream::connect(addr).await.unwrap();
        client.write_all(&packet).await.unwrap();
        client.flush().await.unwrap();

        let mut reader = tokio::io::BufReader::new(client);
        let mut ack = String::new();
        reader.read_line(&mut ack).await.unwrap();

        let saved_name = ack.trim_end().strip_prefix("OK:").unwrap();
        assert!(override_dir.join(saved_name).exists());
        assert!(!default_dir.exists());

        let _ = tx.send(true);
        let _ = task.await;
        let _ = std::fs::remove_dir_all(&temp_root);
    }
}
