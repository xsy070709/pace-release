import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';

void main() {
  testWidgets('紧凑时间轴仍能查看和调整日程', (t) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(390, 820);
    addTearDown(t.view.resetDevicePixelRatio);
    addTearDown(t.view.resetPhysicalSize);
    final initial = jsonDecode(
      File('test/fixtures/sample.json').readAsStringSync(),
    );
    await t.pumpWidget(
      PaceApp(initial: initial, time: () => DateTime(2026, 12, 23, 10, 50)),
    );
    await t.pumpAndSettle();
    final state = t.state<PaceState>(find.byType(PaceHome));
    state.showPage(0);
    await t.pumpAndSettle();
    final event = state.data.firstWhere((item) => item['t'] == '答辩彩排');
    final card = find.byKey(ValueKey('event-${event['id']}'));
    expect(t.getSize(card).height, lessThan(50));
    await t.tap(card);
    await t.pumpAndSettle();
    await t.tap(find.text('推迟 15 分'));
    await t.pumpAndSettle();
    expect(event['s'], 795);
    expect(event['e'], 885);
    await t.tap(find.byTooltip('放大时间轴'));
    await t.pumpAndSettle();
    expect(t.getSize(card).height, greaterThan(90));
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('周历预排、快捷调整、撤销、日视图与双列限制', (t) async {
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetDevicePixelRatio);
    addTearDown(t.view.resetPhysicalSize);
    t.view.physicalSize = const Size(390, 820);
    final initial = jsonDecode(
      File('test/fixtures/sample.json').readAsStringSync(),
    );
    final key = GlobalKey();
    if (Platform.isWindows) {
      await t.runAsync(() async {
        final font = FontLoader('Microsoft YaHei UI');
        font.addFont(
          Future.value(
            ByteData.sublistView(
              File('C:/Windows/Fonts/msyh.ttc').readAsBytesSync(),
            ),
          ),
        );
        await font.load();
        final icons = FontLoader('MaterialIcons')
          ..addFont(rootBundle.load('fonts/MaterialIcons-Regular.otf'));
        await icons.load();
        await Future<void>.delayed(Duration.zero);
      });
    }
    await t.pumpWidget(
      RepaintBoundary(
        key: key,
        child: PaceApp(
          initial: initial,
          time: () => DateTime(2026, 12, 23, 10, 50),
        ),
      ),
    );
    await t.pumpAndSettle();
    Future<void> capture(String name) async {
      if (Platform.environment['PACE_CAPTURE'] != '1') return;
      final boundary =
          key.currentContext!.findRenderObject() as RenderRepaintBoundary;
      await t.runAsync(() async {
        final image = await boundary.toImage(pixelRatio: 1);
        final png = await image.toByteData(format: ui.ImageByteFormat.png);
        File(
          '../.local/flutter-$name.png',
        ).writeAsBytesSync(png!.buffer.asUint8List());
      });
    }

    final s = t.state<PaceState>(find.byType(PaceHome));
    if (Platform.environment['PACE_CAPTURE'] == '1') {
      await capture('overview-mobile');
      t.view.physicalSize = const Size(1366, 880);
      await t.pumpAndSettle();
      await capture('overview-desktop');
      t.view.physicalSize = const Size(390, 820);
      await t.pumpAndSettle();
    }
    s.showPage(0);
    await t.pumpAndSettle();
    await t.tap(find.byTooltip('放大时间轴'));
    await t.pumpAndSettle();
    expect(s.pending().length, 3);
    expect(s.overflow({'d': 23, 's': 810, 'e': 820}), isTrue);
    expect(s.overflow({'d': 23, 's': 870, 'e': 900}), isFalse);
    await capture('week');
    t.view.physicalSize = const Size(1200, 760);
    await t.pumpAndSettle();
    expect(t.getCenter(find.text('日历')).dx, lessThan(180));
    expect(find.text('Ctrl+K'), findsOneWidget);
    await capture('desktop');
    final target = s.data.firstWhere((e) => e['t'] == '答辩彩排');
    await t.tap(
      find.byKey(ValueKey("event-${target['id']}")),
      buttons: 2,
      kind: ui.PointerDeviceKind.mouse,
    );
    await t.pumpAndSettle();
    await t.tap(find.text('编辑日程'));
    await t.pumpAndSettle();
    expect(find.byType(Dialog), findsOneWidget);
    Navigator.of(t.element(find.byType(Dialog))).pop();
    await t.pumpAndSettle();
    await t.tap(find.text('助手'));
    await t.pumpAndSettle();
    expect(find.text('步调助手'), findsOneWidget);
    expect(find.text('打开日历'), findsOneWidget);
    await capture('assistant');
    await t.tap(find.text('找一段空闲时间'));
    await t.pumpAndSettle();
    expect(
      t.widget<TextField>(find.byType(TextField)).controller!.text,
      contains('专注工作'),
    );
    await t.tap(find.text('日历'));
    await t.pumpAndSettle();
    await t.tap(find.text('助手'));
    await t.pumpAndSettle();
    expect(
      t.widget<TextField>(find.byType(TextField)).controller!.text,
      contains('专注工作'),
    );
    t.view.physicalSize = const Size(390, 820);
    await t.pumpAndSettle();
    await capture('assistant-mobile');
    expect(find.text('打开日历'), findsNothing);
    await t.tap(find.text('日历'));
    await t.pumpAndSettle();
    t.view.physicalSize = const Size(1200, 760);
    await t.pumpAndSettle();
    for (final label in ['年', '月', '日', '日程单', '周']) {
      await t.tap(find.text(label).first);
      await t.pumpAndSettle();
      expect(t.takeException(), isNull);
    }
    t.view.physicalSize = const Size(390, 820);
    await t.pumpAndSettle();
    s.trail.clear();
    s.go(2, s.today, true);
    await t.pumpAndSettle();
    final item = s.data.singleWhere((e) => e['t'] == '答辩彩排');
    await t.tap(find.byKey(ValueKey("event-${item['id']}")));
    await t.pumpAndSettle();
    await capture('quick');
    await t.tap(find.text('推迟 15 分'));
    await t.pumpAndSettle();
    expect(item['s'], 795);
    expect(item['e'], 885);
    expect(item['due'], 23 * 1440 + 900);
    await t.tap(find.text('撤销'));
    await t.pumpAndSettle();
    expect(s.byId(item['id'])!['s'], 780);
    await t.tap(find.text('日').first);
    await t.pumpAndSettle();
    await capture('day');
    expect(s.v, 3);
    await t.tap(find.text('周'));
    await t.pumpAndSettle();
    await t.tapAt(const Offset(75, 340));
    await t.pumpAndSettle();
    expect(s.ghost, isNotNull);
    expect(s.ghost!['s'] % 15, 0);
    for (final label in ['年', '月', '日程单', '周']) {
      await t.tap(find.text(label).first);
      await t.pumpAndSettle();
      expect(t.takeException(), isNull);
    }
    await t.pumpWidget(const SizedBox());
    await t.pumpAndSettle();
  });
  testWidgets('周历按原始按下位置拖动并吸附，日历边缘缩放保留独立截止', (t) async {
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetDevicePixelRatio);
    addTearDown(t.view.resetPhysicalSize);
    t.view.physicalSize = const Size(390, 820);
    final initial = jsonDecode(
      File('test/fixtures/sample.json').readAsStringSync(),
    );
    await t.pumpWidget(
      PaceApp(initial: initial, time: () => DateTime(2026, 12, 23, 10, 50)),
    );
    await t.pumpAndSettle();
    final s = t.state<PaceState>(find.byType(PaceHome));
    s.showPage(0);
    await t.pumpAndSettle();
    final e = s.data.firstWhere((x) => x['t'] == '答辩彩排');
    final card = find.byKey(ValueKey('event-${e["id"]}'));
    final compactHeight = t.getSize(card).height;
    await t.tap(find.byTooltip('放大时间轴'));
    await t.pumpAndSettle();
    expect(t.getSize(card).height, greaterThan(compactHeight * 1.8));
    await t.tap(card);
    await t.pumpAndSettle();
    await t.drag(card, const Offset(0, 32));
    await t.pumpAndSettle();
    expect(e['s'], 810);
    expect(e['e'], 900);
    expect(e['due'], 23 * 1440 + 900);
    await t.tap(find.text('日').first);
    await t.pumpAndSettle();
    final end = t.getRect(card).bottomCenter - const Offset(0, 3);
    await t.dragFrom(end, const Offset(0, -42));
    await t.pumpAndSettle();
    expect(e['s'], 810);
    expect(e['e'], 870);
    expect(e['due'], 23 * 1440 + 900);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('个人日历首条笔记可设置待办并勾选', (t) async {
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetDevicePixelRatio);
    addTearDown(t.view.resetPhysicalSize);
    t.view.physicalSize = const Size(390, 820);
    await t.pumpWidget(PaceApp(initial: emptyCalendar()));
    await t.pumpAndSettle();
    final s = t.state<PaceState>(find.byType(PaceHome));
    await t.tap(find.text('笔记').last);
    await t.pumpAndSettle();
    await t.enterText(find.byType(TextFormField).last, '访谈整理');
    await t.pumpAndSettle();
    await t.tap(find.byTooltip('待办'));
    await t.pumpAndSettle();
    await t.tap(find.byType(Checkbox).last);
    await t.pumpAndSettle();
    expect(s.notes['notes']['docs'][0]['rows'][0]['ok'], true);
    await t.pumpWidget(const SizedBox());
  });
}
