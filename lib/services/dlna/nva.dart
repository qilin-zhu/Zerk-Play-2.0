/// NVA 投屏接收端（B站「我的小电视」，1080P）。
///
/// 手机 B站 App 的投屏走的是私有协议，不是 DLNA：
///
///   SSDP 搜 `urn:app-bilibili-com:service:NirvanaControl:3`
///   → 读我们伪装的 description.xml（friendlyName=我的小电视、manufacturer=Bilibili Inc.）
///   → **TCP 9958** 上发 `SETUP /projection NVA/1.0` 完成握手
///   → 之后是同一条连接上的二进制帧：0xe0 指令 / 0xc0 应答 / 0xe4 心跳。
///
/// 手机把 `Play{aid,cid,access_key}` 发过来，我们拿它的 access_key 去要 DASH
/// 地址（必须签名，见 [BiliApi]），再把视频和音频两条流交给 [DlnaCast]。
///
/// 关键点：手机界面上的「暂停 / 继续 / 退出」**完全靠我们主动推 `OnPlayState`**，
/// 只改本地状态它不会变——点了暂停没反应就是这个原因。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';

import '../bili/bili_api.dart';
import 'description.dart';
import 'nva_player.dart';
import 'nva_frames.dart';

export 'nva_frames.dart';

const nvaService = 'urn:app-bilibili-com:service:NirvanaControl:3';

/// 老版本客户端也会按这个 ST 搜。
const nvaServiceLegacy = 'urn:schemas-upnp-org:service:NirvanaControl:3';

const nvaPort = 9958;

/// 标准 DLNA 三服务：(serviceId 后缀, serviceType, controlURL, eventURL, SCPDURL)。
/// 小电视那份描述要把它们绝对指到 DLNA 端口——这份描述是**所有** SSDP 目标共用
/// 的，电视和 Windows 也会读它。
const _dlnaServices = <(String, String, String, String, String)>[
  ('AVTransport', DlnaPaths.avt, DlnaPaths.avtControl, DlnaPaths.avtEvent, DlnaPaths.avtDesc),
  ('RenderingControl', DlnaPaths.rcs, DlnaPaths.rcsControl, DlnaPaths.rcsEvent, DlnaPaths.rcsDesc),
  ('ConnectionManager', DlnaPaths.cms, DlnaPaths.cmsControl, DlnaPaths.cmsEvent, DlnaPaths.cmsDesc),
];

/// `OnPlayState` 的取值，对齐手机端（3 加载、4 播放、5 暂停、7 空闲）。
const _playState = {'LOADING': 3, 'PLAYING': 4, 'PAUSED': 5, 'IDLE': 7};

// ------------------------------------------------------------------ 接收端

final class NvaReceiver {
  NvaReceiver({
    required this.cast,
    required this.uuid,
    this.port = nvaPort,
    BiliApi? api,
    this.log = _noop,
  }) : api = api ?? BiliApi(log: log);

  /// 播放端（投屏用的那个独立 mpv/Media3 实例）。
  final NvaPlayer cast;

  /// 设备身份：`uuid:xxxx` 里的 xxxx，装一次就固定。
  final String uuid;

  final int port;

  /// DLNA 接收端的 HTTP 端口。起来以后由 [DlnaService] 填进来，描述里标准三个
  /// 服务要靠它指回真正处理 SOAP 的那一侧。为 0 表示还没起来（描述里就不报）。
  int dlnaPort = 0;

  final BiliApi api;

  final void Function(String message) log;

  final _clients = <_NvaClient>[];

  final danmaku = ValueNotifier<List<BiliDanmaku>>(const []);
  final danmakuOn = ValueNotifier<bool>(true);

  ServerSocket? _server;
  int? _boundPort;
  Timer? _tick;
  Timer? _abandon;
  var _running = false;

  var _status = 'IDLE';
  var _position = Duration.zero;
  var _duration = Duration.zero;
  var _curQn = 0;
  Map<String, Object?>? _menu;
  var _title = '';

  /// 接收端自己正在调 cast 的 pause/resume/seek：回调照常触发，但不去
  /// 抢先改状态——setPlayState 随后自己回报，避免一次操作推两遍。
  bool _applying = false;

  bool get running => _running;

  bool get playing => _status == 'PLAYING' || _status == 'PAUSED';

  /// 设备身份（UDN / USN / NVA 握手 UUID 三处共用这一个值）。
  ///
  /// 曾猜真机的 `XY…` 格式是门槛；Macast 用标准 uuid4 也全链路通过，而 DLNA
  /// 控制点普遍要求 UDN 是合法 UUID——所以直接用装好时生成的那个。
  String get identity => uuid;

