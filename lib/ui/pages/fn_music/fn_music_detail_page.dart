import 'package:flutter/material.dart';

import '../../../app/app_services.dart';
import '../../../core/log/app_log.dart';
import '../../../l10n/l10n.dart';
import '../../../playback/music/music_player.dart';
import '../../../services/fnmusic/fn_music_api.dart';
import '../../core/navigation.dart';
import '../../focus/tv_focusable.dart';
import '../../theme/tokens.dart';
import '../../widgets/common.dart';
import '../../widgets/media_row.dart' show contentLeft;
import '../../widgets/net_image.dart';
import 'fn_music_player_page.dart';

/// 专辑 / 歌手 / 歌单详情。三个入口同一套版式：左边大封面 + 标题 + 播放全部，
/// 右边歌曲列表；确认键从选中那首起播整队。
class FnMusicDetailPage extends StatefulWidget {
  const FnMusicDetailPage.album(this.album, {super.key})
      : artist = null,
        playlist = null,
        genre = null;

  const FnMusicDetailPage.artist(this.artist, {super.key})
      : album = null,
        playlist = null,
        genre = null;

  const FnMusicDetailPage.playlist(this.playlist, {super.key})
      : album = null,
        artist = null,
        genre = null;

  const FnMusicDetailPage.genre(this.genre, {super.key})
      : album = null,
        artist = null,
        playlist = null;

  final FnMusicAlbum? album;
  final FnMusicArtist? artist;
  final FnMusicPlaylist? playlist;
  final FnMusicGenre? genre;

  @override
  State<FnMusicDetailPage> createState() => _FnMusicDetailPageState();
}

class _FnMusicDetailPageState extends State<FnMusicDetailPage> {
  List<FnMusicSong>? _songs;
  String? _error;
  bool _busy = true;

  String get _title => widget.album?.name ?? widget.artist?.name ?? widget.playlist?.name ?? widget.genre?.name ?? '';

