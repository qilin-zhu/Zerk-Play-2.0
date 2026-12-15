/// 飞牛音乐接口层：签名、登录/静默重登、数据映射、端点形状。
///
/// 这些契约错了不会崩，只会表现为「列表空」「封面裂」「最近播放不更新」，
/// 在真机上极难定位，所以用假 HTTP 全部钉死。签名算法与端点形状对齐
/// FN-Music-Apple（经真实服务器验证）。
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:zerk_play/services/fnmusic/fn_music_api.dart';

/// http.Response 默认按 latin1 编码字符串体，中文直接抛 ArgumentError；
/// 服务器真身是 UTF-8，这里用 bytes 走 utf8。
http.Response ok([Object? data]) => http.Response.bytes(
    utf8.encode(jsonEncode({'code': 0, 'msg': '', 'data': data})),
    200,
    headers: {'content-type': 'application/json; charset=utf-8'});

http.Response err(int code, String msg) => http.Response.bytes(
    utf8.encode(jsonEncode({'code': code, 'msg': msg})),
    200,
    headers: {'content-type': 'application/json; charset=utf-8'});

FnMusicApi makeApi({
  required String base,
  required Future<http.Response> Function(http.Request request) handler,
  List<http.Request>? seen,
}) {
  final client = MockClient((request) async {
    seen?.add(request);
    return handler(request);
  });
  return FnMusicApi(baseUrl: base, client: client);
}

/// 与服务器一致的校验：按请求自身重算 authx，钉死「签名与请求一一对应」。
bool expectValidAuthx(http.Request request) {
  final header = request.headers['authx'];
  expect(header, isNotNull);
  final params = Uri.splitQueryString(header!);
  final expected = musicAuthx(request.method, request.url, request.body,
      nonce: params['nonce'], ts: params['timestamp']);
  expect(header, expected);
  return header == expected;
}

Map<String, Object?> decodeBody(http.Request request) => jsonDecode(request.body) as Map<String, Object?>;

/// 真实形状的歌曲 JSON（对齐官方前端的返回），多个用例复用。
const Map<String, Object?> songJson = {
  'guid': 'g1',
  'title': 'Song',
  'duration': 213000,
  'isFavorite': true,
  'artists': [
    {'guid': 'a1', 'name': '歌手A'},
    {'guid': 'a2', 'name': '歌手B'},
  ],
  'album': {'guid': 'al1', 'name': '专辑', 'coverId': 'album_cover1'},
  'coverId': '',
  'audioSpec': {
    'codec': 'flac',
    'bitrate': 987000,
    'sampleRate': 44100,
    'bitDepth': 16,
    'path': '/data/x.flac',
  },
  'year': 2024,
  'trackNo': 3,
  'discNo': 1,
  'createdAt': 1700000000000,
};

