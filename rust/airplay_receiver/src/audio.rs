//! AirPlay 解码后 PCM → 本机声卡。
//!
//! openairplay1 / openairplay2 只负责网络到 PCM，并把 `i16` 交错采样交给
//! 宿主提供的 `AudioSink`；这里实现两个协议各自的 Sink：写入阻塞等待环形
//! 缓冲腾出空间（反压同时也是播放节奏），声卡回调消费缓冲。桌面/Windows
//! 走 cpal，Android 走 Oboe。

use std::collections::VecDeque;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Condvar, Mutex};

/// 环形缓冲最多攒多少秒的音频：够吸收网络抖动，又不至于暂停后还播很久。
const BUFFER_SECONDS: usize = 2;

struct Ring {
    samples: VecDeque<f32>,
    closed: bool,
}

pub(crate) struct AudioShared {
    ring: Mutex<Ring>,
    cond: Condvar,
    /// 声卡回调是否真的在跑；打不开输出设备时写端直接丢弃而不是卡死。
    alive: AtomicBool,
}

impl AudioShared {
    fn new() -> Arc<Self> {
        Arc::new(Self {
            ring: Mutex::new(Ring {
                samples: VecDeque::new(),
                closed: false,
            }),
            cond: Condvar::new(),
            alive: AtomicBool::new(false),
        })
    }
}

pub(crate) struct AudioOutput {
    shared: Arc<AudioShared>,
    cap_samples: usize,
    opened: bool,
    _stream: Option<platform::StreamHandle>,
}

impl AudioOutput {
    pub(crate) fn new(rate: u32, channels: u8) -> Self {
        let rate = if rate == 0 { 44100 } else { rate };
        let channels = channels.max(1);
        let shared = AudioShared::new();
        let cap_samples = (rate as usize).saturating_mul(channels as usize).saturating_mul(BUFFER_SECONDS).max(4096);
        let stream = platform::open(Arc::clone(&shared), rate, channels);
        let opened = stream.is_some();
        if opened {
            shared.alive.store(true, Ordering::Release);
        }
        Self {
            shared,
            cap_samples,
            opened,
            _stream: stream,
        }
    }

    /// 阻塞写入：队列满时等待声卡消费。没有输出设备时直接丢弃。
    pub(crate) fn write_pcm(&mut self, pcm: &[i16]) {
        if !self.opened || pcm.is_empty() {
            return;
        }
        let mut ring = self
            .shared
            .ring
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        let mut index = 0usize;
        while index < pcm.len() {
            if ring.closed {
                return;
            }
            let free = self.cap_samples.saturating_sub(ring.samples.len());
            if free == 0 {
                ring = self
                    .shared
                    .cond
                    .wait(ring)
                    .unwrap_or_else(|poisoned| poisoned.into_inner());
                continue;
            }
            let take = free.min(pcm.len() - index);
            ring.samples.reserve(take);
            for &sample in &pcm[index..index + take] {
                ring.samples.push_back(f32::from(sample) / 32768.0);
            }
            index += take;
        }
    }

    /// 跳转/停止：立刻丢弃已缓冲音频，避免旧音频拖尾。
    pub(crate) fn flush(&mut self) {
        let mut ring = self
            .shared
            .ring
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        ring.samples.clear();
        drop(ring);
        self.shared.cond.notify_all();
    }
}

impl Drop for AudioOutput {
    fn drop(&mut self) {
        let mut ring = self
            .shared
            .ring
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        ring.closed = true;
        drop(ring);
        self.shared.cond.notify_all();
    }
}

/// openairplay1 的 Sink 包装（它自己的 trait 与 openairplay2 的同名但不同类型）。
pub(crate) struct Sink1(pub(crate) AudioOutput);
impl openairplay1::AudioSink for Sink1 {
    fn write(&mut self, pcm: &[i16]) {
        self.0.write_pcm(pcm);
    }
    fn flush(&mut self) {
        self.0.flush();
    }
}

pub(crate) struct Sink2(pub(crate) AudioOutput);
impl openairplay2::AudioSink for Sink2 {
    fn write(&mut self, pcm: &[i16]) {
        self.0.write_pcm(pcm);
    }
    fn flush(&mut self) {
        self.0.flush();
    }
}

#[cfg(not(target_os = "android"))]
mod platform {
    use super::*;
    use cpal::traits::{DeviceTrait, HostTrait, StreamTrait};
    use cpal::{FromSample, SampleFormat, SizedSample, StreamConfig};

    pub(crate) type StreamHandle = cpal::Stream;

    pub(crate) fn open(shared: Arc<AudioShared>, in_rate: u32, in_channels: u8) -> Option<StreamHandle> {
        let host = cpal::default_host();
        let device = host.default_output_device()?;
        let supported = device.default_output_config().ok()?;
        let format = supported.sample_format();
        let out_rate = supported.sample_rate();
        let out_channels = supported.channels();
        let config = StreamConfig {
            channels: out_channels,
            sample_rate: out_rate,
            buffer_size: cpal::BufferSize::Default,
        };
        let stream = match format {
            SampleFormat::F32 => build::<f32>(&device, &config, shared, in_rate, in_channels),
            SampleFormat::I16 => build::<i16>(&device, &config, shared, in_rate, in_channels),
            SampleFormat::U16 => build::<u16>(&device, &config, shared, in_rate, in_channels),
            _ => None,
        }?;
        if stream.play().is_err() {
            return None;
        }
        Some(stream)
    }

