/// B站投屏要用的那两个接口：`playurl`（拿 DASH 音视频地址）与弹幕。
///
/// **签名是 1080P 的唯一门槛**：手机投屏时会把它的 `access_key` 一起带过来
/// （delegate session），但 `playurl` 是 app 接口，只传 `access_key` 会被当成
/// 未登录、直接退回 480P。必须再配 `appkey` + `ts` + `sign`
/// （= md5(按 key 排序的 query + appsec)）才会认这个身份。这一点在本地验证
/// 程序里实测过：同一串 token，裸传是 480P，签名后立刻是 1920x1080。
///
/// 音频与视频是**两条独立的 DASH 流**：播放端要自己把 `audioUrl` 合并进来，
/// 只吃视频那条就是「有画面没声音」。
library;

import 'dart:convert';
import 'dart:io' show ZLibDecoder;

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;

const _appKey = '4409e2ce8ffd12b8';
const _appSec = '59b43e04ad6965f34319062b478f83dd';
const _apiBase = 'https://api.bilibili.com/';
const _liveBase = 'https://api.live.bilibili.com/';
const _ua =
    'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
    '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';

/// 拉 B站 CDN（bilivideo/mcdn 等节点）必须带的请求头：CDN 校验 Referer，
/// 缺了直接 HTTP 403。UA 与 Referer 对齐真机验证过的 Python 探测程序。
const Map<String, String> biliCdnHeaders = {
  'Referer': 'https://www.bilibili.com/',
  'User-Agent': _ua,
};

const qnNames = <int, String>{
  6: '240P',
  16: '360P',
  32: '480P',
  64: '720P',
  74: '720P60',
  80: '1080P',
  112: '1080P+',
  116: '1080P60',
  120: '4K',
  125: 'HDR',
  126: 'Dolby',
  127: '8K',
};

/// 手机发来的 `Play` 参数解析出来的可播放资源。
final class BiliMedia {
  const BiliMedia({
    required this.videoUrls,
    required this.audioUrls,
    required this.title,
    required this.qn,
    this.resolution = '',
    this.codec = '',
    this.duration = Duration.zero,
    this.isLive = false,
    this.playItem = const {},
  });

  /// 视频候选地址（`baseUrl` + `backupUrl`），第一个不行就换下一个。
  final List<Uri> videoUrls;

  /// 音频候选地址。空的表示这条流本身带声音（直播 / 单文件）。
  final List<Uri> audioUrls;

  final String title;

  /// 回给手机的清晰度菜单：`{curQn, userDesireQn, supportQnList}`。
  final Map<String, Object?> qn;

  final String resolution;
  final String codec;
  final Duration duration;
  final bool isLive;
  final Map<String, Object?> playItem;

  Uri? get video => videoUrls.isEmpty ? null : videoUrls.first;

  Uri? get audio => audioUrls.isEmpty ? null : audioUrls.first;
}

final class BiliApi {
  BiliApi({http.Client? client, this.log = _noop})
    : _client = client ?? http.Client();

  final http.Client _client;
  final void Function(String message) log;

  void close() => _client.close();

  // ------------------------------------------------------------ 地址解析

