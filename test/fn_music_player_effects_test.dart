/// 飞牛音乐播放页「探索版：经典舞台 + 动效切换」的回归测试：
/// - 左侧效果列表：七项效果（经典 / 专辑封面 / 星河 / 滚筒 / 星球 / 唱片 / 音域回响），
///   默认选中「经典」——就是原来的两列播放页（封面列 + 歌词 + 进度控制）；
/// - 选中动态背景效果后不再显示经典播放页：换成粒子舞台（MusicEffectStage）+
///   独立流光歌词（MusicFlowLyrics）+ 经典首页同款悬浮控制条
///   （MusicNowPlayingBar），切回「经典」恢复原版式；
/// - 选中态样式：选中项白字放大（21）、未选中项缩小且半透明（16）；
/// - 点击/↑↓ 能在七项之间循环切换；切歌时舞台封面跟着当前歌曲走；
/// - 探索版记住上次选中的效果（AppSettings.musicStageEffect），下次打开默认沿用；
/// - 经典版播放页（effects=false）与首页页签分流不受影响。
library;

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:zerk_play/app/app_services.dart';
import 'package:zerk_play/l10n/l10n.dart';
import 'package:zerk_play/playback/music/music_player.dart';
import 'package:zerk_play/services/fnmusic/fn_music_api.dart';
import 'package:zerk_play/ui/pages/fn_music/fn_music_home_page.dart';
import 'package:zerk_play/ui/pages/fn_music/fn_music_player_page.dart';
import 'package:zerk_play/ui/pages/fn_music/music_effect_stage.dart';
import 'package:zerk_play/ui/pages/fn_music/music_effect_switcher.dart';
import 'package:zerk_play/ui/pages/fn_music/music_flow_lyrics.dart';
import 'package:zerk_play/ui/pages/fn_music/music_now_playing_bar.dart';
import 'package:zerk_play/ui/widgets/hero_ambience.dart';

const _lrc = '[00:00.00]第一句歌词\n[00:05.00]正在唱的这句\n[00:10.00]下一句';

http.Response _ok([Object? data]) => http.Response.bytes(
      utf8.encode(jsonEncode({'code': 0, 'msg': '', 'data': data})),
      200,
      headers: {'content-type': 'application/json; charset=utf-8'},
    );

class _Backend {
  _Backend(this.lrc);

  String lrc;

  FnMusicApi build() {
    final client = MockClient((request) async {
      if (request.url.path.endsWith('/api/v1/lyric/list')) {
        return _ok({
          'list': [
            {'content': lrc},
          ],
        });
      }
      return _ok({'list': [], 'total': 0});
    });
    return FnMusicApi(baseUrl: 'http://music.test:5666', client: client);
  }
}

late AppServices _currentServices;

Future<AppServices> _services(_Backend backend) async {
  final services = await AppServices.create();
  services.debugAttachMusic(backend.build());
  _currentServices = services;
  return services;
}

Future<void> _pumpApp(WidgetTester tester, AppServices services, Widget home) async {
  tester.view.physicalSize = const Size(2560, 1920);
  tester.view.devicePixelRatio = 2.0;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    // 和正式 app 一样把 AppServicesScope 挂在 MaterialApp 外：播放页是推到
    // rootNavigator 上的路由，挂在 home 里的话路由看不到这个 scope。
    AppServicesScope(
      services: services,
      child: MaterialApp(
        locale: const Locale('zh'),
        supportedLocales: L10n.supportedLocales,
        localizationsDelegates: L10n.localizationsDelegates,
        home: home,
      ),
    ),
  );
}

Future<void> _drain(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pumpAndSettle();
  _currentServices.dispose();
  await tester.pump(const Duration(seconds: 1));
}

FnMusicSong _songOf(int i) => FnMusicSong(
      id: 's$i',
      title: '歌曲$i',
      artist: '歌手$i',
      artistId: 'a$i',
      album: '专辑$i',
      albumId: 'al$i',
      coverId: 'cv$i',
      duration: 200,
      favorite: false,
      codec: 'flac',
      bitrate: 900,
      sampleRate: 44100,
      bitDepth: 16,
      year: 2024,
      trackNo: i,
      discNo: 1,
      createdAt: 0,
    );

