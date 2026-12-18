import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../../focus/tv_focusable.dart';
import '../../theme/tokens.dart';
import 'music_paper_background.dart';

/// 首页顶部一行四张入口卡：漫游 / 收藏 / 最近播放 / 最近添加。
///
/// 版式照飞牛音乐网页版首页 `grid-cols-4 gap-4 pt-3`：四等分列，圆角 12，
/// 左下角 15px 白色半粗标签，图标 72px 居中（上移 16px），选中时整卡轻微
/// 放大并加白色描边。
///
/// 漫游卡照网页版 Roam 卡走：专辑封面洗牌铺成 N×N 斜置拼贴（rotate -7°、
/// scale 1.16、四边外扩 38% / 24%），**两层面板首尾相接**，整体在播放中
/// 每 40s × (面板数) 线性上移一整轮（`translateY(-50%)` 循环），看起来就是
/// 封面墙不停地往上流。封面不够 4 张时退成单图缓慢漂移，再没有就显示网页
/// 同一张占位图（`assets/music/roam_placeholder.png`）。
class MusicEntryCard extends StatelessWidget {
  const MusicEntryCard({
    super.key,
    required this.title,
    required this.icon,
    required this.variant,
    required this.onSelect,
    this.onPlay,
    this.mosaicUrls = const [],
    this.mosaicHeaders = const {},
    this.playing = false,
    this.focusNode,
    this.onKey,
  });

  /// 卡片标签（漫游 / 收藏 / 最近播放 / 最近添加）。
  final String title;

  /// 图标（网页版是 inline SVG 或字体图标，这里用观感对齐的 Material 图标）。
  final IconData icon;

  /// 背景变体：null = 漫游（专辑封面拼贴滚动）；其余三张用动态着色器背景。
  final MusicCardVariant? variant;

  final VoidCallback onSelect;

  /// 右下角播放圆钮（网页版悬停时出现）；为空则只显示标签。
  final VoidCallback? onPlay;

  /// 漫游卡拼贴用的封面（首页已加载的专辑封面）。
  final List<String> mosaicUrls;
  final Map<String, String> mosaicHeaders;

  /// 保留参数（旧逻辑：只在播放中才滚）。现在封面墙恒动，不再读它。
  final bool playing;

  /// 可选焦点节点（首页把它交给「第一行按 ↑ 回漫游 / 漫游按 ↓ 进行区」用）。
  final FocusNode? focusNode;

  /// 可选按键钩子（首页在漫游卡上截 ArrowDown 把焦点交给首行）。
  final KeyEventResult Function(KeyEvent event)? onKey;


  @override
  Widget build(BuildContext context) {
    return TvFocusable(
      focusNode: focusNode,
      onKey: onKey,
      onSelect: onSelect,
      builder: (context, focused) {
        return AnimatedScale(
          scale: focused ? 1.04 : 1,
          duration: Zm.fast,
          curve: Zm.curve,
          child: AnimatedContainer(
            duration: Zm.fast,
            curve: Zm.curve,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(12),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: focused ? 0.42 : 0.26),
                  blurRadius: focused ? 40 : 24,
                  offset: const Offset(0, 30),
                  spreadRadius: focused ? 2 : 0,
                ),
              ],
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(12),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  _Background(variant: variant, mosaicUrls: mosaicUrls, mosaicHeaders: mosaicHeaders, playing: playing),
                  // 底部压暗，保证左下角白字在亮背景上也读得清。
                  DecoratedBox(
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: [Colors.transparent, Colors.black.withValues(alpha: 0.26)],
                        stops: const [0.55, 1],
                      ),
                    ),
                  ),
                  // 图标：网页版 `-translate-y-4`（上移 16px）居中。漫游卡
                  // （variant == null）不要中间那枚导航图标（用户要求取消），
                  // 只留流动的封面墙。
                  if (variant != null)
                    Align(
                      alignment: const Alignment(0, -0.35),
                      child: Icon(icon, size: 72, color: Colors.white.withValues(alpha: 0.5)),
                    ),
                  Positioned(
                    left: 20,
                    bottom: 20,
                    right: 12,
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w600,
                              color: Colors.white,
                              height: 1.2,
                              shadows: [Shadow(color: Colors.black54, blurRadius: 6)],
                            ),
                          ),
                        ),
                        if (onPlay != null) _PlayGlyph(onTap: onPlay!),
                      ],
                    ),
                  ),
                  // 选中态描边：整圈纯白 3px（和影视首页 FocusFrame 的白框一致）。
                  // 原来 0.85 透明度的 2px 细边贴在亮色封面墙上几乎看不出来。
                  AnimatedContainer(
                    duration: Zm.fast,
                    curve: Zm.curve,
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: Colors.white.withValues(alpha: focused ? 1 : 0), width: 3),
                      boxShadow: focused
                          ? [BoxShadow(color: Colors.white.withValues(alpha: 0.28), blurRadius: 18, spreadRadius: 1)]
                          : const [],
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