  /// 实际监听端口。测试里用 0 让系统分配，正式跑就是 9958。
  int get boundPort => _boundPort ?? port;

  String locationOn(String ip) => 'http://$ip:$boundPort/description.xml';

  Future<bool> start() async {
    if (_running) return true;
    try {
      // shared: false —— 同一个端口上有第二个实例时必须直接失败，
      // 否则两个进程会各收到一部分握手，谁都不完整。
      _server = await ServerSocket.bind(
        InternetAddress.anyIPv4,
        port,
        shared: false,
      );
    } on Object catch (e) {
      log('[nva] 端口 $port 绑定失败（可能已有本程序在运行）：$e');
      return false;
    }
    _boundPort = _server!.port;
    _running = true;
    // 本机（投屏页面）的暂停/继续/拖进度条：立刻回报手机，不等 1 秒 tick。
    cast.onLocalAction = _onLocalAction;
    _server!.listen(_accept, onError: (Object e) => log('[nva] accept 出错：$e'));
    _tick = Timer.periodic(const Duration(seconds: 1), (_) => _syncTick());
    log('[nva] B站投屏接收端已启动：TCP $boundPort，UDN $identity');
    return true;
  }

  Future<void> stop() async {
    _running = false;
    _tick?.cancel();
    _tick = null;
    _abandon?.cancel();
    _abandon = null;
    for (final c in [..._clients]) {
      try {
        await c.socket.close();
      } on Object catch (_) {}
    }
    _clients.clear();
    try {
      await _server?.close();
    } on Object catch (_) {}
    _server = null;
    await cast.stop();
    api.close();
    danmaku.value = const [];
  }

  // ---------------------------------------------------------- TCP 接入

  void _accept(Socket socket) {
    final client = _NvaClient(socket, socket.remoteAddress.address);
    socket.listen(
      (chunk) => _onData(client, chunk),
      onError: (Object e) {
        log('[nva] ${client.addr} 连接出错：$e');
        unawaited(_drop(client));
      },
      onDone: () => unawaited(_drop(client)),
      cancelOnError: true,
    );
  }

  void _onData(_NvaClient client, List<int> chunk) {
    client.buf = Uint8List.fromList([...client.buf, ...chunk]);
    if (client.ready) {
      _feed(client, client.buf);
      client.buf = Uint8List(0);
      return;
    }
    final split = _findHeaderEnd(client.buf);
    if (split < 0) {
      // 还没等到完整请求头：给握手留 64K 余量，超了就是对端在乱发。
      if (client.buf.length > 65536) unawaited(_drop(client));
      return;
    }
    final head = utf8
        .decode(client.buf.sublist(0, split), allowMalformed: true)
        .split('\r\n');
    final first = head.isEmpty ? '' : head.first;
    final parts = first.split(' ');
    final method = parts.isEmpty ? '' : parts.first;
    if (method == 'SETUP' || method == 'RESTORE' || method == 'STARTRESTORE') {
      final rest = client.buf.sublist(split + 4);
      client.buf = Uint8List(0);
      _handshake(client, parts, head, rest);
      return;
    }
    // 普通 HTTP：POST 的 SOAP 体经常超过一个 TCP 段，攒齐了再一次处理，
    // 截半截的 XML 会让控制点拿到 500 还不知道为什么。Content-Length 和
    // chunked 两种都要支持（有些控制点不报长度直接分块发）。
    final headers = _headers(head);
    final chunked =
        (headers['transfer-encoding'] ?? '').toLowerCase().contains('chunked');
    final cl = int.tryParse(headers['content-length'] ?? '') ?? 0;
    Uint8List body;
    if (chunked) {
      final decoded = _decodeChunked(client.buf.sublist(split + 4));
      if (decoded == null) {
        if (client.buf.length > (1 << 20)) unawaited(_drop(client));
        return;
      }
      body = decoded;
    } else {
      final total = split + 4 + cl;
      if (client.buf.length < total) {
        if (client.buf.length > (1 << 20)) unawaited(_drop(client));
        return;
      }
      body = client.buf.sublist(split + 4, total);
    }
    client.buf = Uint8List(0);
    unawaited(
      _serveHttp(client, method, parts.length > 1 ? parts[1] : '/', head, body),
    );
  }

