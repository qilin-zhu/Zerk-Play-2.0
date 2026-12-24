/// 小米妙播接收端：按设置启停原生接收器、把事件流聚合成会话状态，并负责
/// 投屏画面的进出。
///
/// 与 [DlnaService] 同构，但播放由原生库直接出声卡（不是 mpv 纹理），所以
/// 这里不需要控制播放器，只把当前歌曲/歌词/进度暴露给投屏页，并把页面上的
/// 暂停、切歌、拖动转成控制指令发回手机。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;

import 'package:flutter/widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import '../../app/app_settings.dart';
import '../../core/host.dart';
import '../../core/log/app_log.dart';
import '../../playback/miplay/miplay_stage_source.dart';
import '../../playback/playback_bus.dart';
import '../../ui/core/playback_launcher.dart';
import '../../ui/core/navigation.dart';
import '../../ui/pages/fn_music/fn_music_player_page.dart';
import '../dlna/multicast_lock.dart';
import '../fnmusic/fn_music_api.dart';
import 'miplay_ffi.dart';
import 'miplay_metadata.dart';
import 'miplay_session.dart';

final class MiplayService {
  MiplayService({this.music});

  /// 取当前飞牛音乐接口（没配置/未登录返回 null）；内嵌歌词缺失时用来匹配歌词。
  final FnMusicApi? Function()? music;

  static const _idmKey = 'miplay.idmInstance';
  static const _lyraKey = 'miplay.lyraInstance';
  static const _mediaKey = 'miplay.mediaDevice';

  late final MiplayNative? _native = MiplayNative.open();
  final _multicast = MulticastLock();

  Timer? _poll;
  Timer? _stopGrace;
  Route<void>? _route;
  bool _applying = false;
  bool _pushing = false;
  bool _pageDismissed = false;
  String _runningName = '';
  String _sourceName = '';
  MiplaySession? _current;

  /// 当前曲目已验证的歌手（发送端把歌手字段改写成歌词时仍保留真实值/留空）。
  String _cleanArtist = '';
  bool _artistPoisoned = false;
  bool _artistNoticeLogged = false;

  /// 设置页用它显示「有没有起来、地址在哪、失败原因」。
  final status = ValueNotifier<MiplayStatus>(const MiplayStatus());

  /// 投屏页用它刷新当前歌曲、歌词、进度与播放状态；null 表示没有会话。
  final session = ValueNotifier<MiplaySession?>(null);

  bool get running => _native != null && _runningName.isNotEmpty;

  Future<void> apply(AppSettings settings) async {
    if (_applying) return;
    _applying = true;
    try {
      if (!settings.miplayEnabled || (!Host.isAndroid && !Host.isWindows)) {
        await _shutdown();
        return;
      }
      final name = settings.dlnaDeviceName.trim();
      final resolved = name.isEmpty ? '${Platform.localHostname} · Zerk Play' : name;
      if (running && _runningName == resolved) return;
      await _shutdown();
      final native = _native;
      if (native == null) {
        _log('缺少原生组件 zerk_miplay');
        status.value = const MiplayStatus(error: 'missing native');
        return;
      }
      await _multicast.acquire();
      final identity = await _loadIdentity();
      final config = jsonEncode({
        'name': resolved,
        'idm_instance_id': identity.idm,
        'lyra_instance_id': identity.lyra,
        'media_device_id': identity.media,
        'initial_volume_percent': 50,
        'device_type': 2,
      });
      final error = native.start(config);
      if (error != null) {
        _log('启动失败：$error');
        native.stop();
        await _multicast.release();
        status.value = MiplayStatus(error: error);
        return;
      }
      _runningName = resolved;
      status.value = MiplayStatus(running: true, name: resolved);
      _poll = Timer.periodic(const Duration(milliseconds: 50), (_) => _drainEvents());
      _log('设备「$resolved」已上线');
    } finally {
      _applying = false;
    }
  }

