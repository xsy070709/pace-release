import 'dart:io';
import 'dart:math' as math;

import 'note_attachment_sync.dart';
import 'note_incremental_sync.dart';
import 'workspace_incremental_sync.dart';

class SyncedAssistantSnapshot {
  const SyncedAssistantSnapshot({required this.turns, required this.memories});

  final List<AssistantTurnPayload> turns;
  final List<MemorySyncPayload> memories;
}

/// Account-scoped bridge connecting local PaceState workspace structures
/// (`notes`, `focusData`) with the `/v1/sync` + `/v1/attachments` engines.
class WorkspaceSyncBridge {
  WorkspaceSyncBridge({
    required this.scope,
    required this.engine,
    required this.attachments,
    required this.cache,
    required this.migrator,
  });

  final String scope;
  final WorkspaceIncrementalSyncEngine engine;
  final AttachmentSyncTransport attachments;
  final AccountAttachmentCache cache;
  final LocalNoteMigrator migrator;
  final Set<String> _pendingCleanupDigests = {};

  Map<String, WorkspaceConflictDraft> get noteConflicts => {
    for (final entry in engine.conflicts.entries)
      if (entry.value.kind == SyncRecordKind.note) entry.value.id: entry.value,
  };

  bool _closed = false;
  void abort() {
    _closed = true;
    final ws = engine.transport;
    if (ws is HttpWorkspaceSyncTransport) ws.abort();
    final att = attachments;
    if (att is HttpAttachmentSyncTransport) att.abort();
  }

  void _requireScope(String activeScope) {
    if (_closed ||
        activeScope != scope ||
        engine.scope != scope ||
        cache.scope != scope ||
        migrator.scope != scope) {
      throw StateError('跨账号作用域不匹配，已拒绝同步操作');
    }
  }

  Future<String> pushLocalNote({
    required String activeScope,
    required Map<String, dynamic> localDoc,
    bool syncNow = true,
  }) async {
    _requireScope(activeScope);
    final rawRows = localDoc['rows'] as List? ?? const [];
    final hasAttachment = rawRows.any((raw) {
      final row = raw as Map;
      return row['tag'] != null || row['src'] != null;
    });

    final prepared = await migrator.prepareLegacyNote(localDoc: localDoc);
    _requireScope(activeScope);
    final existingCloudId = localDoc['cloudId'];
    final cloudId =
        existingCloudId is String && existingCloudId.isNotEmpty
            ? existingCloudId
            : prepared.cloudId;
    final existing = engine.record(SyncRecordKind.note, cloudId);
    final expected = localDoc['syncVersion'];
    final inConflict = engine.conflicts.containsKey('note:$cloudId');
    final stale =
        existing?.deleted == true ||
        expected != existing?.version ||
        (existing != null && expected is! int);

    // The caller may be recovering an upload whose receipt never reached the
    // workspace. Only bind a version to the exact same payload, never to an
    // unrelated revision seen during a refresh or an idempotent retry.
    String bind(Map<String, dynamic> payload) {
      localDoc['cloudId'] = cloudId;
      final confirmed = engine.record(SyncRecordKind.note, cloudId);
      if (confirmed != null &&
          !confirmed.deleted &&
          !engine.conflicts.containsKey(confirmed.compositeKey) &&
          !engine.pending(SyncRecordKind.note, cloudId) &&
          sameSyncValue(confirmed.payload, payload)) {
        localDoc['syncVersion'] = confirmed.version;
      }
      return cloudId;
    }

    final alreadySchema2 =
        existing?.payload?['schema'] == 2 ||
        engine.outbox.any(
          (m) =>
              m.kind == 'note' && m.id == cloudId && m.payload?['schema'] == 2,
        );
    if (hasAttachment || alreadySchema2) {
      final prevDigests = _noteAttachmentDigests(existing?.payload);
      final nextPayload = prepared.payload.toJson();
      if (!inConflict &&
          existing != null &&
          !existing.deleted &&
          !engine.pending(SyncRecordKind.note, cloudId) &&
          sameSyncValue(existing.payload, nextPayload)) {
        return bind(nextPayload);
      }
      for (final blob in prepared.uploads) {
        _requireScope(activeScope);
        final receipt = await attachments.upload(blob.sha256, blob.bytes);
        _requireScope(activeScope);
        if (receipt.sha256 != blob.sha256 ||
            receipt.size != blob.bytes.length) {
          throw const AttachmentIntegrityException('上传回执与文件不一致，笔记保留在本机');
        }
        await cache.putVerified(blob.sha256, blob.bytes);
        _requireScope(activeScope);
      }
      if (inConflict || stale) {
        if (inConflict || !sameSyncValue(existing?.payload, nextPayload)) {
          await engine.retainDraft('note', cloudId, nextPayload);
        }
        return bind(nextPayload);
      }
      if (existing == null) {
        await engine.enqueueCreate(
          SyncRecordKind.note,
          nextPayload,
          explicitId: cloudId,
        );
      } else {
        await engine.enqueueUpdate(SyncRecordKind.note, cloudId, nextPayload);
      }
      final removedDigests = prevDigests.difference(
        _noteAttachmentDigests(nextPayload),
      );
      if (syncNow) {
        await engine.sync();
        if (removedDigests.isNotEmpty) {
          await cleanupUnreferencedAttachments(
            activeScope: activeScope,
            candidateDigests: removedDigests,
            runGc: false,
          );
        }
      } else {
        _pendingCleanupDigests.addAll(removedDigests);
      }
      return bind(nextPayload);
    }

    final plain = NoteSyncPayload.fromLocalNoteDoc(localDoc);
    final plainJson = plain.toJson();
    if (inConflict || stale) {
      if (inConflict || !sameSyncValue(existing?.payload, plainJson)) {
        await engine.retainDraft('note', cloudId, plainJson);
      }
      return bind(plainJson);
    }
    if (existing != null &&
        !existing.deleted &&
        !engine.pending(SyncRecordKind.note, cloudId) &&
        sameSyncValue(existing.payload, plainJson)) {
      return bind(plainJson);
    }
    if (existing == null) {
      await engine.enqueueCreate(
        SyncRecordKind.note,
        plainJson,
        explicitId: cloudId,
      );
    } else {
      await engine.enqueueUpdate(SyncRecordKind.note, cloudId, plainJson);
    }
    if (syncNow) await engine.sync();
    return bind(plainJson);
  }

