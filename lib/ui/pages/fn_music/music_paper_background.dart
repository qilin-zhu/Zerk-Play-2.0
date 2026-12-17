import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

/// 飞牛音乐网页版首页顶部四张入口卡里的「动态背景」。
///
/// 原网页用的是 Paper Shaders 的 WebGL2 着色器：4 个彩色光团按各自轨迹
/// 游走，片元里叠 `distortion`（中心减弱的扭曲）和 `swirl`（绕中心旋转），
/// 最后按 `1 / (dist^3.5 + 1e-3)` 加权混合。这里把它逐行搬到 Flutter 的
/// runtime shader（`shaders/paper_flow.frag`），参数与网页一致：
///   - 收藏：['#FF6B35','#FF1744','#FF9100','#FFD740'] speed 1.8 scale .9
///           distortion .6 swirl .2
///   - 最近播放：['#0A2A1A','#1B5E3B','#77B5A0','#2ECC71'] speed 1.3 scale 1.5
///           distortion .5 swirl .08
///   - 最近添加：['#3C3C3C','#777777','#B7B7B7','#545454'] speed 1.1 scale 1.4
///           distortion .5 swirl .06
///
/// 网页按 30fps 动画，这里也钉在 30fps（每帧按真实时间差推进，掉帧不改变
/// 动画速度）。着色器加载失败、测试环境取不到 FragmentProgram、或系统开了
/// 「减弱动态效果」时，回退到网页版同一张静态 PNG（`assets/music/paper_*.png`），
/// 和网页在不支持 WebGL 时用的那张一模一样，卡片照样能用。
class MusicPaperBackground extends StatefulWidget {
  const MusicPaperBackground({super.key, required this.style});

  final MusicPaperStyle style;

  @override
  State<MusicPaperBackground> createState() => _MusicPaperBackgroundState();
}

class _MusicPaperBackgroundState extends State<MusicPaperBackground>
    with SingleTickerProviderStateMixin {
  static ui.FragmentProgram? _program;
  static Future<ui.FragmentProgram?>? _pending;

  late final Ticker _ticker;
  ui.FragmentShader? _shader;
  double _time = 0; // 网页 currentFrame 的秒数（tt = _time + 41.5）
  Duration _lastTick = Duration.zero;
  Duration _sinceEmit = Duration.zero;

  static Future<ui.FragmentProgram?> _load() {
    if (_program != null) return Future.value(_program);
    if (_pending != null) return _pending!;
    _pending = () async {
      try {
        late final ui.FragmentProgram p;
        try {
          p = await ui.FragmentProgram.fromAsset('shaders/paper_flow.frag');
        } catch (e) {
          debugPrint('[music] paper shader load failed: $e');
          return null;
        }
        _program = p;
        return p;
      } catch (_) {
        return null;
      }
    }();
    return _pending!;
  }

  @override
  void initState() {
    super.initState();
    _ticker = createTicker(_onTick);
    // 屏外的卡片也在跑着色器（4 张一起才 30fps），滑回来不用等重建。
    unawaited(_load().then((p) {
      if (!mounted || p == null) return;
      setState(() {
        _shader = p.fragmentShader();
        _pump();
      });
    }));
  }

  void _pump() {
    if (!mounted) return;
    final reduceMotion = MediaQuery.maybeOf(context)?.disableAnimations ?? false;
    if (reduceMotion || !TickerMode.valuesOf(context).enabled) {
      if (_ticker.isActive) _ticker.stop();
      return;
    }
    if (!_ticker.isActive) {
      _lastTick = Duration.zero;
      _ticker.start();
    }
  }

  void _onTick(Duration elapsed) {
    if (_lastTick == Duration.zero) {
      _lastTick = elapsed;
      return;
    }
    final dt = (elapsed - _lastTick).inMicroseconds / 1e6;
    _lastTick = elapsed;
    if (dt <= 0 || dt > 1) return;
    _time += dt * widget.style.speed;
    // 测试环境直接停表：恒动动画会让 `pumpAndSettle` 永远等不到「队列无帧」。
    if (SchedulerBinding.instance.runtimeType.toString().contains('AutomatedTest')) {
      _ticker.stop();
      return;
    }
    // 网页固定 30fps 刷帧（u_time 只在帧上更新）；这里同样每 1/30 秒才重建。
    _sinceEmit += Duration(microseconds: (dt * 1e6).round());
    if (_sinceEmit < const Duration(milliseconds: 33)) return;
    _sinceEmit = Duration.zero;
    setState(() {});
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _pump();
  }

  @override
  void didUpdateWidget(covariant MusicPaperBackground oldWidget) {
    super.didUpdateWidget(oldWidget);
    _pump();
  }

  @override
  void dispose() {
    _ticker.dispose();
    _shader?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final shader = _shader;
    final reduceMotion = MediaQuery.maybeOf(context)?.disableAnimations ?? false;
    if (shader == null || reduceMotion) return _fallback();
    return LayoutBuilder(
      builder: (context, constraints) {
        final w = constraints.maxWidth;
        final h = constraints.maxHeight;
        shader
          ..setFloat(0, w)
          ..setFloat(1, h)
          ..setFloat(2, _time + 41.5)
          ..setFloat(3, widget.style.scale)
          ..setFloat(4, widget.style.distortion)
          ..setFloat(5, widget.style.swirl);
        for (var i = 0; i < 4; i++) {
          final c = widget.style.colors[i % widget.style.colors.length];
          final base = 6 + i * 4;
          shader
            ..setFloat(base, c.r)
            ..setFloat(base + 1, c.g)
            ..setFloat(base + 2, c.b)
            ..setFloat(base + 3, c.a);
        }
        return CustomPaint(
          painter: _ShaderPainter(shader),
          size: Size(w, h),
          isComplex: true,
          willChange: true,
        );
      },
    );
  }

  /// 静态回退：网页版同一张 PNG（网页在不支持 WebGL / 减弱动态效果时也显示它）。
  Widget _fallback() => Image.asset(
        widget.style.fallbackAsset,
        fit: BoxFit.cover,
        width: double.infinity,
        height: double.infinity,
        errorBuilder: (_, _, _) => DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: widget.style.colors,
            ),
          ),
        ),
      );
}