  /// 手机发来的 `Play` 参数 → DASH 地址 + 画质。失败抛 [BiliException]。
  Future<BiliMedia> resolve(Map<String, Object?> params) async {
    final aid = _field(params, 'aid', 'oid');
    final cid = _field(params, 'cid');
    final epId = _field(params, 'epId', 'epid');
    final room = _field(params, 'roomId', 'room_id', 'biz_id');
    final key = '${params['accessKey'] ?? params['access_key'] ?? ''}';
    if (key.length > 4096 || key.contains(RegExp(r'[\r\n\x00]'))) {
      throw const BiliException('B站登录会话格式无效');
    }
    final desired = _int(params['qn'] ?? params['userDesireQn']);

    // 云视听新版把**普通视频**也标成 contentType=4，光看这个字段会把视频当
    // 直播、拿一个空的 cid 去请求，接口回 -400，表现就是「投了新视频不切换」。
    // 所以只认 aid+cid 同时是数字的情况，只有它们都不成立时才考虑直播。
    final ugc = _digits(aid) && _digits(cid);
    final isLive = !ugc && (_digits(room) || _int(params['contentType']) == 4);
    if (isLive) {
      if (!_digits(room)) throw const BiliException('这条投屏既没有 aid/cid，也没有直播间号');
      final live = await _get(
        '/room/v1/Room/playUrl',
        {'cid': room, 'platform': 'h5', 'quality': desired == 0 ? 4 : desired},
        accessKey: key,
        base: _liveBase,
      );
      final durl =
          (live['durl'] as List?)?.whereType<Map>().toList() ?? const [];
      final url = durl.isEmpty ? null : '${durl.first['url'] ?? ''}';
      if (url == null || url.isEmpty) {
        throw const BiliException('B站未返回当前账号可播放的直播地址');
      }
      return BiliMedia(
        videoUrls: [Uri.parse(url)],
        audioUrls: const [],
        title: '${params['title'] ?? 'B站直播 $room'}'.trim(),
        qn: _qualityMenu(live, _int(live['current_quality']), desired),
        isLive: true,
        playItem: {'contentType': 4, 'roomId': room},
      );
    }
    if (!ugc) throw const BiliException('缺少有效的视频 AID/CID');

    final course = _int(params['contentType']) == 2;
    final path = course
        ? '/pugv/player/web/playurl'
        : epId.isNotEmpty
        ? '/pgc/player/web/playurl'
        : '/x/player/playurl';
    final query = <String, Object?>{
      'avid': aid,
      'cid': cid,
      'qn': desired == 0 ? 127 : desired,
      'fnval': 4048,
      'fourk': 1,
      if (epId.isNotEmpty) 'ep_id': epId,
    };
    late final Map<String, dynamic> data;
    try {
      data = await _get(path, query, accessKey: key, sign: true);
    } on BiliException catch (e) {
      // 直播间号也在的情况下，视频接口失败就改按直播再试一次。
      if (_digits(room)) {
        log('[bili] 视频接口失败（$e），改按直播解析');
        return resolve({...params, 'aid': '', 'cid': '', 'contentType': 4});
      }
      rethrow;
    }
    if (data['is_drm'] == true || _int(data['drm_tech_type']) > 0) {
      throw const BiliException('该视频需要 DRM 授权播放');
    }

    var current = _int(data['quality']);
    var resolution = '';
    var codec = '';
    var videoUrls = <Uri>[];
    var audioUrls = <Uri>[];
    final dash = data['dash'];
    if (dash is Map && (dash['video'] as List?)?.isNotEmpty == true) {
      final videos = (dash['video'] as List)
          .whereType<Map>()
          .where((v) => '${v['baseUrl'] ?? v['base_url'] ?? ''}'.isNotEmpty)
          .toList();
      final limited = desired == 0
          ? videos
          : videos.where((v) => _int(v['id']) <= desired).toList();
      final pool = limited.isEmpty ? videos : limited;
      if (pool.isEmpty) throw const BiliException('B站未返回当前账号可播放的视频档位');
      pool.sort((a, b) {
        final byId = _int(b['id']).compareTo(_int(a['id']));
        if (byId != 0) return byId;
        final byCodec = _isAvc(b).compareTo(_isAvc(a)); // avc 优先
        return byCodec != 0
            ? byCodec
            : _int(b['bandwidth']).compareTo(_int(a['bandwidth']));
      });
      final best = pool.first;
      // 杜比（ec-3）/ Hi-Res（flac）在播放器里常常没声，有 AAC 就先挑 AAC。
      final audios = ((dash['audio'] as List?) ?? const [])
          .whereType<Map>()
          .where((a) => _urlChain(a).isNotEmpty)
          .toList();
      final aac = audios
          .where((a) => '${a['codecs'] ?? ''}'.toLowerCase().startsWith('mp4a'))
          .toList();
      final picked = aac.isEmpty ? audios : aac;
      picked.sort(
        (a, b) => _int(b['bandwidth']).compareTo(_int(a['bandwidth'])),
      );
      videoUrls = _urlChain(best);
      audioUrls = picked.isEmpty ? const [] : _urlChain(picked.first);
      current = _int(best['id']);
      resolution = '${best['width']}x${best['height']}';
      codec = '${best['codecs'] ?? ''}';
    } else if ((data['durl'] as List?)?.length == 1) {
      final one = (data['durl'] as List).first;
      final url = one is Map ? '${one['url'] ?? ''}' : '';
      if (url.isNotEmpty) videoUrls = [Uri.parse(url)];
    }
    if (videoUrls.isEmpty) throw const BiliException('当前视频未返回可播放的 DASH 或单文件地址');

    var title = '${params['title'] ?? ''}'.trim();
    if (title.isEmpty && epId.isEmpty && !course) {
      try {
        final info = await _get('/x/web-interface/view', {'aid': aid});
        title = '${info['title'] ?? ''}'.trim();
      } on Object {
        // 标题拿不到不影响播放
      }
    }
    final ms = _int(data['timelength']);
    return BiliMedia(
      videoUrls: videoUrls,
      audioUrls: audioUrls,
      title: title.isEmpty ? 'B站投屏' : title,
      qn: _qualityMenu(data, current, desired),
      resolution: resolution,
      codec: codec,
      duration: Duration(milliseconds: ms),
      playItem: {
        'aid': aid,
        'cid': cid,
        'contentType': _int(params['contentType']) == 0
            ? 1
            : _int(params['contentType']),
        'epId': epId.isEmpty ? '0' : epId,
      },
    );
  }

