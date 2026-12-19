import 'dart:async';
import 'dart:ui' show ImageFilter, TileMode;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderAbstractViewport;
import 'package:flutter/services.dart' show KeyDownEvent, KeyEvent, LogicalKeyboardKey;

import '../../../app/app_services.dart';
import '../../../core/log/app_log.dart';
import '../../../l10n/l10n.dart';
import '../../../playback/music/music_player.dart';
import '../../../services/fnmusic/fn_music_api.dart';
import '../../core/navigation.dart';
import '../../focus/focus_zone.dart';
import '../../focus/tv_focusable.dart';
import '../../theme/tokens.dart';
import '../../widgets/common.dart';
import '../../widgets/media_row.dart';
import '../../widgets/net_image.dart';
import '../../widgets/volume_control.dart';
import 'fn_music_detail_page.dart';
import 'fn_music_explore_page.dart';
import 'fn_music_library_page.dart';
import 'fn_music_player_page.dart';
import 'fn_music_sign_in_page.dart';
import 'lrc.dart';
import 'music_entry_card.dart';

/// 飞牛音乐首页：纵向一列 MediaRow（专辑/歌单/歌手/喜欢的歌曲/最近播放）。
///
/// 与影视首页的「一屏一行 + 海报舞台」不同：音乐没有 16:9 海报可铺，封面
/// 是方图，直接用资料库式的自由纵列就够了。行内横向是 MediaRow 的焦点区；
/// 行与行之间（以及末行 ↔ 悬浮条播放钮、首行 ↔ 顶部漫游卡）按行索引算，
/// 见 [FnMusicHomePage._pageKeys]——侧栏浮在左上、悬浮条在 Stack 另一层，
/// 几何遍历会把 Up 抢去侧栏或够不到悬浮条。
/// 顶部导航栏的两个页签：「经典」= 原来的首页，「探索」= 随机封面墙。
enum _MusicTab { classic, explore }

class FnMusicHomePage extends StatefulWidget {
  const FnMusicHomePage({super.key});

  @override
  State<FnMusicHomePage> createState() => _FnMusicHomePageState();
}

class _FnMusicHomePageState extends State<FnMusicHomePage> {
  /// 对外（语音指令）的开漫游入口：开始漫游并进播放页。返回值表示有没有
  /// 真的起播（roam-start 失败、或播放内核起不来时为 false）。
  Future<bool> playRoam() => _playRoam();

  /// initState 里登记的 AppServices 引用（dispose 时用来清 [musicHome]）。
  AppServices? _services;

  List<FnMusicAlbum>? _albums;

  /// 网页版首页的歌单区块读的就是服务端这几条在线歌单（每日推荐 / 猜你喜欢 /
  /// 热门推荐 / 榜单，带 isDaily 标记）。
  List<FnMusicPlaylist>? _playlists;
  List<FnMusicSong>? _favorites;
  List<FnMusicSong>? _recent;
  String? _error;
  bool _busy = false;

  /// 悬浮控制栏中间那一段显示「当前滚动歌词」用的时间轴。跟着当前曲走：
  /// 换歌就重新拉，拉到之前该段只留空。失败就当没有歌词，不打扰其它行。
  List<LrcLine> _lrc = const [];
  String _lrcFor = '';

  /// 行数据的改动都会触发它，播放页从队列返回后靠它刷新「正在播放」角标。
  final _nowPlaying = ValueNotifier<int>(0);

  /// 纵向滚动控制器：键盘焦点从最后一行交给底部悬浮条时，把焦点滚回可视区。
  final _scroll = ScrollController();

  /// 悬浮条第一颗（播放/暂停）与「漫游」封面墙：键盘上下贯通用。
  final _barPlayNode = FocusNode(debugLabel: 'fnmusic-bar-play');
  final _roamNode = FocusNode(debugLabel: 'fnmusic-roam-card');

  /// 悬浮条的按键导航：从左到右一排圆钮各自一颗焦点节点。
  /// 左右键沿「视觉顺序表」（[_barOrder]）走，不走 Flutter 几何遍历——悬浮条
  /// 在 Stack 另一层，几何搜索会跳去数据行/侧栏。置灰（canRequestFocus=false）
  /// 的会被跳过（没在放歌时只有循环模式还能用）。
  final _barPrevNode = FocusNode(debugLabel: 'fnmusic-bar-prev');
  final _barNextNode = FocusNode(debugLabel: 'fnmusic-bar-next');
  final _barCoverNode = FocusNode(debugLabel: 'fnmusic-bar-cover');
  final _barFavNode = FocusNode(debugLabel: 'fnmusic-bar-favorite');
  final _barRepeatNode = FocusNode(debugLabel: 'fnmusic-bar-repeat');
  final _barVolNode = FocusNode(debugLabel: 'fnmusic-bar-volume');
  final _barQueueNode = FocusNode(debugLabel: 'fnmusic-bar-queue');

  List<FocusNode> get _barAllNodes => [
    _barPrevNode,
    _barPlayNode,
    _barNextNode,
    _barCoverNode,
    _barFavNode,
    _barRepeatNode,
    _barVolNode,
    _barQueueNode,
  ];

  /// 悬浮条里此刻用的节点，按视觉顺序（上一首 → 播放 → 下一首 → 封面 →
  /// 收藏 → 循环 → 音量 → 队列）。可不可用只看节点是否挂在树里；圆钮的
  /// 置灰只影响「按了没反应」，不影响左右导航停上去（否则只有一首歌时
  /// 下一首/上一首会被 nodes 跳过，右移看起来像漏了一格）。
  List<FocusNode> _barOrder() => [
    for (final n in _barAllNodes)
      if (n.context != null) n,
  ];

  /// 行区（最近播放/歌单/喜欢/最近添加）的焦点区：上下跨行和「末行↓→悬浮条、
  /// 首行↑→漫游」都在这一个 zone 里按行索引算，不交给几何搜索（侧栏浮在
  /// 左上角，几何搜索会把 Up 抢去侧栏；悬浮条在视口底边之外也不会被选中）。
  final _rowsKey = GlobalKey(debugLabel: 'fnmusic-rows');

  /// 第 i 个数据行的 MediaRow.zoneKey（build 里对齐到当前行数）。
  final List<GlobalKey> _rowKeys = [];

  /// 顶部导航当前选中的页签。
  _MusicTab _tab = _MusicTab.classic;

  /// 探索页首次切过去才构建（免得经典页一进来就拉封面池）。
  bool _exploreBuilt = false;
  final _navClassicNode = FocusNode(debugLabel: 'fnmusic-nav-classic');
  final _navExploreNode = FocusNode(debugLabel: 'fnmusic-nav-explore');
  final GlobalKey<FnMusicExplorePageState> _exploreKey = GlobalKey<FnMusicExplorePageState>();

  @override
  void initState() {
    super.initState();
    // 语音「播放音乐」由 hub_control 通过 [AppServices.musicHome] 调用本页的
    // playRoam——和用户按「漫游」同一段代码。这里不依赖 context 的
    // InheritedWidget：AppServicesScope.read 在 initState 里本来就能读。
    // 这里拿一次存起来：dispose 里不能再查 InheritedWidget（元素已失活）。
    final services = AppServicesScope.read(context);
    _services = services;
    services.musicHome = this;
    AppLog.write('[fnmusic] home build rows-v1');
    MusicPlayer.instance.addListener(_bump);
    _syncLrc();
    WidgetsBinding.instance.addPostFrameCallback((_) => _reload());
  }

  @override
  void dispose() {
    MusicPlayer.instance.removeListener(_bump);
    if (identical(_services?.musicHome, this)) _services?.musicHome = null;
    _services = null;
    _nowPlaying.dispose();
    _scroll.dispose();
    _barPlayNode.dispose();
    _barPrevNode.dispose();
    _barNextNode.dispose();
    _barCoverNode.dispose();
    _barFavNode.dispose();
    _barRepeatNode.dispose();
    _barVolNode.dispose();
    _barQueueNode.dispose();
    _roamNode.dispose();
    _navClassicNode.dispose();
    _navExploreNode.dispose();
    super.dispose();
  }

