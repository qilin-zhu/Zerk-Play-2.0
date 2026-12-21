/// 投屏时的全屏画面。
///
/// 画：黑底 + 播放器的纹理 + 左上角一张「谁在投、投的什么」的卡片 + 底部进度
/// 与按钮。控制点在手机上操作，但本机也得能直接上手：鼠标/键盘可以暂停播放、
/// 快进快退、开关 B站弹幕、退出投屏（手机端状态会跟着回推）。
///
/// 正常播放时这些界面元素只出现三秒就淡出，屏幕上只剩视频本身；暂停或还在
/// 加载时它们会回来——那时候画面是静止的，没有进度条反而看不出发生了什么。
library;

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'package:canvas_danmaku/canvas_danmaku.dart';

import '../../l10n/l10n.dart';
import '../../services/bili/bili_api.dart';
import '../../services/dlna/didl.dart';
import '../../services/fnmusic/fn_music_api.dart';
import '../../ui/core/tv_scale.dart';
import '../../ui/theme/tokens.dart';
import '../trailer/trailer_player.dart';
import 'cast_lyrics.dart';
import 'cast_lyrics_view.dart';
import 'cast_player.dart';

class DlnaCastPage extends StatefulWidget {
  const DlnaCastPage({
    super.key,
    required this.cast,
    required this.sourceName,
    required this.onExit,
    this.music,
    this.danmaku,
    this.danmakuOn,
  });

  final DlnaCast cast;

  /// 飞牛音乐接口：投屏音频时按 DIDL 元数据搜歌取歌词；没配置/没登录为 null。
  final FnMusicApi? music;

  /// B站投屏时这条稿件（cid）的全量弹幕；普通 DLNA 投屏没有。
  final ValueListenable<List<BiliDanmaku>>? danmaku;

  /// 弹幕开关。手机上的开关和本机按钮写同一个 notifier，两边永远一致。
  final ValueNotifier<bool>? danmakuOn;

  /// 推流过来的控制点名字（手机型号之类），拿不到就显示「投屏」。
  final String sourceName;

  /// 结束投屏：由调用方负责停播放器并把这个页面收掉。
  final VoidCallback onExit;

  @override
  State<DlnaCastPage> createState() => _DlnaCastPageState();
}

class _DlnaCastPageState extends State<DlnaCastPage> {
  ValueListenable<TrailerState>? _state;
  bool _exiting = false;

  /// 按秒索引的弹幕：每帧只看当前这一秒，不必线性扫全表。
  Map<int, List<BiliDanmaku>> _dmBySecond = const {};
  bool _dmOn = true;

  /// 界面元素（左上卡片、底部进度）是否可见。正常播放三秒后隐藏。
  bool _chrome = true;
  Timer? _hideTimer;

  /// 按投屏元数据匹配到的飞牛歌词（没有就是 null）。
  CastLyrics? _lyrics;

  /// 每发起一次匹配 +1：换片/停止后旧请求回来直接丢掉。
  int _lyricGen = 0;

  @override
  void initState() {
    super.initState();
    _state = widget.cast.playerState;
    _state?.addListener(_onTick);
    widget.danmaku?.addListener(_onDanmaku);
    widget.danmakuOn?.addListener(_onDanmakuOn);
    widget.cast.now.addListener(_onCastNow);
    _onDanmakuOn();
    _onDanmaku();
    _resolveLyrics();
    WidgetsBinding.instance.addPostFrameCallback((_) => _onTick());
  }

  @override
  void dispose() {
    _hideTimer?.cancel();
    _state?.removeListener(_onTick);
    widget.danmaku?.removeListener(_onDanmaku);
    widget.danmakuOn?.removeListener(_onDanmakuOn);
    widget.cast.now.removeListener(_onCastNow);
    super.dispose();
  }

  void _onDanmakuOn() {
    final on = widget.danmakuOn?.value ?? true;
    if (on == _dmOn) return;
    if (mounted) setState(() => _dmOn = on);
  }

  void _onDanmaku() {
    final list = widget.danmaku?.value ?? const <BiliDanmaku>[];
    final bySecond = <int, List<BiliDanmaku>>{};
    for (final d in list) {
      bySecond.putIfAbsent(d.at.inSeconds, () => <BiliDanmaku>[]).add(d);
    }
    if (mounted) setState(() => _dmBySecond = bySecond);
  }

