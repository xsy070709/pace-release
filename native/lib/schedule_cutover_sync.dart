import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'workspace_incremental_sync.dart';
import 'note_incremental_sync.dart';

part 'schedule_groups.dart';

const String _cutoverTestCert = String.fromEnvironment('PACE_LOCAL_CLOUD_CERT');
const int _maxScheduleInt = 9007199254740991;
const int _maxSchedulePayloadBytes = 16 * 1024;

final RegExp _schedUuid = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-[45][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
);
final RegExp _deviceUidRe = RegExp(r'^[0-9a-f]{32}$');

/// Deterministic RFC 4122 UUIDv5 matching Python's `uuid.uuid5(UUID(ns), name)`.
String scheduleUuidV5(String namespaceUuid, String name) {
  final hex = namespaceUuid.replaceAll('-', '').toLowerCase();
  if (hex.length != 32 || !RegExp(r'^[0-9a-f]{32}$').hasMatch(hex)) {
    throw const FormatException('命名空间 UUID 格式无效');
  }
  final nsBytes = Uint8List(16);
  for (var i = 0; i < 16; i++) {
    nsBytes[i] = int.parse(hex.substring(i * 2, i * 2 + 2), radix: 16);
  }
  final nameBytes = utf8.encode(name);
  final input =
      Uint8List(nsBytes.length + nameBytes.length)
        ..setRange(0, nsBytes.length, nsBytes)
        ..setRange(
          nsBytes.length,
          nsBytes.length + nameBytes.length,
          nameBytes,
        );
  final digest = sha1.convert(input).bytes;
  final out = Uint8List.fromList(digest.sublist(0, 16));
  out[6] = (out[6] & 0x0f) | 0x50;
  out[8] = (out[8] & 0x3f) | 0x80;
  String hx(int start, int end) =>
      [
        for (var i = start; i < end; i++)
          out[i].toRadixString(16).padLeft(2, '0'),
      ].join();
  return '${hx(0, 4)}-${hx(4, 6)}-${hx(6, 8)}-${hx(8, 10)}-${hx(10, 16)}';
}

bool _validInt(Object? value) =>
    value is int && value >= -_maxScheduleInt && value <= _maxScheduleInt;

void _checkSchedulePayloadBytes(Map<String, dynamic> payload) {
  if (utf8.encode(jsonEncode(payload)).length > _maxSchedulePayloadBytes) {
    throw const FormatException('日程增量记录超过 16 KiB 上限');
  }
}

class ScheduleItemPayload {
  ScheduleItemPayload({
    required Map<String, dynamic> fields,
    this.projectId,
    this.seriesId,
  }) : fields = Map.unmodifiable(Map<String, dynamic>.from(fields)) {
    if (projectId != null && !_schedUuid.hasMatch(projectId!)) {
      throw const FormatException('project_id 须为有效 UUIDv4/v5');
    }
    if (seriesId != null && !_schedUuid.hasMatch(seriesId!)) {
      throw const FormatException('series_id 须为有效 UUIDv4/v5');
    }
    if (fields.containsKey('id') ||
        fields.containsKey('p') ||
        fields.containsKey('series')) {
      throw const FormatException('schedule_item.fields 不允许包含旧字段 id/p/series');
    }
    if (fields['t'] is! String) {
      throw const FormatException('schedule_item 缺少文本标题 t');
    }
    const allowed = {
      't',
      'd',
      's',
      'e',
      'group',
      'priority',
      'rem',
      'due',
      'until',
      'seriesDay',
      'endDay',
      'short',
      'loc',
      'remark',
      'task',
      'done',
      'all_day',
      'rep',
      'device_uid',
    };
    for (final key in fields.keys) {
      if (!allowed.contains(key)) {
        throw FormatException('schedule_item 包含未声明字段: $key');
      }
    }
    for (final k in const [
      's',
      'e',
      'group',
      'priority',
      'rem',
      'due',
      'until',
      'seriesDay',
      'endDay',
    ]) {
      if (fields.containsKey(k) && !_validInt(fields[k])) {
        throw FormatException('schedule_item 字段 $k 须为有效整数');
      }
    }
    if (fields.containsKey('d') &&
        fields['d'] != null &&
        !_validInt(fields['d'])) {
      throw const FormatException('schedule_item.d 须为整数或 null');
    }
    if (fields.containsKey('device_uid') &&
        (fields['device_uid'] is! String ||
            !_deviceUidRe.hasMatch(fields['device_uid'] as String))) {
      throw const FormatException('device_uid 须为 32 位小写十六进制字符串');
    }
    if (fields['all_day'] == true) {
      final d = fields['d'];
      final endDay = fields['endDay'];
      if (!_validInt(d) ||
          !_validInt(endDay) ||
          (endDay as int) <= (d as int) ||
          fields.containsKey('s') != fields.containsKey('e')) {
        throw const FormatException('全天日程须有合法排他 endDay > d 且时钟字段成对');
      }
    } else if (!fields.containsKey('s') || !fields.containsKey('e')) {
      throw const FormatException('非全天日程须包含 s 与 e 时钟字段');
    }
    _checkSchedulePayloadBytes(toJson());
  }

