part of 'main.dart';

// Only this projection crosses the sync boundary. The two native stores own
// the original rows, confirmation handles, workspace references and models.
const _turnKind = SyncRecordKind.assistantTurn;
const _memoryKind = SyncRecordKind.memory;

Obj _displayRow(String kind, Obj row) {
  if (kind == _memoryKind) {
    final fact = MemorySyncPayload.fromJson(row);
    if (containsSyncSecret(fact.key) || containsSyncSecret(fact.value)) {
      throw const FormatException('这条记忆只保留在本机');
    }
    return {'kind': kind, ...fact.toJson()};
  }
  if (kind != _turnKind) throw const FormatException('无效助手记录');
  final title = row['thread_name'] as String,
      user = row['user'] as String,
      answer = row['assistant'] as String;
  if ([title, user, answer].any(containsSyncSecret) ||
      answer.contains('待确认的预览，未核实写入：')) {
    throw const FormatException('该对话只保留在本机');
  }
  final r = row['calendar_write'];
  if (r != null &&
      (r is! Obj || !AssistantTurnPayload.validDisplayReceipt(r))) {
    throw const FormatException('未核实的回执');
  }
  final w = row['workspace_write'];
  if (w != null &&
      (r != null ||
          w is! Obj ||
          !AssistantTurnPayload.validWorkspaceReceipt(w) ||
          user != '工作区操作' ||
          answer != '工作区回执')) {
    throw const FormatException('无效的工作区回执');
  }
  return {
    'kind': kind,
    'thread_name': title.trim(),
    'user': user.trim(),
    'assistant': answer.trim(),
    if (w != null)
      'workspace_write': {
        'entity': w['entity'],
        'action': w['action'],
        'count': w['count'],
      },
    if (r != null)
      'calendar_write': {
        'state': r['state'],
        'editable_count': r['editable_count'],
        'count': r['count'],
      },
  };
}

String _displayDigest(Obj value) =>
    sha256.convert(utf8.encode(jsonEncode(value))).toString();

/// Reconcile the local store's last acknowledged version with the latest
/// account page. Native writes compare the stamp again inside the transaction.
class _HistoryPlan {
  _HistoryPlan(this.engine, this.snapshot);
  final WorkspaceIncrementalSyncEngine engine;
  final Obj snapshot;
  final updates = <Obj>[], reservations = <Obj>[];
  final uploads = <({String kind, String id, Obj? payload})>[];
  final _threads = <String, String>{};
  final _names = <String, String>{};
  final _ambiguous = <String>{};
  final _positions = <String, int>{};
  final _keys = <String, String>{};
  final _blocked = <String>{};
  bool warning = false;

  void _key(String key, String id) {
    final prior = _keys[key];
    if (prior != null && prior != id) {
      _blocked.addAll([prior, id]);
      warning = true;
    }
    _keys[key] = id;
  }

  Obj _wire(Obj row, SyncedWorkspaceRecord? remote) {
    if (row['kind'] == _memoryKind)
      return MemorySyncPayload.fromJson(row).toJson();
    final name = row['thread_name'] as String;
    final thread = _threads.putIfAbsent(name, newSyncUuidV4);
    final position =
        remote?.payload?['position'] as int? ?? ((_positions[thread] ?? 0) + 1);
    _positions[thread] = math.max(position, _positions[thread] ?? 0);
    return AssistantTurnPayload.sanitized(
      threadId: thread,
      threadName: name,
      position: position,
      user: row['user'],
      assistant: row['assistant'],
      calendarWrite: row['calendar_write'],
      workspaceWrite: row['workspace_write'],
    ).toJson();
  }

  void build() {
    final rows = snapshot['rows'] as Obj, base = snapshot['base'] as Obj;
    final pending = Set<String>.from(snapshot['pending']);
    final remote = <String, SyncedWorkspaceRecord>{};
    for (final key in snapshot['reserved']) {
      _key(key, '');
    }
    for (final entry in rows.entries) {
      if (entry.value['kind'] == _memoryKind)
        _key(entry.value['key'], entry.key);
    }
    final turns = engine.recordsOf(_turnKind, includeDeleted: true)
      ..sort(compareAssistantTurns);
    for (final record in [
      ...turns,
      ...engine.recordsOf(_memoryKind, includeDeleted: true),
    ]) {
      final p = record.payload;
      if (remote.containsKey(record.id)) {
        _blocked.add(record.id);
        warning = true;
      }
      remote[record.id] = record;
      if (p == null) continue;
      if (record.kind == _memoryKind) {
        _key(p['key'], record.id);
      } else {
        final name = p['thread_name'] as String,
            thread = p['thread_id'] as String;
        final prior = _names.putIfAbsent(thread, () => name);
        if (_threads.putIfAbsent(name, () => thread) != thread ||
            prior != name) {
          _ambiguous.addAll([name, prior]);
          warning = true;
        }
        _positions[thread] = math.max(
          p['position'] as int,
          _positions[thread] ?? 0,
        );
      }
    }
    for (final entry in rows.entries) {
      final retry = engine.retryThread(entry.key);
      if (retry != null && entry.value['kind'] == _turnKind) {
        final name = entry.value['thread_name'] as String;
        if (_threads.putIfAbsent(name, () => retry) != retry) {
          _ambiguous.add(name);
          warning = true;
        }
      }
    }
    for (final id in {...remote.keys, ...base.keys, ...rows.keys}) {
      if (pending.contains(id) || _blocked.contains(id)) continue;
      try {
        _compare(id, rows[id], base[id], remote[id]);
      } on FormatException {
        warning = true;
      } on SyncSanitizationException {
        warning = true;
      }
    }
  }

