import 'dart:async';

import 'package:flutter/material.dart';

import '../../../app/app_services.dart';
import '../../../core/log/app_log.dart';
import '../../../l10n/l10n.dart';
import '../../../playback/music/music_player.dart';
import '../../../services/fnmusic/fn_music_api.dart';
import '../../core/navigation.dart';
import '../../focus/focus_zone.dart';
import '../../focus/tv_focusable.dart';
import '../../theme/tokens.dart';
import '../../widgets/common.dart';
import '../../widgets/media_row.dart';
import '../../widgets/net_image.dart';
import 'fn_music_detail_page.dart';
import 'fn_music_player_page.dart';
import 'fn_music_sign_in_page.dart';

/// 音乐侧栏里的库入口：
/// - [favorites]：收藏的歌曲；
/// - [recent]：最近播放；
/// - [albums]：专辑墙；
/// - [artists]：歌手墙；
/// - [genres]：风格墙（点进去是该风格的歌曲列表）；
/// - [playlists]：歌单墙（点进去是该歌单的歌曲列表）。
enum FnMusicLibraryKind {
  favorites(Icons.favorite_rounded),
  recent(Icons.schedule_rounded),
  albums(Icons.album_rounded),
  artists(Icons.mic_external_on_rounded),
  genres(Icons.category_rounded),
  playlists(Icons.queue_music_rounded);

  const FnMusicLibraryKind(this.icon);

  final IconData icon;

  String title(L10n l10n) => switch (this) {
        favorites => l10n.musicFavorites,
        recent => l10n.musicRecentPlayed,
        albums => l10n.musicAlbums,
        artists => l10n.musicArtists,
        genres => l10n.musicGenres,
        playlists => l10n.musicPlaylists,
      };
}

/// 音乐库页面：一半是「歌曲列表」（收藏/最近），一半是「方卡网格」
/// （专辑/歌手/风格/歌单）。都带悬浮播放条之外同样的版式：左边距 contentLeft，
/// 顶部留 100 给侧栏收起后的呼吸空间。
class FnMusicLibraryPage extends StatefulWidget {
  const FnMusicLibraryPage({super.key, required this.kind});

  final FnMusicLibraryKind kind;

  @override
  State<FnMusicLibraryPage> createState() => _FnMusicLibraryPageState();
}

class _FnMusicLibraryPageState extends State<FnMusicLibraryPage> {
  List<FnMusicSong>? _songs;
  List<FnMusicAlbum>? _albums;
  List<FnMusicArtist>? _artists;
  List<FnMusicGenre>? _genres;
  List<FnMusicPlaylist>? _playlists;
  String? _error;
  bool _busy = false;

  FnMusicApi get _api => AppServicesScope.read(context).music!;

