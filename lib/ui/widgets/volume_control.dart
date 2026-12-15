import 'dart:async';
import 'dart:ui' show ImageFilter, TileMode;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../playback/music/music_player.dart';
import '../focus/tv_focusable.dart';
import '../theme/tokens.dart';

/// 音量控制：圆钮 + 点开的竖向滑块。
///
/// 交互取两用的折中——遥控器/键盘只有「确定」和方向键：
/// - 确定键：弹出/收起滑块；
/// - 滑块展开时，确定键切换静音，上下键调音量；
/// - 鼠标：悬停即展开，直接拖滑块。
///
/// 播放页和首页悬浮条共用，尺寸靠 [size] 调，别各自再画一份。
class VolumeControl extends StatefulWidget {
  const VolumeControl({
    super.key,
    required this.player,
    this.size = 56,
    this.iconSize = 26,
    this.primary = false,
    this.enabled = true,
  });

  final MusicPlayer player;
  final double size;
  final double iconSize;

  /// 悬浮条用「玻璃圆胶囊」尺寸，播放页用实心圆钮，样式差异靠它区分。
  final bool primary;

  /// false 时置灰且不响应鼠标/焦点（首页悬浮条没歌在放时的状态）。
  final bool enabled;

  @override
  State<VolumeControl> createState() => _VolumeControlState();
}

class _VolumeControlState extends State<VolumeControl> {
  bool _open = false;
  Timer? _closeTimer;

  @override
  void dispose() {
    _closeTimer?.cancel();
    super.dispose();
  }

  void _scheduleClose() {
    _closeTimer?.cancel();
    // 悬停离开给一点缓冲，指针从钮移到滑块途中不会闪掉。
    _closeTimer = Timer(const Duration(milliseconds: 260), () {
      if (mounted) setState(() => _open = false);
    });
  }

  void _cancelClose() {
    _closeTimer?.cancel();
    _closeTimer = null;
  }

  void _toggleMute() {
    final p = widget.player;
    // 没歌在放时播放内核可能还是空的：setMuted 直接忽略，别让按钮看起来像坏了。
    if (!widget.enabled) return;
    p.setMuted(!p.muted);
  }

  void _nudge(int dir) {
    final p = widget.player;
    final next = (p.volume + dir * 0.05).clamp(0.0, 1.0);
    p.setVolume(next.toDouble());
    if (mounted) setState(() {});
  }

  KeyEventResult _onKey(KeyEvent event) {
    if (!_open || event is KeyUpEvent) return KeyEventResult.ignored;
    switch (event.logicalKey) {
      case LogicalKeyboardKey.arrowUp:
        _nudge(1);
        return KeyEventResult.handled;
      case LogicalKeyboardKey.arrowDown:
        _nudge(-1);
        return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  IconData get _icon {
    final p = widget.player;
    if (p.muted || p.volume <= 0) return Icons.volume_off_rounded;
    if (p.volume < 0.4) return Icons.volume_down_rounded;
    return Icons.volume_up_rounded;
  }

  @override
  Widget build(BuildContext context) {
    final player = widget.player;
    final s = widget.size;
    if (!widget.enabled) {
      return SizedBox(
        width: s,
        height: s,
        child: DecoratedBox(
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: Colors.white.withValues(alpha: 0.03),
            border: Border.all(color: Colors.white.withValues(alpha: 0.07), width: 1.2),
          ),
          child: Icon(_icon, size: widget.iconSize, color: Colors.white.withValues(alpha: 0.25)),
        ),
      );
    }
    return MouseRegion(
      onEnter: (_) {
        if (!widget.enabled) return;
        _cancelClose();
        if (!_open) setState(() => _open = true);
      },
      onExit: (_) => _scheduleClose(),
      child: SizedBox(
        width: s,
        height: s,
        child: Stack(
          clipBehavior: Clip.none,
          alignment: Alignment.center,
          children: [
            TvFocusable(
              onKey: _onKey,
              onSelect: () {
                // 未展开时先展开（遥控器第一下），已展开则切静音。
                if (!_open) {
                  setState(() => _open = true);
                } else {
                  _toggleMute();
                }
              },
              builder: (context, focused) => AnimatedContainer(
                duration: Zm.fast,
                width: s,
                height: s,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: focused
                      ? Colors.white.withValues(alpha: widget.primary ? 0.30 : 0.18)
                      : Colors.white.withValues(alpha: widget.primary ? 0.08 : 0.06),
                  border: Border.all(
                    color: Colors.white.withValues(alpha: focused ? 0.55 : 0.16),
                    width: 1.2,
                  ),
                ),
                child: Icon(
                  _icon,
                  size: widget.iconSize,
                  color: focused ? Colors.white : Colors.white.withValues(alpha: 0.86),
                ),
              ),
            ),
            if (_open)
              Positioned(
                bottom: s + 10,
                child: _VolumePopup(
                  volume: player.muted ? 0 : player.volume,
                  onChanged: (v) {
                    player.setVolume(v);
                    if (mounted) setState(() {});
                  },
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// 竖向音量滑块：玻璃胶囊 + 自下而上的亮条，拖动/点击都直接调。
class _VolumePopup extends StatelessWidget {
  const _VolumePopup({required this.volume, required this.onChanged});

  final double volume;
  final ValueChanged<double> onChanged;

  static const _trackH = 132.0;
  static const _trackW = 6.0;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      // 指针停在弹层上不收起（外层 onExit 会被这里覆盖住一段时间）。
      onEnter: (_) {},
      child: ClipRRect(
        borderRadius: BorderRadius.circular(999),
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18, tileMode: TileMode.clamp),
          child: Container(
            width: 52,
            padding: const EdgeInsets.symmetric(vertical: 16),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(999),
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [Colors.white.withValues(alpha: 0.18), Colors.white.withValues(alpha: 0.09)],
              ),
              border: Border.all(color: Colors.white.withValues(alpha: 0.22), width: 1.2),
              boxShadow: const [BoxShadow(color: Color(0x4D000000), blurRadius: 24, offset: Offset(0, 8))],
            ),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              Text('${(volume * 100).round()}',
                  style: Zt.caption.copyWith(fontSize: 14, color: Colors.white70)),
              const SizedBox(height: 10),
              LayoutBuilder(builder: (context, box) {
                void pick(double dy) {
                  // 顶部 = 100%，底部 = 0%。
                  final f = (1 - dy / _trackH).clamp(0.0, 1.0);
                  onChanged(f);
                }

                return GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTapDown: (d) => pick(d.localPosition.dy),
                  onVerticalDragUpdate: (d) => pick(d.localPosition.dy),
                  child: SizedBox(
                    width: 40,
                    height: _trackH,
                    child: Stack(alignment: Alignment.bottomCenter, children: [
                      Container(
                        width: _trackW,
                        height: _trackH,
                        decoration: BoxDecoration(
                          color: Colors.white.withValues(alpha: 0.18),
                          borderRadius: BorderRadius.circular(_trackW / 2),
                        ),
                      ),
                      Container(
                        width: _trackW,
                        height: _trackH * volume,
                        decoration: BoxDecoration(
                          color: Colors.white.withValues(alpha: 0.9),
                          borderRadius: BorderRadius.circular(_trackW / 2),
                        ),
                      ),
                    ]),
                  ),
                );
              }),
            ]),
          ),
        ),
      ),
    );
  }
}
