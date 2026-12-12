import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

final class ChunkedProxy {
  ChunkedProxy._(this._server) {
    _server.listen(_handle, onError: (Object e) => debugPrint('[trailer] proxy: $e'));
  }

  static Future<ChunkedProxy>? _instance;

  static Future<ChunkedProxy> get instance =>
      _instance ??= HttpServer.bind(InternetAddress.loopbackIPv4, 0).then(ChunkedProxy._);

  static const _piece = 8 * 1024 * 1024;

  final HttpServer _server;
  final _client = http.Client();
  final _streams = <String, ({Uri url, int length})>{};

  /// 需要带请求头才能访问的流（B站 CDN 校验 Referer，缺了直接 403）。
  final _headered = <String, ({Uri url, Map<String, String> headers})>{};
  var _next = 0;

  Uri wrap(Uri url, {Map<String, String>? headers}) {
    // YouTube 的 googlevideo 流：按 clen 分块预取，不需要额外请求头。
    final length = int.tryParse(url.queryParameters['clen'] ?? '');
    if (headers == null &&
        url.host.endsWith('googlevideo.com') &&
        length != null &&
        length > 0) {
      if (_streams.length > 16) _streams.remove(_streams.keys.first);
      final id = '${_next++}';
      _streams[id] = (url: url, length: length);
      return Uri(scheme: 'http', host: '127.0.0.1', port: _server.port, path: '/s/$id');
    }
    if (headers == null || headers.isEmpty) return url;
    // B站这类流：原样透传（Range/状态码/响应头都转发），只在上游注入请求头。
    if (_headered.length > 16) _headered.remove(_headered.keys.first);
    final id = '${_next++}';
    _headered[id] = (url: url, headers: Map.of(headers));
    return Uri(scheme: 'http', host: '127.0.0.1', port: _server.port, path: '/s/$id');
  }

  /// 带请求头的透传：Range 原样转发、状态码与关键响应头原样回给播放端。
  /// 上游 403 也照搬——候选链靠它判断换下一个节点。
  Future<void> _passThrough(
    HttpRequest req,
    HttpResponse res,
    Uri url,
    Map<String, String> headers,
  ) async {
    try {
      final hr = http.Request(req.method, url);
      hr.headers.addAll(headers);
      final range = req.headers.value(HttpHeaders.rangeHeader);
      if (range != null) hr.headers['Range'] = range;
      final up = await _client.send(hr).timeout(const Duration(seconds: 20));
      res.statusCode = up.statusCode;
      for (final k in const [
        HttpHeaders.contentTypeHeader,
        HttpHeaders.contentLengthHeader,
        HttpHeaders.contentRangeHeader,
        HttpHeaders.acceptRangesHeader,
      ]) {
        final v = up.headers[k];
        if (v != null) res.headers.set(k, v);
      }
      if (req.method == 'HEAD') {
        await res.close();
        return;
      }
      await res.addStream(up.stream);
      await res.close();
    } catch (e) {
      debugPrint('[trailer] proxy pass: $e');
      try {
        await res.close();
      } catch (_) {}
    }
  }

  Future<void> _handle(HttpRequest req) async {
    final res = req.response;
    final id = req.uri.pathSegments.length == 2 ? req.uri.pathSegments[1] : null;
    final h = id == null ? null : _headered[id];
    if (h != null) {
      await _passThrough(req, res, h.url, h.headers);
      return;
    }
    final s = id == null ? null : _streams[id];
    if (s == null) {
      res.statusCode = HttpStatus.notFound;
      await res.close();
      return;
    }
    var start = 0, end = s.length - 1;
    final range = RegExp(r'bytes=(\d*)-(\d*)').firstMatch(req.headers.value(HttpHeaders.rangeHeader) ?? '');
    if (range != null) {
      if (range.group(1)!.isNotEmpty) start = int.parse(range.group(1)!);
      if (range.group(2)!.isNotEmpty) end = math.min(end, int.parse(range.group(2)!));
      if (range.group(1)!.isEmpty && range.group(2)!.isNotEmpty) {
        start = math.max(0, s.length - int.parse(range.group(2)!));
        end = s.length - 1;
      }
    }
    if (start > end || start >= s.length) {
      res.statusCode = HttpStatus.requestedRangeNotSatisfiable;
      res.headers.set(HttpHeaders.contentRangeHeader, 'bytes */${s.length}');
      await res.close();
      return;
    }
    res.statusCode = range == null ? HttpStatus.ok : HttpStatus.partialContent;
    res.headers
      ..set(HttpHeaders.acceptRangesHeader, 'bytes')
      ..set(HttpHeaders.contentTypeHeader, s.url.queryParameters['mime'] ?? 'application/octet-stream')
      ..contentLength = end - start + 1;
    if (range != null) res.headers.set(HttpHeaders.contentRangeHeader, 'bytes $start-$end/${s.length}');
    if (req.method == 'HEAD') {
      await res.close();
      return;
    }
    try {
      for (var at = start; at <= end; at += _piece) {
        final to = math.min(end, at + _piece - 1);
        final piece = await _client
            .send(http.Request('GET', Uri.parse('${s.url}&range=$at-$to')))
            .timeout(const Duration(seconds: 15));
        if (piece.statusCode >= 300) throw HttpException('upstream ${piece.statusCode}', uri: s.url);
        await res.addStream(piece.stream);
      }
      await res.close();
    } catch (e) {
      if (e is! SocketException) debugPrint('[trailer] proxy stream: $e');
      try {
        await res.close();
      } catch (_) {}
    }
  }
}
