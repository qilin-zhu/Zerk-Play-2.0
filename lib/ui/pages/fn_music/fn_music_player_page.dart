import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/gestures.dart' show PointerScrollEvent;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../app/app_services.dart';
import '../../../l10n/l10n.dart';
import '../../../playback/music/music_player.dart';
import '../../../playback/music/music_stage_source.dart';
import '../../core/input_mode.dart';
import '../../core/navigation.dart' show BackIntent;
import '../../core/ui_sounds.dart';
import '../../focus/tv_focusable.dart';
import '../../theme/tokens.dart';
import '../../widgets/hero_ambience.dart';
import '../../widgets/net_image.dart';
import '../../widgets/volume_control.dart';
import 'lrc.dart';
import 'music_effect_stage.dart';
import 'music_effect_switcher.dart';
import 'music_flow_lyrics.dart';
import 'music_now_playing_bar.dart';

/// 音乐播放页。推到 rootNavigator 上，Back 退出后音乐继续在页面栈下面放；
/// 音乐首页/详情页的「正在播放」入口随时回到这里。
///
/// 键位：进页面焦点在进度条上——Left/Right 逐秒并立刻跳转，OK/空格 = 播放/暂停；
/// 其余按钮上 OK = 各自的动作；Back = 退出页面不退队列。鼠标：拖进度条、点控制钮、
/// 点歌词行跳时间。播放中左上角返回键默认隐藏：鼠标动才出现，或从收藏按上键
/// 把它叫出来并把焦点交给它。
class FnMusicPlayerPage extends StatefulWidget {
  const FnMusicPlayerPage({
    super.key,
    this.effects = false,
    this.source,
    this.disposeSource = false,
  });

  /// 探索版播放页：左侧多出效果列表（经典 / 专辑封面 / 星河 / 滚筒 / 星球 /
  /// 唱片）。选「经典」时就是原来的两列播放页（封面列 + 歌词 + 进度控制）；
  /// 选其余动态背景效果时不显示经典播放页，只留流光歌词（[MusicFlowLyrics]）
  /// 和经典首页同款悬浮控制条（[MusicNowPlayingBar]）。
  /// 默认 false = 经典版原来的播放页（音乐首页「探索」页签进来时传 true）。
  final bool effects;

  /// 播放数据源；为空时用应用主播放器（[MusicPlayer.instance]）。音频投屏
  /// （小米妙播 / DLNA 音频）传入各自的投屏数据源，直接复用本页的版式与效果。
  final MusicStageSource? source;

  /// 页面销毁时是否一并释放外部传入的 [source]（投屏页每次弹出一份数据源）。
  final bool disposeSource;

  @override
  State<FnMusicPlayerPage> createState() => _FnMusicPlayerPageState();
}

class _FnMusicPlayerPageState extends State<FnMusicPlayerPage> {
  late MusicStageSource _source;
  bool _ownsSource = false;

  /// 进度条手动 seek 时暂停跟随真实 position，避免拖动中被 position 回写抖回去。
  Duration? _scrubbing;

  /// 左侧效果列表当前选中项。默认经典播放页，进入探索版播放页时从本地设置
  /// 恢复上次用过的效果（[AppSettings.musicStageEffect]）。
  MusicStageEffect _effect = MusicStageEffect.classic;
  bool _effectRestored = false;

  /// 动态效果模式下底部悬浮条的播放/暂停钮焦点节点。
  final _barPlayNode = FocusNode(debugLabel: 'fnmusic-bar-play');

  /// 播放/暂停主按钮与进度条的焦点节点。页面经 rootNavigator 推上来时路由的
  /// FocusScope 默认没有聚焦子节点，焦点会落在外层；所以进页面后主动把焦点
  /// 抢到进度条上（[initState] 里不直接聚焦主按钮了）。
  final _playNode = FocusNode(debugLabel: 'fnmusic-play');
  final _seekNode = FocusNode(debugLabel: 'fnmusic-seek');

  /// 左上角返回键：播放中默认隐藏，鼠标移动、悬停或从收藏按上键才显示。
  final _backNode = FocusNode(debugLabel: 'fnmusic-back');
  bool _backForced = false;
  bool _backHover = false;
  Timer? _backHideTimer;
  bool _backPointerMode = false;

