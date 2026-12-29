import 'dart:convert';

import 'schedule_dates.dart';

typedef _Row = Map<String, dynamic>;

enum CalendarDuplicateClue { sameTime, savedMirrorMarker, priorWriteback }

/// Read-only diagnosis of a snapshot already displayed by the current account.
/// No Provider access, database write, sync operation or identity inference.
class CalendarDuplicateRecord {
  CalendarDuplicateRecord._({
    required this.snapshot,
    required this.timeLabel,
    required this.sources,
    required this.sourceKeys,
    required this.clues,
    required this.canOpen,
  });
  final _Row snapshot;
  final String timeLabel;
  final List<String> sources;
  final Set<String> sourceKeys;
  final Set<CalendarDuplicateClue> clues;
  bool get hasWritebackClue =>
      clues.contains(CalendarDuplicateClue.savedMirrorMarker) ||
      clues.contains(CalendarDuplicateClue.priorWriteback);
  final bool canOpen;
  String get title => snapshot['t'];
}

class CalendarDuplicateGroup {
  const CalendarDuplicateGroup({required this.records, required this.clues});
  final List<CalendarDuplicateRecord> records;
  final Set<CalendarDuplicateClue> clues;
  bool get hasWritebackClue =>
      clues.contains(CalendarDuplicateClue.savedMirrorMarker) ||
      clues.contains(CalendarDuplicateClue.priorWriteback);
  bool get differentSources =>
      records.expand((r) => r.sourceKeys).toSet().length > 1;
}

class CalendarDuplicateReport {
  const CalendarDuplicateReport(this.groups);
  final List<CalendarDuplicateGroup> groups;
  int get writebackGroups => groups.where((g) => g.hasWritebackClue).length;
  int get sameTimeGroups => groups.length - writebackGroups;
}

final _uid = RegExp(r'^[0-9a-f]{32}$');
bool _validUid(Object? v) => v is String && _uid.hasMatch(v);
bool _nonempty(Object? v) => v is String && v.trim().isNotEmpty;
final _minDay = DateTime.utc(1, 1, 1).difference(epoch).inDays;
final _maxDay = DateTime.utc(9999, 12, 31).difference(epoch).inDays;
bool _day(Object? v) => v is int && v >= _minDay && v <= _maxDay;

_Row _clone(Map r) =>
    Map<String, dynamic>.from(jsonDecode(jsonEncode(r)) as Map);

/// Distinguish civil all-day exclusive end from a timed midnight endpoint.
/// Cross-midnight timed events keep the entire original range.
({String key, String label, int order})? _time(_Row row) {
  final d = row['d'];
  if (!_day(d)) return null;
  final day = d as int;
  try {
    if (row['all_day'] == true) {
      final end = row['endDay'];
      if (!_day(end) || (end as int) <= day) return null;
      final last = end - 1;
      final startLabel = ymd(day), endLabel = ymd(last);
      return (
        key: 'all:$day:$end',
        label:
            day == last ? '$startLabel 全天' : '$startLabel 至 $endLabel 全天（含结束日）',
        order: day * 1440,
      );
    }
    final s = row['s'], e = row['e'];
    if (s is! int ||
        e is! int ||
        s < 0 ||
        s >= 1440 ||
        e <= s ||
        e > 1440 * 3660)
      return null;
    final a = day * 1440 + s, b = day * 1440 + e;
    String stamp(int minute) {
      final datePart = minuteDay(minute);
      if (!_day(datePart)) throw const FormatException('invalid day');
      final m = minute - datePart * 1440;
      return '${ymd(datePart)} ${(m ~/ 60).toString().padLeft(2, '0')}:${(m % 60).toString().padLeft(2, '0')}';
    }

    return (key: 'timed:$a:$b', label: '${stamp(a)} 至 ${stamp(b)}', order: a);
  } catch (_) {
    return null;
  }
}

String _safeLabel(String s) =>
    s.trim().runes.take(80).map(String.fromCharCode).join();

