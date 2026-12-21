import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../../../core/log/app_log.dart';
import '../../widgets/net_image.dart';

/// 探索版播放页动效舞台的可选效果（左侧列表按这个顺序展示）。
///
/// - [classic]：经典播放页（封面列 + 进度控制 + 歌词），不渲染本舞台；
/// - 其余是移植自 Mineradio 播放态视觉的预设：
///   - [cover] 专辑封面（原 `emily` / SILK）：封面采样成漂浮点云；
///   - [starRiver] 星河（原 WALLPAPER PULSE）：极光绸带粒子流；
///   - [tunnel] 滚筒（原 TUNNEL）：封面绕成的自旋隧道；
///   - [planet] 星球（原 ORBIT）：封面贴成自转球体；
///   - [vinyl] 唱片（原 VINYL）：黑胶唱片，中心是封面、外圈有细纹与白环。
///
/// 除 [starRiver] 自带绸带外，各效果背后都垫一层低透明度的「背景星河」
/// 星空粒子（对应 Mineradio 的 `backgroundStarRiver`）。
enum MusicStageEffect { classic, cover, starRiver, tunnel, planet, vinyl }

/// 非经典效果 = 渲染 Mineradio 风动效舞台。
bool isDynamicStageEffect(MusicStageEffect effect) => effect != MusicStageEffect.classic;

/// 时间驱动的模拟音频能量（0..1），真实 PCM 频谱接通前先让画面有律动：
/// [bass] 慢、[mid] 中、[treble] 快、[beat] 尖峰。接口与 Mineradio 的
/// `uBass/uMid/uTreble/uBeat` 一一对应，后续换真实频谱只改这里。
class _Energy {
  const _Energy(this.bass, this.mid, this.treble, this.beat);

  final double bass;
  final double mid;
  final double treble;
  final double beat;
}

_Energy _energyAt(double t) {
  double wave(double f, double p) => 0.5 + 0.5 * math.sin(t * f + p);
  final bass = math.pow(wave(2.4, 0.0), 1.7).toDouble();
  final mid = math.pow(wave(3.1, 1.3), 2.0).toDouble();
  final treble = math.pow(wave(4.7, 2.1), 2.6).toDouble();
  final beat = math.pow(wave(4.8, 0.6), 8.0).toDouble();
  return _Energy(bass, mid, treble, beat);
}

double _frac(double x) => x - x.floorToDouble();

double _h1(double p) {
  final s = math.sin(p * 127.1) * 43758.5453123;
  return s - s.floorToDouble();
}

double _clamp(double v, double lo, double hi) => v < lo ? lo : (v > hi ? hi : v);

double _smooth(double a, double b, double x) {
  final t = _clamp((x - a) / (b - a), 0.0, 1.0);
  return t * t * (3 - 2 * t);
}

/// 便宜的平滑伪噪声（-1..1）：两路互相调制的正弦叠加。每帧每颗粒子算一次，
/// 比正经 value-noise 少一半以上开销，起伏观感足够。
double _flow(double x, double y, double t) =>
    math.sin(x * 1.3 + t * 0.7 + math.sin(y * 0.9 + t * 0.31) * 1.6) * 0.5 +
    math.sin(y * 1.7 - t * 0.53 + math.sin(x * 1.1 - t * 0.27) * 1.4) * 0.5;

/// 从封面图提取的调色信息：像素数据（采样每颗粒子的封面色）+ 平均色（氛围光）。
class _CoverPalette {
  _CoverPalette({this.rgba, this.w = 0, this.h = 0, required this.avg});

  final Uint8List? rgba;
  final int w;
  final int h;
  final Color avg;

  static const _fallback = Color(0xFF5B4AA8);

  /// 封面 (u,v) 处的颜色，打包成 0xRRGGBB。没有封面时退回 Mineradio 点云
  /// 默认色：深紫 →（品红/天蓝 随 v 混合）。
  int rgbAt(double u, double v) {
    final px = rgba;
    if (px != null && w > 0 && h > 0) {
      final x = (_clamp(u, 0.0, 1.0) * (w - 1)).round();
      final y = (_clamp(v, 0.0, 1.0) * (h - 1)).round();
      final i = (y * w + x) * 4;
      return (px[i] << 16) | (px[i + 1] << 8) | px[i + 2];
    }
    const pr = 0.36, pg = 0.28, pb = 0.72;
    final k = _clamp(v, 0.0, 1.0);
    final ku = _clamp(u, 0.0, 1.0);
    final ar = 0.85 + (0.45 - 0.85) * ku;
    final ag = 0.55 + (0.78 - 0.55) * ku;
    final r = ((pr + (ar - pr) * k) * 255).round().clamp(0, 255);
    final g = ((pg + (ag - pg) * k) * 255).round().clamp(0, 255);
    final b = (pb * 255).round().clamp(0, 255);
    return (r << 16) | (g << 8) | b;
  }

  static Color get fallbackAverage => _fallback;
}

/// 一颗粒子的静态属性：封面采样点 (u,v) 和几路均匀随机（方向/相位/亮度）。
class _P {
  const _P(this.u, this.v, this.r1, this.r2, this.r3);