  void _handshake(
    _NvaClient client,
    List<String> parts,
    List<String> head,
    Uint8List rest,
  ) {
    if (parts.length < 3 ||
        !(parts[2].startsWith('NVA/') || parts[2].startsWith('HTTP/'))) {
      log('[nva] 握手格式不对：${head.isEmpty ? '' : head.first}');
      unawaited(_drop(client));
      return;
    }
    final headers = _headers(head);
    final session = headers['session'] ?? '';
    final phone = headers['uuid'] ?? '';
    if (session.isEmpty || phone.isEmpty) {
      log('[nva] 握手缺少 Session/UUID');
      unawaited(_drop(client));
      return;
    }
    client
      ..session = session
      ..phone = phone
      ..ready = true
      ..lastStatus = 'IDLE';
    _clients.add(client);
    log(
      '[nva] 手机连上了：${client.addr}（${phone.length > 12 ? phone.substring(0, 12) : phone} / session=$session）',
    );
    final proto = parts[2].startsWith('NVA/') ? 'NVA/1.0' : 'HTTP/1.0';
    client.write(
      utf8.encode(
        '$proto 200 OK\r\nNvaVersion: 1\r\nSession: $session\r\n'
        'UUID: $identity\r\nConnection: Keep-Alive\r\nContent-Length: 0\r\n\r\n',
      ),
    );
    _notify(client, 'OnPlayState', {'playState': 7});
    _notify(client, 'OnProgress', {'duration': 0, 'position': 0});
    if (rest.isNotEmpty) _feed(client, rest);
  }

  Future<void> _drop(_NvaClient client) async {
    if (client.dead) return;
    client.dead = true;
    _clients.remove(client);
    log('[nva] 手机断开了：${client.addr}');
    try {
      await client.socket.close();
    } on Object catch (_) {}
    // 手机点「退出投屏」常常只断 TCP，不发 Stop。给 3 秒重连宽限，
    // 期间没人连回来就当成退出，否则接收端会一直播下去。
    if (_clients.isEmpty && playing && _running) {
      log('[nva] 最后一台手机断开，3 秒内没重连就停止播放');
      _abandon?.cancel();
      _abandon = Timer(const Duration(seconds: 3), () {
        if (_clients.isEmpty && playing) {
          log('[nva] 手机已退出投屏（断开且未重连），停止播放');
          unawaited(setPlayState('stop'));
        }
      });
    }
  }

  void _feed(_NvaClient client, Uint8List chunk) {
    late final List<NvaFrame> frames;
    try {
      frames = client.decoder.push(chunk);
    } on Object catch (e) {
      log('[nva] 帧解析失败：$e');
      unawaited(_drop(client));
      return;
    }
    for (final frame in frames) {
      if (frame.kind == 'ping') {
        // 心跳的应答是 **0xc0 空应答**，不是把心跳原样弹回去。
        client.write(frameResponse(frame.id));
      } else if (frame.kind == 'command') {
        unawaited(_handle(client, frame));
      }
    }
  }

  // ---------------------------------------------------------- 指令

  Future<void> _handle(_NvaClient client, NvaFrame frame) async {
    final method = frame.method ?? '';
    final params = frame.data ?? const <String, dynamic>{};
    log('[cmd] ← $method ${_mask(params)}');
    Map<String, Object?>? result;
    try {
      result = await _dispatch(client, method, params);
    } on Object catch (e) {
      log('[cmd]   ✗ $method：$e');
      client.write(
        frameResponse(frame.id, {
          'code': 500,
          'message':
              '${e.toString().length > 160 ? e.toString().substring(0, 160) : e}',
        }),
      );
      if (method == 'Play' || method == 'PlayUrl') {
        _status = 'IDLE';
        client.lastStatus = 'IDLE';
        _notify(client, 'OnPlayState', {
          'playState': 7,
          'error':
              '${e.toString().length > 160 ? e.toString().substring(0, 160) : e}',
        });
      }
      return;
    }
    log('[cmd]   ✓ $method');
    client.write(frameResponse(frame.id, result));
  }