  void _compare(String id, Obj? raw, Obj? base, SyncedWorkspaceRecord? record) {
    final kind = (base?['kind'] ?? raw?['kind'] ?? record!.kind) as String;
    if (_ambiguous.contains(raw?['thread_name']) ||
        _ambiguous.contains(record?.payload?['thread_name']))
      return;
    if ((record != null && record.kind != kind) ||
        (raw != null && raw['kind'] != kind) ||
        engine.conflicts.containsKey(
          WorkspaceIncrementalSyncEngine.keyOf(kind, id),
        )) {
      warning = true;
      return;
    }
    final local = raw == null ? null : _displayRow(kind, raw);
    final cloud =
        record?.payload == null ? null : _displayRow(kind, record!.payload!);
    if (local != null &&
        cloud != null &&
        (local['thread_name'] != cloud['thread_name'] ||
            local['key'] != cloud['key'] ||
            !sameSyncValue(
              local['workspace_write'],
              cloud['workspace_write'],
            ))) {
      warning = true;
      return;
    }
    if (cloud != null &&
        !sameSyncValue(record!.payload, _wire(cloud, record))) {
      throw const FormatException('云端历史含有未知字段');
    }
    if (local == null && cloud == null) {
      // A missing create may still be in flight. Keep its reservation
      // until a tombstone, so a delayed arrival can still be deleted.
      if (base != null && record?.deleted == true) {
        updates.add({'id': id, 'base': null});
      }
      return;
    }
    final localHash = local == null ? null : _displayDigest(local);
    final remoteHash = cloud == null ? null : _displayDigest(cloud);
    final localDirty = localHash != base?['digest'];
    final remoteDirty =
        record == null && base?['version'] == 0
            ? false
            : remoteHash != base?['digest'];
    if (record == null && base != null && base['version'] != 0) {
      // Missing after a server recovery never authorizes a delete or upload.
      warning = true;
      return;
    }
    if (localHash != remoteHash && localDirty) {
      if (remoteDirty || record?.deleted == true) {
        // Preserve both versions. No silent overwrite or tombstone reuse.
        warning = true;
        return;
      }
      final payload = local == null ? null : _wire(local, record);
      uploads.add((kind: kind, id: id, payload: payload));
      if (base == null) {
        // If the user clears this turn while the POST is in flight we still
        // know which server ID to delete, even after a client restart.
        reservations.add({
          'id': id,
          'base': {'kind': kind, 'version': 0, 'digest': localHash},
        });
      }
      return;
    }
    if (record == null) {
      if (base?['version'] == 0 && local != null) {
        uploads.add((kind: kind, id: id, payload: _wire(local, null)));
      }
      return;
    }
    // Keep the acknowledged display order separate from content hashes.
    // An old local row can need a new position without a content replacement.
    final meta =
        cloud == null
            ? null
            : <String, dynamic>{
              'kind': kind,
              'version': record.version,
              'digest': remoteHash,
              if (kind == _turnKind) ...{
                'thread_id': record.payload!['thread_id'],
                'position': record.payload!['position'],
              },
            };
    if (localHash == remoteHash && sameSyncValue(base, meta)) return;
    updates.add({
      'id': id,
      'base': meta,
      if (cloud != null && localHash != remoteHash) 'row': cloud,
    });
  }
}

Future<({bool changed, bool warning})> syncAssistantHistory(
  WorkspaceIncrementalSyncEngine engine,
  AssistantHistoryClient client,
  void Function() check,
) async {
  const op = 'assistant_history_sync';
  Future<Obj> request(Obj body) async {
    check();
    final data = await client.request(op, body);
    check();
    return data;
  }

  var changed = false, warning = false, pushed = false;
  for (var pass = 0; pass < 3; pass++) {
    if (!engine.assistantHistory || !client.canSyncHistory(engine.scope)) break;
    final snapshot = await request({});
    final plan = _HistoryPlan(engine, snapshot)..build();
    warning = warning || plan.warning;
    final materialize = plan.updates.any(
      (r) => r['row'] != null || r['base'] == null,
    );
    final changes = [
      ...plan.updates,
      if (!pushed && !materialize) ...plan.reservations,
    ];
    if (changes.isNotEmpty) {
      final result = await request({
        'stamp': snapshot['stamp'],
        'changes': changes,
      });
      if (result['applied'] != true) break;
      // The native display may also have reordered already-present rows.
      changed =
          changed ||
          materialize ||
          plan.updates.any((r) => r['base']?['kind'] == _turnKind);
    }
    if (pushed) break;
    // Applying a remote forget or correction can also redact a previously
    // local-only turn. Discard all pre-redaction payloads and export again.
    if (materialize) continue;
    check();
    final sent = await engine.syncDisplayChanges(plan.uploads, () async {
      if (!client.canSyncHistory(engine.scope)) return false;
      final fresh = await request({});
      // A confirmation, local forget or concurrent edit invalidates the
      // export. Metadata-only acknowledgements need not match the old base.
      return sameSyncValue(fresh['rows'], snapshot['rows']) &&
          sameSyncValue(fresh['pending'], snapshot['pending']) &&
          sameSyncValue(fresh['reserved'], snapshot['reserved']);
    });
    check();
    if (!sent || plan.uploads.isEmpty) break;
    pushed = true;
  }
  return (changed: changed, warning: warning);
}
