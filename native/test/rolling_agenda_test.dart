import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';

Finder column(int day) => find.byKey(ValueKey('calendar-column-$day'));
Finder dateHeader(int day) => find.byKey(ValueKey('rolling-header-$day'));

Future<void> openGrid(WidgetTester tester) async {
  await tester.tap(find.text('日历').first);
  await tester.pumpAndSettle();
  await tester.tap(find.text('滚动日程'));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('滚动网格跨年并独立保留日期窗口', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1080, 880);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    var now = DateTime(2026, 12, 31, 10);
    final today = num(2026, 11, 31);
    await tester.pumpWidget(
      PaceApp(
        time: () => now,
        initial: {
          ...emptyCalendar(),
          'seq': 3,
          'data': <Obj>[
            {'id': 1, 't': '跨年夜值班', 'd': today, 's': 1380, 'e': 1500},
            {
              'id': 2,
              't': '跨年假期',
              'd': today,
              'all_day': true,
              'endDay': today + 2,
              's': 0,
              'e': 0,
            },
            {'id': 3, 't': '一月五日计划', 'd': today + 5, 's': 600, 'e': 660},
          ],
        },
      ),
    );
    await tester.pumpAndSettle();
    await openGrid(tester);
    final state = tester.state<PaceState>(find.byType(PaceHome));

    expect(state.day, today);
    for (var date = today - 1; date <= today + 5; date++) {
      expect(column(date), findsOneWidget);
      expect(dateHeader(date), findsOneWidget);
    }
    expect(column(today + 6), findsNothing);
    expect(find.byKey(ValueKey('event-1-$today')), findsOneWidget);
    expect(find.byKey(ValueKey('event-1-${today + 1}')), findsOneWidget);
    expect(find.byKey(ValueKey('all-day-2-$today')), findsOneWidget);
    expect(find.byKey(ValueKey('all-day-2-${today + 1}')), findsOneWidget);
    expect(find.byKey(ValueKey('all-day-2-${today + 2}')), findsNothing);

    final event = find.byKey(const ValueKey('event-3'));
    await tester.tap(dateHeader(today + 5));
    await tester.tap(find.byTooltip('定位日程'));
    await tester.pumpAndSettle();
    final height = tester.getSize(event).height;
    await tester.tap(find.byTooltip('放大时间轴'));
    await tester.pumpAndSettle();
    expect(tester.getSize(event).height, greaterThan(height));
    await tester.tap(find.byTooltip('定位日程'));
    await tester.pumpAndSettle();
    expect(event.hitTestable(), findsOneWidget);
    await tester.tap(event);
    await tester.pumpAndSettle();
    expect(state.day, today + 5);
    expect(state.selected, 3);
    await tester.drag(event, const Offset(0, 30));
    await tester.pumpAndSettle();
    expect(state.byId(3)!['s'], greaterThan(600));
    expect(column(today - 1), findsOneWidget);
    expect(column(today + 5), findsOneWidget);

    await tester.tap(find.byTooltip('后一天'));
    await tester.pumpAndSettle();
    expect(column(today - 1), findsNothing);
    expect(column(today + 6), findsOneWidget);
    await tester.tap(find.byTooltip('前一天'));
    await tester.pumpAndSettle();
    expect(column(today - 1), findsOneWidget);
    now = DateTime(2027, 1, 1, 0, 1);
    await tester.pump(const Duration(seconds: 2));
    expect(column(today - 1), findsOneWidget);
    await tester.tap(find.text('今天').first);
    await tester.pumpAndSettle();
    expect(column(today), findsOneWidget);
    expect(state.day, today + 1);
    now = DateTime(2027, 1, 2, 0, 1);
    await tester.pump(const Duration(seconds: 2));
    await tester.pump();
    expect(column(today + 1), findsOneWidget);
    expect(column(today + 7), findsOneWidget);
    expect(state.day, today + 2);
    expect(tester.takeException(), isNull);
  });

  testWidgets('窄屏大字号可使用滚动网格', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 640);
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await tester.pumpWidget(
      PaceApp(initial: emptyCalendar(), time: () => DateTime(2026, 12, 31, 10)),
    );
    await tester.pumpAndSettle();
    await openGrid(tester);
    final today = num(2026, 11, 31);
    await tester.tap(dateHeader(today + 2));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('后一天'));
    await tester.pumpAndSettle();
    expect(column(today + 6), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
