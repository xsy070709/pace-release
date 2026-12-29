import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:pace/main.dart';

class _Live extends HttpOverrides {}

// Cross-host smoke test. Requires a dedicated synthetic Android calendar
// writer and a loopback HTTPS server. The external driver inserts the next
// real Provider event only after this Windows native client signals ready.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized()
    ..framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
  testWidgets('native Windows receives an Android background calendar change', (
    tester,
  ) async {
    await HttpOverrides.runWithHttpOverrides(() async {
      final env = Platform.environment;
      final root = env['PACE_CALENDAR_QA_ROOT'];
      final name = env['PACE_CALENDAR_QA_USER'];
      final password = env['PACE_CALENDAR_QA_PASSWORD'];
      final target = env['PACE_CALENDAR_QA_EXPECTED'];
      final origin = cloudOrigin(cloudDefaultOrigin);
      const pin = String.fromEnvironment('PACE_LOCAL_CLOUD_CERT');
      if (!Platform.isWindows ||
          origin.host != '127.0.0.1' ||
          pin.isEmpty ||
          root == null ||
          name == null ||
          password == null ||
          target == null ||
          !name.startsWith('qa_') ||
          !target.startsWith('PACE-QA-')) {
        throw StateError(
          'Run only with a dedicated synthetic loopback QA fixture',
        );
      }
      final directory = Directory(root).createTempSync('win-calendar-');
      final file = File('${directory.path}/workspace.json');
      final ready = File('$root/windows-calendar-ready.json');
      final arrived = File('$root/windows-calendar-arrived.json');
      PaceState state() => tester.state<PaceState>(find.byType(PaceHome));
      Future<void> waitFor(
        bool Function() condition,
        String label, [
        int seconds = 45,
      ]) async {
        final watch = Stopwatch()..start();
        while (!condition() && watch.elapsed < Duration(seconds: seconds)) {
          await tester.pump(const Duration(milliseconds: 100));
        }
        if (!condition()) throw StateError('Timed out: $label');
      }

      Future<void> tap(String label) async {
        final button = find.ancestor(
          of: find.text(label),
          matching: find.byWidgetPredicate((w) => w is ButtonStyleButton),
        );
        await waitFor(
          () =>
              button.evaluate().length == 1 &&
              tester.widget<ButtonStyleButton>(button).onPressed != null,
          label,
        );
        await tester.ensureVisible(button);
        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(button);
        await tester.pump(const Duration(milliseconds: 300));
      }

      try {
        await tester.pumpWidget(PaceApp(initial: emptyCalendar(), store: file));
        await tester.pump(const Duration(milliseconds: 800));
        final account = find.byWidgetPredicate(
          (w) => w is IconButton && (w.tooltip?.startsWith('步调账号') ?? false),
        );
        await waitFor(() => account.evaluate().length == 1, 'account control');
        await tester.tap(account);
        await tester.pump(const Duration(milliseconds: 450));
        final fields = find.byType(TextField);
        await waitFor(() => fields.evaluate().length >= 2, 'login fields');
        await tester.enterText(fields.at(0), name);
        await tester.enterText(fields.at(1), password);
        await tap('登录');
        await waitFor(
          () => find.text('已同步').evaluate().isNotEmpty,
          'initial cloud sync',
        );
        await tap('关闭');
        const seed = {
          'PACE-QA-SEED-A',
          'PACE-QA-SEED-B',
          'PACE-QA-THIRD-PARTY-NEW',
          'PACE-QA-FOREGROUND-NEW',
        };
        Set<String> titles() =>
            state().data.map((r) => r['t'] as String).toSet();
        await waitFor(
          () => titles().containsAll(seed),
          'initial Android provider events',
        );
        expect(titles().contains(target), isFalse);
        expect(state().data.length, titles().length);
        final sealed = File('${file.path}.cloud-session');
        expect(sealed.existsSync(), isTrue);
        final raw = await const MethodChannel(
          'pace/cloud_credentials',
        ).invokeMethod<Uint8List>('open', sealed.readAsBytesSync());
        expect((jsonDecode(utf8.decode(raw!)) as Obj)['username'], name);
        ready.writeAsStringSync(
          jsonEncode({
            'ready': DateTime.now().toIso8601String(),
            'seedCount': titles().length,
          }),
          flush: true,
        );
        debugPrint('PACE-QA Windows native client ready');
        await waitFor(
          () => titles().contains(target),
          'automatic cross-device arrival',
          120,
        );
        await state().saving;
        expect(state().data.where((r) => r['t'] == target).length, 1);
        final row = state().data.singleWhere((r) => r['t'] == target);
        expect(row['loc'], 'QA room');
        expect(row['remark'], 'Synthetic calendaring acceptance only');
        expect(file.readAsStringSync(), contains(target));
        arrived.writeAsStringSync(
          jsonEncode({
            'arrived': DateTime.now().toIso8601String(),
            'title': target,
            'count': titles().length,
          }),
          flush: true,
        );
        debugPrint(
          'PACE-QA Windows native client received one real provider event',
        );
        await tester.pump(const Duration(seconds: 14));
        expect(state().data.where((r) => r['t'] == target).length, 1);
      } finally {
        if (find.byType(PaceHome).evaluate().isNotEmpty) {
          state().pauseCloudForTest();
          await waitFor(() => !state().cloudBusyForTest, 'drain request');
          await state().saving;
          await tester.pumpWidget(const SizedBox());
          await Future<void>.delayed(const Duration(milliseconds: 500));
        }
      }
    }, _Live());
  }, skip: Platform.environment['PACE_CALENDAR_QA_ROOT'] == null);
}
