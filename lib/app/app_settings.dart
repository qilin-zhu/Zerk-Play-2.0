import 'dart:convert';
import 'dart:ui' show PlatformDispatcher;

import 'package:shared_preferences/shared_preferences.dart';

import '../core/host.dart';


const uiLanguages = {'en': 'English', 'ro': 'Română', 'fr': 'Français', 'de': 'Deutsch', 'es': 'Español', 'pl': 'Polski', 'zh': '简体中文'};

const metadataLanguages = {
  '': 'From the server (Emby)',
  'en-US': 'English',
  'ro-RO': 'Română',
  'fr-FR': 'Français',
  'de-DE': 'Deutsch',
  'es-ES': 'Español',
  'it-IT': 'Italiano',
  'pt-PT': 'Português',
  'pt-BR': 'Português (Brasil)',
  'pl-PL': 'Polski',
  'hu-HU': 'Magyar',
  'ja-JP': '日本語',
  'ko-KR': '한국어',
  'zh-CN': '简体中文',
};

enum TrailerMode {
  autoplay,

  onRequest,

  off,
}

enum PosterSize {
  small(9),
  medium(7),
  large(5);

  const PosterSize(this.columns);

  final int columns;
}

enum LibraryView {
  posters,

  cards,

  list,
}

enum CollectionsView {
  covers,

  wide,
}

final class AppSettings {
  const AppSettings({
    this.seerrUrl = '',
    this.seerrApiKey = '',
    this.tmdbApiKey = '',
    this.mdblistApiKey = '',
    this.metadataLanguage = '',
    this.sounds = true,
    this.hideAnimation = true,
    this.groupCollections = false,
    this.homeClock = false,
    this.acceptInvalidCertificates = false,
    this.versionPreferences = const {},
    this.uiLanguage = '',
    this.onboarded = false,
    this.trailers = TrailerMode.autoplay,
    this.trailerSound = false,
    this.trailerLanguage = '',
    this.xtreamUrl = '',
    this.xtreamAccounts = const [],
    this.playlistUrl = '',
    this.playlistGuideUrl = '',
    this.startFullScreen = false,
    this.posterSize = PosterSize.medium,
    this.collectionsView = CollectionsView.covers,
    this.libraryView = LibraryView.posters,
    this.homeCollections = const {},
    this.cardTrailers = true,
    this.updateMirrorUrl = '',
    this.episodesDescending = false,
    this.homeRecommendationTheme = false,
    this.dlnaEnabled = false,
    this.miplayEnabled = false,
    this.airplayEnabled = false,
    this.dlnaDeviceName = '',
    this.musicUrl = '',
    this.musicUser = '',
    this.musicPass = '',
    this.musicToken = '',
    this.musicDeviceId = '',
    this.musicStageEffect = 'classic',
  });

  final String seerrUrl;
  final String seerrApiKey;

  final String tmdbApiKey;

  final String mdblistApiKey;

  final String metadataLanguage;
  final bool sounds;

  final bool hideAnimation;
  final bool groupCollections;
  final bool homeClock;
  final bool acceptInvalidCertificates;

  final Map<String, String> versionPreferences;

  final String uiLanguage;

  final bool onboarded;

  final TrailerMode trailers;

  final bool trailerSound;

  final String trailerLanguage;

  final String xtreamUrl;
  final List<(String, String)> xtreamAccounts;

  final String playlistUrl;
  final String playlistGuideUrl;

  final bool startFullScreen;
  final PosterSize posterSize;
  final CollectionsView collectionsView;
  final LibraryView libraryView;

  final Map<String, List<(String, String)>> homeCollections;

  final bool cardTrailers;

  /// Accelerator prefix for update checks and downloads; empty = direct
  /// GitHub. Set to a ghproxy-style base (see Updater.defaultMirror) when
  /// GitHub is unreachable, e.g. from mainland China.
  final String updateMirrorUrl;

  /// Show later episodes first in an episode row. Long-running shows put the
  /// episode you actually want (the new one) at the far end of the row
  /// otherwise, which means a lot of scrolling on a remote.
  final bool episodesDescending;

