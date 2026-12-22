/// AirPlay 1 / AirPlay 2 接收端：按设置启停原生接收器、把事件流聚合成会话
/// 状态，并负责投屏画面的进出。
///
/// 与 [MiplayService] 同构：手机/电脑选这台设备投音频后，原生库收流、解码、
/// 直接出声卡并把歌名/封面/进度推上来；画面复用探索版音乐播放页
/// （[FnMusicPlayerPage]），效果按历史播放样式恢复。AirPlay 2 会话支持反向
/// 控制：播放页的暂停/播放、上一首/下一首与返回退出通过原生事件通道向
/// 发送端（iPad/iPhone）发 MediaRemote 命令。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import '../../app/app_settings.dart';
import '../../core/host.dart';
import '../../core/log/app_log.dart';
import '../../playback/airplay/airplay_stage_source.dart';
import '../../playback/playback_bus.dart';
import '../../ui/core/playback_launcher.dart';
import '../../ui/core/navigation.dart';
import '../../ui/pages/fn_music/fn_music_player_page.dart';
import '../dlna/multicast_lock.dart';
import '../fnmusic/fn_music_api.dart';
import 'airplay_ffi.dart';
import 'airplay_session.dart';

/// 把一条 AirPlay `metadata` 事件规范成真正的歌名/歌手/专辑。
///
/// iPad 在歌词视图下会把当前歌词行放进 `minm`（title），把「歌名 — 歌手」
/// 放进 `asar`（artist）且专辑为空。此时真实歌名/歌手从 artist 拆出并忽略
/// 歌词行；其余情况原样返回。
({String title, String artist, String album, bool lyric}) parseAirplayMetadata(Map<String, dynamic> event) {
  var title = jsonText(event['title']);
  var artist = jsonText(event['artist']);
  final album = jsonText(event['album']);
  var lyric = false;
  if (album.isEmpty) {
    for (final sep in const [' — ', ' – ']) {
      final at = artist.indexOf(sep);
      if (at <= 0) continue;
      final song = artist.substring(0, at).trim();
      final performer = artist.substring(at + sep.length).trim();
      if (song.isNotEmpty && performer.isNotEmpty) {
        title = song;
        artist = performer;
        lyric = true;
        break;
      }
    }
  }
  return (title: title, artist: artist, album: album, lyric: lyric);
}

final class AirplayService {
  AirplayService({this.music});

  /// 取当前飞牛音乐接口（没配置/未登录返回 null）；按元数据匹配歌词与封面。
  final FnMusicApi? Function()? music;

  static const _deviceKey = 'airplay.deviceId';

  late final AirplayNative? _native = AirplayNative.open();
  final _multicast = MulticastLock();

  Timer? _poll;
  Route<void>? _route;
  bool _applying = false;
  bool _pushing = false;
  bool _pageDismissed = false;
  String _runningName = '';
  String _protocol = '';
  AirplaySession? _current;

  /// 封面转出用的本地 HTTP 服务（NetImage 只认 http URL）。
  HttpServer? _server;
  String _artworkPath = '';
  String _artworkType = 'image/jpeg';
  int _artworkSeq = 0;

  /// 设置页用它显示「有没有起来、地址在哪、失败原因」。
  final status = ValueNotifier<AirplayStatus>(const AirplayStatus());

  /// 投屏页用它刷新当前歌曲、封面、进度与暂停状态；null 表示没有会话。
  final session = ValueNotifier<AirplaySession?>(null);

  bool get running => _native != null && _runningName.isNotEmpty;

  Future<void> apply(AppSettings settings) async {
    if (_applying) return;
    _applying = true;
    try {
      if (!settings.airplayEnabled || (!Host.isAndroid && !Host.isWindows)) {
        await _shutdown();
        return;
      }
      final name = settings.dlnaDeviceName.trim();
      final resolved = name.isEmpty ? '${Platform.localHostname} · Zerk Play' : name;
      if (running && _runningName == resolved) return;
      await _shutdown();
      final native = _native;
      if (native == null) {
        _log('缺少原生组件 zerk_airplay');
        status.value = const AirplayStatus(error: 'missing native');
        return;
      }
      await _multicast.acquire();
      var protocolLogPath = '';
      try {
        await _ensureServer();
        final prefs = await SharedPreferences.getInstance();
        var deviceId = prefs.getString(_deviceKey) ?? '';
        if (deviceId.isEmpty) {
          deviceId = const Uuid().v4();
          await prefs.setString(_deviceKey, deviceId);
        }
        final support = await getApplicationSupportDirectory();
        final temp = await getTemporaryDirectory();
        final artworkDir = p.join(temp.path, 'zerk_play_airplay');
        protocolLogPath = p.join(artworkDir, 'airplay_protocol.log');
        final config = jsonEncode({
          'name': resolved,
          'device_id': deviceId,
          'artwork_dir': artworkDir,
          'identity_path': p.join(support.path, 'airplay_identity'),
          'port1': 5000,
          'port2': 7000,
        });
        final error = native.start(config);
        if (error != null) {
          _log('启动失败：$error');
          native.stop();
          await _multicast.release();
          status.value = AirplayStatus(error: error);
          return;
        }
      } catch (e) {
        _log('启动异常：$e');
        native.stop();
        await _multicast.release();
        status.value = AirplayStatus(error: '$e');
        return;
      }
      _runningName = resolved;
      status.value = AirplayStatus(running: true, name: resolved);
      _poll = Timer.periodic(const Duration(milliseconds: 50), (_) => _drainEvents());
      _log('设备「$resolved」已上线（AirPlay 1 + AirPlay 2），协议日志：$protocolLogPath');
    } finally {
      _applying = false;
    }
  }

