import 'package:flutter/foundation.dart';

/// 手机遥控器（zerk-hub 控制台）里那些「界面级」按键的落点。
///
/// 方向 / 确定 / 返回都由焦点系统自己处理（见 `HubControl._nav`），只有
/// 「主页」要让应用外壳切回首页——而 HubControl 拿不到 Shell 的 state，
/// 所以用一个全局递增信号：Shell 在 initState 里监听，收到就退掉压在上面
/// 的页面并回到首页。
abstract final class RemoteNav {
  static final ValueNotifier<int> homeTicks = ValueNotifier<int>(0);

  static void home() => homeTicks.value++;
}
