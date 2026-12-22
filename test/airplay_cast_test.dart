/// AirPlay 1 / AirPlay 2 音频投屏：数据源映射、封面/歌词匹配与探索版播放页。
library;

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:zerk_play/app/app_settings.dart';
import 'package:zerk_play/l10n/l10n.dart';
import 'package:zerk_play/playback/airplay/airplay_stage_source.dart';
import 'package:zerk_play/services/airplay/airplay_service.dart';
import 'package:zerk_play/services/airplay/airplay_session.dart';
import 'package:zerk_play/services/fnmusic/fn_music_api.dart';
import 'package:zerk_play/ui/pages/fn_music/fn_music_player_page.dart';
import 'package:zerk_play/ui/pages/fn_music/music_effect_stage.dart';
import 'package:zerk_play/ui/pages/fn_music/music_effect_switcher.dart';

http.Response _ok([Object? data]) => http.Response.bytes(
      utf8.encode(jsonEncode({'code': 0, 'msg': '', 'data': data})),
      200,
      headers: {'content-type': 'application/json; charset=utf-8'},
    );

Map<String, Object?> _track(String id, String title, String artist, String album, double duration) => {
      'guid': id,
      'title': title,
      'coverId': 'c_$id',
      'duration': (duration * 1000).round(),
      'artists': [
        {'guid': 'a_$id', 'name': artist},
      ],
      'album': {'guid': 'al_$id', 'name': album},
    };

FnMusicApi _mockApi({
  required Map<String, List<Map<String, Object?>>> byQuery,
  required Map<String, String> lyrics,
  required List<Uri> requests,
}) {
  final client = MockClient((request) async {
    requests.add(request.url);
    final path = request.url.path;
    if (path.endsWith('/search/track')) {
      final q = request.url.queryParameters['q'] ?? '';
      final list = byQuery[q] ?? const [];
      return _ok({'list': list, 'total': list.length});
    }
    if (path.contains('/search/')) return _ok({'list': [], 'total': 0});
    if (path.endsWith('/lyric/list')) {
      final id = request.url.queryParameters['trackGUID'] ?? '';
      final content = lyrics[id] ?? '';
      return _ok({
        'list': [
          if (content.isNotEmpty) {'content': content},
        ],
      });
    }
    return _ok({'list': [], 'total': 0});
  });
  return FnMusicApi(baseUrl: 'http://music.test:5666', client: client);
}

Future<void> _pump(WidgetTester tester, Widget home) async {
  tester.view.physicalSize = const Size(2560, 1920);
  tester.view.devicePixelRatio = 2.0;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(
    locale: const Locale('zh'),
    supportedLocales: L10n.supportedLocales,
    localizationsDelegates: L10n.localizationsDelegates,
    home: home,
  ));
  await tester.pumpAndSettle();
}

