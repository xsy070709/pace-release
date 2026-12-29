import 'dart:convert';

import 'package:flutter/material.dart' show Tab;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';

Obj _workspace(String user, {bool attachment = true}) => {
  ...emptyCalendar(),
  'cloud': {
    'origin': 'https://example.org',
    'username': user,
    'revision': 1,
    'digest': '0',
    'seq': 4,
  },
  'seq': 4,
  'countdowns': <Obj>[
    {'id': 3, 'title': '$user 倒数', 'day': dayOf('2026-12-29')},
  ],
  'projects': <Obj>[
    {
      'idx': 2,
      'name': '$user 项目',
      'c': 'jade',
      'start': dayOf('2026-12-17'),
      'end': dayOf('2026-12-30'),
      'groups': ['待办'],
      'fold': false,
      'visible': true,
    },
  ],
  'data': <Obj>[
    {
      'id': 1,
      't': '$user 任务',
      'd': null,
      'task': true,
      'p': 2,
      'group': 0,
      'done': false,
      'due': 0,
    },
  ],
  'notes': <String, dynamic>{
    'notes': {
      'lastId': 1,
      'i': 0,
      'a': 0,
      'docs': <Obj>[
        {
          'id': 1,
          'title': '$user 标题',
          'f': 0,
          'rows': <Obj>[
            {'t': '$user 正文'},
            if (attachment)
              {'tag': 'audio', 'src': 'synthetic-$user'}
            else
              {'t': '$user 第二段'},
          ],
        },
      ],
    },
  },
};

Future<PaceState> _open(WidgetTester t, int page) async {
  t.view.devicePixelRatio = 1;
  t.view.physicalSize = const Size(1200, 900);
  addTearDown(t.view.resetPhysicalSize);
  addTearDown(t.view.resetDevicePixelRatio);
  await t.pumpWidget(
    PaceApp(
      initial: _workspace('alice'),
      time: () => DateTime(2026, 12, 23, 9),
    ),
  );
  await t.pumpAndSettle();
  final state = t.state<PaceState>(find.byType(PaceHome));
  state.showPage(page);
  await t.pumpAndSettle();
  expect(t.takeException(), isNull);
  return state;
}

// Swap between down and up, both before a rebuild and after reusing the
// same screen coordinates. Only explicit actions in the new scope may apply.
Future<void> _switch(
  WidgetTester t,
  PaceState s,
  Finder target, {
  bool rebuild = false,
  bool revoke = false,
  bool timed = false,
}) async {
  await t.ensureVisible(target);
  await t.pumpAndSettle();
  expect(target.hitTestable(), findsOneWidget);
  final pointer = await t.startGesture(t.getCenter(target));
  if (revoke) {
    s.invalidateSessionForTest();
  } else {
    final next = _workspace('bob', attachment: false);
    if (timed)
      (next['data'] as List<Obj>).single.addAll({
        'd': s.today,
        's': 600,
        'e': 660,
      });
    s.publishWorkspaceForTest(next, switchProfile: true);
  }
  final after = jsonEncode(s.workspace);
  if (rebuild) await t.pump();
  await pointer.up();
  await t.pumpAndSettle();
  expect(t.takeException(), isNull);
  expect(jsonEncode(s.workspace), after);
  expect(s.undo, isNull);
}

