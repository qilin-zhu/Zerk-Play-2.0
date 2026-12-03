import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zerk_play/playback/danmaku/danmaku_api.dart';
import 'package:zerk_play/playback/danmaku/danmaku_session.dart';
import 'package:zerk_play/playback/danmaku/danmaku_settings.dart';
import 'package:zerk_play/playback/danmaku/danmaku_source.dart';
import 'package:zerk_play/playback/media3/osd_model.dart';
import 'package:zerk_play/playback/player_backend.dart';

/// The player keeps one [DanmakuSession] for the whole playback: auto-advance
/// only rewrites the OSD title/subtitle. These tests pin down that the session
/// follows the episode instead of staying on the one it first matched.

OsdModel _model() => OsdModel(
      state: ValueNotifier(const PlayerState()),
      send: (String name, [String? arg]) {},
      togglePause: () {},
      seekTo: (Duration position) {},
    );

DanmakuSession _session(OsdModel model) {
  final session = DanmakuSession(model);
  session.settings = const DanmakuSettings(
    enabled: true,
    sources: [DanmakuSource(id: 'test', name: 'test', server: 'http://127.0.0.1:9321')],
  );
  return session;
}

void _episode(OsdModel model, String subtitle) =>
    model.handle('state', {'phase': 'playing', 'title': '玫瑰战争', 'subtitle': subtitle});

List<DanmakuComment> _one(String text) =>
    [DanmakuComment(time: const Duration(seconds: 3), text: text)];

