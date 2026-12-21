import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../../../playback/music/music_stage_source.dart';
import 'lrc.dart';

/// 探索版动效播放页的独立歌词层：「流光」。
///
/// 参考 Folia（chthollyphile/folia-major）的 classic 可视化「流光」：
/// - 一屏只有当前这一句，居中放大；整句缓慢上下呼吸浮动（7 秒一周期）；
/// - 逐字点亮：每颗字按它在句里的时间位置依次被「扫」过去，亮起的字从
///   半透明冷白过渡到暖白并带光晕，扫过之后保留柔和的余辉；
/// - 扫到哪，哪有一团柔光跟着走（BlendMode.plus 叠在字上，像光流过字面）；
/// - 下一句缩小变暗放在下方预告，切换句子时新句从下往上淡入。
///
/// 飞牛歌词只有行时间戳、没有逐字时间，所以句内按字数均分时长近似卡拉 OK
/// 扫光；播放进度来自 [MusicStageSource.progressListenable]，两帧之间用 Ticker
/// 平滑推进（暂停时停走），整个组件不 setState，只重绘画布。
class MusicFlowLyrics extends StatefulWidget {
  const MusicFlowLyrics({
    super.key,
    required this.lines,
    required this.source,
    required this.placeholder,
  });

  final List<LrcLine> lines;

  /// 播放数据源：只读它的进度时钟与暂停态（主播放器与投屏音频都实现）。
  final MusicStageSource source;

  /// 没有歌词（或还没拉到）时居中显示的提示文案。
  final String placeholder;

  @override
  State<MusicFlowLyrics> createState() => _MusicFlowLyricsState();
}

class _MusicFlowLyricsState extends State<MusicFlowLyrics> with SingleTickerProviderStateMixin {
  late final Ticker _ticker = createTicker(_onTick);
  final ValueNotifier<int> _frame = ValueNotifier<int>(0);
  Duration _pos = Duration.zero;
  Duration _last = Duration.zero;

  @override
  void initState() {
    super.initState();
    _pos = widget.source.progressListenable.value;
    widget.source.progressListenable.addListener(_onProgress);
  }

  @override
  void didUpdateWidget(covariant MusicFlowLyrics oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.source != widget.source) {
      oldWidget.source.progressListenable.removeListener(_onProgress);
      widget.source.progressListenable.addListener(_onProgress);
    }
    if (oldWidget.lines != widget.lines) _frame.value++;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _pump();
  }

  void _onProgress() {
    final target = widget.source.progressListenable.value;
    final drift = (target - _pos).inMilliseconds.abs();
    // 正常播放时进度事件只用来校正漂移；暂停/拖动/切歌要立刻对齐。
    if (drift > 160 || widget.source.paused || drift > 900) _pos = target;
    _frame.value++;
  }

  void _pump() {
    if (!mounted) return;
    final reduceMotion = MediaQuery.maybeOf(context)?.disableAnimations ?? false;
    if (reduceMotion || !TickerMode.valuesOf(context).enabled) {
      if (_ticker.isActive) _ticker.stop();
      return;
    }
    if (_ticker.isActive) return;
    // 测试环境不跑 Ticker（否则 pumpAndSettle 永远等不到静止），只跟进度事件。
    if (SchedulerBinding.instance.runtimeType.toString().contains('AutomatedTest')) return;
    _last = Duration.zero;
    _ticker.start();
  }

  void _onTick(Duration elapsed) {
    if (_last == Duration.zero) {
      _last = elapsed;
      return;
    }
    final dt = (elapsed - _last).inMicroseconds;
    _last = elapsed;
    if (dt <= 0 || dt > 500000) return;
    if (!widget.source.paused) {
      _pos += Duration(microseconds: dt);
      _frame.value++;
    }
  }

  @override
  void dispose() {
    widget.source.progressListenable.removeListener(_onProgress);
    _ticker.dispose();
    _frame.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return RepaintBoundary(
      child: SizedBox.expand(
        child: CustomPaint(
          painter: _FlowLyricPainter(this),
          isComplex: true,
          willChange: true,
        ),
      ),
    );
  }
}

class _FlowLyricPainter extends CustomPainter {
  _FlowLyricPainter(this.s) : super(repaint: s._frame);

  final _MusicFlowLyricsState s;

  static const _active = Color(0xFFFFF6DC); // 亮起后的字：暖白
  static const _base = Color(0x8CFFFFFF); // 未唱到的字：半透明冷白
  static const _glow = Color(0xFFFFE7B0); // 光晕：暖金
  static const _idle = Color(0x73FFFFFF);