  /// build 里拿接口对象用可空版：未登录时 render 分支不应抛空判。
  FnMusicApi? get _musicApi => AppServicesScope.read(context).music;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _reload());
  }

  Future<void> _reload() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    final api = _api;
    try {
      switch (widget.kind) {
        case FnMusicLibraryKind.favorites:
          final songs = await api.favorites();
          if (mounted) setState(() => _songs = songs);
        case FnMusicLibraryKind.recent:
          final songs = await api.recentPlayed(size: 200);
          if (mounted) setState(() => _songs = songs);
        case FnMusicLibraryKind.albums:
          final albums = await api.albums();
          if (mounted) setState(() => _albums = albums);
        case FnMusicLibraryKind.artists:
          final artists = await api.artists();
          if (mounted) setState(() => _artists = artists);
        case FnMusicLibraryKind.genres:
          final genres = await api.genres();
          if (mounted) setState(() => _genres = genres);
        case FnMusicLibraryKind.playlists:
          final playlists = await api.playlists();
          if (mounted) setState(() => _playlists = playlists);
      }
    } catch (e) {
      AppLog.write('[fnmusic] library ${widget.kind.name} failed: $e');
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _playSongs(List<FnMusicSong> songs, int index) async {
    final api = AppServicesScope.read(context).music;
    if (api == null || songs.isEmpty) return;
    await MusicPlayer.instance.playQueue(songs, index: index, api: api);
    if (!mounted) return;
    await Navigator.of(context, rootNavigator: true)
        .push(tvRoute(const FnMusicPlayerPage(), name: 'fnmusic:player'));
  }

  void _openAlbum(FnMusicAlbum a) =>
      Navigator.of(context).push(tvRoute(FnMusicDetailPage.album(a), name: 'fnmusic:album:${a.id}'));
  void _openArtist(FnMusicArtist a) =>
      Navigator.of(context).push(tvRoute(FnMusicDetailPage.artist(a), name: 'fnmusic:artist:${a.id}'));
  void _openPlaylist(FnMusicPlaylist p) =>
      Navigator.of(context).push(tvRoute(FnMusicDetailPage.playlist(p), name: 'fnmusic:playlist:${p.id}'));
  void _openGenre(FnMusicGenre g) =>
      Navigator.of(context).push(tvRoute(FnMusicDetailPage.genre(g), name: 'fnmusic:genre:${g.id}'));

  Future<void> _openSignIn() async {
    await Navigator.of(context, rootNavigator: true)
        .push(tvRoute(const FnMusicSignInPage(), name: 'fnmusic:signin'));
    if (mounted) _reload();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final services = AppServicesScope.of(context);
    if (!services.musicSignedIn) {
      return ColoredBox(
        color: Zc.background,
        child: Center(
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(l10n.musicConnectTitle, style: Zt.title),
            const SizedBox(height: 12),
            Text(l10n.musicConnectHint, style: Zt.body.copyWith(color: Zc.textMuted)),
            const SizedBox(height: 28),
            TvButton(label: l10n.signIn, icon: Icons.music_note_rounded, onSelect: _openSignIn, autofocus: true),
          ]),
        ),
      );
    }
    return ColoredBox(
      color: Zc.background,
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(contentLeft, 56, 120, 8),
          child: Row(children: [
            Icon(widget.kind.icon, size: 38, color: Colors.white),
            const SizedBox(width: 16),
            Text(widget.kind.title(l10n), style: Zt.display.copyWith(fontSize: 42)),
            const Spacer(),
            TvButton(label: l10n.tryAgain, icon: Icons.refresh_rounded, onSelect: _reload),
          ]),
        ),
        Expanded(child: _body(l10n, services)),
      ]),
    );
  }

  Widget _body(L10n l10n, AppServices services) {
    if (_busy && !_hasData) {
      return const Center(child: CircularProgressIndicator(strokeWidth: 3));
    }
    if (_error != null && !_hasData) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(contentLeft, 20, 120, 0),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(l10n.musicLoadFailed(_error!), style: Zt.body),
          const SizedBox(height: 20),
          TvButton(label: l10n.tryAgain, icon: Icons.refresh_rounded, onSelect: _reload),
        ]),
      );
    }
    switch (widget.kind) {
      case FnMusicLibraryKind.favorites:
      case FnMusicLibraryKind.recent:
        final songs = _songs ?? const <FnMusicSong>[];
        if (songs.isEmpty) return _empty(l10n);
        return _songList(songs);
      case FnMusicLibraryKind.albums:
        final albums = _albums ?? const <FnMusicAlbum>[];
        if (albums.isEmpty) return _empty(l10n);
        return _grid(
          count: albums.length,
          builder: (i) => _SquareCard(
            title: albums[i].name,
            subtitle: albums[i].artist,
            coverUrl: _api.coverUrl(albums[i].coverId, size: 600),
            headers: _api.coverHeaders(),
            autofocus: i == 0,
            onSelect: () => _openAlbum(albums[i]),
          ),
        );
      case FnMusicLibraryKind.artists:
        final artists = _artists ?? const <FnMusicArtist>[];
        if (artists.isEmpty) return _empty(l10n);
        return _grid(
          count: artists.length,
          builder: (i) => _SquareCard(
            title: artists[i].name,
            subtitle: l10n.musicTrackCount(artists[i].trackCount),
            coverUrl: _api.coverUrl(artists[i].coverId, size: 600),
            headers: _api.coverHeaders(),
            round: true,
            autofocus: i == 0,
            onSelect: () => _openArtist(artists[i]),
          ),
        );
      case FnMusicLibraryKind.genres:
        final genres = _genres ?? const <FnMusicGenre>[];
        if (genres.isEmpty) return _empty(l10n);
        return _grid(
          count: genres.length,
          builder: (i) => _SquareCard(
            title: genres[i].name,
            subtitle: l10n.musicTrackCount(genres[i].trackCount),
            coverUrl: '',
            headers: const {},
            icon: Icons.category_rounded,
            autofocus: i == 0,
            onSelect: () => _openGenre(genres[i]),
          ),
        );
      case FnMusicLibraryKind.playlists:
        final playlists = _playlists ?? const <FnMusicPlaylist>[];
        if (playlists.isEmpty) return _empty(l10n);
        final api = _musicApi;
        return _grid(
          count: playlists.length,
          builder: (i) => _SquareCard(
            title: playlists[i].name,
            subtitle: l10n.musicTrackCount(playlists[i].trackCount),
            coverUrl: api?.coverUrl(playlists[i].coverId, size: 600) ?? '',
            headers: api?.coverHeaders() ?? const {},
            icon: Icons.queue_music_rounded,
            autofocus: i == 0,
            onSelect: () => _openPlaylist(playlists[i]),
          ),
        );
    }
  }

  bool get _hasData =>
      _songs != null || _albums != null || _artists != null || _genres != null || _playlists != null;

  Widget _empty(L10n l10n) => Padding(
        padding: const EdgeInsets.fromLTRB(contentLeft, 20, 120, 0),
        child: Text(l10n.musicEmpty, style: Zt.body.copyWith(color: Zc.textMuted)),
      );

  Widget _songList(List<FnMusicSong> songs) {
    final headers = _api.coverHeaders();
    return ListView.separated(
      padding: const EdgeInsets.fromLTRB(contentLeft, 12, 120, 120),
      itemCount: songs.length,
      separatorBuilder: (_, _) => const SizedBox(height: 4),
      itemBuilder: (context, i) => _SongRow(
        no: i + 1,
        song: songs[i],
        coverUrl: _api.coverUrl(songs[i].coverId, size: 200),
        headers: headers,
        autofocus: i == 0,
        onSelect: () => _playSongs(songs, i),
      ),
    );
  }

  Widget _grid({required int count, required Widget Function(int) builder}) {
    final width = MediaQuery.sizeOf(context).width;
    const cardW = 190.0;
    const gap = 26.0;
    final cols = ((width - contentLeft - 120 + gap) / (cardW + gap)).floor().clamp(2, 7);
    return FocusZone(
      debugLabel: 'music-lib:${widget.kind.name}',
      child: GridView.builder(
        clipBehavior: Clip.none,
        padding: const EdgeInsets.fromLTRB(contentLeft, 12, 120, 140),
        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: cols,
          mainAxisSpacing: 24,
          crossAxisSpacing: gap,
          childAspectRatio: cardW / (cardW + 64),
        ),
        itemCount: count,
        itemBuilder: (context, i) => Align(alignment: Alignment.topLeft, child: builder(i)),
      ),
    );
  }
}

