import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';

void main() {
  testWidgets('快捷栏允许移除、添加、排序并在重启后恢复', (tester) async {
    final directory = Directory.systemTemp.createTempSync('pace-nav-');
    addTearDown(() => directory.deleteSync(recursive: true));
    final prefs = File('${directory.path}/appearance.json');
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(() => debugDefaultTargetPlatformOverride = null);

    Widget app() => PaceApp(
      initial: emptyCalendar(),
      preferencesFile: prefs,
      time: () => DateTime(2026, 12, 27, 10),
    );

    await tester.pumpWidget(app());
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('shortcut-4')), findsOneWidget);
    await tester.longPress(find.byKey(const ValueKey('all-features')));
    await tester.pumpAndSettle();
    expect(find.text('自定义快捷栏'), findsOneWidget);
    await tester.tap(find.byTooltip('调整助手'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('移除').last);
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('添加任务'));
    await tester.tap(find.text('添加任务'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byTooltip('调整任务'));
    await tester.tap(find.byTooltip('调整任务'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('上移').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('完成'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('shortcut-8')), findsOneWidget);
    expect(find.byKey(const ValueKey('shortcut-4')), findsNothing);
    expect(
      tester.getTopLeft(find.byKey(const ValueKey('shortcut-8'))).dx,
      lessThan(tester.getTopLeft(find.byKey(const ValueKey('shortcut-3'))).dx),
    );

    for (var tries = 0; tries < 50 && !prefs.existsSync(); tries++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
    }
    expect(prefs.existsSync(), isTrue);
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(app());
    await tester.pumpAndSettle();
    for (
      var tries = 0;
      tries < 50 && find.byKey(const ValueKey('shortcut-8')).evaluate().isEmpty;
      tries++
    ) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
    }
    expect(find.byKey(const ValueKey('shortcut-8')), findsOneWidget);
    expect(find.byKey(const ValueKey('shortcut-4')), findsNothing);
    await tester.longPress(find.byKey(const ValueKey('all-features')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('恢复默认'));
    await tester.tap(find.text('完成'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('shortcut-4')), findsOneWidget);
    expect(find.byKey(const ValueKey('shortcut-8')), findsNothing);
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
  });

  testWidgets('普通手机从圆形总览打开未固定的功能', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    await tester.pumpWidget(PaceApp(initial: emptyCalendar()));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('all-features')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('feature-wheel')), findsOneWidget);
    final task = find.byKey(const ValueKey('feature-任务'));
    expect(task.hitTestable(), findsOneWidget);
    await tester.tap(task);
    await tester.pumpAndSettle();
    expect(find.text('新建任务'), findsWidgets);
    expect(tester.takeException(), isNull);
  });

  for (final scale in [1.0, 2.0]) {
    testWidgets('全部功能在窄屏字号 $scale 可访问并打开设置', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(320, 640);
      tester.platformDispatcher.textScaleFactorTestValue = scale;
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          FakeAccessibilityFeatures(disableAnimations: true);
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      addTearDown(
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
      );
      addTearDown(() => debugDefaultTargetPlatformOverride = null);

      await tester.pumpWidget(PaceApp(initial: emptyCalendar()));
      await tester.pumpAndSettle();
      await tester.longPress(find.byKey(const ValueKey('all-features')));
      await tester.pumpAndSettle();
      expect(find.text('自定义快捷栏'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('all-features')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('feature-任务')));
      await tester.pumpAndSettle();
      expect(find.text('新建任务'), findsWidgets);
      await tester.tap(find.byKey(const ValueKey('all-features')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(const ValueKey('feature-设置')));
      await tester.tap(find.byKey(const ValueKey('feature-设置')));
      await tester.pumpAndSettle();
      expect(find.text('步调账号与云同步'), findsOneWidget);
      expect(find.text('外观'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }
}
