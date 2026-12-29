import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/note_attachment_sync.dart';
import 'package:pace/note_incremental_sync.dart';
import 'package:pace/workspace_incremental_sync.dart';

class _FakeAttachmentTransport implements AttachmentSyncTransport {
  final blobs = <String, Uint8List>{};
  bool corruptNextDownload = false;
  int uploadCalls = 0;

  @override
  Future<AttachmentUploadReceipt> upload(String digest, Uint8List bytes) async {
    uploadCalls++;
    final actual = sha256.convert(bytes).toString();
    if (actual != digest) {
      throw const IncrementalSyncException(
        422,
        'attachment_digest_mismatch',
        'mismatch',
      );
    }
    final created = !blobs.containsKey(digest);
    blobs[digest] = Uint8List.fromList(bytes);
    return AttachmentUploadReceipt(
      sha256: digest,
      size: bytes.length,
      created: created,
    );
  }

  @override
  Future<Uint8List> download(String digest) async {
    final data = blobs[digest];
    if (data == null) {
      throw const IncrementalSyncException(
        404,
        'attachment_not_found',
        'missing',
      );
    }
    if (corruptNextDownload) {
      corruptNextDownload = false;
      final bad = Uint8List.fromList(data);
      bad[0] ^= 0xff;
      return bad;
    }
    return Uint8List.fromList(data);
  }

  @override
  Future<void> delete(String digest) async {
    blobs.remove(digest);
  }

  @override
  Future<int> collectGarbage() async => 0;
}