  final Map<String, dynamic> fields;
  final String? projectId;
  final String? seriesId;

  Map<String, dynamic> toJson() => {
    'fields': Map<String, dynamic>.from(fields),
    if (projectId != null) 'project_id': projectId,
    if (seriesId != null) 'series_id': seriesId,
  };
}

class ScheduleProjectPayload {
  ScheduleProjectPayload({required Map<String, dynamic> fields})
    : fields = Map.unmodifiable(Map<String, dynamic>.from(fields)) {
    if (fields.containsKey('idx')) {
      throw const FormatException('schedule_project.fields 不允许包含旧字段 idx');
    }
    if (fields['name'] is! String) {
      throw const FormatException('schedule_project 缺少文本名称 name');
    }
    const allowed = {'name', 'c', 'start', 'end', 'groups', 'visible', 'fold'};
    for (final key in fields.keys) {
      if (!allowed.contains(key)) {
        throw FormatException('schedule_project 包含未声明字段: $key');
      }
    }
    if (fields.containsKey('groups')) {
      final groups = fields['groups'];
      if (groups is! List || groups.any((g) => g is! String)) {
        throw const FormatException('schedule_project.groups 须为字符串列表');
      }
    }
    _checkSchedulePayloadBytes(toJson());
  }

  final Map<String, dynamic> fields;

  Map<String, dynamic> toJson() => {
    'fields': Map<String, dynamic>.from(fields),
  };
}

class ScheduleCountdownPayload {
  ScheduleCountdownPayload({required Map<String, dynamic> fields})
    : fields = Map.unmodifiable(Map<String, dynamic>.from(fields)) {
    if (fields.containsKey('id')) {
      throw const FormatException('schedule_countdown.fields 不允许包含旧字段 id');
    }
    if (!_validInt(fields['day']) || fields['title'] is! String) {
      throw const FormatException('schedule_countdown 须包含有效整数 day 与文本 title');
    }
    for (final key in fields.keys) {
      if (key != 'day' && key != 'title') {
        throw FormatException('schedule_countdown 包含未声明字段: $key');
      }
    }
    _checkSchedulePayloadBytes(toJson());
  }

  final Map<String, dynamic> fields;

  Map<String, dynamic> toJson() => {
    'fields': Map<String, dynamic>.from(fields),
  };
}

class LegacyWorkspaceSnapshot {
  const LegacyWorkspaceSnapshot({
    required this.revision,
    required this.stamp,
    required this.workspace,
  });

  final int revision;
  final String stamp;
  final Map<String, dynamic>? workspace;
}

class ScheduleCutoverClient {
  ScheduleCutoverClient({
    required this.origin,
    required this.token,
    this.pinnedCertificateBase64,
  });

  final Uri origin;
  final String token;
  final String? pinnedCertificateBase64;
  final Set<HttpClient> _active = {};

  String get _cert => pinnedCertificateBase64 ?? _cutoverTestCert;

  void abort() {
    for (final http in _active.toList()) {
      http.close(force: true);
    }
    _active.clear();
  }

  Future<LegacyWorkspaceSnapshot> fetchLegacyWorkspace() async {
    final decoded = await HttpWorkspaceSyncTransport.exchangeJson(
      origin: origin,
      method: 'GET',
      path: '/v1/workspace',
      authorization: 'Bearer $token',
      pinnedCertificateBase64: _cert,
      active: _active,
    );
    return LegacyWorkspaceSnapshot(
      revision: decoded['revision'] as int,
      stamp: decoded['stamp'] as String,
      workspace:
          decoded['workspace'] == null
              ? null
              : Map<String, dynamic>.from(decoded['workspace'] as Map),
    );
  }

