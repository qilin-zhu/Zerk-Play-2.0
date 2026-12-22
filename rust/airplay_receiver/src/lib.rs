//! Zerk Play 的 AirPlay 1 / AirPlay 2 音频接收 FFI 包装。
//!
//! 协议实现来自两个可嵌入的 Rust 库：
//!   - `openairplay1`（0.3，MIT）：AirPlay 1 / RAOP，iPhone / Mac / iTunes 的
//!     `_raop._tcp` 发现、RTSP 握手、ALAC 解码；
//!   - `openairplay2`（0.5，MIT，含本地补丁）：AirPlay 2，`_airplay._tcp` /
//!     `_raop._tcp` 发现、瞬时配对、加密控制通道、实时 ALAC（type 96）与
//!     buffered AAC-LC（type 103）解码、暂停/继续/跳转。
//!
//! 两个协议共用同一组监听端口（`port1` / `port2`），按连接首行请求分派：
//! 真实 iPad 会连 `_raop._tcp` 公布的端口发 AirPlay 2 握手（`GET /info`、
//! `POST /pair-setup` …），由 AirPlay 2 处理器应答；AirPlay 1 的
//! `OPTIONS` / `ANNOUNCE` / `SETUP` 则交给 `openairplay1`。
//!
//! 两个库只负责「网络 → PCM + 事件」，声卡输出（[audio]）和 mDNS 公告
//! （`mdns-sd`：Windows / Android 都没有 Avahi）由这里补上。
//!
//! FFI 约定（Dart 侧 `lib/services/airplay/airplay_ffi.dart` 对应）：
//!   - `zerk_airplay_start(json)`：返回 NULL 表示成功，否则是 `malloc` 出来的
//!     UTF-8 错误文本（用 `zerk_airplay_free_string` 释放）。
//!   - `zerk_airplay_poll_event()`：取一条事件 JSON，没有事件返回 NULL；返回的
//!     字符串同样用 `zerk_airplay_free_string` 释放。
//!   - `zerk_airplay_stop()`：停止两个接收器并撤回 mDNS 公告（幂等）。
//!   - `zerk_airplay_command(name)`：向当前 AirPlay 2 发送端发反向控制命令
//!     （`play` / `pause` / `toggle` / `stop` / `next` / `previous` / `exit`）。
//!     返回 0 表示已排队发送；无会话或命令无效返回负数。
//!
//! 事件（JSON，`protocol` 区分 `airplay1` / `airplay2`）：
//!   `ready`、`session_started`、`metadata`、`artwork`、`progress`、`paused`、
//!   `flushed`、`volume`、`session_ended`、`error`。

mod audio;

use audio::{AudioOutput, Sink1, Sink2};
use mdns_sd::{ServiceDaemon, ServiceInfo};
use openairplay1::{Event as Event1, Receiver as Receiver1};
use openairplay2::{Event as Event2, Receiver as Receiver2};
use log::{Level, LevelFilter, Log, Metadata, Record};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::collections::HashMap;
use std::ffi::{CStr, CString};
use std::net::{IpAddr, Ipv4Addr, UdpSocket};
use std::os::raw::c_char;
use std::path::{Path, PathBuf};
use std::io::Write;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, OnceLock};
use std::thread;
use std::time::{Duration, Instant};

static LOG_FILE: OnceLock<Mutex<Option<std::fs::File>>> = OnceLock::new();
static LOG_START: OnceLock<Instant> = OnceLock::new();

struct ProtocolLogger;

impl Log for ProtocolLogger {
    fn enabled(&self, metadata: &Metadata) -> bool {
        metadata.level() <= Level::Debug
    }

    fn log(&self, record: &Record) {
        if !self.enabled(record.metadata()) {
            return;
        }
        if !record.target().starts_with("openairplay")
            && !record.target().starts_with("zerk_airplay")
        {
            return;
        }
        let elapsed = LOG_START.get_or_init(Instant::now).elapsed().as_millis();
        let line = format!(
            "{elapsed:8}ms {:<5} {}: {}\n",
            record.level(),
            record.target(),
            record.args()
        );
        if let Some(lock) = LOG_FILE.get() {
            if let Ok(mut guard) = lock.lock() {
                if let Some(file) = guard.as_mut() {
                    let _ = file.write_all(line.as_bytes());
                    let _ = file.flush();
                }
            }
        }
        // 配对 / 会话失败一般由上游以 warn/error 记录，转发到 Dart 应用日志，
        // 这样用户导出的应用日志里也能看到原因（debug 只写协议日志文件）。
        if record.level() <= Level::Warn {
            enqueue_json(json!({
                "event": "log",
                "message": format!("{}: {}", record.target(), record.args()),
            }));
        }
    }

    fn flush(&self) {}
}

fn init_logging(dir: &Path) {
    let path = dir.join("airplay_protocol.log");
    if let Ok(file) = std::fs::OpenOptions::new()
        .create(true)
        .write(true)
        .truncate(true)
        .open(&path)
    {
        let lock = LOG_FILE.get_or_init(|| Mutex::new(None));
        if let Ok(mut guard) = lock.lock() {
            *guard = Some(file);
        }
    }
    static LOGGER_INIT: std::sync::Once = std::sync::Once::new();
    LOGGER_INIT.call_once(|| {
        let _ = log::set_boxed_logger(Box::new(ProtocolLogger));
        log::set_max_level(LevelFilter::Debug);
    });
    let _ = LOG_START.get_or_init(Instant::now);
    log::info!("logging initialized: {}", path.display());
}

struct ActiveReceivers {
    runtime: Option<tokio::runtime::Runtime>,
    mdns: Option<ServiceDaemon>,
    /// AirPlay 2 反向控制句柄（发暂停/切歌/退出命令给发送端）。
    remote: Option<openairplay2::RemoteControl>,
    /// 用于异步延迟断开（「退出投屏」先发暂停再关连接）。
    runtime_handle: Option<tokio::runtime::Handle>,
}

