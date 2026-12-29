import 'dart:convert';
import 'dart:io';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';

void main() {
  testWidgets('助手全天和跨午夜候选确认后重开，时刻与日期分开保存', (t) async {
    final dir = Directory.systemTemp.createTempSync('pace-dates-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/calendar.json');
    late PaceState app;
    Future<void> open(Obj initial) async {
      await t.pumpWidget(
        PaceApp(
          initial: initial,
          store: file,
          time: () => DateTime(2026, 12, 31, 10),
        ),
      );
      await t.pumpAndSettle();
      app = t.state<PaceState>(find.byType(PaceHome));
    }

    Future<void> commitAndReopen(List<Obj> rows) async {
      var done = false;
      final written = app.applyPreview(rows).then((_) => done = true);
      for (int n = 0; !done && n < 200; n++) {
        await t.pump(const Duration(milliseconds: 10));
        await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
      }
      expect(done, isTrue);
      await written;
      final saved = jsonDecode(file.readAsStringSync());
      expect(saved, app.workspace);
      await t.pumpWidget(const SizedBox());
      final fresh = await t.runAsync(() => readCalendar(file));
      await open(fresh!);
      expect(app.data, saved['data']);
    }

    await open(emptyCalendar());
    final day = <String, dynamic>{
      'uid': 'synthetic-day',
      'type': 'event',
      'title': '跨年假期',
      'all_day': true,
      'start': '2026-12-31',
      'end': '2027-01-03',
      'loc': '北楼',
      'remark': '合成',
      'priority': 3,
      'reminder_minutes': null,
    };
    final night = <String, dynamic>{
      ...day,
      'uid': 'synthetic-night',
      'title': '夜间值班',
      'all_day': false,
      'start': '2026-12-31T15:30:00Z',
      'end': '2026-12-31T16:30:00Z',
      'reminder_minutes': 15,
    };
    expect(describeItem(day), contains('2026-12-31 至 2027-01-02 全天'));
    expect(file.existsSync(), isFalse);
    await commitAndReopen([
      for (final x in [day, night]) {'kind': 'add', 'after': x},
    ]);
    final old = app.exportItems().first;
    expect(old, {...day, 'uid': old['uid']});
    expect(app.exportItems().last, {
      ...night,
      'uid': app.exportItems().last['uid'],
    });
    expect(app.data.first.containsKey('s'), isFalse);
    expect(app.data.first.containsKey('e'), isFalse);
    expect(app.data.last['s'], 1410);
    expect(app.data.last['e'], 1470);
    expect(occursOn(app.data.first, dayOf('2027-01-03')), isFalse);

    final moved = {
      ...old,
      'loc': '南楼',
      'start': '2027-01-01',
      'end': '2027-01-04',
    };
    final row = {'kind': 'move', 'before': old, 'after': moved};
    await commitAndReopen([row]);
    expect(app.exportItems().first, moved);
    expect(app.data, hasLength(2));
    final before = file.readAsStringSync();
    expect(() => app.applyPreview([row]), throwsFormatException);
    final invalid = <String, dynamic>{
      ...day,
      'title': '非法',
      'end': day['start'],
    };
    expect(
      () => app.applyPreview([
        {'kind': 'add', 'after': invalid},
      ]),
      throwsFormatException,
    );
    expect(file.readAsStringSync(), before);
    expect(jsonEncode(app.workspace), before);
    await t.pumpWidget(const SizedBox());
  });
}