  Future<LegacyWorkspaceSnapshot> putLegacyWorkspace({
    required int revision,
    required String stamp,
    required Map<String, dynamic> workspace,
  }) async {
    final decoded = await HttpWorkspaceSyncTransport.exchangeJson(
      origin: origin,
      method: 'PUT',
      path: '/v1/workspace',
      authorization: 'Bearer $token',
      body: {'revision': revision, 'stamp': stamp, 'workspace': workspace},
      pinnedCertificateBase64: _cert,
      active: _active,
    );
    return LegacyWorkspaceSnapshot(
      revision: decoded['revision'] as int,
      stamp: decoded['stamp'] as String,
      workspace:
          decoded['workspace'] == null
              ? null
              : Map<String, dynamic>.from(decoded['workspace'] as Map),
    );
  }

  Future<ScheduleCutoverMode> migrate({
    required String epoch,
    required int revision,
    required String stamp,
  }) async {
    final decoded = await HttpWorkspaceSyncTransport.exchangeJson(
      origin: origin,
      method: 'POST',
      path: '/v1/schedule/migrate',
      authorization: 'Bearer $token',
      body: {'epoch': epoch, 'revision': revision, 'stamp': stamp},
      pinnedCertificateBase64: _cert,
      active: _active,
    );
    return ScheduleCutoverMode.fromJson(
      Map<String, dynamic>.from(decoded['schedule'] as Map),
    );
  }

  /// Atomically cuts over the account's legacy `/v1/workspace` snapshot to
  /// `/v1/sync` records and pulls the migrated records into [engine].
  Future<ScheduleCutoverMode> cutoverAndPull(
    WorkspaceIncrementalSyncEngine engine, {
    bool Function(LegacyWorkspaceSnapshot)? matchesLocal,
  }) async {
    await engine.sync();
    if (engine.scheduleMode != null) return engine.scheduleMode!;
    final snap = await fetchLegacyWorkspace();
    if (matchesLocal != null && !matchesLocal(snap)) {
      throw const IncrementalSyncException(
        409,
        'revision_conflict',
        '快照刚刚更新，请先核对',
      );
    }
    final mode = await migrate(
      epoch: engine.epoch!,
      revision: snap.revision,
      stamp: snap.stamp,
    );
    engine.scheduleMode = mode;
    await engine.sync();
    return engine.scheduleMode ?? mode;
  }
}

/// Queues rebinding/unlinking all referencing `schedule_item` records together
/// with deleting [projectId] so the server validates references in one batch.
Future<void> enqueueAtomicProjectDeleteWithRebind({
  required WorkspaceIncrementalSyncEngine engine,
  required String projectId,
  String? targetProjectId,
  int targetGroupIndex = 0,
}) async {
  final references =
      engine
          .recordsOf(SyncRecordKind.scheduleItem)
          .where((r) => r.payload?['project_id'] == projectId)
          .toList();
  if (references.length >= 50 || engine.outbox.isNotEmpty) {
    throw StateError('改绑和删除须在同一批次，请先同步其余改动并分批改绑');
  }
  await engine.stageSchedule(() async {
    for (final rec in references) {
      final payload = rec.payload;
      if (payload == null || payload['project_id'] != projectId) continue;
      final nextPayload = <String, dynamic>{
        'fields': Map<String, dynamic>.from(payload['fields'] as Map),
        'project_id': targetProjectId,
        if (payload.containsKey('series_id')) 'series_id': payload['series_id'],
      };
      if (targetProjectId == null) {
        (nextPayload['fields'] as Map<String, dynamic>).remove('group');
      } else {
        final fields = nextPayload['fields'] as Map<String, dynamic>;
        final target = engine.record(
          SyncRecordKind.scheduleProject,
          targetProjectId,
        );
        if (target == null || target.deleted || targetProjectId == projectId) {
          throw const FormatException('请先核对目标项目');
        }
        if (target.payload?['group_schema'] == 2 && _grouped(fields)) {
          final ids = _projectFields(target.payload!)['cloudGroupIds'] as List;
          if (targetGroupIndex < 0 || targetGroupIndex >= ids.length)
            throw const FormatException('目标分组不存在');
          fields.remove('group');
          nextPayload['group_id'] = ids[targetGroupIndex];
        } else {
          fields['group'] = targetGroupIndex;
        }
      }
      await engine.enqueueUpdate(
        SyncRecordKind.scheduleItem,
        rec.id,
        nextPayload,
      );
    }
    await engine.enqueueDelete(SyncRecordKind.scheduleProject, projectId);
  });
}

