import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../core/log/app_log.dart';
import '../media3/osd_model.dart';
import 'danmaku_api.dart';
import 'danmaku_settings.dart';
import 'danmaku_source.dart';
import 'danmaku_store.dart';

enum DanmakuStatus {
  /// Switched off in the settings.
  off,

  /// Looking the title up on the server.
  matching,

  /// Comments are loaded.
  ready,

  /// Nothing matched — the user can still search by hand.
  empty,

  /// The server could not be reached, or answered with something unusable.
  failed,
}

/// Everything the danmaku feature needs while a video is playing: the config,
/// the comments, and the state the panel shows.
///
/// One instance per playback, shared by the overlay and the OSD panel.
class DanmakuSession extends ChangeNotifier {
  DanmakuSession(this._model) {
    _model.addListener(_onTitleChanged);
  }

  final OsdModel _model;
  final DanmakuStore store = DanmakuStore();

  DanmakuSettings settings = const DanmakuSettings();
  DanmakuStatus status = DanmakuStatus.off;

  /// What the server matched, e.g. `【qq】玫瑰战争 第5集`.
  String? matchedTitle;

  /// Shown in the panel when something went wrong.
  String? error;

  /// The name we asked the server about.
  String query = '';

  bool visible = true;

  /// Called after every automatic attempt so the player can say what happened.
  /// Silence is the worst outcome here: an empty screen looks like a bug.
  void Function(DanmakuStatus status, int count)? onResult;

  /// Raw comments, kept for backends that draw danmaku themselves. On Windows
  /// the whole player UI belongs to the mpv Lua OSD, so Flutter never gets a
  /// chance to paint over the video.
  List<DanmakuComment> comments = const [];

  /// Fired whenever the set of comments a backend should draw changes.
  VoidCallback? onData;

  bool _started = false;
  bool _disposed = false;

  /// Generation of the match in flight. Switching episodes, turning the
  /// feature off and a manual re-match all bump it, so a slow reply for the
  /// previous episode is dropped instead of being painted over the new one.
  int _gen = 0;

  /// Auto-advance sends `state` more than once while the next episode loads,
  /// and the subtitle can arrive a beat after the title. Waiting a little
  /// avoids querying the server with a bare show name.
  Timer? _switchTimer;
  int _switchTries = 0;

  /// The series the viewer picked by hand, if any.
  ///
  /// Library file names are mangled often enough that the automatic match
  /// lands on the wrong show, and picking again on every episode is tedious.
  /// A manual pick therefore pins the series: auto-advance follows *it*,
  /// episode N+1 for episode N, instead of re-reading the OSD title.
  ///
  /// [_lockOffset] is `picked episode number - OSD episode number`, because
  /// the two numbering schemes need not agree (specials, 0-based sources);
  /// only the delta is trustworthy.
  int? _lockAnime;
  String _lockTitle = '';
  String _lockSource = '';
  int _lockOffset = 0;
  List<DanmakuEpisode>? _lockEpisodes;

  /// Whether the comments follow a hand-picked series rather than the title.
  bool get following => _lockAnime != null;

  bool get enabled => settings.enabled;

  bool get configured => settings.usableSources.isNotEmpty;

  /// Whether the overlay should paint anything.
  bool get rendering => enabled && visible && store.isNotEmpty;

  int get count => store.count;

  int get offsetMs => settings.offsetMs;

  /// The source the comments actually came from, for the panel.
  DanmakuSource? matchedSource;

  String get host => matchedSource?.host ?? (settings.usableSources.isEmpty ? '' : settings.usableSources.first.host);

  List<DanmakuComment> at(int second) => store.at(second);

  DanmakuSource? get _firstSource => settings.usableSources.isEmpty ? null : settings.usableSources.first;

  @override
  void dispose() {
    _disposed = true;
    _gen++;
    _switchTimer?.cancel();
    _model.removeListener(_onTitleChanged);
    super.dispose();
  }

  Future<void> init() async {
    settings = await DanmakuSettings.load();
    if (_disposed) return;
    _notify();
    if (settings.enabled) _maybeMatch();
  }

  /// The player keeps one session across episodes: auto-advance only rewrites
  /// the OSD title/subtitle. Matching once and walking away is why the
  /// comments stayed on the finished episode — the query has to be compared,
  /// not just the "already started" flag.
  ///
  /// The player pushes `state` several times a second, so the debounce is
  /// keyed on the pending query: re-arming the timer on every notification
  /// would push it out forever and the switch would never fire.
  void _onTitleChanged() {
    if (_disposed || !settings.enabled || !configured) return;
    final name = _query();
    if (name.isEmpty || name == query) {
      _switchTimer?.cancel();
      _switchTimer = null;
      _pendingQuery = '';
      return;
    }
    if (_switchTimer != null && name == _pendingQuery) return;
    _pendingQuery = name;
    _switchTimer?.cancel();
    _switchTimer = Timer(const Duration(milliseconds: 350), _onSwitchDue);
  }

