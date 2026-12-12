/// ChunkedProxy 的透传模式（B站 CDN 回归）：真机日志确认 B站 CDN 校验
/// Referer，缺了全部 403 → 投屏黑一下屏。播放端拿到的必须是注入了请求头
/// 的流，且上游 403 要原样回传（候选链靠它换下一个节点）。
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:zerk_play/playback/trailer/chunked_proxy.dart';

void main() {
  test('带请求头的流经代理透传：Range/状态码/响应头照搬', () async {
    final seen = <String, String?>{};
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      seen['referer'] = req.headers.value('referer');
      seen['ua'] = req.headers.value('user-agent');
      seen['range'] = req.headers.value('range');
      if (req.headers.value('user-agent') == 'forbidden-agent') {
        req.response.statusCode = 403;
        await req.response.close();
        return;
      }
      final ranged = req.headers.value('range') != null;
      req.response.statusCode = ranged ? 206 : 200;
      if (ranged) req.response.headers.set('content-range', 'bytes 2-5/10');
      req.response.headers.set('accept-ranges', 'bytes');
      req.response.contentLength = 4;
      req.response.add(utf8.encode('CDEF'));
      await req.response.close();
    });

    final proxy = await ChunkedProxy.instance;
    final up = Uri.parse('http://127.0.0.1:${server.port}/upgcxcode/v.m4s?x=1');
    final wrapped = proxy.wrap(
      up,
      headers: const {'Referer': 'https://www.bilibili.com/', 'User-Agent': 'zerk-test'},
    );
    expect(wrapped.host, '127.0.0.1');
    expect(wrapped.port, isNot(server.port));

    final client = HttpClient();
    final req = await client.getUrl(wrapped);
    req.headers.set('Range', 'bytes=2-5');
    final res = await req.close();
    expect(res.statusCode, 206);
    expect(await res.transform(utf8.decoder).join(), 'CDEF');
    expect(seen['referer'], 'https://www.bilibili.com/');
    expect(seen['ua'], 'zerk-test');
    expect(seen['range'], 'bytes=2-5');

    // 上游 403 原样回传：候选链据此换下一个 CDN 节点。
    final wrapped2 = proxy.wrap(
      up,
      headers: const {'Referer': 'https://www.bilibili.com/', 'User-Agent': 'forbidden-agent'},
    );
    final res2 = await client.getUrl(wrapped2).then((r) => r.close());
    expect(res2.statusCode, 403);

    client.close(force: true);
    await server.close(force: true);
  });

  test('不带请求头时行为不变：googlevideo 包装、其他地址原样返回', () async {
    final proxy = await ChunkedProxy.instance;
    final other = Uri.parse('https://www.example.com/a.mp4');
    expect(proxy.wrap(other), same(other));
    final w = proxy.wrap(Uri.parse('https://aaa.googlevideo.com/v?clen=100&x=1'));
    expect(w.host, '127.0.0.1');
    expect(w.path, startsWith('/s/'));
  });
}
