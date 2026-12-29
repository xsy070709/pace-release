import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';

const local = <String, dynamic>{
  'uid': 'e1',
  'type': 'event',
  'title': '核对图纸',
  'start': '2027-01-02T01:00:00Z',
  'end': '2027-01-02T02:00:00Z',
  'reminder_minutes': 15,
  'all_day': false,
};

Obj remote(String uid, [int hour = 3]) => {
  ...local,
  'uid': uid,
  'start': '2027-01-02T0$hour:00:00Z',
  'end': '2027-01-02T0${hour + 1}:00:00Z',
}..remove('type');

const scopeA = 'a123456789abcdef0123456789abcdef';
const scopeB = 'b123456789abcdef0123456789abcdef';
Obj state(List<Obj> events) => {
  'events': events,
  'revision': 'a',
  'calendar_id': scopeA,
};

class _Gateway extends PaceGateway {
  _Gateway() : super('test');
  final calls = <String>[];
  Obj? receipt;
  Obj? saved;
  Obj? proposal;
  Obj? readback;
  Obj? preflight;
  Completer<Obj>? hold;
  @override
  Future<Obj> request(String op, Obj body) async {
    calls.add(op);
    if (op == 'list_items') {
      if (hold != null) return hold!.future;
      if (!calls.contains('commit_changes')) {
        return preflight ?? state([if (saved != null) saved!]);
      }
      return readback ?? state([if (saved != null) saved!]);
    }
    if (op == 'preview_changes') {
      final Obj change = body['changes'].single;
      for (final k in ['loc', 'remark', 'priority', 'all_day']) {
        expect(change.containsKey(k), isFalse);
      }
      proposal =
          {...change, 'uid': change['uid'] ?? 'first', 'all_day': false}
            ..remove('action')
            ..remove('source');
      return {
        'revision': 'a',
        'ticket': 'temporary-test',
        'conflicts': [],
        'rows': [
          {
            'id': 0,
            'kind': change['action'],
            'before': saved,
            'after': proposal,
          },
        ],
        'editable': [0],
      };
    }
    expect(op, 'commit_changes');
    expect(body, {
      'ticket': 'temporary-test',
      'revision': 'a',
      'ids': [0],
    });
    saved = proposal;
    return receipt ??
        {
          'results': [
            {'id': 0, 'status': 'applied', 'uid': 'first'},
          ],
        };
  }
}

Future<SharedDraft> prepare(_Gateway api, [Obj item = local]) async {
  final d = SharedDraft(item, null);
  expect(d.resolve(state([])), isTrue);
  await d.preview(
    api,
    'a',
    Obj.from(item)..removeWhere(
      (k, _) => ['uid', 'loc', 'remark', 'priority', 'all_day'].contains(k),
    ),
  );
  return d;
}

