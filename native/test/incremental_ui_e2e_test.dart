import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';

import 'cloud_test_support.dart';
import 'loopback_cloud_fixture.dart';

class _ToggleNetwork extends HttpOverrides {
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
    const ['offline_alice', 'sync_alice', 'sync_bob'],
  );
  if (!fixture.skip) setUpAll(fixture.start);

  void checkNotes({required bool offlineDelete}) => testWidgets(
    offlineDelete
        ? '离线删除 v1 并新增图片笔记，重启与附件预检后保留另一端 v2，确认后恢复'
        : '双 Flutter 界面直连真实 #68 HTTPS 服务端：图文笔记自动同步、专注统计同步、并发笔记冲突 UI 弹窗解决与跨账号彻底隔离',
    (tester) async {
      final network = _ToggleNetwork();
      await HttpOverrides.runWithHttpOverrides(() async {
        final dir =
            (await tester.runAsync(
              () => Directory.systemTemp.createTemp('pace-ui68-e2e-'),
            ))!;
        final alice = offlineDelete ? 'offline_alice' : 'sync_alice';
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
          const aKey = ValueKey('ui-client-a');
          const bKey = ValueKey('ui-client-b');

          final pngBytes = Uint8List.fromList([
            0x89,
            0x50,
            0x4e,
            0x47,
            0x0d,
            0x0a,
            0x1a,
            0x0a,
            ...utf8.encode('ui-e2e-synthetic-image'),
          ]);
          final localPic = File('${dirA.path}/demo.png')
            ..writeAsBytesSync(pngBytes);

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
              'TIMEOUT($reason): notesKeys=${state(aKey).notes.length}/${state(bKey).notes.length} '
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

          Future<void> login(Key key, String user) async {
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
            await until(
              () => status(key, '已同步').evaluate().isNotEmpty,
              'synced after login ($user)',
            );
            await tap(key, '关闭');
          }

          await launch(emptyCalendar(), emptyCalendar());
          await login(aKey, alice);
          await login(bKey, alice);

          // 1. Device A creates a note with an image attachment and triggers sync; Device B pulls it automatically.
          final a = state(aKey);
          final b = state(bKey);
          a.notes = {
            'notes': {
              'lastId': 1,
              'i': 0,
              'a': 0,
              'docs': <Obj>[
                {
                  'id': 1,
                  'title': '双端UI图文笔记',
                  'f': 0,
                  'rows': <Obj>[
                    {'t': '来自A端正文'},
                    {'tag': 'img', 'src': localPic.path},
                  ],
                },
              ],
            },
          };
          a.markNotesDirtyForSync();
          a.changed();

          await until(() {
            final docs = (b.notes['notes']?['docs'] as List?) ?? const [];
            return docs.any((d) => (d as Map)['title'] == '双端UI图文笔记');
          }, 'B pulls attachment note from A');

          final docB =
              ((b.notes['notes']['docs'] as List).firstWhere(
                    (d) => (d as Map)['title'] == '双端UI图文笔记',
                  )
                  as Map);
          final rowsB = (docB['rows'] as List).cast<Map>();
          expect(rowsB[0]['t'], '来自A端正文');
          expect(rowsB[1]['tag'], 'img');
          expect(File(rowsB[1]['src'] as String).readAsBytesSync(), pngBytes);

          if (offlineDelete) {
            final id = docB['cloudId'] as String;
            List<Obj> docs(Key key) =>
                (state(key).notes['notes']['docs'] as List).cast<Obj>();
            Obj? original(Key key) =>
                docs(key).where((d) => d['cloudId'] == id).firstOrNull;
            b.pauseCloudForTest();
            await until(
              () => !b.cloudBusyForTest && !a.cloudBusyForTest,
              'B is offline at v1',
            );
            original(aKey)!['title'] = 'A 的已提交版本 v2';
            a.changed();
            await until(
              () => original(aKey)?['syncVersion'] == 2,
              'A saved v2',
            );
            expect(original(bKey)?['syncVersion'], 1);
            final delete = b.localAction('删除笔记 #${docB['id']}')!;
            expect(delete.deleting, isTrue);
            String? receipt;
            unawaited(delete.commit!().then((value) => receipt = value));
            await until(() => receipt != null, 'confirmed local deletion');
            expect(receipt, contains('已删除'));
            expect(original(bKey), isNull);
            final book = b.notes['notes'] as Obj;
            final nextId = (book['lastId'] as int) + 1;
            book['lastId'] = nextId;
            (book['docs'] as List).add(<String, dynamic>{
              'id': nextId,
              'title': 'B 的新图片',
              'f': 0,
              'rows': <Obj>[
                {'tag': 'img', 'src': rowsB[1]['src']},
              ],
            });
            b.changed();
            await until(
              () => fileB.readAsStringSync().contains('B 的新图片'),
              'offline changes persisted',
            );
            final savedB = jsonDecode(fileB.readAsStringSync()) as Obj;
            expect(savedB['notes']['pendingDeletes'], [
              {'cloudId': id, 'baseVersion': 1},
            ]);
            await disposeCloudClients(tester);
            await tester.pump(const Duration(milliseconds: 100));
            await launch(jsonDecode(fileA.readAsStringSync()) as Obj, savedB);
            await until(
              () => docs(aKey).any((d) => d['title'] == 'B 的新图片'),
              'unrelated image replicated',
            );
            expect(original(aKey)?['title'], 'A 的已提交版本 v2');
            expect(original(aKey)?['syncVersion'], 2);
            state(bKey).showPage(2);
            await tester.pump();
            await tap(bKey, '处理笔记冲突');
            expect(inApp(bKey, find.text('确认删除云端版本')), findsOneWidget);
            expect(
              inApp(bKey, find.textContaining('A 的已提交版本 v2')),
              findsOneWidget,
            );
            await tap(bKey, '采用云端版本');
            await until(
              () => original(bKey)?['syncVersion'] == 2,
              'B explicitly adopts v2',
            );
            expect(original(bKey)?['title'], 'A 的已提交版本 v2');
            expect(docs(bKey).where((d) => d['cloudId'] == id), hasLength(1));
            return;
          }

          // 2. Device A completes a 25-minute focus session; Device B pulls daily total without losing its own paused timer.
          b.focusData['remaining'] = 900;
          a.focusData['minutes'] = 25;
          a.focusData['end'] =
              DateTime(2026, 12, 25, 13, 59).millisecondsSinceEpoch;
          a.tickFocus();

          await until(() {
            final hist = b.focusData['history'] as Map?;
            return hist != null && hist['2026-12-25'] == 25;
          }, 'B pulls focus total from A');
          expect(b.focusData['remaining'], 900);

          // 3. Concurrent note conflict -> UI banner appears on B, user resolves via dialog keeping B's draft -> propagates to A.
          network.offline = true;
          final docA =
              ((a.notes['notes']['docs'] as List).firstWhere(
                    (d) => (d as Map)['title'] == '双端UI图文笔记',
                  )
                  as Map);
          docA['title'] = 'A端并发修改';
          a.markNotesDirtyForSync();
          a.changed();

          docB['title'] = 'B端并发草稿';
          b.markNotesDirtyForSync();
          b.changed();

          await tester.pump(const Duration(seconds: 2));
          network.offline = false;

          // Switch B to Notes page and wait for conflict banner to appear on either A or B.
          a.showPage(2);
          b.showPage(2);
          await tester.pump();

          Key? conflictedKey;
          await until(() {
            for (final k in [aKey, bKey]) {
              if (inApp(k, find.text('处理笔记冲突')).evaluate().isNotEmpty) {
                conflictedKey = k;
                return true;
              }
            }
            return false;
          }, 'note conflict banner appears in UI');

          await tap(conflictedKey!, '处理笔记冲突');
          await until(
            () =>
                inApp(
                  conflictedKey!,
                  find.text('保留本地草稿'),
                ).evaluate().isNotEmpty,
            'conflict resolution dialog opened',
          );
          await tap(conflictedKey!, '保留本地草稿');

          final expectedWinner = conflictedKey == bKey ? 'B端并发草稿' : 'A端并发修改';
          await until(() {
            final aDocs = (a.notes['notes']?['docs'] as List?) ?? const [];
            final bDocs = (b.notes['notes']?['docs'] as List?) ?? const [];
            return aDocs.any((d) => (d as Map)['title'] == expectedWinner) &&
                bDocs.any((d) => (d as Map)['title'] == expectedWinner) &&
                inApp(conflictedKey!, find.text('处理笔记冲突')).evaluate().isEmpty;
          }, 'resolved conflict propagates to both UIs and clears banner');

          // 4. Switch A to bob -> Alice's synced notes & conflicts are completely isolated.
          a.showPage(5);
          await tester.pump();
          await openAccount(aKey);
          await tap(aKey, '退出登录');
          await until(
            () => status(aKey, '已退出，本机数据已保留').evaluate().isNotEmpty,
            'alice signed out',
          );
          await tap(aKey, '关闭');
          await login(aKey, 'sync_bob');
          final bobDocs = (a.notes['notes']?['docs'] as List?) ?? const [];
          expect(
            bobDocs.any((d) => (d as Map)['title'] == expectedWinner),
            isFalse,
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
    skip: fixture.skip,
  );
  checkNotes(offlineDelete: true);
  checkNotes(offlineDelete: false);
}
