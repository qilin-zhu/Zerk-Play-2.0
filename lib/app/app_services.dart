import 'dart:async';

import 'package:flutter/widgets.dart';

import '../core/host.dart';
import '../core/http/trust_all_certs.dart';
import '../core/log/app_log.dart';
import '../core/storage/shared_preferences_store.dart';
import '../core/emby/models/emby_item.dart';
import '../core/emby/server_kind.dart';
import '../data/catalog_api.dart';
import '../data/collection_index.dart';
import '../data/metadata_localizer.dart';
import '../data/recommendations.dart';
import '../data/seerr_api.dart';
import '../data/title_tags.dart';
import '../data/tmdb_api.dart';
import '../data/user_profile.dart';
import '../data/emby_live_tv.dart';
import '../data/title_ratings.dart';
import '../data/xtream/live_catalog.dart';
import '../data/xtream/xtream.dart';
import '../playback/danmaku/danmaku_settings.dart';
import '../playback/danmaku/danmaku_source.dart';
import '../playback/emby_playback_api.dart';
import '../playback/sync/watch_together.dart';
import '../services/janus/janus_service.dart';
import '../ui/core/ui_sounds.dart';
import 'app_settings.dart';
import '../services/airplay/airplay_service.dart';
import '../services/dlna/dlna_service.dart';
import '../services/miplay/miplay_service.dart';
import '../services/fnmusic/fn_music_api.dart';
import 'hub_link.dart';
import 'saved_servers.dart';

final class AppServices extends ChangeNotifier {
  AppServices._({
    required this.janus,
    required this.catalog,
    required this.playback,
    required this.together,
    required this.profiles,
    required this.servers,
    required this._settings,
  }) {
    var togetherAvailable = together.available;
    together.addListener(() {
      if (together.available == togetherAvailable) return;
      togetherAvailable = together.available;
      notifyListeners();
    });
    var hasProfile = profiles.profile != null;
    profiles.addListener(() {
      if ((profiles.profile != null) == hasProfile) return;
      hasProfile = profiles.profile != null;
      notifyListeners();
    });
    HubLink.changed.addListener(_detectHub);
    unawaited(dlna.apply(_settings));
    unawaited(miplay.apply(_settings));
    unawaited(airplay.apply(_settings));
    _rebuildSeerr();
    _rebuildMetadata();
    _warmLiveTv();
    unawaited(_detectEmbyTv());
  }

  final JanusService janus;
  final CatalogApi catalog;
  final EmbyPlaybackApi playback;

  final WatchTogether together;

  final ProfileService profiles;

  /// Servers this device has signed in to, for the sidebar's switcher.
  final SavedServers servers;

  /// DLNA 接收端。开启投屏后它在局域网里广播自己，控制点投过来的 URL
  /// 交给它自己的播放器，和 Emby 播放会话无关。
  late final DlnaService dlna = DlnaService(music: () => music);

  /// 小米妙播接收端：手机控制中心投音频到本机，页面上显示封面与同步歌词。
  late final MiplayService miplay = MiplayService(music: () => music);

  /// AirPlay 接收端（AirPlay 1 + AirPlay 2）：iPhone / Mac / iTunes 投音频
  /// 到本机，画面复用音乐探索版播放页。
  late final AirplayService airplay = AirplayService(music: () => music);

  AppSettings _settings;
  AppSettings get settings => _settings;

  SeerrApi? _seerr;

  final libraryChanged = ValueNotifier<int>(0);

  void markLibraryChanged() => libraryChanged.value++;

  SeerrApi? get seerr => _seerr;

  Recommender get recommender => Recommender(
        catalog: catalog,
        seerr: _seerr,
        tmdb: tmdb,
        language: _settings.tmdbLanguage,
      );

  TitleTags? _titleTags;

  TitleTags? get titleTags {
    final t = tmdb;
    if (t == null) return _titleTags = null;
    final language = _settings.tmdbLanguage;
    final cached = _titleTags;
    if (cached != null && cached.tmdb.apiKey == t.apiKey && cached.language == language) return cached;
    return _titleTags = TitleTags(t, language: language);
  }

