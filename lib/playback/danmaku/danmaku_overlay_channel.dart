import 'package:flutter/services.dart';

import 'danmaku_api.dart';
import 'danmaku_settings.dart';

/// Talks to the native click-through window that paints danmaku on the display
/// clock (Windows only).
///
/// The video stays in its native child window; this bridge only feeds a
/// transparent overlay. Every call is a no-op when the setting is off, because
/// the caller never reaches this file in that case.
abstract final class DanmakuOverlayChannel {
  static const _channel = MethodChannel('zerk/danmaku_overlay');

  /// Ships the whole episode once. The native side lays the comments out and
  /// caches a bitmap per line, so this is the only expensive call.
  static Future<void> load(DanmakuCommentList comments, DanmakuSettings settings) {
    return _channel.invokeMethod<void>('load', {
      'opacity': settings.opacity,
      'scale': settings.scale,
      'speed': settings.speed,
      'bold': settings.bold,
      'lineGap': settings.lineGap,
      'scrollLines': settings.scrollLines,
      'topLines': settings.topLines,
      'bottomLines': settings.bottomLines,
      'comments': [
        for (final c in comments)
          [c.time.inMilliseconds / 1000, c.mode, c.color, c.text],
      ],
    });
  }

  /// Periodic correction only: the window extrapolates between these with its
  /// own clock, so 5–8 pushes a second are enough.
  static Future<void> clock(Duration position, {required bool playing, double rate = 1.0}) {
    return _channel.invokeMethod<void>('clock', {
      'pos': position.inMilliseconds / 1000,
      'playing': playing,
      'rate': rate,
    });
  }

  static Future<void> show() => _channel.invokeMethod<void>('show');

  static Future<void> hide() => _channel.invokeMethod<void>('hide');

  static Future<void> clear() => _channel.invokeMethod<void>('clear');
}

typedef DanmakuCommentList = List<DanmakuComment>;
