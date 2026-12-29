import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';

void main() {
  test('PACE v1 的零点、负日序与旧 JSON 不迁移', () async {
    final temp = await Directory.systemTemp.createTemp('pace-v1-dates');
    addTearDown(() => temp.delete(recursive: true));
    final file = File('${temp.path}/pace-v1.json');
    const original =
        '{"data":[{"d":24,"s":540,"e":600,"due":35640,"task":true}],"seq":1}';
    await file.writeAsString(original);
    final saved = await readCalendar(file);
    expect(saved, jsonDecode(original));
    expect(ymd(0), '2026-11-30');
    expect(ymd(-1), '2026-11-29');
    expect(minuteDay(-1), -1);
    expect(ymd(24), '2026-12-24');
    expect(dayOf('2026-12-24'), 24);
    expect(assistantUtc(saved['data'].single['due']), '2026-12-24T10:00:00Z');
    expect(await file.readAsString(), original);
  });

  test('单日及跨年全天只传日期，排除结束日，反复导入一致', () {
    for (final (a, b, first, stop) in [
      ('2026-12-24', '2026-12-25', 24, 25),
      ('2026-12-31', '2027-01-03', 31, 34),
    ]) {
      final wire = {'all_day': true, 'start': a, 'end': b};
      final e = scheduleFromWire(wire);
      expect(e, {'d': first, 'endDay': stop, 'all_day': true});
      expect(occursOn(e, first - 1), isFalse);
      expect(occursOn(e, stop - 1), isTrue);
      expect(occursOn(e, stop), isFalse);
      expect(eventCurrent(e, stop * 1440 - 1), isTrue);
      expect(eventPast(e, stop * 1440), isTrue);
      expect(timedSlice(e, first), isNull);
      expect(scheduleWire(e), wire);
      expect(scheduleFromWire(scheduleWire(e)), e);
    }
  });

  test('结束端点只加一次，已过期和相邻时段不相交', () {
    const e = {'d': 24, 's': 540, 'e': 600, 'task': true, 'due': 35640};
    expect(isTimed(e), isTrue);
    expect(eventCurrent(e, 24 * 1440 + 540), isTrue);
    expect(eventCurrent(e, 24 * 1440 + 600), isFalse);
    expect(eventCurrent(e, 24 * 1440 + 630), isFalse);
    for (final s in [600, 630]) {
      expect(timedOverlapMinutes(e, {'d': 24, 's': s, 'e': s + 60}), 0);
    }
    expect(scheduleWire(e)['end'], '2026-12-24T02:00:00Z');
  });

  test('跨年夜班与午夜结束分别裁剪，次日重叠按实际分钟计算', () {
    const e = {'d': 31, 's': 1380, 'e': 1500};
    expect(timedSlice(e, 31), {'d': 31, 's': 1380, 'e': 1440});
    expect(timedSlice(e, 32), {'d': 32, 's': 0, 'e': 60});
    expect(timedSlice({...e, 'e': 1440}, 32), isNull);
    expect(eventCurrent(e, 32 * 1440 + 59), isTrue);
    expect(eventCurrent(e, 32 * 1440 + 60), isFalse);
    expect(timedOverlapMinutes(e, {'d': 32, 's': 45, 'e': 100}), 15);
    expect(timedOverlapMinutes(e, {'d': 32, 's': 60, 'e': 100}), 0);
    expect(timedOverlapMinutes(e, {'d': 32, 'all_day': true, 'endDay': 33}), 0);
  });

  test('有时区的两端各自转换，跨日与夏令时跳时保持真实时长', () {
    final e = scheduleFromWire({
      'start': '2026-12-31T10:00:00-05:00',
      'end': '2027-01-01T01:00:00+08:00',
    });
    expect(e, {'d': 31, 's': 1380, 'e': 1500});
    expect(scheduleWire(e), {
      'all_day': false,
      'start': '2026-12-31T15:00:00Z',
      'end': '2026-12-31T17:00:00Z',
    });
    expect(scheduleFromWire(scheduleWire(e)), e);
    final dst = scheduleFromWire({
      'start': '2027-03-14T01:30:00-05:00',
      'end': '2027-03-14T03:30:00-04:00',
    });
    expect(endMinute(dst) - startMinute(dst), 60);
    final earlier = scheduleFromWire({
      'start': '2026-11-29T15:30:00Z',
      'end': '2026-11-29T16:00:00Z',
    });
    expect(earlier, {'d': -1, 's': 1410, 'e': 1440});
  });

  test('非法日期、空全天区间、缺少时区和短时段拒绝写入', () {
    for (final input in [
      {'all_day': true, 'start': '2026-02-29', 'end': '2026-03-02'},
      {'all_day': true, 'start': '2026-13-01', 'end': '2027-01-04'},
      {'all_day': true, 'start': '2026-12-24', 'end': '2026-12-24'},
      {'all_day': true, 'start': '2026-12-24', 'end': '2026-12-23'},
      {'all_day': true, 'start': '2026-12-24T00:00:00Z', 'end': '2026-12-25'},
      {'start': '2026-12-24T00:00:00', 'end': '2026-12-24T01:00:00Z'},
      {'start': '2026-12-24T00:00:00Z', 'end': '2026-12-24T00:14:00Z'},
      {'start': '2026-02-29T00:00:00Z', 'end': '2026-03-01T02:00:00Z'},
    ]) {
      expect(
        () => scheduleFromWire(input),
        throwsFormatException,
        reason: '$input',
      );
    }
  });
}
