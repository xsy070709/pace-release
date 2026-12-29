import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:pace/schedule_dates.dart';
import 'package:pace/widget_snapshot.dart';

void main() {
  final time = DateTime(2026, 12, 26, 9);
  final today = dayOf('2026-12-26');
  final start = today * 1440;
  Map<String, dynamic> task(int id, int? due, {bool done = false}) => {
    'id': id,
    't': '合成待办 $id',
    'task': true,
    'due': due,
    'done': done,
    'memo': 'private body',
    'token': 'credential',
  };

  Map<String, dynamic> event(int id, int day, int from, int to) => {
    'id': id,
    't': '合成日程 $id',
    'd': day,
    's': from,
    'e': to,
  };

  Map<String, dynamic> snapshot(
    List<Map<String, dynamic>> rows, {
    DateTime? clock,
    String scope = 'synthetic-scope-a',
    List<Map<String, dynamic>> countdowns = const [],
  }) =>
      DesktopWidgetSnapshot(
        scope: scope,
        time: clock ?? time,
        rows: rows,
        manualCountdowns: countdowns,
        theme: 'warm',
        followSystem: false,
      ).encode();

  Iterable<dynamic> ids(Map<String, dynamic> value, String list) =>
      (value[list] as List).map((row) => row['id']);

  test('keeps crossing midnight and exclusive all-day boundaries', () {
    final rows = [
      event(1, today - 1, 1320, 1440),
      event(2, today - 1, 1320, 1500),
      {
        'id': 3,
        't': '跨天全天',
        'd': today - 2,
        'endDay': today + 1,
        'all_day': true,
      },
      event(4, today, 540, 600),
      event(5, today + DesktopWidgetSnapshot.coverageDays, 120, 160),
    ];
    final current = snapshot(rows);
    expect(ids(current, 'agenda'), [3, 2, 4]);
    expect(current['agendaGridFirstDay'], today - 1);
    expect(ids(current, 'agendaPrevious'), [1]);
    final allDay = (current['agenda'] as List).first as Map;
    expect(allDay['end'], start + 1440);
    final days = current['dayCounts'] as Map;
    expect(days[(today - 1).toString()], 3);
    expect(days[today.toString()], 3);
    expect(days[(today + 1).toString()], 0);
    expect(days.length, 9);
    final tomorrow = snapshot(rows, clock: DateTime(2026, 12, 27));
    expect(ids(tomorrow, 'agenda'), [5]);
  });

  test('expired rows cannot crowd upcoming events out of a full cache', () {
    final rows = [
      // At 09:00 the last of these events has just ended.
      for (var id = 1; id <= 192; id++)
        event(id, today, 348 + id - 1, 348 + id),
      event(193, today, 520, 560),
      event(194, today, 780, 840),
      event(195, today + 1, 10, 70),
    ];
    final value = snapshot(rows.reversed.toList());
    final agenda = (value['agenda'] as List).cast<Map<String, dynamic>>();
    expect(agenda.length, 192);
    expect(
      agenda.where((row) => row['end'] > start + 540).map((row) => row['id']),
      [193, 194, 195],
    );
    expect(value['dayCounts'][today.toString()], 194);
    expect(value['dayCounts'][(today + 1).toString()], 1);
  });

  test(
    'a full cache keeps the next events in order at the exact end minute',
    () {
      final rows = [
        event(1, today - 1, 1320, 1440 + 540),
        for (var id = 2; id <= 194; id++) event(id, today, 540 + id, 600 + id),
      ];
      final value = snapshot(rows);
      expect(ids(value, 'agenda'), List.generate(192, (i) => i + 2));
      expect(ids(value, 'agendaPrevious'), isEmpty);
      expect(value['dayCounts'][today.toString()], 194);
      expect(value['dayCounts'][(today - 1).toString()], 1);
    },
  );

  test('sorts active deadlines and exports only presentation fields', () {
    final value = snapshot([
      task(1, null),
      task(2, start + 1),
      task(3, start - 70),
      task(4, start + 10, done: true),
      task(5, start + 1480),
      {...task(6, null), 't': List.filled(200, '🗓').join()},
      task(7, start),
      task(7, start + 1),
    ]);
    expect(ids(value, 'tasks'), [3, 2, 5, 1, 6]);
    expect(value['completedTaskCount'], 1);
    expect(value['taskCount'], 5);
    expect(jsonEncode(value), isNot(contains('合成待办 4')));
    final long = (value['tasks'] as List).last as Map;
    expect((long['title'] as String).runes.length, 160);
    final text = jsonEncode(value);
    expect(text, isNot(contains('private body')));
    expect(text, isNot(contains('credential')));
    expect(value['updatedAt'], time.millisecondsSinceEpoch);
  });

  test(
    'exports separate countdown dates, strips private fields and skips ambiguous IDs',
    () {
      final value = snapshot(
        [task(2, start), task(5, null)],
        countdowns: [
          {'id': 3, 'title': '明天', 'day': today + 1, 'memo': 'private note'},
          {'id': 2, 'title': '今天', 'day': today},
          {'id': 1, 'title': '同日另一项', 'day': today},
          {'id': 4, 'title': '旧日期', 'day': today - 1},
          {'id': 8, 'title': '重复 A', 'day': today},
          {'id': 8, 'title': '重复 B', 'day': today + 1},
          {'title': '未保存迁移', 'day': today},
        ],
      );
      expect(ids(value, 'countdowns'), [4, 1, 2, 3]);
      expect(ids(value, 'tasks'), [2, 5]);
      expect(value['agenda'], isEmpty);
      expect(value['theme'], 'warm');
      expect(value['followSystem'], isFalse);
      expect(value['taskCount'], 2);
      expect(value['deadlineCount'], 1);
      expect(value['countdownCount'], 4);
      expect(jsonEncode(value), isNot(contains('private note')));
    },
  );

  test(
    'keeps the nearest dates when the snapshot has more than 64 countdowns',
    () {
      final value = snapshot(
        [],
        countdowns: [
          for (var offset = -80; offset <= 3; offset++)
            {'id': offset + 81, 'title': '合成倒数日', 'day': today + offset},
        ],
      );
      final entries =
          (value['countdowns'] as List).cast<Map<String, dynamic>>();
      expect(value['countdownCount'], 84);
      expect(entries.length, 64);
      expect(entries.first['day'], today - 60);
      expect(entries.last['day'], today + 3);
    },
  );

  test('same record id stays scoped, and removed records disappear', () {
    final a = snapshot([task(1, start)], scope: 'scope-a');
    final b = snapshot([task(1, start)], scope: 'scope-b');
    expect(a['scope'], isNot(b['scope']));
    expect(ids(a, 'tasks'), ids(b, 'tasks'));
    expect(ids(snapshot([]), 'tasks'), isEmpty);
  });
}
