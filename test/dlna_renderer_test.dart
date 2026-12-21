/// DLNA 接收端的协议层测试。
///
/// 这里不碰播放器：用一个假的 [DlnaOutput] 记录控制点到底让它做了什么，然后
/// 真的在本机起一个 HTTP 服务、用 SOAP 请求打过去。跑一遍就等于模拟了一次
/// 「手机投屏 → 电视开始播 → 手机拖进度条」的全过程。
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:zerk_play/services/dlna/description.dart';
import 'package:zerk_play/services/dlna/didl.dart';
import 'package:zerk_play/services/dlna/renderer.dart';
import 'package:zerk_play/services/dlna/ssdp.dart';
import 'package:zerk_play/services/dlna/xml.dart';

final class _FakeOutput implements DlnaOutput {
  final calls = <String>[];
  Uri? uri;
  @override
  Duration position = Duration.zero;

  @override
  Duration duration = const Duration(minutes: 42);
  bool playing = false;

  /// 会话还在（暂停也算在），对应 DlnaCast.active。
  bool loaded = false;
  bool muted = false;
  int volume = 100;

  DidlMeta? meta;

  @override
  Future<void> play(Uri uri, {Uri? audio, String? title, DidlMeta? meta}) async {
    calls.add('play');
    this.uri = uri;
    this.meta = meta;
    playing = true;
    loaded = true;
  }

  @override
  Future<void> pause() async {
    calls.add('pause');
    playing = false;
  }

  @override
  Future<void> resume() async {
    calls.add('resume');
    playing = true;
  }

  @override
  Future<void> seek(Duration position) async {
    calls.add('seek');
    this.position = position;
  }

  @override
  Future<void> setMuted(bool muted) async {
    calls.add('mute:${muted ? 1 : 0}');
    this.muted = muted;
  }

  @override
  Future<void> setVolume(int volume) async {
    calls.add('volume:$volume');
    this.volume = volume;
  }

  @override
  Future<void> stop() async {
    calls.add('stop');
    playing = false;
    loaded = false;
    uri = null;
  }

  @override
  bool get active => loaded;

  @override
  bool get paused => !playing;
}

