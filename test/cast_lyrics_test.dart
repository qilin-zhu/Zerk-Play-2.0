/// 投屏音频歌词匹配（方案 2）：DLNA 元数据 → 飞牛曲库搜索 → 歌词接口。
library;

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:zerk_play/playback/dlna/cast_lyrics.dart';
import 'package:zerk_play/services/dlna/didl.dart';
import 'package:zerk_play/services/fnmusic/fn_music_api.dart';

http.Response _ok([Object? data]) => http.Response.bytes(
      utf8.encode(jsonEncode({'code': 0, 'msg': '', 'data': data})),
      200,
      headers: {'content-type': 'application/json; charset=utf-8'},
    );

FnMusicSong _song(
  String id,
  String title,
  String artist, {
  String album = '',
  double duration = 200,
}) =>
    mapFnMusicSong({
      'guid': id,
      'title': title,
      'coverId': 'c_$id',
      'duration': (duration * 1000).round(),
      'artists': [
        {'guid': 'a_$id', 'name': artist},
      ],
      'album': {'guid': 'al_$id', 'name': album},
    });

DidlMeta _meta(String title, {String? artist, String? album, Duration? duration, bool audio = true}) =>
    DidlMeta(title: title, artist: artist, album: album, duration: duration, isAudio: audio);

/// 假飞牛接口：按搜索词返回歌曲，按曲目 id 返回歌词。
FnMusicApi _api({
  required List<Map<String, Object?>> Function(String q) search,
  Map<String, String> lyrics = const {},
  List<String>? log,
  bool fail = false,
}) {
  final client = MockClient((request) async {
    log?.add('${request.url.path}?${request.url.query}');
    if (fail) return http.Response('server error', 500);
    final path = request.url.path;
    if (path.endsWith('/search/track')) {
      final q = request.url.queryParameters['q'] ?? '';
      final list = search(q);
      return _ok({'list': list, 'total': list.length});
    }
    if (path.endsWith('/search/playlist')) {
      return _ok({'list': [], 'total': 0});
    }
    if (path.contains('/search/')) {
      return _ok({'list': [], 'total': 0});
    }
    if (path.endsWith('/lyric/list')) {
      final id = request.url.queryParameters['trackGUID'] ?? '';
      final content = lyrics[id] ?? '';
      return _ok({
        'list': [
          if (content.isNotEmpty) {'content': content},
        ],
      });
    }
    return _ok({'list': [], 'total': 0});
  });
  return FnMusicApi(baseUrl: 'http://music.test:5666', client: client);
}

Map<String, Object?> _json(FnMusicSong s) => {
      'guid': s.id,
      'title': s.title,
      'coverId': s.coverId,
      'duration': (s.duration * 1000).round(),
      'artists': [
        {'guid': s.artistId, 'name': s.artist},
      ],
      'album': {'guid': s.albumId, 'name': s.album},
    };

