/// 投屏音频歌词层：当前句高亮放大、前后句变暗；纯文本歌词整段显示。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zerk_play/playback/dlna/cast_lyrics.dart';
import 'package:zerk_play/playback/dlna/cast_lyrics_view.dart';
import 'package:zerk_play/ui/pages/fn_music/lrc.dart';

Future<void> _pump(WidgetTester tester, Widget child) async {
  tester.view.physicalSize = const Size(2560, 1920);
  tester.view.devicePixelRatio = 2.0;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(
    locale: const Locale('zh'),
    home: Scaffold(body: child),
  ));
  await tester.pumpAndSettle();
}

void main() {
  final lines = [
    const LrcLine(Duration.zero, '第一句歌词'),
    const LrcLine(Duration(seconds: 5), '正在唱的这句'),
    const LrcLine(Duration(seconds: 10), '下一句歌词'),
    const LrcLine(Duration(seconds: 15), '再下一句'),
  ];
  final lyrics = CastLyrics(lines: lines, trackId: 't1');

  testWidgets('按时间轴高亮当前句：当前句字号更大、颜色更亮，显示前后句', (tester) async {
    await _pump(tester, CastLyricsView(lyrics: lyrics, position: const Duration(seconds: 6)));

    final active = tester.widget<Text>(find.text('正在唱的这句'));
    final prev = tester.widget<Text>(find.text('第一句歌词'));
    final next = tester.widget<Text>(find.text('下一句歌词'));
    final next2 = tester.widget<Text>(find.text('再下一句'));

    expect(active.style!.fontSize!, greaterThan(prev.style!.fontSize!));
    expect(active.style!.fontWeight, FontWeight.w700);
    expect(active.style!.color, const Color(0xFFF6F1E8));
    expect(prev.style!.color!.a, lessThan(0.5));
    expect(next.style!.color!.a, lessThan(0.6));
    expect(next2.style!.color!.a, lessThan(next.style!.color!.a));
  });

  testWidgets('进度前进后当前句跟着换，更早的句子离开视窗', (tester) async {
    await _pump(tester, CastLyricsView(lyrics: lyrics, position: const Duration(seconds: 6)));
    expect(tester.widget<Text>(find.text('正在唱的这句')).style!.fontWeight, FontWeight.w700);

    await _pump(tester, CastLyricsView(lyrics: lyrics, position: const Duration(seconds: 11)));
    expect(tester.widget<Text>(find.text('下一句歌词')).style!.fontWeight, FontWeight.w700);
    expect(find.text('第一句歌词'), findsNothing, reason: '上上句应滚出视窗');
    expect(find.text('再下一句'), findsOneWidget);

    // 最后一句唱完后停在最后一句，不越界。
    await _pump(tester, CastLyricsView(lyrics: lyrics, position: const Duration(seconds: 30)));
    expect(tester.widget<Text>(find.text('再下一句')).style!.fontWeight, FontWeight.w700);
    expect(find.text('下一句歌词'), findsOneWidget);
  });

  testWidgets('还没唱到第一句时显示第一句（不空白）', (tester) async {
    await _pump(tester, CastLyricsView(lyrics: lyrics, position: Duration.zero));
    expect(find.text('第一句歌词'), findsOneWidget);
    expect(find.text('正在唱的这句'), findsOneWidget);
  });

  testWidgets('纯文本歌词整段居中显示；空的歌词层什么都不画', (tester) async {
    await _pump(
      tester,
      const CastLyricsView(lyrics: CastLyrics(plain: '第一行歌词\n第二行歌词'), position: Duration.zero),
    );
    expect(find.text('第一行歌词\n第二行歌词'), findsOneWidget);

    await _pump(
      tester,
      const CastLyricsView(lyrics: CastLyrics(), position: Duration.zero),
    );
    expect(find.byType(Text), findsNothing);
  });
}
