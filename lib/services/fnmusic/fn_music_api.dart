/// 飞牛音乐（fnOS music 服务，默认端口 5666）的 API 封装。
///
/// 接口形状、authx 签名与登录流程全部对齐 FN-Music-Apple（Electron 客户端）
/// 的 `src/api.js` / `electron/util.js` / `electron/main.js`，后者参照
/// Liusound 的 fnOS 适配器并经真实服务器验证：
///
/// - 所有请求发往 `<服务器>/music/api/v1/...`，带 `authx` 头：
///   `sign = md5(apiKey_path_nonce_ts_dataMd5_apiSecret)`；GET 签排序后的
///   `k=v` 原始值串（等价于网页端对编码串 decodeURIComponent 后的结果），
///   其余方法签请求体原文的 md5。签的 path 是**含 `/music` 前缀**的完整路径。
/// - 登录态是 `Cookie: music-token=<userToken>`；`code: 99999` 表示 token
///   失效，密码登录模式下静默重登一次（并发请求共享同一次重登）后重试。
/// - 响应统一 `{code, msg, data}`，`code != 0` 抛 [FnMusicException]。
/// - 封面 ID 必须形如 `album_xxx / track_xxx / artist_xxx`；歌单详情等接口
///   会把裸的 32 位十六进制歌曲 GUID 塞进 coverId，封面接口对它回 400，
///   [cleanMusicCoverId] 负责丢弃。
library;

import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;

const musicSignPrefix = 'NDzZTVxnRKP8Z0jXg1VAMonaG8akvh';
const musicSignKey = '6D5602D4-A342-4799-A0F0-BB795E7167D0';

/// 纯 ASCII 的 UA。官方网页端 UA 含中文「飞牛音乐」，NAS 网关对非 ASCII
/// 请求头会直接回 HTTP 500（FN-Music-Apple 踩过并记录），所以这里从头
/// 就用纯 ASCII。
const _ua =
    'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
    '(KHTML, like Gecko) Chrome/143.0.0.0 Safari/537.36 FNMusic/ZerkPlay';

// -------------------------------------------------------------- 纯函数

/// 用户输入的地址 → 飞牛音乐服务根地址。
/// `192.168.1.10:5666` → `http://192.168.1.10:5666/music`；已带 `/music`
/// 后缀的地址原样保留（大小写不敏感）；空串返回空串。
String normalizeMusicBase(String input) {
  var url = input.trim();
  if (url.isEmpty) return '';
  if (!RegExp(r'^https?://', caseSensitive: false).hasMatch(url)) {
    url = 'http://$url';
  }
  while (url.endsWith('/')) {
    url = url.substring(0, url.length - 1);
  }
  if (!RegExp(r'/music$', caseSensitive: false).hasMatch(url)) url += '/music';
  return url;
}

/// 有效的封面 ID 形如 `album_ / track_ / artist_`（`^[a-z]+_`，忽略大小写）。
/// 裸 32 位十六进制 GUID 返回空串。
String cleanMusicCoverId(Object? value) {
  final s = value == null ? '' : value.toString();
  if (RegExp(r'^[a-z]+_', caseSensitive: false).hasMatch(s)) return s;
  return '';
}

/// dataMd5：GET 签排序后的 `k=v`（原始未编码值，跳过字面量
/// `undefined`/`null`）；其余方法签请求体原文的 md5。
String musicSignPayload(String method, Uri uri, String? body) {
  if (method.toUpperCase() != 'GET') {
    return md5.convert(utf8.encode(body ?? '')).toString();
  }
  final keys = uri.queryParametersAll.keys.toList()..sort();
  final parts = <String>[];
  for (final k in keys) {
    for (final v in uri.queryParametersAll[k] ?? const <String>[]) {
      if (v == 'undefined' || v == 'null') continue;
      parts.add('$k=$v');
    }
  }
  return md5.convert(utf8.encode(parts.join('&'))).toString();
}

/// authx 头。`nonce`/`ts` 仅供测试注入固定值。
String musicAuthx(String method, Uri uri, String? body,
    {String? nonce, String? ts}) {
  final n = nonce ?? (100000 + Random.secure().nextInt(900000)).toString();
  final t = ts ?? DateTime.now().millisecondsSinceEpoch.toString();
  final payload = musicSignPayload(method, uri, body);
  final sign = md5
      .convert(utf8.encode([musicSignPrefix, uri.path, n, t, payload, musicSignKey].join('_')))
      .toString();
  return 'nonce=$n&timestamp=$t&sign=$sign';
}

