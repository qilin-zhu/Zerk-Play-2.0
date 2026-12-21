/// DIDL-Lite 元数据：控制点投屏时随 `CurrentURIMetaData` 带来的曲目信息。
///
/// DLNA 只有标题/歌手/专辑/时长这些字段，没有歌词；投屏音频是裸 URL，没有
/// 曲目 ID。这里把能拿到的信息解析干净，交给歌词匹配去飞牛曲库里找歌。
library;

import 'package:flutter/foundation.dart';

import 'xml.dart';

@immutable
final class DidlMeta {
  const DidlMeta({
    this.title,
    this.artist,
    this.album,
    this.duration,
    this.isAudio = false,
    this.artwork,
  });

  final String? title;

  /// 多个演出者用 ` / ` 连起来（DIDL 里可能每个 `<upnp:artist>` 一个）。
  final String? artist;
  final String? album;

  /// 资源声明的时长（`res@duration`），没有或为 0 时为 null。
  final Duration? duration;

  /// 控制点声明的是音频（`upnp:class` 是 audioItem 或 `protocolInfo` 是 audio/*）。
  final bool isAudio;

  /// 专辑封面地址（`upnp:albumArtURI`），可能为空或相对地址。
  final String? artwork;

  bool get isEmpty => title == null && artist == null && album == null;
}

String? _nonEmpty(String? s) {
  final t = s?.trim();
  return t == null || t.isEmpty ? null : t;
}

/// 解析 DIDL-Lite 的 XML 字符串。没有的字段留 null，不抛异常。
DidlMeta parseDidlMeta(String? metadata) {
  if (metadata == null || metadata.trim().isEmpty) return const DidlMeta();
  final title = _nonEmpty(xmlText(metadata, 'dc:title') ?? xmlText(metadata, 'title'));

  // 歌手：优先 upnp:artist（可能有多个），没有再看 dc:creator / albumArtist。
  final artists = <String>[];
  for (final tag in const ['upnp:artist', 'dc:creator', 'upnp:albumArtist']) {
    for (final t in xmlTexts(metadata, tag)) {
      if (t.isNotEmpty && !artists.contains(t)) artists.add(t);
    }
    if (artists.isNotEmpty) break;
  }
  final album = _nonEmpty(xmlText(metadata, 'upnp:album') ?? xmlText(metadata, 'album'));

  final cls = (xmlText(metadata, 'upnp:class') ?? '').toLowerCase();
  final proto = RegExp(r'''<res\b[^>]*\bprotocolInfo\s*=\s*["']([^"']+)["']''', caseSensitive: false)
          .firstMatch(metadata)
          ?.group(1)
          ?.toLowerCase() ??
      '';
  final isAudio = cls.startsWith('object.item.audioitem') || proto.contains(':audio/');

  Duration? duration;
  final durText = RegExp(r'''<res\b[^>]*\bduration\s*=\s*["']([^"']+)["']''', caseSensitive: false)
      .firstMatch(metadata)
      ?.group(1);
  if (durText != null) {
    final d = parseHms(xmlUnescape(durText));
    if (d != null && d > Duration.zero) duration = d;
  }

  final artwork = _nonEmpty(xmlText(metadata, 'upnp:albumArtURI') ?? xmlText(metadata, 'albumArtURI'));

  return DidlMeta(
    title: title,
    artist: artists.isEmpty ? null : artists.join(' / '),
    album: album,
    duration: duration,
    isAudio: isAudio,
    artwork: artwork,
  );
}

const _audioExts = {
  'mp3', 'flac', 'wav', 'm4a', 'aac', 'ogg', 'oga', 'opus', 'wma', 'ape', 'alac', 'aiff', 'aif', 'mka',
};

/// 裸地址的扩展名是不是音频（DIDL 没声明类型时兜底判断）。
bool isAudioUri(Uri uri) {
  final segs = uri.pathSegments;
  if (segs.isEmpty) return false;
  final name = segs.last.toLowerCase();
  final dot = name.lastIndexOf('.');
  if (dot < 0 || dot == name.length - 1) return false;
  return _audioExts.contains(name.substring(dot + 1));
}
