import 'dart:async';
import 'dart:ui' show ImageFilter, TileMode;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show BoxParentData;
import 'package:flutter/services.dart';

import '../../playback/music/music_stage_source.dart';
import '../focus/tv_focusable.dart';
import '../theme/tokens.dart';

/// 音量控制：圆钮 + 点开的**横向**滑块。
///
/// 交互（遥控器/键盘和鼠标两用）：
/// - 确定键 / 鼠标点击：弹出/收起滑块（**不再切静音**——用户要求取消按音量
///   钮静音）；鼠标**经过不弹**，必须按一下钮才弹（2.10.71 起）。
/// - 滑块展开时，←/→（含按住连发）调音量（每步 5%），再按确定键收起；
/// - 鼠标点开后可拖滑块（点轨道也行）。
///
/// 滑块展开后，没在调音量、焦点也不在音量钮上，[autoHide] 后自动收起；
/// 焦点在按钮上/正在拖滑块都会重新计时。
///
/// 滑块画在 **Overlay** 里（不是钮的子树里）：首页悬浮条是一条 `ClipRRect`
/// 胶囊，画在钮里的弹层会被整条裁掉、或者压在数据行下面。挂到 Overlay 顶
/// 层后它盖在整页之上，位置按钮的实时矩形算（[dropUp] = false 往正上方弹，
/// 值为 true 时往正下方弹），并且**紧挨着钮的正中上方**。
///
/// **坐标换算**：根 `MaterialApp.builder` 里的 `TvScale` 用 `FittedBox` 把
/// 1920×1080 设计稿整体缩放到窗口（k 常 > 1，如 2560×1440 物理屏）。按钮的
/// `localToGlobal` 是缩放后的屏幕坐标，而 Overlay 里 `Positioned` 用的是
/// 缩放前的设计坐标——直接拿来摆会把弹层按 k 倍推到旁边/屏幕外（2.10.70
/// 的「跑到音量钮旁边」「播放页不出现」都是这个）。所以先把钮的矩形经
/// **Overlay 自己的 RenderBox** `globalToLocal` 换算回 Overlay 局部坐标再算。
///
/// Overlay 里不在页面的 `Material` 之下，`Text` 会落到缺省的 debug 文本样式
/// （黄色虚线/实线下划线）。所以弹层里的文字一律显式带
/// `decoration: TextDecoration.none`，再包一层干净的 `DefaultTextStyle`。
///
/// 播放页和首页悬浮条共用，尺寸靠 [size] 调，别各自再画一份。
class VolumeControl extends StatefulWidget {
  const VolumeControl({
    super.key,
    required this.source,
    this.size = 56,
    this.iconSize = 26,
    this.primary = false,
    this.enabled = true,
    this.autoHide = const Duration(seconds: 3),
    this.focusNode,
    this.onKey,
    this.dropUp = false,
  });

  final MusicStageSource source;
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

  /// 额外按键钩子（先于控件自带的 ←/→ 调音量调）。返回 ignored 会继续走默认。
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
  bool _focused = false;
  bool _dragging = false;

  /// 音量钮自己的焦点节点（标了 debugLabel 方便测试/排查）。
  FocusNode? _ownNode;
  FocusNode get _node => widget.focusNode ?? (_ownNode ??= FocusNode(debugLabel: 'volume-control'));

  /// 音量钮的渲染盒：Overlay 里的弹层按这块矩形定位。
  final _anchorKey = GlobalKey();

  /// 弹层挂在 Overlay 上（不是钮的子树里）：见类注释。
  OverlayEntry? _entry;

  /// 横向弹层的整体尺寸：外胶囊宽 [_popW] × 高 [_popH]。
  /// 一行：左 padding 16 + 轨道 132 + 间距 8 + 数值 30 + 右 padding 16；
  /// 高度 = 旧竖向滑块的宽度 52（用户要求「整体高度和之前打竖的音量条宽
  /// 度一样」），比之前的 64 更薄。
  static const double _trackW = 132.0;
  static const double _trackH = 6.0;
  static const double _padH = 16.0;
  static const double _labelW = 30.0;
  static const double _gap = 8.0;
  static const double _popW = _padH * 2 + _trackW + _gap + _labelW + 4;
  static const double _popH = 52.0;

