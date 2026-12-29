import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';

Future<void> wait(WidgetTester t, bool Function() ready) async {
  for (int i = 0; i < 600; i++) {
    await t.pump(const Duration(milliseconds: 20));
    if (ready()) {
      await t.pump(const Duration(milliseconds: 400));
      return;
    }
    await t.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 4)),
    );
  }
  fail('未等到预期状态');
}

File temp() {
  final directory = Directory.systemTemp.createTempSync('pace-manual-');
  addTearDown(() => directory.deleteSync(recursive: true));
  return File('${directory.path}/pace.json');
}

Future<PaceState> launch(WidgetTester t, File file, {Obj? initial}) async {
  await t.pumpWidget(PaceApp(initial: initial ?? emptyCalendar(), store: file));
  await t.pumpAndSettle();
  return t.state<PaceState>(find.byType(PaceHome));
}

Future<void> tapFinder(WidgetTester t, Finder finder) async {
  await t.ensureVisible(finder.last);
  await t.pumpAndSettle();
  await t.tap(finder.last);
  await t.pumpAndSettle();
}

Future<void> tap(WidgetTester t, String text) => tapFinder(t, find.text(text));

Future<void> confirmSheet(WidgetTester t, PaceState s, Obj row) async {
  s.detail(row);
  await t.pumpAndSettle();
  await tapFinder(t, find.byTooltip(row['task'] == true ? '删除任务' : '删除日程'));
}

Obj project(PaceState s, int id) => {
  'idx': id,
  'name': '示例项目',
  'start': s.today,
  'end': s.today + 3,
  'groups': ['第一组', '第二组'],
  'visible': true,
  'fold': false,
  'c': 'rose',
};

// Keep MediaQuery and the layout constraints in sync, including on Windows
// where a width of 720 or more reserves space for the desktop sidebar.
void setViewport(WidgetTester t, Size size) {
  t.view.devicePixelRatio = 1;
  t.view.physicalSize = size;
  addTearDown(t.view.resetPhysicalSize);
  addTearDown(t.view.resetDevicePixelRatio);
}