  Future<void> enqueueCompletedFocus({
    required String activeScope,
    required String day,
    required int minutes,
    String? id,
  }) async {
    _requireScope(activeScope);
    if (id != null &&
        (engine.record(SyncRecordKind.focusEntry, id) != null ||
            engine.pending(SyncRecordKind.focusEntry, id)))
      return;
    await engine.enqueueCreate(
      SyncRecordKind.focusEntry,
      FocusEntryPayload(day: day, minutes: minutes).toJson(),
      explicitId: id,
    );
  }

  Future<void> resolveNoteConflict({
    required String activeScope,
    required String cloudId,
    required bool keepLocal,
    required Map<String, dynamic> notesRoot,
  }) async {
    _requireScope(activeScope);
    final conflict = noteConflicts[cloudId];
    final unrelated =
        engine
            .recordsOf('note', includeDeleted: true)
            .map((r) => r.id)
            .where((id) => id != cloudId)
            .toSet();
    if (conflict == null) return;
    await engine.resolveDraft(conflict, keepLocal: keepLocal);
    if (keepLocal) await engine.sync();
    _requireScope(activeScope);
    if (conflict.remoteRecord == null) {
      (notesRoot['notes']?['docs'] as List?)?.removeWhere(
        (doc) => doc['cloudId'] == cloudId,
      );
    }
    await _materializeNotes(notesRoot, preserve: unrelated);
  }

  Future<int> collectAttachmentGarbage({required String activeScope}) async {
    _requireScope(activeScope);
    return attachments.collectGarbage();
  }

  /// Extracts attachment SHA-256 digests referenced by a schema 2 note payload.
  static Set<String> _noteAttachmentDigests(Map<String, dynamic>? payload) {
    if (payload == null) return const {};
    final rows = payload['rows'] as List? ?? const [];
    return {
      for (final r in rows)
        if (r is Map && r['kind'] == 'attachment' && r['sha256'] is String)
          r['sha256'] as String,
    };
  }

