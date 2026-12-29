import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show debugDefaultTargetPlatformOverride;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';

import 'cloud_test_support.dart';
import 'loopback_cloud_fixture.dart';
import 'phone_exchange_fixture.dart';

class _RealHttpOverrides extends HttpOverrides {
  bool offline = false;

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    if (offline) throw const SocketException('synthetic disconnect');
    return super.createHttpClient(context);
  }
}

final _fixture =
    LoopbackCloudFixture(Platform.environment['PACE_SYNC_SERVER_ROOT'], const [
      'legacy_alice',
      'legacy_bob',
      'phone_alice',
      'phone_bob',
      'fast_alice',
      'fast_bob',
      'echo_alice',
      'echo_bob',
    ]);

void main() {
  if (!_fixture.skip) setUpAll(_fixture.start);
  for (final phoneCase in [false, true]) {
    _exerciseSchedule(phoneCase);
  }
  _exerciseSchedule(true, echoOnly: true);
  if (const bool.fromEnvironment('PACE_DEMO_FAST_SYNC') &&
      cloudDefaultOrigin.isNotEmpty &&
      cloudForegroundPoll(cloudOrigin(cloudDefaultOrigin)) ==
          const Duration(milliseconds: 700)) {
    _exerciseSchedule(true, fastRestart: true);
  }
}

