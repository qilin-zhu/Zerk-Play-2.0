/// SSDP：让控制点「在列表里看见我们」。
///
/// 只做两件事：应答 M-SEARCH（电视/手机点投屏时的搜索），以及上线时喊几遍
/// ssdp:alive、退出时喊 ssdp:byebye。组播地址固定 239.255.255.250:1900。
///
/// 端口 1900 常常已经被系统自带的 SSDP 服务占着（Windows 尤其），所以必须先
/// 带 SO_REUSEADDR 绑定；绑不上就只发通告不应答——设备仍会出现在列表里（靠
/// 通告），只是点「搜索设备」时慢一点。
///
/// **每块网卡各绑一个 socket**：只绑 `0.0.0.0:1900` 再 join 一次组播是不够的。
/// 系统会把这一次加入落到「默认组播网卡」上（这台机器上是 VPN 的 et_12_s5sz），
/// 手机在 WLAN 网段喊 M-SEARCH，包根本进不到 socket 里——表现就是「手机搜不到
/// 设备」。所以按网卡逐个绑定 + 逐个加入组播，应答也从「对端所在网段那块网卡」
/// 的 socket 发出，源地址和 LOCATION 才都对得上。
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'description.dart';

const _group = '239.255.255.250';
const _port = 1900;

final class SsdpResponder {
  SsdpResponder({
    required this.uuid,
    required this.location,
    required this.server,
    this.locationFor,
    this.interfaces = const <NetworkInterface>[],
    this.localFor,
    this.locationOn,
    this.extraTargets = const <String>[],
    this.locationForTarget,
    this.log = _noop,
  });

  /// 额外要应答的搜索目标。B站投屏走它自己的 ST
  /// （`urn:app-bilibili-com:service:NirvanaControl:3`），而且它的设备描述在
  /// 另一个端口上（NVA 专用），所以要能按 ST 换 LOCATION。
  final List<String> extraTargets;

  /// 按 ST 改写 LOCATION：同一个设备上不同服务可以指向不同端口。
  final String Function(String st, String location)? locationForTarget;

  final String uuid;

  /// 设备描述地址（`http://<lan-ip>:<port>/dd.xml`）。通告（NOTIFY）的兜底值。
  final String location;

  /// 应答 M-SEARCH 时按控制点的来源地址重算 LOCATION。
  ///
  /// 多网段的机器（挂着 VPN、虚拟网卡）上，一个固定地址只能覆盖其中一部分
  /// 控制点：发给另一张网卡那边的手机，它会去连一个自己路由不到的地址，
  /// 表现就是「列表里看得到、点了没反应」。
  final String Function(String? remoteIp)? locationFor;

  /// 要监听哪些网卡。每块网卡各绑一个 1900 socket，并**在这块网卡上**加入组播
  /// （`joinMulticast` 的第二个参数）。不传网卡时系统会把加入落到默认网卡上，
  /// 这台机器上就是 VPN——手机在 WLAN 网段喊 M-SEARCH，包根本进不来。
  final List<NetworkInterface> interfaces;

  /// 给一个对端地址，返回应该用来回包的本机地址（[interfaces] 里的一个）。
  final String? Function(String? remoteIp)? localFor;

  /// 某块网卡上的设备描述地址，通告按网卡逐个发，LOCATION 才对得上。
  final String Function(String localIp)? locationOn;

  /// `SERVER` 头，控制点只用来显示，不影响功能。
  final String server;

  final void Function(String message) log;

  /// 绑在 `0.0.0.0:1900` 上的兜底 socket（按网卡绑失败时仍然能应答）。
  RawDatagramSocket? _any;

  /// 按本机地址分开的 socket，应答从对端同网段的那块发出去。
  final _byIp = <String, RawDatagramSocket>{};

  /// 地址 → 所属网卡，退组播时要和加入时用同一块。
  final _ifaceByIp = <String, NetworkInterface>{};

  Timer? _alive;
  bool _running = false;

  /// 诊断用：已经记过日志的搜索目标，避免每秒刷屏。
  final _answered = <String>{};
  final _ignored = <String>{};

  bool get running => _running;

  /// 实际绑成功的地址，排查「搜不到」时看这个。
  List<String> get boundAddresses => _byIp.keys.toList();

  /// 我们能应答的搜索目标。`ssdp:all` 和 rootdevice 单独处理。
  List<String> get _targets => [
        'upnp:rootdevice',
        'uuid:${uuid.split(':').last}',
        'urn:schemas-upnp-org:device:MediaRenderer:1',
        DlnaPaths.avt,
        DlnaPaths.rcs,
        DlnaPaths.cms,
        ...extraTargets,
      ];

