import 'package:flutter/material.dart';

import '../../app/voice_search.dart';
import '../../l10n/l10n.dart';
import '../../playback/playback_bus.dart';
import '../core/navigation.dart';
import '../core/playback_launcher.dart';
import '../focus/focus_zone.dart';
import '../theme/tokens.dart';
import '../widgets/cards.dart';
import '../widgets/media_row.dart';

/// 语音搜索结果的独立界面。
///
/// 和手动搜索页（[SearchPage]，一行一个媒体行的横向列表）分开：语音场景下
/// 用户看不到鼠标、也说不清片名，需要「一眼看到所有命中的资源 + 一个能报
/// 出来的编号」。所以这里是一屏多行的网格，每张海报左上角带序号，电影 /
/// 剧集仍然分两个区——分区只是视觉上的，编号是跨区连续的。
///
/// 界面本身不发起搜索：[VoiceSearchSession] 已经拿到结果，hub 指令执行完
/// 直接把它摆出来；关掉界面后再说「播放第五个」也还能用。
class VoiceSearchPage extends StatefulWidget {
  const VoiceSearchPage({super.key});

  /// 只允许存在一个实例：hub 连续下发两条搜索时不能把页面叠成两层。
  static bool isOpen = false;

  static Future<void> open(BuildContext context) async {
    if (isOpen) return;
    isOpen = true;
    await Navigator.of(context, rootNavigator: true)
        .push(tvRoute<void>(const VoiceSearchPage(), name: 'voice-search'));
    isOpen = false;
  }

  @override
  State<VoiceSearchPage> createState() => _VoiceSearchPageState();
}

class _VoiceSearchPageState extends State<VoiceSearchPage> {
  final _session = VoiceSearchSession.instance;

  @override
  void initState() {
    super.initState();
    VoiceSearchPage.isOpen = true;
  }

  @override
  void dispose() {
    VoiceSearchPage.isOpen = false;
    super.dispose();
  }

