/// B站投屏接口层：签名、DASH 挑选、contentType 误判的回归。
///
/// 这三件事只要一件错，投屏就表现为「只有 480P」或「投新视频不切换」，
/// 而在真机上排查很费时间，所以用假 HTTP 把它们钉死。
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:zerk_play/services/bili/bili_api.dart';

const _appSec = '59b43e04ad6965f34319062b478f83dd';

Map<String, dynamic> _dashPayload({
  int quality = 80,
  bool include1080 = true,
}) => {
  'code': 0,
  'data': {
    'quality': quality,
    'timelength': 1000 * 1000,
    'dash': {
      'video': [
        {
          'id': 32,
          'baseUrl': 'https://cdn.example.com/480.m4s',
          'bandwidth': 500000,
          'codecs': 'avc1.64001f',
          'width': 852,
          'height': 480,
        },
        {
          'id': 64,
          'baseUrl': 'https://mcdn.example.com/720.m4s',
          'backupUrl': ['https://upos.example.com/720.m4s'],
          'bandwidth': 1500000,
          'codecs': 'avc1.640028',
          'width': 1280,
          'height': 720,
        },
        if (include1080)
          {
            'id': 80,
            'baseUrl': 'https://mcdn.example.com/1080.m4s',
            'backupUrl': ['https://upos.example.com/1080.m4s'],
            'bandwidth': 3000000,
            'codecs': 'avc1.640032',
            'width': 1920,
            'height': 1080,
          },
      ],
      'audio': [
        {
          'id': 30250,
          'baseUrl': 'https://cdn.example.com/dolby.m4s',
          'bandwidth': 448000,
          'codecs': 'ec-3',
        },
        {
          'id': 30280,
          'baseUrl': 'https://cdn.example.com/aac.m4s',
          'bandwidth': 192000,
          'codecs': 'mp4a.40.2',
        },
      ],
    },
    'support_formats': [
      {'quality': 32, 'new_description': '480P'},
      {'quality': 64, 'new_description': '720P'},
      {'quality': 80, 'new_description': '1080P', 'need_login': true},
    ],
  },
};

/// 按 B站规则重算签名：按 key 排序、`quote(safe='')`、末尾接 appsec 做 md5。
String _expectedSign(Map<String, String> q) {
  final keys = q.keys.where((k) => k != 'sign').toList()..sort();
  final query = keys.map((k) => '$k=${Uri.encodeComponent(q[k]!)}').join('&');
  return md5.convert(utf8.encode('$query$_appSec')).toString();
}

