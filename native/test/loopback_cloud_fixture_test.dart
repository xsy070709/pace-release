import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';

import 'loopback_cloud_fixture.dart';

void main() {
  const prefix = '127.0.0.1 - - [27/Dec/2026 10:00:00]';

  test('本地服务与标准 WSGI 两种请求格式仅保留 HTTP 状态', () {
    final log =
        LoopbackDiagnostics()
          ..record('$prefix GET /private/test-marker.json 401')
          ..record('$prefix "POST /private?test-marker HTTP/1.1" 409 42')
          ..record('$prefix POST /private HTTP 401')
          ..record('unrelated text 401');
    expect(log.toString(), '[HTTP 401, HTTP 409]');
    expect(log.deniedRequests, 1);
  });

  test('真实拒绝次数独立于最近 20 条诊断，清理后从零开始', () {
    final log = LoopbackDiagnostics();
    log.record('$prefix GET /a 401');
    for (var i = 0; i < 30; i++) {
      log.record('$prefix GET /b 200');
    }
    log.record('$prefix GET /c 401');
    expect(log.deniedRequests, 2);
    expect('HTTP'.allMatches(log.toString()), hasLength(20));
    log.clear();
    expect(log.deniedRequests, 0);
    expect(log.toString(), '[]');
  });

  test('服务启动异常仅保留错误类型和数字编号', () {
    final log =
        LoopbackDiagnostics()
          ..record('{"synthetic":"test-marker"}')
          ..record('FileNotFoundError: [Errno 2] missing test-marker')
          ..record('OSError: [WinError 10048] test-marker')
          ..record('ssl.SSLError: test-marker')
          ..record('  File "test-marker", line 1');
    expect(
      log.toString(),
      '[FileNotFoundError: [Errno 2], OSError: [WinError 10048], ssl.SSLError]',
    );
    expect(log.deniedRequests, 0);
  });

  LoopbackCloudFixture fixture() => LoopbackCloudFixture(null, const ['qa']);

  for (final mode in ['open', 'closed', 'hang', 'abnormal']) {
    testWidgets('停止监听和收集进程退出状态分开核对 $mode', (tester) async {
      final exit = Completer<int>();
      var delayed = 0, killed = 0;
      final done = fixture().waitForExit(
        exit.future,
        closed: () => mode != 'open',
        terminate: () => killed++,
        delayed: () => delayed++,
      );
      final checked = expectLater(
        done,
        mode == 'closed' ? completes : throwsStateError,
      );
      await tester.pump(const Duration(milliseconds: 4999));
      expect([delayed, killed], [0, 0]);
      await tester.pump(const Duration(milliseconds: 1));
      if (mode == 'open') {
        expect([delayed, killed], [0, 1]);
      } else {
        expect([delayed, killed], [1, 0]);
        if (mode == 'hang') {
          await tester.pump(const Duration(seconds: 15));
          expect(killed, 1);
        } else {
          exit.complete(mode == 'closed' ? 0 : 1);
          await tester.pump();
          expect(killed, 0);
        }
      }
      await checked;
    });
  }

  test('首行完整即可使用，不等服务退出，也不展示额外字段', () async {
    final f = fixture();
    final result = await f.readKeys(
      Stream.value(utf8.encode('{"qa":"synthetic","unused":42}\n')),
      Completer<int>().future,
    );
    expect(result.keys, ['qa']);
    expect(result['qa'], 'synthetic');
    expect(f.diagnostics.toString(), '[]');
  });

  test('首行前退出时等待读完错误，附退出码并隐藏路径', () async {
    final f = fixture();
    final drained = Completer<int>();
    final result = f.readKeys(const Stream.empty(), drained.future);
    final check = expectLater(
      result,
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          'HTTPS fixture exited before readiness (exit 1): '
              '[FileNotFoundError: [Errno 2]]',
        ),
      ),
    );
    await Future<void>.delayed(Duration.zero);
    f.diagnostics.record('FileNotFoundError: [Errno 2] test-marker');
    drained.complete(1);
    await check;
  });

  test('首行解析失败、缺项或为空时不回显原文', () async {
    for (final line in [
      'not-json test-marker',
      '{"other":"test-marker"}',
      '{"qa":123,"extra":"test-marker"}',
      '{"qa":""}',
    ]) {
      await expectLater(
        fixture().readKeys(Stream.value(utf8.encode(line)), Future.value(0)),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            'Invalid HTTPS fixture readiness response',
          ),
        ),
      );
    }
  });

  testWidgets('服务保持静默时仍执行十秒启动时限', (tester) async {
    final output = StreamController<List<int>>();
    final result = fixture().readKeys(output.stream, Future.value(0));
    final check = expectLater(
      result,
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          'HTTPS fixture readiness timed out: []',
        ),
      ),
    );
    await tester.pump(const Duration(seconds: 10));
    await check;
    await output.close();
  });
}
