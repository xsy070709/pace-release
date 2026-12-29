import 'schedule_dates.dart';

typedef _Row = Map<String, dynamic>;

/// Presentation-only data derived from one successfully committed workspace.
/// All dates are civil minutes relative to PACE's 2026-11-30 epoch.
class DesktopWidgetSnapshot {
  DesktopWidgetSnapshot({
    required this.scope,
    required DateTime time,
    required Iterable<_Row> rows,
    Iterable<_Row> manualCountdowns = const [],
    this.theme = 'cool',
    this.followSystem = true,
  }) : updatedAt = time.millisecondsSinceEpoch,
       firstDay =
           DateTime.utc(
             time.year,
             time.month,
             time.day,
           ).difference(epoch).inDays {
    final records = <int, int>{};
    for (final row in rows) {
      if (row['id'] case final int id when id > 0) {
        records.update(id, (count) => count + 1, ifAbsent: () => 1);
      }
    }
    final start = firstDay * 1440;
    _now = start + time.hour * 60 + time.minute;
    final stop = (firstDay + coverageDays) * 1440;
    for (final row in rows) {
      final id = row['id'], value = row['t'];
      final title = _title(value);
      if (records[id] != 1 || title == null) continue;
      final item = <String, dynamic>{'id': id, 'title': title};
      if (row['task'] == true) {
        if (row['done'] == true) {
          completedTaskCount++;
          continue;
        }
        final due = row['due'];
        tasks.add({...item, if (due is int && due != 0) 'due': due});
        continue;
      }
      if (row['d'] is! int) continue;
      final allDay = isAllDay(row);
      if (allDay
          ? row['endDay'] is! int
          : row['s'] is! int || row['e'] is! int) {
        continue;
      }
      final from = allDay ? (row['d'] as int) * 1440 : startMinute(row);
      final until = allDay ? (row['endDay'] as int) * 1440 : endMinute(row);
      if (until > from) {
        for (var day = firstDay - 1; day < firstDay + coverageDays; day++) {
          if (from < (day + 1) * 1440 && until > day * 1440) {
            dayCounts.update(day, (count) => count + 1, ifAbsent: () => 1);
          }
        }
      }
      if (until <= from || from >= stop) continue;
      final entry = {...item, 'start': from, 'end': until, 'allDay': allDay};
      if (until > start) {
        agenda.add(entry);
      } else if (until > start - 1440) {
        _previousAgenda.add(entry);
      }
    }
    agenda.sort((a, b) => _order(a, b, 'start'));
    _previousAgenda.sort((a, b) => _order(a, b, 'start'));
    tasks.sort((a, b) => _order(a, b, 'due'));
    final countdownIds = <int, int>{};
    for (final row in manualCountdowns) {
      if (row['id'] case final int id when id > 0) {
        countdownIds.update(id, (count) => count + 1, ifAbsent: () => 1);
      }
    }
    for (final row in manualCountdowns) {
      final id = row['id'], day = row['day'];
      final title = _title(row['title']);
      if (countdownIds[id] == 1 && day is int && title != null) {
        countdowns.add({'id': id, 'title': title, 'day': day});
      }
    }
    // Keep the full bounded list in date order. Hosts select the nearest
    // future item against their current local day, even while PACE is closed.
    countdowns.sort((a, b) => _order(a, b, 'day'));
  }

  static const coverageDays = 8;
  static const _taskLimit = 64;
  static const _agendaLimit = 192;
  final String scope, theme;
  final bool followSystem;
  final int firstDay, updatedAt;
  late final int _now;
  int completedTaskCount = 0;
  final dayCounts = <int, int>{};
  final agenda = <_Row>[], tasks = <_Row>[], countdowns = <_Row>[];
  final _previousAgenda = <_Row>[];

  static String? _title(Object? value) {
    if (value is! String) return null;
    final title =
        String.fromCharCodes(
          value.trim().runes.take(160),
        ).replaceAll(RegExp(r'[\x00-\x1f\x7f]'), ' ').trim();
    return title.isEmpty ? null : title;
  }

  static int _order(_Row a, _Row b, String field) {
    final left = a[field] as int?, right = b[field] as int?;
    if (left == null && right != null) return 1;
    if (left != null && right == null) return -1;
    return (left ?? 0).compareTo(right ?? 0) != 0
        ? left!.compareTo(right!)
        : (a['id'] as int).compareTo(b['id'] as int);
  }

  List<_Row> _agendaForCache() {
    // Hosts discard ended events after decoding. If the buffer overflows,
    // reclaim only the expired slots needed before truncating future rows.
    var excess = agenda.length - _agendaLimit;
    if (excess <= 0) return agenda.toList();
    final result = <_Row>[];
    for (final row in agenda) {
      if (excess > 0 && (row['end'] as int) <= _now) {
        excess--;
        continue;
      }
      result.add(row);
      if (result.length == _agendaLimit) break;
    }
    return result;
  }

  List<_Row> _countdownsForCache() {
    final upcoming = countdowns.where((row) => (row['day'] as int) >= firstDay);
    final recent = countdowns.reversed.where(
      (row) => (row['day'] as int) < firstDay,
    );
    return [...upcoming, ...recent].take(_taskLimit).toList()
      ..sort((a, b) => _order(a, b, 'day'));
  }

  _Row encode() {
    final currentAgenda = _agendaForCache();
    // Keep the original agenda feed stable. Yesterday uses only the remaining
    // row budget, and dayCounts lets the grid account for truncated entries.
    final previousLimit = (_agendaLimit - currentAgenda.length).clamp(0, 48);
    return {
      'version': 1,
      'scope': scope,
      'theme': theme,
      'followSystem': followSystem,
      'taskCount': tasks.length,
      'completedTaskCount': completedTaskCount,
      'dayCounts': {
        for (var day = firstDay - 1; day < firstDay + coverageDays; day++)
          day.toString(): dayCounts[day] ?? 0,
      },
      'deadlineCount': tasks.where((row) => row.containsKey('due')).length,
      'countdownCount': countdowns.length,
      'updatedAt': updatedAt,
      'firstDay': firstDay,
      'lastDay': firstDay + coverageDays - 1,
      'agendaGridFirstDay': firstDay - 1,
      'agenda': currentAgenda,
      'agendaPrevious': _previousAgenda.take(previousLimit).toList(),
      'tasks': tasks.take(_taskLimit).toList(),
      'countdowns': _countdownsForCache(),
    };
  }
}
