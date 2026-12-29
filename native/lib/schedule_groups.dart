part of 'schedule_cutover_sync.dart';

typedef _GroupRow = Map<String, dynamic>;

/// The UI continues to use numeric positions. Only this local list relates
/// positions to the stable cloud IDs. It is excluded from legacy snapshots.
_GroupRow _projectFields(_GroupRow payload) {
  final fields = _GroupRow.from(payload['fields'] as Map);
  if (!payload.containsKey('group_schema') && !payload.containsKey('groups')) {
    fields.putIfAbsent('groups', () => <String>[]);
    return fields;
  }
  final groups = payload['groups'];
  if (payload['group_schema'] != 2 ||
      payload['group_schema'] is! int ||
      fields.containsKey('groups') ||
      groups is! List ||
      groups.length > 512) {
    throw const FormatException('无法核对项目分组格式，已暂停覆盖');
  }
  final names = <String>[], ids = <String>[];
  for (final group in groups) {
    if (group is! Map ||
        group['name'] is! String ||
        group['id'] is! String ||
        !_schedUuid.hasMatch(group['id']) ||
        ids.contains(group['id'])) {
      throw const FormatException('项目分组标识缺失或重复');
    }
    ids.add(group['id']);
    names.add(group['name']);
  }
  fields['groups'] = names;
  fields['cloudGroupIds'] = ids;
  return fields;
}

_GroupRow packScheduleProject(_GroupRow row) {
  final fields = <String, dynamic>{
    for (final key in _projectAllowedFields)
      if (row.containsKey(key)) key: row[key],
  };
  final payload = ScheduleProjectPayload(fields: fields).toJson();
  final ids = row['cloudGroupIds'];
  if (ids != null) {
    final names = (payload['fields'] as Map).remove('groups');
    if (names is! List || ids is! List || names.length != ids.length) {
      throw const FormatException('本机分组和标识未对齐，请先核对');
    }
    payload['group_schema'] = 2;
    payload['groups'] = [
      for (var i = 0; i < ids.length; i++) {'id': ids[i], 'name': names[i]},
    ];
    _projectFields(payload);
    _checkSchedulePayloadBytes(payload);
  }
  return payload;
}

bool _grouped(Map fields) => fields['task'] == true || fields['d'] == null;

void _decodeItemGroup(
  _GroupRow fields,
  _GroupRow payload,
  List<_GroupRow> projects,
) {
  final projectId = payload['project_id'];
  final target = projects.where((p) => p['cloudId'] == projectId).singleOrNull;
  final ids = target?['cloudGroupIds'] as List?;
  if (payload.containsKey('group_id')) {
    final index = ids?.indexOf(payload['group_id']) ?? -1;
    if (index < 0 || !_grouped(fields) || fields.containsKey('group')) {
      throw const FormatException('分组归属不明，请重新拉取项目和事项');
    }
    fields['group'] = index;
  } else if (ids != null && _grouped(fields)) {
    throw const FormatException('已升级项目的待办缺少分组标识');
  }
}

/// Rebase only by the contract's UUIDv5 for an existing legacy position.
/// A recycled position or a matching label never proves group membership.
String? _stableGroupFor(
  _GroupRow project,
  int index, {
  required bool wasLegacy,
}) {
  final ids = project['cloudGroupIds'] as List?;
  if (ids == null || index < 0) return null;
  if (!wasLegacy) return index < ids.length ? ids[index] as String : null;
  final expected = scheduleUuidV5(project['cloudId'], 'group:$index');
  return ids.contains(expected) ? expected : null;
}

_GroupRow? _encodeItemGroup(
  _GroupRow payload,
  _GroupRow? project,
  _GroupRow? remote, {
  required bool verifiedLegacy,
}) {
  final fields = payload['fields'] as _GroupRow;
  if (project == null || !_grouped(fields)) return payload;
  final stable = project['cloudGroupIds'] != null;
  if (!stable && remote?['group_schema'] != 2) return payload;
  final index = fields['group'] ?? 0;
  if (index is! int || index < 0 || index >= (project['groups'] as List).length)
    return null;
  if (!stable && !verifiedLegacy) return null;
  final target =
      stable
          ? project
          : {..._projectFields(remote!), 'cloudId': project['cloudId']};
  final groupId = _stableGroupFor(target, index, wasLegacy: !stable);
  if (groupId == null) return null;
  fields.remove('group');
  payload['group_id'] = groupId;
  _checkSchedulePayloadBytes(payload);
  return payload;
}