enum MusicCardVariant { favorites, recent, recentlyAdded }

class _Background extends StatelessWidget {
  const _Background({
    required this.variant,
    required this.mosaicUrls,
    required this.mosaicHeaders,
    required this.playing,
  });

  final MusicCardVariant? variant;
  final List<String> mosaicUrls;
  final Map<String, String> mosaicHeaders;
  final bool playing;

  @override
  Widget build(BuildContext context) {
    switch (variant) {
      case MusicCardVariant.favorites:
        return const MusicPaperBackground(style: MusicPaperStyle.favorites);
      case MusicCardVariant.recent:
        return const MusicPaperBackground(style: MusicPaperStyle.recent);
      case MusicCardVariant.recentlyAdded:
        return const MusicPaperBackground(style: MusicPaperStyle.recentlyAdded);
      case null:
        return _RoamMosaic(urls: mosaicUrls, headers: mosaicHeaders, playing: playing);
    }
  }
}

/// 网页版 Roam 封面墙：`roam-tile` 几何 + `roam-mosaic-scroll` 动画。
///
/// - 去重后洗一次牌（重绘不变顺序）：2 张 2 列，3~9 张 3 列，10 张以上 4 列；
/// - 每块面板 = 列数² 格（列数行 × 列数），两份相同面板首尾相接；
/// - 整体持续上移 0..50%（正好一份面板），无缝循环。网页一轮 `40s ×
///   var(--roam-cycle-multiplier)`，而 multiplier = tiles.length / columns²
///   = 面板数（2）→ 一轮 80s；这里同周期，一帧按真实时间推进不随掉帧变快；
/// - 斜置 -7°、放大 1.16、四边外扩，滚出去的格子不会露底。
class _RoamMosaic extends StatefulWidget {
  const _RoamMosaic({required this.urls, required this.headers, required this.playing});

  final List<String> urls;
  final Map<String, String> headers;
  final bool playing;

  @override
  State<_RoamMosaic> createState() => _RoamMosaicState();
}

class _RoamMosaicState extends State<_RoamMosaic> with SingleTickerProviderStateMixin {
  late final Ticker _ticker;
  Duration _last = Duration.zero;

  /// 测试用：封面墙的 Ticker 是否启动过（AutomatedTest 里它会立刻被 _onTick
  /// 停表，但「启动过」本身就是「没播放也在滚」的判据）。
  @visibleForTesting
  bool get roamTickerStarted => _tickerStarted;
  bool _tickerStarted = false;

  /// 0..1：一整轮（一份面板高度）滚完的进度。
  double _phase = 0;
  List<String> _tiles = const [];
  String? _urlsSig;
  int _columns = 4;
  int _panels = 2;

  /// 网页一轮周期：40s × 面板数。
  static const _cycleSeconds = 40.0;

  static const _fallbackGradient = LinearGradient(
    begin: Alignment.topLeft,
    end: Alignment.bottomRight,
    colors: [Color(0xFF2B1B5A), Color(0xFF6A3FA0), Color(0xFF1F3B73)],
  );

  void _prepare() {
    final seen = <String>{};
    final uniq = <String>[];
    for (final u in widget.urls) {
      if (seen.add(u.trim())) uniq.add(u);
    }
    final sig = uniq.join('|');
    if (sig == _urlsSig && _tiles.isNotEmpty) return;
    _urlsSig = sig;
    if (uniq.isEmpty) {
      _tiles = const [];
      return;
    }
    final shuffled = [...uniq]..shuffle();
    final cols = shuffled.length <= 4 ? 2 : (shuffled.length <= 9 ? 3 : 4);
    final panels = (shuffled.length / cols).ceil().clamp(2, 4);
    final per = cols * cols;
    _columns = cols;
    _panels = panels;
    _tiles = [for (var i = 0; i < panels * per; i++) shuffled[i % shuffled.length]];
  }

  @override
  void initState() {
    super.initState();
    _prepare();
    _ticker = createTicker(_onTick);
    // 不管音乐是否在播放，封面墙都要一直动（用户要求；之前的 playing 条件
    // 让没放歌时它完全静止）。
    _startTicker();
  }

  void _startTicker() {
    _tickerStarted = true;
    _ticker.start();
  }