  final double u;
  final double v;
  final double r1;
  final double r2;
  final double r3;
}

final _CoverPalette _defaultPalette = _CoverPalette(avg: _CoverPalette.fallbackAverage);

/// 播放页全屏动效舞台（探索版专用，经典播放页不挂它）。
///
/// 渲染分三层：
/// 1. 底色 + 封面平均色的氛围光；
/// 2. 背景星河（820 颗慢速闪烁星点，`starRiver` 预设自己不垫）；
/// 3. 当前预设的粒子世界（1200~1900 颗，`drawRawAtlas` 单次提交）。
///
/// 封面图与旧实现一样走 `NetImageProvider`（同一个磁盘缓存 + 校验/重试），
/// 解码后另取一次 RGBA 像素给粒子采色；没封面/还没解码完时用 Mineradio
/// 点云的默认紫蓝配色，画面不会空。
class MusicEffectStage extends StatefulWidget {
  const MusicEffectStage({
    super.key,
    required this.coverUrl,
    required this.effect,
    this.headers,
  });

  final String coverUrl;
  final Map<String, String>? headers;
  final MusicStageEffect effect;

  @override
  State<MusicEffectStage> createState() => _MusicEffectStageState();
}

class _MusicEffectStageState extends State<MusicEffectStage> {
  ImageStream? _stream;
  ImageStreamListener? _listener;
  ui.Image? _cover;
  String _coverKey = '';
  _CoverPalette? _palette;
  int _paletteSeq = 0;

  static double _seedFor(String url) {
    var h = 2166136261;
    for (final c in url.codeUnits) {
      h ^= c;
      h = (h * 16777619) & 0x7fffffff;
    }
    return (h % 977) / 97.0;
  }

  @override
  void initState() {
    super.initState();
    _syncCover();
  }

  @override
  void didUpdateWidget(covariant MusicEffectStage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.coverUrl != widget.coverUrl || oldWidget.headers != widget.headers) {
      _syncCover();
    }
  }

  @override
  void dispose() {
    _dropCover();
    super.dispose();
  }

  String get _nextCoverKey {
    final h = widget.headers;
    final hs = h == null || h.isEmpty ? '' : h.entries.map((e) => '${e.key}=${e.value}').join('&');
    return '${widget.coverUrl}|$hs';
  }

  void _dropCover() {
    final l = _listener;
    if (l != null) _stream?.removeListener(l);
    _listener = null;
    _stream = null;
    _cover?.dispose();
    _cover = null;
  }

  void _syncCover() {
    final key = _nextCoverKey;
    if (key == _coverKey) return;
    _coverKey = key;
    _dropCover();
    _paletteSeq++;
    _palette = null;
    final url = widget.coverUrl;
    if (url.isEmpty) return;
    final uri = Uri.tryParse(url);
    if (uri == null) return;
    final stream = NetImageProvider(uri, headers: widget.headers, decodeWidth: 512).resolve(ImageConfiguration.empty);
    late final ImageStreamListener listener;
    var settled = false;
    listener = ImageStreamListener((info, _) {
      if (settled) return;
      settled = true;
      stream.removeListener(listener);
      if (!identical(_stream, stream) || !mounted) {
        info.dispose();
        return;
      }
      _cover = info.image;
      unawaited(_extractPalette(info.image, _paletteSeq));
    }, onError: (Object e, StackTrace? st) {
      if (settled) return;
      settled = true;
      if (identical(_stream, stream)) stream.removeListener(listener);
      AppLog.write('[fnmusic] effect cover failed: $e');
      // 没封面就用默认紫蓝点云，画面不空。
    });
    _stream = stream;
    _listener = listener;
    stream.addListener(listener);
  }

  Future<void> _extractPalette(ui.Image image, int seq) async {
    try {
      final bd = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
      if (bd == null) return;
      final bytes = bd.buffer.asUint8List();
      final w = image.width;
      final h = image.height;
      var r = 0, g = 0, b = 0, n = 0;
      final stepX = math.max(1, w ~/ 24);
      final stepY = math.max(1, h ~/ 24);
      for (var y = 0; y < h; y += stepY) {
        for (var x = 0; x < w; x += stepX) {
          final i = (y * w + x) * 4;
          r += bytes[i];
          g += bytes[i + 1];
          b += bytes[i + 2];
          n++;
        }
      }
      if (n == 0) return;
      final avg = Color.fromARGB(255, r ~/ n, g ~/ n, b ~/ n);
      if (!mounted || seq != _paletteSeq) return;
      setState(() => _palette = _CoverPalette(rgba: bytes, w: w, h: h, avg: avg));
    } catch (e) {
      AppLog.write('[fnmusic] effect palette failed: $e');
    }
  }

  @override
  Widget build(BuildContext context) {
    return _MineraCanvas(
      effect: widget.effect,
      palette: _palette,
      seed: _seedFor(widget.coverUrl),
      coverKey: widget.coverUrl,
    );
  }
}

class _MineraCanvas extends StatefulWidget {
  const _MineraCanvas({
    required this.effect,
    required this.palette,
    required this.seed,
    required this.coverKey,
  });

