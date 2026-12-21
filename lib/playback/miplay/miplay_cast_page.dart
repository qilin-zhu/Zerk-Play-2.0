/// 小米妙播投屏时的全屏画面。
///
/// 妙播的音频由原生库直接出声卡，这里没有视频纹理，画面围绕「正在听什么」
/// 展开：左上角歌曲卡片（封面 / 歌名 / 歌手·专辑 / 来源）、中间歌词（优先
/// 用手机内嵌的 `mLrc`，没有就按元数据去飞牛曲库匹配），底部进度与控制。
/// 手机上暂停、切歌、拖动，这里跟着变；这里的按钮也通过控制通道回推手机。
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../l10n/l10n.dart';
import '../../services/dlna/didl.dart';
import '../../services/fnmusic/fn_music_api.dart';
import '../../services/miplay/miplay_service.dart';
import '../../services/miplay/miplay_session.dart';
import '../../ui/core/tv_scale.dart';
import '../../ui/theme/tokens.dart';
import '../../ui/widgets/net_image.dart';
import '../dlna/cast_lyrics.dart';
import '../dlna/cast_lyrics_view.dart';

class MiplayCastPage extends StatefulWidget {
  const MiplayCastPage({super.key, required this.service, required this.onExit, this.music});

  final MiplayService service;

  /// 飞牛音乐接口：内嵌歌词缺失时按歌名 / 歌手匹配歌词；不可用为 null。
  final FnMusicApi? music;

  /// 退出投屏页（由服务负责暂停手机并收起路由）。
  final VoidCallback onExit;

  @override
  State<MiplayCastPage> createState() => _MiplayCastPageState();
}

class _MiplayCastPageState extends State<MiplayCastPage> {
  CastLyrics? _lyrics;
  String _lyricSig = '';
  int _lyricGen = 0;

  @override
  void initState() {
    super.initState();
    widget.service.session.addListener(_onSession);
    _syncLyrics();
  }

  @override
  void dispose() {
    widget.service.session.removeListener(_onSession);
    super.dispose();
  }

  void _onSession() {
    if (!mounted) return;
    setState(() {});
    _syncLyrics();
  }

  /// 换歌或内嵌歌词变化时才重新找歌词，进度刷新不触发请求。
  void _syncLyrics() {
    final s = widget.service.session.value;
    if (s == null) {
      _lyricGen++;
      _lyricSig = '';
      if (_lyrics != null && mounted) setState(() => _lyrics = null);
      return;
    }
    final sig = '${s.trackId}\u0000${s.title}\u0000${s.artist}\u0000${s.album}\u0000${s.lyrics}';
    if (sig == _lyricSig) return;
    _lyricSig = sig;
    final gen = ++_lyricGen;
    final inline = castLyricsFromInline(s.lyrics);
    if (inline != null) {
      if (mounted) setState(() => _lyrics = inline);
      return;
    }
    if (_lyrics != null && mounted) setState(() => _lyrics = null);
    final api = widget.music;
    final title = s.title.trim();
    if (api == null || title.isEmpty) return;
    final meta = DidlMeta(
      title: s.title,
      artist: s.artist.isEmpty ? null : s.artist,
      album: s.album.isEmpty ? null : s.album,
      duration: s.durationMs > 0 ? Duration(milliseconds: s.durationMs) : null,
      isAudio: true,
    );
    unawaited(CastLyricResolver(api).resolve(meta).then((r) {
      if (!mounted || gen != _lyricGen) return;
      if (r == null || r.isEmpty) return;
      setState(() => _lyrics = r);
    }, onError: (Object _) {}));
  }

  void _seekTo(Duration target) {
    final s = widget.service.session.value;
    if (s == null || s.durationMs <= 0) return;
    var ms = target.inMilliseconds;
    if (ms < 0) ms = 0;
    if (ms > s.durationMs) ms = s.durationMs;
    widget.service.seek(Duration(milliseconds: ms));
  }