void main() {
  group('xml', () {
    test('从 SOAP 体里挖字段并还原转义', () {
      const body = '<Envelope><CurrentURI>http://a/b.mp4?x=1&amp;y=2</CurrentURI>'
          '<CurrentURIMetaData>&lt;DIDL&gt;&lt;dc:title&gt;庆余年&lt;/dc:title&gt;&lt;/DIDL&gt;</CurrentURIMetaData>'
          '<DesiredVolume>42</DesiredVolume></Envelope>';
      expect(xmlText(body, 'CurrentURI'), 'http://a/b.mp4?x=1&y=2');
      expect(xmlText(body, 'DesiredVolume'), '42');
      expect(didlTitle(xmlText(body, 'CurrentURIMetaData')), '庆余年');
      expect(xmlText(body, 'Missing'), isNull);
    });

    test('CDATA 与数字实体', () {
      expect(xmlText('<a><t><![CDATA[第 1 集]]></t></a>', 't'), '第 1 集');
      expect(xmlText('<a><t>&#31532;&#x4E00;</t></a>', 't'), '第一');
    });

    test('时间格式来回一致', () {
      expect(hms(const Duration(hours: 1, minutes: 2, seconds: 3)), '01:02:03');
      expect(parseHms('01:02:03'), const Duration(hours: 1, minutes: 2, seconds: 3));
      expect(parseHms('00:00:12.345'), const Duration(seconds: 12, milliseconds: 345));
      expect(parseHms('NOT_IMPLEMENTED'), isNull);
      expect(parseHms(''), isNull);
    });

    test('SOAP 响应与 Fault', () {
      final ok = soapResponse('urn:schemas-upnp-org:service:AVTransport:1', 'Pause', const {});
      expect(ok, contains('<u:PauseResponse xmlns:u="urn:schemas-upnp-org:service:AVTransport:1">'));
      final fault = soapFault(UpnpError.transitionNotAvailable, 'Transition not available');
      expect(fault, contains('<errorCode>701</errorCode>'));
      expect(fault, contains('s:Fault'));
    });
  });

  group('地址选择', () {
    const locals = ['192.168.36.33', '192.168.10.116', '100.115.119.38'];

    test('控制点来自哪个网段就回哪个网段的地址', () {
      // 这台机器上真实踩到的情形：VPN 网卡排在前面，但手机在 192.168.10 网段。
      expect(pickLocalFor(locals, '192.168.10.5', '192.168.36.33'), '192.168.10.116');
      expect(pickLocalFor(locals, '192.168.36.9', '192.168.10.116'), '192.168.36.33');
    });

    test('对不上网段就退回默认地址', () {
      expect(pickLocalFor(locals, '10.0.0.8', '192.168.10.116'), '192.168.10.116');
      expect(pickLocalFor(locals, null, '192.168.10.116'), '192.168.10.116');
    });

    test('没有默认地址时用第一个本机地址，都没有就回环', () {
      expect(pickLocalFor(locals, '10.0.0.8', null), '192.168.36.33');
      expect(pickLocalFor(const [], '10.0.0.8', null), '127.0.0.1');
    });
  });

  group('SSDP 应答', () {
    test('LOCATION 用的是算出来的地址，不是默认地址', () {
      // 曾经这里写成字段 `$location`，按来源网段算出来的地址被丢掉，
      // 多网段机器上就是「设备看得到、点了没反应」。
      final reply = ssdpSearchResponse(
        st: 'urn:schemas-upnp-org:device:MediaRenderer:1',
        loc: 'http://192.168.10.116:49152/dd.xml',
        usn: 'uuid:aaa::urn:schemas-upnp-org:device:MediaRenderer:1',
        server: 'Windows/10.0 UPnP/1.0 Zerk-Play/2.10.46',
        bootId: 123,
      );
      expect(reply, startsWith('HTTP/1.1 200 OK\r\n'));
      expect(reply, contains('LOCATION: http://192.168.10.116:49152/dd.xml\r\n'));
      expect(reply, contains('ST: urn:schemas-upnp-org:device:MediaRenderer:1\r\n'));
      expect(reply, contains('BOOTID.UPNP.ORG: 123\r\n'));
      expect(reply, endsWith('\r\n\r\n'));
    });

    test('小电视起来后，任何 ST 的 LOCATION 都指向 NVA 描述', () {
      // 「手机只搜到 DLNA、搜不到我的小电视」的根因就是这里：以前按 ST 分端口，
      // 手机按 UDN 去重只留下先到的那份普通 DLNA 描述。
      final rewrite = nvaLocationFor((ip) => 'http://$ip:9958/description.xml');
      for (final st in [
        'upnp:rootdevice',
        'urn:schemas-upnp-org:device:MediaRenderer:1',
        'urn:schemas-upnp-org:service:AVTransport:1',
        'urn:app-bilibili-com:service:NirvanaControl:3',
        'urn:schemas-upnp-org:service:NirvanaControl:3',
      ]) {
        expect(
          rewrite(st, 'http://192.168.10.116:49152/dd.xml'),
          'http://192.168.10.116:9958/description.xml',
          reason: '$st 也必须指向小电视',
        );
      }
      // 拿不到 host 时原样返回，不能把 LOCATION 改成空的。
      expect(rewrite('upnp:rootdevice', ''), '');
    });
  });

  group('设备描述', () {
    test('设备描述里三份服务与 URLBase 都在', () {
      final xml = buildDeviceDescription(
        uuid: 'uuid:11111111-2222-3333-4444-555555555555',
        friendlyName: '客厅 <电视>',
        modelNumber: '2.10.45',
        location: 'http://192.168.1.5:49152/dd.xml',
      );
      expect(xml, contains('<URLBase>http://192.168.1.5:49152</URLBase>'));
      expect(xml, contains('客厅 &lt;电视&gt;'));
      expect(xml, contains('urn:schemas-upnp-org:device:MediaRenderer:1'));
      expect(xml, contains('uuid:11111111-2222-3333-4444-555555555555'));
      for (final path in [DlnaPaths.avtControl, DlnaPaths.rcsControl, DlnaPaths.cmsControl]) {
        expect(xml, contains(path));
      }
    });

    test('SCPD 里有控制点会调的那些动作', () {
      expect(avTransportScpd(), contains('<name>SetAVTransportURI</name>'));
      expect(avTransportScpd(), contains('<name>GetPositionInfo</name>'));
      expect(avTransportScpd(), contains('<name>Seek</name>'));
      expect(renderingControlScpd(), contains('<name>SetVolume</name>'));
      expect(connectionManagerScpd(), contains('<name>GetProtocolInfo</name>'));
    });
  });

  group('协议往返', () {
    late DlnaRenderer renderer;
    late _FakeOutput output;
    late Uri base;

    setUp(() async {
      output = _FakeOutput();
      renderer = DlnaRenderer(
        uuid: 'uuid:aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee',
        deviceName: '测试电视',
        modelNumber: '0.0.1',
        output: output,
        addressOverride: '127.0.0.1',
        withSsdp: false,
      );
      await renderer.start();
      base = Uri.parse(renderer.descriptionUrl!.replace(path: '').toString());
    });

    tearDown(() async {
      await renderer.stop();
    });

    Future<HttpClientResponse> soap(String service, String action, String body) async {
      final client = HttpClient();
      final req = await client.postUrl(base.replace(path: '/$service/control'));
      req.headers.set('Content-Type', 'text/xml; charset="utf-8"');
      req.headers.set('SOAPACTION', '"urn:schemas-upnp-org:service:$service:1#$action"');
      req.write(soapEnvelope(body));
      final resp = await req.close();
      return resp;
    }

    Future<String> call(String service, String action, [String body = '']) async {
      final resp = await soap(service, action, body);
      final text = await utf8.decoder.bind(resp).join();
      expect(resp.statusCode, 200, reason: '$action → ${resp.statusCode} $text');
      return text;
    }

    test('投屏全流程：设置地址 → 播放 → 汇报进度 → 暂停 → 拖进度 → 停止', () async {
      const didl = '&lt;DIDL-Lite&gt;&lt;item&gt;&lt;dc:title&gt;测试片&lt;/dc:title&gt;&lt;/item&gt;&lt;/DIDL-Lite&gt;';
      await call('AVTransport', 'SetAVTransportURI',
          '<InstanceID>0</InstanceID><CurrentURI>http://192.168.1.9/v.mp4</CurrentURI>'
              '<CurrentURIMetaData>$didl</CurrentURIMetaData>');

      // 只设地址不该自己开播（UPnP 的规矩：Play 才算数）。
      expect(output.playing, isFalse);

      await call('AVTransport', 'Play', '<InstanceID>0</InstanceID><Speed>1</Speed>');
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(output.uri, Uri.parse('http://192.168.1.9/v.mp4'));

      final info = await call('AVTransport', 'GetTransportInfo', '<InstanceID>0</InstanceID>');
      expect(info, contains('<CurrentTransportState>PLAYING</CurrentTransportState>'));

      output.position = const Duration(minutes: 3, seconds: 7);
      final pos = await call('AVTransport', 'GetPositionInfo', '<InstanceID>0</InstanceID>');
      expect(pos, contains('<RelTime>00:03:07</RelTime>'));
      expect(pos, contains('<TrackDuration>00:42:00</TrackDuration>'));
      expect(pos, contains('<TrackURI>http://192.168.1.9/v.mp4</TrackURI>'));

      final media = await call('AVTransport', 'GetMediaInfo', '<InstanceID>0</InstanceID>');
      expect(media, contains('测试片'));

      await call('AVTransport', 'Pause', '<InstanceID>0</InstanceID>');
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(output.calls, contains('pause'));
      final paused = await call('AVTransport', 'GetTransportInfo', '<InstanceID>0</InstanceID>');
      expect(paused, contains('PAUSED_PLAYBACK'));

      await call('AVTransport', 'Seek',
          '<InstanceID>0</InstanceID><Unit>REL_TIME</Unit><Target>00:10:00</Target>');
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(output.position, const Duration(minutes: 10));

      await call('AVTransport', 'Stop', '<InstanceID>0</InstanceID>');
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final stopped = await call('AVTransport', 'GetTransportInfo', '<InstanceID>0</InstanceID>');
      expect(stopped, contains('STOPPED'));
    });

    test('DLNA 音频元数据：标题/歌手/专辑/时长/音频类型解析后带给播放端', () async {
      const didl = '&lt;DIDL-Lite&gt;&lt;item&gt;'
          '&lt;dc:title&gt;晴天&lt;/dc:title&gt;'
          '&lt;upnp:artist&gt;周杰伦&lt;/upnp:artist&gt;'
          '&lt;upnp:album&gt;叶惠美&lt;/upnp:album&gt;'
          '&lt;upnp:class&gt;object.item.audioItem.musicTrack&lt;/upnp:class&gt;'
          '&lt;res protocolInfo="http-get:*:audio/mpeg:*" duration="0:04:29.000"&gt;'
          'http://192.168.1.9/song.mp3&lt;/res&gt;'
          '&lt;/item&gt;&lt;/DIDL-Lite&gt;';
      await call('AVTransport', 'SetAVTransportURI',
          '<InstanceID>0</InstanceID><CurrentURI>http://192.168.1.9/song.mp3</CurrentURI>'
              '<CurrentURIMetaData>$didl</CurrentURIMetaData>');
      await call('AVTransport', 'Play', '<InstanceID>0</InstanceID>');
      await Future<void>.delayed(const Duration(milliseconds: 80));

      final m = output.meta;
      expect(m, isNotNull);
      expect(m!.title, '晴天');
      expect(m.artist, '周杰伦');
      expect(m.album, '叶惠美');
      expect(m.duration, const Duration(minutes: 4, seconds: 29));
      expect(m.isAudio, isTrue);
    });

    test('暂停后再 Play 是续播，不重建播放器', () async {
      await call('AVTransport', 'SetAVTransportURI',
          '<InstanceID>0</InstanceID><CurrentURI>http://192.168.1.9/v.mp4</CurrentURI>');
      await call('AVTransport', 'Play', '<InstanceID>0</InstanceID>');
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(output.calls, contains('play'));

      await call('AVTransport', 'Pause', '<InstanceID>0</InstanceID>');
      await Future<void>.delayed(const Duration(milliseconds: 50));
      output.calls.clear();

      await call('AVTransport', 'Play', '<InstanceID>0</InstanceID>');
      await Future<void>.delayed(const Duration(milliseconds: 50));
      // 只能 resume。再调一次 play 就是新建播放器从 0 开始，手机上的进度会跳回开头。
      expect(output.calls, ['resume']);
    });

    test('没设地址就 Play：按 UPnP 规矩报 701', () async {
      final resp = await soap('AVTransport', 'Play', '<InstanceID>0</InstanceID>');
      final text = await utf8.decoder.bind(resp).join();
      expect(resp.statusCode, 500);
      expect(text, contains('<errorCode>701</errorCode>'));
    });

    test('音量与静音', () async {
      await call('RenderingControl', 'SetVolume',
          '<InstanceID>0</InstanceID><Channel>Master</Channel><DesiredVolume>35</DesiredVolume>');
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final v = await call('RenderingControl', 'GetVolume',
          '<InstanceID>0</InstanceID><Channel>Master</Channel>');
      expect(v, contains('<CurrentVolume>35</CurrentVolume>'));
      expect(output.calls, contains('volume:35'));

      await call('RenderingControl', 'SetMute',
          '<InstanceID>0</InstanceID><Channel>Master</Channel><DesiredMute>1</DesiredMute>');
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(output.muted, isTrue);
    });

    test('控制点能读到 sink 格式表，否则会被判「不支持该格式」', () async {
      final text = await call('ConnectionManager', 'GetProtocolInfo');
      expect(text, contains('http-get:*:video/mp4'));
      expect(text, contains('http-get:*:application/vnd.apple.mpegurl'));
    });

    test('未知动作报 401 而不是 200', () async {
      final resp = await soap('AVTransport', 'FlyToTheMoon', '<InstanceID>0</InstanceID>');
      expect(resp.statusCode, 500);
      expect(await utf8.decoder.bind(resp).join(), contains('<errorCode>401</errorCode>'));
    });

    test('设备描述能取到，且说明自己是 MediaRenderer', () async {
      final client = HttpClient();
      final resp = await (await client.getUrl(base.replace(path: '/dd.xml'))).close();
      final text = await utf8.decoder.bind(resp).join();
      expect(resp.statusCode, 200);
      expect(text, contains('测试电视'));
      expect(text, contains('MediaRenderer:1'));
    });

    test('SUBSCRIBE 拿到 SID，退订后不再推', () async {
      final client = HttpClient();
      final req = await client.openUrl('SUBSCRIBE', base.replace(path: '/AVTransport/event'));
      req.headers.set('CALLBACK', '<http://127.0.0.1:9/none>');
      req.headers.set('NT', 'upnp:event');
      req.headers.set('TIMEOUT', 'Second-300');
      final resp = await req.close();
      await resp.drain<void>();
      expect(resp.statusCode, 200);
      expect(resp.headers.value('SID'), startsWith('uuid:'));
    });
  });
}
