//! Realtime AirPlay 2 audio (SETUP stream `type=96`): ALAC over UDP.
//!
//! Senders such as iPadOS open the stream with `audioFormat = 0x40000`
//! (`ct = 2`, ALAC, 44.1 kHz stereo, `spf = 352`) and push RTP datagrams to
//! the `dataPort` UDP socket (some senders also wrap audio in control
//! packets of type `0xd6` on the `controlPort` socket).
//!
//! Each audio packet is encrypted with ChaCha20-Poly1305 (IETF nonce, key =
//! `shk` from SETUP phase 2), laid out like shairport-sync's
//! `decipher_player_put_packet`:
//!
//! ```text
//! [seq u16 BE][timestamp u32 BE][4 bytes AAD tail][ciphertext + tag 16][nonce suffix 8]
//!             |<---------- 8-byte AAD ----------->|
//! ```
//!
//! The 8-byte nonce suffix is front-padded with four zero bytes to the
//! 12-byte ChaCha20-Poly1305 nonce. On the data socket a 2-byte RTP header
//! precedes this packet; on the control socket a 6-byte header (`type 0xd6`)
//! precedes it.
//!
//! Decrypted bytes are a raw ALAC frame, decoded to interleaved `i16` PCM and
//! handed to the shared playback queue (same pause/flush/backpressure
//! semantics as the buffered AAC path).

use chacha20poly1305::aead::{Aead, KeyInit, Payload};
use chacha20poly1305::{ChaCha20Poly1305, Key, Nonce};
use log::{debug, warn};
use tokio::net::UdpSocket;

use crate::player::PlayerSender;

/// Minimum valid encrypted packet: 2 seq + 8 AAD + 16 tag + 8 nonce.
const MIN_PACKET_LEN: usize = 34;

/// Control-port packet type carrying a realtime audio packet after its
/// 6-byte header.
const CONTROL_AUDIO_TYPE: u8 = 0xd6;

/// One decrypted realtime audio packet.
#[derive(Debug, PartialEq, Eq)]
pub struct RealtimePacket {
    pub seq: u16,
    pub timestamp: u32,
    /// Raw ALAC frame.
    pub payload: Vec<u8>,
}

/// ChaCha20-Poly1305 decryption for realtime audio packets.
pub struct RealtimeDecryptor {
    cipher: ChaCha20Poly1305,
}

impl RealtimeDecryptor {
    /// Build from the 32-byte `shk` negotiated in SETUP phase 2.
    pub fn new(shk: &[u8]) -> Option<RealtimeDecryptor> {
        (shk.len() == 32).then(|| RealtimeDecryptor {
            cipher: ChaCha20Poly1305::new(Key::from_slice(shk)),
        })
    }

    /// Decrypt one audio packet (without the RTP/control prefix).
    pub fn decrypt(&self, packet: &[u8]) -> Option<RealtimePacket> {
        if packet.len() < MIN_PACKET_LEN {
            return None;
        }
        let seq = u16::from_be_bytes([packet[0], packet[1]]);
        let timestamp = u32::from_be_bytes(packet[2..6].try_into().unwrap());
        let aad = &packet[2..10];
        let nonce_start = packet.len() - 8;
        let mut nonce = [0u8; 12];
        nonce[4..].copy_from_slice(&packet[nonce_start..]);
        let ciphertext = &packet[10..nonce_start];
        let payload = self
            .cipher
            .decrypt(Nonce::from_slice(&nonce), Payload { msg: ciphertext, aad })
            .ok()?;
        Some(RealtimePacket { seq, timestamp, payload })
    }
}

/// ALAC frame decoder for the realtime stream.
///
/// The `alac` crate configures the decoder from the 11 SDP `fmtp` values
/// used by RAOP (`spf compatible-version bit-depth pb mb kb channels
/// max-run max-frame-bytes avg-bit-rate sample-rate`). Apple's realtime
/// AirPlay 2 streams use the same ALAC parameters as RAOP: 16-bit stereo,
/// `pb=40 mb=10 kb=14 max-run=255`, `spf=352`, 44.1 kHz.
pub struct AlacFrameDecoder {
    decoder: alac::Decoder,
    max_samples: usize,
    scratch: Vec<i16>,
}

impl AlacFrameDecoder {
    pub fn new(sample_rate: u32, frames_per_packet: u32, channels: u8) -> Option<AlacFrameDecoder> {
        if channels == 0 || channels > 2 || frames_per_packet == 0 {
            return None;
        }
        let params =
            format!("{frames_per_packet} 0 16 40 10 14 {channels} 255 0 0 {sample_rate}");
        AlacFrameDecoder::from_fmtp(&params)
    }

    /// Build directly from the 11 SDP `fmtp` values (used by tests, and by
    /// [`new`](Self::new) for the standard iPad realtime parameters).
    pub fn from_fmtp(params: &str) -> Option<AlacFrameDecoder> {
        let info = alac::StreamInfo::from_sdp_format_parameters(params).ok()?;
        let max_samples = info.max_samples_per_packet() as usize;
        Some(AlacFrameDecoder {
            decoder: alac::Decoder::new(info),
            max_samples,
            scratch: vec![0i16; max_samples],
        })
    }

