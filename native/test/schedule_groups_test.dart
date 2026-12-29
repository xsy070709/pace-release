import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/note_incremental_sync.dart'
    show newSyncUuidV4, IncrementalSyncException, SyncPushResponse;
import 'package:pace/schedule_cutover_sync.dart';
import 'package:pace/workspace_incremental_sync.dart';

typedef Row = Map<String, dynamic>;
const project = '89353728-3b50-48a2-8509-bee03103fefd';
const task = '36ef6357-2f84-4735-89d4-ad320d95c111';
const pKind = SyncRecordKind.scheduleProject;
const tKind = SyncRecordKind.scheduleItem;
final first = scheduleUuidV5(project, 'group:0');
final last = scheduleUuidV5(project, 'group:1');
final names = ['同名', '同名'];
Row oldProject() => {
  'fields': {
    'name': '测试项目',
    'groups': [...names],
  },
};
Row upgraded(List<String> ids) => {
  'group_schema': 2,
  'fields': {'name': '测试项目'},
  'groups': [
    for (final id in ids) {'id': id, 'name': '同名'},
  ],
};
Row entry({String? group, int? legacy = 1}) => {
  'project_id': project,
  'fields': {
    'd': null,
    'task': true,
    't': '核对任务',
    's': 540,
    'e': 600,
    if (group == null && legacy != null) 'group': legacy,
  },
  if (group != null) 'group_id': group,
};
void seed(
  WorkspaceIncrementalSyncEngine engine,
  String kind,
  String id,
  Row data, {
  int version = 1,
}) {
  engine.records['$kind:$id'] = SyncedWorkspaceRecord(
    kind: kind,
    id: id,
    seq: version,
    version: version,
    deleted: false,
    payload: data,
  );
}

class _RejectedGroups implements WorkspaceSyncTransport {
  _RejectedGroups(this.code);
  final String code;
  @override
  Future<WorkspaceSyncPage> pullPage({String? cursor, int limit = 50}) async =>
      WorkspaceSyncPage(
        epoch: 'test',
        receiptFloor: 0,
        changes: const [],
        cursor: 'end',
        hasMore: false,
      );
  @override
  Future<SyncPushResponse> pushBatch({
    required String epoch,
    required int receiptFloor,
    required List<Row> mutations,
    String? scheduleNamespace,
  }) async => throw IncrementalSyncException(413, code, '模拟拒绝');
}