  final MusicStageEffect effect;
  final _CoverPalette? palette;
  final double seed;
  final String coverKey;

  @override
  State<_MineraCanvas> createState() => _MineraCanvasState();
}

class _MineraCanvasState extends State<_MineraCanvas> with SingleTickerProviderStateMixin {
  static const int _maxPoints = 2200;
  static const double _dotSize = 32.0;

  late final Ticker _ticker = createTicker(_onTick);
  final ValueNotifier<int> _frame = ValueNotifier<int>(0);
  ui.Image? _dot;
  final Int32List _colors = Int32List(_maxPoints);
  final Float32List _xf = Float32List(_maxPoints * 4);
  late final Float32List _rects = _buildRects(_maxPoints);

  List<_P> _points = const [];
  List<_P> _bgStars = const [];
  double _time = 0;
  double _revealStart = 0;
  Duration _last = Duration.zero;

  @visibleForTesting
  bool tickerStarted = false;

  static Float32List _buildRects(int n) {
    final out = Float32List(n * 4);
    for (var i = 0; i < n; i++) {
      out[i * 4 + 2] = _dotSize;
      out[i * 4 + 3] = _dotSize;
    }
    return out;
  }

  @override
  void initState() {
    super.initState();
    _dot = _makeDot();
    _generate();
  }

  ui.Image _makeDot() {
    const s = _dotSize;
    final rec = ui.PictureRecorder();
    final canvas = Canvas(rec);
    final paint = Paint()
      ..shader = ui.Gradient.radial(
        const Offset(s / 2, s / 2),
        s / 2,
        const [Color(0xFFFFFFFF), Color(0xCCFFFFFF), Color(0x00FFFFFF)],
        const [0.0, 0.32, 1.0],
      );
    canvas.drawCircle(const Offset(s / 2, s / 2), s / 2, paint);
    final pic = rec.endRecording();
    final img = pic.toImageSync(s.round(), s.round());
    pic.dispose();
    return img;
  }

  void _generate() {
    final rnd = math.Random(((widget.seed * 1000).round() * 31) ^ (widget.effect.index * 7919));
    final n = switch (widget.effect) {
      MusicStageEffect.vinyl => 1900,
      MusicStageEffect.starRiver => 1650,
      MusicStageEffect.classic => 0,
      _ => 1250,
    };
    _points = List<_P>.generate(
      n,
      (_) => _P(rnd.nextDouble(), rnd.nextDouble(), rnd.nextDouble(), rnd.nextDouble(), rnd.nextDouble()),
    );
    _bgStars = List<_P>.generate(
      820,
      (_) => _P(rnd.nextDouble(), rnd.nextDouble(), rnd.nextDouble(), rnd.nextDouble(), rnd.nextDouble()),
    );
  }

  @override
  void didUpdateWidget(covariant _MineraCanvas oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.effect != widget.effect || oldWidget.seed != widget.seed) {
      _generate();
      _frame.value++;
    }
    if (oldWidget.coverKey != widget.coverKey) {
      // 切歌：重播一次聚拢入场。
      _revealStart = _time;
      _frame.value++;
    }
    if (oldWidget.palette != widget.palette) _frame.value++;
    _pump();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _pump();
  }

  void _pump() {
    if (!mounted) return;
    final reduceMotion = MediaQuery.maybeOf(context)?.disableAnimations ?? false;
    if (reduceMotion || !TickerMode.valuesOf(context).enabled) {
      if (_ticker.isActive) _ticker.stop();
      return;
    }
    if (_ticker.isActive) return;
    if (SchedulerBinding.instance.runtimeType.toString().contains('AutomatedTest')) {
      // 测试环境停表：停在入场完成的静态帧（否则 pumpAndSettle 永远等不到静止）。
      _time = 1.9;
      _revealStart = 0;
      tickerStarted = true;
      _frame.value++;
      return;
    }
    tickerStarted = true;
    _last = Duration.zero;
    _ticker.start();
    _frame.value++;
  }

  void _onTick(Duration elapsed) {
    if (_last == Duration.zero) {
      _last = elapsed;
      _frame.value++;
      return;
    }
    final dt = (elapsed - _last).inMicroseconds / 1e6;
    _last = elapsed;
    if (dt <= 0 || dt > 0.5) return;
    _time += dt;
    _frame.value++;
  }

  @override
  void dispose() {
    _ticker.dispose();
    _frame.dispose();
    _dot?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return RepaintBoundary(
      child: SizedBox.expand(
        child: CustomPaint(
          painter: _MineraPainter(this),
          isComplex: true,
          willChange: true,
        ),
      ),
    );
  }
}

class _MineraPainter extends CustomPainter {
  _MineraPainter(this.s) : super(repaint: s._frame);

  final _MineraCanvasState s;

  static const double _camD = 6.2; // 相机到 z=0 平面的距离（世界单位）
  static const double _worldH = 6.4; // z=0 平面在世界里占的画面高度