fn slot() -> &'static Mutex<Option<ActiveReceivers>> {
    static SLOT: OnceLock<Mutex<Option<ActiveReceivers>>> = OnceLock::new();
    SLOT.get_or_init(|| Mutex::new(None))
}

fn lock_slot() -> MutexGuard<'static, Option<ActiveReceivers>> {
    slot().lock().unwrap_or_else(|poisoned| poisoned.into_inner())
}

fn event_queue() -> &'static Mutex<std::collections::VecDeque<String>> {
    static QUEUE: OnceLock<Mutex<std::collections::VecDeque<String>>> = OnceLock::new();
    QUEUE.get_or_init(|| Mutex::new(std::collections::VecDeque::new()))
}

fn lock_queue() -> MutexGuard<'static, std::collections::VecDeque<String>> {
    event_queue().lock().unwrap_or_else(|poisoned| poisoned.into_inner())
}

/// 事件队列上限：Dart 侧没在轮询（应用暂停/退出中）时不能让进度事件把内存堆满。
const MAX_QUEUED_EVENTS: usize = 512;

fn enqueue_event(text: String) {
    let mut queue = lock_queue();
    if queue.len() >= MAX_QUEUED_EVENTS {
        queue.pop_front();
    }
    queue.push_back(text);
}

fn clear_events() {
    lock_queue().clear();
}

fn enqueue_json(value: Value) {
    if let Ok(text) = serde_json::to_string(&value) {
        enqueue_event(text);
    }
}

fn enqueue_error(protocol: &str, message: &str) {
    enqueue_json(json!({
        "event": "error",
        "protocol": protocol,
        "message": message,
    }));
}

fn to_c_string(message: impl Into<String>) -> *mut c_char {
    let text = message.into();
    let cleaned: String = text.chars().filter(|c| *c != '\0').collect();
    CString::new(cleaned)
        .unwrap_or_else(|_| CString::new("unknown error").expect("static"))
        .into_raw()
}

fn stop_active() {
    if slot().lock().map(|guard| guard.is_some()).unwrap_or(false) {
        log::info!("stopping airplay receiver");
    }
    clear_events();
    let previous = lock_slot().take();
    if let Some(mut active) = previous {
        if let Some(mdns) = active.mdns.take() {
            let _ = mdns.shutdown();
        }
        if let Some(runtime) = active.runtime.take() {
            runtime.shutdown_timeout(Duration::from_millis(300));
        }
        // 两个接收器都在后台任务里持有监听套接字，退出后再等一拍释放端口，
        // 否则紧接着的重启会撞上 Address already in use。
        thread::sleep(Duration::from_millis(150));
    }
}

fn cstr_to_string(ptr: *const c_char) -> Result<String, String> {
    if ptr.is_null() {
        return Err("空字符串指针".to_owned());
    }
    // SAFETY: 调用方保证传进来的是以 NUL 结尾的 UTF-8 字符串。
    let text = unsafe { CStr::from_ptr(ptr) };
    text.to_str()
        .map(|value| value.to_owned())
        .map_err(|_| "字符串不是合法 UTF-8".to_owned())
}

fn json_str<'a>(value: &'a Value, key: &str) -> Option<&'a str> {
    value
        .get(key)
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|text| !text.is_empty())
}

fn is_private_lan(ip: Ipv4Addr) -> bool {
    let [a, b, ..] = ip.octets();
    a == 10 || (a == 172 && (16..=31).contains(&b)) || (a == 192 && b == 168)
}

fn classify_interface(name: &str) -> &'static str {
    let lower = name.to_ascii_lowercase();
    let virtual_like = lower.contains("vethernet")
        || lower.contains("vmware")
        || lower.contains("virtualbox")
        || lower.contains("virtual")
        || lower.contains("hyper-v")
        || lower.contains("wsl")
        || lower.contains("docker")
        || lower.contains("veth")
        || lower.contains("br-")
        || lower.contains("loopback")
        || lower.starts_with("tap")
        || lower.starts_with("tun")
        || lower.starts_with("wg")
        || lower.contains("tailscale")
        || lower.contains("zerotier")
        || lower.contains("bluetooth");
    if virtual_like || lower == "lo" || lower.starts_with("lo:") {
        "virtual"
    } else if lower.contains("wlan")
        || lower.contains("wifi")
        || lower.contains("wi-fi")
        || lower.starts_with("wl")
    {
        "wifi"
    } else if lower.contains("ethernet")
        || lower.contains("以太网")
        || lower.starts_with("eth")
        || lower.starts_with("lan")
        || ((lower.starts_with("en") || lower.starts_with("本地连接")) && !lower.starts_with("en0"))
    {
        "ethernet"
    } else {
        "other"
    }
}

fn default_route_ipv4() -> Option<Ipv4Addr> {
    let socket = UdpSocket::bind((Ipv4Addr::UNSPECIFIED, 0)).ok()?;
    socket.connect((Ipv4Addr::new(223, 5, 5, 5), 80)).ok()?;
    match socket.local_addr().ok()?.ip() {
        IpAddr::V4(ip) if !ip.is_loopback() && !ip.is_unspecified() => Some(ip),
        _ => None,
    }
}