  /// Immediately attempts `DELETE /v1/attachments/{sha256}` for newly
  /// unreferenced digests (safely ignoring `409 attachment_in_use` when
  /// another note shares the blob), then runs best-effort `/v1/attachments/gc`.
  Future<int> cleanupUnreferencedAttachments({
    required String activeScope,
    required Iterable<String> candidateDigests,
    bool runGc = true,
  }) async {
    _requireScope(activeScope);
    var removed = 0;
    for (final digest in candidateDigests.toSet()) {
      _requireScope(activeScope);
      if (engine.outbox.any(
            (m) => _noteAttachmentDigests(m.payload).contains(digest),
          ) ||
          engine.conflicts.values.any(
            (d) => _noteAttachmentDigests(d.localPayload).contains(digest),
          ))
        continue;
      try {
        await attachments.delete(digest);
        removed++;
      } on IncrementalSyncException catch (error) {
        if (error.statusCode == 409 && error.code == 'attachment_in_use') {
          continue;
        }
        if (error.statusCode == 404) continue;
        rethrow;
      }
    }
    if (runGc) {
      removed += await attachments.collectGarbage();
    }
    return removed;
  }

  Future<int> drainAttachmentCleanup({
    required String activeScope,
    bool runGc = true,
  }) async {
    _requireScope(activeScope);
    final candidates = _pendingCleanupDigests.toList();
    _pendingCleanupDigests.clear();
    return cleanupUnreferencedAttachments(
      activeScope: activeScope,
      candidateDigests: candidates,
      runGc: runGc,
    );
  }

  Future<void> applyPendingNoteDelete({
    required String activeScope,
    required Object? deletion,
  }) async {
    _requireScope(activeScope);
    // Older clients saved only the ID. A first upload might have saved only
    // the account-local ID mapping. Neither constitutes a reviewed version.
    final String? id;
    int? version;
    if (deletion is String) {
      id = deletion;
    } else if (deletion is Map && deletion['cloudId'] is String) {
      id = deletion['cloudId'] as String;
      final base = deletion['baseVersion'];
      if (base is int && base > 0) version = base;
    } else if (deletion is Map && deletion['localId'] is int) {
      id = migrator.knownCloudId(deletion['localId'] as int);
      if (id == null) return; // No upload was ever prepared.
    } else {
      throw const FormatException('删除记录不完整，请先核对本机笔记');
    }
    if (id.isEmpty) throw const FormatException('笔记标识为空');
    await deleteSyncedNote(
      activeScope: activeScope,
      cloudId: id,
      baseVersion: version,
      syncNow: false,
    );
  }

  Future<void> deleteSyncedNote({
    required String activeScope,
    required String cloudId,
    required int? baseVersion,
    bool syncNow = true,
    bool collectGarbage = false,
  }) async {
    _requireScope(activeScope);
    final prevDigests = _noteAttachmentDigests(
      engine.record(SyncRecordKind.note, cloudId)?.payload,
    );
    await engine.enqueueReviewedNoteDelete(cloudId, baseVersion);
    if (syncNow) {
      await engine.sync();
      if (collectGarbage) {
        await cleanupUnreferencedAttachments(
          activeScope: activeScope,
          candidateDigests: prevDigests,
          runGc: true,
        );
      }
    } else {
      _pendingCleanupDigests.addAll(prevDigests);
    }
  }

  Future<String> pushSanitizedAssistantTurn({
    required String activeScope,
    required String threadId,
    required String threadName,
    required int position,
    required String user,
    required String assistant,
    bool syncNow = true,
  }) async {
    _requireScope(activeScope);
    final sanitized = AssistantTurnPayload.sanitized(
      threadId: threadId,
      threadName: threadName,
      position: position,
      user: user,
      assistant: assistant,
    );
    final id = await engine.enqueueCreate(
      SyncRecordKind.assistantTurn,
      sanitized.toJson(),
    );
    if (syncNow) await engine.sync();
    return id;
  }

  Future<String> pushMemory({
    required String activeScope,
    required String key,
    required String value,
    bool syncNow = true,
  }) async {
    _requireScope(activeScope);
    final payload = MemorySyncPayload(key: key, value: value);
    final id = await engine.enqueueCreate(
      SyncRecordKind.memory,
      payload.toJson(),
    );
    if (syncNow) await engine.sync();
    return id;
  }

