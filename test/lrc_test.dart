/// LRC 解析：多时间戳、offset 标签、元数据行丢弃、当前行定位。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:zerk_play/ui/pages/fn_music/lrc.dart';

void main() {
  test('基础时间戳解析', () {
    final lines = parseLrc('[00:01.00]第一行\n[00:05.50]第二行');
    expect(lines, hasLength(2));
    expect(lines[0].time, const Duration(seconds: 1));
    expect(lines[0].text, '第一行');
    expect(lines[1].time, const Duration(seconds: 5, milliseconds: 500));
  });

  test('一行多时间戳展开并按时间排序', () {
    final lines = parseLrc('[00:10.00]副歌\n[00:02.00]主歌\n[01:00.00]副歌');
    expect(lines.map((l) => l.time), [
      const Duration(seconds: 2),
      const Duration(seconds: 10),
      const Duration(seconds: 60),
    ]);
    expect(lines.every((l) => l.text == '副歌' || l.text == '主歌'), isTrue);
  });

  test('offset 标签整体前移', () {
    final lines = parseLrc('[offset:+500]\n[00:02.00]行');
    expect(lines.single.time, const Duration(milliseconds: 1500));
  });

  test('负 offset 整体延后，不早于歌曲开头', () {
    final lines = parseLrc('[offset:-3000]\n[00:01.00]行');
    expect(lines.single.time, const Duration(seconds: 4));
  });

  test('元数据与非时间戳行丢弃', () {
    final lines = parseLrc('[ti:歌名]\n[ar:歌手]\n随便一段话\n[00:01.00]正文');
    expect(lines, hasLength(1));
    expect(lines.single.text, '正文');
  });

  test('两位小数是百分秒', () {
    final lines = parseLrc('[00:01.25]x\n[00:01.250]y');
    expect(lines[0].time, const Duration(milliseconds: 1250));
    expect(lines[1].time, const Duration(milliseconds: 1250));
  });

  test('空文本行保留作段落间隔', () {
    final lines = parseLrc('[00:01.00]\n[00:03.00]有词');
    expect(lines, hasLength(2));
    expect(lines[0].text, '');
  });

  test('lrcIndexAt 二分定位', () {
    final lines = parseLrc('[00:01.00]a\n[00:05.00]b\n[00:10.00]c');
    expect(lrcIndexAt(lines, const Duration(seconds: 0)), -1);
    expect(lrcIndexAt(lines, const Duration(seconds: 1)), 0);
    expect(lrcIndexAt(lines, const Duration(seconds: 4)), 0);
    expect(lrcIndexAt(lines, const Duration(seconds: 5)), 1);
    expect(lrcIndexAt(lines, const Duration(seconds: 99)), 2);
  });
}
