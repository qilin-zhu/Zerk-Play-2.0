/// AirPlay 接收器的当前会话与运行状态（界面只读快照）。
library;

import 'package:flutter/foundation.dart';

@immutable
final class AirplaySession {
  const AirplaySession({
    this.protocol = '',
    this.title = '',
    this.artist = '',
    this.album = '',
    this.artworkUrl = '',
    this.durationMs = 0,
    this.positionMs = 0,
    this.paused = false,
    this.active = true,
  });

  /// 正在接收的协议：`airplay1` / `airplay2`。
  final String protocol;

  final String title;
  final String artist;
  final String album;

  /// 封面地址（Dart 侧本地 HTTP 服务转出的发送端封面，可能为空）。
  final String artworkUrl;

  final int durationMs;
  final int positionMs;
  final bool paused;
  final bool active;

  bool get hasMedia => title.trim().isNotEmpty || artist.trim().isNotEmpty || album.trim().isNotEmpty;

  Duration get duration => Duration(milliseconds: durationMs < 0 ? 0 : durationMs);

  Duration get position => Duration(milliseconds: positionMs < 0 ? 0 : positionMs);

  AirplaySession copyWith({
    String? protocol,
    String? title,
    String? artist,
    String? album,
    String? artworkUrl,
    int? durationMs,
    int? positionMs,
    bool? paused,
    bool? active,
  }) =>
      AirplaySession(
        protocol: protocol ?? this.protocol,
        title: title ?? this.title,
        artist: artist ?? this.artist,
        album: album ?? this.album,
        artworkUrl: artworkUrl ?? this.artworkUrl,
        durationMs: durationMs ?? this.durationMs,
        positionMs: positionMs ?? this.positionMs,
        paused: paused ?? this.paused,
        active: active ?? this.active,
      );
}

@immutable
final class AirplayStatus {
  const AirplayStatus({
    this.running = false,
    this.name = '',
    this.address = '',
    this.port1 = 0,
    this.port2 = 0,
    this.error,
  });

  final bool running;
  final String name;
  final String address;
  final int port1;
  final int port2;

  /// 启动失败或缺少原生组件时的原因；正常运行时为 null。
  final String? error;
}

/// 从一条事件里取整型字段（兼容数字与字符串）。
int? jsonInt(Object? value) {
  if (value is num) return value.toInt();
  if (value is String) return int.tryParse(value.trim());
  return null;
}

String jsonText(Object? value) => value is String ? value.trim() : '';