  void _bump() {
    _syncLrc();
    _nowPlaying.value++;
  }

  /// 当前曲换了就拉它的歌词给悬浮条用；同一首不重复请求。
  ///
  /// 只在 [_bump]（播放器通知）和底部条的 didUpdateWidget 里调，两者都可能
  /// 发生在 build 阶段，所以这里不能 setState：改字段后丢给
  /// `_nowPlaying` 去重建底部条（它本身是 ValueListenableBuilder）。
  void _syncLrc() {
    final id = MusicPlayer.instance.current?.id ?? '';
    if (id == _lrcFor) return;
    _lrcFor = id;
    _lrc = const [];
    if (id.isEmpty) return;
    final api = AppServicesScope.read(context).music;
    if (api == null) return;
    unawaited(() async {
      try {
        final raw = await api.lyric(id);
        if (!mounted || _lrcFor != id) return;
        _lrc = parseLrc(raw);
        _nowPlaying.value++;
      } catch (e) {
        AppLog.write('[fnmusic] home lrc failed: $e');
      }
    }());
  }

  FnMusicApi get _api => AppServicesScope.read(context).music!;

  Future<void> _reload() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    final api = _api;
    // 顺序拉取：行一条条出现，不给同一台 NAS 叠六个并发。
    final albums = await _step(() => api.albumsPage(size: 24));
    if (!mounted) return;
    setState(() => _albums = albums);
    final playlists = await _step(api.playlists);
    if (!mounted) return;
    setState(() => _playlists = playlists);
    final favorites = await _step(() => api.favorites().then((l) => l.take(30).toList()));
    if (!mounted) return;
    setState(() => _favorites = favorites);
    final recent = await _step(() => api.recentPlayed(size: 30));
    if (!mounted) return;
    setState(() {
      _recent = recent;
      _busy = false;
    });
  }

  /// 单行失败不拖垮整页：该行置空跳过，其余行照常。
  Future<T?> _step<T>(Future<T> Function() task) async {
    try {
      return await task();
    } catch (e) {
      AppLog.write('[fnmusic] home row failed: $e');
      if (mounted) setState(() => _error ??= '$e');
      return null;
    }
  }

  // ---- actions ------------------------------------------------------------

  Future<void> _openSignIn() async {
    await Navigator.of(context).push(tvRoute(const FnMusicSignInPage(), name: 'fnmusic:signin'));
    if (mounted) _reload();
  }

  Future<void> _playAll(List<FnMusicSong> songs, {int index = 0, bool openPlayer = true}) async {
    final api = AppServicesScope.read(context).music;
    if (api == null || songs.isEmpty) return;
    if (!openPlayer) {
      // 原地起播（探索页）：不等流打开就返回，底部悬浮条随 MusicPlayer 的
      // 通知自己更新曲目/播放状态，也不推播放页。
      unawaited(MusicPlayer.instance.playQueue(songs, index: index, api: api));
      return;
    }
    await MusicPlayer.instance.playQueue(songs, index: index, api: api);
    if (!mounted) return;
    await Navigator.of(context, rootNavigator: true).push(tvRoute(const FnMusicPlayerPage(), name: 'fnmusic:player'));
  }

  /// 悬浮条主按钮：起播失败时变成重试，其余情况切换暂停/播放。
  void _togglePlayback() {
    final player = MusicPlayer.instance;
    unawaited(player.failed ? player.retry() : player.toggle());
  }

  void _openAlbum(FnMusicAlbum a) =>
      Navigator.of(context).push(tvRoute(FnMusicDetailPage.album(a), name: 'fnmusic:album:${a.id}'));

  void _openPlaylist(FnMusicPlaylist p) =>
      Navigator.of(context).push(tvRoute(FnMusicDetailPage.playlist(p), name: 'fnmusic:playlist:${p.id}'));

  /// 打开播放页：在「探索」页签下进去的是探索版（全屏动效舞台 + 左侧效果列表），
  /// 经典页签维持原来的播放页（封面模糊背景）。
  void _openPlayer() => Navigator.of(context, rootNavigator: true).push(
        tvRoute(FnMusicPlayerPage(effects: _tab == _MusicTab.explore), name: 'fnmusic:player'),
      );

  void _openLibrary(FnMusicLibraryKind kind) =>
      Navigator.of(context).push(tvRoute(FnMusicLibraryPage(kind: kind), name: 'fnmusic:library:${kind.name}'));

  /// 漫游：服务端 roam-start 给一首当前曲和下一次要带的 roamId，之后每首
  /// 都由 [MusicPlayer.startRoam] 在播完时调 roam-next 向服务端要（不是把
  /// 这一首当单曲队列循环——那只会一直放同一首）。
  Future<bool> _playRoam() async {
    final api = AppServicesScope.read(context).music;
    if (api == null) return false;
    final roam = await api.roamStart();
    if (!mounted) return false;
    if (roam == null) {
      AppLog.write('[fnmusic] roam-start returned nothing');
      return false;
    }
    final ok = await MusicPlayer.instance.startRoam(roam, api: api);
    if (!ok || !mounted) return false;
    unawaited(
      Navigator.of(context, rootNavigator: true).push(tvRoute(const FnMusicPlayerPage(), name: 'fnmusic:player')),
    );
    return true;
  }

  /// 收藏页的「立即播放」：拉一份收藏直接起播。
  Future<void> _playFavorites() async {
    final api = AppServicesScope.read(context).music;
    if (api == null) return;
    final songs = await _step(() => api.favorites().then((l) => l.take(100).toList()));
    if (!mounted || songs == null || songs.isEmpty) return;
    await _playAll(songs);
  }

  /// 最近播放页的「立即播放」。
  Future<void> _playRecent() async {
    final api = AppServicesScope.read(context).music;
    if (api == null) return;
    final songs = await _step(() => api.recentPlayed(size: 100));
    if (!mounted || songs == null || songs.isEmpty) return;
    await _playAll(songs);
  }

  /// 最近添加页的「立即播放」：按创建时间倒序取最新 100 首。
  Future<void> _playRecentlyAdded() async {
    final api = AppServicesScope.read(context).music;
    if (api == null) return;
    final songs = await _step(api.songs);
    if (!mounted || songs == null || songs.isEmpty) return;
    await _playAll(songs.take(100).toList());
  }

  /// 键盘焦点从行区跳到悬浮条 / 漫游卡后，把目标滚回可视区（悬浮条贴底、
  /// 漫游卡贴顶）：跳过去以后目标不会被悬浮条压住。
  void _revealNode(FocusNode node, {bool preferBottom = false, double topPad = 20}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !node.hasFocus) return;
      final target = node.context?.findRenderObject();
      if (target == null || !target.attached) return;
      final viewport = RenderAbstractViewport.maybeOf(target);
      if (viewport == null) return;
      final position = _scroll.position;
      final reveal = viewport.getOffsetToReveal(target, preferBottom ? 1.0 : 0.0).offset;
      final to = (preferBottom ? reveal - position.viewportDimension + 132 : reveal - topPad).clamp(
        position.minScrollExtent,
        position.maxScrollExtent,
      );
      if ((to - position.pixels).abs() > 0.5) {
        position.animateTo(to, duration: const Duration(milliseconds: 240), curve: Curves.easeOutCubic);
      }
    });
  }

  /// 最后一行按 ↓：焦点交给悬浮条的播放/暂停圆钮（没歌置灰时它就不可聚焦）。
  void _focusBarPlay() {
    if (!_barPlayNode.canRequestFocus) return;
    _barPlayNode.requestFocus();
    _revealNode(_barPlayNode, preferBottom: true);
  }

  /// 悬浮条里左右移动：在可用按钮的顺序表里走到前/后一颗，到头不动。
  void _moveInBar(int dir) {
    final order = _barOrder();
    if (order.isEmpty) return;
    var cur = -1;
    for (var i = 0; i < order.length; i++) {
      if (order[i].hasFocus) {
        cur = i;
        break;
      }
    }
    if (cur < 0) return;
    final next = (cur + dir).clamp(0, order.length - 1);
    if (next == cur) return;
    order[next].requestFocus();
  }

  /// 第一行按 ↑：焦点交给顶部「漫游」入口卡。
  ///
  /// 入口卡在列表**外面**（[Column] 顶部固定，不随数据行滚动），所以从
  /// 滚下去的末行回漫游时得先把列表滚回顶端，否则入口卡到不了视口里。
  void _focusRoam() {
    if (!_roamNode.canRequestFocus) return;
    _roamNode.requestFocus();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final position = _scroll.position;
      if (position.pixels > 0.5) {
        position.animateTo(0, duration: const Duration(milliseconds: 240), curve: Curves.easeOutCubic);
      }
    });
  }

  /// 把键盘交给第 [i] 个数据行（0 = 最近播放……），保持该行上次记得的卡片。
  void _focusRow(int i) {
    if (i < 0 || i >= _rowKeys.length) return;
    final zone = FocusZone.nodeOf(_rowKeys[i]);
    if (zone == null) return;
    ZoneNavigator.enter(zone);
    // 行在纵向滚动区里：焦点落在行内后把整行滚回可视区（贴顶 24）。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final target = zone.context?.findRenderObject();
      if (target == null || !target.attached) return;
      final viewport = RenderAbstractViewport.maybeOf(target);
      if (viewport == null) return;
      final position = _scroll.position;
      // 入口行在滚动区外面：目标行看起来的位置 = 滚动内容坐标 + _entryRowH。
      final reveal = viewport.getOffsetToReveal(target, 0.0).offset + _entryRowH - 12;
      final to = reveal.clamp(position.minScrollExtent, position.maxScrollExtent);
      if ((to - position.pixels).abs() > 0.5) {
        position.animateTo(to, duration: const Duration(milliseconds: 240), curve: Curves.easeOutCubic);
      }
    });
  }

  /// 键盘上下跨行按行索引算，不交给几何搜索：
  /// - 行在纵向滚动区里，焦点离开视口后 reveal 有延迟，几何 rect 可能是旧的；
  /// - 侧栏浮在左上，`Up` 几何搜索容易选到侧栏图标；
  /// - 悬浮条贴底但它在 Stack 的另一层，不在行 zone 的相邻区里。
  /// 规则：数据行里 ↑ 到上一行（没有就回漫游卡）、↓ 到下一行（末行就交给
  /// 悬浮条播放/暂停圆钮）；悬浮条播放圆钮上 ↑ 也回漫游卡。
  KeyEventResult _pageKeys(KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    final up = key == LogicalKeyboardKey.arrowUp;
    final down = key == LogicalKeyboardKey.arrowDown;
    final left = key == LogicalKeyboardKey.arrowLeft;
    final right = key == LogicalKeyboardKey.arrowRight;

    // 悬浮条里：左右在圆钮之间按视觉顺序走，↑ 回行区（回漫游卡或最近一行）。
    var inBar = false;
    for (final n in _barAllNodes) {
      if (n.hasFocus) {
        inBar = true;
        break;
      }
    }
    if (inBar) {
      if (left || right) {
        _moveInBar(left ? -1 : 1);
        return KeyEventResult.handled;
      }
      // 悬浮条 ↑ 回「漫游」卡。↓ 不处理：音量钮展开了要留给它自己调音量
      // （VolumeControl.onKey 先于这里被调）。
      if (up) {
        // 探索页里从播放条 ↑ 回封面墙（经典页仍回漫游卡）。
        if (_tab == _MusicTab.explore) {
          _enterTabContent();
        } else {
          _focusRoam();
        }
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }

    if (!up && !down) return KeyEventResult.ignored;
    if (_roamNode.hasFocus) return KeyEventResult.ignored;

    // 焦点必须在行区内才接管（别处的 Focus 气泡也会走到这里）。
    final primary = FocusManager.instance.primaryFocus;
    final rowsZone = FocusZone.nodeOf(_rowsKey);
    if (primary == null || rowsZone == null) return KeyEventResult.ignored;
    var inRows = false;
    for (FocusNode? n = primary; n != null; n = n.parent) {
      if (n == rowsZone) {
        inRows = true;
        break;
      }
    }
    if (!inRows) return KeyEventResult.ignored;

    // 当前在第几行：往上找最近的 row zone。
    int current = -1;
    for (var i = 0; i < _rowKeys.length; i++) {
      final z = FocusZone.nodeOf(_rowKeys[i]);
      if (z == null) continue;
      for (FocusNode? n = primary; n != null; n = n.parent) {
        if (n == z) {
          current = i;
          break;
        }
      }
      if (current >= 0) break;
    }
    if (current < 0) return KeyEventResult.ignored;

    final next = current + (up ? -1 : 1);
    if (next >= 0 && next < _rowKeys.length) {
      _focusRow(next);
      return KeyEventResult.handled;
    }
    if (down) {
      // 最后一行 ↓ → 悬浮条播放/暂停圆钮（它可聚焦时）。
      if (_barPlayNode.canRequestFocus) {
        _focusBarPlay();
        return KeyEventResult.handled;
      }
      return KeyEventResult.handled;
    }
    // 第一行 ↑ → 漫游入口卡。
    _focusRoam();
    return KeyEventResult.handled;
  }

  // ---- 顶部导航 / 切换 ------------------------------------------------------

  /// 切换页签：切完把焦点交给目标页内容（探索墙 / 漫游卡），键盘能直接操作。
  void _switchTab(_MusicTab t) {
    if (_tab == t) {
      _enterTabContent();
      return;
    }
    setState(() {
      _tab = t;
      if (t == _MusicTab.explore) _exploreBuilt = true;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _enterTabContent();
    });
  }

  void _enterTabContent() {
    if (_tab == _MusicTab.explore) {
      _exploreKey.currentState?.enter();
    } else if (_roamNode.canRequestFocus) {
      _roamNode.requestFocus();
    }
  }

  /// 把焦点交给顶部导航栏当前页签（经典页漫游卡 ↑、探索墙最上方按 ↑、播放条 ↑ 也走这里）。
  void _focusNav() {
    final node = _tab == _MusicTab.explore ? _navExploreNode : _navClassicNode;
    if (node.canRequestFocus) node.requestFocus();
  }

  /// 导航栏按键：←/→ 在两个页签间移动，↓ 回到当前页内容；确认键由
  /// TvFocusable 走 onSelect 切页。
  KeyEventResult _navKeys(KeyEvent event, _MusicTab self) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.arrowLeft || key == LogicalKeyboardKey.arrowRight) {
      final other = self == _MusicTab.classic ? _navExploreNode : _navClassicNode;
      if (other.canRequestFocus) other.requestFocus();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowDown) {
      _enterTabContent();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  Widget _topNav(L10n l10n) {
    Widget tab(_MusicTab t, FocusNode node, String label, Key key) {
      final selected = _tab == t;
      return TvFocusable(
        focusNode: node,
        onKey: (e) => _navKeys(e, t),
        onSelect: () => _switchTab(t),
        builder: (context, focused) => AnimatedContainer(
          key: key,
          duration: Zm.fast,
          curve: Zm.curve,
          padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 6),
          decoration: BoxDecoration(
            color: selected ? Colors.white : (focused ? Colors.white.withValues(alpha: 0.16) : Colors.transparent),
            borderRadius: BorderRadius.circular(999),
            border: Border.all(
              color: selected ? Colors.transparent : Colors.white.withValues(alpha: focused ? 0.55 : 0.10),
              width: 1,
            ),
          ),
          child: Text(
            label,
            style: Zt.label.copyWith(
              fontSize: 16,
              color: selected ? Colors.black : Colors.white.withValues(alpha: focused ? 1 : 0.86),
              decoration: TextDecoration.none,
              decorationColor: Colors.transparent,
            ),
          ),
        ),
      );
    }

    return Container(
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: const Color(0x73000000),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: Colors.white.withValues(alpha: 0.08), width: 1),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          tab(_MusicTab.classic, _navClassicNode, l10n.musicTabClassic, const ValueKey('fnmusic-tab-classic')),
          const SizedBox(width: 4),
          tab(_MusicTab.explore, _navExploreNode, l10n.musicTabExplore, const ValueKey('fnmusic-tab-explore')),
        ],
      ),
    );
  }

  // ---- build ---------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final services = AppServicesScope.of(context);
    if (!services.musicSignedIn) {
      return ColoredBox(
        color: Zc.background,
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(l10n.musicConnectTitle, style: Zt.title),
              const SizedBox(height: 12),
              Text(l10n.musicConnectHint, style: Zt.body.copyWith(color: Zc.textMuted)),
              const SizedBox(height: 28),
              TvButton(label: l10n.signIn, icon: Icons.music_note_rounded, onSelect: _openSignIn, autofocus: true),
            ],
          ),
        ),
      );
    }

    // 行顺序按用户验收要求固定：继续播放（最近播放） → 歌单（网页版首页
    // 的在线歌单） → 喜欢的歌曲 → 最近添加（专辑）。各行互不依赖，只有
    // 数据到了才出现；还在拉的行不占位，所以某行灰掉时其余行顺次上移。
    // 顶部四入口（网页版首页同款）：漫游 / 收藏 / 最近播放 / 最近添加。
    // 漫游卡的封面拼贴取「最近添加」那批专辑的封面（首页本来就拉了）。
    // 入口行固定在列表**外面**：下面的数据行滚动时入口卡（尤其漫游卡）不动，
    // 键盘从末行 ↑ 回漫游卡永远落在同一点，不会被滚出的列表带走。
    final mosaic = <String>[
      for (final a in _albums ?? const <FnMusicAlbum>[])
        if (a.coverId.isNotEmpty) _api.coverUrl(a.coverId, size: 300),
    ];
    final rows = <Widget>[];
    // 行区（一个 FocusZone 包住全部数据行）：行按索引排，上下跨行由页面级
    // Focus.onKeyEvent（[_pageKeys]）算，理由见那里。_rowKeys[i] 是第 i 个
    // 数据行的 MediaRow.zoneKey（行数变化时重新对齐），骨架行不算行。
    // 数据行先算行数、对齐 key，再建 MediaRow（zoneKey 必须建之前就拿到）。
    final recent = _recent;
    final favorites = _favorites;
    final albums = _albums;
    final dailyPlaylists = _playlists?.where((p) => p.isDaily).toList();
    final hasRecent = recent != null && recent.isNotEmpty;
    final hasPlaylists = dailyPlaylists != null && dailyPlaylists.isNotEmpty;
    final hasFavorites = favorites != null && favorites.isNotEmpty;
    final hasAlbums = albums != null && albums.isNotEmpty;
    final rowCount = (hasRecent ? 1 : 0) + (hasPlaylists ? 1 : 0) + (hasFavorites ? 1 : 0) + (hasAlbums ? 1 : 0);
    while (_rowKeys.length < rowCount) {
      _rowKeys.add(GlobalKey(debugLabel: 'fnmusic-row-${_rowKeys.length}'));
    }
    if (_rowKeys.length > rowCount) _rowKeys.removeRange(rowCount, _rowKeys.length);
    final dataRows = <Widget>[];
    var ri = 0;
    if (recent != null && recent.isNotEmpty) {
      dataRows.add(_trackRow(l10n.musicRecentPlayed, recent, zoneKey: _rowKeys[ri++]));
    }
    if (dailyPlaylists != null && dailyPlaylists.isNotEmpty) {
      dataRows.add(_playlistRow(dailyPlaylists, zoneKey: _rowKeys[ri++]));
    }
    if (favorites != null && favorites.isNotEmpty) {
      dataRows.add(_trackRow(l10n.musicFavorites, favorites, zoneKey: _rowKeys[ri++]));
    }
    if (albums != null && albums.isNotEmpty) {
      dataRows.add(_albumRow(l10n.musicRecentAlbums, albums, zoneKey: _rowKeys[ri++]));
    }

    if (rowCount > 0) {
      // zone 自身不接键：键由包在整页外面的 Focus.onKeyEvent 统一拦（见 build
      // 的 Focus(onKeyEvent: _pageKeys)），因为 MediaRow 内部还有自己的
      // FocusZone，keys 要冒到这里的父级才收得到。
      rows.add(
        FocusZone(
          key: _rowsKey,
          debugLabel: 'fnmusic-rows',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: dataRows,
          ),
        ),
      );
    } else if (_busy) {
      rows.add(const SkeletonRow(cardWidth: _cardW, cardHeight: _cardW + 64));
    }

    // 空态（没数据或还在拉）：居中一块提示 + 重试按钮；有行时走下面的
    // 「贴窗口底」布局。
    final emptyState = Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (_busy) const CircularProgressIndicator(strokeWidth: 3) else Text(l10n.musicEmpty, style: Zt.body),
          const SizedBox(height: 20),
          TvButton(label: l10n.tryAgain, icon: Icons.refresh_rounded, onSelect: _reload),
        ],
      ),
    );

    // 经典页内容（原首页整页，不含底部悬浮条——悬浮条提到外层两页共用）。
    final classicBody = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        ValueListenableBuilder<int>(
          valueListenable: _nowPlaying,
          builder: (context, _, _) => _entryRow(mosaic),
        ),
        // 数据行：放不下就滚；放得下（如 1080p 四行数据）时把行排到
        // 窗口底（末行贴底、悬浮条浮在它上面）。卡片显隐由 Focus 动画
        // 做（卡片本身在 Focus 下面，带 padding/对齐，外框量出来会比
        // 列表底多出几像素，所以末行留 14px 余量保证全在窗口内）。
        Expanded(
          child: rows.isEmpty
              ? emptyState
              : LayoutBuilder(
                  builder: (context, box) => SingleChildScrollView(
                    controller: _scroll,
                    child: ConstrainedBox(
                      constraints: BoxConstraints(minHeight: box.maxHeight),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisAlignment: MainAxisAlignment.end,
                        children: rows,
                      ),
                    ),
                  ),
                ),
        ),
        const SizedBox(height: 12),
      ],
    );

    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: (_, event) => _pageKeys(event),
      child: ColoredBox(
        color: Zc.background,
        child: Stack(
          children: [
            Positioned.fill(
              child: Stack(
                fit: StackFit.expand,
                children: [
                  // 经典页（原首页）：未选中时 Offstage 保留状态（滚动位置/焦点记忆）。
                  Offstage(
                    offstage: _tab != _MusicTab.classic,
                    child: TickerMode(enabled: _tab == _MusicTab.classic, child: classicBody),
                  ),
                  // 探索页：首次切过去才构建，未选中时保留已抓到的封面池。
                  if (_exploreBuilt)
                    Positioned.fill(
                      child: Offstage(
                        offstage: _tab != _MusicTab.explore,
                        child: TickerMode(
                          enabled: _tab == _MusicTab.explore,
                          child: FnMusicExplorePage(
                            key: _exploreKey,
                            api: _api,
                            active: _tab == _MusicTab.explore,
                            // 探索页直接原地起播：只更新底部悬浮条，不跳播放页。
                            onPlaySongs: (songs) => _playAll(songs, openPlayer: false),
                            onFocusNav: _focusNav,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
            // 顶部导航：经典 / 探索（居中胶囊，避开右上角时钟与左侧栏）。
            Positioned(
              left: 0,
              right: 0,
              top: 8,
              child: Center(child: _topNav(l10n)),
            ),
            // 悬浮播放条：贴底居中、盖在内容之上，始终显示（经典/探索共用）。
            Positioned(
              left: 0,
              right: 0,
              bottom: 18,
              child: Center(
                child: ValueListenableBuilder<int>(
                  valueListenable: _nowPlaying,
                  builder: (context, _, _) {
                    final player = MusicPlayer.instance;
                    final song = player.current;
                    return ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: _barMaxW),
                      child: _NowPlayingBar(
                        song: song,
                        api: _api,
                        player: player,
                        lrcLines: _lrc,
                        lrcFor: _lrcFor,
                        requestLrc: _syncLrc,
                        onToggle: song == null ? null : _togglePlayback,
                        onPrev: song != null && player.hasPrev
                            ? () => unawaited(MusicPlayer.instance.previous())
                            : null,
                        onNext: song != null && player.hasNext ? () => unawaited(MusicPlayer.instance.next()) : null,
                        onSeekEnd: (d) => MusicPlayer.instance.seekTo(d),
                        onFavorite: song == null ? null : () => unawaited(_toggleFavOf(song)),
                        onCycleRepeat: () => MusicPlayer.instance.cycleRepeat(),
                        onQueue: () => _openQueue(player),
                        onSelect: song == null ? null : _openPlayer,
                        playFocusNode: _barPlayNode,
                        prevFocusNode: _barPrevNode,
                        nextFocusNode: _barNextNode,
                        coverFocusNode: _barCoverNode,
                        favFocusNode: _barFavNode,
                        repeatFocusNode: _barRepeatNode,
                        volFocusNode: _barVolNode,
                        queueFocusNode: _barQueueNode,
                      ),
                    );
                  },
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 悬浮条的宽度上限（贴着窗口底边居中悬浮在内容之上）。
  static const _barMaxW = 1180.0;

  /// 悬浮条上的收藏：乐观更新后调服务端，失败回滚。
  Future<void> _toggleFavOf(FnMusicSong song) async {
    final api = AppServicesScope.read(context).music;
    if (api == null) return;
    final player = MusicPlayer.instance;
    final next = !song.favorite;
    player.patchFavorite(song.id, next);
    try {
      await api.setFavorite(song.id, next);
    } catch (e) {
      AppLog.write('[fnmusic] favorite failed: $e');
      player.patchFavorite(song.id, !next);
    }
  }

  /// 队列面板：底部弹出，列出当前队列并高亮正在播的那首。
  Future<void> _openQueue(MusicPlayer player) async {
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (context) => _QueueSheet(onPick: (i) => unawaited(player.playIndex(i))),
    );
  }

  static const _cardW = 140.0;

  /// 入口行：左边一张「漫游」大卡，右边三张（收藏 / 最近播放 / 最近添加）
  /// 并排。
  ///
  /// 用户要求「漫游那一行高度要增加一倍」：整行高度从 128 翻倍到 [_entryMaxH]
  /// （256），漫游大卡和右边三张小卡都按这个高度铺满（宽度按 224:240 等比，
  /// 但不超过各自分到的列宽；三张小卡是并排的，和原来一样四张横排，只是
  /// 整排高了一倍）。入口行总高恒为 [_entryRowH]，列表起点不随窗口宽度漂。
  ///
  /// 位置照旧从 [_entryTop]（52）开始：右上角时钟胶囊占 top 12~52、右缘
  /// 164 宽，入口行整体在时间下面。
  Widget _entryRow(List<String> mosaic) {
    final l10n = context.l10n;
    return Padding(
      padding: const EdgeInsets.only(top: _entryTop, right: 32),
      child: Padding(
        padding: const EdgeInsets.only(left: contentLeft),
        child: SizedBox(
          height: _entryMaxH,
          child: LayoutBuilder(
            builder: (context, box) {
              // 四张横排等分列：gap 16，每列 (总宽 - 3×16) / 4。卡按列宽等比
              // （224:240）算高，封顶 [_entryMaxH]（整行高度翻倍后的 256）；
              // 列宽不够铺满高度时卡会矮一截、贴顶（保持比例，不拉变形）。
              final colW = (box.maxWidth - _entryGap * 3) / 4;
              final h = (colW * 240 / 224).clamp(120.0, _entryMaxH);
              return Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: SizedBox(
                      width: colW,
                      height: _entryMaxH,
                      child: Align(
                        alignment: Alignment.topLeft,
                        child: SizedBox(
                          width: colW,
                          height: h,
                          child: MusicEntryCard(
                            title: l10n.musicRoam,
                            icon: Icons.explore_rounded,
                            variant: null,
                            mosaicUrls: mosaic,
                            mosaicHeaders: _api.coverHeaders(),
                            focusNode: _roamNode,
                            onKey: (event) {
                              if (event is KeyDownEvent && event.logicalKey == LogicalKeyboardKey.arrowDown) {
                                _focusRow(0);
                                return KeyEventResult.handled;
                              }
                              if (event is KeyDownEvent && event.logicalKey == LogicalKeyboardKey.arrowUp) {
                                _focusNav();
                                return KeyEventResult.handled;
                              }
                              return KeyEventResult.ignored;
                            },
                            onSelect: () => unawaited(_playRoam()),
                          ),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: _entryGap),
                  Expanded(
                    child: _entrySlot(
                      colW: colW,
                      cardH: h,
                      card: MusicEntryCard(
                        title: l10n.musicFavorites,
                        icon: Icons.favorite_rounded,
                        variant: MusicCardVariant.favorites,
                        onSelect: () => _openLibrary(FnMusicLibraryKind.favorites),
                        onPlay: () => unawaited(_playFavorites()),
                      ),
                    ),
                  ),
                  const SizedBox(width: _entryGap),
                  Expanded(
                    child: _entrySlot(
                      colW: colW,
                      cardH: h,
                      card: MusicEntryCard(
                        title: l10n.musicRecentPlayed,
                        icon: Icons.schedule_rounded,
                        variant: MusicCardVariant.recent,
                        onSelect: () => _openLibrary(FnMusicLibraryKind.recent),
                        onPlay: () => unawaited(_playRecent()),
                      ),
                    ),
                  ),
                  const SizedBox(width: _entryGap),
                  Expanded(
                    child: _entrySlot(
                      colW: colW,
                      cardH: h,
                      card: MusicEntryCard(
                        title: l10n.musicRecentAlbums,
                        icon: Icons.access_time_filled_rounded,
                        variant: MusicCardVariant.recentlyAdded,
                        onSelect: () => _openLibrary(FnMusicLibraryKind.albums),
                        onPlay: () => unawaited(_playRecentlyAdded()),
                      ),
                    ),
                  ),
                ],
              );
            },
          ),
        ),
      ),
    );
  }

  /// 一键入口卡的外框：整列宽 × 整行高，卡本身按等比算出的高度贴顶。
  Widget _entrySlot({required double colW, required double cardH, required Widget card}) => SizedBox(
    width: colW,
    height: _entryMaxH,
    child: Align(
      alignment: Alignment.topLeft,
      child: SizedBox(width: colW, height: cardH, child: card),
    ),
  );

  /// 入口行顶边：右上角时钟胶囊（top 12 高 40 → 底 52）正下方，整排入口
  /// 都在时间下面、不压住时间。
  static const _entryTop = 52.0;

  /// 入口卡之间的横向间距。
  static const _entryGap = 16.0;

  /// 入口行高度：原来 128，用户要求翻倍 → 256。
  static const _entryMaxH = 256.0;

  static const _entryRowH = _entryTop + _entryMaxH;

  Widget _albumRow(String title, List<FnMusicAlbum> items, {GlobalKey? zoneKey}) => MediaRow(
    title: title,
    zoneKey: zoneKey,
    titleGap: 12,
    height: _cardW + 56,
    itemCount: items.length,
    itemBuilder: (context, i) => Padding(
      padding: const EdgeInsets.only(top: 12),
      child: _SquareCard(
        title: items[i].name,
        subtitle: items[i].artist,
        coverUrl: _api.coverUrl(items[i].coverId, size: 600),
        headers: _api.coverHeaders(),
        autofocus: false,
        onSelect: () => _openAlbum(items[i]),
      ),
    ),
  );

  Widget _playlistRow(List<FnMusicPlaylist> items, {GlobalKey? zoneKey}) => MediaRow(
    title: context.l10n.musicPlaylists,
    zoneKey: zoneKey,
    titleGap: 12,
    height: _cardW + 56,
    itemCount: items.length,
    itemBuilder: (context, i) => Padding(
      padding: const EdgeInsets.only(top: 12),
      child: _SquareCard(
        title: items[i].name,
        subtitle: context.l10n.musicTrackCount(items[i].trackCount),
        coverUrl: _api.coverUrl(items[i].coverId, size: 600),
        headers: _api.coverHeaders(),
        icon: Icons.queue_music_rounded,
        onSelect: () => _openPlaylist(items[i]),
      ),
    ),
  );

  Widget _trackRow(String title, List<FnMusicSong> items, {GlobalKey? zoneKey}) => MediaRow(
    title: title,
    zoneKey: zoneKey,
    titleGap: 12,
    height: 90,
    itemCount: items.length,
    itemBuilder: (context, i) => Padding(
      padding: const EdgeInsets.only(top: 12),
      child: _TrackChip(
        song: items[i],
        coverUrl: _api.coverUrl(items[i].coverId, size: 600),
        headers: _api.coverHeaders(),
        onSelect: () => _playAll(items, index: i),
      ),
    ),
  );
}

/// 方形封面卡（专辑/歌单）。coverId 为空时画一个图标占位。
class _SquareCard extends StatelessWidget {
  const _SquareCard({
    required this.title,
    required this.subtitle,
    required this.coverUrl,
    required this.headers,
    required this.onSelect,
    this.icon,
    this.autofocus = false,
  });

  final String title;
  final String subtitle;
  final String coverUrl;
  final Map<String, String> headers;
  final VoidCallback onSelect;
  final IconData? icon;
  final bool autofocus;

  @override
  Widget build(BuildContext context) {
    const w = _FnMusicHomePageState._cardW;
    return TvFocusable(
      autofocus: autofocus,
      onSelect: onSelect,
      builder: (context, focused) => AnimatedScale(
        scale: focused ? 1.05 : 1,
        duration: Zm.fast,
        curve: Zm.curve,
        child: SizedBox(
          width: w,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              // 封面选中细白框（2px）：用 foregroundDecoration 画在封面之上，
              // 不占布局尺寸，行高/贴底位置都和没框时一样。
              DecoratedBox(
                position: DecorationPosition.foreground,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: focused ? Colors.white : Colors.transparent, width: 2),
                ),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(12),
                  child: SizedBox(
                    width: w,
                    height: w,
                    child: coverUrl.isEmpty
                        ? ColoredBox(
                            color: Zc.surfaceHigh,
                            child: Icon(icon ?? Icons.album_rounded, size: 52, color: Zc.textMuted),
                          )
                        : NetImage(url: Uri.parse(coverUrl), width: w, height: w, headers: headers),
                  ),
                ),
              ),
              const SizedBox(height: 7),
              Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Zt.label.copyWith(fontSize: 17, color: focused ? Colors.white : Zc.text),
              ),
              if (subtitle.isNotEmpty)
                Text(
                  subtitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Zt.caption.copyWith(fontSize: 14, color: Zc.textMuted),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 横向歌曲条：小封面 + 歌名/歌手。确认键从这一首起播整个队列。
class _TrackChip extends StatelessWidget {
  const _TrackChip({required this.song, required this.coverUrl, required this.headers, required this.onSelect});

  final FnMusicSong song;
  final String coverUrl;
  final Map<String, String> headers;
  final VoidCallback onSelect;

  @override
  Widget build(BuildContext context) {
    const w = 284.0;
    return TvFocusable(
      onSelect: onSelect,
      builder: (context, focused) => AnimatedContainer(
        duration: Zm.fast,
        curve: Zm.curve,
        width: w,
        height: 82,
        padding: const EdgeInsets.all(7),
        decoration: BoxDecoration(
          color: focused ? Colors.white.withValues(alpha: 0.14) : Colors.white.withValues(alpha: 0.05),
          borderRadius: BorderRadius.circular(16),
        ),
        child: Row(
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(10),
              child: SizedBox(
                width: 66,
                height: 66,
                child: coverUrl.isEmpty
                    ? ColoredBox(
                        color: Zc.surfaceHigh,
                        child: Icon(Icons.music_note_rounded, size: 28, color: Zc.textMuted),
                      )
                    : NetImage(url: Uri.parse(coverUrl), width: 66, height: 66, headers: headers),
              ),
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Text(
                    song.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Zt.label.copyWith(fontSize: 17),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    '${song.artist} · ${song.album}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Zt.caption.copyWith(fontSize: 14, color: Zc.textMuted),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 悬浮播放条：苹果「液体玻璃」质感——背景模糊 + 半透明白 + 细亮边，
/// 贴底居中悬浮在首页内容之上，**始终显示**：没有正在播放的歌时只把信息
/// 区留空、各按钮置灰，控制栏不会随播放状态出现/消失。
///
/// 从左到右：上一首 / 播放暂停 / 下一首 · 封面+曲名歌手（点进播放页）·
/// 进度（贯穿底部，含两端时间）· 收藏 / 循环模式 / 音量 / 队列。
class _NowPlayingBar extends StatefulWidget {
  const _NowPlayingBar({
    required this.song,
    required this.api,
    required this.player,
    required this.lrcLines,
    required this.lrcFor,
    required this.requestLrc,
    required this.onToggle,
    required this.onPrev,
    required this.onNext,
    required this.onSeekEnd,
    required this.onFavorite,
    required this.onCycleRepeat,
    required this.onQueue,
    required this.onSelect,
    this.playFocusNode,
    this.coverFocusNode,
    this.prevFocusNode,
    this.nextFocusNode,
    this.favFocusNode,
    this.repeatFocusNode,
    this.volFocusNode,
    this.queueFocusNode,
  });

  /// 当前曲；队列为空时为 null（控制栏仍在，只是不可操作）。
  final FnMusicSong? song;
  final FnMusicApi? api;
  final MusicPlayer player;

  /// 当前曲的歌词时间轴（首页状态换歌时重新拉）；为空时歌词段留空。
  final List<LrcLine> lrcLines;

  /// 封面块（封面+曲名歌手，点进播放页）的焦点节点。
  final FocusNode? coverFocusNode;

  /// 悬浮条上各圆钮的焦点节点（首页要做左右顺序导航，节点在首页持有）。
  final FocusNode? prevFocusNode;
  final FocusNode? nextFocusNode;
  final FocusNode? favFocusNode;
  final FocusNode? repeatFocusNode;
  final FocusNode? volFocusNode;
  final FocusNode? queueFocusNode;

  /// [lrcLines] 对应的曲目 id：和 [song] 对不上（刚换歌、歌词还在路上）时
  /// 不显示旧歌词，避免上一首的句子挂在新歌旁边。
  final String lrcFor;

  /// 发现 [lrcFor] 和 [song] 对不上时回调一次，让首页去拉新歌的歌词。
  /// 有些换歌路径（下一首、自然播完自动切）不经过首页的监听回调。
  final VoidCallback requestLrc;

  final VoidCallback? onToggle;
  final VoidCallback? onPrev;
  final VoidCallback? onNext;
  final ValueChanged<Duration> onSeekEnd;
  final VoidCallback? onFavorite;
  final VoidCallback onCycleRepeat;
  final VoidCallback onQueue;
  final VoidCallback? onSelect;

  /// 播放/暂停圆钮的焦点节点（首页拿它做上下贯通/左右顺序导航）。
  final FocusNode? playFocusNode;

  @override
  State<_NowPlayingBar> createState() => _NowPlayingBarState();
}

class _NowPlayingBarState extends State<_NowPlayingBar> {
  static const _radius = BorderRadius.all(Radius.circular(999));

  @override
  void initState() {
    super.initState();
    _checkLrc();
  }

  @override
  void didUpdateWidget(_NowPlayingBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    _checkLrc();
  }

  void _checkLrc() {
    final song = widget.song;
    if (song == null || song.id == widget.lrcFor) return;
    // 在帧回调里改父状态，别在 build/layout 阶段同步 setState。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) widget.requestLrc();
    });
  }

  /// 拖动进度时不让 position 回写，松手才真 seek。
  Duration? _scrubbing;

  Widget _glassCircle({
    required IconData icon,
    required VoidCallback? onSelect,
    bool primary = false,
    Color? color,
    bool enabled = true,
    FocusNode? focusNode,
    KeyEventResult Function(KeyEvent event)? onKey,
  }) {
    return TvFocusable(
      focusNode: focusNode,
      onKey: onKey,
      onSelect: enabled ? (onSelect ?? () {}) : null,
      builder: (context, focused) => AnimatedContainer(
        duration: Zm.fast,
        width: 54,
        height: 54,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: !enabled
              ? Colors.white.withValues(alpha: 0.03)
              : focused
              ? Colors.white.withValues(alpha: 0.30)
              : primary
              ? Colors.white.withValues(alpha: 0.18)
              : Colors.white.withValues(alpha: 0.08),
          border: Border.all(
            color: Colors.white.withValues(
              alpha: !enabled
                  ? 0.07
                  : focused
                  ? 0.55
                  : 0.16,
            ),
            width: 1.2,
          ),
        ),
        child: Icon(
          icon,
          size: primary ? 32 : 28,
          color: !enabled
              ? Colors.white.withValues(alpha: 0.25)
              : color ?? (focused ? Colors.white : Colors.white.withValues(alpha: 0.86)),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final song = widget.song;
    final hasSong = song != null;
    final api = widget.api;
    final player = widget.player;
    final cover = song == null ? '' : api?.coverUrl(song.coverId, size: 300) ?? '';
    final headers = api?.coverHeaders();
    final lrc = song != null && song.id == widget.lrcFor ? widget.lrcLines : const <LrcLine>[];
    final duration = song == null
        ? Duration.zero
        : player.effectiveDuration > Duration.zero
        ? player.effectiveDuration
        : Duration(seconds: song.duration.round());
    final raw = _scrubbing ?? player.position;
    final position = raw < Duration.zero
        ? Duration.zero
        : raw > duration
        ? duration
        : raw;
    final repeatIcon = switch (player.repeat) {
      MusicRepeat.all => Icons.repeat_rounded,
      MusicRepeat.one => Icons.repeat_one_rounded,
      MusicRepeat.shuffle => Icons.shuffle_rounded,
    };

    return ClipRRect(
      borderRadius: _radius,
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 24, sigmaY: 24, tileMode: TileMode.clamp),
        child: Container(
          height: 88,
          decoration: BoxDecoration(
            borderRadius: _radius,
            // 液体玻璃：上亮下暗的白膜，盖在模糊出来的封面上。
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [Colors.white.withValues(alpha: 0.17), Colors.white.withValues(alpha: 0.07)],
            ),
            border: Border.all(color: Colors.white.withValues(alpha: 0.20), width: 1.2),
            boxShadow: const [BoxShadow(color: Color(0x40000000), blurRadius: 30, offset: Offset(0, 12))],
          ),
          child: Stack(
            children: [
              Row(
                children: [
                  const SizedBox(width: 14),
                  _glassCircle(
                    icon: Icons.skip_previous_rounded,
                    onSelect: widget.onPrev,
                    enabled: hasSong && widget.onPrev != null,
                    focusNode: widget.prevFocusNode,
                  ),
                  const SizedBox(width: 8),
                  _glassCircle(
                    icon: !hasSong
                        ? Icons.play_arrow_rounded
                        : player.failed
                        ? Icons.refresh_rounded
                        : player.paused
                        ? Icons.play_arrow_rounded
                        : Icons.pause_rounded,
                    onSelect: widget.onToggle,
                    enabled: hasSong && widget.onToggle != null,
                    primary: true,
                    focusNode: widget.playFocusNode,
                  ),
                  const SizedBox(width: 8),
                  _glassCircle(
                    icon: Icons.skip_next_rounded,
                    onSelect: widget.onNext,
                    enabled: hasSong && widget.onNext != null,
                    focusNode: widget.nextFocusNode,
                  ),
                  const SizedBox(width: 18),
                  // 封面 + 曲名歌手：整块可点，进播放页；没歌时留空位保持布局稳定。
                  TvFocusable(
                    focusNode: widget.coverFocusNode,
                    onSelect: widget.onSelect,
                    builder: (context, focused) => AnimatedContainer(
                      duration: Zm.fast,
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(16),
                        color: focused && hasSong ? Colors.white.withValues(alpha: 0.14) : Colors.transparent,
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          ClipRRect(
                            borderRadius: BorderRadius.circular(14),
                            child: SizedBox(
                              width: 56,
                              height: 56,
                              child: !hasSong
                                  ? ColoredBox(
                                      color: Colors.white.withValues(alpha: 0.06),
                                      child: Icon(Icons.music_note_rounded, size: 28, color: Colors.white24),
                                    )
                                  : cover.isEmpty
                                  ? ColoredBox(
                                      color: Colors.white12,
                                      child: Icon(Icons.music_note_rounded, size: 28, color: Colors.white70),
                                    )
                                  : NetImage(url: Uri.parse(cover), headers: headers, width: 56, height: 56),
                            ),
                          ),
                          const SizedBox(width: 16),
                          ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 260),
                            child: Column(
                              mainAxisAlignment: MainAxisAlignment.center,
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  song?.title ?? '',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: Zt.label.copyWith(
                                    fontSize: 22,
                                    color: hasSong ? Colors.white : Colors.white24,
                                  ),
                                ),
                                const SizedBox(height: 3),
                                Text(
                                  song?.artist ?? '',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: Zt.caption.copyWith(
                                    fontSize: 16,
                                    color: hasSong ? Colors.white70 : Colors.white24,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  // 中间留给「当前滚动歌词」：把 Spacer 换成 Expanded 撑满
                  // 歌名块与时间之间的空隙，歌词靠这条约束自己裁。
                  Expanded(
                    child: Padding(
                      padding: const EdgeInsets.only(left: 18, right: 16),
                      child: _BarLyric(lines: lrc, player: player),
                    ),
                  ),
                  // 两端时间跟着进度走；窄窗口时先被挤掉的是这段文字，不影响按钮。
                  Text(_clock(position), style: Zt.caption.copyWith(fontSize: 15, color: Colors.white60)),
                  const SizedBox(width: 8),
                  Text(_clock(duration), style: Zt.caption.copyWith(fontSize: 15, color: Colors.white38)),
                  const SizedBox(width: 12),
                  _glassCircle(
                    icon: song?.favorite == true ? Icons.favorite_rounded : Icons.favorite_border_rounded,
                    onSelect: widget.onFavorite,
                    enabled: hasSong && widget.onFavorite != null,
                    color: song?.favorite == true ? const Color(0xFFFF5A76) : null,
                    focusNode: widget.favFocusNode,
                  ),
                  const SizedBox(width: 8),
                  _glassCircle(
                    icon: repeatIcon,
                    onSelect: widget.onCycleRepeat,
                    focusNode: widget.repeatFocusNode,
                  ),
                  const SizedBox(width: 8),
                  // 音量：与播放页同一个控件，尺寸收到 54 跟圆钮齐平；没歌时置灰。
                  // 展开的滑块向上弹（底在钮上面 10px），要高过整条控制栏，
                  // 不能被这条条按住的 ClipRRect 裁掉——VolumeControl 自己用
                  // 覆盖层（Overlay）画，见 volume_control.dart。
                  VolumeControl(
                    player: player,
                    size: 54,
                    iconSize: 28,
                    primary: true,
                    enabled: hasSong,
                    focusNode: widget.volFocusNode,
                  ),
                  const SizedBox(width: 8),
                  _glassCircle(
                    icon: Icons.queue_music_rounded,
                    onSelect: hasSong ? widget.onQueue : null,
                    enabled: hasSong,
                    focusNode: widget.queueFocusNode,
                  ),
                  const SizedBox(width: 16),
                ],
              ),
              // 贯穿底部的进度条：细、贴边，拖动/点击都直接 seek。
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: _BarSeek(
                  position: position,
                  duration: duration,
                  onScrub: (d) => setState(() => _scrubbing = d),
                  onScrubEnd: (d) {
                    setState(() => _scrubbing = null);
                    widget.onSeekEnd(d);
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  static String _clock(Duration d) {
    final m = d.inMinutes;
    final s = d.inSeconds % 60;
    return '$m:${s.toString().padLeft(2, '0')}';
  }
}

/// 播放条底部的贯穿进度条。高度只有 4px 但命中区撑到 22px，好点也好拖。
/// 焦点用亮度表达（放大 thumb 会把细条撑破），不做 reveal。
class _BarSeek extends StatefulWidget {
  const _BarSeek({required this.position, required this.duration, required this.onScrub, required this.onScrubEnd});

  final Duration position;
  final Duration duration;
  final ValueChanged<Duration> onScrub;
  final ValueChanged<Duration> onScrubEnd;

  @override
  State<_BarSeek> createState() => _BarSeekState();
}

class _BarSeekState extends State<_BarSeek> {
  double get _fraction => widget.duration <= Duration.zero
      ? 0.0
      : (widget.position.inMilliseconds / widget.duration.inMilliseconds).clamp(0.0, 1.0);

  void _pick(double dx, double width, {bool end = false}) {
    final total = widget.duration.inMilliseconds;
    if (total <= 0 || width <= 0) return;
    final f = (dx / width).clamp(0.0, 1.0);
    final d = Duration(milliseconds: (f * total).round());
    widget.onScrub(d);
    if (end) widget.onScrubEnd(d);
  }

  @override
  Widget build(BuildContext context) {
    return TvFocusable(
      reveal: false,
      onSelect: () {},
      builder: (context, focused) => LayoutBuilder(
        builder: (context, box) {
          final w = box.maxWidth;
          return GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapDown: (d) => _pick(d.localPosition.dx, w, end: true),
            onHorizontalDragUpdate: (d) => _pick(d.localPosition.dx, w),
            onHorizontalDragEnd: (_) {},
            child: SizedBox(
              height: 22,
              child: Stack(
                children: [
                  Positioned(
                    left: 0,
                    right: 0,
                    bottom: 0,
                    child: Container(height: 3, color: Colors.white.withValues(alpha: focused ? 0.22 : 0.14)),
                  ),
                  Positioned(
                    left: 0,
                    bottom: 0,
                    width: (w * _fraction).clamp(0.0, w),
                    child: Container(
                      height: 3,
                      decoration: BoxDecoration(
                        color: focused ? Colors.white : Colors.white.withValues(alpha: 0.85),
                        boxShadow: focused
                            ? [BoxShadow(color: Colors.white.withValues(alpha: 0.5), blurRadius: 10)]
                            : null,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}

/// 队列面板：底部弹出，列出当前队列，点一首直接跳过去。
/// 不做长按编辑/删除——队列就是「刚才那个列表」，保持它最简单。
class _QueueSheet extends StatelessWidget {
  const _QueueSheet({required this.onPick});

  final ValueChanged<int> onPick;

  @override
  Widget build(BuildContext context) {
    final player = MusicPlayer.instance;
    final api = AppServicesScope.of(context).music;
    final songs = player.queue;
    return ClipRRect(
      borderRadius: const BorderRadius.vertical(top: Radius.circular(26)),
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 26, sigmaY: 26, tileMode: TileMode.clamp),
        child: Container(
          height: MediaQuery.of(context).size.height * 0.62,
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [Colors.white.withValues(alpha: 0.14), Colors.white.withValues(alpha: 0.06)],
            ),
            border: Border(top: BorderSide(color: Colors.white.withValues(alpha: 0.20), width: 1.2)),
          ),
          child: Column(
            children: [
              const SizedBox(height: 14),
              Container(
                width: 46,
                height: 4,
                decoration: BoxDecoration(
                  color: Colors.white.withValues(alpha: 0.3),
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(28, 16, 28, 12),
                child: Row(
                  children: [
                    Text(context.l10n.musicQueue, style: Zt.title.copyWith(fontSize: 24, color: Colors.white)),
                    const SizedBox(width: 12),
                    Text(
                      context.l10n.musicTrackCount(songs.length),
                      style: Zt.caption.copyWith(fontSize: 16, color: Colors.white54),
                    ),
                  ],
                ),
              ),
              Expanded(
                child: ListView.builder(
                  padding: const EdgeInsets.only(bottom: 24),
                  itemCount: songs.length,
                  itemBuilder: (context, i) {
                    final song = songs[i];
                    final on = i == player.index;
                    final cover = api?.coverUrl(song.coverId, size: 200) ?? '';
                    return TvFocusable(
                      autofocus: on,
                      onSelect: () => onPick(i),
                      builder: (context, focused) => Container(
                        margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 3),
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(14),
                          color: focused
                              ? Colors.white.withValues(alpha: 0.16)
                              : on
                              ? Colors.white.withValues(alpha: 0.07)
                              : Colors.transparent,
                        ),
                        child: Row(
                          children: [
                            ClipRRect(
                              borderRadius: BorderRadius.circular(10),
                              child: SizedBox(
                                width: 48,
                                height: 48,
                                child: cover.isEmpty
                                    ? ColoredBox(
                                        color: Zc.surfaceHigh,
                                        child: Icon(Icons.music_note_rounded, size: 24, color: Zc.textMuted),
                                      )
                                    : NetImage(
                                        url: Uri.parse(cover),
                                        width: 48,
                                        height: 48,
                                        headers: api?.coverHeaders(),
                                      ),
                              ),
                            ),
                            const SizedBox(width: 14),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                mainAxisAlignment: MainAxisAlignment.center,
                                children: [
                                  Text(
                                    song.title,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: Zt.label.copyWith(
                                      fontSize: 20,
                                      color: on ? Colors.white : Colors.white.withValues(alpha: 0.88),
                                    ),
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    song.artist,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: Zt.caption.copyWith(fontSize: 16, color: Colors.white54),
                                  ),
                                ],
                              ),
                            ),
                            if (on)
                              Icon(Icons.graphic_eq_rounded, size: 26, color: Colors.white.withValues(alpha: 0.9)),
                          ],
                        ),
                      ),
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 悬浮控制栏中间的当前歌词：只显示正在唱的那一句（还没到第一句时显示
/// 第一句，纯作提示）。截断不加省略号、也不做跑马灯——用户要的是「现在
/// 滚到哪了」一眼能看出来，长句超出就裁掉，和旁边两行歌名歌手同样单行。
/// 换句时淡入切换；没有歌词时整段留空，不让控制栏布局跳动。
class _BarLyric extends StatelessWidget {
  const _BarLyric({required this.lines, required this.player});

  final List<LrcLine> lines;
  final MusicPlayer player;

  @override
  Widget build(BuildContext context) {
    if (lines.isEmpty) return const SizedBox.shrink();
    // 自己听播放器的进度时钟：父条只在「收藏/进度条拖动」这类状态变了才
    // 重建，换句不能指望它。只重建这一小段文字，不连带整条控制栏。
    return ValueListenableBuilder<Duration>(
      valueListenable: player.progressListenable,
      builder: (context, position, _) {
        var i = lrcIndexAt(lines, position);
        if (i < 0) i = 0;
        final text = lines[i].text.trim();
        return Center(
          heightFactor: 1,
          child: AnimatedSwitcher(
            duration: Zm.normal,
            switchInCurve: Zm.curve,
            switchOutCurve: Zm.curve,
            child: Text(
              text.isEmpty ? '···' : text,
              key: ValueKey(i),
              maxLines: 1,
              softWrap: false,
              overflow: TextOverflow.clip,
              style: Zt.label.copyWith(
                fontSize: 24,
                color: Colors.white.withValues(alpha: 0.92),
                shadows: const [Shadow(color: Color(0x66000000), blurRadius: 8, offset: Offset(0, 2))],
              ),
            ),
          ),
        );
      },
    );
  }
}
