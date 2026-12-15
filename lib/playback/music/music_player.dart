/// 飞牛音乐播放队列。独立于视频的 [PlaybackSession]：音频没有 Emby 会话、
/// 没有转码、没有字幕，只需要「一条流 + 顺序播放」。
///
/// 播放内核复用 [TrailerPlayer]（桌面 mpv / Android Media3 双后端都验证过），
/// 音频直出 URL 经 ChunkedProxy 附带 music-token 头透传——和 B站投屏同一条
/// 通路，原生层零改动。音乐继续放在页面栈下面播，视频起播时
/// `playItem` 里的 `TrailerPlayer.stopAll()` 会自然把它压掉。
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show Size;

import '../../services/fnmusic/fn_music_api.dart';
import '../trailer/trailer_player.dart';
import '../trailer/trailers.dart';

/// 播放模式。默认列表循环——音乐队列跟视频不同，播到队尾回头重放才是常态。
enum MusicRepeat { all, one, shuffle }

final class MusicPlayer extends ChangeNotifier {  MusicPlayer._();

  static final MusicPlayer instance = MusicPlayer._();

  TrailerPlayer? _player;
  List<FnMusicSong> _queue = const [];
  int _index = -1;
  FnMusicApi? _api;
  bool _loading = false;
  bool _failed = false;
  MusicRepeat _repeat = MusicRepeat.all;
  final _random = math.Random();

  List<FnMusicSong> get queue => _queue;

  int get index => _index;

  /// 播放模式：列表循环 / 单曲循环 / 随机。
  MusicRepeat get repeat => _repeat;

  /// 依次切换 列表循环 → 单曲循环 → 随机 → 列表循环。
  void cycleRepeat() {
    _repeat = switch (_repeat) {
      MusicRepeat.all => MusicRepeat.one,
      MusicRepeat.one => MusicRepeat.shuffle,
      MusicRepeat.shuffle => MusicRepeat.all,
    };
    notifyListeners();
  }

  /// 正在播的曲子；不在放时为 null。
  FnMusicSong? get current => (_index >= 0 && _index < _queue.length) ? _queue[_index] : null;

  /// 还能不能往下走。列表循环模式下队尾永远有下一首（回到队首）；
  /// 随机模式下队列不止一首就能跳。
  bool get hasNext => switch (_repeat) {
        MusicRepeat.all => _queue.length > 1,
        MusicRepeat.one => false,
        MusicRepeat.shuffle => _queue.length > 1,
      } ||
      _index + 1 < _queue.length;

  bool get hasPrev => switch (_repeat) {
        MusicRepeat.all => _queue.length > 1,
        MusicRepeat.one => false,
        MusicRepeat.shuffle => _queue.length > 1,
      } ||
      _index > 0;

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

  /// 0.0–1.0，与 [muted] 独立。静音时调音量会自动解除静音。
  double get volume => _player?.state.value.volume ?? 1.0;

  void setMuted(bool value) {
    final player = _player;
    if (player == null) return;
    player.setMuted(value);
    notifyListeners();
  }