  void _seekFraction(double fraction) {
    final s = widget.service.session.value;
    if (s == null || s.durationMs <= 0) return;
    _seekTo(Duration(milliseconds: (s.durationMs * fraction.clamp(0.0, 1.0)).round()));
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) return KeyEventResult.ignored;
    switch (miplayKeyAction(event.logicalKey)) {
      case MiplayKeyAction.togglePlay:
        widget.service.togglePlay();
        return KeyEventResult.handled;
      case MiplayKeyAction.exit:
        widget.onExit();
        return KeyEventResult.handled;
      case MiplayKeyAction.rewind:
        final pos = widget.service.session.value?.position ?? Duration.zero;
        _seekTo(pos - const Duration(seconds: 10));
        return KeyEventResult.handled;
      case MiplayKeyAction.forward:
        final pos = widget.service.session.value?.position ?? Duration.zero;
        _seekTo(pos + const Duration(seconds: 10));
        return KeyEventResult.handled;
      case MiplayKeyAction.previous:
        widget.service.previous();
        return KeyEventResult.handled;
      case MiplayKeyAction.next:
        widget.service.next();
        return KeyEventResult.handled;
      case null:
        return KeyEventResult.ignored;
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final s = widget.service.session.value ?? const MiplaySession();
    final title = s.title.isEmpty ? l10n.dlnaCastUntitled : s.title;
    final subtitle = [s.artist.trim(), s.album.trim()].where((e) => e.isNotEmpty).join(' · ');
    final source = l10n.dlnaCastFrom(s.sourceName.isEmpty ? l10n.miplayName : '${s.sourceName} · ${l10n.miplayName}');
    final stateLabel = s.playing ? l10n.miplayPlaying : l10n.miplayPaused;
    final lyrics = _lyrics;
    final hasLyrics = lyrics != null && !lyrics.isEmpty;
    return Material(
      color: Colors.black,
      child: TvScale(
        child: PopScope(
          canPop: false,
          onPopInvokedWithResult: (didPop, _) {
            if (!didPop) widget.onExit();
          },
          child: Focus(
            autofocus: true,
            onKeyEvent: _onKey,
            child: ColoredBox(
              color: Colors.black,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  if (hasLyrics)
                    Positioned.fill(
                      child: IgnorePointer(
                        child: CastLyricsView(lyrics: lyrics, position: s.position),
                      ),
                    )
                  else
                    Positioned.fill(
                      child: IgnorePointer(
                        child: _CenterArt(session: s, title: title, subtitle: subtitle),
                      ),
                    ),
                  Positioned(
                    left: 40,
                    top: 40,
                    child: _Card(
                      title: title,
                      subtitle: subtitle,
                      source: source,
                      stateLabel: stateLabel,
                      artwork: s.artwork,
                    ),
                  ),
                  Positioned(
                    left: 40,
                    right: 40,
                    bottom: 36,
                    child: _Bar(
                      state: s,
                      hint: l10n.miplayCastBackHint,
                      onPlayPause: widget.service.togglePlay,
                      onPrevious: widget.service.previous,
                      onNext: widget.service.next,
                      onExit: widget.onExit,
                      onSeekFraction: _seekFraction,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 键盘动作：space=播放/暂停、Esc/返回=收起、←/→=∓10s、N/P=下一曲/上一曲。
enum MiplayKeyAction { togglePlay, exit, rewind, forward, previous, next }

MiplayKeyAction? miplayKeyAction(LogicalKeyboardKey key) {
  if (key == LogicalKeyboardKey.space ||
      key == LogicalKeyboardKey.mediaPlayPause ||
      key == LogicalKeyboardKey.mediaPlay ||
      key == LogicalKeyboardKey.mediaPause) {
    return MiplayKeyAction.togglePlay;
  }
  if (key == LogicalKeyboardKey.escape ||
      key == LogicalKeyboardKey.goBack ||
      key == LogicalKeyboardKey.browserBack) {
    return MiplayKeyAction.exit;
  }
  if (key == LogicalKeyboardKey.arrowLeft || key == LogicalKeyboardKey.mediaRewind) {
    return MiplayKeyAction.rewind;
  }
  if (key == LogicalKeyboardKey.arrowRight || key == LogicalKeyboardKey.mediaFastForward) {
    return MiplayKeyAction.forward;
  }
  if (key == LogicalKeyboardKey.mediaTrackNext || key == LogicalKeyboardKey.keyN) {
    return MiplayKeyAction.next;
  }
  if (key == LogicalKeyboardKey.mediaTrackPrevious || key == LogicalKeyboardKey.keyP) {
    return MiplayKeyAction.previous;
  }
  return null;
}

class _Card extends StatelessWidget {
  const _Card({
    required this.title,
    required this.subtitle,
    required this.source,
    required this.stateLabel,
    required this.artwork,
  });

  final String title;
  final String subtitle;
  final String source;
  final String stateLabel;
  final String artwork;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final url = Uri.tryParse(artwork.trim());
    return Container(
      constraints: const BoxConstraints(maxWidth: 640),
      padding: const EdgeInsets.fromLTRB(18, 16, 24, 18),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.62),
        borderRadius: BorderRadius.circular(Zs.radius),
        border: Border.all(color: Zc.outline),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(12),
            child: SizedBox(
              width: 64,
              height: 64,
              child: url == null || url.toString().isEmpty
                  ? const _ArtPlaceholder()
                  : NetImage(url: url, width: 64, height: 64, fit: BoxFit.cover, fallback: const _ArtPlaceholder()),
            ),
          ),
          const SizedBox(width: 16),
          Flexible(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(Icons.cast_connected_rounded, size: 20, color: Zc.accentSoft),
                    const SizedBox(width: 8),
                    Text(l10n.dlnaCastNow, style: Zt.caption.copyWith(color: Zc.accentSoft)),
                    const SizedBox(width: 10),
                    Text(stateLabel, style: Zt.caption.copyWith(color: Zc.textMuted)),
                  ],
                ),
                const SizedBox(height: 6),
                Text(title, maxLines: 2, overflow: TextOverflow.ellipsis, style: Zt.title),
                if (subtitle.isNotEmpty) ...[
                  const SizedBox(height: 4),
                  Text(
                    subtitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Zt.body.copyWith(color: Colors.white.withValues(alpha: 0.8)),
                  ),
                ],
                const SizedBox(height: 4),
                Text(source, maxLines: 1, overflow: TextOverflow.ellipsis, style: Zt.caption),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _ArtPlaceholder extends StatelessWidget {
  const _ArtPlaceholder();

  @override
  Widget build(BuildContext context) {
    return Container(
      color: Colors.white.withValues(alpha: 0.08),
      alignment: Alignment.center,
      child: const Icon(Icons.music_note_rounded, size: 34, color: Zc.textMuted),
    );
  }
}

/// 没有歌词时页面中央的大封面 + 歌名 / 歌手。
class _CenterArt extends StatelessWidget {
  const _CenterArt({required this.session, required this.title, required this.subtitle});

  final MiplaySession session;
  final String title;
  final String subtitle;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, box) {
        final size = [
          box.maxHeight * 0.42,
          box.maxWidth * 0.26,
          380.0,
        ].reduce((a, b) => a < b ? a : b).clamp(120.0, 380.0);
        final url = Uri.tryParse(session.artwork.trim());
        return Center(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 48, vertical: 40),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: size,
                  height: size,
                  clipBehavior: Clip.antiAlias,
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(28),
                    boxShadow: const [BoxShadow(blurRadius: 48, color: Colors.black54, offset: Offset(0, 18))],
                  ),
                  child: url == null || url.toString().isEmpty
                      ? const _ArtPlaceholder()
                      : NetImage(url: url, width: size, height: size, fit: BoxFit.cover, fallback: const _ArtPlaceholder()),
                ),
                const SizedBox(height: 26),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 720),
                  child: Text(
                    title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                    style: Zt.title.copyWith(fontSize: 34, fontWeight: FontWeight.w700),
                  ),
                ),
                if (subtitle.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  Text(
                    subtitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                    style: Zt.body.copyWith(color: Colors.white.withValues(alpha: 0.72)),
                  ),
                ],
              ],
            ),
          ),
        );
      },
    );
  }
}

