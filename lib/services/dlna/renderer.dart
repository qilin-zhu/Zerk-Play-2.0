/// DLNA / UPnP MediaRenderer，只接 URL 不转码。
///
/// 控制点（手机投屏、电视自带的「投射到设备」、Windows 的「播放到设备」）经过
/// 三跳找到这里：
///
///   SSDP 组播搜索 → 我们应答 LOCATION → 控制点读 /dd.xml 与各服务 SCPD
///   → 调 /AVTransport/control 上的 SetAVTransportURI + Play。
///
/// 所以这个类只做两件事：把 UPnP 的动作翻译成 [DlnaOutput] 上的操作，以及把
/// 播放状态按事件（GENA）和轮询（GetPositionInfo）两种方式如实报回去。真正
/// 解码/渲染的是 [DlnaOutput] 的实现，这里不碰播放器。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'description.dart';
import 'didl.dart';
import 'multicast_lock.dart';
import 'ssdp.dart';
import 'xml.dart';

/// 播放端要提供的能力。位置/时长/暂停状态都是同步读的：控制点轮询很密
/// （不少电视每秒一次 GetPositionInfo），异步读会把这种轮询放大成排队。
abstract interface class DlnaOutput {
  /// 起播（或换片）。换片要先停掉上一部。
  ///
  /// [audio] 是独立音轨：B站的 DASH 音视频分成两条流，只给视频那条会没声音。
  /// [meta] 是 DIDL-Lite 解析出的曲目信息（DLNA 音频投屏的歌词匹配用），
  /// B站投屏等没有的传 null。
  Future<void> play(Uri uri, {Uri? audio, String? title, DidlMeta? meta});

  Future<void> resume();

  Future<void> pause();

  Future<void> stop();

  Future<void> seek(Duration position);

  /// 音量 0..100。实现不支持就当作成功（控制点会因为失败而反复重试）。
  Future<void> setVolume(int volume);

  Future<void> setMuted(bool muted);

  bool get active;

  bool get paused;

  Duration get position;

  Duration get duration;
}

/// 渲染器对外暴露的状态，给设置页显示「在哪、什么名字」。
final class DlnaStatus {
  const DlnaStatus({required this.running, this.address, this.error});

  final bool running;
  final String? address;
  final String? error;
}

/// Sink 里声明能吃的格式。控制点会拿这个判断「这个视频它能不能放」，
/// 报得太保守会直接被判「不支持该格式」，所以宁可写宽。
const _sinkProtocolInfo = 'http-get:*:video/mp4:*,'
    'http-get:*:video/x-matroska:*,'
    'http-get:*:video/webm:*,'
    'http-get:*:video/mpeg:*,'
    'http-get:*:video/MP2T:*,'
    'http-get:*:video/quicktime:*,'
    'http-get:*:application/vnd.apple.mpegurl:*,'
    'http-get:*:application/x-mpegurl:*,'
    'http-get:*:audio/mpeg:*,'
    'http-get:*:audio/mp4:*,'
    'http-get:*:audio/x-flac:*,'
    'http-get:*:audio/wav:*,'
    'http-get:*:image/jpeg:*,'
    'http-get:*:image/png:*';

final class DlnaRenderer {
  DlnaRenderer({
    required this.uuid,
    required this.deviceName,
    required this.modelNumber,
    required this.output,
    this.log = _noop,
    this.addressOverride,
    this.withSsdp = true,
    this.extraTargets = const <String>[],
    this.extraLocation,
  });

  /// 额外的 SSDP 搜索目标（B站投屏的 ST），`ssdp:all` 时也会一起应答。
  final List<String> extraTargets;

  /// 这些额外目标该指向哪个设备描述（它们在另一个端口上）。
  final String Function(String ip)? extraLocation;

  /// `uuid:xxxxxxxx-…`，装上以后就固定，控制点靠它去重。
  final String uuid;

  final String deviceName;

  final String modelNumber;

  final DlnaOutput output;

  final void Function(String message) log;

  /// 测试用：跳过网卡探测，直接指定对外公布的地址（也是「只绑某块网卡」的入口）。
  final String? addressOverride;

  /// 测试用：关掉 SSDP（单测里不该往局域网里喊通告）。
  final bool withSsdp;