fn select_local_ipv4(preferred: Option<Ipv4Addr>) -> Option<Ipv4Addr> {
    let mut candidates: Vec<(String, Ipv4Addr)> = if_addrs::get_if_addrs()
        .unwrap_or_default()
        .into_iter()
        .filter_map(|interface| match interface.ip() {
            IpAddr::V4(ip) if !ip.is_loopback() && !ip.is_unspecified() && !ip.is_link_local() => {
                Some((interface.name, ip))
            }
            _ => None,
        })
        .collect();
    if let Some(ip) = preferred {
        if candidates.iter().any(|(_, address)| *address == ip) {
            return Some(ip);
        }
    }
    if candidates.is_empty() {
        return None;
    }
    let route_ip = default_route_ipv4();
    candidates.sort_by_key(|(name, ip)| {
        let class = classify_interface(name);
        let physical = class != "virtual";
        let private = is_private_lan(*ip);
        let route = route_ip == Some(*ip);
        let kind_rank = match class {
            "ethernet" => 3u8,
            "wifi" => 2,
            "other" => 1,
            _ => 0,
        };
        (physical, private, route, kind_rank, u32::from(*ip))
    });
    Some(candidates.pop().expect("checked non-empty").1)
}

/// 两个 AirPlay 服务共用同一个设备 MAC（AirPlay 1 写进 `_raop._tcp` 服务名
/// 并参与 Apple-Challenge 签名，AirPlay 2 作为 `deviceid`）——由持久化的
/// 设备 ID 派生，保证每次启动都是同一台设备。
fn derive_mac(device_id: &str) -> [u8; 6] {
    let digest = Sha256::digest(format!("zerk-airplay-hardware:{device_id}").as_bytes());
    let mut mac = [0u8; 6];
    mac.copy_from_slice(&digest[..6]);
    mac[0] = (mac[0] | 0x02) & 0xfe;
    if mac.iter().all(|byte| *byte == 0) {
        mac[5] = 1;
    }
    mac
}

fn mac_hex(mac: [u8; 6]) -> String {
    mac.iter().map(|byte| format!("{byte:02X}")).collect()
}

#[derive(Debug)]
struct StartConfig {
    name: String,
    device_id: String,
    artwork_dir: PathBuf,
    identity_path: PathBuf,
    port1: u16,
    port2: u16,
    airplay1: bool,
    airplay2: bool,
    local_ip: Option<Ipv4Addr>,
}

fn parse_start_config(raw: &str) -> Result<StartConfig, String> {
    let value: Value = serde_json::from_str(raw).map_err(|error| format!("配置不是合法 JSON：{error}"))?;
    let name = json_str(&value, "name").unwrap_or("Zerk Play").to_owned();
    let device_id = json_str(&value, "device_id")
        .ok_or_else(|| "缺少设备身份 device_id".to_owned())?
        .to_owned();
    let artwork_dir = json_str(&value, "artwork_dir")
        .ok_or_else(|| "缺少封面缓存目录 artwork_dir".to_owned())?;
    let identity_path = json_str(&value, "identity_path")
        .ok_or_else(|| "缺少 AirPlay 2 身份文件路径 identity_path".to_owned())?;
    let port1 = match value.get("port1").and_then(Value::as_u64) {
        Some(port) if (1..=65535).contains(&port) => port as u16,
        Some(port) => return Err(format!("port1 超出端口范围：{port}")),
        None => 5000,
    };
    let port2 = match value.get("port2").and_then(Value::as_u64) {
        Some(port) if (1..=65535).contains(&port) => port as u16,
        Some(port) => return Err(format!("port2 超出端口范围：{port}")),
        None => 7000,
    };
    if port1 == port2 {
        return Err("port1 与 port2 不能相同".to_owned());
    }
    let airplay1 = value.get("airplay1").and_then(Value::as_bool).unwrap_or(true);
    let airplay2 = value.get("airplay2").and_then(Value::as_bool).unwrap_or(true);
    if !airplay1 && !airplay2 {
        return Err("AirPlay 1 与 AirPlay 2 至少要启用一个".to_owned());
    }
    let local_ip = match json_str(&value, "local_ip") {
        Some(text) => Some(
            text.parse::<Ipv4Addr>()
                .map_err(|error| format!("local_ip 不是合法 IPv4：{error}"))?,
        ),
        None => None,
    };
    Ok(StartConfig {
        name,
        device_id,
        artwork_dir: PathBuf::from(artwork_dir),
        identity_path: PathBuf::from(identity_path),
        port1,
        port2,
        airplay1,
        airplay2,
        local_ip,
    })
}

fn txt_properties(records: Vec<String>) -> HashMap<String, String> {
    records
        .into_iter()
        .filter_map(|record| {
            let (key, value) = record.split_once('=')?;
            Some((key.trim().to_owned(), value.to_owned()))
        })
        .collect()
}

fn host_label(name: &str, mac: [u8; 6]) -> String {
    let mut label = String::new();
    for ch in name.chars() {
        if ch.is_ascii_alphanumeric() {
            label.push(ch.to_ascii_lowercase());
        } else if !label.ends_with('-') && !label.is_empty() {
            label.push('-');
        }
        if label.len() >= 24 {
            break;
        }
    }
    while label.ends_with('-') {
        label.pop();
    }
    if label.is_empty() {
        label = "zerk-play".to_owned();
    }
    format!("{label}-{}", &mac_hex(mac)[6..].to_ascii_lowercase())
}

/// 根据请求首行判断是 AirPlay 2（`/info`、`/pair-setup`、`/fp-setup`、
/// HTTP/1.1 等）还是 AirPlay 1（RAOP：OPTIONS / ANNOUNCE / SETUP ...）。
///
/// 真实 iPad 通过 `_raop._tcp` 公布的端口（5000）发来的就是 AirPlay 2
/// 握手请求；统一入口按首行分派到对应的上游处理器。
fn looks_like_airplay2(first_line: &str) -> bool {
    let mut parts = first_line.split_whitespace();
    let method = parts.next().unwrap_or("");
    let target = parts.next().unwrap_or("");
    let protocol = parts.next().unwrap_or("");
    if protocol.eq_ignore_ascii_case("HTTP/1.1") {
        return true;
    }
    matches!(
        target,
        "/info" | "/pair-setup" | "/pair-verify" | "/fp-setup" | "/feedback" | "/command" | "/audioMode"
    ) || (method == "POST" && (target.starts_with("/pair-") || target.starts_with("/fp-")))
}

