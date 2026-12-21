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

  testWidgets('AirPlay 数据源：会话映射到曲目/进度与能力开关；AirPlay 发送端主导所以不能 seek/切歌/调音量', (tester) async {
    final service = AirplayService();
    addTearDown(service.dispose);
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
    expect(source.canSeek, isFalse);
    expect(source.hasPrev || source.hasNext, isFalse);
    expect(source.canRestart, isFalse);
    expect(source.canFavorite, isFalse);
    expect(source.canRepeat, isFalse);
    expect(source.canVolume, isFalse);
    expect(source.canQueue, isFalse);

    service.session.value = service.session.value!.copyWith(paused: true, positionMs: 20000);
    expect(source.paused, isTrue);
    expect(source.position, const Duration(milliseconds: 20000));

    service.session.value = null;
    expect(source.track, isNull);
    expect(source.loading, isTrue);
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

    // AirPlay 没有收藏 / 重播 / 上下一首 / 音量 / 队列：经典布局里这些钮不渲染。
    expect(find.byIcon(Icons.favorite_border_rounded), findsNothing);
    expect(find.byIcon(Icons.replay_rounded), findsNothing);
    expect(find.byIcon(Icons.skip_previous_rounded), findsNothing);
    expect(find.byIcon(Icons.skip_next_rounded), findsNothing);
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

  testWidgets('AirPlay 空实现：缺原生组件时状态报错而不是崩溃', (tester) async {
    final service = AirplayService();
    addTearDown(service.dispose);
    await service.apply(const AppSettings(airplayEnabled: true));
    // 测试环境没有 zerk_airplay 原生库。
    expect(service.status.value.running, isFalse);
    expect(service.status.value.error, 'missing native');
  });
}