Future<void> _drain(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  testWidgets('AirPlay 2 数据源：会话映射到曲目/进度与能力开关；暂停/切歌走反向控制，不能 seek/调音量', (tester) async {
    final service = AirplayService();
    addTearDown(service.dispose);
    final sent = <String>[];
    service.commandOverride = (command) {
      sent.add(command);
      return true;
    };
    final source = AirplayStageSource(service: service);
    addTearDown(source.dispose);

    expect(source.track, isNull);
    expect(source.paused, isTrue);
    expect(source.loading, isTrue);

    service.session.value = const AirplaySession(
      protocol: 'airplay2',
      title: '晴天',
      artist: '周杰伦',
      album: '叶惠美',
      artworkUrl: 'http://127.0.0.1:4567/cover?v=1',
      durationMs: 269000,
      positionMs: 12500,
      paused: false,
    );
    final track = source.track!;
    expect(track.title, '晴天');
    expect(track.artist, '周杰伦');
    expect(track.album, '叶惠美');
    expect(track.coverUrl, 'http://127.0.0.1:4567/cover?v=1');
    expect(track.coverHeaders, isNull, reason: '本地封面服务不需要飞牛 Cookie');
    expect(source.position, const Duration(milliseconds: 12500));
    expect(source.duration, const Duration(milliseconds: 269000));
    expect(source.paused, isFalse);
    expect(source.loading, isFalse);
    expect(source.canSeek, isTrue);
    expect(source.hasPrev, isTrue);
    expect(source.hasNext, isTrue);
    expect(source.canRestart, isFalse);
    expect(source.canFavorite, isFalse);
    expect(source.canRepeat, isFalse);
    expect(source.canVolume, isFalse);
    expect(source.canQueue, isFalse);

    service.session.value = service.session.value!.copyWith(paused: true, positionMs: 20000);
    expect(source.paused, isTrue);
    expect(source.position, const Duration(milliseconds: 20000));

    // 播放页按钮 → MediaRemote 反向控制命令（由发送端 iPad 执行）。
    source.togglePlay();
    source.previous();
    source.next();
    source.seekTo(const Duration(seconds: 93));
    expect(sent, ['toggle', 'previous', 'next', 'seek:93000']);
    expect(source.position, const Duration(seconds: 93));

    // AirPlay 1 会话没有反向控制，不显示上/下一首也不发命令。
    sent.clear();
    service.session.value = service.session.value!.copyWith(protocol: 'airplay1');
    expect(source.hasPrev, isFalse);
    expect(source.hasNext, isFalse);
    expect(source.canSeek, isFalse);
    source.togglePlay();
    source.seekTo(const Duration(seconds: 10));
    expect(sent, isEmpty);

    service.session.value = null;
    expect(source.track, isNull);
    expect(source.loading, isTrue);
  });

  test('退出投屏：exitSession 发送 exit（暂停并断开连接）', () {
    final service = AirplayService();
    addTearDown(service.dispose);
    final sent = <String>[];
    service.commandOverride = (command) {
      sent.add(command);
      return true;
    };
    service.handleEvent({'event': 'session_started', 'protocol': 'airplay2'});
    service.handleEvent({'event': 'metadata', 'title': '晴天', 'artist': '周杰伦', 'album': '叶惠美'});
    service.exitSession();
    expect(sent, ['exit']);
    expect(service.session.value, isNull, reason: '退出投屏后清空会话');
  });

  test('iPad 收到暂停命令 TEARDOWN 音频流：保留会话与投屏页，只标成暂停', () {
    final service = AirplayService();
    addTearDown(service.dispose);
    final sent = <String>[];
    service.commandOverride = (command) {
      sent.add(command);
      return true;
    };
    service.handleEvent({'event': 'session_started', 'protocol': 'airplay2', 'peer': 'ipad'});
    service.handleEvent({'event': 'metadata', 'title': '晴天', 'artist': '周杰伦', 'album': '叶惠美'});
    service.handleEvent({'event': 'progress', 'elapsed_ms': 12500, 'duration_ms': 269000});
    service.handleEvent({'event': 'paused', 'paused': true});
    service.handleEvent({'event': 'session_ended'});
    final paused = service.session.value;
    expect(paused, isNotNull, reason: '流 TEARDOWN 不应清空会话/关闭投屏页');
    expect(paused!.title, '晴天');
    expect(paused.artist, '周杰伦');
    expect(paused.paused, isTrue);
    expect(paused.active, isFalse);
    expect(paused.positionMs, 12500);
    expect(paused.durationMs, 269000);
    // 仍然可以向同一连接上的 event channel 发播放命令让 iPad 重新起流。
    expect(service.sendRemoteCommand('toggle'), isTrue);
    expect(sent, ['toggle']);
    // iPad 重新 SETUP 恢复播放：同一会话恢复，不重复开页/丢曲目。
    service.handleEvent({'event': 'session_started', 'protocol': 'airplay2', 'peer': 'ipad'});
    final resumed = service.session.value!;
    expect(resumed.title, '晴天');
    expect(resumed.paused, isFalse);
    expect(resumed.active, isTrue);
    // 用户按返回退出：清空会话，之后到达的 session_ended 不再影响界面。
    service.exitSession();
    expect(service.session.value, isNull);
    service.handleEvent({'event': 'session_ended'});
    expect(service.session.value, isNull);
  });

  testWidgets('AirPlay 投屏复用探索版播放页：经典版式 + 元数据匹配飞牛歌词，没有封面时用飞牛匹配封面（带 Cookie 头）', (tester) async {
    final requests = <Uri>[];
    final api = _mockApi(
      byQuery: {
        '晴天 周杰伦': [_track('t1', '晴天', '周杰伦', '叶惠美', 269)],
      },
      lyrics: {
        't1': '[00:00.00]第一句歌词\n[00:12.00]正在唱的这句\n[00:20.00]下一句歌词',
      },
      requests: requests,
    );
    api.token = 'tok789';
    final service = AirplayService();
    addTearDown(service.dispose);
    service.session.value = const AirplaySession(
      protocol: 'airplay2',
      title: '晴天',
      artist: '周杰伦',
      album: '叶惠美',
      durationMs: 269000,
      positionMs: 12500,
      paused: false,
    );
    final source = AirplayStageSource(service: service, api: api);
    await _pump(tester, FnMusicPlayerPage(effects: true, source: source, disposeSource: true));

    expect(find.byType(MusicEffectSwitcher), findsOneWidget);
    expect(find.byType(MusicEffectStage), findsNothing);
    expect(find.text('晴天'), findsOneWidget);
    expect(find.text('周杰伦'), findsOneWidget);
    expect(find.text('第一句歌词'), findsOneWidget);
    expect(find.text('正在唱的这句'), findsOneWidget);
    expect(
      requests.where((u) => u.path.endsWith('/search/track')).map((u) => u.queryParameters['q']),
      ['晴天 周杰伦'],
    );
    final track = source.track!;
    expect(track.coverUrl, contains('/api/v1/static/cover'));
    expect(track.coverHeaders?['Cookie'], 'music-token=tok789');

    // AirPlay 2 有反向控制：上一首/下一首按钮渲染；收藏 / 重播 / 音量 / 队列没有。
    expect(find.byIcon(Icons.favorite_border_rounded), findsNothing);
    expect(find.byIcon(Icons.replay_rounded), findsNothing);
    expect(find.byIcon(Icons.skip_previous_rounded), findsOneWidget);
    expect(find.byIcon(Icons.skip_next_rounded), findsOneWidget);
    expect(find.byIcon(Icons.volume_up_rounded), findsNothing);

    // 切到动态效果：粒子舞台 + 流光歌词 + 悬浮条，封面用匹配到的飞牛封面。
    await tester.tap(find.text('星河'));
    await tester.pumpAndSettle();
    final stage = tester.widget<MusicEffectStage>(find.byType(MusicEffectStage));
    expect(stage.effect, MusicStageEffect.starRiver);
    expect(stage.coverUrl, track.coverUrl);
    expect(stage.headers?['Cookie'], 'music-token=tok789');
    await _drain(tester);
    api.close();
  });

  test('iPad 歌词视图元数据：标题保持真实歌名，歌词行更新不重建会话', () {
    // 真实 iPad 数据：minm=当前歌词行，asar=「歌名 — 歌手」，album 为空。
    final meta = parseAirplayMetadata({
      'title': "I know what you said",
      'artist': 'To Be Happy — 欧阳娜娜',
      'album': '',
    });
    expect(meta.title, 'To Be Happy');
    expect(meta.artist, '欧阳娜娜');
    expect(meta.album, '');
    // 完整元数据保持不变。
    final full = parseAirplayMetadata({
      'title': 'To Be Happy',
      'artist': '欧阳娜娜',
      'album': 'NANA I',
    });
    expect(full.title, 'To Be Happy');
    expect(full.artist, '欧阳娜娜');
    expect(full.album, 'NANA I');

    final service = AirplayService();
    addTearDown(service.dispose);
    service.handleEvent({'event': 'session_started', 'protocol': 'airplay2', 'peer': 'ipad'});
    service.handleEvent({
      'event': 'metadata',
      'title': '作曲：欧阳娜娜 | Eben Wares',
      'artist': 'To Be Happy — 欧阳娜娜',
      'album': '',
    });
    expect(service.session.value!.title, 'To Be Happy');
    expect(service.session.value!.artist, '欧阳娜娜');

    var notifications = 0;
    service.session.addListener(() => notifications++);
    // 歌词行变化不触发刷新；完整元数据补充专辑只更新一次；之后的重复推送忽略。
    service.handleEvent({
      'event': 'metadata',
      'title': "I know what you said",
      'artist': 'To Be Happy — 欧阳娜娜',
      'album': '',
    });
    expect(notifications, 0);
    service.handleEvent({
      'event': 'metadata',
      'title': 'To Be Happy',
      'artist': '欧阳娜娜',
      'album': 'NANA I',
    });
    expect(notifications, 1);
    expect(service.session.value!.title, 'To Be Happy');
    expect(service.session.value!.artist, '欧阳娜娜');
    expect(service.session.value!.album, 'NANA I');
    service.handleEvent({
      'event': 'metadata',
      'title': "That we shouldn't talk",
      'artist': 'To Be Happy — 欧阳娜娜',
      'album': '',
    });
    service.handleEvent({
      'event': 'metadata',
      'title': 'To Be Happy',
      'artist': '欧阳娜娜',
      'album': 'NANA I',
    });
    expect(notifications, 1);
  });

  test('封面事件：image/none 与重复 JPEG 不改变封面地址，换图才更新', () async {
    final service = AirplayService();
    addTearDown(service.dispose);
    await service.ensureCoverServerForTest();
    service.handleEvent({'event': 'session_started', 'protocol': 'airplay2'});
    service.handleEvent({
      'event': 'metadata',
      'title': 'To Be Happy',
      'artist': '欧阳娜娜',
      'album': 'NANA I',
    });
    service.handleEvent({
      'event': 'artwork',
      'content_type': 'image/jpeg',
      'path': 'C:/tmp/airplay_cover',
      'seq': 1,
    });
    final url1 = service.session.value!.artworkUrl;
    expect(url1, contains('/cover?v=1'));

    // iPad 交替发 image/none 与同一张 JPEG（同 seq），封面地址必须保持不变。
    service.handleEvent({'event': 'artwork', 'content_type': 'image/none', 'path': '', 'seq': 1});
    expect(service.session.value!.artworkUrl, url1);
    service.handleEvent({
      'event': 'artwork',
      'content_type': 'image/jpeg',
      'path': 'C:/tmp/airplay_cover',
      'seq': 1,
    });
    expect(service.session.value!.artworkUrl, url1);

    // 换封面（新 seq）才更新地址。
    service.handleEvent({
      'event': 'artwork',
      'content_type': 'image/jpeg',
      'path': 'C:/tmp/airplay_cover',
      'seq': 2,
    });
    expect(service.session.value!.artworkUrl, contains('/cover?v=2'));
  });

  testWidgets('AirPlay 空实现：缺原生组件时状态报错而不是崩溃', (tester) async {
    final service = AirplayService();
    addTearDown(service.dispose);
    await service.apply(const AppSettings(airplayEnabled: true));
    // 测试环境没有 zerk_airplay 原生库。
    expect(service.status.value.running, isFalse);
    expect(service.status.value.error, 'missing native');
  });
}
