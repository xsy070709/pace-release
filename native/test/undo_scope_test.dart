import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';

Obj _tasks(String account) => {
  ...emptyCalendar(),
  'cloud': {
    'origin': 'https://example.org',
    'username': account,
    'revision': 1,
    'digest': '0',
  },
  'seq': 2,
  'projects': <Obj>[],
  'countdowns': <Obj>[],
  'data': <Obj>[
    for (final id in [1, 2])
      {
        'id': id,
        't': '任务$id',
        'task': true,
        'p': 0,
        'group': 0,
        'done': false,
        'due': 0,
        'd': null,
      },
  ],
};

Future<PaceState> _launch(WidgetTester t) async {
  t.view.devicePixelRatio = 1;
  t.view.physicalSize = const Size(1200, 900);
  addTearDown(t.view.resetDevicePixelRatio);
  addTearDown(t.view.resetPhysicalSize);
  await t.pumpWidget(
    PaceApp(initial: _tasks('alice'), time: () => DateTime(2026, 12, 23, 9)),
  );
  await t.pumpAndSettle();
  final s = t.state<PaceState>(find.byType(PaceHome));
  s.showPage(1);
  await t.pumpAndSettle();
  await t.tap(find.byTooltip('完成任务').first);
  await t.pumpAndSettle();
  expect(s.data.where((r) => r['done'] == true), hasLength(1));
  expect(find.text('撤销').hitTestable(), findsOneWidget);
  return s;
}

void main() {
  for (final change in ['切到同内容账号', '同账号整库刷新', '会话失效', '连续编辑']) {
    testWidgets('按住撤销再$change，不能撤销后来的操作', (t) async {
      final s = await _launch(t);
      final gesture = await t.startGesture(t.getCenter(find.text('撤销')));
      switch (change) {
        case '切到同内容账号':
          s.publishWorkspaceForTest(_tasks('bob'), switchProfile: true);
        case '同账号整库刷新':
          s.publishWorkspaceForTest(_tasks('alice'), pull: true);
        case '会话失效':
          s.invalidateSessionForTest();
        case '连续编辑':
          break;
      }
      if (change == '连续编辑') {
        // Two touch pointers, no direct state calls or rebuild in between.
        await t.tap(find.byTooltip('完成任务'));
        expect(s.data.every((row) => row['done'] == true), isTrue);
      } else {
        // Publish the next edit before the old button leaves the tree.
        s.toggle(s.data.last);
      }
      final expected = jsonEncode(s.workspace);
      final current = s.undo!.$1;
      final rolledBack = jsonEncode(current);
      await gesture.up();
      await t.pumpAndSettle();
      expect(t.takeException(), isNull);
      expect(jsonEncode(s.workspace), expected);
      expect(s.undo?.$1, same(current));
      expect(find.text('已撤销'), findsNothing);
      await t.tap(find.text('撤销'));
      await t.pumpAndSettle();
      expect(jsonEncode(s.data), rolledBack);
      expect(s.undo, isNull);
      expect(find.text('已撤销'), findsOneWidget);
      await t.pumpWidget(const SizedBox());
    });
  }

  testWidgets('旧撤销按钮已被另一条提示替换，延迟回调不能恢复旧日历', (t) async {
    final s = await _launch(t);
    final old = t.widget<SnackBarAction>(find.byType(SnackBarAction));
    s.toast('其他操作已完成');
    await t.pumpAndSettle();
    final expected = jsonEncode(s.workspace);
    old.onPressed();
    await t.pumpAndSettle();
    expect(jsonEncode(s.workspace), expected);
    expect(find.text('其他操作已完成'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('同一账号新建快照但尚未显示新提示，旧按钮不消费新快照', (t) async {
    final s = await _launch(t);
    final gesture = await t.startGesture(t.getCenter(find.text('撤销')));
    await s.saveAssistantCalendar([
      for (final row in s.data) {...row, 't': '已更新${row['id']}'},
    ], s.seq);
    final expected = jsonEncode(s.workspace);
    final current = s.undo!.$1;
    await gesture.up();
    await t.pumpAndSettle();
    expect(jsonEncode(s.workspace), expected);
    expect(s.undo?.$1, same(current));
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('撤销提示超时，迟到的动作不再生效', (t) async {
    final s = await _launch(t);
    final old = t.widget<SnackBarAction>(find.byType(SnackBarAction));
    final expected = jsonEncode(s.workspace);
    await t.pump(const Duration(seconds: 6));
    await t.pumpAndSettle();
    expect(find.byType(SnackBarAction), findsNothing);
    old.onPressed();
    await t.pumpAndSettle();
    expect(jsonEncode(s.workspace), expected);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('助手自定义撤销不能被旧提示触发，当前提示只执行自己的回调', (t) async {
    final s = await _launch(t);
    var calls = 0;
    s.toast('已保存', true, () => calls++);
    await t.pumpAndSettle();
    final old = t.widget<SnackBarAction>(find.byType(SnackBarAction));
    s.toast('已保存', true, () => calls += 10);
    await t.pumpAndSettle();
    old.onPressed();
    expect(calls, 0);
    await t.tap(find.text('撤销'));
    await t.pumpAndSettle();
    expect(calls, 10);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('普通撤销只撤最近一次，新旧提示交替后仍能操作', (t) async {
    final s = await _launch(t);
    final first = jsonEncode(s.data);
    s.toggle(s.data.last);
    await t.pumpAndSettle();
    expect(jsonEncode(s.data), isNot(first));
    await t.tap(find.text('撤销'));
    await t.pumpAndSettle();
    expect(jsonEncode(s.data), first);
    expect(s.undo, isNull);
    expect(find.text('已撤销'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('撤销完成后同帧切换，不向另一账号报告已撤销', (t) async {
    final s = await _launch(t);
    s.restore();
    s.publishWorkspaceForTest(_tasks('bob'), switchProfile: true);
    await t.pumpAndSettle();
    expect(find.text('已撤销'), findsNothing);
    await t.pumpWidget(const SizedBox());
  });
}
