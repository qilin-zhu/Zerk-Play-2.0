/// 投屏时的全屏画面。
///
/// 只管画：黑底 + 播放器的纹理 + 左上角一张「谁在投、投的什么」的卡片 + 底部
/// 进度。控制点在手机上操作，这台设备上唯一要能做的就是「看懂发生了什么、
/// 并且能按返回键退出投屏」。
///
/// 正常播放时这些界面元素只出现三秒就淡出，屏幕上只剩视频本身；暂停或还在
/// 加载时它们会回来——那时候画面是静止的，没有进度条反而看不出发生了什么。
library;

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'package:canvas_danmaku/canvas_danmaku.dart';

import '../../l10n/l10n.dart';
import '../../services/bili/bili_api.dart';
import '../../ui/core/tv_scale.dart';
import '../../ui/theme/tokens.dart';
import '../trailer/trailer_player.dart';
import 'cast_player.dart';

class DlnaCastPage extends StatefulWidget {
  const DlnaCastPage({
    super.key,
    required this.cast,
    required this.sourceName,
    required this.onExit,
    this.danmaku,
    this.danmakuOn,
  });

  final DlnaCast cast;

  /// B站投屏时这条稿件（cid）的全量弹幕；普通 DLNA 投屏没有。
  final ValueListenable<List<BiliDanmaku>>? danmaku;

  /// 手机上的「弹幕开关」。
  final ValueListenable<bool>? danmakuOn;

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

  @override
  void initState() {
    super.initState();
    _state = widget.cast.playerState;
    _state?.addListener(_onTick);
    widget.danmaku?.addListener(_onDanmaku);
    widget.danmakuOn?.addListener(_onDanmakuOn);
    _onDanmakuOn();
    _onDanmaku();
    WidgetsBinding.instance.addPostFrameCallback((_) => _onTick());
  }

  @override
  void dispose() {
    _hideTimer?.cancel();
    _state?.removeListener(_onTick);
    widget.danmaku?.removeListener(_onDanmaku);
    widget.danmakuOn?.removeListener(_onDanmakuOn);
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
    if (!playing) {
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

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final s = _state?.value ?? const TrailerState();
    final title = widget.cast.now.value?.title ?? widget.cast.uri?.pathSegments.last ?? '';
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
          child: ColoredBox(
            color: Colors.black,
            child: Stack(
              fit: StackFit.expand,
              children: [
                if (s.textureId != null) Texture(textureId: s.textureId!, filterQuality: FilterQuality.medium),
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
                if (s.textureId == null)
                  Center(
                    child: Text(
                      s.failed ? l10n.dlnaCastFailed : l10n.dlnaCastLoading,
                      style: Zt.body,
                    ),
                  ),
                // 界面元素整块淡出，不逐个动：一起消失才像「只剩画面」。
                AnimatedOpacity(
                  opacity: _chrome ? 1 : 0,
                  duration: const Duration(milliseconds: 400),
                  curve: Curves.easeOut,
                  child: IgnorePointer(
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        Positioned(left: 40, top: 40, child: _Card(title: title, source: widget.sourceName, state: s)),
                        Positioned(left: 40, right: 40, bottom: 36, child: _Bar(state: s, hint: l10n.dlnaCastBackHint)),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _Card extends StatelessWidget {
  const _Card({required this.title, required this.source, required this.state});

  final String title;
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
  const _Bar({required this.state, required this.hint});

  final TrailerState state;
  final String hint;

  @override
  Widget build(BuildContext context) {
    final total = state.duration.inMilliseconds;
    final value = total <= 0 ? 0.0 : (state.position.inMilliseconds / total).clamp(0.0, 1.0);
    return Row(
      children: [
        Text(_hms(state.position), style: Zt.caption),
        const SizedBox(width: 14),
        Expanded(
          child: ClipRRect(
            borderRadius: BorderRadius.circular(2),
            child: LinearProgressIndicator(
              value: value,
              minHeight: 4,
              backgroundColor: Colors.white24,
              valueColor: const AlwaysStoppedAnimation(Zc.accentSoft),
            ),
          ),
        ),
        const SizedBox(width: 14),
        Text(_hms(state.duration), style: Zt.caption),
        const SizedBox(width: 24),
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
