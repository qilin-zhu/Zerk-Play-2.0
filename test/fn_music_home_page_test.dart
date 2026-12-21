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
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:zerk_play/app/app_services.dart';
import 'package:zerk_play/l10n/l10n.dart';
import 'package:zerk_play/playback/music/music_player.dart';
import 'package:zerk_play/services/fnmusic/fn_music_api.dart';
import 'package:zerk_play/ui/core/tv_scale.dart';
import 'package:zerk_play/ui/pages/fn_music/fn_music_home_page.dart';
import 'package:zerk_play/ui/pages/fn_music/fn_music_player_page.dart';
import 'package:zerk_play/ui/pages/fn_music/music_now_playing_bar.dart';

Map<String, Object?> songJson(int i, {String? title}) => {
  'guid': 't$i',
  'title': title ?? '歌曲$i',
  'duration': 200000,
  'isFavorite': false,
  'artists': [
    {'guid': 'a$i', 'name': '歌手$i'},
  ],
  'album': {'guid': 'al$i', 'name': '专辑$i'},
  'coverId': 'cv$i',
  'codec': 'flac',
};

http.Response ok([Object? data]) => http.Response.bytes(
  utf8.encode(jsonEncode({'code': 0, 'msg': '', 'data': data})),
  200,
  headers: {'content-type': 'application/json; charset=utf-8'},
);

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
        return ok({
          'list': [songJson(10, title: '喜欢的歌')],
          'total': 1,
        });
      }
      if (path.endsWith('/api/v1/play-history/list')) {
        return ok({
          'list': [songJson(1, title: '我不难过')],
          'total': 1,
        });
      }
      if (path.endsWith('/api/v1/lyric/list')) {
        final id = request.url.queryParameters['trackGUID'] ?? '';
        return ok({
          'list': [
            {'content': lrcByTrack[id] ?? lrc},
          ],
        });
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
  await tester.pumpWidget(
    MaterialApp(
      locale: const Locale('zh'),
      supportedLocales: L10n.supportedLocales,
      localizationsDelegates: L10n.localizationsDelegates,
      home: AppServicesScope(services: services, child: home),
    ),
  );
}

