/// 小米妙播音频投屏：数据源映射 + 用探索版播放页展示（不再另画投屏页）。
library;

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:zerk_play/l10n/l10n.dart';
import 'package:zerk_play/playback/dlna/cast_lyrics.dart';
import 'package:zerk_play/playback/miplay/miplay_stage_source.dart';
import 'package:zerk_play/services/fnmusic/fn_music_api.dart';
import 'package:zerk_play/services/miplay/miplay_metadata.dart';
import 'package:zerk_play/services/miplay/miplay_service.dart';
import 'package:zerk_play/services/miplay/miplay_session.dart';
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

TextStyle _lyricStyle(WidgetTester tester, String text) {
  final rich = tester.widget<AnimatedDefaultTextStyle>(
    find.ancestor(of: find.text(text), matching: find.byType(AnimatedDefaultTextStyle)).first,
  );
  return rich.style;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('内嵌歌词：带时间轴按行解析，纯文本整段保留，空串为 null', () {
    final timed = castLyricsFromInline('[00:01.00]第一句\n[00:12.50]第二句');
    expect(timed, isNotNull);
    expect(timed!.lines.length, 2);
    expect(timed.lines[0].text, '第一句');
    expect(timed.lines[1].time, const Duration(milliseconds: 12500));
    expect(timed.plain, '');

    final plain = castLyricsFromInline('没有时间轴的歌词\n第二行');
    expect(plain, isNotNull);
    expect(plain!.lines, isEmpty);
    expect(plain.plain, '没有时间轴的歌词\n第二行');

    expect(castLyricsFromInline('   '), isNull);
  });

  test('会话字段解析兼容数字与字符串', () {
    expect(jsonInt(120), 120);
    expect(jsonInt(' 120 '), 120);
    expect(jsonInt(null), isNull);
    expect(jsonText('  网易云音乐 '), '网易云音乐');
    expect(jsonText(42), '');
  });

  test('识别歌手字段被歌词占用', () {
    const lrc = '[00:00.00]故事的小黄花\n[00:05.50]从出生那年就飘着';
    expect(looksLikeLyrics('周杰伦'), isFalse);
    expect(looksLikeLyrics('故事的小黄花'), isFalse);
    expect(looksLikeLyrics('[00:01.00]故事的小黄花'), isTrue);
    expect(looksLikeLyrics('[ti:晴天]'), isTrue);
    expect(looksLikeLyrics('周杰伦 / 费玉清'), isFalse);
    expect(looksLikeLyrics('故事的小黄花\n从出生那年就飘着'), isTrue);
    expect(artistIsLyrics('从出生那年就飘着', lrc), isTrue);
    expect(artistIsLyrics('周杰伦', lrc), isFalse);
    expect(cleanArtist('从出生那年就飘着', lrc), '');
    expect(cleanArtist(' 周杰伦 ', lrc), '周杰伦');
  });

  test('同一首歌歌手字段变成歌词时清空/忽略，换歌重新接受歌手', () {
    final service = MiplayService();
    addTearDown(service.dispose);
    const lrc = '[00:00.00]故事的小黄花\n[00:05.50]从出生那年就飘着';

    service.handleEvent({
      'event': 'media_info',
      'title': '晴天',
      'artist': '周杰伦',
      'album': '叶惠美',
      'lyrics': lrc,
      'duration_ms': 269000,
      'playing': false,
    });
    expect(service.session.value?.artist, '周杰伦');

    // 同一首歌，歌手字段变成歌词行：保留已验证的歌手，不覆盖成歌词。
    service.handleEvent({
      'event': 'media_info',
      'title': '晴天',
      'artist': '从出生那年就飘着',
      'album': '叶惠美',
      'lyrics': lrc,
    });
    expect(service.session.value?.artist, '周杰伦');
    expect(service.session.value?.title, '晴天');

    // 换首歌恢复正常元数据。
    service.handleEvent({
      'event': 'media_info',
      'title': '夜曲',
      'artist': '周杰伦',
      'album': '十一月的萧邦',
    });
    expect(service.session.value?.title, '夜曲');
    expect(service.session.value?.artist, '周杰伦');

    // 没有内嵌歌词时：首次收到歌词行、下一行又变，就要判定歌手字段不可信，
    // 清空歌手并忽略后续变化，直到真正换歌。
    final plain = MiplayService();
    addTearDown(plain.dispose);
    plain.handleEvent({'event': 'media_info', 'title': '晴天', 'artist': '周杰伦', 'album': '叶惠美'});
    plain.handleEvent({'event': 'media_info', 'title': '晴天', 'artist': '故事的小黄花', 'album': '叶惠美'});
    expect(plain.session.value?.artist, '');
    plain.handleEvent({'event': 'media_info', 'title': '晴天', 'artist': '从出生那年就飘着', 'album': '叶惠美'});
    expect(plain.session.value?.artist, '');
    plain.handleEvent({'event': 'media_info', 'title': '夜曲', 'artist': '周杰伦', 'album': '十一月的萧邦'});
    expect(plain.session.value?.artist, '周杰伦');
  });

  test('曲库匹配：歌手是歌词时仍按歌名找回封面与曲库歌手', () async {
    final api = _mockApi(
      byQuery: {
        '晴天': [_track('t1', '晴天', '周杰伦', '叶惠美', 269)],
      },
      lyrics: {'t1': '[00:00.00]第一句\n[00:05.00]第二句'},
      requests: [],
    );
    final service = MiplayService();
    addTearDown(service.dispose);
    final source = MiplayStageSource(service: service, api: api);
    addTearDown(() {
      source.dispose();
      api.close();
    });

    // 发送端把歌词塞进歌手字段（甚至不带曲库歌手），同时给了内嵌歌词。
    service.handleEvent({
      'event': 'media_info',
      'title': '晴天',
      'artist': '故事的小黄花',
      'album': '叶惠美',
      'lyrics': '[00:00.00]故事的小黄花\n[00:05.00]从出生那年就飘着',
      'duration_ms': 269000,
    });
    expect(service.session.value?.artist, '');

    // 等曲库按歌名匹配完成：歌手字段被占用时，用曲库歌手补显示、补封面。
    await Future<void>.delayed(const Duration(milliseconds: 150));
    final track = source.track!;
    expect(track.artist, '周杰伦', reason: '用曲库匹配到的歌手补显示');
    expect(track.coverUrl, contains('/api/v1/static/cover'));
    // 有内嵌歌词时歌词直接用手机推的，不去曲库拿歌词。
    expect(source.lyrics.map((l) => l.text).toList(), ['故事的小黄花', '从出生那年就飘着']);
  });

  test('曲库匹配：未带内嵌歌词且歌手变成歌词时，按歌名找回歌词与曲库歌手且不反复重搜', () async {
    final requests = <Uri>[];
    final api = _mockApi(
      byQuery: {
        '晴天': [_track('t1', '晴天', '周杰伦', '叶惠美', 269)],
      },
      lyrics: {'t1': '[00:00.00]第一句\n[00:05.00]第二句'},
      requests: requests,
    );
    final service = MiplayService();
    addTearDown(service.dispose);
    final source = MiplayStageSource(service: service, api: api);
    addTearDown(() {
      source.dispose();
      api.close();
    });

    service.handleEvent({
      'event': 'media_info',
      'title': '晴天',
      'artist': '周杰伦',
      'album': '叶惠美',
      'duration_ms': 269000,
    });
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(source.lyrics.map((l) => l.text).toList(), ['第一句', '第二句']);

    // 歌手字段变成歌词行：判定不可信，清空歌手，仍用曲库匹配结果展示。
    service.handleEvent({
      'event': 'media_info',
      'title': '晴天',
      'artist': '故事的小黄花',
      'album': '叶惠美',
      'position_ms': 1000,
    });
    expect(service.session.value?.artist, '');
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(source.track?.artist, '周杰伦');
    expect(source.lyrics.map((l) => l.text).toList(), ['第一句', '第二句']);

    // 后续歌词行继续变化，不应再触发搜索。
    final before = requests.where((u) => u.path.endsWith('/search/track')).length;
    service.handleEvent({
      'event': 'media_info',
      'title': '晴天',
      'artist': '从出生那年就飘着',
      'album': '叶惠美',
      'position_ms': 5200,
    });
    await Future<void>.delayed(const Duration(milliseconds: 130));
    final after = requests.where((u) => u.path.endsWith('/search/track')).length;
    expect(after, before);
    expect(source.track?.artist, '周杰伦');
  });

  test('妙播数据源：会话映射到曲目/进度/能力开关', () {
    final service = MiplayService();
    addTearDown(service.dispose);
    final source = MiplayStageSource(service: service);
    addTearDown(source.dispose);

    expect(source.track, isNull);
    expect(source.paused, isTrue);
    var notified = 0;
    source.addListener(() => notified++);

    service.session.value = const MiplaySession(
      title: '晴天',
      artist: '周杰伦',
      album: '叶惠美',
      artwork: 'http://192.168.1.2/cover.jpg',
      trackId: 't1',
      durationMs: 269000,
      positionMs: 1000,
      volume: 40,
      playing: true,
      sessionActive: true,
    );
    expect(notified, greaterThan(0));
    expect(source.track?.title, '晴天');
    expect(source.track?.artist, '周杰伦');
    expect(source.track?.album, '叶惠美');
    expect(source.track?.coverUrl, 'http://192.168.1.2/cover.jpg');
    expect(source.track?.coverThumbUrl, 'http://192.168.1.2/cover.jpg');
    expect(source.position, const Duration(milliseconds: 1000));
    expect(source.duration, const Duration(milliseconds: 269000));
    expect(source.paused, isFalse);
    expect(source.hasPrev && source.hasNext && source.canSeek, isTrue);
    expect(source.canFavorite, isFalse);
    expect(source.canRepeat, isFalse);
    expect(source.canQueue, isFalse);
    expect(source.canRestart, isFalse);
    expect(source.canVolume, isTrue);
    expect(source.volume, closeTo(0.4, 1e-9));
    expect(source.muted, isFalse);

    // 进度时钟跟着会话位置走（悬浮条/歌词靠它同步）。
    Duration? last;
    source.progressListenable.addListener(() => last = source.progressListenable.value);
    service.session.value = service.session.value!.copyWith(positionMs: 12500);
    expect(last, const Duration(milliseconds: 12500));
    expect(source.position, const Duration(milliseconds: 12500));

    // 调音量：发控制指令，并立刻把会话里的音量同步成新值（滑块不回弹）。
    source.setVolume(0.8);
    expect(service.session.value!.volume, 80);
    expect(source.volume, closeTo(0.8, 1e-9));

    service.session.value = service.session.value!.copyWith(playing: false);
    expect(source.paused, isTrue);

    service.session.value = null;
    expect(source.track, isNull);
    expect(source.position, Duration.zero);
  });

  testWidgets('妙播音频直接用探索版播放页：经典版式显示歌名/歌手/内嵌歌词，投屏没有的按钮不渲染', (tester) async {
    final service = MiplayService();
    addTearDown(service.dispose);
    service.session.value = const MiplaySession(
      title: '晴天',
      artist: '周杰伦',
      album: '叶惠美',
      trackId: 't1',
      durationMs: 269000,
      positionMs: 65000,
      lyrics: '[00:00.00]故事的小黄花\n[01:05.00]从出生那年就飘着',
      playing: true,
      sessionActive: true,
    );
    final source = MiplayStageSource(service: service);
    await _pump(
      tester,
      FnMusicPlayerPage(effects: true, source: source, disposeSource: true),
    );

    // 没有历史播放样式 → 默认经典两列版式（不是视频投屏那种卡片，也没有动态舞台）。
    expect(find.byType(FnMusicPlayerPage), findsOneWidget);
    expect(find.byType(MusicEffectSwitcher), findsOneWidget);
    expect(find.byType(MusicEffectStage), findsNothing);
    expect(find.byType(MusicFlowLyrics), findsNothing);
    expect(find.text('晴天'), findsOneWidget);
    expect(find.text('周杰伦'), findsOneWidget);
    expect(find.text('故事的小黄花'), findsOneWidget);
    expect(find.text('从出生那年就飘着'), findsOneWidget);
    // 进度 65s → 第二句高亮（30 号白字），第一句 24 号半透明。
    expect(_lyricStyle(tester, '从出生那年就飘着').fontSize, 30);
    expect(_lyricStyle(tester, '故事的小黄花').fontSize, 24);

    // 妙播没有收藏 / 重播 / 循环 / 队列 → 不渲染这些钮；音量能回推手机，保留音量钮。
    expect(find.byIcon(Icons.favorite_border_rounded), findsNothing);
    expect(find.byIcon(Icons.replay_rounded), findsNothing);
    expect(find.byIcon(Icons.queue_music_rounded), findsNothing);
    expect(find.byIcon(Icons.volume_up_rounded), findsOneWidget);

    // 切到动态效果：粒子舞台 + 流光歌词 + 首页同款悬浮条（带音量、无收藏/队列）。
    await tester.tap(find.text('星河'));
    await tester.pumpAndSettle();
    expect(tester.widget<MusicEffectStage>(find.byType(MusicEffectStage)).effect, MusicStageEffect.starRiver);
    final flow = tester.widget<MusicFlowLyrics>(find.byType(MusicFlowLyrics));
    expect(flow.lines.map((l) => l.text).toList(), ['故事的小黄花', '从出生那年就飘着']);
    expect(find.byType(MusicNowPlayingBar), findsOneWidget);
    expect(
      find.descendant(of: find.byType(MusicNowPlayingBar), matching: find.byIcon(Icons.favorite_border_rounded)),
      findsNothing,
    );
    expect(
      find.descendant(of: find.byType(MusicNowPlayingBar), matching: find.byIcon(Icons.queue_music_rounded)),
      findsNothing,
    );
    expect(
      find.descendant(of: find.byType(MusicNowPlayingBar), matching: find.byIcon(Icons.volume_up_rounded)),
      findsOneWidget,
      reason: '妙播支持回推音量，悬浮条保留音量钮',
    );
    await _drain(tester);
  });

  testWidgets('妙播无内嵌歌词时显示整段纯文本歌词', (tester) async {
    final service = MiplayService();
    addTearDown(service.dispose);
    service.session.value = const MiplaySession(
      title: '夜曲',
      artist: '周杰伦',
      lyrics: '一群嗜血的蚂蚁\n被腐肉所吸引',
      playing: false,
    );
    final source = MiplayStageSource(service: service);
    await _pump(
      tester,
      FnMusicPlayerPage(effects: true, source: source, disposeSource: true),
    );

    expect(find.text('夜曲'), findsOneWidget);
    expect(find.text('周杰伦'), findsOneWidget);
    expect(find.text('一群嗜血的蚂蚁\n被腐肉所吸引'), findsOneWidget);
    await _drain(tester);
  });

  testWidgets('妙播内嵌歌词时仍按元数据匹配、补上飞牛封面并带 Cookie 头', (tester) async {
    final requests = <Uri>[];
    final api = _mockApi(
      byQuery: {
        '晴天 周杰伦': [_track('t1', '晴天', '周杰伦', '叶惠美', 269)],
      },
      lyrics: {'t1': '[00:00.00]库里的歌词'},
      requests: requests,
    );
    api.token = 'tok456';
    final service = MiplayService();
    addTearDown(service.dispose);
    service.session.value = const MiplaySession(
      title: '晴天',
      artist: '周杰伦',
      album: '叶惠美',
      lyrics: '[00:00.00]手机内嵌歌词',
      durationMs: 269000,
      playing: true,
    );
    final source = MiplayStageSource(service: service, api: api);
    addTearDown(() {
      source.dispose();
      api.close();
    });
    await _pump(tester, const SizedBox.shrink());

    // 等匹配封面的异步请求完成。
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump(const Duration(milliseconds: 100));

    // 歌词保留手机内嵌的那份。
    expect(source.lyrics.single.text, '手机内嵌歌词');
    final track = source.track!;
    expect(track.coverUrl, contains('/api/v1/static/cover'));
    expect(track.coverUrl, contains('size=1600'));
    expect(track.coverHeaders?['Cookie'], 'music-token=tok456');
    expect(requests.any((u) => u.path.endsWith('/search/track')), isTrue);
    await _drain(tester);
  });

  testWidgets('妙播曲库搜到的封面优先于手机 artwork；搜不到才退回 artwork 且不带飞牛 Cookie 头', (tester) async {
    final requests = <Uri>[];
    final api = _mockApi(
      byQuery: {
        '晴天 周杰伦': [_track('t1', '晴天', '周杰伦', '叶惠美', 269)],
      },
      lyrics: {'t1': ''},
      requests: requests,
    );
    api.token = 'tok456';
    final service = MiplayService();
    addTearDown(service.dispose);
    service.session.value = const MiplaySession(
      title: '晴天',
      artist: '周杰伦',
      artwork: 'http://192.168.1.5/cover.jpg',
      lyrics: '[00:00.00]手机内嵌歌词',
      playing: true,
    );
    final source = MiplayStageSource(service: service, api: api);
    addTearDown(() {
      source.dispose();
      api.close();
    });
    await _pump(tester, const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump(const Duration(milliseconds: 100));
    final track = source.track!;
    expect(track.coverUrl, contains('/api/v1/static/cover'));
    expect(track.coverHeaders?['Cookie'], 'music-token=tok456');

    final emptyApi = _mockApi(byQuery: const {}, lyrics: const {}, requests: []);
    emptyApi.token = 'tok456';
    addTearDown(emptyApi.close);
    final service2 = MiplayService();
    addTearDown(service2.dispose);
    service2.session.value = const MiplaySession(
      title: '完全搜不到的歌',
      artist: '没人',
      artwork: 'http://192.168.1.5/cover.jpg',
      lyrics: '[00:00.00]手机内嵌歌词',
      playing: true,
    );
    final source2 = MiplayStageSource(service: service2, api: emptyApi);
    addTearDown(source2.dispose);
    await _pump(tester, const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump(const Duration(milliseconds: 100));
    final track2 = source2.track!;
    expect(track2.coverUrl, 'http://192.168.1.5/cover.jpg');
    expect(track2.coverHeaders, isNull);
    await _drain(tester);
  });
}
