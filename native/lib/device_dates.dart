import 'schedule_dates.dart';

typedef _Row = Map<String, dynamic>;

// Android stores both boundaries of an all-day event as UTC midnight. PACE
// stores the civil dates. Timed events use the device clock at EACH endpoint.
class DeviceDates {
  DeviceDates({DateTime Function(int)? localAt})
    : localAt = localAt ?? DateTime.fromMillisecondsSinceEpoch;

  final DateTime Function(int) localAt;
  static const _minute = 60000;
  static const _day = 1440 * _minute;

  int _wall(int ms) {
    final t = localAt(ms);
    final day = DateTime.utc(t.year, t.month, t.day).difference(epoch).inDays;
    return day * 1440 + t.hour * 60 + t.minute;
  }

  // Preserve the exact fold chosen by the provider. For a new wall time,
  // reject gaps and ambiguous offsets rather than picking an instant silently.
  int? _instant(int wall, int? original) {
    if (original != null && _wall(original) == wall) return original;
    final guess = epoch.millisecondsSinceEpoch + wall * _minute;
    final matches = <int>{};
    for (final probe in [guess - _day, guess, guess + _day]) {
      final candidate = probe + (wall - _wall(probe)) * _minute;
      if (_wall(candidate) == wall) matches.add(candidate);
    }
    return matches.length == 1 ? matches.single : null;
  }

  _Row? read(_Row event) {
    final a = event['start'], b = event['end'], title = event['title'];
    final full = event['allDay'] ?? false;
    if (title is! String ||
        title.trim().isEmpty ||
        full is! bool ||
        (event.containsKey('description') && event['description'] is! String) ||
        (event['location'] != null && event['location'] is! String))
      return null;
    if (full) {
      if (a is! String || b is! String) return null;
      try {
        if (dayOf(a) >= dayOf(b)) return null;
      } on FormatException {
        return null;
      }
    } else if (a is! int ||
        b is! int ||
        a < -62135596800000 ||
        b > 253402300799999 ||
        a % _minute != 0 ||
        b % _minute != 0 ||
        b - a < 15 * _minute ||
        _wall(b) - _wall(a) < 15) {
      return null;
    }
    return {
      'title': title,
      'start': a,
      'end': b,
      'location': event['location'] ?? '',
      if (event.containsKey('description')) 'description': event['description'],
      if (full) 'allDay': true,
    };
  }

  _Row? write(_Row item, {Map? base}) {
    final d = item['d'];
    if (d is! int) return null;
    Object? a, b;
    if (isAllDay(item)) {
      final end = item['endDay'];
      if (end is! int || end <= d) return null;
      a = ymd(d);
      b = ymd(end);
    } else {
      final start = item['s'], end = item['e'];
      if (start is! int ||
          end is! int ||
          start < 0 ||
          start >= 1440 ||
          end - start < 15)
        return null;
      final timed = base?['allDay'] != true;
      a = _instant(d * 1440 + start, timed ? (base?['start'] as int?) : null);
      b = _instant(d * 1440 + end, timed ? (base?['end'] as int?) : null);
    }
    return read({
      'title': item['t'],
      'start': a,
      'end': b,
      'location': item['loc'] ?? '',
      if (base?.containsKey('description') ?? item.containsKey('remark'))
        'description': item['remark'] ?? '',
      'allDay': isAllDay(item),
    });
  }

  _Row bounds(_Row event) {
    if (event['allDay'] == true) {
      return {
        'd': dayOf(event['start']),
        'endDay': dayOf(event['end']),
        'all_day': true,
      };
    }
    final start = _wall(event['start']), end = _wall(event['end']);
    final d = minuteDay(start);
    return {'d': d, 's': start % 1440, 'e': end - d * 1440};
  }

  void apply(_Row item, _Row event) {
    if (event['allDay'] == true) {
      if (!isAllDay(item)) item['rem'] = 0;
      item
        ..remove('s')
        ..remove('e');
    } else {
      item
        ..remove('all_day')
        ..remove('endDay');
    }
    item.addAll({
      ...bounds(event),
      't': event['title'],
      'short': String.fromCharCodes((event['title'] as String).runes.take(2)),
      'loc': event['location'],
      if (event.containsKey('description')) 'remark': event['description'],
    });
  }
}