  Future<({String idm, String lyra, String media})> _loadIdentity() async {
    final prefs = await SharedPreferences.getInstance();
    final uuid = const Uuid();
    var idm = prefs.getString(_idmKey) ?? '';
    if (idm.isEmpty) {
      idm = uuid.v4();
      await prefs.setString(_idmKey, idm);
    }
    var lyra = prefs.getString(_lyraKey) ?? '';
    if (lyra.length != 8 || !RegExp(r'^[0-9A-F]{8}$').hasMatch(lyra)) {
      lyra = uuid.v4().replaceAll('-', '').substring(0, 8).toUpperCase();
      await prefs.setString(_lyraKey, lyra);
    }
    var media = prefs.getString(_mediaKey) ?? '';
    if (media.isEmpty) {
      media = uuid.v4();
      await prefs.setString(_mediaKey, media);
    }
    return (idm: idm, lyra: lyra, media: media);
  }

  void _drainEvents() {
    final native = _native;
    if (native == null) return;
    for (var i = 0; i < 128; i++) {
      final raw = native.pollEvent();
      if (raw == null) break;
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map<String, dynamic>) _onEvent(decoded);
      } on Object catch (e) {
        _log('事件解析失败：$e');
      }
    }
  }

  void _onEvent(Map<String, dynamic> e) {
    final kind = jsonText(e['event']);
    switch (kind) {
      case 'receiver_ready':
        status.value = MiplayStatus(
          running: true,
          name: jsonText(e['name']),
          address: jsonText(e['address']),
          port: jsonInt(e['port']) ?? 0,
        );
      case 'media_info':
        _onMediaInfo(e);
      case 'playback_state':
        _onPlaybackState(e);
      case 'progress':
        final position = jsonInt(e['position_ms']);
        final cur = _current;
        if (cur != null && position != null) _setSession(cur.copyWith(positionMs: position));
      case 'volume':
        final percent = jsonInt(e['percent']);
        final cur = _current;
        if (cur != null && percent != null) _setSession(cur.copyWith(volume: percent.clamp(0, 100)));
      case 'stream_started':
        _cancelStopGrace();
        if (_current != null) unawaited(_ensurePage());
      case 'stream_stopped':
        _scheduleSessionEnd();
      case 'source_info':
        _sourceName = jsonText(e['source_name']);
        final cur = _current;
        if (cur != null && _sourceName.isNotEmpty) _setSession(cur.copyWith(sourceName: _sourceName));
      case 'status':
        final message = jsonText(e['message']);
        if (message.isNotEmpty) _log(message);
      case 'error':
        final message = jsonText(e['message']);
        _log('错误：${message.isEmpty ? e : message}');
      case 'warning':
        _log('警告：${e['message'] ?? e}');
      case 'media_channel_closed':
      case 'media_session_replaced':
      case 'interconnect_stage':
        break;
    }
  }

  /// 测试/调试用：注入一条原生事件。
  void handleEvent(Map<String, dynamic> event) => _onEvent(event);

  void _onMediaInfo(Map<String, dynamic> e) {
    final old = _current;
    final title = jsonText(e['title']);
    final rawArtist = jsonText(e['artist']);
    final album = jsonText(e['album']);
    var lyrics = jsonText(e['lyrics']);
    // 有些发送端把整段 LRC 塞进歌手字段：转移到歌词，歌手按空处理。
    if (lyrics.isEmpty && looksLikeLyrics(rawArtist)) {
      lyrics = rawArtist;
    }
    final oldTitle = old?.title ?? '';
    final titleKnown = title.isNotEmpty && oldTitle.isNotEmpty;
    final trackChanged = old != null &&
        old.hasMedia &&
        (titleKnown
            ? title != oldTitle
            : (title.isNotEmpty && oldTitle.isEmpty)
                ? true
                : (title.isEmpty &&
                    oldTitle.isEmpty &&
                    rawArtist.isNotEmpty &&
                    old.artist.isNotEmpty &&
                    rawArtist != old.artist));
    final base = trackChanged
        ? MiplaySession(
            playing: old.playing,
            sessionActive: old.sessionActive,
            volume: old.volume,
            sourceName: old.sourceName,
          )
        : (old ?? const MiplaySession());

    // 发送端有时把当前歌词行写进歌手字段（锁屏/车载歌词投影）：同一首
    // 歌里歌手文字来回变、或明显是歌词/内嵌歌词的一行，都不当成歌手。
    var artist = rawArtist;
    final rawArtistIsLyrics = rawArtist.isNotEmpty && artistIsLyrics(rawArtist, lyrics);
    final freshTrack = old == null || !old.hasMedia || trackChanged;
    if (freshTrack) {
      _cleanArtist = '';
      _artistPoisoned = false;
      _artistNoticeLogged = false;
      if (rawArtist.isEmpty) {
        artist = '';
      } else if (rawArtistIsLyrics) {
        artist = '';
        _artistPoisoned = true;
        _logArtistIgnored();
      } else {
        _cleanArtist = rawArtist;
        artist = rawArtist;
      }
    } else if (rawArtist.isEmpty) {
      artist = _cleanArtist;
    } else if (_artistPoisoned) {
      artist = _cleanArtist;
    } else if (rawArtistIsLyrics) {
      _artistPoisoned = true;
      _logArtistIgnored();
      artist = _cleanArtist;
    } else if (_cleanArtist.isEmpty) {
      _cleanArtist = rawArtist;
      artist = rawArtist;
    } else if (rawArtist != _cleanArtist) {
      // 同一首歌（歌名没变）歌手文字却在变：多半是歌词投影，清掉歌手让
      // 匹配退回只搜歌名，避免每换一行歌词就重搜一次封面/歌词。
      _artistPoisoned = true;
      _cleanArtist = '';
      _logArtistIgnored();
      artist = '';
    }

    final duration = jsonInt(e['duration_ms']);
    final position = jsonInt(e['position_ms']);
    final artwork = jsonText(e['artwork']);
    final trackId = jsonText(e['track_id']);
    final next = base.copyWith(
      title: title.isNotEmpty ? title : (trackChanged ? '' : base.title),
      artist: artist,
      album: album.isNotEmpty ? album : (trackChanged ? '' : base.album),
      artwork: artwork.isNotEmpty ? artwork : (trackChanged ? '' : base.artwork),
      lyrics: lyrics.isNotEmpty ? lyrics : (trackChanged ? '' : base.lyrics),
      trackId: trackId.isNotEmpty ? trackId : (trackChanged ? '' : base.trackId),
      sourceName: _sourceName.isNotEmpty ? _sourceName : base.sourceName,
      durationMs: duration != null && duration > 0 ? duration : (trackChanged ? 0 : base.durationMs),
      positionMs: position ?? (trackChanged ? 0 : base.positionMs),
    );
    _setSession(next);
    if (next.hasMedia) {
      _cancelStopGrace();
      unawaited(_ensurePage());
    }
  }

  void _logArtistIgnored() {
    if (_artistNoticeLogged) return;
    _artistNoticeLogged = true;
    _log('歌手字段被歌词占用，已忽略（按歌名匹配封面与歌词）');
  }

  void _onPlaybackState(Map<String, dynamic> e) {
    final old = _current ?? const MiplaySession();
    final playing = e['playing'] == true;
    final active = e['session_active'] == true;
    _setSession(old.copyWith(playing: playing, sessionActive: active));
    if (playing) {
      _pageDismissed = false;
      _cancelStopGrace();
      unawaited(_ensurePage());
    } else {
      _cancelStopGrace();
    }
    if (!active) _endSession();
  }

  void _setSession(MiplaySession next) {
    _current = next;
    session.value = next;
  }

  void _cancelStopGrace() {
    _stopGrace?.cancel();
    _stopGrace = null;
  }

  /// 释放音轨会先断 RTSP，但换曲时手机通常马上重连；等一会儿没有新动静
  /// 才认为投屏真的结束，避免切歌时投屏页闪一下没了。
  void _scheduleSessionEnd() {
    _stopGrace?.cancel();
    _stopGrace = Timer(const Duration(milliseconds: 2500), () {
      _stopGrace = null;
      if (_current != null) _endSession();
    });
  }

  void _endSession() {
    _cancelStopGrace();
    _current = null;
    _sourceName = '';
    _cleanArtist = '';
    _artistPoisoned = false;
    _artistNoticeLogged = false;
    session.value = null;
    _pageDismissed = false;
    _popPage();
  }

  Future<void> _ensurePage() async {
    if (_route != null || _pushing || _pageDismissed) return;
    final info = _current;
    if (info == null || !info.hasMedia) return;
    _pushing = true;
    try {
      if (playbackActive) {
        PlaybackBus.stop();
        for (var i = 0; i < 40 && playbackActive; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
      }
      if (_route != null || _current == null || _pageDismissed) return;
      final nav = DoubleBack.navigator?.currentState;
      if (nav == null) {
        _log('还没有 Navigator，投屏画面无法显示');
        return;
      }
      final api = music?.call();
      final castMusic = api != null && (api.token ?? '').isNotEmpty ? api : null;
      // 妙播只有音频：直接套用飞牛音乐探索版播放页（经典两列 / 动态舞台 +
      // 流光歌词 + 悬浮条），效果按历史播放样式恢复；不另画投屏页。
      final source = MiplayStageSource(service: this, api: castMusic);
      final route = PageRouteBuilder<void>(
        settings: const RouteSettings(name: 'miplay/cast'),
        opaque: true,
        transitionDuration: const Duration(milliseconds: 220),
        pageBuilder: (context, animation, secondary) => FnMusicPlayerPage(
          effects: true,
          source: source,
          disposeSource: true,
        ),
        transitionsBuilder: (context, animation, secondary, child) => FadeTransition(opacity: animation, child: child),
      );
      _route = route;
      unawaited(nav.push(route).then((_) {
        if (!identical(_route, route)) return;
        _route = null;
        if (_current != null && !_pageDismissed) exitSession();
      }));
    } finally {
      _pushing = false;
    }
  }

  /// 用户按退出：收起投屏页、让手机暂停，接收器继续待机。
  /// 之后手机重新播放会再次弹出来。
  void exitSession() {
    if (_route == null && _current == null) return;
    _pageDismissed = true;
    sendControl('pause');
    _popPage();
  }

  void _popPage() {
    final route = _route;
    _route = null;
    if (route == null) return;
    final nav = DoubleBack.navigator?.currentState;
    if (nav == null) return;
    if (route.isActive) nav.removeRoute(route);
  }

  void togglePlay() {
    final playing = _current?.playing ?? false;
    sendControl(playing ? 'pause' : 'resume');
  }

  void next() => sendControl('next');

  void previous() => sendControl('previous');

  void seek(Duration target) {
    final ms = target.inMilliseconds < 0 ? 0 : target.inMilliseconds;
    sendControl('seek:$ms');
    final cur = _current;
    if (cur != null) _setSession(cur.copyWith(positionMs: ms));
  }

  void setVolume(int percent) {
    final p = percent.clamp(0, 100);
    sendControl('volume:$p');
    final cur = session.value;
    if (cur != null && cur.volume != p) _setSession(cur.copyWith(volume: p));
  }

  String? sendControl(String action) {
    final native = _native;
    if (native == null || _runningName.isEmpty) return '小米妙播接收尚未启动';
    final error = native.control(action);
    if (error != null) _log('控制指令 $action 失败：$error');
    return error;
  }

  Future<void> _shutdown() async {
    _poll?.cancel();
    _poll = null;
    _cancelStopGrace();
    final hadRunning = _native != null && _runningName.isNotEmpty;
    _native?.stop();
    await _multicast.release();
    _runningName = '';
    _current = null;
    _sourceName = '';
    _cleanArtist = '';
    _artistPoisoned = false;
    _artistNoticeLogged = false;
    session.value = null;
    _pageDismissed = false;
    _popPage();
    if (hadRunning || status.value.running || status.value.error != null) {
      status.value = const MiplayStatus();
    }
  }

  Future<void> dispose() => _shutdown();

  void _log(String message) => AppLog.write('[miplay] $message');
}
