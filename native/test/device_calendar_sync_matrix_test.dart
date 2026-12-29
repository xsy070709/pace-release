import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    '多来源批量读取不复用为写入目标，写入须单独授权且绝不跨来源转写，provider 行 ID 留本机不进 syncWorkspace',
    (tester) async {
      const channel = MethodChannel('pace/device_calendar');
      final startA = DateTime(2027, 3, 2, 9).millisecondsSinceEpoch;
      final startB = DateTime(2027, 3, 2, 11).millisecondsSinceEpoch;
      final snapshots = <String, List<Map<String, dynamic>>>{
        'cal-ro': [
          {
            'id': 'ro-1',
            'sourceUid': 'suid-ro-1',
            'title': '只读课表',
            'start': startA,
            'end': startA + 3600000,
            'location': '一教',
            'marker': '',
          },
        ],
        'cal-work': [
          {
            'id': 'wk-1',
            'sourceUid': 'suid-wk-1',
            'title': '工作例会',
            'start': startB,
            'end': startB + 3600000,
            'location': '会议室',
            'marker': '',
          },
        ],
        'cal-personal': [],
      };
      final inserted = <Map<String, dynamic>>[];

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            switch (call.method) {
              case 'permission':
              case 'writePermission':
                return true;
              case 'calendars':
                return [
                  {'key': 'cal-ro', 'label': '只读课表', 'writable': false},
                  {'key': 'cal-work', 'label': '工作日历', 'writable': true},
                  {'key': 'cal-personal', 'label': '个人日历', 'writable': true},
                ];
              case 'snapshot':
                final key = (call.arguments as Map)['calendar'] as String;
                return {
                  'events': snapshots[key]!.map(Map<String, dynamic>.of).toList(),
                  'skipped': 0,
                  'skippedIdentities': <Obj>[],
                };
              case 'insert':
                final args = Map<String, dynamic>.from(call.arguments as Map);
                inserted.add(args);
                final key = args['calendar'] as String;
                final newId = 'ins-${inserted.length}';
                final ev = Map<String, dynamic>.from(args['event'] as Map);
                snapshots[key]!.add({
                  'id': newId,
                  'sourceUid': 'suid-$newId',
                  'title': ev['title'],
                  'start': ev['start'],
                  'end': ev['end'],
                  'location': ev['location'] ?? '',
                  'marker': args['marker'],
                });
                return {'id': newId};
              default:
                throw PlatformException(code: 'unexpected');
            }
          });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null),
      );

      final initial = emptyCalendar();
      initial['seq'] = 1;
      initial['data'] = <Obj>[
        {
          'id': 1,
          't': '本机未关联日程',
          'd': dayOf('2027-03-02'),
          's': 840,
          'e': 900,
          'loc': '',
        },
      ];

      await tester.pumpWidget(PaceApp(initial: initial));
      final state = tester.state<PaceState>(find.byType(PaceHome));
      state.openDeviceCalendar();
      await tester.pumpAndSettle();

      // Batch select all 3 calendars and read (read-only).
      await tester.tap(find.text('全选'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('读取并同步'));
      await tester.pumpAndSettle();

      expect(inserted, isEmpty);
      expect(state.data.length, 3);
      expect(state.deviceCalendars.keys, containsAll(['cal-ro', 'cal-work']));
      // Provider row IDs live only in deviceCalendars, never in syncWorkspace.
      expect(state.syncWorkspace.containsKey('deviceCalendars'), isFalse);
      expect(state.syncWorkspace.toString(), isNot(contains('suid-ro-1')));
      expect(state.syncWorkspace.toString(), isNot(contains('wk-1')));

      // Export must require explicit single writable target; "继续" disabled until picked.
      await tester.tap(find.text('写入手机日历'));
      await tester.pumpAndSettle();
      final continueBtn = find.widgetWithText(FilledButton, '继续');
      expect(tester.widget<FilledButton>(continueBtn).onPressed, isNull);
      // Read-only calendar must NOT appear as a writable target.
      expect(find.byKey(const ValueKey('target-cal-ro')), findsNothing);

      // Select cal-personal: ONLY unlinked local event is exported; cal-ro & cal-work are NEVER cross-written.
      await tester.tap(find.byKey(const ValueKey('target-cal-personal')));
      await tester.pumpAndSettle();
      await tester.tap(continueBtn);
      await tester.pumpAndSettle();

      expect(inserted.length, 1);
      expect(inserted.single['calendar'], 'cal-personal');
      expect((inserted.single['event'] as Map)['title'], '本机未关联日程');
      expect(snapshots['cal-personal']!.length, 1);

      // Subsequent read + write with no edits must NOT loop or duplicate inserts.
      await tester.tap(find.text('读取并同步'));
      await tester.pumpAndSettle();
      expect(state.data.length, 3);
      await tester.tap(find.text('写入手机日历'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('target-cal-personal')));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, '继续'));
      await tester.pumpAndSettle();
      expect(inserted.length, 1);

      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    '他端已携带 device_uid 的日程不重复导出，手机端外部删除计入核对且不静默删写或复活，写入不确定占位阻止重复新增',
    (tester) async {
      const channel = MethodChannel('pace/device_calendar');
      const foreignDeviceUid = 'abcdef0123456789abcdef0123456789';
      final start = DateTime(2027, 3, 3, 10).millisecondsSinceEpoch;
      final phoneEvents = <Map<String, dynamic>>[
        {
          'id': 'p-100',
          'sourceUid': 'suid-100',
          'title': '将被外部删除的日程',
          'start': start,
          'end': start + 3600000,
          'location': '',
          'marker': '',
        },
      ];
      var insertCount = 0;
      var failInsertMode = '';

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            switch (call.method) {
              case 'permission':
              case 'writePermission':
                return true;
              case 'calendars':
                return [
                  {'key': 'cal-1', 'label': '主日历', 'writable': true},
                ];
              case 'snapshot':
                return {
                  'events': phoneEvents.map(Map<String, dynamic>.of).toList(),
                  'skipped': 0,
                  'skippedIdentities': <Obj>[],
                };
              case 'insert':
                insertCount++;
                if (failInsertMode == 'not_started') {
                  throw PlatformException(code: 'insert_not_started');
                }
                if (failInsertMode == 'uncertain') {
                  throw PlatformException(code: 'calendar', message: 'lost');
                }
                return {'id': 'p-new-$insertCount'};
              default:
                throw PlatformException(code: 'unexpected');
            }
          });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null),
      );

      final initial = emptyCalendar();
      initial['seq'] = 2;
      initial['data'] = <Obj>[
        {
          'id': 1,
          't': '另一台设备已关联日程',
          'd': dayOf('2027-03-03'),
          's': 840,
          'e': 900,
          'device_uid': foreignDeviceUid,
        },
        {
          'id': 2,
          't': '待导出本机日程',
          'd': dayOf('2027-03-03'),
          's': 960,
          'e': 1020,
        },
      ];

      await tester.pumpWidget(PaceApp(initial: initial));
      final state = tester.state<PaceState>(find.byType(PaceHome));
      state.openDeviceCalendar();
      await tester.pumpAndSettle();

      // 1. Read phone event, then delete it externally on phone -> flagged for review, never auto-deleted or re-inserted.
      await tester.tap(find.text('读取并同步'));
      await tester.pumpAndSettle();
      expect(state.data.any((e) => e['t'] == '将被外部删除的日程'), isTrue);

      phoneEvents.clear();
      await tester.tap(find.text('读取并同步'));
      await tester.pumpAndSettle();
      expect(state.data.any((e) => e['t'] == '将被外部删除的日程'), isTrue);
      expect(find.textContaining('需手动核对'), findsOneWidget);

      // 2. Pre-dispatch refusal (insert_not_started) rolls back device_uid cleanly;
      //    foreignDeviceUid event is NEVER exported blindly (prevents cross-device duplicate loop).
      failInsertMode = 'not_started';
      await tester.tap(find.text('写入手机日历'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('继续'));
      await tester.pumpAndSettle();
      expect(insertCount, 1);
      expect(state.byId(2)!['device_uid'], isNull);

      // 3. Uncertain insert failure leaves pending placeholder (id == null) and blocks duplicate inserts until reviewed.
      failInsertMode = 'uncertain';
      await tester.tap(find.text('写入手机日历'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('继续'));
      await tester.pumpAndSettle();
      expect(insertCount, 2);
      final pendingUid = state.byId(2)!['device_uid'] as String?;
      expect(pendingUid, isNotNull);
      expect((state.deviceCalendars['cal-1'] as Map)[pendingUid]!['id'], isNull);
      expect(find.text('核对待写日程'), findsOneWidget);

      // Trying to write again while unresolved must NOT invoke insert a 3rd time.
      failInsertMode = '';
      await tester.tap(find.text('写入手机日历'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('继续'));
      await tester.pumpAndSettle();
      expect(insertCount, 2);
      expect(find.textContaining('上次写入未核实'), findsOneWidget);

      // Explicit review -> abandon clears placeholder without touching phone.
      await tester.tap(find.text('核对待写日程'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('确认未新增，放弃写入'));
      await tester.pumpAndSettle();
      expect(state.byId(2)!['device_uid'], isNull);
      expect(find.textContaining('已放弃本次写入'), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
    },
  );
}
