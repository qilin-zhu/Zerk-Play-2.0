/// 播放页与悬浮控制条的「数据源」抽象：常规的飞牛音乐播放队列
/// （[MusicPlayerStageSource]）和音频投屏（DLNA 音频 / 小米妙播）都实现它，
/// 探索版播放页（[FnMusicPlayerPage]）只认这个接口，所以投屏音频也能直接
/// 套用同一套版式、动效切换和流光歌词。
library;

import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../services/fnmusic/fn_music_api.dart';
import '../../ui/pages/fn_music/lrc.dart';
import 'music_player.dart';

@immutable
final class StageTrack {
  const StageTrack({
    required this.id,
    required this.title,
    this.artist = '',
    this.album = '',
    this.coverUrl = '',
    this.coverThumbUrl = '',
    this.coverHeaders,
    this.codec = '',
  });

  /// 曲目标识：换曲时页面/数据源据此清掉旧歌词、重置进度。
  final String id;
  final String title;
  final String artist;
  final String album;

  /// 大封面（播放页，1600）。空字符串表示没有封面。
  final String coverUrl;

  /// 小封面（悬浮条，300）；为空时退回 [coverUrl]。
  final String coverThumbUrl;

  final Map<String, String>? coverHeaders;

  /// 音质徽章（例如 FLAC）；投屏音频没有这个信息，留空不显示。
  final String codec;
}

/// 播放页 / 悬浮条所需的全部状态与操作。实现类负责在状态变化时通知监听者
/// （进度单独走 [progressListenable]，页面/歌词层按帧消费）。
abstract class MusicStageSource implements Listenable {
  /// 释放监听/资源；页面拿到外部传入的数据源（[FnMusicPlayerPage.source]）
  /// 时由页面负责调它。
  void dispose();

  /// 当前内容；null 表示没有可显示的东西。
  StageTrack? get track;

  /// 带时间轴的歌词（空表示没有或还在加载）。
  List<LrcLine> get lyrics;

  /// 没有时间轴的纯文本歌词（DLNA 元数据或手机内嵌歌词可能没有时间戳）。
  String get plainLyrics;

  bool get lyricsLoading;
  String? get lyricsError;

  /// 播放进度时钟：换行、流光歌词都订阅它。
  ValueListenable<Duration> get progressListenable;

  Duration get position;

  /// 有效总时长：真实时长未知时退回元数据声明的时长；未知为零。
  Duration get duration;

  bool get paused;
  bool get failed;
  bool get loading;

  bool get hasPrev;
  bool get hasNext;
  bool get canSeek;
  bool get canRestart;

  bool get canFavorite;
  bool get favorite;
  bool get canRepeat;
  MusicRepeat get repeat;
  bool get canVolume;
  bool get canQueue;

  double get volume;
  bool get muted;

  void togglePlay();
  void retry();
  void seekTo(Duration target);
  void previous();
  void next();
  void restart();
  void cycleRepeat();
  void toggleFavorite();
  void setVolume(double value);
  void setMuted(bool value);
}

/// 主播放器（飞牛音乐队列）适配成 [MusicStageSource]。
final class MusicPlayerStageSource extends ChangeNotifier implements MusicStageSource {
  MusicPlayerStageSource({MusicPlayer? player, FnMusicApi? api})
      : _player = player ?? MusicPlayer.instance,
        _api = api {
    _player.addListener(_onPlayer);
    _loadLyrics();
  }

  final MusicPlayer _player;
  FnMusicApi? _api;
  bool _disposed = false;
  bool _favBusy = false;

  List<LrcLine> _lyrics = const [];
  String _plainLyrics = '';
  bool _lyricsLoading = false;
  String? _lyricsError;
  String? _lyricsFor;
  int _lyricSeq = 0;

  @override
  void dispose() {
    _disposed = true;
    _lyricSeq++;
    _player.removeListener(_onPlayer);
    super.dispose();
  }

  /// 飞牛音乐接口（切服/重新登录后会换实例）；变化时重新拉当前曲歌词。
  FnMusicApi? get api => _api;