  void setVolume(double value) {
    final player = _player;
    if (player == null) return;
    player.setVolume(value.clamp(0.0, 1.0));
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

  /// 跳到队列里第 [index] 首（队列面板点选用）。切歌不动播放模式。
  Future<void> playIndex(int index) async {
    if (index < 0 || index >= _queue.length) return;
    if (index == _index && current != null) {
      // 点的是正在播的那首：当作重播，用户预期是「从头再来」。
      await restart();
      return;
    }
    await _openAt(index);
  }

  /// 测试钩子：直接给队列塞一首歌并把「起播时刻」重置，绕过真实播放内核。
  @visibleForTesting
  void debugSeedQueue(List<FnMusicSong> songs, {int index = 0, FnMusicApi? api}) {
    _queue = List.of(songs);
    _api = api;
    _index = songs.isEmpty ? -1 : index;
    _loading = false;
    _failed = false;
    _fakePosition = null;
    _resetReport();
  }

  /// 测试钩子：模拟播放内核回报的进度，驱动 track_play 上报判定。
  /// 与 [_onState] 走同一套 [_maybeReportPlayed]；同时像真实内核那样
  /// 通知监听者，让歌词跟随/悬浮条当前句能在纯 widget 测试里推进。
  @visibleForTesting
  void debugProgress(Duration position, {bool ended = false}) {
    _fakePosition = position;
    _progress.value = position;
    _maybeReportPlayed();
    if (ended) _reported = false;
  }

  /// 测试钩子：把当前曲的位置瞬间挪到 [target]（纯字段，不走内核）。
  /// 只用于在纯 widget 测试里看歌词跟随时把位置推到某一句的起点。
  @visibleForTesting
  void debugPinPosition(Duration target) {
    _fakePosition = target;
    if (_progress.value == target) {
      // ValueNotifier 同值不通知；测试里要的是一次「像内核回报那样的通知」。
      notifyListeners();
    } else {
      _progress.value = target;
    }
  }

  /// 测试钩子：[position] 没有内核时返回这里塞的值。
  Duration? _fakePosition;

  Duration get _probePosition => _fakePosition ?? position;


  /// 把队列表项里的收藏标记同步成 [favorite]（不做服务端请求）。
  ///
  /// 悬浮条与播放页各自维护收藏状态，两处都会改同一首歌；让队列这份数据
  /// 当唯一真源，另一处 build 时自然读到最新值。
  void patchFavorite(String songId, bool favorite) {
    var changed = false;
    final next = <FnMusicSong>[];
    for (final s in _queue) {
      if (s.id == songId && s.favorite != favorite) {
        next.add(s.copyWith(favorite: favorite));
        changed = true;
      } else {
        next.add(s);
      }
    }
    if (!changed) return;
    _queue = next;
    notifyListeners();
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
    _resetReport();
    _maybeReportPlayed();
    notifyListeners();
  }

  /// 内核回报的播放进度（真实的播放时钟）。带 [progressListenable] 的
  /// widget（首页悬浮条的当前歌词、播放页的歌词跟随）订阅它，不再把「换行」
  /// 押在「父页面恰好 rebuild」上——`_LyricsView` 是独立 StatefulWidget，
  /// 它的 `current` 只有父页面重建才会变，position 变化本身不重建。内核每次
  /// 回报都转发，句间切换不会漏；界面按帧过滤消费即可。
  ValueListenable<Duration> get progressListenable => _progress;
  final _progress = ValueNotifier<Duration>(Duration.zero);

  void _onState() {
    final s = _player?.state.value;
    if (s == null) return;
    _progress.value = s.position;
    if (s.ended) {
      _maybeReportPlayed();
      unawaited(_autoAdvance());
    } else {
      _maybeReportPlayed();
      if (hasListeners) notifyListeners();
    }
  }

  // ---- 播放事件上报 ---------------------------------------------------------
  //
  // 对齐官方网页版（PlayerProvider 的 playbackAnalytics）：track_play 事件只在
  // 歌曲**实际播放过**（累计播放 ≥ 图片/视频外的 1 秒）时才发，带起播时间
  // startedAt。进入下一页前就失败/被切走的歌不会写进「最近播放」。
  // 只发一次，单曲循环回来也不重复。

  /// 当前曲是否已经上报过 track_play。
  bool _reported = false;

  /// 起播时刻（毫秒），即 track_play 事件里的 occurredAt。
  int _startedAt = 0;

  /// 在 [_onState] 里判重：只在整秒变化时尝试上报。
  int _lastReportedSecond = -1;

  void _resetReport() {
    _progress.value = Duration.zero;
    _reported = false;
    _startedAt = DateTime.now().millisecondsSinceEpoch;
    _lastReportedSecond = -1;
  }

  /// 播放事件上报：官方前端靠它写「最近播放」与推荐。
  Future<void> _report(FnMusicSong song) async {
    try {
      await _api?.reportPlay(song.id, occurredAt: _startedAt);
    } catch (e) {
      debugPrint('[fnmusic] report: $e');
    }
  }

  /// 累计播放时长达到阈值（≥1 秒）才上报；由状态回调驱动。
  void _maybeReportPlayed() {
    if (_reported || _index < 0 || _index >= _queue.length) return;
    final second = _probePosition.inSeconds;
    if (second < 1 || second == _lastReportedSecond) return;
    _lastReportedSecond = second;
    _reported = true;
    unawaited(_report(_queue[_index]));
  }

  bool _listening = false;

  /// state 监听只挂一份；ended → 自动下一首，position 变化驱动进度条与歌词。
  void _ensureListener() {
    final player = _player;
    if (player == null || _listening) return;
    _listening = true;
    player.state.addListener(_onState);
  }

  Future<void> toggle() async {
    final player = _player;
    if (player == null || _loading) return;
    player.setPaused(!player.state.value.paused);
    notifyListeners();
  }

  Future<void> next() async {
    if (_queue.isEmpty) return;
    switch (_repeat) {
      case MusicRepeat.one:
        // 单曲循环：自动连播时才回头重放，手动点「下一首」仍然前进
        // （用户按了按钮就是想换歌，不能卡在同一首上）。
        break;
      case MusicRepeat.shuffle:
        if (_queue.length > 1) {
          var pick = _index;
          while (pick == _index) {
            pick = _random.nextInt(_queue.length);
          }
          await _openAt(pick);
          return;
        }
        break;
      case MusicRepeat.all:
        break;
    }
    if (_index + 1 < _queue.length) {
      await _openAt(_index + 1);
      return;
    }
    if (_repeat == MusicRepeat.all && _queue.length > 1) {
      await _openAt(0);
      return;
    }
    // 队尾且不循环：停在最后一首结尾。
    await _player?.stop();
    notifyListeners();
  }

  /// 自动连播（ended 事件）专用：单曲循环会回头重放，其余同 [next]。
  Future<void> _autoAdvance() async {
    if (_repeat == MusicRepeat.one) {
      await restart();
      return;
    }
    await next();
  }

  Future<void> previous() async {
    if (_queue.isEmpty) return;
    if (_repeat == MusicRepeat.shuffle && _queue.length > 1) {
      var pick = _index;
      while (pick == _index) {
        pick = _random.nextInt(_queue.length);
      }
      await _openAt(pick);
      return;
    }
    if (_index > 0) {
      await _openAt(_index - 1);
      return;
    }
    if (_repeat == MusicRepeat.all && _queue.length > 1) {
      await _openAt(_queue.length - 1);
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