  String _pendingQuery = '';

  /// Fallback for the `第 5 集` form, where a bare show name is never the
  /// right query once we are on a numbered episode.
  static final RegExp _coded = RegExp(r'S\d{2}E\d{2}$');

  void _onSwitchDue() {
    _switchTimer = null;
    if (_disposed || !settings.enabled || !configured) return;
    final name = _query();
    if (name.isEmpty || name == query) {
      _pendingQuery = '';
      return;
    }
    // Previous episode had a code, this one only has the show name: the
    // subtitle is probably still on its way. Waiting beats matching `玫瑰战争`
    // to a film that happens to share the title.
    if (_coded.hasMatch(query) && !_coded.hasMatch(name) && _switchTries < 3) {
      _switchTries++;
      _pendingQuery = name;
      _switchTimer = Timer(const Duration(milliseconds: 350), _onSwitchDue);
      return;
    }
    _switchTries = 0;
    _pendingQuery = '';
    query = name;
    final gen = _beginMatch(clear: true, auto: _lockAnime == null);
    if (_lockAnime != null) unawaited(_applyLock(gen));
  }

  void _maybeMatch() {
    if (_started || _disposed || !settings.enabled || !configured) return;
    final name = _query();
    if (name.isEmpty) return;
    query = name;
    final gen = _beginMatch(clear: false, auto: _lockAnime == null);
    if (_lockAnime != null) unawaited(_applyLock(gen));
  }

  /// Starts a match and stamps it with a generation number.
  ///
  /// `clear` wipes the previous episode's comments first: keeping them on
  /// screen while the next match is in flight looks exactly like the bug this
  /// is fixing. `auto` is false when a manual lock is going to answer instead.
  int _beginMatch({required bool clear, bool auto = true}) {
    _started = true;
    _switchTries = 0;
    final gen = ++_gen;
    if (clear) {
      store.clear();
      comments = const [];
      matchedTitle = null;
      matchedSource = null;
    }
    status = DanmakuStatus.matching;
    error = null;
    _notify();
    if (clear) onData?.call();
    if (auto) unawaited(_match(query, gen));
    return gen;
  }

  /// Episode number as the OSD shows it, or null for a film or an unknown
  /// format. Emby/Jellyfin render `S1 · E5`; some servers only show `第 5 集`.
  int? _osdEpisode() {
    final subtitle = _model.subtitle;
    final code = RegExp(r'S\s*\d{1,3}\W*E\s*(\d{1,4})', caseSensitive: false).firstMatch(subtitle);
    if (code != null) return int.tryParse(code.group(1)!);
    final bare = RegExp(r'(?:^|[^A-Za-z])E\s*(\d{1,4})', caseSensitive: false).firstMatch(subtitle);
    if (bare != null) return int.tryParse(bare.group(1)!);
    final chinese = RegExp(r'第\s*(\d{1,4})\s*集').firstMatch(subtitle);
    if (chinese != null) return int.tryParse(chinese.group(1)!);
    return null;
  }

  void _clearLock() {
    _lockAnime = null;
    _lockTitle = '';
    _lockSource = '';
    _lockOffset = 0;
    _lockEpisodes = null;
  }

  /// Pins the series when both episode numbers are known. Without them the
  /// pick stays a one-off and the next switch goes back to the automatic
  /// match — guessing the delta would be worse than not following at all.
  void _remember(DanmakuAnime? anime, DanmakuEpisode episode, DanmakuSource source) {
    final osd = _osdEpisode();
    final no = episode.number;
    if (anime == null || no == null || osd == null) {
      _clearLock();
      return;
    }
    if (_lockAnime != anime.id || _lockSource != source.id) _lockEpisodes = null;
    _lockAnime = anime.id;
    _lockTitle = anime.title;
    _lockSource = source.id;
    _lockOffset = no - osd;
  }