  Future<void> _ensureServer() async {
    if (_server != null) return;
    try {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      _server = server;
      server.listen((request) async {
        try {
          if (request.uri.path == '/cover' && _artworkPath.isNotEmpty) {
            final bytes = await File(_artworkPath).readAsBytes();
            request.response
              ..statusCode = HttpStatus.ok
              ..headers.contentType = ContentType.parse(_artworkType)
              ..headers.set(HttpHeaders.cacheControlHeader, 'no-store')
              ..add(bytes);
          } else {
            request.response.statusCode = HttpStatus.notFound;
          }
        } catch (_) {
          request.response.statusCode = HttpStatus.notFound;
        }
        try {
          await request.response.close();
        } catch (_) {}
      });
    } catch (e) {
      _log('封面服务启动失败：$e');
    }
  }

  String _coverUrl() {
    final server = _server;
    if (server == null || _artworkPath.isEmpty) return '';
    return 'http://127.0.0.1:${server.port}/cover?v=$_artworkSeq';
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
      case 'ready':
        status.value = AirplayStatus(
          running: true,
          name: _runningName,
          address: jsonText(e['address']),
          port1: jsonInt(e['port1']) ?? 0,
          port2: jsonInt(e['port2']) ?? 0,
        );
      case 'session_started':
        _protocol = jsonText(e['protocol']);
        _pageDismissed = false;
        _log('收到 AirPlay 投屏会话：$_protocol（${jsonText(e['peer'])}）');
        final cur = _current ?? const AirplaySession();
        _setSession(cur.copyWith(protocol: _protocol, paused: false, active: true));
        unawaited(_ensurePage());
      case 'metadata':
        _onMetadata(e);
      case 'artwork':
        _onArtwork(e);
      case 'progress':
        final cur = _current;
        if (cur == null) break;
        final elapsed = jsonInt(e['elapsed_ms']);
        final dur = jsonInt(e['duration_ms']) ?? 0;
        _setSession(cur.copyWith(
          positionMs: elapsed != null && elapsed >= 0 ? elapsed : cur.positionMs,
          durationMs: dur > 0 ? dur : cur.durationMs,
        ));
      case 'paused':
        final cur = _current;
        if (cur == null) break;
        final paused = e['paused'] == true;
        _setSession(cur.copyWith(paused: paused));
        if (!paused) {
          unawaited(_ensurePage());
        }
      case 'flushed':
        break;
      case 'session_ended':
        // iPad/iPhone 在暂停或换歌时会先 TEARDOWN 当前音频流（同一连接稍后
        // 重新 SETUP 恢复播放），并不代表用户退出投屏。此时保留会话与投屏
        // 页，只标成暂停；只有用户按返回（exitSession）才真正退出。
        final cur = _current;
        if (cur != null && !_pageDismissed) {
          _log('AirPlay 音频流暂停/结束（保留投屏页）');
          _setSession(cur.copyWith(paused: true, active: false));
        } else {
          _log('AirPlay 投屏会话结束');
          _endSession();
        }
      case 'volume':
        break;
      case 'log':
        final message = jsonText(e['message']);
        if (message.isNotEmpty) _log('协议：$message');
      case 'error':
        final message = jsonText(e['message']);
        _log('错误：${message.isEmpty ? e : message}');
    }
  }

  void _onMetadata(Map<String, dynamic> e) {
    final meta = parseAirplayMetadata(e);
    final title = meta.title;
    final artist = meta.artist;
    final cur = _current ?? AirplaySession(protocol: _protocol);
    // 歌词视图的元数据包不带专辑；沿用已拿到的专辑，避免专辑在「有/无」间
    // 来回跳导致会话反复刷新。
    final album = meta.lyric ? cur.album : meta.album;
    // 发送端会反复推送相同元数据（甚至每秒数次），内容没变就不要重建会话，
    // 否则播放页会被无意义地刷新。
    if (cur.hasMedia && title == cur.title && artist == cur.artist && album == cur.album) {
      return;
    }
    final changed = cur.hasMedia && (title != cur.title || artist != cur.artist || album != cur.album);
    final next = cur.copyWith(
      title: title,
      artist: artist,
      album: album,
      positionMs: changed ? 0 : cur.positionMs,
    );
    _setSession(next);
    if (next.hasMedia && !next.paused) {
      unawaited(_ensurePage());
    }
  }

  void _onArtwork(Map<String, dynamic> e) {
    final path = jsonText(e['path']);
    // iPad 会交替推送 image/none（path 为空）与同一张 JPEG；忽略清空事件，
    // 保持上一张封面，避免封面反复闪黑。
    if (path.isEmpty) return;
    final type = jsonText(e['content_type']);
    final seq = jsonInt(e['seq']) ?? 0;
    if (path == _artworkPath && seq == _artworkSeq) return;
    _artworkSeq = seq;
    _artworkPath = path;
    if (type.isNotEmpty && !type.toLowerCase().startsWith('image/none')) _artworkType = type;
    final cur = _current;
    if (cur == null) return;
    final url = _coverUrl();
    if (url == cur.artworkUrl) return;
    _setSession(cur.copyWith(artworkUrl: url));
  }

  /// 供测试直接驱动事件处理（不启动原生库）。
  @visibleForTesting
  void handleEvent(Map<String, dynamic> event) => _onEvent(event);

  /// 供测试启动本地封面转出服务。
  @visibleForTesting
  Future<void> ensureCoverServerForTest() => _ensureServer();

  /// 供测试替换原生命令发送，验证界面按钮到反控命令的映射。
  @visibleForTesting
  bool Function(String command)? commandOverride;

  /// 向当前 AirPlay 2 发送端发反控命令：`toggle` / `play` / `pause` /
  /// `previous` / `next`，或 `exit`（先暂停再断开投屏）。返回是否已发送。
  bool sendRemoteCommand(String command) {
    final override = commandOverride;
    if (override != null) return override(command);
    final native = _native;
    if (native == null || !running) return false;
    final sent = native.command(command);
    _log('反控命令 $command ${sent ? '已发送' : '未发送（无活动会话或发送端不支持）'}');
    return sent;
  }

  /// 拖动进度条：把目标播放位置以 `seek:<毫秒>` 交给原生层发 MediaRemote
  /// 的 SeekToPlaybackPosition（命令 24）。返回是否已发送。
  bool sendSeek(Duration target) {
    final ms = target.inMilliseconds.clamp(0, 24 * 3600 * 1000);
    return sendRemoteCommand('seek:$ms');
  }

  void _setSession(AirplaySession next) {
    _current = next;
    session.value = next;
  }

  void _endSession() {
    _current = null;
    _protocol = '';
    _artworkPath = '';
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
      final source = AirplayStageSource(service: this, api: castMusic);
      final route = PageRouteBuilder<void>(
        settings: const RouteSettings(name: 'airplay/cast'),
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

  /// 用户按返回 / 退出投屏：向 iPad 发暂停命令并断开投屏连接，然后收起
  /// 投屏页；接收器本身继续待机，等下一次投屏。
  void exitSession() {
    final hadSession = _current != null;
    if (_route == null && !hadSession) return;
    if (hadSession) sendRemoteCommand('exit');
    _pageDismissed = true;
    _popPage();
    if (_route == null && hadSession) {
      // 没有投屏页可关（或已关闭）：直接清空会话，避免旧曲目残留。
      _current = null;
      _protocol = '';
      _artworkPath = '';
      session.value = null;
    }
  }

  void _popPage() {
    final route = _route;
    _route = null;
    if (route == null) return;
    final nav = DoubleBack.navigator?.currentState;
    if (nav == null) return;
    if (route.isActive) nav.removeRoute(route);
  }

  Future<void> _shutdown() async {
    _poll?.cancel();
    _poll = null;
    final hadRunning = _native != null && _runningName.isNotEmpty;
    _native?.stop();
    await _multicast.release();
    _runningName = '';
    _protocol = '';
    _current = null;
    _artworkPath = '';
    _pageDismissed = false;
    session.value = null;
    _popPage();
    if (hadRunning || status.value.running || status.value.error != null) {
      status.value = const AirplayStatus();
    }
  }

  Future<void> dispose() async {
    await _shutdown();
    await _server?.close(force: true);
    _server = null;
  }

  void _log(String message) => AppLog.write('[airplay] $message');
}
