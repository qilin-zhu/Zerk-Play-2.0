/// 把一句中文语音文本拆成 hub 下发的那套 `{action, arg}`。
///
/// 真实链路里语义解析在小爱那一端，客户端只收到 action / arg（见
/// [HubControl]）。诊断页的「模拟语音搜索」没有小爱可依赖，就用这里的
/// 规则把打字变成同样的指令，走完全相同的执行路径——所以这里只需要
/// 认遥控场景的短句，不做通用自然语言理解。
class VoiceIntent {
  const VoiceIntent(this.action, [this.arg = '']);

  final String action;
  final String arg;

  @override
  String toString() => arg.isEmpty ? action : '$action $arg';
}

const _digits = {
  '零': 0,
  '〇': 0,
  '一': 1,
  '二': 2,
  '两': 2,
  '三': 3,
  '四': 4,
  '五': 5,
  '六': 6,
  '七': 7,
  '八': 8,
  '九': 9,
};

/// 去掉空格、全角数字与语气助词，语音转写里这些最常见。
String _clean(String raw) {
  final buffer = StringBuffer();
  for (final rune in raw.runes) {
    if (rune >= 0xFF10 && rune <= 0xFF19) {
      buffer.writeCharCode(rune - 0xFF10 + 0x30);  // ０-９ → 0-9
      continue;
    }
    const drop = ' \t\r\n，。、！？,.!?「」“”\'"';
    if (drop.contains(String.fromCharCode(rune))) continue;
    buffer.writeCharCode(rune);
  }
  var text = buffer.toString();
  for (final tail in const ['吧', '啊', '呢', '呀', '嘛', '哦', '了']) {
    if (text.endsWith(tail)) text = text.substring(0, text.length - 1);
  }
  return text;
}

/// 「三」「十二」「二十三」「3」→ 整数；认不出返回 null。
int? numberFrom(String raw) {
  final text = raw.trim();
  if (text.isEmpty) return null;
  final ascii = int.tryParse(text);
  if (ascii != null) return ascii;
  if (text == '十') return 10;
  final ten = text.indexOf('十');
  if (ten >= 0) {
    final head = ten == 0 ? 1 : _digits[text.substring(0, ten)];
    final tail = ten == text.length - 1 ? 0 : _digits[text.substring(ten + 1)];
    if (head == null || tail == null) return null;
    return head * 10 + tail;
  }
  if (text.length == 1) return _digits[text];
  var value = 0;
  for (final ch in text.split('')) {
    final digit = _digits[ch];
    if (digit == null) return null;
    value = value * 10 + digit;
  }
  return value;
}

final _ordinal = RegExp(r'第\s*([0-9零〇一二两三四五六七八九十]+)\s*(?:个|集|条|部|号|项)?');

/// 任意写法里的序号：`#3`、`3`、`第三个`、`第 3 集`。
///
/// hub 下发的 arg 可能已经是 `3`，也可能是原始转写「第三个」；两种都认，
/// 这样真实语音和诊断页模拟共用同一条播放路径。
int? indexFrom(String raw) {
  final text = raw.trim();
  if (text.isEmpty) return null;
  if (text.startsWith('#')) return int.tryParse(text.substring(1));
  final direct = int.tryParse(text);
  if (direct != null) return direct;
  final match = _ordinal.firstMatch(text);
  if (match == null) return null;
  return numberFrom(match.group(1) ?? '');
}

final _seconds = RegExp(r'([0-9零〇一二两三四五六七八九十]+)\s*秒');

int _secondsIn(String text, int fallback) {
  final match = _seconds.firstMatch(text);
  if (match == null) return fallback;
  return numberFrom(match.group(1) ?? '') ?? fallback;
}

