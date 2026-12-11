/// NVA 的二进制帧：0xe0 指令 / 0xc0 应答 / 0xe4 心跳。
///
/// 单独一个文件、不依赖播放器：协议编码错了整条投屏都不通，这里必须能单测。
library;

import 'dart:convert';
import 'dart:typed_data';

const nvaMaxJson = 128 * 1024;

// ------------------------------------------------------------------ 帧编解码

Uint8List _u32(int v) =>
    (ByteData(4)..setUint32(0, v & 0xffffffff)).buffer.asUint8List();

/// 0xc0 应答：带 body 时 count=1，后面跟 4 字节长度 + JSON。
Uint8List frameResponse(int id, [Map<String, Object?>? data]) {
  if (data == null) {
    return Uint8List.fromList([0xc0, 0x00, ..._u32(id)]);
  }
  final body = utf8.encode(jsonEncode(data));
  if (body.length > nvaMaxJson) throw StateError('NVA payload too large');
  return Uint8List.fromList([
    0xc0,
    0x01,
    ..._u32(id),
    ..._u32(body.length),
    ...body,
  ]);
}

/// 0xe4 心跳应答（count 必须为 0）。
Uint8List framePing(int id) => Uint8List.fromList([0xe4, 0x00, ..._u32(id)]);

/// 0xe0 指令：`[0xe0][count][id4][1][7]"Command"[nameLen][name]([len4][json])`。
Uint8List frameCommand(int id, String method, [Map<String, Object?>? data]) {
  final name = utf8.encode(method);
  if (name.isEmpty || name.length > 128) {
    throw StateError('invalid NVA command name');
  }
  final body = data == null ? null : utf8.encode(jsonEncode(data));
  if (body != null && body.length > nvaMaxJson) {
    throw StateError('NVA payload too large');
  }
  final out = Uint8List(
    16 + name.length + (body == null ? 0 : 4 + body.length),
  );
  out[0] = 0xe0;
  out[1] = body == null ? 2 : 3;
  out.setRange(2, 6, _u32(id));
  out[6] = 1;
  out[7] = 7;
  out.setRange(8, 15, utf8.encode('Command'));
  out[15] = name.length;
  out.setRange(16, 16 + name.length, name);
  if (body != null) {
    out.setRange(16 + name.length, 20 + name.length, _u32(body.length));
    out.setRange(20 + name.length, out.length, body);
  }
  return out;
}

final class NvaFrame {
  const NvaFrame({
    required this.kind,
    required this.id,
    this.method,
    this.data,
  });

  /// `ping` / `response` / `command`。
  final String kind;
  final int id;
  final String? method;
  final Map<String, dynamic>? data;
}

/// 把 TCP 字节流切成帧（支持分包与合包）。
final class NvaDecoder {
  Uint8List _buf = Uint8List(0);

  List<NvaFrame> push(List<int> chunk) {
    _buf = Uint8List.fromList([..._buf, ...chunk]);
    if (_buf.length > nvaMaxJson * 2) {
      throw StateError('NVA buffer limit exceeded');
    }
    final out = <NvaFrame>[];
    while (_buf.length >= 6) {
      final b = _buf;
      final kind = b[0];
      final count = b[1];
      final id = ByteData.sublistView(b, 2, 6).getUint32(0);
      var need = 6;
      String? method;
      Map<String, dynamic>? body;
      if (kind == 0xe4) {
        if (count != 0) throw StateError('invalid heartbeat');
      } else if (kind == 0xc0) {
        if (count > 1) throw StateError('invalid response');
        if (count == 1) {
          if (b.length < 10) break;
          final size = ByteData.sublistView(b, 6, 10).getUint32(0);
          if (size > nvaMaxJson) throw StateError('payload too large');
          need = 10 + size;
          if (b.length < need) break;
          body = _json(b, 10, need);
        }
      } else if (kind == 0xe0) {
        if (count != 2 && count != 3) {
          throw StateError('invalid argument count');
        }
        if (b.length < 16) break;
        if (b[6] != 1 ||
            b[7] != 7 ||
            utf8.decode(b.sublist(8, 15), allowMalformed: true) != 'Command' ||
            b[15] == 0) {
          throw StateError('invalid command header');
        }
        final nameEnd = 16 + b[15];
        if (b.length < nameEnd) break;
        method = utf8.decode(b.sublist(16, nameEnd), allowMalformed: true);
        need = nameEnd;
        if (count == 3) {
          if (b.length < need + 4) break;
          final size = ByteData.sublistView(b, need, need + 4).getUint32(0);
          if (size > nvaMaxJson) throw StateError('payload too large');
          need += 4 + size;
          if (b.length < need) break;
          body = _json(b, need - size, need);
        }
      } else {
        throw StateError('unknown frame 0x${kind.toRadixString(16)}');
      }
      out.add(
        NvaFrame(
          kind: kind == 0xe0 ? 'command' : (kind == 0xc0 ? 'response' : 'ping'),
          id: id,
          method: method,
          data: body,
        ),
      );
      _buf = Uint8List.sublistView(b, need);
    }
    return out;
  }

  static Map<String, dynamic>? _json(Uint8List b, int start, int end) {
    final value = jsonDecode(
      utf8.decode(b.sublist(start, end), allowMalformed: true),
    );
    return value is Map ? Map<String, dynamic>.from(value) : null;
  }
}
