import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:pace/main.dart';
import 'package:pace/schedule_cutover_sync.dart';
import 'package:pace/workspace_incremental_sync.dart';

class _Live extends HttpOverrides {}

const _server = r'''
import json, ssl, sys, threading
from wsgiref.simple_server import make_server
from deploy.cloud.local_https import LocalHandler, LocalServer
from pace.cloud import account, create_app
db, port, cert, key = sys.argv[1:]
app = create_app(db)
users = {name: account(db, "create", name) for name in ("alice", "bob")}
context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.load_cert_chain(cert, key)
with make_server("127.0.0.1", int(port), app, LocalServer, LocalHandler) as server:
    server.socket = context.wrap_socket(server.socket, server_side=True)
    # Exit on EOF from the test process, including an interrupted Flutter run.
    worker = threading.Thread(target=server.serve_forever, daemon=True)
    worker.start()
    print(json.dumps(users), flush=True)
    sys.stdin.readline()
    server.shutdown()
    worker.join()
''';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized()
    ..framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
  testWidgets('PACE Windows native QA - loopback account A / B / A and DPAPI', (
    tester,
  ) async {
    await HttpOverrides.runWithHttpOverrides(() async {
      final env = Platform.environment;
      final origin = cloudOrigin(cloudDefaultOrigin);
      const pin = String.fromEnvironment('PACE_LOCAL_CLOUD_CERT');
      if (!Platform.isWindows ||
          origin.host != '127.0.0.1' ||
          pin.isEmpty ||
          !origin.hasPort ||
          env['PACE_QA_ROOT'] == null ||
          env['PACE_QA_HELPER'] == null) {
        throw StateError(
          'Use the Windows loopback test runner with a dedicated helper and temporary store.',
        );
      }
      final dir = Directory(env['PACE_QA_ROOT']!).createTempSync('win-native-');
      void step(String message) => debugPrint('PASS $message');
      final file = File('${dir.path}/pace-v1.json');
      final sealed = File('${file.path}.cloud-session');
      Process? started;
      try {
        final server = await Process.start(env['PACE_PYTHON']!, [
          '-u',
          '-c',
          _server,
          dir.path + '/cloud.sqlite3',
          origin.port.toString(),
          env['PACE_CLOUD_TEST_CERT_FILE']!,
          env['PACE_CLOUD_TEST_KEY_FILE']!,
        ], workingDirectory: env['PACE_SYNC_SERVER_ROOT']!);
        started = server;
        unawaited(server.stderr.drain<void>());
        final users =
            jsonDecode(
                  await server.stdout
                      .transform(utf8.decoder)
                      .transform(const LineSplitter())
                      .first
                      .timeout(const Duration(seconds: 12)),
                )
                as Obj;
        const vault = MethodChannel('pace/cloud_credentials');
        final probe = Uint8List.fromList(utf8.encode('temporary roundtrip'));
        final wrapped = (await vault.invokeMethod<Uint8List>('seal', probe))!;
        expect(wrapped.length, greaterThan(probe.length));
        expect(await vault.invokeMethod<Uint8List>('open', wrapped), probe);
        step('Windows native credential channel round trip');
        for (final name in ['alice', 'bob']) {
          final t = await HttpWorkspaceSyncTransport.signIn(
            origin: origin,
            username: name,
            password: users[name],
          );
          final api = ScheduleCutoverClient(origin: origin, token: t.token);
          final s = await api.fetchLegacyWorkspace();
          await api.putLegacyWorkspace(
            revision: s.revision,
            stamp: s.stamp,
            workspace: {
              'seq': 8,
              'data': [
                {
                  'id': 8,
                  't': '合成日程',
                  's': 540,
                  'e': 600,
                  'd': 20800,
                  'p': 0,
                  'rem': 0,
                  'done': false,
                  'task': false,
                },
              ],
              'projects': [],
              'countdowns': [],
            },
          );
          t.abort();
        }
        step('two synthetic users with identical item ID and content');
        late LocalAssistantClient helper;
        PaceState home() => tester.state<PaceState>(find.byType(PaceHome));
        Future<void> tick() async {
          await tester.pump(const Duration(milliseconds: 100));
        }

        Future<void> waitFor(bool Function() ready, String label) async {
          final watch = Stopwatch()..start();
          while (!ready() && watch.elapsed < const Duration(seconds: 32)) {
            await tick();
          }
          if (!ready()) throw StateError('QA timeout at $label');
        }

        Future<void> tap(String label) async {
          final btn = find.ancestor(
            of: find.text(label),
            matching: find.byWidgetPredicate((w) => w is ButtonStyleButton),
          );
          await waitFor(
            () =>
                btn.evaluate().length == 1 &&
                tester.widget<ButtonStyleButton>(btn).onPressed != null,
            'button $label',
          );
          await tester.ensureVisible(btn);
          await tester.pump(const Duration(milliseconds: 400));
          await tester.tap(btn);
          await tester.pump(const Duration(milliseconds: 450));
        }

        Future<void> openAccount() async {
          final control = find.byWidgetPredicate(
            (w) => w is IconButton && (w.tooltip?.startsWith('步调账号') ?? false),
          );
          await waitFor(
            () => control.evaluate().length == 1,
            'account control',
          );
          await tester.tap(control);
          await tester.pump(const Duration(milliseconds: 500));
        }

        Future<void> launch() async {
          helper = LocalAssistantClient(
            dir.path + '/helper',
            executable: env['PACE_QA_HELPER'],
          );
          final initial =
              file.existsSync() ? await readCalendar(file) : emptyCalendar();
          await tester.pumpWidget(
            PaceApp(
              initial: initial,
              store: file,
              assistant: helper,
              time: () => DateTime(2026, 12, 26, 12, 0),
            ),
          );
          await tester.pump(const Duration(milliseconds: 800));
        }

        Future<void> closeApp() async {
          home().pauseCloudForTest();
          await waitFor(() => !home().cloudBusyForTest, 'drain cloud requests');
          await home().saving.timeout(const Duration(seconds: 20));
          step('cloud requests drained and file writes finished');
          await tester.pumpWidget(const SizedBox());
          // Do not request a frame for an empty widget tree. PaceHome.dispose
          // asynchronously closes the packaged helper when the root unmounts.
          await Future<void>.delayed(const Duration(milliseconds: 500));
          step('workspace unmounted');
        }

        Future<void> connected(String name) async {
          await waitFor(
            () => find.text('已同步').evaluate().isNotEmpty,
            'server sync $name',
          );
          await tap('关闭');
          expect(home().data.single['id'], 8);
          expect(home().data.single['t'], '合成日程');
          expect(sealed.existsSync(), isTrue);
          final bytes = sealed.readAsBytesSync();
          final readable = utf8.decode(bytes, allowMalformed: true);
          expect(
            !readable.contains(name) && !readable.contains('token'),
            isTrue,
          );
          final clear = (await vault.invokeMethod<Uint8List>('open', bytes))!;
          final account = jsonDecode(utf8.decode(clear)) as Obj;
          expect(account['origin'], origin.toString());
          expect(
            account['token'] is String &&
                (account['token'] as String).length == 43,
            isTrue,
          );
          expect(account['username'], name);
          final disk = file.readAsStringSync();
          expect(
            !disk.contains(account['token']) &&
                !disk.contains(users[name]) &&
                !utf8.decode(clear).contains(users[name]),
            isTrue,
          );
          step(
            'signed in $name with persisted protected session, no credentials in workspace',
          );
        }

        Future<void> login(String name) async {
          await openAccount();
          final fields = find.byType(TextField);
          await waitFor(() => fields.evaluate().length >= 2, 'login form');
          await tester.enterText(fields.at(0), name);
          await tester.enterText(fields.at(1), users[name]);
          await tick();
          await tap('登录');
          await connected(name);
        }

        Future<void> signOut() async {
          await openAccount();
          await tap('退出登录');
          await waitFor(
            () => find.text('登录').evaluate().isNotEmpty && !sealed.existsSync(),
            'sign out and remove session',
          );
          await tap('关闭');
          step('logout removed encrypted session');
        }

        Future<void> remember(String value) async {
          await helper.request('assistant_preview', {
            'text': '记住 测试习惯=$value',
            'group': '',
            'range': null,
            'previous': null,
            'events': [],
          });
        }

        Future<void> assertMemory(String? expected) async {
          final result = await helper.request('assistant_state', {});
          expect(result['memories'], [
            if (expected != null) {'key': '测试习惯', 'value': expected},
          ]);
        }

        await launch();
        await login('alice');
        final first = home().assistantScope;
        final generation = home().workspace['reminderGeneration'];
        expect(generation, isNotNull);
        await assertMemory(null);
        await remember('上午');
        await assertMemory('上午');
        step('A assistant stored synthetic memory in packaged executable');
        await closeApp();
        // Recreate the root widget, local executable and file-backed session.
        // This does not claim an OS reboot or a second hardware device.
        await launch();
        await openAccount();
        await connected('alice');
        expect(home().assistantScope, first);
        await assertMemory('上午');
        step('reopened workspace restored DPAPI session and assistant scope');
        await signOut();
        await login('bob');
        expect(home().assistantScope, isNot(first));
        expect(home().workspace['reminderGeneration'], isNot(generation));
        await assertMemory(null);
        await remember('晚上');
        await assertMemory('晚上');
        step(
          'B isolated from A with identical schedule and distinct reminder generation',
        );
        await signOut();
        await login('alice');
        expect(home().assistantScope, first);
        await assertMemory('上午');
        step('A restored without B memory');
        await signOut();
        await closeApp();
      } finally {
        final active =
            tester.stateList<PaceState>(find.byType(PaceHome)).toList();
        for (final home in active) {
          home.pauseCloudForTest();
        }
        if (active.isNotEmpty) {
          await tester.pumpWidget(const SizedBox());
          await tester.pump(const Duration(milliseconds: 500));
        }
        if (started != null) {
          await started.stdin.close();
          await started.exitCode.timeout(
            const Duration(seconds: 8),
            onTimeout: () {
              started!.kill();
              throw StateError('Loopback server did not exit');
            },
          );
        }
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      }
    }, _Live());
  }, timeout: const Timeout(Duration(minutes: 5)));
}
