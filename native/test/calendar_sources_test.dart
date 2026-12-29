import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';

const channel = MethodChannel('pace/device_calendar');
const sources = [
  {'key': 'a', 'label': '课程 · 测试甲 · #1', 'writable': true},
  {'key': 'b', 'label': '课程 · 测试乙 · #2', 'writable': false},
  {'key': 'c', 'label': '小组 · 测试乙 · #3', 'writable': true},
];
Obj sample() => {
  'id': '42',
  'sourceUid': 'same-uid',
  'marker': '',
  'zone': 'UTC',
  'endZone': '',
  'title': '同名假期',
  'start': '2027-01-01',
  'end': '2027-01-02',
  'allDay': true,
  'location': '',
};

class Phone {
  final rows = {
    for (final key in ['a', 'b', 'c']) key: <Obj>[sample()],
  };
  final calls = <String>[], reads = <String>[], writes = <String>[];
  final unavailable = <String>{};
  Obj writeWindow = {};
  bool allowWrite = true, loseInsertReceipt = false;
  String? insertFailure;
  List<Obj> calendars = [for (final row in sources) Obj.from(row)];
  Future<dynamic> invoke(MethodCall call) async {
    calls.add(call.method);
    final args = Obj.from(call.arguments as Map? ?? {});
    final id = args['calendar'] as String?;
    switch (call.method) {
      case 'permission':
        return true;
      case 'writePermission':
        return allowWrite;
      case 'calendars':
        return calendars;
      case 'snapshot':
        expect(args['includeDescription'], isTrue);
        reads.add(id!);
        if (unavailable.contains(id)) {
          throw PlatformException(
            code: 'permission',
            message: 'private-account',
          );
        }
        return {'events': rows[id], 'skipped': 0, ...writeWindow};
      case 'update':
        if (args['before']['sourceUid'] == '' &&
            args['before']['marker'] == '' &&
            args['before']['description'] != null) {
          expect(args['manualOriginalConfirmed'], isTrue);
        }
        writes.add('update-$id');
        final row = rows[id]!.singleWhere((r) => r['id'] == args['id']);
        row.addAll(Obj.from(args['event']));
        return {'id': row['id']};
      case 'insert':
        if (insertFailure != null)
          throw PlatformException(code: insertFailure!);
        writes.add('insert-$id');
        final row = {
          ...Obj.from(args['event']),
          'marker': args['marker'],
          'id': '99',
          'sourceUid': 'created',
          'zone': 'UTC',
          'endZone': '',
        };
        rows[id]!.add(row);
        if (loseInsertReceipt) throw PlatformException(code: 'lost');
        return {'id': '99'};
      default:
        throw StateError(call.method);
    }
  }
}

Future<PaceState> open(
  WidgetTester t,
  Phone phone, {
  File? file,
  Obj? initial,
}) async {
  final m = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  m.setMockMethodCallHandler(channel, phone.invoke);
  addTearDown(() => m.setMockMethodCallHandler(channel, null));
  await t.pumpWidget(PaceApp(initial: initial ?? emptyCalendar(), store: file));
  final state = t.state<PaceState>(find.byType(PaceHome));
  state.openDeviceCalendar();
  await t.pumpAndSettle();
  return state;
}

Future<void> tap(WidgetTester t, String text, {bool key = false}) async {
  final item = key ? find.byKey(ValueKey(text)) : find.text(text);
  await t.ensureVisible(item.last);
  await t.pumpAndSettle();
  await t.tap(item.last);
  await t.pumpAndSettle();
}

Future<void> waitFor(WidgetTester t, String summary) async {
  for (
    var n = 0;
    n < 180 && find.textContaining(summary).evaluate().isEmpty;
    n++
  ) {
    await t.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await t.pump(const Duration(milliseconds: 10));
  }
  await t.pumpAndSettle();
  expect(find.textContaining(summary), findsWidgets);
}

