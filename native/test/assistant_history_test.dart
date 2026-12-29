import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';
import 'package:pace/note_incremental_sync.dart';
import 'package:pace/workspace_incremental_sync.dart';

const _scope = 'acct_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
const _memory = '11111111-1111-4111-8111-111111111111';
const _turn = '22222222-2222-4222-8222-222222222222';
const _thread = '33333333-3333-4333-8333-333333333333';

class _Client implements AssistantHistoryClient {
  String scope = _scope;
  final rows = <String, dynamic>{}, base = <String, dynamic>{};
  final pending = <String>[];
  final requests = <Obj>[];
  void Function()? duringRead;
  bool stale = false;
  @override
  bool canSyncHistory(String s) => s == scope;
  @override
  Future<void> switchScope(String s, int epoch) async {
    scope = s;
  }

  @override
  Future<Obj> request(String op, Obj body) async {
    expect(op, 'assistant_history_sync');
    requests.add(body);
    if (body.isEmpty) {
      duringRead?.call();
      return {
        'rows': rows,
        'base': base,
        'pending': pending,
        'reserved': [],
        'stamp': 'current',
      };
    }
    if (stale) return {'applied': false};
    expect(body['stamp'], 'current');
    for (final row in body['changes']) {
      final id = row['id'];
      if (row['base'] == null) {
        rows.remove(id);
        base.remove(id);
        if (id == _memory && rows.containsKey(_turn)) {
          rows[_turn]['user'] = '[已移除]';
        }
      } else {
        base[id] = row['base'];
        if (row['row'] != null) rows[id] = row['row'];
      }
    }
    return {'applied': true};
  }
}

class _Cloud implements WorkspaceSyncTransport {
  final sent = <Obj>[];
  bool enabled = true;
  bool fail = false;
  List<SyncedWorkspaceRecord> incoming = [];
  final attempted = <Obj>[];
  @override
  Future<WorkspaceSyncPage> pullPage({String? cursor, int limit = 50}) async =>
      WorkspaceSyncPage(
        epoch: _thread,
        receiptFloor: 0,
        changes: incoming,
        cursor: null,
        hasMore: false,
        assistantHistory: enabled,
      );

  @override
  Future<SyncPushResponse> pushBatch({
    required String epoch,
    required int receiptFloor,
    required List<Obj> mutations,
    String? scheduleNamespace,
  }) async {
    attempted.addAll(mutations);
    if (fail) throw const SocketException('disconnected');
    sent.addAll(mutations);
    return SyncPushResponse(
      epoch: epoch,
      receiptFloor: 0,
      results: [
        for (final m in mutations)
          SyncMutationResult(
            opId: m['op_id'],
            status: 'applied',
            recordMeta: {
              'id': m['id'],
              'kind': m['kind'],
              'seq': sent.length,
              'version': m['base_version'] + 1,
              'deleted': m['payload'] == null,
            },
          ),
      ],
    );
  }
}

