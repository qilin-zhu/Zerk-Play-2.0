/// 安卓的 MulticastLock。
///
/// 不持有这把锁时，系统会把组播和广播包滤掉，SSDP 的 M-SEARCH 一条也收不到；
/// 手机上的投屏列表就会一直「找不到设备」。桌面上没有这件事，调用直接返回。
library;

import 'dart:io';

import 'package:flutter/services.dart';

final class MulticastLock {
  static const _channel = MethodChannel('zerk/multicast');

  /// 原生锁不是引用计数的：DLNA 与小米妙播可能同时开着，谁先停都不能把
  /// 另一边的组播收包关掉，所以在这里按持有者计数，只在 0↔1 时通知原生。
  static int _holders = 0;
  static bool _nativeHeld = false;

  bool _held = false;

  bool get held => _held;

  Future<void> acquire() async {
    if (!Platform.isAndroid || _held) return;
    _held = true;
    _holders++;
    if (_holders > 1 || _nativeHeld) return;
    try {
      _nativeHeld = await _channel.invokeMethod<bool>('acquire') ?? false;
    } on Object catch (_) {
      // 没有通道（老版本客户端、或走网线的盒子上没有 WiFi 服务）不算错误：
      // 收不到搜索还有通告顶着，只是被发现得慢。
      _nativeHeld = false;
    }
  }

  Future<void> release() async {
    if (!_held) return;
    _held = false;
    if (_holders > 0) _holders--;
    if (_holders > 0) return;
    if (!_nativeHeld) return;
    _nativeHeld = false;
    try {
      await _channel.invokeMethod<void>('release');
    } on Object catch (_) {}
  }
}
