import 'dart:convert';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/device_dates.dart';
import 'package:pace/main.dart';

int ms(String utc) => DateTime.parse(utc).millisecondsSinceEpoch;

Obj phone(int start, int end) => {
  'title': '夜间值班',
  'location': '甲',
  'start': start,
  'end': end,
};

void main() {
  final spring = ms('2026-03-08T07:00Z');
  final autumn = ms('2026-11-01T06:00Z');
  final dates = DeviceDates(
    localAt:
        (i) => DateTime.fromMillisecondsSinceEpoch(
          i,
          isUtc: true,
        ).add(Duration(hours: i >= spring && i < autumn ? -4 : -5)),
  );

  test('全天日期跨年和闰日不经当地时区，切回定时无残留', () {
    final item = <String, dynamic>{'s': 123, 'e': 245, 'rem': 15};
    for (final start in [
      '2026-12-31',
      '2028-02-29',
      '2026-03-08',
      '2026-11-01',
    ]) {
      for (final days in [1, 2, 7]) {
        final event = <String, dynamic>{
          'title': '假期',
          'location': '',
          'allDay': true,
          'start': start,
          'end': ymd(dayOf(start) + days),
        };
        dates.apply(item, dates.read(event)!);
        expect(item['endDay'] - item['d'], days);
        expect(item.containsKey('s') || item.containsKey('e'), isFalse);
        expect(item['rem'], 0);
        expect(dates.write(item), event);
      }
    }
    final shift = phone(ms('2027-01-01T04:30Z'), ms('2027-01-01T05:30Z'));
    dates.apply(item, shift);
    expect(item.containsKey('all_day') || item.containsKey('endDay'), isFalse);
    expect(item['d'], dayOf('2026-12-31'));
    expect([item['s'], item['e']], [1410, 1470]);
    expect(dates.write(item), shift);
  });

  test('春季跳时的跨日排班按两个端点换算，缺失的当地时刻拒绝写回', () {
    final row = phone(ms('2026-03-08T04:30Z'), ms('2026-03-08T07:30Z'));
    final item = <String, dynamic>{};
    dates.apply(item, row);
    expect(item['e'] - item['s'], 240);
    expect(dates.write(item), row);
    item['e'] = 1440 + 150;
    expect(dates.write(item, base: row), isNull);
  });

  test('回拨重复小时只按原始瞬时还原，新设歧义时间和反向墙钟都不猜', () {
    for (final hour in [5, 6]) {
      final row = phone(ms('2026-11-01T0${hour}:15Z'), ms('2026-11-01T08:15Z'));
      final item = <String, dynamic>{};
      dates.apply(item, row);
      expect(item['s'], 75);
      expect(dates.write(item), isNull);
      item['t'] = '留守';
      expect(dates.write(item, base: row), {...row, 'title': '留守'});
      item['s'] = 90;
      expect(dates.write(item, base: row), isNull);
    }
    expect(dates.read(phone(autumn - 900000, autumn + 900000)), isNull);
  });

  test('两次换季前后按十五分钟采样，保留所有可表示的原始端点', () {
    for (final change in [spring, autumn]) {
      for (int step = -144; step <= 144; step++) {
        final start = change + step * 900000;
        for (final hours in [2, 12, 27]) {
          final row = phone(start, start + hours * 3600000);
          final item = <String, dynamic>{};
          dates.apply(item, dates.read(row)!);
          expect(dates.write(item, base: row), row);
        }
      }
    }
  });

  test('无效日期、非分钟精度及混合类型不导入', () {
    final old = phone(0, 3600000);
    for (final wrong in [
      {...old, 'allDay': true},
      {...old, 'end': 123},
      {...old, 'start': -1},
      {...old, 'allDay': true, 'start': '2027-02-29', 'end': '2027-03-01'},
      {...old, 'allDay': true, 'start': '2027-01-02', 'end': '2027-01-02'},
    ]) {
      expect(dates.read(wrong), isNull);
    }
  });

  testWidgets('同源 UID 重编号可恢复，重复和行号回收保留冲突，跨日和全天可双向更新', (t) async {
    const channel = MethodChannel('pace/device_calendar');
    const key = 'synthetic';
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final row = <String, dynamic>{
      'id': '42',
      'sourceUid': 'event-A',
      'zone': 'UTC',
      'endZone': '',
      'marker': '',
      'title': '跨年假',
      'start': '2026-12-31',
      'end': '2027-01-03',
      'allDay': true,
      'location': '',
    };
    List<Obj> rows = [row];
    List<Obj>? skipped = [];
    int writes = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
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
            'events': rows,
            'skipped': skipped?.length ?? 1,
            if (skipped != null) 'skippedIdentities': skipped,
          };
        case 'update':
          final args = call.arguments as Map;
          expect(args['id'], row['id']);
          for (final field in [
            'sourceUid',
            'zone',
            'endZone',
            'marker',
            'start',
            'end',
          ]) {
            expect(args['before'][field], row[field]);
          }
          row.addAll(Obj.from(args['event'] as Map));
          writes++;
          return {'id': row['id']};
        default:
          throw StateError(call.method);
      }
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    Future<PaceState> open(Obj initial) async {
      await t.pumpWidget(PaceApp(initial: initial));
      final app = t.state<PaceState>(find.byType(PaceHome));
      app.openDeviceCalendar();
      await t.pumpAndSettle();
      return app;
    }

    Future<void> sync({bool write = false}) async {
      await t.tap(find.text(write ? '写入手机日历' : '读取并同步'));
      await t.pumpAndSettle();
      if (write) {
        await t.tap(find.text('继续'));
        await t.pumpAndSettle();
      }
    }

    var app = await open(emptyCalendar());
    await sync();
    final uid = app.data.single['device_uid'];
    expect(app.data.single['endDay'], dayOf('2027-01-03'));
    expect(app.data.single.containsKey('s'), isFalse);
    final saved = Obj.from(jsonDecode(jsonEncode(app.workspace)));
    await t.pumpWidget(const SizedBox());
    app = await open(saved);
    row['id'] = '142';
    app.data.single['endDay'] = dayOf('2027-01-04');
    for (final hidden in <List<Obj>?>[
      [
        {'id': '42', 'sourceUid': 'event-A', 'marker': ''},
      ],
      [
        {'id': '42', 'sourceUid': 'other', 'marker': ''},
      ],
      [
        {'id': '777', 'sourceUid': 'event-A', 'marker': ''},
      ],
      [
        {'id': '777', 'sourceUid': 'other', 'marker': 'pace://event/$uid'},
      ],
      null, // older bridge gives a count but no identities
    ]) {
      skipped = hidden;
      await sync(write: true);
      expect(writes, 0);
      expect(find.textContaining('手动核对'), findsOneWidget);
      await sync();
      expect(app.deviceCalendars[key][uid]['id'], '42');
      expect(app.data.single['endDay'], dayOf('2027-01-04'));
    }
    skipped = [
      {'id': '777', 'sourceUid': 'other', 'marker': ''},
    ];
    app.data.single['endDay'] = dayOf('2027-01-03');
    await sync();
    expect(app.data.single['device_uid'], uid);
    expect(app.deviceCalendars[key][uid]['id'], '142');
    app.data.single['endDay'] = dayOf('2027-01-04');
    await sync(write: true);
    expect(row['end'], '2027-01-04');
    expect(writes, 1);
    rows = [
      row,
      {...row, 'id': '199', 'title': '另一项'},
    ];
    await sync();
    expect(find.textContaining('手动核对'), findsOneWidget);
    expect(app.data.single['t'], '跨年假');
    rows = [row];
    row
      ..['sourceUid'] = 'unrelated'
      ..['title'] = '其他记录';
    await sync(write: true);
    expect(app.data.single['t'], '跨年假');
    expect(writes, 1);
    final instant = DateTime(2026, 12, 31, 23, 30).millisecondsSinceEpoch;
    row
      ..remove('allDay')
      ..addAll(phone(instant, instant + 3600000))
      ..['sourceUid'] = 'event-A'
      ..['zone'] = 'Asia/Shanghai'
      ..['endZone'] = 'Europe/Paris';
    await sync();
    expect(app.data.single.containsKey('endDay'), isFalse);
    expect(app.data.single['e'], 1470);
    app.data.single['e'] = 1530;
    await sync(write: true);
    expect(writes, 2);
    expect(row['end'], instant + 7200000);
    await sync();
    expect(app.deviceCalendars[key][uid]['zone'], 'Asia/Shanghai');
    expect(app.deviceCalendars[key][uid]['endZone'], 'Europe/Paris');
    row..addAll({
      'allDay': true,
      'start': '2028-02-29',
      'end': '2028-03-01',
      'zone': 'UTC',
    });
    await sync();
    expect(app.data.single.containsKey('s'), isFalse);
    expect(app.data.single['endDay'], dayOf('2028-03-01'));
    expect(writes, 2);
    await t.pumpWidget(const SizedBox());
  });
}
