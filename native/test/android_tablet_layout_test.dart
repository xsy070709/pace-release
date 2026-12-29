import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart' show Scaffold;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';

const _landscape = Size(3392 / 2.625, 2400 / 2.625);
const _portrait = Size(2400 / 2.625, 3392 / 2.625);
const _split = Size(620, 900);

class _Preview implements AssistantClient {
  @override
  Future<Obj> request(String op, Obj body) async {
    switch (op) {
      case 'assistant_state':
        return {
          'current': '默认',
          'conversations': ['默认'],
          'messages': [],
          'memories': [],
        };
      case 'provider_get':
        return {
          'provider': 'custom',
          'model': 'offline',
          'baseUrl': '',
          'hasKey': true,
        };
      case 'assistant_preview':
        return {
          'notes': '合成计划',
          'conflicts': [],
          'editable': [1],
          'rows': [
            {
              'id': 1,
              'kind': 'add',
              'after': {
                'type': 'event',
                'uid': 'new1',
                'title': '分屏审核',
                'start': '2026-12-28T02:00:00Z',
                'end': '2026-12-28T03:00:00Z',
              },
            },
          ],
        };
      default:
        throw StateError('unexpected request $op');
    }
  }
}

Obj _workspace() {
  final day = dayOf('2026-12-27');
  Obj item(int id, String title, {int? due}) => {
    'id': id,
    't': title,
    'd': id == 1 ? day - 1 : null,
    's': id == 1 ? 1380 : 540,
    'e': id == 1 ? 1540 : 600,
    'task': id != 1,
    'done': false,
    'rem': 0,
    'p': id == 2 ? 1 : 0,
    'priority': 3,
    'group': 0,
    'due': due ?? 0,
  };
  return {
    ...emptyCalendar(),
    'seq': 4,
    'countdowns': <Obj>[
      {'id': 4, 'day': day + 6, 'title': '课程答辩'},
    ],
    'notes': {
      'notes': {
        'i': 0,
        'a': 0,
        'docs': <Obj>[
          {
            'title': '风险登记册',
            'f': 0,
            'rows': <Obj>[
              {'t': '跟踪设备和场地安排'},
            ],
          },
          {
            'title': '评审提纲',
            'f': 1,
            'rows': <Obj>[
              {'t': '说明交付范围'},
            ],
          },
        ],
      },
    },
    'data': <Obj>[
      item(1, '跨日交接'),
      item(2, '待办甲', due: day * 1440 + 630),
      item(3, '待办乙'),
    ],
    'projects': <Obj>[
      {
        'idx': 1,
        'name': '合成项目',
        'c': 'blue',
        'start': day - 2,
        'end': day + 3,
        'groups': ['验收'],
      },
    ],
  };
}

Future<void> _size(WidgetTester t, Size size, {double keyboard = 0}) async {
  t.view.physicalSize = size;
  t.view.viewInsets = FakeViewPadding(bottom: keyboard);
  await t.pumpAndSettle();
  expect(t.takeException(), isNull, reason: 'size=$size keyboard=$keyboard');
}

Future<PaceState> _start(
  WidgetTester t, {
  double scale = 1,
  TargetPlatform platform = TargetPlatform.android,
  AssistantClient? assistant,
}) async {
  debugDefaultTargetPlatformOverride = platform;
  t.view.devicePixelRatio = 1;
  t.view.physicalSize = _landscape;
  t.platformDispatcher.textScaleFactorTestValue = scale;
  addTearDown(() {
    debugDefaultTargetPlatformOverride = null;
    t.view.resetViewInsets();
    t.view.resetDevicePixelRatio();
    t.view.resetPhysicalSize();
    t.platformDispatcher.clearTextScaleFactorTestValue();
  });
  await t.pumpWidget(
    PaceApp(
      initial: _workspace(),
      assistant: assistant,
      time: () => DateTime(2026, 12, 27, 9),
    ),
  );
  await t.pumpAndSettle();
  return t.state<PaceState>(find.byType(PaceHome));
}

Finder _key(String name) => find.byKey(ValueKey(name));

Future<void> _reveal(WidgetTester t, String label) async {
  final button = find.text(label);
  await t.ensureVisible(button);
  await t.pumpAndSettle();
  expect(button.hitTestable(), findsOneWidget, reason: label);
  expect(
    t.getRect(button).bottom,
    lessThanOrEqualTo(t.view.physicalSize.height - t.view.viewInsets.bottom),
  );
}

