import 'package:flutter/gestures.dart' show PointerScrollEvent;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../l10n/l10n.dart';
import '../../theme/tokens.dart';
import 'music_effect_stage.dart';

/// 效果名（7 种语言同步，见 `lib/l10n/app_*.arb`）。
extension MusicStageEffectLabel on MusicStageEffect {
  String label(L10n l10n) => switch (this) {
        MusicStageEffect.classic => l10n.musicEffectClassic,
        MusicStageEffect.cover => l10n.musicEffectCover,
        MusicStageEffect.starRiver => l10n.musicEffectStarRiver,
        MusicStageEffect.tunnel => l10n.musicEffectTunnel,
        MusicStageEffect.planet => l10n.musicEffectPlanet,
        MusicStageEffect.vinyl => l10n.musicEffectVinyl,
        MusicStageEffect.soundField => l10n.musicEffectSoundField,
      };
}

/// 播放页左侧的动效切换列表：沿一条向右鼓出的圆弧排布的效果名。
///
/// - 选中项：白色大圆点（带光晕）+ 白色加粗放大文字；未选中项：小灰点 + 半透明
///   小字。圆弧线穿过各节点，由 [_EffectArcPainter] 画。
/// - 交互：点击某项切换；悬停高亮 + 手型；滚轮在列表上滚动循环切换；列表获得
///   焦点后 ↑/↓ 也能切换（点击任意项会把焦点交给列表）。
/// - 不自己持有选中值：`selected` 由播放页传入，切换走 [onSelect]。
class MusicEffectSwitcher extends StatefulWidget {
  const MusicEffectSwitcher({
    super.key,
    required this.effects,
    required this.selected,
    required this.onSelect,
    this.focusNode,
  });

  final List<MusicStageEffect> effects;
  final MusicStageEffect selected;
  final ValueChanged<MusicStageEffect> onSelect;
  final FocusNode? focusNode;

  @override
  State<MusicEffectSwitcher> createState() => _MusicEffectSwitcherState();
}

class _MusicEffectSwitcherState extends State<MusicEffectSwitcher> {
  static const double _rowH = 62;
  static const double _topPad = 14;
  static const double _width = 190;

  FocusNode? _ownNode;
  FocusNode get _node => widget.focusNode ?? (_ownNode ??= FocusNode(debugLabel: 'fnmusic-effect-list'));
  int? _hover;

  @override
  void dispose() {
    _ownNode?.dispose();
    super.dispose();
  }

  /// 第 [i] 项的圆点中心 x：中间项向右鼓、首尾贴近屏幕左缘。
  double _dotX(int i) {
    final n = widget.effects.length;
    if (n <= 1) return 30;
    final t = (i / (n - 1)) * 2 - 1;
    return 18 + 22 * (1 - t * t);
  }

  double _dotY(int i) => _topPad + i * _rowH + _rowH / 2;

  void _step(int dir) {
    final n = widget.effects.length;
    if (n < 2) return;
    final cur = widget.effects.indexOf(widget.selected);
    final next = (cur + dir + n) % n;
    widget.onSelect(widget.effects[next]);
  }