  String? get _coverId => widget.album?.coverId ?? widget.artist?.coverId;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  Future<void> _load() async {
    final api = AppServicesScope.read(context).music;
    if (api == null) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final songs = switch (widget) {
        FnMusicDetailPage(:final album) when album != null => await api.albumSongs(album.id),
        FnMusicDetailPage(:final artist) when artist != null => await api.artistSongs(artist.id),
        FnMusicDetailPage(:final playlist) when playlist != null => await api.playlistSongs(playlist.id),
        FnMusicDetailPage(:final genre) when genre != null => await api.genreSongs(genre.id, name: genre.name),
        _ => throw StateError('no kind'),
      };
      if (!mounted) return;
      setState(() {
        _songs = songs;
        _busy = false;
      });
    } catch (e) {
      AppLog.write('[fnmusic] detail load failed: $e');
      if (!mounted) return;
      setState(() {
        _error = '$e';
        _busy = false;
      });
    }
  }

  Future<void> _play(int index) async {
    final songs = _songs;
    final api = AppServicesScope.read(context).music;
    if (songs == null || songs.isEmpty || api == null) return;
    await MusicPlayer.instance.playQueue(songs, index: index, api: api);
    if (!mounted) return;
    await Navigator.of(context, rootNavigator: true)
        .push(tvRoute(const FnMusicPlayerPage(), name: 'fnmusic:player'));
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final api = AppServicesScope.read(context).music;
    final cover = api?.coverUrl(_coverId ?? '', size: 1024) ?? '';
    final songs = _songs;
    final subtitle = switch (widget) {
      FnMusicDetailPage(:final album) when album != null => album.artist,
      FnMusicDetailPage(:final playlist) when playlist != null =>
        l10n.musicTrackCount(playlist.trackCount),
      FnMusicDetailPage(:final genre) when genre != null => l10n.musicTrackCount(genre.trackCount),
      _ => '',
    };
    return Scaffold(
      backgroundColor: Zc.background,
      body: Padding(
        padding: const EdgeInsets.fromLTRB(contentLeft, 44, contentLeft, 32),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(18),
              child: SizedBox(
                width: 210,
                height: 210,
                child: cover.isEmpty
                    ? ColoredBox(
                        color: Zc.surfaceHigh,
                        child: Icon(Icons.album_rounded, size: 80, color: Zc.textMuted),
                      )
                    : NetImage(url: Uri.parse(cover), width: 210, height: 210, headers: api?.coverHeaders()),
              ),
            ),
            const SizedBox(width: 28),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(_title, style: Zt.title, maxLines: 2, overflow: TextOverflow.ellipsis),
                if (subtitle.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  Text(subtitle, style: Zt.body.copyWith(color: Zc.textMuted)),
                ],
                if (songs != null) ...[
                  const SizedBox(height: 8),
                  Text(l10n.musicTrackCount(songs.length), style: Zt.caption.copyWith(color: Zc.textMuted)),
                ],
                const SizedBox(height: 24),
                TvButton(
                  label: l10n.playAll,
                  icon: Icons.play_arrow_rounded,
                  primary: true,
                  autofocus: true,
                  onSelect: () => _play(0),
                ),
              ]),
            ),
          ]),
          const SizedBox(height: 34),
          Expanded(
            child: _busy
                ? const Center(child: CircularProgressIndicator(strokeWidth: 3))
                : _error != null
                    ? Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Text(l10n.musicLoadFailed(_error!), style: Zt.body),
                        const SizedBox(height: 20),
                        TvButton(label: l10n.tryAgain, icon: Icons.refresh_rounded, onSelect: _load),
                      ])
                    : songs == null || songs.isEmpty
                        ? Text(l10n.musicEmpty, style: Zt.body.copyWith(color: Zc.textMuted))
                        : ListView.separated(
                            itemCount: songs.length,
                            separatorBuilder: (_, _) => const SizedBox(height: 4),
                            itemBuilder: (context, i) => _SongRow(
                              no: i + 1,
                              song: songs[i],
                              headers: api?.coverHeaders() ?? const {},
                              onSelect: () => _play(i),
                            ),
                          ),
          ),
        ]),
      ),
    );
  }
}

class _SongRow extends StatelessWidget {
  const _SongRow({
    required this.no,
    required this.song,
    required this.headers,
    required this.onSelect,
  });

  final int no;
  final FnMusicSong song;
  final Map<String, String> headers;
  final VoidCallback onSelect;

  String _format(double seconds) {
    final d = Duration(seconds: seconds.round());
    final m = d.inMinutes;
    final s = d.inSeconds % 60;
    return '$m:${s.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    return TvFocusable(
      onSelect: onSelect,
      builder: (context, focused) => AnimatedContainer(
        duration: Zm.fast,
        curve: Zm.curve,
        height: 72,
        padding: const EdgeInsets.symmetric(horizontal: 18),
        decoration: BoxDecoration(
          color: focused ? Colors.white.withValues(alpha: 0.14) : Colors.transparent,
          borderRadius: BorderRadius.circular(14),
        ),
        child: Row(children: [
          SizedBox(
            width: 44,
            child: Text('$no',
                style: Zt.label.copyWith(fontSize: 20, color: focused ? Colors.white : Zc.textMuted)),
          ),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisAlignment: MainAxisAlignment.center, children: [
              Text(song.title, maxLines: 1, overflow: TextOverflow.ellipsis, style: Zt.label.copyWith(fontSize: 22)),
              Text(song.artist, maxLines: 1, overflow: TextOverflow.ellipsis, style: Zt.caption.copyWith(fontSize: 18, color: Zc.textMuted)),
            ]),
          ),
          if (song.favorite)
            Padding(
              padding: const EdgeInsets.only(right: 14),
              child: Icon(Icons.favorite_rounded, size: 20, color: Zc.accent),
            ),
          Text(_format(song.duration),
              style: Zt.caption.copyWith(fontSize: 18, color: Zc.textMuted)),
        ]),
      ),
    );
  }
}
