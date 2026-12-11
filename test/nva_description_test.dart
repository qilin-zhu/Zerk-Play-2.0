/// 小电视那份设备描述的内容测试。
///
/// 手机 B站 App 只做一件事：拿 SSDP 应答里的 LOCATION 去读 description.xml，
/// 读到 `X_brandName` / NirvanaControl 才把它列成「我的小电视」。这里锁住三件
/// 曾经踩过的事：
///   1. 标准三个 DLNA 服务必须是**绝对地址**（相对路径会被拼到 9958 上而 404）；
///   2. NirvanaControl 的 controlURL 指向 9958，手机据此决定往哪连 TCP；
///   3. UDN 必须和 SSDP 的 USN 一致，否则手机把同一台设备当成两台。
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
  Duration get position => Duration.zero;

  @override
  Duration get duration => Duration.zero;

  @override
  Future<void> playCandidates(List<Uri> videos, {List<Uri> audioUrls = const [], String? title}) async {}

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
      // 所有 SSDP 目标共用这一份描述：名字跟随设置里的设备名，DLNA 列表和
      // B站列表显示同一个名字；B站的识别靠 X_brandName/服务类型，不靠名字。
      friendlyName: '客厅 <电视>',
    );
    expect(await receiver.start(), isTrue);
  });

  tearDown(() async {
    await receiver.stop();
  });

  test('描述里同时有「我的小电视」身份和完整 DLNA 服务', () async {
    receiver.dlnaPort = 49152;
    final xml = await _get(receiver.boundPort, '/description.xml');

    expect(xml, contains('<friendlyName>客厅 &lt;电视&gt;</friendlyName>'));
    expect(xml, contains('<X_brandName>MobileTV</X_brandName>'));
    expect(xml, contains('<UDN>uuid:${receiver.identity}</UDN>'));

    // 手机靠这条判断「这是能 NVA 投屏的小电视」，controlURL 必须是 9958 那侧。
    expect(xml, contains('urn:app-bilibili-com:service:NirvanaControl:3'));
    expect(
      xml,
      contains('<controlURL>http://127.0.0.1:${receiver.boundPort}/NirvanaControl/action</controlURL>'),
    );

    // 标准 DLNA 服务走绝对地址回到 49152：相对路径会拼到 9958 上，SCPD 404。
    expect(xml, contains('urn:schemas-upnp-org:service:AVTransport:1'));
    expect(
      xml,
      contains('<controlURL>http://127.0.0.1:49152/AVTransport/control</controlURL>'),
    );
    expect(
      xml,
      contains('<SCPDURL>http://127.0.0.1:49152/AVTransport.xml</SCPDURL>'),
    );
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
}