extension StableProjectClient on ScheduleCutoverClient {
  Future<int> upgradeGroups({
    required String projectId,
    required int version,
    required String epoch,
    required String namespace,
  }) async {
    if (!_schedUuid.hasMatch(projectId) ||
        !_schedUuid.hasMatch(namespace) ||
        version < 1 ||
        epoch.isEmpty) {
      throw const FormatException('无法核对项目、账号或版本');
    }
    final reply = await HttpWorkspaceSyncTransport.exchangeJson(
      origin: origin,
      method: 'POST',
      path: '/v1/schedule/projects/$projectId/groups/upgrade',
      authorization: 'Bearer $token',
      pinnedCertificateBase64: _cert,
      active: _active,
      body: {
        'epoch': epoch,
        'schedule_namespace': namespace,
        'base_version': version,
      },
    );
    if (reply['epoch'] != epoch ||
        reply['project_id'] != projectId ||
        reply['version'] is! int ||
        reply['version'] != version + 1) {
      throw const FormatException('分组升级回执与项目不匹配，请重新同步');
    }
    return reply['version'] as int;
  }
}

/// Reorder a project's UI indices by ID, never by name. Refuse to remove a
/// group until its tasks have been moved. The caller publishes the two lists
/// together, after the whole operation validates.
void editStableGroups({
  required _GroupRow workspace,
  required String projectId,
  required List<String> ids,
  required List<String> names,
}) {
  final project = (workspace['projects'] as List).cast<_GroupRow>().singleWhere(
    (p) => p['cloudId'] == projectId,
  );
  final old = List<String>.from(project['cloudGroupIds'] as List);
  if (ids.isEmpty ||
      ids.length != names.length ||
      ids.toSet().length != ids.length ||
      ids.any((id) => !old.contains(id)) ||
      names.any((v) => v.trim().isEmpty)) {
    throw const FormatException('请核对分组身份和名称');
  }
  final next = <_GroupRow, int>{};
  for (final row in (workspace['data'] as List).cast<_GroupRow>()) {
    if (row['p'] != project['idx'] || !_grouped(row)) continue;
    final prior = row['group'] ?? 0;
    if (prior is! int || prior < 0 || prior >= old.length)
      throw const FormatException('任务原分组无法核对');
    final index = ids.indexOf(old[prior]);
    if (index < 0) throw const FormatException('请先将该组的任务移到其他分组并完成同步');
    next[row] = index;
  }
  final planned = {
    ...project,
    'groups': List<String>.of(names),
    'cloudGroupIds': List<String>.of(ids),
  };
  packScheduleProject(planned);
  project.addAll(planned);
  next.forEach((item, index) => item['group'] = index);
}

/// Keep a conflicted device copy beside the server version. If an upgraded
/// group is gone, leave the draft unassigned until the user chooses a group.
_GroupRow _heldItem(
  _GroupRow previous,
  WorkspaceConflictDraft conflict,
  List<_GroupRow> projects,
) {
  final row = _GroupRow.from(previous);
  final payload = conflict.localPayload;
  if (payload == null || !_grouped(row)) return row;
  final projectId = payload['project_id'];
  if (projectId == null) return row;
  final current = projects.where((p) => p['cloudId'] == projectId).singleOrNull;
  if (current == null) return {...row, 'p': 0, 'group': 0};
  final ids = current['cloudGroupIds'] as List?;
  if (ids == null) return row;
  // Only a verified mapping may carry group_id. A retained legacy
  // position is not evidence that a current group is the original one.
  final index = ids.indexOf(payload['group_id']);
  return index < 0
      ? {...row, 'p': 0, 'group': 0}
      : {...row, 'p': current['idx'], 'group': index};
}