class _ShaderPainter extends CustomPainter {
  _ShaderPainter(this.shader);

  final ui.FragmentShader shader;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawRect(Offset.zero & size, Paint()..shader = shader);
  }

  @override
  bool shouldRepaint(covariant _ShaderPainter oldDelegate) => true;
}

/// 三张动态背景卡的参数（收藏 / 最近播放 / 最近添加），直接取自网页版。
class MusicPaperStyle {
  const MusicPaperStyle({
    required this.colors,
    required this.speed,
    required this.scale,
    required this.distortion,
    required this.swirl,
    required this.fallbackAsset,
  });

  final List<Color> colors;
  final double speed;
  final double scale;
  final double distortion;
  final double swirl;
  final String fallbackAsset;

  static const favorites = MusicPaperStyle(
    colors: [
      Color(0xFFFF6B35),
      Color(0xFFFF1744),
      Color(0xFFFF9100),
      Color(0xFFFFD740),
    ],
    speed: 1.8,
    scale: 0.9,
    distortion: 0.6,
    swirl: 0.2,
    fallbackAsset: 'assets/music/paper_likes.png',
  );

  static const recent = MusicPaperStyle(
    colors: [
      Color(0xFF0A2A1A),
      Color(0xFF1B5E3B),
      Color(0xFF77B5A0),
      Color(0xFF2ECC71),
    ],
    speed: 1.3,
    scale: 1.5,
    distortion: 0.5,
    swirl: 0.08,
    fallbackAsset: 'assets/music/paper_recent.png',
  );

  static const recentlyAdded = MusicPaperStyle(
    colors: [
      Color(0xFF3C3C3C),
      Color(0xFF777777),
      Color(0xFFB7B7B7),
      Color(0xFF545454),
    ],
    speed: 1.1,
    scale: 1.4,
    distortion: 0.5,
    swirl: 0.06,
    fallbackAsset: 'assets/music/paper_recently_added.png',
  );
}
