/// 投屏时的全屏画面。
///
/// 只管画：黑底 + 播放器的纹理 + 左上角一张「谁在投、投的什么」的卡片 + 底部
/// 进度。控制点在手机上操作，这台设备上唯一要能做的就是「看懂发生了什么、
/// 并且能按返回键退出投屏」。
library;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../../ui/core/tv_scale.dart';
import '../../ui/theme/tokens.dart';
import '../trailer/trailer_player.dart';
import 'cast_player.dart';

class DlnaCastPage extends StatefulWidget {
  const DlnaCastPage({super.key, required this.cast, required this.sourceName, required this.onExit});

  final DlnaCast cast;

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

  @override
  void initState() {
    super.initState();
    _state = widget.cast.playerState;
    _state?.addListener(_onTick);
    WidgetsBinding.instance.addPostFrameCallback((_) => _onTick());
  }

  @override
  void dispose() {
    _state?.removeListener(_onTick);
    super.dispose();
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
    } else {
      setState(() {});
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final s = _state?.value ?? const TrailerState();
    final title = widget.cast.now.value?.title ?? widget.cast.uri?.pathSegments.last ?? '';
    return TvScale(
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
              if (s.textureId == null)
                Center(
                  child: Text(
                    s.failed ? l10n.dlnaCastFailed : l10n.dlnaCastLoading,
                    style: Zt.body,
                  ),
                ),
              Positioned(left: 40, top: 40, child: _Card(title: title, source: widget.sourceName, state: s)),
              Positioned(left: 40, right: 40, bottom: 36, child: _Bar(state: s, hint: l10n.dlnaCastBackHint)),
            ],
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
