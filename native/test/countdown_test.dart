import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';

void main() {
  Future<PaceState> openCountdowns(WidgetTester tester, {Obj? initial}) async {
    await tester.pumpWidget(
      PaceApp(
        initial: initial ?? emptyCalendar(),
        time: () => DateTime(2026, 12, 23, 10),
      ),
    );
    await tester.pumpAndSettle();
    final state = tester.state<PaceState>(find.byType(PaceHome));
    state.showPage(6);
    await tester.pumpAndSettle();
    return state;
  }

  testWidgets('倒数日可以新建、修改和删除', (tester) async {
    final state = await openCountdowns(tester);
    await tester.tap(find.byTooltip('新建倒数日'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '旅行');
    await tester.tap(find.text('日期'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('24').last);
    await tester.tap(find.text('确定'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.text('旅行'), findsOneWidget);
    expect(find.text('1 天后'), findsOneWidget);
    expect(state.countdowns.single['day'], dayOf('2026-12-24'));

    await tester.tap(find.text('旅行'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '出发旅行');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.text('出发旅行'), findsOneWidget);
    expect(find.text('旅行'), findsNothing);

    await tester.tap(find.text('出发旅行'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    expect(state.countdowns, isEmpty);
    expect(find.text('还没有倒数日'), findsOneWidget);
  });

  testWidgets('倒数日区分今天和已经过去的日期', (tester) async {
    final initial = emptyCalendar();
    initial['countdowns'] = <Obj>[
      {'title': '纪念日', 'day': dayOf('2026-12-22')},
      {'title': '今天的事', 'day': dayOf('2026-12-23')},
    ];
    await openCountdowns(tester, initial: initial);
    expect(find.text('就是今天'), findsOneWidget);
    expect(find.text('已过 1 天'), findsOneWidget);
    expect(
      tester.getTopLeft(find.text('今天的事')).dy,
      lessThan(tester.getTopLeft(find.text('纪念日')).dy),
    );
  });
}