  Future<Map<String, Object?>?> _dispatch(
    _NvaClient client,
    String method,
    Map<String, dynamic> params,
  ) async {
    switch (method) {
      case 'GetVolume':
        return {'volume': 60};
      case 'GetTVInfo':
      case 'GetTvInfo':
        return {
          'name': 'MobileTV',
          'uuid': identity,
          'version': '1',
          'signedIn': false,
          'capability': 0,
        };
      case 'Play':
        // 先告诉手机「在加载」，别让它以为没收到；解析地址要几秒。
        _notify(client, 'OnPlayState', {'playState': 3});
        final media = await api.resolve(params);
        await _apply(client, media, params);
        return null;
      case 'PlayUrl':
        final url = '${params['url'] ?? ''}';
        if (url.isEmpty) throw const BiliException('PlayUrl 需要 url 或 nva_ext');
        log(
          '[playurl] 手机直接给了地址：${url.length > 110 ? url.substring(0, 110) : url}',
        );
        await _apply(
          client,
          BiliMedia(
            videoUrls: [Uri.parse(url)],
            audioUrls: const [],
            title: '${params['title'] ?? 'B站投屏'}',
            qn: const {'curQn': 0, 'userDesireQn': 0, 'supportQnList': []},
          ),
          params,
        );
        return null;
      case 'SwitchQn':
      case 'SwitchQuality':
        final qn = _int(params['qn'] ?? params['Qn']);
        log('[qn] 手机要求切到 qn=$qn（${qnNames[qn] ?? '?'}）');
        final play = Map<String, Object?>.from(client.record)..['qn'] = qn;
        final media = await api.resolve(play);
        final got = _int(media.qn['curQn']);
        if (got != qn) {
          // 平台没给这一档（没权限/会员）：保持当前播放，只如实回报。
          log('[qn]   平台只给到 qn=$got（${qnNames[got] ?? '?'}），保持当前播放');
          final menu = Map<String, Object?>.from(_menu ?? const {});
          menu['curQn'] = _curQn == 0 ? got : _curQn;
          menu['userDesireQn'] = qn;
          _notify(client, 'OnQnSwitch', menu);
          return null;
        }
        await _apply(client, media, play);
        return null;
      case 'Pause':
        await setPlayState('pause');
        return null;
      case 'Resume':
        await setPlayState('resume');
        return null;
      case 'Stop':
        await setPlayState('stop');
        return null;
      case 'Seek':
        await seekTo(
          Duration(milliseconds: (_double(params['seekTs']) * 1000).round()),
        );
        return null;
      case 'SetVolume':
        final volume = _int(params['volume'] ?? params['Volume']);
        await cast.setVolume(volume);
        return null;
      case 'SwitchSpeed':
        log('[speed] 倍速 → ${params['speed']}');
        _notify(client, 'SpeedChanged', {
          'currSpeed': _double(params['speed']) == 0
              ? 1.0
              : _double(params['speed']),
          'supportSpeedList': [0.5, 0.75, 1, 1.25, 1.5, 2],
        });
        return null;
      case 'SwitchDanmaku':
        final open = params['open'];
        danmakuOn.value =
            !(open == false || '${open ?? ''}'.toLowerCase() == 'false');
        return null;
      case 'SendDanmaku':
        log('[danmaku] 手机发弹幕：${params['content']}');
        return null;
    }
    throw BiliException('未支持的指令 $method');
  }

  Future<void> _apply(
    _NvaClient client,
    BiliMedia media,
    Map<String, dynamic> params,
  ) async {
    final video = media.video;
    if (video == null) throw const BiliException('没有可播放的地址');
    _status = 'PLAYING';
    _position = Duration(
      milliseconds: (_double(params['seekTs']) * 1000).round(),
    );
    _duration = media.duration;
    _curQn = _int(media.qn['curQn']);
    _menu = media.qn;
    _title = media.title;
    client.record = params;
    client.lastStatus = 'PLAYING';

    final menu = (media.qn['supportQnList'] as List?) ?? const [];
    log(
      '[qn] 清晰度：平台实际给 qn=$_curQn（${qnNames[_curQn] ?? '?'}），菜单 ${menu.length} 档',
    );
    log('[media] 视频：${media.title}');
    if (media.resolution.isNotEmpty) {
      log('[media] 实际码流：${media.resolution}（${media.codec}）');
    }
    log(
      '[media] 视频流：${video.toString().length > 120 ? video.toString().substring(0, 120) : video}',
    );
    if (media.audio != null) {
      final a = media.audio!;
      log(
        '[media] 音频流：${a.toString().length > 120 ? a.toString().substring(0, 120) : a}',
      );
    }

    // 弹幕和播放并行拉；失败不影响播放。
    final cid = '${(media.playItem['cid'] ?? params['cid'] ?? '')}';
    danmaku.value = const [];
    if (!media.isLive && cid.isNotEmpty) {
      unawaited(
        api.danmaku(cid).then((list) {
          if (_status != 'IDLE') danmaku.value = list;
        }),
      );
    }

    try {
      // B站 CDN 校验 Referer，缺了 403（2026-12-12 真机日志确认：播放接口成功、
      // mpv 拉流全 403 → 黑一下屏）。流经 ChunkedProxy 注入这组头再拉。
      _applying = true;
      try {
        await cast.playCandidates(
          media.videoUrls,
          audioUrls: media.audioUrls,
          title: media.title,
          headers: biliCdnHeaders,
        );
        if (_position > Duration.zero) await cast.seek(_position);
      } finally {
        _applying = false;
      }
    } on Object catch (e) {
      _status = 'IDLE';
      client.lastStatus = 'IDLE';
      _notify(client, 'OnPlayState', {'playState': 7, 'error': '$e'});
      rethrow;
    }

    _notify(client, 'OnEpisodeSwitch', {
      'playItem': media.playItem,
      'qnDesc': media.qn,
      'title': media.title,
    });
    _notify(client, 'OnQnSwitch', media.qn);
    _notify(client, 'SpeedChanged', {
      'currSpeed': 1.0,
      'supportSpeedList': [0.5, 0.75, 1, 1.25, 1.5, 2],
    });
    _notify(client, 'OnPlayState', {'playState': 4});
    _notify(client, 'PLAY_SUCCESS', const {});
    log('[state] 已开始播放：$_title');
  }