String _sourceLabel(String key, int ordinal, Map<String, String> cached) {
  final known = cached[key];
  if (known != null && known.trim().isNotEmpty) return _safeLabel(known);
  // Android's saved calendar key already contains name/account. Never display
  // the raw key, numeric Provider identifier or unrelated fields.
  try {
    final parts = jsonDecode(key);
    if (parts is List &&
        parts.length == 4 &&
        parts[1] is String &&
        parts[2] is String &&
        parts[3] is String) {
      final name = _safeLabel(parts[3]);
      final account = parts[2] == 'LOCAL' ? '本机' : _safeLabel(parts[1]);
      final readable = [
        name,
        if (account.isNotEmpty && account != name) account,
      ].where((s) => s.isNotEmpty).join(' · ');
      if (readable.isNotEmpty) return readable;
    }
  } catch (_) {}
  return '已关联手机日历 $ordinal';
}

String? _baseKey(Object? value) {
  if (value is! Map || value['title'] is! String) return null;
  final a = value['start'], b = value['end'];
  final all = value['allDay'] == true;
  if (all ? a is! String || b is! String : a is! int || b is! int) return null;
  return jsonEncode([
    value['title'],
    a,
    b,
    all,
    value['location'] ?? '',
    value['description'] ?? '',
  ]);
}

class _LinkEvidence {
  const _LinkEvidence(this.index, this.uid, this.calendar, this.mapping);
  final int index;
  final String uid, calendar;
  final Map mapping;
  String? get marker => mapping['marker'] is String ? mapping['marker'] : null;
  bool get savedRow =>
      _nonempty(mapping['id']) && mapping['sourceUid'] is String;
  // Empty provider UID is not an independent identity confirmation. It can
  // still describe an old local receipt, but never upgrades a mirror clue.
  bool get savedIdentity => savedRow && _nonempty(mapping['sourceUid']);
  bool get ownMarker => marker == 'pace://event/$uid';
  bool get priorWriteback =>
      savedRow &&
      (ownMarker ||
          mapping['exported'] == true && (marker == null || marker == '')) &&
      _baseKey(mapping['base']) != null;
  bool get plainImport =>
      savedRow &&
      marker == '' &&
      mapping['exported'] != true &&
      _baseKey(mapping['base']) != null;
  String get status {
    if (!savedRow) return '关联待核实';
    if (ownMarker) return savedIdentity ? '有写回记录' : '写回关联待核实';
    if (marker != null && marker != '') return '写回关联待核实';
    if (mapping['exported'] == true) return '曾写回，关联待核实';
    return '曾关联';
  }
}

