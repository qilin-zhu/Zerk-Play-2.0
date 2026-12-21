/// 把投屏接收端接进应用：按设置启停、给渲染器一个播放端、把投屏画面推到屏幕上。
///
/// 现在有两条发现路径，共用同一个 [DlnaCast]：
///
///   1. **DLNA**（`renderer.dart`）：电视/手机系统投屏、Windows「播放到设备」；
///   2. **NVA**（`nva.dart`）：B站 App 投「我的小电视」，能拿 1080P，还带弹幕。
///
/// 它们各自独立，这层只负责三件在别处都不该管的事：
///   1. 设备身份：UDN 存进 SharedPreferences，装上以后就不变（控制点靠它去重，
///      每次重启换一个 uuid 会让手机的投屏列表里堆出一串同名设备）；
///   2. 起投时先让主播放器退出——一个屏幕上不能同时开两路全屏播放；
///   3. 谁负责收页面：投屏页由这里 push，用户按返回或播放结束由这里收。
library;

import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import '../../app/app_settings.dart';
import '../../core/host.dart';
import '../../core/log/app_log.dart';
import '../../playback/dlna/cast_page.dart';
import '../../playback/dlna/cast_player.dart';
import '../../playback/dlna/dlna_cast_source.dart';
import '../../playback/playback_bus.dart';
import '../../ui/core/navigation.dart';
import '../../ui/core/playback_launcher.dart';
import '../../ui/pages/fn_music/fn_music_player_page.dart';
import '../fnmusic/fn_music_api.dart';
import 'nva.dart';
import 'renderer.dart';

final class DlnaService {
  DlnaService({this.music});

  /// 取当前飞牛音乐接口（没配置/未登录时返回 null）；投屏音频匹配歌词用。
  final FnMusicApi? Function()? music;

  static const _uuidKey = 'dlna.uuid';

  DlnaCast? _cast;
  NvaReceiver? _nva;
  DlnaRenderer? _renderer;
  Route<void>? _route;
  bool _applying = false;
  bool _starting = false;

  /// 设置页用它显示「设备叫什么、地址在哪、有没有起来」。
  final status = ValueNotifier<DlnaStatus>(const DlnaStatus(running: false));

  bool get enabled => _renderer != null;

  String get deviceName => _renderer?.deviceName ?? '';

  Future<void> apply(AppSettings settings) async {
    if (_applying) return;
    _applying = true;
    try {
      if (!settings.dlnaEnabled || (!Host.isDesktop && !Host.isAndroid)) {
        await _shutdown();
        return;
      }
      final name = settings.dlnaDeviceName.trim();
      final resolved = name.isEmpty ? '${Platform.localHostname} · Zerk Play' : name;
      if (_renderer?.deviceName == resolved && _renderer != null) return;
      await _shutdown();
      final stored = await _deviceUuid();
      final cast = DlnaCast(acceptInvalidCertificates: settings.acceptInvalidCertificates, onLog: _log);
      _cast = cast;
      cast.now.addListener(_onCastChanged);

      // B站接收端先起：端口被占（已经有一个实例在跑）时就不往 SSDP 里报它，
      // 免得手机在列表里看到一个连不上的「我的小电视」。
      final nva = NvaReceiver(
        cast: cast,
        uuid: stored.replaceFirst('uuid:', ''),
        log: _log,
      );
      final nvaOk = await nva.start();
      _nva = nvaOk ? nva : null;
      if (!nvaOk) unawaited(nva.stop());

      final renderer = DlnaRenderer(
        // NVA 的 identity 就是这个 uuid：description.xml 的 UDN 与 SSDP 的 USN
        // 天然一致，而且 DLNA 控制点普遍要求 UDN 是合法 UUID（XY… 会被挑刺）。
        uuid: stored,
        deviceName: resolved,
        modelNumber: AppLog.appVersion.split('+').first,
        output: cast,
        log: _log,
        extraTargets: nvaOk ? const [nvaServiceLegacy, nvaService] : const [],
        extraLocation: nvaOk ? nva.locationOn : null,
      );
      _renderer = renderer;
      renderer.status.addListener(_pipStatus);
      await renderer.start();
      // 小电视那份描述要带上标准 DLNA 服务（绝对地址指回 49152），手机认成小电视
      // 的同时，电视 / Windows「播放到设备」也还能用。端口只有 start() 之后才有。
      if (nvaOk) nva.dlnaPort = renderer.port;
      status.value = renderer.status.value;
      _log('设备「$resolved」${renderer.status.value.running ? '已上线' : '启动失败'}');
    } finally {
      _applying = false;
    }
  }

