/// 小米妙播投屏的播放数据源：把 [MiplayService] 的会话（[MiplaySession]）
/// 接成 [MusicStageSource]，让妙播音频直接复用探索版播放页
/// （[FnMusicPlayerPage]）的版式、动效与流光歌词，而不是另画一套投屏页。
///
/// 歌词优先用手机内嵌的 `mLrc`；没有就按会话元数据（标题/歌手/专辑/时长）
/// 去飞牛曲库匹配。播放/暂停、切歌、拖动、音量都通过控制通道回推手机。
library;

import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../services/dlna/didl.dart';
import '../../services/fnmusic/fn_music_api.dart';
import '../../services/miplay/miplay_service.dart';
import '../../services/miplay/miplay_session.dart';
import '../../ui/pages/fn_music/lrc.dart';
import '../dlna/cast_lyrics.dart';
import '../music/music_player.dart' show MusicRepeat;
import '../music/music_stage_source.dart';

final class MiplayStageSource extends ChangeNotifier implements MusicStageSource {
  MiplayStageSource({required this.service, this.api}) {
    _progress = ValueNotifier<Duration>(_session?.position ?? Duration.zero);
    service.session.addListener(_onSession);
    _syncLyrics();
  }

  final MiplayService service;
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

  MiplaySession? get _session => service.session.value;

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

  /// 换歌或内嵌歌词变化时才重新找歌词，进度刷新不触发请求。
  void _syncLyrics() {
    final s = _session;
    final sig = s == null ? '' : '${s.trackId}\u0000${s.title}\u0000${s.artist}\u0000${s.album}\u0000${s.lyrics}';
    if (sig == _lyricSig) return;
    _lyricSig = sig;
    final gen = ++_lyricGen;
    _lyrics = const [];
    _plainLyrics = '';
    _lyricsLoading = false;
    _lyricsError = null;
    _matchedCover = '';
    if (s == null) return;
    final inline = castLyricsFromInline(s.lyrics);
    if (inline != null) {
      _lyrics = inline.lines;
      _plainLyrics = inline.plain;
      return;
    }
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
    unawaited(CastLyricResolver(api).resolve(meta).then((r) {
      if (_disposed || gen != _lyricGen) return;
      _lyricsLoading = false;
      if (r != null && !r.isEmpty) {
        _lyrics = r.lines;
        _plainLyrics = r.plain;
        _matchedCover = r.coverUrl;
      }
      notifyListeners();
    }, onError: (Object e) {
      if (_disposed || gen != _lyricGen) return;
      _lyricsLoading = false;
      _lyricsError = '$e';
      notifyListeners();
    }));
  }

  @override
  StageTrack? get track {
    final s = _session;
    if (s == null || !s.hasMedia) return null;
    final artwork = s.artwork.trim();
    final cover = artwork.isNotEmpty ? artwork : _matchedCover;
    return StageTrack(
      id: '${s.trackId}|${s.title}|${s.artist}|${s.album}',
      title: s.title.trim(),
      artist: s.artist.trim(),
      album: s.album.trim(),
      coverUrl: cover,
      coverThumbUrl: cover,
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
  bool get paused => !(_session?.playing ?? false);

  @override
  bool get failed => false;

  @override
  bool get loading => _session == null;

  @override
  bool get hasPrev => true;

  @override
  bool get hasNext => true;

  @override
  bool get canSeek => (_session?.durationMs ?? 0) > 0;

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
  bool get canVolume => true;

  @override
  bool get canQueue => false;

  @override
  double get volume => ((_session?.volume ?? 50) / 100).clamp(0.0, 1.0);

  @override
  bool get muted => false;

  @override
  void togglePlay() => service.togglePlay();

  @override
  void retry() {}

  @override
  void seekTo(Duration target) {
    final s = _session;
    if (s == null) return;
    var ms = target.inMilliseconds;
    if (ms < 0) ms = 0;
    if (s.durationMs > 0 && ms > s.durationMs) ms = s.durationMs;
    service.seek(Duration(milliseconds: ms));
  }

  @override
  void previous() => service.previous();

  @override
  void next() => service.next();

  @override
  void restart() {}

  @override
  void cycleRepeat() {}

  @override
  void toggleFavorite() {}

  @override
  void setVolume(double value) {
    service.setVolume((value.clamp(0.0, 1.0) * 100).round());
  }

  @override
  void setMuted(bool value) {}
}
