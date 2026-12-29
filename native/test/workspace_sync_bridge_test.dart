import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';
import 'package:pace/note_attachment_sync.dart';
import 'package:pace/note_incremental_sync.dart';
import 'package:pace/workspace_incremental_sync.dart';
import 'package:pace/schedule_cutover_sync.dart';
import 'package:pace/workspace_sync_bridge.dart';

class _InMemoryHub implements WorkspaceSyncTransport, AttachmentSyncTransport {
  String epoch = '44444444-4444-4444-8444-444444444444';
  int receiptFloor = 0;
  int seq = 0;
  bool loseReply = false;
  bool badReceipt = false;
  int pushes = 0;
  final records = <String, SyncedWorkspaceRecord>{};
  final receipts = <String, SyncMutationResult>{};
  final blobs = <String, Uint8List>{};

  @override
  Future<WorkspaceSyncPage> pullPage({String? cursor, int limit = 50}) async {
    final after = cursor == null ? 0 : int.parse(cursor.split(':')[1]);
    final ordered =
        records.values.where((r) => r.seq > after).toList()
          ..sort((a, b) => a.seq.compareTo(b.seq));
    final page = ordered.take(limit).toList();
    final nextSeq = page.isEmpty ? after : page.last.seq;
    return WorkspaceSyncPage(
      epoch: epoch,
      receiptFloor: receiptFloor,
      changes: page,
      cursor: '$epoch:$nextSeq',
      hasMore: ordered.length > limit,
    );
  }

  @override
  Future<SyncPushResponse> pushBatch({
    required String epoch,
    required int receiptFloor,
    required List<Map<String, dynamic>> mutations,
    String? scheduleNamespace,
  }) async {
    pushes++;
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
      final k = '$kind:$id';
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
    if (loseReply) {
      loseReply = false;
      throw const SocketException('synthetic lost response');
    }
    return SyncPushResponse(
      epoch: this.epoch,
      receiptFloor: this.receiptFloor,
      results: results,
    );
  }

