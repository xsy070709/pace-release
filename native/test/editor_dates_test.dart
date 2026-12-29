import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';

Future<PaceState> launch(WidgetTester tester) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(390, 820);
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(tester.view.resetPhysicalSize);
  await tester.pumpWidget(
    PaceApp(initial: emptyCalendar(), time: () => DateTime(2026, 12, 31, 10)),
  );
  await tester.pumpAndSettle();
  return tester.state<PaceState>(find.byType(PaceHome));
}

Future<void> save(WidgetTester t) async {
  for (var i = 0; i < 6 && find.text('保存').evaluate().isEmpty; i++) {
    await t.drag(find.byType(ListView).last, const Offset(0, -280));
    await t.pumpAndSettle();
  }
  final button = find.text('保存').last;
  await t.ensureVisible(button);
  await t.tap(button);
  await t.pumpAndSettle();
}

Finder field(String hint) => find.byWidgetPredicate(
  (w) => w is TextField && w.decoration?.hintText == hint,
);

void main() {
  testWidgets('选择全天结束日只在保存时加一天，月历、日程单和概览读取同一事项', (t) async {
    final app = await launch(t);
    app.edit({...app.fresh(), 't': '冬假', 'd': 24});
    await t.pumpAndSettle();
    await t.tap(find.byKey(const ValueKey('event-all-day')));
    await t.pumpAndSettle();
    await t.tap(find.text('2026-12-24').last);
    await t.pumpAndSettle();
    final dialog = find.byType(DatePickerDialog);
    await t.tap(find.descendant(of: dialog, matching: find.text('31')));
    await t.pumpAndSettle();
    await t.tap(find.descendant(of: dialog, matching: find.text('确定')));
    await t.pumpAndSettle();
    await save(t);
    expect(app.data.single['endDay'], 32);
    expect(app.exportItems().single['end'], '2027-01-01');
    for (final view in [1, 4]) {
      app.go(view, 31);
      await t.pumpAndSettle();
      expect(find.text('冬假'), findsWidgets);
    }
    app.showPage(5);
    await t.pumpAndSettle();
    expect(find.text('冬假'), findsOneWidget);
    expect(find.text('全天至 2026-12-31'), findsOneWidget);
    app.openNotes(app.data.single['id']);
    await t.pumpAndSettle();
    expect(find.text('冬假'), findsOneWidget);
    expect(find.text('全天至 2026-12-31'), findsOneWidget);
  });

  testWidgets('手动创建单日全天，重开后仍显示含尾日，无虚构的时分', (t) async {
    final app = await launch(t);
    app.edit(app.fresh());
    await t.pumpAndSettle();
    await t.enterText(field('标题'), '休假');
    const toggle = ValueKey('event-all-day');
    await t.tap(find.byKey(toggle));
    await t.pumpAndSettle();
    expect(field('开始'), findsNothing);
    await save(t);
    final row = app.data.single;
    expect(row['d'], 31);
    expect(row['endDay'], 32);
    expect(row.containsKey('s'), isFalse);
    expect(row.containsKey('e'), isFalse);
    expect(app.exportItems().single['end'], '2027-01-01');
    app.edit(row);
    await t.pumpAndSettle();
    expect(find.text('结束日期（含）'), findsOneWidget);
    expect(find.text('2026-12-31'), findsNWidgets(2));
    await t.tap(find.byKey(toggle));
    await t.pumpAndSettle();
    await save(t);
    expect(isTimed(app.data.single), isTrue);
    expect(app.data.single.containsKey('endDay'), isFalse);
  });

  testWidgets('23:30 快捷一小时跨年，重开保存不截断时长也不移动截止', (t) async {
    final app = await launch(t);
    final task = {
      ...app.fresh(task: true),
      't': '夜班',
      'device_uid': 'synthetic',
    };
    app.edit(task);
    await t.pumpAndSettle();
    await t.enterText(field('开始'), '2330');
    await t.tap(find.text('60 分钟').first);
    await t.pumpAndSettle();
    expect(find.text('2027-01-01'), findsOneWidget);
    await save(t);
    app.edit(app.data.single);
    await t.pumpAndSettle();
    expect(t.widget<TextField>(field('结束')).controller!.text, '00:30');
    await save(t);
    final e = app.data.single;
    expect([e['d'], e['s'], e['e']], [31, 1410, 1470]);
    expect(e['due'], task['due']);
    expect(e['device_uid'], 'synthetic');
    expect(app.exportItems().map((i) => i['type']), ['event', 'task']);
    expect(app.events(32).single, same(e));
  });

  testWidgets('跨年多日全天按周重复，所有实例保留相同跨度，截止独立偏移', (t) async {
    final app = await launch(t);
    final task =
        app.fresh(task: true)
          ..remove('s')
          ..remove('e');
    app.edit({
      ...task,
      't': '值班',
      'all_day': true,
      'endDay': 34,
      'rep': '每周',
      'until': 45,
    });
    await t.pumpAndSettle();
    await save(t);
    expect(app.data.map((e) => e['d']), [31, 38, 45]);
    expect(app.data.map((e) => e['endDay']), [34, 41, 48]);
    expect(app.data.map((e) => e['due']), [45720, 55800, 65880]);
    expect(app.data.map((e) => e['series']).toSet(), hasLength(1));
    expect(app.events(33), hasLength(1));
    expect(app.events(34), isEmpty);
  });

  testWidgets('助手日期写回与导出互逆，跨日第三项冲突使整批不写入', (t) async {
    final app = await launch(t);
    Obj add(String a, String b, {bool allDay = false}) => {
      'kind': 'add',
      'after': {
        'type': 'event',
        'uid': 'new',
        'title': '合成日程',
        'all_day': allDay,
        'start': a,
        'end': b,
      },
    };
    app.applyPreview([
      add('2026-12-31', '2027-01-03', allDay: true),
      add('2026-12-31T15:00:00Z', '2026-12-31T17:00:00Z'),
      add('2026-12-31T16:30:00Z', '2026-12-31T17:30:00Z'),
    ]);
    await t.pumpAndSettle();
    expect(app.events(32), hasLength(3));
    final exported = app.exportItems();
    expect(describeItem(exported.first), contains('2027-01-02'));
    expect(exported.first['end'], '2027-01-03');
    expect(exported[1]['end'], '2026-12-31T17:00:00Z');
    final before = jsonEncode(app.data);
    expect(
      () => app.applyPreview([
        add('2027-01-04', '2027-01-05', allDay: true),
        add('2026-12-31T16:45:00Z', '2026-12-31T17:00:00Z'),
      ]),
      throwsFormatException,
    );
    expect(jsonEncode(app.data), before);
    expect(app.seq, 3);
    app.applyPreview([
      {
        'kind': 'move',
        'after': {
          ...exported.first,
          'all_day': false,
          'start': '2026-12-31T17:00:00Z',
          'end': '2026-12-31T18:00:00Z',
        },
      },
    ]);
    expect(app.data.first.containsKey('endDay'), isFalse);
    expect(app.data.first['s'], 60);
    expect(app.exportItems().first['uid'], exported.first['uid']);
    await t.pumpAndSettle();
  });
}
