import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';

Finder _field(String hint) => find.byWidgetPredicate(
  (w) => w is TextField && w.decoration?.hintText == hint,
);

Future<PaceState> _launch(WidgetTester tester) async {
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(tester.view.resetPhysicalSize);
  tester.view.physicalSize = const Size(390, 820);
  final initial = jsonDecode(
    File('test/fixtures/sample.json').readAsStringSync(),
  );
  await tester.pumpWidget(
    PaceApp(initial: initial, time: () => DateTime(2026, 12, 23, 10, 50)),
  );
  await tester.pumpAndSettle();
  final state = tester.state<PaceState>(find.byType(PaceHome));
  state.showPage(0);
  await tester.pumpAndSettle();
  return state;
}

Future<void> _save(WidgetTester tester) async {
  for (var i = 0; i < 8 && find.text('保存').evaluate().isEmpty; i++) {
    await tester.drag(find.byType(ListView).last, const Offset(0, -300));
    await tester.pumpAndSettle();
  }
  await tester.ensureVisible(find.text('保存').last);
  await tester.tap(find.text('保存').last);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('每月跳过不存在的日期，改整组不改变原有编号和关联任务截止日', (tester) async {
    final state = await _launch(tester);
    final start = num(2027, 0, 31);
    final end = num(2027, 4, 31);
    final first = state.fresh(task: true);
    first.addAll({
      't': '检查月报',
      'rep': '每月',
      'until': end,
      'd': start,
      's': 420,
      'e': 480,
      'due': start * 1440 + 540,
    });
    state.edit(first);
    await tester.pumpAndSettle();
    await _save(tester);
    List<Obj> series() => state.data.where((e) => e['t'] == '检查月报').toList();
    final prior = series();
    expect(prior.map((e) => e['d']), [start, num(2027, 2, 31), end]);
    state.confirmSeries({...prior[1], 'd': prior[1]['d'] + 5});
    await tester.pumpAndSettle();
    await tester.tap(find.text('仅此次'));
    await tester.pumpAndSettle();
    final moved = state.byId(prior[1]['id'])!;
    expect(moved['due'], prior[1]['due']);
    state.confirmSeries({...moved, 's': 600, 'e': 660});
    await tester.pumpAndSettle();
    await tester.tap(find.text('整个系列'));
    await tester.pumpAndSettle();
    expect(series().map((e) => e['id']), prior.map((e) => e['id']));
    expect(series().map((e) => e['s']), everyElement(600));
    expect(
      series().map((e) => e['due']),
      prior.map((e) => e['d'] * 1440 + 540),
    );
  });

  testWidgets('年、月和日程单可以切换并打开日程', (tester) async {
    final state = await _launch(tester);
    await tester.tap(find.text('年'));
    await tester.pumpAndSettle();
    expect(state.v, 0);
    await tester.tap(find.text('12月').last);
    await tester.pumpAndSettle();
    expect(state.v, 1);
    expect(find.text('12月1日 · 周二'), findsOneWidget);
    await tester.tap(find.text('今天'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('日程单'));
    await tester.pumpAndSettle();
    expect(state.v, 4);
    expect(find.text('原型评审'), findsOneWidget);
    await tester.tap(find.text('原型评审'));
    await tester.pumpAndSettle();
    expect(find.text('编辑'), findsOneWidget);
  });

  testWidgets('新建日程写入标题和时间，重复编辑保持另一端时间', (tester) async {
    final state = await _launch(tester);
    await tester.tap(find.text('+ 新建日程'));
    await tester.pumpAndSettle();
    await tester.enterText(_field('标题'), '评审复盘');
    await tester.enterText(_field('开始'), '1145');
    await tester.enterText(_field('结束'), '1230');
    await _save(tester);
    final created = state.data.singleWhere((e) => e['t'] == '评审复盘');
    expect(created['s'], 705);
    expect(created['e'], 750);

    // The event card accepts two successive taps to reopen the editor.
    await tester.ensureVisible(find.byKey(ValueKey('event-${created['id']}')));
    await tester.tap(find.byKey(ValueKey('event-${created['id']}')));
    await tester.pump(const Duration(milliseconds: 30));
    await tester.tap(find.byKey(ValueKey('event-${created['id']}')));
    await tester.pumpAndSettle();
    expect(find.text('编辑事项'), findsOneWidget);
    await tester.enterText(_field('标题'), '评审复盘调整');
    await _save(tester);
    final updated = state.data.singleWhere((e) => e['id'] == created['id']);
    expect(updated['t'], '评审复盘调整');
    expect(updated['s'], 705);
    expect(updated['e'], 750);
  });

  testWidgets('编辑重复事项时仅此次不会修改其他日期', (tester) async {
    final state = await _launch(tester);
    final first = state.fresh();
    first.addAll({
      't': '重复实验',
      's': 420,
      'e': 480,
      'rep': '每天',
      'until': state.day + 2,
    });
    state.edit(first);
    await tester.pumpAndSettle();
    await _save(tester);
    final series = state.data.where((e) => e['t'] == '重复实验').toList();
    expect(series.length, 3);
    expect(series.map((e) => e['d']).toSet().length, 3);
    final target = series[1];
    final original = jsonEncode(state.data);
    state.edit(target);
    await tester.pumpAndSettle();
    await tester.enterText(_field('标题'), '单次调整');
    await _save(tester);
    expect(find.text('应用到哪些日程？'), findsOneWidget);
    await tester.tap(find.text('仅此次'));
    await tester.pumpAndSettle();
    expect(state.data.where((e) => e['t'] == '单次调整').length, 1);
    expect(state.data.where((e) => e['t'] == '重复实验').length, 2);
    final adjusted = state.byId(target['id'])!;
    expect(adjusted['series'], target['series']);
    expect(adjusted['rep'], '每天');
    await tester.tap(find.text('撤销'));
    await tester.pumpAndSettle();
    expect(jsonEncode(state.data), original);
    // Re-open the final occurrence, whose start equals the repeat end date.
    state.edit(state.byId(series.last['id'])!);
    await tester.pumpAndSettle();
    await tester.enterText(_field('标题'), '整组调整');
    await _save(tester);
    await tester.tap(find.text('整个系列'));
    await tester.pumpAndSettle();
    final updated = state.data.where((e) => e['t'] == '整组调整');
    expect(updated.map((e) => e['d']), series.map((e) => e['d']));
    expect(updated.map((e) => e['series']).toSet(), hasLength(1));
    expect(state.data.where((e) => e['t'] == '重复实验'), isEmpty);
  });

  for (final undo in [false, true]) {
    testWidgets('拖动中间一次跨日，${undo ? "撤销再" : ""}整组编辑不丢失、不重复', (tester) async {
      final state = await _launch(tester);
      final first = state.day + 7;
      final id = ++state.seq;
      final rest = jsonEncode(state.data);
      for (var i = 0; i < 3; i++) {
        state.data.add({
          ...state.fresh(),
          't': '合成实验',
          'd': first + i,
          's': 420,
          'e': 480,
          'rep': '每天',
          'until': first + 2,
          'id': ++state.seq,
          'series': id,
        });
      }
      final target = state.data[state.data.length - 2];
      final original = jsonEncode(state.data);
      state.confirmSeries({...target, 'd': first + 8, 's': 540, 'e': 600});
      await tester.pumpAndSettle();
      await tester.tap(find.text('仅此次'));
      await tester.pumpAndSettle();
      final moved = state.byId(target['id'])!;
      expect(moved['series'], id);
      expect(moved['d'], first + 8);
      expect(state.data.where((e) => e['series'] == id), hasLength(3));
      if (undo) {
        await tester.tap(find.text('撤销'));
        await tester.pumpAndSettle();
        expect(jsonEncode(state.data), original);
      }
      state.confirmSeries({...state.byId(target['id'])!, 's': 600, 'e': 660});
      await tester.pumpAndSettle();
      await tester.tap(find.text('整个系列'));
      await tester.pumpAndSettle();
      final updated = state.data.where((e) => e['t'] == '合成实验');
      expect(updated.map((e) => e['d']), [first, first + 1, first + 2]);
      expect(updated.map((e) => e['s']), everyElement(600));
      expect(updated.map((e) => e['series']).toSet(), hasLength(1));
      expect(
        jsonEncode(state.data.where((e) => e['t'] != '合成实验').toList()),
        rest,
      );
    });
  }

  testWidgets('拆分以原日期为界，早期整组编辑不再补出后半段，冲突时原样保留', (tester) async {
    final state = await _launch(tester);
    final first = state.day + 7;
    final id = ++state.seq;
    for (var i = 0; i < 4; i++) {
      state.data.add({
        ...state.fresh(),
        't': '合成事项',
        'd': first + i,
        's': 420,
        'e': 480,
        'id': ++state.seq,
        'rep': '每天',
        'until': first + 3,
        'series': id,
      });
    }
    final middle = state.data[state.data.length - 2];
    Future<void> choose(Obj changed, String scope) async {
      state.confirmSeries(changed);
      await tester.pumpAndSettle();
      await tester.tap(find.text(scope));
      await tester.pumpAndSettle();
    }

    await choose({...middle, 'd': first - 1}, '仅此次');
    await choose({...state.byId(middle['id'])!, 's': 600, 'e': 660}, '此次及以后');
    final early = state.data.firstWhere((e) => e['series'] == id);
    await choose({...early, 's': 480, 'e': 540}, '整个系列');
    final grouped =
        state.data.where((e) => e['t'] == '合成事项').toList()
          ..sort((a, b) => (a['d'] as int).compareTo(b['d']));
    expect(grouped.map((e) => e['d']), [
      first,
      first + 1,
      first + 2,
      first + 3,
    ]);
    expect(grouped.map((e) => e['s']), [480, 480, 600, 600]);
    for (var i = 0; i < 2; i++) {
      state.data.add({
        ...state.fresh(),
        't': '并行$i',
        'id': ++state.seq,
        'd': first + 1,
        's': 720,
        'e': 780,
      });
    }
    final before = jsonEncode(state.workspace);
    await choose({...grouped.first, 's': 720, 'e': 780}, '整个系列');
    expect(jsonEncode(state.workspace), before);
  });
}
