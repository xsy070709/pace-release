import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';

void main() {
  testWidgets('只汇总原任务，离线排序、详情完成和已完成筛选', (t) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(390, 840);
    addTearDown(t.view.resetDevicePixelRatio);
    addTearDown(t.view.resetPhysicalSize);
    await t.pumpWidget(
      PaceApp(initial: emptyCalendar(), time: () => DateTime(2026, 12, 31, 12)),
    );
    final app = t.state<PaceState>(find.byType(PaceHome));
    final day = app.today * 1440;
    void add(String name, int due, {bool task = true, bool done = false}) {
      app.data.add({
        ...app.fresh(task: task, schedule: !task),
        't': name,
        'id': ++app.seq,
        'due': due,
        'remark': '原备注',
        'done': done,
      });
    }

    add('明天交', day + 1450);
    add('上午交', day + 600);
    add('今晚交', day + 1260);
    add('昨天交', day - 10);
    add('下午交', day + 780);
    add('普通日程', day, task: false);
    add('没有截止日期', 0);
    add('上周已交', day - 8000, done: true);
    app.countdowns.add({'title': '新年', 'day': app.today + 1});
    final before = jsonEncode(app.workspace);
    app.showPage(6);
    await t.pumpAndSettle();
    expect(find.text('新年'), findsOneWidget);
    await t.tap(find.widgetWithText(Tab, '截止日期'));
    await t.pumpAndSettle();
    expect(jsonEncode(app.workspace), before);
    final titles = ['昨天交', '上午交', '下午交', '今晚交', '明天交'];
    for (var i = 1; i < titles.length; i++) {
      expect(
        t.getTopLeft(find.text(titles[i])).dy,
        greaterThan(t.getTopLeft(find.text(titles[i - 1])).dy),
      );
    }
    for (final name in ['上周已交', '普通日程', '没有截止日期', '新年']) {
      expect(find.text(name), findsNothing);
    }
    expect(find.text('已逾期 2 小时'), findsOneWidget);
    expect(find.text('已逾期 12 小时 10 分钟'), findsOneWidget);
    expect(find.text('还剩 1 小时'), findsOneWidget);
    expect(find.text('还剩 9 小时'), findsOneWidget);
    expect(find.text('还剩 12 小时 10 分钟'), findsOneWidget);
    expect(find.text('2027-01-01 00:10'), findsOneWidget);
    await t.tap(find.text('上午交'));
    await t.pumpAndSettle();
    expect(find.text('原备注'), findsOneWidget);
    await t.tap(find.text('标为完成'));
    await t.pumpAndSettle();
    expect(app.byId(2)!['done'], isTrue);
    expect(find.text('上午交'), findsNothing);
    await t.tap(find.text('已完成'));
    await t.pumpAndSettle();
    expect(find.text('上午交'), findsOneWidget);
    expect(find.text('上周已交'), findsOneWidget);
    expect(find.text('下午交'), findsNothing);
    expect(app.countdowns.length, 1);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('跨午夜、同日到期、长标题、更新和移除后重新取数', (t) async {
    var time = DateTime(2026, 12, 31, 23, 59);
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(390, 820);
    addTearDown(t.view.resetDevicePixelRatio);
    addTearDown(t.view.resetPhysicalSize);
    await t.pumpWidget(PaceApp(initial: emptyCalendar(), time: () => time));
    final app = t.state<PaceState>(find.byType(PaceHome));
    final item = {
      ...app.fresh(task: true, schedule: false),
      't': '跨年任务' * 25,
      'id': ++app.seq,
      'due': (app.today + 1) * 1440 + 1,
    };
    app.data.add(item);
    app.showPage(6);
    t.view.physicalSize = const Size(320, 650);
    await t.pumpAndSettle();
    await t.tap(find.widgetWithText(Tab, '截止日期'));
    await t.pumpAndSettle();
    expect(find.text('还剩 2 分钟'), findsOneWidget);
    time = DateTime(2027, 1, 1);
    await t.pump(const Duration(seconds: 1));
    expect(find.text('还剩 1 分钟'), findsOneWidget);
    time = DateTime(2027, 1, 1, 0, 0, 18);
    await t.pump(const Duration(seconds: 1));
    expect(find.text('还剩 42 秒'), findsOneWidget);
    time = DateTime(2027, 1, 1, 0, 1);
    await t.pump(const Duration(seconds: 1));
    expect(find.text('到期'), findsOneWidget);
    time = DateTime(2027, 1, 1, 0, 2);
    await t.pump(const Duration(seconds: 1));
    expect(find.text('已逾期 1 分钟'), findsOneWidget);
    app.data = [
      {...item, 'due': app.stamp + 3 * 1440},
    ];
    app.changed();
    await t.pumpAndSettle();
    expect(find.text('还剩 3 天'), findsOneWidget);
    app.data.clear();
    app.changed();
    await t.pumpAndSettle();
    expect(find.text('暂无待截止任务'), findsOneWidget);
    expect(app.countdowns, isEmpty);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('各任务入口共用倒计时，详情弹窗在同一分钟内刷新', (t) async {
    var time = DateTime(2026, 12, 15, 9);
    await t.pumpWidget(PaceApp(initial: emptyCalendar(), time: () => time));
    final app = t.state<PaceState>(find.byType(PaceHome));
    final task = {
      ...app.fresh(task: true, schedule: false),
      'id': ++app.seq,
      't': '交稿',
      'due': app.stamp + 1,
    };
    app.data.add(task);
    for (final (offset, expected) in [
      (12 * 1440, '还剩 12 天'),
      (7 * 1440, '还剩 7 天'),
      (2 * 1440 + 360, '还剩 2 天 6 小时'),
      (205, '还剩 3 小时 25 分钟'),
      (28, '还剩 28 分钟'),
      (-135, '已逾期 2 小时 15 分钟'),
    ]) {
      expect(app.deadlineLabel({...task, 'due': app.stamp + offset}), expected);
    }
    expect(app.deadlineLabel({...task, 'done': true}), '已完成');
    for (final page in [8, 3, 5, 8]) {
      app.showPage(page);
      await t.pumpAndSettle();
      expect(find.textContaining('还剩 1 分钟'), findsWidgets);
    }
    await t.tap(find.text('交稿'));
    await t.pumpAndSettle();
    time = time.add(const Duration(seconds: 1));
    await t.pump(const Duration(seconds: 1));
    expect(find.text('还剩 59 秒'), findsNWidgets(2));
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('从截止列表改期后重排，保留原任务 ID 和备注', (t) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(1100, 1400);
    addTearDown(t.view.resetDevicePixelRatio);
    addTearDown(t.view.resetPhysicalSize);
    await t.pumpWidget(
      PaceApp(initial: emptyCalendar(), time: () => DateTime(2026, 12, 15, 9)),
    );
    final app = t.state<PaceState>(find.byType(PaceHome));
    for (final title in ['早期草稿', '下一项']) {
      final i = ++app.seq;
      app.data.add({
        ...app.fresh(task: true, schedule: false),
        'id': i,
        't': title,
        'due': (app.today + i) * 1440 + 630,
        'remark': '待核对',
      });
    }
    app.showPage(6);
    await t.pumpAndSettle();
    Future<void> tap(String label) async {
      final button = find.text(label).last;
      await t.ensureVisible(button);
      await t.pumpAndSettle();
      await t.tap(button);
      await t.pumpAndSettle();
    }

    await t.tap(find.widgetWithText(Tab, '截止日期'));
    await t.pumpAndSettle();
    await tap('早期草稿');
    await tap('编辑');
    await tap('2026-12-16 10:30');
    await tap('19');
    await tap('确定');
    await tap('确定');
    await tap('保存');
    expect(app.byId(1)!['due'], dayOf('2026-12-19') * 1440 + 630);
    expect(app.byId(1)!['remark'], '待核对');
    expect(app.data.length, 2);
    expect(app.countdowns, isEmpty);
    expect(
      t.getTopLeft(find.text('早期草稿')).dy,
      greaterThan(t.getTopLeft(find.text('下一项')).dy),
    );
    await t.pumpWidget(const SizedBox());
  });
}
