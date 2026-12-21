/// 投屏的播放端：把 DLNA 控制点给的 URL 交给一个独立的 mpv/Media3 实例。
///
/// 为什么不复用主播放会话（[PlaybackSession]）：那条路是为 Emby 条目准备的，
/// 要 mediaSource、要上报进度、要选版本；投过来的是一个裸 URL，连条目都不存在。
/// 而 [TrailerPlayer] 本来就是「给个 URL 就能放」的实现（预告片用的），桌面走
/// mpv、安卓走 Media3，两条都在，屏幕是 Flutter 的 Texture，正好能嵌进自己的
/// 全屏页里。
///
/// 它的能力比主播放器窄：只有相对 seek 和静音。所以这里把「绝对 seek」算成
/// 「当前位置到目标的差值」，音量则退化成静音（0 → 静音）。控制点拿到的
/// 音量值是我们自己记的，不会因为调用失败而反复重试。
library;

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import '../../services/dlna/didl.dart';
import '../../services/dlna/nva_player.dart';
import '../../services/dlna/renderer.dart';
import '../trailer/trailer_player.dart';
import '../trailer/trailers.dart';

final class DlnaCast implements DlnaOutput, NvaPlayer {
  DlnaCast({required this.acceptInvalidCertificates, this.onLog = _noop});

  final bool acceptInvalidCertificates;

  final void Function(String message) onLog;

  TrailerPlayer? _player;
  Uri? _uri;
  String? _title;
  int _volume = 100;
  bool _muted = false;
  bool _starting = false;

  /// 界面用：当前在投什么。null 表示没有投屏会话。
  final now = ValueNotifier<DlnaCastInfo?>(null);

  @override
  void Function()? onLocalAction;

  Uri? get uri => _uri;

  @override
  bool get hasSession => now.value != null;

  String? get title => _title;

  ValueListenable<TrailerState>? get playerState => _player?.state;

  @override
  bool get active {
    final p = _player;
    if (p == null) return false;
    final s = p.state.value;
    return !s.ended && !s.failed;
  }

  @override
  bool get paused => _player?.state.value.paused ?? false;

  @override
  Duration get position => _player?.state.value.position ?? Duration.zero;

  @override
  Duration get duration => _player?.state.value.duration ?? Duration.zero;

  @override
  Future<void> play(Uri uri, {Uri? audio, String? title, Map<String, String>? headers, DidlMeta? meta}) async {
    if (_starting) return;
    _starting = true;
    try {
      await _disposePlayer();
      final p = await TrailerPlayer.create(renderSize: _windowSize(), acceptInvalidCertificates: acceptInvalidCertificates);
      if (p == null) throw StateError('播放器不可用');
      _player = p;
      _uri = uri;
      _title = title ?? meta?.title;
      _volume = 100;
      _muted = false;
      now.value = DlnaCastInfo(
        uri: uri,
        title: title ?? meta?.title,
        artist: meta?.artist,
        album: meta?.album,
        duration: meta?.duration,
        isAudio: meta?.isAudio == true || isAudioUri(uri),
        artwork: meta?.artwork,
      );
      onLog('[cast] 起播 $uri${audio == null ? '' : '（+ 独立音轨）'}${headers == null ? '' : '（带请求头）'}');
      // B站的 DASH 音视频是两条流：`audio` 走 mpv 的 audio-file，否则有画面没声音。
      final ok = await p.open(TrailerStream(uri, audio: audio, headers: headers), muted: false);
      if (!ok) {
        await _disposePlayer();
        throw StateError('打不开这个地址');
      }
      // 预告片那套是「铺满取景框」（panscan=1 会把画面裁掉一圈）。投屏要看全片，
      // 所以关掉 cover、把纹理调到窗口真实尺寸，让它按比例留黑边。
      final size = _windowSize();
      p.setCover(false);
      p.setRenderSize(size);
    } finally {
      _starting = false;
    }
  }

  @override
  Future<void> resume() async {
    _player?.setPaused(false);
    onLocalAction?.call();
  }

  /// 候选地址依次试（B站每条流都给一组 CDN 备用节点，mcdn 那批在本机常握手超时）。
  ///
  /// 音轨同理：先按首选音轨试，全都不行再去掉音轨试一遍，至少画面能出来。
  @override
  Future<void> playCandidates(
    List<Uri> videos, {
    List<Uri> audioUrls = const [],
    String? title,
    Map<String, String>? headers,
  }) async {
    if (videos.isEmpty) throw StateError('没有可播放的地址');
    Object? last;
    for (final audio in [if (audioUrls.isNotEmpty) audioUrls.first, null]) {
      for (final video in videos.take(3)) {
        try {
          await play(video, audio: audio, title: title, headers: headers);
          return;
        } on Object catch (e) {
          last = e;
          onLog('[cast] 换下一个节点：$e');
        }
      }
    }
    throw StateError('所有候选地址都打不开${last == null ? '' : '：$last'}');
  }

  @override
  Future<void> pause() async {
    _player?.setPaused(true);
    onLocalAction?.call();
  }

  @override
  Future<void> stop() async {
    await _disposePlayer();
  }

  @override
  Future<void> seek(Duration position) async {
    final p = _player;
    if (p == null) return;
    final delta = position - p.state.value.position;
    if (delta == Duration.zero) return;
    p.seekBy(delta);
    onLocalAction?.call();
  }

  @override
  Future<void> setVolume(int volume) async {
    _volume = volume.clamp(0, 100);
    // 这条通路上只有静音开关：音量为 0 就等于静音。
    await _applyMute();
  }

  @override
  Future<void> setMuted(bool muted) async {
    _muted = muted;
    await _applyMute();
  }

  Future<void> _applyMute() async => _player?.setMuted(_muted || _volume == 0);

  Future<void> _disposePlayer() async {
    final p = _player;
    _player = null;
    _uri = null;
    _title = null;
    now.value = null;
    if (p == null) return;
    try {
      await p.stop();
      await p.dispose();
    } on Object catch (e) {
      onLog('[cast] 释放播放器失败：$e');
    }
  }

  Future<void> dispose() => _disposePlayer();

  /// 播放器按窗口大小建纹理；拿不到视图时给个 1080p 的保守值。
  Size _windowSize() {
    final view = WidgetsBinding.instance.platformDispatcher.views.firstOrNull;
    if (view == null) return const Size(1920, 1080);
    final size = view.physicalSize / view.devicePixelRatio;
    if (size.width < 16 || size.height < 16) return const Size(1920, 1080);
    return size;
  }
}

/// 界面上「正在投屏」要显示的内容。
final class DlnaCastInfo {
  const DlnaCastInfo({
    required this.uri,
    this.title,
    this.artist,
    this.album,
    this.duration,
    this.isAudio = false,
    this.source,
    this.artwork,
  });

  final Uri uri;
  final String? title;

  /// 控制点 DIDL 元数据里带的歌手 / 专辑 / 时长（没有就 null）。
  final String? artist;
  final String? album;
  final Duration? duration;

  /// 音频投屏（DIDL 声明 audioItem / audio/*，或地址是音频扩展名）。
  /// 只有音频投屏才去匹配歌词。
  final bool isAudio;

  /// 推流过来的控制点名字（DIDL 里带的、或者发请求的 UA），没有就空着。
  final String? source;

  /// 专辑封面地址（DIDL 的 `upnp:albumArtURI`），没有就空着/为 null。
  final String? artwork;
}

void _noop(String message) {}
