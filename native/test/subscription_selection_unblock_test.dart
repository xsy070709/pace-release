import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'actual transport control save is dispatched while subscription read is unresolved',
    () async {
      const channel = MethodChannel('pace/subscription-selection-runtime');
      final sent = Completer<void>(), blocked = Completer<Obj>();
      final calls = <String>[];
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'set_scope') return true;
        final op = call.arguments['op'] as String;
        calls.add(op);
        if (op == 'provider_models') {
          if (!sent.isCompleted) sent.complete();
          return blocked.future;
        }
        return {'provider': 'custom', 'model': 'synthetic-saved'};
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final client = LocalAssistantClient('', platformChannel: channel);
      await client.switchScope(assistantScopeId('synthetic'), 1);
      final old = client.request('provider_models', {});
      await sent.future;
      try {
        final saved = await client
            .request('provider_set', {
              'provider': 'custom',
              'model': 'synthetic-saved',
            })
            .timeout(const Duration(milliseconds: 800));
        expect(saved['provider'], 'custom');
        expect(calls, ['provider_models', 'provider_set']);
        await expectLater(
          client.request('provider_models', {}),
          throwsFormatException,
        );
        expect(calls, ['provider_models', 'provider_set']);
      } finally {
        blocked.complete({'chatgptModels': []});
        await old;
        await client.close();
      }
    },
  );

  testWidgets(
    'slow subscription list does not disable actual switching, protocol, fields, save, or reopen',
    (t) async {
      const channel = MethodChannel('pace/subscription-selection-ui');
      final blocked = Completer<Obj>();
      final calls = <String>[];
      Obj? saved;
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'set_scope') return true;
        final op = call.arguments['op'] as String;
        calls.add(op);
        if (op == 'provider_get')
          return {'chatgpt': 'ready', 'chatgptModels': <Obj>[]};
        if (op == 'provider_models') return blocked.future;
        if (op == 'provider_set') {
          saved = Map<String, dynamic>.from(call.arguments['body'] as Map);
          return {
            'provider': 'custom',
            'baseUrl': saved!['baseUrl'],
            'model': saved!['model'],
            'protocol': saved!['protocol'],
          };
        }
        throw StateError(op);
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final client = LocalAssistantClient('', platformChannel: channel);
      Obj? result;
      await t.pumpWidget(
        MaterialApp(
          home: Builder(
            builder:
                (ctx) => Scaffold(
                  body: TextButton(
                    onPressed: () async {
                      result = await Navigator.of(ctx).push<Obj>(
                        MaterialPageRoute(
                          builder:
                              (_) => Scaffold(
                                body: modelSettingsForTest(client, {
                                  'provider': 'chatgpt',
                                  'chatgpt': 'ready',
                                  'baseUrl': '',
                                  'model': '',
                                  'hasKey': false,
                                }),
                              ),
                        ),
                      );
                    },
                    child: const Text('打开设置'),
                  ),
                ),
          ),
        ),
      );
      await t.tap(find.text('打开设置'));
      await t.pump();
      await t.pump(const Duration(milliseconds: 350));
      await t.pump();
      expect(calls, contains('provider_models'));
      expect(find.text('正在刷新订阅…'), findsOneWidget);
      await t.tap(find.text('自定义 API'));
      await t.pumpAndSettle();
      expect(find.text('API 协议'), findsOneWidget);
      await t.tap(find.byType(DropdownButtonFormField<String>));
      await t.pumpAndSettle();
      await t.tap(find.text('Anthropic Messages').last);
      await t.pumpAndSettle();
      final fields = find.byType(TextField);
      await t.enterText(fields.at(0), 'https://synthetic.invalid/v1');
      await t.enterText(fields.at(1), 'synthetic-model');
      await t.enterText(fields.at(2), 'synthetic-key');
      final save = find.widgetWithText(FilledButton, '保存设置');
      await t.ensureVisible(save);
      await t.tap(save);
      await t.pumpAndSettle();
      expect(result?['provider'], 'custom');
      expect(saved?['protocol'], 'anthropic_messages');
      expect(saved?['model'], 'synthetic-model');
      expect(saved?['apiKey'], 'synthetic-key');
      expect(calls.where((x) => x == 'provider_models').length, 1);
      blocked.complete({
        'chatgptModels': [
          {'slug': 'late', 'display_name': 'late'},
        ],
      });
      await t.pump();
      expect(find.text('打开设置'), findsOneWidget);
      expect(t.takeException(), isNull);
      await client.close();
    },
  );
  testWidgets(
    'pending status can be cancelled or closed while old read waits; reopening sees actual current state',
    (t) async {
      const channel = MethodChannel('pace/subscription-cancel-ui');
      final blocked = Completer<Obj>();
      final calls = <String>[];
      var pending = true;
      var first = true;
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'set_scope') return true;
        final op = call.arguments['op'] as String;
        calls.add(op);
        if (op == 'provider_get') {
          if (first) {
            first = false;
            return blocked.future;
          }
          return {
            'chatgpt': pending ? 'pending' : 'login',
            'chatgptModels': <Obj>[],
          };
        }
        if (op == 'provider_cancel') {
          pending = false;
          return {'message': '已取消登录。'};
        }
        throw StateError(op);
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final client = LocalAssistantClient('', platformChannel: channel);
      await t.pumpWidget(
        MaterialApp(
          home: Builder(
            builder:
                (ctx) => Scaffold(
                  body: TextButton(
                    onPressed: () {
                      Navigator.of(ctx).push(
                        MaterialPageRoute(
                          builder:
                              (_) => Scaffold(
                                body: modelSettingsForTest(client, {
                                  'provider': 'chatgpt',
                                  'chatgpt': pending ? 'pending' : 'login',
                                }),
                              ),
                        ),
                      );
                    },
                    child: const Text('打开登录设置'),
                  ),
                ),
          ),
        ),
      );
      await t.tap(find.text('打开登录设置'));
      await t.pump();
      await t.pump(const Duration(milliseconds: 350));
      await t.pump();
      expect(find.text('正在刷新订阅…'), findsOneWidget);
      final cancel = find.text('取消登录');
      await t.ensureVisible(cancel);
      await t.tap(cancel);
      await t.pump();
      await t.pump();
      expect(calls, contains('provider_cancel'));
      expect(pending, isFalse);
      // The old read is still unresolved, but close is available.
      final close = find.byIcon(Icons.close);
      await t.ensureVisible(close);
      await t.tap(close);
      await t.pumpAndSettle();
      blocked.complete({'chatgpt': 'pending', 'chatgptModels': <Obj>[]});
      await t.pump();
      await t.tap(find.text('打开登录设置'));
      await t.pumpAndSettle();
      expect(find.text('取消登录'), findsNothing);
      expect(find.text('用 ChatGPT 登录'), findsOneWidget);
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox.shrink());
      await client.close();
    },
  );
}