  @override
  void didUpdateWidget(covariant _RoamMosaic oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!listEquals(oldWidget.urls, widget.urls)) _prepare();
    if (!_ticker.isActive) {
      _last = Duration.zero;
      _startTicker();
    }
  }

  void _onTick(Duration elapsed) {
    if (_last == Duration.zero) {
      _last = elapsed;
      return;
    }
    final dt = (elapsed - _last).inMicroseconds / 1e6;
    _last = elapsed;
    if (dt <= 0 || dt > 1) return;
    // 测试环境停表：恒动动画会让 `pumpAndSettle` 永远等不到「队列无帧」。
    if (SchedulerBinding.instance.runtimeType.toString().contains('AutomatedTest')) {
      _ticker.stop();
      return;
    }
    _phase = (_phase + dt / (_cycleSeconds * _panels)) % 1.0;
    setState(() {});
  }

  @override
  void dispose() {
    _ticker.dispose();
    super.dispose();
  }

  Widget _tile(String url) => Image.network(
    url,
    fit: BoxFit.cover,
    headers: widget.headers,
    errorBuilder: (_, _, _) => const DecoratedBox(decoration: BoxDecoration(gradient: _fallbackGradient)),
  );

  @override
  Widget build(BuildContext context) {
    final tiles = _tiles;
    if (tiles.isEmpty) {
      // 没有专辑封面可用：网页显示一张占位图，不是静态渐变。
      return Image.asset(
        'assets/music/roam_placeholder.png',
        fit: BoxFit.cover,
        width: double.infinity,
        height: double.infinity,
        errorBuilder: (_, _, _) => const DecoratedBox(decoration: BoxDecoration(gradient: _fallbackGradient)),
      );
    }
    return LayoutBuilder(
      builder: (context, box) {
        final w = box.maxWidth;
        final h = box.maxHeight;
        // 斜置封面墙：先比卡片大一圈（左右 +24% / 上下 +38%），再绕中心转 -7°
        // （网页 `_gridMosaic_` 的 `inset:-38% -24%; transform:rotate(-7deg)`）。
        // 网页后面那句 `scale(1.16)` 在百分比 inset 换算成 px 之前作用，屏上
        // 可见尺寸只由 inset 决定；这里再叠一层 scale 只会把瓦片放大又虚一层。
        final wallW = w * 1.48;
        final wallH = h * 1.76;
        final cols = _columns;
        final cell = wallW / cols;
        // 每份面板：列数×列数 格（方格）→ 列数 行 × cell 高。
        // 网页是两份 `_gridPanel_` 叠成的 `_gridTrack_`，容器 TranslateY 0 → -50%。
        final panelH = cell * cols;
        final rows = <Widget>[];
        for (var p = 0; p < 2; p++) {
          final children = <Widget>[];
          for (var i = 0; i < cols * cols; i++) {
            children.add(
              SizedBox(width: cell, height: cell, child: _tile(tiles[(p * cols * cols + i) % tiles.length])),
            );
          }
          rows.add(
            SizedBox(
              width: wallW,
              height: panelH,
              child: OverflowBox(
                alignment: Alignment.topLeft,
                minWidth: wallW,
                maxWidth: wallW,
                minHeight: panelH,
                maxHeight: panelH,
                child: Wrap(children: children),
              ),
            ),
          );
        }
        return ClipRect(
          child: OverflowBox(
            minWidth: wallW,
            maxWidth: wallW,
            minHeight: wallH,
            maxHeight: wallH,
            child: Transform.rotate(
              angle: -7 * 3.141592653589793 / 180,
              child: Transform.translate(
                // 两份面板上移 0..panelH：移完一份后与起点像素完全重合。
                offset: Offset(0, -(_phase * panelH)),
                // 两份面板叠起来本来就会比墙高长（多出来的是无缝循环用的下半
                // 截，外面 ClipRect 裁掉）。不能把 Column 直接卡在墙高里——
                // 有效封面 >=10 张、切成 4 列时会触发 RenderFlex overflow
                // 报错；这里放开高度、顶部对齐，绘制结果不变。
                child: OverflowBox(
                  alignment: Alignment.topLeft,
                  minWidth: wallW,
                  maxWidth: wallW,
                  minHeight: 0,
                  maxHeight: double.infinity,
                  child: Column(mainAxisSize: MainAxisSize.min, children: rows),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

class _PlayGlyph extends StatelessWidget {
  const _PlayGlyph({required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      label: '播放',
      child: Incognito(
        child: GestureDetector(
          onTap: onTap,
          behavior: HitTestBehavior.opaque,
          child: Container(
            width: 36,
            height: 36,
            decoration: BoxDecoration(color: Colors.white.withValues(alpha: 0.18), shape: BoxShape.circle),
            child: const Icon(Icons.play_arrow_rounded, size: 22, color: Colors.white),
          ),
        ),
      ),
    );
  }
}

/// 让播放圆钮不再抢焦点：TV 遥控的操作只走整卡一个焦点。
class Incognito extends StatelessWidget {
  const Incognito({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => Focus(canRequestFocus: false, child: child);
}
