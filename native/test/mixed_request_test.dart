import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';

const original =
    'For synthetic test only: delete task QA-BATCH-B and event QA-BATCH-E. '
    'Update task QA-BATCH-A location to QA-Updated and description to Edited-test. '
    'Create a manual countdown QA-CD for December 30 2026. Show preview before applying.';

class _Client implements AssistantClient {
  final previews = <String>[];
  @override
  Future<Obj> request(String op, Obj body) async {
    if (op == 'assistant_state') {
      return {
        'current': '默认',
        'conversations': ['默认'],
        'memories': [],
        'messages': [],
      };
    }
    if (op == 'provider_get') return {'provider': 'paratera'};
    expect(op, 'assistant_preview');
    previews.add(body['text']);
    return {'notes': '待核对', 'rows': [], 'editable': [], 'conflicts': []};
  }
}

void main() {
  testWidgets('混合请求先说明如何分批，不发送片段，用户重述后独立确认', (t) async {
    final client = _Client();
    await t.pumpWidget(
      PaceApp(
        initial: emptyCalendar(),
        openAssistant: true,
        assistant: client,
        time: () => DateTime(2026, 12, 25, 9),
      ),
    );
    await t.pumpAndSettle();
    final app = t.state<PaceState>(find.byType(PaceHome));
    for (final title in ['QA-BATCH-A', 'QA-BATCH-B', 'QA-BATCH-E']) {
      app.data.add({
        ...app.fresh(task: !title.endsWith('E')),
        't': title,
        'id': ++app.seq,
      });
    }
    Future<void> send(String input) async {
      await t.enterText(
        find.byWidgetPredicate((w) => w is EditableText && !w.readOnly),
        input,
      );
      await t.pumpAndSettle();
      await t.tap(find.byTooltip('发送'));
      await t.pumpAndSettle();
    }

    final before = jsonEncode(app.workspace);
    await send(original);
    expect(client.previews, isEmpty);
    expect(find.textContaining('分批', findRichText: true), findsWidgets);
    expect(find.textContaining('未写入', findRichText: true), findsWidgets);
    expect(ModalRoute.of(app.context)!.isCurrent, isTrue);
    expect(find.text('确认删除'), findsNothing);
    expect(find.text('确认保存'), findsNothing);
    expect(jsonEncode(app.workspace), before);
    await send('delete QA-BATCH-B,delete QA-BATCH-E');
    expect(client.previews, ['delete QA-BATCH-B,delete QA-BATCH-E']);
    await send('新建倒数日 QA-CD 2026-12-30');
    await t.tap(find.text('取消').last);
    await t.pumpAndSettle();
    expect(jsonEncode(app.workspace), before);
    await send('新建倒数日 QA-CD 2026-12-30');
    await t.tap(find.text('确认保存').last);
    await t.pumpAndSettle();
    expect(app.countdowns.single['title'], 'QA-CD');
    expect(app.countdowns.single['day'], dayOf('2026-12-30'));
    expect(app.data.map((e) => e['t']), [
      'QA-BATCH-A',
      'QA-BATCH-B',
      'QA-BATCH-E',
    ]);
    expect(client.previews, hasLength(1));
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('否定、引用、疑问和冲突均不给部分写入入口，普通标题保持可用', (t) async {
    await t.pumpWidget(PaceApp(initial: emptyCalendar()));
    final app = t.state<PaceState>(find.byType(PaceHome));
    final before = jsonEncode(app.workspace);
    for (final text in [
      original,
      '删除甲，修改乙的说明',
      '新建倒数日 跨年 2027-01-01，并删除任务乙',
      '把甲删掉，然后更新乙地点',
      '改期乙，删除甲',
      '不要删除甲，新增乙',
      '删除甲，再添加乙？',
      '仅供示例：删除甲；修改乙',
      '删除甲，新增甲',
      '先删除旧任务并创建新任务',
      'DELETE task A and UPDATE event B',
      'Add C; Delete A',
      'update B, delete A',
      '删除任务甲，删除倒数日乙',
      '删除倒数日乙和任务甲',
      '删除甲，清空乙的地点',
    ]) {
      final action = app.localAction(text);
      expect(action, isNotNull, reason: text);
      expect(action!.message, contains('分批'), reason: text);
      expect(action.message, contains('未写入'));
      expect(action.commit, isNull);
      expect(action.deleting, isFalse);
    }
    for (final text in [
      '删除甲，删除乙',
      '删除甲会议，移动乙会议',
      'delete QA-BATCH-B,delete QA-BATCH-E',
      '删除“修改说明”',
      '删除更新周报',
      '修改地点为北楼',
      'delete QA-Updated',
      '更新任务，清空地点',
      '请帮我删除任务“新建项目说明”',
    ]) {
      expect(app.localAction(text), isNull, reason: text);
    }
    expect(app.localAction('新建倒数日 旅行 2027-01-01')!.commit, isNotNull);
    expect(jsonEncode(app.workspace), before);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('工作区正文是数据，保留删除和修改措辞并从磁盘读回', (t) async {
    final dir = Directory.systemTemp.createTempSync('mixed-note-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/calendar.json');
    await t.pumpWidget(PaceApp(initial: emptyCalendar(), store: file));
    final app = t.state<PaceState>(find.byType(PaceHome));
    for (final command in [
      '新建笔记「代码复盘」，正文：删除重复文件，修改说明',
      '新建项目「测试」，描述：删除任务A，并完成任务B',
      '追加笔记 #1：delete A and update B',
    ]) {
      final action = app.localAction(command)!;
      expect(action.commit, isNotNull, reason: command);
      var done = false;
      final future = action.commit!().whenComplete(() => done = true);
      for (var n = 0; n < 180 && !done; n++) {
        await t.pump();
        await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
      }
      expect(done, isTrue);
      expect(await future, startsWith('已'));
    }
    await t.pumpWidget(const SizedBox());
    final saved = await t.runAsync(() => readCalendar(file));
    await t.pumpWidget(PaceApp(initial: saved!, store: file));
    final next = t.state<PaceState>(find.byType(PaceHome));
    final note = next.localAction('查看笔记 #1')!.message;
    expect(note, contains('删除重复文件，修改说明'));
    expect(note, contains('delete A and update B'));
    expect(next.localAction('查看项目 测试')!.message, contains('删除任务A，并完成任务B'));
    expect(next.data, isEmpty);
    expect(next.countdowns, isEmpty);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('同时请求完成或取消完成时先分批，单独状态动作仍可发给助手', (t) async {
    await t.pumpWidget(PaceApp(initial: emptyCalendar()));
    final app = t.state<PaceState>(find.byType(PaceHome));
    for (final text in [
      '删除任务A，并完成任务B',
      '删除任务A，并将任务B标为完成',
      'delete task A and mark task B completed',
      '删除任务A，取消完成任务B',
      '删除任务A，并把任务B标为未完成',
      'delete A and reopen B',
      '删除任务A，然后勾选任务B',
      '先完成任务A，再删除任务B',
    ]) {
      final action = app.localAction(text);
      expect(action?.message, contains('分批'), reason: text);
      expect(action!.commit, isNull);
    }
    for (final text in [
      '将任务B标为完成',
      '取消完成任务B',
      '删除完成报告',
      'delete Completed-Report',
    ]) {
      expect(app.localAction(text), isNull, reason: text);
    }
    await t.pumpWidget(const SizedBox());
  });
}