  /// Carries the hand-picked series over to the episode the OSD is now on.
  ///
  /// Every miss falls back to the automatic match: a lock left over from a
  /// different season must not leave the screen empty.
  Future<void> _applyLock(int gen) async {
    final animeId = _lockAnime;
    if (animeId == null) return;
    final osd = _osdEpisode();
    final source = _sourceById(_lockSource) ?? _firstSource;
    if (osd == null || source == null) {
      _clearLock();
      unawaited(_match(query, gen));
      return;
    }
    final no = osd + _lockOffset;
    try {
      final list = _lockEpisodes ??
          await episodes(DanmakuAnime(id: animeId, title: _lockTitle, sourceId: _lockSource));
      if (_disposed || gen != _gen) return;
      _lockEpisodes = list;
      DanmakuEpisode? want;
      for (final e in list) {
        if (e.number == no) {
          want = e;
          break;
        }
      }
      if (want == null) {
        AppLog.write('[danmaku] 跟片失败：$_lockTitle 没有第 $no 集，改回自动匹配');
        _clearLock();
        unawaited(_match(query, gen));
        return;
      }
      final got = await _comments(source, want.id);
      if (_disposed || gen != _gen) return;
      comments = got;
      store.replaceAll(got);
      matchedTitle = want.title.isNotEmpty ? want.title : _lockTitle;
      matchedSource = source;
      status = got.isEmpty ? DanmakuStatus.empty : DanmakuStatus.ready;
      _notify();
      onData?.call();
      onResult?.call(status, store.count);
      AppLog.write('[danmaku] 跟片：$_lockTitle 第 $no 集，${got.length} 条');
    } catch (e) {
      if (_disposed || gen != _gen) return;
      error = '$e';
      status = DanmakuStatus.failed;
      _notify();
    }
  }

  /// Prefer `Series S01E02` — the server matches on normalised names, and the
  /// episode code lives in the OSD subtitle for episodes.
  ///
  /// Emby renders the code as `S1 · E5`, so a naive `S\d+E\d+` misses it and
  /// the request goes out with the bare show name. That matches the wrong
  /// title: `玫瑰战争` alone resolves to a 2025 film called `玫瑰`, not to the
  /// series' fifth episode.
  String _query() {
    final title = _model.title.trim();
    if (title.isEmpty) return '';
    final subtitle = _model.subtitle;

    String pad(String digits) => digits.padLeft(2, '0');

    final code = RegExp(r'S\s*(\d{1,3})\W*E\s*(\d{1,4})', caseSensitive: false).firstMatch(subtitle);
    if (code != null) {
      return '$title S${pad(code.group(1)!)}E${pad(code.group(2)!)}';
    }

    // Some servers only show "第 5 集".
    final chinese = RegExp(r'第\s*(\d{1,4})\s*集').firstMatch(subtitle);
    if (chinese != null) {
      final season = RegExp(r'S\s*(\d{1,3})', caseSensitive: false).firstMatch(subtitle)?.group(1) ?? '1';
      return '$title S${pad(season)}E${pad(chinese.group(1)!)}';
    }

    return title;
  }

  /// Test seam: replaces the HTTP round trip with a stub so the switch logic
  /// (including the out-of-order replies) can be tested without a server.
  @visibleForTesting
  Future<({String? title, List<DanmakuComment> list})?> Function(DanmakuSource source, String name)? fetchStub;

  /// Test seam for the hand-picked paths, which skip the title match and go
  /// straight to an episode id.
  @visibleForTesting
  Future<List<DanmakuComment>> Function(DanmakuSource source, int episodeId)? commentsStub;

  /// Test seam for the series episode list used by the manual lock.
  @visibleForTesting
  Future<List<DanmakuEpisode>> Function(DanmakuAnime anime)? episodesStub;

  Future<List<DanmakuComment>> _comments(DanmakuSource source, int episodeId) async {
    final stub = commentsStub;
    if (stub != null) return stub(source, episodeId);
    return DanmakuApi.of(source).comments(episodeId);
  }

  /// Asks one source for the comments of [name]. Null means "nothing usable
  /// here, try the next source".
  Future<({String? title, List<DanmakuComment> list})?> _fetch(DanmakuSource source, String name) async {
    final stub = fetchStub;
    if (stub != null) return stub(source, name);
    final api = DanmakuApi.of(source);
    final result = await api.match(name);
    final id = result.episodeId;
    if (id == null) {
      AppLog.write('[danmaku] $name @ ${source.host}: no match');
      return null;
    }
    final list = await api.comments(id);
    if (list.isEmpty) {
      AppLog.write('[danmaku] $name @ ${source.host}: episode $id has no comments');
      return null;
    }
    AppLog.write('[danmaku] $name @ ${source.host}: episode $id, ${list.length} comments');
    return (title: result.title, list: list);
  }

