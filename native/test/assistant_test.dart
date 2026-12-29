import 'dart:io';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';

class _Service implements AssistantClient {
  int requests = 0;
  @override
  Future<Obj> request(String op, Obj body) async {
    if (op == 'provider_get')
      return {
        'provider': 'chatgpt',
        'chatgpt': 'ready',
        'model': '',
        'baseUrl': '',
        'hasKey': false,
      };
    if (op == 'provider_set') {
      expect(body['provider'], 'custom');
      expect(body['model'], 'local-test');
      expect(body['apiKey'], 'fake-key');
      expect(body['protocol'], 'responses');
      return {
        'provider': 'custom',
        'model': 'local-test',
        'protocol': body['protocol'],
        'baseUrl': body['baseUrl'],
        'hasKey': true,
        'chatgpt': 'ready',
      };
    }
    if (op == 'assistant_state')
      return {
        'current': '学习计划',
        'conversations': ['学习计划', '日常'],
        'messages': [
          {'role': 'assistant', 'text': '上次讨论了复习计划。'},
        ],
        'memories': [
          {'key': '阅读偏好', 'value': '早上'},
        ],
      };
    expect(op, 'assistant_preview');
    requests++;
    return {
      'notes': '这段时间有空。',
      'conflicts': [],
      'editable': [1],
      'rows': [
        {
          'id': 1,
          'kind': 'add',
          'after': {
            'type': 'event',
            'uid': 'new1',
            'title': '读书',
            'start': '2027-03-01T02:00:00Z',
            'end': '2027-03-01T03:00:00Z',
          },
        },
      ],
    };
  }
}

void main() {
  test('发布包内置助手通过进程管道启动、跨重启读回记忆且密钥不回显', () async {
    final folder = await Directory.systemTemp.createTemp('pace-local-');
    addTearDown(() => folder.delete(recursive: true));
    LocalAssistantClient start() => LocalAssistantClient(
      folder.path,
      executable:
          File('release/Windows/assistant/pace-assistant.exe').absolute.path,
    );
    final first = start();
    try {
      final config = await first.request('provider_get', {});
      expect(config['chatgpt'], isIn(['missing', 'ready', 'login', 'api_key']));
      final saved = await first.request('provider_set', {
        'provider': 'custom',
        'baseUrl': 'https://example.org/v1',
        'model': 'test',
        'apiKey': 'dummy-test-key',
      });
      expect(saved['hasKey'], isTrue);
      expect(jsonEncode(saved), isNot(contains('dummy-test-key')));
      for (final text in ['记住 测试习惯=下午', '新对话 本机']) {
        await first.request('assistant_preview', {
          'text': text,
          'group': '',
          'range': null,
          'previous': null,
          'events': [],
        });
      }
    } finally {
      await first.close();
    }
    final second = start();
    try {
      final state = await second.request('assistant_state', {});
      expect(state['current'], '本机');
      expect(state['memories'], [
        {'key': '测试习惯', 'value': '下午'},
      ]);
      expect((await second.request('provider_get', {}))['model'], 'test');
    } finally {
      await second.close();
    }
  }, skip: Platform.environment['PACE_PACKAGED'] != '1');
  testWidgets('无需配对恢复会话和记忆，预览须勾选确认，日历变化使预览失效', (t) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(390, 820);
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    final service = _Service();
    await t.pumpWidget(
      PaceApp(
        initial: emptyCalendar(),
        openAssistant: true,
        assistant: service,
      ),
    );
    await t.pumpAndSettle();
    final s = t.state<PaceState>(find.byType(PaceHome));

    Future<void> tap(Finder finder) async {
      await t.tap(finder);
      await t.pumpAndSettle();
    }

    expect(find.text('电脑端配对码'), findsNothing);
    expect(find.text('ChatGPT 订阅'), findsOneWidget);
    await tap(find.byTooltip('模型设置'));
    await tap(find.text('自定义 API'));
    await tap(find.text('Chat Completions'));
    await tap(find.text('Responses').last);
    final fields = find.descendant(
      of: find.byType(SafeArea),
      matching: find.byType(TextField),
    );
    await t.enterText(
      fields.at(fields.evaluate().length - 3),
      'https://example.org/v1',
    );
    await t.enterText(fields.at(fields.evaluate().length - 2), 'local-test');
    await tap(find.text('保存设置'));
    expect(find.textContaining('请输入该地址'), findsOneWidget);
    expect(t.widget<TextField>(fields.last).obscureText, isTrue);
    await t.enterText(fields.last, 'fake-key');
    await tap(find.text('保存设置'));
    expect(find.text('local-test'), findsOneWidget);
    expect(find.text('学习计划'), findsOneWidget);
    expect(find.text('上次讨论了复习计划。'), findsOneWidget);
    await tap(find.byTooltip('长期记忆'));
    expect(find.text('阅读偏好'), findsOneWidget);
    await tap(find.byIcon(Icons.close));
    expect(service.requests, 0);
    for (final stale in [true, false]) {
      await t.enterText(find.byType(TextField), '安排一次读书');
      await t.pumpAndSettle();
      await tap(find.byTooltip('发送'));
      expect(find.text('日程预览'), findsOneWidget);
      expect(
        t
            .widget<FilledButton>(find.widgetWithText(FilledButton, '确认写入日历'))
            .onPressed,
        isNull,
      );
      await tap(find.byType(Checkbox));
      expect(s.data, isEmpty);
      if (stale) s.data.add({...s.fresh(), 'id': ++s.seq, 't': '刚添加的事项'});
      await tap(find.text('确认写入日历'));
      if (stale) {
        expect(find.textContaining('日历已变化'), findsOneWidget);
        expect(s.data.single['t'], '刚添加的事项');
        s.data.clear();
      }
    }
    expect(service.requests, 2);
    expect(s.data.single['t'], '读书');
    expect(s.data.single['s'], 600);
    expect(find.text('确认写入日历'), findsNothing);
    await t.pumpWidget(const SizedBox());
  });
}