class _Bar extends StatelessWidget {
  const _Bar({
    required this.state,
    required this.hint,
    required this.onPlayPause,
    required this.onPrevious,
    required this.onNext,
    required this.onExit,
    required this.onSeekFraction,
  });

  final MiplaySession state;
  final String hint;
  final VoidCallback onPlayPause;
  final VoidCallback onPrevious;
  final VoidCallback onNext;
  final VoidCallback onExit;
  final void Function(double fraction) onSeekFraction;

  @override
  Widget build(BuildContext context) {
    final total = state.durationMs;
    final position = state.positionMs.clamp(0, total > 0 ? total : state.positionMs);
    final value = total <= 0 ? 0.0 : (position / total).clamp(0.0, 1.0);
    return Row(
      children: [
        _Btn(icon: Icons.skip_previous_rounded, onPressed: onPrevious),
        _Btn(
          icon: state.playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
          onPressed: onPlayPause,
        ),
        _Btn(icon: Icons.skip_next_rounded, onPressed: onNext),
        const SizedBox(width: 12),
        Text(_hms(Duration(milliseconds: position)), style: Zt.caption),
        const SizedBox(width: 14),
        Expanded(child: _Progress(value: value, enabled: total > 0, onSeekFraction: onSeekFraction)),
        const SizedBox(width: 14),
        Text(_hms(Duration(milliseconds: total)), style: Zt.caption),
        const SizedBox(width: 10),
        _Btn(icon: Icons.close_rounded, onPressed: onExit),
        const SizedBox(width: 10),
        Text(hint, style: Zt.caption.copyWith(color: Zc.textFaint)),
      ],
    );
  }