  Future<void> start() async {
    _running = true;
    for (final iface in interfaces) {
      for (final a in iface.addresses) {
        if (a.type != InternetAddressType.IPv4 || a.isLoopback || a.isLinkLocal) continue;
        final ip = a.address;
        final socket = await _bind(ip);
        if (socket == null) continue;
        _byIp[ip] = socket;
        _ifaceByIp[ip] = iface;
        _join(socket, iface, ip);
        socket.listen((e) => _onPacket(socket, ip, e),
            onError: (Object e) => log('SSDP 收包出错（$ip）：$e'));
      }
    }
    // 兜底：按网卡全绑失败时，至少还能用 0.0.0.0 应答（单网卡机器上就是它）。
    if (_byIp.isEmpty) {
      final socket = await _bind(null);
      if (socket == null) {
        log('SSDP 1900 端口被占用，只能靠通告被发现');
      } else {
        _any = socket;
        _join(socket, null, '0.0.0.0');
        socket.listen((e) => _onPacket(socket, null, e),
            onError: (Object e) => log('SSDP 收包出错：$e'));
      }
    } else {
      log('SSDP 监听：${boundAddresses.join('、')}');
    }

    _announce('ssdp:alive');
    // 通告有丢失概率，UPnP 惯例是连发三遍（间隔 100ms，避开同一瞬的拥塞）。
    for (var i = 0; i < 2; i++) {
      Timer(Duration(milliseconds: 120 * (i + 1)), () => _announce('ssdp:alive'));
    }
    _alive = Timer.periodic(const Duration(minutes: 12), (_) => _announce('ssdp:alive'));
  }

  void _join(RawDatagramSocket socket, NetworkInterface? iface, String ip) {
    try {
      // 第二个参数是关键：不传网卡时系统把组播加入落到默认网卡（这台机器上是
      // VPN），WLAN 那边的 M-SEARCH 就永远收不到。
      socket.joinMulticast(InternetAddress(_group), iface);
    } on Object catch (e) {
      log('加入 SSDP 组播失败（$ip）：$e');
    }
    if (iface == null) return;
    try {
      // 只 join 还不够：socket 绑的是具体地址，往组播地址 send 时出口网卡由
      // IP_MULTICAST_IF 决定，不设就还走默认网卡（VPN）。收得到 M-SEARCH、
      // 发不出 NOTIFY 通告时，靠「等设备自己冒出来」的控制点（B站 App 就是
      // 这样找小电视的）永远看不到我们，而主动搜索的控制点却能搜到。
      //
      // dart:io 的 `multicastInterface` 只是个未实现的 setter（调了直接抛），
      // 只能走 setRawOption；这个常量 Windows/macOS 是 9、Linux/Android 是 32。
      final octets = ip.split('.').map(int.tryParse).toList();
      if (octets.length != 4 || octets.any((o) => o == null)) return;
      final option = Platform.isWindows || Platform.isMacOS || Platform.isIOS ? 9 : 32;
      socket.setRawOption(
        RawSocketOption(0 /* IPPROTO_IP */, option, Uint8List.fromList(octets.cast<int>())),
      );
    } on Object catch (e) {
      log('设置 SSDP 组播出口失败（$ip）：$e');
    }
  }

  Future<RawDatagramSocket?> _bind(String? ip) async {
    final address = ip == null ? InternetAddress.anyIPv4 : InternetAddress(ip);
    for (final reusePort in [false, true]) {
      try {
        return await RawDatagramSocket.bind(address, _port,
            reuseAddress: true, reusePort: reusePort);
      } on Object catch (e) {
        log('绑定 $ip:1900（reusePort=$reusePort）失败：$e');
      }
    }
    return null;
  }

  Future<void> stop() async {
    _running = false;
    _alive?.cancel();
    _alive = null;
    final sockets = [..._byIp.values, ?_any];
    if (sockets.isNotEmpty) _announce('ssdp:byebye');
    for (final e in _byIp.entries) {
      try {
        e.value.leaveMulticast(InternetAddress(_group), _ifaceByIp[e.key]);
      } on Object catch (_) {}
      e.value.close();
    }
    try {
      _any?.leaveMulticast(InternetAddress(_group));
    } on Object catch (_) {}
    _any?.close();
    _byIp.clear();
    _ifaceByIp.clear();
    _any = null;
  }

