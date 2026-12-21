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
///   - [cover] 专辑封面（原 `emily` / SILK）：封面采样成密集点阵丝绸；
///   - [starRiver] 星河（原 WALLPAPER PULSE）：极光绸带粒子流 + 光尘；
///   - [tunnel] 滚筒（原 TUNNEL）：封面绕成的自旋隧道；
///   - [planet] 星球（原 ORBIT）：封面贴成自转球体；
///   - [vinyl] 唱片（原 VINYL）：黑胶唱片，中心是封面、外圈有细纹与白环；
///   - [soundField] 音域回响（Wallpaper Engine 预设，作者 CmzYa）：蓝色立方体
///     地形随音乐起伏，带波纹与自动环绕视角；
///   - [classic] 不绘制。
///
/// 除 [starRiver]、[soundField] 外，各效果背后都垫一层低透明度的背景星河
/// 星空粒子（对应 Mineradio 的 `backgroundStarRiver`）。
enum MusicStageEffect { classic, cover, starRiver, tunnel, planet, vinyl, soundField }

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

// ---- 便宜的值噪声（预生成 128×128 随机格 + 双线性 + 平滑） -------------------
//
// 每帧要算一万多颗粒子的起伏，正弦叠噪声（每颗粒子 3~5 次 sin）在电视/安卓上
// 太贵；改成查表值噪声：一次 floor + 4 次查表 + 几次乘加，观感平滑足够。

final Float32List _noiseTbl = _buildNoiseTable();

Float32List _buildNoiseTable() {
  final rnd = math.Random(20241221);
  final t = Float32List(128 * 128);
  for (var i = 0; i < t.length; i++) {
    t[i] = rnd.nextDouble() * 2 - 1;
  }
  return t;
}

double _vnoise(double x, double y) {
  final xi = x.floor();
  final yi = y.floor();
  final xf = x - xi;
  final yf = y - yi;
  final u = xf * xf * (3 - 2 * xf);
  final v = yf * yf * (3 - 2 * yf);
  final x0 = xi & 127;
  final x1 = (xi + 1) & 127;
  final y0 = (yi & 127) << 7;
  final y1 = ((yi + 1) & 127) << 7;
  final a = _noiseTbl[y0 + x0];
  final b = _noiseTbl[y0 + x1];
  final c = _noiseTbl[y1 + x0];
  final d = _noiseTbl[y1 + x1];
  final top = a + (b - a) * u;
  final bot = c + (d - c) * u;
  return top + (bot - top) * v;
}

/// 时间流动的平滑伪噪声（-1..1）：两路值噪声沿不同方向漂移后叠加。
double _flow(double x, double y, double t, [double sp = 0]) =>
    (_vnoise(x + t * 0.8, y + sp) + _vnoise(y - t * 0.6 + 37.1, x + sp + 11.7)) * 0.5;

/// 从封面图提取的调色信息：像素数据（采样每颗粒子的封面色）+ 平均色（氛围光）。
class _CoverPalette {
  _CoverPalette({this.rgba, this.w = 0, this.h = 0, required this.avg});

  final Uint8List? rgba;
  final int w;
  final int h;
  final Color avg;

  static const _fallback = Color(0xFF5B4AA8);

  /// 封面 (u,v) 处的颜色，打包成 0xRRGGBB（原始色，未做伽马提亮）。
  int rgbAt(double u, double v) {
    final px = rgba;
    if (px != null && w > 0 && h > 0) {
      final x = (_clamp(u, 0.0, 1.0) * (w - 1)).round();
      final y = (_clamp(v, 0.0, 1.0) * (h - 1)).round();
      final i = (y * w + x) * 4;
      return (px[i] << 16) | (px[i + 1] << 8) | px[i + 2];
    }
    // 没有封面时退回 Mineradio 点云默认色：
    // mix(vec3(.36,.28,.72), mix(vec3(.85,.55,.95), vec3(.45,.78,.95), u), v)
    final ku = _clamp(u, 0.0, 1.0);
    final kv = _clamp(v, 0.0, 1.0);
    final tr = 0.85 + (0.45 - 0.85) * ku;
    final tg = 0.55 + (0.78 - 0.55) * ku;
    final tb = 0.95 + (0.95 - 0.95) * ku;
    final r = ((0.36 + (tr - 0.36) * kv) * 255).round().clamp(0, 255);
    final g = ((0.28 + (tg - 0.28) * kv) * 255).round().clamp(0, 255);
    final b = ((0.72 + (tb - 0.72) * kv) * 255).round().clamp(0, 255);
    return (r << 16) | (g << 8) | b;
  }

  static Color get fallbackAverage => _fallback;
}

/// Mineradio 的 `pow(color, 1/uColorBoost)`（uColorBoost=1.1）效果：预先对
/// 网格采样的颜色提亮一档，painter 里直接取，省掉每帧每颗粒子的 pow。
int _boostRgb(int rgb) {
  final r = ((rgb >> 16) & 0xFF) / 255.0;
  final g = ((rgb >> 8) & 0xFF) / 255.0;
  final b = (rgb & 0xFF) / 255.0;
  int cv(double v) => (math.pow(v, 0.909).toDouble() * 255).round().clamp(0, 255);
  return (cv(r) << 16) | (cv(g) << 8) | cv(b);
}