  @override
  Future<AttachmentUploadReceipt> upload(String digest, Uint8List bytes) async {
    final created = !blobs.containsKey(digest);
    blobs[digest] = Uint8List.fromList(bytes);
    return AttachmentUploadReceipt(
      sha256: badReceipt ? "e" * 64 : digest,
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
    return Uint8List.fromList(data);
  }

  @override
  Future<void> delete(String digest) async => blobs.remove(digest);

  @override
  Future<int> collectGarbage() async => 0;
}

void main() {
  late Directory dir;
  late _InMemoryHub hub;
  void init() {
    dir = Directory.systemTemp.createTempSync('pace-bridge-');
    addTearDown(() => dir.deleteSync(recursive: true));
    hub = _InMemoryHub();
  }

  const scopeA = 'acct_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
  const scopeB = 'acct_bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';

  WorkspaceSyncBridge makeBridge(String name, String scope) {
    final sub = Directory('${dir.path}/$name')..createSync(recursive: true);
    return WorkspaceSyncBridge(
      scope: scope,
      engine: WorkspaceIncrementalSyncEngine(
        scope: scope,
        storeFile: File('${sub.path}/sync.json'),
        transport: hub,
      ),
      attachments: hub,
      cache: AccountAttachmentCache(
        scope: scope,
        rootDir: Directory('${sub.path}/att-cache'),
      ),
      migrator: LocalNoteMigrator(
        scope: scope,
        mappingFile: File('${sub.path}/note-map.json'),
      ),
    );
  }

  Obj note(String title, int id) => {
    'id': id,
    'title': title,
    'f': 0,
    'rows': [
      {'t': '合成正文'},
    ],
  };
  test('一批内先新增再更新已有笔记，稳定定位原件并保持选中项', () async {
    init();
    final a = makeBridge('devA', scopeA), b = makeBridge('devB', scopeA);
    final doc = note('原稿', 7);
    final cid = await a.pushLocalNote(activeScope: scopeA, localDoc: doc);
    final target = <String, dynamic>{};
    Future<void> pull() => b.pullIntoLocalWorkspace(
      activeScope: scopeA,
      notesRoot: target,
      focusData: {},
    );
    await pull();
    final id = target['notes']['docs'][0]['id'];
    await a.pushLocalNote(activeScope: scopeA, localDoc: note('新增', 8));
    doc['title'] = '原稿修订';
    await a.pushLocalNote(activeScope: scopeA, localDoc: doc);
    await pull();
    final book = target['notes'];
    final docs = (book['docs'] as List).cast<Obj>();
    expect(docs.map((d) => d['title']), unorderedEquals(['原稿修订', '新增']));
    expect(docs[book['i']]['cloudId'], cid);
    expect(docs[book['i']]['id'], id);
  });

  test('过期的上传回执不得回滚已拉取的新版本，重启仍一致', () async {
    init();
    final a = makeBridge('devA', scopeA), b = makeBridge('devB', scopeA);
    final id = await a.engine.enqueueCreate(
      'note',
      NoteSyncPayload.fromLocalNoteDoc(note('草稿', 1)).toJson(),
    );
    hub.loseReply = true;
    await expectLater(a.engine.sync(), throwsA(isA<SocketException>()));
    await b.engine.sync();
    await b.engine.enqueueUpdate(
      'note',
      id,
      NoteSyncPayload.fromLocalNoteDoc(note('第二版', 2)).toJson(),
    );
    await b.engine.sync();
    final reopened = makeBridge('devA', scopeA);
    await reopened.engine.sync();
    expect(reopened.engine.outbox, isEmpty);
    expect(reopened.engine.record('note', id)!.version, 2);
    expect(
      makeBridge('devA', scopeA).engine.record('note', id)!.payload!['title'],
      '第二版',
    );
  });

  test('恢复换代暂停旧队列，保留旧副本和草稿，重启不能自动重放', () async {
    init();
    final a = makeBridge('devA', scopeA);
    final cid = await a.pushLocalNote(
      activeScope: scopeA,
      localDoc: note('备份后', 1),
    );
    await a.engine.enqueueUpdate(
      'note',
      cid,
      NoteSyncPayload.fromLocalNoteDoc(note('离线修订', 1)).toJson(),
    );
    final op = a.engine.outbox.single.opId;
    hub.epoch = newSyncUuidV4();
    hub.records.clear();
    hub.receipts.clear();
    final count = hub.pushes;
    for (final current in [a, makeBridge('devA', scopeA)]) {
      await expectLater(
        current.engine.sync(),
        throwsA(isA<IncrementalSyncException>()),
      );
      expect(current.engine.reconcileRequired, isTrue);
      expect(current.engine.record('note', cid)?.payload?['title'], '备份后');
      expect(current.engine.outbox.single.opId, op);
      expect(hub.pushes, count);
    }
    expect(makeBridge('devA', scopeA).engine.reconcileRequired, isTrue);
  });

  test('纯文本离线删除用用户看过的版本，预刷新、重启及后续修改不能自动授权删除', () async {
    init();
    final a = makeBridge('devA', scopeA), b = makeBridge('devB', scopeA);
    final doc = note('初版', 1);
    final id = await a.pushLocalNote(activeScope: scopeA, localDoc: doc);
    await b.engine.sync();
    final deletion = {'cloudId': id, 'baseVersion': 1};
    doc['title'] = '新版';
    await a.pushLocalNote(activeScope: scopeA, localDoc: doc);
    await b.engine.refresh();
    final pushes = hub.pushes;
    await b.applyPendingNoteDelete(activeScope: scopeA, deletion: deletion);
    final reopened = makeBridge('devB', scopeA);
    final stale = reopened.noteConflicts[id]!;
    expect(stale.localDeleted, isTrue);
    expect(stale.remoteRecord?.version, 2);
    await reopened.engine.sync();
    expect(hub.pushes, pushes);
    doc['title'] = '再次改写';
    await a.pushLocalNote(activeScope: scopeA, localDoc: doc);
    await reopened.engine.sync();
    await expectLater(
      reopened.engine.resolveDraft(stale, keepLocal: true),
      throwsStateError,
    );
    expect(hub.records['note:$id']!.payload!['title'], '再次改写');
    expect(reopened.noteConflicts[id]!.remoteRecord!.version, 3);
    await reopened.resolveNoteConflict(
      activeScope: scopeA,
      cloudId: id,
      keepLocal: true,
      notesRoot: {},
    );
    expect(hub.records['note:$id']!.deleted, isTrue);
    expect(hub.records['note:$id']!.version, 4);
  });

  test('旧队列仅有编号或基线无效，保留云端原件且不能把未确认版本当作删除依据', () async {
    init();
    final a = makeBridge('devA', scopeA);
    final id = await a.pushLocalNote(
      activeScope: scopeA,
      localDoc: note('原件', 1),
    );
    final pushes = hub.pushes;
    for (final value in [id, null, '1', 0, -1, 2]) {
      final b = makeBridge('devB', scopeA);
      await b.engine.refresh();
      await b.applyPendingNoteDelete(
        activeScope: scopeA,
        deletion: value == id ? id : {'cloudId': id, 'baseVersion': value},
      );
      await b.engine.sync();
      expect(b.noteConflicts[id]?.localDeleted, isTrue);
      expect(b.engine.outbox, isEmpty);
      final root = <String, dynamic>{};
      await b.resolveNoteConflict(
        activeScope: scopeA,
        cloudId: id,
        keepLocal: false,
        notesRoot: root,
      );
      expect(root['notes']['docs'].single['title'], '原件');
    }
    expect(hub.pushes, pushes);
  });

  test('首次上传回执丢失后再编辑，预刷新不能让无基线的本机修改覆盖另一端新稿', () async {
    init();
    final a = makeBridge('devA', scopeA);
    final doc = note('第一版', 7);
    hub.loseReply = true;
    await expectLater(
      a.pushLocalNote(activeScope: scopeA, localDoc: doc),
      throwsA(isA<SocketException>()),
    );
    final id = a.engine.outbox.single.id;
    final b = makeBridge('devB', scopeA);
    await b.engine.sync();
    await b.engine.enqueueUpdate(
      'note',
      id,
      NoteSyncPayload.fromLocalNoteDoc(note('远程新稿', 1)).toJson(),
    );
    await b.engine.sync();
    final reopened = makeBridge('devA', scopeA);
    await reopened.engine.sync();
    doc['title'] = '本机新稿';
    await reopened.pushLocalNote(activeScope: scopeA, localDoc: doc);
    await reopened.engine.sync();
    expect(hub.records['note:$id']?.payload?['title'], '远程新稿');
    expect(reopened.noteConflicts[id]?.localPayload?['title'], '本机新稿');
    expect(reopened.noteConflicts[id]?.remoteRecord?.version, 2);
  });

  test('首次上传回执丢失后仅有本机编号，重启删除不能覆盖另一设备新稿', () async {
    init();
    final a = makeBridge('devA', scopeA);
    hub.loseReply = true;
    final doc = note('第一版', 7);
    await expectLater(
      a.pushLocalNote(activeScope: scopeA, localDoc: doc),
      throwsA(isA<SocketException>()),
    );
    expect(doc['cloudId'], isNull);
    final id = a.engine.outbox.single.id;
    final b = makeBridge('devB', scopeA);
    await b.engine.sync();
    await b.engine.enqueueUpdate(
      'note',
      id,
      NoteSyncPayload.fromLocalNoteDoc(note('另一设备新稿', 4)).toJson(),
    );
    await b.engine.sync();
    final recovered = makeBridge('devA', scopeA);
    await recovered.engine.refresh();
    final pushes = hub.pushes;
    await recovered.applyPendingNoteDelete(
      activeScope: scopeA,
      deletion: {'localId': 7, 'baseVersion': null},
    );
    await recovered.engine.sync();
    expect(hub.pushes, pushes);
    expect(recovered.engine.outbox, isEmpty);
    expect(recovered.noteConflicts[id]?.localDeleted, isTrue);
    expect(recovered.noteConflicts[id]?.remoteRecord?.version, 2);
    expect(hub.records['note:$id']?.payload?['title'], '另一设备新稿');
    await recovered.applyPendingNoteDelete(
      activeScope: scopeA,
      deletion: {'localId': 8},
    );
    expect(recovered.migrator.knownCloudId(8), isNull);
    expect(recovered.noteConflicts.keys, [id]);
  });

  test('删除回执丢失重启后不重复删除，未提交的本机新建直接取消', () async {
    init();
    final a = makeBridge('devA', scopeA);
    final id = await a.pushLocalNote(
      activeScope: scopeA,
      localDoc: note('原件', 1),
    );
    final intent = {'cloudId': id, 'baseVersion': 1};
    await a.applyPendingNoteDelete(activeScope: scopeA, deletion: intent);
    final op = a.engine.outbox.single.opId;
    await a.applyPendingNoteDelete(activeScope: scopeA, deletion: intent);
    expect(a.engine.outbox.single.opId, op);
    hub.loseReply = true;
    await expectLater(a.engine.sync(), throwsA(isA<SocketException>()));
    final reopened = makeBridge('devA', scopeA);
    await reopened.engine.refresh();
    final pushes = hub.pushes;
    await reopened.applyPendingNoteDelete(
      activeScope: scopeA,
      deletion: intent,
    );
    final unsent = await reopened.pushLocalNote(
      activeScope: scopeA,
      localDoc: note('从未提交', 2),
      syncNow: false,
    );
    await reopened.applyPendingNoteDelete(
      activeScope: scopeA,
      deletion: {'localId': 2},
    );
    await reopened.engine.sync();
    expect(hub.pushes, pushes);
    expect(hub.records['note:$id']!.version, 2);
    expect(hub.records['note:$id']!.deleted, isTrue);
    expect(hub.records.containsKey('note:$unsent'), isFalse);
    expect(reopened.noteConflicts, isEmpty);
    expect(reopened.engine.outbox, isEmpty);
  });

  test('删除撞上其他设备修改，确认保留本地删除后生成墓碑', () async {
    init();
    final a = makeBridge('devA', scopeA), b = makeBridge('devB', scopeA);
    final one = note('待删除', 1);
    final cid = await a.pushLocalNote(activeScope: scopeA, localDoc: one);
    await b.engine.sync();
    one['title'] = '并发修改';
    await a.pushLocalNote(activeScope: scopeA, localDoc: one);
    await b.deleteSyncedNote(activeScope: scopeA, cloudId: cid, baseVersion: 1);
    expect(b.noteConflicts[cid]?.localDeleted, isTrue);
    await b.resolveNoteConflict(
      activeScope: scopeA,
      cloudId: cid,
      keepLocal: true,
      notesRoot: {},
    );
    await a.engine.sync();
    expect(a.engine.record('note', cid)?.deleted, isTrue);
    expect(b.noteConflicts, isEmpty);
  });

  test('附件上传回执摘要不符不得写入笔记引用，缓存文件名不可覆盖展示名', () async {
    init();
    final a = makeBridge('devA', scopeA), b = makeBridge('devB', scopeA);
    final file = File('${dir.path}/demo.png')
      ..writeAsBytesSync([1, 2, 3, 4, 5]);
    final doc = note('图文', 1)
      ..['rows'] = [
        {'src': file.path, 'tag': 'img'},
      ];
    hub.badReceipt = true;
    await expectLater(
      a.pushLocalNote(activeScope: scopeA, localDoc: doc),
      throwsA(isA<AttachmentIntegrityException>()),
    );
    expect(hub.records, isEmpty);
    hub.badReceipt = false;
    final cid = await a.pushLocalNote(activeScope: scopeA, localDoc: doc);
    final notes = <String, dynamic>{};
    await b.pullIntoLocalWorkspace(
      activeScope: scopeA,
      notesRoot: notes,
      focusData: {},
    );
    final copy = notes['notes']['docs'][0] as Obj;
    await b.pushLocalNote(activeScope: scopeA, localDoc: copy);
    expect(hub.records['note:$cid']!.version, 1);
    expect(
      hub.records['note:$cid']!.payload!['rows'][0]['filename'],
      '附件-1.png',
    );
  });

  test('离线多次编辑合为一个未发送版本，同一操作不会自己制造冲突', () async {
    init();
    final a = makeBridge('devA', scopeA);
    final doc = note('初稿', 1);
    final cid = await a.pushLocalNote(
      activeScope: scopeA,
      localDoc: doc,
      syncNow: false,
    );
    doc['title'] = '终稿';
    await a.pushLocalNote(activeScope: scopeA, localDoc: doc, syncNow: false);
    expect(a.engine.outbox, hasLength(1));
    await a.engine.sync();
    expect(hub.records['note:$cid']!.payload!['title'], '终稿');
    expect(a.engine.conflicts, isEmpty);
  });

  test('冲突后继续编辑保留新稿，过期选择失效，处理一篇不覆盖另一篇', () async {
    init();
    final a = makeBridge('devA', scopeA), b = makeBridge('devB', scopeA);
    final first = note('第一篇', 1), other = note('另一篇', 2);
    final id = await a.pushLocalNote(activeScope: scopeA, localDoc: first);
    final otherId = await a.pushLocalNote(activeScope: scopeA, localDoc: other);
    final root = <String, dynamic>{};
    await b.pullIntoLocalWorkspace(
      activeScope: scopeA,
      notesRoot: root,
      focusData: {},
    );
    Obj doc(String key) =>
        (root['notes']['docs'] as List).singleWhere((d) => d['cloudId'] == key)
            as Obj;
    first['title'] = '远程编辑';
    await a.pushLocalNote(activeScope: scopeA, localDoc: first);
    doc(id)['title'] = '初稿';
    await b.pushLocalNote(activeScope: scopeA, localDoc: doc(id));
    final reviewed = b.noteConflicts[id]!;
    doc(id)['title'] = '继续修订';
    await b.pushLocalNote(
      activeScope: scopeA,
      localDoc: doc(id),
      syncNow: false,
    );
    expect(
      makeBridge('devB', scopeA).noteConflicts[id]?.localPayload?['title'],
      '继续修订',
    );
    await expectLater(
      b.engine.resolveDraft(reviewed, keepLocal: true),
      throwsStateError,
    );
    doc(otherId)['title'] = '尚未提交的另一篇';
    await b.resolveNoteConflict(
      activeScope: scopeA,
      cloudId: id,
      keepLocal: true,
      notesRoot: root,
    );
    expect(doc(id)['title'], '继续修订');
    expect(doc(otherId)['title'], '尚未提交的另一篇');
    expect(b.engine.record('note', otherId)?.payload?['title'], '另一篇');
  });

  test('磁盘失败恢复原待发队列，回执丢失后重启保留下一笔编辑', () async {
    init();
    var full = false;
    final store = File('${dir.path}/queue.json');
    WorkspaceIncrementalSyncEngine open() => WorkspaceIncrementalSyncEngine(
      scope: scopeA,
      storeFile: store,
      transport: hub,
      beforePersist: () {
        if (full) throw const FileSystemException('synthetic full');
      },
    );
    final engine = open();
    final id = await engine.enqueueCreate(
      'note',
      NoteSyncPayload.fromLocalNoteDoc(note('初版', 1)).toJson(),
    );
    final op = engine.outbox.single.opId;
    full = true;
    await expectLater(
      engine.enqueueDelete('note', id),
      throwsA(isA<FileSystemException>()),
    );
    expect(engine.outbox.single.opId, op);
    full = false;
    hub.loseReply = true;
    await expectLater(engine.sync(), throwsA(isA<SocketException>()));
    await engine.enqueueUpdate(
      'note',
      id,
      NoteSyncPayload.fromLocalNoteDoc(note('下一版', 1)).toJson(),
    );
    final again = open();
    expect(again.outbox.first.opId, op);
    expect(again.outbox, hasLength(2));
    await again.sync();
    expect(hub.records['note:$id']?.version, 2);
    expect(open().record('note', id)?.payload?['title'], '下一版');
    expect(again.conflicts, isEmpty);
    expect(
      () => WorkspaceIncrementalSyncEngine(
        scope: scopeB,
        storeFile: store,
        transport: hub,
      ),
      throwsFormatException,
    );
  });

  test('本机已有专注分钟数和暂停计时器不因重复拉取或重启而重算', () async {
    init();
    final a = makeBridge('devA', scopeA);
    const day = '2026-12-25';
    final focus = <String, dynamic>{
      'history': <String, dynamic>{day: 17},
      'remaining': 300,
    };
    await a.syncCompletedFocus(
      activeScope: scopeA,
      focusData: focus,
      day: day,
      minutes: 23,
    );
    for (var n = 0; n < 3; n++) {
      await makeBridge('devA', scopeA).pullIntoLocalWorkspace(
        activeScope: scopeA,
        notesRoot: {},
        focusData: focus,
      );
      expect(focus['history'][day], 40);
      expect(focus['remaining'], 300);
    }
  });

  test('项目改绑与删除同次写盘，中途失败不能留下部分解绑', () async {
    init();
    var writes = 0;
    var full = false;
    final account = makeBridge('atomic', scopeA).engine;
    final project = newSyncUuidV4(),
        first = newSyncUuidV4(),
        second = newSyncUuidV4();
    final store = account.storeFile;
    final engine = WorkspaceIncrementalSyncEngine(
      scope: scopeA,
      storeFile: store,
      transport: hub,
      beforePersist: () {
        writes++;
        if (full) throw const FileSystemException('synthetic full');
      },
    );
    void seed(String kind, String id, Obj payload) {
      hub.records['$kind:$id'] = SyncedWorkspaceRecord(
        kind: kind,
        id: id,
        seq: ++hub.seq,
        version: 1,
        deleted: false,
        payload: payload,
      );
    }

    seed('schedule_project', project, {
      'fields': {'name': '合成项目'},
    });
    for (final id in [first, second]) {
      seed('schedule_item', id, {
        'project_id': project,
        'fields': {'t': '同名测试', 'group': 0},
      });
    }
    await engine.refresh();
    writes = 0;
    full = true;
    await expectLater(
      enqueueAtomicProjectDeleteWithRebind(engine: engine, projectId: project),
      throwsA(isA<FileSystemException>()),
    );
    expect(writes, 1);
    expect(engine.outbox, isEmpty);
    expect(makeBridge('atomic', scopeA).engine.outbox, isEmpty);
    full = false;
    writes = 0;
    await enqueueAtomicProjectDeleteWithRebind(
      engine: engine,
      projectId: project,
    );
    expect(writes, 1);
    final durable = makeBridge('atomic', scopeA).engine.outbox;
    expect(durable.map((op) => op.id), [first, second, project]);
    expect(durable.last.payload, isNull);
    expect(durable.first.payload?['project_id'], isNull);
  });

  test('客户端桥接器完成图文笔记与专注双向同步、保留运行中计时器与冲突草稿，并强制拦截跨账号调用', () async {
    init();
    final bridgeA = makeBridge('devA', scopeA);
    final bridgeB = makeBridge('devB', scopeA);

    // Wrong scope call must be rejected immediately.
    await expectLater(
      bridgeA.syncCompletedFocus(
        activeScope: scopeB,
        focusData: <String, dynamic>{},
        day: '2026-12-25',
        minutes: 25,
      ),
      throwsA(isA<StateError>()),
    );

    // 1. Device A pushes a local note with attachment + completed focus session.
    final imgBytes = Uint8List.fromList([0x89, 0x50, 0x4e, 0x47, 7, 8, 9]);
    final imgDigest = sha256.convert(imgBytes).toString();
    final srcImg = File('${dir.path}/local-pic.png')
      ..writeAsBytesSync(imgBytes);

    final notesA = <String, dynamic>{
      'notes': {
        'lastId': 1,
        'i': 0,
        'a': 0,
        'docs': <Map<String, dynamic>>[
          {
            'id': 1,
            'title': '图文桥接笔记',
            'f': 1,
            'rows': <Map<String, dynamic>>[
              {'t': '段落正文'},
              {'k': 'c', 'ok': true, 't': '勾选任务'},
              {'tag': 'img', 'src': srcImg.path},
            ],
          },
        ],
      },
    };
    final cloudNoteId = await bridgeA.pushLocalNote(
      activeScope: scopeA,
      localDoc:
          (notesA['notes']['docs'] as List).single as Map<String, dynamic>,
    );

    final focusA = <String, dynamic>{'minutes': 25, 'end': 9999999999999};
    await bridgeA.syncCompletedFocus(
      activeScope: scopeA,
      focusData: focusA,
      day: '2026-12-25',
      minutes: 25,
    );
    // Active timer field 'end' must remain untouched on device A.
    expect(focusA['end'], 9999999999999);
    expect((focusA['history'] as Map)['2026-12-25'], 25);

    // 2. Device B pulls both note (with verified cached attachment) and focus total, keeping its own paused timer.
    final notesB = <String, dynamic>{};
    final focusB = <String, dynamic>{'minutes': 45, 'remaining': 1200};
    await bridgeB.pullIntoLocalWorkspace(
      activeScope: scopeA,
      notesRoot: notesB,
      focusData: focusB,
    );
    final docsB =
        (notesB['notes']['docs'] as List).cast<Map<String, dynamic>>();
    expect(docsB.length, 1);
    expect(docsB.single['title'], '图文桥接笔记');
    expect(docsB.single['f'], 1);
    final rowsB = (docsB.single['rows'] as List).cast<Map<String, dynamic>>();
    expect(rowsB[0]['t'], '段落正文');
    expect(rowsB[1]['k'], 'c');
    expect(rowsB[1]['ok'], isTrue);
    expect(rowsB[2]['tag'], 'img');
    expect(File(rowsB[2]['src'] as String).readAsBytesSync(), imgBytes);
    expect(rowsB[2]['src'] as String, contains(imgDigest));
    expect((focusB['history'] as Map)['2026-12-25'], 25);
    expect(focusB['remaining'], 1200);

    // 3. Remote delete tombstone removes synced note on B cleanly.
    await bridgeA.deleteSyncedNote(
      activeScope: scopeA,
      cloudId: cloudNoteId,
      baseVersion: bridgeA.engine.record('note', cloudNoteId)!.version,
    );
    await bridgeB.pullIntoLocalWorkspace(
      activeScope: scopeA,
      notesRoot: notesB,
      focusData: focusB,
    );
    expect((notesB['notes']['docs'] as List), isEmpty);
  });

  test('#69 409 workspace_migrated 返回明确升级提示并标记 reason 避免盲目重试', () {
    final normal409 = parseCloudHttpError(
      409,
      utf8.encode(jsonEncode({'error': 'conflict'})),
    );
    expect(normal409.code, 409);
    expect(normal409.reason, 'conflict');

    final migrated409 = parseCloudHttpError(
      409,
      utf8.encode(jsonEncode({'error': 'workspace_migrated'})),
    );
    expect(migrated409.code, 409);
    expect(migrated409.reason, 'workspace_migrated');
    expect(migrated409.message, contains('升级'));
  });
}