void main() {
  late _Client local;
  late _Cloud cloud;
  late WorkspaceIncrementalSyncEngine engine;
  setUp(() async {
    local = _Client();
    cloud = _Cloud();
    final dir = Directory.systemTemp.createTempSync('pace-display-');
    addTearDown(() => dir.deleteSync(recursive: true));
    engine = WorkspaceIncrementalSyncEngine(
      scope: _scope,
      storeFile: File('${dir.path}/sync.json'),
      transport: cloud,
    );
    await engine.refresh();
  });
  void put(String kind, String id, Obj? payload, {int version = 1}) {
    engine.records[WorkspaceIncrementalSyncEngine.keyOf(
      kind,
      id,
    )] = SyncedWorkspaceRecord(
      id: id,
      kind: kind,
      version: version,
      seq: version,
      deleted: payload == null,
      payload: payload,
    );
  }

  Obj turn([String user = '提问']) => {
    'thread_name': '默认',
    'user': user,
    'assistant': '行，给你记上了。',
  };
  Obj wire() => {'thread_id': _thread, 'position': 1, ...turn()};
  void restart() {
    engine = WorkspaceIncrementalSyncEngine(
      scope: _scope,
      storeFile: engine.storeFile,
      transport: cloud,
    );
  }

  Future<({bool changed, bool warning})> sync() =>
      syncAssistantHistory(engine, local, () {
        if (local.scope != _scope) throw StateError('scope invalidated');
      });

  test('旧端、不同工作区、导出期间切换账号均不发送内容', () async {
    local.rows[_turn] = {'kind': 'assistant_turn', ...turn()};
    cloud.enabled = false;
    await engine.refresh();
    await sync();
    expect(local.requests, isEmpty);
    cloud.enabled = true;
    await engine.refresh();
    local.scope = 'other';
    await sync();
    expect(local.requests, isEmpty);
    local.scope = _scope;
    local.duringRead = () {
      local.scope = 'other';
    };
    await expectLater(sync(), throwsStateError);
    expect(local.requests, hasLength(1));
    expect(cloud.sent, isEmpty);
    expect(engine.outbox, isEmpty);
  });

  test('断网后旧服务只接收专注，重新授权后才续传原助手操作', () async {
    local.rows[_turn] = {
      'kind': 'assistant_turn',
      ...turn(),
      'calendar_write': {'state': 'saved', 'count': 1, 'editable_count': 1},
    };
    cloud.fail = true;
    await expectLater(sync(), throwsA(isA<SocketException>()));
    final before = cloud.attempted.single;
    cloud.fail = false;
    cloud.enabled = false;
    restart();
    await engine.enqueueCreate(
      'focus_entry',
      FocusEntryPayload(day: '2026-12-27', minutes: 10).toJson(),
    );
    await engine.sync();
    await sync();
    expect(cloud.sent.map((m) => m['kind']), ['focus_entry']);
    cloud.enabled = true;
    await engine.sync();
    expect(cloud.sent, hasLength(1));
    await sync();
    expect(cloud.sent.last, before);
    expect(cloud.sent, hasLength(2));
  });

  test('断网清除的内容不会被后台轮询或重启重传', () async {
    local.rows[_turn] = {'kind': 'assistant_turn', ...turn('已撤销本机对话')};
    cloud.fail = true;
    await expectLater(sync(), throwsA(isA<SocketException>()));
    cloud.fail = false;
    local.rows.clear();
    restart();
    await engine.sync();
    await sync();
    expect(cloud.sent, isEmpty);
    expect(local.base[_turn]['version'], 0);
    expect(await engine.storeFile.readAsString(), isNot(contains('已撤销本机对话')));
    // A late committed create is removed without reimporting its plaintext.
    put('assistant_turn', _turn, {...wire(), 'user': '已撤销本机对话'});
    await sync();
    expect(local.rows, isEmpty);
    expect(cloud.sent.single['payload'], isNull);
    expect(local.base, isEmpty);
  });

  test('旧版只读文本没有成功标记，重复拉取不产生副本或本地工具', () async {
    put('assistant_turn', _turn, wire());
    expect((await sync()).changed, isTrue);
    expect(local.rows[_turn], {'kind': 'assistant_turn', ...turn()});
    expect((await sync()).changed, isFalse);
    expect(local.rows, hasLength(1));
    expect(cloud.sent, isEmpty);
  });

  test('只补齐旧版本的会话顺序，不覆盖本机消息，序号相同按稳定 ID 排列', () async {
    const first = '11111111-1111-4111-8111-111111111119';
    put('assistant_turn', _turn, wire());
    await sync();
    final original = local.rows[_turn];
    final old = local.base[_turn] as Obj;
    old.remove('position');
    old.remove('thread_id');
    expect((await sync()).changed, isTrue);
    expect(local.base[_turn]['thread_id'], _thread);
    expect(local.base[_turn]['position'], 1);
    expect(local.rows[_turn], same(original));
    expect((await sync()).changed, isFalse);
    put('assistant_turn', first, {...wire(), 'user': '同序号'});
    await sync();
    expect(engine.displayAssistantTurns(_thread).map((t) => t.user), [
      '同序号',
      '提问',
    ]);
    put('assistant_turn', first, {...wire(), 'user': '已更正'}, version: 2);
    await sync();
    expect(engine.displayAssistantTurns(_thread).map((t) => t.user), [
      '已更正',
      '提问',
    ]);
    put('assistant_turn', _turn, {...wire(), 'position': 7}, version: 2);
    expect((await sync()).changed, isTrue);
    expect(local.rows[_turn], same(original));
    expect(local.base[_turn]['position'], 7);
    expect((await sync()).changed, isFalse);
    expect(cloud.sent, isEmpty);
  });

  test('拒绝未确认、越界、夹带按钮以及非整数回执', () async {
    for (final r in [
      {'state': 'saving', 'count': 1, 'editable_count': 1},
      {'state': 'not_written', 'count': 0, 'editable_count': 1},
      {'state': 'saved', 'count': 0, 'editable_count': 1},
      {'state': 'saved', 'count': 1.0, 'editable_count': 1},
      {'state': 'saved', 'count': 2, 'editable_count': 1},
      {'state': 'saved', 'count': 1, 'editable_count': 1, 'action': 'run'},
    ]) {
      put('assistant_turn', _turn, {...wire(), 'calendar_write': r});
      expect((await sync()).warning, isTrue);
    }
    put('assistant_turn', _turn, {...wire(), 'rows': []});
    expect((await sync()).warning, isTrue);
    expect(local.rows, isEmpty);
    expect(cloud.sent, isEmpty);
  });

  test('含敏感信息的记忆和对话不进入待发送文件', () async {
    local.rows[_memory] = {
      'kind': 'memory',
      'key': '密码',
      'value': 'fixture-private',
    };
    for (final s in [
      '验证码 9876',
      'api_key=fixture-private',
      'access_token=fixture-private',
      '待确认的预览，未核实写入：',
    ]) {
      local.rows[_turn] = {'kind': 'assistant_turn', ...turn(), 'assistant': s};
      expect((await sync()).warning, isTrue);
    }
    expect(cloud.sent, isEmpty);
    expect(engine.outbox, isEmpty);
    expect(
      await engine.storeFile.readAsString(),
      isNot(contains('fixture-private')),
    );
  });

  test('对方忘记一条记忆时，先处理本机脱敏再上传本轮新增对话', () async {
    put('memory', _memory, {'key': '偏好', 'value': '蓝色'});
    await sync();
    local.rows[_turn] = {'kind': 'assistant_turn', ...turn('蓝色')};
    put('memory', _memory, null, version: 2);
    await sync();
    expect(local.rows.containsKey(_memory), isFalse);
    expect(cloud.sent.single['payload']['user'], '[已移除]');
    expect(jsonEncode(cloud.sent), isNot(contains('蓝色')));
    expect((await sync()).changed, isFalse);
    expect(cloud.sent, hasLength(1));
  });

  test('同键并发更正保留两份，已删除的云端 ID 不能被重用', () async {
    put('memory', _memory, {'key': '偏好', 'value': '初始'});
    await sync();
    local.rows[_memory]['value'] = '本机';
    put('memory', _memory, {'key': '偏好', 'value': '另一端'}, version: 2);
    expect((await sync()).warning, isTrue);
    expect(local.rows[_memory]['value'], '本机');
    expect(engine.record('memory', _memory)!.payload!['value'], '另一端');
    put('memory', _memory, null, version: 3);
    expect((await sync()).warning, isTrue);
    expect(local.rows[_memory]['value'], '本机');
    expect(cloud.sent, isEmpty);
  });

  test('标识预留与更新均经过本地版本比较，过期导入不会回写内容', () async {
    local.rows[_turn] = {'kind': 'assistant_turn', ...turn()};
    local.stale = true;
    put('memory', _memory, {'key': '偏好', 'value': '其它'});
    expect((await sync()).changed, isFalse);
    expect(local.rows.keys, [_turn]);
    expect(cloud.sent, isEmpty);
  });

  test('复查能力时若收到另一端删除，旧正文不得发出', () async {
    put('memory', _memory, {'key': '偏好', 'value': '蓝色'});
    await sync();
    local.rows[_turn] = {'kind': 'assistant_turn', ...turn('蓝色')};
    cloud.incoming = [
      SyncedWorkspaceRecord(
        kind: 'memory',
        id: _memory,
        version: 2,
        seq: 2,
        deleted: true,
        payload: null,
      ),
    ];
    await sync();
    expect(cloud.sent, isEmpty);
    await sync();
    expect(cloud.sent.single['payload']['user'], '[已移除]');
    expect(jsonEncode(cloud.attempted), isNot(contains('蓝色')));
  });

  test('同名不同线程不混入另一个线程，也不妨碍无关记忆', () async {
    const second = '44444444-4444-4444-8444-444444444444';
    put('assistant_turn', _turn, wire());
    put('assistant_turn', second, {
      ...wire(),
      'thread_id': second,
      'assistant': '另一条',
    });
    put('memory', _memory, {'key': '偏好', 'value': '下午'});
    expect((await sync()).warning, isTrue);
    expect(local.rows.keys, [_memory]);
    expect(cloud.sent, isEmpty);
  });

  test('仅收发不可执行的工作区回执摘要，不带原操作参数或原件编号', () async {
    final proof = {'entity': 'task', 'action': 'link', 'count': 2};
    final summary = {
      ...wire(),
      'user': '工作区操作',
      'assistant': '工作区回执',
      'workspace_write': proof,
    };
    for (final bad in [
      {...summary, 'assistant': '本机任务 #862'},
      {
        ...summary,
        'workspace_write': {
          ...proof,
          'ids': [862, 863],
        },
      },
      {
        ...summary,
        'workspace_write': {...proof, 'count': true},
      },
      {
        ...summary,
        'workspace_write': {...proof, 'count': 21},
      },
      {
        ...summary,
        'workspace_write': {...proof, 'entity': 'note', 'action': 'create'},
      },
      {
        ...summary,
        'workspace_write': {...proof, 'action': 'delete'},
      },
      {
        ...summary,
        'calendar_write': {'state': 'saved', 'count': 1, 'editable_count': 1},
      },
    ]) {
      put('assistant_turn', _turn, bad);
      expect((await sync()).warning, isTrue);
      expect(local.rows, isEmpty);
    }
    put('assistant_turn', _turn, summary);
    expect((await sync()).changed, isTrue);
    expect(local.rows[_turn]['workspace_write'], proof);
    expect((await sync()).changed, isFalse);
    expect(cloud.sent, isEmpty);
  });
}