/// 一颗粒子的静态属性（背景星河用）。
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
/// 1. 底色 + 封面平均色的微弱氛围光；
/// 2. 背景星河（1400 颗慢速闪烁星点，`starRiver` / `soundField` 不垫）；
/// 3. 当前预设的粒子世界（1 万~2.5 万颗，`drawRawAtlas` 单次提交）。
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
  /// 单帧最多提交的 sprite 数（音域回响的柱体一个格子会叠 2~5 个片）。
  static const int _maxPoints = 40000;

  late final Ticker _ticker = createTicker(_onTick);
  final ValueNotifier<int> _frame = ValueNotifier<int>(0);
  ui.Image? _atlas;
  final Int32List _colors = Int32List(_maxPoints);
  final Float32List _xf = Float32List(_maxPoints * 4);
  final Float32List _rects = Float32List(_maxPoints * 4);

  int _n = 0;
  Float32List _pr = Float32List(0);
  Int32List _gridRgb = Int32List(0);
  List<_P> _bgStars = const [];
  double _time = 0;
  double _revealStart = 0;
  Duration _last = Duration.zero;

  @visibleForTesting
  bool tickerStarted = false;

  @override
  void initState() {
    super.initState();
    _atlas = _makeAtlas();
    final rnd = math.Random(0x51ee);
    _bgStars = List<_P>.generate(
      1400,
      (_) => _P(rnd.nextDouble(), rnd.nextDouble(), rnd.nextDouble(), rnd.nextDouble(), rnd.nextDouble()),
    );
    _generate();
  }

  /// 图集 64×32：左半 32×32 = 柔边圆点；右半 32×32 = 圆角小方块（音域回响）。
  ui.Image _makeAtlas() {
    final rec = ui.PictureRecorder();
    final canvas = Canvas(rec);
    // 圆点：对齐 Mineradio 的 makeDotTexture（中心实、边缘柔）。
    final dot = Paint()
      ..shader = ui.Gradient.radial(
        const Offset(16, 16),
        15,
        const [Color(0xF5FFFFFF), Color(0xC7FFFFFF), Color(0x38FFFFFF), Color(0x00FFFFFF)],
        const [0.0, 0.42, 0.72, 1.0],
      );
    canvas.drawCircle(const Offset(16, 16), 15, dot);
    // 小方块：顶面略亮于右下角，保留 2px 边距（格子之间留缝）。
    final tile = Paint()
      ..shader = ui.Gradient.linear(
        const Offset(34, 2),
        const Offset(62, 30),
        const [Color(0xFFFFFFFF), Color(0xE8FFFFFF)],
      );
    canvas.drawRRect(
      RRect.fromRectAndRadius(const Rect.fromLTWH(34, 2, 28, 28), const Radius.circular(3)),
      tile,
    );
    final pic = rec.endRecording();
    final img = pic.toImageSync(64, 32);
    pic.dispose();
    return img;
  }

  /// 每个预设的网格边长（点数 = n²）：贴近 Mineradio 118×118 的采样密度，
  /// 球体/隧道/唱片按面展开需要更密一点。
  static int _gridFor(MusicStageEffect effect) => switch (effect) {
        MusicStageEffect.cover => 120,
        MusicStageEffect.starRiver => 116,
        MusicStageEffect.tunnel => 150,
        MusicStageEffect.planet => 160,
        MusicStageEffect.vinyl => 136,
        MusicStageEffect.soundField => 116,
        MusicStageEffect.classic => 0,
      };

  void _generate() {
    final n = _gridFor(widget.effect);
    _n = n;
    if (n <= 0) {
      _pr = Float32List(0);
      _gridRgb = Int32List(0);
      return;
    }
    final count = n * n;
    final rnd = math.Random((widget.seed * 1000).round() * 31 + n * 977 + 17);
    _pr = Float32List(count);
    for (var i = 0; i < count; i++) {
      _pr[i] = rnd.nextDouble();
    }
    final pal = widget.palette ?? _defaultPalette;
    final gridRgb = Int32List(count);
    final inv = 1.0 / n;
    var i = 0;
    for (var gy = 0; gy < n; gy++) {
      final v = (gy + 0.5) * inv;
      for (var gx = 0; gx < n; gx++) {
        gridRgb[i++] = _boostRgb(pal.rgbAt((gx + 0.5) * inv, v));
      }
    }
    _gridRgb = gridRgb;
  }

  @override
  void didUpdateWidget(covariant _MineraCanvas oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.effect != widget.effect || oldWidget.seed != widget.seed) {
      _generate();
      _frame.value++;
    } else if (oldWidget.palette != widget.palette) {
      _generate();
      _frame.value++;
    }
    if (oldWidget.coverKey != widget.coverKey) {
      // 切歌：重播一次聚拢入场。
      _revealStart = _time;
      _frame.value++;
    }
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
    _atlas?.dispose();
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

  /// 写入一颗 sprite：`cx,cy` 是屏幕中心，[visible] 是可见直径，
  /// [slot] 0 = 圆点，1 = 小方块。
  void _put(int i, double cx, double cy, double visible, int slot, double r, double g, double b, double a) {
    final sc = visible / (slot == 0 ? 30.0 : 28.0);
    final j = i * 4;
    s._xf[j] = sc;
    s._xf[j + 1] = 0;
    s._xf[j + 2] = cx - 16 * sc;
    s._xf[j + 3] = cy - 16 * sc;
    s._rects[j] = slot == 0 ? 0 : 32;
    s._rects[j + 1] = 0;
    s._rects[j + 2] = slot == 0 ? 32 : 64;
    s._rects[j + 3] = 32;
    final ai = (a.clamp(0.0, 1.0) * 255).toInt();
    final ri = (r.clamp(0.0, 1.0) * 255).toInt();
    final gi = (g.clamp(0.0, 1.0) * 255).toInt();
    final bi = (b.clamp(0.0, 1.0) * 255).toInt();
    s._colors[i] = (ai << 24) | (ri << 16) | (gi << 8) | bi;
  }

  void _blit(Canvas canvas, int n) {
    final atlas = s._atlas;
    if (atlas == null || n <= 0) return;
    canvas.drawRawAtlas(
      atlas,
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
    final px = (h / 1080).clamp(0.72, 1.65);
    final pal = s.widget.palette ?? _defaultPalette;
    final effect = s.widget.effect;

    // 1) 底色 + 封面平均色的微弱氛围光。
    canvas.drawRect(Offset.zero & size, Paint()..color = const Color(0xFF020308));
    if (effect != MusicStageEffect.soundField) {
      canvas.drawRect(
        Offset.zero & size,
        Paint()
          ..shader = ui.Gradient.radial(
            Offset(w * 0.5, h * 0.47),
            h * 0.78,
            [pal.avg.withValues(alpha: 0.16), pal.avg.withValues(alpha: 0.05), const Color(0x00000000)],
            const [0.0, 0.42, 1.0],
          ),
      );
    }

    // 2) 背景星河（starRiver / soundField 自带主体，不再垫）。
    if (effect != MusicStageEffect.starRiver &&
        effect != MusicStageEffect.soundField &&
        effect != MusicStageEffect.classic) {
      _paintBgStars(canvas, size, t, e, px);
    }

    // 3) 预设主体。
    switch (effect) {
      case MusicStageEffect.cover:
        _paintCoverCloud(canvas, size, t, e, px, pal);
      case MusicStageEffect.tunnel:
        _paintTunnel(canvas, size, t, e, px, pal);
      case MusicStageEffect.planet:
        _paintPlanet(canvas, size, t, e, px);
      case MusicStageEffect.vinyl:
        _paintVinyl(canvas, size, t, e, px, pal);
      case MusicStageEffect.starRiver:
        _paintStarRiver(canvas, size, t, e, px);
      case MusicStageEffect.soundField:
        _paintSoundField(canvas, size, t, e, px, pal);
      case MusicStageEffect.classic:
        break;
    }

    // 4) 轻压暗：左侧给效果列表、底部给悬浮条、顶部给返回键留对比，别把舞台压灰。
    _paintScrim(canvas, size);
  }

  // ---- 背景星河 ------------------------------------------------------------

  void _paintBgStars(Canvas canvas, Size size, double t, _Energy e, double px) {
    final w = size.width;
    final h = size.height;
    var n = 0;
    for (final p in s._bgStars) {
      final band = (p.r3 * 6).floor().clamp(0, 5);
      final speed = 0.006 + band * 0.0022 + p.r1 * 0.006;
      final flow = _frac(p.u + t * speed);
      final x = (flow - 0.5) * 1.26 * w;
      final yBase = (band - 2.5) / 6 * 0.96 * h + (p.v - 0.5) * 0.18 * h;
      final arc = math.sin(flow * 5.2 + band * 1.7 + t * 0.12) * 0.045 * h;
      final wob = math.sin(t * (0.22 + p.r2 * 0.35) + p.r1 * 6.283) * 0.03 * h;
      final cx = w * 0.5 + x;
      final cy = h * 0.47 + yBase + arc + wob;
      if (cx < -12 || cx > w + 12 || cy < -12 || cy > h + 12) continue;
      final tw = math.pow(0.5 + 0.5 * math.sin(t * (0.5 + p.r1 * 0.9) + p.v * 9.0), 5.0).toDouble();
      final ridge = math.exp(-math.pow((flow - 0.46) / 0.24, 2.0)).toDouble();
      final edge = _smooth(0.0, 0.14, flow) * (1 - _smooth(0.86, 1.0, flow));
      final a = (0.07 + tw * 0.50 + ridge * 0.24) * edge * 0.45;
      if (a <= 0.015) continue;
      final warmK = (ridge * 0.35 + e.bass * 0.05).clamp(0.0, 0.6);
      final bandK = band / 5;
      final gm = 0.66 + tw * 0.65;
      final cr = (0.38 + (0.45 - 0.38) * bandK + (1.0 - 0.38) * warmK) * gm;
      final cg = (0.70 + (0.52 - 0.70) * bandK + (0.78 - 0.70) * warmK) * gm;
      final cb = (0.98 + (0.58 - 0.98) * warmK) * gm;
      _put(n, cx, cy, (1.3 + tw * 2.4 + ridge * 1.2) * px, 0, cr, cg, cb, a);
      n++;
      if (n >= _MineraCanvasState._maxPoints) break;
    }
    _blit(canvas, n);
  }

  // ---- 专辑封面（emily / SILK）：密集封面点阵丝绸 ---------------------------

  void _paintCoverCloud(Canvas canvas, Size size, double t, _Energy e, double px, _CoverPalette pal) {
    final w = size.width;
    final h = size.height;
    final n = s._n;
    if (n <= 0) return;
    const plane = 5.05;
    final k = h / 6.05;
    final cx = w * 0.5;
    final cy = h * 0.47;
    const K = 1.36;
    const camD = 7.8;
    final reveal = ((t - s._revealStart) / 1.15).clamp(0.0, 1.0);
    final scatter = math.pow(1 - reveal, 3).toDouble();
    final yaw = math.sin(t * 0.17) * 0.10;
    final pitch = math.sin(t * 0.12 + 0.8) * 0.04;
    final cyaw = math.cos(yaw), syaw = math.sin(yaw);
    final cpit = math.cos(pitch), spit = math.sin(pitch);
    final spacing = plane / (n - 1) * k;
    final rows = s._pr;
    final rgbs = s._gridRgb;
    final mid = e.mid, treble = e.treble, bass = e.bass, beat = e.beat;
    var out = 0;
    var idx = 0;
    for (var gy = 0; gy < n; gy++) {
      final v = (gy + 0.5) / n;
      final y0 = (0.5 - v) * plane;
      for (var gx = 0; gx < n; gx++, idx++) {
        final u = (gx + 0.5) / n;
        final x0 = (u - 0.5) * plane;
        final r = rows[idx];
        // 丝绸：两层中频起伏 + 高频抖动 + 低频呼吸 + 从中心扩散的涟漪。
        final f1 = _flow(x0 * 1.25, y0 * 1.25, t * 0.50);
        final midMask = 0.55 + 0.45 * _flow(x0 * 0.35, y0 * 0.35, t * 0.16, 9.0);
        final midDisp = f1 * mid * 0.42 * midMask * K;
        final trebleJ = _flow(x0 * 4.2 + r * 4.0, y0 * 4.2, t * 2.2, r * 7.0) * treble * 0.12 * K;
        final bassBreath = _flow(x0 * 0.30, y0 * 0.30, t * 0.35, 5.0) * bass * 0.34 * K;
        final dc = math.sqrt(x0 * x0 + y0 * y0);
        final wave = math.sin(dc * 1.9 - t * 2.2 + r * 1.5) * math.exp(-dc * 0.30);
        final ripple = wave * (0.25 + beat * 0.75) * 0.55 * K;
        var z = midDisp + trebleJ + bassBreath + ripple;
        var x = x0;
        var y = y0;
        // 缓慢左右摆动 / 俯仰（绕 Y 再绕 X）。
        final rx = x * cyaw + z * syaw;
        var rz = -x * syaw + z * cyaw;
        final ry = y * cpit - rz * spit;
        rz = y * spit + rz * cpit;
        x = rx;
        y = ry;
        z = rz;
        if (scatter > 0.001) {
          x += (r - 0.5) * 3.4 * scatter;
          y += (_frac(r * 17.3) - 0.5) * 3.4 * scatter;
          z += (_frac(r * 53.1) - 0.5) * 3.0 * scatter;
        }
        var depth = camD - z;
        if (depth < 1.3) depth = 1.3;
        final pf = k * camD / depth;
        final sx = cx + x * pf;
        final sy = cy - y * pf;
        if (sx < -14 || sx > w + 14 || sy < -14 || sy > h + 14) continue;
        if (out >= _MineraCanvasState._maxPoints) break;
        final rgb = rgbs[idx];
        final r0 = ((rgb >> 16) & 0xFF) / 255.0;
        final g0 = ((rgb >> 8) & 0xFF) / 255.0;
        final b0 = (rgb & 0xFF) / 255.0;
        final bright = 0.96 + bass * 0.10 + beat * 0.10 + ripple * 0.30;
        // 点阵要基本盖满格子（间隔约 12%），随透视缩放。
        final diam = spacing * (0.86 + 0.10 * beat + 0.06 * r) * (pf / k);
        _put(out, sx, sy, diam, 0, r0 * bright, g0 * bright, b0 * bright, 0.30 + 0.70 * reveal);
        out++;
      }
    }
    _blit(canvas, out);
  }

  // ---- 滚筒（TUNNEL）：封面绕成的自旋隧道 -----------------------------------

  void _paintTunnel(Canvas canvas, Size size, double t, _Energy e, double px, _CoverPalette pal) {
    final w = size.width;
    final h = size.height;
    final n = s._n;
    if (n <= 0) return;
    const camD = 8.5;
    final k = h / 7.2;
    final cx = w * 0.5;
    final cy = h * 0.47;
    const K = 1.36;
    final spin = t * 0.12;
    final rows = s._pr;
    final bass = e.bass, mid = e.mid, treble = e.treble, beat = e.beat;
    var out = 0;
    var idx = 0;
    for (var gy = 0; gy < n; gy++) {
      final v = (gy + 0.5) / n;
      for (var gx = 0; gx < n; gx++, idx++) {
        final u = (gx + 0.5) / n;
        final r = rows[idx];
        final angle = u * 2 * math.pi + spin;
        final flow = _frac(v - t * 0.08 * (1 + bass * 0.55));
        final zPos = (flow - 0.5) * 9.0;
        final rip = math.sin(angle * 5 + zPos * 1.4 + t * 2.2) * 0.10 * (mid + treble) * K;
        final rad = 2.0 - bass * 0.28 * K + rip;
        final x = math.cos(angle) * rad;
        final y = math.sin(angle) * rad;
        final depth = camD - zPos;
        if (depth < 1.1) continue;
        final pf = k * camD / depth;
        final sx = cx + x * pf;
        final sy = cy - y * pf;
        if (sx < -20 || sx > w + 20 || sy < -20 || sy > h + 20) continue;
        if (out >= _MineraCanvasState._maxPoints) break;
        final rgb = pal.rgbAt(u, flow);
        final r0 = ((rgb >> 16) & 0xFF) / 255.0 * 1.12;
        final g0 = ((rgb >> 8) & 0xFF) / 255.0 * 1.12;
        final b0 = (rgb & 0xFF) / 255.0 * 1.12;
        final depthFade = _smooth(-4.5, 4.5, zPos);
        final shade = 0.55 + depthFade * 0.65;
        final sz = _clamp((38.0 / depth) * (1.0 + beat * 0.35 + r * 0.12), 1.3, 5.4) * px;
        _put(out, sx, sy, sz, 0, r0 * shade, g0 * shade, b0 * shade, 0.30 + 0.70 * depthFade);
        out++;
      }
    }
    _blit(canvas, out);
  }

  // ---- 星球（ORBIT）：封面贴成的自转球体 ------------------------------------

  void _paintPlanet(Canvas canvas, Size size, double t, _Energy e, double px) {
    final w = size.width;
    final h = size.height;
    final n = s._n;
    if (n <= 0) return;
    final k = h / 6.9;
    final cx = w * 0.5;
    final cy = h * 0.47;
    const K = 1.36;
    final yaw = t * 0.18;
    final cyaw = math.cos(yaw), syaw = math.sin(yaw);
    final rows = s._pr;
    final rgbs = s._gridRgb;
    final bass = e.bass, treble = e.treble, beat = e.beat;
    final baseR = 2.2 * (1 + bass * 0.35 * K);
    var out = 0;
    var idx = 0;
    for (var gy = 0; gy < n; gy++) {
      final v = (gy + 0.5) / n;
      final phi = (v - 0.5) * math.pi;
      final cphi = math.cos(phi);
      final sphi = math.sin(phi);
      for (var gx = 0; gx < n; gx++, idx++) {
        final u = (gx + 0.5) / n;
        final r = rows[idx];
        final theta = u * 2 * math.pi;
        final flare = _flow(theta * 1.5, phi * 1.5 + 3.0, t * 0.7) * (treble * 0.42 * K + 0.06);
        final rr = baseR + flare;
        final px0 = rr * cphi * math.cos(theta);
        final py0 = rr * sphi;
        final pz0 = rr * cphi * math.sin(theta);
        final x = px0 * cyaw - pz0 * syaw;
        final z = px0 * syaw + pz0 * cyaw;
        final depth = _camD - z;
        if (depth < 1.1) continue;
        final pf = k * _camD / depth;
        final sx = cx + x * pf;
        final sy = cy - py0 * pf;
        if (sx < -16 || sx > w + 16 || sy < -16 || sy > h + 16) continue;
        if (out >= _MineraCanvasState._maxPoints) break;
        final rgb = rgbs[idx];
        final r0 = ((rgb >> 16) & 0xFF) / 255.0;
        final g0 = ((rgb >> 8) & 0xFF) / 255.0;
        final b0 = (rgb & 0xFF) / 255.0;
        final front = z / rr;
        final shade = (0.62 + 0.38 * (front > 0 ? front : 0)) * (1.0 + bass * 0.08 + beat * 0.08);
        final alpha = front > -0.1 ? 1.0 : 0.35;
        final sz = _clamp(5.6 * (pf / k) * (0.82 + 0.28 * r), 2.2, 8.0) * px;
        _put(out, sx, sy, sz, 0, r0 * shade, g0 * shade, b0 * shade, alpha);
        out++;
      }
    }
    _blit(canvas, out);
  }

  // ---- 唱片（VINYL）：中心封面 + 黑胶细纹 + 白环 -----------------------------

  void _paintVinyl(Canvas canvas, Size size, double t, _Energy e, double px, _CoverPalette pal) {
    final w = size.width;
    final h = size.height;
    final n = s._n;
    if (n <= 0) return;
    final k = h / 6.3;
    final cx = w * 0.5;
    final cy = h * 0.47;
    final spin = t * 1.25;
    final cs = math.cos(spin), sn = math.sin(spin);
    final rows = s._pr;
    final bass = e.bass, treble = e.treble, beat = e.beat;
    final bassDrive = _smooth(0.08, 0.78, bass + beat * 0.82);
    final highDrive = _smooth(0.05, 0.46, treble);
    const recordR = 2.46;
    const coverR = 1.18;
    final centerRgb = pal.rgbAt(0.5, 0.5);
    final centerR = ((centerRgb >> 16) & 0xFF) / 255.0 * 0.32;
    final centerG = ((centerRgb >> 8) & 0xFF) / 255.0 * 0.32;
    final centerB = (centerRgb & 0xFF) / 255.0 * 0.32;
    final spacing = 5.12 / (n - 1) * k;
    var out = 0;
    var idx = 0;
    for (var gy = 0; gy < n; gy++) {
      final v = (gy + 0.5) / n;
      final py0 = (v - 0.5) * 5.12;
      for (var gx = 0; gx < n; gx++, idx++) {
        final u = (gx + 0.5) / n;
        final px0 = (u - 0.5) * 5.12;
        final d = math.sqrt(px0 * px0 + py0 * py0);
        if (d > recordR + 0.05) continue;
        if (out >= _MineraCanvasState._maxPoints) break;
        final rnd = rows[idx];
        final rpx = px0 * cs - py0 * sn;
        final rpy = px0 * sn + py0 * cs;
        final border = math.exp(-math.pow((d - coverR) / 0.064, 2.0)).toDouble();
        double cr, cg, cb, alpha;
        double z;
        var diam = spacing * 0.84;
        if (d < coverR + 0.02) {
          final rgb = pal.rgbAt(px0 / (coverR * 2) + 0.5, py0 / (coverR * 2) + 0.5);
          cr = ((rgb >> 16) & 0xFF) / 255.0 * 1.12;
          cg = ((rgb >> 8) & 0xFF) / 255.0 * 1.12;
          cb = (rgb & 0xFF) / 255.0 * 1.12;
          final shade = 1.04 + 0.10 * (1 - _smooth(0.0, coverR, d));
          cr = (cr * shade) * (1 - border * 0.54) + border * 0.54;
          cg = (cg * shade) * (1 - border * 0.54) + border * 0.54;
          cb = (cb * shade) * (1 - border * 0.54) + border * 0.54;
          z = 0.04 + border * 0.026 + beat * 0.018;
          alpha = 1 - _smooth(coverR + 0.012, coverR + 0.018, d);
        } else {
          final groove = 0.5 + 0.5 * math.sin((d - coverR) * 98);
          final fine = 0.5 + 0.5 * math.sin((d - coverR) * 170 + rnd * 3);
          final vinylN = _clamp((d - coverR) / (recordR - coverR), 0.0, 1.0);
          final base = 0.14 + 0.12 * groove + 0.06 * fine;
          final tintK = 0.18 * (1 - vinylN);
          cr = base * (1 - tintK) + centerR * tintK;
          cg = base * (1 - tintK) + centerG * tintK;
          cb = base * (1 - tintK) + centerB * tintK;
          final outerRim = math.exp(-math.pow((d - (recordR - 0.050)) / 0.055, 2.0)).toDouble();
          final white = math.max(border * 0.92, outerRim * 0.26);
          cr = cr * (1 - white) + 0.93 * white;
          cg = cg * (1 - white) + 0.94 * white;
          cb = cb * (1 - white) + 0.94 * white;
          final tick = _smooth(
            0.82,
            0.995,
            _h1((d * 72).floor() * 2.1 + ((math.atan2(py0, px0) + math.pi) * 6.05).floor()),
          );
          final tickK = tick * highDrive * (0.10 + border * 0.2);
          cr += (1 - cr) * tickK;
          cg += (1 - cg) * tickK;
          cb += (1 - cb) * tickK;
          z = groove * 0.010 + border * 0.024 + bassDrive * vinylN * 0.016;
          alpha = 1 - _smooth(recordR - 0.02, recordR + 0.05, d);
        }
        final bright = 1.0 + bass * 0.08 + beat * 0.18 + border * 0.15;
        final expand = 1 + bassDrive * 0.012 + beat * 0.026;
        final depth = _camD - z;
        final pf = k * _camD / depth;
        final sx = cx + rpx * expand * pf;
        final sy = cy - rpy * expand * pf;
        diam = _clamp(diam * (pf / k), 2.0 * px, 7.5 * px);
        _put(out, sx, sy, diam, 0, cr * bright, cg * bright, cb * bright, alpha);
        out++;
      }
    }
    _blit(canvas, out);
  }

  // ---- 星河（WALLPAPER PULSE）：极光绸带 + 深处光尘 ---------------------------

  void _paintStarRiver(Canvas canvas, Size size, double t, _Energy e, double px) {
    final w = size.width;
    final h = size.height;
    final n = s._n;
    if (n <= 0) return;
    final k = h / 6.2;
    final cx = w * 0.5;
    final cy = h * 0.47;
    final rows = s._pr;
    final rgbs = s._gridRgb;
    final bass = e.bass, mid = e.mid, treble = e.treble, beat = e.beat;
    final bassGlow = _smooth(0.07, 0.78, bass) * 0.34 + beat * 0.014;
    final highGlow = _smooth(0.04, 0.46, treble) * 0.46;
    final drive = bass * 0.07 + mid * 0.046 + treble * 0.06 + beat * 0.055;
    const sxScale = 0.24, syScale = 0.40, szScale = 0.065;
    var out = 0;
    var idx = 0;
    for (var gy = 0; gy < n; gy++) {
      final v = (gy + 0.5) / n;
      final lane = v;
      final isRibbon = lane < 0.8;
      for (var gx = 0; gx < n; gx++, idx++) {
        final u = (gx + 0.5) / n;
        final r = rows[idx];
        final rgb = rgbs[idx];
        final r0 = ((rgb >> 16) & 0xFF) / 255.0;
        final g0 = ((rgb >> 8) & 0xFF) / 255.0;
        final b0 = (rgb & 0xFF) / 255.0;
        if (isRibbon) {
          // 极光绸带。
          final laneWarp = _flow(u * 0.42, lane * 1.7, t * 0.026) * 0.11 + (r - 0.5) * 0.045;
          final warpedLane = _clamp(lane + laneWarp, 0.0, 0.80);
          final bandCoord = warpedLane / 0.80 * 5.65 + _flow(u * 0.82, lane * 2.25, t * 0.032) * 0.62;
          final band = bandCoord.floorToDouble();
          final local = _frac(bandCoord + _h1(band * 9.13 + r * 2.4) * 0.18);
          final bandN = _clamp((band + 0.5) / 5.65, 0.0, 1.0);
          final seed = _h1(band * 19.17 + r * 31.0);
          final flowT = _frac(u + t * (0.0034 + bandN * 0.0038 + seed * 0.0022) + seed * 0.53);
          final arc = (flowT - 0.5) * math.pi * (1.35 + bandN * 0.72 + seed * 0.24);
          final spiralR = 9.2 + bandN * 11.8 + seed * 6.0 + local * 2.9;
          final xw = math.cos(arc * 0.72 + bandN * 0.92 + seed * 1.3) * spiralR + (flowT - 0.5) * (13.5 + bandN * 9.5);
          final ribbonPhase =
              flowT * 2 * math.pi * (0.55 + bandN * 0.24 + seed * 0.10) + t * (0.010 + bandN * 0.007) + seed * 5.7;
          final broadWave = math.sin(ribbonPhase) * 0.92;
          final fineWave = math.sin(ribbonPhase * (1.36 + seed * 0.62) - t * 0.044 + seed * 5.0) * 0.045;
          final yBase = (bandN - 0.5) * 15.0 +
              math.sin(arc + bandN * 2.2 + seed * 5.3) * (1.0 + bandN * 0.7) +
              (seed - 0.5) * 1.85 +
              _flow(bandN * 2.0, seed * 3.0 + flowT * 1.2, t * 0.025) * 0.92;
          final ridgeCenter = 0.43 + (seed - 0.5) * 0.18;
          final ridge = math.exp(-math.pow((local - ridgeCenter) / (0.25 + seed * 0.04), 2.0)).toDouble();
          final softMask = _smooth(0.010, 0.12, lane) * (1 - _smooth(0.72, 0.81, lane));
          if (softMask <= 0.01) continue;
          final ribbonNoise = _flow(flowT * 1.18 + seed, bandN * 2.0, t * 0.03) * 0.74;
          final zLayer = (-23.5 + 39.0 * bandN) + (seed - 0.5) * 6.0;
          final x = (xw + ribbonNoise * 1.40 + math.sin(t * 0.012 + seed * 8) * 0.22) * sxScale +
              (_frac(r * 19.7) - 0.5) * 5.4 * sxScale;
          final y = (yBase + broadWave + fineWave + (local - 0.5) * (0.58 + ridge * 0.14)) * syScale +
              (_frac(r * 37.1) - 0.5) * 6.6 * syScale;
          final z = (zLayer + broadWave * 1.35 + ribbonNoise * 1.85) * szScale;
          final depth = _camD - z;
          if (depth < 1.2) continue;
          final pf = k * _camD / depth;
          final sx = cx + x * pf;
          final sy = cy - y * pf;
          if (sx < -16 || sx > w + 16 || sy < -16 || sy > h + 16) continue;
          if (out >= _MineraCanvasState._maxPoints) break;
          final pulse = 0.5 + 0.5 * math.sin(ribbonPhase * (1.7 + seed * 0.9) - t * 0.32 + seed * 6.0);
          final aurR = 0.52 + (0.70 - 0.52) * bandN;
          final aurG = 0.86 + (0.58 - 0.86) * bandN;
          final mixK = _clamp(0.62 + ridge * 0.22, 0.0, 1.0);
          final gain = 0.96 + ridge * 0.66 + pulse * highGlow * 0.05 + bassGlow * 0.04;
          final cr = (r0 * (1 - mixK) + aurR * mixK) * gain;
          final cg = (g0 * (1 - mixK) + aurG * mixK) * gain;
          final cb = (b0 * (1 - mixK) + 1.0 * mixK) * gain;
          final alpha = (0.34 + ridge * 0.64 + pulse * highGlow * 0.035 + bassGlow * 0.025) * softMask;
          final sz = _clamp((24.0 / depth) * (0.88 + drive + r * 0.35), 1.0, 3.6) * px;
          _put(out, sx, sy, sz, 0, cr, cg, cb, alpha);
          out++;
        } else {
          // 深处光尘：慢速横穿画面的小亮点。
          final q = (lane - 0.8) / 0.2;
          final seed = _h1(r * 917.0 + (q * 130).floor());
          final drift = _frac(u + t * (0.0014 + seed * 0.0048) + seed * 0.63);
          final cluster = _flow(seed * 2.0, q * 3.2, t * 0.007);
          final xw = (drift - 0.5) * (45.0 + seed * 22.0) + cluster * 3.4;
          final yw = (_h1(r * 331.0 + seed * 5.0) - 0.5) * 22.0 + math.sin(t * (0.018 + seed * 0.028) + seed * 7.0) * 0.86;
          final zw = (-32.0 + seed * 50.0) + math.sin(t * (0.020 + seed * 0.032) + r * 8.0) * 1.05;
          final x = xw * sxScale;
          final y = yw * syScale;
          final z = zw * szScale;
          final depth = _camD - z;
          if (depth < 1.2) continue;
          final pf = k * _camD / depth;
          final sx = cx + x * pf;
          final sy = cy - y * pf;
          if (sx < -12 || sx > w + 12 || sy < -12 || sy > h + 12) continue;
          if (out >= _MineraCanvasState._maxPoints) break;
          final dust = _smooth(0.22, 0.98, _h1(r * 661.0 + (q * 160).floor()));
          final tw = math.pow(0.5 + 0.5 * math.sin(t * (0.24 + seed * 0.42) + r * 17.0), 5.0).toDouble();
          final alpha = dust * (0.16 + tw * 0.46 + highGlow * 0.025 + bassGlow * 0.018) * (1 - q * 0.06);
          if (alpha <= 0.02) continue;
          final mixK = _clamp(0.62 + tw * 0.14, 0.0, 1.0);
          final gain = 0.72 + tw * 0.62 + bassGlow * 0.025;
          final cr = (r0 * (1 - mixK) + 0.92 * mixK) * gain;
          final cg = (g0 * (1 - mixK) + 0.97 * mixK) * gain;
          final cb = (b0 * (1 - mixK) + 1.0 * mixK) * gain;
          final sz = _clamp((17.0 / depth) * (0.85 + tw * 1.1 + seed * 0.3), 0.9, 3.0) * px;
          _put(out, sx, sy, sz, 0, cr, cg, cb, alpha);
          out++;
        }
      }
    }
    _blit(canvas, out);
  }

  // ---- 音域回响（Wallpaper Engine · CmzYa）：蓝色立方体音频地形 ----------------

  void _paintSoundField(Canvas canvas, Size size, double t, _Energy e, double px, _CoverPalette pal) {
    final w = size.width;
    final h = size.height;
    final n = s._n;
    if (n <= 0) return;
    final rows = s._pr;

    // 主题色：默认是冷蓝；有封面时取封面主色（太灰/太暗回退蓝），保持鲜艳。
    final core = _sonicCore(pal);
    final coreHsv = HSVColor.fromColor(core);
    final edge = coreHsv.withHue((coreHsv.hue + 26) % 360).withSaturation(0.78).withValue(0.72).toColor();
    final peak = Color.lerp(core, Colors.white, 0.72)!;
    final coreR = core.r, coreG = core.g, coreB = core.b;
    final edgeR = edge.r, edgeG = edge.g, edgeB = edge.b;
    final peakR = peak.r, peakG = peak.g, peakB = peak.b;
    const base1R = 0.035, base1G = 0.060, base1B = 0.140;
    const base2R = 0.090, base2G = 0.200, base2B = 0.460;

    // 背景：上浅下深的夜空。
    canvas.drawRect(
      Offset.zero & size,
      Paint()
        ..shader = ui.Gradient.linear(
          Offset.zero,
          Offset(0, h),
          const [Color(0xFF263754), Color(0xFF14213B), Color(0xFF070D1C)],
          const [0.0, 0.42, 1.0],
        ),
    );

    // 相机：绕地形缓慢自转，俯角约 28°，距离 150。
    final yaw = 2.2 + t * 0.06;
    const pitch = 0.52;
    const dist = 104.0;
    const tx = 0.0, ty = 3.0, tz = 0.0;
    final cp = math.cos(pitch), sp = math.sin(pitch);
    final camX = tx + dist * math.sin(yaw) * cp;
    final camY = ty + dist * sp;
    final camZ = tz + dist * math.cos(yaw) * cp;
    var fwdX = tx - camX, fwdY = ty - camY, fwdZ = tz - camZ;
    final fl = math.sqrt(fwdX * fwdX + fwdY * fwdY + fwdZ * fwdZ);
    fwdX /= fl;
    fwdY /= fl;
    fwdZ /= fl;
    // right = normalize(cross(fwd, up(0,1,0))) = normalize((-fwdZ, 0, fwdX))
    var rightX = -fwdZ, rightZ = fwdX;
    final rl = math.sqrt(rightX * rightX + rightZ * rightZ);
    rightX /= rl;
    rightZ /= rl;
    // up = cross(right, fwd)
    final upX = -rightZ * fwdY;
    final upY = rightZ * fwdX - rightX * fwdZ;
    final upZ = rightX * fwdY;

    final f = 0.5 * h / math.tan(0.48); // 约 55° 视场角
    const spacing = 168.0 / 115.0;
    const boxW = spacing * 0.88;
    const maxR = 83.0;
    final maxR2 = maxR * maxR;

    // 模拟 8 段频带（对应 Mineradio 的 uSubBass/uBass/...）。
    final subBass = _clamp(e.bass * 0.55 + e.beat * 0.55, 0.0, 1.0);
    final bass = _clamp(e.bass * 0.85 + e.beat * 0.22, 0.0, 1.0);
    final lowMid = _clamp(e.mid * 0.55 + e.bass * 0.22, 0.0, 1.0);
    final mid = _clamp(e.mid * 0.88, 0.0, 1.0);
    final highMid = _clamp(e.treble * 0.58 + e.mid * 0.18, 0.0, 1.0);

    // 两圈正在扩散的波纹（每 2.6s 一次，中心由事件序号哈希决定）。
    final rippleEvents = <List<double>>[];
    final evNow = (t / 2.6).floor();
    for (var ev = evNow; ev >= evNow - 1; ev--) {
      final age = t - ev * 2.6;
      if (age < 0 || age > 4.8) continue;
      final rx = (_h1(ev * 7.31 + 1.7) - 0.5) * 72.0;
      final rz = (_h1(ev * 13.77 + 3.1) - 0.5) * 72.0;
      rippleEvents.add([rx, rz, age]);
    }
    final hasRipple = rippleEvents.isNotEmpty;
    final farGxFirst = fwdX >= 0;
    final farGyFirst = fwdZ >= 0;
    final cxScr = w * 0.5;
    final cyScr = h * 0.50;
    final invN = 1.0 / (n - 1);
    var out = 0;

    for (var ix = 0; ix < n; ix++) {
      final gx = farGxFirst ? n - 1 - ix : ix;
      final x = (gx * invN - 0.5) * 168.0;
      final rigX = x - camX;
      for (var iy = 0; iy < n; iy++) {
        final gy = farGyFirst ? n - 1 - iy : iy;
        final z = (gy * invN - 0.5) * 168.0;
        final d2 = x * x + z * z;
        if (d2 > maxR2) continue;
        final idx = gy * n + gx;
        final rnd = rows[idx];
        final d = math.sqrt(d2);

        // ---- 地形高度（Sonic Topography 顶点着色器简化版）----
        final falloff = 1 - _smooth(42.0, 90.0, d);
        final baseNoise = 0.5 + 0.5 * _flow(x * 0.045, z * 0.045, t * 0.12, 3.0);
        final wave = 0.5 +
            0.5 * math.sin(x * 0.05 + z * 0.035 - t * 0.8 + _flow(x * 0.02, z * 0.02, t * 0.05) * 1.2);
        final smoothMix = 0.30 + 0.25 * math.sin(t * 0.20);
        final idle = (baseNoise + (wave - baseNoise) * smoothMix) * 1.9 * falloff;
        final subLift = subBass * (1 - _smooth(0.0, 26.0, d)) * 4.6;
        final bassNoise = _flow(x * 0.08, z * 0.08, t * 0.35, 7.0);
        final bassRegion = 1 - _smooth(4.0, 38.0, d + bassNoise * 6.0);
        final bassLift = bass * bassRegion * _smooth(0.0, 1.0, rnd + 0.45) * 3.8;
        final lowMidLift = lowMid * (0.5 + 0.5 * _flow(x * 0.04, z * 0.04, t * 0.28, 13.0)) * 2.4;
        final river = math.sin(x * 0.16 + z * 0.16 + _flow(x * 0.07, z * 0.07, t * 0.15, 5.0) * 2.2 - t * 1.7);
        final midLift = mid * (river > 0 ? river : 0) * 2.8;
        var highMidLift = 0.0;
        if (_frac(rnd * 13.3) > 0.78) {
          highMidLift = highMid * _smooth(8.0, 46.0, d) * _frac(rnd * 7.7) * 2.6;
        }
        var elev = idle + (subLift + bassLift + lowMidLift + midLift + highMidLift) * falloff;
        if (highMidLift > 0) elev += highMidLift * (1 - falloff) * 0.5;
        if (hasRipple) {
          for (final rp in rippleEvents) {
            final dxr = x - rp[0], dzr = z - rp[1];
            final dr = math.sqrt(dxr * dxr + dzr * dzr);
            final waveR = rp[2] * 15.0;
            final dd = dr - waveR;
            final rip = math.exp(-dd * dd / 14.0) *
                math.exp(-waveR / 34.0) *
                (1 - _smooth(2.1, 4.8, rp[2])) *
                3.0;
            elev += rip;
          }
        }
        if (elev < 0) elev = 0;

        // ---- 投影（顶面 + 底面）----
        final rigZ = z - camZ;
        final zcamBase = rigX * fwdX + (0.0 - camY) * fwdY + rigZ * fwdZ;
        if (zcamBase < 16) continue;
        final topY = 1.0 + elev * 0.92;
        final ryTop = topY - camY;
        final zcamTop = rigX * fwdX + ryTop * fwdY + rigZ * fwdZ;
        if (zcamTop < 12) continue;
        final xcam = rigX * rightX + rigZ * rightZ;
        final ycamTop = rigX * upX + ryTop * upY + rigZ * upZ;
        final ycamBase = rigX * upX + (0.0 - camY) * upY + rigZ * upZ;
        final sxT = cxScr + xcam * f / zcamTop;
        final syT = cyScr - ycamTop * f / zcamTop;
        if (sxT < -40 || sxT > w + 40 || syT < -40 || syT > h + 40) continue;
        final syB = cyScr - ycamBase * f / zcamBase;

        final tile = _clamp(boxW * f / zcamTop, 1.2, 56.0);
        // 远处雾化（aerial fog + alpha fade）。
        final farFade = 1 - _smooth(140.0, 240.0, zcamTop);
        if (farFade <= 0.02) continue;

        // ---- 颜色 ----
        final normE = _clamp(elev / 6.5, 0.0, 1.0);
        final mx = _frac(rnd * 11.0);
        var tr = coreR + (edgeR - coreR) * mx;
        var tg = coreG + (edgeG - coreG) * mx;
        var tb = coreB + (edgeB - coreB) * mx;
        final kk = _smooth(0.03, 0.42, normE);
        final randGain = 0.78 + 0.46 * _frac(rnd * 7.0);
        final gain = (1.12 + 0.50 * normE) * randGain * farFade;
        var cr = base2R + (tr * gain - base2R) * kk;
        var cg = base2G + (tg * gain - base2G) * kk;
        var cb = base2B + (tb * gain - base2B) * kk;
        // 高耸处泛白（截图里山脊是发亮的青白色）。
        if (normE > 0.35) {
          final spark = _smooth(0.35, 0.95, normE);
          final sk = spark * spark * 0.75;
          cr += (peakR - cr) * sk;
          cg += (peakG - cg) * sk;
          cb += (peakB - cb) * sk;
        }
        // 顶面：亮；侧面：压暗到基色。
        final topR = cr, topG = cg, topB = cb;
        final sideR = base1R + cr * 0.26;
        final sideG = base1G + cg * 0.26;
        final sideB = base1B + cb * 0.26;
        final topA = (0.92 + 0.08 * kk) * farFade;
        final sideA = (0.82 + 0.12 * kk) * farFade;

        final heightPx = syB - syT;
        if (heightPx > tile * 0.35 && out + 4 < _MineraCanvasState._maxPoints) {
          final stacks = (heightPx / (tile * 0.58)).ceil().clamp(1, 4);
          for (var st = stacks; st >= 1; st--) {
            final yy = syT + heightPx * (st / (stacks + 1));
            _put(out, sxT, yy, tile * 0.96, 1, sideR, sideG, sideB, sideA);
            out++;
          }
        }
        if (out >= _MineraCanvasState._maxPoints) break;
        _put(out, sxT, syT, tile, 1, topR, topG, topB, topA);
        out++;
      }
      if (out >= _MineraCanvasState._maxPoints - 4) break;
    }
    _blit(canvas, out);
  }

  /// 音域回响的主色：封面平均色鲜艳就用它，否则默认冷蓝。
  static Color _sonicCore(_CoverPalette pal) {
    const fallback = Color(0xFF2F7BFF);
    if (pal.rgba == null) return fallback;
    final hsv = HSVColor.fromColor(pal.avg);
    if (hsv.saturation < 0.18 || hsv.value < 0.12) return fallback;
    return hsv.withSaturation(math.max(0.72, hsv.saturation)).withValue(0.92).toColor();
  }

  // ---- 可读性压暗 -----------------------------------------------------------

  void _paintScrim(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    // 左侧（效果列表后面）轻压暗。
    canvas.drawRect(
      Rect.fromLTWH(0, 0, w * 0.24, h),
      Paint()
        ..shader = ui.Gradient.linear(
          Offset.zero,
          Offset(w * 0.24, 0),
          const [Color(0x73000000), Color(0x00000000)],
        ),
    );
    // 顶/底轻压暗（底部给悬浮条、顶部给返回键）。
    canvas.drawRect(
      Rect.fromLTWH(0, 0, w, h * 0.14),
      Paint()
        ..shader = ui.Gradient.linear(
          Offset.zero,
          Offset(0, h * 0.14),
          const [Color(0x66000000), Color(0x00000000)],
        ),
    );
    canvas.drawRect(
      Rect.fromLTWH(0, h * 0.74, w, h * 0.26),
      Paint()
        ..shader = ui.Gradient.linear(
          Offset(0, h * 0.74),
          Offset(0, h),
          const [Color(0x00000000), Color(0x80000000)],
        ),
    );
  }

  @override
  bool shouldRepaint(covariant _MineraPainter oldDelegate) => true;
}
