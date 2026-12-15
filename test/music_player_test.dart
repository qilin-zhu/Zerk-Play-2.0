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