  Future<void> forgetMemoryWithHistoryRedaction({
    required String activeScope,
    required String memoryId,
    required String redactedValue,
    String replacement = '[已移除]',
    bool syncNow = true,
  }) async {
    _requireScope(activeScope);
    await engine.enqueueMemoryForgetWithHistoryRedaction(
      memoryId: memoryId,
      redactedValue: redactedValue,
      replacement: replacement,
    );
    if (syncNow) await engine.sync();
  }

  Future<SyncedAssistantSnapshot> pullAssistantSnapshot({
    required String activeScope,
    required String threadId,
  }) async {
    _requireScope(activeScope);
    await engine.sync();
    final turns = engine.displayAssistantTurns(threadId);
    final memories = [
      for (final rec in engine.recordsOf(SyncRecordKind.memory))
        if (rec.payload != null) MemorySyncPayload.fromJson(rec.payload!),
    ];
    return SyncedAssistantSnapshot(turns: turns, memories: memories);
  }

  /// Records a newly completed focus session as an individual UUIDv4 entry,
  /// syncs, and refreshes daily totals without touching active/paused timers.
  Future<String> syncCompletedFocus({
    required String activeScope,
    required Map<String, dynamic> focusData,
    required String day,
    required int minutes,
  }) async {
    _requireScope(activeScope);
    final id = await engine.enqueueCreate(
      SyncRecordKind.focusEntry,
      FocusEntryPayload(day: day, minutes: minutes).toJson(),
    );
    await engine.sync();
    _applyFocusHistory(focusData);
    return id;
  }

  Future<void> pullIntoLocalWorkspace({
    required String activeScope,
    required Map<String, dynamic> notesRoot,
    required Map<String, dynamic> focusData,
    Set<String> preserve = const {},
  }) async {
    _requireScope(activeScope);
    await engine.sync();
    _requireScope(activeScope);
    await _materializeNotes(notesRoot, preserve: preserve);
    _requireScope(activeScope);
    _applyFocusHistory(focusData);
  }

  Future<void> _materializeNotes(
    Map<String, dynamic> notesRoot, {
    Set<String> preserve = const {},
  }) async {
    final book =
        (notesRoot['notes'] as Map<String, dynamic>?) ??
        <String, dynamic>{
          'docs': <Map<String, dynamic>>[],
          'i': 0,
          'a': 0,
          'lastId': 0,
        };
    if (notesRoot['notes'] == null &&
        engine.recordsOf(SyncRecordKind.note).isEmpty)
      return;
    notesRoot['notes'] = book;
    final docs =
        (book['docs'] as List? ?? const [])
            .map((e) => Map<String, dynamic>.from(e as Map))
            .toList();
    var lastId = book['lastId'] as int? ?? 0;
    for (final doc in docs) {
      if (doc['id'] is int) lastId = math.max(lastId, doc['id'] as int);
    }

    final byCloudId = <String, int>{};
    for (var i = 0; i < docs.length; i++) {
      final cid = docs[i]['cloudId'];
      if (cid is String && cid.isNotEmpty) {
        if (byCloudId.containsKey(cid))
          throw const FormatException('笔记标识重复，已暂停覆盖');
        byCloudId[cid] = i;
      }
    }

    final index = book['i'] as int? ?? 0;
    final selectedId =
        docs.isEmpty ? null : docs[index.clamp(0, docs.length - 1)]['id'];
    final removedIds = <String>{};
    final additions = <Map<String, dynamic>>[];
    for (final rec in engine.recordsOf(
      SyncRecordKind.note,
      includeDeleted: true,
    )) {
      // Preserve unresolved local conflict drafts without overwriting or deleting.
      if (preserve.contains(rec.id) ||
          engine.conflicts.containsKey(rec.compositeKey) ||
          engine.pending(rec.kind, rec.id))
        continue;
      if (rec.deleted) {
        removedIds.add(rec.id);
        continue;
      }
      final payload = rec.payload;
      if (payload == null) continue;
      final localRows = await _materializeRows(payload);
      final existingIdx = byCloudId[rec.id];
      if (existingIdx != null) {
        docs[existingIdx] = {
          ...docs[existingIdx],
          'cloudId': rec.id,
          'syncVersion': rec.version,
          'title': payload['title'] as String? ?? '',
          'f': (payload['folder'] as int? ?? 0).clamp(0, 2),
          'rows': localRows,
        };
      } else {
        additions.add({
          'id': ++lastId,
          'cloudId': rec.id,
          'syncVersion': rec.version,
          'title': payload['title'] as String? ?? '',
          'f': (payload['folder'] as int? ?? 0).clamp(0, 2),
          'rows': localRows,
        });
      }
    }

    if (removedIds.isNotEmpty) {
      docs.removeWhere((doc) => removedIds.contains(doc['cloudId']));
    }
    docs.insertAll(0, additions.reversed);
    book['docs'] = docs;
    book['lastId'] = lastId;
    if (docs.isEmpty) {
      book['i'] = 0;
    } else {
      final currentIndex = docs.indexWhere((doc) => doc['id'] == selectedId);
      book['i'] =
          currentIndex < 0 ? index.clamp(0, docs.length - 1) : currentIndex;
    }
  }