/// Group local events by exact title + civil time, and separately by durable
/// saved mirror receipts. Content equality is always a neutral comparison,
/// never permission to merge or delete. No stable identity is inferred from
/// names, times, provider row IDs alone or unverified markers.
CalendarDuplicateReport diagnoseLocalCalendarDuplicates(
  Iterable<_Row> data,
  Map<String, dynamic> mappings, {
  Map<String, String> cachedCalendarLabels = const {},
}) {
  final uidCount = <String, int>{}, idCount = <int, int>{};
  final rows = <_Row>[];
  final times = <({String key, String label, int order})>[];
  for (final raw in data) {
    final u = raw['device_uid'], id = raw['id'];
    if (_validUid(u))
      uidCount.update(u as String, (n) => n + 1, ifAbsent: () => 1);
    if (id is int) idCount.update(id, (n) => n + 1, ifAbsent: () => 1);
    if (raw['task'] == true ||
        raw['t'] is! String ||
        (raw['all_day'] != null && raw['all_day'] is! bool) ||
        (raw['t'] as String).trim().isEmpty ||
        id is! int ||
        id <= 0)
      continue;
    final t = _time(raw);
    if (t == null) continue;
    rows.add(raw);
    times.add(t);
  }
  final parents = List.generate(rows.length, (i) => i);
  int root(int i) {
    while (parents[i] != i) {
      parents[i] = parents[parents[i]];
      i = parents[i];
    }
    return i;
  }

  void union(int a, int b) {
    parents[root(b)] = root(a);
  }

  final clues = List.generate(rows.length, (_) => <CalendarDuplicateClue>{});
  void connect(Iterable<int> indices, CalendarDuplicateClue clue) {
    final unique = indices.toSet().toList();
    if (unique.length < 2) return;
    for (final i in unique) {
      union(unique.first, i);
      clues[i].add(clue);
    }
  }

  final byTime = <String, List<int>>{}, byUid = <String, int>{};
  for (var i = 0; i < rows.length; i++) {
    final row = rows[i];
    byTime
        .putIfAbsent(
          jsonEncode([(row['t'] as String).trim(), times[i].key]),
          () => [],
        )
        .add(i);
    final uid = row['device_uid'];
    if (_validUid(uid) && uidCount[uid] == 1) byUid[uid] = i;
  }
  for (final indices in byTime.values)
    connect(indices, CalendarDuplicateClue.sameTime);

  final perRow = List.generate(rows.length, (_) => <_LinkEvidence>[]);
  final mirrorBuckets = <String, List<_LinkEvidence>>{},
      contentBuckets = <String, List<_LinkEvidence>>{};
  final keys = mappings.keys.toList()..sort();
  for (final calendar in keys) {
    final perCalendar = mappings[calendar];
    if (perCalendar is! Map) continue;
    for (final entry in perCalendar.entries) {
      final i = byUid[entry.key];
      if (i == null || entry.value is! Map) continue;
      final e = _LinkEvidence(
        i,
        entry.key as String,
        calendar,
        entry.value as Map,
      );
      perRow[i].add(e);
      final marker = e.marker;
      // At least the original's exact marker and same saved Provider row
      // identity must both exist. A foreign marker alone never joins groups.
      if (e.savedIdentity &&
          marker != null &&
          marker.startsWith('pace://event/') &&
          _validUid(marker.substring('pace://event/'.length))) {
        mirrorBuckets
            .putIfAbsent(
              jsonEncode([
                calendar,
                e.mapping['id'],
                e.mapping['sourceUid'],
                marker,
              ]),
              () => [],
            )
            .add(e);
      }
      final base = _baseKey(e.mapping['base']);
      if (base != null && (e.priorWriteback || e.plainImport)) {
        contentBuckets
            .putIfAbsent(jsonEncode([calendar, base]), () => [])
            .add(e);
      }
    }
  }
  for (final links in mirrorBuckets.values) {
    if (links.any((l) => l.ownMarker) &&
        links.map((l) => l.index).toSet().length > 1) {
      connect(
        links.map((l) => l.index),
        CalendarDuplicateClue.savedMirrorMarker,
      );
    }
  }
  for (final links in contentBuckets.values) {
    if (links.any((l) => l.priorWriteback) && links.any((l) => l.plainImport)) {
      connect(links.map((l) => l.index), CalendarDuplicateClue.priorWriteback);
    }
  }
  final groups = <int, List<int>>{};
  for (var i = 0; i < rows.length; i++) {
    groups.putIfAbsent(root(i), () => []).add(i);
  }
  final result = <({CalendarDuplicateGroup group, int order})>[];
  final labels = {
    for (var i = 0; i < keys.length; i++)
      keys[i]: _sourceLabel(keys[i], i + 1, cachedCalendarLabels),
  };
  for (final indices in groups.values.where((l) => l.length > 1)) {
    indices.sort((a, b) => times[a].order.compareTo(times[b].order));
    final members = <CalendarDuplicateRecord>[];
    for (final i in indices) {
      final row = rows[i], links = perRow[i];
      final uid = row['device_uid'];
      final sourceLabels = [
        for (final link in links) '${labels[link.calendar]} · ${link.status}',
        if (links.isEmpty && _validUid(uid) && uidCount[uid] != 1)
          '本机关联有歧义，尚未核实',
        if (links.isEmpty && (!_validUid(uid) || uidCount[uid] == 1))
          '这台设备没有保存手机日历关联',
      ];
      members.add(
        CalendarDuplicateRecord._(
          snapshot: _clone(row),
          timeLabel: times[i].label,
          sources: List.unmodifiable(sourceLabels),
          sourceKeys: Set.unmodifiable(links.map((l) => l.calendar)),
          clues: Set.unmodifiable(clues[i]),
          canOpen: idCount[row['id']] == 1,
        ),
      );
    }
    result.add((
      group: CalendarDuplicateGroup(
        records: List.unmodifiable(members),
        clues: Set.unmodifiable(indices.expand((i) => clues[i])),
      ),
      order: times[indices.first].order,
    ));
  }
  result.sort((a, b) {
    final c = (b.group.hasWritebackClue ? 1 : 0).compareTo(
      a.group.hasWritebackClue ? 1 : 0,
    );
    return c != 0 ? c : a.order.compareTo(b.order);
  });
  return CalendarDuplicateReport(List.unmodifiable(result.map((r) => r.group)));
}
