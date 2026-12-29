import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';

class _ScopedFakeAssistant implements ScopedAssistantClient {
  String scope = 'local';
  int epoch = 0;
  final switches = <(String, int)>[];
  final stores = <String, Obj>{};
  final previews = <(String, int, String)>[];
  final receipts = <(String, Obj)>[];
  Completer<Obj>? holdPreview;
  Completer<Obj>? holdProposal;
  bool failMigrate = false;

  Obj _bucket(String key) => stores.putIfAbsent(
    key,
    () => {
      'current': '默认',
      'conversations': ['默认'],
      'messages': <Obj>[],
      'memories': <Obj>[],
      'workspaceVersion': 0,
    },
  );

  bool _hasData(String key) {
    final b = stores[key];
    if (b == null) return false;
    return (b['current'] as String) != '默认' ||
        (b['messages'] as List).isNotEmpty ||
        (b['memories'] as List).isNotEmpty;
  }

  @override
  Future<void> switchScope(String nextScope, int nextEpoch) async {
    scope = nextScope;
    epoch = nextEpoch;
    switches.add((nextScope, nextEpoch));
  }

  @override
  Future<Obj> request(String op, Obj body) async {
    final reqScope = scope;
    final reqEpoch = epoch;
    if (op == 'provider_get') {
      return {
        'provider': 'custom',
        'baseUrl': 'https://example.org/v1',
        'model': 'synth-model',
        'hasKey': true,
        'chatgpt': 'missing',
        'deviceLevel': true,
      };
    }
    if (op == 'assistant_state') {
      final b = _bucket(reqScope);
      return {
        'current': b['current'],
        'conversations': List<String>.from(b['conversations'] as List),
        'messages': [for (final m in b['messages'] as List) Obj.from(m as Map)],
        'memories': [for (final m in b['memories'] as List) Obj.from(m as Map)],
        'workspaceTools': 1,
        'agentRegistry': 1,
        'workspaceVersion': b['workspaceVersion'],
        'legacyAvailable':
            reqScope != 'local' && !_hasData(reqScope) && _hasData('local'),
      };
    }
    if (op == 'assistant_migrate_legacy') {
      if (failMigrate) throw const FormatException('模拟迁移写入失败');
      final local = _bucket('local');
      stores[reqScope] = {
        'current': local['current'],
        'conversations': List<String>.from(local['conversations'] as List),
        'messages': [
          for (final m in local['messages'] as List) Obj.from(m as Map),
        ],
        'memories': [
          for (final m in local['memories'] as List) Obj.from(m as Map),
        ],
        'workspaceVersion': 0,
      };
      return request('assistant_state', {});
    }
    if (op == 'assistant_preview') {
      previews.add((reqScope, reqEpoch, body['text'] as String));
      if (holdPreview != null) {
        final reply = await holdPreview!.future;
        holdPreview = null;
        return reply;
      }
      final text = body['text'] as String;
      final b = _bucket(reqScope);
      if (text.startsWith('记住 ')) {
        final parts = text.substring(3).split('=');
        (b['memories'] as List).add({'key': parts[0], 'value': parts[1]});
        (b['messages'] as List).add({'role': 'user', 'text': text});
        (b['messages'] as List).add({'role': 'assistant', 'text': '已记住'});
        return {'notes': '已记住', 'rows': [], 'editable': [], 'conflicts': []};
      }
      if (text == '提出日程变更') {
        return {
          'notes': '已生成预览($reqScope#$reqEpoch)',
          'conflicts': [],
          'editable': [1],
          'rows': [
            {
              'id': 1,
              'kind': 'add',
              'after': {
                'type': 'event',
                'uid': 'new-synth',
                'title': '合成新增事项',
                'start': '2027-03-01T02:00:00Z',
                'end': '2027-03-01T03:00:00Z',
              },
            },
          ],
        };
      }
      (b['messages'] as List).add({'role': 'user', 'text': text});
      (b['messages'] as List).add({
        'role': 'assistant',
        'text': '回复:$reqScope:$text',
      });
      return {
        'notes': '回复:$reqScope:$text',
        'rows': [],
        'editable': [],
        'conflicts': [],
      };
    }
    if (op == 'workspace_proposal') {
      if (holdProposal != null) {
        final reply = await holdProposal!.future;
        holdProposal = null;
        return reply;
      }
      return {
        'proposal': {
          'entity': 'note',
          'action': 'create',
          'target': '',
          'title': '合成笔记',
          'detail': '正文',
          'date': '',
          'project': '',
        },
        'previous': null,
      };
    }
    if (op == 'workspace_receipt') {
      receipts.add((reqScope, Obj.from(body)));
      final b = _bucket(reqScope);
      b['workspaceVersion'] = (b['workspaceVersion'] as int) + 1;
      return {'version': b['workspaceVersion'], 'receipt': '已记录'};
    }
    throw StateError('unexpected op $op');
  }
}