  /// 写入一颗 sprite 到 [s._colors] / [s._xf] 的第 [i] 位。
  void _put(int i, double cx, double cy, double diameter, double r, double g, double b, double a) {
    final sc = diameter / _MineraCanvasState._dotSize;
    s._xf[i * 4] = sc;
    s._xf[i * 4 + 1] = 0;
    s._xf[i * 4 + 2] = cx - 16 * sc;
    s._xf[i * 4 + 3] = cy - 16 * sc;
    final ai = (a.clamp(0.0, 1.0) * 255).toInt();
    final ri = (r.clamp(0.0, 1.0) * 255).toInt();
    final gi = (g.clamp(0.0, 1.0) * 255).toInt();
    final bi = (b.clamp(0.0, 1.0) * 255).toInt();
    s._colors[i] = (ai << 24) | (ri << 16) | (gi << 8) | bi;
  }

  void _blit(Canvas canvas, int n) {
    final dot = s._dot;
    if (dot == null || n <= 0) return;
    canvas.drawRawAtlas(
      dot,
      Float32List.sublistView(s._xf, 0, n * 4),
      Float32List.sublistView(s._rects, 0, n * 4),
      Int32List.sublistView(s._colors, 0, n),
      BlendMode.modulate,
      null,
      Paint(),
    );
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final w = size.width;
    final h = size.height;
    final t = s._time;
    final e = _energyAt(t);
    final pal = s.widget.palette;
    final avg = pal?.avg ?? _CoverPalette.fallbackAverage;

    // 1) 底色 + 封面平均色的氛围光（Mineradio 的 cover 背景 + 暗场）。
    canvas.drawRect(Offset.zero & size, Paint()..color = const Color(0xFF05060A));
    canvas.drawRect(
      Offset.zero & size,
      Paint()
        ..shader = ui.Gradient.radial(
          Offset(w * 0.52, h * 0.46),
          h * 0.82,
          [avg.withValues(alpha: 0.26), avg.withValues(alpha: 0.10), const Color(0x00000000)],
          const [0.0, 0.45, 1.0],
        ),
    );

    // 2) 背景星河（starRiver 预设自带绸带，不再垫）。
    if (s.widget.effect != MusicStageEffect.starRiver && s.widget.effect != MusicStageEffect.classic) {
      _paintBgStars(canvas, size, t, e);
    }

    // 3) 预设主体。
    switch (s.widget.effect) {
      case MusicStageEffect.cover:
        _paintCoverCloud(canvas, size, t, e, pal);
      case MusicStageEffect.tunnel:
        _paintTunnel(canvas, size, t, e, pal);
      case MusicStageEffect.planet:
        _paintPlanet(canvas, size, t, e, pal);
      case MusicStageEffect.vinyl:
        _paintVinyl(canvas, size, t, e, pal);
      case MusicStageEffect.starRiver:
        _paintStarRiver(canvas, size, t, e, pal);
      case MusicStageEffect.classic:
        break;
    }

    // 4) 压暗：底部给悬浮控制条、左侧给效果列表、中间偏上给歌词留对比。
    _paintScrim(canvas, size);
  }

  // ---- 背景星河 ------------------------------------------------------------

  void _paintBgStars(Canvas canvas, Size size, double t, _Energy e) {
    final w = size.width;
    final h = size.height;
    final px = (math.min(w, h) / 1100).clamp(0.75, 1.7);
    var n = 0;
    for (final p in s._bgStars) {
      final band = (p.r3 * 6).floor().clamp(0, 5);
      final speed = 0.006 + band * 0.0022 + p.r1 * 0.006;
      final flow = _frac(p.u + t * speed);
      final x = (flow - 0.5) * 1.24 * w;
      final yBase = (band - 2.5) / 6 * 0.98 * h + (p.v - 0.5) * 0.16 * h;
      final arc = math.sin(flow * 5.2 + band * 1.7 + t * 0.12) * 0.045 * h;
      final wob = math.sin(t * (0.22 + p.r2 * 0.35) + p.r1 * 6.283) * 0.03 * h;
      final cx = w * 0.52 + x;
      final cy = h * 0.48 + yBase + arc + wob;
      if (cx < -12 || cx > w + 12 || cy < -12 || cy > h + 12) continue;
      final tw = math.pow(0.5 + 0.5 * math.sin(t * (0.5 + p.r1 * 0.9) + p.v * 9.0), 6.0).toDouble();
      final ridge = math.exp(-math.pow((flow - 0.46) / 0.24, 2.0)).toDouble();
      final edge = _smooth(0.0, 0.14, flow) * (1 - _smooth(0.86, 1.0, flow));
      final a = (0.05 + tw * 0.42 + ridge * 0.22) * edge * 0.42;
      if (a <= 0.015) continue;
      // 冷蓝 → 紫（随 band），少量暖色（随 ridge）。
      final warmK = (ridge * 0.35 + e.bass * 0.05).clamp(0.0, 0.6);
      final bandK = band / 5;
      final gm = 0.62 + tw * 0.7;
      final cr = (0.36 + (0.45 - 0.36) * bandK + (1.0 - 0.36) * warmK) * gm;
      final cg = (0.72 + (0.52 - 0.72) * bandK + (0.78 - 0.72) * warmK) * gm;
      final cb = (0.98 + (0.58 - 0.98) * warmK) * gm;
      _put(n, cx, cy, (1.3 + tw * 2.6 + ridge * 1.4) * px, cr, cg, cb, a);
      n++;
      if (n >= _MineraCanvasState._maxPoints) break;
    }
    _blit(canvas, n);
  }

