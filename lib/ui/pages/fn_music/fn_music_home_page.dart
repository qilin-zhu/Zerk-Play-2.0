import 'dart:async';
import 'dart:ui' show ImageFilter, TileMode;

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
import '../../widgets/media_row.dart';
import '../../widgets/net_image.dart';
import 'fn_music_detail_page.dart';
import 'fn_music_player_page.dart';
import 'fn_music_sign_in_page.dart';

/// 飞牛音乐首页：纵向一列 MediaRow（专辑/歌单/歌手/喜欢的歌曲/最近播放）。
///
/// 与影视首页的「一屏一行 + 海报舞台」不同：音乐没有 16:9 海报可铺，封面
/// 是方图，直接用资料库式的自由纵列就够了。行内横向是 MediaRow 的焦点区，
/// 行间交给几何遍历——这里没有浮在左上的装饰层，方向键不会跑偏。
class FnMusicHomePage extends StatefulWidget {
  const FnMusicHomePage({super.key});

  @override
  State<FnMusicHomePage> createState() => _FnMusicHomePageState();
}

class _FnMusicHomePageState extends State<FnMusicHomePage> {
  List<FnMusicAlbum>? _albums;
  List<FnMusicPlaylist>? _playlists;
  List<FnMusicArtist>? _artists;
  List<FnMusicSong>? _favorites;
  List<FnMusicSong>? _recent;
  String? _error;
  bool _busy = false;

  /// 行数据的改动都会触发它，播放页从队列返回后靠它刷新「正在播放」角标。
  final _nowPlaying = ValueNotifier<int>(0);

  @override
  void initState() {
    super.initState();
    AppLog.write('[fnmusic] home build rows-v1');
    MusicPlayer.instance.addListener(_bump);
    WidgetsBinding.instance.addPostFrameCallback((_) => _reload());
  }

  @override
  void dispose() {
    MusicPlayer.instance.removeListener(_bump);
    _nowPlaying.dispose();
    super.dispose();
  }

  void _bump() => _nowPlaying.value++;

  FnMusicApi get _api => AppServicesScope.read(context).music!;

