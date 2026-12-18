import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show ImageFilter, TileMode;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

import '../../../core/log/app_log.dart';
import '../../../l10n/l10n.dart';
import '../../../services/fnmusic/fn_music_api.dart';
import '../../theme/tokens.dart';
import '../../widgets/common.dart';
import '../../widgets/net_image.dart';

/// 选中卡右下角播放钮的尺寸与内缩（与 `_ExploreTile` 的 `right/bottom: 10`
/// 一致；列内点击命中判定 [_playBtnRect] 也用这两个数，别各写一份）。
const double _explorePlayBtnSize = 44;
const double _explorePlayBtnInset = 10;

/// 列滚动偏移（像素）。[dir] = +1 向上滚、-1 向下滚；返回值恒在 `[0, cycle)`。
///
/// 单独提成纯函数：测试环境里 Ticker 第一帧就停表（否则 `pumpAndSettle`
/// 永远等不到静止），滚动方向只能靠这个函数验。
double exploreColumnOffset({
  required double phase,
  required double dir,
  required double speed,
  required double time,
  required double cycle,
}) {
  if (cycle <= 0) return 0;
  final raw = phase + dir * speed * time;
  return raw % cycle;
}

/// 飞牛音乐「探索」首页：全屏随机封面墙。
///
/// 参考酷狗音乐的概念页：竖列排布方形封面，奇数列向上滚、偶数列向下滚，
/// 列内首尾相接循环（复制列表 + 取模，无缝）；鼠标悬停或键盘选中某张封面
/// 时该列暂停，卡片底部浮出标题/歌手，右下角出现白色圆形播放按钮。窗口
/// 四边叠暗角 + 边缘模糊（见 [_ExploreEdgeFade]）。
///
/// 焦点模型：整页只有根节点一个 Focus（[_focusNode]），选中格是页面自己的
/// 状态（[_sel]），不走每张卡各自一个 FocusNode——封面墙有一两百张重复
/// 卡片，每张都挂 Focus 太重，且列在滚动，几何遍历也不可靠。
class FnMusicExplorePage extends StatefulWidget {
  const FnMusicExplorePage({
    super.key,
    required this.api,
    required this.active,
    required this.onPlaySongs,
    required this.onFocusNav,
  });

  final FnMusicApi api;

  /// 当前是否是激活的 Tab：未激活时不拉数据、不跑动画。
  final bool active;

  /// 起播一组歌（首页的 `_playAll`：起队列并打开播放页）。
  final Future<void> Function(List<FnMusicSong> songs) onPlaySongs;

  /// 选中卡已到最上面、再按 ↑ 时把焦点交给顶部导航栏。
  final VoidCallback onFocusNav;

  @override
  State<FnMusicExplorePage> createState() => FnMusicExplorePageState();
}

class _ExploreSel {
  const _ExploreSel(this.col, this.tile);
  final int col;
  final int tile;

  @override
  bool operator ==(Object other) => other is _ExploreSel && other.col == col && other.tile == tile;

  @override
  int get hashCode => Object.hash(col, tile);
}

class _ExploreColumn {
  _ExploreColumn({
    required this.index,
    required this.items,
    required this.dir,
    required this.speed,
    required this.phase,
    required this.cycle,
    required this.tiles,
  });

  final int index;

  /// 本列的独特封面（按全局池隔列取）。
  final List<FnMusicExploreCover> items;

  /// +1 向上滚，-1 向下滚（奇数列向上、偶数列向下）。
  final double dir;
  final double speed;

  /// 初始相位（像素，`[0, cycle)`），让各列错开。
  final double phase;
  final double cycle;

  /// 本列实际构建的卡片数（含循环复制）：保证内容高度 ≥ 视口高 + cycle。
  final int tiles;
}

class _ExploreWallLayout {
  _ExploreWallLayout({
    required this.width,
    required this.height,
    required this.cols,
    required this.tile,
    required this.pitchX,
    required this.pitchY,
    required this.columns,
  });

  final double width;
  final double height;
  final int cols;
  final double tile;
  final double pitchX;
  final double pitchY;
  final List<_ExploreColumn> columns;
}

class FnMusicExplorePageState extends State<FnMusicExplorePage> with SingleTickerProviderStateMixin {
  final FocusNode _focusNode = FocusNode(debugLabel: 'fnmusic-explore');
  late final Ticker _ticker;
  final ValueNotifier<int> _tick = ValueNotifier<int>(0);

  List<FnMusicExploreCover>? _covers;
  bool _busy = false;

  _ExploreWallLayout? _layout;

  /// 每列独立累计的时间（秒）：暂停一列不影响别的列，恢复也不跳。
  List<double> _colTime = List<double>.filled(12, 0);

