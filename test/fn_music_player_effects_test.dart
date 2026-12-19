/// 飞牛音乐播放页「动效舞台 + 左侧效果切换」的回归测试：
/// - 左侧效果列表：三项效果文案都在、默认选中「粒子专辑」，点击/↑↓ 能切换；
/// - 选中态样式：选中项白字放大（21）、未选中项缩小且半透明（16）；
/// - 舞台跟着选中项走：流彩极光用流动色团（MusicPaperBackground），粒子专辑/
///   音域回响在封面还没就绪时回退 HeroAmbience（不闪黑）；
/// - 切歌换封面：舞台的 coverUrl 跟着当前歌曲变。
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
import 'package:zerk_play/ui/pages/fn_music/fn_music_player_page.dart';
import 'package:zerk_play/ui/pages/fn_music/fn_music_home_page.dart';
import 'package:zerk_play/ui/pages/fn_music/music_effect_stage.dart';
import 'package:zerk_play/ui/pages/fn_music/music_effect_switcher.dart';
import 'package:zerk_play/ui/pages/fn_music/music_paper_background.dart';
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  SharedPreferences.setMockInitialValues(<String, Object>{});

  tearDown(() async {
    await MusicPlayer.instance.clear();
    MusicPlayer.instance.debugPinPosition(Duration.zero);
  });

  testWidgets('播放页左侧效果列表：三项效果、默认粒子专辑、点击与 ↑↓ 切换', (tester) async {
    final backend = _Backend(_lrc);
    final services = await _services(backend);
    MusicPlayer.instance.debugSeedQueue([_songOf(1)], api: services.music);
    await _pumpApp(tester, services, const FnMusicPlayerPage(effects: true));
    await tester.pumpAndSettle();

    // 三项效果名都在左侧列表里，各出现一次。
    expect(find.byType(MusicEffectSwitcher), findsOneWidget);
    expect(find.text('粒子专辑'), findsOneWidget);
    expect(find.text('流彩极光'), findsOneWidget);
    expect(find.text('音域回响'), findsOneWidget);

    // 默认选中粒子专辑：白字放大 21；未选中 16 且半透明。
    expect(_stageEffect(tester), MusicStageEffect.particleAlbum);
    expect(_effectStyle(tester, '粒子专辑').fontSize, 21);
    expect(_effectStyle(tester, '粒子专辑').color, Colors.white);
    expect(_effectStyle(tester, '流彩极光').fontSize, 16);
    expect(_effectStyle(tester, '流彩极光').color!.a, lessThan(0.6));

    // 列表在窗口左侧、内容区（封面）左边不让它压住：切换器右缘 ≤ 封面左缘。
    final switcherRect = tester.getRect(find.byType(MusicEffectSwitcher));
    final coverRect = tester.getRect(find.byType(AspectRatio).first);
    expect(switcherRect.right, lessThanOrEqualTo(coverRect.left), reason: '左侧效果列表不能压住封面列');

    // 点「流彩极光」：舞台切到 aurora，用流动色团背景；选中样式跟着走。
    await tester.tap(find.text('流彩极光'));
    await tester.pumpAndSettle();
    expect(_stageEffect(tester), MusicStageEffect.aurora);
    expect(_effectStyle(tester, '流彩极光').fontSize, 21);
    expect(_effectStyle(tester, '粒子专辑').fontSize, 16);
    expect(
      find.descendant(of: find.byType(MusicEffectStage), matching: find.byType(MusicPaperBackground)),
      findsOneWidget,
      reason: '流彩极光应渲染流动色团着色器背景',
    );
    // 点击后列表拿到焦点：↓ 切到下一项（音域回响），再 ↓ 回到粒子专辑，↑ 回到音域回响。
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    expect(_stageEffect(tester), MusicStageEffect.echo);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    expect(_stageEffect(tester), MusicStageEffect.particleAlbum);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pumpAndSettle();
    expect(_stageEffect(tester), MusicStageEffect.echo);

    // 粒子/回响在测试环境里封面加载不到（无网）：回退到封面模糊背景，不闪黑屏。
    expect(
      find.descendant(of: find.byType(MusicEffectStage), matching: find.byType(HeroAmbience)),
      findsOneWidget,
      reason: '着色器/封面未就绪时舞台要回退 HeroAmbience',
    );
    await _drain(tester);
  });

  testWidgets('播放页动效舞台：切歌换封面时 coverUrl 跟着当前歌曲走', (tester) async {
    final backend = _Backend(_lrc);
    final services = await _services(backend);
    final api = services.music!;
    MusicPlayer.instance.debugSeedQueue([_songOf(1), _songOf(2)], api: api);
    await _pumpApp(tester, services, const FnMusicPlayerPage(effects: true));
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
    expect(find.byType(MusicEffectStage), findsNothing, reason: '经典版不应渲染着色器动效舞台');
    expect(find.byType(MusicEffectSwitcher), findsNothing, reason: '经典版没有左侧效果列表');
    expect(find.byType(HeroAmbience), findsOneWidget, reason: '经典版背景仍是封面模糊 HeroAmbience');
    // 逻辑窗口 1280×960：经典版左右各 72 的 padding，封面列贴 72 起。
    expect(tester.getRect(find.byType(AspectRatio).first).left, moreOrLessEquals(72));
    expect(find.text('粒子专辑'), findsNothing);
    await _drain(tester);
  });

  testWidgets('首页按页签进不同播放页：探索页签→动效播放页，经典页签→原播放页', (tester) async {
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
    expect(find.byType(HeroAmbience), findsOneWidget);
    Navigator.of(tester.element(find.byType(FnMusicPlayerPage))).pop();
    await tester.pumpAndSettle();

    // 切到探索页签后再点悬浮条封面：默认进动效播放页（粒子专辑 + 左侧效果列表）。
    await tester.tap(find.byKey(const ValueKey('fnmusic-tab-explore')));
    await tester.pumpAndSettle();
    await tester.pumpAndSettle();
    await tester.tap(barCover());
    await tester.pumpAndSettle();
    expect(find.byType(FnMusicPlayerPage), findsOneWidget);
    expect(tester.widget<FnMusicPlayerPage>(find.byType(FnMusicPlayerPage)).effects, isTrue);
    expect(find.byType(MusicEffectStage), findsOneWidget);
    expect(find.byType(MusicEffectSwitcher), findsOneWidget);
    expect(find.text('粒子专辑'), findsOneWidget);
    await _drain(tester);
  });
}
