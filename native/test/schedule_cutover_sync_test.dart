import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart' show CloudException, parseCloudHttpError;
import 'package:pace/note_incremental_sync.dart';
import 'package:pace/schedule_cutover_sync.dart';
import 'package:pace/workspace_incremental_sync.dart';

const _server69 = r'''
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
  test('UUIDv5 确定性映射、严格载荷校验与 legacy_position 还原保持原序与无时钟全天边界', () {
    const ns = '6ba7b810-9dad-11d1-80b4-00c04f430c30';
    final id1 = scheduleUuidV5(ns, 'schedule_project:1');
    final id2 = scheduleUuidV5(ns, 'schedule_project:1');
    final id3 = scheduleUuidV5(ns, 'schedule_project:2');
    expect(id1, id2);
    expect(id1, isNot(id3));
    expect(id1[14], '5');
    expect(RegExp(r'^[89ab]$').hasMatch(id1[19]), isTrue);

    // 严格校验：schedule_item 禁止 fields 内含 id/p/series
    expect(
      () =>
          ScheduleItemPayload(fields: {'id': 1, 't': '坏数据', 's': 60, 'e': 120}),
      throwsFormatException,
    );
    expect(
      () => ScheduleItemPayload(fields: {'t': '缺时钟'}),
      throwsFormatException,
    );
    // 无时钟全天日程合法，endDay <= d 非法
    final allDay = ScheduleItemPayload(
      fields: {'t': '全天会议', 'd': 20800, 'all_day': true, 'endDay': 20802},
    );
    expect(allDay.toJson()['fields']['endDay'], 20802);
    expect(
      () => ScheduleItemPayload(
        fields: {'t': '倒挂全天', 'd': 20800, 'all_day': true, 'endDay': 20800},
      ),
      throwsFormatException,
    );
    // schedule_project 禁止 idx，schedule_countdown 禁止 id
    expect(
      () => ScheduleProjectPayload(fields: {'idx': 1, 'name': '坏项目'}),
      throwsFormatException,
    );
    expect(
      () => ScheduleCountdownPayload(
        fields: {'id': 1, 'day': 20810, 'title': '坏倒数'},
      ),
      throwsFormatException,
    );
  });

  test(
    '直连真实 #69 HTTPS 服务端：旧快照原子迁移、幂等重试、旧入口 409 workspace_migrated、双端增量同步、分组保护与原子改绑删项目、跨账号隔离',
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
        markTestSkipped('需要真实 #69 HTTPS 服务端环境变量');
        return;
      }

      final dir = Directory.systemTemp.createTempSync('pace-cutover69-');
      final origin = Uri.parse(originRaw);
      final python = Platform.environment['PACE_PYTHON'] ?? 'python';
      final server = await Process.start(python, [
        '-u',
        '-c',
        _server69,
        '${dir.path}/cloud69.sqlite3',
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

        final transportA = await HttpWorkspaceSyncTransport.signIn(
          origin: origin,
          username: 'alice',
          password: users['alice'] as String,
          pinnedCertificateBase64: certB64,
        );
        final transportB = await HttpWorkspaceSyncTransport.signIn(
          origin: origin,
          username: 'alice',
          password: users['alice'] as String,
          pinnedCertificateBase64: certB64,
        );
        final transportBob = await HttpWorkspaceSyncTransport.signIn(
          origin: origin,
          username: 'bob',
          password: users['bob'] as String,
          pinnedCertificateBase64: certB64,
        );

        final cutoverA = ScheduleCutoverClient(
          origin: origin,
          token: transportA.token,
          pinnedCertificateBase64: certB64,
        );
        final cutoverBob = ScheduleCutoverClient(
          origin: origin,
          token: transportBob.token,
          pinnedCertificateBase64: certB64,
        );

        // 1. 先向旧 /v1/workspace 写入一份包含定时日程、无时钟全天日程、项目+分组、关联任务、重复系列与倒数日的快照
        final initialSnap = await cutoverA.fetchLegacyWorkspace();
        expect(initialSnap.revision, 0);
        final legacyWorkspace = <String, dynamic>{
          'seq': 12,
          'data': <Map<String, dynamic>>[
            {
              'id': 1,
              't': '定时评审',
              'd': 20812,
              's': 540,
              'e': 600,
              'p': 2,
              'series': 10,
              'device_uid': '0123456789abcdef0123456789abcdef',
            },
            {
              'id': 3,
              't': '无时钟全天里程碑',
              'd': 20813,
              'all_day': true,
              'endDay': 20815,
              'p': 0,
            },
            {
              'id': 4,
              't': '分组关联待办',
              'd': null,
              's': 600,
              'e': 660,
              'task': true,
              'p': 2,
              'group': 1,
            },
          ],
          'projects': <Map<String, dynamic>>[
            {
              'idx': 2,
              'name': '期末交付',
              'c': '#4f6d7a',
              'start': 20800,
              'end': 20830,
              'groups': ['待整理', '进行中'],
              'visible': true,
              'fold': false,
            },
          ],
          'countdowns': <Map<String, dynamic>>[
            {'id': 5, 'day': 20820, 'title': '答辩截止'},
            {'day': 20825, 'title': '早期无ID倒数日'},
          ],
        };
        final uploaded = await cutoverA.putLegacyWorkspace(
          revision: initialSnap.revision,
          stamp: initialSnap.stamp,
          workspace: legacyWorkspace,
        );
        expect(uploaded.revision, 1);

        final engineA = WorkspaceIncrementalSyncEngine(
          scope: 'acct_alice_a',
          storeFile: File('${dir.path}/alice_a.json'),
          transport: transportA,
        );
        final engineB = WorkspaceIncrementalSyncEngine(
          scope: 'acct_alice_b',
          storeFile: File('${dir.path}/alice_b.json'),
          transport: transportB,
        );
        final engineBob = WorkspaceIncrementalSyncEngine(
          scope: 'acct_bob',
          storeFile: File('${dir.path}/bob.json'),
          transport: transportBob,
        );

        // 2. A 显式触发迁移并幂等重试
        final mode1 = await cutoverA.cutoverAndPull(engineA);
        final mode2 = await cutoverA.migrate(
          epoch: engineA.epoch!,
          revision: uploaded.revision,
          stamp: uploaded.stamp,
        );
        expect(mode2.namespace, mode1.namespace);
        expect(mode2.revision, uploaded.revision);
        expect(mode2.legacySeq, 12);

        // 验证确定性 UUIDv5 映射与服务端一致
        final expectedProjId = scheduleUuidV5(
          mode1.namespace,
          'schedule_project:2',
        );
        final expectedItem1Id = scheduleUuidV5(
          mode1.namespace,
          'schedule_item:1',
        );
        final expectedItem3Id = scheduleUuidV5(
          mode1.namespace,
          'schedule_item:3',
        );
        final expectedItem4Id = scheduleUuidV5(
          mode1.namespace,
          'schedule_item:4',
        );
        final expectedCdPosId = scheduleUuidV5(
          mode1.namespace,
          'schedule_countdown:position:1',
        );
        final expectedSeriesId = scheduleUuidV5(
          mode1.namespace,
          'schedule_series:10',
        );
        expect(
          engineA.record(SyncRecordKind.scheduleProject, expectedProjId),
          isNotNull,
        );
        expect(
          engineA
              .record(SyncRecordKind.scheduleItem, expectedItem1Id)!
              .payload!['series_id'],
          expectedSeriesId,
        );
        expect(
          engineA.record(SyncRecordKind.scheduleCountdown, expectedCdPosId),
          isNotNull,
        );

        // 3. 迁移后旧 /v1/workspace GET 与 PUT 均返回 409 workspace_migrated，且旧客户端 parseCloudHttpError 识别为 workspace_migrated
        await expectLater(
          () => cutoverA.fetchLegacyWorkspace(),
          throwsA(
            isA<IncrementalSyncException>()
                .having((e) => e.statusCode, 'statusCode', 409)
                .having((e) => e.code, 'code', 'workspace_migrated'),
          ),
        );
        final parsedErr = parseCloudHttpError(
          409,
          utf8.encode(jsonEncode({'error': 'workspace_migrated'})),
        );
        expect(parsedErr, isA<CloudException>());
        expect(parsedErr.reason, 'workspace_migrated');

        // 4. B 端直接拉取 /v1/sync，自动获取 schedule 模式并按 legacy_position 还原完整本地工作区
        await engineB.sync();
        expect(engineB.scheduleMode?.namespace, mode1.namespace);
        final restoredB = materializeLegacyScheduleWorkspace(engineB);
        final bData = (restoredB['data'] as List).cast<Map<String, dynamic>>();
        expect(bData.map((e) => e['t']).toList(), [
          '定时评审',
          '无时钟全天里程碑',
          '分组关联待办',
        ]);
        expect(bData[0]['device_uid'], '0123456789abcdef0123456789abcdef');
        expect(bData[1]['all_day'], isTrue);
        expect(bData[1]['endDay'], 20815);
        expect(bData[1].containsKey('s'), isFalse);
        final bCds =
            (restoredB['countdowns'] as List).cast<Map<String, dynamic>>();
        expect(bCds.map((e) => e['title']).toList(), ['答辩截止', '早期无ID倒数日']);

        // On the device that produced the legacy snapshot, migration must
        // preserve local row numbers, project-only fields and series identity.
        final local =
            jsonDecode(jsonEncode(legacyWorkspace)) as Map<String, dynamic>;
        local['projects'][0]['desc'] = '只存在本机的描述';
        local['projects'][0]['description'] = '项目页面中实际使用的描述';
        local['countdowns'][1]['id'] = 19;
        local['seq'] = 19;
        applyRemoteScheduleToWorkspace(engine: engineA, targetWorkspace: local);
        expect(local['projects'][0]['desc'], '只存在本机的描述');
        expect(local['projects'][0]['description'], '项目页面中实际使用的描述');
        expect(jsonEncode(restoredB).contains('项目页面中实际使用的描述'), isFalse);
        expect(local['projects'][0]['idx'], 2);
        expect(local['data'][0]['id'], 1);
        expect(local['data'][0]['series'], 10);
        expect(local['data'][0]['p'], 2);
        expect(local['data'][0]['cloudSeriesId'], expectedSeriesId);
        expect(local['countdowns'][1]['id'], 19);
        final stable = jsonEncode(local);
        applyRemoteScheduleToWorkspace(engine: engineA, targetWorkspace: local);
        expect(jsonEncode(local), stable);
        final published = scheduleBaseline(engineA, local);
        expect(published, hasLength(6));

        // 5. A 端追加新分组与新建 UUIDv4 日程成功；缩短/改名已占用分组触发 409 schedule_groups_append_only
        await engineA.enqueueUpdate(
          SyncRecordKind.scheduleProject,
          expectedProjId,
          ScheduleProjectPayload(
            fields: {
              'name': '期末交付',
              'c': '#4f6d7a',
              'start': 20800,
              'end': 20830,
              'groups': ['待整理', '进行中', '已完成'],
              'visible': true,
              'fold': false,
            },
          ).toJson(),
        );
        final newItemId = await engineA.enqueueCreate(
          SyncRecordKind.scheduleItem,
          ScheduleItemPayload(
            fields: {'t': '新建增量日程', 'd': 20816, 's': 720, 'e': 780},
            projectId: expectedProjId,
          ).toJson(),
        );
        await engineA.sync();
        await engineB.sync();
        expect(
          engineB.record(SyncRecordKind.scheduleItem, newItemId),
          isNotNull,
        );

        // A record pulled to the engine but not yet rendered must not
        // become a deletion just because it is absent from the previous view.
        await pushLocalScheduleDiff(
          engine: engineA,
          localWorkspace: local,
          baseline: published,
        );
        expect(engineA.outbox, isEmpty);
        expect(
          engineA.record(SyncRecordKind.scheduleItem, newItemId)?.deleted,
          isFalse,
        );

        // 尝试改名已有分组（仍有 group=1 待办引用） -> 服务端拒绝 409 schedule_groups_append_only
        await engineA.enqueueUpdate(
          SyncRecordKind.scheduleProject,
          expectedProjId,
          ScheduleProjectPayload(
            fields: {
              'name': '期末交付',
              'c': '#4f6d7a',
              'start': 20800,
              'end': 20830,
              'groups': ['改名失败', '进行中'],
              'visible': true,
              'fold': false,
            },
          ).toJson(),
        );
        await expectLater(
          () => engineA.sync(),
          throwsA(
            isA<IncrementalSyncException>()
                .having((e) => e.statusCode, 'statusCode', 409)
                .having((e) => e.code, 'code', 'schedule_groups_append_only'),
          ),
        );
        // 清除被拒的非法本地待发变更后，演示“原子解绑+删除项目”在单批次内成功
        await engineA.releaseRejectedSchedule();

        // 单独删项目 -> 409 schedule_project_missing
        await engineA.enqueueDelete(
          SyncRecordKind.scheduleProject,
          expectedProjId,
        );
        await expectLater(
          () => engineA.sync(),
          throwsA(
            isA<IncrementalSyncException>()
                .having((e) => e.statusCode, 'statusCode', 409)
                .having((e) => e.code, 'code', 'schedule_project_missing'),
          ),
        );
        await engineA.releaseRejectedSchedule();

        // 同批解绑所有引用事项 + 删除项目 -> 成功 200 并同步到 B
        await enqueueAtomicProjectDeleteWithRebind(
          engine: engineA,
          projectId: expectedProjId,
        );
        await engineA.sync();
        await engineB.sync();
        expect(
          engineB
              .record(SyncRecordKind.scheduleProject, expectedProjId)!
              .deleted,
          isTrue,
        );
        expect(
          engineB
              .record(SyncRecordKind.scheduleItem, expectedItem4Id)!
              .payload!['project_id'],
          isNull,
        );
        expect(
          engineB.record(SyncRecordKind.scheduleItem, expectedItem3Id),
          isNotNull,
        );

        await _verifyGroupUpgrade(
          engineA,
          engineB,
          cutoverA,
          serverSupportsGroups:
              File('$serverRoot/pace/cloud_project_groups.py').existsSync(),
        );

        // 6. 跨账号隔离：Bob 账号未迁移，旧 /v1/workspace 仍可用且看不到 Alice 任何记录
        final bobSnap = await cutoverBob.fetchLegacyWorkspace();
        expect(bobSnap.revision, 0);
        await engineBob.sync();
        expect(engineBob.scheduleMode, isNull);
        expect(engineBob.recordsOf(SyncRecordKind.scheduleItem), isEmpty);
        expect(engineBob.recordsOf(SyncRecordKind.scheduleProject), isEmpty);
      } finally {
        server.kill();
        await server.exitCode;
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      }
    },
  );
}

// Exercise both sides of the deployment boundary with the same Flutter client.
Future<void> _verifyGroupUpgrade(
  WorkspaceIncrementalSyncEngine a,
  WorkspaceIncrementalSyncEngine b,
  ScheduleCutoverClient client, {
  required bool serverSupportsGroups,
}) async {
  const projects = SyncRecordKind.scheduleProject;
  const items = SyncRecordKind.scheduleItem;
  final pid = await a.enqueueCreate(projects, {
    'fields': {
      'name': '重名分组',
      'groups': ['同名', '同名'],
    },
  });
  await a.sync();
  Future<int> upgrade({String? epoch, int version = 1}) => client.upgradeGroups(
    projectId: pid,
    version: version,
    epoch: epoch ?? a.epoch!,
    namespace: a.scheduleMode!.namespace,
  );
  if (!serverSupportsGroups) {
    await expectLater(
      upgrade(),
      throwsA(
        isA<IncrementalSyncException>().having(
          (e) => e.statusCode,
          '旧版本接口',
          anyOf(404, 405),
        ),
      ),
    );
    await a.refresh();
    expect(a.record(projects, pid)!.version, 1);
    expect(a.record(projects, pid)!.payload!['fields']['groups'], ['同名', '同名']);
    return;
  }
  // More records than the default page size. All of them refer to the
  // second group, including one unscheduled item without the task flag.
  final tasks = <String>[];
  for (var i = 0; i < 52; i++) {
    tasks.add(
      await a.enqueueCreate(items, {
        'project_id': pid,
        'fields': {
          't': '合成任务$i',
          's': 600,
          'e': 660,
          'd': null,
          'task': i != 0,
          'group': 1,
        },
      }),
    );
  }
  await a.sync();
  await b.refresh();
  final offline = materializeLegacyScheduleWorkspace(b);
  // A no-op edit must never manufacture a new ID for an existing series.
  expect(prepareScheduleIdentities(offline), isFalse);
  final base = scheduleBaseline(b, offline);
  final localProject = (offline['projects'] as List).singleWhere(
    (p) => p['cloudId'] == pid,
  );
  final localId = newSyncUuidV4();
  (offline['data'] as List).add({
    'id': offline['seq'] + 1,
    'cloudId': localId,
    'p': localProject['idx'],
    't': '离线新增',
    'd': null,
    's': 600,
    'e': 660,
    'group': 1,
    'task': true,
  });
  await pushLocalScheduleDiff(
    engine: b,
    localWorkspace: offline,
    baseline: base,
  );
  expect(b.outbox.single.payload!['fields']['group'], 1);

  await expectLater(
    upgrade(version: 99),
    throwsA(
      isA<IncrementalSyncException>().having(
        (e) => e.code,
        '过期版本',
        'group_upgrade_conflict',
      ),
    ),
  );
  await expectLater(
    upgrade(epoch: newSyncUuidV4()),
    throwsA(
      isA<IncrementalSyncException>().having(
        (e) => e.code,
        '恢复换代',
        'reset_required',
      ),
    ),
  );
  expect(await upgrade(), 2);
  expect(await upgrade(), 2);
  await a.refresh();
  final stable = scheduleUuidV5(pid, 'group:1');
  for (final id in tasks) {
    final record = a.record(items, id)!;
    expect(record.version, 2);
    expect(record.payload!['group_id'], stable);
    expect(record.payload!['fields'].containsKey('group'), isFalse);
  }
  final project = a.record(projects, pid)!.payload!;
  final groups = project['groups'] as List;
  await a.enqueueUpdate(projects, pid, {
    ...project,
    'groups': groups.reversed.toList(),
  });
  await a.sync();
  expect(await upgrade(), 2); // replay original receipt after a later edit
  await expectLater(
    b.sync(),
    throwsA(
      isA<IncrementalSyncException>().having(
        (e) => e.code,
        '拒绝迟到的旧下标',
        'group_schema_conflict',
      ),
    ),
  );
  await b.releaseRejectedSchedule();
  await pushLocalScheduleDiff(
    engine: b,
    localWorkspace: offline,
    baseline: base,
  );
  expect(b.outbox.single.payload!['group_id'], stable);
  await b.sync();
  await a.refresh();
  expect(a.record(items, localId)!.payload!['group_id'], stable);
  applyRemoteScheduleToWorkspace(engine: b, targetWorkspace: offline);
  final current = (offline['data'] as List).where(
    (item) => item['p'] == localProject['idx'],
  );
  expect(current, hasLength(53));
  expect(current.every((e) => e['group'] == 0), isTrue);
  expect(b.conflicts, isEmpty);
}
