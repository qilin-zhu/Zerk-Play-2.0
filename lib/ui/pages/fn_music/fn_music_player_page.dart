import 'dart:async';

import 'package:flutter/gestures.dart' show PointerScrollEvent;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../app/app_services.dart';
import '../../../l10n/l10n.dart';
import '../../../playback/music/music_player.dart';
import '../../../services/fnmusic/fn_music_api.dart';
import '../../focus/tv_focusable.dart';
import '../../theme/tokens.dart';
import '../../widgets/common.dart';
import '../../widgets/hero_ambience.dart';
import '../../widgets/net_image.dart';
import 'lrc.dart';

/// 音乐播放页。推到 rootNavigator 上，Back 退出后音乐继续在页面栈下面放；
/// 音乐首页/详情页的「正在播放」入口随时回到这里。
///
/// 键位：OK = 播放/暂停（播放钮 autofocus），Left/Right 在进度条上逐秒，
/// Back = 退出页面不退队列。鼠标：拖进度条、点控制钮、点歌词行跳时间。
class FnMusicPlayerPage extends StatefulWidget {
  const FnMusicPlayerPage({super.key});

  @override
  State<FnMusicPlayerPage> createState() => _FnMusicPlayerPageState();
}

class _FnMusicPlayerPageState extends State<FnMusicPlayerPage> {
  List<LrcLine> _lrc = const [];
  String _lrcFor = '';
  String? _lrcError;
  bool _lrcBusy = false;
  FnMusicApi? _api;

  /// 进度条手动 seek 时暂停跟随真实 position，避免拖动中被 position 回写抖回去。
  Duration? _scrubbing;

  @override
  void initState() {
    super.initState();
    MusicPlayer.instance.addListener(_onPlayer);
    _loadLrc();
  }

  @override
  void dispose() {
    MusicPlayer.instance.removeListener(_onPlayer);
    super.dispose();
  }

  void _onPlayer() {
    final id = MusicPlayer.instance.current?.id ?? '';
    if (id != _lrcFor) {
      _loadLrc();
    }
    if (mounted) setState(() {});
  }

  Future<void> _loadLrc() async {
    final song = MusicPlayer.instance.current;
    _lrcFor = song?.id ?? '';
    _lrc = const [];
    _lrcError = null;
    if (_lrcFor.isEmpty) return;
    _lrcBusy = true;
    if (mounted) setState(() {});
    final api = _api ??= AppServicesScope.read(context).music;
    if (api == null) return;
    try {
      final raw = await api.lyric(_lrcFor);
      if (!mounted || _lrcFor != MusicPlayer.instance.current?.id) return;
      setState(() {
        _lrc = parseLrc(raw);
        _lrcBusy = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _lrcError = '$e';
        _lrcBusy = false;
      });
    }
  }