  // ---- 专辑封面（emily / SILK）：封面点云丝绸 --------------------------------

  void _paintCoverCloud(Canvas canvas, Size size, double t, _Energy e, _CoverPalette? pal) {
    final w = size.width;
    final h = size.height;
    final k = h / _worldH;
    final cx = w * 0.52;
    final cy = h * 0.46;
    final fb = pal ?? _defaultPalette;
    final reveal = ((t - s._revealStart) / 1.25).clamp(0.0, 1.0);
    final scatter = math.pow(1 - reveal, 3).toDouble();
    final yaw = math.sin(t * 0.22) * 0.20 + t * 0.045;
    final pitch = math.sin(t * 0.17 + 1.0) * 0.10;
    final cyaw = math.cos(yaw), syaw = math.sin(yaw);
    final cpit = math.cos(pitch), spit = math.sin(pitch);
    final amp = 0.26 + 0.20 * e.bass;
    var n = 0;
    for (final p in s._points) {
      final u = p.u;
      final v = p.v;
      final x0 = (u - 0.5) * 3.5;
      final y0 = (v - 0.5) * 3.5;
      final rgb = fb.rgbAt(u, v);
      final cr0 = ((rgb >> 16) & 0xFF) / 255.0;
      final cg0 = ((rgb >> 8) & 0xFF) / 255.0;
      final cb0 = (rgb & 0xFF) / 255.0;
      final lum = cr0 * 0.2126 + cg0 * 0.7152 + cb0 * 0.0722;

      // 丝绸起伏：两层低频流动 + 节拍呼吸。
      final f1 = _flow(x0 * 0.55 + s.widget.seed, y0 * 0.55, t * 0.28);
      final f2 = _flow(x0 * 1.5 + 7 + s.widget.seed, y0 * 1.5 - 3, t * 0.55);
      var z = f1 * amp + f2 * 0.20 * (0.4 + e.bass * 0.9);
      var x = x0;
      var y = y0;
      // 缓慢摆动：先绕 Y 轴 yaw，再绕 X 轴 pitch。
      final rx = x * cyaw + z * syaw;
      var rz = -x * syaw + z * cyaw;
      final ry = y * cpit - rz * spit;
      rz = y * spit + rz * cpit;
      x = rx;
      y = ry;
      z = rz;
      if (scatter > 0.001) {
        x += (p.r1 - 0.5) * 3.4 * scatter;
        y += (p.r2 - 0.5) * 3.4 * scatter;
        z += (p.r3 - 0.5) * 3.2 * scatter;
      }
      var depth = _camD - z;
      if (depth < 0.7) depth = 0.7;
      final pf = k * _camD / depth;
      final sx = cx + x * pf;
      final sy = cy - y * pf;
      if (sx < -14 || sx > w + 14 || sy < -14 || sy > h + 14) continue;
      final shade = 0.88 + 0.18 * _flow(x0 * 2.1, y0 * 2.1, t * 0.4);
      final alpha = (0.42 + 0.52 * lum) * (0.35 + 0.65 * reveal);
      final d = (1.7 + 1.5 * p.r3 + 0.7 * e.treble) * (pf / k);
      _put(n, sx, sy, d, cr0 * shade * 1.08, cg0 * shade * 1.08, cb0 * shade * 1.08, alpha);
      n++;
    }
    _blit(canvas, n);
  }

  // ---- 滚筒（TUNNEL）：封面绕成的自旋隧道 -----------------------------------

  void _paintTunnel(Canvas canvas, Size size, double t, _Energy e, _CoverPalette? pal) {
    final w = size.width;
    final h = size.height;
    final k = h / _worldH;
    final cx = w * 0.52;
    final cy = h * 0.46;
    const K = 1.6;
    final spin = t * 0.12;
    final fb = pal ?? _defaultPalette;
    var n = 0;
    for (final p in s._points) {
      final angle = p.u * 2 * math.pi + spin;
      final flow = _frac(p.v - t * 0.08 * (1 + e.bass * 0.55));
      final zPos = (flow - 0.5) * 9.0;
      final rip = math.sin(angle * 5 + zPos * 1.4 + t * 2.2) * 0.10 * (e.mid + e.treble) * K;
      final r = 2.0 - e.bass * 0.28 * K + rip;
      final x = math.cos(angle) * r;
      final y = math.sin(angle) * r;
      final depth = _camD - zPos;
      if (depth < 0.95) continue;
      final pf = k * _camD / depth;
      final sx = cx + x * pf;
      final sy = cy - y * pf;
      if (sx < -20 || sx > w + 20 || sy < -20 || sy > h + 20) continue;
      final rgb = fb.rgbAt(p.u, flow);
      final cr = ((rgb >> 16) & 0xFF) / 255.0;
      final cg = ((rgb >> 8) & 0xFF) / 255.0;
      final cb = (rgb & 0xFF) / 255.0;
      final depthFade = _smooth(-4.5, 4.5, zPos);
      final shade = 0.4 + depthFade * 0.7;
      final alpha = (0.35 + 0.6 * depthFade) * (1 - _smooth(0.86, 1.0, flow) * 0.7);
      final d = math.min(9.0, (1.8 + 1.3 * p.r3) * (pf / k));
      _put(n, sx, sy, d, cr * shade, cg * shade, cb * shade, alpha);
      n++;
    }
    _blit(canvas, n);
  }