  bool get isSignedIn => janus.isAuthenticated;

  Future<MixedItems> myList() async {
    final entries = profiles.profile?.list ?? const <ListEntry>[];
    if (entries.isEmpty) return const [];
    final libraryIds = [for (final e in entries) if (e.isLibraryOnly && e.embyId != null) e.embyId!];
    final media = [for (final e in entries) ?e.media];
    final (byId, resolved) = await (
      libraryIds.isEmpty
          ? Future.value(const <String, EmbyItem>{})
          : catalog.query(ids: libraryIds, limit: libraryIds.length).then((p) => {
                for (final i in p.items) i.id.replaceAll('-', '').toLowerCase(): i,
              }),
      recommender.resolve(media),
    ).wait;
    final byKey = <String, Object>{
      for (final r in resolved)
        if (ListEntry.of(r) case final e?) e.key: r,
    };
    return [
      for (final e in entries)
        if (e.isLibraryOnly)
          ?byId[e.embyId]
        else if (byKey[e.key] case final item? when item is EmbyItem || _seerr != null)
          item,
    ];
  }

  void _detectHub() {
    unawaited(together.detect());
    unawaited(profiles.detect());
  }

  static Future<AppServices> create() async {
    final store = SharedPreferencesStore();
    await store.init();
    final hadSettings = await AppSettings.exist();
    var settings = await AppSettings.load();
    await HubLink.load();
    if (settings.acceptInvalidCertificates) trustAllCertificates();
    UiSounds.enabled = settings.sounds;
    RecommendationFilter.hideAnimation = settings.hideAnimation;

    final janus = JanusService(
      store: store,
      deviceName: Host.isAndroid ? 'Android TV' : Host.isLinux ? 'Linux' : 'Windows',
      appVersion: AppLog.appVersion.split('+').first,
    );
    await janus.init();
    await janus.restoreSession();
    final servers = SavedServers(store);
    await servers.load();
    if (!hadSettings && janus.isAuthenticated) {
      settings = settings.copyWith(onboarded: true);
      await settings.save();
    }
    final services = AppServices._(
      janus: janus,
      catalog: CatalogApi(janus: janus),
      playback: EmbyPlaybackApi(janus: janus),
      together: WatchTogether(
        credentials: () => janus.isAuthenticated ? (token: janus.session.accessToken, userId: janus.session.userId) : null,
        device: Host.isAndroid ? 'Android TV' : Host.isLinux ? 'Linux' : 'Windows',
      ),
      profiles: ProfileService(janus: janus),
      servers: servers,
      settings: settings,
    );
    services._detectHub();
    // 升级路径：老版本只在 settings 里存了音乐配置、没有登记进 servers 的，
    // 启动时补登记一次（lastUsed 用 epoch，排在最旧一侧，不抢老用户的顺序）。
    final musicUrl = settings.musicUrl.trim();
    if (musicUrl.isNotEmpty &&
        settings.musicUser.trim().isNotEmpty &&
        !servers.items.any((s) => s.kind == ServerKind.music && SavedServer.normalize(s.url) == SavedServer.normalize(musicUrl))) {
      // 老配置未必有 musicDeviceId / 明文密码：能用什么用什么，凭据不全也能
      // 先出现在菜单里（点了会用存着的 token 或让用户重登）。
      unawaited(servers.remember(
        url: musicUrl,
        kind: ServerKind.music,
        username: settings.musicUser.trim(),
        password: settings.musicPass,
        name: _musicName,
        legacy: true,
      ));
    }
    if (janus.isAuthenticated && janus.session.kind != ServerKind.fnos) {
      unawaited(services.playback.registerCapabilities().catchError((Object e) {
        debugPrint('[emby] capabilities: $e');
      }));
    }
    if (HubLink.due) unawaited(services.refreshHub());
    services._hubTimer = Timer.periodic(const Duration(minutes: 30), (_) {
      if (HubLink.due) unawaited(services.refreshHub());
    });
    return services;
  }

  Timer? _hubTimer;

  @override
  void dispose() {
    _hubTimer?.cancel();
    unawaited(dlna.dispose());
    unawaited(miplay.dispose());
    unawaited(airplay.dispose());
    servers.dispose();
    super.dispose();
  }

