/// 投屏音频的歌词匹配（方案 2：DLNA 元数据 → 飞牛曲库搜索 → 现有歌词接口）。
///
/// 投屏进来的是裸 URL，没有曲目 ID；能拿到的只有 DIDL-Lite 里的标题 / 歌手 /
/// 专辑 / 时长。这里按「歌名 + 歌手 + 专辑 + 时长」在飞牛曲库里搜一遍，挑最像
/// 的一首，再用它的 trackGUID 去取 LRC。找不到、接口出错都返回 null，不抛给
/// 调用方——投屏本身不能因为歌词挂掉。
library;

import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import '../../services/dlna/didl.dart';
import '../../services/fnmusic/fn_music_api.dart';
import '../../ui/pages/fn_music/lrc.dart';

@immutable
final class CastLyrics {
  const CastLyrics({
    this.lines = const [],
    this.plain = '',
    this.trackId = '',
    this.coverUrl = '',
    this.artist = '',
  });

  /// 带时间轴的 LRC 行（空行已去掉）。
  final List<LrcLine> lines;

  /// 没有时间轴的纯文本歌词。
  final String plain;

  /// 匹配到的飞牛曲目 GUID（测试/日志用）。
  final String trackId;

  /// 匹配到的飞牛曲目封面地址（1600）；没有匹配/没有封面为空。
  final String coverUrl;

  /// 匹配到的曲库歌手；用于发送端没给可靠歌手时补显示。
  final String artist;

  bool get isEmpty => lines.isEmpty && plain.trim().isEmpty;
}

/// 把手机内嵌的歌词原文（妙播 `mLrc`）转成投屏页用的歌词：带时间轴就按行
/// 同步，纯文本就整段显示；空字符串返回 null。
CastLyrics? castLyricsFromInline(String raw) {
  final text = raw.trim();
  if (text.isEmpty) return null;
  final lines = [
    for (final l in parseLrc(text))
      if (l.text.trim().isNotEmpty) l,
  ];
  if (lines.isEmpty) return CastLyrics(plain: text);
  return CastLyrics(lines: lines);
}

final class CastLyricResolver {
  const CastLyricResolver(this.api);

  final FnMusicApi? api;

  /// 先搜「歌名 歌手」，没有可接受的候选或候选都没歌词时再退到只搜歌名。
  /// 最多试少量候选，避免一次投屏打一串请求。退到纯歌名时不再用歌手参与打分：
  /// 发送端可能把歌手字段写成了歌词等脏数据，歌手对不上会把所有候选都拒掉。
  Future<CastLyrics?> resolve(DidlMeta meta) async {
    final api = this.api;
    final title = meta.title?.trim() ?? '';
    if (api == null || title.isEmpty) return null;
    final artist = meta.artist?.trim() ?? '';
    final noArtist = DidlMeta(
      title: meta.title,
      album: meta.album,
      duration: meta.duration,
      isAudio: meta.isAudio,
      artwork: meta.artwork,
    );
    final attempts = <(String, DidlMeta)>[
      if (artist.isNotEmpty) ('$title $artist', meta),
      if (artist.isEmpty || '$title $artist' != title) (title, artist.isEmpty ? meta : noArtist),
    ];
    for (final (q, m) in attempts) {
      List<FnMusicSong> songs;
      try {
        songs = (await api.search(q)).songs;
      } catch (_) {
        continue;
      }
      final ranked = rankSongs(songs, m);
      for (final song in ranked.take(3)) {
        String raw;
        try {
          raw = await api.lyric(song.id);
        } catch (_) {
          continue;
        }
        if (raw.trim().isEmpty) continue;
        final lines = [
          for (final l in parseLrc(raw))
            if (l.text.trim().isNotEmpty) l,
        ];
        final cover = api.coverUrl(song.coverId, size: 1600);
        if (lines.isEmpty) {
          return CastLyrics(plain: raw.trim(), trackId: song.id, coverUrl: cover, artist: song.artist);
        }
        return CastLyrics(lines: lines, trackId: song.id, coverUrl: cover, artist: song.artist);
      }
    }
    return null;
  }