  final status = ValueNotifier<DlnaStatus>(const DlnaStatus(running: false));

  final _multicast = MulticastLock();
  HttpServer? _http;
  SsdpResponder? _ssdp;
  Timer? _watch;
  String? _address;
  int _port = 0;

  /// 本机所有可用的 IPv4（不含回环/链路本地）。控制点从哪张网卡来，LOCATION
  /// 就回哪张网卡的地址——这台机器上常挂着 VPN/虚拟网卡，只挑一个「最像局域网」
  /// 的地址会在多网段机器上直接给出对方连不上的地址。
  List<String> _locals = const [];

  /// SSDP 当前绑定的网卡快照，用来判断「网卡变了要不要重绑」。
  List<String> _ssdpLocals = const [];

  /// 要监听哪些网卡。SSDP 拿它去「按网卡」加入组播——只绑 0.0.0.0 时系统会把
  /// 组播加入落到默认网卡（这台机器上是 VPN），手机在 WLAN 喊 M-SEARCH 收不到。
  List<NetworkInterface> _ifaces = const [];
  Timer? _localsTimer;

  // ---- AVTransport 状态 ----
  String? _uri;
  String _metadata = '';
  String? _nextUri;
  String _nextMetadata = '';
  bool _starting = false;
  String? _title;
  DidlMeta _meta = const DidlMeta();
  int _volume = 100;
  bool _muted = false;

  // ---- GENA 订阅 ----
  final _subs = <String, _Subscription>{};
  int _seq = 0;
  String _lastReported = 'NO_MEDIA_PRESENT';

  Uri? get descriptionUrl => _address == null ? null : Uri.parse('http://$_address:$_port/dd.xml');

  String? get address => _address;

  /// HTTP 服务实际监听的端口。小电视那份描述要把标准三个服务指回这里。
  int get port => _port;

  Future<void> start() async {
    if (_http != null) return;
    final address = addressOverride ?? await lanAddress();
    if (address == null) {
      status.value = const DlnaStatus(running: false, error: 'no network');
      log('没有局域网地址，投屏不可用');
      return;
    }
    _address = address;
    await _refreshLocals();
    _localsTimer = Timer.periodic(const Duration(seconds: 60), (_) => unawaited(_refreshLocals()));
    final http = await _bindHttp();
    _http = http;
    _port = http.port;
    log('投屏接收已启动：http://$address:$_port/dd.xml');
    http.listen((r) => unawaited(_handle(r)), onError: (Object e) => log('HTTP: $e'));

    if (!withSsdp) {
      _watch = Timer.periodic(const Duration(seconds: 1), (_) => _tick());
      status.value = DlnaStatus(running: true, address: 'http://$address:$_port/dd.xml');
      return;
    }
    await _multicast.acquire();
    final ssdp = _newSsdp();
    _ssdp = ssdp;
    _ssdpLocals = List.of(_locals);
    await ssdp.start();

    _watch = Timer.periodic(const Duration(seconds: 1), (_) => _tick());
    status.value = DlnaStatus(running: true, address: 'http://$address:$_port/dd.xml');
  }

  SsdpResponder _newSsdp() => SsdpResponder(
        uuid: uuid,
        location: 'http://$_address:$_port/dd.xml',
        locationFor: _locationFor,
        // 每块网卡各绑一个 1900 socket：只 join 一次组播时，系统会把加入落到默认
        // 网卡（这台机器上是 VPN），手机在 WLAN 喊 M-SEARCH 根本收不到。
        interfaces: _ifaces,
        localFor: _localFor,
        locationOn: (ip) => 'http://$ip:$_port/dd.xml',
        extraTargets: extraTargets,
        // NVA 起来以后，**所有**搜索目标都指向小电视那份描述，不再按 ST 分端口。
        locationForTarget: extraLocation == null ? null : nvaLocationFor(extraLocation!),
        // 小电视的身份就是 MobileTV，SERVER 头也照真机写——有些控制点拿它做粗筛。
        server: extraLocation != null
            ? '${_platformName()}/10.0 UPnP/1.0 MobileTV/1'
            : '${_platformName()}/10.0 UPnP/1.0 Zerk-Play/$modelNumber',
        log: log,
      );

