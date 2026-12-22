/// AirPlay 1 / AirPlay 2 接收器 Rust 动态库的 FFI 绑定。
///
/// 原生部分（`rust/airplay_receiver`）封装 openairplay1 + openairplay2 与
/// 本机声卡/mDNS，事件进 Rust 侧队列、Dart 轮询（`zerk_airplay_poll_event`），
/// 没有跨线程回调的生命周期问题。
library;

import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

final class AirplayNative {
  AirplayNative._(DynamicLibrary lib)
      : _start = lib.lookupFunction<Pointer<Utf8> Function(Pointer<Utf8>), Pointer<Utf8> Function(Pointer<Utf8>)>(
            'zerk_airplay_start'),
        _stop = lib.lookupFunction<Void Function(), void Function()>('zerk_airplay_stop'),
        _pollEvent = lib.lookupFunction<Pointer<Utf8> Function(), Pointer<Utf8> Function()>(
            'zerk_airplay_poll_event'),
        _command = lib.lookupFunction<Int32 Function(Pointer<Utf8>), int Function(Pointer<Utf8>)>(
            'zerk_airplay_command'),
        _freeString = lib.lookupFunction<Void Function(Pointer<Utf8>), void Function(Pointer<Utf8>)>(
            'zerk_airplay_free_string');

  final Pointer<Utf8> Function(Pointer<Utf8>) _start;
  final void Function() _stop;
  final Pointer<Utf8> Function() _pollEvent;
  final int Function(Pointer<Utf8>) _command;
  final void Function(Pointer<Utf8>) _freeString;

  static AirplayNative? _instance;
  static bool _tried = false;

  /// 当前平台有原生库（Windows `zerk_airplay.dll` / Android `libzerk_airplay.so`）。
  /// 库缺失、架构不匹配时返回 null，由服务把错误显示在设置页，不让应用崩。
  static AirplayNative? open() {
    if (_instance != null) return _instance;
    if (_tried) return null;
    _tried = true;
    try {
      final lib = Platform.isWindows
          ? DynamicLibrary.open('zerk_airplay.dll')
          : Platform.isAndroid
              ? DynamicLibrary.open('libzerk_airplay.so')
              : null;
      if (lib == null) return null;
      return _instance = AirplayNative._(lib);
    } on Object {
      return null;
    }
  }

  String? _takeError(Pointer<Utf8> pointer) {
    if (pointer == nullptr) return null;
    try {
      return pointer.toDartString();
    } finally {
      _freeString(pointer);
    }
  }

  /// 启动接收器。成功返回 null，失败返回错误文本（原生侧已释放内存）。
  String? start(String configJson) {
    return using((arena) {
      final input = configJson.toNativeUtf8(allocator: arena);
      return _takeError(_start(input));
    });
  }

  /// 取下一条事件 JSON；队列为空返回 null。
  String? pollEvent() {
    final pointer = _pollEvent();
    if (pointer == nullptr) return null;
    try {
      return pointer.toDartString();
    } finally {
      _freeString(pointer);
    }
  }

  /// 向当前 AirPlay 2 发送端反控（play / pause / toggle / next / previous /
  /// exit）。返回是否已成功排队发送（无会话或命令无效为 false）。
  bool command(String name) {
    return using((arena) {
      final input = name.toNativeUtf8(allocator: arena);
      return _command(input) == 0;
    });
  }

  void stop() => _stop();
}
