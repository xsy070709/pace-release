import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';

/// These tests use real loopback sockets inside the fake widget clock. Pause
/// both clients and let any in-flight HTTP operations finish before releasing
/// the TLS server or mounting a replacement using the same local store.
Future<void> disposeCloudClients(WidgetTester tester) async {
  final clients = tester.stateList<PaceState>(find.byType(PaceHome)).toList();
  for (final client in clients) {
    client.pauseCloudForTest();
  }
  for (var n = 0; n < 180 && clients.any((c) => c.cloudBusyForTest); n++) {
    await tester.pump(const Duration(milliseconds: 100));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
  }
  expect(
    clients.where((c) => c.cloudBusyForTest),
    isEmpty,
    reason: '停止轮询后仍有未结束的客户端请求',
  );
  await tester.pumpWidget(const SizedBox.shrink());
}
