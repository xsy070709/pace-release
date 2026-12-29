import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('Android 通道未确认身份不发送正文，切换后新账号不等待旧模型请求', () async {
    const channel = MethodChannel('pace/test_scoped_assistant');
    final messages = <String>[];
    var available = false;
    final sent = Completer<void>();
    final old = Completer<Obj>();
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'set_scope') {
        if (!available) throw PlatformException(code: 'unavailable');
        return true;
      }
      final scope = call.arguments['scope'] as String;
      messages.add(scope);
      if (call.arguments['epoch'] == 1) {
        sent.complete();
        return old.future;
      }
      return {'active': scope};
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final client = LocalAssistantClient('', platformChannel: channel);
    final a = assistantScopeId('alice'), b = assistantScopeId('bob');
    await client.switchScope(a, 1);
    await expectLater(
      client.request('assistant_preview', {'text': '合成'}),
      throwsFormatException,
    );
    expect(messages, isEmpty);
    available = true;
    final response = expectLater(
      client.request('assistant_state', {}),
      throwsFormatException,
    );
    await sent.future;
    await client.switchScope(b, 2);
    final next = await client
        .request('assistant_state', {})
        .timeout(const Duration(seconds: 3));
    expect(next['active'], b);
    old.complete({'active': a});
    await response;
    expect(messages, [a, b]);
    await client.close();
  });
  test(
    'assistantScopeId produces safe stable hashes without leaking account text',
    () {
      expect(assistantScopeId('local'), 'local');
      final a1 = assistantScopeId('["https://one.example","alice"]');
      final a2 = assistantScopeId('["https://two.example","alice"]');
      final b1 = assistantScopeId('["https://one.example","bob"]');
      expect(a1, matches(RegExp(r'^acct_[0-9a-f]{32}$')));
      expect(a2, matches(RegExp(r'^acct_[0-9a-f]{32}$')));
      expect(b1, matches(RegExp(r'^acct_[0-9a-f]{32}$')));
      expect({a1, a2, b1}.length, 3);
      for (final scope in [a1, a2, b1]) {
        expect(scope, isNot(contains('alice')));
        expect(scope, isNot(contains('bob')));
        expect(scope, isNot(contains('example')));
      }
    },
  );

  test(
    'Windows LocalAssistantClient isolates real subprocesses and databases across local -> A -> B -> A',
    () async {
      final python = Platform.environment['PACE_PYTHON'];
      if (python == null || python.isEmpty) return;
      final dir = await Directory.systemTemp.createTemp('pace-win-iso-');
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });
      final repoRoot = Directory.current.parent.path;
      final scopeA = assistantScopeId('["https://s1.example","alice"]');
      final scopeB = assistantScopeId('["https://s1.example","bob"]');

      LocalAssistantClient createClient() => LocalAssistantClient(
        dir.path,
        executable: python,
        baseArguments: const ['-X', 'utf8', '-B', '-m', 'pace.embedded'],
        workingDirectory: repoRoot,
      );

      final client = createClient();
      try {
        await client.switchScope('local', 0);
        await client.request('assistant_preview', {
          'text': '记住 本机旧值=匿名内容',
          'group': '',
          'events': [],
          'previous': null,
          'range': null,
        });

        await client.switchScope(scopeA, 1);
        final aInitial = await client.request('assistant_state', {});
        expect(aInitial['memories'], isEmpty);
        expect(aInitial['legacyAvailable'], isTrue);
        await client.request('assistant_preview', {
          'text': '记住 甲偏好=周三上午',
          'group': '',
          'events': [],
          'previous': null,
          'range': null,
        });

        await client.switchScope(scopeB, 2);
        final bInitial = await client.request('assistant_state', {});
        expect(bInitial['memories'], isEmpty);
        await client.request('assistant_preview', {
          'text': '记住 乙偏好=周五下午',
          'group': '',
          'events': [],
          'previous': null,
          'range': null,
        });

        await client.switchScope(scopeA, 3);
        final aAgain = await client.request('assistant_state', {});
        expect(aAgain['memories'], [
          {'key': '甲偏好', 'value': '周三上午'},
        ]);
      } finally {
        await client.close();
      }

      // Reopen with a brand-new client/subprocess to verify durable persistence.
      final reopened = createClient();
      try {
        await reopened.switchScope(scopeA, 0);
        expect((await reopened.request('assistant_state', {}))['memories'], [
          {'key': '甲偏好', 'value': '周三上午'},
        ]);
        await reopened.switchScope(scopeB, 1);
        expect((await reopened.request('assistant_state', {}))['memories'], [
          {'key': '乙偏好', 'value': '周五下午'},
        ]);
        await reopened.switchScope('local', 2);
        expect((await reopened.request('assistant_state', {}))['memories'], [
          {'key': '本机旧值', 'value': '匿名内容'},
        ]);
      } finally {
        await reopened.close();
      }
    },
    skip: (Platform.environment['PACE_PYTHON'] ?? '').isEmpty,
  );
}
