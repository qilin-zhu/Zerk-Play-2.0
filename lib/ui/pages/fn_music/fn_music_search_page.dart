import 'dart:async';

import 'package:flutter/material.dart';

import '../../../app/app_services.dart';
import '../../../core/host.dart';
import '../../../core/log/app_log.dart';
import '../../../l10n/l10n.dart';
import '../../../playback/music/music_player.dart';
import '../../../services/fnmusic/fn_music_api.dart';
import '../../core/navigation.dart';
import '../../focus/focus_zone.dart';
import '../../focus/tv_focusable.dart';
import '../../theme/tokens.dart';
import '../../widgets/common.dart';
import '../../widgets/media_row.dart' show contentLeft;
import '../../widgets/net_image.dart';
import '../../widgets/tv_keyboard.dart';
import 'fn_music_detail_page.dart';
import 'fn_music_player_page.dart';
import 'fn_music_sign_in_page.dart';

/// 音乐搜索：搜歌曲 / 歌手 / 专辑 / 歌单，结果按四段排开。
///
/// 输入框和虚拟键盘照搬 fnOS 影视搜索页（TV 上软键盘输入，Windows 直接敲）。
/// 请求防抖 450ms，并且只认最后一次词的结果——服务端搜索不保证按序返回，
/// 旧词的结果晚到会盖掉新词。
class FnMusicSearchPage extends StatefulWidget {
  const FnMusicSearchPage({super.key});

  @override
  State<FnMusicSearchPage> createState() => _FnMusicSearchPageState();
}

class _FnMusicSearchPageState extends State<FnMusicSearchPage> {
  final _controller = TextEditingController();
  final _field = FocusNode(debugLabel: 'fnmusic-search-field');
  Timer? _debounce;
  String _query = '';
  FnMusicSearchResult? _result;
  String? _error;
  bool _busy = false;

  FnMusicApi get _api => AppServicesScope.read(context).music!;

  @override
  void dispose() {
    _debounce?.cancel();
    _controller.dispose();
    _field.dispose();
    super.dispose();
  }

  void _onChanged(String text) {
    _debounce?.cancel();
    final q = text.trim();
    if (q.isEmpty) {
      setState(() {
        _query = '';
        _result = null;
        _error = null;
        _busy = false;
      });
      return;
    }
    _debounce = Timer(const Duration(milliseconds: 450), () => _search(q));
  }

  Future<void> _search(String q) async {
    if (q == _query && _result != null) return;
    _query = q;
    setState(() {
      _busy = true;
      _error = null;
    });
    final api = _api;
    try {
      final r = await api.search(q);
      if (!mounted || q != _query) return;
      setState(() {
        _result = r;
        _busy = false;
      });
      AppLog.write('[fnmusic] search "$q" -> ${r.songs.length}/${r.albums.length}/${r.artists.length}/${r.playlists.length}');
    } catch (e) {
      if (!mounted || q != _query) return;
      setState(() {
        _error = '$e';
        _busy = false;
      });
    }
  }

  Future<void> _playSong(List<FnMusicSong> songs, int index) async {
    final api = AppServicesScope.read(context).music;
    if (api == null) return;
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

  Future<void> _openSignIn() async {
    await Navigator.of(context, rootNavigator: true)
        .push(tvRoute(const FnMusicSignInPage(), name: 'fnmusic:signin'));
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
    return Material(
      color: Zc.background,
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Padding(
          padding: const EdgeInsets.only(left: contentLeft, top: 70, right: 600, bottom: 28),
          child: FocusZone(
            debugLabel: 'fnmusic-search-field',
            child: ListenableBuilder(
              listenable: _field,
              builder: (context, _) => AnimatedContainer(
                duration: Zm.fast,
                padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 6),
                decoration: BoxDecoration(
                  color: _field.hasFocus ? Zc.surfaceTop : Zc.surface,
                  borderRadius: BorderRadius.circular(40),
                  border: Border.all(color: _field.hasFocus ? Colors.white : Zc.outline, width: 2),
                ),
                child: Row(children: [
                  const Icon(Icons.search_rounded, size: 34, color: Zc.textMuted),
                  const SizedBox(width: 18),
                  Expanded(
                    child: TextField(
                      controller: _controller,
                      focusNode: _field,
                      autofocus: true,
                      keyboardType: Host.isAndroid ? TextInputType.none : null,
                      autocorrect: false,
                      enableSuggestions: false,
                      onChanged: _onChanged,
                      onSubmitted: (v) {
                        _onChanged(v);
                        ZoneNavigator.move(TraversalDirection.down);
                      },
                      style: Zt.title.copyWith(fontWeight: FontWeight.w500),
                      cursorColor: Zc.accent,
                      decoration: InputDecoration(
                        border: InputBorder.none,
                        hintText: l10n.musicSearchHint,
                        hintStyle: Zt.title.copyWith(color: Zc.textFaint, fontWeight: FontWeight.w400),
                      ),
                    ),
                  ),
                  if (_busy) const SizedBox(width: 26, height: 26, child: CircularProgressIndicator(strokeWidth: 3)),
                ]),
              ),
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.only(left: contentLeft, bottom: 30),
          child: TvKeyboard(controller: _controller, onChanged: _onChanged),
        ),
        Expanded(child: _results(l10n)),
      ]),
    );
  }