void main() {
  test('自动连播换集后重新匹配，旧弹幕不会留在屏幕上', () async {
    final model = _model();
    final session = _session(model);
    final asked = <String>[];
    session.fetchStub = (source, name) async {
      asked.add(name);
      return (title: name, list: _one(name));
    };

    _episode(model, 'S1 · E5  夜王');
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(asked, ['玫瑰战争 S01E05']);
    expect(session.comments.single.text, '玫瑰战争 S01E05');

    // 播放中 state 每秒推好几次：防抖不能因此一直被推迟。
    for (var i = 0; i < 6; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 120));
      _episode(model, 'S1 · E5  夜王');
    }
    expect(asked, ['玫瑰战争 S01E05']);

    _episode(model, 'S1 · E6  黎明');
    // 切集瞬间先把上一集清掉，而不是等新集回来才换。
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(asked, ['玫瑰战争 S01E05', '玫瑰战争 S01E06']);
    expect(session.comments.single.text, '玫瑰战争 S01E06');
    expect(session.status, DanmakuStatus.ready);

    session.dispose();
    model.dispose();
  });

  test('上一集迟到的结果不会盖掉新集', () async {
    final model = _model();
    final session = _session(model);
    session.fetchStub = (source, name) async {
      if (name.endsWith('E05')) {
        await Future<void>.delayed(const Duration(milliseconds: 900));
        return (title: 'E5', list: _one('E5'));
      }
      return (title: 'E6', list: _one('E6'));
    };

    _episode(model, 'S1 · E5  夜王');
    await Future<void>.delayed(const Duration(milliseconds: 450)); // E5 的请求已在飞
    _episode(model, 'S1 · E6  黎明');
    await Future<void>.delayed(const Duration(milliseconds: 600));
    expect(session.comments.single.text, 'E6');

    // 等 E5 的慢响应回来，它必须被丢弃。
    await Future<void>.delayed(const Duration(milliseconds: 900));
    expect(session.comments.single.text, 'E6');

    session.dispose();
    model.dispose();
  });

  test('切集瞬间只有剧名、还没有集号时不拿裸名去匹配', () async {
    final model = _model();
    final session = _session(model);
    final asked = <String>[];
    session.fetchStub = (source, name) async {
      asked.add(name);
      return (title: name, list: _one(name));
    };

    _episode(model, 'S1 · E5  夜王');
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(asked, ['玫瑰战争 S01E05']);

    // subtitle 还没跟上：这时用「玫瑰战争」去匹配会命中同名电影。
    _episode(model, '');
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(asked, ['玫瑰战争 S01E05']);

    _episode(model, 'S1 · E6  黎明');
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(asked.last, '玫瑰战争 S01E06');
    expect(session.comments.single.text, '玫瑰战争 S01E06');

    session.dispose();
    model.dispose();
  });

  test('手动选集后锁定整部剧，换集按同一番顺延', () async {
    final model = _model();
    final session = _session(model);
    final asked = <String>[];
    session.fetchStub = (source, name) async {
      asked.add(name);
      return (title: name, list: _one(name));
    };
    session.episodesStub = (anime) async => [
          for (var i = 1; i <= 12; i++)
            DanmakuEpisode(id: 1000 + i, title: '第 $i 集', number: i, sourceId: anime.sourceId),
        ];
    session.commentsStub = (source, id) async => _one('ep$id');

    _episode(model, 'S1 · E05  夜王');
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(asked, ['玫瑰战争 S01E05']);

    // 手动选「第 5 集」：从这一刻起跟的是这个番，而不是 OSD 上的标题。
    final ok = await session.loadEpisode(
      const DanmakuEpisode(id: 1005, title: '第 5 集', number: 5, sourceId: 'test'),
      anime: const DanmakuAnime(id: 77, title: '玫瑰战争', sourceId: 'test'),
    );
    expect(ok, isTrue);
    expect(session.following, isTrue);
    expect(session.comments.single.text, 'ep1005');

    _episode(model, 'S1 · E06  黎明');
    await Future<void>.delayed(const Duration(milliseconds: 500));
    // 关键：没有再拿 OSD 标题去匹配，而是直接取这个番的第 6 集。
    expect(asked, ['玫瑰战争 S01E05']);
    expect(session.comments.single.text, 'ep1006');
    expect(session.status, DanmakuStatus.ready);

    session.dispose();
    model.dispose();
  });

  test('跟片记住「库里的集 ↔ 弹幕源的集」的偏移', () async {
    final model = _model();
    final session = _session(model);
    final asked = <String>[];
    session.fetchStub = (source, name) async {
      asked.add(name);
      return (title: name, list: _one(name));
    };
    session.episodesStub = (anime) async => [
          for (var i = 1; i <= 12; i++)
            DanmakuEpisode(id: 2000 + i, title: '第 $i 集', number: i, sourceId: anime.sourceId),
        ];
    session.commentsStub = (source, id) async => _one('ep$id');

    _episode(model, 'S1 · E05  夜王');
    await Future<void>.delayed(const Duration(milliseconds: 500));

    // 弹幕源少了两集开头：库里的 E05 其实是它的第 3 集。
    await session.loadEpisode(
      const DanmakuEpisode(id: 2003, title: '第 3 集', number: 3, sourceId: 'test'),
      anime: const DanmakuAnime(id: 88, title: '玫瑰战争', sourceId: 'test'),
    );
    _episode(model, 'S1 · E06  黎明');
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(session.comments.single.text, 'ep2004');
    expect(asked, ['玫瑰战争 S01E05']);

    session.dispose();
    model.dispose();
  });

  test('跟片时这一集不存在就回退到按标题匹配', () async {
    final model = _model();
    final session = _session(model);
    final asked = <String>[];
    session.fetchStub = (source, name) async {
      asked.add(name);
      return (title: name, list: _one(name));
    };
    // 弹幕源只有 5 集，库里却有第 6 集。
    session.episodesStub = (anime) async => [
          for (var i = 1; i <= 5; i++)
            DanmakuEpisode(id: 3000 + i, title: '第 $i 集', number: i, sourceId: anime.sourceId),
        ];
    session.commentsStub = (source, id) async => _one('ep$id');

    _episode(model, 'S1 · E05  夜王');
    await Future<void>.delayed(const Duration(milliseconds: 500));
    await session.loadEpisode(
      const DanmakuEpisode(id: 3005, title: '第 5 集', number: 5, sourceId: 'test'),
      anime: const DanmakuAnime(id: 99, title: '玫瑰战争', sourceId: 'test'),
    );
    expect(session.following, isTrue);

    _episode(model, 'S1 · E06  黎明');
    await Future<void>.delayed(const Duration(milliseconds: 600));
    expect(session.following, isFalse);
    expect(asked, ['玫瑰战争 S01E05', '玫瑰战争 S01E06']);
    expect(session.comments.single.text, '玫瑰战争 S01E06');

    session.dispose();
    model.dispose();
  });
}
