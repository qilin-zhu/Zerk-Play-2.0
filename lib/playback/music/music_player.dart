/// 飞牛音乐播放队列。独立于视频的 [PlaybackSession]：音频没有 Emby 会话、
/// 没有转码、没有字幕，只需要「一条流 + 顺序播放」。
///
/// 播放内核复用 [TrailerPlayer]（桌面 mpv / Android Media3 双后端都验证过），
/// 音频直出 URL 经 ChunkedProxy 附带 music-token 头透传——和 B站投屏同一条
/// 通路，原生层零改动。音乐继续放在页面栈下面播，视频起播时
/// `playItem` 里的 `TrailerPlayer.stopAll()` 会自然把它压掉。
library;

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show Size;

import '../../services/fnmusic/fn_music_api.dart';
import '../trailer/trailer_player.dart';
import '../trailer/trailers.dart';

final class MusicPlayer extends ChangeNotifier {
  MusicPlayer._();

  static final MusicPlayer instance = MusicPlayer._();

  TrailerPlayer? _player;
  List<FnMusicSong> _queue = const [];
  int _index = -1;
  FnMusicApi? _api;
  bool _loading = false;
  bool _failed = false;

  List<FnMusicSong> get queue => _queue;

  int get index => _index;

  /// 正在播的曲子；不在放时为 null。
  FnMusicSong? get current => (_index >= 0 && _index < _queue.length) ? _queue[_index] : null;

  /// 队列里还有下一首（自动连播用）。
  bool get hasNext => _index + 1 < _queue.length;

  bool get hasPrev => _index > 0;

  bool get loading => _loading;

  bool get failed => _failed;

  Duration get position => _player?.state.value.position ?? Duration.zero;

  Duration get duration =>
      _player?.state.value.duration ?? Duration.zero;

  /// mpv 在 loadfile 后会回报 duration；拿不到时退回元数据里的时长。
  Duration get effectiveDuration {
    final d = duration;
    if (d > Duration.zero) return d;
    return Duration(seconds: current?.duration.round() ?? 0);
  }

  bool get paused => _player?.state.value.paused ?? true;

  bool get muted => _player?.state.value.muted ?? false;

  void setMuted(bool value) {
    final player = _player;
    if (player == null) return;
    player.setMuted(value);
    notifyListeners();
  }

  /// 重播当前曲（从头开始）。
  Future<void> restart() async {
    final player = _player;
    if (player == null || _loading) return;
    player.restart();
    notifyListeners();
  }

  /// 播放页/首页角标用它判断要不要显示入口。
  bool get active => current != null;

  /// 整队播放，[index] 起播。重复点同一首不重启。
  Future<void> playQueue(List<FnMusicSong> songs, {required int index, required FnMusicApi api}) async {
    if (index < 0 || index >= songs.length) return;
    if (identical(songs, _queue) && index == _index && current != null && !_failed && !_loading) return;
    _queue = List.of(songs);
    _api = api;
    await _openAt(index);
  }

  /// 从当前队列表项起播（seek/失败重试也走这里）。
  Future<void> _openAt(int index) async {
    final song = index >= 0 && index < _queue.length ? _queue[index] : null;
    final api = _api;
    if (song == null || api == null) return;
    final player = _player ??= await TrailerPlayer.create(renderSize: Size.zero);
    if (player == null) {
      _failed = true;
      notifyListeners();
      return;
    }
    _index = index;
    _loading = true;
    _failed = false;
    notifyListeners();
    // TrailerPlayer.open 内部自己走 ChunkedProxy 把 music-token 头注入本地
    // 代理流（B站投屏同一条通路），这里只递原始地址 + 头。
    final uri = api.streamUri(song.id);
    final ok = await player.open(
      TrailerStream(uri, headers: api.streamHeaders(uri)),
      muted: false,
    );
    _loading = false;
    if (!ok) {
      debugPrint('[fnmusic] stream failed: ${song.title}');
      _failed = true;
      notifyListeners();
      return;
    }
    _ensureListener();
    unawaited(_report(song));
    notifyListeners();
  }

  /// 播放事件上报：官方前端靠它写「最近播放」与推荐。
  Future<void> _report(FnMusicSong song) async {
    try {
      await _api?.reportPlay(song.id);
    } catch (e) {
      debugPrint('[fnmusic] report: $e');
    }
  }

  bool _listening = false;

  /// state 监听只挂一份；ended → 自动下一首，position 变化驱动进度条与歌词。
  void _ensureListener() {
    final player = _player;
    if (player == null || _listening) return;
    _listening = true;
    player.state.addListener(_onState);
  }

  void _onState() {
    if (!hasListeners) return;
    final s = _player?.state.value;
    if (s == null) return;
    if (s.ended) {
      unawaited(next());
    } else {
      notifyListeners();
    }
  }

  Future<void> toggle() async {
    final player = _player;
    if (player == null || _loading) return;
    player.setPaused(!player.state.value.paused);
    notifyListeners();
  }

  Future<void> next() async {
    if (_index + 1 < _queue.length) {
      await _openAt(_index + 1);
      return;
    }
    // 队尾：停在最后一首结尾，不再循环。
    await _player?.stop();
    notifyListeners();
  }

  Future<void> previous() async {
    if (_index > 0) {
      await _openAt(_index - 1);
      return;
    }
    _player?.restart();
    notifyListeners();
  }

  void seekTo(Duration target) {
    final player = _player;
    if (player == null) return;
    final delta = target - player.state.value.position;
    player.seekBy(delta);
  }

  /// 起播失败时换下一首（详情页点第一首遇到死链不至于卡住整个队列）。
  Future<void> retryNext() => next();

  /// 退出音乐会话（设置里断开）时调用。
  Future<void> clear() async {
    await _player?.stop();
    _queue = const [];
    _index = -1;
    notifyListeners();
  }

  @override
  void dispose() {
    _player?.state.removeListener(_onState);
    _listening = false;
    unawaited(_player?.dispose());
    _player = null;
    super.dispose();
  }
}
