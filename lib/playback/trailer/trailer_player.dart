import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import 'trailer_player_stub.dart'
    if (dart.library.ffi) 'trailer_player_native.dart' as impl;
import 'trailers.dart';

@immutable
final class TrailerState {
  const TrailerState({
    this.textureId,
    this.ready = false,
    this.paused = false,
    this.ended = false,
    this.failed = false,
    this.muted = true,
    this.volume = 1.0,
    this.position = Duration.zero,
    this.duration = Duration.zero,
  });

  final int? textureId;

  bool get hasSurface => textureId != null;

  final bool ready;
  final bool paused;
  final bool ended;
  final bool failed;
  final bool muted;

  /// 0.0–1.0。与 [muted] 相互独立：静音不改这个值，取消静音后回到原音量。
  final double volume;
  final Duration position;
  final Duration duration;

  TrailerState copyWith({
    int? textureId,
    bool? ready,
    bool? paused,
    bool? ended,
    bool? failed,
    bool? muted,
    double? volume,
    Duration? position,
    Duration? duration,
  }) =>
      TrailerState(
        textureId: textureId ?? this.textureId,
        ready: ready ?? this.ready,
        paused: paused ?? this.paused,
        ended: ended ?? this.ended,
        failed: failed ?? this.failed,
        muted: muted ?? this.muted,
        volume: volume ?? this.volume,
        position: position ?? this.position,
        duration: duration ?? this.duration,
      );
}

abstract class TrailerPlayer {
  static bool get supported => impl.trailersSupported;

  static final _live = <TrailerPlayer>{};

  static Future<TrailerPlayer?> create({
    required Size renderSize,
    bool acceptInvalidCertificates = false,
    Duration? networkTimeout,
  }) async {
    if (!supported) return null;
    final p = await impl.createTrailerPlayer(
      renderSize: renderSize,
      acceptInvalidCertificates: acceptInvalidCertificates,
      networkTimeout: networkTimeout,
    );
    if (p != null) {
      for (final other in _live.toList()) {
        await other.stop();
      }
      _live.add(p);
    }
    return p;
  }

  static Future<void> stopAll() async {
    for (final p in _live.toList()) {
      await p.stop();
    }
  }

  ValueListenable<TrailerState> get state;

  /// 起播。等待真正出声（playback-restart）的上限默认 20 s，慢速音源可放宽。
  Future<bool> open(TrailerStream trailer, {required bool muted, Duration timeout = const Duration(seconds: 20)});

  void setMuted(bool muted);

  /// 0.0–1.0。静音状态下调用它应当顺带解除静音（用户调音量就是想听见）。
  void setVolume(double volume);
  void setPaused(bool paused);
  void seekBy(Duration offset);
  void restart();

  void setCover(bool cover);

  void setRenderSize(Size size);

  Future<void> stop();

  @mustCallSuper
  Future<void> dispose() async => _live.remove(this);
}
