import 'dart:convert';
import 'dart:io';
import 'dart:ui' show PointerDeviceKind;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';

Future<PaceState> launch(WidgetTester t, Size size, {double scale = 1}) async {
  t.view.devicePixelRatio = 1;
  t.view.physicalSize = size;
  t.platformDispatcher.textScaleFactorTestValue = scale;
  addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
  addTearDown(t.view.resetPhysicalSize);
  addTearDown(t.view.resetViewInsets);
  addTearDown(t.view.resetDevicePixelRatio);
  addTearDown(t.view.resetPadding);
  await t.pumpWidget(
    PaceApp(
      initial: jsonDecode(File('test/fixtures/sample.json').readAsStringSync()),
      time: () => DateTime(2026, 12, 23, 10, 50),
    ),
  );
  await t.pumpAndSettle();
  return t.state<PaceState>(find.byType(PaceHome));
}

void visible(WidgetTester t, Finder f) {
  final r = t.getRect(f);
  expect(r.top, greaterThanOrEqualTo(t.view.padding.top));
  expect(
    r.bottom,
    lessThanOrEqualTo(t.view.physicalSize.height - t.view.viewInsets.bottom),
  );
  expect(f.hitTestable(), findsOneWidget);
}

void main() {
  for (final spec in [
    (const Size(320, 568), 295.0, 1.0),
    (const Size(360, 660), 328.0, 1.35),
    (const Size(568, 320), 178.0, 1.0),
    (const Size(320, 640), 328.0, 2.0),
    (const Size(430, 360), 178.0, 1.0),
    (const Size(430, 320), 178.0, 1.0),
  ]) {
    final (size, keyboard, scale) = spec;
    testWidgets('$size 系统栏、键盘和多行草稿下仍能输入、发送、取消和保存', (t) async {
      final s = await launch(t, size, scale: scale);
      t.view.padding = const FakeViewPadding(top: 22, bottom: 12);
      await t.pumpAndSettle();
      expect(find.text('12:00'), findsWidgets);
      for (final page in [0, 1, 2, 6, 4]) {
        s.showPage(page);
        await t.pumpAndSettle();
        expect(t.takeException(), isNull);
        if (page == 0) {
          visible(t, find.byTooltip('定位日程'));
          visible(t, find.text('+ 新建日程'));
          visible(t, find.text('日程单'));
        }
      }
      final input = find.byType(TextField);
      const text = '第一行\n第二行\n第三行\n第四行';
      await t.enterText(input, text);
      t.view.viewInsets = FakeViewPadding(bottom: keyboard);
      await t.pumpAndSettle();
      expect(t.widget<TextField>(input).controller!.text, text);
      visible(t, find.byTooltip('发送'));
      expect(input.hitTestable(), findsOneWidget);
      t.view.viewInsets = const FakeViewPadding();
      await t.pumpAndSettle();
      expect(t.widget<TextField>(input).controller!.text, text);
      s.showPage(0);
      await t.pumpAndSettle();
      final count = s.data.length;
      for (final action in ['取消', '保存']) {
        s.edit(s.fresh(task: true));
        await t.pumpAndSettle();
        final title = find.byWidgetPredicate(
          (w) => w is TextField && w.decoration?.hintText == '标题',
        );
        await t.enterText(title, '离线窗口检查');
        t.view.viewInsets = FakeViewPadding(bottom: keyboard);
        await t.pumpAndSettle();
        for (final label in ['取消', '保存']) {
          visible(t, find.text(label).last);
        }
        await t.tap(find.text(action).last);
        t.view.viewInsets = const FakeViewPadding();
        await t.pumpAndSettle();
        expect(s.data.length, count + (action == '保存' ? 1 : 0));
      }
      expect(s.data.where((e) => e['t'] == '离线窗口检查'), hasLength(1));
      await t.pumpWidget(const SizedBox());
    });
  }

  for (final size in [const Size(896, 414), const Size(720, 400)]) {
    testWidgets('$size 桌面软键盘高度230时表单仍有可输入空间', (t) async {
      final s = await launch(t, size, scale: size.width == 720 ? 1.2 : 1);
      t.view.padding = const FakeViewPadding(top: 22, bottom: 12);
      s.showPage(0);
      await t.pumpAndSettle();
      final before = s.data.length;
      for (final label in ['取消', '保存']) {
        s.edit(s.fresh());
        await t.pumpAndSettle();
        final title = find.byWidgetPredicate(
          (w) => w is TextField && w.decoration?.hintText == '标题',
        );
        await t.showKeyboard(title);
        t.view.viewInsets = const FakeViewPadding(bottom: 230);
        await t.pumpAndSettle();
        visible(t, find.text('取消').last);
        visible(t, find.text('保存').last);
        expect(title.hitTestable(), findsOneWidget);
        await t.enterText(title, '软键盘日程');
        await t.tap(find.text(label).last);
        t.view.viewInsets = const FakeViewPadding();
        await t.pumpAndSettle();
        expect(s.data.length, before + (label == '取消' ? 0 : 1));
      }
      expect(s.data.last['t'], '软键盘日程');
      await t.pumpWidget(const SizedBox());
    }, skip: !Platform.isWindows);
  }

  testWidgets('桌面缩放时保留周历选择，快捷键和鼠标可新建、关闭与进入助手', (t) async {
    final s = await launch(t, const Size(1440, 900), scale: 1.2);
    Future<void> shortcut(LogicalKeyboardKey key) async {
      await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await t.sendKeyEvent(key);
      await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await t.pumpAndSettle();
    }

    await shortcut(LogicalKeyboardKey.digit1);
    expect(s.page, 0);
    final day = s.day;
    for (final size in [
      const Size(720, 540),
      const Size(900, 590),
      const Size(1024, 460),
      const Size(1440, 900),
    ]) {
      t.view.physicalSize = size;
      await t.pumpAndSettle();
      expect(s.day, day);
      visible(t, find.byTooltip('定位日程'));
    }
    await shortcut(LogicalKeyboardKey.keyN);
    expect(find.text('新建日程'), findsOneWidget);
    await t.tap(find.text('取消').last, kind: PointerDeviceKind.mouse);
    await t.pumpAndSettle();
    expect(find.text('取消'), findsNothing);
    await shortcut(LogicalKeyboardKey.keyK);
    expect(s.page, 4);
    expect(find.byTooltip('模型设置'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  }, skip: !Platform.isWindows);

  testWidgets('鼠标保存后可连续切到助手，撤销条五秒后不再盖住输入区', (t) async {
    final s = await launch(t, const Size(1188, 764));
    final count = s.data.length;
    s.edit(s.fresh());
    await t.pumpAndSettle();
    await t.enterText(
      find.byWidgetPredicate(
        (w) => w is TextField && w.decoration?.hintText == '标题',
      ),
      '试讲',
    );
    await t.tap(find.text('保存').last, kind: PointerDeviceKind.mouse);
    await t.pumpAndSettle();
    expect(s.data, hasLength(count + 1));
    expect(find.text('撤销'), findsOneWidget);
    await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await t.sendKeyEvent(LogicalKeyboardKey.keyK);
    await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await t.pumpAndSettle();
    expect(s.page, 4, reason: '保存后仍应响应 Ctrl+K');
    await t.pump(const Duration(seconds: 6));
    await t.pumpAndSettle();
    expect(find.byType(SnackBar), findsNothing);
    visible(t, find.byTooltip('发送'));
    expect(s.data, hasLength(count + 1));
  }, skip: !Platform.isWindows);

  testWidgets('撤销和关闭分开操作，关闭不撤销，读屏模式保留操作时间', (t) async {
    t.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(accessibleNavigation: true);
    addTearDown(t.platformDispatcher.clearAccessibilityFeaturesTestValue);
    final s = await launch(t, const Size(320, 640), scale: 2);
    final count = s.data.length;
    s.snapshot();
    s.data.add(s.fresh());
    s.changed();
    s.toast('已保存 · 13:30–14:30', true);
    await t.pumpAndSettle();
    await t.pump(const Duration(seconds: 8));
    await t.pumpAndSettle();
    visible(t, find.text('撤销'));
    final close = find.descendant(
      of: find.byType(SnackBar),
      matching: find.byType(IconButton),
    );
    visible(t, close);
    await t.tap(close);
    await t.pumpAndSettle();
    expect(find.byType(SnackBar), findsNothing);
    expect(s.data, hasLength(count + 1));
    s.toast('可单独撤销', true);
    await t.pumpAndSettle();
    await t.tap(find.text('撤销'));
    await t.pumpAndSettle();
    expect(s.data, hasLength(count));
    expect(find.text('已撤销'), findsOneWidget);
    await t.pump(const Duration(seconds: 3));
    await t.pumpAndSettle();
    expect(find.byType(SnackBar), findsNothing);
    expect(t.takeException(), isNull);
  });
}
