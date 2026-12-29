import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';

import 'cloud_test_support.dart';

// A method-channel double. The two widgets, their files, the HTTP transports
// and the HTTPS/SQLite service are real. No physical calendar is touched.
Future<void> exercisePhoneBridge({
  required WidgetTester tester,
  required bool fastRestart,
  bool echoOnly = false,
  required Key aKey,
  required Key bKey,
  required File fileA,
  required File fileB,
  required PaceState Function(Key key) state,
  required Future<void> Function(bool Function(), String) until,
  required Future<void> Function(Obj, Obj) launch,
  required Future<void> Function(Key) openAccount,
  required Future<void> Function(Key, String) login,
  required Future<void> Function(Key, String) tap,
}) async {
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const channel = MethodChannel('pace/device_calendar');
  final start = DateTime(2027, 1, 8, 23, 30).millisecondsSinceEpoch;
  Obj event(
    String id,
    String source, {
    bool allDay = false,
    String title = '同名例会',
  }) => {
    'id': id,
    'sourceUid': source,
    'marker': '',
    'title': title,
    'description': '合成说明',
    'zone': '',
    'endZone': '',
    'location': '合成地点',
    'start': allDay ? '2027-01-10' : start,
    'end': allDay ? '2027-01-12' : start + 5400000,
    if (allDay) 'allDay': true,
  };
  final calendars = <String, List<Obj>>{
    'A1': [event('1', 'private-alpha')],
    'A2': [event('1', 'private-beta', allDay: true)],
    'B1': [],
    'unselected': [event('1', 'private-hidden', title: '不能读取')],
  };
  final tombstones = <String, List<Obj>>{};
  final counts = <String, int>{};
  final snapshots = <String, int>{};
  int inserted = 0, updated = 0, deleted = 0, writePermissions = 0;
  bool writable = true;
  final clock = Stopwatch()..start();
  void log(String stage) {
    debugPrint(
      'calendar fixture +${clock.elapsedMilliseconds}ms $stage '
      'A=${state(aKey).data.length} B=${state(bKey).data.length} '
      'provider=${calendars.map((key, value) => MapEntry(key, value.length))} '
      'insert=$inserted update=$updated delete=$deleted reads=$snapshots',
    );
  }

  // A provider callback can arrive while WidgetTester.pump is guarded.
  // Check synchronously and assert the complete list outside the callback.
  final violations = <String>[];
  void requireProvider(bool condition, String message) {
    if (!condition) {
      violations.add(message);
      throw StateError(message);
    }
  }

  messenger.setMockMethodCallHandler(channel, (call) async {
    final args = Obj.from(call.arguments as Map? ?? const {});
    final key = args['calendar'] as String?;
    if (key != null) {
      requireProvider(key != 'unselected', 'unselected calendar accessed');
      counts[key] = (counts[key] ?? 0) + 1;
    }
    switch (call.method) {
      case 'access':
        return {'read': true, 'write': writable, 'zone': 'Etc/UTC'};
      case 'permission':
        return true;
      case 'writePermission':
        writePermissions++;
        return writable;
      case 'calendars':
        return [
          for (final k in calendars.keys)
            {'key': k, 'label': k, 'writable': true},
        ];
      case 'snapshot':
        snapshots[key!] = (snapshots[key] ?? 0) + 1;
        return {
          'events': calendars[key],
          'removed': tombstones[key] ?? [],
          'skipped': 0,
          'skippedIdentities': [],
        };
      case 'insert':
        requireProvider(writable, 'write without permission');
        requireProvider(key == 'B1', 'unexpected insert target');
        final id = 'b-${++inserted}';
        calendars[key]!.add({
          ...Obj.from(args['event']),
          'id': id,
          'sourceUid': 'private-$id',
          'marker': args['marker'],
          'zone': '',
          'endZone': '',
        });
        return {'id': id};
      case 'update':
      case 'removeLinked':
        requireProvider(writable, 'write without permission');
        final row = calendars[key]!.singleWhere((r) => r['id'] == args['id']);
        for (final e in Obj.from(args['before']).entries) {
          requireProvider(
            (row[e.key] ?? '') == e.value,
            'provider changed before write',
          );
        }
        if (call.method == 'update') {
          row.addAll(Obj.from(args['event']));
          updated++;
        } else {
          calendars[key]!.remove(row);
          deleted++;
        }
        return {'id': args['id']};
      default:
        throw MissingPluginException();
    }
  });
  Finder within(Key key, Finder what) =>
      find.descendant(of: find.byKey(key), matching: what);
  Future<void> click(Key key, Finder finder) async {
    final widget = within(key, finder);
    await until(() => widget.evaluate().length == 1, 'phone control $finder');
    await tester.ensureVisible(widget);
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(widget);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
  }

  // A dialog opened by another dialog lives in its own navigator route.
  // The original account stays the same, but the workspace epoch changes.
  Future<void> refreshUnderDialog(Key key, String title, String detail) async {
    final owner = state(key);
    final before = jsonEncode(owner.workspace);
    final epoch = owner.identityEpoch;
    expect(within(key, find.text(title)), findsOneWidget);
    expect(within(key, find.textContaining(detail)), findsWidgets);
    final writes = [inserted, updated, deleted];
    final active = jsonDecode(before) as Obj;
    final parked = active.remove('cloudProfiles') as Obj? ?? {};
    owner.publishWorkspaceForTest(active, parked: parked, pull: true);
    await tester.pump();
    expect(owner.identityEpoch, greaterThan(epoch));
    expect(within(key, find.text(title)), findsNothing);
    expect(within(key, find.textContaining(detail)), findsNothing);
    for (var i = 0; i < 2; i++) {
      final close = within(key, find.text('关闭')).hitTestable();
      expect(close, findsOneWidget);
      await tester.tap(close);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
    }
    expect([inserted, updated, deleted], writes);
    expect(jsonEncode(owner.workspace), before);
    expect(tester.takeException(), isNull);
  }

  Future<void> enable(Key key) async {
    final origin = key == aKey;
    if (origin) {
      // Inspect the one-click policy before the panel closes and the
      // synchronizer starts scanning the provider.
      for (final onlyOne in [false, true]) {
        state(key).openDeviceCalendar();
        final beforeWrites = [inserted, updated, deleted, writePermissions];
        if (onlyOne) {
          await click(key, find.byKey(const ValueKey('read-A1')));
          expect(within(key, find.text('连接所选 1 个日历')), findsOneWidget);
        } else {
          await until(
            () => within(key, find.text('连接全部日历')).evaluate().isNotEmpty,
            'one-click calendar action',
          );
        }
        await click(
          key,
          find.byKey(const ValueKey('connect-system-calendars')),
        );
        await until(
          () => state(key).deviceCalendarLedger()?.automatic == true,
          'read-only calendar policy durable',
        );
        final ledger = state(key).deviceCalendarLedger()!;
        expect(
          ledger.readSourceKeys,
          onlyOne ? {'A1'} : calendars.keys.toSet(),
        );
        expect(ledger.writeTargetKey, isNull);
        expect(ledger.updateOrigins, isFalse);
        expect(ledger.propagateDeletes, isFalse);
        expect([inserted, updated, deleted, writePermissions], beforeWrites);
        await click(key, find.text('停用自动同步'));
        await until(
          () => state(key).deviceCalendarLedger()?.automatic == false,
          'read-only policy disabled',
        );
        await tap(key, '关闭');
      }
      expect(state(key).cloudBinding?['scheduleNamespace'], isNotNull);
      state(key).openDeviceCalendar();
      await click(key, find.byKey(const ValueKey('read-A1')));
      await click(key, find.text('高级同步设置'));
      await refreshUnderDialog(key, '配置前台自动同步', '读取来源 · A1');
      expect(state(key).deviceCalendarLedger()!.automatic, isFalse);
    }
    await until(
      () =>
          state(key).cloudBinding?['scheduleNamespace'] != null &&
          !state(key).cloudBusyForTest,
      'upgraded account ready for device calendars',
    );
    state(key).openDeviceCalendar();
    if (origin) {
      for (final name in ['A1', 'A2']) {
        await click(key, find.byKey(ValueKey('read-$name')));
      }
    }
    await click(key, find.text('高级同步设置'));
    await click(
      key,
      find.byKey(ValueKey(origin ? 'auto-update-origins' : 'auto-target-B1')),
    );
    await click(key, find.byKey(const ValueKey('auto-deletions')));
    await click(key, find.text('确认开启自动同步'));
    await until(
      () => state(key).deviceCalendarLedger()?.automatic == true,
      'policy durable',
    );
    await tap(key, '关闭');
  }

  try {
    await enable(aKey);
    await enable(bKey);
    await until(
      () =>
          calendars['B1']!.length == 2 &&
          state(bKey).deviceCalendarLedger()!.linksForCalendar('B1').length ==
              2,
      'two source calendars reach one target with verified readback',
    );
    final target = calendars['B1']!;
    expect(target.map((r) => r['title']), ['同名例会', '同名例会']);
    expect(target.map((r) => r['marker']).toSet(), hasLength(2));
    final timed = target.singleWhere((r) => r['allDay'] != true);
    final full = target.singleWhere((r) => r['allDay'] == true);
    expect(timed['start'], start);
    expect(timed['end'], start + 5400000);
    expect(full['end'], '2027-01-12');
    expect(timed['description'], '合成说明');
    expect(state(aKey).syncWorkspace.toString(), isNot(contains('private-')));
    expect(state(bKey).syncWorkspace.toString(), isNot(contains('private-')));
    log('A1+A2 to B1');
    if (echoOnly) {
      final ids = state(aKey).data.map((r) => r['cloudId']).toSet();
      expect(ids, hasLength(2));
      final original = Obj.from(timed);
      // The account sync adapter can replace every identity field on a
      // written event while preserving its content. Run the actual
      // foreground automatic round then cloud poll, not just the planner.
      timed
        ..['id'] = 'rekeyed'
        ..['marker'] = ''
        ..['sourceUid'] = 'reassigned-provider-uid';
      final before = snapshots['B1']!;
      await until(
        () => snapshots['B1']! > before && !state(bKey).cloudBusyForTest,
        'automatic scan of rewritten provider row',
      );
      final next = snapshots['B1']!;
      await until(
        () => snapshots['B1']! > next && !state(bKey).cloudBusyForTest,
        'second automatic scan with echo unchanged',
      );
      expect(state(aKey).data.map((r) => r['cloudId']), unorderedEquals(ids));
      expect(state(bKey).data.map((r) => r['cloudId']), unorderedEquals(ids));
      // The old link and the new row are held separately. Only the new
      // provider row has an actionable review entry.
      expect(
        state(bKey).phoneReportForTest,
        contains('暂缓 2 项同步操作。待核对的疑似重复日程有 1 条。'),
      );
      expect(target, hasLength(2));
      expect([inserted, updated, deleted], [2, 0, 0]);
      log('provider identity rewritten: no duplicate cloud event');

      // Two same-title rows in one calendar still have two separate actions.
      final originalFull = Obj.from(full);
      full
        ..['id'] = 'rekeyed-all-day'
        ..['marker'] = ''
        ..['sourceUid'] = 'another-provider-uid';
      final prior = snapshots['B1']!;
      await until(
        () => snapshots['B1']! > prior && !state(bKey).cloudBusyForTest,
        'automatic scan of both rewritten provider rows',
      );
      expect(
        state(bKey).phoneReportForTest,
        contains('暂缓 4 项同步操作。待核对的疑似重复日程有 2 条。'),
      );
      expect(state(bKey).data.map((r) => r['cloudId']), unorderedEquals(ids));
      expect(target, hasLength(2));
      expect([inserted, updated, deleted], [2, 0, 0]);
      full
        ..clear()
        ..addAll(originalFull);

      // Restore stable identity. A subsequent ordinary edit must still
      // flow through the original existing cloud record, not create a new one.
      timed
        ..clear()
        ..addAll(original)
        ..['title'] = '回写后原件改期';
      await until(
        () => calendars['A1']!.single['title'] == '回写后原件改期',
        'ordinary edit follows verified identity',
      );
      expect(state(aKey).data.map((r) => r['cloudId']), unorderedEquals(ids));
      expect(state(bKey).data.map((r) => r['cloudId']), unorderedEquals(ids));
      expect(target, hasLength(2));
      expect([inserted, updated, deleted], [2, 1, 0]);
      await until(
        () =>
            !state(bKey).cloudBusyForTest &&
            (state(bKey).phoneReportForTest?.contains('待核对 0 项') ?? false),
        'review count cleared after identities restored',
      );
      log('verified identity restored and original edited');
      return;
    }
    timed.addAll({
      'title': '反向改期',
      'description': '反向说明',
      'location': '新地点',
      'start': start + 900000,
      'end': start + 6300000,
    });
    await until(
      () => calendars['A1']!.single['title'] == '反向改期',
      'target edit reaches original source',
    );
    expect(calendars['A1']!.single['start'], start + 900000);
    expect(calendars['A1']!.single['description'], '反向说明');
    expect(calendars['A1']!.single['location'], '新地点');
    expect(calendars['A2']!.single['title'], '同名例会');
    log('B edit to A original');
    target.add(
      event('external', 'private-added', title: 'B端独立新增')
        ..addAll({'start': start + 86400000, 'end': start + 90000000}),
    );
    await until(
      () => state(aKey).data.any((r) => r['t'] == 'B端独立新增'),
      'B insert reaches A',
    );
    expect(calendars['A1']!.length, 1);
    expect(calendars['A2']!.length, 1);
    final ids = state(aKey).data.map((r) => r['cloudId'] as String).toSet();
    expect(ids, hasLength(3));
    final originalTarget = jsonEncode(target);
    final originalTitles = {
      for (final row in state(aKey).data) row['cloudId']: row['t'],
    };
    // A fast client can start its next request while the other is finishing.
    // Only credit an idle sample after this client's own *new* snapshots and
    // a completed clean scan. An old report, a write, or a pending read is
    // not a completed poll.
    Future<void> cleanPoll(Map<String, int> prior, String label) async {
      final completed = <Key>{};
      await until(() {
        for (final key in [aKey, bKey]) {
          final client = state(key);
          final sources = key == aKey ? ['A1', 'A2'] : ['B1'];
          if (!client.cloudBusyForTest &&
              client.phoneReportForTest ==
                  '手机日历读取变更 0 项，写回 0 项，删除 0 项，待核对 0 项。' &&
              sources.every((s) => (snapshots[s] ?? 0) > (prior[s] ?? 0))) {
            completed.add(key);
          }
        }
        return completed.length == 2;
      }, label);
      for (final key in [aKey, bKey]) {
        final client = state(key);
        expect(client.data.map((e) => e['cloudId']), unorderedEquals(ids));
        expect({
          for (final row in client.data) row['cloudId']: row['t'],
        }, originalTitles);
        final ledger = client.deviceCalendarLedger()!;
        expect(ledger.automatic, isTrue);
        expect(ledger.writebackHalted, isFalse);
        expect(ledger.updateOrigins, key == aKey);
        expect(ledger.propagateDeletes, isTrue);
        expect(ledger.writeTargetKey, key == aKey ? isNull : equals('B1'));
        expect(
          calendars.keys.where(ledger.reads),
          unorderedEquals(key == aKey ? ['A1', 'A2'] : ['B1']),
        );
      }
      expect(jsonEncode(target), originalTarget);
      expect([inserted, updated, deleted], [2, 1, 0]);
      expect(counts['unselected'], isNull);
    }

    log('B insert to A without cross-write');
    for (var round = 1; round <= 3; round++) {
      await disposeCloudClients(tester);
      final prior = Map.of(snapshots);
      await launch(
        jsonDecode(fileA.readAsStringSync()) as Obj,
        jsonDecode(fileB.readAsStringSync()) as Obj,
      );
      await cleanPoll(prior, 'both stores reopened, poll $round');
      if (fastRestart) {
        await cleanPoll(Map.of(snapshots), 'subsequent automatic poll $round');
      }
      log('restart $round');
    }
    if (fastRestart) {
      // Leave both timers live. A must continue polling while the user has
      // B's settings open. Disable only B's phone bridge, not cloud sync.
      await openAccount(bKey);
      await tap(bKey, '关闭');
      await until(() => !state(bKey).cloudBusyForTest, 'B between requests');
      state(bKey).openDeviceCalendar();
      final beforeMenu = snapshots['A1']!;
      await until(
        () =>
            within(bKey, find.text('停用自动同步')).evaluate().length == 1 &&
            snapshots['A1']! > beforeMenu,
        'calendar controls available during peer poll',
      );
      await tap(bKey, '停用自动同步');
      await until(
        () => state(bKey).deviceCalendarLedger()?.automatic == false,
        'B stops automatic writeback',
      );
      await tap(bKey, '关闭');
      final stoppedCount = counts['B1'];
      final timedId =
          state(aKey).data.singleWhere((row) => row['t'] == '反向改期')['cloudId'];
      Future<void> updateSource(String title) async {
        calendars['A1']!.single['title'] = title;
        await until(
          () => [aKey, bKey].every(
            (key) => state(
              key,
            ).data.any((row) => row['cloudId'] == timedId && row['t'] == title),
          ),
          'cloud still delivers $title',
        );
        final stopped = state(bKey).deviceCalendarLedger()!;
        expect(stopped.automatic, isFalse);
        expect(stopped.readSourceKeys, isEmpty);
        expect(stopped.needsWrite, isFalse);
        expect(stopped.propagateDeletes, isFalse);
        expect(counts['B1'], stoppedCount);
        expect(jsonEncode(target), originalTarget);
        expect([inserted, updated, deleted], [2, 1, 0]);
        expect(counts['unselected'], isNull);
        for (final key in [aKey, bKey]) {
          expect(
            state(key).data.map((r) => r['cloudId']),
            unorderedEquals(ids),
          );
        }
      }

      await updateSource('停写后仍可读到云端日程');
      await disposeCloudClients(tester);
      await launch(
        jsonDecode(fileA.readAsStringSync()) as Obj,
        jsonDecode(fileB.readAsStringSync()) as Obj,
      );
      await updateSource('重开后仍保留停写策略');
      log('live controls and persistent stop with cloud updates');
      return;
    }
    // A missing row is not authorization to delete it. Then provide a real
    // tombstone for that exact provider ID + UID + marker in the double.
    target.remove(full);
    final oldCount = counts['B1']!;
    await until(
      () => counts['B1']! >= oldCount + 2,
      'two incomplete snapshots',
    );
    expect(state(aKey).data.length, 3);
    expect(deleted, 0);
    expect(inserted, 2);
    tombstones['B1'] = [full];
    await until(
      () => calendars['A2']!.isEmpty && state(bKey).data.length == 2,
      'explicit provider tombstone to cloud then original',
    );
    expect(calendars['A1']!.single['title'], '反向改期');
    expect(deleted, 1);
    log('verified delete only');
    // Conflict on an item whose only provider binding lives on B. Neither
    // the title nor an old choice may authorize a later version.
    final external = target.singleWhere((r) => r['id'] == 'external');
    Obj localExternal() =>
        state(bKey).data.singleWhere((r) => r['t'] == '步调改稿');
    await until(
      () => !state(bKey).cloudBusyForTest,
      'ready for simultaneous edits',
    );
    final local = state(bKey).data.singleWhere((r) => r['t'] == 'B端独立新增');
    local['t'] = '步调改稿';
    external['title'] = '手机改稿';
    state(bKey).changed();
    Future<void> review(String expected, String? choice) async {
      await until(
        () =>
            !state(bKey).cloudBusyForTest &&
            (state(bKey).phoneReportForTest?.contains('待核对 1 项') ?? false),
        'both edits held',
      );
      state(bKey).openDeviceCalendar();
      await click(bKey, find.text('核对冲突 · 步调改稿'));
      expect(
        within(bKey, find.textContaining(expected)).evaluate(),
        isNotEmpty,
      );
      if (choice == null) {
        await refreshUnderDialog(bKey, '两端都改过这条日程', expected);
      } else {
        await click(bKey, find.text(choice));
      }
    }

    await review('手机改稿', null);
    await review('手机改稿', '用步调更新手机');
    external['title'] = '手机又改了一次';
    final beforeReview = counts['B1']!;
    await tap(bKey, '关闭');
    await until(
      () => counts['B1']! > beforeReview && !state(bKey).cloudBusyForTest,
      'rescan after stale choice',
    );
    expect(external['title'], '手机又改了一次');
    expect(localExternal()['t'], '步调改稿');
    expect(updated, 1);
    await review('手机又改了一次', '用手机更新步调');
    await tap(bKey, '关闭');
    await until(
      () => state(aKey).data.any((r) => r['t'] == '手机又改了一次'),
      'chosen phone version converges',
    );
    expect(updated, 1);
    expect(state(bKey).data, hasLength(2));
    log('conflict retained, stale choice discarded, current edit accepted');
    target.add(
      event('foreign', 'private-foreign', title: '外地时区需核对')
        ..['zone'] = 'Asia/Tokyo',
    );
    final lastPoll = counts['B1']!;
    await until(
      () => counts['B1']! > lastPoll && !state(bKey).cloudBusyForTest,
      'foreign time zone is held',
    );
    expect(state(bKey).data, hasLength(2));
    expect(state(bKey).data.any((item) => item['t'] == '外地时区需核对'), isFalse);
    expect(state(bKey).phoneReportForTest, contains('待核对 1 项'));
    expect(target.removeLast()['title'], '外地时区需核对');
    log('foreign zone retained on provider only');
    writable = false;
    await until(
      () =>
          state(aKey).deviceCalendarLedger()?.writebackHalted == true &&
          state(bKey).deviceCalendarLedger()?.writebackHalted == true,
      'non-interactive access detects revoked permission on both sides',
    );
    expect([inserted, updated, deleted], [2, 1, 1]);
    final heldCounts = Map.of(counts);
    await openAccount(aKey);
    await tap(aKey, '退出登录');
    await until(
      () => within(aKey, find.text('已退出，本机数据已保留')).evaluate().isNotEmpty,
      'alice signed out',
    );
    await tap(aKey, '关闭');
    await login(aKey, 'bob');
    expect(state(aKey).data, isEmpty);
    expect(state(aKey).deviceCalendarLedger()!.links, isEmpty);
    expect(state(aKey).deviceCalendarLedger()!.automatic, isFalse);
    expect(counts, heldCounts);
    expect(counts['unselected'], isNull);
    log('permission revoked and other account isolated');
  } finally {
    debugPrint(
      'phone round status A=${state(aKey).phoneReportForTest} B=${state(bKey).phoneReportForTest}',
    );
    messenger.setMockMethodCallHandler(channel, null);
    expect(violations, isEmpty);
  }
}