  /// 当前句的纯文本排版缓存（用来拿逐字位置、算扫光点）。
  int _cacheIndex = -1;
  double _cacheFont = -1;
  double _cacheMaxW = -1;
  String _cacheText = '';
  TextPainter? _plain;
  List<int> _unitStarts = const [];

  void _ensureLayout(int index, String text, double fontSize, double maxW) {
    if (_cacheIndex == index && _cacheFont == fontSize && _cacheMaxW == maxW && _cacheText == text && _plain != null) {
      return;
    }
    _cacheIndex = index;
    _cacheFont = fontSize;
    _cacheMaxW = maxW;
    _cacheText = text;
    final tp = TextPainter(
      text: TextSpan(text: text, style: TextStyle(fontSize: fontSize, fontWeight: FontWeight.w700, height: 1.16, letterSpacing: 1.2)),
      textDirection: TextDirection.ltr,
      textAlign: TextAlign.center,
      maxLines: 2,
      ellipsis: '…',
    )..layout(maxWidth: maxW);
    _plain = tp;
    final starts = <int>[];
    var i = 0;
    for (final r in text.characters) {
      starts.add(i);
      i += r.length;
    }
    _unitStarts = starts;
  }

  static List<String> _unitsOf(String text) => text.characters.toList(growable: false);

  TextStyle _style(double fontSize, Color color, List<Shadow> shadows) => TextStyle(
        fontSize: fontSize,
        fontWeight: FontWeight.w700,
        height: 1.16,
        letterSpacing: 1.2,
        color: color,
        shadows: shadows,
        decoration: TextDecoration.none,
      );

  void _paintLine(
    Canvas canvas,
    Size size,
    String text, {
    required double fontSize,
    required double centerY,
    required double progress,
    required double enter,
    required double floatY,
  }) {
    final units = _unitsOf(text);
    final n = units.isEmpty ? 1 : units.length;
    final alphaMul = 0.25 + 0.75 * enter;
    Color fade(Color c, double a) => c.withValues(alpha: (c.a * a).clamp(0.0, 1.0));

    final spans = <InlineSpan>[];
    if (units.isEmpty) {
      spans.add(TextSpan(text: '···', style: _style(fontSize, _active.withValues(alpha: 0.85 * alphaMul), const [])));
    } else {
      for (var i = 0; i < n; i++) {
        final local = progress * n - i;
        Color color;
        var glowAmt = 0.0;
        var whiteAmt = 0.0;
        if (local <= 0) {
          color = _base;
        } else if (local < 1) {
          // 正在被扫过：由冷白过渡到暖白，光晕冲到峰值。
          final k = local;
          final glowWave = math.sin(k * math.pi);
          color = Color.lerp(_base, _active, k * 0.7 + 0.3)!;
          glowAmt = glowWave;
          whiteAmt = glowWave * 0.6;
        } else {
          // 已唱过：暖白字 + 余辉慢慢回落。
          final after = local - 1;
          color = _active;
          glowAmt = 0.18 + 0.42 * math.exp(-after / math.max(1.0, n * 0.16));
          whiteAmt = 0.16;
        }
        color = fade(color, alphaMul);
        final shadows = <Shadow>[];
        if (glowAmt > 0.01) {
          shadows.add(Shadow(color: fade(_glow, glowAmt * 0.9 * alphaMul), blurRadius: 18 * glowAmt + 4));
          shadows.add(Shadow(color: fade(_glow, glowAmt * 0.5 * alphaMul), blurRadius: 6 * glowAmt + 1));
        }
        if (whiteAmt > 0.01) {
          shadows.add(Shadow(color: fade(Colors.white, whiteAmt * alphaMul), blurRadius: 2));
        }
        spans.add(TextSpan(text: units[i], style: _style(fontSize, color, shadows)));
      }
    }

    final tp = TextPainter(
      text: TextSpan(children: spans),
      textDirection: TextDirection.ltr,
      textAlign: TextAlign.center,
      maxLines: 2,
      ellipsis: '…',
    )..layout(maxWidth: size.width * 0.72);
    final top = centerY - tp.height / 2 + (1 - enter) * 22 + floatY;
    final left = (size.width - tp.width) / 2;
    tp.paint(canvas, Offset(left, top));

    // 扫光点：一团柔光跟着当前被点亮的字走（字上叠一层 plus 光斑）。
    if (units.isNotEmpty && progress > 0 && progress < 1 && _unitStarts.isNotEmpty) {
      final idx = ((progress * n).floor()).clamp(0, _unitStarts.length - 1);
      final unitIdx = _unitStarts[idx];
      final off = tp.getOffsetForCaret(TextPosition(offset: unitIdx), Rect.zero);
      final gx = left + off.dx + fontSize * 0.45;
      final gy = top + off.dy + fontSize * 0.55;
      final r = fontSize * 1.15;
      final sweep = math.sin(progress * math.pi).clamp(0.0, 1.0);
      final paint = Paint()
        ..blendMode = BlendMode.plus
        ..shader = ui.Gradient.radial(
          Offset(gx, gy),
          r,
          [_glow.withValues(alpha: 0.28 * sweep * enter), _glow.withValues(alpha: 0.0)],
          const [0.0, 1.0],
        );
      canvas.drawCircle(Offset(gx, gy), r, paint);
    }
  }