  void _onCastNow() {
    if (!mounted) return;
    setState(() {});
    _resolveLyrics();
  }

  /// 方案 2：DLNA 元数据 → 飞牛曲库搜索匹配 → 现有歌词接口取 LRC。
  ///
  /// 只对带标题、且是音频或带歌手的投屏去搜（视频投屏元数据里通常没有歌手，
  /// 不瞎配）。匹配失败/接口不可用就安静地没有歌词，不影响投屏本身。
  void _resolveLyrics() {
    final gen = ++_lyricGen;
    final info = widget.cast.now.value;
    final api = widget.music;
    final title = info?.title?.trim() ?? '';
    final artist = info?.artist?.trim() ?? '';
    final want = api != null && title.isNotEmpty && ((info?.isAudio ?? false) || artist.isNotEmpty);
    if (_lyrics != null && mounted) setState(() => _lyrics = null);
    if (!want) return;
    final meta = DidlMeta(
      title: info!.title,
      artist: info.artist,
      album: info.album,
      duration: info.duration,
      isAudio: info.isAudio,
    );
    unawaited(CastLyricResolver(api).resolve(meta).then((r) {
      if (!mounted || gen != _lyricGen) return;
      if (r == null || r.isEmpty) return;
      setState(() => _lyrics = r);
    }, onError: (Object _) {}));
  }

  void _onTick() {
    if (!mounted) return;
    final s = _state?.value;
    // 放到头 / 播放器报错：投屏会话已经没意义了，直接退回收尾。
    if (s != null && (s.ended || s.failed)) {
      if (_exiting) return;
      _exiting = true;
      setState(() {});
      Future<void>.delayed(const Duration(milliseconds: 600), () {
        if (mounted) widget.onExit();
      });
      return;
    }
    _syncChrome(s);
    setState(() {});
  }

  /// 只在「真的在播」的时候倒计时隐藏。
  ///
  /// 加载中没有纹理、暂停时画面静止，这两种情况都把界面留着：否则用户点了
  /// 暂停之后屏幕上什么都没有，看不出停在哪。
  void _syncChrome(TrailerState? s) {
    final playing = s != null && s.textureId != null && !s.paused;
    // 纯音频投屏 / 有歌词时没有画面可看，卡片和进度条一直留着（屏幕上不是
    // 只剩黑底），不按视频那套三秒淡出。
    final keepChrome = widget.cast.now.value?.isAudio == true || _lyrics != null;
    if (!playing || keepChrome) {
      _hideTimer?.cancel();
      _hideTimer = null;
      _chrome = true; // 外层 setState 会把它画回来
      return;
    }
    // 已经隐藏、或者正在倒计时：不重复起表。
    if (_hideTimer != null || !_chrome) return;
    _hideTimer = Timer(const Duration(seconds: 3), () {
      _hideTimer = null;
      if (mounted) setState(() => _chrome = false);
    });
  }

  /// 鼠标动了/点了按钮：把界面请出来（下次 tick 会重新起 3s 倒计时）。
  void _showChrome() {
    _hideTimer?.cancel();
    _hideTimer = null;
    if (mounted && !_chrome) setState(() => _chrome = true);
  }

  void _togglePlay() {
    final s = _state?.value;
    if (s == null || s.textureId == null) return;
    if (s.paused) {
      widget.cast.resume();
    } else {
      widget.cast.pause();
    }
    _showChrome();
  }

  void _seekTo(Duration target) {
    final s = _state?.value;
    if (s == null || s.duration.inMilliseconds <= 0) return;
    final t = target < Duration.zero
        ? Duration.zero
        : (target > s.duration ? s.duration : target);
    widget.cast.seek(t);
    _showChrome();
  }

  void _seekBy(Duration delta) {
    final s = _state?.value;
    if (s == null) return;
    _seekTo(s.position + delta);
  }

  void _seekFraction(double fraction) {
    final s = _state?.value;
    if (s == null || s.duration.inMilliseconds <= 0) return;
    _seekTo(Duration(milliseconds: (s.duration.inMilliseconds * fraction.clamp(0.0, 1.0)).round()));
  }