fn spawn_accept_loop(
    runtime: &tokio::runtime::Runtime,
    listener: tokio::net::TcpListener,
    port: u16,
    ctx1: Option<Arc<openairplay1::server::Context>>,
    ctx2: Option<Arc<openairplay2::server::Context>>,
    slot1: openairplay1::SessionSlot,
) {
    runtime.spawn(async move {
        loop {
            let (stream, peer) = match listener.accept().await {
                Ok(value) => value,
                Err(error) => {
                    enqueue_error("airplay", &format!("AirPlay 端口 {port} 监听失败：{error}"));
                    break;
                }
            };
            let ctx1 = ctx1.clone();
            let ctx2 = ctx2.clone();
            let slot1 = slot1.clone();
            tokio::spawn(async move {
                let mut peek = [0u8; 1024];
                let n = match tokio::time::timeout(
                    Duration::from_secs(10),
                    stream.peek(&mut peek),
                )
                .await
                {
                    Ok(Ok(n)) if n > 0 => n,
                    _ => return,
                };
                let head = String::from_utf8_lossy(&peek[..n]);
                let first_line = head.lines().next().unwrap_or("");
                let result = if looks_like_airplay2(first_line) {
                    match ctx2 {
                        Some(ctx) => {
                            openairplay2::server::handle_connection(stream, peer, ctx).await
                        }
                        None => return,
                    }
                } else {
                    match ctx1 {
                        Some(ctx) => {
                            openairplay1::server::handle_connection(stream, peer, ctx, None, slot1)
                                .await
                        }
                        None => return,
                    }
                };
                if let Err(error) = result {
                    log::debug!("airplay connection error: {error}");
                }
            });
        }
    });
}

fn register_service(
    mdns: &ServiceDaemon,
    service_type: &str,
    instance: &str,
    host: &str,
    ip: Ipv4Addr,
    port: u16,
    txt: Vec<String>,
) -> Result<(), String> {
    let info = ServiceInfo::new(
        service_type,
        instance,
        host,
        ip.to_string().as_str(),
        port,
        txt_properties(txt),
    )
    .map_err(|error| format!("构建 mDNS 服务记录失败（{service_type} / {instance}）：{error}"))?;
    mdns.register(info)
        .map_err(|error| format!("注册 mDNS 服务失败（{service_type} / {instance}）：{error}"))
}

static ARTWORK_SEQ: AtomicU64 = AtomicU64::new(0);

/// 把发送端推来的封面临时落盘，返回给 Dart 的本地封面服务去读；空数据或
/// `image/none` 表示清除封面。
/// 保存发送端推来的封面。iPad 每隔几百毫秒就会重发同一张封面并夹杂
/// `image/none`：`image/none`/空数据不改变序号（由 Dart 侧忽略，保持上一张
/// 封面），内容相同的 JPEG 也不重写文件、不递增序号，避免播放页反复重载。
fn store_artwork(dir: &Path, content_type: &str, data: &[u8]) -> (String, u64) {
    let current = ARTWORK_SEQ.load(Ordering::Relaxed);
    if data.is_empty() || content_type.eq_ignore_ascii_case("image/none") {
        return (String::new(), current);
    }
    let _ = std::fs::create_dir_all(dir);
    let path = dir.join("airplay_cover");
    let path_text = path.to_string_lossy().into_owned();
    if let Ok(existing) = std::fs::read(&path) {
        if existing == data {
            return (path_text, current);
        }
    }
    let seq = ARTWORK_SEQ.fetch_add(1, Ordering::Relaxed) + 1;
    match std::fs::write(&path, data) {
        Ok(()) => (path_text, seq),
        Err(_) => (String::new(), seq),
    }
}

/// 规范发送端元数据。iPad 在歌词视图下会把当前歌词行放在 `minm`（title），
/// 把「歌名 — 歌手」放在 `asar`（artist）且 `asal`（album）为空；此时真实
/// 歌名/歌手应从 `artist` 拆出，丢弃会不断变化的歌词行，否则标题每秒都在
/// 变、匹配歌词和封面也会被反复重置。
fn normalize_metadata(
    title: Option<String>,
    artist: Option<String>,
    album: Option<String>,
) -> (Option<String>, Option<String>, Option<String>) {
    let album_empty = album.as_deref().is_none_or(|value| value.trim().is_empty());
    if album_empty {
        if let Some(raw_artist) = artist.as_deref() {
            for sep in [" — ", " – "] {
                if let Some((song, performer)) = raw_artist.split_once(sep) {
                    let song = song.trim();
                    let performer = performer.trim();
                    if !song.is_empty() && !performer.is_empty() {
                        return (
                            Some(song.to_owned()),
                            Some(performer.to_owned()),
                            album,
                        );
                    }
                }
            }
        }
    }
    (title, artist, album)
}

fn json_str_value(value: Option<String>) -> String {
    value.unwrap_or_default()
}

fn forward_event1(event: Event1, artwork_dir: &Path) {
    let payload = match event {
        Event1::SessionStarted { rate, channels, peer } => json!({
            "event": "session_started",
            "protocol": "airplay1",
            "rate": rate,
            "channels": channels,
            "peer": peer.to_string(),
        }),
        Event1::Volume { db } => json!({
            "event": "volume",
            "protocol": "airplay1",
            "db": db,
        }),
        Event1::Metadata { title, artist, album } => json!({
            "event": "metadata",
            "protocol": "airplay1",
            "title": json_str_value(title),
            "artist": json_str_value(artist),
            "album": json_str_value(album),
        }),
        Event1::Artwork { content_type, data } => {
            let (path, seq) = store_artwork(artwork_dir, &content_type, &data);
            json!({
                "event": "artwork",
                "protocol": "airplay1",
                "content_type": content_type,
                "path": path,
                "seq": seq,
            })
        }
        Event1::Progress { elapsed, duration } => json!({
            "event": "progress",
            "protocol": "airplay1",
            "elapsed_ms": elapsed.as_millis() as u64,
            "duration_ms": duration.as_millis() as u64,
        }),
        Event1::Flushed => json!({
            "event": "flushed",
            "protocol": "airplay1",
        }),
        Event1::SessionEnded => json!({
            "event": "session_ended",
            "protocol": "airplay1",
        }),
        _ => return,
    };
    enqueue_json(payload);
}

