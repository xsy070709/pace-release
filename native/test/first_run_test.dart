import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';

void main() {
  testWidgets('welcome fits a narrow dark phone at 200% text', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 760);
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    tester.platformDispatcher.platformBrightnessTestValue = Brightness.dark;
    addTearDown(() {
      tester.view.resetDevicePixelRatio();
      tester.view.resetPhysicalSize();
      tester.platformDispatcher.clearTextScaleFactorTestValue();
      tester.platformDispatcher.clearPlatformBrightnessTestValue();
    });
    await tester.pumpWidget(PaceApp(initial: emptyCalendar(), firstRun: true));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('登录或注册').hitTestable(), findsOneWidget);
    expect(find.text('先在本机使用').hitTestable(), findsOneWidget);
  });

  testWidgets('local use dismisses the welcome across a restart', (
    tester,
  ) async {
    final dir = Directory.systemTemp.createTempSync('pace-first-run-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final preferences = File('${dir.path}/workspace-ui.json');
    final workspace = File('${dir.path}/pace-v1.json');

    Widget app() => PaceApp(
      initial: emptyCalendar(),
      store: workspace,
      preferencesFile: preferences,
      firstRun: true,
    );

    await tester.pumpWidget(app());
    await tester.pumpAndSettle();
    expect(find.text('登录或注册'), findsOneWidget);
    expect(find.byType(AlertDialog), findsNothing);
    await tester.tap(find.text('先在本机使用'));
    await tester.pumpAndSettle();
    expect(find.text('登录或注册'), findsNothing);
    expect(workspace.existsSync(), isFalse);
    expect(
      jsonDecode(preferences.readAsStringSync())['firstRunDismissed'],
      true,
    );

    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(app());
    await tester.pumpAndSettle();
    expect(find.text('登录或注册'), findsNothing);
  });

  testWidgets(
    'welcome opens the ordinary account UI without asking permission',
    (tester) async {
      const calendar = MethodChannel('pace/device_calendar');
      final calls = <String>[];
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(calendar, (call) async {
        calls.add(call.method);
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(calendar, null));
      await tester.pumpWidget(
        PaceApp(initial: emptyCalendar(), firstRun: true),
      );
      await tester.tap(find.text('登录或注册'));
      await tester.pumpAndSettle();
      expect(find.text('步调账号'), findsOneWidget);
      expect(find.text('登录'), findsOneWidget);
      expect(find.text('注册账号'), findsOneWidget);
      expect(
        find.text('HTTPS 服务器地址'),
        cloudDefaultOrigin.isEmpty ? findsOneWidget : findsNothing,
      );
      expect(calls, isEmpty);
      await tester.tap(find.text('关闭'));
      await tester.pumpAndSettle();
      expect(find.text('先在本机使用'), findsOneWidget);
    },
  );

  testWidgets('local, parked and background workspaces do not offer welcome', (
    tester,
  ) async {
    for (final (workspace, wake) in <(Obj, bool)>[
      ({...emptyCalendar(), 'seq': 1}, false),
      (
        {
          ...emptyCalendar(),
          'cloudProfiles': {'other': emptyCalendar()},
        },
        false,
      ),
      (emptyCalendar(), true),
    ]) {
      await tester.pumpWidget(
        PaceApp(
          key: UniqueKey(),
          initial: workspace,
          firstRun: true,
          calendarWake: wake,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('登录或注册'), findsNothing);
    }
  });
}