  @override
  void initState() {
    super.initState();
    final services = AppServicesScope.maybeRead(context);
    final provided = widget.source;
    if (provided != null) {
      _source = provided;
      _ownsSource = widget.disposeSource;
    } else {
      _source = MusicPlayerStageSource(player: MusicPlayer.instance, api: services?.music);
      _ownsSource = true;
    }
    _source.addListener(_onSource);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _source.track != null) _focusMain();
    });
    InputMode.pointerTick.addListener(_onMouseMove);
    InputMode.dpadTick.addListener(_onKeyActivity);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (widget.source == null && _source is MusicPlayerStageSource) {
      // 主播放器的飞牛音乐接口随登录/切服变化：换接口后重新拉歌词与封面。
      // 帧后再改，避免在依赖变更（build）阶段触发重建。
      final next = AppServicesScope.maybeRead(context)?.music;
      if (!identical((_source as MusicPlayerStageSource).api, next)) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          final s = _source;
          if (s is MusicPlayerStageSource) s.api = AppServicesScope.maybeRead(context)?.music;
        });
      }
    }
    if (_effectRestored || !widget.effects) return;
    _effectRestored = true;
    final stored = AppServicesScope.maybeRead(context)?.settings.musicStageEffect ?? '';
    final parsed = MusicStageEffect.values.asNameMap()[stored];
    if (parsed != null && parsed != _effect) _effect = parsed;
  }

  @override
  void dispose() {
    _source.removeListener(_onSource);
    if (_ownsSource) _source.dispose();
    InputMode.pointerTick.removeListener(_onMouseMove);
    InputMode.dpadTick.removeListener(_onKeyActivity);
    _backHideTimer?.cancel();
    _playNode.dispose();
    _seekNode.dispose();
    _barPlayNode.dispose();
    _backNode.dispose();
    super.dispose();
  }

  /// 焦点交给页面主控件：经典版是进度条，动态效果版是底部悬浮条的播放钮。
  void _focusMain() {
    if (!mounted) return;
    if (widget.effects && isDynamicStageEffect(_effect)) {
      if (_barPlayNode.canRequestFocus) _barPlayNode.requestFocus();
    } else {
      _seekNode.requestFocus();
    }
  }

  // ---- 左上角返回键 ----

  /// 鼠标停住后返回键自动隐去的时间。
  static const _backAutoHide = Duration(seconds: 3);

  bool get _backRecent {
    final t = InputMode.pointerMovedAt;
    if (t == null) return false;
    final k = InputMode.lastKeyAt;
    // 键盘按过之后鼠标就算之前动过也不算「刚移动」。
    if (k != null && k.isAfter(t)) return false;
    return DateTime.now().difference(t) < _backAutoHide;
  }

  /// 返回键当前是否可见：被选中（按上键叫出来）、鼠标悬停、刚移动过鼠标。
  bool get _backVisible => _backForced || _backHover || (_backPointerMode && _backRecent);

  void _onMouseMove() {
    if (!mounted) return;
    // 这次移动发生在最近一次按键之后才算鼠标模式。
    final t = InputMode.pointerMovedAt;
    final k = InputMode.lastKeyAt;
    if (_backPointerMode && t != null && k != null && k.isAfter(t)) return;
    if (!_backPointerMode) _backPointerMode = true;
    _backHideTimer?.cancel();
    _backHideTimer = Timer(_backAutoHide, () {
      if (mounted && !_backHover && !_backForced) setState(() {});
    });
    setState(() {});
  }

  void _onKeyActivity() {
    if (!mounted) return;
    _backHideTimer?.cancel();
    if (_backPointerMode) setState(() => _backPointerMode = false);
  }

  /// 把返回键叫出来并把焦点交给它（收藏按钮上按上键）。焦点离开返回键后
  /// 自动撤销「强制显示」。
  void _focusBack() {
    if (!mounted) return;
    setState(() => _backForced = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _backNode.requestFocus();
    });
  }

  void _unforceBack() {
    if (!_backForced) return;
    _backForced = false;
    if (mounted) setState(() {});
  }

  void _leaveBack() {
    _unforceBack();
    if (_source.track != null) _focusMain();
  }

  void _back() {
    if (_backNode.hasFocus || _backForced) {
      _unforceBack();
      // 焦点交还页面（进度条/悬浮条）而不是停在返回键上——返回键马上就要随页面退场。
      if (_source.track != null) _focusMain();
    }
    UiSounds.play(UiSound.back);
    final focus = FocusManager.instance.primaryFocus?.context;
    final ctx = focus != null && focus.mounted ? focus : context;
    Actions.maybeInvoke(ctx, const BackIntent());
  }

  Widget _backButton() {
    final visible = _backVisible;
    return Positioned(
      left: 28,
      top: 28,
      child: IgnorePointer(
        ignoring: !visible,
        child: AnimatedOpacity(
          opacity: visible ? 1 : 0,
          duration: Zm.fast,
          child: Focus(
            focusNode: _backNode,
            onFocusChange: (f) {
              if (f) {
                _backHideTimer?.cancel();
                if (!_backForced && mounted) setState(() => _backForced = true);
              } else {
                _unforceBack();
              }
            },
            onKeyEvent: (node, event) {
              if (event is! KeyDownEvent) return KeyEventResult.ignored;
              final k = event.logicalKey;
              if (k == LogicalKeyboardKey.enter ||
                  k == LogicalKeyboardKey.numpadEnter ||
                  k == LogicalKeyboardKey.select ||
                  k == LogicalKeyboardKey.gameButtonA ||
                  k == LogicalKeyboardKey.space) {
                _back();
                return KeyEventResult.handled;
              }
              if (k == LogicalKeyboardKey.arrowDown || k == LogicalKeyboardKey.arrowLeft || k == LogicalKeyboardKey.arrowRight) {
                _leaveBack();
                return KeyEventResult.handled;
              }
              return KeyEventResult.ignored;
            },
            child: MouseRegion(
              cursor: SystemMouseCursors.click,
              onEnter: (_) {
                _backHideTimer?.cancel();
                setState(() => _backHover = true);
              },
              onExit: (_) {
                if (!mounted) return;
                setState(() => _backHover = false);
                _backHideTimer?.cancel();
                _backHideTimer = Timer(_backAutoHide, () {
                  if (mounted && !_backHover && !_backForced) setState(() {});
                });
              },
              child: GestureDetector(
                onTap: _back,
                child: AnimatedContainer(
                  duration: Zm.fast,
                  width: 60,
                  height: 60,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: _backHover || _backForced ? Colors.white : Zc.background.withValues(alpha: 0.7),
                    border: Border.all(color: Colors.white.withValues(alpha: _backForced ? 1 : 0.4), width: _backForced ? 3 : 2),
                    boxShadow: _backForced
                        ? [BoxShadow(color: Colors.white.withValues(alpha: 0.45), blurRadius: 18)]
                        : null,
                  ),
                  child: Icon(Icons.arrow_back_rounded,
                      size: 32, color: _backHover || _backForced ? Zc.background : Colors.white),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  int _lastBuildMs = -1;
  String _lastSig = '';

  /// 数据源通知：进度每秒变化、换歌、收藏、暂停、歌词到达时重建页面；
  /// 其余进度帧只让歌词组件自己跟着进度时钟走（见 [_LyricsView] / MusicFlowLyrics）。
  void _onSource() {
    if (!mounted) return;
    final track = _source.track;
    final id = track?.id ?? '';
    final ms = _source.position.inMilliseconds;
    final sig = '$id|${track?.title ?? ''}|${track?.artist ?? ''}|${track?.coverUrl ?? ''}'
        '|${_source.favorite}|${_source.paused}|${_source.lyrics.length}|'
        '${_source.plainLyrics.length}|${_source.lyricsLoading}';
    final tick = ms ~/ 1000 != _lastBuildMs ~/ 1000 || sig != _lastSig || _lastBuildMs < 0;
    if (!tick) return;
    _lastBuildMs = ms;
    _lastSig = sig;
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final track = _source.track;
    if (track == null) {
      // 队列被视频起播停掉、已放完，或投屏会话结束：不给空页面。
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && Navigator.of(context).canPop()) Navigator.of(context).pop();
      });
      return const Scaffold(backgroundColor: Zc.background, body: SizedBox.expand());
    }
    final cover = track.coverUrl;
    final coverHeaders = track.coverHeaders;
    final title = track.title.trim().isEmpty ? l10n.dlnaCastUntitled : track.title;
    final artist = track.artist.trim().isEmpty ? track.album.trim() : track.artist.trim();
    final effects = widget.effects;
    final dynamic = effects && isDynamicStageEffect(_effect);

    // 参考版式（经典）：左列方封面 + 曲名/歌手 + 进度(FLAC 徽章) + 控制行；右列
    // 歌词；背景是封面模糊延伸 + 深色 scrim（HeroAmbience）。探索版选中「经典」
    // 时也是这套，只是左侧让出效果列表的位置。
    // 动态背景效果：不显示经典版式，改为全屏粒子舞台（MusicEffectStage，移植
    // Mineradio 的专辑封面/星河/滚筒/星球/唱片预设）+ 独立的流光歌词
    // （MusicFlowLyrics）+ 底部与经典首页同款的悬浮控制条（MusicNowPlayingBar）。
    //
    // 两列整体水平居中（`Center` + `IntrinsicWidth` 包住固定宽度的左列和
    // 定宽歌词列），歌词文字内部仍左对齐——一味居中会让长句两端参差。
    // 探索版左侧留出效果列表的位置（越过 190 宽的切换器，不与其重叠）。
    return Scaffold(
      backgroundColor: Zc.background,
      body: Stack(fit: StackFit.expand, children: [
        if (dynamic)
          MusicEffectStage(coverUrl: cover, headers: coverHeaders, effect: _effect)
        else if (cover.isNotEmpty)
          HeroAmbience(url: Uri.parse(cover), headers: coverHeaders),
        if (dynamic)
          Positioned.fill(
            child: IgnorePointer(
              child: _source.lyrics.isEmpty && _source.plainLyrics.trim().isNotEmpty
                  ? _PlainLyrics(text: _source.plainLyrics)
                  : MusicFlowLyrics(
                      lines: _source.lyrics,
                      source: _source,
                      placeholder: _source.lyricsLoading ? '' : (_source.lyricsError ?? l10n.lyricsMissing),
                    ),
            ),
          )
        else
          LayoutBuilder(builder: (context, box) {
          final leftInset = effects ? 196.0 : 72.0;
          const rightInset = 72.0;
          final innerW = math.max(0.0, box.maxWidth - leftInset - rightInset);
          // 封面列宽跟随窗口高度（方图 + 文字 + 进度 + 控制行 ≈ 高 1.35 倍），
          // 但不超过窗口宽度的一半减去间距，避免窄窗口把歌词挤没。
          final available = box.maxHeight - 62; // 上下 padding 32 + 30
          final maxByWidth = (innerW - 64) * 0.5;
          final columnW = math.min(available / 1.42, maxByWidth).clamp(320.0, 620.0);
          final lyricsW = math.min(620.0, math.max(360.0, innerW - columnW - 64));
          return Padding(
            padding: EdgeInsets.fromLTRB(leftInset, 32, rightInset, 30),
            child: Center(
              child: Row(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                SizedBox(
                  width: columnW,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: [
                      // 封面必须是正方形（音乐封面是 1:1 的），用 AspectRatio 锁死。
                      // 整列贴底排列：封面 → 歌名 → 进度 → 控制行之间不留弹性空白，
                      // 多出来的高度全部落在封面之上（`Spacer` 换成贴底对齐），
                      // 这样封面下沿始终贴着歌名，跟参考版式一致。
                      AspectRatio(
                        aspectRatio: 1,
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(26),
                          child: cover.isEmpty
                              ? ColoredBox(
                                  color: Zc.surfaceHigh,
                                  child: Icon(Icons.music_note_rounded, size: 140, color: Zc.textMuted))
                              : NetImage(url: Uri.parse(cover), headers: coverHeaders),
                        ),
                      ),
                      const SizedBox(height: 22),
                      Row(crossAxisAlignment: CrossAxisAlignment.center, children: [
                        Expanded(
                          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                            Text(title,
                                style: Zt.title.copyWith(fontSize: 34), maxLines: 1, overflow: TextOverflow.ellipsis),
                            const SizedBox(height: 6),
                            Text(artist,
                                style: Zt.body.copyWith(color: Zc.textMuted),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis),
                          ]),
                        ),
                        if (_source.canFavorite)
                          _roundButton(
                            icon: _source.favorite ? Icons.favorite_rounded : Icons.favorite_border_rounded,
                            color: _source.favorite ? const Color(0xFFFF5A76) : Colors.white.withValues(alpha: 0.85),
                            onSelect: _source.toggleFavorite,
                            // 收藏在右上角，再往上就是左上角那个平时藏着的返回键：
                            // 按上键把返回键叫出来并把焦点交给它。
                            onKey: (event) {
                              if (event is KeyDownEvent && event.logicalKey == LogicalKeyboardKey.arrowUp) {
                                _focusBack();
                                return KeyEventResult.handled;
                              }
                              return KeyEventResult.ignored;
                            },
                          ),
                      ]),
                      const SizedBox(height: 20),
                      _seekRow(),
                      const SizedBox(height: 8),
                      if (track.codec.isNotEmpty)
                        Align(
                          alignment: Alignment.topCenter,
                          child: Container(
                            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                            decoration: BoxDecoration(
                              color: Colors.white.withValues(alpha: 0.14),
                              borderRadius: BorderRadius.circular(8),
                              border: Border.all(color: Colors.white.withValues(alpha: 0.2), width: 1),
                            ),
                            child: Text(track.codec.toUpperCase(),
                                style: Zt.caption.copyWith(fontSize: 15, color: Colors.white70, letterSpacing: 1.2)),
                          ),
                        ),
                      const SizedBox(height: 10),
                      _controls(l10n),
                    ],
                  ),
                ),
                const SizedBox(width: 64),
                SizedBox(width: lyricsW, child: _lyrics(l10n)),
              ]),
            ),
          );
        }),
        // 动态效果模式：底部悬浮控制条（与经典首页同一个 MusicNowPlayingBar）。
        if (dynamic)
          Positioned(
            left: 0,
            right: 0,
            bottom: 18,
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: _barMaxW),
                child: ValueListenableBuilder<Duration>(
                  valueListenable: _source.progressListenable,
                  builder: (context, _, _) {
                    return MusicNowPlayingBar(
                      source: _source,
                      onSelect: () => _selectEffect(MusicStageEffect.classic),
                      onQueue: _source.canQueue
                          ? () => showMusicQueueSheet(context, MusicPlayer.instance)
                          : null,
                      playFocusNode: _barPlayNode,
                    );
                  },
                ),
              ),
            ),
          ),
        // 左侧动效切换列表（仅探索版；贴左缘、垂直居中）。
        if (effects)
          Positioned(
            left: 0,
            top: 0,
            bottom: 0,
            child: Center(
              child: MusicEffectSwitcher(
                effects: MusicStageEffect.values,
                selected: _effect,
                onSelect: _selectEffect,
              ),
            ),
          ),
        _backButton(),
      ]),
    );
  }

  static const _barMaxW = 1180.0;

  void _selectEffect(MusicStageEffect effect) {
    if (effect == _effect || !mounted) return;
    final wasDynamic = widget.effects && isDynamicStageEffect(_effect);
    // 记住探索版播放页上次用的效果，下次进来默认沿用。
    if (widget.effects) {
      final services = AppServicesScope.maybeRead(context);
      if (services != null && services.settings.musicStageEffect != effect.name) {
        unawaited(services.updateSettings(services.settings.copyWith(musicStageEffect: effect.name)));
      }
    }
    setState(() => _effect = effect);
    final nowDynamic = widget.effects && isDynamicStageEffect(effect);
    if (wasDynamic == nowDynamic) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _source.track == null) return;
      // 视图切换卸载了原来聚焦的控件（进度条 / 悬浮条）时，焦点会掉回路由
      // FocusScope，遥控器确认键就落空了：这时收回给新视图的主控件。
      // 焦点还在左侧效果列表上时不抢——点完/按完 ↑↓ 要能接着切换。
      final focus = FocusManager.instance.primaryFocus;
      final lost = focus == null || focus is FocusScopeNode || focus.context == null || !focus.context!.mounted;
      if (lost) _focusMain();
    });
  }

  // ---- 歌词 ---------------------------------------------------------------

  Widget _lyrics(L10n l10n) {
    final plain = _source.plainLyrics.trim();
    if (_source.lyrics.isEmpty) {
      if (_source.lyricsLoading) {
        return const Center(child: CircularProgressIndicator(strokeWidth: 3));
      }
      if (plain.isNotEmpty) return _PlainLyrics(text: plain);
      return Center(
        child: Text(_source.lyricsError ?? l10n.lyricsMissing, style: Zt.body.copyWith(color: Zc.textMuted)),
      );
    }
    // 拖动进度条时用临时位置预览高亮行；松手回到进度时钟。
    return _LyricsView(
      key: ObjectKey(_source.lyrics),
      lines: _source.lyrics,
      progress: _source.progressListenable,
      onSeek: _source.seekTo,
      position: _scrubbing,
    );
  }

  // ---- 进度与控制 -----------------------------------------------------------

  /// 圆形玻璃按钮（收藏/重播/静音这类次级动作）。
  Widget _roundButton({
    required IconData icon,
    Color? color,
    required VoidCallback onSelect,
    KeyEventResult Function(KeyEvent event)? onKey,
  }) {
    return TvFocusable(
      onSelect: onSelect,
      onKey: onKey,
      builder: (context, focused) => AnimatedContainer(
        duration: Zm.fast,
        width: 56,
        height: 56,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: focused ? Colors.white.withValues(alpha: 0.18) : Colors.white.withValues(alpha: 0.06),
          border: Border.all(color: Colors.white.withValues(alpha: focused ? 0.5 : 0.16), width: 1.2),
        ),
        child: Icon(icon, size: 26, color: color ?? (focused ? Colors.white : Colors.white70)),
      ),
    );
  }

  /// 进度行：0:48 ——— 4:24，Left/Right 在进度条上逐秒。
  Widget _seekRow() {
    final duration = _source.duration;
    final raw = _scrubbing ?? _source.position;
    final position = raw < Duration.zero
        ? Duration.zero
        : raw > duration
            ? duration
            : raw;
    return Row(children: [
      Text(_clock(position), style: Zt.caption.copyWith(fontSize: 18, color: Colors.white70)),
      const SizedBox(width: 14),
      Expanded(
        child: _SeekBar(
          focusNode: _seekNode,
          position: position,
          duration: duration,
          onToggle: _source.togglePlay,
          onScrub: (d) {
            _scrubbing = d;
            if (mounted) setState(() {});
          },
          onScrubEnd: (d) {
            _scrubbing = null;
            _source.seekTo(d);
            if (mounted) setState(() {});
          },
        ),
      ),
      const SizedBox(width: 14),
      Text(_clock(duration), style: Zt.caption.copyWith(fontSize: 18, color: Colors.white70)),
    ]);
  }

  /// 底部控制行：重播 / 上一首 / 播放暂停（大圆钮）/ 下一首 / 音量。
  /// 投屏音频没有的能力（来回切歌、调音量等）整颗不渲染，焦点也不会落空。
  Widget _controls(L10n l10n) {
    final children = <Widget>[];
    void gap() {
      if (children.isNotEmpty) children.add(const SizedBox(width: 26));
    }

    if (_source.canRestart) {
      gap();
      children.add(_roundButton(icon: Icons.replay_rounded, onSelect: _source.restart));
    }
    if (_source.hasPrev) {
      gap();
      children.add(_roundButton(icon: Icons.skip_previous_rounded, onSelect: _source.previous));
    }
    gap();
    // 主按钮只在静止底上略亮一档；选中/聚焦态和旁边的小圆钮同一套玻璃样式
    // （半透明白 + 细亮边），不做实心白圆——那和其余按钮的反馈不一致。
    // 选中态之前太亮（底 0.24 + 光晕 0.22），压在模糊封面上像一盏灯；收到和
    // 小圆钮同级（底 0.16 / 边 0.42 / 光晕 0.10），图标也不再用纯白。
    children.add(TvFocusable(
      focusNode: _playNode,
      onSelect: _source.togglePlay,
      builder: (context, focused) => AnimatedContainer(
        duration: Zm.fast,
        width: 104,
        height: 104,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: Colors.white.withValues(alpha: focused ? 0.16 : 0.10),
          border: Border.all(color: Colors.white.withValues(alpha: focused ? 0.42 : 0.16), width: 1.2),
          boxShadow: focused
              ? [BoxShadow(color: Colors.white.withValues(alpha: 0.10), blurRadius: 20, offset: const Offset(0, 4))]
              : const [BoxShadow(color: Color(0x33000000), blurRadius: 20, offset: Offset(0, 8))],
        ),
        child: Icon(
          _source.failed
              ? Icons.refresh_rounded
              : _source.paused
              ? Icons.play_arrow_rounded
              : Icons.pause_rounded,
          size: 56,
          color: focused ? Colors.white.withValues(alpha: 0.92) : Colors.white70,
        ),
      ),
    ));
    if (_source.hasNext) {
      gap();
      children.add(_roundButton(icon: Icons.skip_next_rounded, onSelect: _source.next));
    }
    if (_source.canVolume) {
      gap();
      // 音量：点一下弹出/收起横向滑块，展开时 ←/→（含按住）调音量（见
      // VolumeControl）。弹层贴着钮的正上方，不往下弹——控制行已经贴底，
      // 往下会被窗口底边裁掉。
      children.add(VolumeControl(source: _source));
    }
    return Row(mainAxisAlignment: MainAxisAlignment.center, children: children);
  }

  static String _clock(Duration d) {
    final m = d.inMinutes;
    final s = d.inSeconds % 60;
    return '$m:${s.toString().padLeft(2, '0')}';
  }
}

