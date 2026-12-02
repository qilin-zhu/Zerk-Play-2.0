import 'package:flutter/foundation.dart';

import '../core/emby/models/emby_item.dart';
import '../core/log/app_log.dart';
import '../data/catalog_api.dart';

/// 一条命中的资源，带着它在列表里的编号。
///
/// 编号跨电影 / 剧集连续，和界面上左上角那个数字完全一致：用户说
/// 「播放第三个」时按编号取，不需要自己判断第三个属于哪一类。
@immutable
class VoiceHit {
  const VoiceHit({required this.index, required this.item});

  final int index;
  final EmbyItem item;
}

/// 一次语音搜索的结果。界面订阅它，hub 指令读它。
///
/// 放在这里而不是页面 state 里：语音指令的执行发生在导航之外，先有结果
/// 再决定打不打开界面；页面被关掉之后用户紧接着说「播放第五个」，也得
/// 还能找到那份列表。
class VoiceSearchSession extends ChangeNotifier {
  VoiceSearchSession._();

  static final VoiceSearchSession instance = VoiceSearchSession._();

  String query = '';
  List<VoiceHit> hits = const [];
  bool searching = false;
  String? error;

  List<VoiceHit> get movies => [for (final h in hits) if (!h.item.isSeries) h];
  List<VoiceHit> get shows => [for (final h in hits) if (h.item.isSeries) h];

  VoiceHit? byIndex(int index) {
    if (index < 1 || index > hits.length) return null;
    return hits[index - 1];
  }

  /// 搜索片名并把结果重新编号。返回是否真的有结果。
  Future<bool> run(CatalogApi catalog, String raw) async {
    final q = raw.trim();
    if (q.isEmpty) return false;
    query = q;
    searching = true;
    error = null;
    notifyListeners();
    try {
      final page = await catalog
          .query(types: const ['Movie', 'Series'], searchTerm: q, limit: 40, sortBy: 'SortName')
          .timeout(const Duration(seconds: 30));
      // 电影在前、剧集在后，两段各自按名称排序——和界面上「电影」「剧集」
      // 两个分区的阅读顺序一致，编号才能对得上。
      final movies = [for (final i in page.items) if (!i.isSeries) i]
        ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
      final shows = [for (final i in page.items) if (i.isSeries) i]
        ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
      final ordered = [...movies, ...shows];
      hits = [
        for (var i = 0; i < ordered.length; i++) VoiceHit(index: i + 1, item: ordered[i]),
      ];
      AppLog.write('[voice] "$q" -> ${hits.length} hits '
          '(${movies.length} movies, ${shows.length} shows)');
    } catch (e) {
      error = '$e';
      hits = const [];
      AppLog.write('[voice] search "$q" failed: $e');
    } finally {
      searching = false;
      notifyListeners();
    }
    return hits.isNotEmpty;
  }

  void clear() {
    query = '';
    hits = const [];
    error = null;
    notifyListeners();
  }
}