Obj _accountWorkspace(String origin, String user, List<Obj> items) => {
  ...emptyCalendar(),
  'seq': items.isEmpty ? 0 : 10,
  'data': items.map(Obj.from).toList(),
  'cloud': {
    'origin': origin,
    'username': user,
    'revision': 1,
    'digest': '0',
    'seq': items.isEmpty ? 0 : 10,
  },
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('助手按下后工作区变化', () {
    const origin = 'https://one.example';
    const secret = '记住 甲偏好=甲值';
    const fresh = '记住 新偏好=新值';
    final a = _accountWorkspace(origin, 'alice', []);
    final b = _accountWorkspace(origin, 'bob', []);
    late _ScopedFakeAssistant api;
    late PaceState state;

    Future<void> open(WidgetTester t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(420, 860);
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      api = _ScopedFakeAssistant();
      await t.pumpWidget(
        PaceApp(initial: a, openAssistant: true, assistant: api),
      );
      await t.pumpAndSettle();
      state = t.state<PaceState>(find.byType(PaceHome));
      expect(api.scope, state.assistantScope);
      expect(find.text('默认'), findsOneWidget);
    }

    Future<void> enter(WidgetTester t, String text) async {
      await t.enterText(find.byType(TextField), text);
      await t.pumpAndSettle();
      expect(find.text(text), findsOneWidget);
    }

    Future<TestGesture> hold(WidgetTester t, Finder target) async {
      await t.ensureVisible(target);
      await t.pumpAndSettle();
      return t.startGesture(t.getCenter(target));
    }

    void switchTo(Obj next) =>
        state.publishWorkspaceForTest(next, switchProfile: true);

    void expectNoSend() {
      expect(api.previews, isEmpty);
      expect(api.receipts, isEmpty);
      for (final bucket in api.stores.values) {
        expect(bucket['messages'], isEmpty);
        expect(bucket['memories'], isEmpty);
      }
      expect(state.data, isEmpty);
      expect(state.notes, isEmpty);
    }

    testWidgets('跨资料授权对话迟到确认不能发送到另一账号', (t) async {
      await open(t);
      await enter(t, '结合项目甲和日程');
      await t.tap(find.byTooltip('发送'));
      await t.pumpAndSettle();
      final approve = t.widget<FilledButton>(find.widgetWithText(FilledButton, '允许本次查询')).onPressed!;
      expect(api.previews, isEmpty);
      switchTo(b);
      approve();
      await t.pumpAndSettle();
      expectNoSend();
      expect(api.scope, state.assistantScope);
    });

    for (final change in ['切到乙', '甲乙甲', '同账号整库拉取', '会话失效']) {
      testWidgets('$change，在下一帧前松手不提交旧草稿', (t) async {
        await open(t);
        await enter(t, secret);
        final oldEpoch = api.epoch;
        final press = await hold(t, find.byTooltip('发送'));
        switch (change) {
          case '切到乙':
            switchTo(b);
          case '甲乙甲':
            switchTo(b);
            switchTo(a);
          case '同账号整库拉取':
            state.publishWorkspaceForTest(state.workspace, pull: true);
          case '会话失效':
            state.invalidateSessionForTest();
        }
        expect(api.epoch, greaterThan(oldEpoch));
        // No pump: the old control can still receive the pointer-up.
        await press.up();
        await t.pumpAndSettle();
        expectNoSend();
        expect(find.textContaining('甲偏好'), findsNothing);
        await enter(t, fresh);
        await t.tap(find.byTooltip('发送'));
        await t.pumpAndSettle();
        expect(api.previews, [
          (state.assistantScope, state.identityEpoch, fresh),
        ]);
        expect(api.stores[api.scope]!['memories'], [
          {'key': '新偏好', 'value': '新值'},
        ]);
      });
    }

    testWidgets('切换完成后，旧的发送回调不能发送乙新输入的内容', (t) async {
      await open(t);
      await enter(t, secret);
      final oldSend =
          t
              .widget<IconButton>(
                find.widgetWithIcon(IconButton, Icons.arrow_upward_rounded),
              )
              .onPressed!;
      switchTo(b);
      await t.pumpAndSettle();
      await enter(t, fresh);
      oldSend();
      await t.pumpAndSettle();
      expectNoSend();
      expect(
        t.widget<TextField>(find.byType(TextField)).controller!.text,
        fresh,
      );
    });

    testWidgets('手指跨过重绘再松开，乙仍能自行发送', (t) async {
      await open(t);
      await enter(t, secret);
      final press = await hold(t, find.byTooltip('发送'));
      switchTo(b);
      await t.pumpAndSettle();
      await enter(t, fresh);
      await press.up();
      await t.pumpAndSettle();
      expectNoSend();
      expect(
        t.widget<TextField>(find.byType(TextField)).controller!.text,
        fresh,
      );
      await t.tap(find.byTooltip('发送'));
      await t.pumpAndSettle();
      expect(api.previews, [
        (state.assistantScope, state.identityEpoch, fresh),
      ]);
    });

    testWidgets('旧的本机新建笔记指令不能在乙的界面上要求确认', (t) async {
      await open(t);
      await enter(t, '新建笔记「甲的草稿」：合成正文');
      final press = await hold(t, find.byTooltip('发送'));
      switchTo(b);
      await press.up();
      await t.pumpAndSettle();
      expect(find.textContaining('甲的草稿'), findsNothing);
      expect(find.text('确认保存'), findsNothing);
      expectNoSend();
    });

    testWidgets('长期记忆的忘记按钮不能在乙的界面上弹出甲的键名', (t) async {
      await open(t);
      await enter(t, secret);
      await t.tap(find.byTooltip('发送'));
      await t.pumpAndSettle();
      final old = api.scope;
      await t.tap(find.byTooltip('长期记忆'));
      await t.pumpAndSettle();
      expect(find.text('甲偏好'), findsOneWidget);
      final press = await hold(t, find.byTooltip('忘记'));
      switchTo(b);
      await press.up();
      await t.pumpAndSettle();
      expect(find.textContaining('甲偏好'), findsNothing);
      expect(find.text('确认忘记'), findsNothing);
      expect(find.textContaining('本机内容已变化'), findsOneWidget);
      expect(api.stores[old]!['memories'], [
        {'key': '甲偏好', 'value': '甲值'},
      ]);
      expect(api.stores[api.scope]!['memories'], isEmpty);
    });

    testWidgets('核对删除项在切换后松手，不弹出甲的日程详情', (t) async {
      await open(t);
      final event = {
        'id': 1,
        't': '甲私有行程',
        'd': dayOf('2027-03-01'),
        's': 540,
        'e': 600,
        'rem': 15,
      };
      switchTo(_accountWorkspace(origin, 'alice', [event]));
      await t.pumpAndSettle();
      final reply = Completer<Obj>();
      api.holdPreview = reply;
      await enter(t, '预览删除');
      await t.tap(find.byTooltip('发送'));
      await t.pump();
      reply.complete({
        'notes': '请核对',
        'conflicts': [],
        'editable': [0],
        'rows': [
          {'id': 0, 'kind': 'delete', 'before': state.exportItems().single},
        ],
      });
      await t.pumpAndSettle();
      await t.tap(find.text('全选'));
      await t.pumpAndSettle();
      expect(find.textContaining('甲私有行程'), findsOneWidget);
      final press = await hold(t, find.text('核对删除项'));
      switchTo(
        _accountWorkspace(origin, 'bob', [
          {...event, 't': '乙行程'},
        ]),
      );
      await press.up();
      await t.pumpAndSettle();
      expect(find.textContaining('甲私有行程'), findsNothing);
      expect(find.text('确认删除'), findsNothing);
      expect(state.data.single['t'], '乙行程');
      expect(state.undo, isNull);
      expect(api.receipts, isEmpty);
    });

    testWidgets('旧的工作区菜单不能将甲草稿带入乙的指令框', (t) async {
      await open(t);
      await enter(t, secret);
      final onSelected =
          t
              .widget<PopupMenuButton<String>>(
                find.byWidgetPredicate(
                  (w) => w is PopupMenuButton<String> && w.tooltip == '更多',
                ),
              )
              .onSelected!;
      switchTo(b);
      onSelected('workspace');
      await t.pumpAndSettle();
      expect(find.text('发送指令'), findsNothing);
      expect(find.textContaining('甲偏好'), findsNothing);
      expectNoSend();
    });

    testWidgets('在甲按下的新对话按钮不会在乙弹出输入框', (t) async {
      await open(t);
      final press = await hold(t, find.byTooltip('新对话'));
      switchTo(b);
      await press.up();
      await t.pumpAndSettle();
      expect(find.text('对话名称'), findsNothing);
      expectNoSend();
    });

    for (final changeAccount in [false, true]) {
      testWidgets('旧预览的选择、取消和确认不会操作${changeAccount ? '乙' : '同账号'}的新预览', (
        t,
      ) async {
        await open(t);
        Future<void> preview() async {
          await t.enterText(find.byType(TextField), '提出日程变更');
          await t.pumpAndSettle();
          await t.tap(find.byTooltip('发送'));
          await t.pumpAndSettle();
          expect(find.text('已选 0 / 1'), findsOneWidget);
        }

        VoidCallback button(String text) =>
            t
                .widget<TextButton>(find.widgetWithText(TextButton, text))
                .onPressed!;

        await preview();
        final all = button('全选');
        final check =
            t
                .widget<CheckboxListTile>(find.byType(CheckboxListTile))
                .onChanged!;
        final cancel = button('取消');
        await t.tap(find.text('全选'));
        await t.pumpAndSettle();
        final submit =
            t
                .widget<FilledButton>(
                  find.widgetWithText(FilledButton, '确认写入日历'),
                )
                .onPressed!;

        if (changeAccount) {
          switchTo(b);
          await t.pumpAndSettle();
        }
        await preview();
        all();
        check(true);
        await t.pumpAndSettle();
        expect(find.text('已选 0 / 1'), findsOneWidget);
        await t.tap(find.text('全选'));
        await t.pumpAndSettle();
        submit();
        cancel();
        await t.pumpAndSettle();
        expect(state.data, isEmpty);
        expect(state.undo, isNull);
        expect(find.text('已选 1 / 1'), findsOneWidget);
        await t.tap(find.text('确认写入日历'));
        await t.pumpAndSettle();
        expect(state.data.single['t'], '合成新增事项');
      });
    }

    testWidgets('普通重绘期间按住再松手仍只发送一次', (t) async {
      await open(t);
      await enter(t, secret);
      final press = await hold(t, find.byTooltip('发送'));
      state.publishWorkspaceForTest(state.workspace);
      await t.pump();
      await press.up();
      await t.pumpAndSettle();
      expect(api.previews, [
        (state.assistantScope, state.identityEpoch, secret),
      ]);
      expect(api.stores[api.scope]!['memories'], [
        {'key': '甲偏好', 'value': '甲值'},
      ]);
    });
  });

  testWidgets('匿名->A->B->A 彻底隔离 UI、草稿、预览、历史记忆，旧历史须显式确认导入且保留原件', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(420, 860);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final backend = _ScopedFakeAssistant();
    backend.stores['local'] = {
      'current': '匿名旧会话',
      'conversations': ['默认', '匿名旧会话'],
      'messages': [
        {'role': 'assistant', 'text': '匿名本机旧消息'},
      ],
      'memories': [
        {'key': '匿名旧偏好', 'value': '清晨'},
      ],
      'workspaceVersion': 0,
    };

    await tester.pumpWidget(
      PaceApp(
        initial: emptyCalendar(),
        openAssistant: true,
        assistant: backend,
      ),
    );
    await tester.pumpAndSettle();
    final state = tester.state<PaceState>(find.byType(PaceHome));

    // Anonymous sees local history and enters an unsent draft.
    expect(find.text('匿名本机旧消息'), findsOneWidget);
    await tester.enterText(find.byType(TextField), '匿名未发送草稿');
    await tester.pump();
    expect(find.text('匿名未发送草稿'), findsOneWidget);

    // Switch local -> A (with identical empty schedule).
    final wsA = _accountWorkspace('https://one.example', 'alice', []);
    final scopeA = assistantScopeId('["https://one.example","alice"]');
    state.publishWorkspaceForTest(wsA, switchProfile: true);
    await tester.pumpAndSettle();

    // Draft and old messages are cleared; legacy data is NOT auto-imported.
    expect(find.text('匿名本机旧消息'), findsNothing);
    expect(find.text('匿名未发送草稿'), findsNothing);
    expect(find.textContaining('检测到本机保留有旧版助手历史'), findsOneWidget);
    expect(backend.scope, scopeA);

    // Cancel migration -> nothing imported, local stays untouched.
    await tester.tap(find.text('导入本机旧历史'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.text('匿名本机旧消息'), findsNothing);

    // Failed migration -> shows error, local stays untouched.
    backend.failMigrate = true;
    await tester.tap(find.text('导入本机旧历史'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认导入'));
    await tester.pumpAndSettle();
    expect(find.textContaining('模拟迁移写入失败'), findsOneWidget);
    backend.failMigrate = false;

    // Confirm migration -> A gets copy; local still preserves original.
    await tester.tap(find.text('导入本机旧历史'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认导入'));
    await tester.pumpAndSettle();
    expect(find.text('匿名本机旧消息'), findsOneWidget);

    // Add A-only message and switch A -> B.
    await tester.enterText(find.byType(TextField), '记住 A秘密=甲值');
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('发送'));
    await tester.pumpAndSettle();

    final wsB = _accountWorkspace('https://one.example', 'bob', []);
    final wsAOtherServer = _accountWorkspace(
      'https://two.example',
      'alice',
      [],
    );
    state.publishWorkspaceForTest(wsB, switchProfile: true);
    await tester.pumpAndSettle();
    expect(find.text('匿名本机旧消息'), findsNothing);
    expect(find.textContaining('A秘密'), findsNothing);

    // Same username on different server is isolated from A.
    state.publishWorkspaceForTest(wsAOtherServer, switchProfile: true);
    await tester.pumpAndSettle();
    expect(find.text('匿名本机旧消息'), findsNothing);
    expect(find.textContaining('A秘密'), findsNothing);

    // Switch back to A -> restores A's saved history.
    state.publishWorkspaceForTest(wsA, switchProfile: true);
    await tester.pumpAndSettle();
    expect(find.text('匿名本机旧消息'), findsOneWidget);

    // Model settings clearly indicate device-level shared credentials.
    await tester.tap(find.byTooltip('模型设置'));
    await tester.pumpAndSettle();
    expect(find.textContaining('跨步调账号共用'), findsOneWidget);
    await tester.tap(find.byIcon(Icons.close));
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('同 ID 同内容切换 B 后拦截待确认、撤销及离线笔记写入，并丢弃 A->B->A 迟到请求', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(420, 860);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final sharedEvent = {
      'id': 1,
      't': '相同标题日程',
      'd': dayOf('2027-03-01'),
      's': 540,
      'e': 600,
      'rem': 15,
    };
    final wsA = _accountWorkspace('https://one.example', 'alice', [
      sharedEvent,
    ]);
    final wsB = _accountWorkspace('https://one.example', 'bob', [sharedEvent]);
    final backend = _ScopedFakeAssistant();

    await tester.pumpWidget(
      PaceApp(initial: wsA, openAssistant: true, assistant: backend),
    );
    await tester.pumpAndSettle();
    final state = tester.state<PaceState>(find.byType(PaceHome));

    // 1. Late-arriving A response across A -> B -> A must be discarded.
    final lateReply = Completer<Obj>();
    backend.holdPreview = lateReply;
    await tester.enterText(find.byType(TextField), '发给A的慢请求');
    await tester.pump();
    await tester.tap(find.byTooltip('发送'));
    await tester.pump();

    state.publishWorkspaceForTest(wsB, switchProfile: true);
    await tester.pumpAndSettle();
    state.publishWorkspaceForTest(wsA, switchProfile: true);
    await tester.pumpAndSettle();

    lateReply.complete({
      'notes': 'A旧迟到回复绝不可见',
      'conflicts': [],
      'editable': [1],
      'rows': [
        {
          'id': 1,
          'kind': 'add',
          'after': {
            'type': 'event',
            'uid': 'stale-1',
            'title': '迟到误写事项',
            'start': '2027-03-01T04:00:00Z',
            'end': '2027-03-01T05:00:00Z',
          },
        },
      ],
    });
    await tester.pumpAndSettle();
    expect(find.textContaining('A旧迟到回复绝不可见'), findsNothing);
    expect(find.text('日程预览'), findsNothing);
    expect(state.data.length, 1);

    // 2. Identical schedule A -> B invalidates offline localWrite confirmation.
    await tester.enterText(find.byType(TextField), '新建笔记「跨账号拦截」：测试正文');
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('发送'));
    await tester.pumpAndSettle();
    expect(find.text('确认保存'), findsOneWidget);

    // Switch to B (which has byte-for-byte identical data & empty notes!).
    state.publishWorkspaceForTest(wsB, switchProfile: true);
    await tester.pumpAndSettle();
    expect(find.text('确认保存'), findsNothing);
    expect(find.textContaining('跨账号拦截'), findsNothing);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    expect(state.notes, isEmpty);
    expect(backend.receipts, isEmpty);

    // 3. Pending preview + undo in A are cleared on switch to identical B and on signOut/session expiry.
    state.publishWorkspaceForTest(wsA, switchProfile: true);
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '提出日程变更');
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('发送'));
    await tester.pumpAndSettle();
    expect(find.text('日程预览'), findsOneWidget);

    // Simulate session expiry / sign-out invalidating active preview.
    state.invalidateSessionForTest();
    await tester.pumpAndSettle();
    expect(find.text('日程预览'), findsNothing);

    await tester.pumpWidget(const SizedBox());
  });

  for (final beforeRead in [true, false]) {
    testWidgets(
      '手机日历${beforeRead ? "发起读取前" : "异步读取期间"}切换账号，即便两账号日程均为空也不写入新账号',
      (tester) async {
        int snapshots = 0;
        const channel = MethodChannel('pace/device_calendar');
        final snapshotHold = Completer<Map<String, dynamic>>();
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, (call) async {
              switch (call.method) {
                case 'permission':
                  return true;
                case 'calendars':
                  return [
                    {'key': 'cal-1', 'label': '合成日历', 'writable': true},
                  ];
                case 'snapshot':
                  snapshots++;
                  return snapshotHold.future;
                default:
                  throw PlatformException(code: 'unexpected');
              }
            });
        addTearDown(
          () => TestDefaultBinaryMessengerBinding
              .instance
              .defaultBinaryMessenger
              .setMockMethodCallHandler(channel, null),
        );

        final wsA = _accountWorkspace('https://one.example', 'alice', []);
        final wsB = _accountWorkspace('https://one.example', 'bob', []);
        await tester.pumpWidget(PaceApp(initial: wsA));
        final state = tester.state<PaceState>(find.byType(PaceHome));
        state.openDeviceCalendar();
        await tester.pumpAndSettle();

        if (beforeRead) {
          state.publishWorkspaceForTest(wsB, switchProfile: true);
          await tester.pump();
        }
        if (!beforeRead || find.text('读取并同步').evaluate().isNotEmpty) {
          await tester.tap(find.text('读取并同步'));
          await tester.pump();
        }
        if (!beforeRead) {
          state.publishWorkspaceForTest(wsB, switchProfile: true);
          await tester.pump();
        }

        final start = DateTime(2027, 3, 1, 9).millisecondsSinceEpoch;
        snapshotHold.complete({
          'events': [
            {
              'id': '99',
              'title': '不应导入B的手机日程',
              'start': start,
              'end': start + 3600000,
              'location': '',
              'marker': '',
            },
          ],
          'skipped': 0,
          'skippedIdentities': <Obj>[],
        });
        await tester.pumpAndSettle();

        expect(state.data, isEmpty);
        expect(snapshots, beforeRead ? 0 : 1);
        expect(state.deviceCalendars, isEmpty);
        expect(find.textContaining('本机内容已变化'), findsOneWidget);
        await tester.pumpWidget(const SizedBox());
      },
    );
  }

  testWidgets('已保存的整批和单项撤回操作都不能带到同内容账号', (tester) async {
    final wsA = _accountWorkspace('https://one.example', 'alice', []);
    final backend = _ScopedFakeAssistant();
    await tester.pumpWidget(
      PaceApp(initial: wsA, openAssistant: true, assistant: backend),
    );
    await tester.pumpAndSettle();
    final state = tester.state<PaceState>(find.byType(PaceHome));
    Future<void> tap(Finder f) async {
      await tester.ensureVisible(f);
      await tester.tap(f);
      await tester.pumpAndSettle();
    }

    await tester.enterText(find.byType(TextField), '提出日程变更');
    await tester.pumpAndSettle();
    await tap(find.byTooltip('发送'));
    expect(find.text('日程预览'), findsOneWidget);
    await tap(find.byType(Checkbox));
    await tap(find.text('确认写入日历'));
    expect(state.data.single['t'], '合成新增事项');
    expect(find.text('撤回此项'), findsOneWidget);
    final undoOne =
        tester
            .widget<TextButton>(find.widgetWithText(TextButton, '撤回此项'))
            .onPressed!;
    final undoBatch =
        tester.widget<SnackBarAction>(find.byType(SnackBarAction)).onPressed;
    final wsB = _accountWorkspace('https://one.example', 'bob', state.data);
    state.publishWorkspaceForTest(wsB, switchProfile: true);
    await tester.pumpAndSettle();
    expect(find.text('撤回此项'), findsNothing);
    expect(find.byType(SnackBarAction), findsNothing);
    // Even if the framework delivers a previously queued tap after switching.
    undoOne();
    undoBatch();
    await tester.pumpAndSettle();
    expect(state.data.single['t'], '合成新增事项');
    expect(state.undo, isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('保留本地日历但无有效会话时不显示账号助手历史', (tester) async {
    final dir = Directory.systemTemp.createTempSync('pace-signed-out-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final ws = _accountWorkspace('https://one.example', 'alice', []);
    final fake = _ScopedFakeAssistant();
    final account = assistantScopeId('["https://one.example","alice"]');
    (fake._bucket(account)['messages'] as List).add({
      'role': 'assistant',
      'text': '甲的合成历史',
    });
    await tester.pumpWidget(
      PaceApp(
        initial: ws,
        store: File('${dir.path}/pace-v1.json'),
        openAssistant: true,
        assistant: fake,
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('请重新登录此账号'), findsOneWidget);
    expect(find.text('甲的合成历史'), findsNothing);
    final state = tester.state<PaceState>(find.byType(PaceHome));
    expect(state.cloudBinding?['username'], 'alice');
    state.publishWorkspaceForTest(emptyCalendar(), switchProfile: true);
    await tester.pumpAndSettle();
    expect(find.textContaining('请重新登录此账号'), findsNothing);
    expect(find.text('甲的合成历史'), findsNothing);
    expect(fake.scope, 'local');
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('同一账号整库拉取即便内容相同也不能复用待确认的操作', (tester) async {
    final initial = _accountWorkspace('https://one.example', 'alice', []);
    await tester.pumpWidget(PaceApp(initial: initial));
    final state = tester.state<PaceState>(find.byType(PaceHome));
    final action = state.localAction('新建笔记「拉取前」：内容')!;
    state.publishWorkspaceForTest(state.workspace, pull: true);
    expect(await action.commit!(), contains('失效'));
    expect(state.notes, isEmpty);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('saveLocalChange 排队落盘期间换账号不得写出上一账号快照', (tester) async {
    final dir = Directory.systemTemp.createTempSync('pace-queue-scope-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final store = File('${dir.path}/pace-v1.json');
    final wsA = _accountWorkspace('https://one.example', 'alice', []);
    final wsB = _accountWorkspace('https://one.example', 'bob', []);
    await tester.pumpWidget(PaceApp(initial: wsA, store: store));
    final state = tester.state<PaceState>(find.byType(PaceHome));
    final wait = Completer<void>();
    state.saving = wait.future;
    final cmd = state.localAction('新建笔记「A排队写」：内容')!;
    final done = cmd.commit!();
    await tester.pump();
    expect(state.notes, hasLength(1));
    state.publishWorkspaceForTest(wsB, switchProfile: true);
    wait.complete();
    await tester.pumpAndSettle();
    await done;
    expect(state.notes, isEmpty);
    expect(store.existsSync(), isFalse);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('saveLocalChange 执行前切换账号时不会误写或回滚到新账号', (tester) async {
    final dir = Directory.systemTemp.createTempSync('pace-save-scope-');
    addTearDown(() {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });
    final store = File('${dir.path}/pace-v1.json');
    final wsA = _accountWorkspace('https://one.example', 'alice', []);
    final wsB = _accountWorkspace('https://one.example', 'bob', []);
    await tester.pumpWidget(PaceApp(initial: wsA, store: store));
    final state = tester.state<PaceState>(find.byType(PaceHome));

    // Create a localWrite action in A, switch to identical B, then try executing.
    final action = state.localAction('新建笔记「A专属」：内容')!;
    state.publishWorkspaceForTest(wsB, switchProfile: true);
    await tester.pumpAndSettle();
    final msg = await action.commit!();
    expect(msg, contains('失效'));
    expect(state.notes, isEmpty);
    await tester.pumpWidget(const SizedBox());
  });
}
