import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';

Future<void> settings(WidgetTester tester) async {
  await tester.tap(find.byTooltip('步调设置').first);
  await tester.pumpAndSettle();
  expect(find.text('步调账号与云同步'), findsOneWidget);
}

ColorScheme colors(WidgetTester tester) =>
    Theme.of(tester.element(find.byType(AppBar).first)).colorScheme;

Future<void> select(WidgetTester tester, String name) async {
  await tester.tap(find.byKey(ValueKey('appearance-$name')));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('设置按系统切换浅深色，并保留手动深色', (tester) async {
    final dispatcher = tester.platformDispatcher;
    dispatcher.platformBrightnessTestValue = Brightness.light;
    addTearDown(dispatcher.clearPlatformBrightnessTestValue);
    await tester.pumpWidget(PaceApp(initial: emptyCalendar()));
    await tester.pumpAndSettle();
    await settings(tester);
    final cool = colors(tester).surface;
    await select(tester, 'warm');
    final warm = colors(tester).surface;
    await select(tester, 'green');
    final green = colors(tester).surface;
    expect({cool, warm, green}, hasLength(3));
    dispatcher.platformBrightnessTestValue = Brightness.dark;
    await tester.pumpAndSettle();
    expect(colors(tester).brightness, Brightness.dark);
    dispatcher.platformBrightnessTestValue = Brightness.light;
    await tester.pumpAndSettle();
    expect(colors(tester).surface, green);
    await select(tester, 'dark');
    expect(colors(tester).brightness, Brightness.dark);
    await select(tester, 'cool');
    await tester.tap(find.byKey(const ValueKey('follow-system-appearance')));
    await tester.pumpAndSettle();
    dispatcher.platformBrightnessTestValue = Brightness.dark;
    await tester.pumpAndSettle();
    expect(colors(tester).surface, cool);
    await tester.tap(find.text('步调账号与云同步'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(find.byType(TextField), findsWidgets);
  });

  testWidgets('四种配色可在主要页面与设置中使用', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1366, 900);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final today = num(2026, 11, 27);
    await tester.pumpWidget(
      PaceApp(
        time: () => DateTime(2026, 12, 27, 9),
        initial: {
          ...emptyCalendar(),
          'seq': 3,
          'data': <Obj>[
            {'id': 1, 't': '讨论设计', 'd': today, 's': 600, 'e': 660},
            {'id': 2, 't': '核对展板', 'task': true, 's': 0, 'e': 0},
          ],
          'countdowns': <Obj>[
            {'id': 3, 'title': '课程汇报', 'day': today + 7},
          ],
        },
      ),
    );
    await tester.pumpAndSettle();

    final skins = <Color>{};
    for (final style in ['cool', 'warm', 'green', 'dark']) {
      await settings(tester);
      await select(tester, style);
      final expected = colors(tester);
      skins.add(expected.surface);
      Navigator.of(tester.element(find.byType(AppBar).first)).pop();
      await tester.pumpAndSettle();
      for (final label in [
        '日历',
        '任务',
        '倒数日',
        '项目',
        '笔记',
        '专注',
        '四象限',
        '助手',
        '概览',
      ]) {
        await tester.tap(find.text(label).first);
        await tester.pumpAndSettle();
        final state = tester.state<PaceState>(find.byType(PaceHome));
        final scheme = Theme.of(state.context).colorScheme;
        expect(scheme.brightness, expected.brightness, reason: '$style $label');
        expect(scheme.surface, expected.surface, reason: '$style $label');
        if (label == '任务') expect(find.text('核对展板'), findsWidgets);
        if (label == '倒数日') expect(find.text('课程汇报'), findsWidgets);
        expect(tester.takeException(), isNull, reason: '$style $label');
      }
    }
    expect(skins, hasLength(4));
  });

  testWidgets('本机配色与跟随设置跨应用重启', (tester) async {
    final directory = Directory.systemTemp.createTempSync('pace-appearance-');
    addTearDown(() => directory.deleteSync(recursive: true));
    final file = File('${directory.path}/workspace-ui.json');
    Widget app() => PaceApp(initial: emptyCalendar(), preferencesFile: file);
    await tester.pumpWidget(app());
    await tester.pumpAndSettle();
    await settings(tester);
    await select(tester, 'warm');
    await tester.tap(find.byKey(const ValueKey('follow-system-appearance')));
    await tester.pumpAndSettle();
    final saved = jsonDecode(file.readAsStringSync()) as Map;
    expect(saved['style'], 'warm');
    final surface = colors(tester).surface;
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
    await tester.pumpWidget(app());
    await tester.pumpAndSettle();
    await settings(tester);
    expect(colors(tester).surface, surface);
    expect(
      tester
          .widget<SwitchListTile>(
            find.byKey(const ValueKey('follow-system-appearance')),
          )
          .value,
      isFalse,
    );
  });
}