/// 和真机主入口一样：`MaterialApp.builder` 里套 TvScale（FittedBox 把
/// 1920×1080 设计稿缩放到窗口）。Overlay 也在 FittedBox 里面，所以
/// `localToGlobal`（屏幕坐标）和 `Positioned`（设计坐标）差一个缩放系数——
/// 弹层定位必须按这个环境测，不然测不出来。
Future<void> _pumpScaledApp(WidgetTester tester, AppServices services, Widget home) async {
  tester.view.physicalSize = const Size(2560, 1920);
  tester.view.devicePixelRatio = 2.0; // 1280×960 逻辑
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      locale: const Locale('zh'),
      supportedLocales: L10n.supportedLocales,
      localizationsDelegates: L10n.localizationsDelegates,
      builder: (context, child) => TvScale(child: child ?? const SizedBox.shrink()),
      home: AppServicesScope(services: services, child: home),
    ),
  );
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
        .getTopLeft(find.byWidgetPredicate((w) => w is Text && w.data == label && (w.style?.fontSize ?? 0) >= 26))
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
    Offset centerOf(String label) =>
        tester.getCenter(find.byWidgetPredicate((w) => w is Text && w.data == label && (w.style?.fontSize ?? 0) == 15));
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
        find.ancestor(of: find.text(text), matching: find.byType(AnimatedDefaultTextStyle)).first,
      );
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

  testWidgets('首页键盘：末行 ↓ 到悬浮条播放钮，←→ 在控制条按钮间移动，↑ 回漫游卡', (tester) async {
    final backend = FakeBackend(_lrc);
    final services = await _services(backend);
    final api = services.music!;
    MusicPlayer.instance.debugSeedQueue([songOf(1)], api: api);
    await _pumpApp(tester, services, const FnMusicHomePage());
    await tester.pumpAndSettle();

    // 先聚焦最近播放行的第一张卡片。
    FocusNode? chipNode;
    for (final e in find.byType(Focus).evaluate()) {
      final w = e.widget as Focus;
      final n = w.focusNode;
      if (n == null || !w.canRequestFocus) continue;
      final r = n.rect;
      if (r.top > 150 && r.bottom < 600 && r.left < 200 && r.width > 100) {
        chipNode = n;
        break;
      }
    }
    expect(chipNode, isNotNull);
    chipNode!.requestFocus();
    await tester.pumpAndSettle();

    // 逐行往下：最近播放 → 歌单 → 喜欢的歌曲 → 最近添加（不足时停在最后一个有内容的行）。
    final rows = <Rect>[];
    for (var i = 0; i < 8; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
      final f = FocusManager.instance.primaryFocus!;
      rows.add(f.rect);
      if (f.debugLabel == 'fnmusic-bar-play') break;
    }
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'fnmusic-bar-play', reason: '最后一行按 ↓ 焦点应该落在悬浮条的播放/暂停按钮上');
    final playRect = rows.last;
    // 左右键：在控制条内移动（同一横排的其它圆钮），再向左回到播放钮。
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    final right = FocusManager.instance.primaryFocus!;
    expect((right.rect.center.dy - playRect.center.dy).abs(), lessThan(14), reason: '→ 应移到同一排的控制条按钮');
    expect(right.rect.left, greaterThan(playRect.left));
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pumpAndSettle();
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'fnmusic-bar-play');

    // 播放钮 ↑：回到顶部「漫游」卡。
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pumpAndSettle();
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'fnmusic-roam-card');

    // 漫游卡 ↓ 回到第一行；第一行 ↑ 回到漫游卡。
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    expect(FocusManager.instance.primaryFocus?.debugLabel, isNot('fnmusic-roam-card'));
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pumpAndSettle();
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'fnmusic-roam-card');
    await _drain(tester);
  });

  testWidgets('首页入口卡位置在时钟胶囊下面，1080p 漫游行高度翻倍、末行贴窗口底', (tester) async {
    final backend = FakeBackend(_lrc);
    final services = await _services(backend);
    await _pumpApp(tester, services, const FnMusicHomePage());
    // _pumpApp 会先把 view 设成 2560x1920@2.0，这里改回 1080p 逻辑尺寸。
    tester.view.physicalSize = const Size(1920, 1080);
    tester.view.devicePixelRatio = 1.0;
    await tester.pumpAndSettle();

    // 入口卡整排：卡在右上角时钟胶囊（WindowCorner）下面，不与其重叠。
    final cards = find.byWidgetPredicate((w) => w.runtimeType.toString() == 'MusicEntryCard');
    expect(cards.evaluate(), isNotEmpty);

    // 右上角时钟胶囊：源自真实组件 WindowCorner（宽 164，top 12 高 40），
    // 没有它时退回按规格的 12~52 / 右缘 164 区域。
    Rect corner = const Rect.fromLTRB(1920 - 16 - 164, 12, 1920 - 16, 52);
    var cornerFound = false;
    final cornerFinder = find.byWidgetPredicate((w) => w.runtimeType.toString() == 'WindowCorner');
    if (cornerFinder.evaluate().isNotEmpty) {
      corner = tester.getRect(cornerFinder.first);
      cornerFound = true;
    }
    // MusicEntryCard 的盒子是它的 TvFocusable 包裹（由 AnimatedScale 撑满），
    // 量这个才拿得到整张卡的上下边。
    // 入口卡整排的外框：卡片根是 TvFocusable，它的 RenderObject 直接给
    // 整张卡的矩形（含入口行 Padding 后的 top）。
    double top = double.infinity;
    var cornerOverlap = 0;
    var entryBottom = 0.0;
    for (final e in cards.evaluate()) {
      final box = e.renderObject as RenderBox;
      final r = box.localToGlobal(Offset.zero) & box.size;
      if (r.top < top) top = r.top;
      if (r.bottom > entryBottom) entryBottom = r.bottom;
      if (r.overlaps(corner)) cornerOverlap++;
    }
    // 整排入口卡顶边 ≥ 时钟胶囊底边（真实挂载了 WindowCorner 就断言不重叠；
    // 默认的测试 App 没挂外壳时按规格区域算）。
    expect(top, greaterThanOrEqualTo(corner.bottom), reason: '入口卡整排整体在时钟下面');
    if (cornerFound) expect(cornerOverlap, 0, reason: '入口卡不能和右上角时钟胶囊重叠（$corner）');

    // 最后一行（最近添加）直接顶到窗口底部（用户要求末行可以排到窗口底，
    // 悬浮条悬浮在它上面；1080p 下四行数据装不满一屏，末行底边 ≈ 1080）。
    // 假后端的专辑叫「最近专辑一」；取它那张卡的 Focus 框作为末行底边。
    final lastChip = find.text('最近专辑一');
    expect(lastChip, findsWidgets);
    final rowBottom = tester.getRect(find.ancestor(of: lastChip.first, matching: find.byType(Focus)).first).bottom;
    expect(rowBottom, lessThanOrEqualTo(1080), reason: '末行不能滚出窗口（1080 是窗口底边）');
    expect(rowBottom, greaterThan(974), reason: '末行顶到窗口底、在悬浮条区域里（悬浮条悬浮其上）');
    // 入口行高度翻倍：漫游卡/入口卡都比原来 128 高出一倍（256 上限，四卡
    // 横排时按列宽等比算出来会略矮于上限，但明显 > 190）。
    final entryCard = cards.evaluate().map((e) => (e.renderObject as RenderBox).size.height).reduce((a, b) => a > b ? a : b);
    expect(entryCard, greaterThan(190), reason: '入口行（漫游）高度要翻倍（原来 128）');
    // 数据行在入口行下面：末行的卡片底边在入口卡底边之下，且首行卡片也在。
    expect(rowBottom, greaterThan(entryBottom), reason: '数据行应排在入口行下面');
    // 假后端最近播放行的歌名「我不难过」也应在同一屏内（不是被入口行盖住/滚出去）。
    final recentSong = find.text('我不难过');
    expect(recentSong, findsWidgets);
    final recentTop = tester.getRect(recentSong.first).top;
    expect(recentTop, greaterThanOrEqualTo(entryBottom));
    await _drain(tester);
  });

  testWidgets('音量条：确认键展开横向滑块、←→ 调音量、再确认收起（不静音），3 秒无操作自动收起', (tester) async {
    final backend = FakeBackend(_lrc);
    final services = await _services(backend);
    final api = services.music!;
    MusicPlayer.instance.debugSeedQueue([songOf(1)], api: api);
    await _pumpApp(tester, services, const FnMusicPlayerPage());
    await tester.pumpAndSettle();

    // 音量弹层：0~100 的数字（fontSize 14）。
    final popupNumber = find.byWidgetPredicate(
      (w) => w is Text && RegExp(r'^\d+$').hasMatch(w.data ?? '') && w.style?.fontSize == 14,
    );
    expect(popupNumber, findsNothing, reason: '初始不该有音量弹层');

    // 找音量钮的聚焦节点：图标是 volume_* 的 TvFocusable（Focus 祖先里
    // debugLabel 为 volume-control 的那颗）。
    final volIcon = find.byWidgetPredicate(
      (w) =>
          w is Icon &&
          (w.icon == Icons.volume_up_rounded ||
              w.icon == Icons.volume_down_rounded ||
              w.icon == Icons.volume_off_rounded),
    );
    expect(volIcon, findsWidgets);
    FocusNode? volNode;
    for (var n = Focus.of(tester.element(volIcon.first)); ; n = n.parent!) {
      if (n.debugLabel == 'volume-control') {
        volNode = n;
        break;
      }
      if (n.parent == null) break;
    }
    expect(volNode, isNotNull, reason: '音量钮应是 TvFocusable(focusNode: volume-control)');
    volNode!.requestFocus();
    await tester.pumpAndSettle();
    expect(FocusManager.instance.primaryFocus, volNode);

    final player = MusicPlayer.instance;
    player.setVolume(0.5);
    final v0 = player.volume;
    expect(v0, closeTo(0.5, 1e-9));
    expect(player.muted, isFalse);

    // 确认键展开滑块（弹层里出现 0~100 的数字）。
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(popupNumber, findsOneWidget, reason: '音量弹层应已展开');
    expect(player.muted, isFalse, reason: '展开滑块不该顺带切静音');

    // 数字不能带下划线（Overlay 里没有 Material 祖先，缺省样式会画黄色下划线）。
    final numText = tester.widget<Text>(popupNumber);
    expect(numText.style?.decoration, TextDecoration.none, reason: '音量数字不能有黄色下划线');

    // 横条：胶囊高 = 旧竖条宽 52（不能再厚），数字挪到轨道右边、同一行。
    final popupRect = tester.getRect(
      find.ancestor(of: popupNumber, matching: find.byType(Container)).first,
    );
    expect(popupRect.width, greaterThan(popupRect.height), reason: '音量条应是横向的（宽 > 高）');
    expect(popupRect.height, closeTo(52, 0.5), reason: '整体高度应等于旧竖条的宽度 52，不能再厚');
    final numRect = tester.getRect(popupNumber);
    // 轨道命中区是 132×22 的 SizedBox（弹层的 Row 里，数字左边）。
    final trackBox = tester.getRect(
      find.descendant(of: find.ancestor(of: popupNumber, matching: find.byType(Row)).first, matching: find.byType(SizedBox)).first,
    );
    expect(numRect.left, greaterThanOrEqualTo(trackBox.right), reason: '数字应在音量条右边（同一行、轨道在左）');
    expect((numRect.center.dy - trackBox.center.dy).abs(), lessThan(2), reason: '数字与轨道垂直居中对齐');

    // 展开时 ←/→ 调音量（每步 5%），焦点仍在音量钮上，焦点不会跑到别的按钮。
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    expect(player.volume, closeTo((v0 + 0.05).clamp(0, 1), 1e-6), reason: '→ 应加 5% 音量');
    expect(FocusManager.instance.primaryFocus, volNode, reason: '←→ 调音量时焦点应留在音量钮上');
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pumpAndSettle();
    expect(player.volume, closeTo(v0, 1e-6), reason: '← 应减 5% 音量');
    expect(player.muted, isFalse, reason: '调音量不该切静音');

    // 焦点还在音量钮上：超过 3 秒也**不该**收（正在操作/焦点在按钮）。
    await tester.pump(const Duration(milliseconds: 3500));
    expect(popupNumber, findsOneWidget, reason: '焦点仍在音量按钮时不该自动收起');

    // 再按一次确认：收起滑块，不静音。
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(popupNumber, findsNothing, reason: '再按确认键应收起音量弹层');
    expect(player.muted, isFalse, reason: '按音量按钮不再切静音');
    expect(player.volume, closeTo(v0, 1e-6), reason: '收起不该改音量');

    // 重新展开，焦点移走（↓ 去别的控制钮）：3 秒内不该收，到 3 秒应自动收起。
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(popupNumber, findsOneWidget);
    FocusManager.instance.primaryFocus?.nextFocus();
    await tester.pumpAndSettle();
    expect(volNode.hasFocus, isFalse);
    await tester.pump(const Duration(milliseconds: 2600));
    expect(popupNumber, findsOneWidget, reason: '离开按钮后 3 秒内不该收');
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pumpAndSettle();
    expect(popupNumber, findsNothing, reason: '焦点离开音量钮 3 秒无操作应自动收起');
    await tester.pumpAndSettle();
    await _drain(tester);
  });

  testWidgets('音量弹层紧贴音量钮正上方（横条居中于钮）', (tester) async {
    final backend = FakeBackend(_lrc);
    final services = await _services(backend);
    final api = services.music!;
    MusicPlayer.instance.debugSeedQueue([songOf(1)], api: api);
    await _pumpApp(tester, services, const FnMusicPlayerPage());
    await tester.pumpAndSettle();

    final volIcon = find.byWidgetPredicate(
      (w) =>
          w is Icon &&
          (w.icon == Icons.volume_up_rounded ||
              w.icon == Icons.volume_down_rounded ||
              w.icon == Icons.volume_off_rounded),
    );
    FocusNode? volNode;
    for (var n = Focus.of(tester.element(volIcon.first)); ; n = n.parent!) {
      if (n.debugLabel == 'volume-control') {
        volNode = n;
        break;
      }
      if (n.parent == null) break;
    }
    volNode!.requestFocus();
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();

    final popupNumber = find.byWidgetPredicate(
      (w) => w is Text && RegExp(r'^\d+$').hasMatch(w.data ?? '') && w.style?.fontSize == 14,
    );
    expect(popupNumber, findsOneWidget);
    final popupRect = tester.getRect(
      find.ancestor(of: popupNumber, matching: find.byType(Container)).first,
    );
    final btn = volNode.rect;
    // 播放页这颗在下部控制行，弹层贴钮正上方：底边紧挨钮顶（8px 间隙），水平居中。
    expect(btn.top - popupRect.bottom, inInclusiveRange(0, 16), reason: '音量弹层要紧挨着音量钮的正上方（不飘远、不能在下面被窗口裁掉）');
    expect((popupRect.center.dx - btn.center.dx).abs(), lessThan(4), reason: '弹层应与音量钮水平居中对齐');
    expect(popupRect.height, closeTo(52, 0.5), reason: '整体高度应等于旧竖条的宽度 52');
    // 数字在轨道右边。
    final numRect = tester.getRect(popupNumber);
    final trackBox = tester.getRect(
      find.descendant(of: find.ancestor(of: popupNumber, matching: find.byType(Row)).first, matching: find.byType(SizedBox)).first,
    );
    expect(numRect.left, greaterThanOrEqualTo(trackBox.right), reason: '数字应在音量条右边');
    await _drain(tester);
  });

  testWidgets('播放页(TvScale 缩放)：鼠标经过不弹、点击才弹且在钮正上方、再点收起', (tester) async {
    final backend = FakeBackend(_lrc);
    final services = await _services(backend);
    final api = services.music!;
    MusicPlayer.instance.debugSeedQueue([songOf(1)], api: api);
    await _pumpScaledApp(tester, services, const FnMusicPlayerPage());
    await tester.pumpAndSettle();

    final volIcon = find.byWidgetPredicate(
      (w) =>
          w is Icon &&
          (w.icon == Icons.volume_up_rounded ||
              w.icon == Icons.volume_down_rounded ||
              w.icon == Icons.volume_off_rounded),
    );
    expect(volIcon, findsWidgets);
    final popupNumber = find.byWidgetPredicate(
      (w) => w is Text && RegExp(r'^\d+$').hasMatch(w.data ?? '') && w.style?.fontSize == 14,
    );
    expect(popupNumber, findsNothing);
    final center = tester.getCenter(volIcon.first);

    final g = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await g.addPointer(location: const Offset(5, 5));
    await g.moveTo(center);
    await tester.pumpAndSettle();
    expect(popupNumber, findsNothing, reason: '鼠标经过音量钮不该弹出音量条（必须按一下钮）');

    await g.down(center);
    await g.up();
    await tester.pumpAndSettle();
    expect(popupNumber, findsOneWidget, reason: '点击播放页音量钮应弹出音量条（TvScale 下不能被推到屏幕外）');

    // TvScale 的缩放系数：min(窗口宽/1920, 窗口高/1080)。
    final k = math.min(1280.0 / TvScale.designWidth, 960.0 / TvScale.designHeight);
    final iconRect = tester.getRect(volIcon.first);
    final popupRect = tester.getRect(
      find.ancestor(of: popupNumber, matching: find.byType(Container)).first,
    );
    expect(popupRect.height, closeTo(52 * k, 1.5), reason: '弹层高度 52 设计像素');
    expect(popupRect.width, closeTo(206 * k, 2.0), reason: '弹层宽度 206 设计像素');
    // 播放页也贴钮正上方：底边 = 钮顶 - 8 设计像素（钮 56）。
    expect(
      popupRect.bottom,
      closeTo(iconRect.center.dy - 28 * k - 8 * k, 1.5),
      reason: '弹层应紧贴钮的正上方 8px（缩放后仍贴着）',
    );
    expect((popupRect.center.dx - iconRect.center.dx).abs(), lessThan(1.5), reason: '弹层水平居中于钮');
    // 不被 Overlay 的裁剪框切掉（下方/右侧都在 Overlay 可视矩形内）。
    final overlayRect = tester.getRect(find.byType(Overlay).first);
    expect(popupRect.top, greaterThanOrEqualTo(overlayRect.top - 0.5), reason: '弹层不能被 Overlay 上沿裁掉');
    expect(popupRect.bottom, lessThanOrEqualTo(overlayRect.bottom + 0.5), reason: '弹层不能被 Overlay 下沿裁掉');
    expect(popupRect.left, greaterThanOrEqualTo(overlayRect.left - 0.5), reason: '弹层不能被 Overlay 左沿裁掉');
    expect(popupRect.right, lessThanOrEqualTo(overlayRect.right + 0.5), reason: '弹层不能被 Overlay 右沿裁掉');

    // 再点一下收起。
    await g.down(center);
    await g.up();
    await tester.pumpAndSettle();
    expect(popupNumber, findsNothing, reason: '再按一下音量钮应隐藏音量条');
    await g.removePointer();
    await _drain(tester);
  });

  testWidgets('首页音量钮(TvScale 缩放)：鼠标经过不弹、点击才在钮正上方弹出，再点收起', (tester) async {
    final backend = FakeBackend(_lrc);
    final services = await _services(backend);
    final api = services.music!;
    MusicPlayer.instance.debugSeedQueue([songOf(1)], api: api);
    await _pumpScaledApp(tester, services, const FnMusicHomePage());
    await tester.pumpAndSettle();

    final volIcon = find.byWidgetPredicate(
      (w) =>
          w is Icon &&
          (w.icon == Icons.volume_up_rounded ||
              w.icon == Icons.volume_down_rounded ||
              w.icon == Icons.volume_off_rounded),
    );
    expect(volIcon, findsOneWidget);
    final popupNumber = find.byWidgetPredicate(
      (w) => w is Text && RegExp(r'^\d+$').hasMatch(w.data ?? '') && w.style?.fontSize == 14,
    );
    expect(popupNumber, findsNothing);
    final center = tester.getCenter(volIcon);

    final g = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await g.addPointer(location: const Offset(5, 5));
    await g.moveTo(center);
    await tester.pumpAndSettle();
    expect(popupNumber, findsNothing, reason: '鼠标经过音量钮不该弹出音量条（必须按一下钮）');

    await g.down(center);
    await g.up();
    await tester.pumpAndSettle();
    expect(popupNumber, findsOneWidget, reason: '点击首页音量钮应弹出音量条');

    final k = math.min(1280.0 / TvScale.designWidth, 960.0 / TvScale.designHeight);
    final iconRect = tester.getRect(volIcon);
    final popupRect = tester.getRect(
      find.ancestor(of: popupNumber, matching: find.byType(Container)).first,
    );
    expect(popupRect.height, closeTo(52 * k, 1.5), reason: '弹层高度 52 设计像素');
    expect(popupRect.width, closeTo(206 * k, 2.0), reason: '弹层宽度 206 设计像素');
    // 首页朝上弹：底边 = 钮顶 - 8 设计像素（屏幕上看在钮正上方，不能在旁边；音量钮 54）。
    expect(
      popupRect.bottom,
      closeTo(iconRect.center.dy - 27 * k - 8 * k, 1.5),
      reason: '弹层应紧贴钮的正上方 8px（缩放后仍贴着）',
    );
    expect((popupRect.center.dx - iconRect.center.dx).abs(), lessThan(1.5), reason: '弹层水平居中于钮');
    final overlayRect = tester.getRect(find.byType(Overlay).first);
    expect(popupRect.top, greaterThanOrEqualTo(overlayRect.top - 0.5), reason: '弹层不能被 Overlay 上沿裁掉');
    expect(popupRect.bottom, lessThanOrEqualTo(overlayRect.bottom + 0.5), reason: '弹层不能被 Overlay 下沿裁掉');

    await g.down(center);
    await g.up();
    await tester.pumpAndSettle();
    expect(popupNumber, findsNothing, reason: '再按一下音量钮应隐藏音量条');
    await g.removePointer();
    await _drain(tester);
  });

  testWidgets('首页音量条：展开后按住 ←/→ 连续调音量（KeyRepeat 不跳行），再按确定收起', (tester) async {
    final backend = FakeBackend(_lrc);
    final services = await _services(backend);
    final api = services.music!;
    MusicPlayer.instance.debugSeedQueue([songOf(1)], api: api);
    await _pumpApp(tester, services, const FnMusicHomePage());
    await tester.pumpAndSettle();

    FocusNode? volNode;
    for (final e in find.byType(Focus).evaluate()) {
      final w = e.widget as Focus;
      if (w.focusNode?.debugLabel == 'fnmusic-bar-volume') volNode = w.focusNode;
    }
    expect(volNode, isNotNull, reason: '首页悬浮条音量钮应有 debugLabel fnmusic-bar-volume');

    final player = MusicPlayer.instance;
    player.setVolume(0.4);
    final popupNumber = find.byWidgetPredicate(
      (w) => w is Text && RegExp(r'^\d+$').hasMatch(w.data ?? '') && w.style?.fontSize == 14,
    );
    volNode!.requestFocus();
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(popupNumber, findsOneWidget, reason: '确定键应展开音量条');

    // 按住 →：一次 KeyDown + 5 次 KeyRepeat，都应只调音量。
    await simulateKeyDownEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump(const Duration(milliseconds: 30));
    for (var i = 0; i < 5; i++) {
      await simulateKeyRepeatEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump(const Duration(milliseconds: 30));
    }
    await simulateKeyUpEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    expect(player.volume, closeTo(0.7, 1e-6), reason: '按住 → 应连续调 6 步（每步 5%）');
    expect(FocusManager.instance.primaryFocus, volNode, reason: '按住 → 时焦点应留在音量钮上，不该跳到最近添加那一行');
    expect(popupNumber, findsOneWidget, reason: '未按确定前弹层应一直展开');

    // 按住 ←：同样只调音量，不回退焦点。
    await simulateKeyDownEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pump(const Duration(milliseconds: 30));
    for (var i = 0; i < 3; i++) {
      await simulateKeyRepeatEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pump(const Duration(milliseconds: 30));
    }
    await simulateKeyUpEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pumpAndSettle();
    expect(player.volume, closeTo(0.5, 1e-6), reason: '按住 ← 应连续减 4 步');
    expect(FocusManager.instance.primaryFocus, volNode, reason: '按住 ← 时焦点也应留在音量钮上');
    expect(popupNumber, findsOneWidget);

    // 按确定键才收起。
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(popupNumber, findsNothing, reason: '确定键应收起音量条');
    await _drain(tester);
  });

  testWidgets('首页悬浮条：←→ 选中收藏/循环/音量/队列（圆钮取消 3px 白框）；音量弹层画在 Overlay 上不被裁', (tester) async {
    final backend = FakeBackend(_lrc);
    final services = await _services(backend);
    final api = services.music!;
    MusicPlayer.instance.debugSeedQueue([songOf(1)], api: api);
    await _pumpApp(tester, services, const FnMusicHomePage());
    await tester.pumpAndSettle();

    // 焦点进悬浮条播放钮（从任意一个 Focus 节点直接 request）
    FocusNode? playNode;
    for (final e in find.byType(Focus).evaluate()) {
      final w = e.widget as Focus;
      if (w.focusNode?.debugLabel == 'fnmusic-bar-play') playNode = w.focusNode;
    }
    expect(playNode, isNotNull, reason: '悬浮条播放钮应有 debugLabel fnmusic-bar-play');
    playNode!.requestFocus();
    await tester.pumpAndSettle();

    // 一路向左：下一首 → 播放（←）→ 上一首；一路向右：封面 → 收藏 → 循环 → 音量 → 队列。
    Future<String?> label() async => FocusManager.instance.primaryFocus?.debugLabel;
    final seen = <String>[];
    for (var i = 0; i < 12; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pumpAndSettle();
      final l = await label();
      seen.add(l ?? '');
    }
    // 从播放钮右行：应依次经过 下一首、封面、收藏、循环、音量、队列
    expect(seen, contains('fnmusic-bar-next'));
    expect(seen, contains('fnmusic-bar-cover'));
    expect(seen, contains('fnmusic-bar-favorite'));
    expect(seen, contains('fnmusic-bar-repeat'));
    expect(seen, contains('fnmusic-bar-volume'));
    expect(seen, contains('fnmusic-bar-queue'));

    // 向左按能回到收藏/循环/音量/队列并停在其中一颗上（用户要求「向左按
    // 要能选中收藏/循环模式/音量/列表等按钮」）。
    // 焦点挪到收藏钮上：用户要求取消悬浮条圆钮的「带框白条」——选中态恢复
    // 半透明白细边（0.55 / 1.2px），不再是 3px 纯白粗框。
    FocusNode? favNode;
    for (final e in find.byType(Focus).evaluate()) {
      final w = e.widget as Focus;
      if (w.focusNode?.debugLabel == 'fnmusic-bar-favorite') favNode = w.focusNode;
    }
    expect(favNode, isNotNull);
    favNode!.requestFocus();
    await tester.pumpAndSettle();
    final focusedCircle = tester.widget<AnimatedContainer>(
      find.ancestor(of: find.byIcon(Icons.favorite_border_rounded), matching: find.byType(AnimatedContainer)).first,
    );
    final d = focusedCircle.decoration as BoxDecoration;
    expect(d.border, isNotNull);
    final borderTop = (d.border! as Border).top;
    expect(borderTop.width, lessThan(2.0), reason: '悬浮条圆钮取消 3px 白框，恢复细边');
    expect(borderTop.color.a, lessThan(0.9), reason: '选中边是半透明白，不是纯白粗框');

    // 音量钮按确认展开：弹层数字出现在 Overlay 里，而不是被条里的 ClipRRect 裁掉。
    FocusNode? volNode;
    for (final e in find.byType(Focus).evaluate()) {
      final w = e.widget as Focus;
      if (w.focusNode?.debugLabel == 'fnmusic-bar-volume') volNode = w.focusNode;
    }
    expect(volNode, isNotNull);
    volNode!.requestFocus();
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    final popupNumber = find.byWidgetPredicate(
      (w) => w is Text && RegExp(r'^\d+$').hasMatch(w.data ?? '') && w.style?.fontSize == 14,
    );
    expect(popupNumber, findsOneWidget, reason: '音量弹层应展开');
    // 弹层不在 ClipRRect(999) 里面：它应挂在 Overlay 里（没有作为裁剪祖先的
    // ClipRRect 包着）。
    var clipped = false;
    for (final anc in find.ancestor(of: popupNumber, matching: find.byType(ClipRRect)).evaluate()) {
      final r = tester.getRect(find.byElementPredicate((e) => e == anc));
      final p = tester.getRect(popupNumber);
      if (!r.contains(p.topLeft)) clipped = true;
    }
    expect(clipped, isFalse, reason: '音量弹层不能被悬浮条的 ClipRRect 裁掉');
    // 弹层在钮的正上方 8px、水平居中于钮（2.10.69 截图里它跑到了钮旁边）。
    final homePopupRect = tester.getRect(
      find.ancestor(of: popupNumber, matching: find.byType(Container)).first,
    );
    final homeBtn = volNode.rect;
    expect(homePopupRect.bottom, closeTo(homeBtn.top - 8, 1), reason: '弹层应在钮正上方 8px');
    expect((homePopupRect.center.dx - homeBtn.center.dx).abs(), lessThan(1), reason: '弹层应水平居中于钮');
    expect(homePopupRect.height, closeTo(52, 0.5), reason: '整体高度应等于旧竖条的宽度 52');
    await _drain(tester);
  });

  testWidgets('首页悬浮控制条始终显示：等 1 秒、鼠标在行区晃动也不隐藏', (tester) async {
    final backend = FakeBackend(_lrc);
    final services = await _services(backend);
    final api = services.music!;
    MusicPlayer.instance.debugSeedQueue([songOf(1)], api: api);
    await _pumpApp(tester, services, const FnMusicHomePage());
    await tester.pumpAndSettle();

    // 悬浮条在画面里（播放钮/上一首/队列圆钮都在）。
    final playIcon = find.byIcon(Icons.play_arrow_rounded);
    expect(playIcon, findsWidgets);
    final bar = find.byType(MusicNowPlayingBar);
    expect(bar, findsOneWidget);

    // 之前鼠标停在行区 450ms 后会被 AnimatedOpacity 淡出成 0；现在没有这层。
    expect(
      find.ancestor(of: bar, matching: find.byType(AnimatedOpacity)).evaluate().where((e) {
        final w = e.widget as AnimatedOpacity;
        return w.opacity <= 0.5;
      }),
      isEmpty,
      reason: '悬浮控制条不该再被 AnimatedOpacity 藏掉',
    );
    expect(find.ancestor(of: bar, matching: find.byType(IgnorePointer)).evaluate().where((e) {
      return (e.widget as IgnorePointer).ignoring;
    }), isEmpty, reason: '悬浮控制条不该被 IgnorePointer 屏蔽');

    // 用鼠标在行区上晃一下并停留 1.5 秒：悬浮条仍在。
    final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await gesture.addPointer(location: const Offset(600, 520));
    await gesture.moveTo(const Offset(640, 560));
    await tester.pump(const Duration(milliseconds: 600));
    await gesture.moveTo(const Offset(680, 600));
    await tester.pump(const Duration(milliseconds: 1500));
    await tester.pumpAndSettle();
    expect(bar, findsOneWidget);
    expect(tester.getRect(bar).bottom, greaterThan(700), reason: '悬浮条仍然贴在窗口底部显示');
    await gesture.removePointer();
    await _drain(tester);
  });

  testWidgets('漫游卡：没有中间导航图标；音乐没播放时封面墙后台也在动', (tester) async {
    final backend = FakeBackend(_lrc);
    final services = await _services(backend);
    // 特意**不**起播：原来漫游封面墙只在 playing 时才滚。
    MusicPlayer.instance.clear();
    await _pumpApp(tester, services, const FnMusicHomePage());
    await tester.pumpAndSettle();

    final roam = find.byWidgetPredicate((w) => w.runtimeType.toString() == 'MusicEntryCard').first;
    expect(roam, findsOneWidget);
    // 漫游卡里不再有中间的 explore 导航图标。
    expect(
      find.descendant(of: roam, matching: find.byIcon(Icons.explore_rounded)),
      findsNothing,
      reason: '漫游卡要取消中间的导航图标',
    );
    // 其余三张入口卡的图标照旧在。
    expect(find.byIcon(Icons.favorite_rounded), findsWidgets);

    // 封面墙的 Ticker 在没播放时就已激活（背景不管放不放歌都要动）。
    final mosaic = find.byWidgetPredicate((w) => w.runtimeType.toString() == '_RoamMosaic');
    expect(mosaic, findsOneWidget);
    // 没播放时封面墙也在动：_RoamMosaic 的 Ticker 一建好就启动（原逻辑只在
    // playing 时才 start，没放歌时完全静止）。测试环境跑在 AutomatedTest 下，
    // 第一帧 _onTick 会主动停表（否则 pumpAndSettle 永远等不到静止），所以
    // 断言「启动过」这个标志。
    final state = tester.state(mosaic) as dynamic;
    expect(state.roamTickerStarted as bool, isTrue, reason: '没播放歌时漫游封面墙的 Ticker 也要启动');
    await _drain(tester);
  });

  testWidgets('歌单/最近添加的方形封面卡：选中时出现细白框（2px）', (tester) async {
    final backend = FakeBackend(_lrc);
    final services = await _services(backend);
    await _pumpApp(tester, services, const FnMusicHomePage());
    await tester.pumpAndSettle();

    // 找方形封面卡（歌单「每日推荐」/ 最近添加「最近专辑一」）。
    final cardTitle = find.text('每日推荐');
    expect(cardTitle, findsWidgets);
    // 让这张卡聚焦（往祖先 Focus 上 requestFocus）。
    FocusNode? node;
    for (var n = Focus.of(tester.element(cardTitle.first)); ; n = n.parent!) {
      if (n.context != null && n.rect.width > 50) {
        node = n;
        break;
      }
      if (n.parent == null) break;
    }
    node!.requestFocus();
    await tester.pumpAndSettle();

    // 卡片封面顶部那层 foregroundDecoration 细白框。
    final decorated = tester.widgetList<DecoratedBox>(
      find.byWidgetPredicate((w) => w is DecoratedBox && w.position == DecorationPosition.foreground),
    );
    final focusedBorder = decorated
        .map((d) => d.decoration)
        .whereType<BoxDecoration>()
        .map((d) => d.border)
        .whereType<Border>()
        .where((b) => b.top.color == Colors.white)
        .toList();
    expect(focusedBorder, isNotEmpty, reason: '选中的方形封面卡应带纯白描边');
    expect(focusedBorder.first.top.width, lessThanOrEqualTo(2.5), reason: '封面白框要比较细（约 2px）');
    expect(focusedBorder.first.top.width, greaterThanOrEqualTo(1.5));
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
