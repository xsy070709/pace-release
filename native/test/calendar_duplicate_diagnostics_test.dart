import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/calendar_duplicate_diagnostics.dart';
import 'package:pace/main.dart';

String uid(int n) => List.filled(32, ['a', 'b', 'c', 'd', 'e'][n - 1]).join();
final day = dayOf('2027-01-01');
Obj event(
  int n, {
  String title = '合成同名安排',
  int? d,
  int s = 540,
  int e = 600,
  bool allDay = false,
  int? endDay,
}) => {
  'id': n,
  'device_uid': uid(n),
  't': title,
  'd': d ?? day,
  if (allDay) ...{
    'all_day': true,
    'endDay': endDay ?? day + 1,
  } else ...{
    's': s,
    'e': e,
  },
  'task': false,
  'p': 0,
  'done': false,
  'rem': 0,
  'loc': '教室$n',
  'remark': '说明$n',
};
Obj base() => {
  'title': '合成同名安排',
  'start': DateTime.utc(2027, 1, 1, 9).millisecondsSinceEpoch,
  'end': DateTime.utc(2027, 1, 1, 10).millisecondsSinceEpoch,
  'location': '',
  'description': '',
};
Obj mapping(
  int n, {
  Object? id = '17',
  String? marker,
  String? source,
  bool exported = false,
}) => {
  'id': id,
  'sourceUid': source ?? 'source-$n',
  'marker': marker ?? '',
  'base': base(),
  'exported': exported,
  'zone': 'Asia/Shanghai',
};
const keyA = '[1,"account-a","synthetic","甲日历"]';
const keyB = '[2,"account-b","synthetic","乙日历"]';