  // ---------------------------------------------------------- 状态

  /// 暂停 / 继续 / 停止的唯一入口：改完立刻回报手机。
  Future<void> setPlayState(String action) async {
    if (action == 'stop') {
      _status = 'IDLE';
      _position = Duration.zero;
      _curQn = 0;
      _title = '';
      _menu = null;
      for (final c in _clients) {
        c.record = const {};
      }
      broadcastState(force: true);
      danmaku.value = const [];
      await cast.stop();
      return;
    }
    final target = action == 'pause' ? 'PAUSED' : 'PLAYING';
    if (!playing) {
      throw BiliException('当前没有在播放，不能${target == 'PAUSED' ? '暂停' : '继续'}');
    }
    _applying = true;
    try {
      if (target == 'PAUSED') {
        await cast.pause();
        log('[state] 暂停播放');
      } else {
        await cast.resume();
        log('[state] 继续播放');
      }
    } finally {
      _applying = false;
    }
    _status = target;
    broadcastState(force: true);
  }

  Future<void> seekTo(Duration position) async {
    if (!playing) throw const BiliException('当前没有在播放，不能跳转进度');
    final total = _duration.inMilliseconds;
    var pos = position.inMilliseconds < 0 ? 0 : position.inMilliseconds;
    if (total > 0 && pos > total) pos = total;
    _position = Duration(milliseconds: pos);
    _applying = true;
    try {
      await cast.seek(_position);
    } finally {
      _applying = false;
    }
    broadcastProgress();
    log('[state] 进度跳到 ${pos ~/ 1000}s（已回报手机 OnProgress）');
  }

  /// 本机（投屏页面）操作：暂停/继续/拖进度条。立即对齐并回报，不等 1 秒 tick。
  void _onLocalAction() {
    if (_applying) return;
    if (!playing) return;
    if (!cast.hasSession) {
      // 本机把投屏停了（退出页面的路径之外，例如播放器自己崩了）：手机也归零。
      _status = 'IDLE';
      _position = Duration.zero;
      broadcastState(force: true);
      log('[state] 本机停止播放，已回报手机 playState=7');
      return;
    }
    final total = cast.duration;
    if (total > Duration.zero) _duration = total;
    final pos = cast.position;
    if (pos > Duration.zero) _position = pos;
    // 本机暂停/继续不经过指令入口，状态只能从播放器反查。
    final real = cast.paused ? 'PAUSED' : 'PLAYING';
    if (real != _status) {
      _status = real;
      broadcastState(force: true);
      log('[state] 本机${real == 'PAUSED' ? '暂停' : '继续'}，已回报手机');
    }
    broadcastProgress();
  }

  void broadcastState({bool force = false}) {
    final play = _playState[_status] ?? 7;
    for (final c in [..._clients]) {
      if (!force && c.lastStatus == _status) continue;
      c.lastStatus = _status;
      _notify(c, 'OnPlayState', {'playState': play});
      log('[state] → ${c.addr} 回报 playState=$play（$_status）');
    }
  }

  void broadcastProgress() {
    for (final c in [..._clients]) {
      _notify(c, 'OnProgress', {
        'duration': _duration.inSeconds,
        'position': _position.inSeconds,
      });
    }
  }

  void _syncTick() {
    if (!playing) return;
    final total = cast.duration;
    if (total > Duration.zero) _duration = total;
    final pos = cast.position;
    if (pos > Duration.zero) _position = pos;
    // 用户在电视上按了返回 / 播放器出错：投屏会话已经结束，手机那边也得归零。
    if (!cast.hasSession) {
      _status = 'IDLE';
      _position = Duration.zero;
      broadcastState(force: true);
      log('[state] 投屏结束（本机播放器已停止）');
      return;
    }
    // 兜底：本机暂停/继续正常走 onLocalAction 回调，这里再对一次，
    // 回调链路出问题时状态最多延迟一秒也能对上。
    final real = cast.paused ? 'PAUSED' : 'PLAYING';
    if (real != _status) {
      _status = real;
      broadcastState(force: true);
      log('[state] 播放器状态对齐为 $_status（tick 兜底），已回报手机');
    }
    broadcastState();
    broadcastProgress();
  }

