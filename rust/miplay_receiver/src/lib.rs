//! Zerk Play 的小米妙播接收 FFI 包装。
//!
//! 真正的协议实现（Lyra/mDNS 发现、控制通道、RTSP/RTP、AES-GCM、AAC 解码与
//! 声卡输出）在 `third_party/miplay_sdk`（来自 FusionPlay-Android，AGPL-3.0-only）。
//! 这里只做三件事：
//!   1. 从 Dart 拿设备名 / 身份 / 可选网卡，挑一张局域网 IPv4 网卡（默认路由优先，
//!      排除虚拟网卡），生成稳定的本机 MAC 兜底；
//!   2. 启动 / 停止接收器，暴露控制指令（暂停、切歌、跳转、静音输出）；
//!   3. 把 SDK 的事件 JSON 过滤后放进进程内队列，等 Dart 来取。
//!
//! FFI 约定（Dart 侧 `lib/services/miplay/miplay_ffi.dart` 对应）：
//!   - `zerk_miplay_start(json)`：返回 NULL 表示成功，否则是 `malloc` 出来的
//!     UTF-8 错误文本（用 `zerk_miplay_free_string` 释放）。
//!   - `zerk_miplay_poll_event()`：取一条事件 JSON，没有事件返回 NULL；返回的字符串
//!     同样用 `zerk_miplay_free_string` 释放。
//!   - `zerk_miplay_control("pause" | "resume" | "toggle" | "previous" | "next"
//!     | "seek:<ms>" | "volume:<0-100>" | "suspend" | "unsuspend")`：同上返回约定。
//!
//! 不用 C 回调：SDK 的事件来自它自己的线程，回调进 Dart 要么跨线程调
//! `NativeCallable.isolateLocal`（不允许），要么用 `NativeCallable.listener`
//! 异步派发——那时 Rust 栈上的字符串早已释放。轮询队列没有生命周期问题。

use fusionplay_miplay_sdk::{
    MediaAction, MiPlayDeviceType, MiPlayReceiver, ReceiverConfig, ReceiverController,
    ReceiverIdentity,
};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::collections::VecDeque;
use std::ffi::{CStr, CString};
use std::net::{IpAddr, Ipv4Addr, UdpSocket};
use std::os::raw::c_char;
use std::sync::{Mutex, MutexGuard, OnceLock};
use std::thread;
use std::time::Duration;

struct ActiveReceiver {
    receiver: MiPlayReceiver,
}

impl ActiveReceiver {
    fn controller(&self) -> ReceiverController {
        self.receiver.controller()
    }
}

fn slot() -> &'static Mutex<Option<ActiveReceiver>> {
    static SLOT: OnceLock<Mutex<Option<ActiveReceiver>>> = OnceLock::new();
    SLOT.get_or_init(|| Mutex::new(None))
}

fn lock_slot() -> MutexGuard<'static, Option<ActiveReceiver>> {
    slot().lock().unwrap_or_else(|poisoned| poisoned.into_inner())
}

fn event_queue() -> &'static Mutex<VecDeque<String>> {
    static QUEUE: OnceLock<Mutex<VecDeque<String>>> = OnceLock::new();
    QUEUE.get_or_init(|| Mutex::new(VecDeque::new()))
}

fn lock_queue() -> MutexGuard<'static, VecDeque<String>> {
    event_queue().lock().unwrap_or_else(|poisoned| poisoned.into_inner())
}

