import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';

void main() {
  testWidgets('年历计数、节日和手动倒数日期标记独立', (tester) async {
    final jan1 = num(2027, 0, 1);
    await tester.pumpWidget(
      PaceApp(
        time: () => DateTime(2027, 1, 3, 10),
        initial: {
          ...emptyCalendar(),
          'seq': 11,
          'countdowns': <Obj>[
            {'id': 11, 'title': '汇报', 'day': jan1 + 4},
          ],
          'data': <Obj>[
            for (var i = 1; i <= 4; i++)
              for (var j = 0; j < i; j++)
                {
                  'id': i * 10 + j,
                  't': '合成事项',
                  'd': jan1 + i,
                  's': 540 + j * 60,
                  'e': 600 + j * 60,
                  if (i == 1) 'all_day': true,
                  if (i == 1) 'endDay': jan1 + i + 1,
                },
          ],
        },
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('日历').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('年').first);
    await tester.pumpAndSettle();

    final circle1 = find.byKey(ValueKey('year-circle-$jan1'));
    final circle2 = find.byKey(ValueKey('year-circle-${jan1 + 4}'));
    expect(circle1, findsOneWidget);
    expect(circle2, findsOneWidget);
    expect(find.byKey(ValueKey('year-circle-${jan1 + 1}')), findsNothing);
    for (var i = 1; i <= 4; i++) {
      final key = find.byKey(ValueKey('year-marks-${jan1 + i}'));
      final row = tester.widget<Row>(key);
      expect(row.children, hasLength(i > 3 ? 3 : i));
      expect(
        find.descendant(of: key, matching: find.text('+')),
        i > 3 ? findsOneWidget : findsNothing,
      );
    }
    await tester.tap(find.byKey(ValueKey('year-date-${jan1 + 4}')));
    await tester.pumpAndSettle();
    expect(tester.state<PaceState>(find.byType(PaceHome)).v, 1);
    expect(tester.takeException(), isNull);
  });
}