List<SyncedWorkspaceRecord> _orderedScheduleRecords(
  WorkspaceIncrementalSyncEngine engine,
  String kind,
) {
  final list = engine.recordsOf(kind);
  list.sort((a, b) {
    final ap = a.legacyPosition;
    final bp = b.legacyPosition;
    if (ap != null && bp != null) return ap.compareTo(bp);
    if (ap != null) return -1;
    if (bp != null) return 1;
    return a.seq.compareTo(b.seq);
  });
  return list;
}

/// Reconstructs a local `{data, projects, countdowns, seq}` workspace snapshot
/// from migrated/incremental schedule records while preserving `legacy_position`
/// ordering, clockless all-day fields, floating civil times, and `device_uid`.
Map<String, dynamic> materializeLegacyScheduleWorkspace(
  WorkspaceIncrementalSyncEngine engine,
) {
  var nextId = math.max(1, (engine.scheduleMode?.legacySeq ?? 0) + 1);
  final projectIdxByUuid = <String, int>{};
  final seriesNumByUuid = <String, int>{};

  final projects = <Map<String, dynamic>>[];
  for (final rec in _orderedScheduleRecords(
    engine,
    SyncRecordKind.scheduleProject,
  )) {
    final fields = _projectFields(rec.payload!);
    final idx = nextId++;
    projectIdxByUuid[rec.id] = idx;
    projects.add({...fields, 'idx': idx, 'cloudId': rec.id});
  }

  final data = <Map<String, dynamic>>[];
  for (final rec in _orderedScheduleRecords(
    engine,
    SyncRecordKind.scheduleItem,
  )) {
    final payload = rec.payload!;
    final fields = Map<String, dynamic>.from(payload['fields'] as Map);
    _decodeItemGroup(fields, payload, projects);
    final id = nextId++;
    final projectUuid = payload['project_id'] as String?;
    final seriesUuid = payload['series_id'] as String?;
    final row = <String, dynamic>{
      ...fields,
      'id': id,
      'cloudId': rec.id,
      if (projectUuid != null && projectIdxByUuid.containsKey(projectUuid))
        'p': projectIdxByUuid[projectUuid]
      else
        'p': 0,
    };
    if (seriesUuid != null) {
      final sNum = seriesNumByUuid.putIfAbsent(seriesUuid, () => nextId++);
      row['series'] = sNum;
      row['cloudSeriesId'] = seriesUuid;
    }
    data.add(row);
  }

  final countdowns = <Map<String, dynamic>>[];
  for (final rec in _orderedScheduleRecords(
    engine,
    SyncRecordKind.scheduleCountdown,
  )) {
    final fields = Map<String, dynamic>.from(rec.payload!['fields'] as Map);
    countdowns.add({...fields, 'id': nextId++, 'cloudId': rec.id});
  }

  return {
    'seq': nextId,
    'data': data,
    'projects': projects,
    'countdowns': countdowns,
  };
}

const Set<String> _itemAllowedFields = {
  't',
  'd',
  's',
  'e',
  'group',
  'priority',
  'rem',
  'due',
  'until',
  'seriesDay',
  'endDay',
  'short',
  'loc',
  'remark',
  'task',
  'done',
  'all_day',
  'rep',
  'device_uid',
};

const Set<String> _projectAllowedFields = {
  'name',
  'c',
  'start',
  'end',
  'groups',
  'visible',
  'fold',
};

const _collections = {
  'projects': SyncRecordKind.scheduleProject,
  'data': SyncRecordKind.scheduleItem,
  'countdowns': SyncRecordKind.scheduleCountdown,
};