  /// Emby / Jellyfin home: the recommendation theme (a full-bleed poster
  /// carousel over taste-based rows) when true, the plain library layout of the
  /// Emby web client - continue watching, then My Media, then one row per
  /// library - when false. Off by default: the library layout is the one that
  /// shows what the server actually holds.
  final bool homeRecommendationTheme;

  /// DLNA 接收端：打开后手机/电视的投屏列表里能看到这台设备。
  final bool dlnaEnabled;

  /// 小米妙播接收端：打开后手机「小米妙播」设备列表里能看到这台设备。
  final bool miplayEnabled;

  /// AirPlay 接收端（AirPlay 1 + AirPlay 2）：打开后 iPhone / Mac / iTunes
  /// 的 AirPlay 列表里能看到这台设备。
  final bool airplayEnabled;

  /// 投屏列表里显示的名字，空字符串表示用「主机名 · Zerk Play」。
  final String dlnaDeviceName;

  /// 飞牛音乐（fnOS music 服务）。与影视会话无关：音乐有自己的 userToken，
  /// 存在这里让下次启动免登录。凭据同 xtreamAccounts 一样明文落盘。
  final String musicUrl;
  final String musicUser;
  final String musicPass;
  final String musicToken;
  final String musicDeviceId;

  /// 探索版播放页上次选中的背景效果（MusicStageEffect.name 字符串），
  /// 下次进探索版播放页默认沿用；未知值回退 classic。
  final String musicStageEffect;

  bool get musicConfigured => musicUrl.trim().isNotEmpty && musicToken.trim().isNotEmpty;

  List<(String, String)> homeCollectionsOf(String userId) => homeCollections[userId] ?? const [];

  AppSettings withHomeCollections(String userId, List<(String, String)> picked) =>
      copyWith(homeCollections: {...homeCollections, userId: picked});

  String get resolvedUiLanguage {
    if (uiLanguages.containsKey(uiLanguage)) return uiLanguage;
    final system = PlatformDispatcher.instance.locale.languageCode;
    return uiLanguages.containsKey(system) ? system : 'en';
  }

  String get uiMetadataLanguage =>
      const {'ro': 'ro-RO', 'fr': 'fr-FR', 'de': 'de-DE', 'es': 'es-ES', 'pl': 'pl-PL', 'zh': 'zh-CN'}[resolvedUiLanguage] ?? 'en-US';

  String get tmdbLanguage => metadataLanguage.isEmpty ? 'en-US' : metadataLanguage;

  bool get tmdbMetadataEnabled => tmdbApiKey.trim().isNotEmpty && metadataLanguage.isNotEmpty;

  bool get xtreamConfigured => xtreamUrl.trim().isNotEmpty && xtreamAccounts.isNotEmpty;

  bool get seerrConfigured => seerrUrl.trim().isNotEmpty && seerrApiKey.trim().isNotEmpty;

