import 'dart:ui' show PointerDeviceKind;

import 'package:flutter/gestures.dart' show kSecondaryButton;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';

Obj _calendar(String user, String title) => {
  ...emptyCalendar(),
  'seq': 1,
  'countdowns': <Obj>[],
  'cloud': {
    'origin': 'https://example.org',
    'username': user,
    'revision': 1,
    'digest': '0',
    'seq': 1,
  },
  'data': <Obj>[
    {
      'id': 1,
      't': title,
      'd': dayOf('2026-12-23'),
      's': 600,
      'e': 660,
      'task': false,
      'p': 0,
      'done': false,
    },
  ],
};

final _card = find.byKey(const ValueKey('event-1'));

Future<PaceState> _open(WidgetTester t) async {
  t.view.devicePixelRatio = 1;
  t.view.physicalSize = const Size(1200, 850);
  addTearDown(t.view.resetPhysicalSize);
  addTearDown(t.view.resetDevicePixelRatio);
  await t.pumpWidget(
    PaceApp(
      initial: _calendar('alice', '甲的日程'),
      time: () => DateTime(2026, 12, 23, 9),
    ),
  );
  await t.pumpAndSettle();
  final state = t.state<PaceState>(find.byType(PaceHome));
  state.go(3);
  await t.pumpAndSettle();
  expect(_card.hitTestable(), findsOneWidget);
  return state;
}

Future<void> _menu(WidgetTester t) async {
  await t.tap(_card, buttons: kSecondaryButton, kind: PointerDeviceKind.mouse);
  await t.pumpAndSettle();
  expect(find.text('查看详情'), findsOneWidget);
}

Future<TestGesture> _drag(WidgetTester t) async {
  final gesture = await t.startGesture(
    t.getCenter(_card),
    kind: PointerDeviceKind.mouse,
  );
  await gesture.moveBy(const Offset(0, 83));
  await t.pump();
  return gesture;
}

// Release before the next frame. Merely replacing the panel on rebuild
// cannot protect an action whose pointer-down event was already dispatched.
Future<void> _switchOnRelease(
  WidgetTester t,
  PaceState s,
  Finder control, {
  Obj? next,
}) async {
  await t.ensureVisible(control);
  await t.pumpAndSettle();
  final gesture = await t.startGesture(t.getCenter(control));
  s.publishWorkspaceForTest(
    next ?? _calendar('bob', '乙的日程'),
    switchProfile: true,
  );
  await gesture.up();
  await t.pumpAndSettle();
}

