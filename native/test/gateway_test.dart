import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';

class _LoopbackHttp extends HttpOverrides {}

void main() {
  test('旧版两个入口都只恢复个人日历并保留原文件', () async {
    final dir = await Directory.systemTemp.createTemp('pace-migration');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/pace-v1.json');
    expect((await readCalendar(file))['data'], isEmpty);
    final personal = {...emptyCalendar(), 'sample': false, 'seq': 9};
    final demo = {...emptyCalendar(), 'sample': true, 'seq': 36};
    final original = jsonEncode({...demo, 'alternate': personal});
    await file.writeAsString(original);
    expect((await readCalendar(file))['seq'], 9);
    await file.writeAsString(jsonEncode({...personal, 'alternate': demo}));
    expect((await readCalendar(file))['seq'], 9);
    await file.writeAsString(jsonEncode(demo));
    expect((await readCalendar(file))['seq'], 0);
    expect(await File('${file.path}.legacy').readAsString(), original);
  });
  testWidgets('直接进入个人日历，任务改期不影响截止，冲突时不部分写入', (tester) async {
    final time = DateTime(2028, 2, 29, 23, 55);
    await tester.pumpWidget(
      PaceApp(initial: emptyCalendar(), time: () => time),
    );
    await tester.pumpAndSettle();
    final s = tester.state<PaceState>(find.byType(PaceHome));
    expect(ymd(s.today), '2028-02-29');
    expect(s.now, 1435);
    for (final icon in [
      Icons.wifi,
      Icons.battery_full,
      Icons.signal_cellular_alt,
    ]) {
      expect(find.byIcon(icon), findsNothing);
    }
    await tester.tap(find.text('助手'));
    await tester.pumpAndSettle();
    expect(find.textContaining('切换到'), findsNothing);
    expect(find.text('电脑端配对码'), findsNothing);
    expect(find.text('连接电脑助手'), findsNothing);
    expect(find.byTooltip('模型设置'), findsOneWidget);
    expect(s.data, isEmpty);
    final entry = {
      ...s.fresh(task: true),
      't': '会议',
      'id': ++s.seq,
      's': 600,
      'e': 660,
    };
    s.data.add(entry);
    final due = entry['due'];
    final events = s.exportItems();
    expect(events.map((x) => x['type']), ['event', 'task']);
    final after = {
      ...events.first,
      'start': '2027-02-03T05:00:00Z',
      'end': '2027-02-03T06:00:00Z',
    };
    s.applyPreview([
      {'kind': 'move', 'after': after},
    ]);
    expect(s.data.first['s'], 780);
    expect(s.data.first['due'], due);
    expect(s.data.first['d'], dayOf('2027-02-03'));
    final old = jsonEncode(s.data);
    expect(
      () => s.applyPreview([
        {'kind': 'add', 'after': after},
        {'kind': 'add', 'after': after},
      ]),
      throwsFormatException,
    );
    expect(jsonEncode(s.data), old);
    await tester.pumpWidget(const SizedBox());
  });

  test(
    'Flutter 客户端连接独立日历，验证预览、提交、读回和本机记忆',
    () => HttpOverrides.runWithHttpOverrides(() async {
      const gateway = r"""
import threading, tempfile, sys
from pathlib import Path
from pace.mobile import make_server
from pace.sync import host
from pace.memory_store import MemoryStore
from unittest.mock import patch
with tempfile.TemporaryDirectory() as folder, host(folder,0) as (calendar,_), patch('pace.assistant.call',side_effect=AssertionError('unexpected model call')):
    server=make_server(calendar,'127.0.0.1',0,'local-test',assistant=True,memory=MemoryStore(Path(folder)/'test.sqlite3'))
    threading.Thread(target=server.serve_forever,daemon=True).start()
    print(server.server_port,flush=True)
    sys.stdin.readline()
    server.shutdown()
    server.server_close()
""";
      final p = await Process.start(
        Platform.environment['PACE_PYTHON'] ?? '.venv/Scripts/python.exe',
        ['-c', gateway],
        workingDirectory: '..',
      );
      final err = p.stderr.transform(utf8.decoder).join();
      try {
        final port = int.parse(
          await p.stdout
              .transform(utf8.decoder)
              .transform(const LineSplitter())
              .first
              .timeout(const Duration(seconds: 20)),
        );
        final api = PaceGateway('local-test', port: port);
        final before = await api.request('list_items', {});
        expect(before['events'], isEmpty);
        expect(before['calendar_id'], matches(RegExp(r'^[0-9a-f]{32}$')));
        final plan = await api.request('preview_changes', {
          'revision': before['revision'],
          'changes': [
            {
              'action': 'add',
              'title': '联调',
              'type': 'event',
              'start': '2027-01-01T01:00:00Z',
              'end': '2027-01-01T02:00:00Z',
              'source': '本机测试',
            },
          ],
        });
        expect((await api.request('list_items', {}))['events'], isEmpty);
        final result = await api.request('commit_changes', {
          'revision': plan['revision'],
          'ticket': plan['ticket'],
          'ids': plan['editable'],
        });
        expect(result['results'].first['status'], 'applied');
        expect(
          (await api.request('list_items', {}))['events'].first['title'],
          '联调',
        );
        for (final text in ['记住 会议偏好=下午', '新对话 课程', '查看记忆']) {
          final r = await api.request('assistant_preview', {
            'text': text,
            'group': '',
            'events': [],
            'previous': null,
            'range': null,
          });
          if (text == '查看记忆') expect(r['notes'], contains('下午'));
        }
        final state = await api.request('assistant_state', {});
        expect(state['current'], '课程');
        expect(state['memories'], [
          {'key': '会议偏好', 'value': '下午'},
        ]);
        expect(state['messages'], isEmpty);

        // Reuse the real HTTP / CalDAV host. A scheduled task has two
        // independent publications, both stable across edits and retries.
        final links = <String, String>{};
        for (final task in [false, true]) {
          final key = task ? 't4' : 'e4';
          for (final step in ['add', 'move', 'same']) {
            final day = step == 'add' ? '02' : '03';
            final start = '2027-01-${day}T04:00:00Z';
            final change = {
              'title': '布置展台',
              'type': task ? 'task' : 'event',
              'start': start,
              'end': task ? start : '2027-01-${day}T05:00:00Z',
              'reminder_minutes': step == 'add' ? 30 : null,
              if (task) 'completed': step != 'add',
            };
            final draft = SharedDraft(
              {...change, 'uid': key, 'all_day': false},
              links[key],
              linkCalendar: before['calendar_id'],
            );
            final prior = await api.request('list_items', {});
            expect(draft.resolve(prior), isTrue);
            final p = await draft.preview(api, prior['revision'], change);
            expect(p['rows'].single['kind'], step);
            expect(await api.request('list_items', {}), prior);
            if (step == 'same') {
              expect(p['editable'], isEmpty);
              final legacy = SharedDraft(draft.item, null);
              expect(legacy.resolve(prior), isFalse);
              expect(legacy.resolve(prior, selected: links[key]), isTrue);
              await legacy.preview(api, prior['revision'], change);
              expect(await legacy.confirm(api, linkOnly: true), links[key]);
              expect(await api.request('list_items', {}), prior);
              continue;
            }
            final stale = SharedDraft(
              draft.item,
              links[key],
              linkCalendar: before['calendar_id'],
            );
            expect(stale.resolve(prior), isTrue);
            await stale.preview(api, prior['revision'], change);
            final uid = await draft.confirm(api);
            await expectLater(stale.confirm(api), throwsFormatException);
            if (step == 'move') expect(uid, links[key]);
            links[key] = uid;
            await expectLater(draft.confirm(api), throwsFormatException);
          }
        }
        expect(links.values.toSet(), hasLength(2));
        // Raw HTTP round trips distinguish omitted, off, on-time and early reminders.
        for (final kind in ['task', 'event']) {
          for (final reminder in const <Obj>[
            {},
            {'reminder_minutes': null},
            {'reminder_minutes': 0},
            {'reminder_minutes': 30},
          ]) {
            final change = {
              'title':
                  '提醒核对-$kind-${reminder.values.join()}-${reminder.length}',
              'type': kind,
              'start': '2027-01-08T01:00:00Z',
              'end':
                  kind == 'task'
                      ? '2027-01-08T01:00:00Z'
                      : '2027-01-08T02:00:00Z',
              if (kind == 'task') 'completed': false,
              ...reminder,
            };
            final draft = SharedDraft({
              ...change,
              'uid': 'local',
              'all_day': false,
            }, null);
            final snapshot = await api.request('list_items', {});
            expect(snapshot['calendar_id'], before['calendar_id']);
            expect(draft.resolve(snapshot), isTrue);
            await draft.preview(api, snapshot['revision'], change);
            final uid = await draft.confirm(api);
            final saved = List<Obj>.from(
              (await api.request('list_items', {}))['events'],
            ).singleWhere((e) => e['uid'] == uid);
            expect(saved.containsKey('reminder_minutes'), reminder.isNotEmpty);
            expect(saved['reminder_minutes'], reminder['reminder_minutes']);
          }
        }
        final latest = await api.request('list_items', {});
        expect(latest['events'], hasLength(11));
        expect(
          latest['events'].singleWhere(
            (e) => e['uid'] == links['t4'],
          )['completed'],
          isTrue,
        );
        expect(
          latest['events'].singleWhere((e) => e['uid'] == links['e4'])['end'],
          '2027-01-03T05:00:00Z',
        );
      } finally {
        await p.stdin.close();
        if (await p.exitCode != 0) fail(await err);
      }
    }, _LoopbackHttp()),
    skip: Platform.environment['PACE_INTEGRATION'] != '1',
  );
}