  void _pick(MusicStageEffect effect) {
    if (!_node.hasFocus) _node.requestFocus();
    if (effect != widget.selected) widget.onSelect(effect);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final n = widget.effects.length;
    if (n == 0) return const SizedBox.shrink();
    final height = _topPad * 2 + n * _rowH;
    final points = [for (var i = 0; i < n; i++) Offset(_dotX(i), _dotY(i))];
    final selectedIndex = widget.effects.indexOf(widget.selected);

    return Focus(
      focusNode: _node,
      onKeyEvent: (node, event) {
        if (event is! KeyDownEvent && event is! KeyRepeatEvent) return KeyEventResult.ignored;
        final k = event.logicalKey;
        if (k == LogicalKeyboardKey.arrowUp) {
          _step(-1);
          return KeyEventResult.handled;
        }
        if (k == LogicalKeyboardKey.arrowDown) {
          _step(1);
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      },
      child: Listener(
        onPointerSignal: (e) {
          if (e is PointerScrollEvent) _step(e.scrollDelta.dy >= 0 ? 1 : -1);
        },
        child: SizedBox(
          width: _width,
          height: height,
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              Positioned.fill(
                child: CustomPaint(
                  painter: _EffectArcPainter(points: points, selected: selectedIndex),
                ),
              ),
              for (var i = 0; i < n; i++) _item(i, l10n),
            ],
          ),
        ),
      ),
    );
  }

  Widget _item(int i, L10n l10n) {
    final effect = widget.effects[i];
    final on = effect == widget.selected;
    final hover = _hover == i;
    return Positioned(
      left: _dotX(i) - 5,
      top: _topPad + i * _rowH,
      height: _rowH,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hover = i),
        onExit: (_) {
          if (_hover == i) setState(() => _hover = null);
        },
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => _pick(effect),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(
                width: 10,
                height: 10,
                child: Center(
                  child: AnimatedContainer(
                    duration: Zm.fast,
                    curve: Zm.curve,
                    width: on ? 8 : 4,
                    height: on ? 8 : 4,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: on
                          ? Colors.white
                          : Colors.white.withValues(alpha: hover ? 0.78 : 0.32),
                      boxShadow: on
                          ? [BoxShadow(color: Colors.white.withValues(alpha: 0.65), blurRadius: 10)]
                          : null,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 10),
              AnimatedDefaultTextStyle(
                duration: Zm.fast,
                curve: Zm.curve,
                style: on
                    ? Zt.label.copyWith(
                        fontSize: 21,
                        fontWeight: FontWeight.w700,
                        color: Colors.white,
                        letterSpacing: 0.5,
                        shadows: const [Shadow(color: Color(0x99000000), blurRadius: 10)],
                      )
                    : Zt.label.copyWith(
                        fontSize: 16,
                        fontWeight: FontWeight.w500,
                        color: Colors.white.withValues(alpha: hover ? 0.82 : 0.42),
                        shadows: const [Shadow(color: Color(0x66000000), blurRadius: 8)],
                      ),
                child: Text(
                  effect.label(l10n),
                  key: ValueKey('music-effect-${effect.name}'),
                  maxLines: 1,
                  softWrap: false,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 穿过各效果圆点的弧线：中间亮、两端淡，选中段更亮一点。
class _EffectArcPainter extends CustomPainter {
  const _EffectArcPainter({required this.points, required this.selected});

  final List<Offset> points;
  final int selected;

  @override
  void paint(Canvas canvas, Size size) {
    if (points.length < 2) return;
    final path = Path()..moveTo(points.first.dx, points.first.dy);
    if (points.length == 2) {
      path.lineTo(points.last.dx, points.last.dy);
    } else {
      for (var i = 1; i < points.length - 1; i++) {
        final mid = Offset((points[i].dx + points[i + 1].dx) / 2, (points[i].dy + points[i + 1].dy) / 2);
        path.quadraticBezierTo(points[i].dx, points[i].dy, mid.dx, mid.dy);
      }
      path.lineTo(points.last.dx, points.last.dy);
    }
    final rect = Offset.zero & size;
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.4
      ..strokeCap = StrokeCap.round
      ..shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [
          Colors.white.withValues(alpha: 0.05),
          Colors.white.withValues(alpha: selected >= 0 ? 0.30 : 0.14),
          Colors.white.withValues(alpha: 0.05),
        ],
        stops: const [0.0, 0.5, 1.0],
      ).createShader(rect);
    canvas.drawPath(path, paint);
  }

  @override
  bool shouldRepaint(covariant _EffectArcPainter oldDelegate) =>
      oldDelegate.selected != selected || oldDelegate.points != points;
}