  _ExploreSel? _sel;

  /// 当前选中是不是鼠标悬停选出来的：鼠标离开该列时要清掉并恢复滚动；
  /// 键盘选中的离开后保持。
  bool _selByPointer = false;

  /// 鼠标指针当前所在的列（-1 = 不在任何列上）。
  int _hoverCol = -1;

  /// 指针对准的当前选中卡播放钮：只有这时列接收点击才起播、光标才变手型。
  bool _hoverPlay = false;

  /// 正在拉取播放队列的封面 key（`kind:id`），该卡播放钮显示转圈。
  String? _playingKey;

  /// 切到本 Tab 时请求过把焦点放进墙里（数据/布局还没就绪就挂起）。
  bool _pendingEnter = false;
  bool _enterScheduled = false;

  Duration _lastTick = Duration.zero;
  bool _tickerStarted = false;

  /// 测试钩子：布局算出的列数（8~10）。
  @visibleForTesting
  int get debugCols => _layout?.cols ?? 0;

  /// 测试钩子：布局里每列的滚动方向（+1 向上、-1 向下）。
  @visibleForTesting
  List<int> get debugDirs => [for (final c in _layout?.columns ?? const <_ExploreColumn>[]) c.dir > 0 ? 1 : -1];

  /// 测试钩子：某列累计的动画时间（秒）。
  @visibleForTesting
  double debugTimeOf(int col) => _timeOf(col);

  /// 测试钩子：当前选中的（列, 卡序号）。
  @visibleForTesting
  (int, int)? get debugSel => _sel == null ? null : (_sel!.col, _sel!.tile);

  /// 测试钩子：当前选中的封面数据（标题/歌手/来源 id）。
  @visibleForTesting
  FnMusicExploreCover? get debugSelectedCover => _layout == null || _sel == null ? null : _coverOf(_layout!, _sel!);

  /// 测试钩子：Ticker 是否启动过（AutomatedTest 下第一帧就停表，只能验这个）。
  @visibleForTesting
  bool get debugTickerStarted => _tickerStarted;

  /// 测试钩子：手动推进动画（跳过 Ticker 直接走同一段累计逻辑）。
  @visibleForTesting
  void debugAdvance(double seconds) => _advance(seconds);


  @override
  void initState() {
    super.initState();
    _ticker = createTicker(_onTick);
    if (widget.active) _load();
  }