void main() {
  testWidgets('拖动时原件被撤销替换，同账号也应取消预览', (t) async {
    final s = await _open(t);
    s.snapshot();
    final gesture = await _drag(t);
    s.restore();
    await t.pump();
    await gesture.up();
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);
    expect(_card, findsOneWidget);
    expect(s.data.single['s'], 600);
    expect(s.undo, isNull);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('日历离开后抬手不再操作已释放的时间轴', (t) async {
    final s = await _open(t);
    final gesture = await _drag(t);
    s.showPage(5);
    await t.pumpAndSettle();
    await gesture.up();
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);
    expect(s.data.single['s'], 600);
    expect(s.undo, isNull);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('底栏编辑按下后换号，旧操作不能打开新账号的编辑框', (t) async {
    final s = await _open(t);
    await t.tap(_card);
    await t.pumpAndSettle();
    await _switchOnRelease(t, s, find.text('编辑'));
    expect(find.byType(EditableText), findsNothing);
    expect(s.selected, isNull);
    expect(s.data.single['t'], '乙的日程');
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('同编号同内容换号，旧详情页不能发起新账号的删除确认', (t) async {
    final s = await _open(t);
    s.detail(s.data.single);
    await t.pumpAndSettle();
    await _switchOnRelease(
      t,
      s,
      find.byTooltip('删除日程'),
      next: _calendar('bob', '甲的日程'),
    );
    expect(find.text('确认删除'), findsNothing);
    expect(s.data.single['t'], '甲的日程');
    expect(s.cloudBinding?['username'], 'bob');
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('日期选择器打开时失效，返回后不刷新已离开的编辑器', (t) async {
    final s = await _open(t);
    s.edit(s.data.single);
    await t.pumpAndSettle();
    await t.tap(find.text('2026-12-23').first);
    await t.pumpAndSettle();
    expect(find.text('确定'), findsOneWidget);
    s.invalidateSessionForTest();
    await t.pumpAndSettle();
    await t.tap(find.text('确定'));
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);
    expect(find.byType(EditableText), findsNothing);
    expect(s.undo, isNull);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('保存按钮按下后换号，抬手不能覆盖同编号日程', (t) async {
    final s = await _open(t);
    s.edit(s.data.single);
    await t.pumpAndSettle();
    await _switchOnRelease(t, s, find.text('保存'));
    expect(s.data.single['t'], '乙的日程');
    expect(s.undo, isNull);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('详情编辑按下后换号，抬手不能在新会话重开旧标题', (t) async {
    final s = await _open(t);
    s.detail(s.data.single);
    await t.pumpAndSettle();
    await _switchOnRelease(t, s, find.text('编辑').last);
    expect(find.text('甲的日程'), findsNothing);
    expect(find.byType(EditableText), findsNothing);
    expect(s.data.single['t'], '乙的日程');
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('重复日程确认仅此次时换号，不能提交到另一账号', (t) async {
    final s = await _open(t);
    final series = <String, dynamic>{
      'series': 2,
      'rep': '每天',
      'until': s.day + 2,
    };
    s.data.single.addAll(series);
    final next = _calendar('bob', '乙的日程');
    (next['data'] as List<Obj>).single.addAll(series);
    final result = s.confirmSeries({...s.data.single, 's': 660, 'e': 720});
    await t.pumpAndSettle();
    await _switchOnRelease(t, s, find.text('仅此次'), next: next);
    await result;
    expect(s.data.single['t'], '乙的日程');
    expect(s.data.single['s'], 600);
    expect(s.undo, isNull);
    await t.pumpWidget(const SizedBox());
  });

  for (final choice in ['查看详情', '编辑日程']) {
    testWidgets('右键菜单等待期间切换同编号账号，旧菜单不能$choice', (t) async {
      final s = await _open(t);
      await _menu(t);
      s.publishWorkspaceForTest(_calendar('bob', '乙的日程'), switchProfile: true);
      await t.pumpAndSettle();
      await t.tap(find.text(choice));
      await t.pumpAndSettle();
      expect(find.text('甲的日程'), findsNothing);
      expect(find.byType(EditableText), findsNothing);
      expect(s.data.single['t'], '乙的日程');
      expect(s.undo, isNull);
      await t.pumpWidget(const SizedBox());
    });
  }

  testWidgets('撤销会话后，原件仍在本地也不能沿用旧菜单', (t) async {
    final s = await _open(t);
    await _menu(t);
    s.invalidateSessionForTest();
    await t.pumpAndSettle();
    await t.tap(find.text('编辑日程'));
    await t.pumpAndSettle();
    expect(find.byType(EditableText), findsNothing);
    await _menu(t);
    await t.tap(find.text('编辑日程'));
    await t.pumpAndSettle();
    expect(find.byType(EditableText), findsWidgets);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('同一工作区撤销已保存的改名，右键菜单不能重开被替换的原件', (t) async {
    final s = await _open(t);
    s.snapshot();
    s.data.single['t'] = '待撤销的改名';
    s.go(3);
    await t.pumpAndSettle();
    await _menu(t);
    s.restore();
    await t.pumpAndSettle();
    await t.tap(find.text('编辑日程'));
    await t.pumpAndSettle();
    expect(find.byType(EditableText), findsNothing);
    expect(s.data.single['t'], '甲的日程');
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('按下后整库刷新，同编号同内容也不会接收旧的抬起事件', (t) async {
    final s = await _open(t);
    final gesture = await t.startGesture(t.getCenter(_card));
    s.publishWorkspaceForTest(_calendar('alice', '甲的日程'), pull: true);
    await gesture.up();
    await t.pumpAndSettle();
    expect(s.selected, isNull);
    expect(s.undo, isNull);
    await t.tap(_card);
    await t.pumpAndSettle();
    expect(s.selected, 1);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('拖动时原会话失效，即使抬手早于下一帧也不能提交', (t) async {
    final s = await _open(t);
    final gesture = await _drag(t);
    s.invalidateSessionForTest();
    await gesture.up();
    await t.pumpAndSettle();
    expect(s.data.single['s'], 600);
    expect(s.undo, isNull);
    expect(s.selected, isNull);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('拖动中换账号，不保留旧预览或修改新账号的原件', (t) async {
    final s = await _open(t);
    final gesture = await _drag(t);
    s.publishWorkspaceForTest(_calendar('bob', '乙的日程'), switchProfile: true);
    await t.pump();
    await gesture.up();
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);
    expect(find.text('甲的日程'), findsNothing);
    expect(_card, findsOneWidget);
    expect(s.selected, isNull);
    expect(s.undo, isNull);
    expect(s.data.single['s'], 600);
    await t.drag(_card, const Offset(0, 83), kind: PointerDeviceKind.mouse);
    await t.pumpAndSettle();
    expect(s.data.single['s'], 660);
    expect(s.data.single['t'], '乙的日程');
    await t.pumpWidget(const SizedBox());
  });
}
