/// 把 DLNA 接收端接进应用：按设置启停、给渲染器一个播放端、把投屏画面推到屏幕上。
///
/// 渲染器（协议）、播放端（[DlnaCast]）、页面（[DlnaCastPage]）各自独立，这层
/// 只负责三件在别处都不该管的事：
///   1. 设备身份：UDN 存进 SharedPreferences，装上以后就不变（控制点靠它去重，
///      每次重启换一个 uuid 会让手机的投屏列表里堆出一串同名设备）；
///   2. 起投时先让主播放器退出——一个屏幕上不能同时开两路全屏播放；
///   3. 谁负责收页面：投屏页由这里 push，用户按返回或播放结束由这里收。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;

import 'package:flutter/widgets.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import '../../app/app_settings.dart';
import '../../core/host.dart';
import '../../core/log/app_log.dart';
import '../../playback/dlna/cast_page.dart';
import '../../playback/dlna/cast_player.dart';
import '../../playback/playback_bus.dart';
import '../../ui/core/navigation.dart';
import '../../ui/core/playback_launcher.dart';
import 'bili_login.dart';
import 'renderer.dart';

final class DlnaService {
  DlnaService();

  static const _uuidKey = 'dlna.uuid';
  static const _biliTokenKey = 'dlna.biliToken';
  static const _biliNameKey = 'dlna.biliName';
  static const _biliMidKey = 'dlna.biliMid';

  DlnaCast? _cast;
  DlnaRenderer? _renderer;
  Route<void>? _route;
  bool _applying = false;
  bool _starting = false;

  /// 设置页用它显示「设备叫什么、地址在哪、有没有起来」。
  final status = ValueNotifier<DlnaStatus>(const DlnaStatus(running: false));

  /// B站账号状态（1080P 投屏要用 TV 端身份的 token，普通 DLNA 封顶 720P）。
  final bili = ValueNotifier<BiliLoginUi>(const BiliLoginUi());

  BiliTvLogin? _biliLogin;
  BiliQrSession? _biliQr;
  Timer? _biliTimer;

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
      final uuid = await _deviceUuid();
      final cast = DlnaCast(acceptInvalidCertificates: settings.acceptInvalidCertificates, onLog: _log);
      _cast = cast;
      cast.now.addListener(_onCastChanged);
      final renderer = DlnaRenderer(
        uuid: uuid,
        deviceName: resolved,
        modelNumber: AppLog.appVersion.split('+').first,
        output: cast,
        log: _log,
      );
      _renderer = renderer;
      renderer.status.addListener(_pipStatus);
      await renderer.start();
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
      final route = PageRouteBuilder<void>(
        settings: const RouteSettings(name: 'dlna/cast'),
        opaque: true,
        transitionDuration: const Duration(milliseconds: 220),
        pageBuilder: (context, animation, secondary) => DlnaCastPage(
          cast: _cast!,
          sourceName: source,
          onExit: () => unawaited(_endCast()),
        ),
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
    _stopBiliPolling();
    _biliLogin?.close();
    await _shutdown();
  }

  // ---- B站账号（1080P 投屏） ----

  /// 装上以后先看有没有存过 token，有就直接显示「已登录」。
  Future<void> loadBiliAccount() async {
    final prefs = await SharedPreferences.getInstance();
    final token = prefs.getString(_biliTokenKey);
    if (token == null || token.isEmpty) return;
    final name = prefs.getString(_biliNameKey);
    bili.value = BiliLoginUi(loggedIn: true, name: name);
    // 昵称没存下来（上次取失败）就补一次，失败也无所谓。
    if (name == null || name.isEmpty) unawaited(_fetchBiliName(token));
  }

  /// 拿一张新的登录二维码并开始轮询。
  Future<void> startBiliLogin() async {
    _stopBiliPolling();
    bili.value = const BiliLoginUi();
    try {
      final login = _biliLogin ??= BiliTvLogin(log: _log);
      final session = await login.start();
      _biliQr = session;
      bili.value = BiliLoginUi(qrUrl: session.url);
      _log('B站登录二维码已生成，等手机扫码');
      _biliTimer = Timer.periodic(const Duration(seconds: 2), (_) => unawaited(_pollBili()));
    } on Object catch (e) {
      _log('B站登录二维码获取失败：$e');
      bili.value = BiliLoginUi(error: '$e');
    }
  }

  Future<void> _pollBili() async {
    final session = _biliQr;
    final login = _biliLogin;
    if (session == null || login == null) return;
    try {
      final result = await login.poll(session);
      switch (result.state) {
        case BiliLoginState.waiting:
        case BiliLoginState.scanned:
          if (bili.value.state != result.state) bili.value = bili.value.copyWith(state: result.state);
        case BiliLoginState.confirmed:
          _stopBiliPolling();
          _biliQr = null;
          final token = result.accessToken!;
          final prefs = await SharedPreferences.getInstance();
          await prefs.setString(_biliTokenKey, token);
          if (result.mid != null) await prefs.setInt(_biliMidKey, result.mid!);
          bili.value = const BiliLoginUi(loggedIn: true, state: BiliLoginState.confirmed);
          _log('B站账号已登录（mid=${result.mid}），投屏可以按 1080P 要地址了');
          unawaited(_fetchBiliName(token));
        case BiliLoginState.expired:
          _stopBiliPolling();
          _biliQr = null;
          bili.value = BiliLoginUi(state: BiliLoginState.expired, error: result.message);
        case BiliLoginState.failed:
          _stopBiliPolling();
          bili.value = bili.value.copyWith(state: BiliLoginState.failed, error: result.message);
      }
    } on Object catch (e) {
      // 单次网络抖动不算失败，下一轮继续。
      _log('B站登录轮询出错：$e');
    }
  }

  /// 用 token 换昵称，只为在设置里显示「已登录：xxx」。
  Future<void> _fetchBiliName(String token) async {
    try {
      final res = await http.get(Uri.parse('https://api.bilibili.com/x/web-interface/nav?access_key=$token'));
      final json = jsonDecode(res.body);
      final data = json is Map<String, dynamic> ? json['data'] as Map<String, dynamic>? : null;
      final name = data?['uname'] as String?;
      if (name == null || name.isEmpty) return;
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_biliNameKey, name);
      bili.value = bili.value.copyWith(loggedIn: true, name: name);
    } on Object catch (e) {
      _log('取 B站昵称失败：$e');
    }
  }

  Future<void> signOutBili() async {
    _stopBiliPolling();
    _biliQr = null;
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_biliTokenKey);
    await prefs.remove(_biliNameKey);
    await prefs.remove(_biliMidKey);
    bili.value = const BiliLoginUi();
    _log('B站账号已退出');
  }

  void _stopBiliPolling() {
    _biliTimer?.cancel();
    _biliTimer = null;
  }

  void _log(String message) {
    AppLog.write('[dlna] $message');
  }
}