MusicStageEffect _stageEffect(WidgetTester tester) =>
    tester.widget<MusicEffectStage>(find.byType(MusicEffectStage)).effect;

TextStyle _effectStyle(WidgetTester tester, String label) {
  final rich = tester.widget<AnimatedDefaultTextStyle>(
    find.ancestor(of: find.text(label), matching: find.byType(AnimatedDefaultTextStyle)).first,
  );
  return rich.style;
}

/// 经典播放页的封面列（正方形封面）；动态效果模式下整列不渲染。
Finder get _classicCover => find.byType(AspectRatio);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // 每个用例前重置本地设置：上一个用例选的效果不能漏给下一个用例恢复。
  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  tearDown(() async {
    await MusicPlayer.instance.clear();
    MusicPlayer.instance.debugPinPosition(Duration.zero);
  });

  testWidgets('探索版左侧效果列表：七项效果、默认经典=原两列播放页，左距让出列表', (tester) async {
    final backend = _Backend(_lrc);
    final services = await _services(backend);
    MusicPlayer.instance.debugSeedQueue([_songOf(1)], api: services.music);
    await _pumpApp(tester, services, const FnMusicPlayerPage(effects: true));
    await tester.pumpAndSettle();

    // 七项效果名都在左侧列表里，各出现一次。
    expect(find.byType(MusicEffectSwitcher), findsOneWidget);
    for (final label in ['经典', '专辑封面', '星河', '滚筒', '星球', '唱片', '音域回响']) {
      expect(find.text(label), findsOneWidget, reason: '效果列表缺少「$label」');
    }

    // 默认选中「经典」：白字放大 21；未选中 16 且半透明。
    expect(_effectStyle(tester, '经典').fontSize, 21);
    expect(_effectStyle(tester, '经典').color, Colors.white);
    expect(_effectStyle(tester, '专辑封面').fontSize, 16);
    expect(_effectStyle(tester, '专辑封面').color!.a, lessThan(0.6));

    // 经典模式仍是原来的两列播放页：封面模糊背景 + 封面列 + 滚动歌词。
    expect(find.byType(MusicEffectStage), findsNothing);
    expect(find.byType(MusicFlowLyrics), findsNothing);
    expect(find.byType(MusicNowPlayingBar), findsNothing);
    expect(find.byType(HeroAmbience), findsOneWidget);
    expect(_classicCover, findsOneWidget);
    expect(find.text('正在唱的这句'), findsOneWidget);

    // 左侧列表不压住封面列；封面列相对无列表时（72）右移让出列表宽度。
    final switcherRect = tester.getRect(find.byType(MusicEffectSwitcher));
    final coverRect = tester.getRect(_classicCover.first);
    expect(switcherRect.right, lessThanOrEqualTo(coverRect.left), reason: '左侧效果列表不能压住封面列');
    expect(coverRect.left, greaterThanOrEqualTo(196), reason: '探索版经典页左侧要留出效果列表的位置');
    await _drain(tester);
  });

  testWidgets('选中动态效果：经典播放页消失，换成粒子舞台 + 流光歌词 + 首页悬浮条，可循环切换', (tester) async {
    final backend = _Backend(_lrc);
    final services = await _services(backend);
    MusicPlayer.instance.debugSeedQueue([_songOf(1)], api: services.music);
    await _pumpApp(tester, services, const FnMusicPlayerPage(effects: true));
    await tester.pumpAndSettle();

    // 点「专辑封面」：进入动态效果模式。
    await tester.tap(find.text('专辑封面'));
    await tester.pumpAndSettle();
    expect(_stageEffect(tester), MusicStageEffect.cover);
    expect(_effectStyle(tester, '专辑封面').fontSize, 21);
    expect(_effectStyle(tester, '经典').fontSize, 16);
    // 不再显示经典播放页：没有封面模糊背景、没有封面列/滚动歌词，改渲染舞台。
    expect(find.byType(MusicEffectStage), findsOneWidget);
    expect(find.byType(HeroAmbience), findsNothing);
    expect(_classicCover, findsNothing, reason: '动态效果下不显示经典封面列');
    expect(find.text('正在唱的这句'), findsNothing, reason: '动态效果下不显示经典的滚动歌词列表');
    // 独立的流光歌词层：拿到当前曲的歌词。
    final flow = tester.widget<MusicFlowLyrics>(find.byType(MusicFlowLyrics));
    expect(flow.lines.map((l) => l.text).toList(), ['第一句歌词', '正在唱的这句', '下一句']);
    // 经典首页同款悬浮控制条：贴底居中、宽度不超过 1180。
    final barRect = tester.getRect(find.byType(MusicNowPlayingBar));
    expect(barRect.bottom, lessThanOrEqualTo(960 - 18 + 0.5), reason: '悬浮条贴底 18 留边');
    expect(barRect.width, lessThanOrEqualTo(1180.5));
    expect(barRect.center.dx, moreOrLessEquals(640, epsilon: 1), reason: '悬浮条水平居中');
    expect(find.byIcon(Icons.queue_music_rounded), findsOneWidget, reason: '悬浮条带队列按钮');

    // 依次点其余动态预设。
    for (final entry in {
      '星河': MusicStageEffect.starRiver,
      '滚筒': MusicStageEffect.tunnel,
      '星球': MusicStageEffect.planet,
      '唱片': MusicStageEffect.vinyl,
      '音域回响': MusicStageEffect.soundField,
    }.entries) {
      await tester.tap(find.text(entry.key));
      await tester.pumpAndSettle();
      expect(_stageEffect(tester), entry.value, reason: '点「${entry.key}」应切到 ${entry.value.name}');
      expect(find.byType(MusicFlowLyrics), findsOneWidget);
      expect(find.byType(MusicNowPlayingBar), findsOneWidget);
      expect(_classicCover, findsNothing);
    }

    // 点击后焦点留在左侧列表：↓ 从「音域回响」绕回「经典」，恢复经典播放页。
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    expect(_effectStyle(tester, '经典').fontSize, 21);
    expect(find.byType(MusicEffectStage), findsNothing);
    expect(find.byType(MusicFlowLyrics), findsNothing);
    expect(find.byType(MusicNowPlayingBar), findsNothing);
    expect(find.byType(HeroAmbience), findsOneWidget);
    expect(_classicCover, findsOneWidget);
    expect(find.text('正在唱的这句'), findsOneWidget);

    // 焦点仍在列表：↑ 从「经典」绕回「音域回响」（六项动态效果里的最后一项）。
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pumpAndSettle();
    expect(_stageEffect(tester), MusicStageEffect.soundField);
    expect(find.byType(MusicFlowLyrics), findsOneWidget);
    expect(_classicCover, findsNothing);
    await _drain(tester);
  });

  testWidgets('动态效果下悬浮条可操作：点收藏同步到队列', (tester) async {
    final backend = _Backend(_lrc);
    final services = await _services(backend);
    MusicPlayer.instance.debugSeedQueue([_songOf(1)], api: services.music);
    await _pumpApp(tester, services, const FnMusicPlayerPage(effects: true));
    await tester.pumpAndSettle();

    await tester.tap(find.text('星河'));
    await tester.pumpAndSettle();
    expect(find.byType(MusicNowPlayingBar), findsOneWidget);

    final fav = find.descendant(
      of: find.byType(MusicNowPlayingBar),
      matching: find.byIcon(Icons.favorite_border_rounded),
    );
    expect(fav, findsOneWidget);
    await tester.tap(fav);
    await tester.pumpAndSettle();
    expect(MusicPlayer.instance.current?.favorite, isTrue, reason: '悬浮条收藏应同步到当前曲');
    await _drain(tester);
  });

  testWidgets('动态效果舞台：切歌换封面时 coverUrl 跟着当前歌曲走', (tester) async {
    final backend = _Backend(_lrc);
    final services = await _services(backend);
    final api = services.music!;
    MusicPlayer.instance.debugSeedQueue([_songOf(1), _songOf(2)], api: api);
    await _pumpApp(tester, services, const FnMusicPlayerPage(effects: true));
    await tester.pumpAndSettle();

    await tester.tap(find.text('专辑封面'));
    await tester.pumpAndSettle();
    final first = tester.widget<MusicEffectStage>(find.byType(MusicEffectStage)).coverUrl;
    expect(first, contains('coverId=cv1'));

    // 模拟切到第 2 首（队列换索引，进度归零）。
    MusicPlayer.instance.debugSeedQueue([_songOf(1), _songOf(2)], index: 1, api: api);
    MusicPlayer.instance.debugPinPosition(Duration.zero);
    await tester.pumpAndSettle();

    final second = tester.widget<MusicEffectStage>(find.byType(MusicEffectStage)).coverUrl;
    expect(second, contains('coverId=cv2'));
    expect(second, isNot(first));
    await _drain(tester);
  });

  testWidgets('经典版播放页不受影响：默认仍是封面模糊背景，无动效舞台/效果列表，版式左距 72', (tester) async {
    final backend = _Backend(_lrc);
    final services = await _services(backend);
    MusicPlayer.instance.debugSeedQueue([_songOf(1)], api: services.music);
    await _pumpApp(tester, services, const FnMusicPlayerPage());
    await tester.pumpAndSettle();

    expect(tester.widget<FnMusicPlayerPage>(find.byType(FnMusicPlayerPage)).effects, isFalse);
    expect(find.byType(MusicEffectStage), findsNothing, reason: '经典版不应渲染动态舞台');
    expect(find.byType(MusicFlowLyrics), findsNothing);
    expect(find.byType(MusicNowPlayingBar), findsNothing);
    expect(find.byType(MusicEffectSwitcher), findsNothing, reason: '经典版没有左侧效果列表');
    expect(find.byType(HeroAmbience), findsOneWidget, reason: '经典版背景仍是封面模糊 HeroAmbience');
    expect(_classicCover, findsOneWidget);
    // 逻辑窗口 1280×960：经典版左右各 72 的 padding，封面列贴 72 起。
    expect(tester.getRect(_classicCover.first).left, moreOrLessEquals(72));
    expect(find.text('专辑封面'), findsNothing);
    await _drain(tester);
  });

  testWidgets('探索版记住上次所选效果：切换即写入设置，再次打开默认恢复该效果', (tester) async {
    final backend = _Backend(_lrc);
    final first = await _services(backend);
    MusicPlayer.instance.debugSeedQueue([_songOf(1)], api: first.music);
    await _pumpApp(tester, first, const FnMusicPlayerPage(effects: true));
    await tester.pumpAndSettle();

    // 选「音域回响」：不仅切舞台，还要写进本地设置。
    await tester.tap(find.text('音域回响'));
    await tester.pumpAndSettle();
    expect(_stageEffect(tester), MusicStageEffect.soundField);
    expect(first.settings.musicStageEffect, 'soundField');
    final prefs = await SharedPreferences.getInstance();
    expect(jsonDecode(prefs.getString('app.settings.v2')!)['musicStageEffect'], 'soundField',
        reason: '效果选择要落盘，下次启动还能恢复');
    await _drain(tester);

    // 下次打开探索版播放页：默认停在「音域回响」，直接渲染动态舞台。
    final second = await _services(backend);
    MusicPlayer.instance.debugSeedQueue([_songOf(1)], api: second.music);
    await _pumpApp(tester, second, const FnMusicPlayerPage(effects: true));
    await tester.pumpAndSettle();
    expect(find.byType(MusicEffectSwitcher), findsOneWidget);
    expect(_stageEffect(tester), MusicStageEffect.soundField);
    expect(_effectStyle(tester, '音域回响').fontSize, 21, reason: '恢复的效果应是选中态');
    expect(_effectStyle(tester, '经典').fontSize, 16);
    expect(_classicCover, findsNothing, reason: '恢复了动态效果就不显示经典封面列');
    expect(find.byType(MusicFlowLyrics), findsOneWidget);
    expect(find.byType(MusicNowPlayingBar), findsOneWidget);
    await _drain(tester);
  });

  testWidgets('探索版切回经典也记住；未知取值回退经典；经典版播放页不读不写效果设置', (tester) async {
    final backend = _Backend(_lrc);
    final services = await _services(backend);
    await services.updateSettings(services.settings.copyWith(musicStageEffect: 'soundField'));
    MusicPlayer.instance.debugSeedQueue([_songOf(1)], api: services.music);
    await _pumpApp(tester, services, const FnMusicPlayerPage(effects: true));
    await tester.pumpAndSettle();
    expect(_stageEffect(tester), MusicStageEffect.soundField, reason: '进页面即恢复上次的动态效果');

    // 切回「经典」：恢复两列播放页，并把 classic 写回设置。
    await tester.tap(find.text('经典'));
    await tester.pumpAndSettle();
    expect(find.byType(MusicEffectStage), findsNothing);
    expect(find.byType(HeroAmbience), findsOneWidget);
    expect(_classicCover, findsOneWidget);
    expect(services.settings.musicStageEffect, 'classic');
    await _drain(tester);

    // 设置里存了无法识别的值：回退到经典，不崩也不空白。
    final bad = await _services(backend);
    await bad.updateSettings(bad.settings.copyWith(musicStageEffect: 'not-an-effect'));
    MusicPlayer.instance.debugSeedQueue([_songOf(1)], api: bad.music);
    await _pumpApp(tester, bad, const FnMusicPlayerPage(effects: true));
    await tester.pumpAndSettle();
    expect(_effectStyle(tester, '经典').fontSize, 21);
    expect(find.byType(MusicEffectStage), findsNothing);
    expect(_classicCover, findsOneWidget);
    await _drain(tester);

    // 经典版播放页（effects=false）：既不会恢复动态效果，也不会改写这个设置。
    final classic = await _services(backend);
    await classic.updateSettings(classic.settings.copyWith(musicStageEffect: 'soundField'));
    MusicPlayer.instance.debugSeedQueue([_songOf(1)], api: classic.music);
    await _pumpApp(tester, classic, const FnMusicPlayerPage());
    await tester.pumpAndSettle();
    expect(find.byType(MusicEffectStage), findsNothing);
    expect(find.byType(HeroAmbience), findsOneWidget);
    expect(_classicCover, findsOneWidget);
    expect(classic.settings.musicStageEffect, 'soundField', reason: '经典版不写效果设置');
    await _drain(tester);
  });

  testWidgets('首页按页签进不同播放页：探索页签→探索播放页（默认经典+效果列表），经典页签→原播放页', (tester) async {
    final backend = _Backend(_lrc);
    final services = await _services(backend);
    MusicPlayer.instance.debugSeedQueue([_songOf(1)], api: services.music);
    await _pumpApp(tester, services, const FnMusicHomePage());
    await tester.pumpAndSettle();

    Finder barCover() => find.byWidgetPredicate(
          (w) => w is Focus && w.focusNode?.debugLabel == 'fnmusic-bar-cover',
        );

    // 经典页签：点悬浮条封面进的是原来的播放页。
    await tester.tap(barCover());
    await tester.pumpAndSettle();
    expect(find.byType(FnMusicPlayerPage), findsOneWidget);
    expect(tester.widget<FnMusicPlayerPage>(find.byType(FnMusicPlayerPage)).effects, isFalse);
    expect(find.byType(MusicEffectStage), findsNothing);
    expect(find.byType(MusicEffectSwitcher), findsNothing);
    expect(find.byType(HeroAmbience), findsOneWidget);
    Navigator.of(tester.element(find.byType(FnMusicPlayerPage))).pop();
    await tester.pumpAndSettle();

    // 切到探索页签后再点悬浮条封面：进探索版播放页——默认经典舞台 + 左侧列表。
    await tester.tap(find.byKey(const ValueKey('fnmusic-tab-explore')));
    await tester.pumpAndSettle();
    await tester.pumpAndSettle();
    await tester.tap(barCover());
    await tester.pumpAndSettle();
    expect(find.byType(FnMusicPlayerPage), findsOneWidget);
    expect(tester.widget<FnMusicPlayerPage>(find.byType(FnMusicPlayerPage)).effects, isTrue);
    expect(find.byType(MusicEffectSwitcher), findsOneWidget);
    expect(find.text('经典'), findsOneWidget);
    expect(find.text('星河'), findsOneWidget);
    expect(find.byType(MusicEffectStage), findsNothing, reason: '探索版默认是经典舞台');
    expect(_classicCover, findsOneWidget);

    // 选「星河」后换成动态舞台 + 流光歌词 + 悬浮条。
    await tester.tap(find.text('星河'));
    await tester.pumpAndSettle();
    expect(find.byType(MusicEffectStage), findsOneWidget);
    expect(_stageEffect(tester), MusicStageEffect.starRiver);
    expect(find.byType(MusicFlowLyrics), findsOneWidget);
    expect(find.byType(MusicNowPlayingBar), findsOneWidget);
    await _drain(tester);
  });
}