  @override
  void didUpdateWidget(covariant FnMusicExplorePage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.active && !oldWidget.active) {
      if (_covers == null && !_busy) {
        _load();
      } else {
        _syncTicker();
      }
      _maybeScheduleEnter();
    } else if (!widget.active && oldWidget.active) {
      _syncTicker();
    }
  }

  @override
  void dispose() {
    _ticker.dispose();
    _tick.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  // ---- data ---------------------------------------------------------------

  Future<void> _load() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final covers = await widget.api.exploreCovers(wanted: 120);
      if (!mounted) return;
      setState(() {
        _covers = covers;
        _busy = false;
        _sel = null;
        _hoverCol = -1;
        _hoverPlay = false;
        _selByPointer = false;
        _playingKey = null;
        _colTime = List<double>.filled(12, 0);
      });
      _syncTicker();
      _maybeScheduleEnter();
    } catch (e) {
      AppLog.write('[fnmusic] explore load failed: $e');
      if (!mounted) return;
      setState(() {
        _busy = false;
        _covers = null;
      });
    }
  }

  // ---- focus / selection --------------------------------------------------

  /// 首页切到探索 Tab（或从顶部导航按 ↓ 进来）时调用：把焦点放进墙里，
  /// 没有选中时默认选一张。
  void enter() {
    _pendingEnter = true;
    if (_covers == null) {
      if (!_busy) _load();
      return;
    }
    _maybeScheduleEnter();
  }

  void _maybeScheduleEnter() {
    if (!_pendingEnter || _enterScheduled) return;
    if (_layout == null && _covers != null) return; // 等 LayoutBuilder 算出布局
    _enterScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _enterScheduled = false;
      if (!mounted || !_pendingEnter) return;
      if (_layout == null) return;
      _finishEnter();
    });
    // addPostFrameCallback 本身不排帧；不补这一下的话，切页/数据到达后如果
    // 没有别的东西触发重绘，这个回调会一直挂着不执行。
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  void _finishEnter() {
    if (!mounted || !widget.active) {
      _pendingEnter = false;
      return;
    }
    _pendingEnter = false;
    if (!_focusNode.hasPrimaryFocus) _focusNode.requestFocus();
    final layout = _layout;
    if (layout != null && _sel == null) _selectDefault(layout);
  }

  void _selectDefault(_ExploreWallLayout layout) {
    final c = (layout.cols ~/ 2).clamp(0, layout.cols - 1);
    final col = layout.columns[c];
    final scroll = exploreColumnOffset(
      phase: col.phase,
      dir: col.dir,
      speed: col.speed,
      time: _timeOf(c),
      cycle: col.cycle,
    );
    final targetY = layout.height * 0.40;
    final j = ((targetY + scroll) / layout.pitchY).floor().clamp(0, col.tiles - 1);
    setState(() {
      _sel = _ExploreSel(c, j);
      _selByPointer = false;
    });
  }

  double _timeOf(int col) => col < _colTime.length ? _colTime[col] : 0;

  double _scrollOf(int col, _ExploreColumn c) => exploreColumnOffset(
        phase: c.phase,
        dir: c.dir,
        speed: c.speed,
        time: _timeOf(col),
        cycle: c.cycle,
      );

  /// 某列第 [tile] 张卡当前在视口里的中心 y。
  double _tileCenterY(_ExploreWallLayout l, int col, int tile) {
    final c = l.columns[col];
    return tile * l.pitchY - _scrollOf(col, c) + l.tile / 2;
  }

  bool _tileVisible(_ExploreWallLayout l, int col, int tile) {
    final c = l.columns[col];
    if (tile < 0 || tile >= c.tiles) return false;
    final cy = _tileCenterY(l, col, tile);
    return cy >= l.tile * 0.25 && cy <= l.height - l.tile * 0.25;
  }

  void _setSel(int col, int tile, {required bool byPointer}) {
    if (_sel == _ExploreSel(col, tile) && _selByPointer == byPointer) return;
    setState(() {
      _sel = _ExploreSel(col, tile);
      _selByPointer = byPointer;
    });
  }

  /// 列内纵坐标对应的卡片序号：按卡片间距中点为界取最近的一张（落在缝里
  /// 也有选中）。平移后卡片 j 在列内占 `[j*pitchY - off, j*pitchY - off + tile]`。
  int _tileAt(_ExploreWallLayout l, _ExploreColumn col, double localDy, double off) {
    final y = localDy + off;
    final halfGap = (l.pitchY - l.tile) / 2;
    var tile = ((y + halfGap) / l.pitchY).floor();
    if (tile < 0) tile = 0;
    if (tile >= col.tiles) tile = col.tiles - 1;
    return tile;
  }

  /// 卡片 [tile] 右下播放钮在**列内坐标**里的矩形（随滚动偏移 [off] 移动）。
  Rect _playBtnRect(_ExploreWallLayout l, double off, int tile) {
    final top = tile * l.pitchY - off;
    return Rect.fromLTWH(
      l.tile - _explorePlayBtnInset - _explorePlayBtnSize,
      top + l.tile - _explorePlayBtnInset - _explorePlayBtnSize,
      _explorePlayBtnSize,
      _explorePlayBtnSize,
    );
  }

  /// 鼠标在整列上移动（不是只在卡片上）：按纵坐标选中最接近的那张卡。
  ///
  /// 不能在每张卡的 MouseRegion.onEnter 里选——卡片之间有 28px+ 的缝，指针
  /// 落进缝里就永远不触发「选中」，表现成「鼠标移上去很多次都不出标题和
  /// 播放钮」。列整块监听 hover，按当前滚动偏移换算卡片序号；列在 hover
  /// 时是暂停的，所以选中的卡片不会从指针下面滑走。
  ///
  /// 光标也在这里定：指针对准当前选中卡的播放钮才变手型（[SystemMouseCursors.click]），
  /// 其余位置是普通箭头。手型必须挂在整列这个 MouseRegion 上——卡片/播放钮
  /// 自己的命中测试在滚动后够不到（见 [_onColTap]），挂在里面会出现「看着
  /// 是手型、挪一下就没了」或反过来。
  void _onColHover(int c, Offset local) {
    _hoverCol = c;
    final l = _layout;
    if (l == null || c < 0 || c >= l.columns.length) return;
    final col = l.columns[c];
    final off = _scrollOf(c, col);
    final tile = _tileAt(l, col, local.dy, off);
    final onPlay = _playBtnRect(l, off, tile).contains(local);
    if (!_focusNode.hasPrimaryFocus) _focusNode.requestFocus();
    if (_sel == _ExploreSel(c, tile) && _selByPointer && _hoverPlay == onPlay) return;
    setState(() {
      _sel = _ExploreSel(c, tile);
      _selByPointer = true;
      _hoverPlay = onPlay;
    });
  }

  void _onColExit(int c) {
    if (_hoverCol == c) _hoverCol = -1;
    if (_selByPointer && _sel?.col == c) {
      setState(() {
        _sel = null;
        _selByPointer = false;
        _hoverPlay = false;
      });
    } else if (_hoverPlay) {
      setState(() => _hoverPlay = false);
    }
  }

  /// 列内单击：点卡片只选中；点在选中卡右下播放钮上才起播。
  ///
  /// 命中判定不能交给卡片/播放钮自己的 GestureDetector：列内容放在
  /// OverflowBox 里再被 Transform.translate 平移，命中测试先过
  /// RepaintBoundary/OverflowBox 自己的盒子（只有视口高一屏），平移后的
  /// 「内容坐标」一超过一屏高就被判为越界返回 false——滚动越远，屏幕下半
  /// 部分的卡片整个收不到点击（现象：有的封面能按播放、有的不能，不能的
  /// 指针也不变手型）。所以点击由列外层 GestureDetector（opaque，覆盖整列
  /// 视口盒子）统一接，再按列内坐标换算卡片和播放钮，与滚动偏移严格一致。
  void _onColTap(int c, Offset local) {
    final l = _layout;
    if (l == null || c < 0 || c >= l.columns.length) return;
    if (!_focusNode.hasPrimaryFocus) _focusNode.requestFocus();
    final col = l.columns[c];
    final off = _scrollOf(c, col);
    final tile = _tileAt(l, col, local.dy, off);
    if (_playBtnRect(l, off, tile).contains(local)) {
      final cover = _coverOf(l, _ExploreSel(c, tile));
      if (cover != null) {
        unawaited(_playCover(cover));
        return;
      }
    }
    // 鼠标点击封面只选中（起播走右下播放钮）：仍算指针型选中，鼠标离开该列
    // 时选中样式消失、列恢复滚动。
    if (_sel == _ExploreSel(c, tile) && _selByPointer) return;
    setState(() {
      _sel = _ExploreSel(c, tile);
      _selByPointer = true;
    });
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    final l = _layout;
    if (l == null) return KeyEventResult.ignored;

    final up = key == LogicalKeyboardKey.arrowUp;
    final down = key == LogicalKeyboardKey.arrowDown;
    final left = key == LogicalKeyboardKey.arrowLeft;
    final right = key == LogicalKeyboardKey.arrowRight;

    if (up || down || left || right) {
      if (_sel == null) {
        // 还没选中：↓/←/→ 先选一张；↑ 直接去顶部导航。
        if (up) {
          widget.onFocusNav();
        } else {
          _selectDefault(l);
        }
        return KeyEventResult.handled;
      }
      if (left || right) {
        _moveHorizontal(l, left ? -1 : 1);
      } else if (down) {
        _moveVertical(l, 1);
      } else {
        if (!_moveVertical(l, -1)) widget.onFocusNav();
      }
      return KeyEventResult.handled;
    }

    if (key == LogicalKeyboardKey.enter ||
        key == LogicalKeyboardKey.numpadEnter ||
        key == LogicalKeyboardKey.select ||
        key == LogicalKeyboardKey.gameButtonA ||
        key == LogicalKeyboardKey.space) {
      if (_sel == null) {
        _selectDefault(l);
      } else {
        _playSelected(l);
      }
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  /// 同列上下移一张；到可视范围外返回 false（朝上时由调用方交给顶部导航）。
  bool _moveVertical(_ExploreWallLayout l, int dir) {
    final sel = _sel;
    if (sel == null) return false;
    final c = l.columns[sel.col];
    final next = sel.tile + dir;
    if (next < 0 || next >= c.tiles) return dir < 0 ? false : true;
    if (!_tileVisible(l, sel.col, next)) return dir < 0 ? false : true;
    _setSel(sel.col, next, byPointer: false);
    return true;
  }

  /// 换到相邻列里**屏幕纵坐标最接近当前所选**的那张（各列相位不同，不按
  /// 固定行号对）。
  void _moveHorizontal(_ExploreWallLayout l, int dc) {
    final sel = _sel;
    if (sel == null) return;
    final col = sel.col + dc;
    if (col < 0 || col >= l.cols) return;
    final curY = _tileCenterY(l, sel.col, sel.tile);
    final target = l.columns[col];
    int? best;
    var bestDy = double.infinity;
    for (var j = 0; j < target.tiles; j++) {
      if (!_tileVisible(l, col, j)) continue;
      final dy = (_tileCenterY(l, col, j) - curY).abs();
      if (dy < bestDy) {
        bestDy = dy;
        best = j;
      }
    }
    if (best == null) return;
    _setSel(col, best, byPointer: false);
  }

  FnMusicExploreCover? _coverOf(_ExploreWallLayout l, _ExploreSel sel) {
    if (sel.col < 0 || sel.col >= l.columns.length) return null;
    final col = l.columns[sel.col];
    if (col.items.isEmpty) return null;
    return col.items[sel.tile % col.items.length];
  }

  void _playSelected(_ExploreWallLayout l) {
    final sel = _sel;
    if (sel == null) return;
    final cover = _coverOf(l, sel);
    if (cover != null) unawaited(_playCover(cover));
  }

  Future<void> _playCover(FnMusicExploreCover cover) async {
    final key = '${cover.kind.name}:${cover.id}';
    if (_playingKey != null) return;
    setState(() => _playingKey = key);
    try {
      List<FnMusicSong> songs;
      switch (cover.kind) {
        case FnMusicExploreKind.album:
          songs = await widget.api.albumSongs(cover.id);
        case FnMusicExploreKind.playlist:
          songs = await widget.api.playlistSongs(cover.id);
        case FnMusicExploreKind.song:
          songs = cover.song != null ? [cover.song!] : const [];
      }
      if (!mounted) return;
      if (songs.isEmpty) {
        AppLog.write('[fnmusic] explore play empty: $key');
        return;
      }
      // 起播完成（队列就绪/失败）前卡片上的转圈一直保留：探索页不再跳播放页，
      // 用户靠这个转圈和底部悬浮条判断点击已经生效。
      await widget.onPlaySongs(songs);
    } catch (e) {
      AppLog.write('[fnmusic] explore play failed: $key $e');
    } finally {
      if (mounted && _playingKey == key) setState(() => _playingKey = null);
    }
  }

  // ---- animation ----------------------------------------------------------

  bool _isPaused(int c) => _hoverCol == c || (_sel != null && _sel!.col == c);

  void _syncTicker() {
    if (!mounted) return;
    final on = widget.active && _covers != null && _covers!.isNotEmpty;
    final reduceMotion = MediaQuery.maybeOf(context)?.disableAnimations ?? false;
    if (!on || reduceMotion) {
      if (_ticker.isActive) _ticker.stop();
      return;
    }
    if (!_ticker.isActive) {
      _lastTick = Duration.zero;
      _tickerStarted = true;
      _ticker.start();
    }
  }

  /// 推进动画：未暂停的列各自累计时间（暂停的列时间不动，恢复不跳）。
  void _advance(double dt) {
    final l = _layout;
    if (l == null || dt <= 0) return;
    if (_colTime.length < l.cols) {
      _colTime.addAll(List<double>.filled(l.cols - _colTime.length, 0));
    }
    var moved = false;
    for (var c = 0; c < l.cols; c++) {
      if (_isPaused(c)) continue;
      _colTime[c] += dt;
      moved = true;
    }
    if (moved) _tick.value++;
  }

  void _onTick(Duration elapsed) {
    if (_lastTick != Duration.zero) {
      final dt = ((elapsed - _lastTick).inMicroseconds / 1e6).clamp(0.0, 0.1);
      _lastTick = elapsed;
      _advance(dt);
    } else {
      _lastTick = elapsed;
    }
    // 测试环境停表：恒动动画会让 `pumpAndSettle` 永远等不到「没有待处理帧」。
    // 第一帧（只有记录起点的那个 tick）也要在这里停，否则永远等不到静止。
    if (SchedulerBinding.instance.runtimeType.toString().contains('AutomatedTest')) {
      _ticker.stop();
    }
  }

  // ---- layout -------------------------------------------------------------

  _ExploreWallLayout _layoutFor(Size size, List<FnMusicExploreCover> covers) {
    final cols = (size.width / 210).round().clamp(8, 10);
    final pitchX = size.width / cols;
    final tile = (pitchX * 0.78).clamp(96.0, 200.0);
    final gapY = math.max(28.0, tile * 0.26);
    final pitchY = tile + gapY;
    final columns = <_ExploreColumn>[];
    for (var c = 0; c < cols; c++) {
      final items = <FnMusicExploreCover>[];
      for (var i = c; i < covers.length; i += cols) {
        items.add(covers[i]);
      }
      if (items.isEmpty) items.add(covers[c % covers.length]);
      final cycle = items.length * pitchY;
      final tiles = ((size.height + cycle) / pitchY).ceil() + 1;
      // 奇数列（下标偶数）向上滚，偶数列向下滚；速度 12~20 px/s 错开。
      final dir = c.isEven ? 1.0 : -1.0;
      final speed = 12.0 + ((c * 5) % 9);
      final phase = ((c * 0.37) % 1.0) * cycle;
      columns.add(_ExploreColumn(
        index: c,
        items: items,
        dir: dir,
        speed: speed,
        phase: phase,
        cycle: cycle,
        tiles: tiles,
      ));
    }
    return _ExploreWallLayout(
      width: size.width,
      height: size.height,
      cols: cols,
      tile: tile,
      pitchX: pitchX,
      pitchY: pitchY,
      columns: columns,
    );
  }

  // ---- build --------------------------------------------------------------

  Widget _buildTile(_ExploreColumn col, int j, _ExploreWallLayout layout, Map<String, String> headers) {
    final cover = col.items[j % col.items.length];
    return Positioned(
      left: 0,
      top: j * layout.pitchY,
      width: layout.tile,
      height: layout.tile,
      child: _ExploreTile(
        key: ValueKey('fnmusic-explore-tile-${col.index}-$j'),
        cover: cover,
        size: layout.tile,
        coverUrl: widget.api.coverUrl(cover.coverId, size: 300),
        headers: headers,
        selected: _sel == _ExploreSel(col.index, j),
        playing: _playingKey == '${cover.kind.name}:${cover.id}',
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final covers = _covers;
    Widget body;
    if (covers == null) {
      body = Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (_busy)
              const CircularProgressIndicator(strokeWidth: 3)
            else ...[
              Text(l10n.musicEmpty, style: Zt.body.copyWith(decoration: TextDecoration.none)),
              const SizedBox(height: 20),
              TvButton(label: l10n.tryAgain, icon: Icons.refresh_rounded, onSelect: _load),
            ],
          ],
        ),
      );
    } else if (covers.isEmpty) {
      body = Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(l10n.musicEmpty, style: Zt.body.copyWith(decoration: TextDecoration.none)),
            const SizedBox(height: 20),
            TvButton(label: l10n.tryAgain, icon: Icons.refresh_rounded, onSelect: _load),
          ],
        ),
      );
    } else {
      body = LayoutBuilder(
        builder: (context, box) {
          final size = box.biggest;
          if (size.width <= 0 || size.height <= 0) return const SizedBox.shrink();
          final layout = _layoutFor(size, covers);
          _layout = layout;
          if (_colTime.length < layout.cols) {
            _colTime.addAll(List<double>.filled(layout.cols - _colTime.length, 0));
          }
          if (_hoverCol >= layout.cols) _hoverCol = -1;
          if (_sel != null && (_sel!.col >= layout.cols || _sel!.tile >= layout.columns[_sel!.col].tiles)) {
            _sel = null;
          }
          // 布局就绪了：之前 enter() 时还没布局的挂起请求现在补上。
          _maybeScheduleEnter();
          final headers = widget.api.coverHeaders();
          return ClipRect(
            child: Stack(
              fit: StackFit.expand,
              children: [
                const ColoredBox(color: ZtBackdrop.wall),
                for (final col in layout.columns)
                  Positioned(
                    left: col.index * layout.pitchX + (layout.pitchX - layout.tile) / 2,
                    top: 0,
                    width: layout.tile,
                    height: layout.height,
                    child: MouseRegion(
                      cursor: _hoverPlay ? SystemMouseCursors.click : SystemMouseCursors.basic,
                      onEnter: (e) => _onColHover(col.index, e.localPosition),
                      onHover: (e) => _onColHover(col.index, e.localPosition),
                      onExit: (_) => _onColExit(col.index),
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTapUp: (d) => _onColTap(col.index, d.localPosition),
                        child: ClipRect(
                          child: ValueListenableBuilder<int>(
                            valueListenable: _tick,
                            builder: (context, _, child) {
                              final off = exploreColumnOffset(
                                phase: col.phase,
                                dir: col.dir,
                                speed: col.speed,
                                time: _timeOf(col.index),
                                cycle: col.cycle,
                              );
                              return Transform.translate(offset: Offset(0, -off), child: child);
                            },
                            // 列外框被 Positioned 定成 layout.height（tight 约束），
                            // 直接放 SizedBox(height: 内容高) 会被压回一屏高，里面 Stack
                            // 默认裁剪 → 只有第一屏的卡片存在，滚过去就整列黑屏。
                            // OverflowBox 把内容按真实高度放开。
                            child: RepaintBoundary(
                              child: OverflowBox(
                                alignment: Alignment.topLeft,
                                minWidth: layout.tile,
                                maxWidth: layout.tile,
                                minHeight: col.tiles * layout.pitchY,
                                maxHeight: col.tiles * layout.pitchY,
                                child: SizedBox(
                                  width: layout.tile,
                                  height: col.tiles * layout.pitchY,
                                  child: Stack(children: [
                                    for (var j = 0; j < col.tiles; j++) _buildTile(col, j, layout, headers),
                                  ]),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                const Positioned.fill(child: IgnorePointer(child: _ExploreEdgeFade())),
              ],
            ),
          );
        },
      );
    }

    return Focus(
      focusNode: _focusNode,
      canRequestFocus: true,
      skipTraversal: true,
      onKeyEvent: _onKey,
      child: ColoredBox(color: ZtBackdrop.wall, child: body),
    );
  }
}

/// 探索页的底色（比应用底色更接近纯黑，像参考图那样让封面跳出来）。
abstract final class ZtBackdrop {
  static const wall = Color(0xFF0C0C12);
}

/// 一张封面卡：纯展示（封面、选中态标题/渐变、播放钮转圈）。点击与悬停命中
/// 都由列外层统一处理（见 `_onColTap` / `_onColHover`），卡片里不再挂手势。
class _ExploreTile extends StatelessWidget {
  const _ExploreTile({
    super.key,
    required this.cover,
    required this.size,
    required this.coverUrl,
    required this.headers,
    required this.selected,
    required this.playing,
  });

  final FnMusicExploreCover cover;
  final double size;
  final String coverUrl;
  final Map<String, String> headers;
  final bool selected;
  final bool playing;

  /// 封面还没加载出来（或加载失败）时的底色：按来源 id 取一个低饱和暗色，
  /// 整墙在冷启动/断网时也有色彩层次，不会是一片黑洞。
  static const _placeholderPalette = [
    Color(0xFF3A2C4F),
    Color(0xFF2C3E50),
    Color(0xFF4A3427),
    Color(0xFF2D4A3E),
    Color(0xFF4A2D3A),
    Color(0xFF3A3A2C),
    Color(0xFF2A3D5C),
    Color(0xFF5A3E2B),
  ];

  Color get _placeholderColor {
    var h = 0;
    for (final c in cover.id.codeUnits) {
      h = (h * 31 + c) & 0x7fffffff;
    }
    return _placeholderPalette[h % _placeholderPalette.length];
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final subtitle = cover.subtitle.isNotEmpty
        ? cover.subtitle
        : (cover.kind == FnMusicExploreKind.playlist && cover.trackCount > 0
            ? l10n.musicTrackCount(cover.trackCount)
            : '');
    final radius = BorderRadius.circular(10);
    final Widget image = coverUrl.isEmpty
        ? ColoredBox(
            color: Zc.surfaceHigh,
            child: const Center(child: Icon(Icons.album_rounded, size: 44, color: Zc.textMuted)),
          )
        : NetImage(
            url: Uri.parse(coverUrl),
            width: size,
            height: size,
            headers: headers,
            fallback: const ColoredBox(
              color: Zc.surfaceHigh,
              child: Center(child: Icon(Icons.album_rounded, size: 44, color: Zc.textMuted)),
            ),
          );

    return ClipRRect(
      borderRadius: radius,
      child: Stack(
        fit: StackFit.expand,
        children: [
          ColoredBox(color: _placeholderColor),
          image,
          if (selected) ...[
            // 底部压暗渐变，保证标题可读（参考图选中态）。
            const DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [Color(0x00000000), Color(0x00000000), Color(0xCC000000)],
                  stops: [0, 0.45, 1],
                ),
              ),
            ),
            Positioned(
              left: 12,
              right: 58,
              bottom: 12,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    cover.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Zt.label.copyWith(
                      fontSize: 17,
                      fontWeight: FontWeight.w700,
                      color: Colors.white,
                      decoration: TextDecoration.none,
                      decorationColor: Colors.transparent,
                    ),
                  ),
                  if (subtitle.isNotEmpty) ...[
                    const SizedBox(height: 2),
                    Text(
                      subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Zt.caption.copyWith(
                        fontSize: 13,
                        color: Colors.white70,
                        decoration: TextDecoration.none,
                        decorationColor: Colors.transparent,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            Positioned(
              right: _explorePlayBtnInset,
              bottom: _explorePlayBtnInset,
              child: Container(
                width: _explorePlayBtnSize,
                height: _explorePlayBtnSize,
                decoration: const BoxDecoration(
                  color: Colors.white,
                  shape: BoxShape.circle,
                  boxShadow: [BoxShadow(color: Color(0x66000000), blurRadius: 8, offset: Offset(0, 2))],
                ),
                alignment: Alignment.center,
                child: playing
                    ? const SizedBox(
                        width: 20,
                        height: 20,
                        child: CircularProgressIndicator(strokeWidth: 2.2, color: Colors.black87),
                      )
                    : const Icon(Icons.play_arrow_rounded, size: 30, color: Colors.black87),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// 窗口四边效果层：四边压暗的暗角渐变 + 贴边磨砂。
///
/// 性能（2.10.75 起）：每条边只留 **1 层** [BackdropFilter]（共 4 个）。
/// 之前每条边叠了 3 层不同半径的模糊条带来做「由外向内渐弱」（因为
/// ShaderMask 给 BackdropFilter 做 alpha 渐隐会把背景读成空层、模糊直接
/// 消失，测过），共 12 个 BackdropFilter。BackdropFilter 每帧都要把底下的
/// 画面（整面都在滚）重新拷一份做高斯模糊，12 个叠在一起 1440p 下光模糊
/// 就吃掉整帧预算，封面墙滚动一顿一顿的。现在每条边一层、sigma 取中间
/// 值，再用比模糊带稍大的暗角渐变把模糊带的内侧边界压在淡淡的暗色下，
/// 几乎看不出接缝；每帧要模糊的像素面积降到原来的 ~1/4。
///
/// 整层 [IgnorePointer]，不拦鼠标/点击；盖在封面墙之上、底部播放条与顶部
/// 导航之下。
class _ExploreEdgeFade extends StatelessWidget {
  const _ExploreEdgeFade();

  static const double _topH = 150;
  static const double _bottomH = 180;
  static const double _sideW = 96;

  /// 暗角渐变比磨砂带宽出去的那一截：让磨砂带的内侧硬边界落在暗角里。
  static const double _fadeOver = 56;
  static const double _sideOver = 40;

  static const double _sigma = 5.0;

  static const _dark = Color(0xFF07070B);

  /// 一条边的一层磨砂带。`tileMode: clamp` 比 decal 省（不用处理越界透明）。
  static Widget _blurBand() {
    return ClipRect(
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: _sigma, sigmaY: _sigma, tileMode: TileMode.clamp),
        child: const SizedBox.expand(),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    Widget darkGradient({required Alignment begin, required Alignment end, required List<double> stops, required List<Color> colors}) {
      return DecoratedBox(
        decoration: BoxDecoration(gradient: LinearGradient(begin: begin, end: end, colors: colors, stops: stops)),
      );
    }

    return Stack(
      fit: StackFit.expand,
      children: [
        // 1) 四边磨砂：每条边一层，先画，后面再压暗。
        Positioned(
          top: 0,
          left: 0,
          right: 0,
          height: _topH,
          child: _blurBand(),
        ),
        Positioned(
          bottom: 0,
          left: 0,
          right: 0,
          height: _bottomH,
          child: _blurBand(),
        ),
        Positioned(
          left: 0,
          top: 0,
          bottom: 0,
          width: _sideW,
          child: _blurBand(),
        ),
        Positioned(
          right: 0,
          top: 0,
          bottom: 0,
          width: _sideW,
          child: _blurBand(),
        ),
        // 2) 四边暗角（压到近黑，参考图底部/顶部最重）。比磨砂带略高，把
        //    磨砂带的内侧边界盖在暗角下；到磨砂带边沿时仍有约 0.2~0.3 的
        //    暗度，硬边界看不出来。
        Positioned(
          top: 0,
          left: 0,
          right: 0,
          height: _topH + _fadeOver,
          child: darkGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            stops: const [0, 0.5, 0.78, 1],
            colors: [
              _dark.withValues(alpha: 0.94),
              _dark.withValues(alpha: 0.62),
              _dark.withValues(alpha: 0.20),
              _dark.withValues(alpha: 0),
            ],
          ),
        ),
        Positioned(
          bottom: 0,
          left: 0,
          right: 0,
          height: _bottomH + _fadeOver,
          child: darkGradient(
            begin: Alignment.bottomCenter,
            end: Alignment.topCenter,
            stops: const [0, 0.48, 0.76, 1],
            colors: [
              _dark.withValues(alpha: 0.95),
              _dark.withValues(alpha: 0.62),
              _dark.withValues(alpha: 0.20),
              _dark.withValues(alpha: 0),
            ],
          ),
        ),
        Positioned(
          left: 0,
          top: 0,
          bottom: 0,
          width: _sideW + _sideOver,
          child: darkGradient(
            begin: Alignment.centerLeft,
            end: Alignment.centerRight,
            stops: const [0, 0.55, 1],
            colors: [
              _dark.withValues(alpha: 0.9),
              _dark.withValues(alpha: 0.35),
              _dark.withValues(alpha: 0),
            ],
          ),
        ),
        Positioned(
          right: 0,
          top: 0,
          bottom: 0,
          width: _sideW + _sideOver,
          child: darkGradient(
            begin: Alignment.centerRight,
            end: Alignment.centerLeft,
            stops: const [0, 0.55, 1],
            colors: [
              _dark.withValues(alpha: 0.9),
              _dark.withValues(alpha: 0.35),
              _dark.withValues(alpha: 0),
            ],
          ),
        ),
      ],
    );
  }
}
