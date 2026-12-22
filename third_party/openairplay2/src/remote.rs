//! AirPlay 2 反向控制：接收端通过 sender 的 event channel 向发送端发
//! MediaRemote 命令（暂停/播放、上一首/下一首、退出等）。
//!
//! 真实 iPhone/iPad 在 SETUP phase 1 之后会主动连接接收器公布的
//! `eventPort`，并用 Events 子密钥建立加密通道（同一套 HomeKit 块格式，
//! 见 [`crate::cipher::event_channel`]）。接收端在该通道上发：
//!
//! ```text
//! POST /command RTSP/1.0
//! Content-Length: <n>
//! Content-Type: application/x-apple-binary-plist
//!
//! <binary plist: {"type":"sendMediaRemoteCommand","modernMediaRemoteCommand":"<n>","params":{...}}>
//! ```
//!
//! 命令编号沿用 MediaRemote：0 播放、1 暂停、2 播放/暂停切换、3 停止、
//! 4 下一首、5 上一首。报文结构与 shairport-sync AirPlay 2 远程控制实现
//! 一致（已在 iPadOS / iOS 真机上验证生效）。

use std::sync::{Arc, Mutex, MutexGuard};

use plist::{Dictionary, Value};
use tokio::sync::mpsc::UnboundedSender;
use tokio::sync::oneshot;
use uuid::Uuid;

/// MediaRemote：播放。
pub const COMMAND_PLAY: u32 = 0;
/// MediaRemote：暂停。
pub const COMMAND_PAUSE: u32 = 1;
/// MediaRemote：播放/暂停切换。
pub const COMMAND_TOGGLE_PLAY_PAUSE: u32 = 2;
/// MediaRemote：停止。
pub const COMMAND_STOP: u32 = 3;
/// MediaRemote：下一首。
pub const COMMAND_NEXT_TRACK: u32 = 4;
/// MediaRemote：上一首。
pub const COMMAND_PREVIOUS_TRACK: u32 = 5;
/// MediaRemote：跳到指定播放位置（参数 `kMRMediaRemoteOptionPlaybackPosition`，
/// 单位为秒的浮点数）。
pub const COMMAND_SEEK_TO_PLAYBACK_POSITION: u32 = 24;

#[derive(Default)]
struct State {
    next_id: u64,
    /// 当前会话的 event channel 写入队列（发送的已是加密后的线上字节）。
    event: Option<(u64, UnboundedSender<Vec<u8>>)>,
    /// SETUP phase 1 里 sender 告知的 `groupUUID`，作为 MediaRemote 目标设备。
    group_uuid: Option<String>,
    /// 当前控制连接的取消句柄；`disconnect_all` 触发它们关闭 TCP。
    cancel: Vec<oneshot::Sender<()>>,
}

/// 接收端的反向控制句柄：可克隆，交给 FFI / 界面层在任意线程调用。
#[derive(Clone, Default)]
pub struct RemoteControl {
    state: Arc<Mutex<State>>,
}

impl RemoteControl {
    /// 创建一个尚未连接任何 sender 的句柄。
    pub fn new() -> Self {
        Self::default()
    }

    fn lock(&self) -> MutexGuard<'_, State> {
        self.state
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    /// 登记当前会话的 event channel 发送队列，返回用于 `detach_event` 的编号。
    pub(crate) fn attach_event(&self, tx: UnboundedSender<Vec<u8>>) -> u64 {
        let mut state = self.lock();
        state.next_id += 1;
        let id = state.next_id;
        state.event = Some((id, tx));
        id
    }

    /// 会话结束时摘除 event channel（只摘自己登记的，避免误清新会话）。
    pub(crate) fn detach_event(&self, id: u64) {
        let mut state = self.lock();
        if state.event.as_ref().is_some_and(|(active, _)| *active == id) {
            state.event = None;
        }
    }

    /// 记录 sender 在 SETUP phase 1 里给出的 group UUID。
    pub(crate) fn set_group_uuid(&self, gid: String) {
        if !gid.is_empty() {
            self.lock().group_uuid = Some(gid);
        }
    }

    /// 登记一个控制连接的取消通道，供 [`Self::disconnect_all`] 关闭它。
    pub(crate) fn register_cancel(&self, tx: oneshot::Sender<()>) {
        let mut state = self.lock();
        state.cancel.retain(|sender| !sender.is_closed());
        state.cancel.push(tx);
    }

    /// 当前是否有 sender 的 event channel 连着（可以发反向控制命令）。
    pub fn is_event_connected(&self) -> bool {
        self.lock().event.is_some()
    }

    /// 发送一条 MediaRemote 命令。返回 false 表示当前没有可用的 event
    /// channel（未连接 / 已断开）。
    pub fn send_media_remote_command(&self, command: u32) -> bool {
        self.send_command_with(command, &[])
    }

