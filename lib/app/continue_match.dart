/// 「继续播放 玫瑰战争」要在继续观看那一行里找到对应的那一条。
///
/// 库里的名字往往带副标题、季号、中点或全角标点（「玫瑰战争 第二季」、
/// 「庆余年·第一季」），语音转写又常把空格和标点吃掉或改掉，所以比对前
/// 先做一次归一化，再用「互相包含」判命中——比首字匹配稳，也比模糊算法好预测。
library;

const _titleJunk = {
  ' ', '\t', '·', '：', ':', '—', '-', '_', '.', ',', '，', '。', '、', '!', '！',
  '?', '？', '(', ')', '（', '）', '[', ']', '【', '】', '「', '」', '《', '》',
  '"', "'", '“', '”', '’', '‘',
};

/// 小写 + 去空白与标点。中文本身没有大小写，这一步只为了英文与标点。
String normTitle(String raw) {
  final b = StringBuffer();
  for (final r in raw.toLowerCase().runes) {
    final ch = String.fromCharCode(r);
    if (!_titleJunk.contains(ch)) b.write(ch);
  }
  return b.toString();
}

/// 在 [names]（每一项是一条可用的片名，如剧名 + 集名）里找 [q]。
///
/// 返回 1-based 名次，找不到返回 null。先整体扫一遍再退到包含关系，所以
/// 完全同名的条目一定赢过「碰巧包含」的条目。
int? matchContinue(List<List<String>> names, String q) {
  final needle = normTitle(q);
  if (needle.isEmpty) return null;

  final haystacks = [
    for (final group in names) [for (final n in group) normTitle(n)],
  ];

  for (var i = 0; i < haystacks.length; i++) {
    if (haystacks[i].any((h) => h.isNotEmpty && h == needle)) return i + 1;
  }
  for (var i = 0; i < haystacks.length; i++) {
    for (final hay in haystacks[i]) {
      if (hay.isEmpty) continue;
      if (hay.contains(needle) || (hay.length >= 2 && needle.contains(hay))) return i + 1;
    }
  }
  return null;
}