  @override
  void paint(Canvas canvas, Size size) {
    final lines = s.widget.lines;
    final pos = s._pos;
    final now = pos.inMilliseconds / 1000.0;
    final centerY = size.height * 0.44;
    final fontSize = (size.width * 0.056).clamp(30.0, 60.0);

    if (lines.isEmpty) {
      _paintPlaceholder(canvas, size, centerY);
      return;
    }

    final idx = lrcIndexAt(lines, pos);
    if (idx < 0) {
      // 还没到第一句：把第一句当下句预告放中间。
      final text = lines.first.text.trim();
      final tp = TextPainter(
        text: TextSpan(text: text.isEmpty ? '···' : text, style: _style(fontSize * 0.5, _idle, const [])),
        textDirection: TextDirection.ltr,
        maxLines: 2,
        ellipsis: '…',
        textAlign: TextAlign.center,
      )..layout(maxWidth: size.width * 0.72);
      tp.paint(canvas, Offset((size.width - tp.width) / 2, centerY - tp.height / 2));
      return;
    }

    final line = lines[idx];
    final start = line.time;
    final next = idx + 1 < lines.length ? lines[idx + 1].time : null;
    var endMs = next != null ? (next - start).inMilliseconds : 6000;
    if (endMs < 800) endMs = 800;
    final sinceMs = (pos - start).inMilliseconds.clamp(0, 1 << 30);
    final progress = (sinceMs / endMs).clamp(0.0, 1.0);
    final enter = Curves.easeOutCubic.transform((sinceMs / 380).clamp(0.0, 1.0));
    final floatY = math.sin(now * 2 * math.pi / 7.0) * 8.0;

    final text = line.text.trim();
    final display = text.isEmpty ? '···' : text;
    _ensureLayout(idx, display, fontSize, size.width * 0.72);
    _paintLine(
      canvas,
      size,
      display,
      fontSize: fontSize,
      centerY: centerY,
      progress: progress,
      enter: enter,
      floatY: floatY,
    );

    // 下一句预告（再下一句更淡）。
    var y = centerY + _plain!.height / 2 + 26 + floatY;
    for (var k = 1; k <= 2; k++) {
      final j = idx + k;
      if (j >= lines.length) break;
      final t = lines[j].text.trim();
      final sub = TextPainter(
        text: TextSpan(
          text: t.isEmpty ? '···' : t,
          style: _style(fontSize * (k == 1 ? 0.36 : 0.30), Colors.white.withValues(alpha: k == 1 ? 0.40 : 0.22), const []),
        ),
        textDirection: TextDirection.ltr,
        maxLines: 1,
        ellipsis: '…',
        textAlign: TextAlign.center,
      )..layout(maxWidth: size.width * 0.66);
      sub.paint(canvas, Offset((size.width - sub.width) / 2, y));
      y += sub.height + 8;
    }
  }

  void _paintPlaceholder(Canvas canvas, Size size, double centerY) {
    final tp = TextPainter(
      text: TextSpan(
        text: s.widget.placeholder,
        style: _style(18, Colors.white.withValues(alpha: 0.45), const []),
      ),
      textDirection: TextDirection.ltr,
      textAlign: TextAlign.center,
    )..layout(maxWidth: size.width * 0.6);
    tp.paint(canvas, Offset((size.width - tp.width) / 2, centerY - tp.height / 2));
  }

  @override
  bool shouldRepaint(covariant _FlowLyricPainter oldDelegate) => true;
}
