import 'dart:async';
import 'dart:ui' show ImageFilter, TileMode;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show BoxParentData;
import 'package:flutter/services.dart';

import '../../playback/music/music_player.dart';
import '../focus/tv_focusable.dart';
import '../theme/tokens.dart';

/// 音量控制：圆钮 + 点开的竖向滑块。
///
/// 交互取两用的折中——遥控器/键盘只有「确定」和方向键：
/// - 确定键：弹出/收起滑块；
/// - 滑块展开时，确定键切换静音，上下键调音量；
/// - 鼠标：悬停即展开，直接拖滑块。
///
/// 滑块展开后，没在调音量、焦点也不在音量钮上，[autoHide] 后自动收起；
/// 鼠标悬停/焦点在按钮上/刚按过上下键/正在拖滑块都会重新计时。
///
/// 滑块画在 **Overlay** 里（不是钮的子树里）：首页悬浮条是一条 `ClipRRect`
/// 胶囊，画在钮里的弹层会被整条裁掉、或者压在数据行下面。挂到 Overlay 顶
/// 层后它盖在整页之上，位置按钮的实时矩形算（[dropUp] = false 往正上方弹，
/// 值为 true 时往正下方弹）。
///
/// 播放页和首页悬浮条共用，尺寸靠 [size] 调，别各自再画一份。
class VolumeControl extends StatefulWidget {
  const VolumeControl({
    super.key,
    required this.player,
    this.size = 56,
    this.iconSize = 26,
    this.primary = false,
    this.enabled = true,
    this.autoHide = const Duration(seconds: 3),
    this.focusNode,
    this.onKey,
    this.dropUp = false,
  });

  final MusicPlayer player;
  final double size;
  final double iconSize;

  /// 悬浮条用「玻璃圆胶囊」尺寸，播放页用实心圆钮，样式差异靠它区分。
  final bool primary;

  /// false 时置灰且不响应鼠标/焦点（首页悬浮条没歌在放时的状态）。
  final bool enabled;

  /// 滑块展开后的自动收起时间：这段时间内既没调音量、焦点也不在按钮上
  /// （也不在悬停/拖动滑块）就收起。零/负值表示不自动收。
  final Duration autoHide;

  /// 外部给的焦点节点（首页悬浮条要按顺序在圆钮间走、往上跳回行区，得拿到
  /// 这颗节点）。为空时控件自己建一颗 `volume-control`。
  final FocusNode? focusNode;

  /// 额外按键钩子（先于控件自带的 ↑/↓ 调音量调）。返回 ignored 会继续走默认。
  final KeyEventResult Function(KeyEvent event)? onKey;

  /// 弹层朝下展开（播放页底部那颗钮：上面是播放键/进度条，朝上弹会盖住它们）。
  /// 首页悬浮条用默认的朝上。
  final bool dropUp;

  @override
  State<VolumeControl> createState() => _VolumeControlState();
}

class _VolumeControlState extends State<VolumeControl> {
  bool _open = false;
  Timer? _closeTimer;
  bool _hover = false;
  bool _focused = false;
  bool _dragging = false;

  /// 音量钮自己的焦点节点（标了 debugLabel 方便测试/排查）。
  FocusNode? _ownNode;
  FocusNode get _node => widget.focusNode ?? (_ownNode ??= FocusNode(debugLabel: 'volume-control'));

  /// 音量钮的渲染盒：Overlay 里的弹层按这块矩形定位。
  final _anchorKey = GlobalKey();

  /// 弹层挂在 Overlay 上（不是钮的子树里）：见类注释。
  OverlayEntry? _entry;

  @override
  void dispose() {
    _closeTimer?.cancel();
    _removeEntry();
    _ownNode?.dispose();
    super.dispose();
  }

  bool get _wantsOpen => _hover || _focused || _dragging;

  /// 还需要开着就重新计时，否则立刻收起。悬停离开只给 260ms 缓冲（指针从
  /// 钮移到滑块途中不闪掉）；其余情况走 [VolumeControl.autoHide]。
  void _armClose() {
    _closeTimer?.cancel();
    _closeTimer = null;
    if (!_open) return;
    if (_wantsOpen) return;
    final wait = widget.autoHide;
    if (wait <= Duration.zero) return;
    _closeTimer = Timer(wait, () {
      if (!mounted) return;
      if (_wantsOpen) {
        _armClose();
        return;
      }
      _setOpen(false);
    });
  }

  /// 指针从钮挪到滑块的半路：只给很短缓冲，不把整个 autoHide 都重算。
  void _armHoverLeave() {
    _closeTimer?.cancel();
    _closeTimer = Timer(const Duration(milliseconds: 260), () {
      if (!mounted) return;
      if (_wantsOpen) return;
      _armClose();
    });
  }

  void _cancelClose() {
    _closeTimer?.cancel();
    _closeTimer = null;
  }

  void _toggleMute() {
    final p = widget.player;
    // 没歌在放时播放内核可能还是空的：setMuted 直接忽略，别让按钮看起来像坏了。
    if (!widget.enabled) return;
    p.setMuted(!p.muted);
  }

