/// NVA 帧编解码：分包、合包、心跳应答。
///
/// 手机发过来的握手与指令经常一次到达（合包），也可能被拆成几段（分包）。
/// 这里切错一帧，整条连接就再也对不上，手机上表现为「点了没反应」。
library;

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:zerk_play/services/dlna/nva_frames.dart';

void main() {
  test('指令帧可原样解出来（含 body）', () {
    final frames = NvaDecoder().push(
      frameCommand(3, 'Play', {'aid': 1, 'cid': 2, 'qn': 80}),
    );
    expect(frames, hasLength(1));
    expect(frames.single.kind, 'command');
    expect(frames.single.id, 3);
    expect(frames.single.method, 'Play');
    expect(frames.single.data, {'aid': 1, 'cid': 2, 'qn': 80});
  });

  test('无 body 的指令 count=2，也不会被当成有 body', () {
    final raw = frameCommand(9, 'Pause');
    expect(raw[1], 2);
    final frames = NvaDecoder().push(raw);
    expect(frames.single.method, 'Pause');
    expect(frames.single.data, isNull);
  });

  test('分包：一帧拆成三段喂进去，最后一段才出帧', () {
    final raw = frameCommand(4, 'SwitchQn', {'qn': 120});
    final decoder = NvaDecoder();
    expect(decoder.push(raw.sublist(0, 5)), isEmpty);
    expect(decoder.push(raw.sublist(5, raw.length - 3)), isEmpty);
    final frames = decoder.push(raw.sublist(raw.length - 3));
    expect(frames.single.method, 'SwitchQn');
    expect(frames.single.data, {'qn': 120});
  });

  test('合包：三帧一次到达全部解出来', () {
    final raw = [
      ...frameCommand(1, 'GetTvInfo'),
      ...framePing(2),
      ...frameResponse(3, {'code': 500, 'message': 'x'}),
    ];
    final frames = NvaDecoder().push(raw);
    expect(frames.map((f) => f.kind).toList(), ['command', 'ping', 'response']);
    expect(frames[2].data, {'code': 500, 'message': 'x'});
  });

  test('心跳应答是 count=0 的 0xc0，且不带 body', () {
    final raw = frameResponse(11);
    expect(raw[0], 0xc0);
    expect(raw[1], 0x00);
    final frames = NvaDecoder().push(raw);
    expect(frames.single.kind, 'response');
    expect(frames.single.id, 11);
    expect(frames.single.data, isNull);
  });

  test('头部不是 "Command" 时直接判为坏帧', () {
    final raw = frameCommand(1, 'Play');
    raw[8] = 0x58; // 'X'
    expect(() => NvaDecoder().push(raw), throwsA(isA<StateError>()));
  });

  test('UTF-8 中文指令名按字节长度切，不按字符数', () {
    // 方法名正常都是 ASCII，这里只是确认长度用的是字节数（协议就是这么定的）。
    final raw = frameCommand(1, 'SendDanmaku', {'content': '中文弹幕'});
    final frames = NvaDecoder().push(raw);
    expect(frames.single.method, 'SendDanmaku');
    expect(frames.single.data!['content'], '中文弹幕');
    expect(utf8.decode(raw.sublist(16, 16 + raw[15])), 'SendDanmaku');
  });
}
