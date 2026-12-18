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

  /// 漫游状态（非 null 表示当前队列是漫游队列）。
  ///
  /// 漫游不是「一次性拿一批歌单」：服务端 roam-start 只给当前一首，之后
  /// 每要一首都得带上次的 roamId 调 roam-next（roamId 是这条链的游标）。
  /// 所以队列只有这一首，播完 / 点下一首时按 [_roamRoamId] 向服务端要下一首、
  /// 追加进队列再前进——否则播完一首就停（或列表循环把这一首重播）。
  String? _roamRoamId;

  /// 漫游的上一首栈：roam-previous 同样要退回之后的 roamId，所以要记住
  /// 每个位置各自的游标。往回走时出栈。
  final List<String> _roamHistory = [];

  /// 连续要歌的计数：只在服务端返回 null 时用来兜底，正常情况不用。
  int _roamMissStreak = 0;

  /// 「上一首」退一步时刚离开的游标：紧接着的「下一首」若回到它就不该再记历史。
  String? _roamPopped;

  /// 当前队列是不是漫游队列。
  bool get roaming => _roamRoamId != null;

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
  /// 随机模式下队列不止一首就能跳。漫游永远有「下一首」（向服务端要）。
  bool get hasNext => _roamRoamId != null || switch (_repeat) {
        MusicRepeat.all => _queue.length > 1,
        MusicRepeat.one => false,
        MusicRepeat.shuffle => _queue.length > 1,
      } ||
      _index + 1 < _queue.length;

  bool get hasPrev => _roamRoamId != null || switch (_repeat) {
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

  /// 还没有播放内核时记住的音量（默认 1.0）。单测里没有 mpv/Media3 后端，
  /// 不记住会让 setVolume 变空操作、音量条/键盘调音量都验不出来。
  double _idleVolume = 1.0;

  /// 0.0–1.0，与 [muted] 独立。静音时调音量会自动解除静音。
  double get volume => _player?.state.value.volume ?? _idleVolume;

  void setMuted(bool value) {
    final player = _player;
    if (player == null) return;
    player.setMuted(value);
    notifyListeners();
  }

  void setVolume(double value) {
    final next = value.clamp(0.0, 1.0);
    _idleVolume = next;
    _player?.setVolume(next);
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
    _roamRoamId = null;
    _roamHistory.clear();
    _roamMissStreak = 0;
    _roamPopped = null;
    _queue = List.of(songs);
    _api = api;
    await _openAt(index);
  }

  /// 开始漫游：[first] 是 roam-start 给的当前曲与 roamId。
  ///
  /// 漫游队列只有服务端这一首，后面每首都在播完（或点下一首）时向服务端
  /// 要。重复点同一个 roamId 不重启。返回是否真的起播了。
  Future<bool> startRoam(FnMusicRoam first, {required FnMusicApi api}) async {
    if (_roamRoamId == first.roamId && first.roamId.isNotEmpty && current?.id == first.current.id && !_failed && !_loading) {
      return true;
    }
    _roamRoamId = first.roamId;
    _roamHistory.clear();
    _roamMissStreak = 0;
    _queue = [first.current];
    _index = 0;
    _api = api;
    await _openAt(0);
    return !_failed && current != null;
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
    _roamRoamId = null;
    _roamHistory.clear();
    _roamMissStreak = 0;
    _roamPopped = null;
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

  /// 每次起播的序号：等 open 期间用户又点了别的歌/退出时，旧调用的结果
  /// 不能再把 `_loading` / `_failed` 写回来。
  int _openSeq = 0;

  /// 音乐流的等待上限。曲库里有云盘挂载的 flac/alac，服务端首字节偶尔要
  /// 10~20 s，再叠上读头部（m4a 的 moov 有几百 KB）的时间，20 s 经常不够，
  /// 会被当成「播放失败」卡在封面+歌词不动。放宽到 45 s。
  static const _openTimeout = Duration(seconds: 45);

  /// 当前曲流失败后重试（播放页/悬浮条的错误态按钮调用）。
  Future<void> retry() async {
    if (_index < 0 || _index >= _queue.length || _loading) return;
    _failed = false;
    notifyListeners();
    await _openAt(_index);
  }

  /// 从当前队列表项起播（seek/失败重试也走这里）。
  Future<void> _openAt(int index, {int attempt = 0}) async {
    final song = index >= 0 && index < _queue.length ? _queue[index] : null;
    final api = _api;
    if (song == null || api == null) return;
    final player = _player ??= await TrailerPlayer.create(
      renderSize: Size.zero,
      // 云盘/慢速源：mpv 默认 15 s 连不上就当格式错误，这里放宽到 60 s。
      networkTimeout: const Duration(seconds: 60),
    );
    if (player == null) {
      _failed = true;
      notifyListeners();
      return;
    }
    final seq = ++_openSeq;
    _index = index;
    _loading = true;
    _failed = false;
    notifyListeners();
    // TrailerPlayer.open 内部自己走 ChunkedProxy 把 music-token 头注入本地
    // 代理流（B站投屏同一条通路），这里只递原始地址 + 头。
    final uri = api.streamUri(song.id);
    final sw = Stopwatch()..start();
    final ok = await player.open(
      TrailerStream(uri, headers: api.streamHeaders(uri)),
      muted: false,
      timeout: _openTimeout,
    );
    if (seq != _openSeq) return; // 已被新的起播/退出取代
    // 秒失败多半是代理/上游的瞬时握手问题（连接刚好被断开、重定向…）：
    // 自动重来一次，别让用户停在「封面+歌词但一直不动」的死画面。
    if (!ok && attempt == 0 && sw.elapsed < const Duration(seconds: 5)) {
      debugPrint('[fnmusic] stream failed fast (${sw.elapsedMilliseconds}ms), retry: ${song.title}');
      return _openAt(index, attempt: 1);
    }
    _loading = false;
    if (!ok) {
      debugPrint('[fnmusic] stream failed: ${song.title} (${sw.elapsedMilliseconds}ms)');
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
    if (_queue.isEmpty && !roaming) return;
    if (roaming) {
      await _roamAdvance();
      return;
    }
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
  /// 漫游不受单曲循环影响：漫游的意义就是一直换歌，服务端给什么放什么。
  Future<void> _autoAdvance() async {
    if (roaming) {
      await _roamAdvance();
      return;
    }
    if (_repeat == MusicRepeat.one) {
      await restart();
      return;
    }
    await next();
  }

  /// 向服务端要漫游的下一首：带当前 roamId 调 roam-next，追加进队列后前进。
  ///
  /// 服务端回的 `current` 既是下一首，也带回了下一步要用的 roamId——本地
  /// 预取的 `next` 只是候选，不能直接拿来播（roamId 没推进服务端不认）。
  /// 要不到歌就停在这一首（不循环重播，也不假装「没有下一首」卡在按钮上）。
  Future<void> _roamAdvance() async {
    final roamId = _roamRoamId;
    final api = _api;
    if (roamId == null || api == null || _loading) return;
    final history = _roamHistory;
    final popped = _roamPopped;
    _roamPopped = null;
    _loading = true;
    notifyListeners();
    FnMusicRoam? roam;
    try {
      roam = await api.roamNext(roamId);
    } catch (e) {
      debugPrint('[fnmusic] roam-next failed: $e');
    }
    if (_roamRoamId != roamId) {
      // 等结果期间用户已经退出 / 换了普通队列 / 重启了漫游。
      _loading = false;
      notifyListeners();
      return;
    }
    if (history.isEmpty || history.last != roamId) {
      history.add(roamId);
      // 刚退回的那一步不该再当历史（否则来回点会越长越长）。
      if (popped != null && history.isNotEmpty && history.last == popped) history.removeLast();
    }
    _loading = false;
    if (roam == null) {
      _roamMissStreak++;
      debugPrint('[fnmusic] roam-next returned nothing');
      notifyListeners();
      if (_roamMissStreak >= 2) {
        await _roamEnd();
      }
      return;
    }
    _roamMissStreak = 0;
    _roamRoamId = roam.roamId;
    _queue = [..._queue, roam.current];
    if (_player == null) {
      // 测试里没有内核：没有内核时 _openAt 会提前返回，游标停在原地——
      // 把落位在这里做了，否则合并后 index 永远指向上一首。
      _index = _queue.length - 1;
      notifyListeners();
    } else {
      await _openAt(_queue.length - 1);
    }
  }

  /// 漫游的上一首：有历史就回上一条（把它的游标推回栈顶，不新增队列项），
  /// 没历史才调 roam-previous 让服务端给（此时把当前游标记下来，下次「下一首」
  /// 还能回来）。
  Future<void> _roamBack() async {
    final roamId = _roamRoamId;
    final api = _api;
    if (roamId == null || api == null || _loading) return;
    if (_roamHistory.isNotEmpty) {
      final prev = _roamHistory.removeLast();
      _roamPopped = roamId;
      _roamRoamId = prev;
      _roamMissStreak = 0;
      final back = _index > 0 ? _index - 1 : _index;
      if (_player == null) {
        _index = back;
        notifyListeners();
      } else {
        await _openAt(back);
      }
      return;
    }
    _loading = true;
    notifyListeners();
    FnMusicRoam? roam;
    try {
      roam = await api.roamPrevious(roamId);
    } catch (e) {
      debugPrint('[fnmusic] roam-previous failed: $e');
    }
    if (_roamRoamId != roamId) {
      _loading = false;
      notifyListeners();
      return;
    }
    _loading = false;
    if (roam == null) {
      notifyListeners();
      await restart();
      return;
    }
    // 服务端给了更早的一首（通常就是队列里前一条）。按歌 id 找已有的那项，
    // 找不到才追加；找到就跳过去，并把当前游标记到历史，方便再往前走。
    final earlier = roam;
    final at = _queue.indexWhere((s) => s.id == earlier.current.id);
    var existing = at >= 0 && at <= _index ? at : -1;
    _roamPopped = roamId;
    _roamRoamId = earlier.roamId;
    _roamMissStreak = 0;
    if (existing < 0) {
      _queue = [..._queue, earlier.current];
      existing = _queue.length - 1;
    }
    if (_player == null) {
      _index = existing;
      notifyListeners();
    } else if (existing != _index) {
      await _openAt(existing);
    } else {
      notifyListeners();
    }
  }

  /// 连续要不到歌：退出漫游状态，保留当前这首在队列里。
  Future<void> _roamEnd() async {
    _roamRoamId = null;
    _roamHistory.clear();
    _roamMissStreak = 0;
    _roamPopped = null;
    notifyListeners();
  }

  Future<void> previous() async {
    if (_queue.isEmpty && !roaming) return;
    if (roaming) {
      await _roamBack();
      return;
    }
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
    var clamped = target < Duration.zero ? Duration.zero : target;
    final total = player.state.value.duration;
    if (total > Duration.zero && clamped > total) clamped = total;
    final delta = clamped - player.state.value.position;
    if (delta == Duration.zero) return;
    // 先改本地时钟再发命令：mpv 的 time-pos 回报有延迟（几十到几百毫秒），
    // 这期间按暂停/播放或连按方向键，基准还是旧位置——画面回到旧进度、第二次
    // 按键又从原处算。seek 失败/被吞时内核下一次回报会把时钟纠正回来。
    // 进度时钟驱动歌词与父页面重画。
    _progress.value = clamped;
    player.seekBy(delta);
  }

  /// 起播失败时换下一首（详情页点第一首遇到死链不至于卡住整个队列）。
  Future<void> retryNext() => next();

  /// 退出音乐会话（设置里断开）时调用。
  Future<void> clear() async {
    _openSeq++;
    _loading = false;
    await _player?.stop();
    _roamRoamId = null;
    _roamHistory.clear();
    _roamMissStreak = 0;
    _roamPopped = null;
    _queue = const [];
    _index = -1;
    notifyListeners();
  }

  /// 测试钩子：手动触发一次自动连播（等价于内核回报 ended）。
  @visibleForTesting
  Future<void> autoAdvanceForTest() => _autoAdvance();

  /// 测试钩子：绕过真实内核直接进入漫游状态（种子当前曲 + roamId）。
  @visibleForTesting
  void debugSeedRoam(FnMusicRoam first, {FnMusicApi? api}) {
    _queue = [first.current];
    _index = 0;
    _api = api;
    _roamRoamId = first.roamId;
    _roamHistory.clear();
    _roamMissStreak = 0;
    _loading = false;
    _failed = false;
    _fakePosition = null;
    _resetReport();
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
