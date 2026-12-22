/// DLNA 音频投屏的播放数据源：把 [DlnaCast]（DIDL 元数据 + 独立 mpv/Media3
/// 播放器）接成 [MusicStageSource]，让音频投屏直接复用探索版播放页
/// （[FnMusicPlayerPage]）的版式、动效与流光歌词，而不是视频投屏那套画面。
///
/// 歌词匹配与视频投屏页同一套：DIDL 元数据（标题/歌手/专辑/时长）→ 飞牛曲库
/// 搜索 → 歌词接口；匹配到的封面在 DIDL 没有 `albumArtURI` 时兜底。
library;

import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../services/dlna/didl.dart';
import '../../services/fnmusic/fn_music_api.dart';
import '../../ui/pages/fn_music/lrc.dart';
import '../music/music_player.dart' show MusicRepeat;
import '../music/music_stage_source.dart';
import '../trailer/trailer_player.dart';
import 'cast_lyrics.dart';
import 'cast_player.dart';

final class DlnaCastStageSource extends ChangeNotifier implements MusicStageSource {
  DlnaCastStageSource({required DlnaCast cast, FnMusicApi? api, this.onEnded})
      : _cast = cast,
        _api = api {
    _progress = ValueNotifier<Duration>(_cast.position);
    _cast.now.addListener(_onCastNow);
    _bindPlayerState();
    _resolveLyrics();
  }

  final DlnaCast _cast;
  final FnMusicApi? _api;

  /// 播放自然结束 / 内核报错：由投屏服务负责停投屏并收起页面。
  final VoidCallback? onEnded;

  ValueListenable<TrailerState>? _state;
  late final ValueNotifier<Duration> _progress;
  bool _disposed = false;
  bool _endReported = false;

  List<LrcLine> _lyrics = const [];
  String _plainLyrics = '';
  String _matchedCover = '';
  bool _lyricsLoading = false;
  String _lyricsSig = '';
  int _lyricGen = 0;

  @override
  void dispose() {
    _disposed = true;
    _lyricGen++;
    _state?.removeListener(_onState);
    _state = null;
    _cast.now.removeListener(_onCastNow);
    _progress.dispose();
    super.dispose();
  }

  void _bindPlayerState() {
    final next = _cast.playerState;
    if (identical(next, _state)) return;
    _state?.removeListener(_onState);
    _state = next;
    _state?.addListener(_onState);
  }

  void _onCastNow() {
    if (_disposed) return;
    _endReported = false;
    _bindPlayerState();
    _progress.value = _cast.position;
    _resolveLyrics();
    notifyListeners();
  }

  void _onState() {
    if (_disposed) return;
    final s = _state?.value;
    if (s == null) return;
    _progress.value = s.position;
    if ((s.ended || s.failed) && !_endReported) {
      _endReported = true;
      // 和视频投屏页一样留一小段缓冲：内核很快会自己清掉状态，别抢在它前面。
      Future<void>.delayed(const Duration(milliseconds: 600), () {
        if (!_disposed) onEnded?.call();
      });
    }
    notifyListeners();
  }

  /// 换片/元数据变化时按 DIDL 元数据匹配飞牛歌词；进度刷新不触发请求。
  void _resolveLyrics() {
    final info = _cast.now.value;
    final title = info?.title?.trim() ?? '';
    final artist = info?.artist ?? '';
    final album = info?.album ?? '';
    final sig = info == null
        ? ''
        : '${info.uri}|$title|$artist|$album|${info.duration?.inMilliseconds ?? 0}';
    if (sig == _lyricsSig) return;
    _lyricsSig = sig;
    final gen = ++_lyricGen;
    _lyrics = const [];
    _plainLyrics = '';
    _matchedCover = '';
    _lyricsLoading = false;
    final api = _api;
    if (info == null || title.isEmpty || api == null) return;
    _lyricsLoading = true;
    final meta = DidlMeta(
      title: info.title,
      artist: info.artist,
      album: info.album,
      duration: info.duration,
      isAudio: true,
    );
    unawaited(() async {
      final resolver = CastLyricResolver(api);
      CastLyrics? r;
      try {
        r = await resolver.resolve(meta);
      } catch (_) {
        r = null;
      }
      if (_disposed || gen != _lyricGen) return;
      var cover = r?.coverUrl ?? '';
      // 没匹配到歌词（候选歌没歌词）也单独补一张封面：投屏页缺封面比缺歌词显眼。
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
    final info = _cast.now.value;
    if (info == null) return null;
    final artwork = info.artwork?.trim() ?? '';
    final artworkOk = artwork.isNotEmpty && Uri.tryParse(artwork)?.hasScheme == true;
    // 飞牛曲库搜到的封面优先（控制点给的 albumArtURI 常常带 token 或不可达），
    // 没匹配到才退回 DIDL 自带封面。
    final useMatched = _matchedCover.isNotEmpty;
    final cover = useMatched ? _matchedCover : (artworkOk ? artwork : '');
    return StageTrack(
      id: info.uri.toString(),
      title: info.title?.trim() ?? '',
      artist: info.artist?.trim() ?? '',
      album: info.album?.trim() ?? '',
      coverUrl: cover,
      coverThumbUrl: cover,
      // 匹配到的封面在飞牛 NAS 上，请求要带 music-token Cookie，否则 401/403
      // 只显示占位图标；控制点给的 albumArtURI 是外部的，不带飞牛头。
      coverHeaders: useMatched ? _api?.coverHeaders() : null,
    );
  }

  @override
  List<LrcLine> get lyrics => _lyrics;

  @override
  String get plainLyrics => _plainLyrics;

  @override
  bool get lyricsLoading => _lyricsLoading;

  @override
  String? get lyricsError => null;

  @override
  ValueListenable<Duration> get progressListenable => _progress;

  @override
  Duration get position => _progress.value;

  @override
  Duration get duration {
    final d = _state?.value.duration ?? Duration.zero;
    if (d > Duration.zero) return d;
    return _cast.now.value?.duration ?? Duration.zero;
  }

  @override
  bool get paused => _state?.value.paused ?? true;

  @override
  bool get failed => _state?.value.failed ?? false;

  @override
  bool get loading {
    final s = _state?.value;
    return s != null && !s.ready && !s.failed;
  }

  @override
  bool get hasPrev => false;

  @override
  bool get hasNext => false;

  @override
  bool get canSeek => true;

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
  double get volume => _state?.value.volume ?? 1.0;

  @override
  bool get muted => _state?.value.muted ?? false;

  @override
  void togglePlay() {
    final s = _state?.value;
    if (s == null) return;
    if (s.paused) {
      unawaited(_cast.resume());
    } else {
      unawaited(_cast.pause());
    }
  }

  @override
  void retry() {}

  @override
  void seekTo(Duration target) {
    var t = target < Duration.zero ? Duration.zero : target;
    final total = duration;
    if (total > Duration.zero && t > total) t = total;
    _progress.value = t;
    unawaited(_cast.seek(t));
  }

  @override
  void previous() {}

  @override
  void next() {}

  @override
  void restart() {}

  @override
  void cycleRepeat() {}

  @override
  void toggleFavorite() {}

  @override
  void setVolume(double value) {
    unawaited(_cast.setVolume((value.clamp(0.0, 1.0) * 100).round()));
  }

  @override
  void setMuted(bool value) {
    unawaited(_cast.setMuted(value));
  }
}