void main() {
  for (final page in [5, 8]) {
    for (final rebuild in [false, true]) {
      testWidgets('页面 $page 完成任务时切换，重绘 $rebuild 后不能勾选新任务', (t) async {
        final s = await _open(t, page);
        await _switch(t, s, find.byTooltip('完成「alice 任务」'), rebuild: rebuild);
        expect(s.data.single['done'], false);
        expect(find.textContaining('alice 任务'), findsNothing);
        await t.tap(find.byTooltip('完成「bob 任务」'));
        await t.pumpAndSettle();
        expect(s.data.single['done'], true);
        await t.pumpWidget(const SizedBox());
      });
    }
  }
  testWidgets('搜索项按下后换号，不在新账号打开原来的详情', (t) async {
    final s = await _open(t, 5);
    s.searchAgenda();
    await t.pumpAndSettle();
    await _switch(t, s, find.text('alice 任务').last);
    expect(find.text('alice 任务'), findsNothing);
    expect(find.text('编辑'), findsNothing);
    await t.pumpWidget(const SizedBox());
  });
  testWidgets('待安排任务按住排入日程时换号，不传递到新账号的排期队列', (t) async {
    final s = await _open(t, 0);
    s.go(3);
    await t.pumpAndSettle();
    s.taskSheet();
    await t.pumpAndSettle();
    await _switch(t, s, find.text('排入日程'));
    expect(s.queue, isNull);
    expect(find.textContaining('alice 任务'), findsNothing);
    await t.pumpWidget(const SizedBox());
  });
  testWidgets('待安排任务详情松手时失去会话，不沿用旧窗口', (t) async {
    final s = await _open(t, 0);
    s.go(3);
    await t.pumpAndSettle();
    s.taskSheet();
    await t.pumpAndSettle();
    await _switch(t, s, find.text('alice 任务').last, revoke: true);
    expect(find.text('编辑'), findsNothing);
    await t.pumpWidget(const SizedBox());
  });
  for (final page in [0, 5]) {
    for (final rebuild in [false, true]) {
      testWidgets('已排期任务页面 $page，重绘 $rebuild，不开启旧详情或同位置的新详情', (t) async {
        final s = await _open(t, page);
        s.data.single.addAll({'d': s.today, 's': 600, 'e': 660});
        if (page == 0) {
          s.go(4, s.today);
        } else {
          s.changed();
        }
        await t.pumpAndSettle();
        await _switch(
          t,
          s,
          find.text('alice 任务').first,
          rebuild: rebuild,
          timed: true,
        );
        expect(find.text('编辑'), findsNothing);
        expect(find.text('alice 任务'), findsNothing);
        await t.pumpWidget(const SizedBox());
      });
    }
  }
  testWidgets('任务截止页按下原件再切换，不打开旧详情', (t) async {
    final s = await _open(t, 6);
    s.data.single['due'] = s.stamp + 60;
    s.changed();
    await t.pumpAndSettle();
    await t.tap(find.widgetWithText(Tab, '截止日期'));
    await t.pumpAndSettle();
    await _switch(t, s, find.text('alice 任务'));
    expect(find.text('编辑'), findsNothing);
    expect(find.text('alice 任务'), findsNothing);
    await t.pumpWidget(const SizedBox());
  });
  testWidgets('移除附件按下后换号，不能删掉新账号同位置的正文', (t) async {
    final s = await _open(t, 2);
    await t.tap(find.text('音频'));
    await t.pumpAndSettle();
    await _switch(t, s, find.text('移除附件'));
    expect(find.text('bob 第二段'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('移除附件前原会话失效，保留离线副本', (t) async {
    final s = await _open(t, 2);
    await t.tap(find.text('音频'));
    await t.pumpAndSettle();
    await _switch(t, s, find.text('移除附件'), revoke: true);
    expect(find.text('音频'), findsWidgets);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('同一账号的笔记更新后，旧附件窗口不能移除新段落', (t) async {
    final s = await _open(t, 2);
    await t.tap(find.text('音频'));
    await t.pumpAndSettle();
    s.notes = _workspace('alice', attachment: false)['notes'] as Obj;
    s.changed();
    await t.pumpAndSettle();
    final after = jsonEncode(s.notes);
    await t.tap(find.text('移除附件'));
    await t.pumpAndSettle();
    expect(jsonEncode(s.notes), after);
    expect(find.text('alice 第二段'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });

  for (final label in ['新建笔记', '待办', '移入项目']) {
    testWidgets('笔记操作 $label 按下后换号，不能操作新账号的文档', (t) async {
      final s = await _open(t, 2);
      await _switch(
        t,
        s,
        label == '移入项目' ? find.text(label) : find.byTooltip(label),
      );
      expect(find.text('bob 正文'), findsOneWidget);
      expect(find.text('保存'), findsNothing);
      await t.pumpWidget(const SizedBox());
    });
  }
  testWidgets('输入法送回旧标题时不能覆盖同编号新笔记', (t) async {
    final s = await _open(t, 2);
    final title = find.byType(EditableText).first;
    await t.showKeyboard(title);
    s.publishWorkspaceForTest(_workspace('bob'), switchProfile: true);
    t.testTextInput.enterText('旧标题还在输入');
    await t.pumpAndSettle();
    expect(find.text('bob 标题'), findsOneWidget);
    expect(find.text('旧标题还在输入'), findsNothing);
    await t.pumpWidget(const SizedBox());
  });
  testWidgets('旧输入法提交的多段内容不插入新账号', (t) async {
    final s = await _open(t, 2);
    await t.showKeyboard(find.byType(EditableText).last);
    s.publishWorkspaceForTest(_workspace('bob'), switchProfile: true);
    final after = jsonEncode(s.notes);
    t.testTextInput.enterText('旧正文\n旧补充');
    await t.pumpAndSettle();
    expect(jsonEncode(s.notes), after);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('创建项目时切换账号，不能把旧项目名写进新账号', (t) async {
    final s = await _open(t, 1);
    s.addProject();
    await t.pumpAndSettle();
    await t.enterText(find.byType(EditableText).last, '旧账号的项目');
    await _switch(t, s, find.text('创建'));
    expect(s.projects.single['name'], 'bob 项目');
    await t.pumpWidget(const SizedBox());
  });
  testWidgets('倒数日保存前换号，不在新账号创建旧倒数日', (t) async {
    final s = await _open(t, 6);
    await t.tap(find.byTooltip('新建倒数日'));
    await t.pumpAndSettle();
    await t.enterText(find.byType(EditableText).last, '旧账号倒数');
    await _switch(t, s, find.text('保存'));
    expect(s.countdowns.single['title'], 'bob 倒数');
    await t.pumpWidget(const SizedBox());
  });
  for (final label in ['开始', '结束', '日期']) {
    testWidgets('项目或倒数日的 $label 选择器返回后，不刷新已失效的表单', (t) async {
      final s = await _open(t, label == '日期' ? 6 : 1);
      if (label == '日期') {
        await t.tap(find.byTooltip('新建倒数日'));
      } else {
        s.addProject();
      }
      await t.pumpAndSettle();
      await t.tap(find.text(label));
      await t.pumpAndSettle();
      s.invalidateSessionForTest();
      await t.pumpAndSettle();
      await t.tap(find.text('确定'));
      await t.pumpAndSettle();
      expect(t.takeException(), isNull);
      expect(find.byType(EditableText), findsNothing);
      await t.pumpWidget(const SizedBox());
    });
  }

  for (final rebuild in [false, true]) {
    testWidgets('按住项目任务排日程再换号，重绘 $rebuild，松手不打开编辑器', (t) async {
      final s = await _open(t, 1);
      await _switch(t, s, find.text('排日程').first, rebuild: rebuild);
      expect(find.text('保存'), findsNothing);
      expect(find.text('alice 任务'), findsNothing);
      await t.pumpWidget(const SizedBox());
    });
    testWidgets('项目任务完成按钮换号，重绘 $rebuild，松手不能完成同编号任务', (t) async {
      final s = await _open(t, 1);
      await _switch(t, s, find.byTooltip('完成任务').first, rebuild: rebuild);
      expect(s.data.single['done'], false);
      expect(find.textContaining('alice 任务'), findsNothing);
      await t.pumpWidget(const SizedBox());
    });
    testWidgets('切换前点倒数日，重绘 $rebuild，不打开任一账号的编辑器', (t) async {
      final s = await _open(t, 6);
      await _switch(t, s, find.text('alice 倒数'), rebuild: rebuild);
      expect(find.text('保存'), findsNothing);
      expect(find.text('alice 倒数'), findsNothing);
      await t.pumpWidget(const SizedBox());
    });
  }
  testWidgets('同账号更新笔记后，旧输入法不能把标题写给新文档', (t) async {
    final s = await _open(t, 2);
    await t.showKeyboard(find.byType(EditableText).first);
    s.notes = _workspace('alice', attachment: false)['notes'] as Obj;
    s.changed();
    final after = jsonEncode(s.notes);
    t.testTextInput.enterText('换了文档');
    await t.pumpAndSettle();
    expect(jsonEncode(s.notes), after);
    await t.pumpWidget(const SizedBox());
  });
  testWidgets('旧附件行被替换时不能移除替换后的正文', (t) async {
    final s = await _open(t, 2);
    await t.tap(find.text('音频'));
    await t.pumpAndSettle();
    final rows = s.notes['notes']['docs'].single['rows'] as List;
    rows[1] = <String, dynamic>{'t': '替换原行'};
    s.changed();
    await t.pumpAndSettle();
    await t.tap(find.text('移除附件'));
    await t.pumpAndSettle();
    expect(find.text('替换原行'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });
  testWidgets('账号改变时旧项目入口不向同编号项目添加子任务', (t) async {
    final s = await _open(t, 1);
    await _switch(t, s, find.byTooltip('添加子任务').first);
    expect(find.text('保存'), findsNothing);
    await t.pumpWidget(const SizedBox());
  });
  testWidgets('旧项目入口不能在新账号创建分组', (t) async {
    final s = await _open(t, 1);
    await _switch(t, s, find.text('＋ 子项目').first);
    expect(find.text('新建子项目'), findsNothing);
    await t.pumpWidget(const SizedBox());
  });
  testWidgets('会话失效后点击删除，不能移除保留的倒数日', (t) async {
    final s = await _open(t, 6);
    await t.tap(find.text('alice 倒数'));
    await t.pumpAndSettle();
    await _switch(t, s, find.text('删除'), revoke: true);
    expect(s.countdowns.single['title'], 'alice 倒数');
    await t.pumpWidget(const SizedBox());
  });
  testWidgets('新账号能编辑标题、输入多行、移除附件和新建笔记', (t) async {
    final s = await _open(t, 2);
    s.publishWorkspaceForTest(_workspace('bob'), switchProfile: true);
    await t.pumpAndSettle();
    await t.tap(find.text('音频'));
    await t.pumpAndSettle();
    await t.tap(find.text('移除附件'));
    await t.pumpAndSettle();
    expect(find.text('音频'), findsNothing);
    await t.enterText(find.byType(EditableText).first, '新标题');
    await t.enterText(find.byType(EditableText).last, '第一段\n第二段');
    await t.pumpAndSettle();
    await t.tap(find.byTooltip('待办'));
    await t.pumpAndSettle();
    final notes = s.notes['notes']['docs'] as List;
    expect(notes.single['title'], '新标题');
    expect(notes.single['rows'], [
      {'t': '第一段'},
      {'t': '第二段', 'k': 'c'},
    ]);
    await t.tap(find.byTooltip('新建笔记'));
    await t.pumpAndSettle();
    expect(notes.length, 2);
    await t.pumpWidget(const SizedBox());
  });
  testWidgets('重新操作新账号的项目、任务与倒数日仍正常', (t) async {
    final s = await _open(t, 1);
    s.publishWorkspaceForTest(_workspace('bob'), switchProfile: true);
    await t.pumpAndSettle();
    await t.tap(find.byTooltip('完成任务').first);
    await t.pumpAndSettle();
    expect(s.data.single['done'], true);
    s.addProject();
    await t.pumpAndSettle();
    await t.enterText(find.byType(EditableText).last, '新项目');
    await t.tap(find.text('创建'));
    await t.pumpAndSettle();
    expect(s.projects.first['name'], '新项目');
    s.showPage(6);
    await t.pumpAndSettle();
    await t.tap(find.byTooltip('新建倒数日'));
    await t.pumpAndSettle();
    await t.enterText(find.byType(EditableText).last, '新倒数');
    await t.tap(find.text('保存'));
    await t.pumpAndSettle();
    expect(s.countdowns.last['title'], '新倒数');
    await t.pumpWidget(const SizedBox());
  });
}
