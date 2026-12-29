import 'dart:convert';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';

Obj _fixture(String user, String title) => {
  ...emptyCalendar(),
  'cloud': {
    'origin': 'https://example.org',
    'username': user,
    'revision': 1,
    'digest': '0',
  },
  'seq': 1,
  'projects': <Obj>[],
  'countdowns': <Obj>[],
  'data': <Obj>[
    {
      'id': 1,
      't': title,
      'task': true,
      'done': false,
      'p': 0,
      'd': null,
      'group': 0,
      'due': 0,
    },
  ],
};

Future<PaceState> _pending(WidgetTester t, {bool panel = false}) async {
  t.view.devicePixelRatio = 1;
  t.view.physicalSize = const Size(1200, 900);
  addTearDown(t.view.resetDevicePixelRatio);
  addTearDown(t.view.resetPhysicalSize);
  await t.pumpWidget(
    PaceApp(
      initial: _fixture('alice', '甲旧任务'),
      time: () => DateTime(2026, 12, 23, 9),
    ),
  );
  await t.pumpAndSettle();
  final s = t.state<PaceState>(find.byType(PaceHome));
  s.showPage(panel ? 3 : 1);
  await t.pumpAndSettle();
  if (panel) {
    await t.tap(find.textContaining('全部任务'));
    await t.pumpAndSettle();
    expect(find.text('待办任务'), findsOneWidget);
  }
  expect(find.text('排日程').hitTestable(), findsOneWidget);
  return s;
}

void main() {
  for (final panel in [false, true]) {
    for (final replace in ['换号', '同账号整库刷新', '撤销恢复同内容原件']) {
      testWidgets('${panel ? "已打开的全部任务" : "收集箱"}按住排日程期间$replace，旧保存不能覆盖当前任务', (
        t,
      ) async {
        final s = await _pending(t, panel: panel);
        final old = s.data.single;
        final gesture = await t.startGesture(t.getCenter(find.text('排日程')));
        final switchAccount = replace == '换号';
        if (replace == '撤销恢复同内容原件') {
          s.snapshot();
          s.restore();
        } else {
          s.publishWorkspaceForTest(
            _fixture(
              switchAccount ? 'bob' : 'alice',
              switchAccount ? '乙当前任务' : '云端新任务',
            ),
            switchProfile: switchAccount,
            pull: !switchAccount,
          );
        }
        expect(identical(old, s.data.single), isFalse);
        final expected = jsonEncode(s.workspace);
        final title = s.data.single['t'];
        await gesture.up();
        await t.pumpAndSettle();
        // Exercise the complete overwrite path on an unpatched checkout.
        final opened = find.text('保存').evaluate().isNotEmpty;
        if (opened) {
          await t.tap(find.text('保存').last);
          await t.pumpAndSettle();
        }
        expect(t.takeException(), isNull);
        expect(s.data.single['t'], title);
        expect(s.data.single['d'], isNull);
        expect(jsonEncode(s.workspace), expected);
        expect(s.undo, isNull);
        expect(opened, isFalse);
        await t.pumpWidget(const SizedBox());
      });
    }
    for (final action in ['完成任务', '查看详情']) {
      testWidgets('${panel ? "已打开的全部任务" : "收集箱"}$action 松手前整库刷新，不能操作换入原件', (
        t,
      ) async {
        final s = await _pending(t, panel: panel);
        final target = action == '完成任务'
            ? find.byTooltip('完成任务')
            : find.text('甲旧任务');
        final gesture = await t.startGesture(t.getCenter(target));
        s.publishWorkspaceForTest(_fixture('alice', '云端新任务'), pull: true);
        final expected = jsonEncode(s.workspace);
        await gesture.up();
        await t.pumpAndSettle();
        expect(t.takeException(), isNull);
        expect(s.data.single['done'], isFalse);
        expect(jsonEncode(s.workspace), expected);
        expect(s.undo, isNull);
        expect(find.text('编辑'), findsNothing);
        expect(find.text('甲旧任务'), findsNothing);
        await t.pumpWidget(const SizedBox());
      });
    }
    testWidgets('${panel ? "已打开的全部任务" : "收集箱"}当前任务可正常排期并保存', (t) async {
      final s = await _pending(t, panel: panel);
      await t.tap(find.text('排日程'));
      await t.pumpAndSettle();
      await t.tap(find.text('保存').last);
      await t.pumpAndSettle();
      expect(t.takeException(), isNull);
      final row = s.data.single;
      expect(row['t'], '甲旧任务');
      expect(row['id'], 1);
      expect(row['task'], true);
      expect(row['d'], s.today);
      expect(row['e'], greaterThan(row['s'] as int));
      await t.pumpWidget(const SizedBox());
    });
  }
}