/// 认不出的句子按「搜这个片名」处理：语音场景里用户说的大多就是片名。
VoiceIntent? parseVoiceIntent(String raw) {
  final text = _clean(raw);
  if (text.isEmpty) return null;

  bool has(List<String> words) => words.any(text.contains);

  if (has(const ['在放什么', '播放状态', '放的是什么', '什么情况'])) {
    return const VoiceIntent('status');
  }
  // 「播放音乐」= 飞牛音乐漫游（hub 的 parseVoice 先认，这里保持一致，诊断页
  // 「模拟语音」打字也要落到同一个 action）。
  if (_isMusicRoam(text)) return const VoiceIntent('music');
  if (has(const ['停止播放', '退出播放', '关掉播放', '别放了'])) {
    return const VoiceIntent('stop');
  }
  if (has(const ['暂停'])) return const VoiceIntent('pause');

  // 「继续播放 玫瑰战争」「接着放第三个」：带内容时是从**继续观看**列表里挑一条，
  // 光说「继续播放」才是恢复当前这一条。这两种语义在中文里是同一句话，只能
  // 靠「后面有没有内容」区分，所以必须排在下面的 resume 之前。
  for (final lead in const ['继续播放', '接着播放', '继续看', '接着看', '接着放', '恢复播放']) {
    if (!text.startsWith(lead)) continue;
    final rest = text.substring(lead.length);
    if (rest.isEmpty) break;
    // 只有整句就是序号时才当编号：「继续播放第三季」里的「第三季」是片名。
    final ordinalOnly = RegExp(r'^第\s*([0-9零〇一二两三四五六七八九十]+)\s*(?:个|集|条|部|号|项)?$').firstMatch(rest);
    if (ordinalOnly != null) {
      final index = numberFrom(ordinalOnly.group(1) ?? '');
      if (index != null) return VoiceIntent('continue', '#$index');
    }
    final plain = RegExp(r'^#?(\d{1,3})$').firstMatch(rest);
    if (plain != null) return VoiceIntent('continue', '#${plain.group(1)}');
    final name = rest.replaceFirst(RegExp(r'^(播放|放一下|放|看|打开|选择|选)'), '');
    if (name.isNotEmpty) return VoiceIntent('continue', name);
    break;
  }

  if (has(const ['继续播放', '继续', '接着放', '接着看', '继续看', '恢复播放', '恢复'])) {
    return const VoiceIntent('resume');
  }
  if (has(const ['下一集', '下一个', '下一首', '下一个视频'])) {
    return const VoiceIntent('next');
  }
  if (has(const ['上一集', '上一个', '上一首', '上一个视频'])) {
    return const VoiceIntent('prev');
  }
  if (has(const ['快进', '前进', '往后跳'])) {
    return VoiceIntent('forward', '${_secondsIn(text, 30)}');
  }
  if (has(const ['快退', '后退', '往回跳', '倒退'])) {
    return VoiceIntent('back', '${_secondsIn(text, 10)}');
  }
  if (has(const ['音量'])) {
    final match = RegExp(r'([0-9零〇一二两三四五六七八九十]+)').firstMatch(text);
    return VoiceIntent('volume', match == null ? '50' : '${numberFrom(match.group(1) ?? '')}');
  }
  if (has(const ['大一点', '大点声', '声音大', '太小声', '听不清'])) {
    return const VoiceIntent('volume', '+10');
  }
  if (has(const ['小一点', '小点声', '声音小', '太大声', '太吵'])) {
    return const VoiceIntent('volume', '-10');
  }

  // 「播放第三个」优先于按片名搜索：结果列表里的编号比片名更短更好说。
  // 只有「第 N 个」是整句剩下的全部内容时才当序号——「播放宝可梦第三季」
  // 里的「第三季」是片名的一部分，不能拿去点第三条结果。
  final ordinal = _ordinal.firstMatch(text);
  if (ordinal != null) {
    final rest = text
        .replaceRange(ordinal.start, ordinal.end, '')
        .replaceFirst(RegExp(r'^(播放|放一下|放|看|打开|选择|选)'), '');
    if (rest.isEmpty) {
      final index = numberFrom(ordinal.group(1) ?? '');
      if (index != null) return VoiceIntent('play', '#$index');
    }
  }

  final query = text
      .replaceFirst(RegExp(r'^(帮我|给我|我要|我想|麻烦)?'), '')
      .replaceFirst(RegExp(r'^(搜索|搜一下|搜|查找|查一下|查|找一下|找|播放|放一下|放|看|打开)'), '')
      .trim();
  if (query.isEmpty) {
    // 「播放」/「搜索」单独一句：没有关键词，交给上层当无效指令。
    return null;
  }
  return VoiceIntent('search', query);
}

/// 「播放音乐」这类泛听口令：意思是放点歌（飞牛音乐漫游），不是搜一部片。
/// 说的是放歌而不是具体歌名/片子：「播放音乐之声」是片名，不能吞；
/// 「放首歌」「来点音乐」「放点音乐听」都算。
bool _isMusicRoam(String text) {
  const exact = ['播放音乐', '放音乐', '听音乐', '来点音乐', '放点音乐', '放首歌', '来首歌', '听歌'];
  for (final w in exact) {
    if (text == w) return true;
  }
  // 「放首歌听听」「来点音乐吧」：带了语气助词/重复动词，仍是不带歌名的泛听。
  if (text.startsWith('播放音乐') || text.startsWith('放首') || text.startsWith('来点音乐') ||
      text.startsWith('来首') || text.startsWith('放点音乐')) {
    final rest = text.substring(text.startsWith('播放音乐') ? 4 : 2);
    if (RegExp(r'^[个点首些声下歌曲吧啊呢呀嘛哦了听听放放]*$').hasMatch(rest)) return true;
  }
  return false;
}
