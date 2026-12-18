/// 飞牛音乐「探索」封面墙与顶部导航（经典 / 探索）的回归。
///
/// 钉死用户验收的几件事：
/// - 顶部导航：经典（原首页）/ 探索，键盘 ↑ 进导航、←→ 换页签、Enter 切换；
/// - 探索页随机抓封面池（随机页，不翻全库），去重、回退歌单/单曲；
/// - 竖列封面墙 8~10 列，奇数列向上、偶数列向下，列内无缝循环；
/// - 鼠标悬停/键盘选中：所在列暂停、卡片出现标题和右下白色播放钮；
///   鼠标离开恢复滚动；Enter / 点播放钮起播，点封面只选中不播；
/// - 四边暗角 + 边缘模糊效果层（IgnorePointer 不拦点击）。
library;

import 'dart:convert';
import 'dart:math';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:zerk_play/app/app_services.dart';
import 'package:zerk_play/l10n/l10n.dart';
import 'package:zerk_play/playback/music/music_player.dart';
import 'package:zerk_play/services/fnmusic/fn_music_api.dart';
import 'package:zerk_play/ui/pages/fn_music/fn_music_explore_page.dart';
import 'package:zerk_play/ui/pages/fn_music/fn_music_home_page.dart';
import 'package:zerk_play/ui/pages/fn_music/fn_music_player_page.dart';

Map<String, Object?> _song(int i, {String? title, String? coverId}) => {
  'guid': 't$i',
  'title': title ?? '歌曲$i',
  'duration': 200000,
  'isFavorite': false,
  'artists': [
    {'guid': 'a$i', 'name': '歌手$i'},
  ],
  'album': {'guid': 'al$i', 'name': '专辑$i'},
  'coverId': coverId ?? 'track_c$i',
  'codec': 'flac',
};

http.Response _ok([Object? data]) => http.Response.bytes(
  utf8.encode(jsonEncode({'code': 0, 'msg': '', 'data': data})),
  200,
  headers: {'content-type': 'application/json; charset=utf-8'},
);

/// 可配置的假音乐后端：专辑/歌单/单曲数量、专辑曲目数（供探索页起播用）。
class _Backend {
  _Backend({this.albums = 16, this.playlists = 0, this.songs = 0, this.songCover});

  final int albums;
  final int playlists;
  final int songs;

  /// 单曲的 coverId 生成：默认每首不同；传固定映射可模拟「同一专辑的多首
  /// 歌共用同一张专辑封面」。
  final String Function(int i)? songCover;
  final requests = <Uri>[];

  List<Map<String, Object?>> _albums() => [
    for (var i = 0; i < albums; i++)
      {
        'guid': 'al$i',
        'name': '专辑$i',
        'coverId': 'album_c$i',
        'artists': [
          {'guid': 'ar$i', 'name': '歌手$i'},
        ],
      },
  ];

  FnMusicApi build() {
    final client = MockClient((request) async {
      requests.add(request.url);
      final path = request.url.path;
      if (path.endsWith('/api/v1/album/list')) {
        final page = int.tryParse(request.url.queryParameters['page'] ?? '1') ?? 1;
        final size = int.tryParse(request.url.queryParameters['size'] ?? '100') ?? 100;
        final all = _albums();
        final start = (page - 1) * size;
        final slice = start >= all.length ? <Object?>[] : all.sublist(start, (start + size).clamp(0, all.length));
        return _ok({'list': slice, 'total': all.length});
      }
      if (path.endsWith('/api/v1/playlist/list')) {
        final all = [
          for (var i = 0; i < playlists; i++)
            {'guid': 'p$i', 'name': '歌单$i', 'coverId': 'playlist_c$i', 'trackCount': 10 + i, 'isDaily': true},
        ];
        return _ok({'list': all, 'total': all.length});
      }
      if (path.endsWith('/api/v1/track/list')) {
        final all = [
          for (var i = 0; i < songs; i++)
            _song(i + 1, title: '单曲${i + 1}', coverId: songCover?.call(i)),
        ];
        return _ok({'list': all, 'total': all.length});
      }
      if (path.endsWith('/api/v1/track/album-detail/list')) {
        return _ok({
          'list': [_song(1, title: '专辑曲目')],
          'total': 1,
        });
      }
      return _ok({'list': <Object?>[], 'total': 0});
    });
    return FnMusicApi(baseUrl: 'http://music.test:5666', client: client);
  }
}