    /// 让发送端跳到指定播放位置（毫秒）。使用 MediaRemote 命令
    /// `SeekToPlaybackPosition`（24），位置以秒为单位的浮点数放在
    /// `kMRMediaRemoteOptionPlaybackPosition`，其余字段与普通反控命令一致。
    pub fn send_seek(&self, position_ms: u64) -> bool {
        let seconds = position_ms as f64 / 1000.0;
        self.send_command_with(
            COMMAND_SEEK_TO_PLAYBACK_POSITION,
            &[(
                "kMRMediaRemoteOptionPlaybackPosition",
                Value::Real(seconds),
            )],
        )
    }

    fn send_command_with(&self, command: u32, extra: &[(&str, Value)]) -> bool {
        let (tx, group_uuid) = {
            let state = self.lock();
            (
                state.event.as_ref().map(|(_, tx)| tx.clone()),
                state.group_uuid.clone(),
            )
        };
        let Some(tx) = tx else {
            return false;
        };
        let Some(plist) = command_plist(command, group_uuid.as_deref(), extra) else {
            return false;
        };
        let request = command_request(&plist);
        if tx.send(request).is_ok() {
            true
        } else {
            // 接收端 event_channel 任务已经结束：清掉失效的登记。
            let mut state = self.lock();
            if state.event.as_ref().is_some_and(|(_, active)| active.is_closed()) {
                state.event = None;
            }
            false
        }
    }

    /// 通知所有当前 AirPlay 2 控制连接关闭（用于「退出投屏」）。对端收到
    /// TCP 断开后结束本次 AirPlay 会话，接收器继续待机等待下一次投屏。
    pub fn disconnect_all(&self) {
        let senders = {
            let mut state = self.lock();
            std::mem::take(&mut state.cancel)
        };
        for sender in senders {
            let _ = sender.send(());
        }
    }
}

/// MediaRemote 报文里的 `kMRMediaRemoteOptionDestinationDeviceUIDs`：一个
/// NSKeyedArchiver 编码的 NSMutableArray（只含 sender 的 group UUID），
/// 再序列化成 binary plist 作为 Data 放进 params。
fn destination_archive(uid: &str) -> Option<Vec<u8>> {
    let mut archive = Dictionary::new();
    archive.insert("$version".into(), Value::Integer(100_000u64.into()));
    archive.insert("$archiver".into(), Value::String("NSKeyedArchiver".into()));

    let mut cf_uid = Dictionary::new();
    cf_uid.insert("CF$UID".into(), Value::Integer(1u64.into()));
    let mut top = Dictionary::new();
    top.insert("root".into(), Value::Dictionary(cf_uid));
    archive.insert("$top".into(), Value::Dictionary(top));

    let uid_ref = |n: u64| {
        let mut d = Dictionary::new();
        d.insert("CF$UID".into(), Value::Integer(n.into()));
        Value::Dictionary(d)
    };

    let mut array = Dictionary::new();
    array.insert("NS.objects".into(), Value::Array(vec![uid_ref(2)]));
    array.insert("$class".into(), uid_ref(3));

    let mut class_def = Dictionary::new();
    class_def.insert("$classname".into(), Value::String("NSMutableArray".into()));
    class_def.insert(
        "$classes".into(),
        Value::Array(vec![
            Value::String("NSMutableArray".into()),
            Value::String("NSArray".into()),
            Value::String("NSObject".into()),
        ]),
    );

    let mut objects = Vec::new();
    objects.push(Value::String("$null".into()));
    objects.push(Value::Dictionary(array));
    objects.push(Value::String(uid.to_owned()));
    objects.push(Value::Dictionary(class_def));
    archive.insert("$objects".into(), Value::Array(objects));

    let mut buf = Vec::new();
    Value::Dictionary(archive).to_writer_binary(&mut buf).ok()?;
    Some(buf)
}

/// 构造 `sendMediaRemoteCommand` 的二进制 plist 消息体；`extra` 追加到
/// `params` 里（如 seek 的播放位置）。
fn command_plist(command: u32, group_uuid: Option<&str>, extra: &[(&str, Value)]) -> Option<Vec<u8>> {
    let mut command_dict = Dictionary::new();
    command_dict.insert("type".into(), Value::String("sendMediaRemoteCommand".into()));
    // Apple 的报文里这个值是字符串形式的编号（shairport-sync 同）。
    command_dict.insert(
        "modernMediaRemoteCommand".into(),
        Value::String(command.to_string()),
    );

    let mut params = Dictionary::new();
    params.insert(
        "kMRMediaRemoteOptionSendOptionsNumber".into(),
        Value::Integer(0u64.into()),
    );
    params.insert(
        "kMRMediaRemoteOptionCommandID".into(),
        Value::String(Uuid::new_v4().to_string()),
    );
    params.insert(
        "kMRMediaRemoteOptionIsRedirectingCommand".into(),
        Value::Boolean(true),
    );
    if let Some(uid) = group_uuid {
        if let Some(archive) = destination_archive(uid) {
            params.insert(
                "kMRMediaRemoteOptionDestinationDeviceUIDs".into(),
                Value::Data(archive),
            );
        }
    }
    for (key, value) in extra {
        params.insert((*key).into(), value.clone());
    }
    command_dict.insert("params".into(), Value::Dictionary(params));

    let mut buf = Vec::new();
    Value::Dictionary(command_dict).to_writer_binary(&mut buf).ok()?;
    Some(buf)
}