  // ------------------------------------------------------------ 弹幕

  /// 一条稿件的全量弹幕，按时间排好。失败返回空表（投屏不该因为弹幕挂掉）。
  ///
  /// `/x/v1/dm/list.so` 返回的是 **raw deflate 的 XML**（没有 zlib 头），
  /// 每条 `<d p="时间,模式,字号,颜色,…">文本</d>`；不需要登录，但 UA/Referer
  /// 必须像浏览器，否则给一个空壳。
  Future<List<BiliDanmaku>> danmaku(
    String cid, {
    Duration timeout = const Duration(seconds: 12),
  }) async {
    if (cid.isEmpty) return const [];
    final uri = Uri.parse(
      '$_apiBase/x/v1/dm/list.so',
    ).replace(queryParameters: {'oid': cid});
    late final List<int> raw;
    try {
      final res = await _client
          .get(
            uri,
            headers: {
              'User-Agent': _ua,
              'Referer': 'https://www.bilibili.com/',
              'Accept-Encoding': 'deflate',
            },
          )
          .timeout(timeout);
      raw = res.bodyBytes;
    } on Object catch (e) {
      log('[danmaku] 拉取失败（cid=$cid）：$e');
      return const [];
    }
    String text;
    try {
      final bytes = ZLibDecoder(raw: true).convert(raw);
      text = utf8.decode(bytes, allowMalformed: true);
    } on Object {
      text = utf8.decode(raw, allowMalformed: true);
    }
    final out = <BiliDanmaku>[];
    for (final m in RegExp(
      r'<d p="([^"]*)"[^>]*>(.*?)</d>',
      dotAll: true,
    ).allMatches(text)) {
      final f = m.group(1)!.split(',');
      final t = f.isEmpty ? null : double.tryParse(f[0]);
      if (t == null) continue;
      final body = _unescape(m.group(2)!).trim();
      if (body.isEmpty) continue;
      out.add(
        BiliDanmaku(
          at: Duration(milliseconds: (t * 1000).round()),
          mode: f.length > 1 ? (int.tryParse(f[1]) ?? 1) : 1,
          color: f.length > 3 ? (_int(f[3]) & 0xFFFFFF) : 0xFFFFFF,
          text: body.length > 120 ? body.substring(0, 120) : body,
        ),
      );
    }
    out.sort((a, b) => a.at.compareTo(b.at));
    log('[danmaku] 拉到 ${out.length} 条弹幕（cid=$cid）');
    return out;
  }

  // ------------------------------------------------------------ HTTP

  Future<Map<String, dynamic>> _get(
    String path,
    Map<String, Object?> params, {
    String accessKey = '',
    bool sign = false,
    String base = _apiBase,
  }) async {
    final q = <String, String>{};
    params.forEach((k, v) {
      if (v == null) return;
      final s = '$v';
      if (s.isEmpty) return;
      q[k] = s;
    });
    if (accessKey.isNotEmpty) q['access_key'] = accessKey;
    if (sign) {
      q['appkey'] = _appKey;
      q['ts'] = '${DateTime.now().millisecondsSinceEpoch ~/ 1000}';
      q['sign'] = _sign(q);
    }
    final root = base.endsWith('/') ? base.substring(0, base.length - 1) : base;
    final uri = Uri.parse('$root$path').replace(queryParameters: q);
    final res = await _client
        .get(
          uri,
          headers: {
            'User-Agent': _ua,
            'Referer': 'https://www.bilibili.com/',
            'Origin': 'https://www.bilibili.com',
          },
        )
        .timeout(const Duration(seconds: 20));
    final payload = jsonDecode(
      utf8.decode(res.bodyBytes, allowMalformed: true),
    );
    if (payload is! Map) throw const BiliException('B站接口返回了非 JSON 内容');
    final code = _int(payload['code']);
    if (code != 0) {
      throw BiliException(
        'B站接口 $path：${payload['code']} ${payload['message'] ?? ''}'.trim(),
      );
    }
    final data = payload['data'] ?? payload['result'];
    return data is Map ? Map<String, dynamic>.from(data) : <String, dynamic>{};
  }