// Persist newly assigned IDs locally before any request. Names and list
// positions are not identities, including for same-title recurring events.
bool prepareScheduleIdentities(Map<String, dynamic> workspace) {
  var changed = false;
  final series = <int, String>{};
  for (final row in (workspace['data'] as List).cast<Map<String, dynamic>>()) {
    if (row['series'] is int && row['cloudSeriesId'] is String) {
      series[row['series']] = row['cloudSeriesId'];
    }
  }
  for (final collection in _collections.keys) {
    final seen = <String>{};
    for (final row
        in (workspace[collection] as List).cast<Map<String, dynamic>>()) {
      if (row['cloudId'] == null) {
        row['cloudId'] = newSyncUuidV4();
        changed = true;
      }
      if (collection == 'projects' && row['cloudGroupIds'] != null) {
        final ids = List<String>.from(row['cloudGroupIds'] as List);
        final groups = row['groups'] as List;
        if (ids.length > groups.length)
          throw const FormatException('删除分组需先核对引用');
        if (ids.length < groups.length) {
          row['cloudGroupIds'] = [
            ...ids,
            for (var j = ids.length; j < groups.length; j++) newSyncUuidV4(),
          ];
          changed = true;
        }
        packScheduleProject(row);
      }
      if (!seen.add(row['cloudId'] as String))
        throw const FormatException('本机日程标识重复');
      if (row['series'] is int && row['cloudSeriesId'] == null) {
        row['cloudSeriesId'] = series.putIfAbsent(row['series'], newSyncUuidV4);
        changed = true;
      }
    }
  }
  return changed;
}

String scheduleRowDigest(Map<String, dynamic> row) =>
    sha256.convert(utf8.encode(jsonEncode(row))).toString();

Map<String, dynamic> scheduleBaseline(
  WorkspaceIncrementalSyncEngine engine,
  Map<String, dynamic> workspace,
) {
  final base = <String, dynamic>{};
  for (final entry in _collections.entries) {
    for (final row
        in (workspace[entry.key] as List).cast<Map<String, dynamic>>()) {
      final id = row['cloudId'];
      if (id == null) continue;
      final rec = engine.record(entry.value, id);
      if (rec != null && !rec.deleted) {
        base[rec.compositeKey] = {
          'version': rec.version,
          'digest': scheduleRowDigest(row),
        };
      }
    }
  }
  return base;
}

