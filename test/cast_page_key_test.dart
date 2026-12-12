/// 投屏页的键位映射回归：桌面端用键盘控制播放/暂停/退出/快进快退/弹幕开关。
library;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zerk_play/playback/dlna/cast_page.dart';

void main() {
  test('空格 / 媒体键 = 播放暂停', () {
    expect(castKeyAction(LogicalKeyboardKey.space), CastKeyAction.togglePlay);
    expect(castKeyAction(LogicalKeyboardKey.mediaPlayPause), CastKeyAction.togglePlay);
    expect(castKeyAction(LogicalKeyboardKey.mediaPlay), CastKeyAction.togglePlay);
    expect(castKeyAction(LogicalKeyboardKey.mediaPause), CastKeyAction.togglePlay);
  });

  test('Esc / 返回 / 浏览器后退 = 退出投屏', () {
    expect(castKeyAction(LogicalKeyboardKey.escape), CastKeyAction.exit);
    expect(castKeyAction(LogicalKeyboardKey.goBack), CastKeyAction.exit);
    expect(castKeyAction(LogicalKeyboardKey.browserBack), CastKeyAction.exit);
  });

  test('←/→ = 快退快进 10 秒', () {
    expect(castKeyAction(LogicalKeyboardKey.arrowLeft), CastKeyAction.rewind);
    expect(castKeyAction(LogicalKeyboardKey.arrowRight), CastKeyAction.forward);
    expect(castKeyAction(LogicalKeyboardKey.mediaRewind), CastKeyAction.rewind);
    expect(castKeyAction(LogicalKeyboardKey.mediaFastForward), CastKeyAction.forward);
  });

  test('D / M = 弹幕开关', () {
    expect(castKeyAction(LogicalKeyboardKey.keyD), CastKeyAction.toggleDanmaku);
    expect(castKeyAction(LogicalKeyboardKey.keyM), CastKeyAction.toggleDanmaku);
  });

  test('其他键不拦截（页面收不到就不吃）', () {
    expect(castKeyAction(LogicalKeyboardKey.enter), isNull);
    expect(castKeyAction(LogicalKeyboardKey.keyA), isNull);
    expect(castKeyAction(LogicalKeyboardKey.tab), isNull);
  });
}