Future<void> _pumpExplore(
  WidgetTester tester,
  FnMusicApi api, {
  required Future<void> Function(List<FnMusicSong>) onPlaySongs,
  VoidCallback? onFocusNav,
}) async {
  tester.view.physicalSize = const Size(2560, 1920);
  tester.view.devicePixelRatio = 2.0; // 1280×960 逻辑
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      locale: const Locale('zh'),
      supportedLocales: L10n.supportedLocales,
      localizationsDelegates: L10n.localizationsDelegates,
      home: FnMusicExplorePage(
        api: api,
        active: true,
        onPlaySongs: onPlaySongs,
        onFocusNav: onFocusNav ?? () {},
      ),
    ),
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
  SharedPreferences.setMockInitialValues(<String, Object>{});

  tearDown(() async {
    await MusicPlayer.instance.clear();
    MusicPlayer.instance.debugPinPosition(Duration.zero);
  });

  test('列滚动偏移：偶数列向上（偏移随时间增大）、奇数列向下，且按列长循环', () {
    // 向上：t 增大 → scroll 增大 → 内容被 -scroll 往上推。
    expect(
      exploreColumnOffset(phase: 100, dir: 1, speed: 20, time: 5, cycle: 1000),
      closeTo(200, 1e-6),
    );
    // 向下：t 增大 → scroll 减小（取模后从 0 绕到接近 cycle）→ 内容向下滚。
    expect(
      exploreColumnOffset(phase: 100, dir: -1, speed: 20, time: 5, cycle: 1000),
      closeTo(0, 1e-6),
    );
    // 再走 1 秒绕到列尾（向下滚动的样子）。
    expect(
      exploreColumnOffset(phase: 100, dir: -1, speed: 20, time: 6, cycle: 1000),
      closeTo(980, 1e-6),
    );
    // 循环：走满一圈回到同一点（无缝）。
    expect(
      exploreColumnOffset(phase: 100, dir: 1, speed: 20, time: 5 + 50, cycle: 1000),
      closeTo(200, 1e-6),
    );
  });

  test('exploreCovers：随机页抓专辑、过滤空封面、去重，最多 wanted 张', () async {
    final backend = _Backend(albums: 40);
    final api = backend.build();
    final covers = await api.exploreCovers(wanted: 10, random: Random(7));

    expect(covers, hasLength(10));
    expect(covers.every((c) => c.kind == FnMusicExploreKind.album), isTrue);
    expect(covers.every((c) => c.coverId.isNotEmpty), isTrue);
    expect(covers.map((c) => c.id).toSet().length, 10, reason: '不能有重复专辑');
    // 不能把整库都拉下来：只探了一次 total + 取了一页左右。
    final albumReqs = backend.requests.where((u) => u.path.endsWith('/api/v1/album/list')).length;
    expect(albumReqs, lessThanOrEqualTo(6), reason: '随机挑页，不翻全库');
    // 没有发歌单/单曲兜底请求。
    expect(backend.requests.any((u) => u.path.endsWith('/api/v1/playlist/list')), isFalse);
    expect(backend.requests.any((u) => u.path.endsWith('/api/v1/track/list')), isFalse);
  });

  test('exploreCovers：专辑抓不到时回退歌单、再回退单曲', () async {
    final playlistApi = _Backend(albums: 0, playlists: 5).build();
    final fromPlaylists = await playlistApi.exploreCovers(wanted: 10, random: Random(1));
    expect(fromPlaylists, hasLength(5));
    expect(fromPlaylists.every((c) => c.kind == FnMusicExploreKind.playlist), isTrue);
    expect(fromPlaylists.every((c) => c.coverId.startsWith('playlist_')), isTrue);

    final songApi = _Backend(albums: 0, playlists: 0, songs: 6).build();
    final fromSongs = await songApi.exploreCovers(wanted: 10, random: Random(1));
    expect(fromSongs, hasLength(6));
    expect(fromSongs.every((c) => c.kind == FnMusicExploreKind.song), isTrue);
    expect(fromSongs.every((c) => c.song != null), isTrue);
  });

  test('exploreCovers：同一张封面只出现一次（多首歌共用专辑封面/跨来源重复都去掉）', () async {
    // 10 首歌只有 3 张封面：不能因为单曲兜底把同一张专辑封面铺 10 遍。
    final dupSongs = _Backend(albums: 0, playlists: 0, songs: 10, songCover: (i) => 'album_c${i % 3}').build();
    final fromSongs = await dupSongs.exploreCovers(wanted: 50, random: Random(1));
    expect(fromSongs, hasLength(3));
    expect(fromSongs.map((c) => c.coverId).toSet(), {'album_c0', 'album_c1', 'album_c2'});

    // 专辑/歌单已占用的封面，单曲兜底不能再补一张同图的进来。
    final mixed = _Backend(
      albums: 3,
      playlists: 2,
      songs: 12,
      songCover: (i) => i.isEven ? 'album_c${i % 3}' : 'track_extra$i',
    ).build();
    final covers = await mixed.exploreCovers(wanted: 50, random: Random(1));
    final ids = covers.map((c) => c.coverId).toList();
    expect(ids.toSet().length, ids.length, reason: '封面池里不能有重复 coverId');
    expect(ids, containsAll(['album_c0', 'album_c1', 'album_c2', 'playlist_c0', 'playlist_c1']));
    // 角色不同也算重复，只留先入池的那张。
    expect(covers.where((c) => c.coverId.startsWith('album_')).length, 3);
  });

  testWidgets('探索页：8~10 列封面墙、奇列向上偶列向下、Ticker 启动、四边效果层存在', (tester) async {
    final api = _Backend(albums: 16).build();
    await _pumpExplore(tester, api, onPlaySongs: (_) async {});
    await tester.pumpAndSettle();

    final page = find.byType(FnMusicExplorePage);
    expect(page, findsOneWidget);
    final state = tester.state<FnMusicExplorePageState>(page);
    expect(state.debugCols, inInclusiveRange(8, 10), reason: '1920 宽设计稿下 8~10 列');
    expect(state.debugDirs.length, state.debugCols);
    for (var c = 0; c < state.debugCols; c++) {
      expect(state.debugDirs[c], c.isEven ? 1 : -1, reason: '第 $c 列：偶数列向上、奇数列向下');
    }
    expect(state.debugTickerStarted, isTrue, reason: '封面墙的滚动 Ticker 应启动');

    // 卡片确实铺出来了（列 0 第 0/1 张）。
    expect(find.byKey(const ValueKey('fnmusic-explore-tile-0-0')), findsOneWidget);
    expect(find.byKey(const ValueKey('fnmusic-explore-tile-0-1')), findsOneWidget);

    // 四边效果层：每条边 1 层磨砂（共 4 个 BackdropFilter，多了会拖垮每帧
    // 模糊开销）+ 暗角渐变；整层不能被点穿拦截。
    expect(
      find.descendant(of: page, matching: find.byType(BackdropFilter)),
      findsNWidgets(4),
      reason: '上下左右四条边各 1 层磨砂条带',
    );
    expect(find.byType(IgnorePointer), findsWidgets);
    await _drain(tester);
  });

  testWidgets('探索页：鼠标悬停出现标题和播放钮并暂停该列，移开恢复；点封面不播、点播放钮起播', (tester) async {
    final backend = _Backend(albums: 16);
    final api = backend.build();
    final played = <List<FnMusicSong>>[];
    await _pumpExplore(tester, api, onPlaySongs: (songs) async => played.add(songs));
    await tester.pumpAndSettle();

    final page = find.byType(FnMusicExplorePage);
    final state = tester.state<FnMusicExplorePageState>(page);
    state.enter();
    await tester.pumpAndSettle();
    await tester.pumpAndSettle();

    // 默认选中一张：出现播放钮。
    final explorePlayIcon = find.descendant(of: page, matching: find.byIcon(Icons.play_arrow_rounded));
    expect(explorePlayIcon, findsOneWidget, reason: '默认选中一张，应显示右下播放钮');
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'fnmusic-explore');
    final sel0 = state.debugSel!;
    expect(sel0, isNotNull);

    // 鼠标移到第 0 列第 1 张（列 0 的 items = 专辑0, 专辑8 → 第 1 张是「专辑8」）。
    final tile01 = find.byKey(const ValueKey('fnmusic-explore-tile-0-1'));
    final center = tester.getCenter(tile01);
    final g = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await g.addPointer(location: const Offset(2, 2));
    await g.moveTo(center);
    await tester.pumpAndSettle();

    expect(state.debugSel, (0, 1), reason: '悬停哪张就选中哪张');
    final picked = state.debugSelectedCover!;
    expect(find.text(picked.title), findsOneWidget, reason: '选中卡显示标题');
    expect(explorePlayIcon, findsOneWidget, reason: '选中卡右下显示白色播放钮');

    // 选中/悬停的列暂停：推进 1 秒，列 0（悬停+选中）与列 4（默认选中列还在选中过？
    // 已换成列 0 选中，列 4 恢复）——列 0 时间不变，列 1 正常走。
    final t0 = state.debugTimeOf(0);
    final t1 = state.debugTimeOf(1);
    state.debugAdvance(1.0);
    await tester.pump();
    expect(state.debugTimeOf(0), closeTo(t0, 1e-9), reason: '悬停/选中的列应暂停滚动');
    expect(state.debugTimeOf(1), closeTo(t1 + 1.0, 1e-9), reason: '其它列照常滚动');

    // 点封面（中心）：只选中，不播放。
    await tester.tapAt(center);
    await tester.pump();
    expect(played, isEmpty, reason: '点封面只选中，不直接播放');

    // 点右下播放钮：起播（拉专辑曲目 → 回调 onPlaySongs）。
    final playBtn = find.descendant(of: tile01, matching: find.byIcon(Icons.play_arrow_rounded));
    expect(playBtn, findsOneWidget);
    await tester.tap(playBtn);
    await tester.pumpAndSettle();
    expect(played, hasLength(1), reason: '点播放钮应起播');
    expect(played.first.first.title, '专辑曲目');
    final albumReq = backend.requests.where((u) => u.path.endsWith('/api/v1/track/album-detail/list')).toList();
    expect(albumReq, isNotEmpty);
    expect(albumReq.last.queryParameters['albumGUID'], picked.id, reason: '应播放选中的专辑（列 0 第 1 张）');

    // 鼠标移到列间缝隙：选中清掉、该列恢复滚动。
    await g.moveTo(const Offset(2, 500));
    await tester.pumpAndSettle();
    expect(state.debugSel, isNull, reason: '鼠标离开后选中样式消失');
    expect(explorePlayIcon, findsNothing);
    final t0b = state.debugTimeOf(0);
    state.debugAdvance(1.0);
    await tester.pump();
    expect(state.debugTimeOf(0), closeTo(t0b + 1.0, 1e-9), reason: '鼠标离开后列恢复滚动');
    await g.removePointer();
    await _drain(tester);
  });

  testWidgets('探索页：鼠标停在卡片缝隙/整列任意位置也能选中并显示标题与播放钮', (tester) async {
    final api = _Backend(albums: 16).build();
    await _pumpExplore(tester, api, onPlaySongs: (_) async {});
    await tester.pumpAndSettle();
    final page = find.byType(FnMusicExplorePage);
    final state = tester.state<FnMusicExplorePageState>(page);
    state.enter();
    await tester.pumpAndSettle();
    await tester.pumpAndSettle();

    final g = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await g.addPointer(location: const Offset(2, 2));
    await tester.pumpAndSettle();

    // 列 0 第 0 张与第 1 张之间的竖向缝隙：以前没有卡片 onEnter，悬停在这
    // 里永远不出标题/播放钮。
    final r0 = tester.getRect(find.byKey(const ValueKey('fnmusic-explore-tile-0-0')));
    final r1 = tester.getRect(find.byKey(const ValueKey('fnmusic-explore-tile-0-1')));
    final gapY = (r0.bottom + r1.top) / 2;
    // 用第 2、3 张之间的缝隙（在屏幕中部，避开顶部/底部暗角与底部播放条）。
    final r2 = tester.getRect(find.byKey(const ValueKey('fnmusic-explore-tile-0-2')));
    final r3 = tester.getRect(find.byKey(const ValueKey('fnmusic-explore-tile-0-3')));
    final midGapY = r2.bottom < r3.top ? (r2.bottom + r3.top) / 2 : gapY;
    await g.moveTo(Offset(r2.center.dx, midGapY));
    await tester.pumpAndSettle();

    expect(state.debugSel?.$1, 0, reason: '停在列 0 的缝隙里也要选中该列最接近的一张');
    expect(state.debugSelectedCover, isNotNull);
    expect(
      find.descendant(of: page, matching: find.byIcon(Icons.play_arrow_rounded)),
      findsOneWidget,
      reason: '缝隙悬停同样要出现播放钮',
    );
    expect(find.text(state.debugSelectedCover!.title), findsOneWidget, reason: '缝隙悬停也要显示标题');

    // 同一列内移动鼠标（不跨卡片边界也行）：选中跟着指针走。
    await g.moveTo(r2.center);
    await tester.pumpAndSettle();
    expect(state.debugSel, (0, 2));
    await g.moveTo(r0.center);
    await tester.pumpAndSettle();
    expect(state.debugSel, (0, 0));
    await g.removePointer();
    await _drain(tester);
  });

  testWidgets('探索页键盘：←→ 换列、↑↓ 换张，最上方再按 ↑ 把焦点交给顶部导航', (tester) async {
    final api = _Backend(albums: 16).build();
    var navCalls = 0;
    await _pumpExplore(tester, api, onPlaySongs: (_) async {}, onFocusNav: () => navCalls++);
    await tester.pumpAndSettle();
    final page = find.byType(FnMusicExplorePage);
    final state = tester.state<FnMusicExplorePageState>(page);
    state.enter();
    await tester.pumpAndSettle();
    await tester.pumpAndSettle();

    final start = state.debugSel!;
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    expect(state.debugSel!.$1, start.$1 + 1, reason: '→ 应换到右边一列里纵坐标最接近的卡');
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pumpAndSettle();
    expect(state.debugSel!.$1, start.$1);

    // 一直按 ↑ 到最上面，再按一次应回到顶部导航。
    final before = state.debugSel!;
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pumpAndSettle();
    expect(state.debugSel!.$2, before.$2 - 1, reason: '↑ 应移到同列上一张');
    var guard = 0;
    while (navCalls == 0 && guard++ < 30) {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pumpAndSettle();
    }
    expect(navCalls, 1, reason: '选中卡到最上方后 ↑ 应交给顶部导航');
    await _drain(tester);
  });

  testWidgets('首页顶部导航：经典/探索切换，探索页首次切过去才加载；漫游卡 ↑ 进导航，←→ 换页签，Enter 切页', (tester) async {
    final backend = _Backend(albums: 24);
    final services = await AppServices.create();
    services.debugAttachMusic(backend.build());
    tester.view.physicalSize = const Size(2560, 1920);
    tester.view.devicePixelRatio = 2.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('zh'),
        supportedLocales: L10n.supportedLocales,
        localizationsDelegates: L10n.localizationsDelegates,
        home: AppServicesScope(services: services, child: const FnMusicHomePage()),
      ),
    );
    await tester.pumpAndSettle();

    // 顶部导航两个页签都在，默认经典页；探索页还没构建/没发请求。
    expect(find.text('经典'), findsOneWidget);
    expect(find.text('探索'), findsOneWidget);
    expect(find.byWidgetPredicate((w) => w.runtimeType.toString() == 'MusicEntryCard'), findsWidgets);
    expect(find.byType(FnMusicExplorePage), findsNothing);
    final exploreFetchesBefore = backend.requests.where((u) => u.path.endsWith('/api/v1/album/list')).length;

    // 键盘：漫游卡 ↑ 进导航（当前经典页签），→ 到探索页签，Enter 切到探索页。
    FocusNode? roamNode;
    for (final e in find.byType(Focus).evaluate()) {
      final w = e.widget as Focus;
      if (w.focusNode?.debugLabel == 'fnmusic-roam-card') {
        roamNode = w.focusNode;
        break;
      }
    }
    expect(roamNode, isNotNull);
    roamNode!.requestFocus();
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pumpAndSettle();
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'fnmusic-nav-classic');
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'fnmusic-nav-explore');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    await tester.pumpAndSettle();
    await tester.pumpAndSettle();

    expect(find.byType(FnMusicExplorePage), findsOneWidget, reason: 'Enter 应切到探索页');
    expect(find.byWidgetPredicate((w) => w.runtimeType.toString() == 'MusicEntryCard'), findsNothing,
        reason: '经典页应被 Offstage 隐藏');
    expect(
      backend.requests.where((u) => u.path.endsWith('/api/v1/album/list')).length,
      greaterThan(exploreFetchesBefore),
      reason: '切到探索页才去拉随机封面池',
    );
    final exploreState = tester.state<FnMusicExplorePageState>(find.byType(FnMusicExplorePage));
    expect(exploreState.debugCols, inInclusiveRange(8, 10));
    expect(exploreState.debugSel, isNotNull, reason: '进入探索页默认选中一张');
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'fnmusic-explore');
    expect(
      find.descendant(of: find.byType(FnMusicExplorePage), matching: find.byIcon(Icons.play_arrow_rounded)),
      findsOneWidget,
    );

    // 探索页点播放：起播但不跳播放页（只更新底部悬浮条）。
    final albumReqBefore = backend.requests.where((u) => u.path.endsWith('/api/v1/track/album-detail/list')).length;
    await tester.tap(
      find.descendant(of: find.byType(FnMusicExplorePage), matching: find.byIcon(Icons.play_arrow_rounded)),
    );
    await tester.pumpAndSettle();
    expect(
      backend.requests.where((u) => u.path.endsWith('/api/v1/track/album-detail/list')).length,
      greaterThan(albumReqBefore),
      reason: '点播放钮应先拉专辑曲目起播',
    );
    expect(find.byType(FnMusicPlayerPage), findsNothing, reason: '探索页起播不应跳转到播放页');
    expect(find.byType(FnMusicExplorePage), findsOneWidget, reason: '应留在探索封面墙');

    // 鼠标点顶部「经典」切回原首页。
    await tester.tap(find.byKey(const ValueKey('fnmusic-tab-classic')));
    await tester.pumpAndSettle();
    expect(find.byWidgetPredicate((w) => w.runtimeType.toString() == 'MusicEntryCard'), findsWidgets);
    expect(find.byType(FnMusicExplorePage), findsNothing);
    await _drain(tester, services);
  });

  testWidgets('探索页：滚动越走越远后每一列仍然铺满卡片（列内容不能只存在一屏高）', (tester) async {
    // 回归：列外框被 Positioned 定成一屏高（tight 约束），里面的内容 SizedBox
    // 被压回一屏高、Stack 默认裁剪 → 每列只有第一屏的卡片存在，滚动偏移
    // 一旦超过一屏高整列就变黑，只剩最后一张被切一半。之前初始相位就能让
    // 一大半列直接黑屏（用户反馈「好多黑屏，封面不能同时显示」）。
    final backend = _Backend(albums: 120);
    final api = backend.build();
    tester.view.physicalSize = const Size(1920, 1080);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final key = GlobalKey();
    await tester.pumpWidget(
      RepaintBoundary(
        key: key,
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          locale: const Locale('zh'),
          supportedLocales: L10n.supportedLocales,
          localizationsDelegates: L10n.localizationsDelegates,
          home: FnMusicExplorePage(
            api: api,
            active: true,
            onPlaySongs: (_) async {},
            onFocusNav: () {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final page = find.byType(FnMusicExplorePage);
    final state = tester.state<FnMusicExplorePageState>(page);
    state.enter();
    await tester.pumpAndSettle();

    // 推进到足够远（速度 12~20 px/s，300 s ≈ 3600~6000 px，远超一屏）。
    state.debugAdvance(300);
    await tester.pump();

    // 逐列取屏幕中段像素：每列至少一半采样点不是墙底色（#0C0C12）。
    final cols = state.debugCols;
    expect(cols, inInclusiveRange(8, 10));
    final pitchX = 1920.0 / cols;
    final tile = (pitchX * 0.78).clamp(96.0, 200.0);
    late final List<int> data;
    await tester.runAsync(() async {
      final boundary = key.currentContext!.findRenderObject() as RenderRepaintBoundary;
      final img = await boundary.toImage(pixelRatio: 1.0);
      final bd = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
      data = bd!.buffer.asUint8List();
    });
    for (var c = 0; c < cols; c++) {
      final x = ((c + 0.5) * pitchX).round().clamp(0, 1919);
      final y0 = 260; // 避开顶部/底部暗角与导航
      final y1 = 820;
      var painted = 0;
      var total = 0;
      for (var y = y0; y <= y1; y += 10) {
        final o = (y * 1920 + x) * 4;
        final r = data[o], g = data[o + 1], b = data[o + 2];
        final isWall = (r - 12).abs() <= 3 && (g - 12).abs() <= 3 && (b - 18).abs() <= 3;
        total++;
        if (!isWall) painted++;
      }
      expect(tile, greaterThan(0));
      expect(
        painted / total,
        greaterThan(0.5),
        reason: '第 $c 列在滚动 300 s 后应有卡片铺满屏内（实际只有 $painted/$total 采样点有内容）',
      );
    }
    await _drain(tester);
  });

  testWidgets('探索页：滚动很远后屏幕下半部的卡片与播放钮仍能点中，指针变手型', (tester) async {
    // 回归：列内容放在 OverflowBox 里再被 Transform 平移，命中测试先过
    // RepaintBoundary/OverflowBox 自己的盒子（只有一屏高），平移后的内容坐标
    // 一超过一屏高就被判越界 → 下半屏卡片收不到点击、播放钮不亮手型
    // （用户反馈「有些封面能按播放，很多封面点了没反应」）。
    final backend = _Backend(albums: 40);
    final api = backend.build();
    final played = <List<FnMusicSong>>[];
    await _pumpExplore(tester, api, onPlaySongs: (songs) async => played.add(songs));
    await tester.pumpAndSettle();
    final page = find.byType(FnMusicExplorePage);
    final state = tester.state<FnMusicExplorePageState>(page);
    state.enter();
    await tester.pumpAndSettle();

    // 所有列都滚过一屏高（960），平移后的内容坐标远超列盒子高。
    state.debugAdvance(63.7);
    await tester.pump();

    final g = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await g.addPointer(location: const Offset(2, 2));
    await tester.pumpAndSettle();

    var checked = 0;
    for (var c = 0; c < state.debugCols; c++) {
      Finder? tile;
      Rect? rect;
      // 屏幕下半部（避开顶部导航与贴底播放条）的一张。
      for (var j = 0; j < 40; j++) {
        final f = find.byKey(ValueKey('fnmusic-explore-tile-$c-$j'));
        if (f.evaluate().isEmpty) continue;
        final r = tester.getRect(f);
        if (r.top > 520 && r.bottom < 820) {
          tile = f;
          rect = r;
          break;
        }
      }
      if (tile == null || rect == null) continue;
      checked++;

      // 悬停选中最接近的一张卡。
      await g.moveTo(rect.center);
      await tester.pumpAndSettle();
      expect(state.debugSel?.$1, c, reason: '列 $c 悬停应选中该列');
      final icon = find.descendant(of: tile, matching: find.byIcon(Icons.play_arrow_rounded));
      expect(icon, findsOneWidget, reason: '列 $c 选中卡应出现播放钮');

      // 挪到播放钮中心：命中链路里应有 cursor=click 的 MouseRegion（手型）。
      final btn = Offset(rect.right - 32, rect.bottom - 32);
      await g.moveTo(btn);
      await tester.pumpAndSettle();
      var clickCursor = false;
      for (final e in tester.hitTestOnBinding(btn).path) {
        final t = e.target;
        if (t is RenderMouseRegion && t.cursor == SystemMouseCursors.click) clickCursor = true;
      }
      expect(clickCursor, isTrue, reason: '列 $c 播放钮上指针应变手型（命中链里要有 click 区域）');

      // 点播放钮：起播。
      final before = played.length;
      await tester.tapAt(btn);
      await tester.pumpAndSettle();
      expect(played.length, before + 1, reason: '列 $c 滚动后点播放钮应起播');
      expect(backend.requests.any((u) => u.path.endsWith('/api/v1/track/album-detail/list')), isTrue);

      // 点封面中心：只选中不播。
      await g.moveTo(rect.center);
      await tester.pumpAndSettle();
      await tester.tapAt(rect.center);
      await tester.pumpAndSettle();
      expect(played.length, before + 1, reason: '列 $c 点封面不直接播放');
    }
    expect(checked, greaterThanOrEqualTo(2), reason: '至少验证到两张下半屏的卡');
    await g.removePointer();
    await _drain(tester);
  });
}