fn forward_event2(event: Event2, artwork_dir: &Path) {
    let payload = match event {
        Event2::SessionStarted { rate, channels, peer } => json!({
            "event": "session_started",
            "protocol": "airplay2",
            "rate": rate,
            "channels": channels,
            "peer": peer.to_string(),
        }),
        Event2::Volume { db } => json!({
            "event": "volume",
            "protocol": "airplay2",
            "db": db,
        }),
        Event2::Metadata { title, artist, album } => {
            let (title, artist, album) = normalize_metadata(title, artist, album);
            json!({
                "event": "metadata",
                "protocol": "airplay2",
                "title": json_str_value(title),
                "artist": json_str_value(artist),
                "album": json_str_value(album),
            })
        }
        Event2::Artwork { content_type, data } => {
            let (path, seq) = store_artwork(artwork_dir, &content_type, &data);
            json!({
                "event": "artwork",
                "protocol": "airplay2",
                "content_type": content_type,
                "path": path,
                "seq": seq,
            })
        }
        Event2::Progress { elapsed, duration } => json!({
            "event": "progress",
            "protocol": "airplay2",
            "elapsed_ms": elapsed.as_millis() as u64,
            "duration_ms": duration.as_millis() as u64,
        }),
        Event2::Paused(paused) => json!({
            "event": "paused",
            "protocol": "airplay2",
            "paused": paused,
        }),
        Event2::Flushed => json!({
            "event": "flushed",
            "protocol": "airplay2",
        }),
        Event2::SessionEnded => json!({
            "event": "session_ended",
            "protocol": "airplay2",
        }),
        _ => return,
    };
    enqueue_json(payload);
}

/// 启动 AirPlay 1 / AirPlay 2 接收器。成功返回 NULL；失败返回需要释放的错误字符串。
#[no_mangle]
pub extern "C" fn zerk_airplay_start(config_json: *const c_char) -> *mut c_char {
    let result = (|| -> Result<(), String> {
        let raw = cstr_to_string(config_json)?;
        let config = parse_start_config(&raw)?;
        stop_active();

        let ip = select_local_ipv4(config.local_ip)
            .ok_or_else(|| "没有找到可用的局域网 IPv4 地址".to_owned())?;
        let mac = derive_mac(&config.device_id);
        std::fs::create_dir_all(&config.artwork_dir)
            .map_err(|error| format!("创建封面缓存目录失败：{error}"))?;
        init_logging(&config.artwork_dir);
        log::info!(
            "starting airplay receiver name={:?} ip={ip} mac={} ports={}/{}",
            config.name,
            mac_hex(mac),
            config.port1,
            config.port2
        );

        let mdns = ServiceDaemon::new().map_err(|error| format!("启动 mDNS 服务失败：{error}"))?;
        let host = format!("{}.local.", host_label(&config.name, mac));
        let artwork_dir = Arc::new(config.artwork_dir.clone());

        let runtime = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .thread_name("zerk-airplay")
            .enable_all()
            .build()
            .map_err(|error| format!("创建异步运行时失败：{error}"))?;

        let mut ctx1: Option<Arc<openairplay1::server::Context>> = None;
        let mut ctx2: Option<Arc<openairplay2::server::Context>> = None;
        let mut remote2: Option<openairplay2::RemoteControl> = None;
        let mut raop_instance = String::new();
        let mut raop_txt: Vec<String> = Vec::new();
        let mut airplay2_txt: Option<Vec<String>> = None;
        let mut listen_ports: Vec<u16> = Vec::new();
        let slot1 = openairplay1::SessionSlot::new();

        if config.airplay1 {
            let receiver = Receiver1::builder()
                .name(config.name.clone())
                .port(config.port1)
                .mac(mac)
                .advertise(false)
                .build()
                .map_err(|error| format!("构建 AirPlay 1 接收器失败：{error}"))?;
            raop_instance = receiver.config().service_name();
            raop_txt = receiver.txt_records();
            let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel::<Event1>();
            let dir = Arc::clone(&artwork_dir);
            runtime.spawn(async move {
                while let Some(event) = rx.recv().await {
                    forward_event1(event, &dir);
                }
            });
            let factory: openairplay1::SinkFactory =
                Arc::new(|rate, channels| Box::new(Sink1(AudioOutput::new(rate, channels))));
            ctx1 = Some(Arc::new(openairplay1::server::Context {
                config: receiver.config().clone(),
                sink_factory: factory,
                events: tx,
            }));
            listen_ports.push(config.port1);
        }

        if config.airplay2 {
            let receiver = Receiver2::builder()
                .name(config.name.clone())
                .port(config.port2)
                .mac(mac)
                .identity_path(config.identity_path.clone())
                .advertise(false)
                .build()
                .map_err(|error| format!("构建 AirPlay 2 接收器失败：{error}"))?;
            airplay2_txt = Some(receiver.txt_records());
            let identity = receiver.identity().clone();
            let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel::<Event2>();
            let dir = Arc::clone(&artwork_dir);
            runtime.spawn(async move {
                while let Some(event) = rx.recv().await {
                    forward_event2(event, &dir);
                }
            });
            let factory: openairplay2::SinkFactory =
                Arc::new(|rate, channels| Box::new(Sink2(AudioOutput::new(rate, channels))));
            let remote = openairplay2::RemoteControl::new();
            remote2 = Some(remote.clone());
            ctx2 = Some(Arc::new(openairplay2::server::Context {
                config: receiver.config().clone(),
                identity,
                sink_factory: factory,
                events: tx,
                remote,
            }));
            listen_ports.push(config.port2);
        }
        if ctx1.is_none() && ctx2.is_none() {
            return Err("AirPlay 1 与 AirPlay 2 都没有启用".to_owned());
        }

        // `_raop._tcp` 带上 AirPlay 2 的 TXT 键（features / pk / pi / flags 等），
        // 与真实 AirPlay 2 音箱一致；iPad 会经这个服务发起 AirPlay 2 握手。
        if config.airplay1 {
            let mut txt = airplay2_txt.clone().unwrap_or_default();
            txt.extend(raop_txt);
            register_service(
                &mdns,
                "_raop._tcp.local.",
                &raop_instance,
                &host,
                ip,
                config.port1,
                txt,
            )?;
        }
        if config.airplay2 {
            register_service(
                &mdns,
                "_airplay._tcp.local.",
                &config.name,
                &host,
                ip,
                config.port2,
                airplay2_txt.unwrap_or_default(),
            )?;
        }

        // 两个端口都接受 AirPlay 1 / AirPlay 2 请求，按首行分派：iPad 经
        // `_raop._tcp` 连 5000 端口发的是 AirPlay 2 握手，旧版直接给了 501。
        for port in listen_ports {
            let listener = runtime
                .block_on(async {
                    tokio::net::TcpListener::bind((Ipv4Addr::UNSPECIFIED, port)).await
                })
                .map_err(|error| format!("监听 AirPlay 端口 {port} 失败：{error}"))?;
            spawn_accept_loop(
                &runtime,
                listener,
                port,
                ctx1.clone(),
                ctx2.clone(),
                slot1.clone(),
            );
        }

        let runtime_handle = runtime.handle().clone();
        *lock_slot() = Some(ActiveReceivers {
            runtime: Some(runtime),
            mdns: Some(mdns),
            remote: remote2,
            runtime_handle: Some(runtime_handle),
        });
        enqueue_json(json!({
            "event": "ready",
            "name": config.name,
            "address": ip.to_string(),
            "mac": mac_hex(mac),
            "port1": config.port1,
            "port2": config.port2,
            "airplay1": config.airplay1,
            "airplay2": config.airplay2,
        }));
        Ok(())
    })();
    match result {
        Ok(()) => std::ptr::null_mut(),
        Err(message) => {
            stop_active();
            to_c_string(message)
        }
    }
}

