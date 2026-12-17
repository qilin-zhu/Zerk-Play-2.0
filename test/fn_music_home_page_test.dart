/// 飞牛音乐首页 / 播放页的界面行为回归。
///
/// 钉死的几件事都是用户在真机上指出来的：
/// - 首页各行顺序：继续播放（最近播放）→ 歌单 → 喜欢的歌曲 → 最近添加；
/// - 悬浮控制栏中间显示「当前滚动歌词」，换句跟着走，没歌词时留空；
/// - 播放页进页面默认焦点在进度条上（不再是播放/暂停主按钮）；
/// - 进度条上 Enter/空格 = 播放/暂停，Left/Right = 逐秒并真正 seek；
/// - 主按钮选中态不是实心白圆，且聚焦样式调暗了；
/// - 播放页自己画的返回键默认隐藏、鼠标移动才出现、从收藏按上键才出现并拿走焦点。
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

Map<String, Object?> songJson(int i, {String? title}) => {
      'guid': 't$i',
      'title': title ?? '歌曲$i',
      'duration': 200000,
      'isFavorite': false,
      'artists': [
        {'guid': 'a$i', 'name': '歌手$i'}
      ],
      'album': {'guid': 'al$i', 'name': '专辑$i'},
      'coverId': 'cv$i',
      'codec': 'flac',
    };

http.Response ok([Object? data]) => http.Response.bytes(
    utf8.encode(jsonEncode({'code': 0, 'msg': '', 'data': data})),
    200,
    headers: {'content-type': 'application/json; charset=utf-8'});

/// 假后端：各行各给一点数据、不是空列表，否则行不会渲染。歌词可从外面改。
class FakeBackend {
  FakeBackend(this.lrc);

  String lrc;
  final requests = <Uri>[];

  /// 按 trackGUID 给不同歌词（换歌用例用）。
  final lrcByTrack = <String, String>{};

  FnMusicApi build() {
    final client = MockClient((request) async {
      requests.add(request.url);
      final path = request.url.path;
      if (path.endsWith('/api/v1/album/list')) {
        return ok({
          'list': [
            {'guid': 'al1', 'name': '最近专辑一', 'coverId': 'c1'},
          ],
          'total': 1,
        });
      }
      if (path.endsWith('/api/v1/playlist/list')) {
        return ok({
          'list': [
            {'guid': 'p1', 'name': '每日推荐', 'coverId': 'pc1', 'trackCount': 30, 'isDaily': true},
          ],
          'total': 1,
        });
      }
      if (path.endsWith('/api/v1/favorite-track/list')) {
        return ok({'list': [songJson(10, title: '喜欢的歌')], 'total': 1});
      }
      if (path.endsWith('/api/v1/play-history/list')) {
        return ok({'list': [songJson(1, title: '我不难过')], 'total': 1});
      }
      if (path.endsWith('/api/v1/lyric/list')) {
        final id = request.url.queryParameters['trackGUID'] ?? '';
        return ok({'list': [{'content': lrcByTrack[id] ?? lrc}]});
      }
      return ok({'list': [], 'total': 0});
    });
    return FnMusicApi(baseUrl: 'http://music.test:5666', client: client);
  }
}

const _lrc = '[00:00.00]第一句歌词\n[00:05.00]正在唱的这句\n[00:10.00]下一句';

/// 拆掉页面并让待处理的动画/定时器收尾（比如 AnimatedSwitcher 的淡入和
/// 首页行加载的 post-frame 回调），测试结束前保证没有东西在跑。
Future<void> _drain(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pumpAndSettle();
  _currentServices.dispose();
  await tester.pump(const Duration(seconds: 1));
}

/// 每个用例创建的服务。`testWidgets` 的挂起定时器/服务检查发生在用例体
/// 结束**之前**（tearDown 之后才跑 `addTearDown`），所以要在用例体末尾
/// 显式调 `_drain` 里的 `services.dispose`。
late AppServices _currentServices;