  void _nudge(int dir) {
    final p = widget.player;
    final next = (p.volume + dir * 0.05).clamp(0.0, 1.0);
    p.setVolume(next.toDouble());
    if (mounted) setState(() {});
    _armClose();
  }

  /// 自带按键：滑块展开时 ↑/↓ 调音量。外部钩子没吃（或没有钩子）才走这里；
  /// 处理了交给上层吞掉，没处理就返回 ignored 继续冒泡。
  void _fwdKey(KeyEvent event) {
    if (!_open || event is! KeyDownEvent) return;
    switch (event.logicalKey) {
      case LogicalKeyboardKey.arrowUp:
        _nudge(1);
        return;
      case LogicalKeyboardKey.arrowDown:
        _nudge(-1);
        return;
    }
  }

  // ---- 弹层（Overlay）----

  /// 钮的实时矩形（全局坐标），弹层贴着它摆。
  Rect? _anchorRect() {
    final ctx = _anchorKey.currentContext;
    if (ctx == null) return null;
    final box = ctx.findRenderObject();
    if (box is! RenderBox || !box.hasSize || !box.attached) return null;
    return box.localToGlobal(Offset.zero) & box.size;
  }

  void _setOpen(bool open) {
    if (_open == open) return;
    setState(() => _open = open);
    if (open) {
      _showEntry();
    } else {
      _removeEntry();
    }
  }

  void _showEntry() {
    if (_entry != null) return;
    final overlay = Overlay.maybeOf(context);
    if (overlay == null) return;
    _popAnchor = null;
    _popPos = null;
    _entry = OverlayEntry(builder: _buildEntry);
    overlay.insert(_entry!);
    _schedulePopFollow();
  }

  void _removeEntry() {
    final e = _entry;
    _entry = null;
    _popAnchor = null;
    _popPos = null;
    e?.remove();
    e?.dispose();
  }

  /// 钮挪了/窗口缩了/音量变了：弹层重画一遍（内容不多，直接整块重建）。
  void _markEntry() {
    final e = _entry;
    if (e == null || !e.mounted) return;
    e.markNeedsBuild();
  }

  // ---- 弹层定位：每帧量钮的实时矩形，弹层跟着钮摆（滚动/缩放都不会错位）----

  final _popKey = GlobalKey();
  Offset? _popPos;
  Rect? _popAnchor;
  bool _popScheduled = false;

