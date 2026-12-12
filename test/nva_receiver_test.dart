/// NVA 接收端的行为测试：假播放端 + 真 TCP 连接，走一遍手机实际会走的路。
///
/// 这些断言对应真机上最难排查的几种「点了没反应」：
///   - 连上以后没收到 playState=7（手机以为电视还在播）；
///   - Pause 只改了本地状态、没有回推 playState=5（手机按钮不变）；
///   - Play 之后没有 OnQnSwitch / PLAY_SUCCESS（手机卡在加载）；
///   - 停止后播放器没真的释放（画面还在走）。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:zerk_play/services/bili/bili_api.dart';
import 'package:zerk_play/services/dlna/nva.dart';
import 'package:zerk_play/services/dlna/nva_player.dart';

final class _FakePlayer implements NvaPlayer {
  final played =
      <({List<Uri> videos, List<Uri> audios, String? title, Map<String, String>? headers})>[];
  @override
  bool paused = false;
  bool stopped = false;
  bool session = false;
  Duration lastSeek = Duration.zero;
  int volume = 100;

  @override
  void Function()? onLocalAction;

  @override
  Duration position = Duration.zero;

  @override
  Duration duration = const Duration(seconds: 1006);

  @override
  bool get hasSession => session;

  @override
  Future<void> playCandidates(
    List<Uri> videos, {
    List<Uri> audioUrls = const [],
    String? title,
    Map<String, String>? headers,
  }) async {
    played.add((videos: videos, audios: audioUrls, title: title, headers: headers));
    session = true;
    paused = false;
    stopped = false;
  }

  @override
  Future<void> pause() async {
    paused = true;
    onLocalAction?.call();
  }

  @override
  Future<void> resume() async {
    paused = false;
    onLocalAction?.call();
  }

  @override
  Future<void> stop() async {
    stopped = true;
    session = false;
  }

  @override
  Future<void> seek(Duration position) async {
    lastSeek = position;
    onLocalAction?.call();
  }

  @override
  Future<void> setVolume(int value) async => volume = value;
}

Map<String, dynamic> _playurl() => {
  'code': 0,
  'data': {
    'quality': 80,
    'timelength': 1006000,
    'dash': {
      'video': [
        {
          'id': 80,
          'baseUrl': 'https://upos.example.com/v.m4s',
          'bandwidth': 3000000,
          'codecs': 'avc1.640032',
          'width': 1920,
          'height': 1080,
        },
      ],
      'audio': [
        {
          'id': 30280,
          'baseUrl': 'https://upos.example.com/a.m4s',
          'bandwidth': 192000,
          'codecs': 'mp4a.40.2',
        },
      ],
    },
    'support_formats': [
      {'quality': 80, 'new_description': '1080P'},
    ],
  },
};

/// 一个连上来的「手机」：先做握手，再按需发指令、等推送。
final class _Phone {
  _Phone(this._socket);

  final Socket _socket;
  final _decoder = NvaDecoder();
  final _frames = <NvaFrame>[];
  var _cursor = 0;
  final _handshake = Completer<String>();

  static Future<_Phone> connect(int port) async {
    final socket = await Socket.connect(
      '127.0.0.1',
      port,
      timeout: const Duration(seconds: 5),
    );
    final phone = _Phone(socket);
    phone._listen();
    phone._socket.write(
      'SETUP /projection NVA/1.0\r\nSession: test-session\r\n'
      'UUID: mock-phone-0001\r\n\r\n',
    );
    await phone._handshake.future.timeout(const Duration(seconds: 5));
    return phone;
  }

  void _listen() {
    final raw = <int>[];
    var ready = false;
    _socket.listen(
      (chunk) {
        if (!ready) {
          raw.addAll(chunk);
          final text = String.fromCharCodes(raw);
          final i = text.indexOf('\r\n\r\n');
          if (i < 0) return;
          ready = true;
          _handshake.complete(text.substring(0, i));
          final rest = raw.sublist(i + 4);
          if (rest.isNotEmpty) _feed(rest);
          return;
        }
        _feed(chunk);
      },
      onError: (Object _) {},
      onDone: () {},
    );
  }

  void _feed(List<int> chunk) => _frames.addAll(_decoder.push(chunk));

