import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';

import 'cloud_test_support.dart';
import 'loopback_cloud_fixture.dart';

class _Network extends HttpOverrides {
  bool offline = false;

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    if (offline) throw const SocketException('synthetic disconnect');
    return super.createHttpClient(context);
  }
}

void main() {
  final fixture = LoopbackCloudFixture(
    Platform.environment['PACE_SYNC_SERVER_ROOT'] ??
        Directory.current.parent.path,
    const ['allday', 'alice', 'bob'],
  );
  if (!fixture.skip) setUpAll(fixture.start);
  test(
    'cloud client round trips a clockless all-day event through real TLS',
    () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final origin = cloudOrigin(cloudDefaultOrigin);
        final a = await CloudClient.signIn(
          origin,
          'allday',
          fixture.keyFor('allday'),
        );
        final b = await CloudClient.signIn(
          origin,
          'allday',
          fixture.keyFor('allday'),
        );
        final baseline = await a.request('GET');
        final workspace = <String, dynamic>{
          'seq': 1,
          'projects': <Obj>[],
          'countdowns': <Obj>[],
          'data': <Obj>[
            {'id': 1, 't': 'all day', 'd': 366, 'endDay': 369, 'all_day': true},
          ],
        };
        final saved = await a.request('PUT', {
          'revision': baseline.revision,
          'stamp': baseline.stamp,
          'workspace': workspace,
        });
        expect(saved.revision, 1);
        expect(saved.workspace, workspace);
        final read = await b.request('GET');
        expect(read.workspace, workspace);
        expect(
          (read.workspace!['data'] as List).single.containsKey('s'),
          isFalse,
        );
        expect(
          (read.workspace!['data'] as List).single.containsKey('e'),
          isFalse,
        );
        await a.revoke();
        await b.revoke();
      }, _Network());
    },
    skip: fixture.skip,
  );
  testWidgets(
    'two workspaces use real TLS through login, auto sync, conflict and account switch',
    (tester) async {
      final network = _Network();
      await HttpOverrides.runWithHttpOverrides(() async {
        final directory =
            (await tester.runAsync(
              () => Directory.systemTemp.createTemp('pace-cloud-product-'),
            ))!;
        fixture.diagnostics.clear();
        tester.view.physicalSize = const Size(1920, 1000);
        tester.view.devicePixelRatio = 1;
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        const channel = MethodChannel('pace/cloud_credentials');
        final sealed = <int, Uint8List>{};
        messenger.setMockMethodCallHandler(channel, (call) async {
          final bytes = call.arguments as Uint8List;
          if (call.method == 'seal') {
            final id = sealed.length + 1;
            sealed[id] = Uint8List.fromList(bytes);
            return Uint8List.fromList([id]);
          }
          return sealed[bytes.single];
        });
        try {
          final a = File('${directory.path}/a.json');
          final b = File('${directory.path}/b.json');
          const aKey = ValueKey('client-a');
          const bKey = ValueKey('client-b');
          const portableUid = '0123456789abcdef0123456789abcdef';
          final initial = {
            ...emptyCalendar(),
            'seq': 8,
            'projects': <Obj>[
              {
                'idx': 2,
                'name': '同一个项目',
                'start': 365,
                'end': 367,
                'c': 'jade',
                'groups': ['待办'],
                'description': '只在 A 存在的项目说明',
              },
            ],
            'data': <Obj>[
              {
                'id': 8,
                't': '旧版合成日程',
                'd': 365,
                's': 540,
                'e': 600,
                'device_uid': portableUid,
              },
            ],
            'countdowns': <Obj>[
              {'title': '旧版倒数日', 'day': 400},
            ],
            'notes': {
              'notes': {
                'docs': <Obj>[
                  {'id': 90, 't': '本机合成笔记'},
                ],
                'lastId': 90,
              },
            },
            'deviceCalendars': {
              'synthetic-calendar': {
                portableUid: {'id': 'private-provider-id'},
              },
            },
          };
          Future<void> launch(Obj left, Obj right) => tester.pumpWidget(
            Directionality(
              textDirection: TextDirection.ltr,
              child: Row(
                children: [
                  Expanded(child: PaceApp(key: aKey, initial: left, store: a)),
                  Expanded(child: PaceApp(key: bKey, initial: right, store: b)),
                ],
              ),
            ),
          );
          Finder inApp(Key key, Finder target) =>
              find.descendant(of: find.byKey(key), matching: target);
          PaceState state(Key key) =>
              tester.state(inApp(key, find.byType(PaceHome)));
          Finder status(Key key, String label) => inApp(key, find.text(label));
          bool saved(File file, String value) {
            try {
              return file.readAsStringSync().contains(value);
            } on FileSystemException {
              // A poll can coincide with file replacement on Windows.
              return false;
            }
          }

          Future<void> until(bool Function() predicate, String reason) async {
            for (var attempt = 0; attempt < 120; attempt++) {
              await tester.pump(const Duration(milliseconds: 600));
              await tester.runAsync(
                () => Future<void>.delayed(const Duration(milliseconds: 35)),
              );
              if (predicate()) {
                debugPrint('cloud acceptance: $reason');
                return;
              }
            }
            final messages = find
                .byKey(const ValueKey('cloud-status'), skipOffstage: false)
                .evaluate()
                .map((element) => (element.widget as Text).data)
                .join(' / ');
            expect(predicate(), isTrue, reason: '$reason ($messages)');
          }

          Future<void> tap(Key key, String text) async {
            final button = inApp(
              key,
              find.ancestor(
                of: find.text(text),
                matching: find.byWidgetPredicate(
                  (widget) => widget is ButtonStyleButton,
                ),
              ),
            );
            await until(() {
              final matches = button.evaluate().toList();
              return matches.length == 1 &&
                  (matches.single.widget as ButtonStyleButton).onPressed !=
                      null;
            }, 'action enabled: $text');
            await tester.tap(button);
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 250));
          }

          Future<void> openAccount(Key key) async {
            final button = inApp(
              key,
              find.byWidgetPredicate(
                (widget) =>
                    widget is IconButton &&
                    (widget.tooltip?.startsWith('步调账号') ?? false),
              ),
            );
            await tester.tap(button);
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 250));
          }

          Future<void> login(Key key, String user) async {
            await openAccount(key);
            final fields = inApp(key, find.byType(TextField));
            await until(() {
              final inputs = tester.widgetList<TextField>(fields).toList();
              return inputs.length >= 2 &&
                  inputs.take(2).every((field) => field.enabled == true);
            }, 'login fields ready');
            await tester.enterText(fields.at(0), user);
            await tester.pump();
            await tester.enterText(fields.at(1), fixture.keyFor(user));
            await tester.pump();
            expect(
              tester.widget<TextField>(fields.at(0)).controller!.text,
              user,
            );
            expect(
              tester.widget<TextField>(fields.at(1)).controller!.text.length,
              43,
            );
            await tap(key, '登录');
          }

          Future<void> closeAfterSync(Key key) async {
            await until(
              () => status(key, '已同步').evaluate().isNotEmpty,
              'background login sync',
            );
            await tap(key, '关闭');
            await tester.pump(const Duration(milliseconds: 250));
          }

          Future<void> rename(Key key, String title) async {
            final app = state(key);
            app.edit(app.byId(8)!);
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 250));
            final field = inApp(
              key,
              find.byWidgetPredicate(
                (widget) =>
                    widget is TextField && widget.decoration?.hintText == '标题',
              ),
            );
            await tester.enterText(field, title);
            await tester.pump();
            await tap(key, '保存');
          }

          await launch(initial, emptyCalendar());
          await login(aKey, 'alice');
          await until(
            () => status(aKey, '保留现有本机数据').evaluate().isNotEmpty,
            'existing data requires confirmation',
          );
          await tap(aKey, '将本机日程加入账号');
          await closeAfterSync(aKey);
          await login(bKey, 'alice');
          await closeAfterSync(bKey);
          expect(state(bKey).byId(8)!['t'], '旧版合成日程');
          expect(state(bKey).byId(8)!['device_uid'], portableUid);
          expect(state(bKey).countdowns.single['id'], 9);
          expect(state(bKey).projects.single['description'], isNull);
          expect(state(aKey).projects.single['description'], '只在 A 存在的项目说明');
          state(bKey).projects.single['description'] = '只在 B 存在的项目说明';
          state(bKey).changed();
          expect(state(bKey).deviceCalendars, isEmpty);
          expect(state(bKey).notes, isEmpty);

          await rename(aKey, 'A 已保存');
          await until(
            () => state(bKey).byId(8)!['t'] == 'A 已保存',
            'A saves, B pulls',
          );
          expect(state(bKey).projects.single['description'], '只在 B 存在的项目说明');
          expect(
            jsonEncode(state(bKey).syncWorkspace).contains('项目说明'),
            isFalse,
          );
          await rename(bKey, 'B 已保存');
          await until(
            () => state(aKey).byId(8)!['t'] == 'B 已保存',
            'B saves, A pulls',
          );

          network.offline = true;
          await rename(aKey, 'A 离线保存');
          await until(() => saved(a, 'A 离线保存'), 'offline edit is durable');
          expect(state(bKey).byId(8)!['t'], 'B 已保存');
          network.offline = false;
          await until(
            () => state(bKey).byId(8)!['t'] == 'A 离线保存',
            'network recovers without a sync button',
          );

          network.offline = true;
          await rename(aKey, 'A 独立修改');
          await rename(bKey, 'B 独立修改');
          await until(
            () => saved(a, 'A 独立修改') && saved(b, 'B 独立修改'),
            'both offline changes saved',
          );
          network.offline = false;
          String? conflictClient() {
            for (final client in [aKey, bKey]) {
              if (inApp(
                client,
                find.byIcon(Icons.cloud_off_outlined),
              ).evaluate().isNotEmpty) {
                return client.value;
              }
            }
            return null;
          }

          await until(
            () => conflictClient() != null,
            'independent changes pause sync',
          );
          expect(state(aKey).byId(8)!['t'], 'A 独立修改');
          expect(state(bKey).byId(8)!['t'], 'B 独立修改');
          final conflicted = ValueKey(conflictClient()!);
          await openAccount(conflicted);
          await tap(conflicted, '查看冲突');
          await tester.pump(const Duration(milliseconds: 250));
          await tap(conflicted, '同步云端版本');
          await until(
            () => status(conflicted, '已同步，冲突副本已存到本机').evaluate().isNotEmpty,
            'conflict is resolved only after keeping a local copy',
          );
          final archive = directory.listSync().whereType<File>().singleWhere(
            (file) => file.path.contains('.conflict-'),
          );
          expect(archive.readAsStringSync(), contains('A 独立修改'));
          expect(archive.readAsStringSync(), contains('B 独立修改'));
          await tap(conflicted, '关闭');

          await disposeCloudClients(tester);
          final left = (await tester.runAsync(() => readCalendar(a)))!;
          final right = (await tester.runAsync(() => readCalendar(b)))!;
          final text = a.readAsStringSync();
          expect(text, isNot(contains(fixture.keyFor('alice'))));
          expect(text, contains('private-provider-id'));
          expect(b.readAsStringSync(), isNot(contains('private-provider-id')));
          await launch(left, right);
          await until(
            () =>
                inApp(
                  aKey,
                  find.byIcon(Icons.cloud_done_outlined),
                ).evaluate().isNotEmpty,
            'restart restores the session',
          );
          final aliceTitle = state(aKey).byId(8)!['t'];
          await openAccount(aKey);
          await tap(aKey, '退出登录');
          await until(
            () => status(aKey, '已退出，本机数据已保留').evaluate().isNotEmpty,
            'sign out retains local records',
          );
          await until(
            () => !File('${a.path}.cloud-session').existsSync(),
            'session removed',
          );
          expect(state(aKey).byId(8)!['t'], aliceTitle);
          await tap(aKey, '关闭');
          await login(aKey, 'bob');
          await closeAfterSync(aKey);
          expect(state(aKey).data, isEmpty);
          expect(state(aKey).notes, isEmpty);
          expect(state(bKey).byId(8)!['t'], aliceTitle);
          await openAccount(aKey);
          // Let an automatic poll start, but don't advance real TLS yet.
          // One tap must survive the busy interval without a second gesture.
          await tester.pump(const Duration(seconds: 13));
          await tester.pump();
          expect(state(aKey).cloudBusyForTest, isTrue);
          final logout = inApp(aKey, find.widgetWithText(TextButton, '退出登录'));
          final bobSignOut = tester.widget<TextButton>(logout).onPressed;
          expect(
            bobSignOut,
            isNotNull,
            reason: 'automatic polling must not disable sign out',
          );
          await tester.tap(logout);
          await tester.pump();
          expect(tester.widget<TextButton>(logout).onPressed, isNull);
          expect(status(aKey, '本次同步结束后退出登录'), findsOneWidget);
          await until(
            () => status(aKey, '已退出，本机数据已保留').evaluate().isNotEmpty,
            'second account signs out after the in-flight poll',
          );
          expect(File('${a.path}.cloud-session').existsSync(), isFalse);
          await tap(aKey, '关闭');
          await login(aKey, 'alice');
          await closeAfterSync(aKey);
          await until(
            () => !state(aKey).cloudBusyForTest,
            'original account is idle after returning',
          );
          // A callback retained by Bob's old dialog cannot sign Alice out.
          bobSignOut!();
          expect(state(aKey).cloudBusyForTest, isFalse);
          expect(File('${a.path}.cloud-session').existsSync(), isTrue);
          expect(state(aKey).byId(8)!['t'], aliceTitle);
          expect(state(aKey).deviceCalendars, contains('synthetic-calendar'));
          expect(state(aKey).notes['notes']['docs'].single['id'], 90);
        } finally {
          debugPrint('cloud acceptance: cleanup');
          await disposeCloudClients(tester);
          messenger.setMockMethodCallHandler(channel, null);
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
          await tester.runAsync(() async {
            await directory.delete(recursive: true);
          });
        }
      }, network);
    },
    skip: fixture.skip,
  );
}