  void checkHub() {
    if (HubLink.due) unawaited(refreshHub());
  }

  bool get liveTvAvailable => _settings.xtreamConfigured || playlist.configured;

  late final embyLiveTv = EmbyLiveTv(janus);
  bool _embyTvAvailable = false;

  bool get embyTvAvailable => !liveTvAvailable && _embyTvAvailable;

  Future<void> _detectEmbyTv() async {
    if (!janus.isAuthenticated || janus.session.kind == ServerKind.fnos) return;
    final available = await embyLiveTv.available();
    if (available == _embyTvAvailable) return;
    _embyTvAvailable = available;
    notifyListeners();
  }

  XtreamServer get xtream =>
      XtreamServer(_settings.xtreamUrl, [for (final (u, p) in _settings.xtreamAccounts) XtreamAccount(u, p)]);

  // ------------------------------------------------------------ 飞牛音乐

  /// 飞牛音乐 API。与影视会话无关：有自己的 token，音乐 tab 是否出现由它决定。
  FnMusicApi? _music;
  String? _musicOwner;

  FnMusicApi? get music {
    final url = _settings.musicUrl.trim();
    if (url.isEmpty) return _music = null;
    // 换了服务器地址就重建（base 是 final）。token/deviceId 在构建时灌进去。
    if (_music != null && _musicOwner == url) return _music;
    final api = FnMusicApi(baseUrl: url, log: (m) => debugPrint('[fnmusic] $m'));
    final device = _settings.musicDeviceId.trim();
    if (device.isNotEmpty) api.deviceId = device;
    api.token = _settings.musicToken.trim();
    api.onTokenRenewed = (token) {
      // 静默重登成功：新 token 落盘，下次启动免登录。凭据来自设置里存的账号。
      unawaited(updateSettings(_settings.copyWith(musicToken: token)));
    };
    _musicOwner = url;
    return _music = api;
  }

  bool get musicSignedIn => (music?.token?.isNotEmpty ?? false);

  /// 当前挂载着的飞牛音乐首页 state（由 [FnMusicHomePage.initState] 登记）。
  /// 语音「播放音乐」要调到首页那个「漫游」入口：roam-start → 起播 → 进
  /// 播放页，和用户按按钮走同一段代码，不另写一份。
  Object? musicHome;

  /// 仅测试用：给 `flutter test` 里的 widget 测试塞一个假后端（不落盘，
  /// 不参与排序，不改设置）。[url] 与 [token] 同步写进设置，让
  /// `music` / `musicSignedIn` 都指向这个实例。
  @visibleForTesting
  void debugAttachMusic(FnMusicApi api, {String url = 'http://music.test:5666', String token = 'debug-token'}) {
    _music?.close();
    api.token = token;
    _musicOwner = url;
    _music = api;
    _settings = _settings.copyWith(musicUrl: url, musicToken: token);
    notifyListeners();
  }

  /// 已填过服务器地址（音乐 tab 是否出现）。
  bool get musicConfigured => _settings.musicUrl.trim().isNotEmpty;

  /// 飞牛音乐登录：成功后凭据与新 token 全部落盘（与 xtreamAccounts 同样明文），
  /// 下次启动直接用 token 恢复会话，token 失效时用存的凭据静默重登。
  Future<void> signInMusic({required String server, required String username, required String password}) async {
    final api = FnMusicApi(baseUrl: server, log: (m) => debugPrint('[fnmusic] $m'));
    await api.login(username, password);
    _music?.close();
    _musicOwner = null;
    await updateSettings(_settings.copyWith(
      musicUrl: api.base,
      musicUser: username,
      musicPass: password,
      musicToken: api.token ?? '',
      musicDeviceId: api.deviceId,
    ));
    // settings 里带的 token 已就位，重建缓存实例。
    _music = null;
    // 音乐与影视一样是独立服务：登录即登记进「最近使用」列表，服务器菜单
    // 里和影视/Emby/Jellyfin 一起按 lastUsed 排序，而不是被钉在最底部。
    await servers.remember(url: api.base, kind: ServerKind.music, username: username, password: password, name: _musicName);
    notifyListeners();
  }