void main() {
  group('相似度与评分', () {
    test('歌名：完全一致 1；括号版本标注剥掉后一致；明显不像的被拒', () {
      expect(CastLyricResolver.titleSimilarity('晴天', '晴天'), 1.0);
      expect(CastLyricResolver.titleSimilarity('晴天 (Live)', '晴天'), 1.0);
      expect(CastLyricResolver.titleSimilarity('晴天（电影主题曲）', '晴天'), 1.0);
      expect(CastLyricResolver.titleSimilarity('晴天', '晴天娃娃'), lessThan(0.78));
      expect(CastLyricResolver.titleSimilarity('七里香', '晴天'), lessThan(0.78));
      // 全角/大小写/标点归一
      expect(CastLyricResolver.titleSimilarity('Ｌｏｖｅ Ｓｔｏｒｙ', 'love story'), 1.0);
    });

    test('歌手：任意一位对上就算可信，完全对不上为 0', () {
      expect(CastLyricResolver.artistSimilarity('周杰伦', '周杰伦'), 1.0);
      expect(CastLyricResolver.artistSimilarity('周杰伦', '周杰伦 / 费玉清'), greaterThanOrEqualTo(0.7));
      expect(CastLyricResolver.artistSimilarity('周杰伦 / 费玉清', '周杰伦'), greaterThanOrEqualTo(0.5));
      expect(CastLyricResolver.artistSimilarity('周杰伦', '林俊杰'), 0);
    });

    test('评分：歌名+歌手对得上才入选；同名不同歌手拒绝；时长用于挑版本', () {
      final meta = _meta('晴天', artist: '周杰伦', album: '叶惠美', duration: const Duration(minutes: 4, seconds: 29));
      final right = _song('t1', '晴天', '周杰伦', album: '叶惠美', duration: 269);
      final wrongArtist = _song('t2', '晴天', '林俊杰', album: '叶惠美', duration: 269);
      final otherTitle = _song('t3', '晴天娃娃', '周杰伦', album: '叶惠美', duration: 269);

      expect(CastLyricResolver.scoreSong(right, meta), isNotNull);
      expect(CastLyricResolver.scoreSong(wrongArtist, meta), isNull);
      expect(CastLyricResolver.scoreSong(otherTitle, meta), isNull);

      final live = _song('t4', '晴天', '周杰伦', album: '演唱会', duration: 320);
      final ranked = CastLyricResolver.rankSongs([live, right], meta);
      expect(ranked.map((s) => s.id).toList(), ['t1', 't4']);
    });

    test('没有歌手元数据时，歌名必须几乎一致才接受', () {
      final meta = _meta('晴天');
      expect(CastLyricResolver.scoreSong(_song('t1', '晴天', '任何人'), meta), isNotNull);
      expect(CastLyricResolver.scoreSong(_song('t2', '晴天娃娃', '任何人'), meta), isNull);
    });

    test('rankSongs 去掉重复曲目并按分数降序', () {
      final meta = _meta('晴天', artist: '周杰伦', album: '叶惠美', duration: const Duration(minutes: 4, seconds: 29));
      final a = _song('t1', '晴天', '周杰伦', album: '叶惠美', duration: 269);
      final b = _song('t2', '晴天', '周杰伦', album: '精选集', duration: 280);
      final ranked = CastLyricResolver.rankSongs([b, a, a], meta);
      expect(ranked.map((s) => s.id).toList(), ['t1', 't2']);
    });
  });

  group('CastLyricResolver.resolve', () {
    test('先搜「歌名 歌手」，命中后取 LRC 解析成时间轴', () async {
      final log = <String>[];
      final t1 = _song('t1', '晴天', '周杰伦', album: '叶惠美', duration: 269);
      final api = _api(
        search: (q) {
          log.add('q=$q');
          return q == '晴天 周杰伦' ? [_json(t1)] : const [];
        },
        lyrics: {'t1': '[00:00.00]第一句\n[00:05.50]第二句\n[00:10.00]第三句'},
        log: log,
      );
      final r = await CastLyricResolver(api).resolve(
        _meta('晴天', artist: '周杰伦', album: '叶惠美', duration: const Duration(minutes: 4, seconds: 29)),
      );
      expect(r, isNotNull);
      expect(r!.trackId, 't1');
      expect(r.lines.map((l) => l.text).toList(), ['第一句', '第二句', '第三句']);
      expect(r.lines[1].time, const Duration(seconds: 5, milliseconds: 500));
      // 第一次搜索就命中，不该再多打一次只搜歌名的请求。
      expect(log.where((e) => e.startsWith('q=')).toList(), ['q=晴天 周杰伦']);
      expect(log.any((e) => e.contains('/lyric/list') && e.contains('trackGUID=t1')), isTrue);

      api.close();
    });

    test('带歌手的搜索没结果时退回只搜歌名', () async {
      final log = <String>[];
      final t1 = _song('t1', '晴天', '周杰伦');
      final api = _api(
        search: (q) {
          log.add('q=$q');
          return q == '晴天' ? [_json(t1)] : const [];
        },
        lyrics: {'t1': '[00:00.00]第一句'},
        log: log,
      );
      final r = await CastLyricResolver(api).resolve(_meta('晴天', artist: '周杰伦'));
      expect(r, isNotNull);
      expect(log.where((e) => e.startsWith('q=')).toList(), ['q=晴天 周杰伦', 'q=晴天']);
      api.close();
    });

    test('歌手字段是歌词导致匹配失败时，退回纯歌名重试仍能找回歌词', () async {
      final log = <String>[];
      final t1 = _song('t1', '晴天', '周杰伦');
      final api = _api(
        search: (q) {
          log.add('q=$q');
          return q == '晴天' ? [_json(t1)] : const [];
        },
        lyrics: {'t1': '[00:00.00]第一句'},
        log: log,
      );
      final r = await CastLyricResolver(api).resolve(_meta('晴天', artist: '故事的小黄花'));
      expect(r, isNotNull);
      expect(r!.lines.single.text, '第一句');
      expect(r.artist, '周杰伦');
      api.close();
    });

    test('最像的那首没歌词时换下一首候选', () async {      final best = _song('t1', '晴天', '周杰伦', album: '叶惠美', duration: 269);
      final second = _song('t2', '晴天', '周杰伦', album: '精选集', duration: 280);
      final api = _api(
        search: (q) => q == '晴天' ? [_json(best), _json(second)] : const [],
        lyrics: {'t2': '[00:00.00]第二首的歌词'},
      );
      final r = await CastLyricResolver(api).resolve(
        _meta('晴天', artist: '周杰伦', album: '叶惠美', duration: const Duration(minutes: 4, seconds: 29)),
      );
      expect(r, isNotNull);
      expect(r!.trackId, 't2');
      expect(r.lines.single.text, '第二首的歌词');
      api.close();
    });

    test('没有时间轴的歌词原文保留为 plain，不当成空', () async {
      final t1 = _song('t1', '晴天', '周杰伦');
      final api = _api(
        search: (q) => [_json(t1)],
        lyrics: {'t1': '这是一段没有时间轴的纯文本歌词\n第二行'},
      );
      final r = await CastLyricResolver(api).resolve(_meta('晴天', artist: '周杰伦'));
      expect(r, isNotNull);
      expect(r!.lines, isEmpty);
      expect(r.plain, contains('纯文本歌词'));
      expect(r.isEmpty, isFalse);
      api.close();
    });

    test('匹配不到 / 歌词为空 / 接口出错都返回 null，不抛异常', () async {
      final other = _song('t9', '七里香', '周杰伦');
      final noMatch = _api(search: (q) => [_json(other)]);
      expect(await CastLyricResolver(noMatch).resolve(_meta('晴天', artist: '周杰伦')), isNull);
      noMatch.close();

      final t1 = _song('t1', '晴天', '周杰伦');
      final noLyric = _api(search: (q) => [_json(t1)]);
      expect(await CastLyricResolver(noLyric).resolve(_meta('晴天', artist: '周杰伦')), isNull);
      noLyric.close();

      final broken = _api(search: (q) => const [], fail: true);
      expect(await CastLyricResolver(broken).resolve(_meta('晴天', artist: '周杰伦')), isNull);
      broken.close();

      expect(await CastLyricResolver(null).resolve(_meta('晴天', artist: '周杰伦')), isNull);
      final ok = _api(search: (q) => [_json(t1)]);
      expect(await CastLyricResolver(ok).resolve(const DidlMeta()), isNull);
      ok.close();
    });

    test('resolveCover 只取封面：候选歌没歌词也返回封面；找不到/无 api 返回空串', () async {
      final t1 = _song('t1', '晴天', '周杰伦');
      final api = _api(search: (q) => q == '晴天 周杰伦' ? [_json(t1)] : const []);
      final cover = await CastLyricResolver(api).resolveCover(_meta('晴天', artist: '周杰伦'));
      expect(cover, contains('/api/v1/static/cover'));
      expect(cover, contains('size=1600'));
      // 搜索有结果但没有一首能按歌名/歌手通过评分时，默认退回第一首的封面。
      final other = _song('t9', '七里香', '周杰伦');
      final raw = _api(search: (q) => [_json(other)]);
      expect(
        await CastLyricResolver(raw).resolveCover(_meta('晴天', artist: '周杰伦')),
        contains('coverId=c_t9'),
      );
      // 搜索完全没结果 / 没 api / 没标题才返回空串。
      final none = _api(search: (q) => const []);
      expect(await CastLyricResolver(none).resolveCover(_meta('晴天', artist: '周杰伦')), '');
      expect(await CastLyricResolver(null).resolveCover(_meta('晴天', artist: '周杰伦')), '');
      expect(await CastLyricResolver(api).resolveCover(const DidlMeta()), '');
      api.close();
      raw.close();
      none.close();
    });
  });
}
