import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('拒绝日历权限后不读取系统日历', (tester) async {
    const channel = MethodChannel('pace/device_calendar');
    final calls = <String>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          calls.add(call.method);
          return false;
        });
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null),
    );
    await tester.pumpWidget(PaceApp(initial: emptyCalendar()));
    tester.state<PaceState>(find.byType(PaceHome)).openDeviceCalendar();
    await tester.pumpAndSettle();
    expect(calls, ['permission']);
    expect(find.textContaining('请在系统设置中允许'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('已有步调标记的手机日程按稳定标识恢复关联', (tester) async {
    const channel = MethodChannel('pace/device_calendar');
    const uid = '0123456789abcdef0123456789abcdef';
    final start = DateTime(2026, 12, 24, 9).millisecondsSinceEpoch;
    final phone = <String, dynamic>{
      'id': '42',
      'title': '已有会议',
      'start': start,
      'end': start + 3600000,
      'location': '',
      'marker': 'pace://event/$uid',
    };
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          switch (call.method) {
            case 'permission':
            case 'writePermission':
              return true;
            case 'calendars':
              return [
                {'key': 'calendar-1', 'label': '本机', 'writable': true},
              ];
            case 'snapshot':
              return {
                'events': [Map.of(phone)],
                'skipped': 0,
              };
            default:
              throw PlatformException(code: 'unexpected');
          }
        });
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null),
    );
    final initial = emptyCalendar();
    initial['seq'] = 9;
    initial['data'] = <Obj>[
      {
        'id': 9,
        'device_uid': uid,
        'd': dayOf('2026-12-24'),
        's': 540,
        'e': 600,
        't': '已有会议',
        'loc': '',
      },
    ];
    await tester.pumpWidget(PaceApp(initial: initial));
    final state = tester.state<PaceState>(find.byType(PaceHome));
    state.openDeviceCalendar();
    await tester.pumpAndSettle();
    await tester.tap(find.text('读取并同步'));
    await tester.pumpAndSettle();
    expect(state.data.length, 1);
    expect((state.deviceCalendars['calendar-1'] as Map)[uid]['id'], '42');
    state.deviceCalendars.clear();
    state.data.single['t'] = '内容不同';
    await tester.tap(find.text('读取并同步'));
    await tester.pumpAndSettle();
    expect(state.data.length, 1);
    expect(state.data.single['t'], '内容不同');
    expect(find.textContaining('手动核对'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('手机日历导入、双向更新、冲突及标识变化', (tester) async {
    const channel = MethodChannel('pace/device_calendar');
    const key = 'calendar-1';
    final start = DateTime(2026, 12, 24, 9).millisecondsSinceEpoch;
    final phone = <String, dynamic>{
      'id': '42',
      'title': '手机会议',
      'start': start,
      'end': start + 3600000,
      'location': '教室',
      'marker': '',
    };
    var writes = 0;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          switch (call.method) {
            case 'permission':
            case 'writePermission':
              return true;
            case 'calendars':
              return [
                {'key': key, 'label': '本机', 'writable': true},
              ];
            case 'snapshot':
              return {
                'events': [Map.of(phone)],
                'skipped': 0,
              };
            case 'update':
              final args = Map<String, dynamic>.from(call.arguments as Map);
              final before = Map<String, dynamic>.from(args['before'] as Map);
              expect(before['title'], phone['title']);
              phone.addAll(Map<String, dynamic>.from(args['event'] as Map));
              writes++;
              return {'id': '42'};
            default:
              throw PlatformException(code: 'unexpected');
          }
        });
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null),
    );

    await tester.pumpWidget(PaceApp(initial: emptyCalendar()));
    final state = tester.state<PaceState>(find.byType(PaceHome));
    state.openDeviceCalendar();
    await tester.pumpAndSettle();
    await tester.tap(find.text('读取并同步'));
    await tester.pumpAndSettle();
    expect(state.data.single['t'], '手机会议');
    expect(state.data.single['device_uid'], isA<String>());
    expect(state.deviceCalendars[key], isA<Map>());

    phone['title'] = '手机修改';
    await tester.tap(find.text('读取并同步'));
    await tester.pumpAndSettle();
    expect(state.data.single['t'], '手机修改');
    expect(writes, 0);

    state.data.single['t'] = '步调修改';
    await tester.tap(find.text('读取并同步'));
    await tester.pumpAndSettle();
    expect(phone['title'], '手机修改');
    expect(writes, 0);
    expect(find.textContaining('待写入'), findsOneWidget);
    await tester.tap(find.text('写入手机日历'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('继续'));
    await tester.pumpAndSettle();
    expect(phone['title'], '步调修改');
    expect(writes, 1);

    state.data.single['t'] = '步调再次修改';
    phone['title'] = '手机再次修改';
    await tester.tap(find.text('读取并同步'));
    await tester.pumpAndSettle();
    expect(state.data.single['t'], '步调再次修改');
    expect(phone['title'], '手机再次修改');
    expect(writes, 1);
    expect(find.textContaining('手动核对'), findsOneWidget);

    state.data.single.remove('device_uid');
    await tester.tap(find.text('读取并同步'));
    await tester.pumpAndSettle();
    expect(state.data.single['t'], '步调再次修改');
    expect(phone['title'], '手机再次修改');
    expect(writes, 1);
    await tester.pumpWidget(const SizedBox());
  });
}