  /// 按控制点的来源地址挑一个本机地址。同网段优先，挑不到就用默认的。
  String _locationFor(String? remoteIp) => 'http://${pickLocalFor(_locals, remoteIp, _address)}:$_port/dd.xml';

  /// 同上，但只返回地址本身：SSDP 用它决定「从哪块网卡的 socket 回包」。
  String? _localFor(String? remoteIp) => pickLocalFor(_locals, remoteIp, _address);

  /// dd.xml 里的 URLBase：优先用请求的 Host（它一定是控制点连得上的那条路）。
  String _requestLocation(HttpRequest request) {
    final host = request.headers.value(HttpHeaders.hostHeader);
    final fallback = 'http://$_address:$_port/dd.xml';
    if (host == null || host.isEmpty) return fallback;
    // Host 可能是 IPv6 字面量（[::1]:80），投屏用不上，直接退回。
    if (host.startsWith('[')) return fallback;
    return 'http://$host/dd.xml';
  }

  Future<void> _refreshLocals() async {
    try {
      final list = <String>[];
      final ifaces = <NetworkInterface>[];
      for (final iface in await NetworkInterface.list(type: InternetAddressType.IPv4)) {
        var used = false;
        for (final a in iface.addresses) {
          if (a.isLoopback || a.isLinkLocal) continue;
          list.add(a.address);
          used = true;
        }
        if (used) ifaces.add(iface);
      }
      if (list.isEmpty) return;
      final changed = !listEquals(list, _locals);
      _locals = list;
      _ifaces = ifaces;
      // 网卡变了（插网线、Wi-Fi 换了网段、VPN 起来/断开）就得重新按网卡绑 1900，
      // 否则新网卡那边的控制点永远搜不到。
      if (changed && _ssdp != null && _ssdp!.running && !listEquals(list, _ssdpLocals)) {
        await _restartSsdp();
      }
    } on Object catch (e) {
      log('读取本机地址失败：$e');
    }
  }

  /// 按当前网卡重建 SSDP 监听（先喊 byebye 再重新上线）。
  Future<void> _restartSsdp() async {
    final old = _ssdp;
    _ssdp = null;
    await old?.stop();
    final ssdp = _newSsdp();
    _ssdp = ssdp;
    _ssdpLocals = List.of(_locals);
    log('网卡变化，SSDP 重新绑定：${_locals.join('、')}');
    await ssdp.start();
  }

  Future<HttpServer> _bindHttp() async {
    // UPnP 的惯例端口段是 49152–49157；被占了就用随机端口——LOCATION 里带的是
    // 真实端口，控制点不在乎是不是惯例值。
    for (final port in [49152, 49153, 49154, 0]) {
      try {
        return await HttpServer.bind(InternetAddress.anyIPv4, port, shared: false);
      } on SocketException catch (e) {
        if (port == 0) rethrow;
        log('端口 $port 不可用（$e），换一个');
      }
    }
    throw const SocketException('no port');
  }

  Future<void> stop() async {
    final http = _http;
    _http = null;
    _watch?.cancel();
    _watch = null;
    _localsTimer?.cancel();
    _localsTimer = null;
    await _ssdp?.stop();
    _ssdp = null;
    await _multicast.release();
    _subs.clear();
    await output.stop().catchError((Object e) {
      log('停止播放失败：$e');
    });
    _uri = null;
    _metadata = '';
    _meta = const DidlMeta();
    _nextUri = null;
    _nextMetadata = '';
    _starting = false;
    status.value = const DlnaStatus(running: false);
    await http?.close(force: true);
  }

  /// 每秒一次：播放器自己结束（放到头、用户按了返回）要及时反映成 STOPPED，
  /// 否则电视上的进度条会一直停在最后一秒。
  void _tick() {
    if (_starting) return;
    final now = _stateName;
    if (now == _lastReported) return;
    _notify('AVTransport');
  }

  // ---------------------------------------------------------------- 状态

  String get _stateName {
    if (_uri == null) return 'NO_MEDIA_PRESENT';
    if (_starting) return 'TRANSITIONING';
    if (!output.active) return 'STOPPED';
    return output.paused ? 'PAUSED_PLAYBACK' : 'PLAYING';
  }