  static const _musicName = '飞牛音乐';

  Future<void> signOutMusic() async {
    try {
      await _music?.logout();
    } catch (_) {}
    _music?.close();
    _music = null;
    _musicOwner = null;
    final url = _settings.musicUrl.trim();
    if (url.isNotEmpty) {
      final gone = servers.items.where((s) => s.kind == ServerKind.music && SavedServer.normalize(s.url) == SavedServer.normalize(url));
      for (final s in gone.toList()) {
        await servers.forget(s);
      }
    }
    await updateSettings(_settings.copyWith(musicUrl: '', musicUser: '', musicPass: '', musicToken: '', musicDeviceId: ''));
  }

  M3uPlaylist get playlist => M3uPlaylist(_settings.playlistUrl, _settings.playlistGuideUrl);

  void _warmLiveTv() => LiveTv(xtream, playlist).warmUp();

  MdbListApi? _mdblist;

  MdbListApi? get mdblist {
    final key = _settings.mdblistApiKey.trim();
    if (key.isEmpty) return null;
    return _mdblist?.apiKey == key ? _mdblist : _mdblist = MdbListApi(key);
  }

  Future<TitleRatings?> titleRatings(int tmdbId, {required bool tv}) async =>
      await mdblist?.ratings(tmdbId, tv: tv) ?? await seerr?.ratings(tmdbId, tv ? SeerrMediaType.tv : SeerrMediaType.movie);

  TmdbApi? get tmdb {
    final key = _settings.tmdbApiKey.trim();
    return key.isEmpty ? null : TmdbApi(apiKey: key);
  }

  Future<void> updateSettings(AppSettings next) async {
    final metadataChanged =
        next.tmdbApiKey != _settings.tmdbApiKey || next.metadataLanguage != _settings.metadataLanguage;
    final recommendationsChanged = next.hideAnimation != _settings.hideAnimation;
    final xtreamChanged = next.xtreamUrl != _settings.xtreamUrl || next.xtreamAccounts.length != _settings.xtreamAccounts.length ||
        next.xtreamAccounts.indexed.any((e) => e.$2 != _settings.xtreamAccounts[e.$1]) ||
        next.playlistUrl != _settings.playlistUrl || next.playlistGuideUrl != _settings.playlistGuideUrl;
    final dlnaChanged = next.dlnaEnabled != _settings.dlnaEnabled || next.dlnaDeviceName != _settings.dlnaDeviceName;
    final miplayChanged = next.miplayEnabled != _settings.miplayEnabled || next.dlnaDeviceName != _settings.dlnaDeviceName;
    final airplayChanged = next.airplayEnabled != _settings.airplayEnabled || next.dlnaDeviceName != _settings.dlnaDeviceName;
    _settings = next;
    UiSounds.enabled = next.sounds;
    RecommendationFilter.hideAnimation = next.hideAnimation;
    _rebuildSeerr();
    if (metadataChanged) _rebuildMetadata();
    if (xtreamChanged) _warmLiveTv();
    await next.save();
    notifyListeners();
    if (xtreamChanged) unawaited(_detectEmbyTv());
    if (metadataChanged || recommendationsChanged) markLibraryChanged();
    if (dlnaChanged) unawaited(dlna.apply(next));
    if (miplayChanged) unawaited(miplay.apply(next));
    if (airplayChanged) unawaited(airplay.apply(next));
  }

