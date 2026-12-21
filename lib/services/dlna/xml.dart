/// 手写的极简 XML 工具。
///
/// DLNA 这边只有三件事要干：从 SOAP 请求体里挖一个字段、拼一份 SOAP 响应、
/// 把用户数据（标题、URL）塞回去。为此引入一个完整的 XML 解析器不值——
/// 控制点的请求体结构固定、标签名固定，正则足够，也不用担心 XXE。
library;

/// XML 文本转义。属性值和文本节点共用一套（这五个字符在两边都合法）。
String xmlEscape(String s) => s
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('"', '&quot;')
    .replaceAll("'", '&apos;');

/// 把 `&amp;` 这些还原回来，并去掉 CDATA 包装。
String xmlUnescape(String s) {
  var t = s;
  final cdata = RegExp(r'^\s*<!\[CDATA\[([\s\S]*)\]\]>\s*$').firstMatch(t);
  if (cdata != null) return cdata.group(1)!;
  // `&amp;lt;` 这类双重转义不该被还原两次，所以一次性替换。
  const named = {'lt': '<', 'gt': '>', 'amp': '&', 'quot': '"', 'apos': "'"};
  t = t.replaceAllMapped(RegExp(r'&(#x?[0-9a-fA-F]+|[a-zA-Z]+);'), (m) {
    final body = m.group(1)!;
    if (body.startsWith('#')) {
      final code = body.startsWith('#x') || body.startsWith('#X')
          ? int.tryParse(body.substring(2), radix: 16)
          : int.tryParse(body.substring(1));
      if (code != null && code > 0 && code < 0x110000) return String.fromCharCode(code);
      return m.group(0)!;
    }
    return named[body.toLowerCase()] ?? m.group(0)!;
  });
  return t;
}

/// 取 `<tag>…</tag>` 里的文本。找不到返回 null。
///
/// 只匹配第一个：UPnP 的请求体里同名字段不会重复出现，而 DIDL-Lite 里
/// 我们只关心最外层那个 `<dc:title>`。
String? xmlText(String xml, String tag) {
  final re = RegExp('<$tag(?:\\s[^>]*)?>([\\s\\S]*?)</$tag>', caseSensitive: false);
  final m = re.firstMatch(xml);
  if (m == null) return null;
  return xmlUnescape(m.group(1)!);
}

/// 取所有 `<tag>…</tag>` 里的文本（按出现顺序，去首尾空白）。
///
/// 歌手的 `<upnp:artist>` 可能出现多个，[xmlText] 只取第一个不够用。
List<String> xmlTexts(String xml, String tag) {
  final re = RegExp('<$tag(?:\\s[^>]*)?>([\\s\\S]*?)</$tag>', caseSensitive: false);
  return [for (final m in re.allMatches(xml)) xmlUnescape(m.group(1)!).trim()];
}

/// 直接从 XML 里挖 `dc:title`（控制点给的 DIDL-Lite 元数据）。
String? didlTitle(String? metadata) {
  if (metadata == null || metadata.isEmpty) return null;
  final t = xmlText(metadata, 'dc:title') ?? xmlText(metadata, 'title');
  final trimmed = t?.trim();
  return trimmed == null || trimmed.isEmpty ? null : trimmed;
}

/// `hh:mm:ss`（UPnP 的 REL_TIME 格式）。
String hms(Duration d) {
  final total = d.inSeconds < 0 ? 0 : d.inSeconds;
  final h = (total ~/ 3600).toString().padLeft(2, '0');
  final m = ((total % 3600) ~/ 60).toString().padLeft(2, '0');
  final s = (total % 60).toString().padLeft(2, '0');
  return '$h:$m:$s';
}

/// 解析 `hh:mm:ss[.fff]`。解析不了返回 null（控制点给「NOT_IMPLEMENTED」是常态）。
Duration? parseHms(String? s) {
  if (s == null) return null;
  final t = s.trim();
  final m = RegExp(r'^(\d+):(\d{1,2}):(\d{1,2})(?:\.(\d+))?$').firstMatch(t);
  if (m == null) return null;
  return Duration(
    hours: int.parse(m.group(1)!),
    minutes: int.parse(m.group(2)!),
    seconds: int.parse(m.group(3)!),
    milliseconds: m.group(4) == null ? 0 : int.parse(m.group(4)!.padRight(3, '0').substring(0, 3)),
  );
}

/// XML 声明 + SOAP 信封头。`body` 是要塞进 `<s:Body>` 的那一段。
String soapEnvelope(String body) =>
    "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n"
    '<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"'
    ' s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">'
    '<s:Body>$body</s:Body></s:Envelope>';

/// 带出参的响应体。`service` 是完整服务类型，出参顺序按 SCPD 定义。
String soapResponse(String service, String action, Map<String, String> out) {
  final args = StringBuffer();
  for (final e in out.entries) {
    args.write('<${e.key}>${xmlEscape(e.value)}</${e.key}>');
  }
  return soapEnvelope('<u:${action}Response xmlns:u="$service">$args</u:${action}Response>');
}

/// SOAP Fault：UPnP 的错误必须走这条路，控制点靠 errorCode 判断发生了什么。
String soapFault(int code, String description) => soapEnvelope(
      '<s:Fault><faultcode>s:Client</faultcode><faultstring>UPnPError</faultstring>'
      '<detail><UPnPError xmlns="urn:schemas-upnp-org:control-1-0">'
      '<errorCode>$code</errorCode><errorDescription>${xmlEscape(description)}</errorDescription>'
      '</UPnPError></detail></s:Fault>',
    );

/// 常用 UPnP 错误码（只列这里真的会用到的）。
abstract final class UpnpError {
  static const invalidAction = 401;
  static const invalidArgs = 402;
  static const actionFailed = 501;
  static const invalidInstanceId = 718;
  static const transitionNotAvailable = 701;
  static const illegalSeekTarget = 711;
  static const noContents = 702;
  static const seekModeNotSupported = 710;
}