  String get _durationHms {
    final d = output.active ? output.duration : Duration.zero;
    return hms(d);
  }

  String get _positionHms => hms(output.active ? output.position : Duration.zero);

  String get _actions => switch (_stateName) {
        'NO_MEDIA_PRESENT' => '',
        'STOPPED' => 'Play',
        'PAUSED_PLAYBACK' => 'Play,Stop,Seek',
        _ => 'Pause,Stop,Seek',
      };

  // ---------------------------------------------------------------- HTTP

  Future<void> _handle(HttpRequest request) async {
    final path = request.uri.path;
    try {
      switch (request.method) {
        case 'GET':
        case 'HEAD':
          await _serveDocument(request, path);
        case 'POST':
          await _handleControl(request, path);
        case 'SUBSCRIBE':
          await _handleSubscribe(request, path);
        case 'UNSUBSCRIBE':
          _subs.remove(_callbackKeyOf(request));
          _reply(request.response, 200);
        case 'OPTIONS':
          request.response.headers.set('Allow', 'GET, HEAD, POST, SUBSCRIBE, UNSUBSCRIBE');
          _reply(request.response, 200);
        default:
          _reply(request.response, 405);
      }
    } on Object catch (e) {
      log('HTTP $path 出错：$e');
      try {
        _reply(request.response, 500);
      } on Object catch (_) {}
    }
  }

  void _reply(HttpResponse response, int code, {String? body, String contentType = 'text/xml; charset="utf-8"'}) {
    response.statusCode = code;
    if (body != null) {
      response.headers.set(HttpHeaders.contentTypeHeader, contentType);
      response.headers.set('EXT', '');
      response.write(body);
    }
    unawaited(response.close());
  }

  Future<void> _serveDocument(HttpRequest request, String path) async {
    final body = switch (path) {
      '/dd.xml' || '/' => buildDeviceDescription(
          uuid: uuid,
          friendlyName: deviceName,
          modelNumber: modelNumber,
          // 用请求自己的 Host 拼 URLBase：控制点从哪条链路来，服务地址就得是
          // 哪条链路。取不到（HTTP/1.0 没 Host）才退回默认地址。
          location: _requestLocation(request),
        ),
      DlnaPaths.avtDesc => avTransportScpd(),
      DlnaPaths.rcsDesc => renderingControlScpd(),
      DlnaPaths.cmsDesc => connectionManagerScpd(),
      _ => null,
    };
    if (body == null) {
      _reply(request.response, 404);
      return;
    }
    _reply(request.response, 200, body: body);
  }

  Future<void> _handleControl(HttpRequest request, String path) async {
    final service = switch (path) {
      DlnaPaths.avtControl => DlnaPaths.avt,
      DlnaPaths.rcsControl => DlnaPaths.rcs,
      DlnaPaths.cmsControl => DlnaPaths.cms,
      _ => null,
    };
    if (service == null) {
      _reply(request.response, 404);
      return;
    }
    final body = await utf8.decoder.bind(request).join();
    final soapAction = request.headers.value('SOAPACTION') ?? '';
    final action = soapAction.contains('#') ? soapAction.split('#').last.replaceAll('"', '').trim() : '';
    final (code, out) = switch (service) {
      DlnaPaths.avt => _avTransport(action, body),
      DlnaPaths.rcs => _renderingControl(action, body),
      _ => _connectionManager(action, body),
    };
    if (out == null) {
      // UPnP 规定错误也要 500 + Fault，控制点靠 errorCode 决定是否重试。
      request.response.statusCode = 500;
      request.response.headers.set(HttpHeaders.contentTypeHeader, 'text/xml; charset="utf-8"');
      request.response.write(soapFault(code, _errorText(code)));
      unawaited(request.response.close());
      log('$action → 拒绝（$code）');
      return;
    }
    _reply(request.response, 200, body: soapResponse(service, action, out));
  }

  static String _errorText(int code) => switch (code) {
        UpnpError.invalidAction => 'Invalid Action',
        UpnpError.invalidArgs => 'Invalid Args',
        UpnpError.transitionNotAvailable => 'Transition not available',
        UpnpError.noContents => 'No contents',
        UpnpError.illegalSeekTarget => 'Illegal seek target',
        UpnpError.seekModeNotSupported => 'Seek mode not supported',
        UpnpError.invalidInstanceId => 'Invalid InstanceID',
        _ => 'Action failed',
      };

