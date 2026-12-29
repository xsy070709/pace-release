import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';

const amount = ValueKey('reminder-amount');
const unit = ValueKey('reminder-unit');
const custom = ValueKey('reminder-custom');

Future<PaceState> launch(WidgetTester t, {File? file, Obj? initial}) async {
  t.view.devicePixelRatio = 1;
  t.view.physicalSize = const Size(390, 820);
  addTearDown(t.view.resetDevicePixelRatio);
  addTearDown(t.view.resetPhysicalSize);
  await t.pumpWidget(
    PaceApp(
      initial: initial ?? emptyCalendar(),
      store: file,
      time: () => DateTime(2026, 12, 25, 10),
    ),
  );
  await t.pumpAndSettle();
  return t.state<PaceState>(find.byType(PaceHome));
}

Future<void> tap(WidgetTester t, Finder item) async {
  for (var i = 0; i < 8 && item.evaluate().isEmpty; i++) {
    await t.drag(find.byType(ListView).last, const Offset(0, -200));
    await t.pumpAndSettle();
  }
  await t.ensureVisible(item.last);
  await t.pumpAndSettle();
  await t.tap(item.last);
  await t.pumpAndSettle();
}

Future<void> edit(WidgetTester t, PaceState app, Obj row) async {
  app.edit(row);
  await t.pumpAndSettle();
  await tap(t, find.text('重复与提醒'));
  await tap(t, find.byKey(custom));
}

Future<void> enter(WidgetTester t, String value, String label) async {
  await t.enterText(find.byKey(amount), value);
  await tap(t, find.byKey(unit));
  await tap(t, find.text(label));
  await tap(t, find.text('使用此时长'));
}

Future<void> save(WidgetTester t) async {
  await tap(t, find.text('保存'));
  await t.pump(const Duration(seconds: 6));
  await t.pumpAndSettle();
}

void main() {
  testWidgets('任务保存 90 分钟，重开文件后改到 1 天、1 周，再明确关闭', (t) async {
    final dir = Directory.systemTemp.createTempSync('pace-reminder-input-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/work.json');
    var app = await launch(t, file: file);
    Future<void> reopen(int expected) async {
      var done = false;
      final saving = app.saving.then((_) => done = true);
      for (var i = 0; !done && i < 200; i++) {
        await t.pump(const Duration(milliseconds: 10));
        await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
      }
      expect(done, isTrue);
      await saving;
      final initial = Obj.from(jsonDecode(file.readAsStringSync()));
      expect(initial['data'].single['rem'], expected);
      expect(initial, app.workspace);
      await t.pumpWidget(const SizedBox());
      app = await launch(t, file: file, initial: initial);
      expect(app.data.single['rem'], expected);
    }

    final fresh = {...app.fresh(task: true, schedule: false), 't': '提交课程报告'};
    await edit(t, app, fresh);
    await enter(t, '90', '分钟');
    expect(find.text('提前 90 分钟'), findsOneWidget);
    await save(t);
    await reopen(90);
    final id = app.data.single['id'];
    for (final n in [1, 7]) {
      await edit(t, app, app.data.single);
      await enter(t, '$n', '天');
      await save(t);
      await reopen(n * 1440);
      expect(app.data.single['id'], id);
    }
    await edit(t, app, app.data.single);
    expect(
      t
          .widget<EditableText>(
            find.descendant(
              of: find.byKey(amount),
              matching: find.byType(EditableText),
            ),
          )
          .controller
          .text,
      '7',
    );
    await tap(t, find.text('取消'));
    await tap(t, find.text('提前 10080 分钟'));
    await tap(t, find.text('不提醒'));
    await save(t);
    await reopen(0);
    expect(app.exportItems().single['reminder_minutes'], isNull);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('日程支持自定义小时，取消内层或放弃整个编辑都保留原值', (t) async {
    final app = await launch(t);
    await edit(t, app, {...app.fresh(), 't': '设计讨论', 'rem': 47});
    await enter(t, '2', '小时');
    await save(t);
    expect(app.data.single['rem'], 120);
    await edit(t, app, app.data.single);
    await t.enterText(find.byKey(amount), '180');
    await tap(t, find.text('取消'));
    expect(find.text('提前 120 分钟'), findsOneWidget);
    await tap(t, find.byKey(custom));
    await enter(t, '28', '天');
    expect(find.text('提前 40320 分钟'), findsOneWidget);
    await tap(t, find.text('取消'));
    expect(app.data.single['rem'], 120);
    expect(app.exportItems().single['reminder_minutes'], 120);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('空值、零、负数、小数、科学计数、超范围和溢出不截断，错误可修正', (t) async {
    final app = await launch(t);
    await edit(t, app, {...app.fresh(), 't': '答辩', 'rem': 0});
    for (final input in [
      '',
      '0',
      '-1',
      '+2',
      '1.5',
      '1e2',
      '40321',
      '99999999999999999999999999',
    ]) {
      await t.enterText(find.byKey(amount), input);
      await tap(t, find.text('使用此时长'));
      expect(find.textContaining('请输入 1 至 40320'), findsOneWidget);
      expect(app.data, isEmpty);
    }
    await enter(t, '673', '小时');
    expect(find.textContaining('请输入 1 至 672'), findsOneWidget);
    await enter(t, '29', '天');
    expect(find.textContaining('请输入 1 至 28'), findsOneWidget);
    await enter(t, ' 28 ', '天');
    await save(t);
    expect(app.data.single['rem'], 40320);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('旧的非预设值不丢，等值自定义不产生重复选项', (t) async {
    final app = await launch(t);
    await edit(t, app, {...app.fresh(), 't': '保留记录', 'rem': 47});
    await tap(t, find.text('取消'));
    await save(t);
    expect(app.data.single['rem'], 47);
    await edit(t, app, app.data.single);
    await enter(t, '1', '小时');
    await tap(t, find.text('提前 60 分钟'));
    for (final minute in [15, 30, 60]) {
      expect(find.text('提前 $minute 分钟'), findsWidgets);
    }
    await tap(t, find.text('提前 15 分钟'));
    await save(t);
    expect(app.data.single['rem'], 15);
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox());
  });
  testWidgets('小屏弹出键盘时可滚动输入和关闭', (t) async {
    final app = await launch(t);
    t.view.physicalSize = const Size(320, 568);
    addTearDown(t.view.resetViewInsets);
    await edit(t, app, {...app.fresh(), 't': '讲座'});
    t.view.viewInsets = const FakeViewPadding(bottom: 230);
    await t.pumpAndSettle();
    await t.enterText(find.byKey(amount), '90');
    await tap(t, find.text('使用此时长'));
    t.view.resetViewInsets();
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);
    await save(t);
    expect(app.data.single['rem'], 90);
    await t.pumpWidget(const SizedBox());
  });
}