  /// 只匹配封面：按元数据搜曲库，命中第一首有封面的候选就返回其 1600 封面
  /// 地址。妙播已经带了内嵌歌词（`mLrc`）时歌词不再查库，但仍用它补封面；
  /// 不要求候选歌有歌词，找不到/出错返回空串。
  Future<String> resolveCover(DidlMeta meta) async => (await resolveCoverMatch(meta)).coverUrl;

  /// 同 [resolveCover]，但一并带回匹配到的曲库歌手，供发送端歌手不可用时补显示。
  Future<CastLyrics> resolveCoverMatch(DidlMeta meta) async {
    final api = this.api;
    final title = meta.title?.trim() ?? '';
    if (api == null || title.isEmpty) return const CastLyrics();
    final artist = meta.artist?.trim() ?? '';
    final queries = <String>[
      if (artist.isNotEmpty) '$title $artist',
      if (artist.isEmpty || '$title $artist' != title) title,
    ];
    for (final q in queries) {
      List<FnMusicSong> songs;
      try {
        songs = (await api.search(q)).songs;
      } catch (_) {
        continue;
      }
      // 先按可信度排序取前几首；匹配不上任何候选时退回搜索结果第一首，
      // 保证「歌名 歌手」搜到歌就默认显示第一张封面（投屏页不能空封面）。
      for (final song in rankSongs(songs, meta).take(3)) {
        final cover = api.coverUrl(song.coverId, size: 1600);
        if (cover.isNotEmpty) {
          return CastLyrics(trackId: song.id, coverUrl: cover, artist: song.artist);
        }
      }
      for (final song in songs) {
        final cover = api.coverUrl(song.coverId, size: 1600);
        if (cover.isNotEmpty) {
          return CastLyrics(trackId: song.id, coverUrl: cover, artist: song.artist);
        }
      }
    }
    return const CastLyrics();
  }

  /// 按可信度从高到低排出可接受的候选；不像的候选直接丢掉。
  static List<FnMusicSong> rankSongs(List<FnMusicSong> songs, DidlMeta meta) {
    final scored = <(FnMusicSong, double)>[];
    final seen = <String>{};
    for (final song in songs) {
      if (!seen.add(song.id)) continue;
      final score = scoreSong(song, meta);
      if (score != null) scored.add((song, score));
    }
    scored.sort((a, b) => b.$2.compareTo(a.$2));
    return [for (final e in scored) e.$1];
  }

  /// 不匹配返回 null；分数 0..1，越高越可信。
  static double? scoreSong(FnMusicSong song, DidlMeta meta) {
    final mt = meta.title?.trim() ?? '';
    if (mt.isEmpty) return null;
    final titleSim = titleSimilarity(mt, song.title);
    if (titleSim < 0.78) return null;

    final ma = meta.artist?.trim() ?? '';
    var artistSim = 0.5;
    if (ma.isNotEmpty) {
      artistSim = artistSimilarity(ma, song.artist);
      if (artistSim < 0.5) return null; // 歌手完全对不上：宁可没歌词也别配错
      if (titleSim < 0.9 && artistSim < 0.7) return null;
    } else if (titleSim < 0.9) {
      return null; // 没歌手信息时，歌名必须几乎一致
    }

    final albumSim = albumSimilarity(meta.album ?? '', song.album);
    final durSim = durationSimilarity(meta.duration, song.duration);
    return titleSim * 0.64 + artistSim * 0.24 + albumSim * 0.06 + durSim * 0.06;
  }

