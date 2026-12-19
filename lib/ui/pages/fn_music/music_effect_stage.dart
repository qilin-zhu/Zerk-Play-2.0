import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../../../core/log/app_log.dart';
import '../../widgets/hero_ambience.dart';
import '../../widgets/net_image.dart';
import 'music_paper_background.dart';

/// 音乐播放页背景的几种全屏动态效果（左侧效果列表按这个顺序展示）。
enum MusicStageEffect {
  /// 粒子专辑：当前封面采样成满屏点阵粒子，随节拍起伏（`shaders/particle_album.frag`）。
  particleAlbum,

  /// 流彩极光：复用首页入口卡的流动色团（`shaders/paper_flow.frag`）。
  aurora,

  /// 音域回响：环形频谱 + 外扩涟漪，柱子颜色取自封面（`shaders/ripple_echo.frag`）。
  echo,
}

/// 模拟节拍包络（0..1），作为 uEnergy 的临时来源。
///
/// 真实频谱（PCM → FFT）还没接通前先用「几路低频正弦叠加再压平方」冒充：
/// 波峰尖、波谷平，画面起伏有节拍感而不是匀速呼吸。接上 PCM 后只换这个
/// 函数的调用方即可，着色器只认 uEnergy。
double musicFakeEnergy(double t) {
  final a = 0.5 + 0.5 * math.sin(t * 2.4);
  final b = 0.5 + 0.5 * math.sin(t * 3.9 + 1.3);
  final c = 0.5 + 0.5 * math.sin(t * 0.7 + 2.1);
  final raw = a * 0.5 + b * 0.3 + c * 0.2;
  return raw * raw;
}

/// 流彩极光用的色板（蓝紫 → 青 → 品红，冷调与播放页深底协调）。
const _auroraStyle = MusicPaperStyle(
  colors: [
    Color(0xFF1B1B4B),
    Color(0xFF5A2AFF),
    Color(0xFF00D1FF),
    Color(0xFFB24BFF),
  ],
  speed: 1.4,
  scale: 1.35,
  distortion: 0.55,
  swirl: 0.12,
  fallbackAsset: 'assets/music/paper_likes.png',
);