void main() {
  test('playurl 带 appkey/ts/sign，签名可按同一套规则复算', () async {
    late Uri sent;
    final api = BiliApi(
      client: MockClient((request) async {
        sent = request.url;
        return http.Response(
          jsonEncode(_dashPayload()),
          200,
          headers: {'content-type': 'application/json'},
        );
      }),
    );
    await api.resolve({
      'aid': 1,
      'cid': 2,
      'qn': 80,
      'accessKey': 'token-abc',
      'title': 'x',
    });
    final q = sent.queryParameters;
    expect(q['appkey'], '4409e2ce8ffd12b8');
    expect(q['access_key'], 'token-abc');
    expect(int.parse(q['ts']!).toString(), q['ts']);
    expect(q['sign'], _expectedSign(q), reason: '排序或编码一改，B站就不认这个身份（退回 480P）');
    expect(sent.path, '/x/player/playurl');
  });

  test('挑最高档，且音频优先 AAC（杜比没声音）', () async {
    final api = BiliApi(
      client: MockClient(
        (_) async => http.Response(jsonEncode(_dashPayload()), 200),
      ),
    );
    final media = await api.resolve({'aid': 1, 'cid': 2, 'title': 'x'});
    expect(media.qn['curQn'], 80);
    expect(media.resolution, '1920x1080');
    expect(media.codec, 'avc1.640032');
    expect(media.audio!.path, '/aac.m4s');
  });

  test('mcdn 节点排到候选最后，但仍然是完整的候选链', () async {
    final api = BiliApi(
      client: MockClient(
        (_) async => http.Response(jsonEncode(_dashPayload()), 200),
      ),
    );
    final media = await api.resolve({
      'aid': 1,
      'cid': 2,
      'qn': 80,
      'title': 'x',
    });
    expect(media.videoUrls.first.host, 'upos.example.com');
    expect(media.videoUrls.last.host, 'mcdn.example.com');
    expect(media.videoUrls.length, 2);
  });

  test('想要的档位平台不给时，按平台实际给的取', () async {
    final api = BiliApi(
      client: MockClient(
        (_) async => http.Response(
          jsonEncode(_dashPayload(quality: 64, include1080: false)),
          200,
        ),
      ),
    );
    final media = await api.resolve({
      'aid': 1,
      'cid': 2,
      'qn': 120,
      'title': 'x',
    });
    expect(media.qn['curQn'], 64, reason: '4K 无权限时只能拿 720P，重开也不能崩');
    expect(media.qn['userDesireQn'], 120);
  });

  test('contentType=4 但 aid/cid 都是数字 → 当普通视频（曾误判成直播）', () async {
    final paths = <String>[];
    final api = BiliApi(
      client: MockClient((request) async {
        paths.add(request.url.path);
        return http.Response(jsonEncode(_dashPayload()), 200);
      }),
    );
    final media = await api.resolve({
      'aid': 117693512423534,
      'cid': 43994713001,
      'contentType': 4,
      'biz_id': 7207975,
      'title': 'x',
    });
    expect(paths, ['/x/player/playurl']);
    expect(media.isLive, isFalse);
    expect(media.playItem['aid'], '117693512423534');
  });

  test('只有直播间号、没有 aid/cid → 走直播接口', () async {
    final paths = <String>[];
    final api = BiliApi(
      client: MockClient((request) async {
        paths.add(request.url.path);
        return http.Response(
          jsonEncode({
            'code': 0,
            'data': {
              'durl': [
                {'url': 'https://live.example.com/stream.flv'},
              ],
              'current_quality': 4,
            },
          }),
          200,
        );
      }),
    );
    final media = await api.resolve({
      'roomId': 12345,
      'contentType': 4,
      'title': 'x',
    });
    expect(paths, ['/room/v1/Room/playUrl']);
    expect(media.isLive, isTrue);
    expect(media.video!.toString(), 'https://live.example.com/stream.flv');
  });

  test('epId=0 / biz_id=0 是「没给」：走普通视频接口，不碰番剧和直播（真机回归）', () async {
    // 云视听 9.22 投普通视频时 epId=0、biz_id=0、contentType=0。Dart 的
    // '${0}' 是 '0'，曾把 epId=0 当番剧号走 pgc 接口（-404 啥都木有），
    // 又把 biz_id=0 当直播间（-400 请求错误），表现就是这条视频播放不了。
    final paths = <String>[];
    late Uri sent;
    final api = BiliApi(
      client: MockClient((request) async {
        paths.add(request.url.path);
        sent = request.url;
        return http.Response(jsonEncode(_dashPayload()), 200);
      }),
    );
    final media = await api.resolve({
      'aid': 117762332688672,
      'cid': 44340546637,
      'seasonId': 0,
      'epId': 0,
      'biz_id': 0,
      'contentType': 0,
      'qn': 64,
      'accessKey': 'token-abc',
      'title': 'x',
    });
    expect(paths, ['/x/player/playurl']);
    expect(sent.queryParameters.containsKey('ep_id'), isFalse);
    expect(media.isLive, isFalse);
    expect(media.qn['curQn'], 64, reason: 'userDesireQn=64 → 720P');
  });

  test('epId 非零才走番剧接口', () async {
    final paths = <String>[];
    final api = BiliApi(
      client: MockClient((request) async {
        paths.add(request.url.path);
        return http.Response(jsonEncode(_dashPayload()), 200);
      }),
    );
    await api.resolve({'aid': 1, 'cid': 2, 'epId': 12345, 'title': 'x'});
    expect(paths, ['/pgc/player/web/playurl']);
  });
}