/// 无时间轴的纯文本歌词（手机内嵌的 mLrc 或 DLNA 元数据匹配到的歌词没有
/// 时间戳时）：整段居中、可滚动，不假装能跟唱。
class _PlainLyrics extends StatelessWidget {
  const _PlainLyrics({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, box) => ScrollConfiguration(
        behavior: ScrollConfiguration.of(context).copyWith(scrollbars: false),
        child: SingleChildScrollView(
          padding: EdgeInsets.symmetric(vertical: box.maxHeight * 0.28, horizontal: 24),
          child: Center(
            child: Text(
              text,
              textAlign: TextAlign.center,
              style: Zt.body.copyWith(
                fontSize: 26,
                height: 1.7,
                color: Colors.white.withValues(alpha: 0.86),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 歌词视图：当前行放大提亮并自动滚到中央，滚轮/拖动可自由翻看。
class _LyricsView extends StatefulWidget {
  const _LyricsView({
    super.key,
    required this.lines,
    required this.progress,
    required this.onSeek,
    this.position,
  });

  final List<LrcLine> lines;

  /// 播放进度时钟；为空时听它。
  final ValueListenable<Duration> progress;

  /// 点歌词行跳到该行时间。
  final ValueChanged<Duration> onSeek;

  /// 拖动进度条时的临时位置；为空时听 [progress]。
  final Duration? position;

  @override
  State<_LyricsView> createState() => _LyricsViewState();
}

class _LyricsViewState extends State<_LyricsView> {
  final _controller = ScrollController();
  int _lastTarget = -1;

  /// 当前高亮行。用进度时钟（或拖动位置）算出来，**不靠父页面 rebuild**：
  /// `_LyricsView` 的 widget 只有父 State 重建才更新，而页面平时只在别的
  /// 状态变了（收藏、暂停、起播）才 setState，播放途中 position 一直走、
  /// 父页面却没动，所以 `widget.current` 永远停在起播那一句——歌词不动、
  /// 也不换行。这里自己听进度，换行时再通知父级重算并滚动。
  late int _current;
  Duration _lastPos = Duration.zero;

  /// 用户用滚轮翻过歌词之后置位；下一次换行时清掉并重新拉回当前行。
  bool _userScrolled = false;

  /// 歌词区域没有滚动条：跟唱自动滚动时系统滚动条会跟着闪一下，用户滚轮滚
  /// 也一样。需求是「始终隐藏」，所以把系统滚动条整个关掉，也不自己画。

  /// 高亮行/普通行各自的固定行高。高亮行字号更大（30 vs 24），给 68 才
  /// 装得下；行高不固定，滚到正中的偏移要按「之前各行实际高度之和」算，
  /// 不能用 index * 常量（那样每次换行都会滚偏半行）。
  static const _onLineH = 68.0;
  static const _offLineH = 60.0;

  double _lineH(int i) => i == _current ? _onLineH : _offLineH;

  /// 列表上下 padding 至少半屏：首行/末行成为高亮时也能滚到正中。
  double _padFor(double viewport) => (viewport / 2 - _offLineH / 2).clamp(0.0, double.infinity);

  /// 第 [index] 行在列表里的竖直中心（相对列表内容顶部，不含 padding）。
  /// 高亮行用 [_onLineH] 算：滚到正中时它已经是高亮状态，按旧行高算会停在
  /// 偏半行的地方。
  double _centerOf(int index) => index * _offLineH + _onLineH / 2;

  int _idxAt(Duration pos) {
    final i = lrcIndexAt(widget.lines, pos);
    return i < 0 ? 0 : i;
  }

  @override
  void initState() {
    super.initState();
    _lastPos = widget.position ?? widget.progress.value;
    _current = _idxAt(_lastPos);
    widget.progress.addListener(_onProgress);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _follow(_current, animate: false);
    });
  }

  void _onProgress() {
    final pos = widget.position ?? widget.progress.value;
    _applyPosition(pos);
  }

  void _applyPosition(Duration pos) {
    if (pos == _lastPos) return;
    _lastPos = pos;
    final next = _idxAt(pos);
    if (next == _current) return;
    _setCurrent(next);
  }

  /// 高亮行变了：换行后重新拉回当前行（用户滚轮翻过也拉回来）。
  void _setCurrent(int next) {
    if (!mounted) return;
    _current = next;
    _lastTarget = -1;
    _userScrolled = false;
    setState(() {});
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _follow(next);
    });
  }

  @override
  void didUpdateWidget(_LyricsView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.progress != widget.progress) {
      oldWidget.progress.removeListener(_onProgress);
      widget.progress.addListener(_onProgress);
    }
    // 拖动进度条时 widget.position 变了：先跟到那里；松手后回到进度时钟。
    final explicit = widget.position;
    if (explicit != null) {
      _applyPosition(explicit);
    } else if (widget.position == null && oldWidget.position != null) {
      _applyPosition(widget.progress.value);
    }
  }

  @override
  void dispose() {
    widget.progress.removeListener(_onProgress);
    _controller.dispose();
    super.dispose();
  }

  /// 高亮行永远在视口垂直正中：目标滚动量 = 该行中心到视口中心的距离。
  /// 首尾行也一样——列表上下各留半屏的 padding，所以 clamp 不会在首行或
  /// 末行把当前行推到边缘去。
  ///
  /// 同一句期间不重复滚动（用户滚轮可以自由翻看）；下一次换行时重新拉回。
  void _follow(int index, {bool animate = true}) {
    if (!_controller.hasClients) return;
    // 上一次 animateTo 还在半路（歌词句很短时下一句已经来了）：直接跳到
    // 新目标，别让两次动画叠着抢滚动位置。
    if (_controller.position.isScrollingNotifier.value) animate = false;
    if (index == _lastTarget && !_userScrolled) return;
    _userScrolled = false;
    _lastTarget = index;
    final pos = _controller.position;
    final target = (_padFor(pos.viewportDimension) + _centerOf(index) - pos.viewportDimension / 2)
        .clamp(pos.minScrollExtent, pos.maxScrollExtent);
    if (animate) {
      // 换行时平滑往上滑一行；比 Zm.slow 短一点，跟歌词节奏更贴。
      _controller.animateTo(target, duration: const Duration(milliseconds: 360), curve: Zm.curve);
    } else {
      _controller.jumpTo(target);
    }
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(builder: (context, box) {
      final pad = _padFor(box.maxHeight);
      return Listener(
        onPointerSignal: (e) {
          if (e is! PointerScrollEvent) return;
          if (!_controller.hasClients) return;
          _userScrolled = true;
          final target =
              (_controller.offset + e.scrollDelta.dy).clamp(0.0, _controller.position.maxScrollExtent);
          _controller.jumpTo(target);
        },
        child: ScrollConfiguration(
          // 关掉桌面端「滚动就闪一下」的默认滚动条：歌词区始终不显示滚动条。
          behavior: ScrollConfiguration.of(context).copyWith(scrollbars: false),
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
              physics: const ClampingScrollPhysics(),
              padding: EdgeInsets.symmetric(vertical: pad, horizontal: 24),
              itemCount: widget.lines.length,
              itemBuilder: (context, i) {
                final on = i == _current;
                return GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => widget.onSeek(widget.lines[i].time),
                  child: SizedBox(
                    height: _lineH(i),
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
                  ),
                );
              },
            ),
          ),
        ),
      );
    });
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
    this.focusNode,
    required this.onToggle,
  });

  final Duration position;
  final Duration duration;
  final ValueChanged<Duration> onScrub;
  final ValueChanged<Duration> onScrubEnd;

  /// 父页面持有焦点（进页面默认聚焦在进度条上）。
  final FocusNode? focusNode;

  /// OK / Enter / 空格 = 播放/暂停（数据源的 togglePlay）。
  final VoidCallback onToggle;

  @override
  State<_SeekBar> createState() => _SeekBarState();
}

