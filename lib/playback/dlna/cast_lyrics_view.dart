/// 投屏页中央的歌词层。
///
/// 时间轴型 LRC 显示「上一句 / 当前句 / 下一句」：当前句放大高亮，前后句缩小
/// 变暗；当前句变化时淡入淡出。没有时间轴的纯文本歌词整段居中显示。
library;

import 'package:flutter/material.dart';

import '../../ui/pages/fn_music/lrc.dart';
import 'cast_lyrics.dart';

class CastLyricsView extends StatelessWidget {
  const CastLyricsView({super.key, required this.lyrics, required this.position});

  final CastLyrics lyrics;
  final Duration position;

  @override
  Widget build(BuildContext context) {
    final timed = [
      for (final l in lyrics.lines)
        if (l.text.trim().isNotEmpty) l,
    ];
    if (timed.isEmpty) {
      final plain = lyrics.plain.trim();
      if (plain.isEmpty) return const SizedBox.shrink();
      return LayoutBuilder(
        builder: (context, box) {
          final width = box.maxWidth.isFinite ? box.maxWidth : 1280.0;
          return Center(
            child: Padding(
              padding: EdgeInsets.symmetric(horizontal: width * 0.08, vertical: 96),
              child: Text(
                plain,
                textAlign: TextAlign.center,
                maxLines: 24,
                overflow: TextOverflow.fade,
                style: TextStyle(
                  fontSize: (width * 0.02).clamp(18.0, 28.0),
                  height: 1.6,
                  color: Colors.white.withValues(alpha: 0.78),
                  shadows: const [Shadow(blurRadius: 12, color: Colors.black87)],
                ),
              ),
            ),
          );
        },
      );
    }

    final idx = lrcIndexAt(timed, position);
    final active = idx < 0 ? 0 : idx;
    return LayoutBuilder(
      builder: (context, box) {
        final width = box.maxWidth.isFinite ? box.maxWidth : 1280.0;
        final activeSize = (width * 0.032).clamp(24.0, 46.0);
        final dimSize = (activeSize * 0.62).clamp(16.0, 28.0);

        Widget dimLine(String text, double alpha) => Text(
              text,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: dimSize,
                fontWeight: FontWeight.w500,
                height: 1.35,
                color: Colors.white.withValues(alpha: alpha),
                shadows: const [Shadow(blurRadius: 10, color: Colors.black87)],
              ),
            );

        final prev = idx > 0 ? timed[idx - 1].text : null;
        final next = idx + 1 < timed.length ? timed[idx + 1].text : null;
        final next2 = idx + 2 < timed.length ? timed[idx + 2].text : null;
        final current = timed[active];

        return Center(
          child: Padding(
            padding: EdgeInsets.symmetric(horizontal: width * 0.08, vertical: 96),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (prev != null) ...[
                  dimLine(prev, 0.34),
                  const SizedBox(height: 18),
                ],
                AnimatedSwitcher(
                  duration: const Duration(milliseconds: 260),
                  switchInCurve: Curves.easeOut,
                  switchOutCurve: Curves.easeIn,
                  child: Text(
                    current.text,
                    key: ValueKey('cast-lyric-${current.time.inMilliseconds}'),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: activeSize,
                      fontWeight: FontWeight.w700,
                      height: 1.3,
                      color: const Color(0xFFF6F1E8),
                      shadows: const [
                        Shadow(blurRadius: 18, color: Colors.black87),
                      ],
                    ),
                  ),
                ),
                if (next != null) ...[
                  const SizedBox(height: 18),
                  dimLine(next, 0.42),
                ],
                if (next != null && next2 != null) ...[
                  const SizedBox(height: 10),
                  dimLine(next2, 0.22),
                ],
              ],
            ),
          ),
        );
      },
    );
  }
}