  void _toggle() => unawaited(MusicPlayer.instance.toggle());

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final player = MusicPlayer.instance;
    final song = player.current;
    if (song == null) {
      // 队列被视频起播停掉或已放完：不给空页面。
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && Navigator.of(context).canPop()) Navigator.of(context).pop();
      });
      return const Scaffold(backgroundColor: Zc.background, body: SizedBox.expand());
    }
    final api = _api ?? AppServicesScope.read(context).music;
    final cover = api?.coverUrl(song.coverId, size: 1600) ?? '';

    return Scaffold(
      backgroundColor: Zc.background,
      body: Stack(fit: StackFit.expand, children: [
        if (cover.isNotEmpty) HeroAmbience(url: Uri.parse(cover), headers: api?.coverHeaders()),
        Padding(
          padding: const EdgeInsets.fromLTRB(64, 24, 64, 20),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(song.title, style: Zt.title, maxLines: 1, overflow: TextOverflow.ellipsis),
                  const SizedBox(height: 6),
                  Text('${song.artist} · ${song.album}',
                      style: Zt.body.copyWith(color: Zc.textMuted),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis),
                ]),
              ),
              if (song.bitrate > 0 || song.sampleRate > 0)
                Text(
                  [
                    if (song.bitrate > 0) '${song.bitrate}kbps',
                    if (song.sampleRate > 0) '${(song.sampleRate / 1000).toStringAsFixed(1)}kHz',
                    if (song.codec.isNotEmpty) song.codec,
                  ].join(' · '),
                  style: Zt.caption.copyWith(color: Zc.textMuted),
                ),
            ]),
            const SizedBox(height: 20),
            Expanded(
              child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(22),
                  child: SizedBox(
                    width: 420,
                    child: cover.isEmpty
                        ? ColoredBox(
                            color: Zc.surfaceHigh,
                            child: Icon(Icons.music_note_rounded, size: 120, color: Zc.textMuted))
                        : NetImage(url: Uri.parse(cover), headers: api?.coverHeaders()),
                  ),
                ),
                const SizedBox(width: 44),
                Expanded(child: _lyrics(l10n, player)),
              ]),
            ),
            const SizedBox(height: 12),
            _controls(context, player),
          ]),
        ),
      ]),
    );
  }

  // ---- 歌词 ---------------------------------------------------------------

  Widget _lyrics(L10n l10n, MusicPlayer player) {
    if (_lrc.isEmpty) {
      return Center(
        child: _lrcBusy
            ? const CircularProgressIndicator(strokeWidth: 3)
            : Text(_lrcError ?? l10n.lyricsMissing, style: Zt.body.copyWith(color: Zc.textMuted)),
      );
    }
    final current = lrcIndexAt(_lrc, _scrubbing ?? player.position);
    return _LyricsView(lines: _lrc, current: current, player: player);
  }

  // ---- 控制条 --------------------------------------------------------------

  Widget _controls(BuildContext context, MusicPlayer player) {
    final l10n = context.l10n;
    final song = player.current!;
    final duration = player.effectiveDuration > Duration.zero
        ? player.effectiveDuration
        : Duration(seconds: song.duration.round());
    final raw = _scrubbing ?? player.position;
    final position = raw < Duration.zero
        ? Duration.zero
        : raw > duration
            ? duration
            : raw;
    return Column(mainAxisSize: MainAxisSize.min, children: [
      Row(children: [
        Text(_clock(position), style: Zt.caption.copyWith(fontSize: 20, color: Zc.textMuted)),
        const SizedBox(width: 16),
        Expanded(
          child: _SeekBar(
            position: position,
            duration: duration,
            onScrub: (d) {
              _scrubbing = d;
              if (mounted) setState(() {});
            },
            onScrubEnd: (d) {
              _scrubbing = null;
              player.seekTo(d);
            },
          ),
        ),
        const SizedBox(width: 16),
        Text(_clock(duration), style: Zt.caption.copyWith(fontSize: 20, color: Zc.textMuted)),
      ]),
      const SizedBox(height: 10),
      Row(mainAxisAlignment: MainAxisAlignment.center, children: [
        TvButton(
          label: l10n.musicPrevious,
          icon: Icons.skip_previous_rounded,
          compact: true,
          onSelect: player.hasPrev ? () => MusicPlayer.instance.previous() : null,
        ),
        const SizedBox(width: 20),
        TvButton(
          label: player.paused ? l10n.musicPlay : l10n.musicPause,
          icon: player.paused ? Icons.play_arrow_rounded : Icons.pause_rounded,
          primary: true,
          compact: true,
          autofocus: true,
          onSelect: _toggle,
        ),
        const SizedBox(width: 20),
        TvButton(
          label: l10n.musicNext,
          icon: Icons.skip_next_rounded,
          compact: true,
          onSelect: player.hasNext ? () => MusicPlayer.instance.next() : null,
        ),
      ]),
    ]);
  }

  static String _clock(Duration d) {
    final m = d.inMinutes;
    final s = d.inSeconds % 60;
    return '$m:${s.toString().padLeft(2, '0')}';
  }
}

/// 歌词视图：当前行放大提亮并自动滚到中央，滚轮/拖动可自由翻看。
class _LyricsView extends StatefulWidget {
  const _LyricsView({required this.lines, required this.current, required this.player});

  final List<LrcLine> lines;
  final int current;
  final MusicPlayer player;

  @override
  State<_LyricsView> createState() => _LyricsViewState();
}

class _LyricsViewState extends State<_LyricsView> {
  final _controller = ScrollController();
  int _lastCurrent = -1;

  static const _lineH = 52.0;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _follow(int index, {bool animate = true}) {
    if (!_controller.hasClients) return;
    final target = (index * _lineH - _controller.position.viewportDimension / 2 + _lineH / 2)
        .clamp(0.0, _controller.position.maxScrollExtent);
    if (animate) {
      _controller.animateTo(target, duration: const Duration(milliseconds: 320), curve: Zm.curve);
    } else {
      _controller.jumpTo(target);
    }
  }