fn clear_events() {
    lock_queue().clear();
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

fn to_c_string(message: impl Into<String>) -> *mut c_char {
    let text = message.into();
    let cleaned: String = text.chars().filter(|c| *c != '\0').collect();
    CString::new(cleaned)
        .unwrap_or_else(|_| CString::new("unknown error").expect("static"))
        .into_raw()
}

/// 停止当前接收器并给它一点时间释放 8899 / 55982 / mDNS 套接字。
fn stop_active() {
    clear_events();
    let previous = lock_slot().take();
    if let Some(active) = previous {
        active.receiver.controller().stop();
        drop(active);
        // Lyra / 控制监听线程每 50ms 检查一次退出标志；等它们真正 drop 套接字，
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
    // 连一个 UDP 套接字不会真的发包，只是让系统按路由表选出本机源地址。
    let socket = UdpSocket::bind((Ipv4Addr::UNSPECIFIED, 0)).ok()?;
    socket.connect((Ipv4Addr::new(223, 5, 5, 5), 80)).ok()?;
    match socket.local_addr().ok()?.ip() {
        IpAddr::V4(ip) if !ip.is_loopback() && !ip.is_unspecified() => Some(ip),
        _ => None,
    }
}

struct SelectedInterface {
    local_ip: Ipv4Addr,
    interface_name: String,
}

fn select_interface(
    preferred_ip: Option<Ipv4Addr>,
    preferred_name: Option<&str>,
) -> Result<SelectedInterface, String> {
    let interfaces = if_addrs::get_if_addrs().map_err(|error| format!("枚举网络接口失败：{error}"))?;
    let mut candidates: Vec<(String, Ipv4Addr)> = interfaces
        .into_iter()
        .filter_map(|interface| match interface.ip() {
            IpAddr::V4(ip) if !ip.is_loopback() && !ip.is_unspecified() && !ip.is_link_local() => {
                Some((interface.name, ip))
            }
            _ => None,
        })
        .collect();
    if candidates.is_empty() {
        return Err("没有找到可用的局域网 IPv4 地址".to_owned());
    }
    if let Some(ip) = preferred_ip {
        if let Some((name, found)) = candidates
            .iter()
            .find(|(_, address)| *address == ip)
            .cloned()
        {
            return Ok(SelectedInterface {
                local_ip: found,
                interface_name: name,
            });
        }
    }
    if let Some(name) = preferred_name {
        if let Some((found_name, ip)) = candidates
            .iter()
            .find(|(candidate, _)| candidate.eq_ignore_ascii_case(name))
            .cloned()
        {
            return Ok(SelectedInterface {
                local_ip: ip,
                interface_name: found_name,
            });
        }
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
    let (name, ip) = candidates.pop().expect("checked non-empty");
    Ok(SelectedInterface {
        local_ip: ip,
        interface_name: name,
    })
}

fn normalize_mac(value: &str) -> Option<String> {
    let compact: String = value
        .chars()
        .filter(|c| c.is_ascii_hexdigit())
        .collect::<String>()
        .to_ascii_uppercase();
    if compact.len() != 12
        || compact == "000000000000"
        || compact == "FFFFFFFFFFFF"
        || compact == "020000000000"
    {
        return None;
    }
    let first = u8::from_str_radix(&compact[..2], 16).ok()?;
    if first & 1 != 0 {
        return None;
    }
    Some(compact)
}

fn read_sysfs_mac(interface_name: &str) -> Option<String> {
    if interface_name.is_empty()
        || interface_name == "."
        || interface_name == ".."
        || interface_name.contains(['/', '\\'])
    {
        return None;
    }
    let text = std::fs::read_to_string(
        std::path::Path::new("/sys/class/net")
            .join(interface_name)
            .join("address"),
    )
    .ok()?;
    normalize_mac(text.trim())
}

/// 妙播的 Mi Connect 发现记录要求带 6 字节 MAC（否则手机跨有线/无线桥接时
/// 可能拿不到邻居表）。安卓读 sysfs，桌面上等不到时由身份派生一个固定的
/// 本地管理单播地址，保证两次启动是同一台设备。
fn hardware_address(interface_name: &str, idm_instance_id: &str) -> String {
    if let Some(mac) = read_sysfs_mac(interface_name) {
        return mac;
    }
    let digest = Sha256::digest(format!("zerk-miplay-hardware:{idm_instance_id}").as_bytes());
    let mut address = [0u8; 6];
    address.copy_from_slice(&digest[..6]);
    address[0] = (address[0] | 0x02) & 0xfe;
    address.iter().map(|byte| format!("{byte:02X}")).collect()
}

fn parse_device_type(value: Option<u64>) -> MiPlayDeviceType {
    match value {
        Some(4) => MiPlayDeviceType::Speaker,
        Some(16) => MiPlayDeviceType::DisplaySpeaker,
        Some(18) => MiPlayDeviceType::Tablet,
        Some(5) => MiPlayDeviceType::Vehicle,
        _ => MiPlayDeviceType::Television,
    }
}

#[derive(Debug)]
struct StartConfig {
    name: String,
    identity: ReceiverIdentity,
    local_ip: Ipv4Addr,
    interface_name: String,
    hardware_address: String,
    initial_volume_percent: u32,
    device_type: MiPlayDeviceType,
}

fn parse_start_config(raw: &str) -> Result<StartConfig, String> {
    let value: Value = serde_json::from_str(raw).map_err(|error| format!("配置不是合法 JSON：{error}"))?;
    let name = json_str(&value, "name")
        .map(str::to_owned)
        .unwrap_or_else(|| "Zerk Play".to_owned());
    let idm = json_str(&value, "idm_instance_id")
        .ok_or_else(|| "缺少设备身份 idm_instance_id".to_owned())?;
    let lyra = json_str(&value, "lyra_instance_id")
        .ok_or_else(|| "缺少设备身份 lyra_instance_id".to_owned())?;
    let media = json_str(&value, "media_device_id")
        .ok_or_else(|| "缺少设备身份 media_device_id".to_owned())?;
    let preferred_ip = match json_str(&value, "local_ip") {
        Some(text) => Some(
            text.parse::<Ipv4Addr>()
                .map_err(|error| format!("local_ip 不是合法 IPv4：{error}"))?,
        ),
        None => None,
    };
    let preferred_name = json_str(&value, "interface_name");
    let selected = select_interface(preferred_ip, preferred_name)?;
    let explicit_mac = json_str(&value, "hardware_address").and_then(normalize_mac);
    let mac = explicit_mac.unwrap_or_else(|| hardware_address(&selected.interface_name, idm));
    let volume = value
        .get("initial_volume_percent")
        .and_then(Value::as_u64)
        .map(|percent| percent.min(100) as u32)
        .unwrap_or(50);
    let device_type = parse_device_type(value.get("device_type").and_then(Value::as_u64));
    Ok(StartConfig {
        name,
        identity: ReceiverIdentity::new(idm, lyra, media),
        local_ip: selected.local_ip,
        interface_name: selected.interface_name,
        hardware_address: mac,
        initial_volume_percent: volume,
        device_type,
    })
}

fn should_forward(event: &str) -> bool {
    matches!(
        event,
        "receiver_ready"
            | "interconnect_stage"
            | "playback_state"
            | "media_info"
            | "progress"
            | "volume"
            | "stream_started"
            | "stream_stopped"
            | "media_channel_closed"
            | "media_session_replaced"
            | "status"
            | "error"
            | "warning"
            | "source_info"
            | "play_source"
    )
}

/// 去掉体积大、Flutter 侧用不到的字段（source_info.raw / play_source.context）。
fn trim_event(value: &Value, name: &str) -> Value {
    match name {
        "source_info" => json!({
            "event": "source_info",
            "source_name": value.get("source_name").cloned().unwrap_or(Value::Null),
        }),
        "play_source" => json!({
            "event": "play_source",
            "source": value.get("source").cloned().unwrap_or(Value::Null),
        }),
        _ => value.clone(),
    }
}

/// 过滤并序列化一条 SDK 事件；不需要转发的事件返回 None。
fn forward_payload(value: &Value) -> Option<String> {
    let name = value.get("event").and_then(Value::as_str).unwrap_or_default();
    if !should_forward(name) {
        return None;
    }
    let payload = trim_event(value, name);
    serde_json::to_string(&payload).ok()
}

/// 启动小米妙播接收器。成功返回 NULL；失败返回需要释放的错误字符串。
#[no_mangle]
pub extern "C" fn zerk_miplay_start(config_json: *const c_char) -> *mut c_char {
    let result = (|| -> Result<(), String> {
        let raw = cstr_to_string(config_json)?;
        let config = parse_start_config(&raw)?;
        stop_active();
        let events: fusionplay_miplay_sdk::EventEmitter = std::sync::Arc::new(move |value: Value| {
            if let Some(text) = forward_payload(&value) {
                enqueue_event(text);
            }
        });
        let receiver_config = ReceiverConfig::new(
            config.name,
            config.identity,
            config.local_ip,
            config.interface_name,
        )
        .with_device_type(config.device_type)
        .with_hardware_address(Some(config.hardware_address))
        .with_initial_volume_percent(config.initial_volume_percent);
        let receiver = MiPlayReceiver::start(receiver_config, events)
            .map_err(|error| format!("启动小米妙播接收失败：{error:#}"))?;
        *lock_slot() = Some(ActiveReceiver { receiver });
        Ok(())
    })();
    match result {
        Ok(()) => std::ptr::null_mut(),
        Err(message) => to_c_string(message),
    }
}

/// 停止接收器（幂等）。
#[no_mangle]
pub extern "C" fn zerk_miplay_stop() {
    stop_active();
}

/// 取一条排队的事件 JSON。没有事件返回 NULL；非 NULL 必须用
/// `zerk_miplay_free_string` 释放。
#[no_mangle]
pub extern "C" fn zerk_miplay_poll_event() -> *mut c_char {
    let next = lock_queue().pop_front();
    match next {
        Some(text) => to_c_string(text),
        None => std::ptr::null_mut(),
    }
}

fn control_inner(action: &str) -> Result<(), String> {
    let guard = lock_slot();
    let active = guard
        .as_ref()
        .ok_or_else(|| "小米妙播接收尚未启动".to_owned())?;
    let controller = active.controller();
    if let Some(angle) = action.strip_prefix("seek:") {
        let millis = angle
            .parse::<u64>()
            .map_err(|_| format!("seek 参数不是毫秒数：{angle}"))?;
        return controller
            .send(MediaAction::Seek(millis))
            .map_err(|error| format!("发送跳转指令失败：{error:#}"));
    }
    if let Some(percent) = action.strip_prefix("volume:") {
        let value = percent
            .parse::<u8>()
            .map_err(|_| format!("volume 参数不是 0-100：{percent}"))?
            .min(100);
        return controller
            .set_volume(value)
            .map_err(|error| format!("设置音量失败：{error:#}"));
    }
    match action {
        "pause" => controller
            .send(MediaAction::Pause)
            .map_err(|error| format!("发送暂停指令失败：{error:#}")),
        "resume" => controller
            .send(MediaAction::Resume)
            .map_err(|error| format!("发送播放指令失败：{error:#}")),
        "toggle" => controller
            .send(MediaAction::Toggle)
            .map_err(|error| format!("发送播放/暂停指令失败：{error:#}")),
        "previous" => controller
            .send(MediaAction::Previous)
            .map_err(|error| format!("发送上一曲指令失败：{error:#}")),
        "next" => controller
            .send(MediaAction::Next)
            .map_err(|error| format!("发送下一曲指令失败：{error:#}")),
        "suspend" => {
            controller.suspend_output();
            Ok(())
        }
        "unsuspend" => {
            controller.resume_output();
            Ok(())
        }
        other => Err(format!("未知控制指令：{other}")),
    }
}

/// 向手机发送媒体控制指令。成功返回 NULL，否则返回需要释放的错误字符串。
#[no_mangle]
pub extern "C" fn zerk_miplay_control(action: *const c_char) -> *mut c_char {
    let result = cstr_to_string(action).and_then(|text| control_inner(&text));
    match result {
        Ok(()) => std::ptr::null_mut(),
        Err(message) => to_c_string(message),
    }
}

/// 释放本库返回的字符串。
#[no_mangle]
pub extern "C" fn zerk_miplay_free_string(pointer: *mut c_char) {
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
    fn parses_config_and_selects_lan_interface() {
        let raw = r#"{
            "name": "客厅电视 · Zerk Play",
            "idm_instance_id": "11111111-2222-4333-8444-555555555555",
            "lyra_instance_id": "A1B2C3D4",
            "media_device_id": "DEADBEEF",
            "initial_volume_percent": 130,
            "device_type": 2
        }"#;
        let config = parse_start_config(raw).expect("config");
        assert_eq!(config.name, "客厅电视 · Zerk Play");
        assert!(!config.local_ip.is_loopback());
        assert!(!config.interface_name.is_empty());
        assert_eq!(config.initial_volume_percent, 100);
        assert_eq!(config.device_type, MiPlayDeviceType::Television);
        let mac = normalize_mac(&config.hardware_address).expect("valid mac");
        assert_eq!(mac.len(), 12);
        let first = u8::from_str_radix(&mac[..2], 16).unwrap();
        assert_eq!(first & 1, 0, "单播地址");
    }

    #[test]
    fn hardware_address_is_stable_and_locally_administered() {
        let a = hardware_address("definitely-not-an-interface", "idm-stable");
        let b = hardware_address("definitely-not-an-interface", "idm-stable");
        let c = hardware_address("definitely-not-an-interface", "idm-other");
        assert_eq!(a, b);
        assert_ne!(a, c);
        let first = u8::from_str_radix(&a[..2], 16).unwrap();
        assert_eq!(first & 0x02, 0x02);
        assert_eq!(first & 0x01, 0x00);
    }

    #[test]
    fn rejects_missing_identity_and_bad_json() {
        assert!(parse_start_config("not json").is_err());
        let error = parse_start_config(r#"{"name":"x"}"#).unwrap_err();
        assert!(error.contains("idm_instance_id"));
    }

    #[test]
    fn trims_large_event_fields() {
        let raw = json!({"event": "source_info", "source_name": "网易云音乐", "raw": {"big": "payload"}});
        let trimmed = trim_event(&raw, "source_info");
        assert_eq!(trimmed["source_name"], "网易云音乐");
        assert!(trimmed.get("raw").is_none());
        assert!(should_forward("media_info"));
        assert!(!should_forward("protocol_trace"));
    }

    #[test]
    fn forwards_only_selected_events_as_json() {
        let kept = forward_payload(&json!({
            "event": "media_info",
            "title": "Track",
            "artist": "Artist",
            "lyrics": "[00:01.00]line",
        }))
        .expect("media_info should forward");
        let parsed: Value = serde_json::from_str(&kept).unwrap();
        assert_eq!(parsed["title"], "Track");
        assert_eq!(parsed["lyrics"], "[00:01.00]line");
        assert!(forward_payload(&json!({"event": "protocol_trace", "raw": "x"})).is_none());
        let source = forward_payload(&json!({
            "event": "source_info",
            "source_name": "网易云音乐",
            "raw": {"big": "payload"},
        }))
        .expect("source_info should forward");
        let source: Value = serde_json::from_str(&source).unwrap();
        assert_eq!(source["source_name"], "网易云音乐");
        assert!(source.get("raw").is_none());
    }
}
