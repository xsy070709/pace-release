import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';
import 'package:pace/schedule_cutover_sync.dart';

import 'cloud_test_support.dart';
import 'loopback_cloud_fixture.dart';

enum _Case {
  conflict,
  groups,
  expiredDecisions,
  expiredConflict,
  manualLegacy,
  manualIncremental,
}

class _ToggleHttpOverrides extends HttpOverrides {
  bool offline = false;

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    if (offline) throw const SocketException('synthetic disconnect');
    return super.createHttpClient(context);
  }
}

void main() {
  final serverRoot = Platform.environment['PACE_SYNC_SERVER_ROOT'];
  // Each revocation must affect only the account created for that scenario.
  String accountFor(_Case scenario) => 'guard_${scenario.name.toLowerCase()}';
  final fixture = LoopbackCloudFixture(
    serverRoot,
    _Case.values.map(accountFor).toList(),
  );
  if (!fixture.skip) setUpAll(fixture.start);

  void checkSchedule(_Case scenario) => testWidgets(
    switch (scenario) {
      _Case.groups => '#73 仅在明确确认后升级，跨两套界面改名、调序和移除空组不改变待办归属',
      _Case.conflict =>
        '直连真实 #69 HTTPS 服务端：切后并发日程冲突弹窗解决双向收敛，以及改名占用分组返回 409 schedule_groups_append_only 给出明确 UI 提示',
      _Case.manualLegacy => '手动核对冲突收到 401 时退出旧会话，整库同步保留当前文件',
      _Case.manualIncremental => '手动核对冲突收到 401 时退出旧会话，增量同步保留当前文件',
      _Case.expiredDecisions => '账号窗口收到 401 后，隐藏旧笔记上传与日程升级确认，拒绝原按钮',
      _Case.expiredConflict => '账号窗口收到 401 后，隐藏冲突双方的标题，拒绝延迟回调',
    },
    (tester) async {
      final network = _ToggleHttpOverrides();
      await HttpOverrides.runWithHttpOverrides(() async {
        final dir =
            (await tester.runAsync(
              () => Directory.systemTemp.createTemp('pace-sched-conflict-69-'),
            ))!;
        final alice = accountFor(scenario);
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
          final dirA = Directory('${dir.path}/devA')..createSync();
          final dirB = Directory('${dir.path}/devB')..createSync();
          final fileA = File('${dirA.path}/pace-v1.json');
          final fileB = File('${dirB.path}/pace-v1.json');
          const aKey = ValueKey('ui69-conf-a');
          const bKey = ValueKey('ui69-conf-b');

          Future<void> launch(Obj left, Obj right) => tester.pumpWidget(
            Directionality(
              textDirection: TextDirection.ltr,
              child: Row(
                children: [
                  Expanded(
                    child: PaceApp(
                      key: aKey,
                      initial: left,
                      store: fileA,
                      time: () => DateTime(2026, 12, 25, 14, 0),
                    ),
                  ),
                  Expanded(
                    child: PaceApp(
                      key: bKey,
                      initial: right,
                      store: fileB,
                      time: () => DateTime(2026, 12, 25, 14, 0),
                    ),
                  ),
                ],
              ),
            ),
          );

          Finder inApp(Key key, Finder target) =>
              find.descendant(of: find.byKey(key), matching: target);
          PaceState state(Key key) =>
              tester.state(inApp(key, find.byType(PaceHome)));
          Finder status(Key key, String label) => inApp(key, find.text(label));

          Future<void> until(bool Function() predicate, String reason) async {
            for (var i = 0; i < 220; i++) {
              await tester.pump(const Duration(milliseconds: 250));
              await tester.runAsync(
                () => Future<void>.delayed(const Duration(milliseconds: 60)),
              );
              if (predicate()) return;
            }
            debugPrint(
              'TIMEOUT($reason): items=${state(aKey).data.length}/${state(bKey).data.length} '
              'srvTail=${fixture.diagnostics}',
            );
            expect(predicate(), isTrue, reason: reason);
          }

          Future<void> tap(Key key, String text) async {
            final btn = inApp(
              key,
              find.ancestor(
                of: find.text(text),
                matching: find.byWidgetPredicate((w) => w is ButtonStyleButton),
              ),
            );
            await until(() {
              final m = btn.evaluate().toList();
              return m.length == 1 &&
                  (m.single.widget as ButtonStyleButton).onPressed != null;
            }, 'button enabled: $text');
            await tester.tap(btn);
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 250));
          }

          Future<void> openAccount(Key key) async {
            final btn = inApp(
              key,
              find.byWidgetPredicate(
                (w) =>
                    w is IconButton && (w.tooltip?.startsWith('步调账号') ?? false),
              ),
            );
            await tester.tap(btn);
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 250));
          }

          Future<void> login(
            Key key,
            String user, {
            bool importLocal = false,
          }) async {
            await openAccount(key);
            final fields = inApp(key, find.byType(TextField));
            await until(() {
              final list = tester.widgetList<TextField>(fields).toList();
              return list.length >= 2 &&
                  list.take(2).every((f) => f.enabled == true);
            }, 'login fields ready');
            await tester.enterText(fields.at(0), user);
            await tester.pump();
            await tester.enterText(fields.at(1), fixture.keyFor(user));
            await tester.pump();
            await tap(key, '登录');
            if (importLocal) {
              await tap(key, '将本机日程加入账号');
            }
            await until(
              () => status(key, '已同步').evaluate().isNotEmpty,
              'synced after login ($user)',
            );
            await tap(key, '关闭');
          }

          int deniedRequests() => fixture.diagnostics.deniedRequests;

          Future<void> disableFixture() async {
            expect(deniedRequests(), 0);
            await tester.runAsync(() => fixture.disableAccount(alice));
          }

          // Real polling must clear both sessions while the routes stay open.
          Future<void> revokeAccount() async {
            final sessions = [
              for (final f in [fileA, fileB]) File('${f.path}.cloud-session'),
            ];
            expect(sessions.every((s) => s.existsSync()), isTrue);
            final clients = [state(aKey), state(bKey)];
            final before = jsonDecode(
              jsonEncode([
                for (final c in clients) [c.data, c.notes],
              ]),
            );
            await disableFixture();
            await until(
              () =>
                  clients.every((c) => !c.cloudBusyForTest) &&
                  sessions.every((f) => !f.existsSync()) &&
                  deniedRequests() >= 2,
              'both clients clear their sessions after revocation',
            );
            expect(deniedRequests(), 2);
            await tester.pump(const Duration(milliseconds: 350));
            expect([
              for (final c in clients) [c.data, c.notes],
            ], before);
            for (final (i, file) in [fileA, fileB].indexed) {
              final saved = jsonDecode(file.readAsStringSync());
              expect(saved['data'], before[i][0]);
              if (scenario == _Case.expiredDecisions) {
                expect(saved['notes'] ?? {}, before[i][1]);
              }
            }
          }

          Future<VoidCallback> openDecision(Key key, String label) async {
            final button = inApp(key, find.widgetWithText(TextButton, label));
            await until(
              () => tester.widget<TextButton>(button).onPressed != null,
              'decision button ready',
            );
            final action = tester.widget<TextButton>(button).onPressed!;
            await tap(key, label);
            return action;
          }

          Future<void> checkExpired(Key key, VoidCallback oldAction) async {
            expect(status(key, '账号或本机内容已变化，请关闭后重新打开。'), findsOneWidget);
            await tester.tap(status(key, '关闭').hitTestable());
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 350));
            // An already dispatched callback can arrive after the session ends.
            oldAction();
            await tester.pump(const Duration(milliseconds: 350));
            expect(tester.takeException(), isNull);
            expect(status(key, '登录已失效，请重新登录'), findsOneWidget);
            expect(inApp(key, find.byType(AlertDialog)), findsOneWidget);
          }

          final initialA = emptyCalendar();
          if (scenario == _Case.expiredDecisions) {
            initialA['notes'] = {
              'notes': {
                'lastId': 1,
                'docs': [
                  {
                    'id': 1,
                    'f': 0,
                    'title': '旧笔记',
                    'rows': [
                      {'t': '仅本机原稿'},
                    ],
                  },
                ],
              },
            };
          }
          initialA['seq'] = 10;
          initialA['projects'] = <Obj>[
            {
              'idx': 2,
              'name': '课程项目',
              'c': '#4f6d7a',
              'start': 20800,
              'end': 20830,
              'groups': ['待整理', '进行中'],
              'visible': true,
              'fold': false,
            },
          ];
          initialA['data'] = <Obj>[
            {
              'id': 1,
              't': '共享任务',
              'd': null,
              's': 540,
              'e': 600,
              'p': 2,
              'group': 1,
              'priority': 3,
              'rem': 15,
              'loc': '',
              'remark': '',
              'due': 0,
              'done': false,
              'task': true,
            },
          ];

          await launch(initialA, emptyCalendar());
          await login(aKey, alice, importLocal: true);
          await login(bKey, alice);

          await openAccount(aKey);
          if (scenario == _Case.expiredDecisions) {
            final upload = await openDecision(aKey, '将本机旧笔记加入账号');
            await openAccount(bKey);
            final migrate = await openDecision(bKey, '升级旧日历数据');
            final address = inApp(aKey, find.textContaining(' 的 $alice，'));
            final upgrade = status(bKey, '已确认，升级测试账号');
            expect(address, findsOneWidget);
            expect(upgrade, findsOneWidget);
            await revokeAccount();
            expect(address, findsNothing);
            expect(upgrade, findsNothing);
            expect(jsonEncode(state(bKey).notes), isNot(contains('仅本机原稿')));
            await checkExpired(aKey, upload);
            await checkExpired(bKey, migrate);
            return;
          }

          final a = state(aKey);
          final b = state(bKey);
          final legacy = scenario == _Case.manualLegacy;
          if (legacy) {
            await tap(aKey, '关闭');
          } else {
            // A 升级为记录级增量日程同步，等待 B 自动切入并拿到 cloudId
            await tap(aKey, '升级旧日历数据');
            await tap(aKey, '已确认，升级测试账号');
            await until(
              () =>
                  inApp(
                    aKey,
                    find.textContaining('账号笔记和已完成的专注记录会自动同步'),
                  ).evaluate().isNotEmpty,
              'A upgraded to #69',
            );
            await tap(aKey, '关闭');

            await until(
              () =>
                  b.data.any((e) => e['cloudId'] != null) &&
                  b.projects.any((p) => p['cloudId'] != null),
              'B auto-adopted #69 with cloudIds',
            );
          }

          if (scenario == _Case.groups) {
            final pid = a.projects.single['cloudId'] as String;
            final old = scheduleUuidV5(pid, 'group:0');
            final used = scheduleUuidV5(pid, 'group:1');
            a.showPage(1);
            await tester.pump();
            Future<void> showEditor(String label) async {
              final button = status(aKey, label);
              await until(
                () => button.evaluate().length == 1,
                'show group action: $label',
              );
              await tester.ensureVisible(button);
              await tester.pump(const Duration(milliseconds: 300));
              await tap(aKey, label);
            }

            await showEditor('升级项目分组');
            await tap(aKey, '取消');
            expect(a.projects.single['cloudGroupIds'], isNull);
            await showEditor('升级项目分组');
            await tap(aKey, '已确认，升级分组');
            await until(
              () =>
                  a.projects.single['cloudGroupIds'] != null &&
                  b.projects.single['cloudGroupIds'] != null,
              'both clients read back the per-project upgrade',
            );
            expect(b.projects.single['cloudGroupIds'], [old, used]);
            await showEditor('管理分组');
            final editor = inApp(
              aKey,
              find.byKey(ValueKey('group-name-$used')),
            );
            await tester.enterText(editor, '新名称');
            await tester.pump();
            final up = inApp(
              aKey,
              find.byWidgetPredicate(
                (w) => w is IconButton && w.tooltip == '上移',
              ),
            );
            await tester.tap(up.last);
            await tester.pump(const Duration(milliseconds: 300));
            final remove = inApp(
              aKey,
              find.byWidgetPredicate(
                (w) => w is IconButton && w.tooltip == '移除空组',
              ),
            );
            expect(tester.widget<IconButton>(remove.first).onPressed, isNull);
            await tester.tap(remove.last);
            await tester.pump(const Duration(milliseconds: 300));
            await tap(aKey, '保存分组');
            await until(
              () =>
                  b.projects.single['groups'].length == 1 &&
                  b.data.single['group'] == 0,
              'second client reads the new order and name',
            );
            for (final client in [a, b]) {
              expect(client.projects.single['cloudGroupIds'], [used]);
              expect(client.projects.single['groups'], ['新名称']);
              expect(client.data.single['t'], '共享任务');
              expect(client.data.single['group'], 0);
            }
            return;
          }

          // 1. 离线并发修改同一条 schedule_item -> 联网后触发日程冲突 -> 打开账号弹窗点击“查看日程冲突”并“保留本地草稿”
          network.offline = true;
          a.data.first['t'] = 'A端并发任务';
          a.changed();
          b.data.first['t'] = 'B端并发任务';
          b.changed();
          await until(
            () =>
                fileA.existsSync() &&
                fileA.readAsStringSync().contains('A端并发任务') &&
                fileB.existsSync() &&
                fileB.readAsStringSync().contains('B端并发任务'),
            'both offline schedule edits persisted before reconnect',
          );
          await tester.pump(const Duration(seconds: 2));
          network.offline = false;

          Key? conflictedKey;
          await until(() {
            for (final k in [aKey, bKey]) {
              if (inApp(
                k,
                find.byIcon(Icons.cloud_off_outlined),
              ).evaluate().isNotEmpty) {
                conflictedKey = k;
                return true;
              }
            }
            return false;
          }, 'schedule conflict indicator appears');

          await openAccount(conflictedKey!);
          if (legacy || scenario == _Case.manualIncremental) {
            // Only the manual decision may receive a 401 in this case.
            a.pauseCloudForTest();
            b.pauseCloudForTest();
            await until(
              () => !a.cloudBusyForTest && !b.cloudBusyForTest,
              'paused both pollers',
            );
            final key = conflictedKey!;
            final app = state(key);
            final file = key == aKey ? fileA : fileB;
            final other = key == aKey ? fileB : fileA;
            final epoch = app.identityEpoch;
            final before = jsonDecode(jsonEncode(app.data));
            final session = File('${file.path}.cloud-session');
            await tap(key, legacy ? '查看冲突' : '查看日程冲突');
            expect(session.existsSync(), isTrue);
            await disableFixture();
            await tap(key, legacy ? '同步云端版本' : '保留本地草稿');
            await until(
              () => !app.cloudBusyForTest && deniedRequests() > 0,
              'manual decision returned 401',
            );
            expect(deniedRequests(), 1);
            await tester.pump(const Duration(milliseconds: 350));
            expect(File('${other.path}.cloud-session').existsSync(), isTrue);
            expect(app.data, before);
            expect(jsonDecode(file.readAsStringSync())['data'], before);
            expect(
              session.existsSync(),
              isFalse,
              reason:
                  'a manual 401 must invalidate the session without waiting for polling',
            );
            expect(app.identityEpoch, greaterThan(epoch));
            expect(status(key, '登录已失效，请重新登录'), findsOneWidget);
            expect(status(key, '退出登录'), findsNothing);
            expect(status(key, '查看冲突'), findsNothing);
            expect(status(key, '查看日程冲突'), findsNothing);
            return;
          }
          if (scenario == _Case.expiredConflict) {
            final key = conflictedKey!;
            final review = await openDecision(key, '查看日程冲突');
            final details = inApp(
              key,
              find.descendant(
                of: find.byType(AlertDialog),
                matching: find.textContaining('本地草稿：'),
              ),
            );
            final text = tester.widget<Text>(details).data!;
            expect(text, contains('A端并发任务'));
            expect(text, contains('B端并发任务'));
            await revokeAccount();
            expect(details, findsNothing);
            expect(status(key, '保留本地草稿'), findsNothing);
            await checkExpired(key, review);
            expect(status(key, '查看日程冲突'), findsNothing);
            return;
          }
          await tap(conflictedKey!, '查看日程冲突');
          await tap(conflictedKey!, '保留本地草稿');
          await until(
            () => inApp(conflictedKey!, find.text('已同步')).evaluate().isNotEmpty,
            'review decision saved before dialog closes',
          );
          await tap(conflictedKey!, '关闭');

          final expectedTitle = conflictedKey == bKey ? 'B端并发任务' : 'A端并发任务';
          await until(
            () =>
                a.data.any((e) => e['t'] == expectedTitle) &&
                b.data.any((e) => e['t'] == expectedTitle) &&
                inApp(
                  conflictedKey!,
                  find.byIcon(Icons.cloud_off_outlined),
                ).evaluate().isEmpty,
            'resolved incremental schedule conflict propagates to both UIs',
          );

          // 2. 尝试改名被任务占用的分组 -> 服务端返回 409 schedule_groups_append_only -> 账号弹窗给出明确中文提示
          // No record references index 0. Even that group is append-only.
          a.projects.first['groups'] = ['改名非法', '进行中'];
          a.notes['notes'] = <String, dynamic>{
            'i': 0,
            'a': 0,
            'lastId': 75,
            'docs': <Obj>[
              {
                'id': 75,
                'f': 0,
                'title': '与分组同批的笔记',
                'rows': [
                  {'t': '保留正文'},
                ],
              },
            ],
          };
          a.recordFocusForSync('2026-12-25', 21);
          a.changed();
          await openAccount(aKey);
          await until(
            () =>
                inApp(
                  aKey,
                  find.textContaining('已有分组只能在末尾追加'),
                ).evaluate().isNotEmpty,
            'schedule_groups_append_only clear error message displayed in UI',
          );
          await tap(aKey, '关闭');
          expect(jsonEncode(a.notes), contains('保留正文'));
          expect(a.focusData['pendingSync'], hasLength(1));
          expect(b.projects.first['groups'], ['待整理', '进行中']);
          a.projects.first['groups'] = ['待整理', '进行中', '可追加'];
          a.changed();
          await until(
            () =>
                jsonEncode(b.notes).contains('保留正文') &&
                b.focusData['history']?['2026-12-25'] == 21 &&
                (b.projects.first['groups'] as List).length == 3 &&
                a.focusData['pendingSync'] == null,
            'rejected group edit leaves note and focus pending for exactly one retry',
          );
          expect(b.notes['notes']['docs'], hasLength(1));
          expect(a.focusData['pendingSync'], isNull);
        } finally {
          await disposeCloudClients(tester);
          messenger.setMockMethodCallHandler(channel, null);
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
          await tester.runAsync(() async {
            if (dir.existsSync()) dir.deleteSync(recursive: true);
          });
          await tester.pump(const Duration(milliseconds: 50));
        }
      }, network);
    },
    skip:
        fixture.skip ||
        scenario == _Case.groups &&
            !File('$serverRoot/pace/cloud_project_groups.py').existsSync(),
  );
  for (final scenario in _Case.values) {
    checkSchedule(scenario);
  }
}
