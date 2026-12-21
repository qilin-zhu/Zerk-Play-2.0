import 'dart:async';
import 'dart:ui' show ImageFilter, TileMode;

import 'package:flutter/material.dart';

import '../../../app/app_services.dart';
import '../../../l10n/l10n.dart';
import '../../../playback/music/music_player.dart';
import '../../../playback/music/music_stage_source.dart';
import '../../focus/tv_focusable.dart';
import '../../theme/tokens.dart';
import '../../widgets/net_image.dart';
import '../../widgets/volume_control.dart';
import 'lrc.dart';

/// 悬浮播放条：苹果「液体玻璃」质感——背景模糊 + 半透明白 + 细亮边，
/// 贴底居中悬浮在首页内容之上，**始终显示**：没有正在播放的歌时只把信息
/// 区留空、各按钮置灰，控制栏不会随播放状态出现/消失。
///
/// 从左到右：上一首 / 播放暂停 / 下一首 · 封面+曲名歌手（点进播放页）·
/// 进度（贯穿底部，含两端时间）· 收藏 / 循环模式 / 音量 / 队列。
///
/// 数据全部来自 [MusicStageSource]：主播放器（首页、探索版播放页）和音频
/// 投屏（小米妙播 / DLNA 音频）共用同一条控制栏；投屏没有收藏、循环、队列
/// 时对应按钮直接不渲染。
class MusicNowPlayingBar extends StatefulWidget {
  const MusicNowPlayingBar({
    super.key,
    required this.source,
    this.onSelect,
    this.onQueue,
    this.playFocusNode,
    this.coverFocusNode,
    this.prevFocusNode,
    this.nextFocusNode,
    this.favFocusNode,
    this.repeatFocusNode,
    this.volFocusNode,
    this.queueFocusNode,
  });

  /// 当前播放数据源（主播放器或音频投屏）。
  final MusicStageSource source;

  /// 封面块（封面+曲名歌手）被点：首页进播放页，探索版播放页里切回「经典」。
  final VoidCallback? onSelect;

  /// 队列按钮；投屏音频没有队列，传 null 时不显示这颗按钮。
  final VoidCallback? onQueue;

  /// 悬浮条上各圆钮的焦点节点（首页要做左右顺序导航，节点在首页持有）。
  final FocusNode? prevFocusNode;
  final FocusNode? nextFocusNode;
  final FocusNode? favFocusNode;
  final FocusNode? repeatFocusNode;
  final FocusNode? volFocusNode;
  final FocusNode? queueFocusNode;

  /// 播放/暂停圆钮的焦点节点（首页拿它做上下贯通/左右顺序导航）。
  final FocusNode? playFocusNode;

  /// 封面块（封面+曲名歌手）的焦点节点。
  final FocusNode? coverFocusNode;

  @override
  State<MusicNowPlayingBar> createState() => MusicNowPlayingBarState();
}

class MusicNowPlayingBarState extends State<MusicNowPlayingBar> {
  static const _radius = BorderRadius.all(Radius.circular(999));

  /// 拖动进度时不让 position 回写，松手才真 seek。
  Duration? _scrubbing;

