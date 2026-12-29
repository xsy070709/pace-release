import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';

import 'cloud_test_support.dart';

class _Loopback extends HttpOverrides {}

const _server = r'''
import json, ssl, sys
from contextlib import closing
from wsgiref.simple_server import make_server
from deploy.cloud.local_https import LocalHandler, LocalServer
from pace.cloud import create_app, account, connect
from pace.cloud_accounts import issue_invite
db, port, cert, key = sys.argv[1:]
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
  test('邀请只发往有效的 HTTPS 服务，非法名称和错误长度在本机拦截', () async {
    for (final input in [
      ('http://127.0.0.1', 'alice', 'A' * 43),
      ('https://127.0.0.1', ' Alice', 'A' * 43),
      ('https://127.0.0.1', 'alice', 'A' * 42),
      ('https://127.0.0.1', 'éve', 'A' * 43),
    ]) {
      await expectLater(
        CloudClient.register(Uri.parse(input.$1), input.$2, input.$3),
        throwsFormatException,
      );
    }
  });

  final cert = Platform.environment['PACE_CLOUD_TEST_CERT_FILE'];
  final key = Platform.environment['PACE_CLOUD_TEST_KEY_FILE'];
  testWidgets('邀请码注册和首次登录，保留原工作区，重名不消耗邀请且成功后不能重用', (tester) async {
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
        await press('注册账号');
        final name = find.byKey(const ValueKey('register-name'));
        final code = find.byKey(const ValueKey('register-invitation'));
        await until(() => code.evaluate().isNotEmpty);
        expect(tester.widget<TextField>(code).obscureText, isTrue);
        await tester.enterText(name, 'reserved');
        await tester.enterText(code, invitation);
        await press('创建账号');
        await until(() => find.textContaining('邀请码仍可使用').evaluate().isNotEmpty);
        await tester.enterText(name, 'new_user');
        await press('创建账号');
        final issued = find.byKey(const ValueKey('issued-key'));
        await until(() => issued.evaluate().isNotEmpty);
        final field = tester.widget<TextField>(issued);
        final secret = field.controller!.text;
        expect(secret.length, 43);
        expect(field.obscureText, isTrue);
        expect(field.readOnly, isTrue);
        expect(owner.cloudBinding, isNull);
        expect(find.byKey(const ValueKey('register-invitation')), findsNothing);
        expect(
          tester
              .widget<FilledButton>(find.widgetWithText(FilledButton, '继续登录'))
              .onPressed,
          isNull,
        );
        await press('已妥善保存口令');
        await press('继续登录');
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
        final denied = await tester.runAsync(() async {
          try {
            await CloudClient.register(origin, 'another_user', invitation);
          } on CloudException catch (e) {
            return e.code;
          }
          return -1;
        });
        expect(denied, 403);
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