/// 方形封面卡（专辑/歌手/风格/歌单）。与首页的卡同尺寸同比例。
class _SquareCard extends StatelessWidget {
  const _SquareCard({
    required this.title,
    required this.subtitle,
    required this.coverUrl,
    required this.headers,
    required this.onSelect,
    this.icon,
    this.round = false,
    this.autofocus = false,
  });

  final String title;
  final String subtitle;
  final String coverUrl;
  final Map<String, String> headers;
  final VoidCallback onSelect;
  final IconData? icon;
  final bool round;
  final bool autofocus;

  @override
  Widget build(BuildContext context) {
    const w = 190.0;
    return TvFocusable(
      autofocus: autofocus,
      onSelect: onSelect,
      builder: (context, focused) => AnimatedScale(
        scale: focused ? 1.05 : 1,
        duration: Zm.fast,
        curve: Zm.curve,
        child: SizedBox(
          width: w,
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(round ? w / 2 : 14),
              child: SizedBox(
                width: w,
                height: w,
                child: coverUrl.isEmpty
                    ? ColoredBox(
                        color: Zc.surfaceHigh,
                        child: Icon(icon ?? Icons.album_rounded, size: 64, color: Zc.textMuted),
                      )
                    : NetImage(url: Uri.parse(coverUrl), width: w, height: w, headers: headers),
              ),
            ),
            const SizedBox(height: 10),
            Text(title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Zt.label.copyWith(fontSize: 21, color: focused ? Colors.white : Zc.text)),
            if (subtitle.isNotEmpty)
              Text(subtitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Zt.caption.copyWith(fontSize: 18, color: Zc.textMuted)),
          ]),
        ),
      ),
    );
  }
}

/// 歌曲行：序号 + 小封面 + 歌名/歌手 + 时长。确认键从这一首起播整队。
class _SongRow extends StatelessWidget {
  const _SongRow({
    required this.no,
    required this.song,
    required this.coverUrl,
    required this.headers,
    required this.onSelect,
    this.autofocus = false,
  });

  final int no;
  final FnMusicSong song;
  final String coverUrl;
  final Map<String, String> headers;
  final VoidCallback onSelect;
  final bool autofocus;

  String _format(double seconds) {
    final d = Duration(seconds: seconds.round());
    final m = d.inMinutes;
    final s = d.inSeconds % 60;
    return '$m:${s.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    return TvFocusable(
      autofocus: autofocus,
      onSelect: onSelect,
      builder: (context, focused) => AnimatedContainer(
        duration: Zm.fast,
        curve: Zm.curve,
        height: 76,
        padding: const EdgeInsets.symmetric(horizontal: 14),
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
          ClipRRect(
            borderRadius: BorderRadius.circular(10),
            child: SizedBox(
              width: 52,
              height: 52,
              child: coverUrl.isEmpty
                  ? ColoredBox(
                      color: Zc.surfaceHigh,
                      child: Icon(Icons.music_note_rounded, size: 26, color: Zc.textMuted))
                  : NetImage(url: Uri.parse(coverUrl), width: 52, height: 52, headers: headers),
            ),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisAlignment: MainAxisAlignment.center, children: [
              Text(song.title, maxLines: 1, overflow: TextOverflow.ellipsis, style: Zt.label.copyWith(fontSize: 22)),
              Text('${song.artist} · ${song.album}',
                  maxLines: 1, overflow: TextOverflow.ellipsis, style: Zt.caption.copyWith(fontSize: 18, color: Zc.textMuted)),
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