  Future<void> signIn(
      {required String server, ServerKind kind = ServerKind.emby, required String username, required String password}) async {
    final previous = janus.isAuthenticated ? '${janus.session.serverUrl}' : null;
    await janus.login(serverUrl: server, kind: kind, username: username, password: password);
    // Recorded before notifying: the sidebar rebuilds on the notification and
    // has to list this server straight away. The display name arrives later,
    // from the server itself, so a slow or missing /System/Info/Public never
    // holds the login up.
    final url = janus.session.serverUrl.toString();
    // Switching servers mid-session (the sidebar's switcher): the watch party
    // and the user profile belong to the server that was open before.
    if (previous == null || SavedServer.normalize(previous) != SavedServer.normalize(url)) {
      together.leave();
      profiles.clear();
    }
    await servers.remember(url: url, kind: kind, username: username, password: password);
    if (kind != ServerKind.fnos) {
      unawaited(_nameServer('${kind.name}|${SavedServer.normalize(url)}|$username'));
    }
    HubLink.droppedMessage = null;
    if (kind != ServerKind.fnos) {
      catalog.collections?.invalidate();
      try {
        await playback.registerCapabilities();
      } catch (_) {}
    }
    notifyListeners();
    if (kind != ServerKind.fnos) unawaited(_detectEmbyTv());
    _detectHub();
  }

  /// Emby and Jellyfin publish their display name without auth; trimemedia has
  /// no such endpoint, so fnOS entries keep the host as their name.
  Future<void> _nameServer(String id) async {
    try {
      final info = await janus.client.getJson('/System/Info/Public').timeout(const Duration(seconds: 6));
      final name = (info['ServerName'] as String?)?.trim() ?? '';
      if (name.isNotEmpty) await servers.rename(id, name);
    } catch (e) {
      debugPrint('[servers] name lookup: $e');
    }
  }

  Future<HubConfig> linkHub(String code, {String? hub}) async {
    final config = await HubLink.redeem(code, hub: hub);
    await updateSettings(config.applyTo(_settings));
    await _applyHubDanmaku(config);
    await _rememberHubServers(config);
    return config;
  }

  /// The hub may carry comment sources for its primary server. They are appended
  /// behind the built-in provider, so a source this device already had keeps its
  /// priority; when the hub sends none, local sources are left untouched.
  Future<void> _applyHubDanmaku(HubConfig config) async {
    final hub = config.danmaku;
    if (hub.sources.isEmpty) return;
    try {
      final current = await DanmakuSettings.load();
      final added = [
        for (final s in hub.sources)
          if (s.server.trim().isNotEmpty)
            DanmakuSource(
              id: 'hub:${s.server.trim()}',
              name: s.name.trim(),
              server: s.server.trim(),
              appId: s.appId.trim(),
              appSecret: s.appSecret.trim(),
            ),
      ];
      if (added.isEmpty) return;
      final next = current.copyWith(
        enabled: hub.enabled || current.enabled,
        sources: [
          for (final s in current.sources)
            if (s.builtIn) s,
          ...added,
        ],
      );
      await next.save();
      debugPrint('[hub] danmaku sources: ${added.length}');
    } catch (e) {
      debugPrint('[hub] danmaku apply: $e');
    }
  }

  /// A code can open several servers, so the sidebar gets them all. Servers
  /// without an account are skipped: an entry that cannot sign in is useless.
  Future<void> _rememberHubServers(HubConfig config) async {
    for (final s in config.servers) {
      if (!s.hasLogin || !s.usable) continue;
      await servers.remember(url: s.url, kind: s.kind, username: s.username, password: s.password, name: s.name);
    }
  }

  Future<void> refreshHub() async {
    final linkedServer = HubLink.config?.serverUrl;
    try {
      final config = await HubLink.refresh();
      if (config != null) {
        await updateSettings(config.applyTo(_settings));
        await _applyHubDanmaku(config);
        await _rememberHubServers(config);
      }
    } on HubLinkException catch (e) {
      if (!e.dropsLink) return;
      debugPrint('[hub] link dropped: ${e.code}');
      HubLink.droppedMessage = e.message;
      await updateSettings(_settings.copyWith(
        seerrUrl: '',
        seerrApiKey: '',
        tmdbApiKey: '',
        mdblistApiKey: '',
        xtreamUrl: '',
        xtreamAccounts: const [],
        playlistUrl: '',
        playlistGuideUrl: '',
      ));
      if (janus.isAuthenticated && (linkedServer == null || _sameServer('${janus.session.serverUrl}', linkedServer))) {
        await signOut();
      }
    }
  }

  static bool _sameServer(String a, String b) {
    String norm(String s) => s.trim().toLowerCase().replaceAll(RegExp(r'/+$'), '');
    return norm(a) == norm(b);
  }

