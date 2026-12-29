import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/note_attachment_sync.dart';
import 'package:pace/note_incremental_sync.dart';
import 'package:pace/workspace_incremental_sync.dart';
import 'package:pace/workspace_sync_bridge.dart';

const _server68 = r'''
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

void main() {
  test(
    '直连真实 #68 HTTPS 服务端：移除末附件保 schema 2 并 GC 清理、删笔记 tombstone 传播与 GC、助手显示历史/记忆同步及遗忘联动脱敏与跨账号拦截',
    () async {
      final serverRoot = Platform.environment['PACE_SYNC_SERVER_ROOT'];
      final cert = Platform.environment['PACE_CLOUD_TEST_CERT_FILE'];
      final key = Platform.environment['PACE_CLOUD_TEST_KEY_FILE'];
      final originRaw = const String.fromEnvironment('PACE_CLOUD_ORIGIN');
      final certB64 = const String.fromEnvironment('PACE_LOCAL_CLOUD_CERT');
      if (serverRoot == null ||
          cert == null ||
          key == null ||
          originRaw.isEmpty ||
          certB64.isEmpty) {
        markTestSkipped('需要真实 #68 HTTPS 服务端环境变量');
        return;
      }

      final dir = Directory.systemTemp.createTempSync('pace-gc-asst-68-');
      final origin = Uri.parse(originRaw);
      final python = Platform.environment['PACE_PYTHON'] ?? 'python';
      final server = await Process.start(python, [
        '-u',
        '-c',
        _server68,
        '${dir.path}/cloud68.sqlite3',
        '${origin.port}',
        cert,
        key,
      ], workingDirectory: serverRoot);

      try {
        unawaited(server.stderr.drain<void>());
        final users =
            jsonDecode(
                  await server.stdout
                      .transform(utf8.decoder)
                      .transform(const LineSplitter())
                      .first
                      .timeout(const Duration(seconds: 10)),
                )
                as Map<String, dynamic>;

        final syncA = await HttpWorkspaceSyncTransport.signIn(
          origin: origin,
          username: 'alice',
          password: users['alice'] as String,
          pinnedCertificateBase64: certB64,
        );
        final syncB = await HttpWorkspaceSyncTransport.signIn(
          origin: origin,
          username: 'alice',
          password: users['alice'] as String,
          pinnedCertificateBase64: certB64,
        );
        final syncBob = await HttpWorkspaceSyncTransport.signIn(
          origin: origin,
          username: 'bob',
          password: users['bob'] as String,
          pinnedCertificateBase64: certB64,
        );

        final attA = HttpAttachmentSyncTransport(
          origin: origin,
          token: syncA.token,
          pinnedCertificateBase64: certB64,
        );
        final attB = HttpAttachmentSyncTransport(
          origin: origin,
          token: syncB.token,
          pinnedCertificateBase64: certB64,
        );
        final attBob = HttpAttachmentSyncTransport(
          origin: origin,
          token: syncBob.token,
          pinnedCertificateBase64: certB64,
        );

        WorkspaceSyncBridge makeBridge(
          String label,
          String scope,
          HttpWorkspaceSyncTransport ws,
          HttpAttachmentSyncTransport att,
        ) => WorkspaceSyncBridge(
          scope: scope,
          engine: WorkspaceIncrementalSyncEngine(
            scope: scope,
            storeFile: File('${dir.path}/$label-sync.json'),
            transport: ws,
          ),
          attachments: att,
          cache: AccountAttachmentCache(
            scope: scope,
            rootDir: Directory('${dir.path}/$label-cache'),
          ),
          migrator: LocalNoteMigrator(
            scope: scope,
            mappingFile: File('${dir.path}/$label-map.json'),
          ),
        );

        final bridgeA = makeBridge('a', 'acct_alice', syncA, attA);
        final bridgeB = makeBridge('b', 'acct_alice', syncB, attB);
        final bridgeBob = makeBridge('bob', 'acct_bob', syncBob, attBob);

        final bytes1 = Uint8List.fromList([
          0x89,
          0x50,
          0x4e,
          0x47,
          0x0d,
          0x0a,
          0x1a,
          0x0a,
          ...utf8.encode('gc-image-one'),
        ]);
        final digest1 = sha256.convert(bytes1).toString();
        final pic1 = File('${dir.path}/pic1.png')..writeAsBytesSync(bytes1);

        final bytes2 = Uint8List.fromList([
          0x89,
          0x50,
          0x4e,
          0x47,
          0x0d,
          0x0a,
          0x1a,
          0x0a,
          ...utf8.encode('gc-image-two'),
        ]);
        final digest2 = sha256.convert(bytes2).toString();
        final pic2 = File('${dir.path}/pic2.png')..writeAsBytesSync(bytes2);

        // 1. A 推送带附件1的笔记 -> B 拉取 -> A 移除末附件（保持 schema 2 不降级）-> GC 回收附件1
        final doc1 = <String, dynamic>{
          'id': 1,
          'title': '带附件笔记一',
          'f': 0,
          'rows': <Map<String, dynamic>>[
            {'t': '第一段'},
            {'tag': 'img', 'src': pic1.path},
          ],
        };
        final cloudId1 = await bridgeA.pushLocalNote(
          activeScope: 'acct_alice',
          localDoc: doc1,
        );
        final notesB = <String, dynamic>{};
        final focusB = <String, dynamic>{};
        await bridgeB.pullIntoLocalWorkspace(
          activeScope: 'acct_alice',
          notesRoot: notesB,
          focusData: focusB,
        );
        expect(
          ((notesB['notes']['docs'] as List).single as Map)['rows'],
          hasLength(2),
        );

        // 移除最后一个附件后同步（必须保持 schema: 2），pushLocalNote 自动 DELETE 孤儿附件并调用 GC
        doc1['rows'] = <Map<String, dynamic>>[
          {'t': '已移除附件只留正文'},
        ];
        await bridgeA.pushLocalNote(activeScope: 'acct_alice', localDoc: doc1);
        expect(
          bridgeA.engine
              .record(SyncRecordKind.note, cloudId1)!
              .payload!['schema'],
          2,
        );
        final gc1 = await bridgeA.collectAttachmentGarbage(
          activeScope: 'acct_alice',
        );
        expect(gc1, greaterThanOrEqualTo(0));
        await expectLater(
          () => attA.download(digest1),
          throwsA(
            isA<IncrementalSyncException>().having(
              (e) => e.statusCode,
              'statusCode',
              404,
            ),
          ),
        );
        await bridgeB.pullIntoLocalWorkspace(
          activeScope: 'acct_alice',
          notesRoot: notesB,
          focusData: focusB,
        );
        expect(
          ((notesB['notes']['docs'] as List).single as Map)['rows'],
          hasLength(1),
        );

        // 2. 两篇笔记共用同一附件2（去重共享）-> 删笔记二遇到 409 attachment_in_use 自动保留附件2 -> 再删笔记三后清理附件2
        final doc2 = <String, dynamic>{
          'id': 2,
          'title': '待删笔记二',
          'f': 1,
          'rows': <Map<String, dynamic>>[
            {'t': '即将删除'},
            {'tag': 'img', 'src': pic2.path},
          ],
        };
        final doc3 = <String, dynamic>{
          'id': 3,
          'title': '共享附件笔记三',
          'f': 1,
          'rows': <Map<String, dynamic>>[
            {'t': '共享同一附件'},
            {'tag': 'img', 'src': pic2.path},
          ],
        };
        final cloudId2 = await bridgeA.pushLocalNote(
          activeScope: 'acct_alice',
          localDoc: doc2,
        );
        final cloudId3 = await bridgeA.pushLocalNote(
          activeScope: 'acct_alice',
          localDoc: doc3,
        );
        await bridgeB.pullIntoLocalWorkspace(
          activeScope: 'acct_alice',
          notesRoot: notesB,
          focusData: focusB,
        );
        expect(notesB['notes']['docs'], hasLength(3));

        // 删笔记二：附件2仍被笔记三引用 -> 409 attachment_in_use 被安全跳过，附件2仍可下载
        await bridgeA.deleteSyncedNote(
          activeScope: 'acct_alice',
          cloudId: cloudId2,
          baseVersion: 1,
          collectGarbage: true,
        );
        expect(await attA.download(digest2), bytes2);

        // 删笔记三：附件2不再被任何笔记引用 -> 立即清理，B 端同步后只剩笔记一
        await bridgeA.deleteSyncedNote(
          activeScope: 'acct_alice',
          cloudId: cloudId3,
          baseVersion: 1,
          collectGarbage: true,
        );
        await bridgeB.pullIntoLocalWorkspace(
          activeScope: 'acct_alice',
          notesRoot: notesB,
          focusData: focusB,
        );
        expect(notesB['notes']['docs'], hasLength(1));
        await expectLater(
          () => attA.download(digest2),
          throwsA(
            isA<IncrementalSyncException>().having(
              (e) => e.statusCode,
              'statusCode',
              404,
            ),
          ),
        );

        // 3. 助手显示历史 + 记忆云同步桥接（剥离待确认预览、拦截敏感凭据、遗忘记忆联动脱敏历史）
        final threadId = newSyncUuidV4();
        await expectLater(
          () => bridgeA.pushSanitizedAssistantTurn(
            activeScope: 'acct_alice',
            threadId: threadId,
            threadName: '日常对话',
            position: 1,
            user: '我的 API_KEY 是 sk-secret1234567890',
            assistant: '已收到',
          ),
          throwsA(isA<SyncSanitizationException>()),
        );

        await bridgeA.pushSanitizedAssistantTurn(
          activeScope: 'acct_alice',
          threadId: threadId,
          threadName: '日常对话',
          position: 1,
          user: '记住我喜欢每周三上午复盘',
          assistant: '好的，已记下周三上午复盘。\n待确认的预览，未核实写入：\n新建日程 复盘',
        );
        final memId = await bridgeA.pushMemory(
          activeScope: 'acct_alice',
          key: '复盘偏好',
          value: '周三上午复盘',
        );

        final snapB1 = await bridgeB.pullAssistantSnapshot(
          activeScope: 'acct_alice',
          threadId: threadId,
        );
        expect(snapB1.turns, hasLength(1));
        expect(snapB1.turns.single.assistant, '好的，已记下周三上午复盘。');
        expect(snapB1.turns.single.assistant, isNot(contains('待确认的预览')));
        expect(snapB1.memories.single.key, '复盘偏好');

        // 遗忘记忆并同批脱敏历史对话 -> B 端同步后记忆消失且历史中的原值已被替换为 [已移除]
        await bridgeA.forgetMemoryWithHistoryRedaction(
          activeScope: 'acct_alice',
          memoryId: memId,
          redactedValue: '周三上午复盘',
        );
        final snapB2 = await bridgeB.pullAssistantSnapshot(
          activeScope: 'acct_alice',
          threadId: threadId,
        );
        expect(snapB2.memories, isEmpty);
        expect(snapB2.turns.single.user, contains('[已移除]'));
        expect(snapB2.turns.single.assistant, contains('[已移除]'));
        expect(snapB2.turns.single.assistant, isNot(contains('周三上午复盘')));

        // 4. 跨账号硬拦截与真实服务端 Bob 零泄露
        expect(
          () => bridgeA.pullAssistantSnapshot(
            activeScope: 'acct_bob',
            threadId: threadId,
          ),
          throwsStateError,
        );
        final snapBob = await bridgeBob.pullAssistantSnapshot(
          activeScope: 'acct_bob',
          threadId: threadId,
        );
        expect(snapBob.turns, isEmpty);
        expect(snapBob.memories, isEmpty);
      } finally {
        server.kill();
        await server.exitCode;
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      }
    },
  );
}