  Widget _glassCircle({
    required IconData icon,
    required VoidCallback? onSelect,
    bool primary = false,
    Color? color,
    bool enabled = true,
    FocusNode? focusNode,
    KeyEventResult Function(KeyEvent event)? onKey,
  }) {
    return TvFocusable(
      focusNode: focusNode,
      onKey: onKey,
      onSelect: enabled ? (onSelect ?? () {}) : null,
      builder: (context, focused) => AnimatedContainer(
        duration: Zm.fast,
        width: 54,
        height: 54,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: !enabled
              ? Colors.white.withValues(alpha: 0.03)
              : focused
              ? Colors.white.withValues(alpha: 0.30)
              : primary
              ? Colors.white.withValues(alpha: 0.18)
              : Colors.white.withValues(alpha: 0.08),
          border: Border.all(
            color: Colors.white.withValues(
              alpha: !enabled
                  ? 0.07
                  : focused
                  ? 0.55
                  : 0.16,
            ),
            width: 1.2,
          ),
        ),
        child: Icon(
          icon,
          size: primary ? 32 : 28,
          color: !enabled
              ? Colors.white.withValues(alpha: 0.25)
              : color ?? (focused ? Colors.white : Colors.white.withValues(alpha: 0.86)),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final source = widget.source;
    final track = source.track;
    final hasSong = track != null;
    final cover = track == null
        ? ''
        : track.coverThumbUrl.isNotEmpty
        ? track.coverThumbUrl
        : track.coverUrl;
    final headers = track?.coverHeaders;
    final lrc = source.lyrics;
    final duration = source.duration;
    final raw = _scrubbing ?? source.position;
    final position = raw < Duration.zero
        ? Duration.zero
        : raw > duration
        ? duration
        : raw;
    final repeatIcon = switch (source.repeat) {
      MusicRepeat.all => Icons.repeat_rounded,
      MusicRepeat.one => Icons.repeat_one_rounded,
      MusicRepeat.shuffle => Icons.shuffle_rounded,
    };

    return ClipRRect(
      borderRadius: _radius,
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 24, sigmaY: 24, tileMode: TileMode.clamp),
        child: Container(
          height: 88,
          decoration: BoxDecoration(
            borderRadius: _radius,
            // 液体玻璃：上亮下暗的白膜，盖在模糊出来的封面上。
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [Colors.white.withValues(alpha: 0.17), Colors.white.withValues(alpha: 0.07)],
            ),
            border: Border.all(color: Colors.white.withValues(alpha: 0.20), width: 1.2),
            boxShadow: const [BoxShadow(color: Color(0x40000000), blurRadius: 30, offset: Offset(0, 12))],
          ),
          child: Stack(
            children: [
              Row(
                children: [
                  const SizedBox(width: 14),
                  _glassCircle(
                    icon: Icons.skip_previous_rounded,
                    onSelect: source.previous,
                    enabled: hasSong && source.hasPrev,
                    focusNode: widget.prevFocusNode,
                  ),
                  const SizedBox(width: 8),
                  _glassCircle(
                    icon: !hasSong
                        ? Icons.play_arrow_rounded
                        : source.failed
                        ? Icons.refresh_rounded
                        : source.paused
                        ? Icons.play_arrow_rounded
                        : Icons.pause_rounded,
                    onSelect: source.togglePlay,
                    enabled: hasSong,
                    primary: true,
                    focusNode: widget.playFocusNode,
                  ),
                  const SizedBox(width: 8),
                  _glassCircle(
                    icon: Icons.skip_next_rounded,
                    onSelect: source.next,
                    enabled: hasSong && source.hasNext,
                    focusNode: widget.nextFocusNode,
                  ),
                  const SizedBox(width: 18),
                  // 封面 + 曲名歌手：整块可点，进播放页；没歌时留空位保持布局稳定。
                  TvFocusable(
                    focusNode: widget.coverFocusNode,
                    onSelect: widget.onSelect,
                    builder: (context, focused) => AnimatedContainer(
                      duration: Zm.fast,
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(16),
                        color: focused && hasSong ? Colors.white.withValues(alpha: 0.14) : Colors.transparent,
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          ClipRRect(
                            borderRadius: BorderRadius.circular(14),
                            child: SizedBox(
                              width: 56,
                              height: 56,
                              child: !hasSong
                                  ? ColoredBox(
                                      color: Colors.white.withValues(alpha: 0.06),
                                      child: Icon(Icons.music_note_rounded, size: 28, color: Colors.white24),
                                    )
                                  : cover.isEmpty
                                  ? ColoredBox(
                                      color: Colors.white12,
                                      child: Icon(Icons.music_note_rounded, size: 28, color: Colors.white70),
                                    )
                                  : NetImage(url: Uri.parse(cover), headers: headers, width: 56, height: 56),
                            ),
                          ),
                          const SizedBox(width: 16),
                          ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 260),
                            child: Column(
                              mainAxisAlignment: MainAxisAlignment.center,
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  track?.title ?? '',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: Zt.label.copyWith(
                                    fontSize: 22,
                                    color: hasSong ? Colors.white : Colors.white24,
                                  ),
                                ),
                                const SizedBox(height: 3),
                                Text(
                                  track?.artist ?? '',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: Zt.caption.copyWith(
                                    fontSize: 16,
                                    color: hasSong ? Colors.white70 : Colors.white24,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  // 中间留给「当前滚动歌词」：把 Spacer 换成 Expanded 撑满
                  // 歌名块与时间之间的空隙，歌词靠这条约束自己裁。
                  Expanded(
                    child: Padding(
                      padding: const EdgeInsets.only(left: 18, right: 16),
                      child: _BarLyric(lines: lrc, source: source),
                    ),
                  ),
                  // 两端时间跟着进度走；窄窗口时先被挤掉的是这段文字，不影响按钮。
                  Text(_clock(position), style: Zt.caption.copyWith(fontSize: 15, color: Colors.white60)),
                  const SizedBox(width: 8),
                  Text(_clock(duration), style: Zt.caption.copyWith(fontSize: 15, color: Colors.white38)),
                  const SizedBox(width: 12),
                  if (source.canFavorite) ...[
                    _glassCircle(
                      icon: source.favorite ? Icons.favorite_rounded : Icons.favorite_border_rounded,
                      onSelect: source.toggleFavorite,
                      enabled: hasSong,
                      color: source.favorite ? const Color(0xFFFF5A76) : null,
                      focusNode: widget.favFocusNode,
                    ),
                    const SizedBox(width: 8),
                  ],
                  if (source.canRepeat) ...[
                    _glassCircle(
                      icon: repeatIcon,
                      onSelect: source.cycleRepeat,
                      focusNode: widget.repeatFocusNode,
                    ),
                    const SizedBox(width: 8),
                  ],
                  if (source.canVolume) ...[
                    // 音量：与播放页同一个控件，尺寸收到 54 跟圆钮齐平；没歌时置灰。
                    // 展开的滑块向上弹（底在钮上面 10px），要高过整条控制栏，
                    // 不能被这条条按住的 ClipRRect 裁掉——VolumeControl 自己用
                    // 覆盖层（Overlay）画，见 volume_control.dart。
                    VolumeControl(
                      source: source,
                      size: 54,
                      iconSize: 28,
                      primary: true,
                      enabled: hasSong,
                      focusNode: widget.volFocusNode,
                    ),
                    const SizedBox(width: 8),
                  ],
                  if (widget.onQueue != null) ...[
                    _glassCircle(
                      icon: Icons.queue_music_rounded,
                      onSelect: hasSong ? widget.onQueue : null,
                      enabled: hasSong,
                      focusNode: widget.queueFocusNode,
                    ),
                    const SizedBox(width: 8),
                  ],
                  const SizedBox(width: 16),
                ],
              ),
              // 贯穿底部的进度条：细、贴边，拖动/点击都直接 seek。
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: _BarSeek(
                  position: position,
                  duration: duration,
                  onScrub: (d) => setState(() => _scrubbing = d),
                  onScrubEnd: (d) {
                    setState(() => _scrubbing = null);
                    source.seekTo(d);
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  static String _clock(Duration d) {
    final m = d.inMinutes;
    final s = d.inSeconds % 60;
    return '$m:${s.toString().padLeft(2, '0')}';
  }
}

/// 播放条底部的贯穿进度条。高度只有 4px 但命中区撑到 22px，好点也好拖。
/// 焦点用亮度表达（放大 thumb 会把细条撑破），不做 reveal。
class _BarSeek extends StatefulWidget {
  const _BarSeek({required this.position, required this.duration, required this.onScrub, required this.onScrubEnd});

  final Duration position;
  final Duration duration;
  final ValueChanged<Duration> onScrub;
  final ValueChanged<Duration> onScrubEnd;

  @override
  State<_BarSeek> createState() => _BarSeekState();
}

class _BarSeekState extends State<_BarSeek> {
  double get _fraction => widget.duration <= Duration.zero
      ? 0.0
      : (widget.position.inMilliseconds / widget.duration.inMilliseconds).clamp(0.0, 1.0);

  void _pick(double dx, double width, {bool end = false}) {
    final total = widget.duration.inMilliseconds;
    if (total <= 0 || width <= 0) return;
    final f = (dx / width).clamp(0.0, 1.0);
    final d = Duration(milliseconds: (f * total).round());
    widget.onScrub(d);
    if (end) widget.onScrubEnd(d);
  }

  @override
  Widget build(BuildContext context) {
    return TvFocusable(
      reveal: false,
      onSelect: () {},
      builder: (context, focused) => LayoutBuilder(
        builder: (context, box) {
          final w = box.maxWidth;
          return GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapDown: (d) => _pick(d.localPosition.dx, w, end: true),
            onHorizontalDragUpdate: (d) => _pick(d.localPosition.dx, w),
            onHorizontalDragEnd: (_) {},
            child: SizedBox(
              height: 22,
              child: Stack(
                children: [
                  Positioned(
                    left: 0,
                    right: 0,
                    bottom: 0,
                    child: Container(height: 3, color: Colors.white.withValues(alpha: focused ? 0.22 : 0.14)),
                  ),
                  Positioned(
                    left: 0,
                    bottom: 0,
                    width: (w * _fraction).clamp(0.0, w),
                    child: Container(
                      height: 3,
                      decoration: BoxDecoration(
                        color: focused ? Colors.white : Colors.white.withValues(alpha: 0.85),
                        boxShadow: focused
                            ? [BoxShadow(color: Colors.white.withValues(alpha: 0.5), blurRadius: 10)]
                            : null,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}

/// 队列面板：底部弹出，列出当前队列，点一首直接跳过去。
/// 不做长按编辑/删除——队列就是「刚才那个列表」，保持它最简单。
class _MusicQueueSheet extends StatelessWidget {
  const _MusicQueueSheet({required this.onPick});

  final ValueChanged<int> onPick;

  @override
  Widget build(BuildContext context) {
    final player = MusicPlayer.instance;
    final api = AppServicesScope.of(context).music;
    final songs = player.queue;
    return ClipRRect(
      borderRadius: const BorderRadius.vertical(top: Radius.circular(26)),
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 26, sigmaY: 26, tileMode: TileMode.clamp),
        child: Container(
          height: MediaQuery.of(context).size.height * 0.62,
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [Colors.white.withValues(alpha: 0.14), Colors.white.withValues(alpha: 0.06)],
            ),
            border: Border(top: BorderSide(color: Colors.white.withValues(alpha: 0.20), width: 1.2)),
          ),
          child: Column(
            children: [
              const SizedBox(height: 14),
              Container(
                width: 46,
                height: 4,
                decoration: BoxDecoration(
                  color: Colors.white.withValues(alpha: 0.3),
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(28, 16, 28, 12),
                child: Row(
                  children: [
                    Text(context.l10n.musicQueue, style: Zt.title.copyWith(fontSize: 24, color: Colors.white)),
                    const SizedBox(width: 12),
                    Text(
                      context.l10n.musicTrackCount(songs.length),
                      style: Zt.caption.copyWith(fontSize: 16, color: Colors.white54),
                    ),
                  ],
                ),
              ),
              Expanded(
                child: ListView.builder(
                  padding: const EdgeInsets.only(bottom: 24),
                  itemCount: songs.length,
                  itemBuilder: (context, i) {
                    final song = songs[i];
                    final on = i == player.index;
                    final cover = api?.coverUrl(song.coverId, size: 200) ?? '';
                    return TvFocusable(
                      autofocus: on,
                      onSelect: () => onPick(i),
                      builder: (context, focused) => Container(
                        margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 3),
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(14),
                          color: focused
                              ? Colors.white.withValues(alpha: 0.16)
                              : on
                              ? Colors.white.withValues(alpha: 0.07)
                              : Colors.transparent,
                        ),
                        child: Row(
                          children: [
                            ClipRRect(
                              borderRadius: BorderRadius.circular(10),
                              child: SizedBox(
                                width: 48,
                                height: 48,
                                child: cover.isEmpty
                                    ? ColoredBox(
                                        color: Zc.surfaceHigh,
                                        child: Icon(Icons.music_note_rounded, size: 24, color: Zc.textMuted),
                                      )
                                    : NetImage(
                                        url: Uri.parse(cover),
                                        width: 48,
                                        height: 48,
                                        headers: api?.coverHeaders(),
                                      ),
                              ),
                            ),
                            const SizedBox(width: 14),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                mainAxisAlignment: MainAxisAlignment.center,
                                children: [
                                  Text(
                                    song.title,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: Zt.label.copyWith(
                                      fontSize: 20,
                                      color: on ? Colors.white : Colors.white.withValues(alpha: 0.88),
                                    ),
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    song.artist,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: Zt.caption.copyWith(fontSize: 16, color: Colors.white54),
                                  ),
                                ],
                              ),
                            ),
                            if (on)
                              Icon(Icons.graphic_eq_rounded, size: 26, color: Colors.white.withValues(alpha: 0.9)),
                          ],
                        ),
                      ),
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 悬浮控制栏中间的当前歌词：只显示正在唱的那一句（还没到第一句时显示
/// 第一句，纯作提示）。截断不加省略号、也不做跑马灯——用户要的是「现在
/// 滚到哪了」一眼能看出来，长句超出就裁掉，和旁边两行歌名歌手同样单行。
/// 换句时淡入切换；没有歌词时整段留空，不让控制栏布局跳动。
class _BarLyric extends StatelessWidget {
  const _BarLyric({required this.lines, required this.source});

  final List<LrcLine> lines;
  final MusicStageSource source;

  @override
  Widget build(BuildContext context) {
    if (lines.isEmpty) return const SizedBox.shrink();
    // 自己听进度时钟：换句不能指望父条恰好 rebuild。只重建这一小段文字。
    return ValueListenableBuilder<Duration>(
      valueListenable: source.progressListenable,
      builder: (context, position, _) {
        var i = lrcIndexAt(lines, position);
        if (i < 0) i = 0;
        final text = lines[i].text.trim();
        return Center(
          heightFactor: 1,
          child: AnimatedSwitcher(
            duration: Zm.normal,
            switchInCurve: Zm.curve,
            switchOutCurve: Zm.curve,
            child: Text(
              text.isEmpty ? '···' : text,
              key: ValueKey(i),
              maxLines: 1,
              softWrap: false,
              overflow: TextOverflow.clip,
              style: Zt.label.copyWith(
                fontSize: 24,
                color: Colors.white.withValues(alpha: 0.92),
                shadows: const [Shadow(color: Color(0x66000000), blurRadius: 8, offset: Offset(0, 2))],
              ),
            ),
          ),
        );
      },
    );
  }
}

/// 队列面板：底部弹出，列出当前队列，点一首直接跳过去（经典首页与探索版
/// 播放页共用）。
Future<void> showMusicQueueSheet(BuildContext context, MusicPlayer player) async {
  await showModalBottomSheet<void>(
    context: context,
    backgroundColor: Colors.transparent,
    isScrollControlled: true,
    builder: (context) => _MusicQueueSheet(onPick: (i) => unawaited(player.playIndex(i))),
  );
}