void _exerciseSchedule(
  bool phoneCase, {
  bool fastRestart = false,
  bool echoOnly = false,
}) {
  final prefix =
      echoOnly
          ? 'echo'
          : fastRestart
          ? 'fast'
          : phoneCase
          ? 'phone'
          : 'legacy';

  testWidgets(
    echoOnly
        ? '自动回写后系统日历重编全部标识不产生新的云日程'
        : fastRestart
        ? '快速轮询下双端重启、面板交互和停写后继续接收云端变更'
        : phoneCase
        ? '两来源到一目标经 #69 HTTPS 的双向往返（合成系统日历）'
        : '双 Flutter 界面直连真实 #69 HTTPS 服务端：UI 点击升级旧日历数据、另一端自动切换无卡死、切后双向增改日程与倒数日及跨账号隔离',
    (tester) async {
      if (phoneCase) {
        // This fixture models Android, including verified deletion receipts
        // and removeLinked. EventKit deliberately exposes neither operation.
        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
      }
      final network = _RealHttpOverrides();
      await HttpOverrides.runWithHttpOverrides(() async {
        final dir =
            (await tester.runAsync(
              () => Directory.systemTemp.createTemp('pace-ui69-e2e-'),
            ))!;
        final origin = cloudOrigin(cloudDefaultOrigin);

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

        _fixture.diagnostics.clear();
        try {
          final dirA = Directory('${dir.path}/devA')..createSync();
          final dirB = Directory('${dir.path}/devB')..createSync();
          var fileA = File('${dirA.path}/pace-v1.json');
          final fileB = File('${dirB.path}/pace-v1.json');
          const aKey = ValueKey('ui69-client-a');
          const bKey = ValueKey('ui69-client-b');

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

          // The HTTP requests use a real clock. Advancing a 700 ms timer by
          // 250 ms per 60 ms of I/O can start the next request before the
          // harness ever observes the preceding completion.
          const ioStep = Duration(milliseconds: 60);
          final step =
              cloudForegroundPoll(origin) < const Duration(seconds: 1)
                  ? ioStep
                  : const Duration(milliseconds: 250);
          Future<void> until(bool Function() predicate, String reason) async {
            for (var i = 0; i < 220; i++) {
              await tester.pump(step);
              await tester.runAsync(() => Future<void>.delayed(ioStep));
              await tester.pump();
              if (predicate()) return;
            }
            debugPrint(
              'TIMEOUT($reason): A=${state(aKey).data.length} B=${state(bKey).data.length} '
              'busyA=${state(aKey).cloudBusyForTest} busyB=${state(bKey).cloudBusyForTest} '
              'srvTail=${_fixture.diagnostics}',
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
            final username = '${prefix}_$user';
            await tester.enterText(fields.at(0), username);
            await tester.pump();
            await tester.enterText(fields.at(1), _fixture.keyFor(username));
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

          final initialA = emptyCalendar();
          initialA['seq'] = 10;
          initialA['notes'] = <String, dynamic>{
            'notes': <String, dynamic>{
              'docs': <Obj>[
                {
                  'id': 90,
                  'title': '本机未授权上传',
                  'f': 0,
                  'rows': [
                    {'t': '旧笔记仅本机'},
                  ],
                },
              ],
              'i': 0,
              'a': 0,
              'lastId': 90,
            },
          };
          initialA['data'] = <Obj>[
            {
              'id': 1,
              't': '旧快照日程',
              'd': 20812,
              's': 540,
              'e': 600,
              'p': 0,
              'group': 0,
              'priority': 3,
              'rem': 15,
              'loc': '',
              'remark': '',
              'due': 0,
              'done': false,
              'task': false,
            },
          ];

          await launch(phoneCase ? emptyCalendar() : initialA, emptyCalendar());
          await login(aKey, 'alice', importLocal: !phoneCase);
          await login(bKey, 'alice');
          if (!phoneCase)
            expect(state(bKey).data.any((e) => e['t'] == '旧快照日程'), isTrue);

          // Only the populated legacy account exposes the migration button.
          // Both polling modes start phone cases with an empty workspace.
          if (!phoneCase) {
            // 1. A 打开账号弹窗点击“升级旧日历数据”
            await openAccount(aKey);
            await tap(aKey, '升级旧日历数据');
            await tap(aKey, '已确认，升级测试账号');
            await until(
              () =>
                  inApp(
                    aKey,
                    find.textContaining('账号笔记和已完成的专注记录会自动同步'),
                  ).evaluate().isNotEmpty,
              'A shows upgraded incremental schedule mode',
            );
            await tap(aKey, '关闭');
          }

          if (phoneCase) {
            await exercisePhoneBridge(
              tester: tester,
              fastRestart: fastRestart,
              echoOnly: echoOnly,
              aKey: aKey,
              bKey: bKey,
              fileA: fileA,
              fileB: fileB,
              state: state,
              until: until,
              launch: launch,
              openAccount: openAccount,
              login: (key, user) => login(key, user),
              tap: tap,
            );
            return;
          }

          // 2. 切后 A 新增无时钟全天日程并修改旧日程标题 -> B 遇到旧入口 409 自动切换到 /v1/sync 并拉取更新
          final a = state(aKey);
          final b = state(bKey);
          final existingA = a.data.firstWhere((e) => e['t'] == '旧快照日程');
          expect(a.notes['notes']['docs'].single['localOnly'], isTrue);
          expect(jsonEncode(b.notes), isNot(contains('旧笔记仅本机')));
          a.notes['notes']['docs'].add(<String, dynamic>{
            'id': 91,
            'title': '登录后新笔记',
            'f': 0,
            'rows': [
              {'t': '新笔记测试内容'},
            ],
          });
          a.notes['notes']['lastId'] = 91;
          existingA['t'] = '切后改名日程';
          a.seq += 1;
          a.data.add({
            'id': a.seq,
            't': '切后无时钟全天',
            'd': 20815,
            'all_day': true,
            'endDay': 20817,
            'p': 0,
            'task': false,
            'done': false,
          });
          a.changed();

          await until(
            () =>
                jsonEncode(b.notes).contains('新笔记测试内容') &&
                b.data.any((e) => e['t'] == '切后改名日程') &&
                b.data.any((e) => e['t'] == '切后无时钟全天' && e['endDay'] == 20817),
            'B auto-adopts #69 cutover and pulls schedule updates from A',
          );

          // 3. B 端新增倒数日 -> A 端增量拉取看到新倒数日
          b.seq += 1;
          b.countdowns.add({'id': b.seq, 'day': 20830, 'title': '切后新建倒数日'});
          b.changed();

          await until(
            () => a.countdowns.any((c) => c['title'] == '切后新建倒数日'),
            'A pulls new countdown from B after cutover',
          );

          // #86: exercise the actual menu and detail actions. The other
          // device must see the unlink before the item's own tombstone.
          final projectId = ++a.seq;
          a.projects.add({
            'idx': projectId,
            'name': '临时项目',
            'groups': ['待办'],
            'start': a.today,
            'end': a.today + 3,
            'visible': true,
            'fold': false,
            'c': 'rose',
          });
          a.data.add({
            ...a.fresh(),
            'id': ++a.seq,
            'p': projectId,
            't': '项目日程',
          });
          a.changed();
          Obj? linked(PaceState client) =>
              client.data.where((row) => row['t'] == '项目日程').singleOrNull;
          await until(
            () =>
                b.projects.length == 1 &&
                linked(b)?['p'] == b.projects.single['idx'],
            'B sees linked item',
          );
          final itemId = linked(b)!['cloudId'];
          final reminderBeforeUnlink = b.reminderGeneration;
          final epochBeforeUnlink = b.identityEpoch;
          expect(reminderBeforeUnlink, isNotNull);
          final priorPage = a.page;
          a.showPage(1);
          await tester.pumpAndSettle();
          await tester.tap(inApp(aKey, find.byTooltip('项目操作')));
          await tester.pumpAndSettle();
          await tester.tap(status(aKey, '删除项目'));
          await tester.pumpAndSettle();
          await tap(aKey, '确认删除');
          await until(
            () => b.projects.isEmpty && linked(b)?['p'] == 0,
            'B keeps detached item after project deletion',
          );
          expect(linked(b)!['cloudId'], itemId);
          // Invalidate old UI actions, but do not re-alert existing items
          // when the same cloud rows only change their project assignment.
          expect(b.identityEpoch, greaterThan(epochBeforeUnlink));
          expect(b.reminderGeneration, reminderBeforeUnlink);

          network.offline = true;
          a.detail(linked(a)!);
          await tester.pumpAndSettle();
          await tester.tap(inApp(aKey, find.byTooltip('删除日程')));
          await tester.pumpAndSettle();
          await tap(aKey, '确认删除');
          await until(() => linked(a) == null, 'local delete persists offline');
          await tester.pump(const Duration(seconds: 3));
          expect(linked(b), isNotNull);
          network.offline = false;
          await until(
            () => linked(b) == null,
            'B receives tombstone after reconnect',
          );
          expect(b.data, hasLength(2));
          a.showPage(priorPage);
          await tester.pumpAndSettle();

          // 4. A 退出 alice 登录 bob -> bob 独立隔离，无 alice 日程/倒数日
          final aliceReminders = a.reminderGeneration;
          await openAccount(aKey);
          await tap(aKey, '退出登录');
          await until(
            () => status(aKey, '已退出，本机数据已保留').evaluate().isNotEmpty,
            'alice signed out',
          );
          await tap(aKey, '关闭');
          await login(aKey, 'bob');
          expect(state(aKey).reminderGeneration, isNot(aliceReminders));
          expect(state(aKey).data, isEmpty);
          expect(state(aKey).countdowns, isEmpty);
          expect(jsonEncode(state(aKey).notes), isNot(contains('新笔记测试内容')));
          expect(jsonEncode(state(bKey).notes), isNot(contains('旧笔记仅本机')));

          // The same device returns to an upgraded account, then a brand new
          // store signs in without a legacy workspace or an incremental cursor.
          await openAccount(aKey);
          await tap(aKey, '退出登录');
          await until(
            () => status(aKey, '已退出，本机数据已保留').evaluate().isNotEmpty,
            'bob signed out',
          );
          await tap(aKey, '关闭');
          await login(aKey, 'alice');
          expect(jsonEncode(state(aKey).notes), contains('旧笔记仅本机'));
          expect(state(aKey).data.length, 2);
          final cloudIds = state(aKey).data.map((e) => e['cloudId']).toSet();
          expect(cloudIds, hasLength(2));
          expect(cloudIds, isNot(contains(null)));
          await disposeCloudClients(tester);
          await tester.pump(const Duration(milliseconds: 100));
          fileA = File('${dir.path}/new-device.json');
          await launch(
            emptyCalendar(),
            jsonDecode(fileB.readAsStringSync()) as Obj,
          );
          await login(aKey, 'alice');
          final fresh = state(aKey);
          expect(
            fresh.data.map((e) => e['cloudId']),
            unorderedEquals(cloudIds),
          );
          expect(fresh.countdowns.single['title'], '切后新建倒数日');
          expect(jsonEncode(fresh.notes), contains('新笔记测试内容'));
          expect(jsonEncode(fresh.notes), isNot(contains('旧笔记仅本机')));

          // Invalidate an in-flight pull without changing the account or data.
          // The next poll must still use this connection's configured cadence.
          await until(() => !fresh.cloudBusyForTest, 'new device idle');
          final interval = cloudForegroundPoll(origin);
          await tester.pump(interval);
          expect(fresh.cloudBusyForTest, isTrue);
          final before = jsonEncode(fresh.workspace);
          final current = jsonDecode(before) as Obj;
          final parked = current.remove('cloudProfiles') as Obj? ?? {};
          final epoch = fresh.identityEpoch;
          fresh.publishWorkspaceForTest(current, parked: parked, pull: true);
          expect(fresh.identityEpoch, greaterThan(epoch));
          // Flush real I/O and all timers due now before advancing the
          // widget clock. Measure from idle, never from the start of I/O.
          for (var i = 0; i < 220 && fresh.cloudBusyForTest; i++) {
            await tester.runAsync(() => Future<void>.delayed(ioStep));
            await tester.pump(Duration.zero);
            if (fresh.cloudBusyForTest) await tester.pump(ioStep);
          }
          expect(fresh.cloudBusyForTest, isFalse);
          expect(jsonEncode(fresh.workspace), before);
          const tick = Duration(milliseconds: 1);
          await tester.pump(interval - tick);
          expect(fresh.cloudBusyForTest, isFalse);
          await tester.pump(tick);
          expect(
            fresh.cloudBusyForTest,
            isTrue,
            reason: '刷新作废旧请求后仍按当前连接的轮询间隔重新核对',
          );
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
    skip: _fixture.skip,
  );
}
