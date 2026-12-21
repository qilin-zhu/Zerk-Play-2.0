/// 小米妙播投屏页：内嵌 mLrc 歌词、纯文本歌词、歌曲信息与退出。
library;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zerk_play/l10n/l10n.dart';
import 'package:zerk_play/playback/dlna/cast_lyrics.dart';
import 'package:zerk_play/playback/miplay/miplay_cast_page.dart';
import 'package:zerk_play/services/miplay/miplay_service.dart';
import 'package:zerk_play/services/miplay/miplay_session.dart';

Future<void> _pump(WidgetTester tester, Widget home) async {
  tester.view.physicalSize = const Size(2560, 1920);
  tester.view.devicePixelRatio = 2.0;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(
    locale: const Locale('zh'),
    supportedLocales: L10n.supportedLocales,
    localizationsDelegates: L10n.localizationsDelegates,
    home: home,
  ));
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('内嵌歌词：带时间轴按行解析，纯文本整段保留，空串为 null', () {
    final timed = castLyricsFromInline('[00:01.00]第一句\n[00:12.50]第二句');
    expect(timed, isNotNull);
    expect(timed!.lines.length, 2);
    expect(timed.lines[0].text, '第一句');
    expect(timed.lines[1].time, const Duration(milliseconds: 12500));
    expect(timed.plain, '');

    final plain = castLyricsFromInline('没有时间轴的歌词\n第二行');
    expect(plain, isNotNull);
    expect(plain!.lines, isEmpty);
    expect(plain.plain, '没有时间轴的歌词\n第二行');

    expect(castLyricsFromInline('   '), isNull);
  });

  test('键盘动作映射：播放/退出/前后跳/切歌', () {
    expect(miplayKeyAction(LogicalKeyboardKey.space), MiplayKeyAction.togglePlay);
    expect(miplayKeyAction(LogicalKeyboardKey.mediaPlayPause), MiplayKeyAction.togglePlay);
    expect(miplayKeyAction(LogicalKeyboardKey.escape), MiplayKeyAction.exit);
    expect(miplayKeyAction(LogicalKeyboardKey.arrowLeft), MiplayKeyAction.rewind);
    expect(miplayKeyAction(LogicalKeyboardKey.arrowRight), MiplayKeyAction.forward);
    expect(miplayKeyAction(LogicalKeyboardKey.mediaTrackNext), MiplayKeyAction.next);
    expect(miplayKeyAction(LogicalKeyboardKey.mediaTrackPrevious), MiplayKeyAction.previous);
    expect(miplayKeyAction(LogicalKeyboardKey.keyA), isNull);
  });

  test('会话字段解析兼容数字与字符串', () {
    expect(jsonInt(120), 120);
    expect(jsonInt(' 120 '), 120);
    expect(jsonInt(null), isNull);
    expect(jsonText('  网易云音乐 '), '网易云音乐');
    expect(jsonText(42), '');
  });

  testWidgets('妙播投屏页显示歌名、歌手专辑与内嵌同步歌词，可退出', (tester) async {
    final service = MiplayService();
    addTearDown(service.dispose);
    service.session.value = const MiplaySession(
      title: '晴天',
      artist: '周杰伦',
      album: '叶惠美',
      durationMs: 269000,
      positionMs: 65000,
      lyrics: '[00:00.00]故事的小黄花\n[00:10.00]从出生那年就飘着',
      playing: true,
      sessionActive: true,
    );
    var exits = 0;
    await _pump(tester, MiplayCastPage(service: service, onExit: () => exits++));

    expect(find.text('晴天'), findsWidgets);
    expect(find.text('周杰伦 · 叶惠美'), findsWidgets);
    expect(find.text('来自 小米妙播'), findsOneWidget);
    expect(find.text('从出生那年就飘着'), findsOneWidget);
    expect(find.text('故事的小黄花'), findsOneWidget);

    // 进度推进到第二句之前：高亮回到第一句。
    service.session.value = service.session.value!.copyWith(positionMs: 5000);
    await tester.pumpAndSettle();
    expect(find.text('故事的小黄花'), findsOneWidget);

    await tester.tap(find.byIcon(Icons.close_rounded));
    expect(exits, 1);
  });

  testWidgets('妙播投屏页在无内嵌歌词时显示纯文本歌词', (tester) async {
    final service = MiplayService();
    addTearDown(service.dispose);
    service.session.value = const MiplaySession(
      title: '夜曲',
      artist: '周杰伦',
      lyrics: '一群嗜血的蚂蚁\n被腐肉所吸引',
      playing: false,
    );
    await _pump(tester, MiplayCastPage(service: service, onExit: () {}));

    expect(find.text('夜曲'), findsWidgets);
    expect(find.text('已暂停'), findsOneWidget);
    expect(find.text('一群嗜血的蚂蚁\n被腐肉所吸引'), findsOneWidget);
  });
}