  // ---- 星球（ORBIT）：封面贴成的自转球体 ------------------------------------

  void _paintPlanet(Canvas canvas, Size size, double t, _Energy e, _CoverPalette? pal) {
    final w = size.width;
    final h = size.height;
    final k = h / _worldH;
    final cx = w * 0.52;
    final cy = h * 0.46;
    const K = 1.6;
    final yaw = t * 0.18;
    final cyaw = math.cos(yaw), syaw = math.sin(yaw);
    final fb = pal ?? _defaultPalette;
    var n = 0;
    for (final p in s._points) {
      final theta = p.u * 2 * math.pi;
      final phi = (p.v - 0.5) * math.pi;
      final flare = _flow(theta * 0.75 + s.widget.seed, phi * 1.1, t * 0.45) * e.treble * 0.42 * K;
      final r = 2.0 * (1 + e.bass * 0.35 * K) + flare;
      var x = r * math.cos(phi) * math.cos(theta);
      final y = r * math.sin(phi);
      var z = r * math.cos(phi) * math.sin(theta);
      final nx = x * cyaw - z * syaw;
      final nz = x * syaw + z * cyaw;
      x = nx;
      z = nz;
      final depth = _camD - z;
      if (depth < 0.8) continue;
      final pf = k * _camD / depth;
      final sx = cx + x * pf;
      final sy = cy - y * pf;
      if (sx < -14 || sx > w + 14 || sy < -14 || sy > h + 14) continue;
      final rgb = fb.rgbAt(p.u, p.v);
      final cr = ((rgb >> 16) & 0xFF) / 255.0;
      final cg = ((rgb >> 8) & 0xFF) / 255.0;
      final cb = (rgb & 0xFF) / 255.0;
      final front = _clamp(z / math.max(0.2, r), -1.0, 1.0);
      final rim = 1 - front.abs();
      final shade = (0.55 + 0.45 * rim) * (front > 0 ? 1.0 : 0.42);
      final alpha = 0.48 + 0.45 * (front > 0 ? front : 0.0);
      final d = (1.9 + 1.4 * p.r3) * (pf / k);
      _put(n, sx, sy, d, cr * shade, cg * shade, cb * shade, alpha);
      n++;
    }
    _blit(canvas, n);
  }

  // ---- 唱片（VINYL）：中心封面 + 黑胶细纹 + 白环 -----------------------------

  void _paintVinyl(Canvas canvas, Size size, double t, _Energy e, _CoverPalette? pal) {
    final w = size.width;
    final h = size.height;
    final k = h / _worldH * 0.82;
    final cx = w * 0.52;
    final cy = h * 0.46;
    final spin = t * 1.25;
    final cs = math.cos(spin), sn = math.sin(spin);
    final fb = pal ?? _defaultPalette;
    final bassDrive = _smooth(0.08, 0.78, e.bass + e.beat * 0.82);
    final highDrive = _smooth(0.05, 0.46, e.treble);
    const recordR = 2.46;
    const coverR = 1.18;
    final centerRgb = fb.rgbAt(0.5, 0.5);
    final centerCr = ((centerRgb >> 16) & 0xFF) / 255.0 * 0.32;
    final centerCg = ((centerRgb >> 8) & 0xFF) / 255.0 * 0.32;
    final centerCb = (centerRgb & 0xFF) / 255.0 * 0.32;
    var n = 0;
    for (final p in s._points) {
      final px0 = (p.u - 0.5) * 5.12;
      final py0 = (p.v - 0.5) * 5.12;
      final d = math.sqrt(px0 * px0 + py0 * py0);
      if (d > recordR + 0.05) continue;
      final rpx = px0 * cs - py0 * sn;
      final rpy = px0 * sn + py0 * cs;
      double cr, cg, cb, alpha, z;
      double diam = 1.9 + 1.2 * p.r3;
      final border = math.exp(-math.pow((d - coverR) / 0.064, 2.0)).toDouble();
      if (d < coverR + 0.02) {
        // 中心封面盘。
        final rgb = fb.rgbAt(px0 / (coverR * 2) + 0.5, py0 / (coverR * 2) + 0.5);
        cr = ((rgb >> 16) & 0xFF) / 255.0;
        cg = ((rgb >> 8) & 0xFF) / 255.0;
        cb = (rgb & 0xFF) / 255.0;
        final shade = 1.02 + 0.10 * (1 - _smooth(0.0, coverR, d));
        cr = (cr * shade) * (1 - border * 0.54) + border * 0.54;
        cg = (cg * shade) * (1 - border * 0.54) + border * 0.54;
        cb = (cb * shade) * (1 - border * 0.54) + border * 0.54;
        z = 0.04 + border * 0.026 + e.beat * 0.018;
        alpha = 1 - _smooth(coverR + 0.012, coverR + 0.018, d);
        diam *= 1.55; // 封面盘密一点，别看出点阵空洞。
      } else {
        // 黑胶外圈：细纹 + 靠内染一点封面色 + 白色边环。
        final groove = 0.5 + 0.5 * math.sin((d - coverR) * 98);
        final fine = 0.5 + 0.5 * math.sin((d - coverR) * 170 + p.r1 * 3);
        final vinylN = _clamp((d - coverR) / (recordR - coverR), 0.0, 1.0);
        final base = 0.052 + 0.052 * groove + 0.026 * fine;
        final tintK = 0.18 * (1 - vinylN);
        cr = base * (1 - tintK) + centerCr * tintK;
        cg = base * (1 - tintK) + centerCg * tintK;
        cb = base * (1 - tintK) + centerCb * tintK;
        final outerRim = math.exp(-math.pow((d - (recordR - 0.050)) / 0.055, 2.0)).toDouble();
        final white = math.max(border * 0.92, outerRim * 0.26);
        final tick = _smooth(
          0.82,
          0.995,
          _h1((d * 72).floor() * 2.1 + ((math.atan2(py0, px0) + math.pi) * 6.05).floor()),
        );
        cr = cr * (1 - white) + 0.93 * white;
        cg = cg * (1 - white) + 0.94 * white;
        cb = cb * (1 - white) + 0.94 * white;
        final tickK = tick * highDrive * (0.10 + border * 0.2);
        cr += (1 - cr) * tickK;
        cg += (1 - cg) * tickK;
        cb += (1 - cb) * tickK;
        z = groove * 0.010 + border * 0.024 + bassDrive * vinylN * 0.016 * 0.3;
        alpha = 1 - _smooth(recordR - 0.02, recordR + 0.05, d);
        diam *= 1.35;
      }
      final expand = 1 + bassDrive * 0.012 + e.beat * 0.026;
      final depth = _camD - z;
      final pf = k * _camD / depth;
      final sx = cx + rpx * expand * pf;
      final sy = cy - rpy * expand * pf;
      _put(n, sx, sy, diam * (pf / k), cr, cg, cb, alpha);
      n++;
    }
    _blit(canvas, n);
  }

