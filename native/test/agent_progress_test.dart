import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';

class ProgressService implements AgentProgressClient {
  final result = Completer<Obj>();
  void Function(String, int)? announce;
  Obj? requestBody;

  @override
  Future<Obj> request(String op, Obj body) async {
    if (op == 'provider_get') {
      return {'provider': 'custom', 'model': '合成', 'hasKey': false};
    }
    if (op == 'assistant_state') {
      return {'current': '默认', 'conversations': ['默认'], 'messages': [], 'memories': [], 'agentRegistry': 1};
    }
    throw StateError(op);
  }

  @override
  Future<Obj> requestWithProgress(
    String op, Obj body, void Function(String, int) onProgress,
  ) {
    expect(op, 'assistant_preview');
    requestBody = body;
    announce = onProgress;
    onProgress('thinking', 1);
    return result.future;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('模型等待、补查、纠错、预览待确认都是真实阶段，不提前写入', (t) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(390, 820);
    addTearDown(t.view.resetDevicePixelRatio);
    addTearDown(t.view.resetPhysicalSize);
    final service = ProgressService();
    await t.pumpWidget(PaceApp(initial: emptyCalendar(), openAssistant: true, assistant: service));
    await t.pumpAndSettle();
    final state = t.state<PaceState>(find.byType(PaceHome));
    await t.enterText(find.byType(TextField), '安排读书');
    await t.pumpAndSettle();
    await t.tap(find.byTooltip('发送'));
    await t.pump();
    expect(find.textContaining('正在思考'), findsOneWidget);
    expect(state.data, isEmpty);
    service.announce!('reading', 1);
    await t.pump();
    expect(find.textContaining('正在查询日程和任务'), findsOneWidget);
    service.announce!('retrying', 2);
    await t.pump();
    expect(find.textContaining('工具未通过核对'), findsOneWidget);
    expect(find.textContaining('第 2 轮'), findsOneWidget);
    service.result.complete({
      'notes': '已生成待核对预览。',
      'rows': [
        {'id': 0, 'kind': 'add', 'after': {'uid': 'synthetic', 'type': 'event', 'title': '读书',
          'start': '2027-03-01T02:00:00Z', 'end': '2027-03-01T03:00:00Z'}},
      ],
      'editable': [0], 'conflicts': [],
      'agent_metrics': {'elapsedMs': 1800, 'calls': [
        {'step': 1, 'elapsedMs': 1000, 'usage': {'inputTokens': 100, 'cachedInputTokens': 0, 'cacheCreationInputTokens': 90, 'uncachedInputTokens': 10}},
        {'step': 2, 'elapsedMs': 800, 'usage': null},
      ]},
    });
    await t.pumpAndSettle();
    expect(find.text('等待你确认 · 尚未写入'), findsOneWidget);
    await t.ensureVisible(find.text('本轮执行 · 2 轮 · 1.8 秒'));
    await t.tap(find.text('本轮执行 · 2 轮 · 1.8 秒'));
    await t.pumpAndSettle();
    expect(find.textContaining('输入缓存命中 0 token'), findsOneWidget);
    expect(find.textContaining('缓存写入 90 / 非缓存输入 10 token'), findsOneWidget);
    expect(find.textContaining('总输入 100 / 输出 未报告'), findsOneWidget);
    expect(find.textContaining('占总输入 0.0%'), findsOneWidget);
    expect(find.textContaining('总输入 未报告'), findsOneWidget);
    expect(find.textContaining('输入缓存命中 未报告 token'), findsOneWidget);
    await t.tap(find.text('关闭'));
    await t.pumpAndSettle();
    expect(find.textContaining('工具未通过核对'), findsNothing);
    expect(state.data, isEmpty);
    expect(t.widget<FilledButton>(find.widgetWithText(FilledButton, '确认写入日历')).onPressed, isNull);
    // A delayed callback cannot reanimate a completed turn.
    service.announce!('thinking', 3);
    await t.pump();
    expect(find.textContaining('正在思考'), findsNothing);
  });