  void _notify(_NvaClient client, String method, Map<String, Object?> data) {
    client.counter += 1;
    client.write(frameCommand(client.counter, method, data));
  }

  // ---------------------------------------------------------- HTTP（伪装 DLNA）

  Future<void> _serveHttp(
    _NvaClient client,
    String method,
    String target,
    List<String> head,
    Uint8List body,
  ) async {
    // 有的控制点把完整 URL 写进请求行（代理风格），剥掉 scheme/host 只留路径。
    var path = target;
    if (path.startsWith('http://') || path.startsWith('https://')) {
      final u = Uri.tryParse(path);
      path = u == null ? '/' : '${u.path}${u.query.isEmpty ? '' : '?${u.query}'}';
    }
    final headers = _headers(head);
    final host = (headers['host'] ?? '127.0.0.1').split(':').first;

    // 标准 DLNA 的请求**代理**给渲染器：描述里的 controlURL 是相对路径（Macast
    // 也是这么做的），无论控制点拿 URLBase 还是描述地址当 base 都会落到 9958，
    // 由这里转发到 49152——避免「绝对地址 + 某些栈盲目拼 base」产生垃圾 URL。
    final isLocal = path.contains('description.xml') ||
        path.contains('device.xml') ||
        path == '/dd.xml' ||
        path == '/' ||
        path.contains('NirvanaControl');
    if (!isLocal) {
      final ok =
          dlnaPort > 0 && await _proxyToDlna(client, method, path, head, body);
      if (ok) {
        // 应答已写回，连接按 close 处理——残料绝不能被当成下一个请求再解析一遍。
        unawaited(_drop(client));
        return;
      }
      _httpReply(client, 404, 'text/plain', 'not found');
      unawaited(_drop(client));
      return;
    }

    String bodyOut;
    var type = 'text/xml; charset=utf-8';
    if (path.contains('description.xml') ||
        path.contains('device.xml') ||
        path == '/dd.xml' ||
        path == '/') {
      bodyOut = _descriptionXml(host);
    } else if (path.contains('NirvanaControl.xml')) {
      bodyOut = _scpdXml();
    } else if (path.contains('NirvanaControl/action') && method == 'POST') {
      final action = (headers['soapaction'] ?? '')
          .split('#')
          .last
          .replaceAll('"', '')
          .trim();
      log(
        '[soap] 收到 SOAP 动作 ${action.isEmpty ? 'unknown' : action}（来自 ${client.addr}）',
      );
      bodyOut = _soap(action);
    } else {
      _httpReply(client, 404, 'text/plain', 'not found');
      unawaited(_drop(client));
      return;
    }
    _httpReply(client, 200, type, bodyOut);
    unawaited(_drop(client));
  }

  void _httpReply(_NvaClient client, int code, String type, String body) {
    final raw = utf8.encode(body);
    client.write(
      utf8.encode(
        'HTTP/1.1 $code ${code == 200 ? 'OK' : 'Not Found'}\r\n'
        'Content-Type: $type\r\n'
        'Content-Length: ${raw.length}\r\n'
        'Connection: close\r\n\r\n',
      ),
    );
    client.write(raw);
  }

  /// 把 9958 上收到的标准 DLNA 请求转发给渲染器（127.0.0.1:[dlnaPort]），
  /// 响应原样写回。返回 false 表示没转发成功（调用方自己回 404）。
  Future<bool> _proxyToDlna(
    _NvaClient client,
    String method,
    String path,
    List<String> head,
    Uint8List body,
  ) async {
    final hc = HttpClient()..connectionTimeout = const Duration(seconds: 5);
    try {
      final req = await hc.open(
        method,
        InternetAddress.loopbackIPv4.address,
        dlnaPort,
        path,
      );
      for (final line in head.skip(1)) {
        final i = line.indexOf(':');
        if (i <= 0) continue;
        final name = line.substring(0, i).trim();
        final value = line.substring(i + 1).trim();
        final lower = name.toLowerCase();
        // Host 换成回环目标；逐跳头交给 Dart 自己定。
        if (lower == 'host' ||
            lower == 'content-length' ||
            lower == 'connection' ||
            lower == 'transfer-encoding' ||
            lower == 'accept-encoding') {
          continue;
        }
        req.headers.add(name, value);
      }
      if (body.isNotEmpty) {
        req.headers.set(HttpHeaders.contentLengthHeader, body.length);
        req.add(body);
      }
      final res = await req.close();
      final data = await _readAll(res);
      final type =
          res.headers.contentType?.toString() ?? 'text/xml; charset="utf-8"';
      client.write(
        utf8.encode(
          'HTTP/1.1 ${res.statusCode} ${res.reasonPhrase}\r\n'
          'Content-Type: $type\r\n'
          'Content-Length: ${data.length}\r\n'
          'Connection: close\r\n\r\n',
        ),
      );
      if (data.isNotEmpty) client.write(data);
      log('[nva] ${method.toUpperCase()} $path → 渲染器 ${res.statusCode}');
      return true;
    } on Object catch (e) {
      log('[nva] 代理 DLNA 请求失败（$method $path）：$e');
      return false;
    } finally {
      hc.close(force: true);
    }
  }