  void _pipStatus() {
    final r = _renderer;
    if (r != null) status.value = r.status.value;
  }

  Future<String> _deviceUuid() async {
    final prefs = await SharedPreferences.getInstance();
    final existing = prefs.getString(_uuidKey);
    if (existing != null && existing.length == 36) return 'uuid:$existing';
    final fresh = const Uuid().v4();
    await prefs.setString(_uuidKey, fresh);
    return 'uuid:$fresh';
  }

  /// 有东西投过来了：先把主播放器请出去，再把投屏页推上来。
  void _onCastChanged() {
    final info = _cast?.now.value;
    if (info == null) {
      // 播放端自己结束了（换片、停止）：把页面收掉。
      _popPage();
      return;
    }
    unawaited(_showCastPage(info));
  }

  Future<void> _showCastPage(DlnaCastInfo info) async {
    if (_route != null || _starting) return;
    _starting = true;
    try {
      if (playbackActive) {
        PlaybackBus.stop();
        // 主播放会话退场要走自己的收尾（上报、回归刷新率），给它几秒。
        for (var i = 0; i < 40 && playbackActive; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
      }
      final nav = DoubleBack.navigator?.currentState;
      if (nav == null) {
        _log('还没有 Navigator，投屏画面无法显示');
        return;
      }
      final source = _cast?.now.value?.source ?? '';
      // 歌词匹配用飞牛音乐接口；没配置或没登录就不试，免得每次都打一串 401。
      final api = music?.call();
      final castMusic = api != null && (api.token ?? '').isNotEmpty ? api : null;
      final cast = _cast!;
      // 音频投屏不用视频投屏那套画面（纹理 + 弹幕 + 简单卡片），直接套用飞牛
      // 音乐探索版播放页：经典两列版式 / 动态粒子舞台 + 流光歌词 + 悬浮条，
      // 效果按历史播放样式恢复（无历史或无法识别即经典）。视频投屏保持不变。
      final Widget page = info.isAudio
          ? FnMusicPlayerPage(
              effects: true,
              source: DlnaCastStageSource(
                cast: cast,
                api: castMusic,
                onEnded: () => unawaited(_endCast()),
              ),
              disposeSource: true,
            )
          : DlnaCastPage(
              cast: cast,
              sourceName: source,
              music: castMusic,
              danmaku: _nva?.danmaku,
              danmakuOn: _nva?.danmakuOn,
              onExit: () => unawaited(_endCast()),
            );
      final route = PageRouteBuilder<void>(
        settings: const RouteSettings(name: 'dlna/cast'),
        opaque: true,
        transitionDuration: const Duration(milliseconds: 220),
        pageBuilder: (context, animation, secondary) => page,
        transitionsBuilder: (context, animation, secondary, child) => FadeTransition(opacity: animation, child: child),
      );
      _route = route;
      unawaited(nav.push(route).then((_) {
        if (!identical(_route, route)) return; // 已经被 _popPage 收掉了
        _route = null;
        // 用户直接关页面（而不是按我们给的退出路径）也要把播放停掉。
        if (_cast?.active ?? false) unawaited(_endCast());
      }));
    } finally {
      _starting = false;
    }
  }

  Future<void> _endCast() async {
    await _cast?.stop();
    await _nva?.setPlayState('stop');
    _popPage();
  }

  void _popPage() {
    final route = _route;
    _route = null;
    if (route == null) return;
    final nav = DoubleBack.navigator?.currentState;
    if (nav == null) return;
    // 按路由移除，不用 maybePop：投屏结束和用户按返回可能同时触发，
    // 两次 pop 会把投屏页下面那一层（shell）也弹掉。
    if (route.isActive) nav.removeRoute(route);
  }

  Future<void> _shutdown() async {
    final nva = _nva;
    _nva = null;
    await nva?.stop();
    final renderer = _renderer;
    _renderer = null;
    renderer?.status.removeListener(_pipStatus);
    await renderer?.stop();
    _popPage();
    final cast = _cast;
    _cast = null;
    cast?.now.removeListener(_onCastChanged);
    await cast?.dispose();
    status.value = const DlnaStatus(running: false);
  }

  Future<void> dispose() async {
    await _shutdown();
  }

  void _log(String message) {
    AppLog.write('[dlna] $message');
  }
}
