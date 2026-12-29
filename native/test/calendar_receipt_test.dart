import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';

const _plan = '答辩安排在12月23日19:00-20:00。12月24日21:00前提交报告。';
const _agenda = '12月23日19:00-20:00答辩。12月24日19:00-20:00彩排。';
const _noChange = '本机日历 · 本轮未写入';
const _pending = '本机日历 · 预览未确认，未写入';
const _failed = '本机日历 · 保存失败，未写入';
const _saved = '本机日历 · 当时已保存 1 项';
const _unknown = '本机日历 · 写入结果未核实，请打开日历核对';

// Flutter widget tests run on a fake clock. Execute real process I/O in
// runAsync, returning the actual response (including errors) to the widget.
class _Wire implements AssistantClient {
  _Wire(this.client);
  final LocalAssistantClient client;
  final jobs = Queue<Future<void> Function()>();
  final attempts = <String>[];
  bool failReceipt = false;

  @override
  Future<Obj> request(String op, Obj body) {
    final done = Completer<Obj>();
    jobs.add(() async {
      try {
        if (op == 'calendar_receipt') {
          attempts.add(body['state']);
          if (failReceipt && body['state'] == 'saved') {
            throw const FormatException('模拟历史写入失败');
          }
        }
        done.complete(await client.request(op, body));
      } catch (error) {
        done.completeError(error);
      }
    });
    return done.future;
  }

  Future<void> settle(WidgetTester t) async {
    for (int i = 0; i < 240; i++) {
      await t.pump(const Duration(milliseconds: 60));
      if (jobs.isNotEmpty) {
        await t.runAsync(jobs.removeFirst());
        continue;
      }
      if (find.textContaining('暂停写入').evaluate().isNotEmpty ||
          t
              .widgetList<TextField>(find.byType(TextField))
              .any((w) => !w.readOnly)) {
        await t.pumpAndSettle();
        return;
      }
      await t.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
    }
    fail('等待助手完成超时');
  }
}