/// Diffs local `{data, projects, countdowns}` against migrated/incremental
/// records in [engine] and enqueues creates/updates/deletes in safe reference
/// order (projects created before items; items deleted/rebound before projects).
Future<void> pushLocalScheduleDiff({
  required WorkspaceIncrementalSyncEngine engine,
  required Map<String, dynamic> localWorkspace,
  Map<String, dynamic>? baseline,
}) async {
  if (engine.scheduleMode == null) return;
  prepareScheduleIdentities(localWorkspace);
  await engine.stageSchedule(() async {
    final seen = <String>{};
    final projectUuids = <int, String>{};
    for (final row in localWorkspace['projects'] as List) {
      if (row['idx'] is! int || projectUuids.containsKey(row['idx'])) {
        throw const FormatException('项目编号缺失或重复');
      }
      projectUuids[row['idx']] = row['cloudId'];
    }

    Future<void> submit(
      String kind,
      String id,
      Map<String, dynamic>? payload,
    ) async {
      final key = WorkspaceIncrementalSyncEngine.keyOf(kind, id);
      if (engine.conflicts.containsKey(key)) {
        await engine.retainDraft(kind, id, payload);
        return;
      }
      final previous = engine.record(kind, id);
      if (payload == null &&
          (previous == null || previous.deleted) &&
          !engine.pending(kind, id))
        return;
      if (payload != null &&
          previous != null &&
          !previous.deleted &&
          sameSyncValue(previous.payload, payload) &&
          !engine.pending(kind, id))
        return;
      final version = baseline?[key]?['version'];
      if (previous?.deleted == true ||
          (version != null && version != previous?.version)) {
        await engine.retainDraft(kind, id, payload);
      } else if (payload == null) {
        await engine.enqueueDelete(kind, id);
      } else if (previous == null) {
        await engine.enqueueCreate(kind, payload, explicitId: id);
      } else {
        await engine.enqueueUpdate(kind, id, payload);
      }
    }

    for (final collection in _collections.entries) {
      final kind = collection.value;
      for (final row
          in (localWorkspace[collection.key] as List)
              .cast<Map<String, dynamic>>()) {
        final id = row['cloudId'] as String;
        final key = WorkspaceIncrementalSyncEngine.keyOf(kind, id);
        seen.add(key);
        if (baseline?[key]?['digest'] == scheduleRowDigest(row)) continue;
        if (kind == SyncRecordKind.scheduleProject) {
          final packed = packScheduleProject(row);
          if (engine.record(kind, id)?.payload?['group_schema'] == 2 &&
              packed['group_schema'] != 2) {
            await engine.retainDraft(kind, id, packed);
          } else {
            await submit(kind, id, packed);
          }
        } else if (kind == SyncRecordKind.scheduleItem) {
          final fields = {
            for (final k in _itemAllowedFields)
              if (row.containsKey(k)) k: row[k],
          };
          final project = row['p'];
          final ref =
              project == null || project == 0 ? null : projectUuids[project];
          if (project != null && project != 0 && ref == null) {
            throw const FormatException('日程关联的项目缺失，已保留本机草稿');
          }
          final payload =
              ScheduleItemPayload(
                fields: fields,
                projectId: ref,
                seriesId: row['series'] == null ? null : row['cloudSeriesId'],
              ).toJson();
          final prior = engine.record(kind, id)?.payload;
          if (ref == null && prior?.containsKey('project_id') == true)
            payload['project_id'] = null;
          if (row['series'] == null && prior?.containsKey('series_id') == true)
            payload['series_id'] = null;
          final owner =
              (localWorkspace['projects'] as List)
                  .cast<Map<String, dynamic>>()
                  .where((p) => p['cloudId'] == ref)
                  .singleOrNull;
          final remoteProject =
              ref == null
                  ? null
                  : engine.record(SyncRecordKind.scheduleProject, ref)?.payload;
          final verified =
              owner != null &&
              baseline?['schedule_project:$ref']?['digest'] ==
                  scheduleRowDigest(owner);
          final mapped = _encodeItemGroup(
            payload,
            owner,
            remoteProject,
            verifiedLegacy: verified,
          );
          final chosen = mapped?['group_id'];
          final removed =
              chosen != null &&
              remoteProject?['group_schema'] == 2 &&
              !(remoteProject!['groups'] as List).any(
                (g) => g['id'] == chosen,
              ) &&
              !engine.outbox.any(
                (m) =>
                    m.kind == SyncRecordKind.scheduleProject &&
                    m.id == ref &&
                    (m.payload?['groups'] as List? ?? const []).any(
                      (g) => g['id'] == chosen,
                    ),
              );
          if (mapped == null || removed) {
            await engine.retainDraft(kind, id, payload);
          } else {
            await submit(kind, id, mapped);
          }
        } else {
          await submit(
            kind,
            id,
            ScheduleCountdownPayload(
              fields: {'day': row['day'], 'title': row['title']},
            ).toJson(),
          );
        }
      }
    }
    // Only absence from a previously published local snapshot is a delete.
    // A fresh page may contain rows the user has never seen.
    for (final kind in [
      SyncRecordKind.scheduleItem,
      SyncRecordKind.scheduleCountdown,
      SyncRecordKind.scheduleProject,
    ]) {
      for (final key in (baseline ?? const <String, dynamic>{}).keys) {
        if (key.startsWith('$kind:') && !seen.contains(key)) {
          await submit(kind, key.substring(kind.length + 1), null);
        }
      }
    }
  });
}

// The UI and workspace tools use description. Some older local records
// carry desc. Neither key belongs in a sync payload.
Map<String, dynamic> projectLocalFields(Map? prior) => {
  for (final field in ['description', 'desc'])
    if (prior?[field] is String) field: prior![field],
};

