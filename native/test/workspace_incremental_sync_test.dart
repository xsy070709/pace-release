import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pace/note_incremental_sync.dart';
import 'package:pace/workspace_incremental_sync.dart';

class _MultiDomainFakeServer implements WorkspaceSyncTransport {
  String epoch = '33333333-3333-4333-8333-333333333333';
  int receiptFloor = 0;
  int seq = 0;
  final records = <String, SyncedWorkspaceRecord>{};
  final receipts = <String, SyncMutationResult>{};

  String _key(String kind, String id) => '$kind:$id';

  @override
  Future<WorkspaceSyncPage> pullPage({String? cursor, int limit = 50}) async {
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
    if (epoch != this.epoch) {
      throw const IncrementalSyncException(409, 'reset_required', 'reset');
    }
    final results = <SyncMutationResult>[];
    for (final m in mutations) {
      final opId = m['op_id'] as String;
      if (receipts.containsKey(opId)) {
        results.add(receipts[opId]!);
        continue;
      }
      final kind = m['kind'] as String;
      final id = m['id'] as String;
      final base = m['base_version'] as int;
      final payload =
          m['payload'] == null
              ? null
              : Map<String, dynamic>.from(m['payload'] as Map);
      final k = _key(kind, id);
      final current = records[k];
      final curVer = current?.version ?? 0;
      late SyncMutationResult res;
      if (base != curVer || current?.deleted == true) {
        res = SyncMutationResult(
          opId: opId,
          status: 'conflict',
          recordMeta:
              current == null
                  ? null
                  : {
                    'kind': current.kind,
                    'id': current.id,
                    'seq': current.seq,
                    'version': current.version,
                    'deleted': current.deleted,
                  },
        );
      } else {
        final next = SyncedWorkspaceRecord(
          kind: kind,
          id: id,
          seq: ++seq,
          version: curVer + 1,
          deleted: payload == null,
          payload: payload,
        );
        records[k] = next;
        res = SyncMutationResult(
          opId: opId,
          status: 'applied',
          recordMeta: {
            'kind': next.kind,
            'id': next.id,
            'seq': next.seq,
            'version': next.version,
            'deleted': next.deleted,
          },
        );
      }
      receipts[opId] = res;
      results.add(res);
    }
    return SyncPushResponse(
      epoch: this.epoch,
      receiptFloor: this.receiptFloor,
      results: results,
    );
  }
}