class _SeekBarState extends State<_SeekBar> {
  FocusNode? _ownNode;
  FocusNode get _node => widget.focusNode ?? (_ownNode ??= FocusNode(debugLabel: 'fnmusic-seek'));
  Duration? _pending;

  @override
  void dispose() {
    _ownNode?.dispose();
    super.dispose();
  }

  double get _fraction => widget.duration <= Duration.zero
      ? 0.0
      : (widget.position.inMilliseconds / widget.duration.inMilliseconds).clamp(0.0, 1.0);

  KeyEventResult _onKey(KeyEvent event) {
    final key = event.logicalKey;
    // Enter / 空格 = 播放/暂停（TvFocusable 默认的 OK 激活会调 onSelect，
    // 但这里 onSelect 为空——进度条单击是跳转不是开关；显式接给父页面）。
    if (key == LogicalKeyboardKey.enter ||
        key == LogicalKeyboardKey.numpadEnter ||
        key == LogicalKeyboardKey.select ||
        key == LogicalKeyboardKey.gameButtonA ||
        key == LogicalKeyboardKey.space) {
      if (event is KeyDownEvent) widget.onToggle();
      return KeyEventResult.handled;
    }
    if (event is KeyUpEvent) return KeyEventResult.ignored;
    final dir = switch (key) {
      LogicalKeyboardKey.arrowLeft => -1,
      LogicalKeyboardKey.arrowRight => 1,
      _ => 0,
    };
    if (dir == 0) return KeyEventResult.ignored;
    final total = widget.duration.inMilliseconds;
    if (total <= 0) return KeyEventResult.handled;
    // 基准位置用上一次的目标（_pending），不用 widget.position：键盘连按
    // 两次之间父页面还没重建，widget.position 还是旧值，第二次会从原处再
    // 算一次 1 秒，永远走不动。
    final base = (_pending ?? widget.position).inMilliseconds;
    final next = Duration(milliseconds: (base + dir * 1000).clamp(0, total));
    _pending = next;
    // 先 onScrub（预览位置/歌词跟过去），再立刻 onScrubEnd 让内核真正跳过去：
    // 之前只 onScrub、不 onScrubEnd，进度条动了但播放器没 seek，暂停/播放
    // 后还是从老位置接着唱——和鼠标点进度条（走的 onScrubEnd）不一致。
    widget.onScrub(next);
    widget.onScrubEnd(next);
    _pending = null;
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