  /// Walks the source list in the user's priority order: the first one that has
  /// comments for this episode wins, later ones are never asked.
  ///
  /// Every await is followed by a generation check: while this request is in
  /// flight the viewer may already be on the next episode, and its reply must
  /// not overwrite the newer one.
  Future<void> _match(String name, int gen) async {
    for (final source in settings.usableSources) {
      if (_disposed || gen != _gen) return;
      try {
        final hit = await _fetch(source, name);
        if (_disposed || gen != _gen) return;
        if (hit == null) continue;
        matchedSource = source;
        matchedTitle = hit.title ?? name;
        comments = hit.list;
        store.replaceAll(hit.list);
        status = DanmakuStatus.ready;
        _notify();
        onData?.call();
        onResult?.call(status, store.count);
        return;
      } catch (e) {
        if (_disposed || gen != _gen) return;
        error = '$e';
      }
    }

    if (_disposed || gen != _gen) return;
    store.clear();
    comments = const [];
    status = DanmakuStatus.empty;
    matchedSource = null;
    _notify();
    onResult?.call(status, 0);
    onData?.call();
  }

  DanmakuSource? _sourceById(String id) {
    for (final s in settings.usableSources) {
      if (s.id == id) return s;
    }
    return null;
  }

  /// Turns the feature on or off without leaving the player.
  Future<void> setEnabled(bool value) async {
    settings = settings.copyWith(enabled: value);
    await settings.save();
    if (!value) {
      _gen++;
      _switchTimer?.cancel();
      _switchTimer = null;
      _pendingQuery = '';
      store.clear();
      comments = const [];
      status = DanmakuStatus.off;
      _started = false;
      _notify();
      onData?.call();
      return;
    }
    _started = false;
    _maybeMatch();
    _notify();
  }

  void setVisible(bool value) {
    visible = value;
    _notify();
  }

  /// Re-runs the automatic match, after the user fixed the address for example.
  ///
  /// This is also the way out of a manual lock: 「重新匹配」 means "forget what
  /// I picked and read the title again".
  Future<void> rematch() async {
    settings = await DanmakuSettings.load();
    _gen++;
    _switchTimer?.cancel();
    _switchTimer = null;
    _switchTries = 0;
    _started = false;
    _clearLock();
    store.clear();
    matchedTitle = null;
    matchedSource = null;
    if (!settings.enabled) {
      status = DanmakuStatus.off;
      _notify();
      return;
    }
    _maybeMatch();
    _notify();
  }

  /// Asks every usable source and tags each hit with the source it came from,
  /// so picking one goes back to the same server.
  Future<List<DanmakuAnime>> search(String keyword) async {
    final out = <DanmakuAnime>[];
    for (final source in settings.usableSources) {
      final api = DanmakuApi.of(source);
      try {
        out.addAll(await api.searchAnime(keyword, sourceId: source.id));
      } catch (e) {
        error = '$e';
      } finally {
      }
    }
    return out;
  }

  Future<List<DanmakuEpisode>> episodes(DanmakuAnime anime) async {
    final stub = episodesStub;
    if (stub != null) return stub(anime);
    final source = _sourceById(anime.sourceId) ?? _firstSource;
    if (source == null) return const [];
    final api = DanmakuApi.of(source);
    try {
      return await api.episodes(anime.id, sourceId: source.id);
    } catch (e) {
      error = '$e';
      return const [];
    } finally {
    }
  }

  /// Manual pick from the search panel.
  ///
  /// Pass [anime] when the pick came from a series list: the series is then
  /// pinned, and auto-advance keeps following it instead of re-reading the
  /// OSD title (see [_lockAnime]).
  Future<bool> loadEpisode(DanmakuEpisode episode, {DanmakuAnime? anime}) async {
    final source = _sourceById(episode.sourceId) ?? _firstSource;
    if (source == null) return false;
    // A manual pick also invalidates whatever the auto-matcher still has in
    // flight, so a late automatic reply cannot replace it.
    final gen = ++_gen;
    _switchTimer?.cancel();
    _switchTimer = null;
    _pendingQuery = '';
    _remember(anime, episode, source);
    status = DanmakuStatus.matching;
    if (episode.title.isNotEmpty) matchedTitle = episode.title;
    matchedSource = source;
    _notify();
    try {
      final list = await _comments(source, episode.id);
      if (_disposed || gen != _gen) return false;
      comments = list;
      store.replaceAll(list);
      status = store.isEmpty ? DanmakuStatus.empty : DanmakuStatus.ready;
      _notify();
      onData?.call();
      return store.isNotEmpty;
    } catch (e) {
      if (_disposed || gen != _gen) return false;
      status = DanmakuStatus.failed;
      error = '$e';
      _notify();
      return false;
    }
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }
}
