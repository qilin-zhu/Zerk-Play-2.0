import 'package:flutter_test/flutter_test.dart';
import 'package:zerk_play/app/continue_match.dart';

void main() {
  group('normTitle', () {
    test('去空格、标点，英文转小写', () {
      expect(normTitle('玫瑰战争 第二季'), '玫瑰战争第二季');
      expect(normTitle('庆余年·第一季'), '庆余年第一季');
      expect(normTitle('The Office (US)'), 'theofficeus');
      expect(normTitle('   '), '');
    });
  });

  group('matchContinue', () {
    final names = [
      ['玫瑰战争 第二季', '第1集'],
      ['庆余年', '第5集'],
      ['The Office', 'S02E01'],
    ];

    test('整名相同优先', () {
      expect(matchContinue(names, '庆余年'), 2);
    });

    test('口语短名命中带副标题的库名', () {
      expect(matchContinue(names, '玫瑰战争'), 1);
      expect(matchContinue(names, '玫瑰战争 第二季'), 1);
    });

    test('空格与标点不影响', () {
      expect(matchContinue(names, '庆余年'), 2);
      expect(matchContinue(names, ' 庆 余 年 '), 2);
      expect(matchContinue(names, 'the office'), 3);
    });

    test('句中带季号也能落到那一行', () {
      expect(matchContinue(names, '玫瑰战争第二季'), 1);
    });

    test('找不到返回 null', () {
      expect(matchContinue(names, '甄嬛传'), isNull);
      expect(matchContinue(names, ''), isNull);
      expect(matchContinue(const [], '庆余年'), isNull);
    });

    test('单字的库名不当成万能匹配', () {
      // 「庆」只有 1 个字，不能因为出现在别的句子里就命中。
      expect(matchContinue(const [['庆']], '庆余年'), isNull);
      expect(matchContinue(const [['庆']], '庆'), 1);
    });
  });
}
