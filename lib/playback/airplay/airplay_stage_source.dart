/// AirPlay 投屏的播放数据源：把 [AirplayService] 的会话接成
/// [MusicStageSource]，让 AirPlay 音频直接复用探索版播放页
/// （[FnMusicPlayerPage]）的版式、动效与流光歌词。
///
/// AirPlay 协议播放由发送端主导，这里负责展示并把播放页的暂停/播放、
/// 上一首/下一首映射成 AirPlay 2 反向控制命令（MediaRemote，经原生事件
/// 通道发给 iPad/iPhone）；元数据匹配飞牛曲库歌词与封面，进度来自原生库的
/// 播放时钟。
library;

import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../services/airplay/airplay_service.dart';
import '../../services/airplay/airplay_session.dart';
import '../../services/dlna/didl.dart';
import '../../services/fnmusic/fn_music_api.dart';
import '../../ui/pages/fn_music/lrc.dart';
import '../dlna/cast_lyrics.dart';
import '../music/music_player.dart' show MusicRepeat;
import '../music/music_stage_source.dart';

final class AirplayStageSource extends ChangeNotifier implements MusicStageSource {
  AirplayStageSource({required this.service, this.api}) {
    _progress = ValueNotifier<Duration>(_session?.position ?? Duration.zero);
    service.session.addListener(_onSession);
    _syncLyrics();
  }

  final AirplayService service;
  final FnMusicApi? api;

  late final ValueNotifier<Duration> _progress;
  bool _disposed = false;

  List<LrcLine> _lyrics = const [];
  String _plainLyrics = '';
  bool _lyricsLoading = false;
  String? _lyricsError;
  String _matchedCover = '';
  String _lyricSig = '';
  int _lyricGen = 0;

  AirplaySession? get _session => service.session.value;

  @override
  void dispose() {
    _disposed = true;
    _lyricGen++;
    service.session.removeListener(_onSession);
    _progress.dispose();
    super.dispose();
  }

  void _onSession() {
    if (_disposed) return;
    _progress.value = _session?.position ?? Duration.zero;
    _syncLyrics();
    notifyListeners();
  }

  /// 换歌时才重新按元数据匹配歌词，进度刷新不触发请求。
  void _syncLyrics() {
    final s = _session;
    final sig = s == null ? '' : '${s.title}\u0000${s.artist}\u0000${s.album}';
    if (sig == _lyricSig) return;
    _lyricSig = sig;
    final gen = ++_lyricGen;
    _lyrics = const [];
    _plainLyrics = '';
    _lyricsLoading = false;
    _lyricsError = null;
    _matchedCover = '';
    if (s == null) return;
    final api = this.api;
    final title = s.title.trim();
    if (api == null || title.isEmpty) return;
    final meta = DidlMeta(
      title: s.title,
      artist: s.artist.isEmpty ? null : s.artist,
      album: s.album.isEmpty ? null : s.album,
      duration: s.durationMs > 0 ? Duration(milliseconds: s.durationMs) : null,
      isAudio: true,
    );
    _lyricsLoading = true;
    unawaited(() async {
      final resolver = CastLyricResolver(api);
      CastLyrics? r;
      try {
        r = await resolver.resolve(meta);
      } catch (e) {
        if (_disposed || gen != _lyricGen) return;
        _lyricsLoading = false;
        _lyricsError = '$e';
        notifyListeners();
        return;
      }
      if (_disposed || gen != _lyricGen) return;
      var cover = r?.coverUrl ?? '';
      if (cover.isEmpty) {
        try {
          cover = await resolver.resolveCover(meta);
        } catch (_) {
          cover = '';
        }
        if (_disposed || gen != _lyricGen) return;
      }
      _lyricsLoading = false;
      if (r != null) {
        _lyrics = r.lines;
        _plainLyrics = r.plain;
      }
      _matchedCover = cover;
      notifyListeners();
    }());
  }

  @override
  StageTrack? get track {
    final s = _session;
    if (s == null || !s.hasMedia) return null;
    final artwork = s.artworkUrl.trim();
    // 飞牛曲库按元数据搜到的封面优先；搜不到才用发送端推来的 artwork。
    final useMatched = _matchedCover.isNotEmpty;
    final cover = useMatched ? _matchedCover : artwork;
    return StageTrack(
      id: '${s.title}|${s.artist}|${s.album}',
      title: s.title.trim(),
      artist: s.artist.trim(),
      album: s.album.trim(),
      coverUrl: cover,
      coverThumbUrl: cover,
      // 发送端推来的封面经本地 HTTP 服务转出，不需要飞牛 Cookie；匹配到的
      // 飞牛曲库封面在 NAS 上，必须带 music-token 才能取到。
      coverHeaders: useMatched ? api?.coverHeaders() : null,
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
  ValueListenable<Duration> get progressListenable => _progress;

  @override
  Duration get position => _progress.value;

  @override
  Duration get duration => _session?.duration ?? Duration.zero;

  @override
  bool get paused => _session?.paused ?? true;

  @override
  bool get failed => false;

  @override
  bool get loading => _session == null;

  /// AirPlay 2 会话支持反向控制（AirPlay 1 仍只做接收展示）。
  bool get _remoteCapable => _session?.protocol == 'airplay2';

  @override
  bool get hasPrev => _remoteCapable;

  @override
  bool get hasNext => _remoteCapable;

  /// AirPlay 2 支持把拖动映射成 MediaRemote 的 SeekToPlaybackPosition 命令。
  @override
  bool get canSeek => _remoteCapable;

  @override
  bool get canRestart => false;

  @override
  bool get canFavorite => false;

  @override
  bool get favorite => false;

  @override
  bool get canRepeat => false;

  @override
  MusicRepeat get repeat => MusicRepeat.all;

  @override
  bool get canVolume => false;

  @override
  bool get canQueue => false;

  @override
  double get volume => 1.0;

  @override
  bool get muted => false;

  @override
  void togglePlay() {
    if (_remoteCapable) service.sendRemoteCommand('toggle');
  }

  @override
  void retry() {}

  @override
  void seekTo(Duration target) {
    if (!_remoteCapable) return;
    final total = duration;
    final clamped = target < Duration.zero
        ? Duration.zero
        : total > Duration.zero && target > total
            ? total
            : target;
    // 先乐观更新进度条，避免松手后跳回旧位置；iPad 的进度事件到达后会校正。
    _progress.value = clamped;
    service.sendSeek(clamped);
  }

  @override
  void previous() {
    if (_remoteCapable) service.sendRemoteCommand('previous');
  }

  @override
  void next() {
    if (_remoteCapable) service.sendRemoteCommand('next');
  }

  @override
  void restart() {}

  @override
  void cycleRepeat() {}

  @override
  void toggleFavorite() {}

  @override
  void setVolume(double value) {}

  @override
  void setMuted(bool value) {}
}