void main() {
  late Directory temp;
  late WorkspaceIncrementalSyncEngine engine;
  WorkspaceIncrementalSyncEngine open() => WorkspaceIncrementalSyncEngine(
    scope: 'acct_synthetic',
    storeFile: File(temp.path + '/state.json'),
    transport: HttpWorkspaceSyncTransport(
      origin: Uri.parse('https://127.0.0.1'),
      token: 'unused',
    ),
  );
  setUp(() {
    temp = Directory.systemTemp.createTempSync('pace-stable-groups-');
    engine =
        open()
          ..epoch = 'test'
          ..scheduleMode = const ScheduleCutoverMode(
            namespace: project,
            revision: 1,
            stamp: 'a',
            legacySeq: 9,
          );
  });
  tearDown(() => temp.deleteSync(recursive: true));
  for (final code in ['group_history_quota_exceeded', 'response_too_large']) {
    test('服务端拒绝分组与回执未核实分开处理 $code', () async {
      engine =
          WorkspaceIncrementalSyncEngine(
              scope: 'acct_synthetic',
              storeFile: engine.storeFile,
              transport: _RejectedGroups(code),
            )
            ..epoch = 'test'
            ..scheduleMode = engine.scheduleMode;
      seed(engine, pKind, project, upgraded([first]));
      await engine.enqueueUpdate(
        pKind,
        project,
        upgraded([first, newSyncUuidV4()]),
      );
      final id = engine.outbox.single.opId;
      await expectLater(
        engine.sync(),
        throwsA(isA<IncrementalSyncException>()),
      );
      await engine.releaseRejectedSchedule();
      engine = open();
      if (code == 'group_history_quota_exceeded') {
        expect(engine.outbox, isEmpty);
        expect(
          engine.conflicts.values.single.localPayload!['groups'],
          hasLength(2),
        );
        await engine.resolveDraft(
          engine.conflicts.values.single,
          keepLocal: false,
        );
        expect(engine.conflicts, isEmpty);
        expect(engine.record(pKind, project)!.payload!['groups'], hasLength(1));
      } else {
        expect(engine.outbox.single.opId, id);
        expect(engine.conflicts, isEmpty);
      }
    });
  }
  test('仅序号变化时投影到新的下标，任务稳定 ID 不变且不重复上传', () async {
    seed(engine, pKind, project, upgraded([first, last]));
    seed(engine, tKind, task, entry(group: last));
    final source = materializeLegacyScheduleWorkspace(engine);
    final base = scheduleBaseline(engine, source);
    final p = source['projects'].single as Row;
    p['description'] = '仅本机';
    editStableGroups(
      workspace: source,
      projectId: project,
      ids: [last, first],
      names: ['同名', '同名'],
    );
    expect(source['data'].single['group'], 0);
    await pushLocalScheduleDiff(
      engine: engine,
      localWorkspace: source,
      baseline: base,
    );
    final change = engine.outbox.single;
    expect(change.kind, pKind);
    expect(change.payload, upgraded([last, first]));
    expect(jsonEncode(change.payload), isNot(contains('仅本机')));
    expect(open().outbox.single.payload, change.payload);
    seed(engine, pKind, project, change.payload!, version: 2);
    applyRemoteScheduleToWorkspace(engine: engine, targetWorkspace: source);
    expect(source['projects'].single['description'], '仅本机');
    expect(source['data'].single['group'], 0);
  });
  test('引用未先迁出时拒删，失败不留下半个改动，新增组只分配一次 UUIDv4', () async {
    seed(engine, pKind, project, upgraded([first, last]));
    seed(engine, tKind, task, entry(group: last));
    final w = materializeLegacyScheduleWorkspace(engine);
    final before = jsonEncode(w);
    expect(
      () => editStableGroups(
        workspace: w,
        projectId: project,
        ids: [first],
        names: ['同名'],
      ),
      throwsFormatException,
    );
    expect(jsonEncode(w), before);
    w['projects'].single['groups'].add('新组');
    expect(prepareScheduleIdentities(w), isTrue);
    final ids = w['projects'].single['cloudGroupIds'] as List;
    expect(ids.last[14], '4');
    expect(prepareScheduleIdentities(w), isFalse);
    expect(w['projects'].single['cloudGroupIds'], ids);
    expect(
      () => packScheduleProject({
        ...w['projects'].single as Row,
        'cloudGroupIds': [first, last, first],
      }),
      throwsFormatException,
    );
  });
  test('离线新增任务仅按已核对的旧项目、旧下标回接，重名重排不误绑', () async {
    seed(engine, pKind, project, oldProject());
    final w = materializeLegacyScheduleWorkspace(engine);
    final base = scheduleBaseline(engine, w);
    final fields = entry()['fields'] as Row;
    w['data'].add({
      ...fields,
      'id': 50,
      'cloudId': task,
      'p': w['projects'].single['idx'],
    });
    seed(engine, pKind, project, upgraded([last, first]), version: 2);
    await pushLocalScheduleDiff(
      engine: engine,
      localWorkspace: w,
      baseline: base,
    );
    expect(engine.outbox.single.payload, entry(group: last));
    expect(engine.conflicts, isEmpty);
  });
  test('稳定组被另一端删除后，离线新增的任务保留为冲突草稿，不重试已退役标识', () async {
    seed(engine, pKind, project, upgraded([first, last]));
    final w = materializeLegacyScheduleWorkspace(engine);
    final base = scheduleBaseline(engine, w);
    w['data'].add({
      ...entry()['fields'] as Row,
      'id': 50,
      'cloudId': task,
      'p': w['projects'].single['idx'],
    });
    seed(
      engine,
      pKind,
      project,
      upgraded([first, newSyncUuidV4()]),
      version: 3,
    );
    await pushLocalScheduleDiff(
      engine: engine,
      localWorkspace: w,
      baseline: base,
    );
    expect(engine.outbox, isEmpty);
    expect(engine.conflicts.values.single.localPayload!['group_id'], last);
    applyRemoteScheduleToWorkspace(engine: engine, targetWorkspace: w);
    expect(w['data'].single['p'], 0);
    await engine.resolveDraft(
      engine.conflicts.values.single,
      keepLocal: true,
      selectedGroupId: first,
    );
    expect(engine.outbox.single.payload, entry(group: first));
  });
  test('并发分组编辑不会在用户保留本地其他项目字段时复活已退役标识', () async {
    seed(engine, pKind, project, upgraded([first, last]));
    final w = materializeLegacyScheduleWorkspace(engine);
    final base = scheduleBaseline(engine, w);
    w['projects'].single['name'] = '本机编辑';
    seed(engine, pKind, project, upgraded([first]), version: 2);
    await pushLocalScheduleDiff(
      engine: engine,
      localWorkspace: w,
      baseline: base,
    );
    expect(engine.outbox, isEmpty);
    await engine.resolveDraft(engine.conflicts.values.single, keepLocal: true);
    expect(engine.outbox.single.payload!['fields']['name'], '本机编辑');
    expect(
      engine.outbox.single.payload!['groups'],
      upgraded([first])['groups'],
    );
  });
  test('原分组被删时不按同名或下标猜测，重启后要求用户选择，保留草稿', () async {
    seed(engine, pKind, project, oldProject());
    final w = materializeLegacyScheduleWorkspace(engine);
    final base = scheduleBaseline(engine, w);
    w['data'].add({
      ...entry()['fields'] as Row,
      'id': 50,
      'cloudId': task,
      'p': w['projects'].single['idx'],
    });
    seed(
      engine,
      pKind,
      project,
      upgraded([first, newSyncUuidV4()]),
      version: 3,
    );
    await pushLocalScheduleDiff(
      engine: engine,
      localWorkspace: w,
      baseline: base,
    );
    expect(engine.outbox, isEmpty);
    engine = open();
    final draft = engine.conflicts.values.single;
    applyRemoteScheduleToWorkspace(engine: engine, targetWorkspace: w);
    expect(w['data'].single['p'], 0);
    await expectLater(
      engine.resolveDraft(draft, keepLocal: true),
      throwsStateError,
    );
    await expectLater(
      engine.resolveDraft(draft, keepLocal: true, selectedGroupId: last),
      throwsStateError,
    );
    expect(engine.conflicts, isNotEmpty);
    await engine.resolveDraft(draft, keepLocal: true, selectedGroupId: first);
    expect(engine.outbox.single.payload, entry(group: first));
    expect(engine.conflicts, isEmpty);
  });
  test('旧端同时编辑项目且云端已经升级，任务按云端稳定 ID 展示，旧稿独立保留', () async {
    seed(engine, pKind, project, oldProject());
    seed(engine, tKind, task, entry());
    final w = materializeLegacyScheduleWorkspace(engine);
    final base = scheduleBaseline(engine, w);
    w['projects'].single['name'] = '本地编辑';
    seed(engine, pKind, project, upgraded([last, first]), version: 2);
    seed(engine, tKind, task, entry(group: last), version: 2);
    await pushLocalScheduleDiff(
      engine: engine,
      localWorkspace: w,
      baseline: base,
    );
    final draft = engine.conflicts.values.single;
    applyRemoteScheduleToWorkspace(engine: engine, targetWorkspace: w);
    expect(w['data'].single['group'], 0);
    expect(w['projects'].single['cloudGroupIds'], [last, first]);
    expect(draft.localPayload!['fields']['name'], '本地编辑');
    await engine.resolveDraft(draft, keepLocal: true);
    expect(engine.outbox.single.payload!['fields'], {'name': '本地编辑'});
    expect(
      engine.outbox.single.payload!['groups'],
      upgraded([last, first])['groups'],
    );
  });
  test('无可靠的旧项目基线，未知归属先交由用户处理，不能预选同下标', () async {
    seed(engine, pKind, project, oldProject());
    final w = materializeLegacyScheduleWorkspace(engine);
    w['data'].add({
      ...entry()['fields'] as Row,
      'id': 50,
      'cloudId': task,
      'p': w['projects'].single['idx'],
    });
    seed(engine, pKind, project, upgraded([first, last]), version: 2);
    await pushLocalScheduleDiff(engine: engine, localWorkspace: w);
    expect(engine.outbox, isEmpty);
    expect(engine.conflicts.containsKey('$tKind:$task'), isTrue);
    applyRemoteScheduleToWorkspace(engine: engine, targetWorkspace: w);
    expect(w['data'].single['p'], 0);
  });
  test('稳定分组引用缺失、与旧下标混用、提供不一致的标识时拒绝覆盖', () {
    seed(engine, pKind, project, upgraded([first, last]));
    for (final invalid in [
      entry(),
      entry(group: newSyncUuidV4()),
      {...entry(), 'group_id': last},
    ]) {
      seed(engine, tKind, task, invalid);
      expect(
        () => materializeLegacyScheduleWorkspace(engine),
        throwsFormatException,
      );
    }
    seed(engine, pKind, project, upgraded([first, first]));
    expect(
      () => materializeLegacyScheduleWorkspace(engine),
      throwsFormatException,
    );
  });
  test('跨项目改绑到稳定分组并删除原项目，原有引用需在同一批次切换', () async {
    final target = newSyncUuidV4();
    final group = newSyncUuidV4();
    seed(engine, pKind, project, upgraded([first, last]));
    seed(engine, pKind, target, upgraded([group]));
    seed(engine, tKind, task, entry(group: last));
    await enqueueAtomicProjectDeleteWithRebind(
      engine: engine,
      projectId: project,
      targetProjectId: target,
    );
    expect(engine.outbox.first.payload, {
      ...entry(group: group),
      'project_id': target,
    });
    expect(engine.outbox.last.id, project);
    expect(engine.outbox.last.payload, isNull);
    expect(open().outbox, hasLength(2));
  });
}