  void _onPacket(RawDatagramSocket socket, String? localIp, RawSocketEvent event) {
    if (event != RawSocketEvent.read) return;
    final dg = socket.receive();
    if (dg == null) return;
    final text = String.fromCharCodes(dg.data);
    if (!text.startsWith('M-SEARCH')) return;
    final headers = _headers(text);
    final st = headers['st'];
    if (st == null) return;
    final wantAll = st == 'ssdp:all';
    if (!wantAll && !_targets.contains(st)) {
      // 「手机只搜到 DLNA、搜不到小电视」这类问题，八成就是这里被挡掉了：
      // 控制点发的 ST 和我们的列表对不上。每个 ST 只记一次，够定位又不刷屏。
      if (_ignored.add(st)) log('SSDP 忽略未注册的搜索目标：$st');
      return;
    }
    // 自己发的通告也会被自己收到（有些系统上），这里靠 MAN 头已经把非 M-SEARCH 挡掉了。
    final reply = wantAll ? _targets : [st];
    final ip = localFor?.call(dg.address.address) ?? localIp;
    final loc = ip == null
        ? location
        : (locationOn?.call(ip) ?? 'http://$ip:${_portOf(location)}/dd.xml');
    if (_answered.add(st)) log('SSDP 应答 $st（来自 ${dg.address.address}）→ $loc');
    final out = _socketFor(ip) ?? socket;
    for (final target in reply) {
      // 不同服务可以落在不同端口（B站 NVA 在 9958 上单独开了一个描述服务）。
      final targetLoc = locationForTarget?.call(target, loc) ?? loc;
      _send(out, dg.address, dg.port, _searchResponse(target, targetLoc));
    }
  }

  /// 回包要走对端同网段那块网卡：源地址和 LOCATION 才会一致。
  RawDatagramSocket? _socketFor(String? ip) {
    if (ip != null) {
      final s = _byIp[ip];
      if (s != null) return s;
    }
    if (_byIp.isNotEmpty) return _byIp.values.first;
    return _any;
  }

  String _searchResponse(String st, String loc) => ssdpSearchResponse(
        st: st,
        loc: loc,
        usn: _usn(st),
        server: server,
        bootId: _bootId(),
      );

  String _usn(String st) {
    final dev = 'uuid:${uuid.split(':').last}';
    if (st == 'upnp:rootdevice') return '$dev::upnp:rootdevice';
    if (st.startsWith('uuid:')) return dev;
    return '$dev::$st';
  }

  /// 同一进程内启动多份时 BOOTID 应该不同，这里用启动时刻的秒数取模即可。
  int _bootId() => DateTime.now().millisecondsSinceEpoch ~/ 1000;

  void _announce(String nts) {
    final sockets = <(String?, RawDatagramSocket)>[
      for (final e in _byIp.entries) (e.key, e.value),
      if (_any != null) (null, _any!),
    ];
    if (sockets.isEmpty) return;
    for (final (ip, socket) in sockets) {
      // 每块网卡都发一遍，通告里的 LOCATION 用这块网卡自己的地址。
      final loc = ip == null ? location : (locationOn?.call(ip) ?? location);
      for (final nt in _targets) {
        final ntLoc = locationForTarget?.call(nt, loc) ?? loc;
        final msg = 'NOTIFY * HTTP/1.1\r\n'
            'HOST: $_group:$_port\r\n'
            '${nts == 'ssdp:alive' ? 'CACHE-CONTROL: max-age=1800\r\n' : ''}'
            'LOCATION: $ntLoc\r\n'
            'NT: $nt\r\n'
            'NTS: $nts\r\n'
            'SERVER: $server\r\n'
            'USN: ${_usn(nt)}\r\n'
            'BOOTID.UPNP.ORG: ${_bootId()}\r\n'
            'CONFIGID.UPNP.ORG: 0\r\n'
            '\r\n';
        _send(socket, InternetAddress(_group), _port, msg);
      }
    }
  }

  void _send(RawDatagramSocket? socket, InternetAddress to, int port, String message) {
    if (socket == null) return;
    try {
      socket.send(message.codeUnits, to, port);
    } on Object catch (e) {
      log('SSDP 发送失败：$e');
    }
  }
}

/// 一条 M-SEARCH 应答。LOCATION 必须是「对端那块网卡」的地址——多网段机器上
/// 回错地址的表现是「设备看得到、点了没反应」，所以单独拆出来方便测。
String ssdpSearchResponse({
  required String st,
  required String loc,
  required String usn,
  required String server,
  required int bootId,
}) =>
    'HTTP/1.1 200 OK\r\n'
    'CACHE-CONTROL: max-age=1800\r\n'
    'DATE: ${HttpDate.format(DateTime.now())}\r\n'
    'EXT:\r\n'
    'LOCATION: $loc\r\n'
    'SERVER: $server\r\n'
    'ST: $st\r\n'
    'USN: $usn\r\n'
    'BOOTID.UPNP.ORG: $bootId\r\n'
    'CONFIGID.UPNP.ORG: 0\r\n'
    '\r\n';

/// 从 `http://1.2.3.4:5000/dd.xml` 里取端口，用来给别的网卡拼 LOCATION。
int _portOf(String url) => Uri.tryParse(url)?.port ?? 0;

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
