import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pace/note_incremental_sync.dart';
import 'package:pace/workspace_incremental_sync.dart';

extension _NoteFixture on WorkspaceIncrementalSyncEngine {
  Future<String> createNote(NoteSyncPayload payload) =>
      enqueueCreate('note', payload.toJson());
  Future<void> editNote(String id, NoteSyncPayload payload) =>
      enqueueUpdate('note', id, payload.toJson());
}

class _FakeSyncServer implements WorkspaceSyncTransport {
  String epoch = '11111111-1111-4111-8111-111111111111';
  int receiptFloor = 0;
  int seq = 0;
  int maxReceipts = 100;
  bool offline = false;
  bool dropNextPushResponse = false;

  final records = <String, SyncedWorkspaceRecord>{};
  final receipts =
      <
        String,
        ({
          String opId,
          String requestHash,
          int order,
          Map<String, dynamic> result,
        })
      >{};
  int receiptOrder = 0;
  final pushHistory = <Map<String, dynamic>>[];
  final pullCursors = <String?>[];

  void simulateRestoreRotateEpoch() {
    epoch = '22222222-2222-4222-8222-222222222222';
    receipts.clear();
    receiptFloor = 0;
    receiptOrder = 0;
  }

  @override
  Future<WorkspaceSyncPage> pullPage({String? cursor, int limit = 50}) async {
    if (offline) throw const SocketException('synthetic offline');
    pullCursors.add(cursor);
    if (cursor != null && !cursor.startsWith('$epoch:')) {
      throw const IncrementalSyncException(409, 'reset_required', '需要重建同步副本');
    }
    final afterSeq = cursor == null ? 0 : int.parse(cursor.split(':')[1]);
    final ordered =
        records.values.where((r) => r.seq > afterSeq).toList()
          ..sort((a, b) => a.seq.compareTo(b.seq));
    final page = ordered.take(limit).toList();
    final hasMore = ordered.length > limit;
    final nextSeq = page.isEmpty ? afterSeq : page.last.seq;
    return WorkspaceSyncPage(
      epoch: epoch,
      receiptFloor: receiptFloor,
      changes: page,
      cursor: '$epoch:$nextSeq',
      hasMore: hasMore,
    );
  }

  @override
  Future<SyncPushResponse> pushBatch({
    required String epoch,
    required int receiptFloor,
    required List<Map<String, dynamic>> mutations,
    String? scheduleNamespace,
  }) async {
    if (offline) throw const SocketException('synthetic offline');
    pushHistory.add({
      'epoch': epoch,
      'receipt_floor': receiptFloor,
      'mutations': jsonDecode(jsonEncode(mutations)),
    });
    if (epoch != this.epoch) {
      throw const IncrementalSyncException(409, 'reset_required', '需要重建同步副本');
    }

    final results = <SyncMutationResult>[];
    for (final m in mutations) {
      final opId = m['op_id'] as String;
      final hash = jsonEncode({
        'kind': m['kind'],
        'id': m['id'],
        'base_version': m['base_version'],
        'payload': m['payload'],
      });
      final existingReceipt = receipts[opId];
      if (existingReceipt != null) {
        if (existingReceipt.requestHash != hash) {
          throw const IncrementalSyncException(
            409,
            'operation_id_reused',
            '操作标识被复用但内容不一致',
          );
        }
        results.add(SyncMutationResult.fromJson(existingReceipt.result));
        continue;
      }
      if (receiptFloor < this.receiptFloor) {
        throw const IncrementalSyncException(
          409,
          'receipt_window_expired',
          '回执窗口已过期，请先拉取对账',
        );
      }

      final id = m['id'] as String;
      final baseVersion = m['base_version'] as int;
      final payload = m['payload'] as Map<String, dynamic>?;
      final current = records[id];
      final currentVersion = current?.version ?? 0;

      late final Map<String, dynamic> resultJson;
      if (baseVersion != currentVersion || (current?.deleted == true)) {
        resultJson = {
          'op_id': opId,
          'status': 'conflict',
          'record':
              current == null
                  ? null
                  : {
                    'kind': 'note',
                    'id': current.id,
                    'seq': current.seq,
                    'version': current.version,
                    'deleted': current.deleted,
                  },
        };
      } else {
        final next = SyncedWorkspaceRecord(
          kind: 'note',
          id: id,
          seq: ++seq,
          version: currentVersion + 1,
          deleted: payload == null,
          payload:
              payload == null
                  ? null
                  : NoteSyncPayload.fromJson(payload).toJson(),
        );
        records[id] = next;
        resultJson = {
          'op_id': opId,
          'status': 'applied',
          'record': {
            'kind': 'note',
            'id': next.id,
            'seq': next.seq,
            'version': next.version,
            'deleted': next.deleted,
          },
        };
      }
      receiptOrder++;
      receipts[opId] = (
        opId: opId,
        requestHash: hash,
        order: receiptOrder,
        result: resultJson,
      );
      while (receipts.length > maxReceipts) {
        final oldest = receipts.values.reduce(
          (a, b) => a.order < b.order ? a : b,
        );
        receipts.remove(oldest.opId);
        this.receiptFloor++;
      }
      results.add(SyncMutationResult.fromJson(resultJson));
    }

    if (dropNextPushResponse) {
      dropNextPushResponse = false;
      throw const SocketException(
        'simulated lost response after server commit',
      );
    }

    return SyncPushResponse(
      epoch: this.epoch,
      receiptFloor: this.receiptFloor,
      results: results,
    );
  }
}

