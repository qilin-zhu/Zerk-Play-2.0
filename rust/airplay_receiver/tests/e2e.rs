//! 端到端验证：通过 FFI 启动真实接收器（Windows 下走 IPv4 回退），
//! 完成 /info → 瞬时配对 → 加密通道 → SETUP 两阶段，确认会话能建立。

use std::ffi::{CStr, CString};
use std::io::{Read, Write};
use std::net::TcpStream;
use std::time::{Duration, Instant};

use openairplay2::cipher::{sender_control_channel, Decryptor, Encryptor};
use openairplay2::srp::SrpClient;
use openairplay2::tlv::{ty, Tlv};
use plist::{Dictionary, Value};

fn free_string(ptr: *mut std::os::raw::c_char) {
    if !ptr.is_null() {
        zerk_airplay::zerk_airplay_free_string(ptr);
    }
}

fn poll_events() -> Vec<serde_json::Value> {
    let mut out = Vec::new();
    loop {
        let ptr = zerk_airplay::zerk_airplay_poll_event();
        if ptr.is_null() {
            break;
        }
        let text = unsafe { CStr::from_ptr(ptr) }.to_string_lossy().into_owned();
        free_string(ptr);
        out.push(serde_json::from_str(&text).unwrap());
    }
    out
}

fn read_http(stream: &mut TcpStream) -> (String, Vec<u8>) {
    let mut buf = Vec::new();
    let mut tmp = [0u8; 4096];
    loop {
        if let Some(pos) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
            let head = String::from_utf8_lossy(&buf[..pos]).to_string();
            let len = head
                .split("\r\n")
                .filter_map(|l| l.split_once(':'))
                .find(|(k, _)| k.eq_ignore_ascii_case("Content-Length"))
                .and_then(|(_, v)| v.trim().parse::<usize>().ok())
                .unwrap_or(0);
            let start = pos + 4;
            while buf.len() < start + len {
                let n = stream.read(&mut tmp).expect("read http body");
                if n == 0 {
                    panic!("eof reading http body");
                }
                buf.extend_from_slice(&tmp[..n]);
            }
            return (head.lines().next().unwrap_or("").to_string(), buf[start..start + len].to_vec());
        }
        let n = stream.read(&mut tmp).expect("read http head");
        if n == 0 {
            panic!("eof reading http head");
        }
        buf.extend_from_slice(&tmp[..n]);
    }
}

fn plain_request(stream: &mut TcpStream, line: &str, body: &[u8]) -> (String, Vec<u8>) {
    let mut req = format!("{line}\r\nContent-Length: {}\r\n\r\n", body.len()).into_bytes();
    req.extend_from_slice(body);
    stream.write_all(&req).unwrap();
    read_http(stream)
}

fn encrypted_request(
    stream: &mut TcpStream,
    enc: &mut Encryptor,
    dec: &mut Decryptor,
    method: &str,
    target: &str,
    content_type: &str,
    body: &[u8],
) -> (String, Vec<u8>) {
    let req = format!(
        "{method} {target} RTSP/1.0\r\nCSeq: 9\r\nContent-Type: {content_type}\r\nContent-Length: {}\r\n\r\n",
        body.len()
    );
    let mut bytes = req.into_bytes();
    bytes.extend_from_slice(body);
    stream.write_all(&enc.encrypt(&bytes)).unwrap();
    let mut raw = Vec::new();
    let mut plain = Vec::new();
    let mut tmp = [0u8; 8192];
    loop {
        if let Some(pos) = plain.windows(4).position(|w| w == b"\r\n\r\n") {
            let head = String::from_utf8_lossy(&plain[..pos]).to_string();
            let len = head
                .split("\r\n")
                .filter_map(|l| l.split_once(':'))
                .find(|(k, _)| k.eq_ignore_ascii_case("Content-Length"))
                .and_then(|(_, v)| v.trim().parse::<usize>().ok())
                .unwrap_or(0);
            let start = pos + 4;
            if plain.len() >= start + len {
                return (
                    head.lines().next().unwrap_or("").to_string(),
                    plain[start..start + len].to_vec(),
                );
            }
        }
        let n = stream.read(&mut tmp).expect("read encrypted response");
        if n == 0 {
            panic!("eof reading encrypted response");
        }
        raw.extend_from_slice(&tmp[..n]);
        let (data, used) = dec.decrypt_available(&raw).expect("decrypt");
        raw.drain(..used);
        plain.extend_from_slice(&data);
    }
}

