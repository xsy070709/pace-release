import 'dart:math' as math;

// PACE v1 counts civil days, not Unix days or elapsed local midnights.
final epoch = DateTime.utc(2026, 11, 30);
DateTime date(int d) => epoch.add(Duration(days: d));
String ymd(int d) => date(d).toIso8601String().split('T').first;
int minuteDay(int minute) => (minute / 1440).floor();

int dayOf(String value) {
  final parsed = DateTime.tryParse('${value}T00:00:00Z');
  if (value.length != 10 ||
      parsed == null ||
      parsed.year < 1 ||
      parsed.toIso8601String().split('T').first != value) {
    throw const FormatException('请使用有效日期 YYYY-MM-DD');
  }
  return parsed.difference(epoch).inDays;
}

typedef _Row = Map<String, dynamic>;
bool isAllDay(_Row e) => e['d'] != null && e['all_day'] == true;
bool isTimed(_Row e) => e['d'] != null && !isAllDay(e);

// Both timed endpoints are relative to midnight on d. e may exceed 1440.
int startMinute(_Row e) => (e['d'] as int) * 1440 + (e['s'] as int);
int endMinute(_Row e) => (e['d'] as int) * 1440 + (e['e'] as int);
int lastDay(_Row e) =>
    isAllDay(e) ? (e['endDay'] as int) - 1 : minuteDay(endMinute(e) - 1);
bool occursOn(_Row e, int d) =>
    e['d'] != null && e['d'] <= d && d <= lastDay(e);
bool eventPast(_Row e, int now) =>
    isAllDay(e)
        ? minuteDay(now) >= e['endDay']
        : isTimed(e) && endMinute(e) <= now;
bool eventCurrent(_Row e, int now) =>
    isAllDay(e)
        ? occursOn(e, minuteDay(now))
        : isTimed(e) && startMinute(e) <= now && now < endMinute(e);

int timedOverlapMinutes(_Row a, _Row b) {
  if (!isTimed(a) || !isTimed(b)) return 0;
  return math.max(
    0,
    math.min(endMinute(a), endMinute(b)) -
        math.max(startMinute(a), startMinute(b)),
  );
}

// Layout only. Always edit the original event, never a clipped segment.
_Row? timedSlice(_Row e, int d) {
  if (!isTimed(e) || !occursOn(e, d)) return null;
  if (e['e'] <= 1440) return e;
  return {
    ...e,
    'd': d,
    's': math.max(0, startMinute(e) - d * 1440),
    'e': math.min(1440, endMinute(e) - d * 1440),
  };
}

_Row onDay(_Row event, int? day) => {
  ...event,
  'd': day,
  if (isAllDay(event) && day != null)
    'endDay': day + (event['endDay'] as int) - (event['d'] as int),
};

// The existing assistant protocol uses Beijing wall minutes. Device calendar
// instants require the device zone at each endpoint instead.
const _assistantOffset = 480;
String assistantUtc(int minutes) => epoch
    .add(Duration(minutes: minutes - _assistantOffset))
    .toIso8601String()
    .replaceFirst('.000Z', 'Z');

int assistantWallMinute(DateTime instant) =>
    instant.toUtc().difference(epoch).inMinutes + _assistantOffset;

int assistantMinute(String value) {
  final parts = RegExp(
    r'^(\d{4}-\d{2}-\d{2})T([01]\d|2[0-3]):[0-5]\d:00(?:\.0+)?(?:Z|[+-](?:[01]\d|2[0-3]):[0-5]\d)$',
  ).firstMatch(value);
  if (parts == null) throw const FormatException('请提供带时区且精确到分钟的时间');
  dayOf(parts[1]!);
  return assistantWallMinute(DateTime.parse(value));
}

_Row scheduleWire(_Row e) =>
    isAllDay(e)
        ? {'all_day': true, 'start': ymd(e['d']), 'end': ymd(e['endDay'])}
        : {
          'all_day': false,
          'start': assistantUtc(startMinute(e)),
          'end': assistantUtc(endMinute(e)),
        };

_Row scheduleFromWire(_Row wire) {
  final a = wire['start'], b = wire['end'];
  if (a is! String ||
      b is! String ||
      (wire.containsKey('all_day') && wire['all_day'] is! bool)) {
    throw const FormatException('日程日期格式无效');
  }
  if (wire['all_day'] == true) {
    final d = dayOf(a), stop = dayOf(b);
    if (stop <= d) throw const FormatException('全天日程的结束边界必须晚于开始日期');
    return {'all_day': true, 'd': d, 'endDay': stop};
  }
  final start = assistantMinute(a), end = assistantMinute(b);
  if (end - start < 15) throw const FormatException('日程至少需要 15 分钟');
  final d = minuteDay(start);
  return {'d': d, 's': start % 1440, 'e': end - d * 1440};
}
