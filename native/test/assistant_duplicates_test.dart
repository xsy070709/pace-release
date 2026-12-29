import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';

Obj request(String type, {int hour = 1, bool offset = false, Obj? before}) {
  String time(int h) =>
      offset
          ? '2027-03-01T${(h + 8).toString().padLeft(2, '0')}:00:00+08:00'
          : '2027-03-01T${h.toString().padLeft(2, '0')}:00:00Z';
  return {
    'kind': before == null ? 'add' : 'move',
    if (before != null) 'before': before,
    'after': {
      ...?before,
      'uid': before?['uid'] ?? 'new',
      'title': '检查图纸',
      'type': type,
      'start': time(hour),
      'end': time(type == 'event' ? hour + 1 : hour),
      'reminder_minutes': 15,
    },
  };
}

Future<PaceState> launch(WidgetTester t, String type) async {
  await t.pumpWidget(PaceApp(initial: emptyCalendar()));
  final state = t.state<PaceState>(find.byType(PaceHome));
  state.applyPreview([request(type)]);
  expect(state.exportItems(), hasLength(1));
  return state;
}

void unchanged(PaceState state, List<Obj> rows) {
  final before = jsonEncode(state.workspace);
  expect(() => state.applyPreview(rows), throwsFormatException);
  expect(jsonEncode(state.workspace), before);
}

void main() {
  for (final type in ['task', 'event']) {
    testWidgets('$type 同一时刻换时区写法重试不新增', (t) async {
      final state = await launch(t, type);
      unchanged(state, [request(type, offset: true)]);
      unchanged(state, [
        request(type, hour: 4),
        request(type, hour: 4, offset: true),
      ]);
      state.applyPreview([request(type, hour: 4)]);
      expect(state.exportItems(), hasLength(2));
    });

    testWidgets('$type 新增与改期目标重复时两种顺序都拒绝，不留下半批', (t) async {
      final seed = await launch(t, type);
      final original = jsonEncode(seed.workspace);
      final dir = Directory.systemTemp.createTempSync('pace-duplicate-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final file = File('${dir.path}/calendar.json')
        ..writeAsStringSync(original);
      await t.pumpWidget(const SizedBox());
      await t.pumpWidget(PaceApp(initial: jsonDecode(original), store: file));
      final state = t.state<PaceState>(find.byType(PaceHome));
      final queue = state.saving;
      final item = state.exportItems().single;
      final move = request(type, hour: 4, before: item);
      final duplicate = request(type, hour: 4);
      final independent = request(type, hour: 6);
      unchanged(state, [independent, duplicate, move]);
      unchanged(state, [move, independent, duplicate]);
      unchanged(state, [request(type, hour: 4, offset: true), move]);
      expect(state.saving, same(queue));
      expect(file.readAsStringSync(), original);
      expect(dir.listSync(), hasLength(1));
      // A partial selection can still move the original and add another slot.
      await t.pumpWidget(const SizedBox());
      await t.pumpWidget(PaceApp(initial: jsonDecode(original)));
      final retry = t.state<PaceState>(find.byType(PaceHome));
      retry.applyPreview([move, independent]);
      final saved = retry.exportItems();
      expect(saved, hasLength(2));
      expect(saved.first['uid'], item['uid']);
      expect(saved.first['start'], '2027-03-01T04:00:00Z');
      expect(saved.last['start'], '2027-03-01T06:00:00Z');
    });
  }
}