  Future<void> _reload() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    final api = _api;
    // 顺序拉取：行一条条出现，不给同一台 NAS 叠六个并发。
    final albums = await _step(() => api.albumsPage(size: 24));
    if (!mounted) return;
    setState(() => _albums = albums);
    final playlists = await _step(api.playlists);
    if (!mounted) return;
    setState(() => _playlists = playlists);
    final artists = await _step(() => api.artists());
    if (!mounted) return;
    setState(() => _artists = artists);
    final favorites = await _step(() => api.favorites().then((l) => l.take(30).toList()));
    if (!mounted) return;
    setState(() => _favorites = favorites);
    final recent = await _step(() => api.recentPlayed(size: 30));
    if (!mounted) return;
    setState(() {
      _recent = recent;
      _busy = false;
    });
  }

  /// 单行失败不拖垮整页：该行置空跳过，其余行照常。
  Future<T?> _step<T>(Future<T> Function() task) async {
    try {
      return await task();
    } catch (e) {
      AppLog.write('[fnmusic] home row failed: $e');
      if (mounted) setState(() => _error ??= '$e');
      return null;
    }
  }

  // ---- actions ------------------------------------------------------------

  Future<void> _openSignIn() async {
    await Navigator.of(context).push(tvRoute(const FnMusicSignInPage(), name: 'fnmusic:signin'));
    if (mounted) _reload();
  }

  Future<void> _playAll(List<FnMusicSong> songs, {int index = 0}) async {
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

  void _openPlayer() => Navigator.of(context, rootNavigator: true)
      .push(tvRoute(const FnMusicPlayerPage(), name: 'fnmusic:player'));

  // ---- build ---------------------------------------------------------------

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

    final rows = <Widget>[];
    if (_nowPlaying.value >= 0 && MusicPlayer.instance.active) {
      rows.add(ValueListenableBuilder<int>(
        valueListenable: _nowPlaying,
        builder: (context, _, _) {
          final player = MusicPlayer.instance;
          final song = player.current;
          if (song == null) return const SizedBox.shrink();
          return Padding(
            padding: const EdgeInsets.only(left: contentLeft, right: contentLeft, top: 20, bottom: 8),
            child: _NowPlayingBar(
              song: song,
              api: _api,
              paused: player.paused,
              onToggle: () => unawaited(MusicPlayer.instance.toggle()),
              onPrev: player.hasPrev ? () => unawaited(MusicPlayer.instance.previous()) : null,
              onNext: player.hasNext ? () => unawaited(MusicPlayer.instance.next()) : null,
              onSelect: _openPlayer,
            ),
          );
        },
      ));
    }
    final albums = _albums;
    if (albums != null && albums.isNotEmpty) {
      rows.add(_albumRow(l10n.musicRecentAlbums, albums));
    } else if (_busy) {
      rows.add(const SkeletonRow(cardWidth: _cardW, cardHeight: _cardW + 64));
    }
    final playlists = _playlists;
    if (playlists != null && playlists.isNotEmpty) rows.add(_playlistRow(playlists));
    final artists = _artists;
    if (artists != null && artists.isNotEmpty) rows.add(_artistRow(artists));
    final favorites = _favorites;
    if (favorites != null && favorites.isNotEmpty) {
      rows.add(_trackRow(l10n.musicFavorites, favorites));
    }
    final recent = _recent;
    if (recent != null && recent.isNotEmpty) rows.add(_trackRow(l10n.musicRecentPlayed, recent));

    return ColoredBox(
      color: Zc.background,
      child: rows.isEmpty
          ? Center(
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                if (_busy) const CircularProgressIndicator(strokeWidth: 3) else Text(l10n.musicEmpty, style: Zt.body),
                const SizedBox(height: 20),
                TvButton(label: l10n.tryAgain, icon: Icons.refresh_rounded, onSelect: _reload),
              ]),
            )
          : SingleChildScrollView(
              padding: const EdgeInsets.only(bottom: 48),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: rows),
            ),
    );
  }

  static const _cardW = 190.0;

  Widget _albumRow(String title, List<FnMusicAlbum> items) => MediaRow(
        title: title,
        height: _cardW + 76,
        itemCount: items.length,
        itemBuilder: (context, i) => Padding(
          padding: const EdgeInsets.only(top: 14),
          child: _SquareCard(
            title: items[i].name,
            subtitle: items[i].artist,
            coverUrl: _api.coverUrl(items[i].coverId, size: 600),
            headers: _api.coverHeaders(),
            autofocus: false,
            onSelect: () => _openAlbum(items[i]),
          ),
        ),
      );

  Widget _playlistRow(List<FnMusicPlaylist> items) => MediaRow(
        title: context.l10n.musicPlaylists,
        height: _cardW + 76,
        itemCount: items.length,
        itemBuilder: (context, i) => Padding(
          padding: const EdgeInsets.only(top: 14),
          child: _SquareCard(
            title: items[i].name,
            subtitle: context.l10n.musicTrackCount(items[i].trackCount),
            coverUrl: '',
            headers: _api.coverHeaders(),
            icon: Icons.queue_music_rounded,
            onSelect: () => _openPlaylist(items[i]),
          ),
        ),
      );

  Widget _artistRow(List<FnMusicArtist> items) => MediaRow(
        title: context.l10n.musicArtists,
        height: _cardW + 76,
        itemCount: items.length,
        itemBuilder: (context, i) => Padding(
          padding: const EdgeInsets.only(top: 14),
          child: _SquareCard(
            title: items[i].name,
            subtitle: context.l10n.musicTrackCount(items[i].trackCount),
            coverUrl: _api.coverUrl(items[i].coverId, size: 600),
            headers: _api.coverHeaders(),
            round: true,
            onSelect: () => _openArtist(items[i]),
          ),
        ),
      );

  Widget _trackRow(String title, List<FnMusicSong> items) => MediaRow(
        title: title,
        height: 132,
        itemCount: items.length,
        itemBuilder: (context, i) => Padding(
          padding: const EdgeInsets.only(top: 14),
          child: _TrackChip(
            song: items[i],
            coverUrl: _api.coverUrl(items[i].coverId, size: 600),
            headers: _api.coverHeaders(),
            onSelect: () => _playAll(items, index: i),
          ),
        ),
      );
}

/// 方形封面卡（专辑/歌单/歌手）。歌单自带 coverId 不可用（服务端形状如此），
/// 传空串时画一个图标占位。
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
    const w = _FnMusicHomePageState._cardW;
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

/// 横向歌曲条：小封面 + 歌名/歌手。确认键从这一首起播整个队列。
class _TrackChip extends StatelessWidget {
  const _TrackChip({
    required this.song,
    required this.coverUrl,
    required this.headers,
    required this.onSelect,
  });

  final FnMusicSong song;
  final String coverUrl;
  final Map<String, String> headers;
  final VoidCallback onSelect;