/// 停止接收器（幂等）。
#[no_mangle]
pub extern "C" fn zerk_airplay_stop() {
    stop_active();
}

/// 把界面上的反控命令名映射成 MediaRemote 命令编号。
fn parse_remote_command(name: &str) -> Option<u32> {
    match name {
        "play" | "0" => Some(openairplay2::COMMAND_PLAY),
        "pause" | "1" => Some(openairplay2::COMMAND_PAUSE),
        "toggle" | "toggleplaypause" | "playpause" | "2" => {
            Some(openairplay2::COMMAND_TOGGLE_PLAY_PAUSE)
        }
        "stop" | "3" => Some(openairplay2::COMMAND_STOP),
        "next" | "nextitem" | "nexttrack" | "4" => Some(openairplay2::COMMAND_NEXT_TRACK),
        "previous" | "prev" | "previtem" | "previoustrack" | "5" => {
            Some(openairplay2::COMMAND_PREVIOUS_TRACK)
        }
        _ => None,
    }
}

/// 把 `seek:<毫秒>` 解析成目标播放位置（毫秒）。
fn parse_seek_command(name: &str) -> Option<u64> {
    let raw = name.strip_prefix("seek:")?.trim();
    raw.parse::<u64>().ok()
}

/// 向当前 AirPlay 2 发送端（iPad / iPhone）发反向控制命令。
///
/// 通过 sender 的加密事件通道发送 MediaRemote `sendMediaRemoteCommand`：
/// `play` / `pause` / `toggle` / `stop` / `next` / `previous`，以及
/// `seek:<毫秒>`（`SeekToPlaybackPosition`）。
/// `exit` / `disconnect` 表示「退出投屏」：先发暂停让 iPad 停止播放，稍后
/// 断开当前 AirPlay 控制连接（发送端随之结束投屏，接收器继续待机）。
/// 返回 0 表示命令已交给发送通道；`-1` 空指针、`-2` 非 UTF-8、`-3` 接收器
/// 未运行（或未启用 AirPlay 2）、`-4` 未知命令、`-5` 当前没有可用的
/// AirPlay 2 发送端事件通道。
#[no_mangle]
pub extern "C" fn zerk_airplay_command(command: *const c_char) -> i32 {
    if command.is_null() {
        return -1;
    }
    // SAFETY: 调用方保证传入以 NUL 结尾的 UTF-8 字符串。
    let Ok(raw) = unsafe { CStr::from_ptr(command) }.to_str() else {
        return -2;
    };
    let name = raw.trim().to_ascii_lowercase();
    let (remote, handle) = {
        let guard = lock_slot();
        match guard.as_ref() {
            Some(active) => (active.remote.clone(), active.runtime_handle.clone()),
            None => (None, None),
        }
    };
    let Some(remote) = remote else {
        return -3;
    };

    if matches!(name.as_str(), "exit" | "disconnect" | "quit") {
        // 先让 iPad 暂停（多数音乐 App 支持命令 1），等事件通道把加密包写出去
        // 后再断开控制连接；否则包还没发完连接就没了。
        let _ = remote.send_media_remote_command(openairplay2::COMMAND_PAUSE);
        match handle {
            Some(handle) => {
                handle.spawn(async move {
                    tokio::time::sleep(Duration::from_millis(200)).await;
                    remote.disconnect_all();
                });
            }
            None => remote.disconnect_all(),
        }
        return 0;
    }

    let Some(number) = parse_remote_command(&name) else {
        if let Some(position_ms) = parse_seek_command(&name) {
            return if remote.send_seek(position_ms) { 0 } else { -5 };
        }
        return -4;
    };
    if remote.send_media_remote_command(number) {
        0
    } else {
        -5
    }
}