  /// 改这台设备的名称（hub 控制台「设备」栏显示的就是它）。
  Future<void> renameHubDevice(String name) async {
    await HubLink.renameDevice(name);
    notifyListeners();
  }

  Future<void> unlinkHub() async {
    final wasRelay = _settings.seerrUrl.endsWith('/seerr-proxy');
    await HubLink.unlink();
    if (wasRelay) await updateSettings(_settings.copyWith(seerrUrl: '', seerrApiKey: ''));
    notifyListeners();
  }

  Future<void> signOut() async {
    together.leave();
    profiles.clear();
    await janus.logout();
    _embyTvAvailable = false;
    _detectHub();
    notifyListeners();
  }

  void _rebuildSeerr() {
    final s = _settings;
    if (!s.seerrConfigured) {
      _seerr = null;
      return;
    }
    _seerr = SeerrApi(
      baseUrl: seerrBaseUrl(s.seerrUrl),
      apiKey: s.seerrApiKey.trim(),
      language: s.tmdbMetadataEnabled ? s.metadataLanguage : null,
      embyUserId: () => janus.isAuthenticated ? janus.session.userId : null,
      embyToken: () => janus.isAuthenticated ? janus.session.accessToken : null,
    );
  }

  static Uri seerrBaseUrl(String raw) {
    final url = raw.trim();
    if (url.contains('://')) return Uri.parse(url);
    final host = Uri.parse('http://$url').host.toLowerCase();
    final ip = RegExp(r'^\d{1,3}(\.\d{1,3}){3}$').hasMatch(host) || host.contains(':');
    final lan = ip ||
        host == 'localhost' ||
        !host.contains('.') ||
        ['.local', '.lan', '.home', '.internal'].any(host.endsWith);
    return Uri.parse('${lan ? 'http' : 'https'}://$url');
  }

  Future<SeerrProblem?> checkSeerr() async {
    final seerr = _seerr;
    if (seerr == null) return const SeerrProblem(SeerrProblemKind.notConfigured);
    final problem = await seerr.check();
    debugPrint('[seerr] check ${seerr.baseUrl}: ${problem ?? 'ok'}');
    final raw = _settings.seerrUrl.trim();
    if (problem == null || raw.contains('://')) return problem;
    final other = seerr.baseUrl.replace(scheme: seerr.baseUrl.scheme == 'http' ? 'https' : 'http');
    final alt = SeerrApi(baseUrl: other, apiKey: seerr.apiKey, language: seerr.language);
    final altProblem = await alt.check();
    debugPrint('[seerr] check $other: ${altProblem ?? 'ok'}');
    if (altProblem != null) return problem;
    await updateSettings(_settings.copyWith(seerrUrl: other.toString()));
    return null;
  }

  void _rebuildMetadata() {
    final s = _settings;
    final localizer = catalog.localizer = s.tmdbMetadataEnabled
        ? MetadataLocalizer(
            tmdb: TmdbApi(apiKey: s.tmdbApiKey),
            language: s.metadataLanguage,
            seriesTmdbIds: catalog.seriesTmdbIds,
          )
        : null;
    final key = s.tmdbApiKey.trim();
    catalog.collections = key.isEmpty
        ? null
        : CollectionIndex(
            movies: catalog.movieRefs,
            tmdb: localizer ??
                MetadataLocalizer(tmdb: TmdbApi(apiKey: key), language: 'en-US', seriesTmdbIds: catalog.seriesTmdbIds),
          );
  }
}

final class AppServicesScope extends InheritedNotifier<AppServices> {
  const AppServicesScope({super.key, required AppServices services, required super.child})
      : super(notifier: services);

  static AppServices of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<AppServicesScope>()!.notifier!;

  static AppServices read(BuildContext context) =>
      context.getInheritedWidgetOfExactType<AppServicesScope>()!.notifier!;

  /// 没有挂 [AppServicesScope] 的页面（例如只测页面的 widget 测试）返回 null。
  static AppServices? maybeRead(BuildContext context) =>
      context.getInheritedWidgetOfExactType<AppServicesScope>()?.notifier;
}