  // ---------------------------------------------------------------- AVTransport

  /// 返回 `(错误码, 出参)`；出参为 null 表示这个动作失败了。
  (int, Map<String, String>?) _avTransport(String action, String body) {
    switch (action) {
      case 'SetAVTransportURI':
        final uri = (xmlText(body, 'CurrentURI') ?? '').trim();
        final meta = xmlText(body, 'CurrentURIMetaData') ?? '';
        if (uri.isEmpty) return (UpnpError.invalidArgs, null);
        log('[avt] SetAVTransportURI ← $uri');
        final sameAsPlaying = uri == _uri && output.active;
        _uri = uri;
        _metadata = meta;
        _meta = parseDidlMeta(meta);
        _title = _meta.title ?? didlTitle(meta);
        if (!sameAsPlaying) {
          unawaited(output.stop().catchError((Object e) => log('换片前停止失败：$e')));
        }
        _notify('AVTransport');
        return (0, const {});

      case 'SetNextAVTransportURI':
        _nextUri = (xmlText(body, 'NextURI') ?? '').trim();
        _nextMetadata = xmlText(body, 'NextURIMetaData') ?? '';
        return (0, const {});

      case 'Play':
        final uri = _uri;
        if (uri == null) return (UpnpError.transitionNotAvailable, null);
        log('[avt] Play（active=${output.active}，starting=$_starting）');
        // 正在起播：重复的 Play 直接吞掉，不然会重建播放器。
        if (_starting) return (0, const {});
        // 暂停中再按播放只能「续播」。这里如果重新起播，就等于新建一个播放器
        // 从 0 开始，手机上的进度条会跳回开头——用户实测到的就是这个。
        if (output.active) {
          unawaited(output.resume().then((_) => _notify('AVTransport')));
        } else {
          unawaited(_start(uri));
        }
        return (0, const {});

      case 'Pause':
        if (!output.active) return (UpnpError.transitionNotAvailable, null);
        unawaited(output.pause().then((_) => _notify('AVTransport')));
        return (0, const {});

      case 'Stop':
        unawaited(_stopPlayback());
        return (0, const {});

      case 'Seek':
        final unit = (xmlText(body, 'Unit') ?? 'REL_TIME').trim().toUpperCase();
        final target = xmlText(body, 'Target');
        if (unit != 'REL_TIME' && unit != 'ABS_TIME') return (UpnpError.seekModeNotSupported, null);
        if (!output.active) return (UpnpError.transitionNotAvailable, null);
        final to = parseHms(target);
        if (to == null) return (UpnpError.illegalSeekTarget, null);
        unawaited(output.seek(to).then((_) => _notify('AVTransport')));
        return (0, const {});

      case 'Next':
      case 'Previous':
        // 单文件播放器没有列表：按「收到但没得切」处理，控制点不会报错。
        return (0, const {});

      case 'SetPlayMode':
        return (0, const {});

      case 'GetTransportInfo':
        return (0, {
          'CurrentTransportState': _stateName,
          'CurrentTransportStatus': 'OK',
          'CurrentSpeed': '1',
        });

      case 'GetPositionInfo':
        return (0, {
          'Track': '1',
          'TrackDuration': _durationHms,
          'TrackMetaData': _metadata,
          'TrackURI': _uri ?? '',
          'RelTime': _positionHms,
          'AbsTime': _positionHms,
          'RelCount': '2147483647',
          'AbsCount': '2147483647',
        });

      case 'GetMediaInfo':
        return (0, {
          'NrTracks': _uri == null ? '0' : '1',
          'MediaDuration': _durationHms,
          'CurrentURI': _uri ?? '',
          'CurrentURIMetaData': _metadata,
          'NextURI': _nextUri ?? '',
          'NextURIMetaData': _nextMetadata,
          'PlayMedium': _uri == null ? 'NONE' : 'NETWORK',
          'RecordMedium': 'NOT_IMPLEMENTED',
          'WriteStatus': 'NOT_IMPLEMENTED',
        });

      case 'GetDeviceCapabilities':
        return (0, {
          'PlayMedia': 'NETWORK',
          'RecMedia': 'NOT_IMPLEMENTED',
          'RecQualityModes': 'NOT_IMPLEMENTED',
        });

      case 'GetTransportSettings':
        return (0, {'PlayMode': 'NORMAL', 'RecQualityMode': 'NOT_IMPLEMENTED'});

      case 'GetCurrentTransportActions':
        return (0, {'Actions': _actions});

      default:
        return (UpnpError.invalidAction, null);
    }
  }