  Future<List<Map<String, dynamic>>> _materializeRows(
    Map<String, dynamic> payload,
  ) async {
    if (payload['schema'] == 2) {
      NoteV2Payload.fromJson(payload);
    } else if (payload['schema'] == null || payload['schema'] == 1) {
      NoteSyncPayload.fromJson(payload);
    } else {
      throw const FormatException('客户端不支持此笔记格式，已暂停覆盖');
    }
    final rawRows = payload['rows'] as List? ?? const [];
    final out = <Map<String, dynamic>>[];
    for (final raw in rawRows) {
      final map = Map<String, dynamic>.from(raw as Map);
      if (map['kind'] == 'attachment') {
        final digest = map['sha256'] as String;
        final media = map['media'] as String;
        final File localFile = await cache.fetchOrDownload(digest, attachments);
        final tag = switch (media) {
          'image' => 'img',
          'audio' => 'audio',
          'video' => 'video',
          _ => 'file',
        };
        out.add({
          'tag': tag,
          'src': localFile.path,
          'sha256': digest,
          'filename': map['filename'],
        });
      } else {
        final kind = map['kind'] as String? ?? 'paragraph';
        final row = <String, dynamic>{'t': map['text'] as String? ?? ''};
        if (kind == 'heading') row['k'] = 'h';
        if (kind == 'bullet') row['k'] = 'u';
        if (kind == 'check') {
          row['k'] = 'c';
          row['ok'] = map['checked'] == true;
        }
        out.add(row);
      }
    }
    return out.isEmpty
        ? [
          <String, dynamic>{'t': ''},
        ]
        : out;
  }

  void _applyFocusHistory(Map<String, dynamic> focusData) {
    final totals = <String, int>{};
    for (final rec in engine.recordsOf(SyncRecordKind.focusEntry)) {
      final p = rec.payload;
      if (p == null) continue;
      final day = p['day'] as String;
      totals[day] = (totals[day] ?? 0) + (p['minutes'] as int);
    }
    final previous = Map<String, dynamic>.from(
      focusData['syncedTotals'] as Map? ?? const {},
    );
    if (totals.isEmpty && previous.isEmpty) return;
    final existing = Map<String, dynamic>.from(
      focusData['history'] as Map? ?? const {},
    );
    for (final item in focusData['pendingSync'] as List? ?? const []) {
      final day = item['day'] as String;
      previous[day] = (previous[day] as int? ?? 0) + (item['minutes'] as int);
    }
    for (final day in {...previous.keys, ...totals.keys}) {
      final local = math.max(
        0,
        (existing[day] as int? ?? 0) - (previous[day] as int? ?? 0),
      );
      final total = local + (totals[day] ?? 0);
      if (total == 0) {
        existing.remove(day);
      } else {
        existing[day] = total;
      }
    }
    focusData['syncedTotals'] = totals;
    // Preserve local timer fields (`end`, `remaining`, `minutes`) untouched.
    focusData['history'] = existing;
  }
}