void main() {
  test('同标题同时间不同来源仅中性比较，全天/跨日/时间边界不混淆', () {
    final rows = [
      event(1),
      event(2),
      event(3, allDay: true),
      event(4, allDay: true, endDay: day + 2),
      event(5, s: 0, e: 1440),
    ];
    final maps = {
      keyA: {uid(1): mapping(1)},
      keyB: {uid(2): mapping(2)},
    };
    final before = jsonEncode([rows, maps]);
    final r = diagnoseLocalCalendarDuplicates(rows, maps);
    expect(r.groups, hasLength(1));
    final g = r.groups.single;
    expect(g.hasWritebackClue, isFalse);
    expect(g.clues, {CalendarDuplicateClue.sameTime});
    expect(g.differentSources, isTrue);
    expect(
      g.records.map((r) => r.sources.single),
      unorderedEquals(['甲日历 · account-a · 曾关联', '乙日历 · account-b · 曾关联']),
    );
    expect(jsonEncode([rows, maps]), before);
    final crossing = diagnoseLocalCalendarDuplicates([
      event(1, s: 1380, e: 1500),
      event(2, s: 1380, e: 1500),
      event(3, d: day + 1, s: 0, e: 60),
    ], {});
    expect(
      crossing.groups.single.records.first.timeLabel,
      '2027-01-01 23:00 至 2027-01-02 01:00',
    );
    final allDay = diagnoseLocalCalendarDuplicates([
      event(1, allDay: true, endDay: day + 3),
      event(2, allDay: true, endDay: day + 3),
      event(3, s: 0, e: 4320),
    ], {});
    expect(
      allDay.groups.single.records.first.timeLabel,
      '2027-01-01 至 2027-01-03 全天（含结束日）',
    );
  });

  test('精确保存的同来源 marker + Provider ID + 来源 UID 仅线索，可显示不同时间', () {
    final original = event(1, title: '原计划');
    final echo = event(2, title: '修改后的安排', d: day + 2);
    final marker = 'pace://event/${uid(1)}';
    final raw = {
      keyA: {
        uid(1): mapping(
          1,
          marker: marker,
          source: 'same-provider',
          exported: true,
        ),
        uid(2): mapping(2, marker: marker, source: 'same-provider'),
      },
    };
    final report = diagnoseLocalCalendarDuplicates([original, echo], raw);
    expect(report.groups.single.clues, {
      CalendarDuplicateClue.savedMirrorMarker,
    });
    expect(
      report.groups.single.records.map((r) => r.timeLabel).toSet(),
      hasLength(2),
    );
    expect(
      report.groups.single.records.first.sources.single,
      contains('有写回记录'),
    );
    expect(
      report.groups.single.records.last.sources.single,
      contains('写回关联待核实'),
    );
    // Identical marker string alone (wrong row or wrong calendar) is insufficient.
    raw[keyA]![uid(2)]!['id'] = 'other';
    expect(
      diagnoseLocalCalendarDuplicates([original, echo], raw).groups,
      isEmpty,
    );
    raw[keyA]![uid(2)]!['id'] = '17';
    // An empty sourceUid is no independent identity confirmation, even
    // when the saved row ID and marker happen to coincide.
    raw[keyA]![uid(1)]!['sourceUid'] = '';
    raw[keyA]![uid(2)]!['sourceUid'] = '';
    expect(
      diagnoseLocalCalendarDuplicates([original, echo], raw).groups,
      isEmpty,
    );
    final neutral =
        diagnoseLocalCalendarDuplicates([
          event(1),
          event(2),
        ], raw).groups.single;
    expect(neutral.hasWritebackClue, isFalse);
    expect(
      neutral.records.map((r) => r.sources.single),
      everyElement(contains('写回关联待核实')),
    );
    raw[keyA]![uid(1)]!['sourceUid'] = 'same-provider';
    raw[keyA]![uid(2)]!['sourceUid'] = 'same-provider';
    final separate = {
      keyA: {uid(1): raw[keyA]![uid(1)]!},
      keyB: {uid(2): raw[keyA]![uid(2)]!},
    };
    expect(
      diagnoseLocalCalendarDuplicates([original, echo], separate).groups,
      isEmpty,
    );
  });

  test('历史写回内容仅在同来源形成线索，未核实 pending marker、重复 UID 不关联', () {
    final rows = [event(1), event(2), event(3)];
    final historical = {
      keyA: {
        uid(1): mapping(1, exported: true),
        uid(2): mapping(2, id: 'different'),
      },
      keyB: {uid(3): mapping(3)},
    };
    final g = diagnoseLocalCalendarDuplicates(rows, historical).groups.single;
    expect(g.records, hasLength(3));
    expect(g.clues, contains(CalendarDuplicateClue.priorWriteback));
    expect(g.differentSources, isTrue);
    expect(
      g.records.where((r) => r.hasWritebackClue).map((r) => r.snapshot['id']),
      unorderedEquals([1, 2]),
    );
    expect(
      g.records.singleWhere((r) => r.snapshot['id'] == 3).hasWritebackClue,
      isFalse,
    );

    final pending = {
      keyA: {uid(1): mapping(1, id: null, exported: true), uid(2): mapping(2)},
    };
    expect(
      diagnoseLocalCalendarDuplicates(
        rows,
        pending,
      ).groups.single.hasWritebackClue,
      isFalse,
    );
    final badUid = [
      event(1),
      {...event(2), 'device_uid': uid(1)},
    ];
    final group =
        diagnoseLocalCalendarDuplicates(badUid, historical).groups.single;
    expect(group.hasWritebackClue, isFalse);
    expect(
      group.records.map((r) => r.sources.single),
      everyElement('本机关联有歧义，尚未核实'),
    );
    final sameId = [
      event(1),
      {...event(2), 'id': 1},
    ];
    expect(
      diagnoseLocalCalendarDuplicates(
        sameId,
        historical,
      ).groups.single.records.map((r) => r.canOpen),
      everyElement(isFalse),
    );
  });

  test('任务、损坏日程和未知映射不泄漏 Provider ID、不触发诊断错误', () {
    final rows = [
      event(1),
      event(2),
      {...event(3), 'task': true},
      {...event(4), 'e': -1},
      {...event(5), 'd': 'broken'},
    ];
    final maps = {
      'opaque-provider-secret': {uid(1): mapping(1, id: 'provider-row-secret')},
      'bad': 17,
    };
    final g = diagnoseLocalCalendarDuplicates(rows, maps).groups.single;
    expect(g.records, hasLength(2));
    expect(g.hasWritebackClue, isFalse);
    final labels = g.records.expand((r) => r.sources).join();
    expect(labels, contains('已关联手机日历'));
    expect(labels, isNot(contains('opaque-provider-secret')));
    expect(labels, isNot(contains('provider-row-secret')));
  });

  test('大量日程索引不做全量两两比较，合法大型日历仍仅生成实际组', () {
    final rows = <Obj>[
      for (var i = 0; i < 20000; i++)
        {
          'id': i + 1,
          't': 'unique-$i',
          'd': day,
          's': 540,
          'e': 600,
          'task': false,
        },
      {
        'id': 20001,
        't': 'unique-1',
        'd': day,
        's': 540,
        'e': 600,
        'task': false,
      },
    ];
    final watch = Stopwatch()..start();
    final result = diagnoseLocalCalendarDuplicates(rows, {});
    watch.stop();
    expect(result.groups, hasLength(1));
    expect(result.groups.single.records, hasLength(2));
    expect(result.groups.single.hasWritebackClue, isFalse);
    // Evidence only, not a machine-dependent timing threshold.
    print(
      'duplicate diagnostics 20,001 rows / 1 group: ${watch.elapsedMilliseconds} ms',
    );
  });

  Obj workspace(String title, {String? account}) => {
    ...emptyCalendar(),
    'seq': 2,
    'data': [event(1, title: title), event(2, title: title)],
    'deviceCalendars': {
      keyA: {uid(1): mapping(1, exported: true), uid(2): mapping(2, id: '18')},
    },
    if (account != null)
      'cloud': {
        'origin': 'https://example.invalid',
        'username': account,
        'revision': 1,
        'digest': '0',
        'seq': 0,
      },
  };

  Future<PaceState> open(WidgetTester t, Obj initial, {File? store}) async {
    t.view.physicalSize = const Size(1200, 850);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    await t.pumpWidget(
      PaceApp(
        initial: initial,
        store: store,
        time: () => DateTime(2027, 1, 1, 9),
      ),
    );
    await t.pumpAndSettle();
    return t.state<PaceState>(find.byType(PaceHome));
  }

  Future<void> showDiagnostics(WidgetTester t, PaceState state) async {
    await t.tap(find.byTooltip('步调设置').first);
    await t.pumpAndSettle();
    final tile = find.byKey(const ValueKey('local-duplicate-diagnostics'));
    await t.ensureVisible(tile);
    await t.tap(tile);
    await t.pumpAndSettle();
  }

  testWidgets('无日历权限也能从设置查看，点击忽略不读不写原始文件/Provider', (t) async {
    final dir = Directory.systemTemp.createTempSync('pace-diagnostics-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/pace.json');
    final initial = workspace('仅本机的合成日程');
    file.writeAsStringSync(jsonEncode(initial));
    const calendar = MethodChannel('pace/device_calendar');
    final calls = <String>[];
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(calendar, (call) async {
      calls.add(call.method);
      return false;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(calendar, null));
    final app = await open(t, initial, store: file);
    final before = jsonEncode(app.workspace), bytes = file.readAsBytesSync();
    await showDiagnostics(t, app);
    expect(find.text('检查重复日程'), findsWidgets);
    expect(find.textContaining('可能的重复日程'), findsOneWidget);
    expect(find.textContaining('不访问手机日历'), findsOneWidget);
    expect(find.textContaining('曾写回，关联待核实'), findsOneWidget);
    expect(calls, isEmpty);
    await t.tap(find.text('保留原件并关闭'));
    await t.pumpAndSettle();
    expect(jsonEncode(app.workspace), before);
    expect(file.readAsBytesSync(), bytes);
    expect(calls, isEmpty);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('普通用户可从诊断回到确切原日程详情，不保存不联调第二来源', (t) async {
    final app = await open(t, workspace('详情入口合成安排'));
    final before = jsonEncode(app.workspace);
    await showDiagnostics(t, app);
    final first = find.byKey(const ValueKey('duplicate-detail-1'));
    await t.ensureVisible(first);
    await t.tap(first);
    await t.pumpAndSettle();
    expect(find.text('详情入口合成安排'), findsWidgets);
    expect(find.text('编辑'), findsOneWidget); // ordinary original detail
    expect(find.text('教室1'), findsOneWidget);
    expect(jsonEncode(app.workspace), before);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('手机日历权限拒绝后仍可读本机诊断，不再次申请任何权限', (t) async {
    const channel = MethodChannel('pace/device_calendar');
    final calls = <String>[];
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      return false;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final app = await open(t, workspace('权限不足的已存安排'));
    app.openDeviceCalendar();
    await t.pumpAndSettle();
    expect(calls, ['permission']);
    final before = jsonEncode(app.workspace);
    final check = find.byKey(const ValueKey('phone-duplicate-diagnostics'));
    await t.ensureVisible(check);
    await t.tap(check);
    await t.pumpAndSettle();
    expect(find.textContaining('可能的重复日程'), findsOneWidget);
    expect(calls, ['permission']);
    await t.tap(find.text('保留原件并关闭'));
    await t.pumpAndSettle();
    expect(calls, ['permission']);
    expect(jsonEncode(app.workspace), before);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('紧凑手机的大字诊断可滚动，不溢出且可关闭', (t) async {
    final app = await open(t, workspace('长标题合成日程用于阅读小屏上的来源与时间'));
    t.view.physicalSize = const Size(390, 780);
    t.platformDispatcher.textScaleFactorTestValue = 1.4;
    addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
    await t.pumpAndSettle();
    await showDiagnostics(t, app);
    expect(find.text('保留原件并关闭'), findsOneWidget);
    expect(t.takeException(), isNull);
    await t.drag(find.byType(ListView).last, const Offset(0, -200));
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);
    await t.tap(find.text('保留原件并关闭'));
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('换号时旧诊断及旧详情入口立即失效，即使按下后换号再松开也不会泄漏', (t) async {
    final alice = workspace('甲账号私有合成安排', account: 'alice');
    final bob = workspace('乙账号私有合成安排', account: 'bob');
    final app = await open(t, alice);
    await showDiagnostics(t, app);
    final first = find.byKey(const ValueKey('duplicate-detail-1'));
    await t.ensureVisible(first);
    await t.pumpAndSettle();
    final gesture = await t.startGesture(t.getCenter(first));
    app.publishWorkspaceForTest(bob, switchProfile: true);
    await gesture.up();
    await t.pumpAndSettle();
    expect(find.textContaining('甲账号私有合成安排'), findsNothing);
    expect(find.text('编辑'), findsNothing);
    expect(find.textContaining('账号或本机内容已变化'), findsOneWidget);
    expect(app.data.map((r) => r['t']), everyElement('乙账号私有合成安排'));
    await t.pumpWidget(const SizedBox.shrink());
  });
}