/// 播放页的全屏动效舞台（垫在内容下面）。
///
/// - 着色器类效果（粒子专辑 / 音域回响）吃当前歌曲封面的 [ui.Image]：由
///   `NetImageProvider` 解析（走同一个磁盘缓存 + 校验/重试），解码宽度 512
///   足够铺满点阵/极坐标采样，也省显存。
/// - 着色器程序按 asset 静态缓存，切歌不重编译；每首新歌重播一次入场动画
///   （uReveal 0→1）。
/// - 封面/着色器还没就绪、或加载失败时回退到原来的封面模糊背景
///   [HeroAmbience]，不会闪黑屏。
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
  static final Map<String, ui.FragmentProgram> _programs = {};
  static final Map<String, Future<ui.FragmentProgram?>> _pending = {};
  static final Set<String> _failed = {};

  ImageStream? _stream;
  ImageStreamListener? _listener;
  ImageInfo? _coverInfo;
  String _coverKey = '';

  static String? _shaderAssetFor(MusicStageEffect effect) => switch (effect) {
        MusicStageEffect.particleAlbum => 'shaders/particle_album.frag',
        MusicStageEffect.echo => 'shaders/ripple_echo.frag',
        MusicStageEffect.aurora => null,
      };

  /// 封面 URL → 0..10 的稳定种子（每首歌粒子流动相位不同）。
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
    _warmShader();
  }

  @override
  void didUpdateWidget(covariant MusicEffectStage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.coverUrl != widget.coverUrl || oldWidget.headers != widget.headers) {
      _syncCover();
    }
    if (oldWidget.effect != widget.effect) _warmShader();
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
    _coverInfo?.dispose();
    _coverInfo = null;
  }

  void _syncCover() {
    final key = _nextCoverKey;
    if (key == _coverKey) return;
    _coverKey = key;
    _dropCover();
    final url = widget.coverUrl;
    if (url.isEmpty) return;
    final uri = Uri.tryParse(url);
    if (uri == null) return;
    final stream = NetImageProvider(uri, headers: widget.headers, decodeWidth: 512)
        .resolve(ImageConfiguration.empty);
    late final ImageStreamListener listener;
    var settled = false;
    listener = ImageStreamListener((info, _) {
      if (settled) return;
      settled = true;
      stream.removeListener(listener);
      if (!identical(_stream, stream)) {
        info.dispose();
        return;
      }
      if (!mounted) {
        info.dispose();
        return;
      }
      final old = _coverInfo;
      setState(() => _coverInfo = info);
      old?.dispose();
    }, onError: (Object e, StackTrace? st) {
      if (settled) return;
      settled = true;
      if (identical(_stream, stream)) stream.removeListener(listener);
      AppLog.write('[fnmusic] effect cover failed: $e');
      // 回退成 HeroAmbience 即可，不需要额外状态（_coverInfo 仍为 null）。
    });
    _stream = stream;
    _listener = listener;
    stream.addListener(listener);
  }

  Future<ui.FragmentProgram?> _loadProgram(String asset) {
    final ready = _programs[asset];
    if (ready != null) return Future.value(ready);
    if (_failed.contains(asset)) return Future.value(null);
    return _pending[asset] ??= () async {
      try {
        final p = await ui.FragmentProgram.fromAsset(asset);
        _programs[asset] = p;
        return p;
      } catch (e) {
        _failed.add(asset);
        AppLog.write('[fnmusic] shader $asset failed: $e');
        return null;
      } finally {
        _pending.remove(asset);
      }
    }();
  }

  void _warmShader() {
    final asset = _shaderAssetFor(widget.effect);
    if (asset == null || _programs.containsKey(asset)) return;
    unawaited(_loadProgram(asset).then((_) {
      if (mounted) setState(() {});
    }));
  }

  Widget _fallback() {
    final url = widget.coverUrl;
    if (url.isEmpty) return const ColoredBox(color: Color(0xFF09090F));
    return HeroAmbience(url: Uri.parse(url), headers: widget.headers);
  }

  @override
  Widget build(BuildContext context) {
    switch (widget.effect) {
      case MusicStageEffect.aurora:
        return Stack(
          fit: StackFit.expand,
          children: const [
            ColoredBox(color: Color(0xFF07070B)),
            MusicPaperBackground(style: _auroraStyle),
            _StageScrim(strength: 1.15),
          ],
        );
      case MusicStageEffect.particleAlbum:
      case MusicStageEffect.echo:
        final asset = _shaderAssetFor(widget.effect)!;
        final program = _programs[asset];
        final info = _coverInfo;
        if (program == null || info == null) {
          return KeyedSubtree(
            key: ValueKey('music-stage-fallback-${widget.effect.name}'),
            child: _fallback(),
          );
        }
        return KeyedSubtree(
          key: ValueKey('music-stage-${widget.effect.name}'),
          child: Stack(
            fit: StackFit.expand,
            children: [
              _CoverShaderEffect(
                program: program,
                cover: info.image,
                seed: _seedFor(widget.coverUrl),
              ),
              const _StageScrim(strength: 1.0),
            ],
          ),
        );
    }
  }
}

/// 内容可读性压暗：左列（封面 + 歌名 + 控制行）和底部多压一点，中间与右侧
/// 留出粒子/频谱的可见度。整层不吃指针。
class _StageScrim extends StatelessWidget {
  const _StageScrim({this.strength = 1.0});

  final double strength;