  set api(FnMusicApi? value) {
    if (identical(_api, value)) return;
    _api = value;
    _lyricsFor = null;
    _loadLyrics();
  }

  void _onPlayer() {
    final id = _player.current?.id ?? '';
    if (id != _lyricsFor) _loadLyrics();
    if (!_disposed) notifyListeners();
  }

  Future<void> _loadLyrics() async {
    final id = _player.current?.id ?? '';
    _lyricsFor = id;
    final seq = ++_lyricSeq;
    _lyrics = const [];
    _plainLyrics = '';
    _lyricsError = null;
    if (id.isEmpty) {
      _lyricsLoading = false;
      if (!_disposed) notifyListeners();
      return;
    }
    final api = _api;
    if (api == null) {
      _lyricsLoading = false;
      if (!_disposed) notifyListeners();
      return;
    }
    _lyricsLoading = true;
    if (!_disposed) notifyListeners();
    try {
      final raw = await api.lyric(id);
      if (_disposed || seq != _lyricSeq) return;
      _lyrics = parseLrc(raw);
      _lyricsLoading = false;
    } catch (e) {
      if (_disposed || seq != _lyricSeq) return;
      _lyricsError = '$e';
      _lyricsLoading = false;
    }
    if (!_disposed) notifyListeners();
  }

  @override
  StageTrack? get track {
    final song = _player.current;
    if (song == null) return null;
    final api = _api;
    return StageTrack(
      id: song.id,
      title: song.title,
      artist: song.artist,
      album: song.album,
      coverUrl: api?.coverUrl(song.coverId, size: 1600) ?? '',
      coverThumbUrl: api?.coverUrl(song.coverId, size: 300) ?? '',
      coverHeaders: api?.coverHeaders(),
      codec: song.codec,
    );
  }

  @override
  List<LrcLine> get lyrics => _lyrics;

  @override
  String get plainLyrics => _plainLyrics;

  @override
  bool get lyricsLoading => _lyricsLoading;

  @override
  String? get lyricsError => _lyricsError;

  @override
  ValueListenable<Duration> get progressListenable => _player.progressListenable;

  @override
  Duration get position => _player.position;

  @override
  Duration get duration => _player.effectiveDuration;

  @override
  bool get paused => _player.paused;

  @override
  bool get failed => _player.failed;

  @override
  bool get loading => _player.loading;

  @override
  bool get hasPrev => _player.hasPrev;

  @override
  bool get hasNext => _player.hasNext;

  @override
  bool get canSeek => true;

  @override
  bool get canRestart => true;

  @override
  bool get canFavorite => true;

  @override
  bool get favorite => _player.current?.favorite ?? false;

  @override
  bool get canRepeat => true;

  @override
  MusicRepeat get repeat => _player.repeat;

  @override
  bool get canVolume => true;

  @override
  bool get canQueue => true;

  @override
  double get volume => _player.volume;

  @override
  bool get muted => _player.muted;

  @override
  void togglePlay() {
    if (_player.failed) {
      unawaited(_player.retry());
    } else {
      unawaited(_player.toggle());
    }
  }

  @override
  void retry() => unawaited(_player.retry());

  @override
  void seekTo(Duration target) => _player.seekTo(target);

  @override
  void previous() => unawaited(_player.previous());

  @override
  void next() => unawaited(_player.next());

  @override
  void restart() => unawaited(_player.restart());

  @override
  void cycleRepeat() => _player.cycleRepeat();

  @override
  void toggleFavorite() => unawaited(_toggleFavorite());

  Future<void> _toggleFavorite() async {
    final song = _player.current;
    final api = _api;
    if (song == null || api == null || _favBusy) return;
    _favBusy = true;
    final next = !song.favorite;
    _player.patchFavorite(song.id, next);
    if (!_disposed) notifyListeners();
    try {
      await api.setFavorite(song.id, next);
    } catch (e) {
      _player.patchFavorite(song.id, !next);
      debugPrint('[fnmusic] favorite failed: $e');
      if (!_disposed) notifyListeners();
    }
    _favBusy = false;
  }

  @override
  void setVolume(double value) => _player.setVolume(value);

  @override
  void setMuted(bool value) => _player.setMuted(value);
}
