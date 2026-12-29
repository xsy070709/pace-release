import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';

import 'cloud_test_support.dart';

class _Loopback extends HttpOverrides {}

const _server = r'''
import json, ssl, sys, os
from contextlib import closing
from wsgiref.simple_server import make_server
from deploy.cloud.local_https import LocalHandler, LocalServer
from pace.cloud import create_app, account, connect
from pace.cloud_accounts import issue_invite
db, port, cert, key = sys.argv[1:]
os.environ["PACE_CLOUD_REGISTRATION_MODE"] = "self_service"
app = create_app(db)
account(db, "create", "reserved")
with closing(connect(db)) as conn, conn:
    token = issue_invite(conn, 1)["invitation"]
def registration(environ, start_response):
    if environ["PATH_INFO"] == "/v1/account/register" and environ.get("HTTP_AUTHORIZATION"):
        start_response("400 Bad Request", [("Content-Type","application/json")])
        return [b'{"error":"unexpected_auth"}']
    return app(environ, start_response)
context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.load_cert_chain(cert, key)
with make_server("127.0.0.1", int(port), registration, LocalServer, LocalHandler) as server:
    server.socket = context.wrap_socket(server.socket, server_side=True)
    print(token, flush=True)
    server.serve_forever()
''';

void main() {
  final cert = Platform.environment['PACE_CLOUD_TEST_CERT_FILE'];
  final key = Platform.environment['PACE_CLOUD_TEST_KEY_FILE'];
  testWidgets('自助注册和正常密码首次登录并保持账号隔离', (tester) async {
    await HttpOverrides.runWithHttpOverrides(() async {
      final origin = cloudOrigin(cloudDefaultOrigin);
      expect(origin.host, '127.0.0.1');
      final dir = Directory.systemTemp.createTempSync('pace-invite-');
      final file = File('${dir.path}/workspace.json');
      final server =
          (await tester.runAsync(
            () => Process.start(
              Platform.environment['PACE_PYTHON'] ?? 'python',
              [
                '-u',
                '-c',
                _server,
                '${dir.path}/service.sqlite3',
                '${origin.port}',
                cert!,
                key!,
              ],
              workingDirectory:
                  Platform.environment['PACE_SYNC_SERVER_ROOT'] ??
                  Directory.current.parent.path,
            ),
          ))!;
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const channel = MethodChannel('pace/cloud_credentials');
      final sealed = <Uint8List>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method != 'seal')
          return sealed[(call.arguments as Uint8List).single - 1];
        sealed.add(call.arguments as Uint8List);
        return Uint8List.fromList([sealed.length]);
      });
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(412, 805);
      Future<void> until(bool Function() ready) async {
        for (var i = 0; i < 180; i++) {
          await tester.pump(const Duration(milliseconds: 140));
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 36)),
          );
          if (ready()) return;
        }
        fail('操作未在预期时间内完成');
      }

      Future<void> press(String label) async {
        final target = find.text(label);
        await until(() => target.evaluate().length == 1);
        await tester.ensureVisible(target);
        await tester.pump(const Duration(milliseconds: 320));
        await tester.tap(target);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
      }

      try {
        final invitation =
            (await tester.runAsync(() async {
              server.stderr.drain<void>();
              return server.stdout
                  .transform(utf8.decoder)
                  .transform(const LineSplitter())
                  .first
                  .timeout(const Duration(seconds: 10));
            }))!;
        final initial =
            emptyCalendar()
              ..['notes'] = {
                'notes': {
                  'docs': [
                    {
                      'id': 71,
                      'title': '旧草稿',
                      'rows': [
                        {'t': '留在原工作区'},
                      ],
                    },
                  ],
                  'lastId': 71,
                },
              };
        await tester.pumpWidget(PaceApp(initial: initial, store: file));
        await tester.pumpAndSettle();
        final owner = tester.state<PaceState>(find.byType(PaceHome));
        await tester.tap(find.byTooltip('步调设置'));
        await tester.pumpAndSettle();
        await press('步调账号与云同步');
        expect(find.text('HTTPS 服务器地址'), findsNothing);
        await press('高级设置');
        expect(find.text('HTTPS 服务器地址'), findsOneWidget);
        await press('注册账号');
        expect(find.text('注册服务：$origin'), findsOneWidget);
        await until(
          () =>
              find
                  .byKey(const ValueKey('register-password'))
                  .evaluate()
                  .isNotEmpty,
        );
        await press('取消');
        await press('收起高级设置');
        await press('注册账号');
        expect(find.text('注册服务：$origin'), findsNothing);
        final name = find.byKey(const ValueKey('register-name'));
        final code = find.byKey(const ValueKey('register-password'));
        final confirmation = find.byKey(
          const ValueKey('register-confirmation'),
        );
        await until(() => code.evaluate().isNotEmpty);
        expect(find.byKey(const ValueKey('register-invitation')), findsNothing);
        expect(tester.widget<TextField>(code).obscureText, isTrue);
        const secret = 'Synthetic-Test!2026';
        await tester.enterText(name, 'new_user');
        await tester.enterText(code, secret);
        await tester.enterText(confirmation, 'different-password');
        await press('创建账号');
        await until(() => find.text('两次输入的密码不一致。').evaluate().isNotEmpty);
        await tester.enterText(confirmation, secret);
        await press('创建账号');
        await press('保留为本机工作区');
        await until(
          () =>
              owner.cloudBinding?['username'] == 'new_user' &&
              !owner.cloudBusyForTest,
        );
        expect(jsonEncode(owner.notes).contains('留在原工作区'), isFalse);
        expect(file.readAsStringSync().contains('留在原工作区'), isTrue);
        expect(sealed, isNotEmpty);
        for (final content in [
          file.readAsStringSync(),
          ...sealed.map(utf8.decode),
        ]) {
          expect(
            content.contains(secret) || content.contains(invitation),
            isFalse,
          );
        }
        final read = await tester.runAsync(() async {
          final a = await CloudClient.signIn(origin, 'new_user', secret);
          final b = await CloudClient.signIn(origin, 'new_user', secret);
          try {
            final baseline = await a.request('GET');
            final workspace = <String, dynamic>{
              'seq': 1,
              'projects': <Obj>[],
              'countdowns': <Obj>[],
              'data': <Obj>[
                {
                  'id': 1,
                  't': 'synthetic cloud test',
                  'd': 366,
                  'endDay': 369,
                  'all_day': true,
                },
              ],
            };
            await a.request('PUT', {
              'revision': baseline.revision,
              'stamp': baseline.stamp,
              'workspace': workspace,
            });
            return (await b.request('GET')).workspace;
          } finally {
            await a.revoke();
            await b.revoke();
          }
        });
        expect((read!['data'] as List).single['t'], 'synthetic cloud test');

        // The desktop user can leave this panel open after signing in.
        // A foreground pull must explain why it is waiting and must not
        // replace the underlying calendar until the route has closed.
        await tester.pump(const Duration(seconds: 13));
        const notice = '云端日程有更新，关闭账号窗口后自动同步';
        await until(
          () =>
              !owner.cloudBusyForTest &&
              find.text(notice).evaluate().isNotEmpty,
        );
        expect(owner.data, isEmpty);
        expect(
          file.readAsStringSync(),
          isNot(contains('synthetic cloud test')),
        );
        Future<void> remoteRename(String title) async {
          await tester.runAsync(() async {
            final peer = await CloudClient.signIn(origin, 'new_user', secret);
            try {
              final head = await peer.request('GET');
              final next = head.workspace!;
              (next['data'] as List).single['t'] = title;
              await peer.request('PUT', {
                'revision': head.revision,
                'stamp': head.stamp,
                'workspace': next,
              });
            } finally {
              await peer.revoke();
            }
          });
        }

        // A later version wins. Closing the panel must start a fresh read.
        await remoteRename('newer while panel open');
        expect(owner.data, isEmpty);
        await press('关闭');
        // Give real TLS I/O time without advancing to the next 12 s poll.
        for (var i = 0; i < 100 && owner.data.isEmpty; i++) {
          await tester.pump(const Duration(milliseconds: 40));
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 45)),
          );
        }
        expect(owner.data.single['t'], 'newer while panel open');
        expect(file.readAsStringSync(), contains('newer while panel open'));
        await until(() => !owner.cloudBusyForTest);
        expect(find.text(notice), findsNothing);
        expect(find.text('步调账号与云同步'), findsOneWidget);
        await tester.tap(find.byType(BackButton));
        await tester.pumpAndSettle();

        // If the user signs out instead of dismissing the panel, a pending
        // read cannot restore their session or replace their parked calendar.
        await tester.tap(
          find.byWidgetPredicate(
            (w) => w is IconButton && (w.tooltip?.startsWith('步调账号') ?? false),
          ),
        );
        await tester.pumpAndSettle();
        await remoteRename('must stay remote');
        await tester.pump(const Duration(seconds: 13));
        await until(
          () =>
              !owner.cloudBusyForTest &&
              find.text(notice).evaluate().isNotEmpty,
        );
        await press('退出登录');
        await until(
          () =>
              !owner.cloudBusyForTest && find.text('登录').evaluate().isNotEmpty,
        );
        await press('关闭');
        await tester.pump(const Duration(seconds: 15));
        expect(owner.data.single['t'], 'newer while panel open');
        expect(File('${file.path}.cloud-session').existsSync(), isFalse);
        expect(file.readAsStringSync(), isNot(contains('must stay remote')));
      } finally {
        try {
          await disposeCloudClients(tester);
        } finally {
          messenger.setMockMethodCallHandler(channel, null);
          tester.view.resetDevicePixelRatio();
          tester.view.resetPhysicalSize();
          await tester.runAsync(() async {
            server.kill();
            await server.exitCode;
            if (dir.existsSync()) dir.deleteSync(recursive: true);
          });
        }
      }
    }, _Loopback());
  }, skip: cert == null || key == null || cloudDefaultOrigin.isEmpty);
}
