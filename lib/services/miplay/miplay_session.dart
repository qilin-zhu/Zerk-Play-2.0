/// 小米妙播接收器的当前会话与运行状态（界面只读快照）。
library;

import 'package:flutter/foundation.dart';

@immutable
final class MiplaySession {
  const MiplaySession({
    this.title = '',
    this.artist = '',
    this.album = '',
    this.artwork = '',
    this.lyrics = '',
    this.trackId = '',
    this.sourceName = '',
    this.durationMs = 0,
    this.positionMs = 0,
    this.volume = 50,
    this.playing = false,
    this.sessionActive = false,
  });

  final String title;
  final String artist;
  final String album;

  /// 封面地址（可能为空）。
  final String artwork;

  /// 手机通过 `mLrc` 内嵌的 LRC 歌词原文（可能为空）。
  final String lyrics;

  final String trackId;

  /// 发送端应用名（例如「网易云音乐」），拿不到为空。
  final String sourceName;

  final int durationMs;
  final int positionMs;
  final int volume;
  final bool playing;
  final bool sessionActive;

  bool get hasMedia => title.trim().isNotEmpty || artist.trim().isNotEmpty || album.trim().isNotEmpty;

  Duration get duration => Duration(milliseconds: durationMs < 0 ? 0 : durationMs);

  Duration get position => Duration(milliseconds: positionMs < 0 ? 0 : positionMs);

  MiplaySession copyWith({
    String? title,
    String? artist,
    String? album,
    String? artwork,
    String? lyrics,
    String? trackId,
    String? sourceName,
    int? durationMs,
    int? positionMs,
    int? volume,
    bool? playing,
    bool? sessionActive,
  }) =>
      MiplaySession(
        title: title ?? this.title,
        artist: artist ?? this.artist,
        album: album ?? this.album,
        artwork: artwork ?? this.artwork,
        lyrics: lyrics ?? this.lyrics,
        trackId: trackId ?? this.trackId,
        sourceName: sourceName ?? this.sourceName,
        durationMs: durationMs ?? this.durationMs,
        positionMs: positionMs ?? this.positionMs,
        volume: volume ?? this.volume,
        playing: playing ?? this.playing,
        sessionActive: sessionActive ?? this.sessionActive,
      );
}

@immutable
final class MiplayStatus {
  const MiplayStatus({this.running = false, this.name = '', this.address = '', this.port = 0, this.error});

  final bool running;
  final String name;
  final String address;
  final int port;

  /// 启动失败或缺少原生组件时的原因；正常运行时为 null。
  final String? error;
}

/// 从一条 SDK 事件里取整型字段（兼容数字与字符串）。
int? jsonInt(Object? value) {
  if (value is num) return value.toInt();
  if (value is String) return int.tryParse(value.trim());
  return null;
}

String jsonText(Object? value) => value is String ? value.trim() : '';