  /// 按 key 排序拼 query，再接 appsec 做 md5。和 app 端一致，别改顺序。
  static String _sign(Map<String, String> q) {
    final keys = q.keys.where((k) => k != 'sign').toList()..sort();
    final query = keys.map((k) => '$k=${Uri.encodeComponent(q[k]!)}').join('&');
    return md5.convert(utf8.encode('$query$_appSec')).toString();
  }

  /// `baseUrl` + `backupUrl` 去重成候选链。mcdn 节点在本机经常握手超时，
  /// 排到最后再试。
  static List<Uri> _urlChain(Map entry) {
    final out = <String>[];
    for (final u in [
      '${entry['baseUrl'] ?? entry['base_url'] ?? ''}',
      ...((entry['backupUrl'] ?? entry['backup_url']) as List? ?? const []).map(
        (e) => '$e',
      ),
    ]) {
      if (u.isNotEmpty && !out.contains(u)) out.add(u);
    }
    out.sort(
      (a, b) =>
          (a.contains('mcdn.') ? 1 : 0).compareTo(b.contains('mcdn.') ? 1 : 0),
    );
    return [for (final u in out) Uri.parse(u)];
  }

  static Map<String, Object?> _qualityMenu(Map data, int current, int desired) {
    var formats =
        (data['support_formats'] as List?)?.whereType<Map>().toList() ??
        const <Map>[];
    if (formats.isEmpty) {
      final qs = (data['accept_quality'] as List?) ?? const [];
      final ds = (data['accept_description'] as List?) ?? const [];
      formats = [
        for (var i = 0; i < qs.length; i++)
          {'quality': qs[i], 'new_description': i < ds.length ? ds[i] : ''},
      ];
    }
    final seen = <int>{};
    final menu = <Map<String, Object?>>[];
    for (final item in formats.take(32)) {
      final qn = _int(item['quality']);
      if (qn <= 0 || !seen.add(qn)) continue;
      final raw =
          '${item['new_description'] ?? item['display_desc'] ?? item['description'] ?? qn}';
      final desc = raw.length > 80 ? raw.substring(0, 80) : raw;
      final sup = '${item['superscript'] ?? ''}';
      menu.add({
        'quality': qn,
        'description': desc,
        'displayDesc': desc,
        'needLogin': item['need_login'] == true,
        'needVip': item['need_vip'] == true,
        'superscript': sup.length > 30 ? sup.substring(0, 30) : sup,
      });
    }
    if (menu.isEmpty) {
      menu.add({
        'quality': current,
        'description': '自动',
        'displayDesc': '自动',
        'needLogin': false,
        'needVip': false,
        'superscript': '',
      });
    }
    return {'curQn': current, 'userDesireQn': desired, 'supportQnList': menu};
  }

  static int _isAvc(Map v) =>
      '${v['codecs'] ?? ''}'.toLowerCase().contains('avc') ? 1 : 0;

  static int _int(Object? v) {
    if (v is int) return v;
    if (v is num) return v.round();
    return int.tryParse('${v ?? ''}') ?? 0;
  }

  /// 数字类参数字段。**0 和空串都算「没给」**。
  ///
  /// Python 版的 `or` 语义里 0 是假值，`epId:0`、`biz_id:0` 都会落到空串；
  /// Dart 里 `'${0}'` 是 `'0'`，曾把 `epId:0` 当成番剧号走了 pgc 接口（-404
  /// 啥都木有），又把 `biz_id:0` 判成直播间去请求直播接口（-400 请求错误）——
  /// 表现就是「这条视频播放不了」。
  static String _field(
    Map<String, Object?> params,
    String k1, [
    String? k2,
    String? k3,
  ]) {
    for (final k in [k1, ?k2, ?k3]) {
      final v = params[k];
      if (v == null) continue;
      final s = '$v'.trim();
      if (s.isEmpty || s == '0') continue;
      return s;
    }
    return '';
  }

  static bool _digits(String s) => s.isNotEmpty && int.tryParse(s) != null;
}

final class BiliDanmaku {
  const BiliDanmaku({
    required this.at,
    required this.text,
    this.mode = 1,
    this.color = 0xFFFFFF,
  });

  final Duration at;
  final String text;

  /// 1/2/3 滚动，4 底部，5 顶部。
  final int mode;

  /// 0xRRGGBB。
  final int color;
}

final class BiliException implements Exception {
  const BiliException(this.message);

  final String message;

  @override
  String toString() => message;
}

String _unescape(String s) => s
    .replaceAll('&lt;', '<')
    .replaceAll('&gt;', '>')
    .replaceAll('&quot;', '"')
    .replaceAll('&apos;', "'")
    .replaceAll('&#39;', "'")
    .replaceAll('&amp;', '&');

void _noop(String message) {}