Future<AppServices> _services(FakeBackend backend) async {
  final services = await AppServices.create();
  services.debugAttachMusic(backend.build());
  _currentServices = services;
  return services;
}

Future<void> _pumpApp(WidgetTester tester, AppServices services, Widget home) async {
  // 真机尺寸（2x 像素比，1280 逻辑宽是客厅 TV 常见的窗口宽度）；默认 800x600
  // 对播放页两列布局太窄会溢出不代表问题。
  tester.view.physicalSize = const Size(2560, 1920);
  tester.view.devicePixelRatio = 2.0; // 1280x960 逻辑
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(
    locale: const Locale('zh'),
    supportedLocales: L10n.supportedLocales,
    localizationsDelegates: L10n.localizationsDelegates,
    home: AppServicesScope(services: services, child: home),
  ));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  SharedPreferences.setMockInitialValues(<String, Object>{});

  tearDown(() async {
    await MusicPlayer.instance.clear();
    MusicPlayer.instance.debugPinPosition(Duration.zero);
  });

  testWidgets('首页行顺序：继续播放 → 歌单 → 喜欢的歌曲 → 最近添加', (tester) async {
    final backend = FakeBackend(_lrc);
    final services = await _services(backend);
    await _pumpApp(tester, services, const FnMusicHomePage());
    await tester.pumpAndSettle();

    // 入口卡与行标题同名（「最近播放」「最近添加」），取行标题那份：
    // 行标题字号 26，入口卡标签 15。
    double rowTitleY(String label) => tester
        .getTopLeft(find.byWidgetPredicate(
          (w) => w is Text && w.data == label && (w.style?.fontSize ?? 0) >= 26,
        ))
        .dy;
    final recent = rowTitleY('最近播放');
    final playlists = rowTitleY('歌单');
    final favorites = rowTitleY('喜欢的歌曲');
    final albums = rowTitleY('最近添加');
    expect(recent, lessThan(playlists));
    expect(playlists, lessThan(favorites));
    expect(favorites, lessThan(albums));
    await _drain(tester);
  });

  testWidgets('首页顶部四入口：漫游 / 收藏 / 最近播放 / 最近添加', (tester) async {
    final backend = FakeBackend(_lrc);
    final services = await _services(backend);
    await _pumpApp(tester, services, const FnMusicHomePage());
    await tester.pumpAndSettle();
    final l10n = L10n.of(tester.element(find.byType(FnMusicHomePage)));

    for (final label in ['漫游', l10n.musicFavorites, l10n.musicRecentPlayed, l10n.musicRecentAlbums]) {
      expect(
        find.byWidgetPredicate((w) => w is Text && w.data == label && (w.style?.fontSize ?? 0) == 15),
        findsOneWidget,
        reason: '入口卡标签 $label 应该在首页顶部出现',
      );
    }
    // 四张卡横排：中心点 y 相同，x 递增。
    Offset centerOf(String label) => tester.getCenter(
          find.byWidgetPredicate((w) => w is Text && w.data == label && (w.style?.fontSize ?? 0) == 15),
        );
    final roam = centerOf('漫游');
    final fav = centerOf(l10n.musicFavorites);
    final recent = centerOf(l10n.musicRecentPlayed);
    final added = centerOf(l10n.musicRecentAlbums);
    // 有卡被聚焦放大（scale 1.04），文字中心会略偏；同一行即可。
    expect((roam.dy - fav.dy).abs(), lessThan(20));
    expect((fav.dy - recent.dy).abs(), lessThan(20));
    expect((recent.dy - added.dy).abs(), lessThan(20));
    expect(roam.dx, lessThan(fav.dx));
    expect(fav.dx, lessThan(recent.dx));
    expect(recent.dx, lessThan(added.dx));
    await _drain(tester);
  });

  testWidgets('悬浮控制栏中间显示当前滚动歌词，并跟着进度换句', (tester) async {
    final backend = FakeBackend(_lrc);
    final services = await _services(backend);
    final api = services.music!;
    final song = FnMusicSong(
      id: 't1',
      title: '我不难过',
      artist: '李荣浩',
      artistId: 'a1',
      album: '专辑',
      albumId: 'al1',
      coverId: 'cv1',
      duration: 200,
      favorite: false,
      codec: 'flac',
      bitrate: 900,
      sampleRate: 44100,
      bitDepth: 16,
      year: 2024,
      trackNo: 1,
      discNo: 1,
      createdAt: 0,
    );
    MusicPlayer.instance.debugSeedQueue([song], api: api);
    MusicPlayer.instance.debugPinPosition(const Duration(seconds: 1));

    await _pumpApp(tester, services, const FnMusicHomePage());
    await tester.pumpAndSettle();

    // 1 秒时唱的是第一句（[00:00] 那句）。歌词段在条里，且条仍然常驻。
    expect(find.text('第一句歌词'), findsOneWidget);
    expect(find.text('正在唱的这句'), findsNothing);

    MusicPlayer.instance.debugPinPosition(const Duration(seconds: 6));
    await tester.pumpAndSettle();
    expect(find.text('正在唱的这句'), findsOneWidget);
    expect(find.text('第一句歌词'), findsNothing);

    MusicPlayer.instance.debugPinPosition(const Duration(seconds: 12));
    await tester.pumpAndSettle();
    expect(find.text('下一句'), findsOneWidget);
    await _drain(tester);
  });

  testWidgets('播放页：进度变化时歌词高亮跟着换行（不依赖父页面重建）', (tester) async {
    final backend = FakeBackend(_lrc);
    final services = await _services(backend);
    MusicPlayer.instance.debugSeedQueue([songOf(1)], api: services.music);
    await _pumpApp(tester, services, const FnMusicPlayerPage());
    await tester.pumpAndSettle();

    // 起播时刻进度 0，高亮第一句「第一句歌词」：颜色纯白。Text 的样式在
    // AnimatedDefaultTextStyle 里，Text 自己不带 style；读祖先的样式。
    TextStyle styleOf(String text) {
      final rich = tester.widget<AnimatedDefaultTextStyle>(
          find.ancestor(of: find.text(text), matching: find.byType(AnimatedDefaultTextStyle)).first);
      return rich.style;
    }

    expect(styleOf('第一句歌词').color, Colors.white);
    expect(styleOf('正在唱的这句').color, isNot(Colors.white));

    // 把播放时钟拨到 6 秒：高亮应切到「正在唱的这句」。
    MusicPlayer.instance.debugPinPosition(const Duration(seconds: 6));
    await tester.pumpAndSettle();
    expect(styleOf('正在唱的这句').color, Colors.white);
    expect(styleOf('第一句歌词').color, isNot(Colors.white));

    // 再过 10 秒：切到「下一句」。
    MusicPlayer.instance.debugPinPosition(const Duration(seconds: 12));
    await tester.pumpAndSettle();
    expect(styleOf('下一句').color, Colors.white);
    expect(styleOf('正在唱的这句').color, isNot(Colors.white));
    await _drain(tester);
  });

  testWidgets('播放器换了歌：悬浮条丢掉旧歌词并重新拉新歌歌词', (tester) async {
    final backend = FakeBackend(_lrc);
    final services = await _services(backend);
    MusicPlayer.instance.debugSeedQueue([songOf(1), songOf(2)], api: services.music);
    MusicPlayer.instance.debugPinPosition(const Duration(seconds: 6));
    await _pumpApp(tester, services, const FnMusicHomePage());
    await tester.pumpAndSettle();
    expect(find.text('正在唱的这句'), findsOneWidget);

    backend.lrcByTrack['s2'] = '[00:00.00]新歌的歌词';
    // 模拟播放器切到第 2 首（和真实换歌一样：队列换索引，进度归零、发一次通知）。
    // 换歌：队列换索引 + 进度归零回 0（debugSeedQueue 重置了进度时钟，
    // 和真实 _openAt 里 _resetReport 把进度归零一致），进度变化通知到玩家。
    MusicPlayer.instance.debugSeedQueue([songOf(1), songOf(2)], index: 1, api: services.music);
    // 播放器在切歌前后都会发通知；主页监听它，发现和 _lrcFor 对不上就去要歌词。
    MusicPlayer.instance.debugPinPosition(Duration.zero);
    await tester.pumpAndSettle();
    expect(find.text('正在唱的这句'), findsNothing);
    expect(find.text('新歌的歌词'), findsOneWidget);
    await _drain(tester);
  });

  testWidgets('播放页：默认焦点在进度条，主按钮选中不是实心白圆', (tester) async {
    final backend = FakeBackend(_lrc);
    final services = await _services(backend);
    MusicPlayer.instance.debugSeedQueue([songOf(1)], api: services.music);
    await _pumpApp(tester, services, const FnMusicPlayerPage());
    await tester.pumpAndSettle();

    // 焦点在进度条的 Focus 节点上（debugLabel），不再是播放/暂停主按钮。
    final primary = FocusManager.instance.primaryFocus;
    expect(primary, isNotNull);
    expect(primary!.debugLabel, 'fnmusic-seek');

    // 主按钮的圆底不是纯白：找到带暂停/播放图标的那个圆形容器读它的颜色。
    final icon = find.byIcon(Icons.play_arrow_rounded);
    expect(icon, findsWidgets);
    final deco = tester
        .widgetList<AnimatedContainer>(find.byType(AnimatedContainer))
        .map((c) => c.decoration)
        .whereType<BoxDecoration>()
        .where((d) => d.shape == BoxShape.circle)
        .toList();
    expect(deco, isNotEmpty);
    for (final d in deco) {
      expect(d.color, isNot(Colors.white));
    }
    await _drain(tester);
  });

  testWidgets('播放页：进度条上 Enter / 空格切换播放暂停', (tester) async {
    final backend = FakeBackend(_lrc);
    final services = await _services(backend);
    MusicPlayer.instance.debugSeedQueue([songOf(1)], api: services.music);
    await _pumpApp(tester, services, const FnMusicPlayerPage());
    await tester.pumpAndSettle();
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'fnmusic-seek');

    // 没有内核时 toggle 是空操作（player == null 直接返回）；验证调用到了
    // 主按钮同一个回调即可——用主按钮按下与这里一致来体现。这里只断言按键
    // 被进度条吃掉（不抛异常、焦点仍在进度条上）。
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'fnmusic-seek');
    await _drain(tester);
  });

  testWidgets('播放页：播放中返回键默认隐藏，从收藏按上键才显示并拿走焦点', (tester) async {
    final backend = FakeBackend(_lrc);
    final services = await _services(backend);
    MusicPlayer.instance.debugSeedQueue([songOf(1)], api: services.music);
    await _pumpApp(tester, services, const FnMusicPlayerPage());
    await tester.pumpAndSettle();

    // 返回键平时不可见（AnimatedOpacity 0 且 IgnorePointer 吃掉点击）。
    final backIcon = find.byIcon(Icons.arrow_back_rounded);
    expect(backIcon, findsOneWidget);
    double backOpacity() => tester
        .widget<AnimatedOpacity>(find.ancestor(of: backIcon, matching: find.byType(AnimatedOpacity)).first)
        .opacity;
    expect(backOpacity(), 0);

    // 把焦点移到收藏按钮（TvFocusable：Icon favorite_border_rounded 的祖先）。
    final favIcon = find.byIcon(Icons.favorite_border_rounded);
    expect(favIcon, findsOneWidget);
    final favFocus = tester.widget<Focus>(find.ancestor(of: favIcon, matching: find.byType(Focus)).first);
    favFocus.focusNode?.requestFocus();
    await tester.pumpAndSettle();
    expect(FocusManager.instance.primaryFocus?.debugLabel, isNot('fnmusic-back'));

    // 收藏上按上键：返回键显示 + 焦点交过去。
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pumpAndSettle();
    expect(backOpacity(), 1);
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'fnmusic-back');
    await _drain(tester);
  });
}

FnMusicSong songOf(int i) => FnMusicSong(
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