class _Unreadable implements File {
  _Unreadable(this.actual);
  final File actual;
  @override
  String get path => actual.path;
  @override
  Future<bool> exists() => actual.exists();
  @override
  Future<String> readAsString({Encoding encoding = utf8}) async =>
      throw const FileSystemException('模拟替换后读回失败');
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _UntrustedReply implements AssistantClient {
  int previews = 0;

  @override
  Future<Obj> request(String op, Obj body) async {
    if (op == 'provider_get') return {'provider': 'custom'};
    if (op == 'assistant_state') {
      if (previews == 2) throw const FormatException('模拟历史刷新失败');
      return {
        'current': '默认',
        'conversations': ['默认'],
        'memories': [],
        'messages': [
          {'role': 'assistant', 'text': '旧版无回执'},
          {'role': 'assistant', 'text': '本机操作 · 笔记', 'workspace': true},
        ],
      };
    }
    expect(op, 'assistant_preview');
    previews++;
    return {
      'notes': '行，给你记上了。',
      'rows': [
        {'kind': 'add', 'id': 1},
      ],
      'editable': [1],
      'conflicts': [],
      if (previews == 1)
        'calendar_write': {
          'state': 'saved',
          'editable_count': 1,
          'count': 1,
          'message': _saved,
        },
    };
  }
}

void main() {
  testWidgets('旧历史、伪造的成功状态和历史刷新失败均不能生成成功回执或确认入口', (t) async {
    await t.pumpWidget(
      PaceApp(
        initial: emptyCalendar(),
        openAssistant: true,
        assistant: _UntrustedReply(),
      ),
    );
    await t.pumpAndSettle();
    expect(find.text(_unknown), findsOneWidget);
    expect(find.text('本机操作 · 笔记'), findsOneWidget);
    for (final label in ['本机日历 · 预览状态异常，未写入', _noChange]) {
      await t.enterText(find.byType(TextField), '把答辩放到明天');
      await t.pumpAndSettle();
      await t.tap(find.byTooltip('发送'));
      await t.pumpAndSettle();
      expect(find.text(label), findsOneWidget);
      expect(find.text(_saved), findsNothing);
      expect(find.text('确认写入日历'), findsNothing);
      expect(t.state<PaceState>(find.byType(PaceHome)).data, isEmpty);
    }
  });

  final python = Platform.environment['PACE_PYTHON'];
  for (final mode in [
    '纯文本',
    '未确认',
    '保存失败',
    '保存成功',
    '读回异常',
    '回执失败',
    '分行日程',
    '撤回彩排',
  ]) {
    testWidgets('日历回执 · $mode · 实际发送、重启进程与历史重开', (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(420, 900);
      addTearDown(t.view.resetDevicePixelRatio);
      addTearDown(t.view.resetPhysicalSize);
      final dir = Directory.systemTemp.createTempSync('pace-receipt-');
      final file = File(
        dir.path +
            (mode == '保存失败' ? '/missing/calendar.json' : '/calendar.json'),
      );
      addTearDown(() => dir.deleteSync(recursive: true));
      late _Wire wire;

      Future<void> open({bool restart = false}) async {
        if (restart) {
          await t.pumpWidget(const SizedBox.shrink());
          await t.runAsync(wire.client.close);
        }
        wire = _Wire(
          LocalAssistantClient(
            dir.path,
            executable: python,
            baseArguments: const [
              '-X',
              'utf8',
              '-B',
              'native/test/fixtures/calendar_reply.py',
            ],
            workingDirectory: Directory.current.parent.path,
          ),
        );
        final instance = wire.client;
        addTearDown(instance.close);
        await t.pumpWidget(
          PaceApp(
            initial:
                file.existsSync()
                    ? jsonDecode(file.readAsStringSync())
                    : emptyCalendar(),
            openAssistant: true,
            assistant: wire,
            store: !restart && mode == '读回异常' ? _Unreadable(file) : file,
          ),
        );
        await wire.settle(t);
      }

      Future<void> tap(Finder button) async {
        await t.ensureVisible(button);
        await t.pumpAndSettle();
        await t.tap(button);
        await wire.settle(t);
      }

      Future<void> send(String text) async {
        await t.enterText(find.byType(TextField), text);
        await tap(find.byTooltip('发送'));
      }

      await open();
      if (mode == '纯文本') {
        await send('把答辩放到12月23日19:00。');
        await send('查一下答辩，顺便把它放到明晚七点。');
        await send('今天有什么安排？');
        for (final restart in [false, true]) {
          if (restart) await open(restart: true);
          expect(find.text('行，给你记上了。'), findsNWidgets(2));
          expect(find.text('请问要查看哪一组？'), findsOneWidget);
          expect(find.text(_noChange), findsNWidgets(3));
          expect(find.text(_saved), findsNothing);
          expect(find.text('确认写入日历'), findsNothing);
          expect(wire.attempts, isEmpty);
          expect(file.existsSync(), isFalse);
        }
        return;
      }
      final agenda = mode == '分行日程';
      final withdrawn = mode == '撤回彩排';
      await send(switch (mode) {
        '分行日程' => _agenda,
        '撤回彩排' => '${_agenda}撤回上一条。',
        _ => _plan,
      });
      expect(find.text(_pending), findsOneWidget);
      expect(find.byType(CheckboxListTile), findsNWidgets(withdrawn ? 1 : 2));
      expect(file.existsSync(), isFalse);
      if (mode != '未确认') {
        wire.failReceipt = mode == '回执失败';
        final options = find.byType(CheckboxListTile);
        await tap(agenda ? options.last : options.first);
        await tap(find.text('确认写入日历'));
        if (mode == '回执失败') {
          expect(find.textContaining('对话回执未核实'), findsOneWidget);
        }
        expect(wire.attempts, [
          'saving',
          if (mode == '保存失败')
            'failed'
          else if (mode == '读回异常')
            'unknown'
          else
            'saved',
        ]);
      }
      final written = !['未确认', '保存失败'].contains(mode);
      expect(file.existsSync(), written);
      if (written) {
        final rows = jsonDecode(file.readAsStringSync())['data'] as List;
        expect(rows.single['t'], agenda ? '彩排' : '答辩');
        expect(rows.single['d'], dayOf(agenda ? '2026-12-24' : '2026-12-23'));
        expect(rows.single['s'], 19 * 60);
        expect(rows.single['e'], 20 * 60);
      }
      if (mode != '读回异常') {
        expect(
          find.text(
            written
                ? _saved
                : mode == '未确认'
                ? _pending
                : _failed,
          ),
          findsOneWidget,
        );
      }
      if (mode == '保存失败') {
        // Keep the failed receipt reachable while composing a retry at 200%.
        // No extra confirmation or file write should result from resizing.
        t.view.physicalSize = const Size(360, 780);
        t.platformDispatcher.textScaleFactorTestValue = 2;
        addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
        addTearDown(t.view.resetViewInsets);
        await t.pumpAndSettle();
        final input = find.byType(TextField);
        await t.enterText(input, _agenda);
        t.view.viewInsets = const FakeViewPadding(bottom: 312);
        await t.pumpAndSettle();
        final list = find.byType(ListView);
        expect(list, findsOneWidget);
        expect(t.getSize(list).height, greaterThanOrEqualTo(96));
        expect(find.byTooltip('发送').hitTestable(), findsOneWidget);
        expect(t.widget<TextField>(input).controller!.text, _agenda);
        // Changing text scale can move the anchor in either direction.
        t.widget<ListView>(list).controller!.jumpTo(0);
        await t.pumpAndSettle();
        await t.scrollUntilVisible(
          find.text(_failed),
          72,
          scrollable:
              find
                  .descendant(of: list, matching: find.byType(Scrollable))
                  .first,
        );
        await t.pumpAndSettle();
        expect(find.text(_failed).hitTestable(), findsOneWidget);
        expect(find.text(_saved), findsNothing);
        expect(file.existsSync(), isFalse);
        expect(wire.attempts, ['saving', 'failed']);
        t.view.resetViewInsets();
        t.platformDispatcher.clearTextScaleFactorTestValue();
        t.view.physicalSize = const Size(420, 900);
        await t.pumpAndSettle();
        expect(t.widget<TextField>(input).controller!.text, _agenda);
      }
      await open(restart: true);
      final expected = switch (mode) {
        '未确认' => _pending,
        '保存失败' => _failed,
        '保存成功' || '分行日程' || '撤回彩排' => _saved,
        _ => _unknown,
      };
      expect(find.text(expected), findsOneWidget);
      expect(find.text('确认写入日历'), findsNothing);
      expect(find.text('日程预览'), findsNothing);
      if (expected != _saved) expect(find.text(_saved), findsNothing);
      expect(wire.attempts, isEmpty);
    }, skip: python == null || python.isEmpty);
  }
}