/// Only for normal post-migration deltas, never for a full pull or recovery.
/// Both notification taps and widget clicks use local IDs. A retained ID
/// must still name the same cloud row, and a new one must be above the
/// previous high-water mark so it cannot reuse a removed target.
bool preservesScheduleTargets(
  Map<String, dynamic> before,
  Map<String, dynamic> after,
) {
  final oldCloud = before['cloud'], newCloud = after['cloud'];
  final marker = before['reminderGeneration'];
  if (oldCloud is! Map ||
      newCloud is! Map ||
      marker is! String ||
      !RegExp(r'^[0-9a-f]{32}$').hasMatch(marker) ||
      marker != after['reminderGeneration'])
    return false;
  for (final field in ['origin', 'username', 'scheduleNamespace']) {
    final value = oldCloud[field];
    if (value is! String || value.trim().isEmpty || value != newCloud[field]) {
      return false;
    }
    if (field == 'scheduleNamespace' && !_schedUuid.hasMatch(value))
      return false;
  }

  final limit = before['seq'], next = after['seq'];
  if (limit is! int || next is! int || limit < 0 || next < limit) return false;

  Map<int, String>? targets(Object? rows, int seq) {
    if (rows is! List) return null;
    final result = <int, String>{};
    final cloudIds = <String>{};
    for (final row in rows) {
      if (row is! Map) return null;
      final id = row['id'], cloudId = row['cloudId'];
      if (id is! int ||
          id <= 0 ||
          id > seq ||
          result.containsKey(id) ||
          cloudId is! String ||
          !_schedUuid.hasMatch(cloudId) ||
          !cloudIds.add(cloudId))
        return null;
      result[id] = cloudId;
    }
    return result;
  }

  var retained = false;
  for (final collection in ['data', 'countdowns']) {
    final prior = targets(before[collection], limit);
    final incoming = targets(after[collection], next);
    if (prior == null || incoming == null) return false;
    final oldCloudIds = prior.values.toSet();
    for (final row in incoming.entries) {
      if (row.key <= limit) {
        if (prior[row.key] != row.value) return false;
        if (collection == 'data') retained = true;
      } else if (oldCloudIds.contains(row.value)) {
        return false;
      }
    }
  }
  return retained;
}

