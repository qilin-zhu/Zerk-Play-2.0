import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zerk_play/app/remote_nav.dart';

/// 虚拟遥控器的方向键必须和键盘方向键等价。
///
/// 以前用的是 `focusInDirection`（几何搜索），首页按行索引走、侧边栏浮在
/// 上层，几何搜索在那里找不到目标，于是「上下没反应」。现在改成合成真按键，
/// 走 `Shortcuts → Actions` 这条正式通道——这里就把这条通道钉死。
void main() {
  testWidgets('合成的方向键会像真键盘一样移动焦点', (tester) async {
    final first = FocusNode(debugLabel: 'first');
    final second = FocusNode(debugLabel: 'second');
    addTearDown(first.dispose);
    addTearDown(second.dispose);

    await tester.pumpWidget(MaterialApp(
      home: Column(children: [
        TextButton(onPressed: () {}, focusNode: first, child: const Text('上')),
        TextButton(onPressed: () {}, focusNode: second, child: const Text('下')),
      ]),
    ));
    first.requestFocus();
    await tester.pump();
    expect(first.hasPrimaryFocus, isTrue);

    RemoteNav.tap(RemoteKey.down);
    await tester.pump();

    expect(second.hasPrimaryFocus, isTrue, reason: '方向下应该把焦点移到下一个按钮');
    expect(first.hasPrimaryFocus, isFalse);
  });

  testWidgets('确定键会触发按钮的 onPressed', (tester) async {
    var taps = 0;
    final node = FocusNode(debugLabel: 'ok');
    addTearDown(node.dispose);

    await tester.pumpWidget(MaterialApp(
      home: Center(
        child: TextButton(onPressed: () => taps++, focusNode: node, child: const Text('播放')),
      ),
    ));
    node.requestFocus();
    await tester.pump();

    RemoteNav.tap(RemoteKey.ok);
    await tester.pump();

    expect(taps, 1, reason: '确定键应该和键盘回车一样激活当前焦点');
  });

  testWidgets('返回键走 BackIntent（Esc）', (tester) async {
    final node = FocusNode(debugLabel: 'page');
    addTearDown(node.dispose);
    var backs = 0;

    await tester.pumpWidget(MaterialApp(
      home: Actions(
        actions: {
          BackIntent2: CallbackAction<BackIntent2>(onInvoke: (_) {
            backs++;
            return null;
          }),
        },
        child: Shortcuts(
          shortcuts: const {SingleActivator(LogicalKeyboardKey.escape): BackIntent2()},
          child: Focus(focusNode: node, child: const SizedBox.expand()),
        ),
      ),
    ));
    node.requestFocus();
    await tester.pump();

    RemoteNav.tap(RemoteKey.back);
    await tester.pump();

    expect(backs, 1);
  });

  testWidgets('合成按键会先经过 Shortcuts（真键盘同一条路）', (tester) async {
    var moves = 0;
    final node = FocusNode(debugLabel: 'shortcut');
    addTearDown(node.dispose);

    await tester.pumpWidget(MaterialApp(
      home: Actions(
        actions: {
          _Move: CallbackAction<_Move>(onInvoke: (_) {
            moves++;
            return null;
          }),
        },
        child: Shortcuts(
          shortcuts: const {SingleActivator(LogicalKeyboardKey.arrowUp): _Move()},
          child: Focus(focusNode: node, child: const SizedBox.expand()),
        ),
      ),
    ));
    node.requestFocus();
    await tester.pump();

    RemoteNav.tap(RemoteKey.up);
    await tester.pump();

    expect(moves, 1, reason: 'App 里的方向键就是靠 ZoneNavigation 的 Shortcuts 接的');
  });
}

class BackIntent2 extends Intent {
  const BackIntent2();
}

class _Move extends Intent {
  const _Move();
}