  Future<NvaFrame> waitFor(
    bool Function(NvaFrame) test, {
    String what = 'frame',
  }) async {
    final deadline = DateTime.now().add(const Duration(seconds: 8));
    while (DateTime.now().isBefore(deadline)) {
      while (_cursor < _frames.length) {
        final f = _frames[_cursor++];
        if (test(f)) return f;
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    fail(
      '等不到 $what（已收到 ${_frames.map((f) => '${f.kind}:${f.method}').join(', ')}）',
    );
  }

  Future<NvaFrame> waitMethod(String method) =>
      waitFor((f) => f.method == method, what: method);

  Future<NvaFrame> waitPlayState(int state) => waitFor(
    (f) => f.method == 'OnPlayState' && f.data?['playState'] == state,
    what: 'playState=$state',
  );

  void command(int id, String method, [Map<String, Object?>? data]) =>
      _socket.add(frameCommand(id, method, data));

  Future<void> close() => _socket.close();
}

void main() {
  late NvaReceiver receiver;
  late _FakePlayer player;
  late _Phone phone;

  setUp(() async {
    player = _FakePlayer();
    receiver = NvaReceiver(
      cast: player,
      uuid: '00000000-0000-4000-8000-000000000000',
      port: 0,
      api: BiliApi(
        client: MockClient(
          (_) async => http.Response(jsonEncode(_playurl()), 200),
        ),
      ),
    );
    expect(await receiver.start(), isTrue);
    phone = await _Phone.connect(receiver.boundPort);
  });

  tearDown(() async {
    await phone.close();
    await receiver.stop();
  });

  test('握手应答带上 Session/UUID，并立刻回报空闲', () async {
    final handshake = await phone._handshake.future;
    expect(handshake, contains('200 OK'));
    expect(handshake, contains('Session: test-session'));
    expect(handshake, contains(receiver.identity));
    final state = await phone.waitPlayState(7);
    expect(state.data!['playState'], 7);
  });

  test('GetTvInfo 返回 MobileTV 身份', () async {
    phone.command(1, 'GetTvInfo');
    final res = await phone.waitFor(
      (f) => f.kind == 'response' && f.id == 1,
      what: 'GetTvInfo 应答',
    );
    expect(res.data!['name'], 'MobileTV');
    expect(res.data!['uuid'], receiver.identity);
  });

  test('Ping 得到 0xc0 空应答', () async {
    phone.command(2, 'Pause'); // 先占一个 id，避免和心跳混淆
    await phone.waitFor((f) => f.kind == 'response' && f.id == 2);
    phone._socket.add(framePing(99));
    final res = await phone.waitFor(
      (f) => f.kind == 'response' && f.id == 99,
      what: '心跳应答',
    );
    expect(res.id, 99);
  });

  test('Play 起播后手机收到 OnQnSwitch / PLAY_SUCCESS / playState=4，音轨一起给', () async {
    phone.command(3, 'Play', {'aid': 1, 'cid': 2, 'qn': 0, 'title': '测试视频'});

    final qn = await phone.waitMethod('OnQnSwitch');
    expect(qn.data!['curQn'], 80);
    // 顺序是 OnQnSwitch → SpeedChanged → OnPlayState(4) → PLAY_SUCCESS，
    // 断言必须按到达顺序取，否则游标会跳过要的那条。
    await phone.waitPlayState(4);
    await phone.waitMethod('PLAY_SUCCESS');

    expect(player.played, hasLength(1));
    expect(
      player.played.single.videos.single.toString(),
      'https://upos.example.com/v.m4s',
    );
    expect(
      player.played.single.audios.single.toString(),
      'https://upos.example.com/a.m4s',
      reason: 'B站音视频分离，只给视频就没声音',
    );
    expect(player.played.single.title, '测试视频');
    expect(
      player.played.single.headers,
      biliCdnHeaders,
      reason: 'B站 CDN 校验 Referer，缺了 mpv 拉流 403（黑一下屏）',
    );
  });

  test('暂停 / 继续 都会回推 playState，手机按钮才跟着变', () async {
    phone.command(3, 'Play', {'aid': 1, 'cid': 2, 'title': 'x'});
    await phone.waitPlayState(4);

    phone.command(4, 'Pause');
    await phone.waitPlayState(5);
    expect(player.paused, isTrue);

    phone.command(5, 'Resume');
    await phone.waitPlayState(4);
    expect(player.paused, isFalse);
  });

  test('Stop 回报 7 并真的把播放器停掉', () async {
    phone.command(3, 'Play', {'aid': 1, 'cid': 2, 'title': 'x'});
    await phone.waitPlayState(4);

    phone.command(6, 'Stop');
    await phone.waitPlayState(7);
    expect(player.stopped, isTrue);
    expect(player.hasSession, isFalse);
  });

  test('没有播放时 Pause 返回错误码，但不能把连接搞断', () async {
    phone.command(7, 'Pause');
    final res = await phone.waitFor((f) => f.kind == 'response' && f.id == 7);
    expect(res.data!['code'], 500);

    phone.command(8, 'GetTvInfo');
    final alive = await phone.waitFor((f) => f.kind == 'response' && f.id == 8);
    expect(alive.data!['name'], 'MobileTV');
  });

  test('Seek 会转给播放器并回推 OnProgress', () async {
    phone.command(3, 'Play', {'aid': 1, 'cid': 2, 'title': 'x'});
    await phone.waitPlayState(4);

    phone.command(9, 'Seek', {'seekTs': 300});
    final progress = await phone.waitFor(
      (f) => f.method == 'OnProgress' && (f.data?['position'] as num?) == 300,
      what: 'position=300',
    );
    expect(progress.data!['duration'], 1006);
    expect(player.lastSeek, const Duration(seconds: 300));
  });

  test('本机暂停/继续（页面点按钮）：立即回推 playState，不等手机指令', () async {
    phone.command(3, 'Play', {'aid': 1, 'cid': 2, 'title': 'x'});
    await phone.waitPlayState(4);

    // 播放器页面的暂停按钮直接调 cast.pause() → onLocalAction 回调。
    await player.pause();
    final paused = await phone.waitPlayState(5);
    expect(paused.data!['playState'], 5);

    await player.resume();
    await phone.waitPlayState(4);
  });

  test('本机拖进度条：立即回推 OnProgress', () async {
    phone.command(3, 'Play', {'aid': 1, 'cid': 2, 'title': 'x'});
    await phone.waitPlayState(4);

    player.position = const Duration(seconds: 480);
    player.onLocalAction?.call(); // 模拟 seek 完成后的回调
    final progress = await phone.waitFor(
      (f) => f.method == 'OnProgress' && (f.data?['position'] as num?) == 480,
      what: 'position=480',
    );
    expect(progress.data!['duration'], 1006);
  });

  test('本机退出投屏（播放器被停掉）：手机收到 playState=7', () async {
    phone.command(3, 'Play', {'aid': 1, 'cid': 2, 'title': 'x'});
    await phone.waitPlayState(4);

    // 页面退出会走 cast.stop()；回调发现会话没了也要把手机归零，
    // 不能等下一个指令来了才发现。
    await player.stop();
    player.onLocalAction?.call();
    await phone.waitPlayState(7);
  });
}