  @override
  Widget build(BuildContext context) {
    const w = 340.0;
    return TvFocusable(
      onSelect: onSelect,
      builder: (context, focused) => AnimatedContainer(
        duration: Zm.fast,
        curve: Zm.curve,
        width: w,
        height: 112,
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: focused ? Colors.white.withValues(alpha: 0.14) : Colors.white.withValues(alpha: 0.05),
          borderRadius: BorderRadius.circular(16),
        ),
        child: Row(children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(10),
            child: SizedBox(
              width: 92,
              height: 92,
              child: coverUrl.isEmpty
                  ? ColoredBox(
                      color: Zc.surfaceHigh,
                      child: Icon(Icons.music_note_rounded, size: 40, color: Zc.textMuted),
                    )
                  : NetImage(url: Uri.parse(coverUrl), width: 92, height: 92, headers: headers),
            ),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisAlignment: MainAxisAlignment.center, children: [
              Text(song.title,
                  maxLines: 1, overflow: TextOverflow.ellipsis, style: Zt.label.copyWith(fontSize: 21)),
              const SizedBox(height: 4),
              Text('${song.artist} · ${song.album}',
                  maxLines: 1, overflow: TextOverflow.ellipsis, style: Zt.caption.copyWith(fontSize: 18, color: Zc.textMuted)),
            ]),
          ),
        ]),
      ),
    );
  }
}

/// 顶部常驻播放控制条：苹果「液体玻璃」质感——背景模糊 + 半透明白 + 细亮边，
/// 悬在页面上层。左三枚圆钮（上一首/播放暂停/下一首），中段封面+曲名（点按
/// 进播放页）。无播放时整条不出现。
class _NowPlayingBar extends StatelessWidget {
  const _NowPlayingBar({
    required this.song,
    required this.api,
    required this.paused,
    required this.onToggle,
    required this.onPrev,
    required this.onNext,
    required this.onSelect,
  });

  final FnMusicSong song;
  final FnMusicApi? api;
  final bool paused;
  final VoidCallback onToggle;
  final VoidCallback? onPrev;
  final VoidCallback? onNext;
  final VoidCallback onSelect;

  static const _radius = BorderRadius.all(Radius.circular(999));

  Widget _glassCircle({required IconData icon, required VoidCallback? onSelect, bool primary = false}) {
    return TvFocusable(
      onSelect: onSelect,
      builder: (context, focused) => AnimatedContainer(
        duration: Zm.fast,
        width: 54,
        height: 54,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: focused
              ? Colors.white.withValues(alpha: 0.30)
              : primary
                  ? Colors.white.withValues(alpha: 0.18)
                  : Colors.white.withValues(alpha: 0.08),
          border: Border.all(color: Colors.white.withValues(alpha: focused ? 0.55 : 0.16), width: 1.2),
        ),
        child: Icon(icon,
            size: primary ? 32 : 28,
            color: focused ? Colors.white : Colors.white.withValues(alpha: 0.86)),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cover = api?.coverUrl(song.coverId, size: 300) ?? '';
    final headers = api?.coverHeaders();
    return ClipRRect(
      borderRadius: _radius,
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 22, sigmaY: 22, tileMode: TileMode.clamp),
        child: Container(
          height: 84,
          decoration: BoxDecoration(
            borderRadius: _radius,
            // 液体玻璃：上亮下暗的白膜，盖在模糊出来的封面上。
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [Colors.white.withValues(alpha: 0.16), Colors.white.withValues(alpha: 0.07)],
            ),
            border: Border.all(color: Colors.white.withValues(alpha: 0.20), width: 1.2),
            boxShadow: const [BoxShadow(color: Color(0x40000000), blurRadius: 28, offset: Offset(0, 10))],
          ),
          child: Row(
            children: [
              const SizedBox(width: 14),
              _glassCircle(icon: Icons.skip_previous_rounded, onSelect: onPrev),
              const SizedBox(width: 8),
              _glassCircle(icon: paused ? Icons.play_arrow_rounded : Icons.pause_rounded, onSelect: onToggle, primary: true),
              const SizedBox(width: 8),
              _glassCircle(icon: Icons.skip_next_rounded, onSelect: onNext),
              const SizedBox(width: 16),
              Expanded(
                child: TvFocusable(
                  onSelect: onSelect,
                  builder: (context, focused) => Row(
                    children: [
                      ClipRRect(
                        borderRadius: BorderRadius.circular(14),
                        child: SizedBox(
                          width: 56,
                          height: 56,
                          child: cover.isEmpty
                              ? ColoredBox(
                                  color: Colors.white12,
                                  child: Icon(Icons.music_note_rounded, size: 28, color: Colors.white70))
                              : NetImage(url: Uri.parse(cover), headers: headers, width: 56, height: 56),
                        ),
                      ),
                      const SizedBox(width: 16),
                      Expanded(
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(song.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: Zt.label.copyWith(fontSize: 22, color: Colors.white)),
                            const SizedBox(height: 3),
                            Text(song.artist,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: Zt.caption.copyWith(fontSize: 16, color: Colors.white70)),
                          ],
                        ),
                      ),
                      Icon(Icons.keyboard_arrow_up_rounded, size: 30, color: Colors.white.withValues(alpha: 0.7)),
                      const SizedBox(width: 6),
                    ],
                  ),
                ),
              ),
              const SizedBox(width: 14),
            ],
          ),
        ),
      ),
    );
  }
}