/// Applies incremental schedule records from [engine] into [targetWorkspace]
/// while preserving non-cloud local fields (notes, focus, deviceCalendars,
/// project descriptions) and stable numeric IDs for already-known records.
void applyRemoteScheduleToWorkspace({
  required WorkspaceIncrementalSyncEngine engine,
  required Map<String, dynamic> targetWorkspace,
}) {
  final mode = engine.scheduleMode;
  if (mode == null) return;
  // Recover device-local numeric IDs and project descriptions on first
  // migration using exactly the server's documented UUIDv5 names.
  for (final entry in _collections.entries) {
    final rows = targetWorkspace[entry.key] as List? ?? const [];
    for (var i = 0; i < rows.length; i++) {
      final row = rows[i] as Map;
      if (row['cloudId'] != null) continue;
      final old = row[entry.key == 'projects' ? 'idx' : 'id'];
      final id = scheduleUuidV5(mode.namespace, '${entry.value}:$old');
      final byPosition = scheduleUuidV5(
        mode.namespace,
        '${entry.value}:position:$i',
      );
      if (engine.record(entry.value, id) != null) {
        row['cloudId'] = id;
      } else if (entry.key == 'countdowns' &&
          engine.record(entry.value, byPosition) != null) {
        row['cloudId'] = byPosition;
      }
    }
  }
  final prevProjectsByCid = <String, Map<String, dynamic>>{};
  for (final raw in (targetWorkspace['projects'] as List? ?? const [])) {
    final m = raw as Map<String, dynamic>;
    final cid = m['cloudId'];
    if (cid is String && cid.isNotEmpty) prevProjectsByCid[cid] = m;
  }
  final prevItemsByCid = <String, Map<String, dynamic>>{};
  for (final raw in (targetWorkspace['data'] as List? ?? const [])) {
    final m = raw as Map<String, dynamic>;
    final cid = m['cloudId'];
    if (cid is String && cid.isNotEmpty) prevItemsByCid[cid] = m;
  }
  final prevCountdownsByCid = <String, Map<String, dynamic>>{};
  for (final raw in (targetWorkspace['countdowns'] as List? ?? const [])) {
    final m = raw as Map<String, dynamic>;
    final cid = m['cloudId'];
    if (cid is String && cid.isNotEmpty) prevCountdownsByCid[cid] = m;
  }

  var nextId = math.max(
    (targetWorkspace['seq'] as int? ?? 0) + 1,
    (engine.scheduleMode?.legacySeq ?? 0) + 1,
  );
  final projectIdxByUuid = <String, int>{};
  final seriesNumByUuid = <String, int>{};

  final projects = <Map<String, dynamic>>[];
  for (final rec in _orderedScheduleRecords(
    engine,
    SyncRecordKind.scheduleProject,
  )) {
    final prev = prevProjectsByCid[rec.id];
    if (engine.conflicts.containsKey(rec.compositeKey) && prev != null) {
      final idx = (prev['idx'] is int) ? prev['idx'] as int : nextId++;
      nextId = math.max(nextId, idx + 1);
      projectIdxByUuid[rec.id] = idx;
      final display = Map<String, dynamic>.from(prev);
      if (rec.payload?['group_schema'] == 2) {
        // Preserve the local project edit in the separate conflict draft.
        // The live tasks, including new tasks from other clients, refer to
        // the server's group IDs and must be projected against those IDs.
        final current = _projectFields(rec.payload!);
        display['groups'] = current['groups'];
        display['cloudGroupIds'] = current['cloudGroupIds'];
      }
      projects.add(display);
      continue;
    }
    final fields = _projectFields(rec.payload!);
    final idx = (prev?['idx'] is int) ? prev!['idx'] as int : nextId++;
    nextId = math.max(nextId, idx + 1);
    projectIdxByUuid[rec.id] = idx;
    projects.add({
      ...projectLocalFields(prev),
      ...fields,
      'idx': idx,
      'cloudId': rec.id,
    });
  }

  final data = <Map<String, dynamic>>[];
  for (final rec in _orderedScheduleRecords(
    engine,
    SyncRecordKind.scheduleItem,
  )) {
    final prev = prevItemsByCid[rec.id];
    if (engine.conflicts.containsKey(rec.compositeKey) && prev != null) {
      final id = (prev['id'] is int) ? prev['id'] as int : nextId++;
      nextId = math.max(nextId, id + 1);
      data.add(_heldItem(prev, engine.conflicts[rec.compositeKey]!, projects));
      continue;
    }
    final payload = rec.payload!;
    final fields = Map<String, dynamic>.from(payload['fields'] as Map);
    _decodeItemGroup(fields, payload, projects);
    final id = (prev?['id'] is int) ? prev!['id'] as int : nextId++;
    nextId = math.max(nextId, id + 1);
    final projectUuid = payload['project_id'] as String?;
    final seriesUuid = payload['series_id'] as String?;
    final row = <String, dynamic>{
      ...fields,
      'id': id,
      'cloudId': rec.id,
      'p':
          projectUuid != null && projectIdxByUuid.containsKey(projectUuid)
              ? projectIdxByUuid[projectUuid]
              : 0,
    };
    if (seriesUuid != null) {
      final sNum = seriesNumByUuid.putIfAbsent(
        seriesUuid,
        () => (prev?['series'] is int) ? prev!['series'] as int : nextId++,
      );
      nextId = math.max(nextId, sNum + 1);
      row['series'] = sNum;
      row['cloudSeriesId'] = seriesUuid;
    }
    data.add(row);
  }

  final countdowns = <Map<String, dynamic>>[];
  for (final rec in _orderedScheduleRecords(
    engine,
    SyncRecordKind.scheduleCountdown,
  )) {
    final prev = prevCountdownsByCid[rec.id];
    if (engine.conflicts.containsKey(rec.compositeKey) && prev != null) {
      final id = (prev['id'] is int) ? prev['id'] as int : nextId++;
      nextId = math.max(nextId, id + 1);
      countdowns.add(Map<String, dynamic>.from(prev));
      continue;
    }
    final fields = Map<String, dynamic>.from(rec.payload!['fields'] as Map);
    final id = (prev?['id'] is int) ? prev!['id'] as int : nextId++;
    nextId = math.max(nextId, id + 1);
    countdowns.add({...fields, 'id': id, 'cloudId': rec.id});
  }

  // An explicit tombstone in conflict must not discard the device draft.
  void preserve(
    String kind,
    Map<String, Map<String, dynamic>> previous,
    List<Map<String, dynamic>> rows,
  ) {
    for (final draft in engine.conflicts.values.where((d) => d.kind == kind)) {
      if (draft.localDeleted) {
        rows.removeWhere((row) => row['cloudId'] == draft.id);
      } else if (previous.containsKey(draft.id) &&
          !rows.any((row) => row['cloudId'] == draft.id)) {
        rows.add(
          kind == SyncRecordKind.scheduleItem
              ? _heldItem(previous[draft.id]!, draft, projects)
              : previous[draft.id]!,
        );
      }
    }
  }

  preserve(SyncRecordKind.scheduleItem, prevItemsByCid, data);
  preserve(SyncRecordKind.scheduleCountdown, prevCountdownsByCid, countdowns);
  preserve(SyncRecordKind.scheduleProject, prevProjectsByCid, projects);
  targetWorkspace['seq'] = nextId - 1;
  targetWorkspace['projects'] = projects;
  targetWorkspace['data'] = data;
  targetWorkspace['countdowns'] = countdowns;
}