void main() {
  test('离线创建、编辑、重试保留原 op_id，冲突保留草稿并拉取最新正文，tombstone 禁复用 ID', () async {
    final dir = Directory.systemTemp.createTempSync('pace-note-sync-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final server = _FakeSyncServer();

    final aFile = File('${dir.path}/acct-a.json');
    final bFile = File('${dir.path}/acct-b.json');
    final clientA = WorkspaceIncrementalSyncEngine(
      scope: 'acct_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
      storeFile: aFile,
      transport: server,
    );
    final clientB = WorkspaceIncrementalSyncEngine(
      scope: 'acct_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
      storeFile: bFile,
      transport: server,
    );

    // 1. Offline create & retry preserves identical op_id after lost response.
    server.offline = true;
    final noteId = await clientA.createNote(
      NoteSyncPayload(
        title: '合成笔记甲',
        folder: 0,
        rows: [const NoteSyncRow(text: '第一行')],
      ),
    );
    expect(clientA.outbox.length, 1);
    final firstOpId = clientA.outbox.single.opId;

    server.offline = false;
    server.dropNextPushResponse = true;
    await expectLater(clientA.sync(), throwsA(isA<SocketException>()));
    // Must still keep original op_id in outbox for idempotent replay.
    expect(clientA.outbox.single.opId, firstOpId);

    await clientA.sync();
    expect(clientA.outbox, isEmpty);
    expect(clientA.record('note', noteId)?.version, 1);
    // Both attempts used exact same op_id.
    expect(server.pushHistory.length, 2);
    expect(
      server.pushHistory[0]['mutations'][0]['op_id'],
      server.pushHistory[1]['mutations'][0]['op_id'],
    );

    // 2. Client B pulls page and both edit concurrently -> conflict preserves B's draft & fetches A's latest body.
    await clientB.sync();
    expect(clientB.record('note', noteId)?.payload?['title'], '合成笔记甲');

    await clientA.editNote(
      noteId,
      NoteSyncPayload(
        title: 'A 端更新标题',
        folder: 0,
        rows: [const NoteSyncRow(text: 'A 端正文')],
      ),
    );
    await clientA.sync();

    await clientB.editNote(
      noteId,
      NoteSyncPayload(
        title: 'B 端本地草稿',
        folder: 1,
        rows: [const NoteSyncRow(text: 'B 端草稿正文')],
      ),
    );
    await clientB.sync();

    expect(clientB.conflicts.containsKey('note:$noteId'), isTrue);
    final conflict = clientB.conflicts['note:$noteId']!;
    expect(conflict.localPayload?['title'], 'B 端本地草稿');
    expect(conflict.remoteRecord?.payload?['title'], 'A 端更新标题');
    expect(conflict.remoteRecord?.version, 2);

    // Resolve keeping local draft -> uses new op_id on base_version 2.
    await clientB.resolveDraft(
      clientB.conflicts['note:$noteId']!,
      keepLocal: true,
    );
    await clientB.sync();
    expect(clientB.conflicts, isEmpty);
    expect(clientB.record('note', noteId)?.version, 3);
    expect(clientB.record('note', noteId)?.payload?['title'], 'B 端本地草稿');

    // 3. Delete produces permanent tombstone; reusing deleted ID is rejected; restore creates new UUIDv4.
    await clientB.enqueueDelete('note', noteId);
    await clientB.sync();
    expect(clientB.record('note', noteId)?.deleted, isTrue);
    await expectLater(
      clientB.editNote(
        noteId,
        NoteSyncPayload(title: '禁止复用', folder: 0, rows: const []),
      ),
      throwsA(isA<StateError>()),
    );
    final restoredId = await clientB.createNote(
      NoteSyncPayload(title: '以新ID恢复', folder: 0, rows: const []),
    );
    expect(restoredId, isNot(noteId));
    await clientB.sync();
    expect(clientB.record('note', restoredId)?.version, 1);
  });

  test(
    '分页拉取先持久化再推进游标，处理 receipt_window_expired 与 reset_required 对账，拒绝附件与超限记录',
    () async {
      final dir = Directory.systemTemp.createTempSync('pace-note-sync-edge-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final server = _FakeSyncServer()..maxReceipts = 1;

      // Seed 3 remote notes to test pagination limit=1.
      for (var i = 1; i <= 3; i++) {
        final id = newSyncUuidV4();
        server.records[id] = SyncedWorkspaceRecord(
          kind: 'note',
          id: id,
          seq: ++server.seq,
          version: 1,
          deleted: false,
          payload:
              NoteSyncPayload(
                title: '远端笔记 $i',
                folder: 0,
                rows: [NoteSyncRow(text: '正文 $i')],
              ).toJson(),
        );
      }

      var failPersistOnce = true;
      final storeFile = File('${dir.path}/edge.json');
      final engine = WorkspaceIncrementalSyncEngine(
        scope: 'acct_bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
        storeFile: storeFile,
        transport: server,
        pageSize: 1,
        beforePersist: () {
          if (failPersistOnce) {
            failPersistOnce = false;
            throw const FileSystemException(
              'simulated disk full before page persist',
            );
          }
        },
      );

      // Failed page persistence must NOT advance cursor.
      await expectLater(engine.sync(), throwsA(isA<FileSystemException>()));
      expect(engine.cursor, isNull);
      expect(engine.records, isEmpty);

      // Retry pulls all 3 pages cleanly and persists cursor.
      await engine.sync();
      expect(engine.records.length, 3);
      expect(engine.cursor, isNotNull);

      // Trigger 409 receipt_window_expired: bind stale receipt_floor on an offline/failed attempt,
      // then let another client advance server receipt_floor before retry.
      final idA = await engine.createNote(
        NoteSyncPayload(title: '待对账笔记', folder: 0, rows: const []),
      );
      server.offline = true;
      await expectLater(engine.sync(), throwsA(isA<SocketException>()));
      server.offline = false;
      // Simulate first push failing before reaching server (op bound to stale receipt_floor=0).
      engine.outbox[0] = engine.outbox[0].bind(server.epoch, 0);
      // Another device pushes 2 ops to evict receipts and advance receipt_floor.
      final otherOp1 = newSyncUuidV4();
      final otherOp2 = newSyncUuidV4();
      await server.pushBatch(
        epoch: server.epoch,
        receiptFloor: server.receiptFloor,
        mutations: [
          {
            'op_id': otherOp1,
            'kind': 'note',
            'id': newSyncUuidV4(),
            'base_version': 0,
            'payload': {'title': '他端1', 'folder': 0, 'rows': []},
          },
        ],
      );
      await server.pushBatch(
        epoch: server.epoch,
        receiptFloor: server.receiptFloor,
        mutations: [
          {
            'op_id': otherOp2,
            'kind': 'note',
            'id': newSyncUuidV4(),
            'base_version': 0,
            'payload': {'title': '他端2', 'folder': 0, 'rows': []},
          },
        ],
      );
      expect(server.receiptFloor, greaterThan(0));
      final staleOpId = engine.outbox.single.opId;
      await engine.sync();
      // Engine hit 409 receipt_window_expired, reconciled instead of blindly resending stale op_id,
      // and succeeded with a new op_id and refreshed receipt_floor.
      expect(engine.outbox, isEmpty);
      expect(engine.record('note', idA)?.version, 1);
      final lastOpId =
          server.pushHistory.last['mutations'][0]['op_id'] as String;
      expect(lastOpId, isNot(staleOpId));

      // Trigger 409 reset_required via server DB restore rotating epoch.
      final idAfterRestore = await engine.createNote(
        NoteSyncPayload(title: '恢复后待提交', folder: 2, rows: const []),
      );
      server.simulateRestoreRotateEpoch();
      final count = server.pushHistory.length;
      await expectLater(
        engine.sync(),
        throwsA(isA<IncrementalSyncException>()),
      );
      expect(engine.reconcileRequired, isTrue);
      expect(engine.outbox.single.id, idAfterRestore);
      final reopened = WorkspaceIncrementalSyncEngine(
        scope: engine.scope,
        storeFile: storeFile,
        transport: server,
      );
      await expectLater(
        reopened.sync(),
        throwsA(isA<IncrementalSyncException>()),
      );
      expect(server.pushHistory.length, count);
      await reopened.reconcileAfterLogin();
      expect(reopened.epoch, server.epoch);
      expect(reopened.outbox, isEmpty);
      expect(server.pushHistory.length, count);
      final saved = reopened.conflicts['note:$idAfterRestore']!;
      expect(saved.localPayload?['title'], '恢复后待提交');
      await reopened.resolveDraft(saved, keepLocal: true);
      final nextId = reopened.outbox.single.id;
      expect(nextId, isNot(idAfterRestore));
      await reopened.sync();
      expect(reopened.record('note', nextId)?.version, 1);
      expect(server.records.containsKey(idAfterRestore), isFalse);

      // Reject attachments and oversized payloads without enqueuing.
      expect(
        () => NoteSyncPayload.fromLocalNoteDoc({
          'title': '带附件',
          'f': 0,
          'rows': [
            {'tag': 'img', 'src': '/tmp/a.png'},
          ],
        }),
        throwsA(isA<NoteSyncUnsupportedException>()),
      );
      expect(
        () => NoteSyncPayload(title: 'x' * 201, folder: 0, rows: const []),
        throwsFormatException,
      );
      expect(
        () => NoteSyncPayload(
          title: '超大正文',
          folder: 0,
          rows: [NoteSyncRow(text: 'a' * 17000)],
        ),
        throwsFormatException,
      );
    },
  );

  final serverRoot = Platform.environment['PACE_SYNC_SERVER_ROOT'];
  final cert = Platform.environment['PACE_CLOUD_TEST_CERT_FILE'];
  final key = Platform.environment['PACE_CLOUD_TEST_KEY_FILE'];
  final originStr = const String.fromEnvironment('PACE_CLOUD_ORIGIN');
  test(
    '真实回环 HTTPS 直连 #67 服务端验证纯文本笔记双端同步、冲突与 tombstone',
    () async {
      final dir = Directory.systemTemp.createTempSync('pace-sync67-e2e-');
      final python = Platform.environment['PACE_PYTHON'] ?? 'python';
      final db = '${dir.path}/sync67.sqlite3';
      final origin = Uri.parse(originStr);
      const serverScript = r'''
import json, ssl, sys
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
    print(json.dumps(users), flush=True)
    server.serve_forever()
''';
      final proc = await Process.start(python, [
        '-u',
        '-c',
        serverScript,
        db,
        '${origin.port}',
        cert!,
        key!,
      ], workingDirectory: serverRoot!);
      unawaited(proc.stderr.drain<void>());
      try {
        final users =
            jsonDecode(
                  await proc.stdout
                      .transform(utf8.decoder)
                      .transform(const LineSplitter())
                      .first
                      .timeout(const Duration(seconds: 10)),
                )
                as Map<String, dynamic>;

        final transportA = await HttpWorkspaceSyncTransport.signIn(
          origin: origin,
          username: 'alice',
          password: users['alice'] as String,
        );
        final transportB = await HttpWorkspaceSyncTransport.signIn(
          origin: origin,
          username: 'alice',
          password: users['alice'] as String,
        );
        final transportBob = await HttpWorkspaceSyncTransport.signIn(
          origin: origin,
          username: 'bob',
          password: users['bob'] as String,
        );

        final engA = WorkspaceIncrementalSyncEngine(
          scope: 'acct_alice_real_tls_test_0000000000',
          storeFile: File('${dir.path}/a.json'),
          transport: transportA,
        );
        final engB = WorkspaceIncrementalSyncEngine(
          scope: 'acct_alice_real_tls_test_0000000000',
          storeFile: File('${dir.path}/b.json'),
          transport: transportB,
        );
        final engBob = WorkspaceIncrementalSyncEngine(
          scope: 'acct_bob_real_tls_test_000000000000',
          storeFile: File('${dir.path}/bob.json'),
          transport: transportBob,
        );

        final noteId = await engA.createNote(
          NoteSyncPayload(
            title: '本机契约联调笔记',
            folder: 0,
            rows: const [
              NoteSyncRow(text: '待办一项', kind: 'check', checked: false),
            ],
          ),
        );
        await engA.sync();
        await engB.sync();
        await engBob.sync();

        expect(engB.record('note', noteId)?.payload?['title'], '本机契约联调笔记');
        expect(
          engB.record('note', noteId)?.payload?['rows'].single['checked'],
          isFalse,
        );
        expect(engBob.records, isEmpty);

        // Concurrent edit conflict against real #67 server.
        await engA.editNote(
          noteId,
          NoteSyncPayload(
            title: 'A 端先提交',
            folder: 0,
            rows: const [NoteSyncRow(text: 'A 正文')],
          ),
        );
        await engA.sync();

        await engB.editNote(
          noteId,
          NoteSyncPayload(
            title: 'B 端冲突草稿',
            folder: 1,
            rows: const [NoteSyncRow(text: 'B 草稿')],
          ),
        );
        await engB.sync();
        expect(
          engB.conflicts['note:$noteId']?.localPayload?['title'],
          'B 端冲突草稿',
        );
        expect(
          engB.conflicts['note:$noteId']?.remoteRecord?.payload?['title'],
          'A 端先提交',
        );

        await engB.resolveDraft(
          engB.conflicts['note:$noteId']!,
          keepLocal: true,
        );
        await engB.sync();
        await engA.sync();
        expect(engA.record('note', noteId)?.payload?['title'], 'B 端冲突草稿');
        expect(engA.record('note', noteId)?.version, 3);

        // Delete tombstone propagates to A.
        await engB.enqueueDelete('note', noteId);
        await engB.sync();
        await engA.sync();
        expect(engA.record('note', noteId)?.deleted, isTrue);
        expect(engA.record('note', noteId)?.payload, isNull);
      } finally {
        proc.kill();
        await proc.exitCode;
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      }
    },
    skip:
        serverRoot == null || cert == null || key == null || originStr.isEmpty,
  );
}