  AppSettings copyWith({
    String? seerrUrl,
    String? seerrApiKey,
    String? tmdbApiKey,
    String? mdblistApiKey,
    String? metadataLanguage,
    bool? sounds,
    bool? hideAnimation,
    bool? groupCollections,
    bool? homeClock,
    bool? acceptInvalidCertificates,
    Map<String, String>? versionPreferences,
    String? uiLanguage,
    bool? onboarded,
    TrailerMode? trailers,
    bool? trailerSound,
    String? trailerLanguage,
    String? xtreamUrl,
    List<(String, String)>? xtreamAccounts,
    String? playlistUrl,
    String? playlistGuideUrl,
    bool? startFullScreen,
    PosterSize? posterSize,
    CollectionsView? collectionsView,
    LibraryView? libraryView,
    Map<String, List<(String, String)>>? homeCollections,
    bool? cardTrailers,
    String? updateMirrorUrl,
    bool? episodesDescending,
    bool? homeRecommendationTheme,
    bool? dlnaEnabled,
    bool? miplayEnabled,
    bool? airplayEnabled,
    String? dlnaDeviceName,
    String? musicUrl,
    String? musicUser,
    String? musicPass,
    String? musicToken,
    String? musicDeviceId,
    String? musicStageEffect,
  }) =>
      AppSettings(
        seerrUrl: seerrUrl ?? this.seerrUrl,
        seerrApiKey: seerrApiKey ?? this.seerrApiKey,
        tmdbApiKey: tmdbApiKey ?? this.tmdbApiKey,
        mdblistApiKey: mdblistApiKey ?? this.mdblistApiKey,
        metadataLanguage: metadataLanguage ?? this.metadataLanguage,
        sounds: sounds ?? this.sounds,
        hideAnimation: hideAnimation ?? this.hideAnimation,
        groupCollections: groupCollections ?? this.groupCollections,
        homeClock: homeClock ?? this.homeClock,
        acceptInvalidCertificates: acceptInvalidCertificates ?? this.acceptInvalidCertificates,
        versionPreferences: versionPreferences ?? this.versionPreferences,
        uiLanguage: uiLanguage ?? this.uiLanguage,
        onboarded: onboarded ?? this.onboarded,
        trailers: trailers ?? this.trailers,
        trailerSound: trailerSound ?? this.trailerSound,
        trailerLanguage: trailerLanguage ?? this.trailerLanguage,
        xtreamUrl: xtreamUrl ?? this.xtreamUrl,
        xtreamAccounts: xtreamAccounts ?? this.xtreamAccounts,
        playlistUrl: playlistUrl ?? this.playlistUrl,
        playlistGuideUrl: playlistGuideUrl ?? this.playlistGuideUrl,
        startFullScreen: startFullScreen ?? this.startFullScreen,
        posterSize: posterSize ?? this.posterSize,
        collectionsView: collectionsView ?? this.collectionsView,
        libraryView: libraryView ?? this.libraryView,
        homeCollections: homeCollections ?? this.homeCollections,
        cardTrailers: cardTrailers ?? this.cardTrailers,
        updateMirrorUrl: updateMirrorUrl ?? this.updateMirrorUrl,
        episodesDescending: episodesDescending ?? this.episodesDescending,
        homeRecommendationTheme: homeRecommendationTheme ?? this.homeRecommendationTheme,
        dlnaEnabled: dlnaEnabled ?? this.dlnaEnabled,
        miplayEnabled: miplayEnabled ?? this.miplayEnabled,
        airplayEnabled: airplayEnabled ?? this.airplayEnabled,
        dlnaDeviceName: dlnaDeviceName ?? this.dlnaDeviceName,
        musicUrl: musicUrl ?? this.musicUrl,
        musicUser: musicUser ?? this.musicUser,
        musicPass: musicPass ?? this.musicPass,
        musicToken: musicToken ?? this.musicToken,
        musicDeviceId: musicDeviceId ?? this.musicDeviceId,
        musicStageEffect: musicStageEffect ?? this.musicStageEffect,
      );

  static Future<bool> exist() async => (await SharedPreferences.getInstance()).containsKey(_key);

  static const _key = 'app.settings.v2';