  String _descriptionXml(String host) {
    final nvaBase = 'http://$host:$boundPort';
    // 标准三服务**全用相对路径**（生效与否取决于 dlnaPort 是否已就绪，没就绪
    // 就不报——控制点拿到 404 总好过拿到一个连不上的地址）。base 是 9958，
    // 请求会先落在这里，再被 _proxyToDlna 转给渲染器。
    final services = [
      if (dlnaPort > 0)
        for (final s in _dlnaServices)
          '<service><serviceType>${s.$2}</serviceType>'
              '<serviceId>urn:upnp-org:serviceId:${s.$1}</serviceId>'
              '<controlURL>${s.$3}</controlURL>'
              '<eventSubURL>${s.$4}</eventSubURL>'
              '<SCPDURL>${s.$5}</SCPDURL></service>',
      '<service><serviceType>$nvaService</serviceType>'
          '<serviceId>urn:app-bilibili-com:serviceId:NirvanaControl</serviceId>'
          '<controlURL>/NirvanaControl/action</controlURL>'
          '<eventSubURL>/NirvanaControl/event</eventSubURL>'
          '<SCPDURL>/dlna/NirvanaControl.xml</SCPDURL></service>',
    ].join();
    return '<?xml version="1.0"?>'
        '<root xmlns="urn:schemas-upnp-org:device-1-0"'
        ' xmlns:dlna="urn:schemas-dlna-org:device-1-0">'
        '<specVersion><major>1</major><minor>0</minor></specVersion>'
        '<URLBase>$nvaBase</URLBase>'
        '<device><deviceType>urn:schemas-upnp-org:device:MediaRenderer:1</deviceType>'
        // B站 App 按 friendlyName 识别小电视（Macast 真机插件也是写死的这个值），
        // 改成别的名字手机就只当它是普通 DLNA 设备——这个名字不能自定义。
        '<friendlyName>我的小电视</friendlyName>'
        '<manufacturer>Bilibili Inc.</manufacturer>'
        '<manufacturerURL>https://bilibili.com/</manufacturerURL>'
        '<modelName>MobileTV NVA compatibility</modelName>'
        '<modelDescription>云视听小电视</modelDescription>'
        '<modelNumber>1.0</modelNumber>'
        '<UDN>uuid:$identity</UDN>'
        '<dlna:X_DLNADOC>DMR-1.50</dlna:X_DLNADOC>'
        '<X_brandName>MobileTV</X_brandName>'
        '<hostVersion>25</hostVersion><ottVersion>106400</ottVersion>'
        '<channelName>master</channelName><capability>254</capability>'
        '<serviceList>$services</serviceList></device></root>';
  }

  String _scpdXml() {
    const vars = [
      'PackageName',
      'AppKey',
      'Signature',
      'CurrentSignedIn',
      'VipInfo',
    ];
    return '<?xml version="1.0"?><scpd xmlns="urn:schemas-upnp-org:service-1-0">'
        '<specVersion><major>1</major><minor>0</minor></specVersion><actionList>'
        '<action><name>GetAppInfo</name><argumentList>'
        '<argument><name>PackageName</name><direction>out</direction><relatedStateVariable>PackageName</relatedStateVariable></argument>'
        '<argument><name>AppKey</name><direction>out</direction><relatedStateVariable>AppKey</relatedStateVariable></argument>'
        '<argument><name>Signature</name><direction>out</direction><relatedStateVariable>Signature</relatedStateVariable></argument>'
        '<argument><name>CurrentSignedIn</name><direction>out</direction><relatedStateVariable>CurrentSignedIn</relatedStateVariable></argument>'
        '</argumentList></action>'
        '<action><name>GetAccountInfo</name><argumentList>'
        '<argument><name>VipInfo</name><direction>out</direction><relatedStateVariable>VipInfo</relatedStateVariable></argument>'
        '</argumentList></action></actionList><serviceStateTable>'
        '${vars.map((n) => '<stateVariable sendEvents="no"><name>$n</name><dataType>string</dataType></stateVariable>').join()}'
        '</serviceStateTable></scpd>';
  }