  Widget _results(L10n l10n) {
    if (_error != null) {
      return Padding(
        padding: const EdgeInsets.only(left: contentLeft, top: 10, right: 120),
        child: Text(l10n.musicLoadFailed(_error!), style: Zt.body),
      );
    }
    if (_query.isEmpty) {
      return Padding(
        padding: const EdgeInsets.only(left: contentLeft, top: 10, right: 120),
        child: Text(l10n.musicSearchEmpty, style: Zt.body.copyWith(color: Zc.textFaint)),
      );
    }
    final r = _result;
    if (r == null) return const SizedBox.shrink();
    if (r.isEmpty) {
      return Padding(
        padding: const EdgeInsets.only(left: contentLeft, top: 10, right: 120),
        child: Text(l10n.musicNoResults(_query), style: Zt.body.copyWith(color: Zc.textFaint)),
      );
    }
    final api = _api;
    final headers = api.coverHeaders();
    return FocusZone(
      debugLabel: 'fnmusic-search-results',
      child: ListView(
        padding: const EdgeInsets.fromLTRB(contentLeft, 4, 120, 140),
        children: [
          for (final e in _songs(l10n, r.songs, api, headers)) e,
          for (final e in _artists(l10n, r.artists, api, headers)) e,
          for (final e in _albums(l10n, r.albums, api, headers)) e,
          for (final e in _playlists(l10n, r.playlists)) e,
        ],
      ),
    );
  }

  List<Widget> _section(String title, List<Widget> children) => [
        if (children.isNotEmpty) ...[
          Padding(
            padding: const EdgeInsets.only(top: 18, bottom: 12),
            child: Text(title, style: Zt.rowTitle.copyWith(fontSize: 26)),
          ),
          ...children,
        ],
      ];

  List<Widget> _songs(L10n l10n, List<FnMusicSong> songs, FnMusicApi api, Map<String, String> headers) {
    if (songs.isEmpty) return const [];
    return _section(l10n.musicSongs, [
      for (var i = 0; i < songs.length; i++)
        _ResultRow(
          coverUrl: api.coverUrl(songs[i].coverId, size: 200),
          headers: headers,
          title: songs[i].title,
          subtitle: '${songs[i].artist} · ${songs[i].album}',
          onSelect: () => _playSong(songs, i),
        ),
    ]);
  }

  List<Widget> _artists(L10n l10n, List<FnMusicArtist> artists, FnMusicApi api, Map<String, String> headers) {
    if (artists.isEmpty) return const [];
    return _section(l10n.musicArtists, [
      for (final a in artists)
        _ResultRow(
          coverUrl: api.coverUrl(a.coverId, size: 200),
          headers: headers,
          round: true,
          title: a.name,
          subtitle: l10n.musicTrackCount(a.trackCount),
          onSelect: () => _openArtist(a),
        ),
    ]);
  }

  List<Widget> _albums(L10n l10n, List<FnMusicAlbum> albums, FnMusicApi api, Map<String, String> headers) {
    if (albums.isEmpty) return const [];
    return _section(l10n.musicAlbums, [
      for (final a in albums)
        _ResultRow(
          coverUrl: api.coverUrl(a.coverId, size: 200),
          headers: headers,
          title: a.name,
          subtitle: a.artist,
          onSelect: () => _openAlbum(a),
        ),
    ]);
  }

  List<Widget> _playlists(L10n l10n, List<FnMusicPlaylist> playlists) {
    if (playlists.isEmpty) return const [];
    return _section(l10n.musicPlaylists, [
      for (final p in playlists)
        _ResultRow(
          coverUrl: '',
          headers: const {},
          icon: Icons.queue_music_rounded,
          title: p.name,
          subtitle: l10n.musicTrackCount(p.trackCount),
          onSelect: () => _openPlaylist(p),
        ),
    ]);
  }
}

class _ResultRow extends StatelessWidget {
  const _ResultRow({
    required this.coverUrl,
    required this.headers,
    required this.title,
    required this.subtitle,
    required this.onSelect,
    this.round = false,
    this.icon,
  });

  final String coverUrl;
  final Map<String, String> headers;
  final String title;
  final String subtitle;
  final VoidCallback onSelect;
  final bool round;
  final IconData? icon;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: TvFocusable(
        onSelect: onSelect,
        builder: (context, focused) => AnimatedContainer(
          duration: Zm.fast,
          curve: Zm.curve,
          height: 72,
          padding: const EdgeInsets.symmetric(horizontal: 14),
          decoration: BoxDecoration(
            color: focused ? Colors.white.withValues(alpha: 0.14) : Colors.transparent,
            borderRadius: BorderRadius.circular(14),
          ),
          child: Row(children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(round ? 24 : 10),
              child: SizedBox(
                width: 48,
                height: 48,
                child: coverUrl.isEmpty
                    ? ColoredBox(
                        color: Zc.surfaceHigh,
                        child: Icon(icon ?? Icons.music_note_rounded, size: 24, color: Zc.textMuted))
                    : NetImage(url: Uri.parse(coverUrl), width: 48, height: 48, headers: headers),
              ),
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Text(title, maxLines: 1, overflow: TextOverflow.ellipsis, style: Zt.label.copyWith(fontSize: 22)),
                    Text(subtitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Zt.caption.copyWith(fontSize: 18, color: Zc.textMuted)),
                  ]),
            ),
          ]),
        ),
      ),
    );
  }
}
