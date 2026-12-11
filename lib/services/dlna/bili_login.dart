/// B站「云视听小电视」TV 端扫码登录。
///
/// 手机 B站 App 扫码 → 手机上确认 → 本机拿到 `access_token`。这个 token 是 **TV 端
/// 身份**的，投屏取播放地址时才算「云视听小电视」，才能要到 1080P——普通 DLNA
/// 第三方 renderer 一律封顶 720P。
///
/// 流程是 B站 passport 的标准两步：
///   `qrcode/auth_code` 拿 auth_code + 二维码内容，`qrcode/poll` 轮询登录结果。
/// 两个接口都要 `appkey + ts + sign`，sign = md5(按 key 排序的 query + appsec)。
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;

/// 云视听小电视（TV 版）的 appkey / appsec，公开值，很多第三方客户端都用它。
const _appKey = '4409e2ce8ffd12b8';
const _appSec = '59b43e04ad6965f34319062b478f83dd';

const _authCodeUrl = 'https://passport.bilibili.com/x/passport-tv-login/qrcode/auth_code';
const _pollUrl = 'https://passport.bilibili.com/x/passport-tv-login/qrcode/poll';

/// 一次扫码会话：`authCode` 用来轮询，`url` 是画成二维码给手机扫的内容。
final class BiliQrSession {
  const BiliQrSession({required this.authCode, required this.url});

  final String authCode;
  final String url;
}

enum BiliLoginState {
  /// 二维码已显示，还没人扫。
  waiting,

  /// 手机扫了，等它点「确认登录」。
  scanned,

  /// 登录成功，token 已拿到。
  confirmed,

  /// 二维码过期，要重新拿一张。
  expired,

  /// 网络/接口出错。
  failed,
}

final class BiliLoginResult {
  const BiliLoginResult(this.state, {this.accessToken, this.refreshToken, this.mid, this.expiresIn, this.message});

  final BiliLoginState state;
  final String? accessToken;
  final String? refreshToken;
  final int? mid;
  final int? expiresIn;
  final String? message;
}

final class BiliTvLogin {
  BiliTvLogin({http.Client? client, this.log = _noop}) : _client = client ?? http.Client();

  final http.Client _client;
  final void Function(String message) log;

  Future<BiliQrSession> start() async {
    final params = _signed({'local_id': _localId(), 'ts': _ts()});
    final res = await _client.post(Uri.parse(_authCodeUrl), body: params);
    final json = _decode(res.body);
    if (_code(json) != 0) {
      throw StateError('auth_code 失败：${_message(json)}');
    }
    final data = json['data'] as Map<String, dynamic>? ?? const {};
    final url = data['url'] as String? ?? '';
    final authCode = data['auth_code'] as String? ?? '';
    if (url.isEmpty || authCode.isEmpty) {
      throw StateError('auth_code 返回不完整：$json');
    }
    return BiliQrSession(authCode: authCode, url: url);
  }

  Future<BiliLoginResult> poll(BiliQrSession session) async {
    final params = _signed({'auth_code': session.authCode, 'local_id': _localId(), 'ts': _ts()});
    final res = await _client.post(Uri.parse(_pollUrl), body: params);
    final json = _decode(res.body);
    switch (_code(json)) {
      case 0:
        final data = json['data'] as Map<String, dynamic>? ?? const {};
        final token = data['access_token'] as String?;
        if (token == null || token.isEmpty) {
          return BiliLoginResult(BiliLoginState.failed, message: '没有拿到 access_token');
        }
        return BiliLoginResult(
          BiliLoginState.confirmed,
          accessToken: token,
          refreshToken: data['refresh_token'] as String?,
          mid: (data['mid'] as num?)?.toInt(),
          expiresIn: (data['expires_in'] as num?)?.toInt(),
        );
      // 86039 未扫码 / 86101 已扫码未确认（两个接口用得不一致，都当「还没好」）
      case 86039:
      case 86101:
        return const BiliLoginResult(BiliLoginState.waiting);
      case 86090:
        return const BiliLoginResult(BiliLoginState.scanned);
      case 86038:
        return const BiliLoginResult(BiliLoginState.expired, message: '二维码已过期');
      default:
        return BiliLoginResult(BiliLoginState.failed, message: '${_message(json)}（code=${_code(json)}）');
    }
  }

  void close() => _client.close();

  Map<String, String> _signed(Map<String, String> extra) {
    final params = <String, String>{'appkey': _appKey, ...extra};
    final keys = params.keys.toList()..sort();
    final query = keys.map((k) => '$k=${Uri.encodeQueryComponent(params[k]!)}').join('&');
    params['sign'] = md5.convert(utf8.encode('$query$_appSec')).toString();
    return params;
  }

  /// 设备标识：B站只要求同一次会话里稳定，用主机名 + 固定后缀够了。
  String _localId() => 'zerk-play-0000';

  String _ts() => (DateTime.now().millisecondsSinceEpoch ~/ 1000).toString();

  static int _code(Map<String, dynamic> json) => (json['code'] as num?)?.toInt() ?? -1;

  static String _message(Map<String, dynamic> json) => json['message']?.toString() ?? '未知错误';

  static Map<String, dynamic> _decode(String body) {
    final decoded = jsonDecode(body);
    if (decoded is Map<String, dynamic>) return decoded;
    throw StateError('返回的不是 JSON 对象：${body.length > 120 ? body.substring(0, 120) : body}');
  }
}

void _noop(String message) {}

/// 设置页要显示的状态：一张二维码，或者「已登录：昵称」。
final class BiliLoginUi {
  const BiliLoginUi({
    this.qrUrl,
    this.state = BiliLoginState.waiting,
    this.loggedIn = false,
    this.name,
    this.error,
  });

  final String? qrUrl;
  final BiliLoginState state;
  final bool loggedIn;
  final String? name;
  final String? error;

  BiliLoginUi copyWith({
    String? qrUrl,
    BiliLoginState? state,
    bool? loggedIn,
    String? name,
    String? error,
    bool clearQr = false,
    bool clearError = false,
  }) =>
      BiliLoginUi(
        qrUrl: clearQr ? null : (qrUrl ?? this.qrUrl),
        state: state ?? this.state,
        loggedIn: loggedIn ?? this.loggedIn,
        name: name ?? this.name,
        error: clearError ? null : (error ?? this.error),
      );
}
