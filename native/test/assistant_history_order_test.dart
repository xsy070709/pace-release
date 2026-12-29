import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';
import 'package:pace/workspace_incremental_sync.dart';

import 'loopback_cloud_fixture.dart';

// No widgets, simulated clock or model access. Both assistants use SQLite.
void main() {
  const name = 'history_order';
  final python = Platform.environment['PACE_PYTHON'];
  final fixture = LoopbackCloudFixture(
    Platform.environment['PACE_SYNC_SERVER_ROOT'],
    const [name],
  );
  final skip = fixture.skip || python == null;
  if (!skip) setUpAll(fixture.start);

  test('并发离线问答按同一会话的位置收敛，重启后顺序和回执不变', () async {
    final origin = cloudOrigin(cloudDefaultOrigin);
    final scope = assistantScopeId(jsonEncode([origin.toString(), name]));
    final root = await Directory.systemTemp.createTemp('pace-order-');
    addTearDown(() => root.delete(recursive: true));

    Future<LocalAssistantClient> open(String device) async {
      final client = LocalAssistantClient(
        '${root.path}/$device/assistant',
        executable: python,
        baseArguments: const [
          '-X',
          'utf8',
          '-B',
          'native/test/fixtures/calendar_reply.py',
        ],
        workingDirectory: Directory.current.parent.path,
      );
      addTearDown(client.close);
      await client.switchScope(scope, 1);
      return client;
    }

    Future<WorkspaceIncrementalSyncEngine> engine(String device) async {
      final transport = await HttpWorkspaceSyncTransport.signIn(
        origin: origin,
        username: name,
        password: fixture.keyFor(name),
      );
      addTearDown(transport.abort);
      return WorkspaceIncrementalSyncEngine(
        scope: scope,
        storeFile: File('${root.path}/$device/sync.json'),
        transport: transport,
        pageSize: 1,
      );
    }

    Future<void> ask(LocalAssistantClient client, String text) async {
      final result = await client.request('assistant_preview', {
        'text': text,
        'group': '',
        'events': [],
        'previous': null,
        'range': null,
      });
      expect(result['rows'], isEmpty);
    }

    Future<void> sync(
      WorkspaceIncrementalSyncEngine e,
      LocalAssistantClient c,
    ) async {
      await e.refresh();
      expect(e.assistantHistory, isTrue);
      final result = await syncAssistantHistory(e, c, () {});
      expect(result.warning, isFalse);
    }

    Future<List<String>> read(LocalAssistantClient c) async {
      final state = await c.request('assistant_state', {});
      final messages = (state['messages'] as List).cast<Obj>();
      expect(jsonEncode(messages), isNot(contains('calendar_turn')));
      for (final reply in messages.where((m) => m['role'] == 'assistant')) {
        expect(reply['calendar_write']['state'], 'not_written');
      }
      return [
        for (final m in messages)
          if (m['role'] == 'user') m['text'] as String,
      ];
    }

    const t0 = '今天有什么安排？';
    const a1 = '把答辩放到12月23日19:00。';
    const b1 = '查一下答辩，顺便把它放到明晚七点。';
    final a = await open('a'), b = await open('b');
    final ea = await engine('a'), eb = await engine('b');
    await ask(a, t0);
    await sync(ea, a);
    await sync(eb, b);
    expect(await read(b), [t0]);
    await ask(a, a1);
    await ask(b, b1);
    expect(await read(a), [t0, a1]);
    expect(await read(b), [t0, b1]);
    await sync(ea, a);
    await sync(eb, b);
    await sync(ea, a);
    await sync(eb, b);
    final turns = ea.recordsOf(SyncRecordKind.assistantTurn);
    expect(turns.map((t) => t.payload!['position']), [1, 2, 3]);
    final expected = [t0, a1, b1];
    expect(await read(a), expected);
    expect(await read(b), expected);
    await b.close();
    final restored = await open('b');
    expect(await read(restored), expected);
    final reloaded = await engine('b');
    await sync(reloaded, restored);
    expect(await read(restored), expected);
    expect(
      reloaded.recordsOf(SyncRecordKind.assistantTurn).map((r) => r.version),
      [1, 1, 1],
    );
  }, skip: skip);
}