  static Future<AppSettings> load() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_key);
    if (raw == null) return AppSettings(cardTrailers: !Host.isAndroid);
    try {
      final j = jsonDecode(raw) as Map<String, dynamic>;
      return AppSettings(
        seerrUrl: j['seerrUrl'] as String? ?? '',
        seerrApiKey: j['seerrApiKey'] as String? ?? '',
        tmdbApiKey: j['tmdbApiKey'] as String? ?? '',
        mdblistApiKey: j['mdblistApiKey'] as String? ?? '',
        metadataLanguage: j['metadataLanguage'] as String? ?? '',
        sounds: j['sounds'] as bool? ?? true,
        hideAnimation: j['hideAnimation'] as bool? ?? true,
        groupCollections: j['groupCollections'] as bool? ?? false,
        homeClock: j['homeClock'] as bool? ?? false,
        acceptInvalidCertificates: j['badCerts'] as bool? ?? false,
        versionPreferences: (j['versions'] as Map?)?.cast<String, String>() ?? const {},
        uiLanguage: j['uiLanguage'] as String? ?? '',
        onboarded: j['onboarded'] as bool? ?? true,
        trailers: switch (j['trailers']) {
          'onRequest' => TrailerMode.onRequest,
          'off' => TrailerMode.off,
          _ => TrailerMode.autoplay,
        },
        trailerSound: j['trailerSound'] as bool? ?? j['trailers'] == 'autoplaySound',
        trailerLanguage: j['trailerLanguage'] as String? ?? '',
        xtreamUrl: j['xtreamUrl'] as String? ?? '',
        xtreamAccounts: [
          for (final a in j['xtreamAccounts'] as List? ?? const []) (a[0] as String, a[1] as String),
          if (j['xtreamAccounts'] == null && (j['xtreamUser'] as String? ?? '').isNotEmpty)
            (j['xtreamUser'] as String, j['xtreamPassword'] as String? ?? ''),
        ],
        playlistUrl: j['playlistUrl'] as String? ?? '',
        playlistGuideUrl: j['playlistGuideUrl'] as String? ?? '',
        startFullScreen: j['startFullScreen'] as bool? ?? false,
        posterSize: PosterSize.values.asNameMap()[j['posterSize']] ?? PosterSize.medium,
        collectionsView: CollectionsView.values.asNameMap()[j['collectionsView']] ?? CollectionsView.covers,
        libraryView: LibraryView.values.asNameMap()[j['libraryView']] ?? LibraryView.posters,
        homeCollections: {
          for (final MapEntry(:key, :value) in ((j['homeCollections'] as Map?) ?? const {}).entries)
            '$key': [for (final c in value as List) (c[0] as String, c[1] as String)],
        },
        cardTrailers: Host.isAndroid && j['cardTrailersV'] != 2 ? false : j['cardTrailers'] as bool? ?? !Host.isAndroid,
        updateMirrorUrl: j['updateMirror'] as String? ?? '',
        episodesDescending: j['episodesDescending'] as bool? ?? false,
        homeRecommendationTheme: j['homeRecommendTheme'] as bool? ?? false,
        dlnaEnabled: j['dlnaEnabled'] as bool? ?? false,
        miplayEnabled: j['miplayEnabled'] as bool? ?? false,
        airplayEnabled: j['airplayEnabled'] as bool? ?? false,
        dlnaDeviceName: j['dlnaName'] as String? ?? '',
        musicUrl: j['musicUrl'] as String? ?? '',
        musicUser: j['musicUser'] as String? ?? '',
        musicPass: j['musicPass'] as String? ?? '',
        musicToken: j['musicToken'] as String? ?? '',
        musicDeviceId: j['musicDeviceId'] as String? ?? '',
        musicStageEffect: j['musicStageEffect'] as String? ?? 'classic',
      );
    } catch (_) {
      return AppSettings(cardTrailers: !Host.isAndroid);
    }
  }

  Future<void> save() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _key,
      jsonEncode({
        'seerrUrl': seerrUrl,
        'seerrApiKey': seerrApiKey,
        'tmdbApiKey': tmdbApiKey,
        'mdblistApiKey': mdblistApiKey,
        'metadataLanguage': metadataLanguage,
        'sounds': sounds,
        'hideAnimation': hideAnimation,
        'groupCollections': groupCollections,
        'homeClock': homeClock,
        'badCerts': acceptInvalidCertificates,
        'versions': versionPreferences,
        'uiLanguage': uiLanguage,
        'onboarded': onboarded,
        'trailers': trailers.name,
        'trailerSound': trailerSound,
        'trailerLanguage': trailerLanguage,
        'xtreamUrl': xtreamUrl,
        'xtreamAccounts': [for (final (u, p) in xtreamAccounts) [u, p]],
        'playlistUrl': playlistUrl,
        'playlistGuideUrl': playlistGuideUrl,
        'startFullScreen': startFullScreen,
        'posterSize': posterSize.name,
        'collectionsView': collectionsView.name,
        'libraryView': libraryView.name,
        'homeCollections': {
          for (final MapEntry(:key, :value) in homeCollections.entries) key: [for (final (id, name) in value) [id, name]],
        },
        'cardTrailers': cardTrailers,
        'cardTrailersV': 2,
        'updateMirror': updateMirrorUrl,
        'episodesDescending': episodesDescending,
        'homeRecommendTheme': homeRecommendationTheme,
        'dlnaEnabled': dlnaEnabled,
        'miplayEnabled': miplayEnabled,
        'airplayEnabled': airplayEnabled,
        'dlnaName': dlnaDeviceName,
        'musicUrl': musicUrl,
        'musicUser': musicUser,
        'musicPass': musicPass,
        'musicToken': musicToken,
        'musicDeviceId': musicDeviceId,
        'musicStageEffect': musicStageEffect,
      }),
    );
  }
}