  Future<void> _start(String uri) async {
    _starting = true;
    _notify('AVTransport');
    try {
      await output.play(Uri.parse(uri), title: _title, meta: _meta);
    } on Object catch (e) {
      log('起播失败：$e');
      _starting = false;
      _uri = null;
      _meta = const DidlMeta();
      _notify('AVTransport');
      return;
    }
    _starting = false;
    _notify('AVTransport');
  }

  Future<void> _stopPlayback() async {
    await output.stop().catchError((Object e) => log('停止失败：$e'));
    _starting = false;
    _notify('AVTransport');
  }

  // ---------------------------------------------------------------- RenderingControl

  (int, Map<String, String>?) _renderingControl(String action, String body) {
    switch (action) {
      case 'GetVolume':
        return (0, {'CurrentVolume': '$_volume'});
      case 'SetVolume':
        final v = int.tryParse((xmlText(body, 'DesiredVolume') ?? '').trim());
        if (v == null) return (UpnpError.invalidArgs, null);
        _volume = v.clamp(0, 100);
        unawaited(output.setVolume(_volume).catchError((Object e) => log('音量失败：$e')));
        _notify('RenderingControl');
        return (0, const {});
      case 'GetMute':
        return (0, {'CurrentMute': _muted ? '1' : '0'});
      case 'SetMute':
        final raw = (xmlText(body, 'DesiredMute') ?? '').trim().toLowerCase();
        _muted = raw == '1' || raw == 'true' || raw == 'yes';
        unawaited(output.setMuted(_muted).catchError((Object e) => log('静音失败：$e')));
        _notify('RenderingControl');
        return (0, const {});
      case 'ListPresets':
        return (0, {'CurrentPresetNameList': 'FactoryDefaults'});
      case 'SelectPreset':
        _volume = 100;
        _muted = false;
        unawaited(output.setMuted(false).catchError((Object e) => log('预设失败：$e')));
        return (0, const {});
      default:
        return (UpnpError.invalidAction, null);
    }
  }

  // ---------------------------------------------------------------- ConnectionManager

  (int, Map<String, String>?) _connectionManager(String action, String body) {
    switch (action) {
      case 'GetProtocolInfo':
        // Source 为空：我们不往外推内容，只接收。
        return (0, {'Source': '', 'Sink': _sinkProtocolInfo});
      case 'GetCurrentConnectionIDs':
        return (0, {'ConnectionIDs': '0'});
      case 'GetCurrentConnectionInfo':
        return (0, {
          'RcsID': '0',
          'AVTransportID': '0',
          'ProtocolInfo': '',
          'PeerConnectionManager': '',
          'PeerConnectionID': '-1',
          'Direction': 'Input',
          'Status': 'OK',
        });
      default:
        return (UpnpError.invalidAction, null);
    }
  }

  // ---------------------------------------------------------------- GENA

  String _callbackKeyOf(HttpRequest request) {
    final sid = request.headers.value('SID') ?? '';
    if (sid.isNotEmpty) return sid;
    final cb = request.headers.value('CALLBACK') ?? '';
    final m = RegExp(r'<(http://[^>]+)>').firstMatch(cb);
    return m?.group(1) ?? '';
  }