void main() {
  test('缺省、关闭、准时与提前提醒逐对读回，只有字段和值都相同时成功', () async {
    const options = <Obj>[
      {},
      {'reminder_minutes': null},
      {'reminder_minutes': 0},
      {'reminder_minutes': 15},
    ];
    for (final type in ['event', 'task']) {
      for (final sent in options) {
        for (final returned in options) {
          final raw = Obj.from(local)..remove('reminder_minutes');
          final item = {
            ...raw,
            'type': type,
            if (type == 'task') ...{'end': raw['start'], 'completed': false},
          };
          final read = {...item, 'uid': 'first', ...returned};
          final api = _Gateway()..readback = state([read]);
          final draft = await prepare(api, {...item, ...sent});
          if (identical(sent, returned)) {
            expect(await draft.confirm(api), 'first');
          } else {
            await expectLater(draft.confirm(api), throwsFormatException);
          }
        }
      }
    }
  });

  test('旧关联没有日历身份，同一 UID 不能选中另一条记录', () {
    final other = {...remote('same-uid'), 'title': '另一个日历中的记录'};
    final d = SharedDraft(local, 'same-uid');
    expect(d.resolve(state([other])), isFalse);
    expect(d.target, isNull);
    expect(d.needsChoice, isTrue);
    expect(d.candidates, isEmpty);
  });
  test('旧记录同名必须选原件，选择过期、原件丢失和另存均不静默写入', () {
    final a = remote('a'), b = remote('b', 5);
    final list = state([a, b]);
    final draft = SharedDraft(local, null);
    expect(draft.resolve(list), isFalse);
    expect(draft.candidates, [a, b]);
    expect(
      () => draft.resolve({...list, 'revision': 'b'}, selected: 'a'),
      throwsFormatException,
    );
    expect(draft.resolve(list, selected: 'b'), isTrue);
    expect(draft.target, b);
    final missing = SharedDraft(local, 'absent');
    expect(missing.resolve(state([])), isFalse);
    expect(missing.resolve(state([]), separate: true), isTrue);
    expect(missing.target, isNull);
    final same = SharedDraft(local, null);
    expect(same.resolve(state([remote('a', 1)])), isFalse);
    expect(same.canAdd, isFalse);
    expect(
      () => same.resolve(state([remote('a', 1)]), separate: true),
      throwsFormatException,
    );
  });

  test('标识重复、类型改变、全天或更新后撞名同时段均拒绝', () {
    final a = remote('a');
    for (final events in <List<Obj>>[
      [a, a],
      [
        {...a, 'type': 'task'},
      ],
      [
        {...a, 'all_day': true},
      ],
      [a, remote('b', 1)],
    ]) {
      expect(
        () => SharedDraft(
          local,
          'a',
          linkCalendar: scopeA,
        ).resolve(state(events)),
        throwsFormatException,
      );
    }
  });

  test('空回执、未知状态、错误标识或读回字段不符不能报告成功或重复提交', () async {
    for (final results in [
      [],
      [
        {'id': 0, 'uid': 'first', 'status': 'unknown'},
      ],
      [
        {'id': 0, 'uid': 'other', 'status': 'applied'},
      ],
      [
        {'id': 1, 'uid': 'first', 'status': 'applied'},
      ],
    ]) {
      final api = _Gateway()..receipt = {'results': results};
      final d = await prepare(api);
      await expectLater(d.confirm(api), throwsFormatException);
      await expectLater(d.confirm(api), throwsFormatException);
      expect(api.calls, ['preview_changes', 'list_items', 'commit_changes']);
    }
    final a = remote('first', 1);
    for (final rows in <List<Obj>>[
      [],
      [a, a],
      [remote('other', 1)],
      [remote('first')],
      [
        {...a, 'title': '另一条'},
      ],
      [
        {...a, 'reminder_minutes': null},
      ],
      [
        {...a, 'type': 'task'},
      ],
      [
        {...a, 'completed': true},
      ],
    ]) {
      final api = _Gateway()..readback = state(rows);
      final d = await prepare(api);
      await expectLater(d.confirm(api), throwsFormatException);
      expect(api.calls, [
        'preview_changes',
        'list_items',
        'commit_changes',
        'list_items',
      ]);
    }
  });

  testWidgets('共享日历已预览后切换相同日程的账号，不用旧配对码写入或关联', (t) async {
    final api = _Gateway();
    await t.pumpWidget(PaceApp(initial: emptyCalendar()));
    await t.pumpAndSettle();
    final app = t.state<PaceState>(find.byType(PaceHome));
    app.data.add({
      ...app.fresh(),
      'id': ++app.seq,
      't': '核对图纸',
      'd': dayOf('2027-01-02'),
      's': 540,
      'e': 600,
    });
    Future<void> tap(Finder f) async {
      await t.ensureVisible(f);
      await t.tap(f);
      await t.pumpAndSettle();
    }

    Future<void> open() async {
      app.sharedCalendar(gateway: (_) => api);
      await t.pumpAndSettle();
      await t.enterText(find.byType(TextFormField), 'test-only-pairing');
      await tap(find.byType(DropdownButton<Obj>));
      await tap(find.textContaining('核对图纸').last);
      await tap(find.text('预览分享到共享日历'));
      expect(find.text('确认写入共享日历'), findsNothing);
      await tap(find.byType(Checkbox));
    }

    await open();
    app.publishWorkspaceForTest({
      ...app.workspace,
      'cloud': {'origin': 'https://one.example', 'username': 'bob'},
    }, switchProfile: true);
    await t.pumpAndSettle();
    final confirm = find.text('确认写入共享日历');
    if (confirm.evaluate().isNotEmpty) await tap(confirm);
    expect(api.calls, ['list_items', 'preview_changes']);
    expect(api.saved, isNull);
    expect(app.sharedLinks, isEmpty);
    expect(confirm, findsNothing);
    await t.pumpWidget(const SizedBox());
  });

  Future<void> checkPublication(
    WidgetTester t, {
    required bool existing,
  }) async {
    final dir = await t.runAsync(
      () => Directory.systemTemp.createTemp('pace-share'),
    );
    addTearDown(() => dir!.delete(recursive: true));
    final file = File('${dir!.path}/pace.json');
    final api = _Gateway();
    await t.pumpWidget(PaceApp(initial: emptyCalendar(), store: file));
    await t.pumpAndSettle();
    final app = t.state<PaceState>(find.byType(PaceHome));
    app.data.add({
      ...app.fresh(),
      'id': ++app.seq,
      't': '核对图纸',
      'd': dayOf('2027-01-02'),
      's': 540,
      'e': 600,
    });
    Future<void> tap(Finder f) async {
      await t.ensureVisible(f);
      await t.tap(f);
      await t.pumpAndSettle();
    }

    Future<void> open() async {
      app.sharedCalendar(gateway: (_) => api);
      await t.pumpAndSettle();
      await t.enterText(find.byType(TextFormField), 'test-only-pairing');
      await tap(find.byType(DropdownButton<Obj>));
      await tap(find.textContaining('核对图纸').last);
      await tap(find.text('预览分享到共享日历'));
      expect(find.text('确认写入共享日历'), findsNothing);
      await tap(find.byType(Checkbox));
    }

    await open();
    await tap(find.byIcon(Icons.close).last);
    expect(api.saved, isNull);
    expect(app.sharedLinks, isEmpty);
    // A pre-existing file does not imply that the new link has been saved.
    final before = jsonEncode(app.workspace);
    if (existing) file.writeAsStringSync(before);
    final gate = Completer<void>();
    app.saving = gate.future;
    await open();
    await tap(find.text('确认写入共享日历'));
    final success = find.text('共享日历已写入并读回');
    expect(success, findsNothing);
    expect(api.calls.reversed.take(2), ['list_items', 'commit_changes']);
    expect(app.saving, isNot(same(gate.future)));
    expect(file.existsSync(), existing);
    if (existing) expect(file.readAsStringSync(), before);
    var saved = false;
    app.saving.then((_) => saved = true);
    gate.complete();
    for (var n = 0; n < 100 && !saved; n++) {
      await t.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await t.pump();
    }
    expect(saved, isTrue, reason: '本机关联仍在等待写入');
    await t.pumpAndSettle();
    expect(success, findsOneWidget);
    expect(api.calls.where((c) => c == 'commit_changes'), hasLength(1));
    final restored = await t.runAsync(() => readCalendar(file));
    expect(jsonEncode(restored), isNot(contains('test-only-pairing')));
    expect(jsonEncode(restored), isNot(contains('temporary-test')));
    expect(app.syncWorkspace.containsKey('sharedLinks'), isFalse);
    await t.pumpWidget(const SizedBox());
    await t.pumpWidget(PaceApp(initial: restored!));
    await t.pumpAndSettle();
    final reopened = t.state<PaceState>(find.byType(PaceHome));
    expect(reopened.sharedLinks, {'e1': (uid: 'first', calendarId: scopeA)});
    final d = SharedDraft.fromLink(
      reopened.exportItems().first,
      reopened.sharedLinks['e1'],
    );
    expect(d.resolve(state([api.saved!])), isTrue);
    expect(d.target!['uid'], 'first');
    expect(
      d.resolve({
        ...state([api.saved!]),
        'calendar_id': scopeB,
      }),
      isFalse,
    );
    expect(d.target, isNull);
    reopened.data.first['s'] = 610;
    expect(() => reopened.checkLocalShare(d), throwsFormatException);
    await t.pumpWidget(const SizedBox());
  }

  testWidgets(
    '新文件：取消不写，确认后额外读回，重开保留关联，旧预览不能覆盖本机变化',
    (t) => checkPublication(t, existing: false),
  );
  testWidgets(
    '已有文件：本机关联写完才报成功，重开后仍是同一条',
    (t) => checkPublication(t, existing: true),
  );

  test('同 UID 跨日历或服务身份未知须重选，选择过程中更换日历即失效', () {
    final a = remote('a');
    final other = {...a, 'title': '另一条'};
    for (final scope in [scopeB, null, '', 'not-an-id']) {
      final draft = SharedDraft(local, 'a', linkCalendar: scopeA);
      final changed = {
        ...state([other]),
        'calendar_id': scope,
      };
      expect(draft.resolve(changed), isFalse);
      expect(draft.target, isNull);
      expect(
        () => draft.resolve(changed, selected: 'a'),
        throwsFormatException,
      );
      final sameName = {
        ...state([a]),
        'calendar_id': scope,
      };
      expect(draft.resolve(sameName), isFalse);
      expect(
        () => draft.resolve(state([a]), selected: 'a'),
        throwsFormatException,
      );
      expect(draft.resolve(sameName, selected: 'a'), isTrue);
      expect(draft.target, a);
    }
  });

  test('即使版本号相同，提交前换日历不得写入，提交后换日历不得报成功', () async {
    for (final id in [scopeB, null, 'untrusted']) {
      final api = _Gateway()..preflight = {...state([]), 'calendar_id': id};
      final draft = await prepare(api);
      await expectLater(draft.confirm(api), throwsFormatException);
      expect(api.calls, ['preview_changes', 'list_items']);
      expect(api.saved, isNull);
      final after =
          _Gateway()
            ..readback = {
              ...state([remote('first', 1)]),
              'calendar_id': id,
            };
      final issued = await prepare(after);
      await expectLater(issued.confirm(after), throwsFormatException);
      expect(after.calls, [
        'preview_changes',
        'list_items',
        'commit_changes',
        'list_items',
      ]);
    }
  });

  test('原件在预览后被替换，即使 UID 和版本号相同也不覆盖', () async {
    final api = _Gateway()..saved = remote('first');
    final draft = SharedDraft(local, 'first', linkCalendar: scopeA);
    expect(draft.resolve(state([api.saved!])), isTrue);
    await draft.preview(
      api,
      'a',
      Obj.from(local)
        ..remove('uid')
        ..remove('all_day'),
    );
    api.saved = {...api.saved!, 'title': '另一份日历'};
    await expectLater(draft.confirm(api), throwsFormatException);
    expect(api.calls, ['preview_changes', 'list_items']);
  });

  testWidgets('等待最终核对时本机变动，不能提交', (t) async {
    await t.pumpWidget(PaceApp(initial: emptyCalendar()));
    final app = t.state<PaceState>(find.byType(PaceHome));
    app.data.add({...app.fresh(), 'id': ++app.seq, 't': '合成事项'});
    final api = _Gateway()..hold = Completer<Obj>();
    final draft = await prepare(api, app.exportItems().single);
    final pending = expectLater(
      app.confirmShare(api, draft),
      throwsFormatException,
    );
    app.data.first['t'] = '本机已修改';
    api.hold!.complete(state([]));
    await pending;
    expect(api.calls, ['preview_changes', 'list_items']);
    expect(app.sharedLinks, isEmpty);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('旧工作区中的裸 UID 只提供提示，不自动修改原件', (t) async {
    final root = emptyCalendar()..['sharedLinks'] = {'e1': 'a'};
    await t.pumpWidget(PaceApp(initial: root));
    final app = t.state<PaceState>(find.byType(PaceHome));
    final draft = SharedDraft.fromLink(local, app.sharedLinks['e1']);
    expect(draft.link, 'a');
    expect(draft.linkCalendar, isNull);
    expect(draft.resolve(state([remote('a')])), isFalse);
    expect(draft.target, isNull);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('读取过程中关闭弹层不会在销毁后刷新', (t) async {
    final api = _Gateway()..hold = Completer<Obj>();
    await t.pumpWidget(PaceApp(initial: emptyCalendar()));
    await t.pumpAndSettle();
    t
        .state<PaceState>(find.byType(PaceHome))
        .sharedCalendar(gateway: (_) => api);
    await t.pumpAndSettle();
    await t.tap(find.text('读取共享日历'));
    await t.pump();
    await t.tap(find.byIcon(Icons.close).last);
    await t.pumpAndSettle();
    api.hold!.complete(state([]));
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox());
  });
}