void main() {
  for (final allDay in [false, true]) {
    testWidgets('EventKit 超窗写入不留待写记录，仍可写入边界日程 allDay=$allDay', (t) async {
      final phone =
          Phone()
            ..writeWindow = {
              'writeStartMs': DateTime(2027, 1, 1).millisecondsSinceEpoch,
              'writeEndMs': DateTime(2027, 1, 2).millisecondsSinceEpoch,
            };
      final state = await open(t, phone);
      await tap(t, 'read-a', key: true);
      await tap(t, '读取并同步');
      final d = dayOf('2027-01-01');
      state.data.single.addAll({'d': d + 1, 'endDay': d + 2});
      for (final offset in [-1, 1, 0]) {
        state.data.add({
          ...state.fresh(),
          'id': ++state.seq,
          't': '日程$offset',
          'd': d + offset,
          if (allDay) ...{
            'all_day': true,
            'endDay': d + offset + 1,
          } else ...{
            's': 0,
            'e': 1440,
          },
        });
      }
      await tap(t, '写入手机日历');
      await tap(t, 'target-a', key: true);
      await tap(t, '继续');
      expect(phone.writes, ['insert-a']);
      expect(phone.rows['a']!.last['title'], '日程0');
      expect(state.data[1]['device_uid'], isNull);
      expect(state.data[2]['device_uid'], isNull);
      final links = state.deviceCalendars['a'] as Map;
      expect(links, hasLength(2));
      expect(links.values.every((row) => row['id'] != null), isTrue);
      await t.pumpWidget(const SizedBox());
    });
  }

  testWidgets(
    'three independent overlapping calendar events are imported and not duplicated',
    (t) async {
      final phone = Phone();
      final start = DateTime(2026, 12, 24, 16).millisecondsSinceEpoch;
      for (final key in ['a', 'b', 'c']) {
        phone.rows[key]!.single.addAll({
          'title': '并行日程$key',
          'start': start,
          'end': start + 3600000,
          'allDay': false,
        });
      }
      final state = await open(t, phone);
      await tap(t, '全选');
      await tap(t, '读取并同步');
      expect(state.data.map((e) => e['t']).toSet(), {
        '并行日程a',
        '并行日程b',
        '并行日程c',
      });
      await tap(t, '读取并同步');
      expect(state.data, hasLength(3));
      expect(phone.writes, isEmpty);
      await t.pumpWidget(const SizedBox());
    },
  );

  testWidgets('无 UID 的手机原件须单条核对，取消不写，明确确认后只写这条', (t) async {
    final phone = Phone();
    final row = phone.rows['a']!.single;
    row.addAll({'sourceUid': '', 'description': '原说明'});
    final state = await open(t, phone);
    await tap(t, 'read-a', key: true);
    await tap(t, '读取并同步');
    state.data.single['remark'] = '新说明';
    Future<void> review() async {
      await tap(t, '写入手机日历');
      await tap(t, 'target-a', key: true);
      await tap(t, '继续');
      expect(find.text('核对手机原件'), findsOneWidget);
      expect(find.textContaining('原说明'), findsOneWidget);
      expect(find.textContaining('新说明'), findsOneWidget);
    }

    await review();
    await tap(t, '暂不写入');
    expect(phone.writes, isEmpty);
    expect(row['description'], '原说明');
    await review();
    await tap(t, '确认这条原件');
    expect(phone.writes, ['update-a']);
    expect(row['description'], '新说明');
    expect(phone.rows['b']!.single.containsKey('description'), isFalse);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('手动批量读取保留说明，不把无提醒、单提醒或多提醒改成默认提前 15 分钟', (t) async {
    final phone = Phone();
    final start = DateTime(2026, 12, 24, 23, 30).millisecondsSinceEpoch;
    for (final (i, key) in ['a', 'b', 'c'].indexed) {
      phone.rows[key]!.single
        ..remove('allDay')
        ..addAll({
          'title': '跨天$key',
          'description': '合成说明$key\n第二行',
          'location': '教室$key',
          'start': start + i * 7200000,
          'end': start + i * 7200000 + 3600000,
          'providerAlarms': [if (i > 0) 1, if (i > 1) 30],
        });
    }
    final state = await open(t, phone);
    await tap(t, '全选');
    await tap(t, '读取并同步');
    expect(state.data, hasLength(3));
    for (final row in state.data) {
      final key = row['t'].substring(2);
      expect(row['rem'], 0);
      expect(row['remark'], '合成说明$key\n第二行');
      expect(row.containsKey('providerAlarms'), isFalse);
    }
    expect(find.textContaining('多条提醒'), findsOneWidget);
    expect(find.textContaining('非整分钟'), findsOneWidget);
    state.data.firstWhere((e) => e['t'] == '跨天a')['rem'] = 7;
    phone.rows['a']!.single['description'] = '来自手机的新说明';
    await tap(t, '读取并同步');
    expect(state.data.firstWhere((e) => e['t'] == '跨天a')['remark'], '来自手机的新说明');
    final c = state.data.firstWhere((e) => e['t'] == '跨天c');
    c['remark'] = '从步调更新说明';
    await tap(t, '写入手机日历');
    await tap(t, 'target-c', key: true);
    await tap(t, '继续');
    expect(phone.rows['c']!.single['description'], '从步调更新说明');
    expect(phone.rows['c']!.single['providerAlarms'], [1, 30]);
    expect(phone.writes, ['update-c']);
    expect(state.data.firstWhere((e) => e['t'] == '跨天a')['rem'], 7);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('旧映射没有说明基线时，补读空白并保留已有的两端不同说明', (t) async {
    final phone = Phone();
    final state = await open(t, phone);
    await tap(t, '全选');
    await tap(t, '读取并同步');
    for (final key in ['a', 'b', 'c']) {
      (state.deviceCalendars[key] as Map).values.single['base'].remove(
        'description',
      );
      phone.rows[key]!.single['description'] = '手机说明$key';
    }
    final b = (state.deviceCalendars['b'] as Map).keys.single;
    state.data.singleWhere((e) => e['device_uid'] == b)['remark'] = '保留本地';
    await tap(t, '读取并同步');
    expect(
      state.data.map((e) => e['remark']),
      unorderedEquals(['手机说明a', '保留本地', '手机说明c']),
    );
    expect(find.textContaining('手动核对'), findsOneWidget);
    expect(phone.writes, isEmpty);
    expect(phone.rows['b']!.single['description'], '手机说明b');
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('两个账号三个同名同号来源分开保存，权限失败可单独重试，重开不重复', (t) async {
    final directory = Directory.systemTemp.createTempSync('pace-sources-');
    addTearDown(() => directory.deleteSync(recursive: true));
    final file = File('${directory.path}/pace.json');
    final phone = Phone()..unavailable.add('b');
    var state = await open(t, phone, file: file);
    expect(phone.calls, ['permission', 'calendars']);
    expect(find.text('只读'), findsOneWidget);
    await tap(t, '全选');
    await tap(t, '取消全选');
    await tap(t, '读取并同步');
    expect(phone.reads, isEmpty);
    await tap(t, '全选');
    await tap(t, '读取并同步');
    await waitFor(t, '已读取 2/3');
    expect(phone.reads, ['a', 'b', 'c']);
    expect(state.deviceCalendars.keys, ['a', 'c']);
    expect(state.data, hasLength(2));
    expect(find.textContaining('权限不足'), findsOneWidget);
    expect(find.textContaining('private-account'), findsNothing);
    phone.unavailable.clear();
    await tap(t, '重试失败来源');
    await waitFor(t, '已读取 1/1');
    expect(phone.reads, ['a', 'b', 'c', 'b']);
    final uids = state.data.map((e) => e['device_uid']).toSet();
    expect(uids, hasLength(3));
    final saved = Obj.from(jsonDecode(file.readAsStringSync()));
    expect(saved, state.workspace);
    await t.pumpWidget(const SizedBox());
    state = await open(t, phone, file: file, initial: saved);
    phone.rows['b']!.single['title'] = '乙的更新';
    await tap(t, '全选');
    await tap(t, '读取并同步');
    await waitFor(t, '已读取 3/3');
    expect(state.data, hasLength(3));
    expect(state.data.map((e) => e['device_uid']).toSet(), uids);
    expect(state.data.where((e) => e['t'] == '同名假期'), hasLength(2));
    expect(
      state.deviceCalendars['b'].keys.single,
      state.data.singleWhere((e) => e['t'] == '乙的更新')['device_uid'],
    );
    expect(phone.writes, isEmpty);
    expect(phone.calls, isNot(contains('writePermission')));
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('只选读取来源不指定写入目标，拒绝和取消不写，确认后仅更新目标并排除只读来源', (t) async {
    final phone = Phone();
    final state = await open(t, phone);
    await tap(t, 'read-b', key: true);
    await tap(t, '读取并同步');
    expect(phone.reads, ['b']);
    await tap(t, '全选');
    await tap(t, '读取并同步');
    expect(state.data, hasLength(3));
    for (final e in state.data) {
      e['t'] = '本机修改';
    }
    await tap(t, '写入手机日历');
    expect(find.byKey(const ValueKey('target-b')), findsNothing);
    await tap(t, '继续');
    expect(phone.calls, isNot(contains('writePermission')));
    await tap(t, 'target-a', key: true);
    await tap(t, '取消');
    expect(phone.writes, isEmpty);
    expect(phone.calls, isNot(contains('writePermission')));
    phone.allowWrite = false;
    await tap(t, '写入手机日历');
    await tap(t, 'target-a', key: true);
    await tap(t, '继续');
    expect(find.textContaining('未获写入权限'), findsOneWidget);
    expect(phone.writes, isEmpty);
    phone.allowWrite = true;
    await tap(t, '写入手机日历');
    await tap(t, 'target-a', key: true);
    await tap(t, 'target-c', key: true);
    await tap(t, '继续');
    expect(phone.writes, ['update-c']);
    expect(phone.rows['a']!.single['title'], '同名假期');
    expect(phone.rows['b']!.single['title'], '同名假期');
    expect(phone.rows['c']!.single['title'], '本机修改');
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('写入回执丢失后按标记重读恢复，不重复新增也不转写其他来源', (t) async {
    final phone = Phone()..loseInsertReceipt = true;
    final state = await open(t, phone);
    state.data.add({...state.fresh(), 't': '本机日程', 'id': ++state.seq});
    Future<void> write(String key) async {
      await tap(t, '写入手机日历');
      await tap(t, 'target-$key', key: true);
      await tap(t, '继续');
    }

    await write('c');
    expect(phone.writes, ['insert-c']);
    expect(find.textContaining('写入未核实'), findsOneWidget);
    expect(state.data, hasLength(1));
    phone.loseInsertReceipt = false;
    await tap(t, 'read-c', key: true);
    await tap(t, '读取并同步');
    expect(state.data, hasLength(2));
    await write('c');
    await write('a');
    expect(phone.writes, ['insert-c']);
    expect(phone.rows['c'], hasLength(2));
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('回写完成后系统重编号并移除标记，不得重新导入自己的日程', (t) async {
    final phone = Phone();
    phone.rows['a']!.clear();
    final app = await open(t, phone);
    app.data.add({...app.fresh(), 't': '回写测试', 'id': ++app.seq});
    await tap(t, '写入手机日历');
    await tap(t, 'target-a', key: true);
    await tap(t, '继续');
    expect(phone.writes, ['insert-a']);
    final uid = app.data.single['device_uid'];
    phone.rows['a']!.single
      ..['marker'] = ''
      ..['id'] = '100';
    await tap(t, 'read-a', key: true);
    await tap(t, '读取并同步');
    expect(app.data, hasLength(1));
    expect(app.data.single['device_uid'], uid);
    expect(phone.rows['a'], hasLength(1));
    await t.pumpWidget(const SizedBox());
  });

  Future<PaceState> openReview(
    WidgetTester t,
    Phone phone, {
    Obj? initial,
  }) async {
    final app = await open(t, phone, initial: initial);
    app.data.add({
      ...app.fresh(schedule: true),
      'id': ++app.seq,
      't': '同名假期',
      'd': dayOf('2027-01-01'),
      'all_day': true,
      'endDay': dayOf('2027-01-02'),
      'loc': '',
    });
    app.data.single.remove('s');
    app.data.single.remove('e');
    await tap(t, '写入手机日历');
    await tap(t, 'target-a', key: true);
    await tap(t, '继续');
    expect(phone.writes, isEmpty);
    expect(phone.rows['a'], hasLength(1));
    expect(app.data, hasLength(1));
    expect(find.textContaining('核对'), findsWidgets);
    await tap(t, '核对可能重复 · 同名假期');
    return app;
  }

  testWidgets('已有未关联的相同手机原件时，未核对不能再写一份', (t) async {
    final phone = Phone();
    final app = await openReview(t, phone);
    await tap(t, '确认是同一日程');
    expect(app.data, hasLength(1));
    expect(app.data.single['device_uid'], isNotNull);
    expect(phone.writes, isEmpty);
    await tap(t, 'read-a', key: true);
    await tap(t, '读取并同步');
    expect(app.data, hasLength(1));
    await t.pumpWidget(const SizedBox());
  });

  for (final choice in ['确认是同一日程', '作为独立日程导入']) {
    for (final route in ['甲到乙', '甲到乙再回甲', '会话失效']) {
      testWidgets('核对重复项选择“$choice”后$route，迟到的读回不更改同编号同内容的日程', (t) async {
        final phone = Phone();
        final initial = {
          ...emptyCalendar(),
          'cloud': {
            'origin': 'https://one.example',
            'username': 'alice',
            'revision': 1,
            'digest': '0',
            'seq': 0,
          },
        };
        final app = await openReview(t, phone, initial: initial);
        final original = jsonEncode(app.workspace);
        final events = jsonEncode(phone.rows);
        final before = jsonEncode(app.data);
        // Suspend only the fresh snapshot requested after confirmation.
        final pending = Completer<void>();
        var readbacks = 0;
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'snapshot') {
            readbacks++;
            await pending.future;
          }
          return phone.invoke(call);
        });
        await tap(t, choice);
        expect(readbacks, 1);
        if (route == '会话失效') {
          app.invalidateSessionForTest();
        } else {
          final other = Obj.from(jsonDecode(original));
          other['cloud']['username'] = 'bob';
          app.publishWorkspaceForTest(other, switchProfile: true);
          expect(app.cloudBinding?['username'], 'bob');
          if (route == '甲到乙再回甲') {
            app.publishWorkspaceForTest(
              Obj.from(jsonDecode(original)),
              switchProfile: true,
            );
            expect(jsonEncode(app.workspace), original);
          }
        }
        await t.pump();
        expect(jsonEncode(app.data), before);
        final published = jsonEncode(app.workspace);
        pending.complete();
        await t.pumpAndSettle();
        expect(jsonEncode(app.workspace), published);
        expect(app.data.single['device_uid'], isNull);
        expect(app.deviceCalendars, isEmpty);
        expect(phone.writes, isEmpty);
        expect(jsonEncode(phone.rows), events);
        expect(readbacks, 1);
        expect(find.textContaining('核对可能重复'), findsNothing);
        expect(find.textContaining('本机内容已变化'), findsOneWidget);
        await t.pumpWidget(const SizedBox());
      });
    }
  }

  testWidgets('旧写回副本换掉所有身份后待核对，同内容不同来源仍可独立导入', (t) async {
    final phone = Phone();
    phone.rows['a']!.clear();
    phone.rows['b']!.clear();
    final app = await open(t, phone);
    app.data.add({...app.fresh(), 't': '内容相同但来源不同', 'id': ++app.seq});
    await tap(t, '写入手机日历');
    await tap(t, 'target-a', key: true);
    await tap(t, '继续');
    final originalUid = app.data.single['device_uid'];
    final row = phone.rows['a']!.single;
    row
      ..['id'] = '100'
      ..['sourceUid'] = 'reassigned'
      ..['marker'] = '';
    phone.rows['b']!.add({...row, 'id': '201', 'sourceUid': 'independent'});
    await tap(t, 'read-a', key: true);
    await tap(t, 'read-b', key: true);
    await tap(t, '读取并同步');
    expect(app.data, hasLength(2)); // A held; genuinely distinct B imported.
    expect(app.data.first['device_uid'], originalUid);
    expect(find.text('核对可能重复 · 内容相同但来源不同'), findsOneWidget);
    await tap(t, '核对可能重复 · 内容相同但来源不同');
    await tap(t, '暂不处理');
    expect(app.data, hasLength(2));
    expect(phone.writes, ['insert-a']);
    await tap(t, '核对可能重复 · 内容相同但来源不同');
    await tap(t, '作为独立日程导入');
    expect(app.data, hasLength(3));
    expect(phone.writes, ['insert-a']);
    await tap(t, '读取并同步');
    expect(app.data, hasLength(3));
    expect(find.textContaining('检查重复日程（只读）'), findsOneWidget);
    final before = jsonEncode(app.workspace);
    await tap(t, '检查重复日程（只读）');
    expect(find.textContaining('可能的重复日程'), findsOneWidget);
    await tap(t, '保留原件并关闭');
    expect(jsonEncode(app.workspace), before);
    expect(phone.rows['a'], hasLength(1));
    expect(phone.rows['b'], hasLength(1));
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('同一步调标记出现在另一来源时不接管也不覆盖', (t) async {
    final phone = Phone();
    final state = await open(t, phone);
    await tap(t, 'read-a', key: true);
    await tap(t, '读取并同步');
    final uid = state.data.single['device_uid'];
    phone.rows['b']!.single['marker'] = 'pace://event/$uid';
    await tap(t, 'read-b', key: true);
    await tap(t, '读取并同步');
    expect(state.data, hasLength(1));
    expect(state.deviceCalendars.keys, ['a']);
    expect(find.textContaining('手动核对'), findsOneWidget);
    expect(phone.writes, isEmpty);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('保存失败不发布半份数据或消耗编号，修复目录后仍可重试', (t) async {
    final dir = Directory.systemTemp.createTempSync('pace-missing-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/child/work.json');
    final phone = Phone();
    final state = await open(t, phone, file: file);
    final before = jsonEncode(state.workspace);
    await tap(t, 'read-a', key: true);
    await tap(t, '读取并同步');
    await waitFor(t, '本机保存失败');
    expect(jsonEncode(state.workspace), before);
    file.parent.createSync();
    await tap(t, '重试失败来源');
    await waitFor(t, '已读取 1/1');
    expect(state.data, hasLength(1));
    expect(jsonDecode(file.readAsStringSync()), state.workspace);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('同键列表不启用操作，小屏下可滚动选择来源', (t) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(320, 568);
    addTearDown(t.view.resetDevicePixelRatio);
    addTearDown(t.view.resetPhysicalSize);
    final phone = Phone()..calendars.add(Obj.from(sources[0]));
    await open(t, phone);
    expect(find.textContaining('标识缺失或重复'), findsOneWidget);
    phone.calendars.removeLast();
    await tap(t, '重新读取');
    await tap(t, 'read-c', key: true);
    await tap(t, '读取并同步');
    expect(phone.reads, ['c']);
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox());
  });
  testWidgets('多来源中仅一个可写也要明确选择，回执和标记同时丢失不重写', (t) async {
    final phone = Phone()..loseInsertReceipt = true;
    phone.calendars.removeLast();
    final app = await open(t, phone);
    app.data.add({...app.fresh(), 'id': ++app.seq, 't': '本地记录'});
    Future<void> write() async {
      await tap(t, '写入手机日历');
      await tap(t, '继续');
      expect(find.byKey(const ValueKey('target-a')), findsOneWidget);
      await tap(t, 'target-a', key: true);
      await tap(t, '继续');
    }

    await write();
    expect(phone.writes, ['insert-a']);
    phone.rows['a']!.last.remove('marker');
    await tap(t, 'read-a', key: true);
    await tap(t, '读取并同步');
    expect(find.textContaining('勿重复写入'), findsOneWidget);
    await write();
    expect(phone.writes, ['insert-a']);
    expect(app.data, hasLength(1));
    expect(app.data.single['t'], '本地记录');
    await t.pumpWidget(const SizedBox());
  });
  for (final failure in ['insert_not_started', 'permission']) {
    testWidgets('新增前权限撤销后原有事项仍能读取，区分是否确定未执行 $failure', (t) async {
      final phone = Phone()..insertFailure = failure;
      final app = await open(t, phone);
      await tap(t, 'read-a', key: true);
      await tap(t, '读取并同步');
      app.data.add({...app.fresh(), 't': '待写入的值班', 'id': ++app.seq});
      await tap(t, '写入手机日历');
      await tap(t, 'target-a', key: true);
      await tap(t, '继续');
      phone.insertFailure = null;
      phone.rows['a']!.single['title'] = '已有记录更新';
      await tap(t, '读取并同步');
      expect(app.data.first['t'], '已有记录更新');
      expect(phone.writes, isEmpty);
      if (failure == 'permission') {
        expect(app.data.last['device_uid'], isNotNull);
        await tap(t, '核对待写日程');
        await tap(t, '暂不处理');
        expect(app.data.last['device_uid'], isNotNull);
        await tap(t, '核对待写日程');
        await tap(t, '确认未新增，放弃写入');
      }
      expect(app.data.last['device_uid'], isNull);
      expect(app.data.last['t'], '待写入的值班');
      expect(app.deviceCalendars['a'], hasLength(1));
      expect(phone.writes, isEmpty);
      await tap(t, '写入手机日历');
      await tap(t, 'target-a', key: true);
      await tap(t, '继续');
      expect(phone.writes, ['insert-a']);
      await t.pumpWidget(const SizedBox());
    });
  }

  testWidgets('回执和标记均丢失时，可手动关联唯一同内容原件而不再写', (t) async {
    final phone = Phone()..loseInsertReceipt = true;
    final app = await open(t, phone);
    app.data.add({...app.fresh(), 'id': ++app.seq, 't': '现场核对'});
    await tap(t, '写入手机日历');
    await tap(t, 'target-c', key: true);
    await tap(t, '继续');
    final uid = app.data.single['device_uid'];
    phone.rows['c']!.last['marker'] = '';
    await tap(t, '核对待写日程');
    await tap(t, '关联这一条');
    expect(phone.writes, ['insert-c']);
    expect(app.deviceCalendars['c'][uid]['id'], '99');
    await tap(t, 'read-c', key: true);
    await tap(t, '读取并同步');
    expect(app.data.where((e) => e['t'] == '现场核对'), hasLength(1));
    await t.pumpWidget(const SizedBox());
  });
}
