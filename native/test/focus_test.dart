import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';

void main() {
  testWidgets('专注暂停、恢复并在重启后只记录一次', (tester) async {
    var now = DateTime(2026, 12, 23, 10);
    await tester.pumpWidget(PaceApp(initial: emptyCalendar(), time: () => now));
    var state = tester.state<PaceState>(find.byType(PaceHome));
    state.showPage(7);
    await tester.pump();

    await tester.tap(find.text('开始专注'));
    await tester.pump();
    now = now.add(const Duration(minutes: 5));
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('20:00'), findsOneWidget);
    await tester.tap(find.text('暂停'));
    await tester.pump();
    now = now.add(const Duration(minutes: 10));
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('20:00'), findsOneWidget);
    await tester.tap(find.text('继续'));
    await tester.pump();

    final serialized = jsonEncode(state.workspace);
    await tester.pumpWidget(const SizedBox());
    now = now.add(const Duration(minutes: 21));
    final restored = jsonDecode(serialized);
    await tester.pumpWidget(PaceApp(initial: restored, time: () => now));
    await tester.pump();
    state = tester.state<PaceState>(find.byType(PaceHome));
    state.showPage(7);
    await tester.pump();
    expect(state.focusRunning, isFalse);
    expect(state.focusWeekMinutes, 25);
    expect(find.text('25:00'), findsOneWidget);
    state.tickFocus();
    expect(state.focusWeekMinutes, 25);

    final saved = jsonDecode(jsonEncode(state.workspace));
    expect((saved['focus']['history'] as Map)['2026-12-23'], 25);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('重置取消本次专注且不计入统计', (tester) async {
    var now = DateTime(2026, 12, 23, 10);
    await tester.pumpWidget(PaceApp(initial: emptyCalendar(), time: () => now));
    final state = tester.state<PaceState>(find.byType(PaceHome));
    state.showPage(7);
    await tester.pump();
    await tester.tap(find.text('15 分钟'));
    await tester.pump();
    await tester.tap(find.text('开始专注'));
    await tester.pump();
    now = now.add(const Duration(minutes: 2));
    await tester.pump(const Duration(seconds: 1));
    await tester.tap(find.text('重置'));
    await tester.pump();
    expect(find.text('15:00'), findsOneWidget);
    expect(state.focusRunning, isFalse);
    now = now.add(const Duration(minutes: 20));
    await tester.pump(const Duration(seconds: 1));
    expect(state.focusWeekMinutes, 0);
    await tester.pumpWidget(const SizedBox());
  });
}
