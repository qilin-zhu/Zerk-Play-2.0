/// 安卓的 MulticastLock。
///
/// 不持有这把锁时，系统会把组播和广播包滤掉，SSDP 的 M-SEARCH 一条也收不到；
/// 手机上的投屏列表就会一直「找不到设备」。桌面上没有这件事，调用直接返回。
library;

import 'dart:io';

import 'package:flutter/services.dart';

final class MulticastLock {
  static const _channel = MethodChannel('zerk/multicast');

  bool _held = false;

  bool get held => _held;

  Future<void> acquire() async {
    if (!Platform.isAndroid || _held) return;
    try {
      _held = await _channel.invokeMethod<bool>('acquire') ?? false;
    } on Object catch (_) {
      // 没有通道（老版本客户端、或走网线的盒子上没有 WiFi 服务）不算错误：
      // 收不到搜索还有通告顶着，只是被发现得慢。
      _held = false;
    }
  }

  Future<void> release() async {
    if (!_held) return;
    _held = false;
    try {
      await _channel.invokeMethod<void>('release');
    } on Object catch (_) {}
  }
}