  /// 本机弹幕开关：写同一个 notifier，手机端下一次按开关拿到的就是新值。
  void _toggleDanmaku() {
    final n = widget.danmakuOn;
    if (n == null) return;
    n.value = !n.value;
    _showChrome();
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    switch (castKeyAction(event.logicalKey)) {
      case CastKeyAction.togglePlay:
        _togglePlay();
        return KeyEventResult.handled;
      case CastKeyAction.exit:
        widget.onExit();
        return KeyEventResult.handled;
      case CastKeyAction.rewind:
        _seekBy(const Duration(seconds: -10));
        return KeyEventResult.handled;
      case CastKeyAction.forward:
        _seekBy(const Duration(seconds: 10));
        return KeyEventResult.handled;
      case CastKeyAction.toggleDanmaku:
        _toggleDanmaku();
        return KeyEventResult.handled;
      case null:
        return KeyEventResult.ignored;
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final s = _state?.value ?? const TrailerState();
    final info = widget.cast.now.value;
    final title = info?.title ?? widget.cast.uri?.pathSegments.last ?? '';
    final subtitle = [
      info?.artist?.trim() ?? '',
      info?.album?.trim() ?? '',
    ].where((e) => e.isNotEmpty).join(' · ');
    // 最外层必须是 Material：这个页面是直接 push 到 Navigator 上的，没有
    // Scaffold 那一层，Text 会继承 MaterialApp 的「报错样式」——等宽字体加
    // 两条黄色下划线。投屏标题上那两道黄线就是它。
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
            child: MouseRegion(
              onHover: (_) => _showChrome(),
              child: ColoredBox(
                color: Colors.black,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    // 点画面 = 播放/暂停（界面显不显都行）。
                    GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: _togglePlay,
                      child: s.textureId != null
                          ? Texture(textureId: s.textureId!, filterQuality: FilterQuality.medium)
                          : const SizedBox.expand(),
                    ),
                    if (_dmOn && _dmBySecond.isNotEmpty)
                      Positioned.fill(
                        child: IgnorePointer(
                          child: Padding(
                            padding: const EdgeInsets.fromLTRB(48, 24, 48, 96),
                            child: _CastDanmaku(
                              position: s.position,
                              paused: s.paused || s.textureId == null,
                              bySecond: _dmBySecond,
                            ),
                          ),
                        ),
                      ),
                    if (s.textureId == null && (s.failed || _lyrics == null))
                      Center(
                        child: Text(
                          s.failed ? l10n.dlnaCastFailed : l10n.dlnaCastLoading,
                          style: Zt.body,
                        ),
                      ),
                    if (_lyrics != null && !s.failed)
                      Positioned.fill(
                        child: IgnorePointer(
                          child: CastLyricsView(lyrics: _lyrics!, position: s.position),
                        ),
                      ),
                    // 界面元素整块淡出，不逐个动：一起消失才像「只剩画面」。
                    // 隐藏时必须不吃指针，按钮层才不会挡住点画面的暂停。
                    IgnorePointer(
                      ignoring: !_chrome,
                      child: AnimatedOpacity(
                        opacity: _chrome ? 1 : 0,
                        duration: const Duration(milliseconds: 400),
                        curve: Curves.easeOut,
                        child: Stack(
                          fit: StackFit.expand,
                          children: [
                            Positioned(
                              left: 40,
                              top: 40,
                              child: _Card(title: title, subtitle: subtitle, source: widget.sourceName, state: s),
                            ),
                            Positioned(
                              left: 40,
                              right: 40,
                              bottom: 36,
                              child: _Bar(
                                state: s,
                                hint: l10n.dlnaCastBackHint,
                                paused: s.paused,
                                danmakuAvailable: widget.danmakuOn != null,
                                danmakuOn: _dmOn,
                                onPlayPause: _togglePlay,
                                onExit: widget.onExit,
                                onDanmaku: _toggleDanmaku,
                                onSeekFraction: _seekFraction,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 键盘动作：space=播放/暂停、Esc/返回=退出、←/→=∓10s、D/M=弹幕开关。
enum CastKeyAction { togglePlay, exit, rewind, forward, toggleDanmaku }

/// 键盘 → 动作映射。独立出来是为了能直接单测。
CastKeyAction? castKeyAction(LogicalKeyboardKey key) {
  if (key == LogicalKeyboardKey.space ||
      key == LogicalKeyboardKey.mediaPlayPause ||
      key == LogicalKeyboardKey.mediaPlay ||
      key == LogicalKeyboardKey.mediaPause) {
    return CastKeyAction.togglePlay;
  }
  if (key == LogicalKeyboardKey.escape ||
      key == LogicalKeyboardKey.goBack ||
      key == LogicalKeyboardKey.browserBack) {
    return CastKeyAction.exit;
  }
  if (key == LogicalKeyboardKey.arrowLeft || key == LogicalKeyboardKey.mediaRewind) {
    return CastKeyAction.rewind;
  }
  if (key == LogicalKeyboardKey.arrowRight || key == LogicalKeyboardKey.mediaFastForward) {
    return CastKeyAction.forward;
  }
  if (key == LogicalKeyboardKey.keyD || key == LogicalKeyboardKey.keyM) {
    return CastKeyAction.toggleDanmaku;
  }
  return null;
}

class _Card extends StatelessWidget {
  const _Card({required this.title, required this.subtitle, required this.source, required this.state});

  final String title;
  final String subtitle;
  final String source;
  final TrailerState state;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return Container(
      constraints: const BoxConstraints(maxWidth: 640),
      padding: const EdgeInsets.fromLTRB(20, 16, 24, 18),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.62),
        borderRadius: BorderRadius.circular(Zs.radius),
        border: Border.all(color: Zc.outline),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.cast_connected_rounded, size: 22, color: Zc.accentSoft),
              const SizedBox(width: 10),
              Text(l10n.dlnaCastNow, style: Zt.caption.copyWith(color: Zc.accentSoft)),
            ],
          ),
          const SizedBox(height: 10),
          Text(title.isEmpty ? l10n.dlnaCastUntitled : title, maxLines: 2, overflow: TextOverflow.ellipsis, style: Zt.title),
          if (subtitle.isNotEmpty) ...[
            const SizedBox(height: 4),
            Text(
              subtitle,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Zt.body.copyWith(color: Colors.white.withValues(alpha: 0.8)),
            ),
          ],
          const SizedBox(height: 6),
          Text(
            source.isEmpty ? l10n.dlnaCastSourceUnknown : l10n.dlnaCastFrom(source),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: Zt.caption,
          ),
        ],
      ),
    );
  }
}

class _Bar extends StatelessWidget {
  const _Bar({
    required this.state,
    required this.hint,
    required this.paused,
    required this.danmakuAvailable,
    required this.danmakuOn,
    required this.onPlayPause,
    required this.onExit,
    required this.onDanmaku,
    required this.onSeekFraction,
  });

  final TrailerState state;
  final String hint;
  final bool paused;
  final bool danmakuAvailable;
  final bool danmakuOn;
  final VoidCallback onPlayPause;
  final VoidCallback onExit;
  final VoidCallback onDanmaku;
  final void Function(double fraction) onSeekFraction;

  @override
  Widget build(BuildContext context) {
    final total = state.duration.inMilliseconds;
    final value = total <= 0 ? 0.0 : (state.position.inMilliseconds / total).clamp(0.0, 1.0);
    return Row(
      children: [
        _Btn(
          icon: paused ? Icons.play_arrow_rounded : Icons.pause_rounded,
          onPressed: onPlayPause,
        ),
        const SizedBox(width: 10),
        Text(_hms(state.position), style: Zt.caption),
        const SizedBox(width: 14),
        Expanded(child: _Progress(value: value, enabled: total > 0, onSeekFraction: onSeekFraction)),
        const SizedBox(width: 14),
        Text(_hms(state.duration), style: Zt.caption),
        const SizedBox(width: 10),
        if (danmakuAvailable)
          _Btn(
            icon: danmakuOn ? Icons.subtitles_rounded : Icons.subtitles_off_outlined,
            color: danmakuOn ? Zc.accentSoft : null,
            onPressed: onDanmaku,
          ),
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

/// 播放/弹幕/退出按钮。图标表意，不引入新文案。
class _Btn extends StatelessWidget {
  const _Btn({required this.icon, required this.onPressed, this.color});

  final IconData icon;
  final VoidCallback onPressed;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    return IconButton(
      onPressed: onPressed,
      icon: Icon(icon, size: 26),
      color: color ?? Colors.white,
      hoverColor: Colors.white24,
      splashRadius: 22,
    );
  }
}

/// 可点可拖的进度条：点击跳到该处、水平拖动连续 seek。
class _Progress extends StatelessWidget {
  const _Progress({required this.value, required this.enabled, required this.onSeekFraction});

  final double value;
  final bool enabled;
  final void Function(double fraction) onSeekFraction;

  @override
  Widget build(BuildContext context) {
    Widget bar = ClipRRect(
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


/// B站投屏的弹幕层。
///
/// 只做「按播放时间轴把弹幕送进画布」这一件事：`canvas_danmaku` 自己负责滚动、
/// 轨道分配与淡出。三条带子（顶部固定 / 滚动 / 底部固定）分别一个
/// [DanmakuScreen]，各自的大小决定能放几行。
class _CastDanmaku extends StatefulWidget {
  const _CastDanmaku({required this.position, required this.paused, required this.bySecond});

  final Duration position;
  final bool paused;
  final Map<int, List<BiliDanmaku>> bySecond;

  @override
  State<_CastDanmaku> createState() => _CastDanmakuState();
}

class _CastDanmakuState extends State<_CastDanmaku> {
  DanmakuController<Object?>? _scroll;
  DanmakuController<Object?>? _top;
  DanmakuController<Object?>? _bottom;

  int _second = -1;

  static const _option = DanmakuOption(
    fontSize: 22,
    fontWeight: 5,
    opacity: 1,
    area: 1,
    duration: 11,
    lineHeight: 1.35,
    strokeWidth: 1.6,
    safeArea: false,
  );

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _sync());
  }

  @override
  void didUpdateWidget(_CastDanmaku old) {
    super.didUpdateWidget(old);
    if (old.position != widget.position || old.paused != widget.paused || old.bySecond != widget.bySecond) {
      _sync();
    }
  }

  Iterable<DanmakuController<Object?>?> get _controllers => [_scroll, _top, _bottom];

  void _sync() {
    if (!mounted) return;
    for (final c in _controllers) {
      if (widget.paused) {
        c?.pause();
      } else {
        c?.resume();
      }
    }
    if (widget.paused) return;
    final sec = widget.position.inSeconds;
    // 跳转（拖进度条 / 换集）超过两秒：画布上那些弹幕属于另一条时间轴。
    if (_second < 0 || sec < _second || sec - _second > 2) {
      for (final c in _controllers) {
        c?.clear();
      }
      _second = sec - 1;
    }
    if (sec <= _second) return;
    for (var s = _second + 1; s <= sec; s++) {
      for (final d in widget.bySecond[s] ?? const <BiliDanmaku>[]) {
        _add(d);
      }
    }
    _second = sec;
  }

  void _add(BiliDanmaku d) {
    final controller = switch (d.mode) {
      4 => _bottom,
      5 => _top,
      _ => _scroll,
    };
    controller?.addDanmaku(DanmakuContentItem<Object?>(
      d.text,
      color: Color(0xFF000000 | (d.color & 0xFFFFFF)),
      type: switch (d.mode) {
        4 => DanmakuItemType.bottom,
        5 => DanmakuItemType.top,
        _ => DanmakuItemType.scroll,
      },
    ));
  }

  Widget _screen(String band, void Function(DanmakuController<Object?>) assign) => DanmakuScreen<Object?>(
        key: ValueKey('cast-danmaku:$band'),
        option: _option,
        createdController: (c) {
          assign(c);
          if (widget.paused) c.pause();
          _sync();
        },
      );

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final height = constraints.maxHeight;
        if (!height.isFinite || height <= 0) return const SizedBox.shrink();
        return Stack(
          children: [
            Positioned(
              left: 0,
              right: 0,
              top: 0,
              height: height * 0.14,
              child: _screen('top', (c) => _top = c),
            ),
            Positioned(
              left: 0,
              right: 0,
              top: height * 0.14,
              height: height * 0.6,
              child: _screen('scroll', (c) => _scroll = c),
            ),
            Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              height: height * 0.14,
              child: _screen('bottom', (c) => _bottom = c),
            ),
          ],
        );
      },
    );
  }
}