/// 取一条排队的事件 JSON。没有事件返回 NULL；非 NULL 必须用
/// `zerk_airplay_free_string` 释放。
#[no_mangle]
pub extern "C" fn zerk_airplay_poll_event() -> *mut c_char {
    let next = lock_queue().pop_front();
    match next {
        Some(text) => to_c_string(text),
        None => std::ptr::null_mut(),
    }
}

/// 释放本库返回的字符串。
#[no_mangle]
pub extern "C" fn zerk_airplay_free_string(pointer: *mut c_char) {
    if !pointer.is_null() {
        // SAFETY: 只接受本库 to_c_string 产出的指针。
        unsafe {
            drop(CString::from_raw(pointer));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parse_config_defaults_and_validation() {
        let config = parse_start_config(
            r#"{"name":"客厅","device_id":"dev-1","artwork_dir":"/tmp/a","identity_path":"/tmp/id"}"#,
        )
        .unwrap();
        expect_fields(&config);

        assert!(parse_start_config("not json").is_err());
        assert!(parse_start_config(r#"{"name":"x"}"#).is_err());
        assert!(parse_start_config(
            r#"{"device_id":"d","artwork_dir":"/tmp/a","identity_path":"/tmp/id","port1":7000,"port2":7000}"#
        )
        .is_err());
        assert!(parse_start_config(
            r#"{"device_id":"d","artwork_dir":"/tmp/a","identity_path":"/tmp/id","airplay1":false,"airplay2":false}"#
        )
        .is_err());
        assert!(parse_start_config(
            r#"{"device_id":"d","artwork_dir":"/tmp/a","identity_path":"/tmp/id","local_ip":"nope"}"#
        )
        .is_err());
    }

    fn expect_fields(config: &StartConfig) {
        assert_eq!(config.name, "客厅");
        assert_eq!(config.device_id, "dev-1");
        assert!(config.airplay1 && config.airplay2);
        assert_eq!(config.port1, 5000);
        assert_eq!(config.port2, 7000);
        assert!(config.local_ip.is_none());
    }

    #[test]
    fn mac_is_stable_and_locally_administered() {
        let a = derive_mac("device-1");
        let b = derive_mac("device-1");
        let c = derive_mac("device-2");
        assert_eq!(a, b);
        assert_ne!(a, c);
        assert_eq!(a[0] & 0x02, 0x02);
        assert_eq!(a[0] & 0x01, 0);
        assert_eq!(mac_hex(a).len(), 12);
    }

    #[test]
    fn artwork_is_written_deduplicated_and_cleared() {
        let dir = std::env::temp_dir().join(format!("zerk-airplay-test-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let (path, seq1) = store_artwork(&dir, "image/jpeg", &[1, 2, 3, 4]);
        assert!(!path.is_empty());
        assert_eq!(std::fs::read(&path).unwrap(), vec![1, 2, 3, 4]);
        // 同一张封面重复推送：不重写文件，序号不变（避免播放页反复重载闪烁）。
        let (path_same, seq_same) = store_artwork(&dir, "image/jpeg", &[1, 2, 3, 4]);
        assert_eq!(path_same, path);
        assert_eq!(seq_same, seq1);
        // image/none：路径为空但序号不前进（Dart 侧据此保持上一张封面）。
        let (path_none, seq_none) = store_artwork(&dir, "image/none", &[]);
        assert_eq!(path_none, "");
        assert_eq!(seq_none, seq1);
        // 换封面才会递增序号。
        let (_, seq2) = store_artwork(&dir, "image/jpeg", &[9, 9, 9]);
        assert!(seq2 > seq1);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn lyrics_view_metadata_falls_back_to_artist_line() {
        // 真实 iPad 歌词视图：minm=歌词行，asar=「歌名 — 歌手」，album 为空。
        let (title, artist, album) = normalize_metadata(
            Some("I won't know what to do".into()),
            Some("To Be Happy — 欧阳娜娜".into()),
            Some(String::new()),
        );
        assert_eq!(title.as_deref(), Some("To Be Happy"));
        assert_eq!(artist.as_deref(), Some("欧阳娜娜"));
        assert_eq!(album.as_deref(), Some(""));

        // 完整元数据（含专辑）原样保留。
        let (title, artist, album) = normalize_metadata(
            Some("To Be Happy".into()),
            Some("欧阳娜娜".into()),
            Some("NANA I".into()),
        );
        assert_eq!(title.as_deref(), Some("To Be Happy"));
        assert_eq!(artist.as_deref(), Some("欧阳娜娜"));
        assert_eq!(album.as_deref(), Some("NANA I"));

        // 没有分隔符时保持原样。
        let (title, artist, _) = normalize_metadata(
            Some("晴天".into()),
            Some("周杰伦".into()),
            Some(String::new()),
        );
        assert_eq!(title.as_deref(), Some("晴天"));
        assert_eq!(artist.as_deref(), Some("周杰伦"));
    }

    #[test]
    fn txt_records_split_into_properties() {
        let props = txt_properties(vec!["txtvers=1".into(), "cn=0,1".into(), "bad".into()]);
        assert_eq!(props.get("txtvers").map(String::as_str), Some("1"));
        assert_eq!(props.get("cn").map(String::as_str), Some("0,1"));
        assert_eq!(props.len(), 2);
    }

    #[test]
    fn start_accepts_ipv4_and_serves_info() {
        let dir = std::env::temp_dir().join(format!("zerk-airplay-it-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let config = json!({
            "name": "IT Room",
            "device_id": "integration-device",
            "artwork_dir": dir.join("art").to_string_lossy(),
            "identity_path": dir.join("identity").to_string_lossy(),
            "port1": 50123,
            "port2": 50124,
        });
        let raw = CString::new(config.to_string()).unwrap();
        let err = zerk_airplay_start(raw.as_ptr());
        struct Stop(PathBuf);
        impl Drop for Stop {
            fn drop(&mut self) {
                zerk_airplay_stop();
                let _ = std::fs::remove_dir_all(&self.0);
            }
        }
        let _stop = Stop(dir);
        if !err.is_null() {
            let message = unsafe { CStr::from_ptr(err) }.to_string_lossy().into_owned();
            zerk_airplay_free_string(err);
            panic!("start failed: {message}");
        }

        // port2：AirPlay 2 控制端口必须接受 IPv4，并响应 /info。
        let mut stream = std::net::TcpStream::connect(("127.0.0.1", 50124)).expect("connect port2");
        use std::io::{Read, Write};
        stream
            .set_read_timeout(Some(Duration::from_secs(5)))
            .unwrap();
        stream
            .write_all(b"GET /info RTSP/1.0\r\nCSeq: 1\r\n\r\n")
            .unwrap();
        let mut buf = [0u8; 1024];
        let n = stream.read(&mut buf).expect("read info");
        let response = String::from_utf8_lossy(&buf[..n]);
        assert!(response.starts_with("RTSP/1.0 200"), "unexpected info response: {response}");
        drop(stream);

        // port1：AirPlay 1 RTSP 端口同样接受 IPv4。
        let mut stream = std::net::TcpStream::connect(("127.0.0.1", 50123)).expect("connect port1");
        stream
            .set_read_timeout(Some(Duration::from_secs(5)))
            .unwrap();
        stream
            .write_all(b"OPTIONS * RTSP/1.0\r\nCSeq: 1\r\n\r\n")
            .unwrap();
        let n = stream.read(&mut buf).expect("read options");
        let response = String::from_utf8_lossy(&buf[..n]);
        assert!(response.starts_with("RTSP/1.0 200"), "unexpected options response: {response}");
        drop(stream);

        // port1 上的 AirPlay 2 握手（真实 iPad 走 `_raop._tcp` 5000 端口）
        // 必须分派给 AirPlay 2 处理器，而不是被 AirPlay 1 回 501。
        let mut stream =
            std::net::TcpStream::connect(("127.0.0.1", 50123)).expect("connect port1 ap2");
        stream
            .set_read_timeout(Some(Duration::from_secs(5)))
            .unwrap();
        stream
            .write_all(b"GET /info RTSP/1.0\r\nCSeq: 1\r\n\r\n")
            .unwrap();
        let n = stream.read(&mut buf).expect("read info on port1");
        let response = String::from_utf8_lossy(&buf[..n]);
        assert!(
            response.starts_with("RTSP/1.0 200") && response.contains("application/x-apple-binary-plist"),
            "unexpected info response on port1: {response}"
        );
    }

    #[test]
    fn airplay2_requests_are_detected_by_first_line() {
        assert!(looks_like_airplay2("GET /info RTSP/1.0"));
        assert!(looks_like_airplay2("POST /pair-setup RTSP/1.0"));
        assert!(looks_like_airplay2("POST /fp-setup RTSP/1.0"));
        assert!(looks_like_airplay2("GET /info HTTP/1.1"));
        assert!(!looks_like_airplay2("OPTIONS * RTSP/1.0"));
        assert!(!looks_like_airplay2("ANNOUNCE rtsp://192.168.1.2/1 RTSP/1.0"));
        assert!(!looks_like_airplay2("SETUP rtsp://192.168.1.2/1 RTSP/1.0"));
        assert!(!looks_like_airplay2(""));
    }

    #[test]
    fn remote_command_names_map_to_mediaremote_numbers() {
        assert_eq!(parse_remote_command("play"), Some(openairplay2::COMMAND_PLAY));
        assert_eq!(parse_remote_command("pause"), Some(openairplay2::COMMAND_PAUSE));
        assert_eq!(
            parse_remote_command("toggle"),
            Some(openairplay2::COMMAND_TOGGLE_PLAY_PAUSE)
        );
        assert_eq!(
            parse_remote_command("next"),
            Some(openairplay2::COMMAND_NEXT_TRACK)
        );
        assert_eq!(
            parse_remote_command("previous"),
            Some(openairplay2::COMMAND_PREVIOUS_TRACK)
        );
        assert_eq!(parse_remote_command("stop"), Some(openairplay2::COMMAND_STOP));
        assert_eq!(parse_remote_command("unknown"), None);
        assert_eq!(parse_seek_command("seek:93500"), Some(93_500));
        assert_eq!(parse_seek_command("seek:0"), Some(0));
        assert_eq!(parse_seek_command("seek:"), None);
        assert_eq!(parse_seek_command("seek:abc"), None);
        assert_eq!(parse_seek_command("play"), None);
        // 没有启动接收器时，FFI 反控命令安全返回错误码而不是崩溃。
        assert!(zerk_airplay_command(std::ptr::null()) < 0);
        let name = CString::new("toggle").unwrap();
        assert!(zerk_airplay_command(name.as_ptr()) < 0);
    }

    #[test]
    fn host_label_is_dns_friendly() {
        let mac = [0x02, 0xaa, 0xbb, 0xcc, 0xdd, 0xee];
        assert_eq!(host_label("Living Room", mac), "living-room-ccddee");
        assert_eq!(host_label("客厅", mac), "zerk-play-ccddee");
        let label = host_label("这是一个特别特别特别特别长的设备名字", mac);
        assert!(label.len() <= 24 + 1 + 6);
    }
}
