/// 小米妙播音频投屏：数据源映射 + 用探索版播放页展示（不再另画投屏页）。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zerk_play/l10n/l10n.dart';
import 'package:zerk_play/playback/dlna/cast_lyrics.dart';
import 'package:zerk_play/playback/miplay/miplay_stage_source.dart';
import 'package:zerk_play/services/miplay/miplay_service.dart';
import 'package:zerk_play/services/miplay/miplay_session.dart';
import 'package:zerk_play/ui/pages/fn_music/fn_music_player_page.dart';
import 'package:zerk_play/ui/pages/fn_music/music_effect_stage.dart';
import 'package:zerk_play/ui/pages/fn_music/music_effect_switcher.dart';
import 'package:zerk_play/ui/pages/fn_music/music_flow_lyrics.dart';
import 'package:zerk_play/ui/pages/fn_music/music_now_playing_bar.dart';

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
}