  Future<void> _handleSubscribe(HttpRequest request, String path) async {
    final service = switch (path) {
      DlnaPaths.avtEvent => 'AVTransport',
      DlnaPaths.rcsEvent => 'RenderingControl',
      DlnaPaths.cmsEvent => 'ConnectionManager',
      _ => null,
    };
    if (service == null) {
      _reply(request.response, 404);
      return;
    }
    final existing = request.headers.value('SID');
    if (existing != null && existing.isNotEmpty) {
      // 续订：只更新超时时间。
      final sub = _subs[existing];
      if (sub == null) {
        _reply(request.response, 412);
        return;
      }
      sub.expiresAt = DateTime.now().add(const Duration(minutes: 30));
      request.response.headers.set('SID', existing);
      request.response.headers.set('TIMEOUT', 'Second-1800');
      _reply(request.response, 200);
      return;
    }
    final callback = _callbackKeyOf(request);
    if (callback.isEmpty) {
      _reply(request.response, 412);
      return;
    }
    final sid = 'uuid:${_randomId()}';
    _subs[sid] = _Subscription(callback: callback, service: service, expiresAt: DateTime.now().add(const Duration(minutes: 30)));
    request.response.headers.set('SID', sid);
    request.response.headers.set('TIMEOUT', 'Second-1800');
    _reply(request.response, 200);
    // 订阅后必须先推一次当前状态，否则控制点以为订阅没生效。
    unawaited(_sendNotify(sid));
  }

  void _notify(String service) {
    if (service == 'AVTransport') _lastReported = _stateName;
    for (final sid in _subs.keys.toList()) {
      if (_subs[sid]?.service != service) continue;
      unawaited(_sendNotify(sid));
    }
  }

  Future<void> _sendNotify(String sid) async {
    final sub = _subs[sid];
    if (sub == null) return;
    if (DateTime.now().isAfter(sub.expiresAt)) {
      _subs.remove(sid);
      return;
    }
    final body = sub.service == 'RenderingControl' ? _renderingControlEvent() : _avTransportEvent();
    final seq = _seq++;
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 4);
    try {
      final req = await client.postUrl(Uri.parse(sub.callback));
      req.headers.set('Content-Type', 'text/xml; charset="utf-8"');
      req.headers.set('NT', 'upnp:event');
      req.headers.set('NTS', 'upnp:propchange');
      req.headers.set('SID', sid);
      req.headers.set('SEQ', '$seq');
      req.write(body);
      final resp = await req.close();
      await resp.drain<void>();
    } on Object catch (e) {
      // 回调地址失效是常态（控制点退出了），直接退订，别每秒重试。
      _subs.remove(sid);
      log('事件推送失败，已退订：$e');
    } finally {
      client.close(force: true);
    }
  }

  String _avTransportEvent() {
    final st = _stateName;
    final actions = _actions;
    final inner = '<Event xmlns="urn:schemas-upnp-org:metadata-1-0/AVT/">'
        '<InstanceID val="0">'
        '<TransportState val="$st"/>'
        '<TransportStatus val="OK"/>'
        '<CurrentTransportActions val="$actions"/>'
        '<CurrentTrackURI val="${xmlEscape(_uri ?? '')}"/>'
        '<CurrentTrackDuration val="$_durationHms"/>'
        '<CurrentTrackMetaData val="${xmlEscape(_metadata)}"/>'
        '<AVTransportURI val="${xmlEscape(_uri ?? '')}"/>'
        '<AVTransportURIMetaData val="${xmlEscape(_metadata)}"/>'
        '<TransportPlaySpeed val="1"/>'
        '<PlaybackStorageMedium val="${_uri == null ? 'NONE' : 'NETWORK'}"/>'
        '</InstanceID></Event>';
    return _propertySet('LastChange', inner);
  }

  String _renderingControlEvent() {
    final inner = '<Event xmlns="urn:schemas-upnp-org:metadata-1-0/RCS/">'
        '<InstanceID val="0">'
        '<Volume channel="Master" val="$_volume"/>'
        '<Mute channel="Master" val="${_muted ? 1 : 0}"/>'
        '</InstanceID></Event>';
    return _propertySet('LastChange', inner);
  }

  String _propertySet(String name, String inner) => '<?xml version="1.0" encoding="utf-8"?>'
      '<e:propertyset xmlns:e="urn:schemas-upnp-org:event-1-0">'
      '<e:property><$name>${xmlEscape(inner)}</$name></e:property>'
      '</e:propertyset>';

  static final _seed = DateTime.now().microsecondsSinceEpoch;

  String _randomId() {
    final stamp = (_seed + DateTime.now().microsecondsSinceEpoch).toRadixString(16).padLeft(16, '0');
    return '${stamp.substring(0, 8)}-${stamp.substring(8, 12)}-4${stamp.substring(12, 15)}-a${stamp.substring(2, 5)}-${stamp.substring(0, 12)}';
  }
}