  String _soap(String action) {
    Map<String, String>? values;
    if (action == 'GetAppInfo') {
      values = {
        'PackageName': 'com.xiaodianshi.tv.yst',
        'AppKey': '0000000000000000',
        'Signature': '0000000000000000',
        'CurrentSignedIn': '0',
      };
    } else if (action == 'GetAccountInfo') {
      values = {'VipInfo': '0'};
    }
    if (values == null) {
      return '<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body>'
          '<s:Fault><faultcode>s:Client</faultcode><faultstring>Unsupported</faultstring>'
          '</s:Fault></s:Body></s:Envelope>';
    }
    final inner = values.entries
        .map((e) => '<${e.key}>${e.value}</${e.key}>')
        .join();
    return '<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body>'
        '<u:${action}Response xmlns:u="$nvaService">$inner</u:${action}Response>'
        '</s:Body></s:Envelope>';
  }
}

// ------------------------------------------------------------------ 内部

final class _NvaClient {
  _NvaClient(this.socket, this.addr);

  final Socket socket;
  final String addr;
  final decoder = NvaDecoder();
  Uint8List buf = Uint8List(0);
  String session = '';
  String phone = '';
  bool ready = false;
  bool dead = false;
  int counter = 200;
  Map<String, Object?> record = const {};
  String? lastStatus;

  void write(List<int> bytes) {
    if (dead) return;
    try {
      socket.add(bytes);
    } on Object catch (_) {
      // 对端已经走了，下一次 recv 会触发 onDone。
    }
  }
}

/// 解码 chunked 请求体。没攒到终止块返回 null（调用方继续等）；
/// 格式非法也返回 null 外交由调用方超量丢弃。
Uint8List? _decodeChunked(Uint8List data) {
  final out = BytesBuilder();
  var i = 0;
  while (true) {
    final lineEnd = _indexOfCrlf(data, i);
    if (lineEnd < 0) return null;
    final line = String.fromCharCodes(data.sublist(i, lineEnd));
    final semi = line.indexOf(';');
    final sizeHex = (semi < 0 ? line : line.substring(0, semi)).trim();
    final size = int.tryParse(sizeHex, radix: 16);
    if (size == null || size < 0) return null;
    i = lineEnd + 2;
    if (size == 0) return out.takeBytes();
    if (i + size > data.length) return null;
    out.add(data.sublist(i, i + size));
    i += size;
    if (i + 2 > data.length) return null;
    i += 2; // 块数据后的 CRLF
  }
}

int _indexOfCrlf(Uint8List data, int from) {
  for (var i = from; i + 1 < data.length; i++) {
    if (data[i] == 13 && data[i + 1] == 10) return i;
  }
  return -1;
}

Future<Uint8List> _readAll(HttpClientResponse res) async {
  final out = BytesBuilder();
  await for (final chunk in res) {
    out.add(chunk);
  }
  return out.takeBytes();
}

int _findHeaderEnd(Uint8List buf) {
  for (var i = 0; i + 3 < buf.length; i++) {
    if (buf[i] == 13 &&
        buf[i + 1] == 10 &&
        buf[i + 2] == 13 &&
        buf[i + 3] == 10) {
      return i;
    }
  }
  return -1;
}

Map<String, String> _headers(List<String> lines) {
  final out = <String, String>{};
  for (final line in lines.skip(1)) {
    final i = line.indexOf(':');
    if (i <= 0) continue;
    out[line.substring(0, i).trim().toLowerCase()] = line
        .substring(i + 1)
        .trim();
  }
  return out;
}

String _mask(Map<String, dynamic> params) {
  final out = <String, Object?>{};
  params.forEach((k, v) {
    if ((k == 'accessKey' || k == 'access_key') &&
        v is String &&
        v.isNotEmpty) {
      out[k] = '<${v.length} 字符>';
    } else if (v is String && v.length > 60) {
      out[k] = '${v.substring(0, 60)}…';
    } else {
      out[k] = v;
    }
  });
  return jsonEncode(out);
}

int _int(Object? v) {
  if (v is int) return v;
  if (v is num) return v.round();
  return int.tryParse('${v ?? ''}') ?? 0;
}

double _double(Object? v) {
  if (v is num) return v.toDouble();
  return double.tryParse('${v ?? ''}') ?? 0;
}

void _noop(String message) {}
