import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';

const channel = MethodChannel('pace/reminders');
final today = DateTime.utc(2027, 1, 2, 9);
final d = dayOf('2027-01-02');
final minute = d * 1440 + 570;
final target = today.add(const Duration(minutes: 30)).millisecondsSinceEpoch;

Obj tap(int id, {String kind = 'due'}) => {
  'state': 'open',
  'kind': kind,
  'id': id,
  'lead': 90,
  'minute': minute,
  'target': target,
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final pending = <Obj>[];
  int pulls = 0;
  late PaceState app;
  Completer<Obj>? lateAnswer;

  Future<void> start(WidgetTester t, {bool cold = true}) async {
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    pending.clear();
    pulls = 0;
    lateAnswer = null;
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(390, 840);
    addTearDown(t.view.resetDevicePixelRatio);
    addTearDown(t.view.resetPhysicalSize);
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'takeOpen');
      expect(call.arguments, isNull);
      pulls++;
      final hold = lateAnswer;
      lateAnswer = null;
      if (hold != null) return await hold.future;
      return pending.isEmpty ? {'state': 'empty'} : pending.removeAt(0);
    });
    await t.pumpWidget(PaceApp(initial: emptyCalendar(), time: () => today));
    await t.pumpAndSettle();
    app = t.state<PaceState>(find.byType(PaceHome));
    app.data.add({
      ...app.fresh(task: true, schedule: false),
      'id': ++app.seq,
      't': '答辩',
      'rem': 90,
      'due': minute,
      'remark': '任务原件',
    });
    app.data.add({
      ...app.fresh(),
      'id': ++app.seq,
      't': '答辩',
      'd': d,
      's': 570,
      'e': 630,
      'rem': 90,
      'remark': '日程原件',
    });
    if (cold) pending.add(tap(1));
    app.listenForReminderTaps();
    await t.pumpAndSettle();
  }

  Future<void> signal(WidgetTester t) async {
    await messenger.handlePlatformMessage(
      channel.name,
      const StandardMethodCodec().encodeMethodCall(
        const MethodCall('openReady'),
      ),
      (_) {},
    );
    await t.pumpAndSettle();
  }

  Finder detail(String text) =>
      find.descendant(of: find.byType(BottomSheet), matching: find.text(text));
  Future<void> close(WidgetTester t) async {
    Navigator.of(app.context).pop();
    await t.pumpAndSettle();
  }

  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  testWidgets('首次读取和再次点入按编号区分同名任务与日程，查看不写入', (t) async {
    await start(t);
    expect(detail('任务原件'), findsOneWidget);
    expect(detail('日程原件'), findsNothing);
    final before = jsonEncode(app.workspace);
    await close(t);
    pending.add(tap(2, kind: 'start'));
    await signal(t);
    expect(detail('日程原件'), findsOneWidget);
    expect(detail('任务原件'), findsNothing);
    await close(t);
    await signal(t);
    expect(find.byType(BottomSheet), findsNothing);
    expect(jsonEncode(app.workspace), before);
  });

  testWidgets('手上已有草稿时排队，关闭后才请求，连续点击不叠放详情', (t) async {
    await start(t, cold: false);
    app.edit(app.fresh());
    await t.pumpAndSettle();
    await t.enterText(find.byType(TextField).first, '未提交的草稿');
    await t.pumpAndSettle();
    final before = jsonEncode(app.workspace);
    final count = pulls;
    pending.addAll([tap(2, kind: 'start'), tap(1)]);
    await signal(t);
    expect(find.text('未提交的草稿'), findsOneWidget);
    expect(pulls, count);
    await close(t);
    expect(detail('日程原件'), findsOneWidget);
    expect(pending, hasLength(1));
    await close(t);
    expect(detail('任务原件'), findsOneWidget);
    await close(t);
    expect(jsonEncode(app.workspace), before);
  });

  testWidgets('应用暂停期间不打开，恢复后拉取并核对当前有效时间', (t) async {
    await start(t, cold: false);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    pending.add(tap(1));
    await signal(t);
    expect(pending, hasLength(1));
    expect(find.byType(BottomSheet), findsNothing);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await t.pumpAndSettle();
    expect(detail('任务原件'), findsOneWidget);
    await close(t);
  });

  testWidgets('无效、过期、类别错误和错时的提醒均不打开原件', (t) async {
    await start(t, cold: false);
    final before = jsonEncode(app.workspace);
    pending.addAll([
      {'state': 'ignored'},
      {'state': 'expired'},
      tap(0),
      tap(7),
      tap(2),
      tap(1, kind: 'start'),
      tap(1, kind: 'unknown'),
      {...tap(1), 'lead': 0},
      {...tap(1), 'lead': 60},
      {...tap(1), 'minute': minute + 1},
      {...tap(1), 'target': target + 86400000},
      {...tap(1), 'target': target - 86400000},
      {...tap(1), 'id': 1.0},
      {...tap(1), 'minute': null},
    ]);
    await signal(t);
    expect(pending, isEmpty);
    expect(find.byType(BottomSheet), findsNothing);
    expect(jsonEncode(app.workspace), before);
  });

  testWidgets('原生读取后再次改期、完成、删除或出现重复编号时不误开', (t) async {
    await start(t, cold: false);
    final original = app.data.first;
    for (final rows in [
      [
        {...original, 'due': minute + 1},
      ],
      [
        {...original, 'done': true},
      ],
      <Obj>[],
      [
        original,
        {...original, 'remark': '疑似重复'},
      ],
    ]) {
      app.data = [original];
      final block = Completer<Obj>();
      lateAnswer = block;
      await signal(t);
      expect(lateAnswer, isNull);
      app.data = rows;
      block.complete(tap(1));
      await t.pumpAndSettle();
      expect(find.byType(BottomSheet), findsNothing);
    }
  });

  testWidgets('通道迟回时先保留新打开的编辑框，关闭后才展示提醒', (t) async {
    await start(t, cold: false);
    final block = Completer<Obj>();
    lateAnswer = block;
    await signal(t);
    app.edit(app.fresh());
    await t.pumpAndSettle();
    block.complete(tap(1));
    await t.pumpAndSettle();
    expect(detail('任务原件'), findsNothing);
    expect(find.byType(TextField), findsWidgets);
    await close(t);
    expect(detail('任务原件'), findsOneWidget);
    await close(t);
  });

  testWidgets('取提醒期间换工作区，即使编号、时间和提前量相同也不开新原件', (t) async {
    await start(t, cold: false);
    final block = Completer<Obj>();
    lateAnswer = block;
    await signal(t);
    app.data = [
      {...app.data.first, 't': '另一份记录', 'remark': '另一工作区'},
    ];
    app.cloudBinding = {'origin': 'https://pace.invalid', 'username': 'b'};
    block.complete(tap(1));
    await t.pumpAndSettle();
    expect(detail('另一工作区'), findsNothing);
    expect(find.byType(BottomSheet), findsNothing);
  });

  testWidgets('同账户整份替换让旧回执失效，新标记仅留本机，普通改名可查看', (t) async {
    await start(t, cold: false);
    app.cloudBinding = {'origin': 'https://pace.invalid', 'username': 'b'};
    app.beginReminderWorkspace();
    final old = app.workspace['reminderGeneration'];
    expect(old, matches(RegExp(r'^[0-9a-f]{32}$')));
    expect(app.syncWorkspace.containsKey('reminderGeneration'), isFalse);
    final block = Completer<Obj>();
    lateAnswer = block;
    await signal(t);
    app.beginReminderWorkspace();
    final fresh = app.workspace['reminderGeneration'];
    expect(fresh, isNot(old));
    app.data = [
      {...app.data.first, 't': '同编号新任务', 'remark': '新工作区'},
    ];
    block.complete({...tap(1), 'generation': old});
    await t.pumpAndSettle();
    expect(find.byType(BottomSheet), findsNothing);
    pending.addAll([
      tap(1),
      {...tap(1), 'generation': old},
    ]);
    await signal(t);
    expect(find.byType(BottomSheet), findsNothing);
    final rename = Completer<Obj>();
    lateAnswer = rename;
    await signal(t);
    app.data = [
      {...app.data.first, 't': '普通改名'},
    ];
    app.cloudBinding?['revision'] = 10;
    rename.complete({...tap(1), 'generation': fresh});
    await t.pumpAndSettle();
    expect(detail('新工作区'), findsOneWidget);
    expect(detail('普通改名'), findsOneWidget);
    await close(t);
    final saved = jsonDecode(jsonEncode(app.workspace)) as Obj;
    await t.pumpWidget(const SizedBox());
    await t.pumpWidget(PaceApp(initial: saved, time: () => today));
    await t.pumpAndSettle();
    app = t.state<PaceState>(find.byType(PaceHome));
    expect(app.workspace['reminderGeneration'], fresh);
    expect(app.syncWorkspace.containsKey('reminderGeneration'), isFalse);
    pending.add({...tap(1), 'generation': fresh});
    app.listenForReminderTaps();
    await t.pumpAndSettle();
    expect(detail('新工作区'), findsOneWidget);
    await close(t);
  });

  testWidgets('等编辑框关闭时切换账号，不能重新使用已取出的旧回执', (t) async {
    await start(t, cold: false);
    app.cloudBinding = {'origin': 'https://pace.invalid', 'username': 'a'};
    final block = Completer<Obj>();
    lateAnswer = block;
    await signal(t);
    app.edit(app.fresh());
    await t.pumpAndSettle();
    block.complete(tap(1));
    await t.pumpAndSettle();
    app.cloudBinding?['username'] = 'b';
    app.data = [
      {...app.data.first, 'remark': '切换后的记录'},
    ];
    await close(t);
    expect(detail('切换后的记录'), findsNothing);
    expect(find.byType(BottomSheet), findsNothing);
  });
}