  @override
  Widget build(BuildContext context) {
    // 换行或首次定位都滚到中央；用户手动翻走之后，下一次换行会再拉回来。
    if (widget.current != _lastCurrent) {
      _lastCurrent = widget.current;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _follow(widget.current);
      });
    }
    return Listener(
      onPointerSignal: (e) {
        if (e is! PointerScrollEvent) return;
        if (!_controller.hasClients) return;
        final target =
            (_controller.offset + e.scrollDelta.dy).clamp(0.0, _controller.position.maxScrollExtent);
        _controller.jumpTo(target);
      },
      child: ShaderMask(
        shaderCallback: (rect) => const LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Colors.transparent, Colors.white, Colors.white, Colors.transparent],
          stops: [0, 0.10, 0.84, 1],
        ).createShader(rect),
        blendMode: BlendMode.dstIn,
        child: ListView.builder(
          controller: _controller,
          itemExtent: _lineH,
          padding: EdgeInsets.symmetric(vertical: 160, horizontal: 24),
          itemCount: widget.lines.length,
          itemBuilder: (context, i) {
            final on = i == widget.current;
            return GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => widget.player.seekTo(widget.lines[i].time),
              child: Align(
                alignment: Alignment.centerLeft,
                child: AnimatedDefaultTextStyle(
                  duration: Zm.normal,
                  curve: Zm.curve,
                  style: (on ? Zt.title : Zt.body).copyWith(
                    fontSize: on ? 30 : 24,
                    color: on ? Colors.white : Colors.white.withValues(alpha: 0.42),
                    height: 1.2,
                  ),
                  child: Text(
                    widget.lines[i].text.isEmpty ? '···' : widget.lines[i].text,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}

/// 可拖的进度条 + Left/Right 逐秒。不复用 ValueSlider：它是离散档位控件，
/// 每一档画一个 thumb，拿来当秒级进度条会画出几百个点。
class _SeekBar extends StatefulWidget {
  const _SeekBar({
    required this.position,
    required this.duration,
    required this.onScrub,
    required this.onScrubEnd,
  });

  final Duration position;
  final Duration duration;
  final ValueChanged<Duration> onScrub;
  final ValueChanged<Duration> onScrubEnd;

  @override
  State<_SeekBar> createState() => _SeekBarState();
}

class _SeekBarState extends State<_SeekBar> {
  final _node = FocusNode(debugLabel: 'fnmusic-seek');
  Duration? _pending;

  @override
  void dispose() {
    _node.dispose();
    super.dispose();
  }

  double get _fraction => widget.duration <= Duration.zero
      ? 0.0
      : (widget.position.inMilliseconds / widget.duration.inMilliseconds).clamp(0.0, 1.0);

  KeyEventResult _onKey(KeyEvent event) {
    if (event is KeyUpEvent) return KeyEventResult.ignored;
    final dir = switch (event.logicalKey) {
      LogicalKeyboardKey.arrowLeft => -1,
      LogicalKeyboardKey.arrowRight => 1,
      _ => 0,
    };
    if (dir == 0) return KeyEventResult.ignored;
    final total = widget.duration.inMilliseconds;
    if (total <= 0) return KeyEventResult.handled;
    _pending = Duration(milliseconds: (widget.position.inMilliseconds + dir * 1000).clamp(0, total));
    widget.onScrub(_pending!);
    return KeyEventResult.handled;
  }

  void _pick(double dx, double width, {bool end = false}) {
    final total = widget.duration.inMilliseconds;
    if (total <= 0) return;
    final f = (dx / width).clamp(0.0, 1.0);
    _pending = Duration(milliseconds: (f * total).round());
    widget.onScrub(_pending!);
    if (end) {
      widget.onScrubEnd(_pending!);
      _pending = null;
    }
  }

  @override
  Widget build(BuildContext context) {
    return TvFocusable(
      focusNode: _node,
      reveal: false,
      onKey: _onKey,
      builder: (context, focused) {
          return LayoutBuilder(builder: (context, box) {
            const thumb = 26.0;
            final width = box.maxWidth - thumb;
            return GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTapDown: (d) => _pick(d.localPosition.dx, width, end: true),
              onHorizontalDragUpdate: (d) => _pick(d.localPosition.dx, width),
              onHorizontalDragEnd: (_) {
                if (_pending != null) widget.onScrubEnd(_pending!);
                _pending = null;
              },
              child: SizedBox(
                height: 44,
                child: Stack(clipBehavior: Clip.none, children: [
                  Positioned(
                    left: thumb / 2,
                    right: thumb / 2,
                    top: 19,
                    child: Container(
                        height: 6,
                        decoration:
                            BoxDecoration(color: Colors.white24, borderRadius: BorderRadius.circular(3))),
                  ),
                  Positioned(
                    left: thumb / 2,
                    top: 19,
                    child: Container(
                      width: (width * _fraction).clamp(0.0, width),
                      height: 6,
                      decoration: BoxDecoration(color: Zc.accent, borderRadius: BorderRadius.circular(3)),
                    ),
                  ),
                  Positioned(
                    left: width * _fraction,
                    top: 8,
                    child: Container(
                      width: thumb,
                      height: thumb,
                      decoration: BoxDecoration(
                        color: focused ? Colors.white : Colors.white70,
                        shape: BoxShape.circle,
                        boxShadow: focused
                            ? [BoxShadow(color: Colors.white.withValues(alpha: 0.4), blurRadius: 18)]
                            : null,
                      ),
                    ),
                  ),
                ]),
              ),
            );
          });
        },
      );
  }
}
