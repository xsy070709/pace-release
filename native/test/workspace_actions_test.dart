import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';

Future<PaceState> open(WidgetTester t, {Obj? initial, File? file}) async {
  await t.pumpWidget(
    PaceApp(
      initial: initial ?? emptyCalendar(),
      store: file,
      openAssistant: true,
      time: () => DateTime(2026, 12, 24, 10),
    ),
  );
  await t.pumpAndSettle();
  return t.state<PaceState>(find.byType(PaceHome));
}

Future<String> confirm(PaceState app, String command) async {
  final plan = app.localAction(command)!;
  expect(plan.commit, isNotNull, reason: '$command → ${plan.message}');
  return plan.commit!();
}

class _RoutingClient implements AssistantClient {
  final requests = <String>[];
  @override
  Future<Obj> request(String op, Obj body) async {
    if (op == 'provider_get') return {'provider': 'paratera'};
    if (op == 'assistant_state')
      return {
        'current': '日历',
        'conversations': ['日历'],
        'memories': [],
        'messages': [],
      };
    expect(op, 'assistant_preview');
    requests.add(body['text']);
    return {'notes': '已转交日历助手核对', 'rows': [], 'editable': [], 'conflicts': []};
  }
}

void main() {
  testWidgets('项目和笔记作为日程标题前缀时，改期经实际发送按钮交给日历助手', (t) async {
    final client = _RoutingClient();
    await t.pumpWidget(
      PaceApp(initial: emptyCalendar(), assistant: client, openAssistant: true),
    );
    await t.pumpAndSettle();
    final app = t.state<PaceState>(find.byType(PaceHome));
    final commands = ['把项目报告改到明天', '将项目图纸会改为后天', '把笔记整理课推迟一小时'];
    for (final name in ['项目报告', '项目图纸会', '笔记整理课']) {
      app.data.add({...app.fresh(), 'id': ++app.seq, 't': name});
    }
    final before = jsonEncode(app.workspace);
    for (final text in commands) {
      await t.enterText(find.byType(TextField), text);
      await t.pumpAndSettle();
      await t.tap(find.byTooltip('发送'));
      await t.pumpAndSettle();
    }
    expect(client.requests, commands);
    expect(jsonEncode(app.workspace), before);
    expect(app.localAction('查看项目报告'), isNull);
    expect(app.localAction('新建项目校核会明早九点'), isNull);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('跨类型同名先消歧，明确项目编号或引号后仍可增改查删', (t) async {
    final app = await open(t);
    app.data.add({...app.fresh(), 'id': ++app.seq, 't': '项目报告'});
    await confirm(app, '新建项目「报告」，描述：初稿');
    final id = app.projects.single['idx'];
    final old = jsonEncode(app.data);
    expect(app.localAction('把项目报告改到明天'), isNull);
    for (final text in ['删除项目报告', '修改项目报告描述为更新', '查看项目报告']) {
      final response = app.localAction(text)!;
      expect(response.commit, isNull);
      expect(response.message, contains('编号'));
    }
    await confirm(app, '修改项目 #$id 描述为终稿');
    expect(app.localAction('查看项目「报告」')!.message, contains('终稿'));
    await confirm(app, '把项目「报告」改名为「课设」');
    expect(app.localAction('查看项目课设')!.message, contains('终稿'));
    await confirm(app, '删除项目「课设」');
    expect(app.projects, isEmpty);
    expect(jsonEncode(app.data), old);
    await t.pumpWidget(const SizedBox());
  });
  testWidgets('同名任务和项目必须用编号消歧，取消项目删除保留原关联', (t) async {
    final app = await open(t);
    for (final id in [1, 2]) {
      app.data.add({
        ...app.fresh(task: true, schedule: false),
        'id': ++app.seq,
        't': '交图纸',
      });
      app.projects.add({
        'idx': id,
        'name': '演示',
        'start': app.today,
        'end': app.today + 1,
        'c': 'violet',
        'groups': ['待办'],
      });
    }
    final before = jsonEncode(app.workspace);
    for (final command in [
      '删除项目 演示',
      '把任务 交图纸 关联到项目 #1',
      '修改项目 演示 描述为新描述',
      '把任务 #2 加入项目 演示',
    ]) {
      final plan = app.localAction(command)!;
      expect(plan.message, contains('同名'));
      expect(plan.commit, isNull);
    }
    expect(jsonEncode(app.workspace), before);
    expect(app.localAction('查看任务编号')!.message, contains('#2「交图纸」'));
    await confirm(app, '将任务 #2 移入项目 #2');
    expect(app.data.map((e) => e['p']), [0, 2]);
    final saved = jsonEncode(app.workspace);
    await t.enterText(find.byType(TextField), '删除项目 #2');
    await t.pumpAndSettle();
    await t.tap(find.byTooltip('发送'));
    await t.pumpAndSettle();
    expect(find.textContaining('解除项目和分组关联'), findsOneWidget);
    expect(jsonEncode(app.workspace), saved);
    await t.tap(find.text('取消'));
    await t.pumpAndSettle();
    expect(jsonEncode(app.workspace), saved);
    app.projects.last['idx'] = 1;
    app.projects.last['name'] = '另一个';
    expect(app.localAction('删除项目 另一个')!.commit, isNull);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('标题中的顿号不拆为批删，附件不外传，清空字段只清目标', (t) async {
    final app = await open(t);
    for (final title in ['甲', '乙', '甲、乙']) {
      await confirm(app, '新建笔记「$title」：正文');
    }
    await confirm(app, '删除笔记「甲、乙」');
    expect(app.notes['notes']['docs'].length, 2);
    await confirm(app, '清空笔记「乙」的正文');
    expect(app.localAction('查看笔记 甲')!.message, contains('正文'));
    expect(app.localAction('查看笔记 乙')!.message, isNot(contains('正文')));
    await confirm(app, '创建项目「课堂」，描述：文字');
    await confirm(app, '清空项目 课堂 的描述');
    expect(app.projects.single['description'], '');
    await t.pumpWidget(const SizedBox());
  });
  testWidgets('助手预览、取消、新建、搜索、修改和批量删除笔记，不需要连接模型', (t) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(390, 820);
    addTearDown(t.view.resetDevicePixelRatio);
    addTearDown(t.view.resetPhysicalSize);
    final app = await open(t);
    Future<void> send(String command) async {
      await t.enterText(find.byType(TextField), command);
      await t.pumpAndSettle();
      await t.tap(find.byTooltip('发送'));
      await t.pumpAndSettle();
    }

    Future<void> tap(String label) async {
      await t.tap(find.text(label).last);
      await t.pumpAndSettle();
    }

    const add = '帮我新建笔记「复盘」，正文：先核对图纸\n再试讲';
    await send(add);
    expect(app.notes, isEmpty);
    await tap('取消');
    expect(app.notes, isEmpty);
    await send(add);
    await tap('确认保存');
    expect(app.localAction('搜索笔记 图纸')!.message, contains('#1「复盘」'));
    expect(app.localAction('查看笔记 复盘')!.message, contains('先核对图纸\n再试讲'));
    await send('编辑笔记 #1 正文为重新计算');
    await tap('确认保存');
    await send('把笔记 #1 改名为「二次复盘」');
    await tap('确认保存');
    await send('新增笔记「收尾」：归档');
    await tap('确认保存');
    expect(app.localAction('查看笔记 #1')!.message, contains('重新计算'));
    expect(app.localAction('查看笔记')!.message, contains('#1「二次复盘」'));
    final saved = jsonEncode(app.workspace);
    await send('删除笔记 #1、#2');
    expect(find.textContaining('删除 2 条笔记'), findsOneWidget);
    await tap('取消');
    expect(jsonEncode(app.workspace), saved);
    await send('删除笔记 #1、#2');
    await tap('确认删除');
    expect(app.notes['notes']['docs'], isEmpty);
    await confirm(app, '添加笔记 新工作：保存');
    expect(app.localAction('查看笔记')!.message, contains('#3「新工作」'));
    app.showPage(2);
    await t.pumpAndSettle();
    expect(find.text('新工作'), findsOneWidget);
    expect(find.text('保存'), findsWidgets);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('项目关联目标按 ID 定位，批量校验，确认删除不删原任务或日程', (t) async {
    final app = await open(t);
    for (final title in ['交图纸', '验算', '复核会议']) {
      app.data.add({
        ...app.fresh(task: title != '复核会议', schedule: title == '复核会议'),
        'id': ++app.seq,
        't': title,
        'remark': '保留原文',
        'rem': 90,
      });
    }
    final original = jsonEncode(app.data);
    await confirm(app, '新建项目「课程展示」，描述：准备试讲');
    final int id = app.projects.single['idx'];
    expect(app.localAction('搜索项目 试讲')!.message, contains('课程展示'));
    await confirm(app, '修改项目 #$id 描述为本周联调');
    await confirm(app, '把项目「课程展示」改名为「演示」');
    expect(app.projects.single['idx'], id);
    expect(app.projects.single['description'], '本周联调');
    for (final invalid in [
      '把任务 #1、#999 关联到项目「演示」',
      '将任务 #1、#1 加入项目 #$id',
      '将任务 #3 移入项目 #$id',
      '删除项目 #$id、#999',
    ]) {
      expect(app.localAction(invalid)!.commit, isNull, reason: invalid);
      expect(jsonEncode(app.data), original);
    }
    final link = app.localAction('把任务「交图纸」、#2关联到项目「演示」')!;
    expect(link.message, contains('2 条任务'));
    expect(jsonEncode(app.data), original);
    await link.commit!();
    expect(app.localAction('查看项目 演示')!.message, contains('任务 #1「交图纸」'));
    expect(app.data.map((e) => e['p']), [id, id, 0]);
    await confirm(app, '将任务 #2 移出项目 #$id');
    expect(app.data.map((e) => e['p']), [id, 0, 0]);
    await confirm(app, '给项目 #$id 关联任务 #2');
    app.data.last['p'] = id;
    final showing = app.localAction('删除项目 #$id')!;
    expect(showing.deleting, isTrue);
    expect(showing.message, contains('复核会议'));
    expect(app.projects.length, 1);
    expect(app.data.length, 3);
    await showing.commit!();
    expect(app.projects, isEmpty);
    expect(jsonEncode(app.data), original);
    expect(await showing.commit!(), contains('失效'));
    await confirm(app, '新建项目「演示」');
    expect(app.projects.single['idx'], greaterThan(id));
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('旧笔记迁移、重名防护、保留附件与清单；不把附件路径送入预览', (t) async {
    final root = emptyCalendar();
    root['notes'] = {
      'notes': {
        'i': 0,
        'a': 0,
        'docs': [
          {
            'title': '同名',
            'f': 1,
            'rows': [
              {'t': '核定', 'k': 'c', 'ok': true},
              {'tag': 'img', 'src': 'private-file'},
            ],
          },
          {
            'title': '同名',
            'f': 0,
            'rows': [
              {'t': '第二条'},
            ],
          },
        ],
      },
    };
    final app = await open(t, initial: root);
    final before = jsonEncode(app.workspace);
    for (final query in [
      '删除笔记 同名',
      '清空笔记 #1 正文',
      '删除全部笔记',
      '删除笔记 #1、同名',
      '修改笔记 #1 正文为覆盖',
      '新建笔记 同名：重复',
      '删除笔记 #400',
    ]) {
      expect(app.localAction(query)!.commit, isNull, reason: query);
    }
    expect(jsonEncode(app.workspace), before);
    expect(
      app.localAction('查看笔记 #1')!.message,
      isNot(contains('private-file')),
    );
    await confirm(app, '追加笔记 #1：新增段落');
    final rows = app.notes['notes']['docs'][0]['rows'];
    expect(rows.first['ok'], true);
    expect(rows[1]['src'], 'private-file');
    expect(rows.last['t'], '新增段落');
    final stale = app.localAction('删除笔记 #1')!;
    await confirm(app, '修改笔记 #2 正文为单独修改');
    expect(await stale.commit!(), contains('失效'));
    expect(app.localAction('查看笔记 #2')!.message, contains('单独修改'));
    expect(app.localAction('查看笔记 #1')!.message, contains('核定'));
    expect(app.localAction('项目报告截止时间提前了'), isNull);
    expect(app.localAction('修改明天的会议'), isNull);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('重开文件后项目描述、任务关联、笔记正文与编号保持一致', (t) async {
    final tmp = Directory.systemTemp.createTempSync('pace-notes-');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final file = File('${tmp.path}/workspace.json');
    final app = await open(t, file: file);
    app.data.add({
      ...app.fresh(task: true, schedule: false),
      't': '上传图纸',
      'id': ++app.seq,
    });
    for (final command in [
      '新建项目「实验」，描述：联合试验',
      '将任务 #1 关联到项目「实验」',
      '创建笔记「大纲」：旧的内容',
      '修改笔记 #1 正文为新的内容',
    ]) {
      var finished = false;
      final save = confirm(app, command);
      save.then((_) {
        finished = true;
      });
      for (var i = 0; i < 100 && !finished; i++) {
        await t.pump();
        await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 15)),
        );
      }
      expect(finished, isTrue);
      expect(await save, startsWith('已'));
    }
    await t.pumpWidget(const SizedBox());
    final loaded = await t.runAsync(() => readCalendar(file));
    final next = await open(t, initial: loaded);
    expect(next.localAction('查看笔记 #1')!.message, contains('新的内容'));
    expect(next.localAction('查看项目 实验')!.message, contains('上传图纸'));
    expect(next.data.single['p'], next.projects.single['idx']);
    next.showPage(1);
    await t.pumpAndSettle();
    expect(find.text('联合试验', findRichText: true), findsWidgets);
    await t.pumpWidget(const SizedBox());
  });
}