  testWidgets('停止等待立即恢复草稿，迟到结果不得成为待确认预览', (t) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(390, 820);
    addTearDown(t.view.resetDevicePixelRatio);
    addTearDown(t.view.resetPhysicalSize);
    final service = ProgressService();
    await t.pumpWidget(PaceApp(initial: emptyCalendar(), openAssistant: true, assistant: service));
    await t.pumpAndSettle();
    await t.enterText(find.byType(TextField), '安排读书');
    await t.pumpAndSettle();
    await t.tap(find.byTooltip('发送'));
    await t.pump();
    expect(find.byTooltip('停止等待'), findsOneWidget);
    await t.tap(find.byTooltip('停止等待'));
    await t.pumpAndSettle();
    expect(find.textContaining('已停止等待'), findsOneWidget);
    expect(t.widget<TextField>(find.byType(TextField)).controller!.text, '安排读书');
    service.announce!('reading', 2);
    service.result.complete({
      'notes': '迟到的合成预览', 'rows': [
        {'id': 0, 'kind': 'add', 'after': {'uid': 'late', 'type': 'event', 'title': '读书',
          'start': '2027-03-01T02:00:00Z', 'end': '2027-03-01T03:00:00Z'}},
      ], 'editable': [0], 'conflicts': [],
    });
    await t.pumpAndSettle();
    expect(find.text('迟到的合成预览'), findsNothing);
    expect(find.text('日程预览'), findsNothing);
    expect(t.state<PaceState>(find.byType(PaceHome)).data, isEmpty);
  });

  testWidgets('跨资料查询停止后迟到预览和进度不能生效', (t) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(390, 820);
    addTearDown(t.view.resetDevicePixelRatio);
    addTearDown(t.view.resetPhysicalSize);
    final service = ProgressService();
    await t.pumpWidget(
      PaceApp(
        initial: emptyCalendar(),
        openAssistant: true,
        assistant: service,
      ),
    );
    await t.pumpAndSettle();
    const request = '结合笔记和日程给我规划';
    await t.enterText(find.byType(TextField), request);
    await t.pumpAndSettle();
    await t.tap(find.byTooltip('发送'));
    await t.pumpAndSettle();
    expect(find.text('允许助手按需查询资料？'), findsOneWidget);
    expect(service.requestBody, isNull);
    await t.tap(find.text('允许本次查询'));
    await t.pump();
    expect(service.requestBody!['workspace'], {
      'note': [],
      'project': [],
      'countdown': [],
    });
    service.announce!('reading_workspace', 2);
    await t.pump();
    expect(find.textContaining('正在查询相关资料'), findsOneWidget);
    await t.tap(find.byTooltip('停止等待'));
    await t.pumpAndSettle();
    service.announce!('reading_workspace', 3);
    service.result.complete({
      'notes': 'PRIVATE_LATE_RESULT',
      'rows': [
        {
          'id': 0,
          'kind': 'add',
          'after': {
            'uid': 'late',
            'type': 'event',
            'title': '迟到',
            'start': '2027-03-01T02:00:00Z',
            'end': '2027-03-01T03:00:00Z',
          },
        },
      ],
      'editable': [0],
      'conflicts': [],
    });
    await t.pumpAndSettle();
    expect(find.textContaining('PRIVATE_LATE_RESULT'), findsNothing);
    expect(find.textContaining('正在查询相关资料'), findsNothing);
    expect(
      t.widget<TextField>(find.byType(TextField)).controller!.text,
      request,
    );
    expect(t.state<PaceState>(find.byType(PaceHome)).data, isEmpty);
  });

  testWidgets('跨资料预览后元数据变更，确认时拒绝旧预览', (t) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(390, 820);
    addTearDown(t.view.resetDevicePixelRatio);
    addTearDown(t.view.resetPhysicalSize);
    final service = ProgressService();
    await t.pumpWidget(PaceApp(initial: emptyCalendar(), openAssistant: true, assistant: service));
    await t.pumpAndSettle();
    final app = t.state<PaceState>(find.byType(PaceHome));
    app.projects.add({'idx': 1, 'name': '项目甲'});
    await t.enterText(find.byType(TextField), '结合项目甲和日程给我规划');
    await t.pumpAndSettle();
    await t.tap(find.byTooltip('发送'));
    await t.pumpAndSettle();
    await t.tap(find.text('允许本次查询'));
    await t.pump();
    service.result.complete({'notes':'待核对预览', 'rows': [
      {'id':0,'kind':'add','after':{'uid':'preview','title':'待核对事项','type':'event',
        'start':'2027-03-01T02:00:00Z','end':'2027-03-01T03:00:00Z'}}
    ], 'editable':[0], 'conflicts':[]});
    await t.pumpAndSettle();
    expect(find.text('等待你确认 · 尚未写入'), findsOneWidget);
    app.projects.single['name'] = '项目乙';
    await t.ensureVisible(find.byType(CheckboxListTile));
    await t.tap(find.byType(CheckboxListTile));
    await t.pumpAndSettle();
    await t.ensureVisible(find.text('确认写入日历'));
    await t.tap(find.text('确认写入日历'));
    await t.pumpAndSettle();
    expect(find.textContaining('查询资料已变化'), findsOneWidget);
    expect(app.data, isEmpty);
  });

  test('停止当前 native run 发送精确作用域 token，新请求不等待旧响应', () async {
    const channel = MethodChannel('pace/test_agent_stop');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final started = Completer<Obj>(), done = Completer<Obj>(), cancelled = Completer<Obj>();
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'set_scope') return true;
      if (call.method == 'cancel_agent') {
        cancelled.complete(Obj.from(call.arguments as Map));
        return true;
      }
      final args = Obj.from(call.arguments as Map);
      if (args['op'] == 'assistant_preview') {
        started.complete(args);
        return done.future;
      }
      return {'notes': 'new'};
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final client = LocalAssistantClient('', platformChannel: channel);
    final scope = assistantScopeId('stop-test');
    await client.switchScope(scope, 3);
    final old = expectLater(client.requestWithProgress('assistant_preview', {}, (_, __) {}), throwsFormatException);
    final wire = await started.future;
    await client.stopAgent();
    final token = await cancelled.future;
    expect(token, {'runId': wire['runId'], 'scope': scope, 'epoch': 3});
    final next = await client.request('assistant_state', {}).timeout(const Duration(seconds: 2));
    expect(next['notes'], 'new');
    done.complete({'notes': 'stopped'});
    await old;
    await client.close();
  });

  test('native progress is scoped by run, epoch, account: late events are dropped', () async {
    const channel = MethodChannel('pace/test_agent_progress');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final firstStarted = Completer<Obj>(), secondStarted = Completer<Obj>();
    final firstDone = Completer<Obj>(), secondDone = Completer<Obj>();
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'set_scope') return true;
      final args = Obj.from(call.arguments as Map);
      if (args['epoch'] == 1) {
        firstStarted.complete(args);
        return firstDone.future;
      }
      secondStarted.complete(args);
      return secondDone.future;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final client = LocalAssistantClient('', platformChannel: channel);
    final a = assistantScopeId('assistant-agent-a'), b = assistantScopeId('assistant-agent-b');
    final emitted = <String>[];
    Future<void> signal(Obj base, String phase, int step) async {
      final data = {'runId': base['runId'], 'scope': base['scope'], 'epoch': base['epoch'], 'phase': phase, 'step': step};
      await messenger.handlePlatformMessage(channel.name,
        const StandardMethodCodec().encodeMethodCall(MethodCall('agent_progress', data)), (_) {});
    }
    await client.switchScope(a, 1);
    final first = expectLater(client.requestWithProgress('assistant_preview', {},
      (phase, step) => emitted.add('A:$phase:$step')), throwsFormatException);
    final old = await firstStarted.future;
    await signal(old, 'reading_workspace', 1);
    await client.switchScope(b, 2);
    final newer = client.requestWithProgress('assistant_preview', {},
      (phase, step) => emitted.add('B:$phase:$step'));
    final current = await secondStarted.future;
    await signal(old, 'reading_workspace', 2);
    await signal(current, 'reasoning-not-a-registered-phase', 2);
    await signal(current, 'retrying', 2);
    firstDone.complete({'notes': 'old'});
    await first;
    await signal(current, 'validating', 3);
    secondDone.complete({'notes': 'new'});
    expect((await newer)['notes'], 'new');
    expect(emitted, ['A:reading_workspace:1', 'B:retrying:2', 'B:validating:3']);
    await client.close();
  });

  test('Windows stop abandons a waiting helper and opens a clean next pipe', () async {
    final python = Platform.environment['PACE_PYTHON']!;
    final folder = await Directory.systemTemp.createTemp('pace-agent-stop-pipe-');
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final received = Completer<void>(), finish = Completer<void>();
    final client = LocalAssistantClient(folder.path, executable: python,
      baseArguments: const ['-X', 'utf8', '-B', '-m', 'pace.embedded'],
      workingDirectory: Directory.current.parent.path);
    addTearDown(() async {
      if (!finish.isCompleted) finish.complete();
      await client.close();
      await server.close(force: true);
      await folder.delete(recursive: true);
    });
    server.listen((req) async {
      await utf8.decoder.bind(req).join();
      received.complete();
      await finish.future;
      try {
        req.response.write(jsonEncode({'choices': [{'message': {'content': '迟到'}}]}));
        await req.response.close();
      } catch (_) {
        // The helper may already have disconnected.
      }
    });
    await client.request('provider_set', {
      'provider': 'custom', 'baseUrl': 'http://127.0.0.1:${server.port}/v1',
      'model': 'synthetic', 'apiKey': '', 'protocol': 'chat_completions',
    });
    final old = expectLater(client.requestWithProgress('assistant_preview', {
      'text': '查询日程', 'group': '', 'events': [], 'previous': null, 'range': null,
    }, (_, __) {}), throwsFormatException);
    await received.future.timeout(const Duration(seconds: 5));
    await client.stopAgent();
    await old.timeout(const Duration(seconds: 5));
    final state = await client.request('assistant_state', {}).timeout(const Duration(seconds: 5));
    expect(state['messages'], isEmpty);
    finish.complete();
  }, skip: (Platform.environment['PACE_PYTHON'] ?? '').isEmpty);

  test('Windows pipe forwards real assistant helper progress with loopback model', () async {
    final python = Platform.environment['PACE_PYTHON']!;
    final folder = await Directory.systemTemp.createTemp('pace-agent-pipe-');
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final client = LocalAssistantClient(folder.path, executable: python,
      baseArguments: const ['-X', 'utf8', '-B', '-m', 'pace.embedded'],
      workingDirectory: Directory.current.parent.path);
    addTearDown(() async {
      await client.close();
      await server.close(force: true);
      await folder.delete(recursive: true);
    });
    var calls = 0;
    server.listen((req) async {
      await utf8.decoder.bind(req).join();
      calls++;
      req.response.headers.contentType = ContentType.json;
      final message = calls == 1 ? {
        'tool_calls': [{
          'id': 'q', 'type': 'function',
          'function': {'name': 'calendar_step', 'arguments': jsonEncode({
            'notes': '', 'changes': [], 'query_again': {'first': '2027-01-01', 'last': '2027-01-01'},
          })},
        }],
      } : {'content': '元旦没有日程。'};
      req.response.write(jsonEncode({'choices': [{'message': message}]}));
      await req.response.close();
    });
    final saved = await client.request('provider_set', {
      'provider': 'custom', 'baseUrl': 'http://127.0.0.1:${server.port}/v1',
      'model': 'synthetic', 'apiKey': '', 'protocol': 'chat_completions',
    });
    expect(saved['protocol'], 'chat_completions');
    final emitted = <String>[];
    final result = await client.requestWithProgress('assistant_preview', {
      'text': '查询2027年1月1日的日程', 'group': '', 'events': [], 'previous': null, 'range': null,
    }, (phase, step) => emitted.add('$phase:$step'));
    expect(calls, 2);
    expect(emitted, ['thinking:1', 'reading:1', 'planning:2']);
    expect(result['editable'], isEmpty);
    final state = await client.request('assistant_state', {});
    expect(state['messages'], isNotEmpty);
  }, skip: (Platform.environment['PACE_PYTHON'] ?? '').isEmpty);
}
