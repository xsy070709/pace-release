import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';

void main() {
  const channel = MethodChannel('pace/reminders');
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  testWidgets('只在明确开启时请求权限，拒绝不冒报送达，关闭后不改时长', (t) async {
    final calls = <String>[];
    var allowed = false;
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.arguments, isNull);
      calls.add(call.method);
      if (call.method == 'enable')
        return allowed
            ? {'state': 'enabled', 'pending': 2, 'skipped': 1}
            : {'state': 'blocked'};
      return {'state': 'off'};
    });
    await t.pumpWidget(
      const MaterialApp(home: Scaffold(body: AndroidReminderSettings())),
    );
    await t.pumpAndSettle();
    expect(calls, ['refresh']);
    expect(find.textContaining('尚未开启'), findsOneWidget);
    await t.tap(find.text('开启手机提醒'));
    await t.pumpAndSettle();
    expect(find.textContaining('系统未允许'), findsOneWidget);
    allowed = true;
    await t.tap(find.text('开启手机提醒'));
    await t.pumpAndSettle();
    expect(find.textContaining('等待触发 2 项'), findsOneWidget);
    expect(find.textContaining('有 1 项'), findsOneWidget);
    await t.tap(find.text('停用提醒'));
    await t.pumpAndSettle();
    expect(calls, ['refresh', 'enable', 'enable', 'disable']);
    expect(find.textContaining('尚未开启'), findsOneWidget);
  });

  testWidgets('桥接不可用保留重试，短屏不显示底层异常', (t) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(320, 480);
    addTearDown(t.view.resetDevicePixelRatio);
    addTearDown(t.view.resetPhysicalSize);
    int count = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      count++;
      if (count == 1)
        throw PlatformException(code: 'test', message: 'private-detail');
      return {'state': 'enabled', 'pending': 1};
    });
    await t.pumpWidget(
      const MaterialApp(home: Scaffold(body: AndroidReminderSettings())),
    );
    await t.pumpAndSettle();
    expect(find.textContaining('private-detail'), findsNothing);
    await t.ensureVisible(find.text('重新核对'));
    await t.tap(find.text('重新核对'));
    await t.pumpAndSettle();
    expect(find.textContaining('等待触发 1 项'), findsOneWidget);
    expect(t.takeException(), isNull);
  });
}
