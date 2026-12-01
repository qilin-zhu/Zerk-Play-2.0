import 'package:flutter/services.dart';

import '../../core/log/app_log.dart';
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
  static bool _listening = false;

  /// The render thread reports its own frame rate and per-frame cost. The
  /// numbers land in the log file, so a stutter report from a 4K TV says
  /// whether the compositor pipeline or the content is at fault.
  static void _ensureListener() {
    if (_listening) return;
    _listening = true;
    _channel.setMethodCallHandler((call) async {
      if (call.method != 'stats') return;
      final args = call.arguments;
      if (args is! Map) return;
      final fps = (args['fps'] as num?)?.toStringAsFixed(1) ?? '?';
      final ms = (args['renderMs'] as num?)?.toStringAsFixed(1) ?? '?';
      final gpu = args['gpu'] == true ? 'dcomp' : 'software';
      final w = args['width'], h = args['height'];
      String extra = '';
      if (gpu == 'dcomp') {
        // Stage counters, so a "no danmaku" report says where it went empty:
        // items/placed = layout, drawn = this frame, *Hr = stage return codes.
        final items = args['items'], placed = args['placed'];
        final drawn = args['drawn'], buildFail = args['buildFail'];
        final buildHr = args['buildHr'], frameHr = args['frameHr'];
        final presentHr = args['presentHr'];
        final pos = (args['pos'] as num?)?.toStringAsFixed(1) ?? '?';
        final firstT = (args['firstT'] as num?)?.toStringAsFixed(1) ?? '?';
        final lastT = (args['lastT'] as num?)?.toStringAsFixed(1) ?? '?';
        final playing = args['playing'] == true;
        final s0t = (args['s0t'] as num?)?.toStringAsFixed(1) ?? '?';
        final s0end = (args['s0end'] as num?)?.toStringAsFixed(1) ?? '?';
        final s0y = (args['s0y'] as num?)?.toStringAsFixed(0) ?? '?';
        final s0kind = args['s0kind'];
        final rejects = args['rejects'] is List
            ? (args['rejects'] as List).map((e) => e).toList().join(',')
            : '?';
        extra = ' items=$items placed=$placed drawn=$drawn '
            'buildFail=$buildFail hr(build=${buildHr ?? 0},'
            'frame=${frameHr ?? 0},present=${presentHr ?? 0}) '
            'pos=$pos range=[$firstT,$lastT] playing=$playing '
            's0(t=$s0t,end=$s0end,y=$s0y,kind=$s0kind) rej[future,past,pass,x,bmp]=$rejects';
      }
      AppLog.write('[danmaku-overlay] fps=$fps render=${ms}ms path=$gpu '
          'surface=${w}x$h$extra');
    });
  }

  /// Ships the whole episode once. The native side lays the comments out and
  /// caches a bitmap per line, so this is the only expensive call.
  static Future<void> load(DanmakuCommentList comments, DanmakuSettings settings) {
    _ensureListener();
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
