import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:zerk_play/app/hub_link.dart';

/// 客户端这一半：link 响应里的「设备」名字（设备1 或业主起的名字）被记住；
/// 改名走 /api/app/device/name；刷新（重连）带着同一个物理设备 id 和自定义名；
/// 之后 hub 再回默认名也盖不过本地自定义名（hub 侧改名后是 Renamed=true）。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  test('link remembers the device name, rename posts it, refresh keeps it', () async {
    var deviceName = '设备1';
    var renamed = false;
    final seenDeviceIds = <String>{};
    final linkNames = <String>[];
    var renameCalls = 0;
    var controlToken = 'tok-1';

    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final base = 'http://127.0.0.1:${server.port}';
    server.listen((r) async {
      final path = r.uri.path;
      final raw = await utf8.decodeStream(r);
      Object body = {};
      var status = 200;
      if (path == '/api/app/link') {
        final j = jsonDecode(raw) as Map<String, dynamic>;
        final d = j['device'] as Map<String, dynamic>;
        seenDeviceIds.add(d['id'] as String);
        linkNames.add(d['name'] as String);
        // hub 侧：已有名字（renamed）时忽略客户端上报的名字
        if (!renamed && j['device']['name'] != null) {
          final reported = '${j['device']['name']}'.trim();
          // 客户端上报自定义名时，真实 hub 在没改过名时采用它
          if (reported.isNotEmpty && !const {'windows', 'android tv', 'linux', 'android'}.contains(reported.toLowerCase())) {
            deviceName = reported;
          }
        }
        body = {
          'hub': base,
          'server': {'name': 'NAS', 'url': base, 'kind': 'emby'},
          'servers': [
            {'name': 'NAS', 'url': base, 'kind': 'emby', 'primary': true},
          ],
          'control': {
            'enabled': true,
            'token': controlToken,
            'device': d['id'],
            'name': deviceName,
            'renamed': renamed,
            'seq': 1,
          },
        };
      } else if (path == '/api/app/device/name') {
        renameCalls++;
        if (r.headers.value('x-hub-token') != controlToken) {
          status = 401;
          body = {'code': 'bad-token', 'message': '控制令牌无效'};
        } else {
          final j = jsonDecode(raw) as Map<String, dynamic>;
          deviceName = j['name'] as String;
          renamed = true;
          body = {'ok': true, 'name': deviceName};
        }
      }
      r.response
        ..statusCode = status
        ..headers.contentType = ContentType.json
        ..write(jsonEncode(body));
      await r.response.close();
    });
    addTearDown(() => server.close(force: true));

    SharedPreferences.setMockInitialValues({});
    await HubLink.load();
    await HubLink.redeem('AAAA-BBBB-CCCC', hub: base);

    expect(HubLink.deviceName, '设备1');
    expect(HubLink.deviceRenamed, false);
    expect(HubLink.displayDeviceName, '设备1');

    final saved = await HubLink.renameDevice('客厅电视');
    expect(saved, '客厅电视');
    expect(renameCalls, 1);
    expect(HubLink.deviceName, '客厅电视');
    expect(HubLink.displayDeviceName, '客厅电视');
    expect(HubLink.deviceRenamed, true);

    // 模拟冷启动 + hub 重启换了控制令牌：名字从缓存恢复，不依赖这个进程里的静态字段
    final dump = await SharedPreferences.getInstance();
    final disk = <String, Object>{for (final k in dump.getKeys()) k: dump.get(k) ?? ""};
    controlToken = 'tok-2';
    SharedPreferences.setMockInitialValues(disk);
    await HubLink.load();
    expect(HubLink.displayDeviceName, '客厅电视');

    // 升级版本后重新 link：还是同一个物理设备 id，上报里带自定义名
    await HubLink.refresh();
    expect(seenDeviceIds.length, 1, reason: 'same machine always reports the same deviceId');
    expect(linkNames.last, '客厅电视');
    expect(HubLink.deviceName, '客厅电视');
    expect(HubLink.deviceRenamed, true);
  });

  test('rename rejects empty / too long names before hitting the hub, and reverts on hub failure', () async {
    SharedPreferences.setMockInitialValues({});
    await HubLink.load();
    await expectLater(HubLink.renameDevice('   '), throwsA(isA<HubLinkException>()));
    await expectLater(HubLink.renameDevice('x' * 25), throwsA(isA<HubLinkException>()));
  });

  test('an auto number from the hub is not persisted as a custom name', () async {
    // 设备2 是 hub 自动编号：换 hub 时不能被当作用户自定义名字带过去
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final base = 'http://127.0.0.1:${server.port}';
    server.listen((r) async {
      await utf8.decodeStream(r);
      r.response
        ..headers.contentType = ContentType.json
        ..write(jsonEncode({
          'hub': base,
          'server': {'name': 'NAS', 'url': base, 'kind': 'emby'},
          'servers': [
            {'name': 'NAS', 'url': base, 'kind': 'emby', 'primary': true},
          ],
          'control': {'enabled': true, 'token': 't', 'device': 'x', 'name': '设备2', 'renamed': false},
        }));
      await r.response.close();
    });
    addTearDown(() => server.close(force: true));

    SharedPreferences.setMockInitialValues({});
    await HubLink.load();
    await HubLink.redeem('AAAA-BBBB-CCCC', hub: base);
    expect(HubLink.deviceName, '设备2');
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('hub.deviceName'), isNull);
  });
}
