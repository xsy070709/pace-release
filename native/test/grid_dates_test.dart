import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';

void main() {
  testWidgets('全天独立显示，跨日片段选择原日程且不会被拖动修改', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 820);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    await tester.pumpWidget(
      PaceApp(
        initial: emptyCalendar(),
        time: () => DateTime(2026, 12, 23, 23, 30),
      ),
    );
    await tester.pumpAndSettle();
    final state = tester.state<PaceState>(find.byType(PaceHome));
    final first = dayOf('2026-12-23');
    final allDay =
        {
            ...state.fresh(),
            'id': 1,
            't': '假期',
            'd': first,
            'all_day': true,
            'endDay': first + 2,
          }
          ..remove('s')
          ..remove('e');
    final overnight = {
      ...state.fresh(),
      'id': 2,
      't': '夜间工作',
      'd': first,
      's': 1380,
      'e': 1500,
    };
    state.data.addAll([allDay, overnight]);
    state.go(2, first);
    await tester.pumpAndSettle();
    expect(find.byKey(ValueKey('all-day-1-$first')), findsOneWidget);
    expect(find.byKey(ValueKey('all-day-1-${first + 1}')), findsOneWidget);
    expect(find.byKey(ValueKey('event-2-$first')), findsOneWidget);
    expect(find.byKey(ValueKey('event-2-${first + 1}')), findsOneWidget);
    state.go(3, first + 1);
    await tester.pumpAndSettle();

    final holiday = find.byKey(ValueKey('all-day-1-${first + 1}'));
    final continuation = find.byKey(ValueKey('event-2-${first + 1}'));
    expect(holiday, findsOneWidget);
    expect(continuation, findsOneWidget);
    await tester.tap(holiday);
    await tester.pumpAndSettle();
    expect(state.selected, 1);
    expect(find.text('推迟 15 分'), findsNothing);
    await tester.ensureVisible(continuation);
    await tester.tap(continuation);
    await tester.pumpAndSettle();
    expect(state.selected, 2);
    expect(state.day, first + 1);
    expect(find.text('推迟 15 分'), findsNothing);
    await tester.drag(continuation, const Offset(0, 80));
    await tester.pumpAndSettle();
    expect(overnight['d'], first);
    expect(overnight['s'], 1380);
    expect(overnight['e'], 1500);

    state.go(3, first + 2);
    await tester.pumpAndSettle();
    expect(find.byKey(ValueKey('all-day-1-${first + 2}')), findsNothing);
    expect(find.byKey(ValueKey('event-2-${first + 2}')), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });
}