  Future<void> _play(VoiceHit hit) async {
    // playItem 遇到正在播放会直接返回 null，先停下来再起播。
    if (playbackActive) {
      PlaybackBus.stop();
      for (var i = 0; i < 24 && playbackActive; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 250));
      }
    }
    if (!mounted) return;
    await playItem(context, hit.item);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return Scaffold(
      backgroundColor: Zc.background,
      body: FocusZone(
        debugLabel: 'voice-search',
        child: ListenableBuilder(
          listenable: _session,
          builder: (context, _) {
            final width = MediaQuery.sizeOf(context).width;
            final metrics = _GridMetrics.of(width, _session.hits.length);
            final movies = _session.movies;
            final shows = _session.shows;
            return CustomScrollView(
              slivers: [
                SliverToBoxAdapter(child: _header(context, l10n)),
                if (_session.hits.isEmpty)
                  SliverToBoxAdapter(
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(contentLeft, 10, 120, 40),
                      child: Text(
                        _session.searching
                            ? l10n.voiceSearchSearching
                            : l10n.voiceSearchEmpty(_session.query),
                        style: Zt.body,
                      ),
                    ),
                  ),
                if (movies.isNotEmpty)
                  ..._section(
                    context,
                    title: l10n.movies,
                    hits: movies,
                    metrics: metrics,
                    autofocus: true,
                  ),
                if (shows.isNotEmpty)
                  ..._section(
                    context,
                    title: l10n.shows,
                    hits: shows,
                    metrics: metrics,
                    autofocus: movies.isEmpty,
                  ),
                const SliverToBoxAdapter(child: SizedBox(height: 100)),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _header(BuildContext context, L10n l10n) {
    final count = _session.hits.length;
    return Padding(
      padding: const EdgeInsets.fromLTRB(contentLeft, 70, 120, 26),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          const Icon(Icons.mic_rounded, size: 40, color: Zc.accent),
          const SizedBox(width: 18),
          Flexible(
            child: Text(
              _session.query.isEmpty ? l10n.voiceSearchTitle : _session.query,
              style: Zt.headline,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          const SizedBox(width: 20),
          if (count > 0) Text(l10n.voiceSearchCount(count), style: Zt.title.copyWith(color: Zc.textFaint)),
        ]),
        const SizedBox(height: 12),
        Text(l10n.voiceSearchHint, style: Zt.body.copyWith(color: Zc.textMuted)),
      ]),
    );
  }

  List<Widget> _section(
    BuildContext context, {
    required String title,
    required List<VoiceHit> hits,
    required _GridMetrics metrics,
    required bool autofocus,
  }) {
    final tight = metrics.cardW < 170;
    return [
      SliverToBoxAdapter(
        child: Padding(
          padding: EdgeInsets.fromLTRB(contentLeft, tight ? 8 : 12, 120, tight ? 10 : 16),
          child: Row(children: [
            Text(title, style: tight ? Zt.body.copyWith(fontWeight: FontWeight.w700) : Zt.title),
            const SizedBox(width: 14),
            Text('${hits.length}', style: Zt.caption.copyWith(color: Zc.textFaint)),
          ]),
        ),
      ),
      SliverPadding(
        padding: const EdgeInsets.fromLTRB(contentLeft, 0, 120, 26),
        sliver: SliverGrid(
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: metrics.columns,
            mainAxisSpacing: metrics.rowGap,
            crossAxisSpacing: Zs.cardGap,
            childAspectRatio: metrics.aspect,
          ),
          delegate: SliverChildBuilderDelegate(
            (context, i) {
              final hit = hits[i];
              return PosterCard(
                item: hit.item,
                width: metrics.cardW,
                autofocus: autofocus && i == 0,
                captionAlways: true,
                compactCaption: metrics.compact,
                captionLines: 2,
                cornerBadge: _IndexBadge(number: hit.index, size: metrics.badge),
                onSelect: () => _play(hit),
              );
            },
            childCount: hits.length,
          ),
        ),
      ),
    ];
  }
}

/// 一屏放多少张，取决于命中数。
///
/// 语音场景下用户是照着编号说话的（「播放第 12 个」），要是一屏只放得下
/// 十几个、剩下的得滚动才看得见，编号就失去意义了。所以结果越多海报越小：
/// 少的时候保留原来的尺寸，多的时候压到 132 宽，一行能站十几张。
@immutable
class _GridMetrics {
  const _GridMetrics({
    required this.cardW,
    required this.columns,
    required this.badge,
    required this.rowGap,
  });

  final double cardW;
  final int columns;

  /// 左上角编号的边长：随卡片等比缩小，不然小海报上会盖住画面。
  final double badge;
  final double rowGap;

  /// 密集网格才换小字号：卡片宽到这个程度，20 号的片名会顶满整行，后半截
  /// 全被省略号吃掉。
  bool get compact => cardW < 160;

  /// 海报下面留给片名的高度：片名最多两行（15 号字约 39）+ 间距 + 年份。
  /// 少给几像素 Column 就会溢出，屏幕上就是那条黄黑警示带。
  double get _caption => compact ? 78 : 96;

  double get aspect => cardW / (cardW * 1.5 + _caption);

  static _GridMetrics of(double width, int count) {
    // 每行放几张，取决于命中数：结果越多排得越密，争取让 20~30 条编号
    // 一屏就能数完，不用滚着找「第 12 个」。
    final wanted = count <= 12
        ? 9
        : count <= 24
            ? 11
            : count <= 40
                ? 13
                : 15;
    var columns = wanted;
    var cardW = posterGridCardWidth(width, columns);
    // 窗口不够宽时按 108 的下限回退列数，别把海报压成邮票。
    while (columns > 3 && cardW < 108) {
      columns--;
      cardW = posterGridCardWidth(width, columns);
    }
    return _GridMetrics(
      cardW: cardW,
      columns: columns,
      badge: (cardW * 0.2).clamp(24.0, 38.0),
      rowGap: cardW < 170 ? 12 : 26,
    );
  }
}

/// 海报左上角的编号：用户说「播放第三个」时报的就是这个数。
class _IndexBadge extends StatelessWidget {
  const _IndexBadge({required this.number, this.size = 38});

  final int number;
  final double size;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: Zc.accent,
        borderRadius: BorderRadius.circular(size * 0.3),
        boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.45), blurRadius: 8)],
      ),
      child: Text(
        '$number',
        style: Zt.title.copyWith(
          color: Colors.white,
          fontWeight: FontWeight.w800,
          fontSize: size * 0.52,
          height: 1,
        ),
      ),
    );
  }
}
