import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// 手机遥控器（zerk-hub 控制台）上那几个按键，在应用里对应的真键盘键。
enum RemoteKey {
  up(LogicalKeyboardKey.arrowUp, PhysicalKeyboardKey.arrowUp),
  down(LogicalKeyboardKey.arrowDown, PhysicalKeyboardKey.arrowDown),
  left(LogicalKeyboardKey.arrowLeft, PhysicalKeyboardKey.arrowLeft),
  right(LogicalKeyboardKey.arrowRight, PhysicalKeyboardKey.arrowRight),
  ok(LogicalKeyboardKey.enter, PhysicalKeyboardKey.enter, '\n'),
  back(LogicalKeyboardKey.escape, PhysicalKeyboardKey.escape, '\u001b');

  const RemoteKey(this.logical, this.physical, [this.character]);

  final LogicalKeyboardKey logical;
  final PhysicalKeyboardKey physical;
  final String? character;
}

/// 手机遥控器（zerk-hub 控制台）里那些「界面级」按键的落点。
///
/// 方向 / 确定 / 返回都合成成真按键（见 [tap]）；只有「主页」要让应用外壳
/// 切回首页——而 HubControl 拿不到 Shell 的 state，所以用一个全局递增信号：
/// Shell 在 initState 里监听，收到就退掉压在上面的页面并回到首页。
abstract final class RemoteNav {
  static final ValueNotifier<int> homeTicks = ValueNotifier<int>(0);

  static void home() => homeTicks.value++;

  /// 让应用外壳切到「飞牛音乐模式」（侧栏换成音乐导航、落在飞牛音乐首页）。
  /// 语音「播放音乐」这类指令需要它：漫游队列在音乐首页上，不能把人丢在
  /// 影视首页上去听歌。
  static final ValueNotifier<int> musicTicks = ValueNotifier<int>(0);

  static void openMusic() => musicTicks.value++;

  /// 外壳当前是否在飞牛音乐模式。Shell 切模式时写它；语音「播放音乐」
  /// 等它变 true 再去起漫游（不用「等几秒应该好了」去猜）。
  static final ValueNotifier<bool> musicModeNotifier = ValueNotifier<bool>(false);

  static int _seq = 0;

  /// 合成一次完整的按键（按下 + 抬起），交给引擎给按键数据用的那个入口。
  ///
  /// 不用 `focusInDirection`：那是几何搜索，只有「视觉上确实在上面」的焦点
  /// 才会被选中。首页的上下按行索引走、侧边栏浮在最上层，几何搜索在这些
  /// 地方要么找不到目标、要么落到侧栏图标上，表现就是「继续观看 / 详情页
  /// 上下没反应」「焦点在侧栏左右没反应」。
  ///
  /// 也不能只调 `HardwareKeyboard.handleKeyEvent`：那只更新按键状态、通知
  /// 全局 handler（`InputModeDetector` 就是在那里切遥控器模式的），真正的
  /// 焦点树派发挂在 `KeyEventManager.keyMessageHandler` 上（`FocusManager`
  /// 启动时注册）。`handleKeyData` 一次把这两件事都做掉，和引擎收到真实
  /// 按键时走的完全相同——所以虚拟遥控器和键盘真正等价。
  ///
  /// `synthesized: true` 让事件立即派发，不用等配套的 raw key 消息。
  ///
  /// 返回「有没有人处理这次按下」。
  static bool tap(RemoteKey key) {
    var handled = false;
    for (final type in const [ui.KeyEventType.down, ui.KeyEventType.up]) {
      final data = ui.KeyData(
        timeStamp: Duration(milliseconds: _seq++),
        type: type,
        physical: key.physical.usbHidUsage,
        logical: key.logical.keyId,
        character: type == ui.KeyEventType.down ? key.character : null,
        synthesized: true,
      );
      // ignore: deprecated_member_use
      final result = ServicesBinding.instance.keyEventManager.handleKeyData(data);
      if (type == ui.KeyEventType.down) handled = result;
    }
    return handled;
  }
}
