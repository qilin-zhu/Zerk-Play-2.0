/// DLNA 音频投屏：不用视频投屏画面，改用飞牛音乐探索版播放页（数据源
/// [DlnaCastStageSource]），效果按历史播放样式恢复、无历史默认经典。
library;

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:zerk_play/app/app_services.dart';
import 'package:zerk_play/l10n/l10n.dart';
import 'package:zerk_play/playback/dlna/cast_player.dart';
import 'package:zerk_play/playback/dlna/dlna_cast_source.dart';
import 'package:zerk_play/services/fnmusic/fn_music_api.dart';
import 'package:zerk_play/ui/pages/fn_music/fn_music_player_page.dart';
import 'package:zerk_play/ui/pages/fn_music/music_effect_stage.dart';
import 'package:zerk_play/ui/pages/fn_music/music_effect_switcher.dart';
import 'package:zerk_play/ui/pages/fn_music/music_flow_lyrics.dart';
import 'package:zerk_play/ui/pages/fn_music/music_now_playing_bar.dart';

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

Future<void> _pump(WidgetTester tester, Widget home, {AppServices? services}) async {
  tester.view.physicalSize = const Size(2560, 1920);
  tester.view.devicePixelRatio = 2.0;
  addTearDown(tester.view.reset);
  final app = MaterialApp(
    locale: const Locale('zh'),
    supportedLocales: L10n.supportedLocales,
    localizationsDelegates: L10n.localizationsDelegates,
    home: home,
  );
  await tester.pumpWidget(
    services == null ? app : AppServicesScope(services: services, child: app),
  );
}