  /// 小写、全角转半角、去掉括号里的版本标注（Live / 伴奏等）与标点空白。
  static String normalize(String input) {
    final out = StringBuffer();
    var depth = 0;
    for (var c in input.toLowerCase().runes) {
      if (c == 0xFF08 || c == 0x28 || c == 0x5B || c == 0x3010) {
        // （ ( [ 【
        depth++;
        continue;
      }
      if (c == 0xFF09 || c == 0x29 || c == 0x5D || c == 0x3011) {
        // ） ) ] 】
        if (depth > 0) depth--;
        continue;
      }
      if (depth > 0) continue;
      if (c >= 0xFF01 && c <= 0xFF5E) c -= 0xFEE0;
      final digit = c >= 0x30 && c <= 0x39;
      final lower = c >= 0x61 && c <= 0x7A;
      final latin = c >= 0xC0 && c <= 0x24F;
      final cjk = (c >= 0x4E00 && c <= 0x9FFF) ||
          (c >= 0x3400 && c <= 0x4DBF) ||
          (c >= 0x3040 && c <= 0x30FF) ||
          (c >= 0xAC00 && c <= 0xD7AF);
      if (digit || lower || latin || cjk) out.writeCharCode(c);
    }
    return out.toString();
  }

  /// 文本最长公共子序列长度（短字符串用，O(n·m)）。
  static int _lcs(String a, String b) {
    if (a.isEmpty || b.isEmpty) return 0;
    var prev = List<int>.filled(b.length + 1, 0);
    var cur = List<int>.filled(b.length + 1, 0);
    for (var i = 1; i <= a.length; i++) {
      for (var j = 1; j <= b.length; j++) {
        cur[j] = a.codeUnitAt(i - 1) == b.codeUnitAt(j - 1)
            ? prev[j - 1] + 1
            : math.max(prev[j], cur[j - 1]);
      }
      final tmp = prev;
      prev = cur;
      cur = tmp;
      cur.fillRange(0, cur.length, 0);
    }
    return prev[b.length];
  }

  /// 歌名相似度：完全相同 1；包含关系按长度比 0.82..0.98；否则 LCS 比值。
  @visibleForTesting
  static double titleSimilarity(String a, String b) {
    final na = normalize(a), nb = normalize(b);
    if (na.isEmpty || nb.isEmpty) return 0;
    if (na == nb) return 1;
    if (na.contains(nb) || nb.contains(na)) {
      final shorter = math.min(na.length, nb.length);
      final longer = math.max(na.length, nb.length);
      if (shorter >= 2 && shorter / longer >= 0.6) {
        return 0.82 + 0.16 * (shorter / longer);
      }
    }
    final lcs = _lcs(na, nb);
    return 2 * lcs / (na.length + nb.length);
  }

  static List<String> _artistTokens(String s) => {
        for (final part in s.split(RegExp(r'\s*(?:/|／|、|,|，|&|＆|\+|\bfeat\.?\b|\bft\.?\b|\bx\b)\s*',
            caseSensitive: false)))
          if (normalize(part).isNotEmpty) normalize(part),
      }.toList();

  /// 歌手相似度：有任意一位相同/互相包含就 0.65..1，完全对不上为 0。
  @visibleForTesting
  static double artistSimilarity(String a, String b) {
    final ta = _artistTokens(a), tb = _artistTokens(b);
    if (ta.isEmpty || tb.isEmpty) return 0;
    var hits = 0;
    for (final x in ta) {
      if (tb.any((y) => y == x || y.contains(x) || x.contains(y))) hits++;
    }
    if (hits == 0) return 0;
    final coverage = hits / math.max(ta.length, tb.length);
    return 0.65 + 0.35 * coverage;
  }

  static double albumSimilarity(String a, String b) {
    final na = normalize(a), nb = normalize(b);
    if (na.isEmpty || nb.isEmpty) return 0.5;
    if (na == nb || na.contains(nb) || nb.contains(na)) return 1;
    return 0.25;
  }

  static double durationSimilarity(Duration? meta, double songSeconds) {
    if (meta == null || meta <= Duration.zero || songSeconds <= 0) return 0.5;
    final diff = (meta.inMilliseconds / 1000 - songSeconds).abs();
    if (diff <= 2) return 1;
    if (diff >= 30) return 0;
    return 1 - diff / 30;
  }
}