/// 包成事件通道上的 RTSP `POST /command` 请求（线上明文，发送前整段加密）。
fn command_request(plist: &[u8]) -> Vec<u8> {
    let head = format!(
        "POST /command RTSP/1.0\r\nContent-Length: {}\r\nContent-Type: application/x-apple-binary-plist\r\n\r\n",
        plist.len()
    );
    let mut out = head.into_bytes();
    out.extend_from_slice(plist);
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn command_request_carries_the_mediaremote_plist() {
        let group = "42354697-51F7-4E14-AAE1-FA5AA283CDB1";
        let body = command_plist(COMMAND_TOGGLE_PLAY_PAUSE, Some(group), &[]).unwrap();
        let request = command_request(&body);
        let text = String::from_utf8_lossy(&request);
        assert!(text.starts_with("POST /command RTSP/1.0\r\nContent-Length: "));
        assert!(text.contains("Content-Type: application/x-apple-binary-plist\r\n\r\n"));
        let split = request
            .windows(4)
            .position(|w| w == b"\r\n\r\n")
            .expect("header terminator");
        let parsed = Value::from_reader(std::io::Cursor::new(&request[split + 4..])).unwrap();
        let dict = parsed.as_dictionary().unwrap();
        assert_eq!(
            dict.get("type").unwrap().as_string(),
            Some("sendMediaRemoteCommand")
        );
        assert_eq!(
            dict.get("modernMediaRemoteCommand").unwrap().as_string(),
            Some("2")
        );
        let params = dict.get("params").unwrap().as_dictionary().unwrap();
        assert!(params
            .get("kMRMediaRemoteOptionCommandID")
            .and_then(|v| v.as_string())
            .is_some_and(|id| !id.is_empty()));
        let archive = params
            .get("kMRMediaRemoteOptionDestinationDeviceUIDs")
            .and_then(|v| v.as_data())
            .expect("destination archive data");
        let decoded = Value::from_reader(std::io::Cursor::new(archive)).unwrap();
        let objects = decoded
            .as_dictionary()
            .unwrap()
            .get("$objects")
            .unwrap()
            .as_array()
            .unwrap();
        assert_eq!(objects[2].as_string(), Some(group));
    }

    #[tokio::test]
    async fn sends_on_attached_event_channel_and_stops_after_detach() {
        let remote = RemoteControl::new();
        assert!(!remote.send_media_remote_command(COMMAND_PLAY));
        let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel();
        let id = remote.attach_event(tx);
        assert!(remote.is_event_connected());
        assert!(remote.send_media_remote_command(COMMAND_NEXT_TRACK));
        let bytes = rx.recv().await.expect("request queued");
        let split = bytes
            .windows(4)
            .position(|w| w == b"\r\n\r\n")
            .expect("header terminator");
        let head = String::from_utf8_lossy(&bytes[..split]);
        assert!(head.starts_with("POST /command RTSP/1.0"), "head: {head}");
        assert!(
            head.contains("Content-Type: application/x-apple-binary-plist"),
            "head: {head}"
        );
        assert!(bytes.len() > split + 4);

        remote.detach_event(id);
        assert!(!remote.is_event_connected());
        assert!(!remote.send_media_remote_command(COMMAND_PAUSE));
    }

    #[tokio::test]
    async fn disconnect_all_signals_registered_connections() {
        let remote = RemoteControl::new();
        let (tx1, mut rx1) = oneshot::channel();
        let (tx2, mut rx2) = oneshot::channel();
        remote.register_cancel(tx1);
        remote.register_cancel(tx2);
        remote.disconnect_all();
        assert!(rx1.await.is_ok());
        assert!(rx2.await.is_ok());
        // 再次触发不会 panic（列表已清空）。
        remote.disconnect_all();
        assert!(!remote.is_event_connected());
    }

    #[tokio::test]
    async fn send_seek_puts_position_in_mediaremote_params() {
        let remote = RemoteControl::new();
        assert!(!remote.send_seek(30_000));
        let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel();
        remote.attach_event(tx);
        assert!(remote.send_seek(93_500));
        let bytes = rx.recv().await.expect("seek request queued");
        let split = bytes
            .windows(4)
            .position(|w| w == b"\r\n\r\n")
            .expect("header terminator");
        let parsed = Value::from_reader(std::io::Cursor::new(&bytes[split + 4..])).unwrap();
        let dict = parsed.as_dictionary().unwrap();
        assert_eq!(
            dict.get("modernMediaRemoteCommand").unwrap().as_string(),
            Some("24")
        );
        let params = dict.get("params").unwrap().as_dictionary().unwrap();
        let position = params
            .get("kMRMediaRemoteOptionPlaybackPosition")
            .and_then(|v| v.as_real())
            .expect("seek position");
        assert!((position - 93.5).abs() < 1e-6, "position: {position}");
    }
}