Future<void> _drain(WidgetTester tester, [AppServices? services]) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pumpAndSettle();
  services?.dispose();
  await tester.pump(const Duration(seconds: 1));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  testWidgets('DLNA 音频投屏：探索版播放页经典版式 + 按元数据匹配歌词，没有视频投屏画面', (tester) async {
    final requests = <Uri>[];
    final api = _mockApi(
      byQuery: {
        '晴天 周杰伦': [_track('t1', '晴天', '周杰伦', '叶惠美', 269)],
      },
      lyrics: {
        't1': '[00:00.00]第一句歌词\n[00:05.00]正在唱的这句\n[00:10.00]下一句歌词',
      },
      requests: requests,
    );
    final cast = DlnaCast(acceptInvalidCertificates: false);
    cast.now.value = DlnaCastInfo(
      uri: Uri.parse('http://192.168.1.9/music/song.mp3'),
      title: '晴天',
      artist: '周杰伦',
      album: '叶惠美',
      duration: const Duration(minutes: 4, seconds: 29),
      isAudio: true,
      artwork: 'http://192.168.1.2/art.jpg',
    );
    addTearDown(() async {
      await cast.dispose();
      api.close();
    });

    final source = DlnaCastStageSource(cast: cast, api: api);
    await _pump(
      tester,
      FnMusicPlayerPage(effects: true, source: source, disposeSource: true),
    );
    await tester.pumpAndSettle();

    // 没有历史播放样式 → 默认经典两列版式；不是视频投屏那套（没有纹理/卡片）。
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
    expect(
      requests.where((u) => u.path.endsWith('/lyric/list')).map((u) => u.queryParameters['trackGUID']),
      ['t1'],
    );

    // 音频投屏没有收藏 / 重播 / 上一首下一首 / 音量：经典布局里这些钮不渲染。
    expect(find.byIcon(Icons.favorite_border_rounded), findsNothing);
    expect(find.byIcon(Icons.replay_rounded), findsNothing);
    expect(find.byIcon(Icons.skip_previous_rounded), findsNothing);
    expect(find.byIcon(Icons.skip_next_rounded), findsNothing);
    expect(find.byIcon(Icons.volume_up_rounded), findsNothing);

    // 切到动态效果：粒子舞台（DIDL 封面）+ 流光歌词 + 悬浮条。
    await tester.tap(find.text('星河'));
    await tester.pumpAndSettle();
    final stage = tester.widget<MusicEffectStage>(find.byType(MusicEffectStage));
    expect(stage.effect, MusicStageEffect.starRiver);
    expect(stage.coverUrl, contains('/api/v1/static/cover'));
    final flow = tester.widget<MusicFlowLyrics>(find.byType(MusicFlowLyrics));
    expect(flow.lines.map((l) => l.text).toList(), ['第一句歌词', '正在唱的这句', '下一句歌词']);
    expect(find.byType(MusicNowPlayingBar), findsOneWidget);
    expect(
      find.descendant(of: find.byType(MusicNowPlayingBar), matching: find.byIcon(Icons.favorite_border_rounded)),
      findsNothing,
    );
    expect(
      find.descendant(of: find.byType(MusicNowPlayingBar), matching: find.byIcon(Icons.repeat_rounded)),
      findsNothing,
    );
    expect(
      find.descendant(of: find.byType(MusicNowPlayingBar), matching: find.byIcon(Icons.volume_up_rounded)),
      findsNothing,
      reason: 'DLNA 投屏只有静音开关，不显示音量滑块',
    );
    expect(
      find.descendant(of: find.byType(MusicNowPlayingBar), matching: find.byIcon(Icons.queue_music_rounded)),
      findsNothing,
    );

    await _drain(tester);
  });

  testWidgets('DLNA 音频投屏按历史播放样式恢复效果；无历史默认经典；切换效果写回设置', (tester) async {
    final services = await AppServices.create();
    await services.updateSettings(services.settings.copyWith(musicStageEffect: 'soundField'));
    final cast = DlnaCast(acceptInvalidCertificates: false);
    addTearDown(cast.dispose);
    cast.now.value = DlnaCastInfo(
      uri: Uri.parse('http://192.168.1.9/music/song.mp3'),
      title: '晴天',
      artist: '周杰伦',
      album: '叶惠美',
      duration: const Duration(minutes: 4, seconds: 29),
      isAudio: true,
    );
    final source = DlnaCastStageSource(cast: cast);
    await _pump(
      tester,
      FnMusicPlayerPage(effects: true, source: source, disposeSource: true),
      services: services,
    );
    await tester.pumpAndSettle();

    // 历史样式是音域回响：进来直接渲染动态舞台。
    expect(
      tester.widget<MusicEffectStage>(find.byType(MusicEffectStage)).effect,
      MusicStageEffect.soundField,
    );
    expect(find.byType(MusicEffectSwitcher), findsOneWidget);

    // 在投屏页切回「经典」：写回设置并显示经典两列。
    await tester.tap(find.text('经典'));
    await tester.pumpAndSettle();
    expect(find.byType(MusicEffectStage), findsNothing);
    expect(find.text('晴天'), findsOneWidget);
    expect(services.settings.musicStageEffect, 'classic');
    await _drain(tester, services);

    // 没有历史样式（默认值）→ 默认经典。
    final fresh = await AppServices.create();
    final cast2 = DlnaCast(acceptInvalidCertificates: false);
    addTearDown(cast2.dispose);
    cast2.now.value = DlnaCastInfo(
      uri: Uri.parse('http://192.168.1.9/music/song2.mp3'),
      title: '夜曲',
      artist: '周杰伦',
      album: '十一月的萧邦',
      isAudio: true,
    );
    final source2 = DlnaCastStageSource(cast: cast2);
    await _pump(
      tester,
      FnMusicPlayerPage(effects: true, source: source2, disposeSource: true),
      services: fresh,
    );
    await tester.pumpAndSettle();
    expect(find.byType(MusicEffectStage), findsNothing);
    expect(find.byType(MusicEffectSwitcher), findsOneWidget);
    expect(find.text('夜曲'), findsOneWidget);
    await _drain(tester, fresh);
  });

  testWidgets('DLNA 音频投屏：飞牛匹配封面带 Cookie 头；候选歌没歌词也能单独补封面', (tester) async {
    final requests = <Uri>[];
    final api = _mockApi(
      byQuery: {
        '晴天 周杰伦': [_track('t1', '晴天', '周杰伦', '叶惠美', 269)],
      },
      lyrics: {'t1': ''},
      requests: requests,
    );
    api.token = 'tok123';
    final cast = DlnaCast(acceptInvalidCertificates: false);
    addTearDown(() async {
      await cast.dispose();
      api.close();
    });
    cast.now.value = DlnaCastInfo(
      uri: Uri.parse('http://192.168.1.9/music/song.mp3'),
      title: '晴天',
      artist: '周杰伦',
      album: '叶惠美',
      duration: const Duration(minutes: 4, seconds: 29),
      isAudio: true,
    );
    final source = DlnaCastStageSource(cast: cast, api: api);
    addTearDown(source.dispose);
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pump(const Duration(milliseconds: 50));

    final track = source.track!;
    expect(track.coverUrl, contains('/api/v1/static/cover'));
    expect(track.coverUrl, contains('size=1600'));
    expect(track.coverHeaders?['Cookie'], 'music-token=tok123',
        reason: '飞牛封面接口要 music-token Cookie，否则 401/403 不显示');
    expect(source.lyrics, isEmpty);
    expect(source.lyricsLoading, isFalse);
    expect(
      requests.where((u) => u.path.endsWith('/search/track')),
      isNotEmpty,
    );
  });

  testWidgets('DLNA 音频投屏：曲库搜到的封面优先于 DIDL 自带封面；搜不到才退回自带封面', (tester) async {
    final api = _mockApi(
      byQuery: {
        '晴天 周杰伦': [_track('t1', '晴天', '周杰伦', '叶惠美', 269)],
      },
      lyrics: {'t1': '[00:00.00]第一句'},
      requests: [],
    );
    api.token = 'tok123';
    final cast = DlnaCast(acceptInvalidCertificates: false);
    addTearDown(() async {
      await cast.dispose();
      api.close();
    });
    cast.now.value = DlnaCastInfo(
      uri: Uri.parse('http://192.168.1.9/music/song.mp3'),
      title: '晴天',
      artist: '周杰伦',
      album: '叶惠美',
      duration: const Duration(minutes: 4, seconds: 29),
      isAudio: true,
      artwork: 'http://192.168.1.2/art.jpg',
    );
    final source = DlnaCastStageSource(cast: cast, api: api);
    addTearDown(source.dispose);
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pump(const Duration(milliseconds: 50));
    final track = source.track!;
    expect(track.coverUrl, contains('/api/v1/static/cover'));
    expect(track.coverHeaders?['Cookie'], 'music-token=tok123');

    // 曲库完全不命中（搜不到歌）时退回 DIDL 自带封面，且不带飞牛 Cookie。
    final emptyApi = _mockApi(byQuery: const {}, lyrics: const {}, requests: []);
    emptyApi.token = 'tok123';
    addTearDown(emptyApi.close);
    final cast2 = DlnaCast(acceptInvalidCertificates: false);
    addTearDown(cast2.dispose);
    cast2.now.value = DlnaCastInfo(
      uri: Uri.parse('http://192.168.1.9/music/other.mp3'),
      title: '完全搜不到的歌',
      artist: '没人',
      isAudio: true,
      artwork: 'http://192.168.1.2/art.jpg',
    );
    final source2 = DlnaCastStageSource(cast: cast2, api: emptyApi);
    addTearDown(source2.dispose);
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pump(const Duration(milliseconds: 50));
    final track2 = source2.track!;
    expect(track2.coverUrl, 'http://192.168.1.2/art.jpg');
    expect(track2.coverHeaders, isNull);
  });
}
