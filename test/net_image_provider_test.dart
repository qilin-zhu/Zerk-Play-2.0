import 'package:flutter_test/flutter_test.dart';
import 'package:zerk_play/ui/widgets/net_image.dart';

void main() {
  // 回归：播放页每秒因进度 tick 重建，coverHeaders() 每次造新 Map；provider
  // 若按 Map 实例比较相等，图像缓存每次都未命中 → 背景图重新拉取淡入 = 闪烁。
  group('NetImageProvider 相等性', () {
    final url = Uri.parse('http://nas:5666/music/api/v1/static/cover?coverId=al_x&size=600');
    Map<String, String> headers() => {'User-Agent': 'ua', 'Cookie': 'music-token=t'};

    test('headers 内容相同（不同实例）→ 相等', () {
      final a = NetImageProvider(url, headers: headers());
      final b = NetImageProvider(url, headers: headers());
      expect(a, b);
      expect(a.hashCode, b.hashCode);
    });

    test('headers 内容不同 → 不等', () {
      final a = NetImageProvider(url, headers: {'Cookie': 'music-token=t'});
      final b = NetImageProvider(url, headers: {'Cookie': 'music-token=other'});
      expect(a, isNot(b));
    });

    test('headers 一个有一个没有 → 不等', () {
      expect(NetImageProvider(url, headers: headers()), isNot(NetImageProvider(url)));
    });

    test('attempt 参与 identity（重试要换 key）', () {
      expect(NetImageProvider(url, headers: headers()), isNot(NetImageProvider(url, headers: headers(), attempt: 1)));
    });
  });
}
