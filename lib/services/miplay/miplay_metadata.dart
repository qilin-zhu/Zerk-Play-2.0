/// 小米妙播元数据清洗：有些音乐 App 会把当前歌词行写进歌手字段
/// （锁屏/车载歌词投影），导致投屏页「歌手」显示歌词，并且每次换行都像换歌，
/// 反复触发封面/歌词匹配。这里统一识别并丢弃这种伪歌手。
library;

final RegExp _lrcTimestamp = RegExp(r'[\[<]\d{1,3}:\d{1,2}(?:[.:]\d{1,3})?[\]>]');
final RegExp _lrcMeta = RegExp(r'^\s*\[(?:ti|ar|al|by|offset|length|re|ve):', caseSensitive: false, multiLine: true);

bool _isWordRune(int r) {
  if (r >= 0x30 && r <= 0x39) return true;
  if (r >= 0x61 && r <= 0x7a) return true;
  if (r >= 0xc0 && r <= 0x24f) return true;
  if ((r >= 0x4e00 && r <= 0x9fff) ||
      (r >= 0x3400 && r <= 0x4dbf) ||
      (r >= 0x3040 && r <= 0x30ff) ||
      (r >= 0xac00 && r <= 0xd7af)) {
    return true;
  }
  return false;
}

/// 去掉 LRC 时间标签与标点空白，只留字母/数字/CJK，用于歌词与歌手比对。
String _foldLyric(String text) {
  final stripped = text.replaceAll(RegExp(r'\[[^\]]*\]|<[^>]*>'), '').toLowerCase();
  final out = StringBuffer();
  for (final r in stripped.runes) {
    if (_isWordRune(r)) out.writeCharCode(r);
  }
  return out.toString();
}

/// 文本本身是否像歌词：多行、带 LRC 时间标签/头部标签，或长到不可能是歌手名。
bool looksLikeLyrics(String text) {
  final t = text.trim();
  if (t.isEmpty) return false;
  if (t.contains('\n') || t.contains('\r')) return true;
  if (_lrcTimestamp.hasMatch(t) || _lrcMeta.hasMatch(t)) return true;
  if (t.runes.length > 80) return true;
  return false;
}

/// 歌手字段是否与手机带来的内嵌歌词某一行完全一致。
bool artistMatchesLyrics(String artist, String lyrics) {
  if (lyrics.trim().isEmpty) return false;
  final a = _foldLyric(artist);
  if (a.runes.length < 2) return false;
  for (final line in lyrics.split(RegExp(r'\r?\n'))) {
    final n = _foldLyric(line);
    if (n.isNotEmpty && n == a) return true;
  }
  return false;
}

/// 歌手字段是否被歌词占用。
bool artistIsLyrics(String artist, String lyrics) =>
    looksLikeLyrics(artist) || artistMatchesLyrics(artist, lyrics);

/// 展示与曲库匹配用的歌手：被歌词顶替时当作没有歌手，交给标题匹配兜底。
String cleanArtist(String artist, String lyrics) =>
    artistIsLyrics(artist, lyrics) ? '' : artist.trim();
