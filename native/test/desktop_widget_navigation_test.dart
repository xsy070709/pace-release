import 'package:flutter/material.dart' show Tab;
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';

const _channel = MethodChannel('pace/desktop_widgets');

void main() {
  testWidgets('桌面小组件标题在首次和再次点击时都显示未完成的任务截止，普通倒数日仍默认手动', (tester) async {
    final open = await _launch(tester);
    await open('deadlines');
    expect(find.byKey(const ValueKey('deadline-7')), findsOneWidget);
    expect(find.text('合成手动倒数日'), findsNothing);
    await tester.tap(find.text('已完成').last);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('deadline-7')), findsNothing);
    await open('deadlines');
    expect(find.byKey(const ValueKey('deadline-7')), findsOneWidget);

    await tester.tap(find.widgetWithText(Tab, '倒数日'));
    await tester.pumpAndSettle();
    expect(find.text('合成手动倒数日'), findsOneWidget);
    await open('deadlines');
    expect(find.byKey(const ValueKey('deadline-7')), findsOneWidget);

    final app = tester.state<PaceState>(find.byType(PaceHome));
    app.showPage(5);
    await tester.pumpAndSettle();
    app.showPage(6);
    await tester.pumpAndSettle();
    expect(find.text('合成手动倒数日'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  }, skip: !Platform.isWindows && !Platform.isAndroid);

  testWidgets('同 ID 的旧工作区入口被拒绝，当前入口仍可打开任务原件，任务和日程标题保持原导航', (tester) async {
    final open = await _launch(tester);
    final app = tester.state<PaceState>(find.byType(PaceHome));
    await open('deadlines', id: 7, stale: true);
    expect(find.textContaining('入口已失效'), findsOneWidget);
    expect(find.text('标为完成'), findsNothing);
    expect(app.page, 5);
    await open('deadlines', id: 7);
    expect(app.page, 8);
    expect(find.text('标为完成'), findsOneWidget);
    expect(find.text('编辑'), findsOneWidget);
    Navigator.of(app.context).pop();
    await tester.pumpAndSettle();
    await open('agenda');
    expect(app.page, 0);
    await open('tasks');
    expect(app.page, 8);
    await tester.pumpWidget(const SizedBox());
  }, skip: !Platform.isWindows && !Platform.isAndroid);
  testWidgets('手动倒数日原件跳转使用独立类型与当前工作区', (tester) async {
    final open = await _launch(tester);
    final app = tester.state<PaceState>(find.byType(PaceHome));

    await open('countdowns', id: 8, stale: true);
    expect(find.textContaining('入口已失效'), findsOneWidget);
    expect(app.page, 5);
    await open('countdowns', id: 7);
    expect(find.textContaining('事项已失效'), findsOneWidget);
    expect(app.page, 5);
    await open('countdowns');
    expect(app.page, 6);
    expect(find.text('合成手动倒数日'), findsOneWidget);
    await open('countdowns', id: 8);
    expect(find.text('编辑倒数日'), findsOneWidget);
    expect(find.text('合成手动倒数日'), findsWidgets);
    Navigator.of(app.context).pop();
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox());
  }, skip: !Platform.isWindows && !Platform.isAndroid);
  testWidgets('日程视图进入滚动周并只打开当前工作区的日程原件', (tester) async {
    final open = await _launch(tester);
    final app = tester.state<PaceState>(find.byType(PaceHome));

    await open('agenda-grid', id: 9, stale: true);
    expect(app.page, 5);
    await open('agenda-grid', id: 7);
    expect(app.page, 5);
    await open('agenda-grid');
    expect(app.page, 0);
    expect(app.v, 5);
    expect(app.day, app.today);
    await open('agenda-grid', id: 9);
    expect(find.text('合成昨日原件'), findsWidgets);
    expect(find.text('编辑'), findsOneWidget);
    Navigator.of(app.context).pop();
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox());
  }, skip: !Platform.isWindows && !Platform.isAndroid);
}

typedef _Open = Future<void> Function(String kind, {int? id, bool stale});

Future<_Open> _launch(WidgetTester tester) async {
  final dir = Directory.systemTemp.createTempSync('pace-widget-navigation-');
  addTearDown(() => dir.deleteSync(recursive: true));
  final store = File('${dir.path}/pace-v1.json');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  String? scope;
  Obj? pending;
  var initialized = false;
  messenger.setMockMethodCallHandler(_channel, (call) async {
    if (call.method == 'publish') {
      scope = (call.arguments as Map)['scope'] as String;
    }
    if (call.method == 'takeOpen') {
      initialized = true;
      final current = pending;
      pending = null;
      return current;
    }
    return true;
  });
  addTearDown(() => messenger.setMockMethodCallHandler(_channel, null));

  final day = dayOf('2026-12-27');
  final initial = {
    ...emptyCalendar(),
    'seq': 9,
    'data': <Obj>[
      {
        'id': 9,
        't': '合成昨日原件',
        'd': day - 1,
        's': 540,
        'e': 600,
        'p': 0,
        'rem': 0,
      },
      {
        'id': 7,
        't': '合成截止任务',
        'd': null,
        's': 540,
        'e': 600,
        'task': true,
        'done': false,
        'p': 0,
        'rem': 0,
        'priority': 3,
        'due': day * 1440 + 660,
      },
    ],
    'countdowns': <Obj>[
      {'id': 8, 'day': day + 1, 'title': '合成手动倒数日'},
    ],
  };
  await tester.pumpWidget(
    PaceApp(
      initial: initial,
      store: store,
      time: () => DateTime(2026, 12, 27, 10),
    ),
  );
  for (var i = 0; !initialized && i < 25; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    await tester.pump(const Duration(milliseconds: 50));
  }
  expect(initialized, isTrue, reason: 'await workspace session restoration');
  expect(scope, isNotNull);

  return (String kind, {int? id, bool stale = false}) async {
    pending = {
      'kind': kind,
      'scope': stale ? 'old-workspace' : scope,
      if (id != null) 'id': id,
    };
    await messenger.handlePlatformMessage(
      _channel.name,
      _channel.codec.encodeMethodCall(const MethodCall('openReady')),
      (_) {},
    );
    await tester.pumpAndSettle();
    expect(pending, isNull);
  };
}
