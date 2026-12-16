import 'package:flutter_test/flutter_test.dart';
import 'package:zerk_play/app/voice_intent.dart';

void main() {
  group('numberFrom', () {
    test('中文数字', () {
      expect(numberFrom('一'), 1);
      expect(numberFrom('两'), 2);
      expect(numberFrom('十'), 10);
      expect(numberFrom('十二'), 12);
      expect(numberFrom('二十'), 20);
      expect(numberFrom('二十三'), 23);
      expect(numberFrom('3'), 3);
      expect(numberFrom('十五'), 15);
    });

    test('认不出的返回 null', () {
      expect(numberFrom('宝可梦'), isNull);
      expect(numberFrom(''), isNull);
    });
  });

  group('indexFrom', () {
    test('三种写法都认', () {
      expect(indexFrom('#3'), 3);
      expect(indexFrom('3'), 3);
      expect(indexFrom('第三个'), 3);
      expect(indexFrom('第 5 集'), 5);
      expect(indexFrom('第十二个'), 12);
    });

    test('片名不当序号', () {
      expect(indexFrom('宝可梦'), isNull);
      expect(indexFrom('搜索 3 体'), isNull);
    });
  });

  group('parseVoiceIntent', () {
    test('播放控制', () {
      expect(parseVoiceIntent('暂停')?.action, 'pause');
      expect(parseVoiceIntent('暂停一下')?.action, 'pause');
      expect(parseVoiceIntent('继续播放')?.action, 'resume');
      expect(parseVoiceIntent('停止播放')?.action, 'stop');
      expect(parseVoiceIntent('下一集')?.action, 'next');
      expect(parseVoiceIntent('上一集')?.action, 'prev');
      expect(parseVoiceIntent('在放什么')?.action, 'status');
    });

    test('按序号播放', () {
      expect(parseVoiceIntent('播放第三个')?.action, 'play');
      expect(parseVoiceIntent('播放第三个')?.arg, '#3');
      expect(parseVoiceIntent('播放第3个')?.arg, '#3');
      expect(parseVoiceIntent('第三个')?.arg, '#3');
    });

    test('带片名的句子不当序号', () {
      // 「第三季」是片名的一部分，不能拿去点第三条结果。
      expect(parseVoiceIntent('播放宝可梦第三季')?.action, 'search');
      expect(parseVoiceIntent('播放宝可梦第三季')?.arg, '宝可梦第三季');
    });

    test('继续播放：带内容是从继续观看列表里挑，不带才恢复当前播放', () {
      expect(parseVoiceIntent('继续播放')?.action, 'resume');
      expect(parseVoiceIntent('继续')?.action, 'resume');
      expect(parseVoiceIntent('接着放')?.action, 'resume');

      expect(parseVoiceIntent('继续播放 玫瑰战争')?.action, 'continue');
      expect(parseVoiceIntent('继续播放 玫瑰战争')?.arg, '玫瑰战争');
      expect(parseVoiceIntent('接着看甄嬛传')?.action, 'continue');
      expect(parseVoiceIntent('接着看甄嬛传')?.arg, '甄嬛传');

      expect(parseVoiceIntent('继续播放第三个')?.action, 'continue');
      expect(parseVoiceIntent('继续播放第三个')?.arg, '#3');
      expect(parseVoiceIntent('继续播放 第 5 集')?.arg, '#5');
      expect(parseVoiceIntent('继续播放2')?.arg, '#2');

      // 「第三季」是片名，不是第 3 个。
      expect(parseVoiceIntent('继续播放玫瑰战争第三季')?.arg, '玫瑰战争第三季');
    });

    test('搜索与片名', () {
      expect(parseVoiceIntent('搜索 宝可梦')?.action, 'search');
      expect(parseVoiceIntent('搜索 宝可梦')?.arg, '宝可梦');
      expect(parseVoiceIntent('帮我找一下 甄嬛传')?.arg, '甄嬛传');
      // 认不出的句子按片名搜，语音里最常见的就是直接说片名。
      expect(parseVoiceIntent('庆余年')?.action, 'search');
      expect(parseVoiceIntent('庆余年')?.arg, '庆余年');
    });

    test('跳转与音量', () {
      expect(parseVoiceIntent('快进30秒')?.action, 'forward');
      expect(parseVoiceIntent('快进30秒')?.arg, '30');
      expect(parseVoiceIntent('快进')?.arg, '30');
      expect(parseVoiceIntent('快退15秒')?.arg, '15');
      expect(parseVoiceIntent('音量20')?.action, 'volume');
      expect(parseVoiceIntent('音量20')?.arg, '20');
      expect(parseVoiceIntent('大点声')?.arg, '+10');
      expect(parseVoiceIntent('声音小一点')?.arg, '-10');
    });

    test('播放音乐 → 飞牛音乐漫游', () {
      expect(parseVoiceIntent('播放音乐')?.action, 'music');
      expect(parseVoiceIntent('放首歌')?.action, 'music');
      expect(parseVoiceIntent('来点音乐吧')?.action, 'music');
      // 带片名的不算泛听，照旧去搜。
      expect(parseVoiceIntent('播放音乐之声')?.action, 'search');
    });

    test('空句与纯动词不产生指令', () {
      expect(parseVoiceIntent(''), isNull);
      expect(parseVoiceIntent('   '), isNull);
      expect(parseVoiceIntent('播放'), isNull);
    });
  });
}
