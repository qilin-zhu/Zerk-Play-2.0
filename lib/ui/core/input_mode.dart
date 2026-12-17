import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../core/host.dart';
import '../focus/focus_zone.dart';
import 'navigation.dart';
import 'text_focus.dart';

abstract final class InputMode {
  static final pointer = ValueNotifier<bool>(false);

  /// 鼠标/触控板真正在移动（悬停位移超过阈值）时示数：页面叠加层上的返回键
  /// 靠它决定显示/自动隐藏，只切换模式不够——切到 pointer 模式后鼠标停下，
  /// 返回键也得自己收起。
  static final pointerTick = ValueNotifier<int>(0);

  /// 方向键/OK 等导航键按下时示数：用来把手势的「鼠标模式」切回键盘模式。
  static final dpadTick = ValueNotifier<int>(0);

  /// 最近一次鼠标移动的时刻。
  static DateTime? pointerMovedAt;

  /// 最近一次导航键按下的时刻（页面据此判断当前是键盘还是鼠标）。
  static DateTime? lastKeyAt;

  /// 最近一次鼠标悬停的屏幕 Y（逻辑像素，相对主视图）：页面据此判断指针在
  /// 哪一带（例如音乐首页悬浮条据此在指针落到行区时让开）。触屏/无指针时
  /// 保持 [double.infinity]。
  static double pointerY = double.infinity;

  static void bumpKey() {
    lastKeyAt = DateTime.now();
    dpadTick.value++;
  }

  static bool get isPointer => pointer.value;

  static void usePointer() => pointer.value = true;

  static bool useDpad() {
    if (!pointer.value) return false;
    pointer.value = false;
    final focus = FocusManager.instance.primaryFocus;
    final context = focus?.context;
    if (focus == null || context == null || !context.mounted || focus is FocusScopeNode) return false;
    final view = View.maybeOf(context);
    if (view == null) return false;
    final screen = Offset.zero & (view.physicalSize / view.devicePixelRatio);
    final r = focus.rect;
    final visible = r.top >= screen.top && r.bottom <= screen.bottom && r.left >= screen.left && r.right <= screen.right;
    if (visible) return false;
    revealFocused(context);
    return true;
  }
}

class InputModeDetector extends StatefulWidget {
  const InputModeDetector({super.key, required this.child});

  final Widget child;

  @override
  State<InputModeDetector> createState() => _InputModeDetectorState();
}

class _InputModeDetectorState extends State<InputModeDetector> {
  static final _navKeys = {
    LogicalKeyboardKey.arrowUp,
    LogicalKeyboardKey.arrowDown,
    LogicalKeyboardKey.arrowLeft,
    LogicalKeyboardKey.arrowRight,
    LogicalKeyboardKey.enter,
    LogicalKeyboardKey.numpadEnter,
    LogicalKeyboardKey.select,
    LogicalKeyboardKey.gameButtonA,
    LogicalKeyboardKey.space,
  };

  @override
  void initState() {
    super.initState();
    HardwareKeyboard.instance.addHandler(_onKey);
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_onKey);
    super.dispose();
  }

  bool _onKey(KeyEvent event) {
    if (event is! KeyDownEvent || !_navKeys.contains(event.logicalKey)) return false;
    if (focusedTextField() != null) {
      InputMode.pointer.value = false;
      InputMode.bumpKey();
      return false;
    }
    InputMode.bumpKey();
    return InputMode.useDpad();
  }

  bool _isMouse(PointerEvent e) => e.kind == PointerDeviceKind.mouse || e.kind == PointerDeviceKind.trackpad;

  @override
  Widget build(BuildContext context) {
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerHover: (e) {
        if (_isMouse(e) && e.delta.distanceSquared > 4) {
          InputMode.pointerMovedAt = DateTime.now();
          InputMode.pointerY = e.position.dy;
          InputMode.pointerTick.value++;
          InputMode.usePointer();
        }
      },
      onPointerDown: (e) {
        if (!_isMouse(e)) return;
        InputMode.usePointer();
        if (e.buttons & kBackMouseButton != 0) {
          final ctx = FocusManager.instance.primaryFocus?.context;
          if (ctx != null) Actions.maybeInvoke(ctx, const BackIntent());
        }
      },
      onPointerSignal: (e) {
        if (e is PointerScrollEvent) InputMode.usePointer();
      },
      onPointerPanZoomStart: (_) => InputMode.usePointer(),
      child: Host.isAndroid
          ? widget.child
          : Stack(
              textDirection: TextDirection.ltr,
              children: [
                widget.child,
                ValueListenableBuilder<bool>(
                  valueListenable: InputMode.pointer,
                  builder: (context, pointer, _) => pointer
                      ? const SizedBox.shrink()
                      : const Positioned.fill(
                          child: MouseRegion(cursor: SystemMouseCursors.none, hitTestBehavior: HitTestBehavior.translucent),
                        ),
                ),
              ],
            ),
    );
  }
}