  @override
  void dispose() {
    _closeTimer?.cancel();
    _removeEntry();
    _ownNode?.dispose();
    super.dispose();
  }

  bool get _wantsOpen => _focused || _dragging;

  /// 还需要开着就重新计时，否则立刻收起（[VolumeControl.autoHide]）。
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

  void _cancelClose() {
    _closeTimer?.cancel();
    _closeTimer = null;
  }

  /// ←/→ 调音量：每步 ±5%。
  void _nudge(int dir) {
    final p = widget.source;
    if (!widget.enabled) return;
    final next = (p.volume + dir * 0.05).clamp(0.0, 1.0);
    p.setVolume(next.toDouble());
    if (mounted) setState(() {});
    _markEntry();
    _armClose();
  }

  /// 自带按键：滑块展开时 ←/→ 调音量。外部钩子没吃（或没有钩子）才走这里；
  /// 处理了返回 handled 让上层吞掉，没处理返回 ignored 继续冒泡（收起时的
  /// ←/→ 要留给首页悬浮条在圆钮间移动焦点）。
  ///
  /// 必须同时吃 [KeyRepeatEvent]：按住 ←/→ 时第一下是 KeyDown、之后全是
  /// Repeat；只认 KeyDown 会让重复事件冒泡到 Focus/ZoneNavigation，把焦点
  /// 甩到别的区（按住 → 调到音量 100% 后跳到最近添加那一行）。
  KeyEventResult _fwdKey(KeyEvent event) {
    if (!_open || (event is! KeyDownEvent && event is! KeyRepeatEvent)) {
      return KeyEventResult.ignored;
    }
    switch (event.logicalKey) {
      case LogicalKeyboardKey.arrowLeft:
        _nudge(-1);
        return KeyEventResult.handled;
      case LogicalKeyboardKey.arrowRight:
        _nudge(1);
        return KeyEventResult.handled;
      default:
        return KeyEventResult.ignored;
    }
  }

  // ---- 弹层（Overlay）----

  /// 最近的 Overlay 的渲染盒（弹层的坐标空间 / 裁剪边界）。
  RenderBox? _overlayBox() {
    final ro = Overlay.maybeOf(context)?.context.findRenderObject();
    if (ro is RenderBox && ro.hasSize && ro.attached) return ro;
    return null;
  }

  /// 钮的实时矩形（**Overlay 局部坐标**），弹层贴着它摆。
  ///
  /// 不直接用 `localToGlobal`：根 `TvScale` 的 `FittedBox` 会缩放坐标，
  /// 返回的是屏幕坐标，而 Overlay 里 `Positioned` 要的是缩放前的设计坐标。
  Rect? _anchorRect() {
    final ctx = _anchorKey.currentContext;
    if (ctx == null) return null;
    final box = ctx.findRenderObject();
    if (box is! RenderBox || !box.hasSize || !box.attached) return null;
    final overlayBox = _overlayBox();
    if (overlayBox != null) {
      final tl = overlayBox.globalToLocal(box.localToGlobal(Offset.zero));
      final br = overlayBox.globalToLocal(box.localToGlobal(box.size.bottomRight(Offset.zero)));
      return Rect.fromPoints(tl, br);
    }
    return box.localToGlobal(Offset.zero) & box.size;
  }