#[test]
fn ffi_start_pair_and_setup_end_to_end() {
    let dir = std::env::temp_dir().join(format!("zerk-airplay-e2e-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let config = serde_json::json!({
        "name": "Zerk E2E Probe",
        "device_id": "e2e-probe-device",
        "artwork_dir": dir.join("art").to_string_lossy(),
        "identity_path": dir.join("identity").to_string_lossy(),
        "port1": 57001,
        "port2": 57000,
    });
    let raw = CString::new(config.to_string()).unwrap();
    let err = zerk_airplay::zerk_airplay_start(raw.as_ptr());
    struct Stop;
    impl Drop for Stop {
        fn drop(&mut self) {
            zerk_airplay::zerk_airplay_stop();
        }
    }
    let _stop = Stop;
    if !err.is_null() {
        let msg = unsafe { CStr::from_ptr(err) }.to_string_lossy().into_owned();
        free_string(err);
        panic!("start failed: {msg}");
    }

    // 取 ready 事件里的 IP。
    let mut address = String::new();
    let deadline = Instant::now() + Duration::from_secs(3);
    while Instant::now() < deadline {
        for ev in poll_events() {
            if ev["event"] == "ready" {
                address = ev["address"].as_str().unwrap_or("").to_string();
            }
        }
        if !address.is_empty() {
            break;
        }
        std::thread::sleep(Duration::from_millis(20));
    }
    assert!(!address.is_empty(), "no ready event with address");

    // 真实 iPad 通过 `_raop._tcp` 公布的 5000 端口（这里对应 port1）发起
    // AirPlay 2 握手；统一入口必须把它分派给 AirPlay 2 处理器。
    let mut stream =
        TcpStream::connect((address.as_str(), 57001)).expect("connect port1 (raop)");
    stream.set_read_timeout(Some(Duration::from_secs(5))).unwrap();

    // /info 明文
    let (status, body) = plain_request(&mut stream, "GET /info HTTP/1.1\r\nCSeq: 0", &[]);
    assert!(status.starts_with("HTTP/1.1 200"), "info status: {status}");
    assert!(body.len() > 100);

    // 瞬时配对 M1..M4
    let mut m1 = Tlv::new();
    m1.put_u8(ty::STATE, 1).put_u8(ty::METHOD, 0).put_u8(ty::FLAGS, 0x10);
    let (status, body) = plain_request(&mut stream, "POST /pair-setup RTSP/1.0\r\nCSeq: 1", &m1.encode());
    assert!(status.starts_with("RTSP/1.0 200"), "m2 status: {status}");
    let m2 = Tlv::decode(&body).expect("m2 tlv");
    let mut client = SrpClient::new("3939");
    let proof = client.process(m2.get(ty::SALT).unwrap(), m2.get(ty::PUBLIC_KEY).unwrap());
    let mut m3 = Tlv::new();
    m3.put_u8(ty::STATE, 3)
        .put(ty::PUBLIC_KEY, client.public_a())
        .put(ty::PROOF, proof.to_vec());
    let (status, body) = plain_request(&mut stream, "POST /pair-setup RTSP/1.0\r\nCSeq: 2", &m3.encode());
    assert!(status.starts_with("RTSP/1.0 200"), "m4 status: {status}");
    let m4 = Tlv::decode(&body).expect("m4 tlv");
    assert_eq!(m4.get_u8(ty::STATE), Some(4));
    assert_eq!(m4.get_u8(ty::ERROR), None, "pair-setup failed");

    let (mut enc, mut dec) = sender_control_channel(client.session_key().unwrap());

    // 加密 /info
    let (status, body) = encrypted_request(
        &mut stream,
        &mut enc,
        &mut dec,
        "GET",
        "/info",
        "application/x-apple-binary-plist",
        &[],
    );
    assert!(status.starts_with("RTSP/1.0 200"), "encrypted info status: {status}");
    assert!(body.len() > 100);

    // SETUP phase 1
    let mut p1 = Dictionary::new();
    p1.insert("timingProtocol".into(), Value::String("PTP".into()));
    let mut buf = Vec::new();
    Value::Dictionary(p1).to_writer_binary(&mut buf).unwrap();
    let (status, _) = encrypted_request(
        &mut stream,
        &mut enc,
        &mut dec,
        "SETUP",
        "rtsp://127.0.0.1/57000",
        "application/x-apple-binary-plist",
        &buf,
    );
    assert!(status.starts_with("RTSP/1.0 200"), "setup1 status: {status}");

    // SETUP phase 2（buffered AAC）
    let mut s = Dictionary::new();
    s.insert("type".into(), Value::Integer(103u64.into()));
    s.insert("audioFormat".into(), Value::Integer(0x400000u64.into()));
    s.insert("shk".into(), Value::Data(vec![7u8; 32]));
    let mut p2 = Dictionary::new();
    p2.insert("streams".into(), Value::Array(vec![Value::Dictionary(s)]));
    let mut buf = Vec::new();
    Value::Dictionary(p2).to_writer_binary(&mut buf).unwrap();
    let (status, _) = encrypted_request(
        &mut stream,
        &mut enc,
        &mut dec,
        "SETUP",
        "rtsp://127.0.0.1/57000",
        "application/x-apple-binary-plist",
        &buf,
    );
    assert!(status.starts_with("RTSP/1.0 200"), "setup2 status: {status}");

    // 等 SessionStarted 事件。
    let mut started = false;
    let deadline = Instant::now() + Duration::from_secs(3);
    while Instant::now() < deadline && !started {
        for ev in poll_events() {
            if ev["event"] == "session_started" && ev["protocol"] == "airplay2" {
                started = true;
            }
        }
        if !started {
            std::thread::sleep(Duration::from_millis(20));
        }
    }
    assert!(started, "no airplay2 session_started event");

    // port2（`_airplay._tcp`）同样能响应 AirPlay 2 的 /info。
    let mut stream2 = TcpStream::connect((address.as_str(), 57000)).expect("connect port2");
    stream2.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
    let (status, body) = plain_request(&mut stream2, "GET /info HTTP/1.1\r\nCSeq: 0", &[]);
    assert!(status.starts_with("HTTP/1.1 200"), "port2 info status: {status}");
    assert!(body.len() > 100);

    let _ = std::fs::remove_dir_all(&dir);
}
