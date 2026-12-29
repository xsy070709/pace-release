import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';

class _SettingsService implements AssistantClient {
  Obj? saved;
  @override
  Future<Obj> request(String op, Obj body) async {
    expect(op, 'provider_set');
    saved = Map<String, dynamic>.from(body);
    return {...body, 'hasKey': true, 'apiKey': ''};
  }
}

void main() {
  testWidgets('第三种自定义协议可选，缓存明确开启后保存且改地址关闭', (t) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(430, 900);
    addTearDown(t.view.resetDevicePixelRatio);
    addTearDown(t.view.resetPhysicalSize);
    final service = _SettingsService();
    final initial = {
      'provider': 'custom',
      'protocol': 'chat_completions',
      'baseUrl': 'https://fixture.example/v1',
      'model': 'fixture-model',
      'hasKey': true,
    };
    await t.pumpWidget(MaterialApp(
      home: Builder(builder: (ctx) => Scaffold(body: TextButton(
        onPressed: () => Navigator.push(ctx, MaterialPageRoute(builder: (_) =>
            Scaffold(body: modelSettingsForTest(service, initial)))),
        child: const Text('模型配置'),
      ))),
    ));
    await t.tap(find.text('模型配置'));
    await t.pumpAndSettle();
    await t.tap(find.text('Chat Completions'));
    await t.pumpAndSettle();
    await t.tap(find.text('Anthropic Messages').last);
    await t.pumpAndSettle();
    final cache = find.widgetWithText(SwitchListTile, '提示缓存');
    await t.ensureVisible(cache);
    expect(t.widget<SwitchListTile>(cache).value, isFalse);
    await t.tap(cache);
    await t.pumpAndSettle();
    expect(t.widget<SwitchListTile>(cache).value, isTrue);
    final fields = find.byType(TextField);
    // Changing address does not silently carry cache preference or old key.
    await t.enterText(fields.at(0), 'https://another.example/v1');
    await t.pumpAndSettle();
    expect(t.widget<SwitchListTile>(cache).value, isFalse);
    await t.enterText(fields.at(2), 'synthetic-key');
    await t.ensureVisible(cache);
    await t.tap(cache);
    await t.pumpAndSettle();
    final save = find.text('保存设置');
    await t.ensureVisible(save);
    await t.tap(save);
    await t.pumpAndSettle();
    expect(service.saved, {
      'provider': 'custom', 'baseUrl': 'https://another.example/v1',
      'model': 'fixture-model', 'apiKey': 'synthetic-key',
      'protocol': 'anthropic_messages', 'promptCache': true,
    });
  });
}