  void _setOpen(bool open) {
    if (!widget.enabled) return;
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
    // 插进去时 _buildEntry 可能还没被调用（下一帧才 build）：再排一帧兜底，
    // 等它真挂到树上后把 _popPos 算出来。
    WidgetsBinding.instance.addPostFrameCallback((_) => _schedulePopFollow());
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
      // 锚点矩形没变就不重算；但第一次（_popPos 还是 null）或者锚点变了
      // 都要重新落位——
      // 2.10.69 的 bug：_setOpen 里 _popAnchor = null → insert → 同步回调里
      // 读到 r、设了 _popAnchor，此时 _popPos 仍是 null（弹层没画出来，
      // 下一帧才画）。下一帧回调里 `_popAnchor == r` 早退，_popPos 永远
      // 保持 null → 弹层根本不画，只有鼠标点（不会走键盘那条路）才不关。
      if (_popAnchor == r && _popPos != null) return;
      _popAnchor = r;
      // 紧贴钮的正中上方（或 dropUp 时的正下方）：水平居中于钮，间隙 8。
      var top = widget.dropUp ? r.bottom + 8 : r.top - 8 - _popH;
      var left = r.center.dx - _popW / 2;
      // 靠窗口边（播放页底部/窄窗口）时收进来：宁可间隙小一点也不能被
      // Overlay 的裁剪框切掉半截。
      final overlayBox = _overlayBox();
      if (overlayBox != null) {
        final maxTop = (overlayBox.size.height - _popH).clamp(0.0, double.infinity);
        final maxLeft = (overlayBox.size.width - _popW).clamp(0.0, double.infinity);
        top = top.clamp(0.0, maxTop);
        left = left.clamp(0.0, maxLeft);
      }
      final pos = Offset(left, top);
      if (_popPos != null && (_popPos! - pos).distance <= 0.5) return;
      _popPos = pos;
      // 已经是 RenderBox 的子级：直接改 BoxParentData.offset，下一帧就摆到位，
      // 不用再重建 OverlayEntry（重建会延迟一帧，钮动的时候看着像弹层在抖）。
      // pos 已是 Overlay/Stack 的局部坐标（和 Positioned 的 left/top 同一套），
      // 直接当 Stack 子项的 offset 用。
      final box = _popKey.currentContext?.findRenderObject();
      if (box is RenderBox && box.attached) {
        final parent = box.parent;
        if (parent is RenderBox) {
          final pd = box.parentData;
          if (pd is BoxParentData) {
            pd.offset = pos;
            parent.markNeedsPaint();
            return;
          }
        }
      }
      _markEntry();
    });
  }

  /// 弹层内容（在 Overlay 里画：满屏 Stack，只占钮旁边那一颗横向胶囊）。
  Widget _buildEntry(BuildContext overlayContext) {
    _schedulePopFollow();
    final pos = _popPos;
    final p = widget.source;
    return Stack(
      children: [
        if (pos != null)
          Positioned(
            left: pos.dx,
            top: pos.dy,
            width: _popW,
            // Overlay 不在页面的 Material 下：显式给一份干净的文本样式，防止
            // Text 落到缺省的黄色下划线 debug 样式。
            child: DefaultTextStyle(
              style: Zt.caption.copyWith(
                fontSize: 14,
                color: Colors.white70,
                decoration: TextDecoration.none,
                decorationColor: Colors.transparent,
              ),
              child: KeyedSubtree(
                key: _popKey,
                child: _VolumePopup(
                  volume: p.muted ? 0 : p.volume,
                  onChanged: (v) {
                    p.setVolume(v);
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
    final p = widget.source;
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
    return SizedBox(
      key: _anchorKey,
      width: s,
      height: s,
      child: TvFocusable(
        focusNode: _node,
        onKey: (event) {
          final custom = widget.onKey?.call(event);
          if (custom != null && custom != KeyEventResult.ignored) return custom;
          return _fwdKey(event);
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
          // 只认「按一下」：鼠标点击和键盘确认键都走这里（TvFocusable.onTap
          // 和 KeyUp→_activate 最终都调 onSelect）。经过不弹（不再 hover 展开），
          // 未展开 → 展开；已展开 → 收起（不再切静音）。
          if (_open) {
            _cancelClose();
            _setOpen(false);
          } else {
            _setOpen(true);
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
            border: Border.all(
              color: Colors.white.withValues(alpha: focused ? 0.55 : 0.16),
              width: 1.2,
            ),
          ),
          child: Icon(
            _icon,
            size: widget.iconSize,
            color: focused ? Colors.white : Colors.white.withValues(alpha: 0.86),
          ),
        ),
      ),
    );
  }
}

/// 横向音量滑块：玻璃胶囊 + 自左向右的亮条，拖动/点击都直接调。
class _VolumePopup extends StatelessWidget {
  const _VolumePopup({required this.volume, required this.onChanged, this.onDragStart, this.onDragEnd});

  final double volume;
  final ValueChanged<double> onChanged;
  final VoidCallback? onDragStart;
  final VoidCallback? onDragEnd;

  static const _trackW = _VolumeControlState._trackW;
  static const _trackH = _VolumeControlState._trackH;
  static const _popW = _VolumeControlState._popW;
  static const _popH = _VolumeControlState._popH;
  static const _thumb = 14.0;

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
        borderRadius: BorderRadius.circular(999),
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18, tileMode: TileMode.clamp),
          child: Container(
            width: _popW,
            height: _popH,
            padding: const EdgeInsets.symmetric(horizontal: _VolumeControlState._padH),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(999),
              gradient: const LinearGradient(
                begin: Alignment.centerLeft,
                end: Alignment.centerRight,
                colors: [Color(0x2EFFFFFF), Color(0x17FFFFFF)],
              ),
              border: Border.all(color: Colors.white.withValues(alpha: 0.22), width: 1.2),
              boxShadow: const [BoxShadow(color: Color(0x4D000000), blurRadius: 24, offset: Offset(0, 8))],
            ),
            // 一行：轨道在左、数值在轨道右边（用户要求数字挪到音量条右边；
            // 整体高 = 原来竖条的宽 52 像素，只是把竖条掰成横的）。
            child: Row(
              mainAxisSize: MainAxisSize.min,
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                LayoutBuilder(
                  builder: (context, box) {
                    void pick(double dx) {
                      // 左端 = 0%，右端 = 100%。
                      final f = (dx / _trackW).clamp(0.0, 1.0);
                      onChanged(f);
                    }

                    return GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTapDown: (d) => pick(d.localPosition.dx),
                      onHorizontalDragStart: (_) => onDragStart?.call(),
                      onHorizontalDragUpdate: (d) => pick(d.localPosition.dx),
                      onHorizontalDragEnd: (_) => onDragEnd?.call(),
                      onHorizontalDragCancel: () => onDragEnd?.call(),
                      child: SizedBox(
                        width: _trackW,
                        // 命中区比 6px 轨道高，好点也好拖。
                        height: 22,
                        child: Stack(
                          alignment: Alignment.centerLeft,
                          children: [
                            Container(
                              width: _trackW,
                              height: _trackH,
                              decoration: BoxDecoration(
                                color: Colors.white.withValues(alpha: 0.18),
                                borderRadius: BorderRadius.circular(_trackH / 2),
                              ),
                            ),
                            Container(
                              width: _trackW * volume,
                              height: _trackH,
                              decoration: BoxDecoration(
                                color: Colors.white.withValues(alpha: 0.9),
                                borderRadius: BorderRadius.circular(_trackH / 2),
                              ),
                            ),
                            Positioned(
                              left: (_trackW * volume - _thumb / 2).clamp(0.0, _trackW - _thumb),
                              child: Container(
                                width: _thumb,
                                height: _thumb,
                                decoration: const BoxDecoration(color: Colors.white, shape: BoxShape.circle),
                              ),
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
                const SizedBox(width: _VolumeControlState._gap),
                SizedBox(
                  width: _VolumeControlState._labelW,
                  child: Text(
                    '${(volume * 100).round()}',
                    textAlign: TextAlign.center,
                    // 显式 none：Overlay 里没有 Material 祖先，默认会带黄色下划线。
                    style: Zt.caption.copyWith(
                      fontSize: 14,
                      color: Colors.white70,
                      decoration: TextDecoration.none,
                      decorationColor: Colors.transparent,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
  }
}