  static String _hms(Duration d) {
    final t = d.inSeconds < 0 ? 0 : d.inSeconds;
    final h = t ~/ 3600;
    final m = (t % 3600) ~/ 60;
    final s = t % 60;
    String two(int v) => v.toString().padLeft(2, '0');
    return h > 0 ? '$h:${two(m)}:${two(s)}' : '${two(m)}:${two(s)}';
  }
}

class _Btn extends StatelessWidget {
  const _Btn({required this.icon, required this.onPressed});

  final IconData icon;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    return IconButton(
      onPressed: onPressed,
      icon: Icon(icon, size: 28),
      color: Colors.white,
      hoverColor: Colors.white24,
      splashRadius: 22,
    );
  }
}

class _Progress extends StatelessWidget {
  const _Progress({required this.value, required this.enabled, required this.onSeekFraction});

  final double value;
  final bool enabled;
  final void Function(double fraction) onSeekFraction;

  @override
  Widget build(BuildContext context) {
    final bar = ClipRRect(
      borderRadius: BorderRadius.circular(3),
      child: Stack(
        children: [
          Container(height: 6, color: Colors.white24),
          FractionallySizedBox(
            widthFactor: value,
            child: Container(height: 6, color: Zc.accentSoft),
          ),
        ],
      ),
    );
    if (!enabled) return bar;
    return LayoutBuilder(
      builder: (context, constraints) {
        void seekToLocal(double dx) {
          final w = constraints.maxWidth;
          if (w <= 0) return;
          onSeekFraction((dx / w).clamp(0.0, 1.0));
        }

        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: (d) => seekToLocal(d.localPosition.dx),
          onHorizontalDragUpdate: (d) => seekToLocal(d.localPosition.dx),
          child: bar,
        );
      },
    );
  }
}
