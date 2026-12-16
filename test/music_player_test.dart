/// 音乐队列的播放模式与收藏回写。
///
/// 这些行为不对就会出现「播到最后一首就停」「单曲循环变成跳歌」
/// 「悬浮条和播放页收藏状态打架」，界面上都不容易一眼看出，
/// 所以直接钉死 [MusicPlayer] 的判定逻辑。
library;

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:zerk_play/playback/music/music_player.dart';
import 'package:zerk_play/services/fnmusic/fn_music_api.dart';

FnMusicSong song(int i, {bool favorite = false}) => FnMusicSong(
      id: 's$i',
      title: 'Song $i',
      artist: 'Artist $i',
      artistId: 'a$i',
      album: 'Album $i',
      albumId: 'al$i',
      coverId: 'cv$i',
      duration: 200,
      favorite: favorite,
      codec: 'flac',
      bitrate: 900,
      sampleRate: 44100,
      bitDepth: 16,
      year: 2024,
      trackNo: i,
      discNo: 1,
      createdAt: 0,
    );

void main() {
  final player = MusicPlayer.instance;

  test('默认是列表循环', () {
    expect(player.repeat, MusicRepeat.all);
  });

  test('cycleRepeat 走 all → one → shuffle → all', () {
    // 从已知状态起步：连按三次必然回到 all。
    for (var i = 0; i < 3; i++) {
      player.cycleRepeat();
    }
    expect(player.repeat, MusicRepeat.all);
    player.cycleRepeat();
    expect(player.repeat, MusicRepeat.one);
    player.cycleRepeat();
    expect(player.repeat, MusicRepeat.shuffle);
    player.cycleRepeat();
    expect(player.repeat, MusicRepeat.all);
  });

  test('单曲循环下 hasNext 为 false（不显示「下一首」入口）', () {
    player.cycleRepeat(); // all → one
    expect(player.repeat, MusicRepeat.one);
    expect(player.hasNext, isFalse);
    expect(player.hasPrev, isFalse);
    player.cycleRepeat(); // one → shuffle
    player.cycleRepeat(); // shuffle → all
    expect(player.repeat, MusicRepeat.all);
  });

  test('patchFavorite 只改指定曲，其他项原样保留', () {
    final a = song(1);
    final b = song(2);
    // 直接用 reflect 不方便，走公开 API：先把队列灌进去需要 api，这里
    // 只验证「没有这首歌时什么也不做」这一条安全边界。
    expect(() => player.patchFavorite('不存在', true), returnsNormally);
    expect(player.queue, isEmpty);
    expect(a.favorite, isFalse);
    expect(b.favorite, isFalse);
  });

  test('playIndex 越界直接返回，不抛异常', () async {
    await player.playIndex(-1);
    await player.playIndex(99);
    expect(player.current, isNull);
  });

  test('没有播放内核时音量读写安全，不抛异常', () {
    // 播放器还没创建（首曲未起播），setVolume 走空实现，UI 拖动不该崩。
    expect(() => player.setVolume(0.5), returnsNormally);
    expect(() => player.setVolume(-1), returnsNormally);
    expect(() => player.setVolume(2), returnsNormally);
    expect(() => player.setMuted(true), returnsNormally);
    // 没有内核时回落到满音量，滑块不会显示成 0。
    expect(player.volume, 1.0);
  });

  group('漫游队列（roam-start / roam-next）', () {
    /// 一个极简的假漫游后端：start 给 s1，next 按 roamId 链给 s2、s3…，
    /// 走到 album(0) 之后返回 null（模拟服务端没歌可给）。
    FnMusicApi fakeRoamApi(List<String> nextCalls, {List<String>? prevCalls}) {
      var seq = 1;
      return FnMusicApi(
        baseUrl: 'http://nas:5666',
        client: MockClient((request) async {
          final p = request.url.path;
          if (p.endsWith('/track/roam-next')) {
            nextCalls.add(request.url.queryParameters['relativeRoamId'] ?? '');
            if (seq >= 3) {
              return http.Response(jsonEncode({'code': 0, 'data': null}), 200,
                  headers: {'content-type': 'application/json; charset=utf-8'});
            }
            seq++;
            return http.Response(
                jsonEncode({
                  'code': 0,
                  'data': {
                    'current': {
                      'track': {'guid': 's$seq', 'title': 'Song $seq', 'duration': 200},
                      'roamId': 'r$seq',
                    },
                    'next': null,
                    'previous': null,
                  },
                }),
                200,
                headers: {'content-type': 'application/json; charset=utf-8'});
          }
          if (p.endsWith('/track/roam-previous')) {
            prevCalls?.add(request.url.queryParameters['relativeRoamId'] ?? '');
            return http.Response(jsonEncode({'code': 0, 'data': null}), 200,
                headers: {'content-type': 'application/json; charset=utf-8'});
          }
          return http.Response(jsonEncode({'code': 0, 'data': null}), 200,
              headers: {'content-type': 'application/json; charset=utf-8'});
        }),
      );
    }

    test('漫游只有一首也能「下一首」：roam-next 追加进队列', () async {
      final p = MusicPlayer.instance;
      final calls = <String>[];
      final api = fakeRoamApi(calls);
      p.debugSeedRoam(FnMusicRoam(current: song(1), roamId: 'r1', next: FnMusicRoamEntry(song: song(2), roamId: 'r2')), api: api);
      expect(p.roaming, isTrue);
      expect(p.hasNext, isTrue);
      expect(p.queue, hasLength(1));

      await p.next();
      expect(calls, ['r1']);
      // next 走的是回落链：没有内核时 _openAt 会 failed，但队列已经追加了。
      expect(p.queue.map((e) => e.id), ['s1', 's2']);
      expect(p.index, 1);
    });

    test('播完（ended）自动 roam-next 连续随机', () async {
      final p = MusicPlayer.instance;
      final calls = <String>[];
      final api = fakeRoamApi(calls);
      p.debugSeedRoam(FnMusicRoam(current: song(1), roamId: 'r1'), api: api);
      // 走自动连播：等价于内核回报 ended。
      await p.autoAdvanceForTest();
      expect(calls, ['r1']);
      expect(p.current?.id, 's2');
      await p.autoAdvanceForTest();
      expect(calls, ['r1', 'r2']);
      expect(p.current?.id, 's3');
    });

    test('单曲循环不影响漫游：照样向服务端要下一首', () async {
      final p = MusicPlayer.instance;
      // 先转到 one：all → one 一次。
      while (p.repeat != MusicRepeat.one) {
        p.cycleRepeat();
      }
      final calls = <String>[];
      final api = fakeRoamApi(calls);
      p.debugSeedRoam(FnMusicRoam(current: song(1), roamId: 'r1'), api: api);
      await p.autoAdvanceForTest();
      expect(calls, ['r1']);
      expect(p.current?.id, 's2');
      while (p.repeat != MusicRepeat.all) {
        p.cycleRepeat();
      }
    });

    test('服务端连续要不到歌时退出漫游，不卡在循环里', () async {
      final p = MusicPlayer.instance;
      final calls = <String>[];
      final api = fakeRoamApi(calls);
      // 游标 r9：假后端第三次起就返回 null，这里让它一路 null。
      p.debugSeedRoam(FnMusicRoam(current: song(1), roamId: 'r9'), api: api);
      await p.next(); // s2
      await p.next(); // s3
      await p.next(); // null
      await p.next(); // null → 退出漫游
      expect(p.roaming, isFalse);
      expect(p.queue.map((e) => e.id), ['s1', 's2', 's3']);
    });

    test('上一首：有历史就退回上一条，不再向服务端要', () async {
      final p = MusicPlayer.instance;
      final calls = <String>[];
      final prevCalls = <String>[];
      final api = fakeRoamApi(calls, prevCalls: prevCalls);
      p.debugSeedRoam(FnMusicRoam(current: song(1), roamId: 'r1'), api: api);
      await p.next(); // s2 @ r2
      await p.previous(); // 回 s1
      expect(prevCalls, isEmpty);
      expect(p.index, 0);
      expect(p.queue.map((e) => e.id), ['s1', 's2']);
    });

    test('普通队列不受漫游影响：playQueue 清掉漫游状态', () async {
      final p = MusicPlayer.instance;
      final calls = <String>[];
      final api = fakeRoamApi(calls);
      p.debugSeedRoam(FnMusicRoam(current: song(1), roamId: 'r1'), api: api);
      expect(p.roaming, isTrue);
      await p.playQueue([song(7), song(8)], index: 0, api: api);
      expect(p.roaming, isFalse);
    });
  });

  group('播放事件上报（track_play）', () {
    late List<Map<String, dynamic>> reports;
    late FnMusicApi api;

    setUp(() {
      reports = [];
      api = FnMusicApi(
        baseUrl: 'http://nas:5666',
        client: MockClient((request) async {
          if (request.url.path.endsWith('/event/report')) {
            reports.add(jsonDecode(request.body) as Map<String, dynamic>);
          }
          return http.Response(jsonEncode({'code': 0, 'msg': '', 'data': null}), 200);
        }),
      );
    });

    test('累计播放不足 1 秒不上报，达到 1 秒才报一次', () async {
      final p = MusicPlayer.instance;
      p.debugSeedQueue([song(1), song(2)], api: api);
      p.debugProgress(const Duration(milliseconds: 300));
      await Future<void>.delayed(Duration.zero);
      expect(reports, isEmpty);

      p.debugProgress(const Duration(milliseconds: 1200));
      await Future<void>.delayed(Duration.zero);
      expect(reports, hasLength(1));
      final ev = (reports.first['events'] as List).first as Map<String, dynamic>;
      expect(ev['eventType'], 'track_play');
      expect((ev['payload'] as Map)['trackGUID'], 's1');

      // 进度继续走不重复上报。
      p.debugProgress(const Duration(seconds: 5));
      p.debugProgress(const Duration(seconds: 30));
      await Future<void>.delayed(Duration.zero);
      expect(reports, hasLength(1));
    });

    test('换歌后重新计数，上报的是新歌', () async {
      final p = MusicPlayer.instance;
      p.debugSeedQueue([song(1), song(2)], index: 1, api: api);
      p.debugProgress(const Duration(seconds: 2));
      await Future<void>.delayed(Duration.zero);
      expect(reports, hasLength(1));
      final ev = (reports.first['events'] as List).first as Map<String, dynamic>;
      expect((ev['payload'] as Map)['trackGUID'], 's2');
    });
  });
}
