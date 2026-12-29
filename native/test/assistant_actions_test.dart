import 'dart:async';
import 'dart:io';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';

class _UnreadableAfterSave implements File {
  _UnreadableAfterSave(this.actual);
  final File actual;
  @override
  String get path => actual.path;
  @override
  Future<bool> exists() => actual.exists();
  @override
  Future<String> readAsString({Encoding encoding = utf8}) async =>
      throw const FileSystemException('injected read failure');
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

enum _ReadMode { fail, mismatch, valid }

// All I/O including backup copy is real except the first read after rename.
class _FirstReadFault extends _UnreadableAfterSave {
  _FirstReadFault(super.actual, {this.onRead, this.mode = _ReadMode.fail});
  final VoidCallback? onRead;
  final _ReadMode mode;
  bool first = true;
  @override
  Future<File> copy(String newPath) => actual.copy(newPath);
  @override
  Future<String> readAsString({Encoding encoding = utf8}) async {
    final raw = await actual.readAsString(encoding: encoding);
    if (!first) return raw;
    first = false;
    onRead?.call();
    if (mode == _ReadMode.valid) return raw;
    if (mode == _ReadMode.mismatch) return '{}';
    throw const FileSystemException('one transient read failure');
  }
}

class _Assistant implements AssistantClient {
  List<Obj> rows = [];
  VoidCallback? onPreview;
  @override
  Future<Obj> request(String op, Obj body) async {
    if (op == 'provider_get') return {'provider': 'paratera'};
    if (op == 'assistant_state') {
      return {
        'current': '测试',
        'conversations': ['测试'],
        'messages': [],
        'memories': [],
      };
    }
    expect(op, 'assistant_preview');
    onPreview?.call();
    return {
      'notes': '',
      'conflicts': [],
      'rows': rows,
      'editable': [for (final row in rows) row['id']],
    };
  }
}

Obj add(int day, String type) {
  final date = '2027-03-0${day}T';
  return {
    'id': day - 1,
    'kind': 'add',
    'after': {
      'uid': 'new$day',
      'title': '图纸$day',
      'type': type,
      'start': '${date}01:00:00Z',
      'end': type == 'task' ? '${date}01:00:00Z' : '${date}02:00:00Z',
      'loc': '北楼',
      'remark': '带纸笔',
      'reminder_minutes': 15,
    },
  };
}

Obj remove(Obj before) => {
  'id': 0,
  'kind': 'delete',
  'before': before,
  'after': null,
};

void main() {
  for (final type in ['event', 'task']) {
    testWidgets('$type 三选二、修改与清空、确认删除和单项撤回', (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(1100, 1600);
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      final client = _Assistant();
      await t.pumpWidget(
        PaceApp(
          initial: emptyCalendar(),
          openAssistant: true,
          assistant: client,
        ),
      );
      await t.pumpAndSettle();
      final state = t.state<PaceState>(find.byType(PaceHome));
      Future<void> tap(Finder target) async {
        await t.ensureVisible(target);
        await t.pumpAndSettle();
        await t.tap(target);
        await t.pumpAndSettle();
      }

      Future<void> propose(List<Obj> rows) async {
        client.rows = rows;
        await t.enterText(find.byType(TextField), '测试');
        await tap(find.byTooltip('发送'));
        await tap(find.text('全选'));
      }

      final batch = [for (var i = 1; i <= 3; i++) add(i, type)];
      await propose(batch);
      await tap(find.text('取消全选'));
      expect(find.text('已选 0 / 3'), findsOneWidget);
      await tap(find.text('全选'));
      await tap(find.byType(Checkbox).at(2));
      expect(state.data, isEmpty);
      await tap(find.text('确认写入日历'));
      final original = state.exportItems();
      expect(original.map((e) => e['title']), ['图纸1', '图纸2']);
      expect(original.first['remark'], '带纸笔');
      expect(original.first['loc'], '北楼');
      expect(find.text('撤回此项'), findsNWidgets(2));
      for (final fields in [
        {'loc': '南楼', 'remark': '带电脑'},
        {'loc': '', 'remark': ''},
      ]) {
        final item = state.exportItems().first;
        await propose([
          {
            'id': 0,
            'kind': 'move',
            'before': item,
            'after': {...item, ...fields},
          },
        ]);
        if (fields['remark'] != '')
          expect(find.textContaining('说明：带电脑'), findsOneWidget);
        await tap(find.text('确认写入日历'));
        expect(state.exportItems(), [
          {...original.first, ...fields},
          original.last,
        ]);
      }
      final saved = state.exportItems();
      await propose([remove(saved.first)]);
      await tap(find.text('核对删除项'));
      expect(find.textContaining('图纸1'), findsWidgets);
      await tap(find.text('返回核对'));
      expect(state.exportItems(), saved);
      await tap(find.text('核对删除项'));
      await tap(find.text('确认删除'));
      expect(state.exportItems(), [original.last]);
      await tap(find.text('撤回此项'));
      expect(state.exportItems(), unorderedEquals(saved));
      await propose([add(3, type), add(4, type)]);
      await tap(find.text('确认写入日历'));
      await tap(find.text('撤回此项').first);
      expect(
        state.exportItems().map((e) => e['title']),
        unorderedEquals(['图纸1', '图纸2', '图纸4']),
      );
      state.data.last['t'] = '人工修改';
      await tap(find.text('撤回此项'));
      expect(state.data.last['t'], '人工修改');
      await t.pumpWidget(const SizedBox());
    });
  }

  testWidgets('拒绝同名、过期、未确认和重复请求，失败不写入半批', (t) async {
    await t.pumpWidget(PaceApp(initial: emptyCalendar()));
    final s = t.state<PaceState>(find.byType(PaceHome));
    final row = add(1, 'task');
    s.applyPreview([row]);
    final item = s.exportItems().single;
    final deletion = remove(item);
    void blocked(List<Obj> rows, {bool confirmed = true}) {
      final before = jsonEncode(s.workspace);
      expect(
        () => s.applyPreview(rows, deletionConfirmed: confirmed),
        throwsFormatException,
      );
      expect(jsonEncode(s.workspace), before);
    }

    blocked([row]);
    blocked([deletion], confirmed: false);
    blocked([deletion, deletion]);
    blocked([
      add(2, 'event'),
      remove({...item, 'uid': 't999'}),
    ]);
    s.data.first['remark'] = '已更改';
    blocked([deletion]);
    s.data.first['remark'] = item['remark'];
    s.data.first['series'] = 1;
    blocked([deletion]);
    blocked([
      add(2, 'event'),
      {
        'kind': 'move',
        'before': item,
        'after': {...item, 'title': '未经范围确认'},
      },
    ]);
    s.data.first.remove('series');
    s.data.add({...s.data.first, 'id': ++s.seq, 't': ' 图 纸1 ', 'due': 0});
    blocked([deletion]);
    s.data.removeLast();
    s.applyPreview([deletion], deletionConfirmed: true);
    blocked([deletion]);
    expect(s.data, isEmpty);
    await t.pumpWidget(const SizedBox());
  });

  group('确认前后按磁盘核对', () {
    late Directory dir;
    late File file;
    late _Assistant api;
    late PaceState app;
    setUp(() {
      dir = Directory.systemTemp.createTempSync('pace-calendar-check-');
      file = File('${dir.path}/calendar.json');
      api = _Assistant();
    });
    tearDown(() => dir.deleteSync(recursive: true));

    Future<void> start(WidgetTester t, {File? target}) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(1150, 1480);
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      await t.pumpWidget(
        PaceApp(
          initial: emptyCalendar(),
          openAssistant: true,
          assistant: api,
          store: target ?? file,
        ),
      );
      await t.pumpAndSettle();
      app = t.state<PaceState>(find.byType(PaceHome));
    }

    Future<void> settle(WidgetTester t) async {
      // Disk completion is asynchronous real I/O outside the fake test clock.
      for (int n = 0; n < 180; n++) {
        await t.pump(const Duration(milliseconds: 30));
        await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        if (find.textContaining('暂停写入').evaluate().isNotEmpty) break;
        if (find.byType(AlertDialog).evaluate().isEmpty &&
            !t.widget<TextField>(find.byType(TextField)).readOnly)
          break;
      }
      await t.pumpAndSettle();
    }

    Future<void> tap(WidgetTester t, Finder f, {bool wait = true}) async {
      await t.ensureVisible(f);
      await t.pumpAndSettle();
      await t.tap(f);
      if (wait) await settle(t);
    }

    Future<void> plan(WidgetTester t, List<Obj> rows) async {
      api.rows = rows;
      await t.enterText(find.byType(TextField), '生成合成预览');
      await tap(t, find.byTooltip('发送'));
      await tap(t, find.text('全选'));
    }

    bool success(WidgetTester t) => t
        .widgetList<SelectableText>(find.byType(SelectableText))
        .any((w) => w.data?.contains('个人日历已更新') == true);
    final submit = find.text('确认写入日历');

    Future<void> drainWrites(WidgetTester t) async {
      var done = false;
      app.saving.then((_) => done = true);
      for (int i = 0; !done && i < 180; i++) {
        await t.pump(const Duration(milliseconds: 10));
        await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
      }
      await t.pumpAndSettle();
      expect(done, isTrue);
    }

    void linkPhoneEvent() {
      const uid = '0123456789abcdef0123456789abcdef';
      app.data.first['device_uid'] = uid;
      app.deviceCalendars['synthetic'] = {
        uid: {'id': '42', 'base': <String, dynamic>{}},
      };
    }

    testWidgets('手机关联项拒绝助手删改，混合批次不落盘，普通事项仍可单独删除', (t) async {
      await start(t);
      await plan(t, [add(1, 'event'), add(2, 'event')]);
      await tap(t, submit);
      linkPhoneEvent();
      final original = jsonEncode(app.workspace);
      file.writeAsStringSync(original);
      final items = app.exportItems();
      await plan(t, [remove(items.first), add(3, 'event')]);
      await tap(t, find.text('核对删除项'), wait: false);
      await t.pumpAndSettle();
      await tap(t, find.text('确认删除'));
      expect(jsonEncode(app.workspace), original);
      expect(file.readAsStringSync(), original);
      expect(find.textContaining('手机日历'), findsOneWidget);
      await plan(t, [
        {
          'id': 0,
          'kind': 'move',
          'before': items.first,
          'after': {...items.first, 'loc': '南楼'},
        },
      ]);
      await tap(t, submit);
      expect(find.textContaining('手机日历'), findsOneWidget);
      expect(jsonEncode(app.workspace), original);
      expect(file.readAsStringSync(), original);
      await plan(t, [remove(items.last)]);
      await tap(t, find.text('核对删除项'), wait: false);
      await t.pumpAndSettle();
      await tap(t, find.text('确认删除'));
      final saved = jsonDecode(file.readAsStringSync());
      expect(saved['data'], [jsonDecode(original)['data'].first]);
      expect(saved['deviceCalendars'], jsonDecode(original)['deviceCalendars']);
      expect(saved, app.workspace);
    });

    for (final duringRequest in [true, false]) {
      testWidgets('删除预览失效：${duringRequest ? '请求中项目归属变化' : '确认框打开后关联手机日历'}', (
        t,
      ) async {
        await start(t);
        await plan(t, [add(1, 'event')]);
        await tap(t, submit);
        final before = app.exportItems().single;
        if (duringRequest) api.onPreview = () => app.data.single['p'] = 42;
        await plan(t, [remove(before)]);
        await tap(t, find.text('核对删除项'), wait: false);
        await t.pumpAndSettle();
        if (!duringRequest) linkPhoneEvent();
        expect(app.exportItems().single, before);
        final current = jsonEncode(app.workspace);
        file.writeAsStringSync(current);
        await tap(t, find.text('确认删除'));
        expect(jsonEncode(app.workspace), current);
        expect(file.readAsStringSync(), current);
        expect(find.textContaining('日历已变化'), findsOneWidget);
        expect(find.text('核对删除项'), findsNothing);
      });
    }

    testWidgets('一次读回失败，普通编辑和自动保存不得覆盖磁盘，重新打开后可以继续保存', (t) async {
      final target = _FirstReadFault(file);
      await start(t, target: target);
      final original = jsonEncode(app.workspace);
      file.writeAsStringSync(original);
      await plan(t, [add(1, 'task')]);
      await tap(t, submit);
      final replaced = file.readAsStringSync();
      expect(jsonDecode(replaced)['data'].single['t'], '图纸1');
      app.data.add({...app.fresh(), 'id': ++app.seq, 't': '普通编辑'});
      app.changed();
      app.focusData['minutes'] = 15;
      app.changed();
      bool? stored;
      app.persistWorkspace().then((ok) => stored = ok);
      await drainWrites(t);
      expect(file.readAsStringSync(), replaced);
      expect(File('${file.path}.bak').readAsStringSync(), original);
      expect(stored, isFalse);
      await expectLater(app.applyPreview([add(3, 'event')]), throwsException);
      expect(file.readAsStringSync(), replaced);
      expect(find.textContaining('暂停写入'), findsOneWidget);
      expect(find.byType(TextField), findsNothing);
      expect(success(t), isFalse);
      await t.pumpWidget(const SizedBox());
      final root = await t.runAsync(() => readCalendar(target));
      await t.pumpWidget(
        PaceApp(initial: root!, store: target, assistant: api),
      );
      await t.pumpAndSettle();
      app = t.state<PaceState>(find.byType(PaceHome));
      expect(app.data.single['t'], '图纸1');
      app.data.add({...app.fresh(), 'id': ++app.seq, 't': '重开后的编辑'});
      app.changed();
      await drainWrites(t);
      expect(jsonDecode(file.readAsStringSync()), app.workspace);
      expect(app.data.map((x) => x['t']), ['图纸1', '重开后的编辑']);
      expect(File('${file.path}.bak').readAsStringSync(), replaced);
    });

    for (final mode in _ReadMode.values) {
      testWidgets('替换后内容或工作区已变，拦截读回期间排队的旧快照 $mode', (t) async {
        bool? queued;
        var rejected = false;
        final target = _FirstReadFault(
          file,
          mode: mode,
          onRead: () {
            app.notes['pending'] = '自动保存';
            app.changed();
            app.persistWorkspace().then((ok) => queued = ok);
            app.applyPreview([add(2, 'event')]).catchError((Object e) {
              rejected = true;
            });
          },
        );
        await start(t, target: target);
        final original = jsonEncode(app.workspace);
        file.writeAsStringSync(original);
        await plan(t, [add(1, 'task')]);
        await tap(t, submit);
        await drainWrites(t);
        final disk = jsonDecode(file.readAsStringSync());
        expect(disk['data'].single['t'], '图纸1');
        expect(disk['notes'], isEmpty);
        expect(File('${file.path}.bak').readAsStringSync(), original);
        expect(queued, isFalse);
        expect(rejected, isTrue);
        expect(File('${file.path}.tmp').existsSync(), isFalse);
        expect(find.textContaining('暂停写入'), findsOneWidget);
      });
    }

    testWidgets('缺失目录不报成功、不留下半批，修复后重试仅写一次', (t) async {
      final target = File('${dir.path}/missing/calendar.json');
      await start(t, target: target);
      await plan(t, [add(1, 'task'), add(2, 'event')]);
      final before = jsonEncode(app.workspace);
      await tap(t, submit);
      expect(success(t), false);
      expect(jsonEncode(app.workspace), before);
      expect(app.undo, isNull);
      expect(target.existsSync(), false);
      expect(find.textContaining('本机保存失败'), findsOneWidget);
      expect(find.text('撤回此项'), findsNothing);
      target.parent.createSync();
      await tap(t, submit);
      expect(success(t), true);
      expect(app.data.length, 2);
      expect(jsonDecode(target.readAsStringSync()), app.workspace);
      expect(app.seq, 2);
      expect(submit, findsNothing);
    });

    testWidgets('慢存储期间拒绝连点，整批撤销重新核对文件', (t) async {
      await start(t);
      await plan(t, [add(1, 'task'), add(2, 'event')]);
      final gate = Completer<void>();
      app.saving = gate.future;
      final button = t.widget<FilledButton>(
        find.widgetWithText(FilledButton, '确认写入日历'),
      );
      await tap(t, submit, wait: false);
      await t.pump();
      button.onPressed!();
      await t.pump();
      expect(app.data, isEmpty);
      expect(success(t), false);
      expect(
        t
            .widget<FilledButton>(find.widgetWithText(FilledButton, '确认写入日历'))
            .onPressed,
        isNull,
      );
      gate.complete();
      await settle(t);
      expect(app.seq, 2);
      expect(jsonDecode(file.readAsStringSync()), app.workspace);
      expect(File('${file.path}.bak').existsSync(), isFalse);
      await tap(t, find.text('撤销'));
      expect(app.data, isEmpty);
      expect(app.seq, 2);
      expect(jsonDecode(file.readAsStringSync()), app.workspace);
      expect(find.text('撤回此项'), findsNothing);
    });

    testWidgets('排队中状态变化使预览失效，保留后到的编辑', (t) async {
      await start(t);
      await plan(t, [add(1, 'task')]);
      final gate = Completer<void>();
      app.saving = gate.future;
      await tap(t, submit, wait: false);
      await t.pump();
      app.data.add({...app.fresh(), 'id': ++app.seq, 't': '后到的编辑'});
      app.changed();
      gate.complete();
      await settle(t);
      for (var i = 0; i < 100 && !file.existsSync(); i++) {
        await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await t.pump();
      }
      expect(jsonDecode(file.readAsStringSync()), app.workspace);
      expect(app.data.single['t'], '后到的编辑');
      expect(success(t), false);
      expect(find.textContaining('工作区已变化'), findsOneWidget);
      expect(submit, findsNothing);
    });

    testWidgets('磁盘替换后读取失败不报成功，不保留可重复提交的预览', (t) async {
      await start(t, target: _UnreadableAfterSave(file));
      await plan(t, [add(1, 'task')]);
      await tap(t, submit);
      expect((jsonDecode(file.readAsStringSync())['data'] as List).length, 1);
      expect(success(t), false);
      expect(find.textContaining('重开日历核对'), findsOneWidget);
      expect(find.text('撤回此项'), findsNothing);
      expect(submit, findsNothing);
    });

    testWidgets('逐项撤回和删除失败保留原记录及操作，再试后重开一致', (t) async {
      await start(t);
      await plan(t, [add(1, 'task'), add(2, 'event')]);
      await tap(t, submit);
      final before = file.readAsStringSync();
      final block = Directory('${file.path}.tmp')..createSync();
      await tap(t, find.text('撤回此项').first);
      expect(file.readAsStringSync(), before);
      expect(app.data.length, 2);
      expect(find.text('撤回此项'), findsNWidgets(2));
      block.deleteSync();
      await tap(t, find.text('撤回此项').first);
      expect(app.data.length, 1);
      expect(jsonDecode(file.readAsStringSync()), app.workspace);
      final old = app.exportItems().single;
      await plan(t, [remove(old)]);
      block.createSync();
      await tap(t, find.text('核对删除项'), wait: false);
      await t.pumpAndSettle();
      await tap(t, find.text('确认删除'));
      expect(app.exportItems().single, old);
      expect(jsonDecode(file.readAsStringSync()), app.workspace);
      block.deleteSync();
      await tap(t, find.text('核对删除项'), wait: false);
      await t.pumpAndSettle();
      await tap(t, find.text('确认删除'));
      expect(app.data, isEmpty);
      expect(jsonDecode(file.readAsStringSync()), app.workspace);
      await tap(t, find.text('撤回此项'));
      expect(app.exportItems().single, old);
      expect(jsonDecode(file.readAsStringSync()), app.workspace);
    });
  });
}