void main() {
  for (final priority in <int?>[null, 1, 5]) {
    testWidgets('查看待安排任务，重要性${priority ?? '缺省'}时仅展示不写回', (t) async {
      final file = temp();
      final s = await launch(t, file);
      final task = {
        ...s.fresh(task: true, schedule: false),
        'id': ++s.seq,
        't': '跨端同步的任务',
      };
      if (priority == null) {
        task.remove('priority');
      } else {
        task['priority'] = priority;
      }
      s.data.add(task);
      final original = jsonEncode(task);

      s.detail(task);
      await t.pumpAndSettle();

      expect(find.textContaining('重要性 ${priority ?? 3} 级'), findsOneWidget);
      expect(jsonEncode(s.data.single), original);
      expect(file.existsSync(), isFalse);
    });
  }

  for (final (size, keyboard) in [
    (const Size(400, 800), 0.0),
    (const Size(660, 360), 136.0),
  ]) {
    testWidgets('项目创建可滚动至导航栏和键盘上方 $size', (t) async {
      setViewport(t, size);
      const navigation = 48.0;
      t.view.viewPadding = const FakeViewPadding(bottom: navigation);
      t.view.padding = const FakeViewPadding(bottom: navigation);
      addTearDown(t.view.resetViewPadding);
      addTearDown(t.view.resetPadding);
      addTearDown(t.view.resetViewInsets);
      await t.pumpWidget(PaceApp(initial: emptyCalendar()));
      final s = t.state<PaceState>(find.byType(PaceHome));
      s.showPage(1);
      await t.pumpAndSettle();
      s.addProject();
      await t.pumpAndSettle();
      await t.enterText(find.byType(TextField).last, '移动端测试项目');
      if (keyboard > 0) {
        t.view.padding = const FakeViewPadding();
        t.view.viewInsets = FakeViewPadding(bottom: keyboard);
      }
      await t.pumpAndSettle();
      final create = find.widgetWithText(FilledButton, '创建');
      if (keyboard > 0) {
        await t.drag(find.byType(ListView).last, const Offset(0, -280));
        await t.pumpAndSettle();
      }
      await t.ensureVisible(create);
      await t.pumpAndSettle();
      expect(
        t.getRect(create).bottom,
        lessThanOrEqualTo(size.height - (keyboard > 0 ? keyboard : navigation)),
      );
      await t.tap(create);
      await t.pumpAndSettle();
      expect(s.projects.single['name'], '移动端测试项目');
    });
  }

  testWidgets('390 宽启动使用窄屏概览，工具栏可操作', (t) async {
    setViewport(t, const Size(390, 844));
    final s = await launch(t, temp());
    expect(MediaQuery.sizeOf(s.context), const Size(390, 844));
    expect(s.wide, isFalse);
    expect(find.byTooltip('搜索日程与任务').hitTestable(), findsOneWidget);
  });

  testWidgets('手机窄屏：取消不写入，按编号删除同名日程，重启后只保留另一天', (t) async {
    final f = temp();
    var s = await launch(t, f);
    // Exercise the narrow calendar separately from the overview startup.
    s.showPage(0);
    setViewport(t, const Size(390, 844));
    await t.pumpAndSettle();
    expect(MediaQuery.sizeOf(s.context), const Size(390, 844));
    expect(s.wide, isFalse);
    for (int i = 0; i < 2; i++) {
      s.data.add({...s.fresh(), 'id': ++s.seq, 't': '周会', 'd': s.today + i});
    }
    await confirmSheet(t, s, s.data.first);
    expect(find.textContaining(ymd(s.today)), findsWidgets);
    await tap(t, '取消');
    expect(s.data, hasLength(2));
    expect(f.existsSync(), isFalse);
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pumpAndSettle();
    await confirmSheet(t, s, s.data.last);
    expect(find.textContaining(ymd(s.today + 1)), findsWidgets);
    await tap(t, '确认删除');
    await wait(t, () => s.data.length == 1);
    await t.pumpWidget(const SizedBox());
    t.view.resetPhysicalSize();
    t.view.resetDevicePixelRatio();
    s = await launch(t, f, initial: jsonDecode(f.readAsStringSync()));
    expect(s.data.single['d'], s.today);
    expect(s.seq, 2);
  });
  testWidgets('未排期任务可从详情删除，编辑入口只对已存事项显示', (t) async {
    final s = await launch(t, temp());
    final row = {
      ...s.fresh(task: true, schedule: false),
      'id': ++s.seq,
      't': '准备资料',
    };
    s.data.add(row);
    s.edit(row);
    await t.pumpAndSettle();
    expect(find.byTooltip('删除任务'), findsOneWidget);
    await tap(t, '取消');
    await confirmSheet(t, s, row);
    expect(find.text('未排期'), findsWidgets);
    await tap(t, '确认删除');
    await wait(t, () => s.data.isEmpty);
  });
  for (final range in ['仅此次', '此次及以后', '整个系列']) {
    testWidgets('重复事项 $range 按原始槽位处理移动例外', (t) async {
      final s = await launch(t, temp());
      for (int i = 0; i < 3; i++) {
        s.data.add({
          ...s.fresh(),
          'id': ++s.seq,
          't': '例会',
          'series': 11,
          'rep': '每天',
          'until': s.today + 2,
          'd': s.today + (i == 1 ? 5 : i),
          if (i == 1) 'seriesDay': s.today + 1,
        });
      }
      await confirmSheet(t, s, s.data[1]);
      if (range != '仅此次') {
        await tap(t, '仅此次');
        await tap(t, range);
      }
      await tap(t, '确认删除');
      await wait(t, () => s.data.length < 3);
      expect(
        s.data.map((r) => r['id']),
        range == '仅此次'
            ? [1, 3]
            : range == '整个系列'
            ? []
            : [1],
      );
      if (range == '此次及以后') expect(s.data.first['until'], s.today);
    });
  }
  testWidgets('宽屏项目改名与说明落盘，重启后按 ID 解绑，不改同名项目', (t) async {
    setViewport(t, const Size(1200, 800));
    final f = temp();
    var s = await launch(t, f);
    expect(MediaQuery.sizeOf(s.context), const Size(1200, 800));
    s.projects.addAll([project(s, 7), project(s, 8)]);
    for (final p in [7, 8]) {
      s.data.add({
        ...s.fresh(task: true),
        'id': ++s.seq,
        't': '待办',
        'p': p,
        'group': 1,
      });
    }
    s.data.add({...s.fresh(), 'id': ++s.seq, 't': '例会', 'p': 8, 'group': 1});
    s.showPage(1);
    await t.pumpAndSettle();
    await tapFinder(t, find.byTooltip('项目操作'));
    await tap(t, '编辑项目');
    await t.enterText(find.byType(TextFormField).first, '新项目');
    await t.enterText(find.byType(TextFormField).last, '里程碑');
    await tapFinder(t, find.byTooltip('蓝色'));
    await tap(t, '保存');
    await wait(t, () => s.projects.last['name'] == '新项目');
    await t.pumpWidget(const SizedBox());
    s = await launch(t, f, initial: jsonDecode(f.readAsStringSync()));
    expect(s.projects.last, {
      ...project(s, 8),
      'name': '新项目',
      'description': '里程碑',
      'c': 'blueP',
    });
    s.showPage(1);
    await t.pumpAndSettle();
    await tapFinder(t, find.byTooltip('项目操作'));
    await tap(t, '删除项目');
    expect(find.textContaining('1 条任务和 1 条日程'), findsOneWidget);
    await tap(t, '确认删除');
    await wait(t, () => s.projects.length == 1);
    expect(s.projects.single['idx'], 7);
    expect(s.nextProjectId, greaterThan(8));
    expect(s.data.map((r) => r['p']), [7, 0, 0]);
    expect(s.data.map((r) => r['group']), [1, 0, 0]);
    expect(jsonDecode(f.readAsStringSync())['data'], s.data);
    expect(s.undo, isNull);
  });
  for (final mode in ['切换账号', '并发修改', '写入失败', '待核实的系统写入', '保留系统映射']) {
    testWidgets('删除保护 · $mode', (t) async {
      final f = temp();
      final s = await launch(t, f);
      final row = {...s.fresh(), 'id': ++s.seq, 't': '外部会议', 'device_uid': 'a'};
      s.data.add(row);
      s.deviceCalendars['cal'] = {
        'a': {'base': {}, if (mode != '待核实的系统写入') 'id': 'source'},
      };
      final mapping = jsonEncode(s.deviceCalendars);
      await confirmSheet(t, s, row);
      expect(find.textContaining('已关联系统日历'), findsOneWidget);
      if (mode == '切换账号') {
        s.invalidateSessionForTest();
        await t.pumpAndSettle();
        expect(find.text('确认删除'), findsNothing);
      } else {
        if (mode == '并发修改') row['t'] = '较新版本';
        if (mode == '写入失败') Directory('${f.path}.tmp').createSync();
        await tap(t, '确认删除');
        if (mode == '写入失败')
          await wait(
            t,
            () => find.textContaining('本机保存失败').evaluate().isNotEmpty,
          );
      }
      if (mode == '保留系统映射') {
        await wait(t, () => s.data.isEmpty);
        expect(
          jsonDecode(f.readAsStringSync())['deviceCalendars'],
          s.deviceCalendars,
        );
      } else {
        expect(s.data.single, row);
        expect(f.existsSync(), isFalse);
      }
      expect(jsonEncode(s.deviceCalendars), mapping);
    });
  }
}