    struct ResampleState {
        prev: Vec<f32>,
        next: Vec<f32>,
        has_next: bool,
        pos: f64,
    }

    fn build<T>(
        device: &cpal::Device,
        config: &StreamConfig,
        shared: Arc<AudioShared>,
        in_rate: u32,
        in_channels: u8,
    ) -> Option<StreamHandle>
    where
        T: SizedSample + FromSample<f32>,
    {
        let out_channels = usize::from(config.channels.max(1));
        let in_channels = usize::from(in_channels.max(1));
        let step = f64::from(in_rate) / f64::from(config.sample_rate.max(1));
        let mut state = ResampleState {
            prev: vec![0.0; in_channels],
            next: vec![0.0; in_channels],
            has_next: false,
            pos: 0.0,
        };
        let callback_shared = Arc::clone(&shared);
        device
            .build_output_stream(
                config,
                move |output: &mut [T], _info| {
                    let mut guard = match callback_shared.ring.try_lock() {
                        Ok(guard) => guard,
                        Err(_) => {
                            for sample in output.iter_mut() {
                                *sample = T::from_sample(0.0);
                            }
                            return;
                        }
                    };
                    let mut popped = false;
                    for frame in output.chunks_mut(out_channels) {
                        if !state.has_next {
                            if guard.samples.len() >= in_channels {
                                for slot in state.next.iter_mut() {
                                    *slot = guard.samples.pop_front().unwrap_or(0.0);
                                }
                                state.has_next = true;
                                popped = true;
                            } else {
                                for slot in state.next.iter_mut() {
                                    *slot = 0.0;
                                }
                            }
                        }
                        let pos = state.pos as f32;
                        for (channel, sample) in frame.iter_mut().enumerate() {
                            let value = if channel < in_channels {
                                state.prev[channel] + (state.next[channel] - state.prev[channel]) * pos
                            } else {
                                0.0
                            };
                            *sample = T::from_sample(value);
                        }
                        state.pos += step;
                        while state.pos >= 1.0 {
                            state.pos -= 1.0;
                            state.prev.copy_from_slice(&state.next);
                            if guard.samples.len() >= in_channels {
                                for slot in state.next.iter_mut() {
                                    *slot = guard.samples.pop_front().unwrap_or(0.0);
                                }
                                state.has_next = true;
                                popped = true;
                            } else {
                                for slot in state.next.iter_mut() {
                                    *slot = 0.0;
                                }
                                state.has_next = false;
                            }
                        }
                    }
                    drop(guard);
                    if popped {
                        callback_shared.cond.notify_all();
                    }
                },
                |_error| {},
                None,
            )
            .ok()
    }
}

#[cfg(target_os = "android")]
mod platform {
    use super::*;
    use oboe::{
        AudioOutputCallback, AudioOutputStreamSafe, AudioStream, AudioStreamBase, AudioStreamBuilder,
        ContentType, DataCallbackResult, Output, PerformanceMode, SampleRateConversionQuality, SharingMode,
        Stereo, Usage,
    };

    pub(crate) struct StreamHandle {
        _stream: oboe::AudioStreamAsync<Output, SinkCallback>,
    }

    struct SinkCallback {
        shared: Arc<AudioShared>,
        in_channels: usize,
    }

    impl AudioOutputCallback for SinkCallback {
        type FrameType = (f32, Stereo);

        fn on_audio_ready(
            &mut self,
            _stream: &mut dyn AudioOutputStreamSafe,
            output: &mut [(f32, Stereo)],
        ) -> DataCallbackResult {
            let mut guard = match self.shared.ring.try_lock() {
                Ok(guard) => guard,
                Err(_) => {
                    for frame in output.iter_mut() {
                        *frame = (0.0, 0.0);
                    }
                    return DataCallbackResult::Continue;
                }
            };
            let channels = self.in_channels.max(1);
            let mut popped = false;
            for frame in output.iter_mut() {
                let mut left = 0.0_f32;
                let mut right = 0.0_f32;
                if guard.samples.len() >= channels {
                    left = guard.samples.pop_front().unwrap_or(0.0);
                    if channels >= 2 {
                        right = guard.samples.pop_front().unwrap_or(0.0);
                        for _ in 2..channels {
                            guard.samples.pop_front();
                        }
                    } else {
                        right = left;
                    }
                    popped = true;
                } else if !guard.samples.is_empty() {
                    // 不足一帧：丢掉残帧，下一帧从头对齐。
                    guard.samples.clear();
                    popped = true;
                }
                *frame = (left, right);
            }
            drop(guard);
            if popped {
                self.shared.cond.notify_all();
            }
            DataCallbackResult::Continue
        }
    }

    pub(crate) fn open(shared: Arc<AudioShared>, in_rate: u32, in_channels: u8) -> Option<StreamHandle> {
        let callback = SinkCallback {
            shared,
            in_channels: usize::from(in_channels.max(1)),
        };
        let mut stream = AudioStreamBuilder::default()
            .set_usage(Usage::Media)
            .set_content_type(ContentType::Music)
            .set_performance_mode(PerformanceMode::LowLatency)
            .set_sharing_mode(SharingMode::Shared)
            .set_sample_rate(in_rate as i32)
            .set_sample_rate_conversion_quality(SampleRateConversionQuality::Medium)
            .set_format_conversion_allowed(true)
            .set_format::<f32>()
            .set_channel_count::<Stereo>()
            .set_callback(callback)
            .open_stream()
            .ok()?;
        stream.start().ok()?;
        Some(StreamHandle { _stream: stream })
    }
}
