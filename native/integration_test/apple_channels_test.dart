import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  final skip = !Platform.isIOS && !Platform.isMacOS;
  const channel = MethodChannel('pace/cloud_credentials');

  testWidgets('Apple 会话通过原生通道加密，后续写入不影响已有会话读取', (tester) async {
    final first = utf8.encode('{"username":"pace_test","token":"sample-1"}');
    final second = utf8.encode('{"username":"pace_test","token":"sample-2"}');
    final sealed = (await channel.invokeMethod<Uint8List>('seal', first))!;
    final next = (await channel.invokeMethod<Uint8List>('seal', second))!;
    expect(sealed, isNot(orderedEquals(first)));
    expect(
      await channel.invokeMethod<Uint8List>('open', sealed),
      orderedEquals(first),
    );
    expect(
      await channel.invokeMethod<Uint8List>('open', next),
      orderedEquals(second),
    );
  }, skip: skip);

  testWidgets('Apple 拒绝空会话和无法读回的内容', (tester) async {
    await expectLater(
      channel.invokeMethod<Uint8List>('seal', Uint8List(0)),
      throwsA(
        isA<PlatformException>().having((e) => e.code, 'code', 'bad_input'),
      ),
    );
    await expectLater(
      channel.invokeMethod<Uint8List>('open', Uint8List(3)),
      throwsA(
        isA<PlatformException>().having(
          (e) => e.code,
          'code',
          'credential_error',
        ),
      ),
    );
  }, skip: skip);

  testWidgets('EventKit 通道能在不请求权限的情况下报告访问状态', (tester) async {
    const calendar = MethodChannel('pace/device_calendar');
    final result = await calendar.invokeMapMethod<String, dynamic>('access');
    expect(result?['read'], isA<bool>());
    expect(result?['write'], result?['read']);
    expect(result?['zone'], isNotEmpty);
  }, skip: skip);
}