String _newDeviceId() {
  final random = Random.secure();
  return List.generate(16, (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
}

// -------------------------------------------------------------- 模型

final class FnMusicSong {
  const FnMusicSong({
    required this.id,
    required this.title,
    required this.artist,
    required this.artistId,
    required this.album,
    required this.albumId,
    required this.coverId,
    required this.duration,
    required this.favorite,
    required this.codec,
    required this.bitrate,
    required this.sampleRate,
    required this.bitDepth,
    required this.year,
    required this.trackNo,
    required this.discNo,
    required this.createdAt,
  });

  final String id;
  final String title;
  final String artist;
  final String artistId;
  final String album;
  final String albumId;
  final String coverId;

  /// 秒。
  final double duration;
  final bool favorite;
  final String codec;

  /// kbps。
  final int bitrate;
  final int sampleRate;
  final int bitDepth;
  final int year;
  final int trackNo;
  final int discNo;
  final int createdAt;

  /// 只用于本地状态回写（收藏开关），不改变服务端数据形状。
  FnMusicSong copyWith({bool? favorite}) => FnMusicSong(
        id: id,
        title: title,
        artist: artist,
        artistId: artistId,
        album: album,
        albumId: albumId,
        coverId: coverId,
        duration: duration,
        favorite: favorite ?? this.favorite,
        codec: codec,
        bitrate: bitrate,
        sampleRate: sampleRate,
        bitDepth: bitDepth,
        year: year,
        trackNo: trackNo,
        discNo: discNo,
        createdAt: createdAt,
      );
}

final class FnMusicAlbum {
  const FnMusicAlbum({
    required this.id,
    required this.name,
    required this.artist,
    required this.artistId,
    required this.coverId,
    required this.year,
    required this.trackCount,
  });

  final String id;
  final String name;
  final String artist;
  final String artistId;
  final String coverId;
  final int year;
  final int trackCount;
}

final class FnMusicArtist {
  const FnMusicArtist({
    required this.id,
    required this.name,
    required this.coverId,
    required this.albumCount,
    required this.trackCount,
  });

  final String id;
  final String name;
  final String coverId;
  final int albumCount;
  final int trackCount;
}

final class FnMusicPlaylist {
  const FnMusicPlaylist({
    required this.id,
    required this.name,
    required this.trackCount,
    required this.coverId,
    this.isDaily = false,
  });

  final String id;
  final String name;
  final int trackCount;
  final String coverId;

  /// 服务端每日推荐 / 猜你喜欢 / 热门推荐 / 榜单这类「在线」歌单；网页版首页
  /// 就是拿这些来当歌单区块的。
  final bool isDaily;
}

final class FnMusicGenre {
  const FnMusicGenre({
    required this.id,
    required this.name,
    required this.trackCount,
  });

  final String id;
  final String name;
  final int trackCount;
}

final class FnMusicSearchResult {
  const FnMusicSearchResult({
    required this.songs,
    required this.albums,
    required this.artists,
    this.playlists = const [],
  });

  final List<FnMusicSong> songs;
  final List<FnMusicAlbum> albums;
  final List<FnMusicArtist> artists;

  /// 服务端没有歌单搜索接口：在已加载的歌单列表里按名字（不区分大小写）筛。
  final List<FnMusicPlaylist> playlists;

  bool get isEmpty => songs.isEmpty && albums.isEmpty && artists.isEmpty && playlists.isEmpty;
}

Map<Object?, Object?> _asMap(Object? v) => v is Map ? v : const {};
List<Object?> _asList(Object? v) => v is List ? v : const [];

String _s(Object? v, [String d = '']) => v == null ? d : v.toString();

int _n(Object? v, [int d = 0]) {
  if (v is num) return v.toInt();
  return num.tryParse('${v ?? ''}')?.toInt() ?? d;
}

/// `{guid, title, artists[], album{}, coverId, duration(ms), isFavorite,
/// audioSpec{codec,bitrate,sampleRate,bitDepth,path}, year, trackNo, discNo,
/// createdAt}` → [FnMusicSong]。
FnMusicSong mapFnMusicSong(Object? json) {
  final j = _asMap(json);
  final album = _asMap(j['album']);
  final artists = _asList(j['artists']);
  final a0 = artists.isEmpty ? const {} : _asMap(artists.first);
  final spec = _asMap(j['audioSpec']);
  final path = _s(spec['path']);
  final ext = path.contains('.') ? path.split('.').last.toLowerCase() : '';
  final artistNames = artists.map((x) => _s(_asMap(x)['name'])).where((x) => x.isNotEmpty).toList();
  final cover = cleanMusicCoverId(j['coverId']);
  final codec = _s(spec['codec']).toUpperCase();
  final bitrate = _n(spec['bitrate']);
  return FnMusicSong(
    id: _s(j['guid']),
    title: _s(j['title'], '未知歌曲'),
    artist: artistNames.isEmpty ? '未知歌手' : artistNames.join(' / '),
    artistId: _s(a0['guid']),
    album: _s(album['name']),
    albumId: _s(album['guid']),
    coverId: cover.isNotEmpty ? cover : cleanMusicCoverId(album['coverId']),
    duration: _n(j['duration']) / 1000,
    favorite: j['isFavorite'] == true,
    codec: codec.isEmpty ? ext.toUpperCase() : codec,
    bitrate: bitrate == 0 ? 0 : (bitrate / 1000).round(),
    sampleRate: _n(spec['sampleRate']),
    bitDepth: _n(spec['bitDepth']),
    year: _n(j['year']),
    trackNo: _n(j['trackNo']),
    discNo: _n(j['discNo']),
    createdAt: _n(j['createdAt']),
  );
}

FnMusicAlbum mapFnMusicAlbum(Object? json) {
  final j = _asMap(json);
  final artists = _asList(j['artists']);
  final names = artists.map((x) => _s(_asMap(x)['name'])).where((x) => x.isNotEmpty).toList();
  final rd = _s(j['releaseDate']);
  return FnMusicAlbum(
    id: _s(j['guid']),
    name: _s(j['name'], '未知专辑'),
    artist: names.isEmpty ? '未知歌手' : names.join(' / '),
    artistId: artists.isEmpty ? '' : _s(_asMap(artists.first)['guid']),
    coverId: cleanMusicCoverId(j['coverId']),
    year: rd.length >= 4 ? int.tryParse(rd.substring(0, 4)) ?? 0 : 0,
    trackCount: _n(j['trackCount']),
  );
}

FnMusicArtist mapFnMusicArtist(Object? json) {
  final j = _asMap(json);
  return FnMusicArtist(
    id: _s(j['guid']),
    name: _s(j['name'], '未知歌手'),
    coverId: cleanMusicCoverId(j['coverId']),
    albumCount: _n(j['albumCount']),
    trackCount: _n(j['trackCount']),
  );
}

FnMusicPlaylist mapFnMusicPlaylist(Object? json) {
  final j = _asMap(json);
  return FnMusicPlaylist(
    id: _s(j['guid']),
    name: _s(j['name'], '未命名歌单'),
    trackCount: _n(j['trackCount']),
    coverId: cleanMusicCoverId(j['coverId']),
    isDaily: j['isDaily'] == true,
  );
}

/// 探索墙封面的来源类型：专辑 / 歌单 / 单曲。
enum FnMusicExploreKind { album, playlist, song }

/// 探索页封面墙上的一张卡（随机从库里抽到的封面）。
final class FnMusicExploreCover {
  const FnMusicExploreCover({
    required this.id,
    required this.title,
    required this.subtitle,
    required this.coverId,
    required this.kind,
    this.trackCount = 0,
    this.song,
  });

  final String id;
  final String title;
  final String subtitle;
  final String coverId;
  final FnMusicExploreKind kind;

  /// 歌单曲目数（kind == playlist 且 subtitle 为空时界面显示用）。
  final int trackCount;

  /// 单曲来源时直接带着这首歌，点播放不用再查服务端。
  final FnMusicSong? song;
}

// -------------------------------------------------------------- 客户端

/// 漫游接口的一次返回：当前曲 + 下一首候选 + roamId（下次请求要带回）。
class FnMusicRoam {
  const FnMusicRoam({required this.current, required this.roamId, this.next});

  final FnMusicSong current;
  final String roamId;
  final FnMusicRoamEntry? next;
}

class FnMusicRoamEntry {
  const FnMusicRoamEntry({required this.song, required this.roamId});

  final FnMusicSong song;
  final String roamId;
}

final class FnMusicException implements Exception {
  const FnMusicException(this.code, this.message);

  final int code;
  final String message;

  @override
  String toString() => '飞牛音乐接口错误 $code: $message';
}

final class FnMusicApi {
  FnMusicApi({required String baseUrl, http.Client? client, this.log})
      : base = normalizeMusicBase(baseUrl),
        _client = client ?? http.Client();

  /// 服务根地址（已归一化，`http://host:5666/music` 形状）。
  final String base;
  final http.Client _client;

  /// 诊断日志钩子（登录态、token 失效、歌词失败等）。
  final void Function(String message)? log;

  String? _token;
  String? _username;
  String? _password;
  String deviceId = _newDeviceId();
  Future<bool>? _reloginInFlight;

  /// token 续期（登录或静默重登成功）后回调，宿主用它持久化新 token。
  void Function(String token)? onTokenRenewed;

  String? get token => _token;

  set token(String? value) => _token = (value == null || value.isEmpty) ? null : value;

  /// 是否保存了密码（决定 token 失效后能否静默重登）。
  bool get canRelogin => (_username ?? '').isNotEmpty && (_password ?? '').isNotEmpty;

  void close() => _client.close();

  void _debug(String message) => log?.call(message);

  // ------------------------------------------------------------ 会话

  /// 独立账号密码登录。密码以 sha256 上送；成功后记忆凭据供静默重登。
  Future<String> login(String username, String password) async {
    final data = await _call('POST', '/api/v1/user/password-login', body: {
      'username': username,
      'password': sha256.convert(utf8.encode(password)).toString(),
      'deviceId': deviceId,
    });
    final token = _s(_asMap(data)['userToken']);
    if (token.isEmpty) throw const FnMusicException(-1, '登录未返回 userToken');
    _username = username;
    _password = password;
    _token = token;
    final d = _s(_asMap(data)['deviceId']);
    if (d.isNotEmpty) deviceId = d;
    onTokenRenewed?.call(token);
    return token;
  }

  /// NAS 账号 OAuth 授权码换取 token（授权流程在浏览器里完成，这里只收尾）。
  /// OAuth 模式没有可用的静默重登路径——fnOS 登录页需要人交互。
  Future<String> loginWithOAuthCode(String code) async {
    final data = await _call('POST', '/api/v1/user/auth-login',
        body: {'code': code, 'deviceId': deviceId});
    final token = _s(_asMap(data)['userToken']);
    if (token.isEmpty) throw const FnMusicException(-1, '登录未返回 userToken');
    _token = token;
    return token;
  }

  /// fnOS OAuth 登录页地址（`sys/config` 的 `nasOAuth.url` + clientId）。
  /// 返回 `null` 表示服务器未开启 NAS OAuth。
  Future<Uri?> nasOAuthUrl() async {
    final data = await _call('GET', '/api/v1/sys/config');
    final oauth = _asMap(_asMap(data)['nasOAuth']);
    final clientId = _s(oauth['clientId']);
    final url = _s(oauth['url']);
    if (clientId.isEmpty) return null;
    final origin = Uri.parse(base);
    final signinBase = url.isNotEmpty
        ? url
        : '${origin.scheme}://${origin.authority}';
    return Uri.parse('$signinBase/signin?client_id=$clientId'
        '&redirect_uri=${Uri.encodeComponent('$base/oauth/result')}&app_name=${Uri.encodeComponent('飞牛音乐')}');
  }

  Future<Object?> me() => _call('GET', '/api/v1/user/me');

  Future<void> logout() async {
    try {
      await _call('POST', '/api/v1/user/logout');
    } finally {
      _token = null;
      _username = null;
      _password = null;
    }
  }

  Future<bool> _ensureRelogin() {
    return _reloginInFlight ??= _doRelogin().whenComplete(() => _reloginInFlight = null);
  }

  Future<bool> _doRelogin() async {
    if (!canRelogin) return false;
    _debug('[fnmusic] token 失效，静默重登');
    try {
      await login(_username!, _password!);
      return true;
    } catch (_) {
      return false;
    }
  }

  // ------------------------------------------------------------ 请求

  Future<Map<Object?, Object?>> _raw(String method, String path,
      {Map<String, String>? query, Object? body}) async {
    var uri = Uri.parse('$base$path');
    if (query != null && query.isNotEmpty) {
      uri = uri.replace(queryParameters: query);
    }
    // 签名与发送的必须是同一份字节：先把 body 编码成串，签它、再原样发送。
    final raw = body == null ? null : jsonEncode(body);
    final request = http.Request(method, uri)
      ..headers.addAll({
        'Accept': 'application/json',
        'User-Agent': _ua,
        'authx': musicAuthx(method, uri, raw),
        if (_token != null && _token!.isNotEmpty) 'Cookie': 'music-token=$_token',
      })
      ..followRedirects = false;
    if (raw != null) {
      request.headers['Content-Type'] = 'application/json';
      request.bodyBytes = utf8.encode(raw);
    }
    final streamed = await _client.send(request).timeout(const Duration(seconds: 20));
    final response = await http.Response.fromStream(streamed).timeout(const Duration(seconds: 20));
    final text = response.body;
    final decoded = jsonDecode(text);
    if (decoded is! Map) {
      throw FnMusicException(-1, '服务器响应异常（HTTP ${response.statusCode}）');
    }
    return decoded;
  }

  int _codeOf(Map m) => m['code'] is num ? (m['code'] as num).toInt() : -1;

  Future<Object?> _call(String method, String path,
      {Map<String, String>? query, Object? body}) async {
    var decoded = await _raw(method, path, query: query, body: body);
    if (_codeOf(decoded) == 99999) {
      final ok = await _ensureRelogin();
      if (!ok) throw const FnMusicException(99999, '登录已失效，请重新登录');
      decoded = await _raw(method, path, query: query, body: body);
    }
    final code = _codeOf(decoded);
    if (code != 0) {
      final msg = _s(decoded['msg']);
      throw FnMusicException(code, msg.isEmpty ? '请求失败' : msg);
    }
    return decoded['data'];
  }

  Future<Object?> get(String path, {Map<String, String>? query}) =>
      _call('GET', path, query: query);

  Future<Object?> post(String path, {Object? body}) => _call('POST', path, body: body);

  List<T> _listOf<T>(Object? data, T Function(Object?) map) =>
      _asList(_asMap(data)['list']).map(map).toList();

  /// 拉取全部分页（size=500），最多 40 页兜底。
  Future<List<T>> _fetchAll<T>(String path, Map<String, String> query, T Function(Object?) map,
      {void Function(List<T> soFar, int total)? onPage}) async {
    final out = <T>[];
    var page = 1;
    for (;;) {
      final data = await get(path, query: {...query, 'page': '$page', 'size': '500'});
      final list = _listOf(data, map);
      out.addAll(list);
      onPage?.call(List.of(out), _n(_asMap(data)['total']));
      if (list.isEmpty || out.length >= _n(_asMap(data)['total']) || page >= 40) break;
      page++;
    }
    return out;
  }

  // ------------------------------------------------------------ 资料库

  Future<List<FnMusicAlbum>> albums(
          {String sort = 'newTrackAddedAt,desc',
          void Function(List<FnMusicAlbum> soFar, int total)? onPage}) =>
      _fetchAll('/api/v1/album/list', {'sort': sort}, mapFnMusicAlbum, onPage: onPage);

  /// 首屏只用第一页，避免整库翻页。
  Future<List<FnMusicAlbum>> albumsPage({int size = 24, String sort = 'newTrackAddedAt,desc'}) async {
    final data = await get('/api/v1/album/list', query: {'page': '1', 'size': '$size', 'sort': sort});
    return _listOf(data, mapFnMusicAlbum);
  }

  Future<FnMusicAlbum> album(String id) async =>
      mapFnMusicAlbum(await get('/api/v1/album/detail', query: {'albumGUID': id}));

  Future<List<FnMusicSong>> albumSongs(String id) async {
    final data = await get('/api/v1/track/album-detail/list',
        query: {'albumGUID': id, 'page': '1', 'size': '500'});
    return _listOf(data, mapFnMusicSong);
  }

  Future<List<FnMusicAlbum>> artistAlbums(String id) async {
    final data = await get('/api/v1/album/artist-detail/list',
        query: {'artistGUID': id, 'page': '1', 'size': '500'});
    return _listOf(data, mapFnMusicAlbum);
  }

  Future<List<FnMusicSong>> songs(
          {void Function(List<FnMusicSong> soFar, int total)? onPage}) =>
      _fetchAll('/api/v1/track/list', const {'sort': 'createdAt,desc'}, mapFnMusicSong,
          onPage: onPage);

  Future<List<FnMusicSong>> recentPlayed({int size = 100}) async {
    final data = await get('/api/v1/play-history/list', query: {'page': '1', 'size': '$size'});
    return _listOf(data, mapFnMusicSong);
  }

  /// 探索页的随机封面池：**不拉全库**，先拿 `total` 再随机挑几页专辑。
  ///
  /// 专辑不够（或请求失败）时依次回退歌单、最近 200 首单曲的封面，保证探索
  /// 墙在只有少量专辑的库上也能铺起来。返回去重后的封面（最多 [wanted] 张）。
  /// [random] 仅供测试注入固定种子。
  Future<List<FnMusicExploreCover>> exploreCovers({int wanted = 120, Random? random}) async {
    final rnd = random ?? Random();
    final out = <FnMusicExploreCover>[];
    final seen = <String>{};
    // 画面重复的根因：不同歌/专辑可能共用同一张封面（同一专辑的每首歌
    // coverId 都是专辑封面、合辑复用封面），只按 kind:id 去重挡不住。
    // 再按 coverId 去重，保证墙上每张图只出现一次。
    final seenCovers = <String>{};
    void add(FnMusicExploreCover c) {
      if (out.length >= wanted) return;
      if (c.id.isEmpty) return;
      final cover = cleanMusicCoverId(c.coverId);
      if (cover.isEmpty) return;
      if (!seen.add('${c.kind.name}:${c.id}')) return;
      if (!seenCovers.add(cover)) return;
      out.add(FnMusicExploreCover(
        id: c.id,
        title: c.title,
        subtitle: c.subtitle,
        coverId: cover,
        kind: c.kind,
        trackCount: c.trackCount,
        song: c.song,
      ));
    }

    // 1) 专辑：按 total 随机挑页，避免把几千张专辑全拉下来。
    try {
      const sort = 'newTrackAddedAt,desc';
      final probe = await get('/api/v1/album/list', query: {'page': '1', 'size': '1', 'sort': sort});
      final total = _n(_asMap(probe)['total']);
      const pageSize = 100;
      final pages = total <= 0 ? 0 : (total + pageSize - 1) ~/ pageSize;
      if (pages > 0) {
        final order = [for (var i = 1; i <= pages; i++) i]..shuffle(rnd);
        // 目标 120 张：抽 3 页左右（每页 100）就够，最多多抽一页防封面缺失。
        final wantPages = ((wanted / pageSize).ceil() + 1).clamp(2, 5);
        final albums = <FnMusicAlbum>[];
        for (final page in order.take(wantPages)) {
          try {
            final data =
                await get('/api/v1/album/list', query: {'page': '$page', 'size': '$pageSize', 'sort': sort});
            albums.addAll(_listOf(data, mapFnMusicAlbum));
          } catch (e) {
            _debug('[fnmusic] explore album page $page failed: $e');
          }
          if (albums.length >= wanted * 2) break;
        }
        albums.shuffle(rnd);
        for (final a in albums) {
          add(FnMusicExploreCover(
            id: a.id,
            title: a.name,
            subtitle: a.artist,
            coverId: a.coverId,
            kind: FnMusicExploreKind.album,
          ));
          if (out.length >= wanted) break;
        }
      }
    } catch (e) {
      _debug('[fnmusic] explore albums failed: $e');
    }
    if (out.length >= wanted) return out;

    // 2) 歌单兜底。
    try {
      final data = await get('/api/v1/playlist/list', query: {'page': '1', 'size': '200'});
      final playlists = _listOf(data, mapFnMusicPlaylist)..shuffle(rnd);
      for (final p in playlists) {
        add(FnMusicExploreCover(
          id: p.id,
          title: p.name,
          subtitle: '',
          coverId: p.coverId,
          kind: FnMusicExploreKind.playlist,
          trackCount: p.trackCount,
        ));
        if (out.length >= wanted) break;
      }
    } catch (e) {
      _debug('[fnmusic] explore playlists failed: $e');
    }
    if (out.length >= wanted) return out;

    // 3) 单曲兜底（只取最近一页）。
    try {
      final data = await get('/api/v1/track/list', query: {'page': '1', 'size': '200', 'sort': 'createdAt,desc'});
      final songs = _listOf(data, mapFnMusicSong)..shuffle(rnd);
      for (final s in songs) {
        add(FnMusicExploreCover(
          id: s.id,
          title: s.title,
          subtitle: s.artist,
          coverId: s.coverId,
          kind: FnMusicExploreKind.song,
          song: s,
        ));
        if (out.length >= wanted) break;
      }
    } catch (e) {
      _debug('[fnmusic] explore songs failed: $e');
    }
    return out;
  }

  /// 漫游模式起步：服务端返回一首「current」与上一首/下一首的候选。
  /// 网页版以 `deviceId` 标识设备，返回 `{current: {track, roamId}, next, previous}`。
  Future<FnMusicRoam?> roamStart({String? deviceId}) => _roam('/api/v1/track/roam-start', {'deviceId': deviceId ?? _device});

  /// 漫游下一首。relativeRoamId 是服务端上次返回的 roamId。
  Future<FnMusicRoam?> roamNext(String relativeRoamId) =>
      _roam('/api/v1/track/roam-next', {'deviceId': _device, 'relativeRoamId': relativeRoamId});

  /// 漫游上一首。
  Future<FnMusicRoam?> roamPrevious(String relativeRoamId) =>
      _roam('/api/v1/track/roam-previous', {'deviceId': _device, 'relativeRoamId': relativeRoamId});

  /// 设备标识：网页版每次会话随机生成并复用；这里写死一个进程内常量即可，
  /// 服务端只当它是「同一台设备」的标签。
  static const _device = 'zerk-play';

  Future<FnMusicRoam?> _roam(String path, Map<String, String> query) async {
    try {
      final data = await _call('GET', path, query: query);
      if (data is! Map) return null;
      final cur = data['current'];
      if (cur is! Map) return null;
      final track = cur['track'];
      if (track is! Map) return null;
      return FnMusicRoam(
        current: mapFnMusicSong(track),
        roamId: cur['roamId']?.toString() ?? '',
        next: data['next'] is Map
            ? FnMusicRoamEntry(
                song: mapFnMusicSong((data['next'] as Map)['track'] as Map),
                roamId: (data['next'] as Map)['roamId']?.toString() ?? '',
              )
            : null,
      );
    } catch (_) {
      return null;
    }
  }

  Future<List<FnMusicSong>> artistSongs(String id, {int size = 200}) async {
    final data = await get('/api/v1/track/artist-detail/list',
        query: {'artistGUID': id, 'page': '1', 'size': '$size'});
    return _listOf(data, mapFnMusicSong);
  }

  Future<List<FnMusicSong>> favorites(
          {void Function(List<FnMusicSong> soFar, int total)? onPage}) =>
      _fetchAll('/api/v1/favorite-track/list', const {'sort': 'favoriteAt,desc'}, mapFnMusicSong,
          onPage: onPage);

  Future<List<FnMusicArtist>> artists() =>
      _fetchAll('/api/v1/artist/list', const {}, mapFnMusicArtist);

  Future<List<FnMusicGenre>> genres() async {
    final data = await get('/api/v1/genre/list', query: {'page': '1', 'size': '500'});
    return _listOf(data, (j) {
      final m = _asMap(j);
      final id = _s(m['guid']);
      final name = _s(m['name']);
      return FnMusicGenre(id: id.isEmpty ? name : id, name: name, trackCount: _n(m['trackCount']));
    });
  }

  /// 风格下的歌曲；GUID 查不到时回退按名字查（服务端两种都收）。
  Future<List<FnMusicSong>> genreSongs(String guid, {String? name}) async {
    Future<List<FnMusicSong>> query(String g) async {
      final data = await get('/api/v1/track/genre-detail/list',
          query: {'genreGUID': g, 'page': '1', 'size': '500'});
      return _listOf(data, mapFnMusicSong);
    }

    final r = await query(guid);
    if (r.isNotEmpty || name == null || name.isEmpty || name == guid) return r;
    return query(name);
  }

  // ------------------------------------------------------------ 歌单

  Future<List<FnMusicPlaylist>> playlists() =>
      _fetchAll('/api/v1/playlist/list', const {}, mapFnMusicPlaylist);

  Future<List<FnMusicSong>> playlistSongs(String id, {int size = 500}) async {
    final data = await get('/api/v1/track/playlist-detail/list',
        query: {'playlistGUID': id, 'page': '1', 'size': '$size'});
    return _listOf(data, mapFnMusicSong);
  }

  Future<void> createPlaylist(String name) =>
      post('/api/v1/playlist/create', body: {'name': name});

  Future<void> renamePlaylist(String id, String name) =>
      post('/api/v1/playlist/update', body: {'guid': id, 'name': name});

  Future<void> deletePlaylist(String id) => post('/api/v1/playlist/delete', body: {'guid': id});

  Future<void> addToPlaylist(String id, List<String> trackIds) =>
      post('/api/v1/playlist/add-track', body: {'guid': id, 'trackGUIDs': trackIds});

  Future<void> removeFromPlaylist(String id, List<String> trackIds) =>
      post('/api/v1/playlist/remove-track', body: {'guid': id, 'trackGUIDs': trackIds});

  // ------------------------------------------------------------ 收藏 / 历史

  Future<void> setFavorite(String trackId, bool favorite) => post(
      favorite ? '/api/v1/favorite-track/create' : '/api/v1/favorite-track/delete',
      body: {'trackGUID': trackId});

  Future<void> removeFromRecentPlayed(List<String> trackIds) =>
      post('/api/v1/play-history/delete', body: {'trackGUIDs': trackIds});

  /// 播放事件上报：官方前端（1.1.19+）用 `occurredAt + trackGUID` 写播放历史，
  /// 不上报的话「最近播放」与推荐都不会更新。
  Future<void> reportPlay(String trackId, {int? occurredAt}) =>
      post('/api/v1/event/report', body: {
        'events': [
          {
            'eventType': 'track_play',
            'occurredAt': occurredAt ?? DateTime.now().millisecondsSinceEpoch,
            'payload': {'trackGUID': trackId},
          }
        ],
      });

  // ------------------------------------------------------------ 搜索 / 歌词

  Future<FnMusicSearchResult> search(String q) async {
    final songs = get('/api/v1/search/track', query: {'q': q, 'page': '1', 'size': '30'});
    final albums = get('/api/v1/search/album', query: {'q': q, 'page': '1', 'size': '20'});
    final artists = get('/api/v1/search/artist', query: {'q': q, 'page': '1', 'size': '20'});
    // 服务端有歌单搜索（网页版同一接口）：带出在线推荐歌单，比在本地
    // 那几条歌单里按名字筛准得多。旧服务端没有这个接口时静默降级为空。
    final playlists = get('/api/v1/search/playlist', query: {'q': q, 'page': '1', 'size': '20'})
        .then<List<FnMusicPlaylist>>((data) => _listOf(data, mapFnMusicPlaylist))
        .catchError((Object e) {
      _debug('[fnmusic] search playlist 失败: $e');
      return const <FnMusicPlaylist>[];
    });
    final r = await (songs, albums, artists, playlists).wait;
    return FnMusicSearchResult(
      songs: _listOf(r.$1, mapFnMusicSong),
      albums: _listOf(r.$2, mapFnMusicAlbum),
      artists: _listOf(r.$3, mapFnMusicArtist),
      playlists: r.$4,
    );
  }

  /// LRC 原文；没有歌词或接口出错都返回空串（歌词页自己降级）。
  Future<String> lyric(String trackId) async {
    try {
      final data = await get('/api/v1/lyric/list', query: {'trackGUID': trackId});
      for (final e in _asList(_asMap(data)['list'])) {
        final content = _s(_asMap(e)['content']);
        if (content.trim().isNotEmpty) return content;
      }
    } catch (e) {
      _debug('[fnmusic] lyric 失败: $e');
    }
    return '';
  }

  // ------------------------------------------------------------ 资源地址

  /// 封面地址。size 参照官方网页端：160 / 600 / 1024 / 1600 / 2000，不传原图。
  String coverUrl(String coverId, {int? size}) {
    if (coverId.isEmpty) return '';
    return '$base/api/v1/static/cover?coverId=${Uri.encodeComponent(coverId)}'
        '${size != null ? '&size=$size' : ''}';
  }

  /// 封面请求要带的头（music-token Cookie + UA）。
  Map<String, String> coverHeaders() => {
        'User-Agent': _ua,
        if (_token != null && _token!.isNotEmpty) 'Cookie': 'music-token=$_token',
      };

  /// 音频直出地址（`track/stream?guid=`），原样喂给播放器。
  Uri streamUri(String trackId) =>
      Uri.parse('$base/api/v1/track/stream').replace(queryParameters: {'guid': trackId});

  /// 音频流请求要带的头：music-token + 按 GET 规则签好的 authx。播放器自己补
  /// `Range`。**authx 必须按最终 URL 签**——query 参与 GET 签名，换 guid 就要重签。
  Map<String, String> streamHeaders(Uri streamUri) => {
        'User-Agent': _ua,
        if (_token != null && _token!.isNotEmpty) 'Cookie': 'music-token=$_token',
        'authx': musicAuthx('GET', streamUri, null),
      };
}