void main() {
  testWidgets('a cold calendar wake presents the same workspace on attach', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = Size.zero;
    addTearDown(() {
      debugDefaultTargetPlatformOverride = null;
      tester.view.resetDevicePixelRatio();
      tester.view.resetPhysicalSize();
    });
    await tester.pumpWidget(PaceApp(initial: _workspace(), calendarWake: true));
    final home = find.byType(PaceHome);
    final workspace = tester.state<PaceState>(home);
    expect(find.byType(Scaffold), findsNothing);

    await _size(tester, _portrait);
    expect(tester.state<PaceState>(home), same(workspace));
    expect(find.byType(Scaffold), findsOneWidget);
    expect(_key('tablet-navigation'), findsOneWidget);
  });

  testWidgets('扣除安全区再选布局，日历选中日期、视图和记录在阈值两侧保持', (t) async {
    final app = await _start(t);
    addTearDown(t.view.resetViewPadding);
    addTearDown(t.view.resetPadding);
    final selectedDay = app.today - 1;
    app.go(3, selectedDay);
    app.selected = 1;
    await t.pumpAndSettle();
    for (final (size, padding, rail) in [
      (const Size(760, 900), const FakeViewPadding(left: 20, right: 20), true),
      (const Size(760, 900), const FakeViewPadding(left: 21, right: 20), false),
      (const Size(910, 520), const FakeViewPadding(top: 22, bottom: 18), true),
      (const Size(910, 520), const FakeViewPadding(top: 23, bottom: 18), false),
      (_landscape, const FakeViewPadding(), true),
    ]) {
      t.view.viewPadding = padding;
      t.view.padding = padding;
      await _size(t, size);
      expect(_key('tablet-navigation'), rail ? findsOneWidget : findsNothing);
      expect((app.day, app.v, app.selected), (selectedDay, 3, 1));
    }
  });

  testWidgets('非 Android 大窗口继续使用原导航和原笔记抽屉', (t) async {
    final app = await _start(t, platform: TargetPlatform.windows);
    for (final page in [5, 2, 0, 8, 1]) {
      app.showPage(page);
      await t.pumpAndSettle();
      expect(_key('tablet-navigation'), findsNothing);
      expect(_key('tablet-folders'), findsNothing);
      if (page == 2)
        expect(find.byTooltip('文件夹').hitTestable(), findsOneWidget);
    }
  });

  testWidgets('平板横竖屏、分屏和短手机横屏按可用尺寸切换，页面不重置', (t) async {
    final app = await _start(t);
    expect(_key('tablet-navigation'), findsOneWidget);
    expect(
      t.getCenter(find.text('今日日程')).dx,
      lessThan(t.getCenter(find.text('待办').last).dx),
    );
    for (final entry
        in {
          8: 'tablet-tasks',
          1: 'tablet-projects',
          2: 'tablet-folders',
          0: 'tablet-agenda',
        }.entries) {
      app.showPage(entry.key);
      await t.pumpAndSettle();
      expect(_key(entry.value), findsOneWidget);
      await _size(t, _portrait);
      expect(_key('tablet-navigation'), findsOneWidget);
      await _size(t, _split);
      expect(_key('tablet-navigation'), findsNothing);
      expect(_key(entry.value), findsNothing);
      expect(app.page, entry.key);
      await _size(t, _landscape);
      expect(_key(entry.value), findsOneWidget);
    }
    app.showPage(5);
    await t.pumpAndSettle();
    for (final size in [
      const Size(390, 840),
      const Size(850, 390),
      const Size(719, 1000),
    ]) {
      await _size(t, size);
      expect(_key('tablet-navigation'), findsNothing);
    }
  });
  testWidgets('笔记标题和助手草稿跨旋转、分屏与软键盘重排保持，入口不重建', (t) async {
    final app = await _start(t);
    app.showPage(2);
    await t.pumpAndSettle();
    final title = find.byWidgetPredicate(
      (w) =>
          w.key is ValueKey<String> &&
          (w.key as ValueKey<String>).value.startsWith('title-'),
    );
    await t.enterText(title, '折叠前的标题');
    await t.pumpAndSettle();
    final editor = t.state(title);
    for (final size in [_portrait, _split, _landscape]) {
      await _size(t, size, keyboard: 310);
      expect(t.state(title), same(editor));
      final field = find.descendant(
        of: title,
        matching: find.byType(EditableText),
      );
      expect(t.widget<EditableText>(field).controller.text, '折叠前的标题');
    }
    await _size(t, _landscape);
    app.showPage(4);
    await t.pumpAndSettle();
    await t.enterText(find.byType(EditableText), '尚未发送的草稿');
    for (final size in [_split, _portrait, _landscape]) {
      await _size(t, size, keyboard: 320);
      expect(find.text('尚未发送的草稿'), findsOneWidget);
      expect(find.byTooltip('发送').hitTestable(), findsOneWidget);
    }
  });
  testWidgets('系统分屏 641dp、200% 字号下软键盘收起辅助卡片仍保留输入焦点和选区', (t) async {
    final app = await _start(t, scale: 2);
    app.showPage(2);
    await t.pumpAndSettle();
    const half = Size(641, 914);
    await _size(t, half);
    final field = find.byType(EditableText).first;
    await t.enterText(field, '正在编辑的标题');
    await t.pumpAndSettle();
    final editor = t.state(field);
    final control = t.widget<EditableText>(field).controller;
    const range = TextSelection(baseOffset: 2, extentOffset: 4);
    control.selection = range;
    for (final size in [half, _landscape, _portrait, half]) {
      await _size(t, size, keyboard: 459);
      final title = find.byWidgetPredicate(
        (w) => w is EditableText && w.controller.text == '正在编辑的标题',
      );
      expect(t.state(title), same(editor));
      expect(t.widget<EditableText>(title).focusNode.hasFocus, isTrue);
      expect(control.selection, range);
      expect(find.text('完成').hitTestable(), findsOneWidget);
    }
  });
  testWidgets('平板日历详情使用跨日原件，完成项目任务仍按原 ID 保存', (t) async {
    final app = await _start(t);
    app.showPage(0);
    await t.pumpAndSettle();
    await t.tap(
      find.descendant(of: _key('tablet-agenda'), matching: find.text('跨日交接')),
    );
    await t.pumpAndSettle();
    expect(find.textContaining('23:00'), findsWidgets);
    expect(find.text('编辑'), findsOneWidget);
    Navigator.of(app.context).pop();
    await t.pumpAndSettle();
    app.showPage(8);
    await t.pumpAndSettle();
    await t.tap(find.byTooltip('完成「待办甲」'));
    await t.pumpAndSettle();
    expect(app.data.singleWhere((e) => e['id'] == 2)['done'], isTrue);
    expect(app.data.singleWhere((e) => e['id'] == 3)['done'], isFalse);
  });
  testWidgets('平板大字项目表单遇到键盘和分屏仍可滚动创建且切周折叠状态保留', (t) async {
    final app = await _start(t, scale: 2);
    app.showPage(1);
    await t.pumpAndSettle();
    await t.tap(
      find
          .descendant(of: _key('tablet-projects'), matching: find.text('合成项目'))
          .first,
    );
    await t.pumpAndSettle();
    final folded = app.projects.single['fold'];
    expect(folded, isTrue);
    final day = app.day;
    await t.tap(find.byTooltip('下周'));
    await t.pumpAndSettle();
    await _size(t, _split);
    await _size(t, _landscape);
    expect(app.day, day + 7);
    expect(app.projects.single['fold'], folded);
    await t.tap(find.byTooltip('新建项目或任务'));
    await t.pumpAndSettle();
    await t.tap(find.text('新建项目'));
    await t.pumpAndSettle();
    await t.enterText(find.byType(EditableText), '平板校核');
    for (final size in [_landscape, _portrait, _split]) {
      await _size(t, size, keyboard: 459);
      if (find.text('创建').evaluate().isEmpty) {
        await t.dragUntilVisible(
          find.text('创建'),
          find.byType(ListView).last,
          const Offset(0, -110),
          maxIteration: 8,
        );
        await t.pumpAndSettle();
      }
      await _reveal(t, '创建');
    }
    await t.tap(find.text('创建'));
    await _size(t, _landscape);
    expect(app.projects.where((e) => e['name'] == '平板校核'), hasLength(1));
  });
  testWidgets('平板大字倒数日和日程编辑跨窗口保留，保存与取消均可点击', (t) async {
    final app = await _start(t, scale: 2);
    app.showPage(6);
    await t.pumpAndSettle();
    await t.tap(find.text('课程答辩'));
    await t.pumpAndSettle();
    await t.enterText(find.byType(EditableText), '改后的答辩');
    for (final size in [_portrait, _split, _landscape]) {
      await _size(t, size, keyboard: 459);
      for (final label in ['保存', '取消']) {
        await _reveal(t, label);
      }
    }
    await t.tap(find.text('取消'));
    await _size(t, _landscape);
    expect(find.text('课程答辩'), findsOneWidget);
    app.showPage(0);
    await t.pumpAndSettle();
    final count = app.data.length;
    app.edit(app.fresh());
    await t.pumpAndSettle();
    await t.enterText(find.byType(EditableText).first, '保留日程标题');
    for (final size in [_portrait, _split, _landscape]) {
      await _size(t, size, keyboard: 459);
      expect(find.text('保留日程标题'), findsOneWidget);
      for (final label in ['保存', '取消']) {
        await _reveal(t, label);
      }
    }
    await t.tap(find.text('保存'));
    await _size(t, _landscape);
    expect(app.data, hasLength(count + 1));
    expect(app.data.where((e) => e['t'] == '保留日程标题'), hasLength(1));
  });
  testWidgets('合成助手预览跨分屏保留选择，取消不写，确认仅新增一次', (t) async {
    final app = await _start(t, scale: 2, assistant: _Preview());
    app.showPage(4);
    await t.pumpAndSettle();
    final count = app.data.length;
    for (final action in ['取消', '确认写入日历']) {
      await t.enterText(
        find.byWidgetPredicate((w) => w is EditableText && !w.readOnly),
        '安排分屏审核',
      );
      await t.pumpAndSettle();
      await t.tap(find.byTooltip('发送'));
      await t.pumpAndSettle();
      await _reveal(t, '全选');
      await t.tap(find.text('全选'));
      await t.pumpAndSettle();
      for (final size in [
        _portrait,
        _split,
        const Size(436, 914),
        _landscape,
      ]) {
        await _size(t, size);
        expect(find.text('已选 1 / 1'), findsOneWidget);
        await _reveal(t, action);
      }
      expect(app.data, hasLength(count));
      await t.tap(find.text(action));
      await t.pumpAndSettle();
      expect(app.data, hasLength(count + (action == '取消' ? 0 : 1)));
    }
    expect(app.data.where((e) => e['t'] == '分屏审核'), hasLength(1));
  });
  testWidgets('切换相同日程 ID 的账号后侧栏、搜索和助手均不复用前一个工作区', (t) async {
    final app = await _start(t);
    app.showPage(4);
    await t.pumpAndSettle();
    await t.enterText(find.byType(EditableText), '旧工作区未发送');
    app.showPage(2);
    await t.pumpAndSettle();
    await t.enterText(_key('find-note'), '风险');
    await t.pumpAndSettle();
    final next = _workspace();
    next['cloud'] = {
      'origin': 'https://example.invalid',
      'username': 'demo',
      'revision': 1,
      'digest': '0',
      'seq': 4,
    };
    next['notes'] = {};
    app.publishWorkspaceForTest(next, switchProfile: true);
    await t.pumpAndSettle();
    app.showPage(2);
    await t.pumpAndSettle();
    expect(find.textContaining('风险'), findsNothing);
    expect(find.textContaining('跟踪设备'), findsNothing);
    expect(_key('tablet-folders'), findsOneWidget);
    app.showPage(4);
    await t.pumpAndSettle();
    expect(find.text('旧工作区未发送'), findsNothing);
  });
  for (final scale in [1.0, 2.0]) {
    testWidgets('字号 $scale 横屏、竖屏与分屏各页面无布局异常', (t) async {
      final app = await _start(t, scale: scale);
      for (final page in [5, 1, 2, 8, 6, 0, 4, 3, 7]) {
        app.showPage(page);
        await t.pumpAndSettle();
        for (final size in [
          _landscape,
          _portrait,
          _split,
          const Size(760, 580),
        ]) {
          await _size(t, size);
          expect(app.page, page);
        }
        await _size(t, _landscape);
      }
    });
  }
}
