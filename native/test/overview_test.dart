import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';

void main() {
  for (final size in [const Size(390, 820), const Size(1200, 760)]) {
    if (size.width > 720 && !Platform.isWindows) continue;
    testWidgets('概览展示今日安排和待办并支持完成任务 ${size.width.toInt()}', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      final initial = emptyCalendar();
      initial['data'] = <Obj>[
        {
          'id': 1,
          'd': dayOf('2026-12-23'),
          's': 540,
          'e': 600,
          't': '上午会议',
          'task': false,
          'done': false,
          'p': 0,
        },
        {
          'id': 2,
          'd': null,
          's': 540,
          'e': 600,
          't': '整理资料',
          'task': true,
          'done': false,
          'p': 0,
          'due': 0,
        },
      ];
      await tester.pumpWidget(
        PaceApp(initial: initial, time: () => DateTime(2026, 12, 23, 10, 50)),
      );
      await tester.pumpAndSettle();
      final state = tester.state<PaceState>(find.byType(PaceHome));
      expect(state.page, 5);
      expect(find.text('概览'), findsWidgets);
      expect(find.text('今日日程'), findsOneWidget);
      expect(find.text('上午会议'), findsOneWidget);
      final complete = find.byTooltip('完成「整理资料」');
      await tester.ensureVisible(complete);
      await tester.pumpAndSettle();
      expect(find.text('待办'), findsWidgets);
      await tester.tap(complete);
      await tester.pumpAndSettle();
      expect(state.data.singleWhere((e) => e['id'] == 2)['done'], isTrue);
      await tester.tap(find.text('日历').first);
      await tester.pumpAndSettle();
      expect(state.page, 0);
      await tester.tap(find.text('概览').first);
      await tester.pumpAndSettle();
      expect(state.page, 5);
      await tester.pumpWidget(const SizedBox());
    });
  }
}
