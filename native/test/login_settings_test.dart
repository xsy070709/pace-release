import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';

class _LoginService implements AssistantClient {
  String status = 'login';
  String message = '';
  final calls = <String>[];
  Completer<Obj>? delayedGet;
  String cancelStatus = 'login';

  @override
  Future<Obj> request(String op, Obj body) async {
    calls.add(op);
    switch (op) {
      case 'provider_get':
        final delayed = delayedGet;
        delayedGet = null;
        if (delayed != null) return delayed.future;
        return {
          'chatgpt': status,
          'chatgptNotice': message,
          'chatgptModels': <Obj>[],
        };
      case 'provider_login':
        status = 'pending';
        message = '请在浏览器完成登录。';
        return {'message': message};
      case 'provider_cancel':
        status = cancelStatus;
        message = '已取消登录。';
        return {'message': message};
      case 'provider_models':
        return {
          'chatgptModels': <Obj>[
            {'slug': 'synthetic', 'display_name': '模拟模型'},
          ],
        };
      case 'provider_logout':
        status = 'login';
        message = '已退出登录。';
        return {'success': true};
      default:
        throw StateError('unexpected operation $op');
    }
  }
}

void main() {
  const initial = <String, dynamic>{'provider': 'chatgpt', 'chatgpt': 'login'};

  Future<void> show(WidgetTester tester, _LoginService service) async {
    await tester.pumpWidget(
      MaterialApp(home: Scaffold(body: modelSettingsForTest(service, initial))),
    );
    await tester.pump();
    await tester.pump();
  }

  Future<void> press(WidgetTester tester, String text) async {
    await tester.ensureVisible(find.text(text));
    await tester.tap(find.text(text));
    await tester.pump();
    await tester.pump();
  }

  testWidgets('等待、取消、重试与超时状态可观察', (tester) async {
    final service = _LoginService();
    await show(tester, service);
    await press(tester, '用 ChatGPT 登录');
    expect(find.text('取消登录'), findsOneWidget);
    expect(
      tester
          .widget<TextButton>(find.widgetWithText(TextButton, '用 ChatGPT 登录'))
          .onPressed,
      isNull,
    );
    await press(tester, '取消登录');
    expect(service.calls, contains('provider_cancel'));
    expect(find.text('已取消登录。'), findsOneWidget);
    await press(tester, '用 ChatGPT 登录');
    service.status = 'error';
    service.message = '登录超时，请重试。';
    await press(tester, '刷新登录状态');
    expect(find.text('登录超时，请重试。'), findsOneWidget);
    expect(
      tester
          .widget<TextButton>(find.widgetWithText(TextButton, '用 ChatGPT 登录'))
          .onPressed,
      isNotNull,
    );
  });

  testWidgets('重新打开后恢复等待，回到前台后读取完成状态', (tester) async {
    final service = _LoginService()..status = 'pending';
    await show(tester, service);
    expect(find.text('取消登录'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await show(tester, service);
    expect(find.text('取消登录'), findsOneWidget);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    final requests = service.calls.length;
    await tester.pump(const Duration(seconds: 3));
    expect(service.calls.length, requests);
    service.status = 'ready';
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    await tester.pump();
    expect(find.text('已授权使用 ChatGPT 订阅。请选择模型。'), findsOneWidget);
    expect(find.text('模拟模型'), findsOneWidget);
    expect(service.calls, contains('provider_models'));
  });

  testWidgets('取消重新授权后保留已有账号并加载模型', (tester) async {
    final service =
        _LoginService()
          ..status = 'pending'
          ..cancelStatus = 'ready';
    await show(tester, service);
    await press(tester, '取消登录');
    expect(find.text('已授权使用 ChatGPT 订阅。请选择模型。'), findsOneWidget);
    expect(find.text('模拟模型'), findsOneWidget);
    expect(service.calls, isNot(contains('provider_logout')));
  });

  testWidgets('权限不足可以重新授权或退出，不能保存订阅', (tester) async {
    final service = _LoginService()..status = 'limited';
    await show(tester, service);
    expect(find.textContaining('尚未授权使用 ChatGPT 订阅'), findsOneWidget);
    expect(find.text('用 ChatGPT 登录'), findsOneWidget);
    expect(find.text('退出登录'), findsOneWidget);
    expect(
      tester
          .widget<FilledButton>(find.widgetWithText(FilledButton, '保存设置'))
          .onPressed,
      isNull,
    );
    expect(service.calls, isNot(contains('provider_models')));
    await press(tester, '退出登录');
    expect(service.status, 'login');
  });

  testWidgets('关闭界面后的旧状态不会更新新界面', (tester) async {
    final service = _LoginService();
    final old = Completer<Obj>();
    service.delayedGet = old;
    await show(tester, service);
    await tester.pumpWidget(const SizedBox());
    service.status = 'limited';
    await show(tester, service);
    old.complete({'chatgpt': 'ready', 'chatgptModels': <Obj>[]});
    await tester.pump();
    expect(find.textContaining('尚未授权使用 ChatGPT 订阅'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
