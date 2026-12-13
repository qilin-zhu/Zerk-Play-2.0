/// LRC 歌词解析。飞牛音乐 `lyric/list` 返回 LRC 原文，这里只做纯文本→时间轴。
library;

import 'package:flutter/foundation.dart';

@immutable
final class LrcLine {
  const LrcLine(this.time, this.text);

  /// 距歌曲开头的偏移。
  final Duration time;
  final String text;

  @override
  String toString() => '$time "$text"';
}

/// `[mm:ss.xx]歌词` → 行列表（按时间升序）。
///
/// - 一行可以带多个时间戳（合并式 LRC），展开成多行；
/// - `[offset:+500]` 全局偏移（毫秒，正值提前）应用后丢弃；
/// - 无有效时间戳的行（元数据标签等）丢弃；
/// - 空文本行保留：歌词页用它做段落间隔。
List<LrcLine> parseLrc(String source) {
  final stamps = RegExp(r'\[(\d{1,2}):(\d{1,2})(?:[.:](\d{1,3}))?\]');
  final offsetTag = RegExp(r'^\s*\[offset:\s*([+-]?\d+)\s*\]', caseSensitive: false);
  var offsetMs = 0;
  final out = <LrcLine>[];
  for (final raw in source.split(RegExp(r'\r?\n'))) {
    if (raw.trim().isEmpty) continue;
    final offset = offsetTag.firstMatch(raw);
    if (offset != null) {
      offsetMs = int.tryParse(offset.group(1) ?? '') ?? 0;
      continue;
    }
    final matches = stamps.allMatches(raw).toList();
    if (matches.isEmpty || matches.first.start != 0) continue;
    final text = raw.substring(matches.last.end).trim();
    for (final m in matches) {
      final minutes = int.tryParse(m.group(1) ?? '') ?? 0;
      final seconds = int.tryParse(m.group(2) ?? '') ?? 0;
      final frac = m.group(3) ?? '';
      // 两位小数是百分秒（×10 转毫秒），三位是毫秒。
      final ms = frac.isEmpty
          ? 0
          : frac.length <= 2
              ? (int.tryParse(frac.padRight(2, '0')) ?? 0) * 10
              : int.tryParse(frac.padRight(3, '0').substring(0, 3)) ?? 0;
      final time =
          Duration(minutes: minutes, seconds: seconds, milliseconds: ms) - Duration(milliseconds: offsetMs);
      out.add(LrcLine(time < Duration.zero ? Duration.zero : time, text));
    }
  }
  out.sort((a, b) => a.time.compareTo(b.time));
  return out;
}

/// 当前应该高亮的行下标：最后一个 time <= [position] 的行；全部在后面则 -1。
int lrcIndexAt(List<LrcLine> lines, Duration position) {
  var lo = 0;
  var hi = lines.length - 1;
  var best = -1;
  while (lo <= hi) {
    final mid = (lo + hi) >> 1;
    if (lines[mid].time.compareTo(position) <= 0) {
      best = mid;
      lo = mid + 1;
    } else {
      hi = mid - 1;
    }
  }
  return best;
}