final class _Subscription {
  _Subscription({required this.callback, required this.service, required this.expiresAt});

  final String callback;
  final String service;
  DateTime expiresAt;
}

String _platformName() {
  if (Platform.isWindows) return 'Windows';
  if (Platform.isAndroid) return 'Android';
  if (Platform.isLinux) return 'Linux';
  if (Platform.isMacOS) return 'macOS';
  return 'Unknown';
}

/// 按 ST 改写 LOCATION：**任何**搜索目标都换成 NVA 的描述地址。
///
/// 手机 B站 App 只要拿到任意一条应答就会来读 description.xml，读到的必须是
/// 「我的小电视」才算识别成功。以前按 ST 分成两份描述（MediaRenderer:1 → 普通
/// DLNA 端口、NirvanaControl:3 → NVA 端口），手机按 UDN 去重，留下先到的那份，
/// 投屏列表里就只剩一台普通 DLNA 设备——「手机只搜到 DLNA、搜不到小电视」。
///
/// NVA 那份描述里标准三个服务用绝对地址指回 DLNA 端口，所以它同时也是完整的
/// MediaRenderer，电视 / Windows 的「播放到设备」照常可用。
String Function(String st, String loc) nvaLocationFor(String Function(String ip) extra) =>
    (_, loc) {
      final ip = Uri.tryParse(loc)?.host;
      return ip == null || ip.isEmpty ? loc : extra(ip);
    };

/// 本机在局域网里的 IPv4。挑法照 remote_setup 的规矩：优先 192.168/10/172.16，
/// 虚拟网卡（VMware、WSL、Hyper-V…）往后排，否则 LOCATION 会给一个控制点
/// 根本连不上的地址。
Future<String?> lanAddress() async {
  // 'vpn' / 'et_' / 'radmin' 是这台机器上真实踩到的：VPN 客户端会挂一块
  // 192.168.x 的虚拟网卡，评分和其他网卡一样高，默认地址就被它抢走了。
  const virtual = ['vethernet', 'virtualbox', 'vmware', 'wsl', 'hyper-v', 'loopback', 'docker', 'tailscale', 'zerotier', 'tun', 'tap', 'rmnet', 'vpn', 'et_', 'radmin'];
  int score(NetworkInterface iface, InternetAddress a) {
    final name = iface.name.toLowerCase();
    if (a.isLoopback || a.isLinkLocal) return -1;
    if (virtual.any(name.contains)) return 0;
    final b = a.rawAddress;
    if (b[0] == 192 && b[1] == 168) return 4;
    if (b[0] == 10) return 3;
    if (b[0] == 172 && b[1] >= 16 && b[1] < 32) return 2;
    return 1;
  }

  final candidates = <(int, String)>[
    for (final iface in await NetworkInterface.list(type: InternetAddressType.IPv4))
      for (final a in iface.addresses) (score(iface, a), a.address),
  ]..sort((x, y) => y.$1.compareTo(x.$1));
  return candidates.where((c) => c.$1 > 0).map((c) => c.$2).firstOrNull;
}

/// 从 [locals] 里挑一个和控制点 [remoteIp] 同网段（前三段相同）的地址。
///
/// 家庭网络基本都是 /24，所以按前三段比较够用；挑不到就退回 [fallback]。
/// 这条规则是必需的：机器上只要有一块 VPN / 虚拟网卡，只挑「最像局域网」的那个
/// 地址就会把一半的局域网控制点指向一个它们根本连不上的地址。
String pickLocalFor(List<String> locals, String? remoteIp, String? fallback) {
  final remote = remoteIp?.split('.');
  if (remote != null && remote.length == 4) {
    for (final local in locals) {
      final parts = local.split('.');
      if (parts.length != 4) continue;
      if (parts[0] == remote[0] && parts[1] == remote[1] && parts[2] == remote[2]) return local;
    }
  }
  if (fallback != null && fallback.isNotEmpty) return fallback;
  return locals.isEmpty ? '127.0.0.1' : locals.first;
}

void _noop(String message) {}