void main() {
  // ------------------------------------------------------ 纯函数

  group('normalizeMusicBase', () {
    test('裸地址补 http 与 /music', () {
      expect(normalizeMusicBase('192.168.1.10:5666'), 'http://192.168.1.10:5666/music');
    });
    test('去掉多余斜杠', () {
      expect(normalizeMusicBase('http://nas:5666///'), 'http://nas:5666/music');
    });
    test('已带 /music 的不再追加', () {
      expect(normalizeMusicBase('http://nas:5666/Music'), 'http://nas:5666/Music');
    });
    test('https 与子路径保留', () {
      expect(normalizeMusicBase('https://nas.example.com:5666/rev/music/'),
          'https://nas.example.com:5666/rev/music');
    });
    test('空串', () {
      expect(normalizeMusicBase('  '), '');
    });
  });

  group('cleanMusicCoverId', () {
    test('合法前缀保留', () {
      expect(cleanMusicCoverId('album_abc123'), 'album_abc123');
      expect(cleanMusicCoverId('Track_x'), 'Track_x');
    });
    test('裸 GUID / 空 / null 丢弃', () {
      expect(cleanMusicCoverId('d41d8cd98f00b204e9800998ecf8427e'), '');
      expect(cleanMusicCoverId(''), '');
      expect(cleanMusicCoverId(null), '');
    });
  });

  group('签名', () {
    test('GET 签排序后的原始 k=v 串', () {
      final uri = Uri.parse(
          'http://nas:5666/music/api/v1/album/list?sort=createdAt%2Cdesc&page=2&size=500');
      final payload = musicSignPayload('GET', uri, null);
      final expected = md5.convert(utf8.encode('page=2&size=500&sort=createdAt,desc')).toString();
      expect(payload, expected);
    });

    test('非 GET 签请求体原文', () {
      final uri = Uri.parse('http://nas:5666/music/api/v1/playlist/create');
      final body = '{"name":"我的歌单"}';
      expect(musicSignPayload('POST', uri, body), md5.convert(utf8.encode(body)).toString());
    });

    test('authx 头格式与 md5 拼接顺序', () {
      final uri = Uri.parse('http://nas:5666/music/api/v1/album/list?page=1');
      final payload = musicSignPayload('GET', uri, null);
      final header = musicAuthx('GET', uri, null, nonce: '654321', ts: '1700000000000');
      final sign = md5.convert(utf8.encode(
          [musicSignPrefix, uri.path, '654321', '1700000000000', payload, musicSignKey].join('_')));
      expect(header, 'nonce=654321&timestamp=1700000000000&sign=${sign.toString()}');
    });

    test('authx path 含 /music 前缀且逐请求可复算', () async {
      final seen = <http.Request>[];
      final api = makeApi(
        base: 'http://nas:5666',
        seen: seen,
        handler: (_) async => ok({'list': [], 'total': 0}),
      );
      await api.albumsPage();
      await api.createPlaylist('x');
      expect(seen.every(expectValidAuthx), isTrue);
      expect(seen[0].url.path, '/music/api/v1/album/list');
    });
  });

  // ------------------------------------------------------ 登录

  group('登录', () {
    test('password-login：sha256 密码 + deviceId，token 记入会话', () async {
      final seen = <http.Request>[];
      FnMusicApi? apiRef;
      final api = apiRef = makeApi(
        base: 'http://nas:5666',
        seen: seen,
        handler: (request) async {
          expect(request.method, 'POST');
          expect(request.url.path, '/music/api/v1/user/password-login');
          final body = decodeBody(request);
          expect(body['username'], 'demo');
          expect(body['password'],
              sha256.convert(utf8.encode('secret')).toString());
          expect(body['deviceId'], apiRef!.deviceId);
          expect((body['deviceId'] as String).length, 32);
          return ok({'userToken': 'tok-1', 'deviceId': 'device-from-server'});
        },
      );
      final token = await api.login('demo', 'secret');
      expect(token, 'tok-1');
      expect(api.token, 'tok-1');
      expect(api.deviceId, 'device-from-server');
      expect(api.canRelogin, isTrue);
    });

    test('登录后的请求带 music-token Cookie', () async {
      final seen = <http.Request>[];
      final api = makeApi(
        base: 'http://nas:5666',
        seen: seen,
        handler: (request) async {
          if (request.url.path.endsWith('password-login')) {
            return ok({'userToken': 'tok-1'});
          }
          expect(request.headers['cookie'], 'music-token=tok-1');
          return ok({'list': [], 'total': 0});
        },
      );
      await api.login('demo', 'secret');
      await api.albumsPage();
      expect(seen.last.headers['cookie'], 'music-token=tok-1');
    });

    test('auth-login（NAS OAuth 授权码）', () async {
      final api = makeApi(
        base: 'http://nas:5666',
        handler: (request) async {
          expect(request.url.path, '/music/api/v1/user/auth-login');
          expect(decodeBody(request)['code'], 'oauth-code');
          return ok({'userToken': 'tok-oauth'});
        },
      );
      expect(await api.loginWithOAuthCode('oauth-code'), 'tok-oauth');
    });

    test('code != 0 抛 FnMusicException 带 msg', () async {
      final api = makeApi(
        base: 'http://nas:5666',
        handler: (_) async => err(1000, '用户名或密码错误'),
      );
      await expectLater(api.login('demo', 'bad'), throwsA(isA<FnMusicException>()
          .having((e) => e.code, 'code', 1000)
          .having((e) => e.message, 'message', '用户名或密码错误')));
    });
  });

  group('token 失效静默重登', () {
    test('99999 → 重登一次 → 原请求重试成功', () async {
      final seen = <http.Request>[];
      var listCalls = 0;
      final api = makeApi(
        base: 'http://nas:5666',
        seen: seen,
        handler: (request) async {
          if (request.url.path.endsWith('password-login')) {
            return ok({'userToken': 'tok-fresh'});
          }
          if (request.url.path.endsWith('/album/list')) {
            listCalls++;
            if (listCalls == 1) return err(99999, 'please login again');
            return ok({'list': [], 'total': 0});
          }
          return err(-1, 'not mocked');
        },
      );
      await api.login('demo', 'secret');
      await api.albumsPage();
      expect(listCalls, 2);
      expect(api.token, 'tok-fresh');
      expect(seen.where((r) => r.url.path.endsWith('password-login')).length, 2);
    });

    test('并发请求共享同一次重登', () async {
      var listCalls = 0;
      var loginCalls = 0;
      final api = makeApi(
        base: 'http://nas:5666',
        handler: (request) async {
          if (request.url.path.endsWith('password-login')) {
            loginCalls++;
            return ok({'userToken': 'tok-fresh'});
          }
          listCalls++;
          // 每页第一次都被拒，重登后的重试放行。
          return listCalls <= 2 ? err(99999, 'please login again') : ok({'list': [], 'total': 0});
        },
      );
      await api.login('demo', 'secret');
      await Future.wait([api.albumsPage(), api.albumsPage()]);
      expect(loginCalls, 2); // 首次登录 + 共享的那次重登
      expect(listCalls, 4); // 两页各试两次
    });

    test('无保存密码（OAuth 模式）→ 抛 99999 不再重试', () async {
      final api = makeApi(
        base: 'http://nas:5666',
        handler: (request) async {
          if (request.url.path.endsWith('auth-login')) {
            return ok({'userToken': 'tok-oauth'});
          }
          return err(99999, 'please login again');
        },
      );
      await api.loginWithOAuthCode('c');
      await expectLater(api.albumsPage(),
          throwsA(isA<FnMusicException>().having((e) => e.code, 'code', 99999)));
    });
  });

  // ------------------------------------------------------ 映射

  group('数据映射', () {
    test('mapFnMusicSong', () {
      final s = mapFnMusicSong(songJson);
      expect(s.id, 'g1');
      expect(s.title, 'Song');
      expect(s.artist, '歌手A / 歌手B');
      expect(s.artistId, 'a1');
      expect(s.album, '专辑');
      expect(s.albumId, 'al1');
      // 歌曲自身 coverId 为空 → 回退专辑封面
      expect(s.coverId, 'album_cover1');
      expect(s.duration, 213.0);
      expect(s.favorite, isTrue);
      expect(s.codec, 'FLAC');
      expect(s.bitrate, 987);
      expect(s.sampleRate, 44100);
      expect(s.bitDepth, 16);
      expect(s.year, 2024);
      expect(s.trackNo, 3);
      expect(s.discNo, 1);
    });

    test('coverId 裸 GUID 被丢弃', () {
      final s = mapFnMusicSong({
        ...songJson,
        'coverId': 'd41d8cd98f00b204e9800998ecf8427e',
        'album': {'guid': 'al1', 'name': '专辑', 'coverId': 'd41d8cd98f00b204e9800998ecf8427e'},
      });
      expect(s.coverId, '');
    });

    test('audioSpec 缺失时 codec 回退扩展名', () {
      final s = mapFnMusicSong({
        ...songJson,
        'audioSpec': {'path': '/data/x.mp3'},
      });
      expect(s.codec, 'MP3');
    });

    test('mapFnMusicAlbum 从 releaseDate 取年份', () {
      final a = mapFnMusicAlbum({
        'guid': 'al1',
        'name': 'Album',
        'artists': [
          {'guid': 'a1', 'name': '歌手A'}
        ],
        'coverId': 'album_c',
        'releaseDate': '2023-07-01',
        'trackCount': 12,
      });
      expect(a.year, 2023);
      expect(a.artist, '歌手A');
      expect(a.trackCount, 12);
    });

    test('mapFnMusicArtist / mapFnMusicPlaylist', () {
      final ar = mapFnMusicArtist({'guid': 'a1', 'name': '歌手', 'albumCount': 3, 'trackCount': 40});
      expect(ar.albumCount, 3);
      final pl = mapFnMusicPlaylist({'guid': 'p1', 'name': '歌单', 'trackCount': 7});
      expect(pl.trackCount, 7);
      expect(pl.name, '歌单');
    });
  });

  // ------------------------------------------------------ 端点形状

  group('端点', () {
    test('albumsPage 首屏只拉一页', () async {
      final seen = <http.Request>[];
      final api = makeApi(
        base: 'http://nas:5666',
        seen: seen,
        handler: (request) async {
          expect(request.url.path, '/music/api/v1/album/list');
          expect(request.url.queryParameters['page'], '1');
          expect(request.url.queryParameters['size'], '24');
          expect(request.url.queryParameters['sort'], 'newTrackAddedAt,desc');
          return ok({
            'list': [
              {'guid': 'al1', 'name': 'A'},
            ],
            'total': 1,
          });
        },
      );
      final albums = await api.albumsPage();
      expect(albums, hasLength(1));
      expect(seen, hasLength(1));
    });

    test('fetchAll 翻页到 total 停', () async {
      final pages = <int, List<Object?>>{
        1: [
          {'guid': 'al1', 'name': 'A'},
          {'guid': 'al2', 'name': 'B'},
        ],
        2: [
          {'guid': 'al3', 'name': 'C'},
        ],
      };
      final api = makeApi(
        base: 'http://nas:5666',
        handler: (request) async {
          final page = int.parse(request.url.queryParameters['page']!);
          return ok({'list': pages[page] ?? <Object?>[], 'total': 3});
        },
      );
      final albums = await api.albums();
      expect(albums.map((a) => a.id), ['al1', 'al2', 'al3']);
    });

    test('search 三路并发分组返回', () async {
      final api = makeApi(
        base: 'http://nas:5666',
        handler: (request) async {
          expect(request.url.queryParameters['q'], '周杰伦');
          if (request.url.path.endsWith('search/track')) {
            return ok({'list': [songJson], 'total': 1});
          }
          if (request.url.path.endsWith('search/album')) {
            return ok({'list': [], 'total': 0});
          }
          if (request.url.path.endsWith('search/playlist')) {
            return ok({
              'list': [
                {'guid': 'pl1', 'name': '周杰伦精选', 'coverId': 'track_pl1', 'trackCount': 30, 'isDaily': true},
              ],
              'total': 1,
            });
          }
          return ok({'list': [], 'total': 0});
        },
      );
      final r = await api.search('周杰伦');
      expect(r.songs, hasLength(1));
      expect(r.albums, isEmpty);
      expect(r.artists, isEmpty);
      expect(r.playlists, hasLength(1));
      expect(r.playlists.first.isDaily, isTrue);
    });

    test('search 歌单接口挂了不影响歌曲结果', () async {
      final api = makeApi(
        base: 'http://nas:5666',
        handler: (request) async {
          if (request.url.path.endsWith('search/track')) {
            return ok({'list': [songJson], 'total': 1});
          }
          if (request.url.path.endsWith('search/playlist')) {
            return http.Response('server error', 500);
          }
          return ok({'list': [], 'total': 0});
        },
      );
      final r = await api.search('晴天');
      expect(r.songs, hasLength(1));
      expect(r.playlists, isEmpty);
    });

    test('playlists 全量翻页并解析 isDaily', () async {
      final api = makeApi(
        base: 'http://nas:5666',
        handler: (request) async {
          final page = request.url.queryParameters['page'];
          if (page == '1') {
            return ok({
              'list': [
                {'guid': 'p1', 'name': '每日推荐', 'coverId': 'track_p1', 'trackCount': 20, 'isDaily': true},
              ],
              'total': 2,
            });
          }
          return ok({
            'list': [
              {'guid': 'p2', 'name': '我建的', 'coverId': 'playlist_p2', 'trackCount': 3},
            ],
            'total': 2,
          });
        },
      );
      final list = await api.playlists();
      expect(list.map((p) => p.id), ['p1', 'p2']);
      expect(list[0].isDaily, isTrue);
      expect(list[1].isDaily, isFalse);
      expect(list[1].coverId, 'playlist_p2');
    });

    test('lyric 取第一个非空条目；全空或出错返回空串', () async {
      final api = makeApi(
        base: 'http://nas:5666',
        handler: (request) async {
          expect(request.url.path, '/music/api/v1/lyric/list');
          expect(request.url.queryParameters['trackGUID'], 'g1');
          return ok({
            'list': [
              {'content': '   '},
              {'content': '[00:01.00]第一行'},
            ],
          });
        },
      );
      expect(await api.lyric('g1'), '[00:01.00]第一行');
    });

    test('playlist CRUD 请求体形状', () async {
      final seen = <http.Request>[];
      final api = makeApi(
        base: 'http://nas:5666',
        seen: seen,
        handler: (_) async => ok(),
      );
      await api.createPlaylist('新歌单');
      await api.renamePlaylist('p1', '改名');
      await api.deletePlaylist('p1');
      await api.addToPlaylist('p1', ['g1', 'g2']);
      await api.removeFromPlaylist('p1', ['g1']);
      expect(decodeBody(seen[0]), {'name': '新歌单'});
      expect(decodeBody(seen[1]), {'guid': 'p1', 'name': '改名'});
      expect(decodeBody(seen[2]), {'guid': 'p1'});
      expect(decodeBody(seen[3]), {'guid': 'p1', 'trackGUIDs': ['g1', 'g2']});
      expect(decodeBody(seen[4]), {'guid': 'p1', 'trackGUIDs': ['g1']});
      expect(seen.map((r) => r.url.path), [
        '/music/api/v1/playlist/create',
        '/music/api/v1/playlist/update',
        '/music/api/v1/playlist/delete',
        '/music/api/v1/playlist/add-track',
        '/music/api/v1/playlist/remove-track',
      ]);
    });

    test('setFavorite 与播放事件上报', () async {
      final seen = <http.Request>[];
      final api = makeApi(
        base: 'http://nas:5666',
        seen: seen,
        handler: (_) async => ok(),
      );
      await api.setFavorite('g1', true);
      await api.setFavorite('g1', false);
      expect(seen[0].url.path, '/music/api/v1/favorite-track/create');
      expect(seen[1].url.path, '/music/api/v1/favorite-track/delete');
      expect(decodeBody(seen[0]), {'trackGUID': 'g1'});

      await api.reportPlay('g1', occurredAt: 1700000000000);
      final events = (decodeBody(seen[2])['events'] as List).first as Map;
      expect(events['eventType'], 'track_play');
      expect(events['occurredAt'], 1700000000000);
      expect((events['payload'] as Map)['trackGUID'], 'g1');
    });

    test('genreSongs GUID 空结果回退按名字查', () async {
      final api = makeApi(
        base: 'http://nas:5666',
        handler: (request) async {
          final g = request.url.queryParameters['genreGUID'];
          if (g == 'unknown-guid') return ok({'list': [], 'total': 0});
          return ok({'list': [songJson], 'total': 1});
        },
      );
      final r = await api.genreSongs('unknown-guid', name: '流行');
      expect(r, hasLength(1));
    });
  });

  // ------------------------------------------------------ 资源地址

  group('资源地址', () {
    test('coverUrl 带 size，空 coverId 返回空串', () {
      final api = FnMusicApi(baseUrl: 'http://nas:5666');
      expect(api.coverUrl('album_c', size: 600),
          'http://nas:5666/music/api/v1/static/cover?coverId=album_c&size=600');
      expect(api.coverUrl(''), '');
    });

    test('streamUri 与 streamHeaders（authx 按最终 URL 签）', () {
      final api = FnMusicApi(baseUrl: 'http://nas:5666')..token = 'tok-1';
      final uri = api.streamUri('g1');
      expect(uri.path, '/music/api/v1/track/stream');
      expect(uri.queryParameters['guid'], 'g1');
      final headers = api.streamHeaders(uri);
      expect(headers['Cookie'], 'music-token=tok-1');
      expect(headers['User-Agent'], isNotEmpty);
      final params = Uri.splitQueryString(headers['authx']!);
      expect(params['nonce'], isNotNull);
      // 用请求头里的 nonce/ts 复算，必须与最终 URL 的签名一致
      expect(
        headers['authx'],
        musicAuthx('GET', uri, null, nonce: params['nonce'], ts: params['timestamp']),
      );
    });
  });
}
