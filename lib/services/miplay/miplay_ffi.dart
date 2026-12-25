/// 小米妙播接收器 Rust 动态库的 FFI 绑定。
///
/// 原生部分（[rust/miplay_receiver] + `third_party/miplay_sdk`）负责发现、
/// 控制通道、RTSP/RTP、AAC 解码与声卡输出；事件不通过跨线程回调，而是进
/// Rust 侧队列、Dart 轮询（`zerk_miplay_poll_event`），没有指针生命周期问题。
library;

import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

final class MiplayNative {
  MiplayNative._(DynamicLibrary lib)
      : _start = lib.lookupFunction<Pointer<Utf8> Function(Pointer<Utf8>), Pointer<Utf8> Function(Pointer<Utf8>)>(
            'zerk_miplay_start'),
        _stop = lib.lookupFunction<Void Function(), void Function()>('zerk_miplay_stop'),
        _pollEvent = lib.lookupFunction<Pointer<Utf8> Function(), Pointer<Utf8> Function()>(
            'zerk_miplay_poll_event'),
        _control = lib.lookupFunction<Pointer<Utf8> Function(Pointer<Utf8>), Pointer<Utf8> Function(Pointer<Utf8>)>(
            'zerk_miplay_control'),
        _freeString = lib.lookupFunction<Void Function(Pointer<Utf8>), void Function(Pointer<Utf8>)>(
            'zerk_miplay_free_string');

  final Pointer<Utf8> Function(Pointer<Utf8>) _start;
  final void Function() _stop;
  final Pointer<Utf8> Function() _pollEvent;
  final Pointer<Utf8> Function(Pointer<Utf8>) _control;
  final void Function(Pointer<Utf8>) _freeString;

  static MiplayNative? _instance;
  static bool _tried = false;

  /// 当前平台有原生库（Windows `zerk_miplay.dll` / Android `libzerk_miplay.so` /
  /// Linux `libzerk_miplay.so`）。库缺失、架构不匹配时返回 null，由服务把错误
  /// 显示在设置页，不让应用崩。Linux 上优先取可执行文件旁边的 `lib/` 目录。
  static MiplayNative? open() {
    if (_instance != null) return _instance;
    if (_tried) return null;
    _tried = true;
    try {
      DynamicLibrary? lib;
      if (Platform.isWindows) {
        lib = DynamicLibrary.open('zerk_miplay.dll');
      } else if (Platform.isAndroid) {
        lib = DynamicLibrary.open('libzerk_miplay.so');
      } else if (Platform.isLinux) {
        lib = _openLinux();
      } else {
        lib = null;
      }
      if (lib == null) return null;
      return _instance = MiplayNative._(lib);
    } on Object {
      return null;
    }
  }

  static DynamicLibrary? _openLinux() {
    final exeDir = File(Platform.resolvedExecutable).parent.path;
    for (final path in ['$exeDir/lib/libzerk_miplay.so', 'lib/libzerk_miplay.so']) {
      if (File(path).existsSync()) return DynamicLibrary.open(path);
    }
    return null;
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

  /// 向手机发送控制指令（`pause`/`resume`/`toggle`/`previous`/`next`/`seek:<ms>`/...）。
  String? control(String action) {
    return using((arena) {
      final input = action.toNativeUtf8(allocator: arena);
      return _takeError(_control(input));
    });
  }

  void stop() => _stop();
}