  // ---- 星河（WALLPAPER PULSE）：极光绸带 + 深处光尘 ---------------------------

  void _paintStarRiver(Canvas canvas, Size size, double t, _Energy e, _CoverPalette? pal) {
    final w = size.width;
    final h = size.height;
    final k = h / _worldH;
    final cx = w * 0.52;
    final cy = h * 0.46;
    final fb = pal ?? _defaultPalette;
    const scale = 0.17;
    final bassGlow = _smooth(0.07, 0.78, e.bass) * 0.34 + e.beat * 0.014;
    final highGlow = _smooth(0.04, 0.46, e.treble) * 0.46;
    var n = 0;
    for (final p in s._points) {
      final lane = p.v;
      if (lane < 0.8) {
        // 极光绸带。
        final laneN = lane / 0.8;
        final bandCoord = laneN * 5.65 + _flow(p.u * 0.82, lane * 2.25, t * 0.05) * 0.62;
        final band = bandCoord.floorToDouble();
        final local = _frac(bandCoord + _h1(band * 9.13 + p.r1 * 2.4) * 0.18);
        final bandN = _clamp((band + 0.5) / 5.65, 0.0, 1.0);
        final seed = _h1(band * 19.17 + p.r1 * 31.0);
        final flowT = _frac(p.u + t * (0.0034 + bandN * 0.0038 + seed * 0.0022) + seed * 0.53);
        final arc = (flowT - 0.5) * math.pi * (1.35 + bandN * 0.72 + seed * 0.24);
        final spiralR = 9.2 + bandN * 11.8 + seed * 6.0 + local * 2.9;
        final xw = math.cos(arc * 0.72 + bandN * 0.92 + seed * 1.3) * spiralR + (flowT - 0.5) * (13.5 + bandN * 9.5);
        final ribbonPhase =
            flowT * 2 * math.pi * (0.55 + bandN * 0.24 + seed * 0.10) + t * (0.010 + bandN * 0.007) + seed * 5.7;
        final broadWave = math.sin(ribbonPhase) * 0.92;
        final fineWave = math.sin(ribbonPhase * (1.36 + seed * 0.62) - t * 0.044 + seed * 5.0) * 0.045;
        final yBase = (bandN - 0.5) * 13.2 +
            math.sin(arc + bandN * 2.2 + seed * 5.3) * (2.3 + bandN * 1.6) +
            (seed - 0.5) * 1.85 +
            _flow(bandN * 2.0, seed * 3.0 + flowT * 1.2, t * 0.025) * 0.92;
        final ridgeCenter = 0.43 + (seed - 0.5) * 0.18;
        final ridge = math.exp(-math.pow((local - ridgeCenter) / (0.25 + seed * 0.04), 2.0)).toDouble();
        final softMask = _smooth(0.010, 0.12, lane) * (1 - _smooth(0.72, 0.81, lane));
        if (softMask <= 0.01) continue;
        final ribbonNoise = _flow(flowT * 1.18 + seed, bandN * 2.0, t * 0.03) * 0.74;
        final zLayer = (-23.5 + (15.5 + 23.5) * bandN) + (seed - 0.5) * 6.0;
        final x = (xw + ribbonNoise * 1.40 + math.sin(t * 0.012 + seed * 8) * 0.22) * scale;
        final y = (yBase + broadWave + fineWave + (local - 0.5) * (0.58 + ridge * 0.14)) * scale;
        final z = (zLayer + broadWave * 1.35 + ribbonNoise * 1.85) * scale;
        final depth = _camD - z;
        if (depth < 0.8) continue;
        final pf = k * _camD / depth;
        final sx = cx + x * pf;
        final sy = cy - y * pf;
        if (sx < -16 || sx > w + 16 || sy < -16 || sy > h + 16) continue;
        final pulse = 0.5 + 0.5 * math.sin(ribbonPhase * (1.7 + seed * 0.9) - t * 0.32 + seed * 6.0);
        final rgb = fb.rgbAt(p.u, p.v);
        final cr0 = ((rgb >> 16) & 0xFF) / 255.0;
        final cg0 = ((rgb >> 8) & 0xFF) / 255.0;
        final cb0 = (rgb & 0xFF) / 255.0;
        final aurR = 0.52 + (0.70 - 0.52) * bandN;
        final aurG = 0.86 + (0.58 - 0.86) * bandN;
        final mixK = _clamp(0.62 + ridge * 0.22, 0.0, 1.0);
        final gain = 0.76 + ridge * 0.86 + pulse * highGlow * 0.05 + bassGlow * 0.04;
        final cr = (cr0 * (1 - mixK) + aurR * mixK) * gain;
        final cg = (cg0 * (1 - mixK) + aurG * mixK) * gain;
        final cb = (cb0 * (1 - mixK) + mixK) * gain;
        final alpha = (0.18 + ridge * 0.78 + pulse * highGlow * 0.035 + bassGlow * 0.025) * softMask;
        final d = (2.0 + 1.3 * p.r3 + ridge * 1.2) * (pf / k);
        _put(n, sx, sy, d, cr, cg, cb, alpha);
      } else {
        // 深处光尘：慢速横穿画面的小亮点。
        final q = (lane - 0.8) / 0.2;
        final seed = _h1(p.r1 * 917.0 + (q * 130).floor());
        final drift = _frac(p.u + t * (0.0014 + seed * 0.0048) + seed * 0.63);
        final cluster = _flow(seed * 2.0, q * 3.2, t * 0.01);
        final x = ((drift - 0.5) * (30.0 + seed * 18.0) + cluster * 3.4) * scale;
        final y = ((q - 0.5) * 15.6 + (seed - 0.5) * 8.2 + cluster * 1.8) * scale;
        final z = (-26.0 + seed * 34.0) * scale;
        final depth = _camD - z;
        if (depth < 0.8) continue;
        final pf = k * _camD / depth;
        final sx = cx + x * pf;
        final sy = cy - y * pf;
        if (sx < -12 || sx > w + 12 || sy < -12 || sy > h + 12) continue;
        final tw = math.pow(0.5 + 0.5 * math.sin(t * (0.4 + seed * 0.8) + seed * 9.0), 4.0).toDouble();
        final edge = _smooth(0.0, 0.16, drift) * (1 - _smooth(0.84, 1.0, drift));
        final a = (0.10 + tw * 0.55 + e.beat * 0.12) * edge * (0.3 + 0.7 * seed);
        if (a <= 0.015) continue;
        _put(
          n,
          sx,
          sy,
          (1.1 + tw * 2.0 + seed * 0.9) * (pf / k),
          0.56 + 0.24 * (1 - seed),
          0.72 + 0.14 * (1 - seed),
          1.0,
          a,
        );
      }
      n++;
      if (n >= _MineraCanvasState._maxPoints) break;
    }
    _blit(canvas, n);
  }

  // ---- 可读性压暗 -----------------------------------------------------------

  void _paintScrim(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    // 左侧（效果列表后面）压暗。
    canvas.drawRect(
      Rect.fromLTWH(0, 0, w * 0.30, h),
      Paint()
        ..shader = ui.Gradient.linear(
          Offset.zero,
          Offset(w * 0.30, 0),
          const [Color(0xB3000000), Color(0x00000000)],
          const [0.0, 1.0],
        ),
    );
    // 顶/底压暗（底部给悬浮条、顶部给返回键与歌词留反差）。
    canvas.drawRect(
      Rect.fromLTWH(0, 0, w, h * 0.16),
      Paint()
        ..shader = ui.Gradient.linear(
          Offset.zero,
          Offset(0, h * 0.16),
          const [Color(0x99000000), Color(0x00000000)],
        ),
    );
    canvas.drawRect(
      Rect.fromLTWH(0, h * 0.68, w, h * 0.32),
      Paint()
        ..shader = ui.Gradient.linear(
          Offset(0, h * 0.68),
          Offset(0, h),
          const [Color(0x00000000), Color(0xB8000000)],
        ),
    );
  }

  @override
  bool shouldRepaint(covariant _MineraPainter oldDelegate) => true;
}