void main() {
  test('NoteV2Payload 文件名/摘要校验、防降级、按账号缓存隔离、完整性校验与本地旧笔记安全迁移', () async {
    final dir = Directory.systemTemp.createTempSync('pace-att-unit-');
    addTearDown(() => dir.deleteSync(recursive: true));

    final goodBytes = Uint8List.fromList([0x89, 0x50, 0x4e, 0x47, 1, 2, 3, 4]);
    final digest = sha256.convert(goodBytes).toString();

    // Reject invalid filenames & reserved Windows names.
    for (final bad in [
      '',
      '.',
      '..',
      'a/b.png',
      'a\\b.png',
      'CON.png',
      'nul',
      'bad.',
      'bad ',
      'a*b.png',
    ]) {
      expect(
        () => NoteAttachmentRow(sha256: digest, filename: bad, media: 'image'),
        throwsFormatException,
        reason: bad,
      );
    }

    // Schema 2 keeps schema: 2 even after removing last attachment.
    final v2WithAtt = NoteV2Payload(
      title: '含图笔记',
      folder: 0,
      rows: [
        const NoteSyncRow(text: '说明'),
        NoteAttachmentRow(sha256: digest, filename: '会场.png', media: 'image'),
      ],
    );
    expect(v2WithAtt.toJson()['schema'], 2);
    final v2Cleared = v2WithAtt.withoutAttachments();
    expect(v2Cleared.toJson()['schema'], 2);
    expect(v2Cleared.referencedDigests, isEmpty);

    // Account-scoped cache isolates A and B and rejects corrupted downloads.
    final transport = _FakeAttachmentTransport();
    await transport.upload(digest, goodBytes);
    final cacheRoot = Directory('${dir.path}/cache');
    final cacheA = AccountAttachmentCache(
      scope: 'acct_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
      rootDir: cacheRoot,
    );
    final cacheB = AccountAttachmentCache(
      scope: 'acct_bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
      rootDir: cacheRoot,
    );

    transport.corruptNextDownload = true;
    await expectLater(
      cacheA.fetchOrDownload(digest, transport),
      throwsA(isA<AttachmentIntegrityException>()),
    );
    expect(cacheA.hasValidCached(digest), isFalse);

    final fileA = await cacheA.fetchOrDownload(digest, transport);
    expect(fileA.readAsBytesSync(), goodBytes);
    // Cache path uses account scope + sha256, never user filename.
    expect(fileA.path, contains(digest));
    expect(fileA.path, isNot(contains('会场')));
    // Account B cannot read Account A's cached blob.
    expect(cacheB.hasValidCached(digest), isFalse);

    // Local legacy note migrator preserves mapping, strips absolute path, and refuses missing/oversized files.
    final localImg = File('${dir.path}/sample-photo.png')
      ..writeAsBytesSync(goodBytes);
    final migrator = LocalNoteMigrator(
      scope: 'acct_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
      mappingFile: File('${dir.path}/note-map.json'),
    );
    final prepared = await migrator.prepareLegacyNote(
      localDoc: {
        'id': 42,
        'title': '旧版图文笔记',
        'f': 1,
        'rows': [
          {'t': '第一段'},
          {'k': 'c', 'ok': true, 't': '已完成项'},
          {'tag': 'img', 'src': localImg.path},
        ],
      },
    );
    expect(prepared.payload.toJson()['schema'], 2);
    expect(jsonEncode(prepared.payload.toJson()), isNot(contains(dir.path)));
    expect(prepared.uploads.single.sha256, digest);
    // Stable cloud ID persisted for local ID 42.
    final preparedAgain = await migrator.prepareLegacyNote(
      localDoc: {
        'id': 42,
        'title': '旧版图文笔记',
        'f': 1,
        'rows': [
          {'tag': 'img', 'src': localImg.path},
        ],
      },
    );
    expect(preparedAgain.cloudId, prepared.cloudId);

    // Missing attachment file must abort migration cleanly so whole local draft stays intact.
    await expectLater(
      migrator.prepareLegacyNote(
        localDoc: {
          'id': 43,
          'title': '缺失附件稿',
          'f': 0,
          'rows': [
            {'tag': 'img', 'src': '${dir.path}/does-not-exist.png'},
          ],
        },
      ),
      throwsA(isA<AttachmentMigrationException>()),
    );
  });

  final serverRoot = Platform.environment['PACE_SYNC_SERVER_ROOT'];
  final cert = Platform.environment['PACE_CLOUD_TEST_CERT_FILE'];
  final key = Platform.environment['PACE_CLOUD_TEST_KEY_FILE'];
  final originStr = const String.fromEnvironment('PACE_CLOUD_ORIGIN');
  test(
    '真实回环 HTTPS 直连 #68 服务端验证二进制上传/去重/下载校验、schema 2 引用保护、跨账号 404、防降级 409 与删除回收',
    () async {
      final dir = Directory.systemTemp.createTempSync('pace-att68-e2e-');
      final python = Platform.environment['PACE_PYTHON'] ?? 'python';
      final db = '${dir.path}/att68.sqlite3';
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

        final syncA = await HttpWorkspaceSyncTransport.signIn(
          origin: origin,
          username: 'alice',
          password: users['alice'] as String,
        );
        final syncB = await HttpWorkspaceSyncTransport.signIn(
          origin: origin,
          username: 'alice',
          password: users['alice'] as String,
        );
        final syncBob = await HttpWorkspaceSyncTransport.signIn(
          origin: origin,
          username: 'bob',
          password: users['bob'] as String,
        );
        final attA = HttpAttachmentSyncTransport(
          origin: origin,
          token: syncA.token,
        );
        final attB = HttpAttachmentSyncTransport(
          origin: origin,
          token: syncB.token,
        );
        final attBob = HttpAttachmentSyncTransport(
          origin: origin,
          token: syncBob.token,
        );

        final engA = WorkspaceIncrementalSyncEngine(
          scope: 'acct_alice_att_00000000000000000000',
          storeFile: File('${dir.path}/eng-a.json'),
          transport: syncA,
        );
        final engB = WorkspaceIncrementalSyncEngine(
          scope: 'acct_alice_att_00000000000000000000',
          storeFile: File('${dir.path}/eng-b.json'),
          transport: syncB,
        );

        final syntheticPng = Uint8List.fromList([
          0x89,
          0x50,
          0x4e,
          0x47,
          0x0d,
          0x0a,
          0x1a,
          0x0a,
          ...utf8.encode('synthetic-attachment-payload-v2'),
        ]);
        final digest = sha256.convert(syntheticPng).toString();
        final srcFile = File('${dir.path}/photo.png')
          ..writeAsBytesSync(syntheticPng);

        final migrator = LocalNoteMigrator(
          scope: 'acct_alice_att_00000000000000000000',
          mappingFile: File('${dir.path}/map-a.json'),
        );
        final prepared = await migrator.prepareLegacyNote(
          localDoc: {
            'id': 7,
            'title': '云端图文联调',
            'f': 0,
            'rows': [
              {'t': '图注'},
              {'tag': 'img', 'src': srcFile.path},
            ],
          },
        );

        // 1. Upload binary (201), repeat upload (200 idempotent), then sync schema 2 note.
        final receipt1 = await attA.upload(digest, syntheticPng);
        expect(receipt1.created, isTrue);
        expect(receipt1.size, syntheticPng.length);
        final receipt2 = await attA.upload(digest, syntheticPng);
        expect(receipt2.created, isFalse);

        await uploadAndSyncNoteV2(
          engine: engA,
          attachments: attA,
          noteId: prepared.cloudId,
          payload: prepared.payload,
          uploads: prepared.uploads,
        );

        // 2. Device B pulls schema 2 note and downloads verified attachment into B's cache.
        await engB.sync();
        final pulled = engB.record(SyncRecordKind.note, prepared.cloudId);
        expect(pulled?.payload?['schema'], 2);
        final parsedV2 = NoteV2Payload.fromJson(pulled!.payload!);
        expect(parsedV2.referencedDigests, [digest]);

        final cacheB = AccountAttachmentCache(
          scope: 'acct_alice_att_00000000000000000000',
          rootDir: Directory('${dir.path}/cache-b'),
        );
        final downloaded = await cacheB.fetchOrDownload(digest, attB);
        expect(downloaded.readAsBytesSync(), syntheticPng);

        // 3. Account Bob cannot download Alice's digest (404 attachment_not_found).
        await expectLater(
          attBob.download(digest),
          throwsA(
            isA<IncrementalSyncException>()
                .having((e) => e.statusCode, 'statusCode', 404)
                .having((e) => e.code, 'code', 'attachment_not_found'),
          ),
        );

        // 4. Referenced blob cannot be deleted (409 attachment_in_use).
        await expectLater(
          attA.delete(digest),
          throwsA(
            isA<IncrementalSyncException>()
                .having((e) => e.statusCode, 'statusCode', 409)
                .having((e) => e.code, 'code', 'attachment_in_use'),
          ),
        );

        // 5. Downgrading schema 2 note to schema 1 is blocked both locally and by real server (409 note_schema_downgrade).
        await expectLater(
          syncA.pushBatch(
            epoch: engA.epoch!,
            receiptFloor: engA.receiptFloor,
            mutations: [
              {
                'op_id': newSyncUuidV4(),
                'kind': 'note',
                'id': prepared.cloudId,
                'base_version': 1,
                'payload': {
                  'title': '尝试降级',
                  'folder': 0,
                  'rows': [
                    {'text': '纯文本'},
                  ],
                },
              },
            ],
          ),
          throwsA(
            isA<IncrementalSyncException>()
                .having((e) => e.statusCode, 'statusCode', 409)
                .having((e) => e.code, 'code', 'note_schema_downgrade'),
          ),
        );

        // 6. Removing last attachment keeps schema: 2, releases reference, allowing DELETE 204 & GC 200.
        await engA.enqueueUpdate(
          SyncRecordKind.note,
          prepared.cloudId,
          parsedV2.withoutAttachments().toJson(),
        );
        await engA.sync();
        expect(engA.record(SyncRecordKind.note, prepared.cloudId)?.version, 2);

        await attA.delete(digest);
        final collected = await attA.collectGarbage();
        expect(collected, 0);
        await expectLater(
          attA.download(digest),
          throwsA(
            isA<IncrementalSyncException>().having(
              (e) => e.statusCode,
              'statusCode',
              404,
            ),
          ),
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
