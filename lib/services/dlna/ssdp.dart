/// SSDP：让控制点「在列表里看见我们」。
///
/// 只做两件事：应答 M-SEARCH（电视/手机点投屏时的搜索），以及上线时喊几遍
/// ssdp:alive、退出时喊 ssdp:byebye。组播地址固定 239.255.255.250:1900。
///
/// 端口 1900 常常已经被系统自带的 SSDP 服务占着（Windows 尤其），所以必须先
/// 带 SO_REUSEADDR 绑定；绑不上就只发通告不应答——设备仍会出现在列表里（靠
/// 通告），只是点「搜索设备」时慢一点。
library;

import 'dart:async';
import 'dart:io';

import 'description.dart';

const _group = '239.255.255.250';
const _port = 1900;

final class SsdpResponder {
  SsdpResponder({
    required this.uuid,
    required this.location,
    required this.server,
    this.locationFor,
    this.log = _noop,
  });

  final String uuid;

  /// 设备描述地址（`http://<lan-ip>:<port>/dd.xml`）。通告（NOTIFY）用它。
  final String location;

  /// 应答 M-SEARCH 时按控制点的来源地址重算 LOCATION。
  ///
  /// 多网段的机器（挂着 VPN、虚拟网卡）上，一个固定地址只能覆盖其中一部分
  /// 控制点：发给另一张网卡那边的手机，它会去连一个自己路由不到的地址，
  /// 表现就是「列表里看得到、点了没反应」。
  final String Function(String? remoteIp)? locationFor;

  /// `SERVER` 头，控制点只用来显示，不影响功能。
  final String server;

  final void Function(String message) log;

  RawDatagramSocket? _socket;
  Timer? _alive;
  bool _multicast = false;
  bool _running = false;

  bool get running => _running;

  /// 我们能应答的搜索目标。`ssdp:all` 和 rootdevice 单独处理。
  List<String> get _targets => [
        'upnp:rootdevice',
        'uuid:${uuid.split(':').last}',
        'urn:schemas-upnp-org:device:MediaRenderer:1',
        DlnaPaths.avt,
        DlnaPaths.rcs,
        DlnaPaths.cms,
      ];

  Future<void> start() async {
    _running = true;
    final socket = await _bind();
    if (socket == null) {
      log('SSDP 1900 端口被占用，只能靠通告被发现');
    } else {
      _socket = socket;
      try {
        socket.joinMulticast(InternetAddress(_group));
        _multicast = true;
      } on Object catch (e) {
        log('加入 SSDP 组播失败：$e');
      }
      socket.listen(_onPacket, onError: (Object e) {
        // 组播收不到不该把服务弄挂：控制点轮询 HTTP 也能工作。
        log('SSDP 收包出错：$e');
      });
    }
    _announce('ssdp:alive');
    // 通告有丢失概率，UPnP 惯例是连发三遍（间隔 100ms，避开同一瞬的拥塞）。
    for (var i = 0; i < 2; i++) {
      Timer(Duration(milliseconds: 120 * (i + 1)), () => _announce('ssdp:alive'));
    }
    _alive = Timer.periodic(const Duration(minutes: 12), (_) => _announce('ssdp:alive'));
  }

  Future<RawDatagramSocket?> _bind() async {
    for (final reusePort in [false, true]) {
      try {
        return await RawDatagramSocket.bind(InternetAddress.anyIPv4, _port, reuseAddress: true, reusePort: reusePort);
      } on Object catch (e) {
        log('绑定 1900（reusePort=$reusePort）失败：$e');
      }
    }
    return null;
  }

  Future<void> stop() async {
    _running = false;
    _alive?.cancel();
    _alive = null;
    if (_socket != null) {
      _announce('ssdp:byebye');
      if (_multicast) {
        try {
          _socket!.leaveMulticast(InternetAddress(_group));
        } on Object catch (_) {}
        _multicast = false;
      }
      _socket!.close();
      _socket = null;
    }
  }

  void _onPacket(RawSocketEvent event) {
    if (event != RawSocketEvent.read) return;
    final dg = _socket?.receive();
    if (dg == null) return;
    final text = String.fromCharCodes(dg.data);
    if (!text.startsWith('M-SEARCH')) return;
    final headers = _headers(text);
    final st = headers['st'];
    if (st == null) return;
    final wantAll = st == 'ssdp:all';
    if (!wantAll && !_targets.contains(st)) return;
    // 自己发的通告也会被自己收到（有些系统上），这里靠 MAN 头已经把非 M-SEARCH 挡掉了。
    final reply = wantAll ? _targets : [st];
    final loc = locationFor?.call(dg.address.address) ?? location;
    for (final target in reply) {
      _send(dg.address, dg.port, _searchResponse(target, loc));
    }
  }

  String _searchResponse(String st, String loc) => 'HTTP/1.1 200 OK\r\n'
      'CACHE-CONTROL: max-age=1800\r\n'
      'DATE: ${HttpDate.format(DateTime.now())}\r\n'
      'EXT:\r\n'
      'LOCATION: $location\r\n'
      'SERVER: $server\r\n'
      'ST: $st\r\n'
      'USN: ${_usn(st)}\r\n'
      'BOOTID.UPNP.ORG: ${_bootId()}\r\n'
      'CONFIGID.UPNP.ORG: 0\r\n'
      '\r\n';

  String _usn(String st) {
    final dev = 'uuid:${uuid.split(':').last}';
    if (st == 'upnp:rootdevice') return '$dev::upnp:rootdevice';
    if (st.startsWith('uuid:')) return dev;
    return '$dev::$st';
  }

  /// 同一进程内启动多份时 BOOTID 应该不同，这里用启动时刻的秒数取模即可。
  int _bootId() => DateTime.now().millisecondsSinceEpoch ~/ 1000;

  void _announce(String nts) {
    final socket = _socket;
    if (socket == null) return;
    for (final nt in _targets) {
      final msg = 'NOTIFY * HTTP/1.1\r\n'
          'HOST: $_group:$_port\r\n'
          '${nts == 'ssdp:alive' ? 'CACHE-CONTROL: max-age=1800\r\n' : ''}'
          'LOCATION: $location\r\n'
          'NT: $nt\r\n'
          'NTS: $nts\r\n'
          'SERVER: $server\r\n'
          'USN: ${_usn(nt)}\r\n'
          'BOOTID.UPNP.ORG: ${_bootId()}\r\n'
          'CONFIGID.UPNP.ORG: 0\r\n'
          '\r\n';
      _send(InternetAddress(_group), _port, msg);
    }
  }

  void _send(InternetAddress to, int port, String message) {
    final socket = _socket;
    if (socket == null) return;
    try {
      socket.send(message.codeUnits, to, port);
    } on Object catch (e) {
      log('SSDP 发送失败：$e');
    }
  }
}

Map<String, String> _headers(String text) {
  final out = <String, String>{};
  for (final line in text.split('\r\n').skip(1)) {
    final i = line.indexOf(':');
    if (i <= 0) continue;
    out[line.substring(0, i).trim().toLowerCase()] = line.substring(i + 1).trim();
  }
  return out;
}

void _noop(String message) {}