    /// Decode one raw ALAC frame into interleaved `i16` PCM.
    pub fn decode(&mut self, packet: &[u8]) -> Result<&[i16], ()> {
        if self.scratch.len() < self.max_samples {
            self.scratch.resize(self.max_samples, 0);
        }
        let decoded = self.decoder.decode_packet(packet, &mut self.scratch).map_err(|_| ())?;
        let len = decoded.len();
        Ok(&self.scratch[..len])
    }
}

/// Receive, decrypt, decode and queue realtime audio from both the data and
/// control UDP sockets until the task is aborted (session end).
pub async fn realtime_audio(
    data: UdpSocket,
    control: UdpSocket,
    decryptor: RealtimeDecryptor,
    mut decoder: AlacFrameDecoder,
    player: PlayerSender,
    max_queued: usize,
) {
    let mut data_buf = vec![0u8; 16 * 1024];
    let mut control_buf = vec![0u8; 16 * 1024];
    let mut decrypt_failures: u64 = 0;
    let mut decode_failures: u64 = 0;
    let mut overflow_drops: u64 = 0;
    let mut played: u64 = 0;

    loop {
        let (packet, on_control) = tokio::select! {
            result = data.recv(&mut data_buf) => match result {
                Ok(n) => (n, false),
                Err(e) => {
                    warn!("realtime audio socket error: {e}");
                    return;
                }
            },
            result = control.recv(&mut control_buf) => match result {
                Ok(n) => (n, true),
                Err(e) => {
                    warn!("realtime control socket error: {e}");
                    return;
                }
            },
        };

        let audio_packet = if on_control {
            // Only 0xd6 carries audio; other control-port packets (timing,
            // sync, resend) are ignored here.
            if packet < 6 + MIN_PACKET_LEN || control_buf[1] != CONTROL_AUDIO_TYPE {
                continue;
            }
            decryptor.decrypt(&control_buf[6..packet])
        } else {
            // 2-byte RTP header, then the encrypted audio packet.
            if packet <= 2 + MIN_PACKET_LEN {
                continue;
            }
            decryptor.decrypt(&data_buf[2..packet])
        };

        let Some(audio) = audio_packet else {
            decrypt_failures += 1;
            if decrypt_failures <= 3 || decrypt_failures.is_multiple_of(500) {
                debug!("realtime audio: packet decrypt failed ({decrypt_failures})");
            }
            continue;
        };

        // UDP cannot be back-pressured: if the sink is far behind, drop
        // incoming audio rather than let latency grow without bound.
        if player.pending_samples() > max_queued.saturating_mul(4) {
            overflow_drops += 1;
            if overflow_drops <= 3 || overflow_drops.is_multiple_of(500) {
                debug!("realtime audio: queue full, dropping packet ({overflow_drops})");
            }
            continue;
        }

        match decoder.decode(&audio.payload) {
            Ok(pcm) if !pcm.is_empty() => {
                let pcm = pcm.to_vec();
                player.play(u64::from(audio.seq), audio.timestamp, pcm);
                played += 1;
                if played <= 3 || played.is_multiple_of(1000) {
                    debug!(
                        "realtime audio: played {played} packets (seq={}, ts={})",
                        audio.seq, audio.timestamp
                    );
                }
            }
            Ok(_) => {}
            Err(()) => {
                decode_failures += 1;
                if decode_failures <= 3 || decode_failures.is_multiple_of(200) {
                    debug!("realtime audio: ALAC decode failed ({decode_failures})");
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::sink::AudioSink;
    use chacha20poly1305::aead::AeadInPlace;

    const SHK: [u8; 32] = [
        0x10, 0x21, 0x32, 0x43, 0x54, 0x65, 0x76, 0x87, 0x98, 0xa9, 0xba, 0xcb, 0xdc, 0xed, 0xfe,
        0x0f, 0x1e, 0x2d, 0x3c, 0x4b, 0x5a, 0x69, 0x78, 0x87, 0x96, 0xa5, 0xb4, 0xc3, 0xd2, 0xe1,
        0xf0, 0x00,
    ];

    fn make_packet(seq: u16, timestamp: u32, payload: &[u8], nonce8: [u8; 8]) -> Vec<u8> {
        let mut prefix = Vec::new();
        prefix.extend_from_slice(&seq.to_be_bytes());
        prefix.extend_from_slice(&timestamp.to_be_bytes());
        prefix.extend_from_slice(&[0x11, 0x22, 0x33, 0x44]); // last 4 bytes of the 8-byte AAD

        let mut nonce = [0u8; 12];
        nonce[4..].copy_from_slice(&nonce8);
        let mut buf = payload.to_vec();
        let tag = ChaCha20Poly1305::new(Key::from_slice(&SHK))
            .encrypt_in_place_detached(Nonce::from_slice(&nonce), &prefix[2..10], &mut buf)
            .unwrap();

        let mut packet = prefix;
        packet.extend_from_slice(&buf);
        packet.extend_from_slice(&tag);
        packet.extend_from_slice(&nonce8);
        packet
    }

    #[test]
    fn decrypts_realtime_packet() {
        let decryptor = RealtimeDecryptor::new(&SHK).unwrap();
        let payload = b"raw alac frame";
        let packet = make_packet(0x1234, 88200, payload, [1, 2, 3, 4, 5, 6, 7, 8]);
        let got = decryptor.decrypt(&packet).unwrap();
        assert_eq!(got.seq, 0x1234);
        assert_eq!(got.timestamp, 88200);
        assert_eq!(got.payload, payload);
    }

    #[test]
    fn rejects_bad_key_tamper_and_short_packets() {
        assert!(RealtimeDecryptor::new(&[0u8; 16]).is_none());
        let decryptor = RealtimeDecryptor::new(&SHK).unwrap();
        let mut packet = make_packet(1, 2, b"payload", [9; 8]);
        packet[12] ^= 0xff;
        assert!(decryptor.decrypt(&packet).is_none());
        assert!(decryptor.decrypt(&[0u8; 20]).is_none());
    }

    #[test]
    fn decodes_golden_alac_frame() {
        let fmtp = include_str!("../../openairplay1/tests/data/golden_fmtp.txt");
        let packet = include_bytes!("../../openairplay1/tests/data/golden_packet.bin");
        let expected_bytes = include_bytes!("../../openairplay1/tests/data/golden_pcm_i16le.bin");
        let expected: Vec<i16> =
            expected_bytes.chunks_exact(2).map(|b| i16::from_le_bytes([b[0], b[1]])).collect();
        let mut decoder = AlacFrameDecoder::from_fmtp(fmtp.trim()).unwrap();
        let pcm = decoder.decode(packet).unwrap();
        assert_eq!(pcm.len(), expected.len());
        assert_eq!(pcm, expected.as_slice());
    }

    #[test]
    fn rejects_bad_alac_configuration() {
        assert!(AlacFrameDecoder::new(44100, 352, 0).is_none());
        assert!(AlacFrameDecoder::new(44100, 0, 2).is_none());
    }

    #[test]
    fn realtime_task_plays_decrypted_alac_frames() {
        let fmtp = include_str!("../../openairplay1/tests/data/golden_fmtp.txt");
        let packet = include_bytes!("../../openairplay1/tests/data/golden_packet.bin");
        let wrap = make_packet(7, 44100, packet, [5; 8]);
        let decryptor = RealtimeDecryptor::new(&SHK).unwrap();
        let frame = decryptor.decrypt(&wrap).unwrap();
        let mut decoder = AlacFrameDecoder::from_fmtp(fmtp.trim()).unwrap();
        let pcm = decoder.decode(&frame.payload).unwrap().to_vec();
        assert!(!pcm.is_empty());
        // The same frame wrapped with a 2-byte RTP header is what the data
        // socket parser slices off; verify the task feeds the player.
        let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
        runtime.block_on(async {
            let data = UdpSocket::bind(("127.0.0.1", 0)).await.unwrap();
            let control = UdpSocket::bind(("127.0.0.1", 0)).await.unwrap();
            let data_addr = data.local_addr().unwrap();
            // Capture the queued PCM through a real player + test sink.
            let (pcm_tx, mut pcm_rx) = tokio::sync::mpsc::unbounded_channel::<Vec<i16>>();
            struct Collect {
                tx: tokio::sync::mpsc::UnboundedSender<Vec<i16>>,
            }
            impl AudioSink for Collect {
                fn write(&mut self, samples: &[i16]) {
                    let _ = self.tx.send(samples.to_vec());
                }
                fn flush(&mut self) {}
            }
            let player =
                crate::player::Player::spawn(Box::new(Collect { tx: pcm_tx }), None);
            let sender = player.sender();
            let task = tokio::spawn(realtime_audio(
                data,
                control,
                RealtimeDecryptor::new(&SHK).unwrap(),
                AlacFrameDecoder::from_fmtp(fmtp.trim()).unwrap(),
                sender,
                44100 * 2 * 2,
            ));
            let mut datagram = vec![0x80, 0x60];
            datagram.extend_from_slice(&wrap);
            let sock = UdpSocket::bind(("127.0.0.1", 0)).await.unwrap();
            sock.send_to(&datagram, data_addr).await.unwrap();
            let mut got = Vec::new();
            while got.len() < pcm.len() {
                let chunk = tokio::time::timeout(std::time::Duration::from_secs(3), pcm_rx.recv())
                    .await
                    .expect("sink received audio")
                    .expect("sink got pcm");
                got.extend_from_slice(&chunk);
            }
            assert_eq!(got, pcm);
            task.abort();
            drop(player);
        });
    }
}