void main() {
  test(
    'assistant_turn 剥离预览并拦截凭据，memory 遗忘联动历史修订同批提交，focus_entry 逐条汇总且禁止重放工具',
    () async {
      final dir = Directory.systemTemp.createTempSync('pace-ws-sync-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final server = _MultiDomainFakeServer();

      final a = WorkspaceIncrementalSyncEngine(
        scope: 'acct_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
        storeFile: File('${dir.path}/a.json'),
        transport: server,
      );
      final b = WorkspaceIncrementalSyncEngine(
        scope: 'acct_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
        storeFile: File('${dir.path}/b.json'),
        transport: server,
      );

      // 1. Assistant turn strips pending preview and rejects credentials.
      expect(
        () => AssistantTurnPayload.sanitized(
          threadId: newSyncUuidV4(),
          threadName: '默认',
          position: 1,
          user: '我的 api_key=sk-1234567890abcdef',
          assistant: '已收到',
        ),
        throwsA(isA<SyncSanitizationException>()),
      );

      final threadId = newSyncUuidV4();
      final turnPayload = AssistantTurnPayload.sanitized(
        threadId: threadId,
        threadName: '项目规划',
        position: 1,
        user: '记住 办公地点=新楼302，明天安排评审',
        assistant: '已记住办公地点。\n待确认的预览，未核实写入：\n1. 新增 明天 10:00 评审',
      );
      expect(turnPayload.assistant, '已记住办公地点。');
      expect(turnPayload.assistant, isNot(contains('待确认的预览')));

      final turnId = await a.enqueueCreate(
        SyncRecordKind.assistantTurn,
        turnPayload.toJson(),
      );
      final memId = await a.enqueueCreate(
        SyncRecordKind.memory,
        MemorySyncPayload(key: '办公地点', value: '新楼302').toJson(),
      );
      await a.enqueueCreate(
        SyncRecordKind.focusEntry,
        FocusEntryPayload(day: '2026-12-25', minutes: 25).toJson(),
      );
      await a.enqueueCreate(
        SyncRecordKind.focusEntry,
        FocusEntryPayload(day: '2026-12-25', minutes: 45).toJson(),
      );
      await a.sync();

      // Device B pulls all 3 domains; focus daily totals aggregate accurately without duplicating.
      await b.sync();
      expect(b.dailyFocusMinutes('2026-12-25'), 70);
      expect(
        b.recordsOf(SyncRecordKind.memory).single.payload?['value'],
        '新楼302',
      );
      final syncedTurns = b.displayAssistantTurns(threadId);
      expect(syncedTurns.single.assistant, '已记住办公地点。');

      // 2. Forgetting a memory also enqueues redacted assistant_turn revision in the same batch.
      await a.enqueueMemoryForgetWithHistoryRedaction(
        memoryId: memId,
        redactedValue: '新楼302',
      );
      expect(a.outbox.length, 2);
      await a.sync();

      await b.sync();
      expect(b.record(SyncRecordKind.memory, memId)?.deleted, isTrue);
      final turnAfterForget = b.record(SyncRecordKind.assistantTurn, turnId);
      expect(turnAfterForget?.version, 2);
      expect(turnAfterForget?.payload?['user'], contains('[已移除]'));
      expect(turnAfterForget?.payload?['user'], isNot(contains('新楼302')));

      // 3. Invalid focus date/minutes are rejected locally.
      expect(
        () => FocusEntryPayload(day: '2026-02-29', minutes: 25),
        throwsFormatException,
      );
      expect(
        () => FocusEntryPayload(day: '2026-12-25', minutes: 0),
        throwsFormatException,
      );
      expect(
        () => FocusEntryPayload(day: '2026-12-25', minutes: 1441),
        throwsFormatException,
      );
    },
  );

  final serverRoot = Platform.environment['PACE_SYNC_SERVER_ROOT'];
  final cert = Platform.environment['PACE_CLOUD_TEST_CERT_FILE'];
  final key = Platform.environment['PACE_CLOUD_TEST_KEY_FILE'];
  final originStr = const String.fromEnvironment('PACE_CLOUD_ORIGIN');
  test(
    '真实回环 HTTPS 直连 #68 服务端验证 assistant_turn / memory / focus_entry / note 四域同步与跨账号隔离',
    () async {
      final dir = Directory.systemTemp.createTempSync('pace-ws-e2e-');
      final python = Platform.environment['PACE_PYTHON'] ?? 'python';
      final db = '${dir.path}/sync68.sqlite3';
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

        final tA = await HttpWorkspaceSyncTransport.signIn(
          origin: origin,
          username: 'alice',
          password: users['alice'] as String,
        );
        final tB = await HttpWorkspaceSyncTransport.signIn(
          origin: origin,
          username: 'alice',
          password: users['alice'] as String,
        );
        final tBob = await HttpWorkspaceSyncTransport.signIn(
          origin: origin,
          username: 'bob',
          password: users['bob'] as String,
        );

        final engA = WorkspaceIncrementalSyncEngine(
          scope: 'acct_alice_ws_000000000000000000000',
          storeFile: File('${dir.path}/a.json'),
          transport: tA,
        );
        final engB = WorkspaceIncrementalSyncEngine(
          scope: 'acct_alice_ws_000000000000000000000',
          storeFile: File('${dir.path}/b.json'),
          transport: tB,
        );
        final engBob = WorkspaceIncrementalSyncEngine(
          scope: 'acct_bob_ws_00000000000000000000000',
          storeFile: File('${dir.path}/bob.json'),
          transport: tBob,
        );

        final threadId = newSyncUuidV4();
        final turnId = await engA.enqueueCreate(
          SyncRecordKind.assistantTurn,
          AssistantTurnPayload.sanitized(
            threadId: threadId,
            threadName: '复习',
            position: 1,
            user: '记住 组别=第三组',
            assistant: '已记住组别：第三组。',
          ).toJson(),
        );
        final memId = await engA.enqueueCreate(
          SyncRecordKind.memory,
          MemorySyncPayload(key: '组别', value: '第三组').toJson(),
        );
        await engA.enqueueCreate(
          SyncRecordKind.focusEntry,
          FocusEntryPayload(day: '2026-12-25', minutes: 60).toJson(),
        );
        await engA.enqueueCreate(
          SyncRecordKind.note,
          NoteSyncPayload(
            title: '四域联调笔记',
            folder: 0,
            rows: const [NoteSyncRow(text: '纯文本正文')],
          ).toJson(),
        );
        await engA.sync();

        await engB.sync();
        await engBob.sync();

        expect(engB.dailyFocusMinutes('2026-12-25'), 60);
        expect(
          engB.displayAssistantTurns(threadId).single.assistant,
          '已记住组别：第三组。',
        );
        expect(
          engB.record(SyncRecordKind.memory, memId)?.payload?['value'],
          '第三组',
        );
        expect(
          engB.recordsOf(SyncRecordKind.note).single.payload?['title'],
          '四域联调笔记',
        );
        expect(engBob.records, isEmpty);

        // Forget memory on A -> both memory tombstone and redacted turn propagate to B.
        await engA.enqueueMemoryForgetWithHistoryRedaction(
          memoryId: memId,
          redactedValue: '第三组',
        );
        await engA.sync();
        await engB.sync();
        expect(engB.record(SyncRecordKind.memory, memId)?.deleted, isTrue);
        expect(
          engB.record(SyncRecordKind.assistantTurn, turnId)?.payload?['user'],
          contains('[已移除]'),
        );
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