  @override
  Widget build(BuildContext context) {
    final s = strength.clamp(0.0, 2.0);
    Color k(double a) => Colors.black.withValues(alpha: (a * s).clamp(0.0, 1.0));
    return IgnorePointer(
      child: Stack(
        fit: StackFit.expand,
        children: [
          DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.centerLeft,
                end: Alignment.centerRight,
                colors: [k(0.58), k(0.30), k(0.14), k(0.40)],
                stops: const [0.0, 0.34, 0.58, 1.0],
              ),
            ),
          ),
          DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [Colors.transparent, Colors.transparent, k(0.30), k(0.62)],
                stops: const [0.0, 0.55, 0.82, 1.0],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 通用封面着色器效果（粒子专辑 / 音域回响共用同一套 uniform 布局）：
///
///     uSize(vec2) = 0,1   uTime = 2   uEnergy = 3   uReveal = 4   uSeed = 5
///     sampler uCover = 0
///
/// 时间推进不经过 setState：Ticker 只累加时间并递增 [_frame]（ValueNotifier），
/// CustomPainter 以它为 repaint 监听直接重绘，整个播放页 widget 不重建。
class _CoverShaderEffect extends StatefulWidget {
  const _CoverShaderEffect({
    required this.program,
    required this.cover,
    required this.seed,
  });

  final ui.FragmentProgram program;
  final ui.Image cover;
  final double seed;

  @override
  State<_CoverShaderEffect> createState() => _CoverShaderEffectState();
}

class _CoverShaderEffectState extends State<_CoverShaderEffect>
    with SingleTickerProviderStateMixin {
  late final Ticker _ticker = createTicker(_onTick);
  final ValueNotifier<int> _frame = ValueNotifier<int>(0);
  ui.FragmentShader? _shader;
  double _time = 0;
  double _revealAt = 0;
  Duration _last = Duration.zero;

  /// 测试钩子：Ticker 是否启动过（AutomatedTest 环境第一帧前就停表，只能验这个）。
  @visibleForTesting
  bool tickerStarted = false;

  @override
  void initState() {
    super.initState();
    _shader = widget.program.fragmentShader();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _pump();
  }

  @override
  void didUpdateWidget(covariant _CoverShaderEffect oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.cover, widget.cover)) {
      // 切歌换封面：重播一次入场聚拢动画。
      _revealAt = _time;
      _frame.value++;
    }
    if (!identical(oldWidget.program, widget.program)) {
      _shader?.dispose();
      _shader = widget.program.fragmentShader();
      _frame.value++;
    }
    _pump();
  }

  void _pump() {
    if (!mounted || _shader == null) return;
    final reduceMotion = MediaQuery.maybeOf(context)?.disableAnimations ?? false;
    if (reduceMotion || !TickerMode.valuesOf(context).enabled) {
      if (_ticker.isActive) _ticker.stop();
      return;
    }
    if (_ticker.isActive) return;
    if (SchedulerBinding.instance.runtimeType.toString().contains('AutomatedTest')) {
      // 测试环境停表：直接停在入场完成的静态画面（否则 pumpAndSettle 永远等不到静止）。
      _time = 1.4;
      _revealAt = 0;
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
    _shader?.dispose();
    _frame.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return RepaintBoundary(
      child: SizedBox.expand(
        child: CustomPaint(
          painter: _CoverShaderPainter(this),
          isComplex: true,
          willChange: true,
        ),
      ),
    );
  }
}

class _CoverShaderPainter extends CustomPainter {
  _CoverShaderPainter(this.state) : super(repaint: state._frame);

  final _CoverShaderEffectState state;

  @override
  void paint(Canvas canvas, Size size) {
    final shader = state._shader;
    if (shader == null || size.width <= 0 || size.height <= 0) return;
    final t = state._time;
    final reveal = ((t - state._revealAt) / 1.25).clamp(0.0, 1.0);
    final energy = 0.25 + 0.75 * musicFakeEnergy(t);
    shader
      ..setFloat(0, size.width)
      ..setFloat(1, size.height)
      ..setFloat(2, t)
      ..setFloat(3, energy)
      ..setFloat(4, reveal)
      ..setFloat(5, state.widget.seed)
      ..setImageSampler(0, state.widget.cover);
    canvas.drawRect(Offset.zero & size, Paint()..shader = shader);
  }

  @override
  bool shouldRepaint(covariant _CoverShaderPainter oldDelegate) => true;
}
