/// 小电视那份设备描述的内容测试。
///
/// 手机 B站 App 只做一件事：拿 SSDP 应答里的 LOCATION 去读 description.xml，
/// 读到 friendlyName「我的小电视」/ X_brandName / NirvanaControl 才把它列成
/// 「我的小电视」——名字一改手机就只当它是普通 DLNA 设备（2.10.50 真机回归）。
/// 这里锁住四件事：
///   1. friendlyName 固定「我的小电视」，UDN 是合法 uuid 格式（DLNA 控制点挑）；
///   2. 服务 controlURL 全用**相对路径**（Macast 做法）：绝对跨端口地址会被
///      某些栈盲目拼 base，正是「DLNA 播不了」的嫌疑；
///   3. UDN 必须和 SSDP 的 USN 一致，否则手机把同一台设备当成两台；
///   4. 落到 9958 的标准 DLNA 请求会被**代理**给渲染器。
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:zerk_play/services/dlna/nva.dart';
import 'package:zerk_play/services/dlna/nva_player.dart';

final class _IdlePlayer implements NvaPlayer {
  @override
  bool get hasSession => false;

  @override
  bool get paused => false;

  @override
  void Function()? onLocalAction;

  @override
  Duration get position => Duration.zero;

  @override
  Duration get duration => Duration.zero;

  @override
  Future<void> playCandidates(
    List<Uri> videos, {
    List<Uri> audioUrls = const [],
    String? title,
    Map<String, String>? headers,
  }) async {}

  @override
  Future<void> pause() async {}

  @override
  Future<void> resume() async {}

  @override
  Future<void> stop() async {}

  @override
  Future<void> seek(Duration position) async {}

  @override
  Future<void> setVolume(int value) async {}
}

Future<String> _get(int port, String path) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
  try {
    final req = await client.getUrl(Uri.parse('http://127.0.0.1:$port$path'));
    final res = await req.close();
    expect(res.statusCode, 200);
    return await res.transform(utf8.decoder).join();
  } finally {
    client.close(force: true);
  }
}

void main() {
  late NvaReceiver receiver;

  setUp(() async {
    receiver = NvaReceiver(
      cast: _IdlePlayer(),
      uuid: '00000000-0000-4000-8000-000000000000',
      port: 0,
    );
    expect(await receiver.start(), isTrue);
  });

  tearDown(() async {
    await receiver.stop();
  });

  test('描述里同时有「我的小电视」身份和完整 DLNA 服务，UDN 是合法 uuid', () async {
    receiver.dlnaPort = 49152;
    final xml = await _get(receiver.boundPort, '/description.xml');

    // B站按这个名字识别，不能自定义（Macast 真机插件同样写死）。
    expect(xml, contains('<friendlyName>我的小电视</friendlyName>'));
    expect(xml, contains('<X_brandName>MobileTV</X_brandName>'));
    expect(xml, contains('<UDN>uuid:${receiver.identity}</UDN>'));
    // UDN 必须是 uuid:<36位>，XY… 这种非标准格式 DLNA 控制点会挑刺。
    expect(
      RegExp(r'<UDN>uuid:[0-9a-fA-F-]{36}</UDN>').hasMatch(xml),
      isTrue,
    );

    // 手机靠这条判断「这是能 NVA 投屏的小电视」。相对路径 + URLBase（9958），
    // 控制点无论怎么解析 base 都落在本服务上。
    expect(xml, contains('urn:app-bilibili-com:service:NirvanaControl:3'));
    expect(xml, contains('<controlURL>/NirvanaControl/action</controlURL>'));
    expect(xml, contains('<URLBase>http://127.0.0.1:${receiver.boundPort}</URLBase>'));

    // 标准 DLNA 服务也用相对路径（由 9958 代理给渲染器）。
    expect(xml, contains('urn:schemas-upnp-org:service:AVTransport:1'));
    expect(xml, contains('<controlURL>/AVTransport/control</controlURL>'));
    expect(xml, contains('<SCPDURL>/AVTransport.xml</SCPDURL>'));
    // 不再出现跨端口的绝对 controlURL。
    expect(xml, isNot(contains('<controlURL>http://')));
    expect(xml, isNot(contains('<SCPDURL>http://')));
  });

  test('DLNA 还没起来时不报标准服务，但小电视身份仍然完整', () async {
    final xml = await _get(receiver.boundPort, '/description.xml');

    expect(xml, contains('<X_brandName>MobileTV</X_brandName>'));
    expect(xml, isNot(contains('urn:schemas-upnp-org:service:AVTransport:1')));
  });

  test('NirvanaControl 的 SCPD 能取到（手机读不到就会放弃这台设备）', () async {
    final xml = await _get(receiver.boundPort, '/dlna/NirvanaControl.xml');
    expect(xml, contains('GetAppInfo'));
  });

  test('落到 9958 的标准 DLNA 请求会被代理给渲染器', () async {
    // 假渲染器：把收到的 method/path/SOAPACTION 原样回给我们。
    final seen = <String>[];
    final fake = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    fake.listen((req) async {
      seen.add('${req.method} ${req.uri.path} ${req.headers.value('SOAPACTION') ?? '-'}');
      seen.add('cl:${req.headers.value('content-length')} te:${req.headers.value('transfer-encoding')}');
      final body = await utf8.decoder.bind(req).join();
      seen.add('body:${body.contains('GetVolume') ? 'GetVolume' : 'other'}[$body]');
      req.response.write('<fake>ok</fake>');
      await req.response.close();
    });
    receiver.dlnaPort = fake.port;
    try {
      final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
      final req = await client.postUrl(
        Uri.parse('http://127.0.0.1:${receiver.boundPort}/AVTransport/control'),
      );
      req.headers.set('SOAPACTION', '"urn:schemas-upnp-org:service:AVTransport:1#GetVolume"');
      req.write('<s:Envelope><s:Body><GetVolume/></s:Body></s:Envelope>');
      final res = await req.close();
      final text = await res.transform(utf8.decoder).join();
      expect(res.statusCode, 200);
      expect(text, contains('<fake>ok</fake>'));
      expect(seen[0], contains('POST /AVTransport/control'));
      expect(seen[0], contains('GetVolume'));
      expect(seen[1], contains('cl:54'));
      expect(seen[2], contains('body:GetVolume'));
      client.close(force: true);
    } finally {
      await fake.close(force: true);
    }
  });
}
