/// DIDL-Lite 元数据解析：投屏音频只有这里的标题/歌手/专辑/时长可用来匹配歌词。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:zerk_play/services/dlna/didl.dart';

void main() {
  group('parseDidlMeta', () {
    test('完整的音频 DIDL：标题、多个歌手、专辑、时长、音频类型全解析', () {
      const xml = '''<DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/">
<item id="1" parentID="0" restricted="1">
<dc:title>晴天 &amp; 七里香</dc:title>
<upnp:artist>周杰伦</upnp:artist>
<upnp:artist>费玉清</upnp:artist>
<upnp:album>叶惠美</upnp:album>
<upnp:class>object.item.audioItem.musicTrack</upnp:class>
<res protocolInfo="http-get:*:audio/mpeg:*" duration="0:04:29.000">http://x/a.mp3</res>
</item>
</DIDL-Lite>''';
      final m = parseDidlMeta(xml);
      expect(m.title, '晴天 & 七里香');
      expect(m.artist, '周杰伦 / 费玉清');
      expect(m.album, '叶惠美');
      expect(m.duration, const Duration(minutes: 4, seconds: 29));
      expect(m.isAudio, isTrue);
      expect(m.isEmpty, isFalse);
    });

    test('没有 upnp:artist 时退回 dc:creator；只有 protocolInfo 音频也能识别', () {
      const xml = '<DIDL-Lite><item><dc:title>夜曲</dc:title>'
          '<dc:creator>周杰伦</dc:creator><upnp:album>十一月的萧邦</upnp:album>'
          '<res protocolInfo="http-get:*:audio/flac:*">http://x/a.flac</res>'
          '</item></DIDL-Lite>';
      final m = parseDidlMeta(xml);
      expect(m.title, '夜曲');
      expect(m.artist, '周杰伦');
      expect(m.album, '十一月的萧邦');
      expect(m.duration, isNull);
      expect(m.isAudio, isTrue);
    });

    test('视频 DIDL 不算音频；空/没有元数据返回空壳', () {
      final v = parseDidlMeta(
        '<DIDL-Lite><item><dc:title>测试片</dc:title>'
        '<upnp:class>object.item.videoItem</upnp:class>'
        '<res protocolInfo="http-get:*:video/mp4:*" duration="0:42:00.000">http://x/v.mp4</res>'
        '</item></DIDL-Lite>',
      );
      expect(v.title, '测试片');
      expect(v.artist, isNull);
      expect(v.isAudio, isFalse);
      expect(v.duration, const Duration(minutes: 42));

      for (final raw in <String?>[null, '', '   ', '<DIDL-Lite></DIDL-Lite>']) {
        final m = parseDidlMeta(raw);
        expect(m.isEmpty, isTrue);
        expect(m.isAudio, isFalse);
      }
    });

    test('时长写 0 或解析不了时不当作有效时长', () {
      final zero = parseDidlMeta(
        '<DIDL-Lite><item><dc:title>x</dc:title><res duration="0:00:00.000">a</res></item></DIDL-Lite>',
      );
      expect(zero.duration, isNull);
      final bad = parseDidlMeta(
        '<DIDL-Lite><item><dc:title>x</dc:title><res duration="abc">a</res></item></DIDL-Lite>',
      );
      expect(bad.duration, isNull);
    });
  });

  group('isAudioUri', () {
    test('常见音频扩展名（不区分大小写）', () {
      for (final name in ['a.mp3', 'a.FLAC', 'b/c.m4a', 'x.wav', 'y.ogg', 'z.opus']) {
        expect(isAudioUri(Uri.parse('http://192.168.1.9/$name')), isTrue, reason: name);
      }
    });

    test('视频、无扩展名、点结尾都算非音频', () {
      for (final name in ['v.mp4', 'v.mkv', 'stream', 'x.', '']) {
        expect(isAudioUri(Uri.parse('http://192.168.1.9/$name')), isFalse, reason: name);
      }
      expect(isAudioUri(Uri.parse('http://192.168.1.9/stream?id=a.mp3')), isFalse);
    });
  });
}
