import 'package:flutter/foundation.dart';

import '../core/emby/emby_client.dart';
import '../core/emby/emby_session.dart';
import '../core/emby/models/emby_item.dart';
import '../core/emby/server_kind.dart';
import '../core/fnos/fnos_client.dart';
import '../core/fnos/fnos_item.dart';
import '../core/fnos/fnos_title_index.dart';
import '../core/log/app_log.dart';
import '../data/catalog_api.dart';
import 'saved_servers.dart';

/// 跨服务搜索的一条命中。只保留列表要显示的三样：片名、是不是剧、年份。
///
/// 不返回 `EmbyItem` 是因为飞牛影视根本走不通 Emby 的条目接口（见
/// [ServerProbe._searchFnos]），两边的模型对不上；预览也用不着更多字段。
@immutable
final class ProbeHit {
  const ProbeHit({required this.name, required this.isSeries, this.year});

  final String name;
  final bool isSeries;
  final int? year;
}

/// 对「已经登录过、但现在没打开」的服务做一次只读搜索。
///
/// 为什么不直接 `AppServices.signIn`：切服务会把整个 Shell 按新 key 重建，
/// 用户正停在「设置 → 诊断 → 模拟语音搜索」里，切一下就被弹回首页；而且
/// 那会改写「当前登录的是哪台服务器」这件事——用户在这里只是想看看另一台
/// 服务里有什么。所以这里另开一条短连接，拿 [SavedServer] 里的密码重新换
/// 一个 token，查完就放着（同一台服务复用），全局会话一个字节都不动。
///
/// 代价是这些结果只用于预览：海报要走目标服务的 token（显示不出来），播
/// 放也要用目标服务的会话（点了会失败）。界面据此只列文字，并提示先切服务。
final class ServerProbe {
  ServerProbe._();

  static final ServerProbe instance = ServerProbe._();

  /// serverKey -> 换过 token 的客户端，避免每次搜索都重新登录。
  final Map<String, _ProbeSession> _sessions = {};

  /// 换过账号 / 改了密码之后调用，免得拿着旧密码的会话一直失败。
  void forget(SavedServer server) => _sessions.remove(server.serverKey);

  /// 在 [server] 上按片名搜索，返回电影在前、剧集在后的有序列表——顺序和
  /// 语音界面的编号一致。
  Future<List<ProbeHit>> search(
    SavedServer server,
    String term, {
    required EmbySession like,
    int limit = 40,
  }) async {
    final q = term.trim();
    if (q.isEmpty) return const [];
    try {
      return await _run(server, like, q, limit);
    } catch (e) {
      // Token 可能过期（服务重启、改了密码）：丢掉会话重来一次。还失败就
      // 交给界面去说「查不到」，别在这里静默吞掉。
      _sessions.remove(server.serverKey);
      AppLog.write('[probe] ${server.name} search retry after: $e');
      return _run(server, like, q, limit);
    }
  }

  Future<List<ProbeHit>> _run(SavedServer server, EmbySession like, String q, int limit) async {
    if (server.kind == ServerKind.fnos) return _searchFnos(server, q, limit);

    late final _ProbeSession session;
    final cached = _sessions[server.serverKey];
    if (cached?.client != null) {
      session = cached!;
    } else {
      session = await _open(server, like);
      _sessions[server.serverKey] = session;
    }
    final client = session.client!;
    final json = await client.getJson(
      '/Users/${Uri.encodeComponent(session.userId)}/Items',
      queryParameters: {
        'IncludeItemTypes': 'Movie,Series',
        'Recursive': 'true',
        'SortBy': 'SortName',
        'SortOrder': 'Ascending',
        'StartIndex': '0',
        'Limit': '$limit',
        'SearchTerm': q,
        'Fields': CatalogApi.cardFields,
        'EnableTotalRecordCount': 'true',
      },
    );
    final items = <EmbyItem>[
      for (final raw in (json['Items'] as List? ?? const []))
        if (raw is Map) EmbyItem.fromJson(raw.cast<String, dynamic>()),
    ];
    AppLog.write('[probe] ${server.name} "$q" -> ${items.length} hits');
    return _ordered([
      for (final i in items)
        ProbeHit(name: i.name, isSeries: i.isSeries, year: i.productionYear),
    ]);
  }

  /// 飞牛影视没有可用的 Emby 条目接口（`/Users/…/Items` 直接 404），它的
  /// 服务端搜索连中文都搜不出来——正式页用的是 [FnosTitleIndex] 的本地匹配。
  /// 这里走同一条路：索引按服务 base 缓存，当前会话就是这台服务时直接复用。
  Future<List<ProbeHit>> _searchFnos(SavedServer server, String q, int limit) async {
    final fnos = _sessions[server.serverKey]?.fnos ?? await _openFnos(server);
    final index = FnosTitleIndex.of(fnos);
    var hits = index.find(q, limit: limit);
    // 第一次问这台服务时索引还在抓：等它翻几页再匹配一次，别让用户点了执行
    // 却拿到一个空列表。
    if (hits.isEmpty && !index.complete) {
      final deadline = DateTime.now().add(const Duration(seconds: 12));
      while (hits.isEmpty && !index.complete && DateTime.now().isBefore(deadline)) {
        final revision = index.revision.value;
        await Future<void>.delayed(const Duration(milliseconds: 400));
        if (index.revision.value != revision) hits = index.find(q, limit: limit);
      }
    }
    AppLog.write('[probe] ${server.name} "$q" -> ${hits.length} hits '
        '(${index.complete ? 'index ready' : 'index ${index.length} entries'})');
    return _ordered([for (final i in hits) _fromFnos(i)]);
  }

  static ProbeHit _fromFnos(FnOsItem item) {
    final year = int.tryParse((item.releaseDate ?? '').split('-').first);
    return ProbeHit(name: item.displayTitle, isSeries: item.kind != 'movie', year: year);
  }

  /// 电影在前、剧集在后，各自按名称排序：和语音结果页的编号顺序一致。
  static List<ProbeHit> _ordered(List<ProbeHit> hits) {
    final movies = [for (final h in hits) if (!h.isSeries) h]
      ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    final shows = [for (final h in hits) if (h.isSeries) h]
      ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    return [...movies, ...shows];
  }

  Future<_ProbeSession> _open(SavedServer server, EmbySession like) async {
    final client = EmbyClient(
      serverUrl: Uri.parse(server.url),
      kind: server.kind,
      clientName: like.clientName,
      deviceName: like.deviceName,
      deviceId: like.deviceId,
      appVersion: like.appVersion,
    );
    final auth = await client.postJson(
      '/Users/AuthenticateByName',
      body: {'Username': server.username, 'Pw': server.password},
    );
    final token = (auth['AccessToken'] as String?) ?? '';
    final user = auth['User'];
    final userId = user is Map ? (user['Id'] as String?) ?? '' : '';
    if (token.isEmpty || userId.isEmpty) {
      throw StateError('${server.name} 登录没有返回 token');
    }
    client.setAccessToken(token);
    debugPrint('[probe] ${server.name}: signed in for a one-off search');
    return _ProbeSession(client: client, userId: userId);
  }

  Future<FnosClient> _openFnos(SavedServer server) async {
    final fnos = FnosClient(baseUrl: server.url);
    await fnos.login(server.username, server.password);
    _sessions[server.serverKey] = _ProbeSession(fnos: fnos);
    debugPrint('[probe] ${server.name}: signed in for a one-off search');
    return fnos;
  }
}

final class _ProbeSession {
  _ProbeSession({this.client, this.userId = '', this.fnos});

  final EmbyClient? client;
  final String userId;
  final FnosClient? fnos;
}
