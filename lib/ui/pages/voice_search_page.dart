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
            final columns = ((width - contentLeft - 120) / (Zs.posterWidth + Zs.cardGap)).floor().clamp(3, 8);
            final cardW = posterGridCardWidth(width, columns);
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
                    cardW: cardW,
                    columns: columns,
                    autofocus: true,
                  ),
                if (shows.isNotEmpty)
                  ..._section(
                    context,
                    title: l10n.shows,
                    hits: shows,
                    cardW: cardW,
                    columns: columns,
                    autofocus: movies.isEmpty,
                  ),
                const SliverToBoxAdapter(child: SizedBox(height: 140)),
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
    required double cardW,
    required int columns,
    required bool autofocus,
  }) {
    return [
      SliverToBoxAdapter(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(contentLeft, 12, 120, 16),
          child: Row(children: [
            Text(title, style: Zt.title),
            const SizedBox(width: 14),
            Text('${hits.length}', style: Zt.caption.copyWith(color: Zc.textFaint)),
          ]),
        ),
      ),
      SliverPadding(
        padding: const EdgeInsets.fromLTRB(contentLeft, 0, 120, 26),
        sliver: SliverGrid(
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: columns,
            mainAxisSpacing: 26,
            crossAxisSpacing: Zs.cardGap,
            childAspectRatio: cardW / (cardW * 1.5 + 76),
          ),
          delegate: SliverChildBuilderDelegate(
            (context, i) {
              final hit = hits[i];
              return PosterCard(
                item: hit.item,
                width: cardW,
                autofocus: autofocus && i == 0,
                cornerBadge: _IndexBadge(number: hit.index),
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

/// 海报左上角的编号：用户说「播放第三个」时报的就是这个数。
class _IndexBadge extends StatelessWidget {
  const _IndexBadge({required this.number});

  final int number;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 38,
      height: 38,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: Zc.accent,
        borderRadius: BorderRadius.circular(12),
        boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.45), blurRadius: 8)],
      ),
      child: Text(
        '$number',
        style: Zt.title.copyWith(
          color: Colors.white,
          fontWeight: FontWeight.w800,
          fontSize: 20,
          height: 1,
        ),
      ),
    );
  }
}
