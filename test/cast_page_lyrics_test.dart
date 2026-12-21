/// 投屏页歌词接入（方案 2）：DLNA 元数据 → 飞牛曲库 → 歌词接口 → 页面显示。
library;

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:zerk_play/l10n/l10n.dart';
import 'package:zerk_play/playback/dlna/cast_page.dart';
import 'package:zerk_play/playback/dlna/cast_player.dart';
import 'package:zerk_play/services/fnmusic/fn_music_api.dart';

http.Response _ok([Object? data]) => http.Response.bytes(
      utf8.encode(jsonEncode({'code': 0, 'msg': '', 'data': data})),
      200,
      headers: {'content-type': 'application/json; charset=utf-8'},
    );

Map<String, Object?> _track(String id, String title, String artist, String album, double duration) => {
      'guid': id,
      'title': title,
      'duration': (duration * 1000).round(),
      'artists': [
        {'guid': 'a_$id', 'name': artist},
      ],
      'album': {'guid': 'al_$id', 'name': album},
    };

FnMusicApi _mockApi({
  required Map<String, List<Map<String, Object?>>> byQuery,
  required Map<String, String> lyrics,
  required List<Uri> requests,
}) {
  final client = MockClient((request) async {
    requests.add(request.url);
    final path = request.url.path;
    if (path.endsWith('/search/track')) {
      final q = request.url.queryParameters['q'] ?? '';
      final list = byQuery[q] ?? const [];
      return _ok({'list': list, 'total': list.length});
    }
    if (path.contains('/search/')) return _ok({'list': [], 'total': 0});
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

Future<void> _pump(WidgetTester tester, Widget home) async {
  tester.view.physicalSize = const Size(2560, 1920);
  tester.view.devicePixelRatio = 2.0;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(
    locale: const Locale('zh'),
    supportedLocales: L10n.supportedLocales,
    localizationsDelegates: L10n.localizationsDelegates,
    home: home,
  ));
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('投屏音频：按标题/歌手搜飞牛曲库并显示 LRC，卡片显示歌手与专辑', (tester) async {
    final requests = <Uri>[];
    final api = _mockApi(
      byQuery: {
        '晴天 周杰伦': [_track('t1', '晴天', '周杰伦', '叶惠美', 269)],
      },
      lyrics: {
        't1': '[00:00.00]第一句歌词\n[00:05.00]正在唱的这句\n[00:10.00]下一句歌词',
      },
      requests: requests,
    );
    final cast = DlnaCast(acceptInvalidCertificates: false);
    cast.now.value = DlnaCastInfo(
      uri: Uri.parse('http://192.168.1.9/music/song.mp3'),
      title: '晴天',
      artist: '周杰伦',
      album: '叶惠美',
      duration: const Duration(minutes: 4, seconds: 29),
      isAudio: true,
    );
    addTearDown(() async {
      await cast.dispose();
      api.close();
    });

    await _pump(
      tester,
      DlnaCastPage(cast: cast, sourceName: 'Pixel 9', music: api, onExit: () {}),
    );

    expect(find.text('晴天'), findsOneWidget, reason: '左上卡片标题');
    expect(find.text('周杰伦 · 叶惠美'), findsOneWidget, reason: '卡片显示歌手 · 专辑');
    expect(find.text('第一句歌词'), findsOneWidget, reason: '歌词应显示在中央');
    expect(tester.widget<Text>(find.text('第一句歌词')).style!.fontWeight, FontWeight.w700);
    expect(find.text('正在打开…'), findsNothing, reason: '已有歌词时不再叠加载中占位');
    // 先搜「歌名 歌手」，命中后直接走歌词接口。
    expect(
      requests.where((u) => u.path.endsWith('/search/track')).map((u) => u.queryParameters['q']),
      ['晴天 周杰伦'],
    );
    expect(
      requests.where((u) => u.path.endsWith('/lyric/list')).map((u) => u.queryParameters['trackGUID']),
      ['t1'],
    );
  });

  testWidgets('换曲后重新匹配歌词：旧歌词清掉，显示新曲歌词', (tester) async {
    final requests = <Uri>[];
    final api = _mockApi(
      byQuery: {
        '晴天 周杰伦': [_track('t1', '晴天', '周杰伦', '叶惠美', 269)],
        '七里香 周杰伦': [_track('t2', '七里香', '周杰伦', '七里香', 299)],
      },
      lyrics: {
        't1': '[00:00.00]第一句歌词',
        't2': '[00:00.00]第二首歌词',
      },
      requests: requests,
    );
    final cast = DlnaCast(acceptInvalidCertificates: false);
    cast.now.value = DlnaCastInfo(
      uri: Uri.parse('http://192.168.1.9/music/a.mp3'),
      title: '晴天',
      artist: '周杰伦',
      isAudio: true,
    );
    addTearDown(() async {
      await cast.dispose();
      api.close();
    });

    await _pump(
      tester,
      DlnaCastPage(cast: cast, sourceName: 'Pixel 9', music: api, onExit: () {}),
    );
    expect(find.text('第一句歌词'), findsOneWidget);

    cast.now.value = DlnaCastInfo(
      uri: Uri.parse('http://192.168.1.9/music/b.mp3'),
      title: '七里香',
      artist: '周杰伦',
      isAudio: true,
    );
    await tester.pumpAndSettle();
    expect(find.text('第二首歌词'), findsOneWidget);
    expect(find.text('第一句歌词'), findsNothing, reason: '旧曲歌词必须清掉');
    expect(find.text('七里香'), findsOneWidget);
  });

  testWidgets('视频投屏（非音频且没有歌手元数据）不搜库、不显示歌词', (tester) async {
    final requests = <Uri>[];
    final api = _mockApi(
      byQuery: {
        '晴天 周杰伦': [_track('t1', '晴天', '周杰伦', '叶惠美', 269)],
        '晴天': [_track('t1', '晴天', '周杰伦', '叶惠美', 269)],
      },
      lyrics: {'t1': '[00:00.00]第一句歌词'},
      requests: requests,
    );
    final cast = DlnaCast(acceptInvalidCertificates: false);
    cast.now.value = DlnaCastInfo(
      uri: Uri.parse('http://192.168.1.9/video.mp4'),
      title: '晴天',
      isAudio: false,
    );
    addTearDown(() async {
      await cast.dispose();
      api.close();
    });

    await _pump(
      tester,
      DlnaCastPage(cast: cast, sourceName: '电视', music: api, onExit: () {}),
    );
    expect(requests, isEmpty, reason: '视频投屏不该拿标题去瞎搜歌词');
    expect(find.text('晴天'), findsOneWidget);
    expect(find.text('第一句歌词'), findsNothing);
  });

  testWidgets('音频声明但曲库匹配不到歌词：安静降级，不崩也不显示假歌词', (tester) async {
    final requests = <Uri>[];
    final api = _mockApi(
      byQuery: {
        '不存在的歌 某人': [],
        '不存在的歌': [],
      },
      lyrics: {},
      requests: requests,
    );
    final cast = DlnaCast(acceptInvalidCertificates: false);
    cast.now.value = DlnaCastInfo(
      uri: Uri.parse('http://192.168.1.9/music/unknown.mp3'),
      title: '不存在的歌',
      artist: '某人',
      isAudio: true,
    );
    addTearDown(() async {
      await cast.dispose();
      api.close();
    });

    await _pump(
      tester,
      DlnaCastPage(cast: cast, sourceName: 'Pixel 9', music: api, onExit: () {}),
    );
    expect(find.text('不存在的歌'), findsOneWidget);
    expect(find.byType(Text).evaluate().where((e) => (e.widget as Text).data?.contains('第一句') ?? false), isEmpty);
    expect(requests.where((u) => u.path.endsWith('/lyric/list')), isEmpty);
    // 两次搜索都试过（带歌手 → 只搜歌名）
    expect(
      requests.where((u) => u.path.endsWith('/search/track')).map((u) => u.queryParameters['q']).toList(),
      ['不存在的歌 某人', '不存在的歌'],
    );
  });
}
