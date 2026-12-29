import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';
import 'package:pace/workspace_incremental_sync.dart';

import 'cloud_test_support.dart';
import 'loopback_cloud_fixture.dart';

// Keep actual scoped subprocess I/O outside the widget test's fake clock.
class _Wire implements AssistantHistoryClient {
  _Wire(Directory folder, String python)
    : client = LocalAssistantClient(
        folder.path,
        executable: python,
        baseArguments: const [
          '-X',
          'utf8',
          '-B',
          'native/test/fixtures/calendar_reply.py',
        ],
        workingDirectory: Directory.current.parent.path,
      );
  final LocalAssistantClient client;
  @override
  bool canSyncHistory(String scope) => client.canSyncHistory(scope);
  final jobs = Queue<Future<void> Function()>();
  final writes = <String>[];

  Future<T> queue<T>(Future<T> Function() work) {
    final result = Completer<T>();
    jobs.add(() async {
      try {
        result.complete(await work().timeout(const Duration(seconds: 20)));
      } catch (e, s) {
        result.completeError(e, s);
      }
    });
    return result.future;
  }

  @override
  Future<void> switchScope(String scope, int epoch) =>
      queue(() => client.switchScope(scope, epoch));
  @override
  Future<Obj> request(String op, Obj body) {
    if (op == 'calendar_receipt') writes.add(body['state']);
    if (op == 'workspace_receipt') writes.add('workspace');
    return queue(() => client.request(op, body));
  }
}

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
    Platform.environment['PACE_SYNC_SERVER_ROOT'],
    const ['history_alice', 'history_bob'],
  );
  final python = Platform.environment['PACE_PYTHON'];
  final skip = fixture.skip || python == null;
  if (!skip) setUpAll(fixture.start);
  testWidgets('同账号日历和已核实的对话在另一端只展示，重启不重放', (t) async {
    final network = _Network();
    await HttpOverrides.runWithHttpOverrides(() async {
      final dir = Directory.systemTemp.createTempSync('pace-history-');
      t.view.physicalSize = const Size(1920, 1000);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.resetDevicePixelRatio);
      addTearDown(t.view.resetPhysicalSize);
      const credentials = MethodChannel('pace/cloud_credentials');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final saved = <Uint8List>[];
      messenger.setMockMethodCallHandler(credentials, (call) async {
        final data = call.arguments as Uint8List;
        if (call.method == 'seal') {
          saved.add(Uint8List.fromList(data));
          return Uint8List.fromList([saved.length - 1]);
        }
        return saved[data.single];
      });
      const a = ValueKey('A'), b = ValueKey('B');
      final clients = <_Wire>[];
      final stores = {
        for (final key in [a, b])
          key: File(
            '${(Directory('${dir.path}/${key.value}')..createSync()).path}/pace-v1.json',
          ),
      };
      _Wire wire(Key key) => clients[key == a ? 0 : 1];
      Finder inside(Key key, Finder target) =>
          find.descendant(of: find.byKey(key), matching: target);
      Finder label(Key key, String name) => inside(key, find.text(name));
      PaceState state(Key key) => t.state(inside(key, find.byType(PaceHome)));
      const tick = Duration(milliseconds: 200);
      Future<void> step() async {
        await t.pump(tick);
        await t.runAsync(() async {
          for (final c in clients) {
            while (c.jobs.isNotEmpty) {
              await c.jobs.removeFirst()();
            }
          }
          await Future<void>.delayed(const Duration(milliseconds: 30));
        });
      }

      Future<void> until(bool Function() ok, String reason) async {
        for (var n = 0; n < 240; n++) {
          await step();
          if (ok()) return;
        }
        fail('等待超时，$reason');
      }

      Future<void> start() async {
        await t.runAsync(() async {
          for (final file in stores.values) {
            clients.add(
              _Wire(Directory('${file.parent.path}/assistant'), python!),
            );
          }
        });
        await t.pumpWidget(
          Directionality(
            textDirection: TextDirection.ltr,
            child: Row(
              children: [
                for (final key in [a, b])
                  Expanded(
                    child: PaceApp(
                      key: key,
                      store: stores[key],
                      initial:
                          stores[key]!.existsSync()
                              ? jsonDecode(stores[key]!.readAsStringSync())
                              : emptyCalendar(),
                      assistant: wire(key),
                      time: () => DateTime(2026, 12, 20, 8),
                    ),
                  ),
              ],
            ),
          ),
        );
        await step();
      }

      Future<void> stop() async {
        for (final s in t.stateList<PaceState>(find.byType(PaceHome))) {
          s.pauseCloudForTest();
        }
        await until(
          () =>
              !t
                  .stateList<PaceState>(find.byType(PaceHome))
                  .any((s) => s.cloudBusyForTest),
          '两端停止轮询',
        );
        await disposeCloudClients(t);
        await step();
        await t.runAsync(() async {
          for (final c in clients) {
            await c.client.close().timeout(const Duration(seconds: 12));
          }
        });
        clients.clear();
      }

      Future<void> tap(Finder finder) async {
        await until(() => finder.evaluate().length == 1, '可见控件');
        await t.ensureVisible(finder);
        await step();
        await t.tap(finder);
        await step();
        await step();
      }

      Future<void> button(Key key, String name) async {
        final f = inside(
          key,
          find.ancestor(
            of: find.text(name),
            matching: find.byWidgetPredicate((w) => w is ButtonStyleButton),
          ),
        );
        await until(
          () =>
              f.evaluate().length == 1 &&
              t.widget<ButtonStyleButton>(f).onPressed != null,
          '可点 $name',
        );
        await tap(f);
      }

      Future<void> openAccount(Key key) => tap(
        inside(
          key,
          find.byWidgetPredicate(
            (w) => w is IconButton && (w.tooltip?.startsWith('步调账号') ?? false),
          ),
        ),
      );
      Future<void> login(Key key, String name) async {
        await openAccount(key);
        final fields = inside(key, find.byType(TextField));
        await until(
          () =>
              t
                  .widgetList<TextField>(fields)
                  .where((f) => f.enabled == true)
                  .length >=
              2,
          '登录表单',
        );
        await t.enterText(fields.at(0), name);
        await step();
        await t.enterText(fields.at(1), fixture.keyFor(name));
        await step();
        await button(key, '登录');
        await until(() => label(key, '已同步').evaluate().isNotEmpty, '登录后自动同步');
        await button(key, '关闭');
      }

      Future<void> openAssistant(Key key) async {
        state(key).showPage(4);
        // The first frame schedules initialization after build.
        await step();
        await step();
        await until(
          () => t
              .widgetList<TextField>(inside(key, find.byType(TextField)))
              .any((f) => !f.readOnly),
          '助手可用',
        );
      }

      Future<void> send(Key key, String text) async {
        await t.enterText(inside(key, find.byType(TextField)), text);
        await step();
        expect(
          t
              .widget<TextField>(inside(key, find.byType(TextField)))
              .controller!
              .text,
          text,
        );
        await tap(inside(key, find.byTooltip('发送')));
        await until(
          () => t
              .widgetList<TextField>(inside(key, find.byType(TextField)))
              .any((f) => !f.readOnly),
          '助手已回复',
        );
      }

      const agenda = '12月23日19:00-20:00答辩。12月24日19:00-20:00彩排。撤回上一条。';
      const claim = '把答辩放到12月23日19:00。';
      const alice = 'history_alice';
      try {
        await start();
        await login(a, alice);
        await openAssistant(a);
        await send(a, agenda);
        await tap(inside(a, find.byType(CheckboxListTile)));
        await tap(label(a, '确认写入日历'));
        await until(
          () => label(a, '本机日历 · 当时已保存 1 项').evaluate().isNotEmpty,
          '本机回执',
        );
        expect(wire(a).writes, ['saving', 'saved']);
        await send(a, claim);
        expect(label(a, '本机日历 · 本轮未写入'), findsOneWidget);
        expect(state(a).data, hasLength(1));
        await login(b, alice);
        await until(() => state(b).data.length == 1, '乙端收到一项答辩');
        expect(state(b).data.single['t'], '答辩');
        for (var i = 0; i < 12; i++) {
          await step();
        }
        await openAssistant(b);
        for (final restart in [false, true]) {
          if (restart) {
            expect(wire(a).writes, ['saving', 'saved']);
            expect(wire(b).writes, isEmpty);
            await stop();
            await start();
            await until(
              () =>
                  state(b).assistantScope != 'local' &&
                  state(b).data.length == 1,
              '重启后恢复',
            );
            await openAssistant(b);
            expect(wire(a).writes, isEmpty);
          }
          await until(
            () => label(b, '原设备日历 · 本轮未写入').evaluate().isNotEmpty,
            '乙端自动显示第二轮历史',
          );
          final history = await t.runAsync(
            () => wire(b).client.request('assistant_state', {}),
          );
          final messages = List<Obj>.from(history!['messages']);
          expect(messages, hasLength(4), reason: '日历已同步，另一端应有两轮助手历史');
          expect(messages.first['text'], agenda);
          expect(messages[1]['calendar_write']['state'], 'saved');
          expect(messages[2]['text'], claim);
          expect(messages.last['calendar_write']['state'], 'not_written');
          expect(label(b, '行，给你记上了。'), findsOneWidget);
          expect(label(b, '原设备日历 · 当时已保存 1 项'), findsOneWidget);
          expect(label(b, '原设备日历 · 本轮未写入'), findsOneWidget);
          expect(label(b, '确认写入日历'), findsNothing);
          expect(inside(b, find.byType(CheckboxListTile)), findsNothing);
          expect(wire(b).writes, isEmpty);
          expect(state(b).data, hasLength(1));
        }
        await openAssistant(a);
        await send(a, '记住 会议偏好=下午');
        Future<bool> fact(Key key, String? value) async {
          final data = await t.runAsync(
            () => wire(key).client.request('assistant_state', {}),
          );
          final items = List<Obj>.from(
            data!['memories'],
          ).where((item) => item['key'] == '会议偏好');
          return value == null
              ? items.isEmpty
              : items.length == 1 && items.single['value'] == value;
        }

        Future<void> waitFact(
          Key from,
          Key to,
          String? value,
          String phase,
        ) async {
          expect(await fact(from, value), isTrue, reason: '$phase：发送端状态不符');
          // A pull already in flight can miss the sender's next upload.
          // Allow three poll intervals plus the previous 180 I/O ticks for
          // real HTTPS and assistant subprocesses outside the fake clock.
          final poll = cloudForegroundPoll(cloudOrigin(cloudDefaultOrigin));
          final budget = poll * 3 + tick * 180;
          for (var n = 1; tick * n <= budget; n++) {
            await step();
            if (n % 5 == 0 && await fact(to, value)) {
              expect(await fact(from, value), isTrue, reason: '$phase：发送端值回退');
              return;
            }
          }
          fail(
            '$phase：接收端未收敛，轮询间隔 $poll，等待上限 $budget，'
            '发送端忙=${state(from).cloudBusyForTest}，接收端忙=${state(to).cloudBusyForTest}',
          );
        }

        await waitFact(a, b, '下午', '甲端新增记忆');
        await send(b, '记住 会议偏好=上午');
        await waitFact(b, a, '上午', '乙端修改记忆');
        await send(a, '忘记 会议偏好');
        await waitFact(a, b, null, '甲端遗忘记忆');

        // Do not move pending controls, or replace B's draft when new
        // display records arrive. Only the completed question is portable.
        network.offline = true;
        const pending = '12月23日19:00-20:00答辩。12月24日19:00-20:00彩排。';
        const question = '今天有什么安排？';
        final field = inside(b, find.byType(TextField));
        await t.enterText(field, '乙端未发送草稿');
        await send(a, pending);
        expect(label(a, '确认写入日历'), findsOneWidget);
        await send(a, question);
        expect(label(a, '请问要查看哪一组？'), findsOneWidget);
        await t.pump(const Duration(seconds: 15));
        for (var i = 0; i < 6; i++) {
          await step();
        }
        expect(label(b, question), findsNothing);
        network.offline = false;
        await until(
          () => label(b, question).evaluate().isNotEmpty,
          '重连后补传已结束的一轮',
        );
        expect(t.widget<TextField>(field).controller!.text, '乙端未发送草稿');
        expect(label(b, pending), findsNothing);
        expect(label(b, '确认写入日历'), findsNothing);
        expect(wire(b).writes, isEmpty);
        expect(state(b).data, hasLength(1));
        final copy = await t.runAsync(
          () => wire(b).client.request('assistant_state', {}),
        );
        expect((copy!['messages'] as List).length, 6);
        expect(jsonEncode(copy['messages']), isNot(contains('calendar_turn')));

        // Save a real local note via the confirmation dialog. Its display
        // receipt must not give the second device a recent tool reference.
        await t.enterText(inside(a, find.byType(TextField)), '新建笔记「汇报材料」：合成正文');
        await step();
        await tap(inside(a, find.byTooltip('发送')));
        await tap(label(a, '确认保存'));
        await until(
          () => label(b, '原设备已保存 · 新建 · 笔记 1 项').evaluate().isNotEmpty,
          '另一端只收到工作区操作摘要',
        );
        await until(
          () => jsonEncode(state(b).notes).contains('汇报材料'),
          '笔记原件独立同步',
        );
        // Each restart creates a new pair of helper processes.
        expect(wire(a).writes, ['workspace']);
        expect(wire(b).writes, isEmpty);
        expect(label(b, '确认保存'), findsNothing);
        expect(t.widget<TextField>(field).controller!.text, '乙端未发送草稿');
        final display = await t.runAsync(
          () => wire(b).client.request('assistant_state', {}),
        );
        final text = jsonEncode(display!['messages']);
        expect(text, isNot(contains('合成正文')));
        expect(text, isNot(contains('汇报材料')));
        expect(text, isNot(contains('#')));
        expect((display['messages'] as List).last['workspace'], isTrue);
        expect((display['messages'] as List).last['synced'], isTrue);
        await t.enterText(field, '新建笔记「乙端清单」：反向合成正文');
        await step();
        await tap(inside(b, find.byTooltip('发送')));
        await tap(label(b, '确认保存'));
        await until(
          () =>
              label(a, '原设备已保存 · 新建 · 笔记 1 项').evaluate().isNotEmpty &&
              jsonEncode(state(a).notes).contains('乙端清单'),
          '甲端收到乙端确认过的笔记和只读摘要',
        );
        expect(wire(a).writes, ['workspace']);
        expect(wire(b).writes, ['workspace']);
        for (final key in [a, b]) {
          final docs = state(key).notes['notes']['docs'] as List;
          expect(docs.where((doc) => doc['title'] == '汇报材料'), hasLength(1));
          expect(docs.where((doc) => doc['title'] == '乙端清单'), hasLength(1));
        }
        state(b).showPage(5);
        await step();
        await openAccount(b);
        await button(b, '退出登录');
        await until(
          () => label(b, '已退出，本机数据已保留').evaluate().isNotEmpty,
          '乙端注销会话',
        );
        await button(b, '关闭');
        await login(b, 'history_bob');
        await openAssistant(b);
        final other = await t.runAsync(
          () => wire(b).client.request('assistant_state', {}),
        );
        expect(other!['messages'], isEmpty);
        expect(other['memories'], isEmpty);
        expect(jsonEncode(state(b).notes), isNot(contains('汇报材料')));
        expect(t.widget<TextField>(field).controller!.text, isEmpty);
        expect(state(b).data, isEmpty);
        expect(state(a).data, hasLength(1));

        // A legacy client could upload confident prose with no receipt.
        // Add a tied position later, in the opposite order from the IDs.
        const old = '明晚七点有答辩。', claimOnly = '行，已经帮你保存好了。';
        const later = '还有哪些安排？', reply = '尚未增加新的日程。';
        const unknown = '原设备日历 · 写入结果未核实，请打开日历核对';
        const notWritten = '原设备日历 · 本轮未写入';
        const kind = SyncRecordKind.assistantTurn;
        const bob = 'history_bob';
        // Pump outstanding widget requests before runAsync stops the fake
        // clock. The loopback listener accepts TLS handshakes serially.
        Future<void> idle() => until(
          () => !state(a).cloudBusyForTest && !state(b).cloudBusyForTest,
          '等待本轮请求结束',
        );
        state(a).pauseCloudForTest();
        await idle();
        final remote =
            (await t.runAsync(() async {
              final client = await HttpWorkspaceSyncTransport.signIn(
                origin: cloudOrigin(cloudDefaultOrigin),
                username: bob,
                password: fixture.keyFor(bob),
              );
              addTearDown(client.abort);
              return WorkspaceIncrementalSyncEngine(
                scope: bob,
                storeFile: File('${dir.path}/legacy.json'),
                transport: client,
                pageSize: 1,
              );
            }))!;
        Future<void> publish({required bool legacy}) async {
          await idle();
          await t.runAsync(() async {
            await remote.refresh();
            expect(remote.assistantHistory, isTrue);
            await remote.enqueueCreate(
              kind,
              {
                'thread_id': 'cccccccc-cccc-4ccc-8ccc-cccccccccccc',
                'thread_name': '默认',
                'position': 1,
                'user': legacy ? old : later,
                'assistant': legacy ? claimOnly : reply,
                if (!legacy)
                  'calendar_write': {
                    'state': 'not_written',
                    'count': 0,
                    'editable_count': 0,
                  },
              },
              explicitId:
                  legacy
                      ? 'eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee'
                      : '11111111-1111-4111-8111-111111111111',
            );
            await remote.sync();
          });
        }

        await publish(legacy: true);
        await until(() => label(b, unknown).evaluate().isNotEmpty, '旧文本未核实');
        expect(label(b, claimOnly), findsOneWidget);
        expect(label(b, notWritten), findsNothing);
        await publish(legacy: false);
        for (final restart in [false, true]) {
          if (restart) {
            await stop();
            await start();
            await until(() => state(b).assistantScope != 'local', '恢复乙端账号');
            await openAssistant(b);
          }
          await until(
            () =>
                label(b, unknown).evaluate().isNotEmpty &&
                label(b, notWritten).evaluate().isNotEmpty,
            '同一位置的两个结果均可见',
          );
          expect(
            t.getTopLeft(label(b, notWritten)).dy,
            lessThan(t.getTopLeft(label(b, unknown)).dy),
          );
          expect(label(b, '原设备日历 · 当时已保存 1 项'), findsNothing);
          expect(label(b, '确认写入日历'), findsNothing);
          expect(inside(b, find.byType(CheckboxListTile)), findsNothing);
          expect(wire(b).writes, restart ? isEmpty : equals(['workspace']));
          expect(state(b).data, isEmpty);
          final savedState = await t.runAsync(
            () => wire(b).client.request('assistant_state', {}),
          );
          final messages = (savedState!['messages'] as List).cast<Obj>();
          expect(messages.map((m) => m['text']), [
            later,
            reply,
            old,
            claimOnly,
          ]);
          expect(messages.last['calendar_write'], isNull);
          expect(jsonEncode(messages), isNot(contains('calendar_turn')));
        }
        state(a).pauseCloudForTest();
        state(b).pauseCloudForTest();
        await idle();
        await t.runAsync(remote.refresh);
        final rows = remote.recordsOf(kind);
        expect(rows.map((r) => r.version), [1, 1]);
        expect(rows.first.payload!.containsKey('calendar_write'), isFalse);
        expect(rows.first.id.compareTo(rows.last.id), greaterThan(0));
      } finally {
        try {
          await stop();
        } finally {
          messenger.setMockMethodCallHandler(credentials, null);
          if (dir.existsSync()) dir.deleteSync(recursive: true);
        }
      }
    }, network);
  }, skip: skip);
}