  void _schedulePopFollow() {
    if (_popScheduled) return;
    _popScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _popScheduled = false;
      if (!mounted || _entry == null) return;
      final r = _anchorRect();
      if (r == null || !r.isFinite) return;
      if (_popAnchor == r) return;
      _popAnchor = r;
      // 弹层总高：上下 padding 16×2 + 数字 17 + 间隔 10 + 轨道 132；宽 52。
      const popH = 16.0 + 17 + 10 + 132 + 16;
      final top = widget.dropUp ? r.bottom + 10 : r.top - 10 - popH;
      final pos = Offset(r.center.dx - 26, top);
      if (_popPos != null && (_popPos! - pos).distance <= 0.5) return;
      _popPos = pos;
      // 已经是 RenderBox 的子级：直接改 BoxParentData.offset，下一帧就摆到位，
      // 不用再重建 OverlayEntry（重建会延迟一帧，钮动的时候看着像弹层在抖）。
      final box = _popKey.currentContext?.findRenderObject();
      if (box is RenderBox && box.attached) {
        final parent = box.parent;
        if (parent is RenderBox) {
          final origin = parent.localToGlobal(Offset.zero);
          final pd = box.parentData;
          if (pd is BoxParentData) {
            pd.offset = pos - origin;
            parent.markNeedsPaint();
            return;
          }
        }
      }
      _markEntry();
    });
  }

  /// 弹层内容（在 Overlay 里画：满屏 Stack，只占钮上方那一颗胶囊）。
  Widget _buildEntry(BuildContext overlayContext) {
    _schedulePopFollow();
    final pos = _popPos;
    return Stack(
      children: [
        if (pos != null)
          Positioned(
            left: pos.dx,
            top: pos.dy,
            width: 52,
            child: KeyedSubtree(
              key: _popKey,
              child: _VolumePopup(
                volume: widget.player.muted ? 0 : widget.player.volume,
                onChanged: (v) {
                  widget.player.setVolume(v);
                  _touched();
                  _markEntry();
                },
                onDragStart: () {
                  _dragging = true;
                  _cancelClose();
                },
                onDragEnd: () {
                  _dragging = false;
                  if (mounted) setState(() {});
                  _armClose();
                },
              ),
            ),
          ),
      ],
    );
  }

  void _touched() {
    _cancelClose();
    if (mounted) setState(() {});
    _markEntry();
  }

  IconData get _icon {
    final p = widget.player;
    if (p.muted || p.volume <= 0) return Icons.volume_off_rounded;
    if (p.volume < 0.4) return Icons.volume_down_rounded;
    return Icons.volume_up_rounded;
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.size;
    if (!widget.enabled) {
      return SizedBox(
        key: _anchorKey,
        width: s,
        height: s,
        child: DecoratedBox(
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: Colors.white.withValues(alpha: 0.03),
            border: Border.all(color: Colors.white.withValues(alpha: 0.07), width: 1.2),
          ),
          child: Icon(_icon, size: widget.iconSize, color: Colors.white.withValues(alpha: 0.25)),
        ),
      );
    }
    return MouseRegion(
      onEnter: (_) {
        if (!widget.enabled) return;
        _hover = true;
        _touched();
        if (!_open) _setOpen(true);
      },
      onExit: (_) {
        _hover = false;
        if (_focused || _dragging) return;
        if (_open) {
          _armHoverLeave();
        } else {
          _cancelClose();
        }
      },
      child: SizedBox(
        key: _anchorKey,
        width: s,
        height: s,
        child: Stack(
          clipBehavior: Clip.none,
          alignment: Alignment.center,
          children: [
            TvFocusable(
              focusNode: _node,
              onKey: (event) {
                final custom = widget.onKey?.call(event);
                if (custom != null && custom != KeyEventResult.ignored) return custom;
                _fwdKey(event);
                return KeyEventResult.ignored;
              },
              onFocusChange: (f) {
                _focused = f;
                if (f) {
                  _cancelClose();
                } else {
                  // 焦点离开音量钮（滑到别的按钮）就按 autoHide 倒计时收起。
                  _armClose();
                }
              },
              onSelect: () {
                // 未展开时先展开（遥控器第一下），已展开则切静音。
                if (!_open) {
                  _setOpen(true);
                  _armClose();
                } else {
                  _toggleMute();
                  _armClose();
                }
              },
              builder: (context, focused) => AnimatedContainer(
                duration: Zm.fast,
                width: s,
                height: s,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: focused
                      ? Colors.white.withValues(alpha: widget.primary ? 0.30 : 0.18)
                      : Colors.white.withValues(alpha: widget.primary ? 0.08 : 0.06),
                  // 选中态：纯白 3px 整圈框（和悬浮条圆钮、入口卡同一套白框规则）。
                  border: Border.all(
                    color: focused ? Colors.white : Colors.white.withValues(alpha: 0.16),
                    width: focused ? 3 : 1.2,
                  ),
                ),
                child: Icon(
                  _icon,
                  size: widget.iconSize,
                  color: focused ? Colors.white : Colors.white.withValues(alpha: 0.86),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 竖向音量滑块：玻璃胶囊 + 自下而上的亮条，拖动/点击都直接调。
class _VolumePopup extends StatelessWidget {
  const _VolumePopup({required this.volume, required this.onChanged, this.onDragStart, this.onDragEnd});

  final double volume;
  final ValueChanged<double> onChanged;
  final VoidCallback? onDragStart;
  final VoidCallback? onDragEnd;

  static const _trackH = 132.0;
  static const _trackW = 6.0;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      // 指针停在弹层上不收起（外层 onExit 会被这里覆盖住一段时间）。
      onEnter: (_) {},
      child: ClipRRect(
        borderRadius: BorderRadius.circular(999),
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18, tileMode: TileMode.clamp),
          child: Container(
            width: 52,
            padding: const EdgeInsets.symmetric(vertical: 16),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(999),
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [Colors.white.withValues(alpha: 0.18), Colors.white.withValues(alpha: 0.09)],
              ),
              border: Border.all(color: Colors.white.withValues(alpha: 0.22), width: 1.2),
              boxShadow: const [BoxShadow(color: Color(0x4D000000), blurRadius: 24, offset: Offset(0, 8))],
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text('${(volume * 100).round()}', style: Zt.caption.copyWith(fontSize: 14, color: Colors.white70)),
                const SizedBox(height: 10),
                LayoutBuilder(
                  builder: (context, box) {
                    void pick(double dy) {
                      // 顶部 = 100%，底部 = 0%。
                      final f = (1 - dy / _trackH).clamp(0.0, 1.0);
                      onChanged(f);
                    }

                    return GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTapDown: (d) => pick(d.localPosition.dy),
                      onVerticalDragStart: (_) => onDragStart?.call(),
                      onVerticalDragUpdate: (d) => pick(d.localPosition.dy),
                      onVerticalDragEnd: (_) => onDragEnd?.call(),
                      onVerticalDragCancel: () => onDragEnd?.call(),
                      child: SizedBox(
                        width: 40,
                        height: _trackH,
                        child: Stack(
                          alignment: Alignment.bottomCenter,
                          children: [
                            Container(
                              width: _trackW,
                              height: _trackH,
                              decoration: BoxDecoration(
                                color: Colors.white.withValues(alpha: 0.18),
                                borderRadius: BorderRadius.circular(_trackW / 2),
                              ),
                            ),
                            Container(
                              width: _trackW,
                              height: _trackH * volume,
                              decoration: BoxDecoration(
                                color: Colors.white.withValues(alpha: 0.9),
                                borderRadius: BorderRadius.circular(_trackW / 2),
                              ),
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
