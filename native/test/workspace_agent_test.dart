import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';

Obj call(
  String type,
  String action, {
  String target = '',
  String title = '',
  String detail = '',
  String date = '',
  String project = '',
  Obj? previous,
  Obj extra = const {},
}) => {
  'proposal': {
    'entity': type,
    'action': action,
    'target': target,
    'title': title,
    'detail': detail,
    'date': date,
    'project': project,
    ...extra,
  },
  'previous': previous,
};

class _Backend implements AssistantClient {
  bool capable = true, failReceipt = false, projectAgent = false, failSummary = false;
  bool pendingProject = false, noteReadAgent = false, pendingNote = false;
  final noteRequests = <Obj>[];
  int noteBudget=60000;
  Obj? noteProposalOverride;
  Completer<Obj>? pendingAnalysis;
  int projectReceipts = 0, projectSummaries = 0, summaryBudget = 60000;
  VoidCallback? verifiedProject;
  int version = 0;
  String thread = '默认';
  Obj response = call('note', 'create', title: '课程笔记', detail: '核对图纸');
  final requests = <Obj>[],
      receipts = <Obj>[],
      calendar = <String>[],
      previews = <Obj>[];
  VoidCallback? during;
  @override
  Future<Obj> request(String op, Obj body) async {
    if (op == 'provider_get') return {'provider': 'paratera'};
    if (op == 'assistant_state')
      return {
        'current': thread,
        'conversations': [thread],
        'messages': [],
        'memories': [],
        if (capable) 'workspaceTools': 1,
        if (capable) 'agentRegistry': 1,
        if (projectAgent) 'workspaceAgentPreview': 1,
        if (noteReadAgent) 'workspaceNoteRead': 1,
        if (capable) 'workspaceVersion': version,
      };
    if (op == 'workspace_proposal') {
      requests.add(body);
      during?.call();
      return response;
    }
    if (op == 'workspace_receipt') {
      if (failReceipt || body['thread'] != thread || body['version'] != version)
        throw const FormatException('失效');
      receipts.add(body);
      return {'version': ++version, 'receipt': '已记编号'};
    }
    if (op == 'workspace_agent_check') {
      return {'valid': ((pendingProject && body['token'] == 'synthetic-preview') ||
        (pendingNote && body['token']=='synthetic-note')) && body['version'] == version};
    }
    if (op == 'workspace_agent_cancel') {
      pendingProject = false;
      pendingNote = false;
      return {'cancelled': true};
    }
    if (op == 'workspace_agent_receipt') {
      if (!pendingProject || body['token'] != 'synthetic-preview' || body['version'] != version) {
        throw const FormatException('失效');
      }
      pendingProject = false;
      projectReceipts++;
      verifiedProject?.call();
      expect(body['entity'], 'project');
      expect(body['action'], 'create');
      expect((body['ids'] as List).length, 1);
      return {'version': ++version, 'receipt': '本机已保存', 'continue_token': 'synthetic-summary', 'continue_budget_ms': summaryBudget};
    }
    if (op == 'workspace_agent_continue') {
      expect(projectReceipts, greaterThan(0));
      expect(body['token'], 'synthetic-summary');
      expect(body['version'], version);
      projectSummaries++;
      if (failSummary) throw const FormatException('模型失败');
      return {'continued': true, 'summary': '可以继续筹备验收任务。'};
    }
    if (op=='workspace_note_continue') {
      if (!pendingNote || body['token']!='synthetic-note' || body['version']!=version) throw const FormatException();
      pendingNote=false;
      noteRequests.add(body);
      if (pendingAnalysis != null) return pendingAnalysis!.future;
      return {'summary':'根据片段，先核对实验记录。','continued':true};
    }
    if (op == 'assistant_preview') {
      calendar.add(body['text']);
      previews.add(body);
      if (noteReadAgent && body['workspace_note_read']==true) {
        pendingNote=true;version++;
        final picked = RegExp(r'〔参考资料：笔记 #([1-9]\d*)〕$').firstMatch(body['text']);
        final match = picked == null ? null : (body['workspace']['note'] as List).single;
        final note = noteProposalOverride ?? (match == null
          ? {'id':1,'title':'实验复盘','target':'实验复盘','entity':'note','action':'read'}
          : {'id':match['id'],'title':match['title'],'target':'#${match['id']}','entity':'note','action':'read'});
        return {'notes':'等待本机片段授权','rows':[],'editable':[],'conflicts':[],
          'workspace_token':'synthetic-note','note_budget_ms':noteBudget,
          'note_read_proposal':note,
          'note_provider':{'provider':'custom','model':'fixture-model','host':'fixture.invalid','protocol':'responses'}};
      }
      if (projectAgent && body['workspace_mutations'] == true) {
        pendingProject = true;
        version++;
        return {'notes':'项目变更待本机核对，尚未写入。', 'rows':[], 'editable':[], 'conflicts':[],
          'workspace_proposal': response['proposal'], 'workspace_token':'synthetic-preview'};
      }
      return {'notes': '日历已收到', 'rows': [], 'editable': [], 'conflicts': []};
    }
    throw StateError(op);
  }
}

class _ProjectProgressBackend extends _Backend implements AgentProgressClient {
  final summaryWait=Completer<Obj>();
  @override
  Future<Obj> requestWithProgress(String op, Obj body, void Function(String,int) progress) async {
    if (op == 'workspace_agent_continue') {
      await request(op,body);
      progress('planning',2);
      return summaryWait.future;
    }
    progress('thinking',1);
    return request(op,body);
  }
}

class _SharedProjectBackend extends _ProjectProgressBackend
    implements StoppableAgentClient {
  int stops = 0;

  @override
  Future<void> stopAgent() async {
    stops++;
  }
}

Future<PaceState> open(
  WidgetTester t,
  _Backend client, {
  File? file,
  Obj? initial,
}) async {
  await t.pumpWidget(
    PaceApp(
      initial: initial ?? emptyCalendar(),
      openAssistant: true,
      store: file,
      assistant: client,
      time: () => DateTime(2026, 12, 31, 12),
    ),
  );
  await t.pumpAndSettle();
  return t.state<PaceState>(find.byType(PaceHome));
}

Future<void> click(WidgetTester t, Finder f) async {
  await t.ensureVisible(f);
  await t.pumpAndSettle();
  await t.tap(f);
  await t.pumpAndSettle();
}

Future<void> model(WidgetTester t, String text, {bool send = true}) async {
  await click(t, find.byTooltip('更多'));
  await click(t, find.text('工作区指令（模型）'));
  expect(find.textContaining('已有正文、附件和列表留在本机'), findsOneWidget);
  await t.enterText(find.byType(TextFormField), text);
  await t.pumpAndSettle();
  await click(t, find.text(send ? '发送指令' : '取消'));
}

Future<void> direct(WidgetTester t, String text) async {
  await t.enterText(find.byType(TextField), text);
  await t.pumpAndSettle();
  await click(t, find.byTooltip('发送'));
}

const create = '请创建一条笔记「课程笔记」，正文为核对图纸';

void main() {
  testWidgets('旧版服务不显示模型入口，普通发送继续走日历或离线解析', (t) async {
    final backend = _Backend()..capable = false;
    await open(t, backend);
    await direct(t, '把项目报告改到明天');
    await direct(t, '新建笔记「现场」：复查');
    await click(t, find.text('确认保存'));
    await click(t, find.byTooltip('更多'));
    expect(find.text('工作区指令（模型）'), findsNothing);
    expect(backend.calendar, ['把项目报告改到明天']);
    expect(backend.requests, isEmpty);
    expect(backend.receipts, isEmpty);
  });

  testWidgets('跨资料查询明确授权、IPC 仅有元数据，取消和仅日程不传资料', (t) async {
    final backend = _Backend();
    final app = await open(t, backend);
    await direct(t, '新建笔记「现场图纸」：PRIVATE_NOTE_BODY');
    await click(t, find.text('确认保存'));
    final baseline = jsonEncode(app.workspace);
    const question = '结合笔记图纸和本周日程给我规划';
    await direct(t, question);
    expect(find.text('允许助手按需查询资料？'), findsOneWidget);
    expect(backend.previews, isEmpty);
    await click(t, find.text('取消'));
    expect(backend.previews, isEmpty);
    await direct(t, question);
    await click(t, find.text('仅使用日程'));
    expect(backend.previews.single.containsKey('workspace'), isFalse);
    await direct(t, question);
    await click(t, find.text('允许本次查询'));
    expect(backend.previews.length, 2);
    final workspace = backend.previews.last['workspace'] as Obj;
    expect(workspace, {
      'note': [
        {'id': 1, 'title': '现场图纸'},
      ],
      'project': [],
      'countdown': [],
    });
    expect(
      jsonEncode(backend.previews.last),
      isNot(contains('PRIVATE_NOTE_BODY')),
    );
    expect(jsonEncode(app.workspace), baseline);
    expect(backend.receipts.length, 1);
  });

  testWidgets('跨资料授权绑定原草稿、阻止重复发送，菜单使用同一检查', (t) async {
    final backend = _Backend();
    await open(t, backend);
    const text = '结合项目图纸和本周日程';
    await t.enterText(find.byType(TextField), text);
    await t.pumpAndSettle();
    final field = t.widget<TextField>(find.byType(TextField));
    final submit = t.widget<IconButton>(find.widgetWithIcon(IconButton, Icons.arrow_upward_rounded)).onPressed!;
    // Two direct submit callbacks from the same frame cannot open two dialogs.
    submit();
    submit();
    await t.pumpAndSettle();
    expect(find.text('允许助手按需查询资料？'), findsOneWidget);
    expect(backend.previews, isEmpty);
    field.controller!.text = '换成另一段私人问题';
    await click(t, find.text('允许本次查询'));
    expect(backend.previews, isEmpty);
    expect(field.controller!.text, '换成另一段私人问题');
    // Even editing the draft and restoring the identical string invalidates approval.
    await t.enterText(find.byType(TextField), text);
    await click(t, find.byTooltip('更多'));
    await click(t, find.text('跨资料分析'));
    field.controller!.text = '临时修改';
    field.controller!.text = text;
    await click(t, find.text('允许本次查询'));
    expect(backend.previews, isEmpty);
    expect(field.controller!.text, text);
    await direct(t, text);
    await click(t, find.text('取消'));
    expect(field.controller!.text, text);
    expect(backend.previews, isEmpty);
    await direct(t, text);
    await click(t, find.text('允许本次查询'));
    expect(backend.previews.length, 1);
    expect(backend.previews.single['text'], text);
  });

  Future<void> finishDiskDialog(WidgetTester t) async {
    await t.tap(find.text('确认保存'));
    for (var i=0; i<140; i++) {
      await t.pump(const Duration(milliseconds:40));
      await t.runAsync(()=>Future<void>.delayed(const Duration(milliseconds:10)));
      if (find.byType(AlertDialog).evaluate().isEmpty &&
          !t.widget<TextField>(find.byType(TextField)).readOnly) break;
    }
    await t.pumpAndSettle();
  }

  testWidgets('通用项目预览确认落盘后才记录真实回执和模型续行', (t) async {
    final dir = Directory.systemTemp.createTempSync('pace-agent-project-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/workspace.json');
    final backend = _Backend()..projectAgent = true
      ..response = call('project','create',title:'图纸验收',detail:'核对图纸');
    final app = await open(t, backend, file:file);
    const text = '请创建一条项目「图纸验收」，描述为核对图纸';
    Future<void> launch() async {
      await t.enterText(find.byType(TextField),text);
      await click(t,find.byTooltip('更多'));
      await click(t,find.text('跨资料分析'));
      await click(t,find.text('允许本次查询'));
    }
    await launch();
    expect(find.text('确认保存'), findsOneWidget);
    expect(backend.projectReceipts,0);
    expect(app.projects,isEmpty);
    await click(t,find.text('取消'));
    expect(backend.projectReceipts,0);
    expect(backend.projectSummaries,0);
    expect(app.projects,isEmpty);

    await launch();
    expect(find.text('确认保存'), findsOneWidget);
    // A stale local workspace invalidates the old proposal even after approval.
    app.projects.add({'idx':99,'name':'其他项目'});
    await click(t,find.text('确认保存'));
    expect(app.projects.where((p)=>p['name']=='图纸验收'),isEmpty);
    expect(backend.projectReceipts,0);
    app.projects.clear();

    backend.verifiedProject = () {
      final disk = jsonDecode(file.readAsStringSync()) as Obj;
      expect((disk['projects'] as List).single['name'],'图纸验收');
      expect((disk['projects'] as List).single['description'],'核对图纸');
    };
    backend.failSummary = true;
    await launch();
    expect(find.text('确认保存'), findsOneWidget);
    await finishDiskDialog(t);
    expect(backend.projectReceipts,1);
    expect(backend.projectSummaries,1);
    expect(app.projects.single['name'],'图纸验收');
    expect(find.textContaining('项目已保存并记录回执'),findsOneWidget);
    // Summary failure must not re-open the mutation confirmation.
    expect(find.text('确认保存'),findsNothing);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('项目回执已保存后停止模型总结，迟到回复不能再触发变更', (t) async {
    final dir=Directory.systemTemp.createTempSync('pace-agent-project-stop-');
    addTearDown(()=>dir.deleteSync(recursive:true));
    final file=File('${dir.path}/workspace.json');
    final backend=_ProjectProgressBackend()..projectAgent=true
      ..response=call('project','create',title:'图纸验收');
    final app=await open(t,backend,file:file);
    await t.enterText(find.byType(TextField),'新建项目「图纸验收」');
    await click(t,find.byTooltip('更多'));
    await click(t,find.text('跨资料分析'));
    await click(t,find.text('允许本次查询'));
    await t.tap(find.text('确认保存'));
    for (var i=0;i<140;i++) {
      await t.pump(const Duration(milliseconds:40));
      await t.runAsync(()=>Future<void>.delayed(const Duration(milliseconds:10)));
      if (find.byTooltip('停止等待').evaluate().isNotEmpty && backend.projectReceipts==1) break;
    }
    expect(backend.projectReceipts,1);
    expect(backend.projectSummaries,1);
    expect(file.existsSync(),isTrue);
    expect(app.projects.single['name'],'图纸验收');
    await t.tap(find.byTooltip('停止等待'));
    await t.pumpAndSettle();
    expect(find.textContaining('项目已保存并记录回执'),findsOneWidget);
    backend.summaryWait.complete({'summary':'迟到建议','continued':true});
    await t.pumpAndSettle();
    expect(find.textContaining('迟到建议'),findsNothing);
    expect(app.projects.length,1);
    expect(backend.projectReceipts,1);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('剩余预算到点自动停止总结并保留已保存项目', (t) async {
    final dir=Directory.systemTemp.createTempSync('pace-agent-project-budget-');
    addTearDown(()=>dir.deleteSync(recursive:true));
    final file=File('${dir.path}/workspace.json');
    final backend=_ProjectProgressBackend()..projectAgent=true
      ..summaryBudget=3500
      ..response=call('project','create',title:'图纸验收');
    final app=await open(t,backend,file:file);
    await t.enterText(find.byType(TextField),'新建项目「图纸验收」');
    await click(t,find.byTooltip('更多'));
    await click(t,find.text('跨资料分析'));
    await click(t,find.text('允许本次查询'));
    await t.tap(find.text('确认保存'));
    for (var i=0;i<140;i++) {
      await t.pump(const Duration(milliseconds:20));
      await t.runAsync(()=>Future<void>.delayed(const Duration(milliseconds:10)));
      if (backend.projectSummaries==1) break;
    }
    expect(backend.projectReceipts,1);
    expect(backend.projectSummaries,1);
    await t.pump(const Duration(seconds:4));
    await t.pumpAndSettle();
    expect(find.textContaining('已停止等待模型总结'),findsOneWidget);
    expect(app.projects.single['name'],'图纸验收');
    backend.summaryWait.complete({'summary':'超时建议','continued':true});
    await t.pumpAndSettle();
    expect(find.textContaining('超时建议'),findsNothing);
    expect(backend.projectReceipts,1);
    await t.pumpWidget(const SizedBox());
  });

  Obj lockedProfile() => {
    ...emptyCalendar(),
    'cloud': {
      'origin': 'https://one.example',
      'username': 'bob',
      'revision': 1,
      'digest': '0',
      'seq': 0,
    },
  };

  for (final stage in ['确认前', '总结迟到', '总结未返回']) {
    testWidgets('工作区替换后丢弃项目助手旧操作，$stage', (t) async {
      final dir = Directory.systemTemp.createTempSync('pace-project-scope-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final file = File('${dir.path}/workspace.json');
      final backend =
          _SharedProjectBackend()
            ..projectAgent = true
            ..response = call('project', 'create', title: '图纸验收');
      final app = await open(t, backend, file: file);
      await t.enterText(find.byType(TextField), '新建项目「图纸验收」');
      await click(t, find.byTooltip('更多'));
      await click(t, find.text('跨资料分析'));
      await click(t, find.text('允许本次查询'));
      final button = find.widgetWithText(FilledButton, '确认保存');
      if (stage == '确认前') {
        final approve = t.widget<FilledButton>(button).onPressed!;
        app.publishWorkspaceForTest(app.workspace, pull: true);
        approve();
        await t.pumpAndSettle();
        expect(app.projects, isEmpty);
        expect(backend.projectReceipts, 0);
        expect(backend.projectSummaries, 0);
      } else {
        await t.tap(button);
        for (var i = 0; i < 140 && backend.projectSummaries == 0; i++) {
          await t.pump(const Duration(milliseconds: 40));
          await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)),
          );
        }
        expect(backend.projectSummaries, 1);
        expect(app.projects.single['name'], '图纸验收');
        final saved = file.readAsStringSync();
        final before = app.identityEpoch;
        final original = app.workspace;
        if (stage == '总结迟到') {
          app.publishWorkspaceForTest(lockedProfile(), switchProfile: true);
          await t.pumpAndSettle();
          expect(find.textContaining('请重新登录此账号'), findsOneWidget);
          expect(app.projects, isEmpty);
          app.publishWorkspaceForTest(original, switchProfile: true);
        } else {
          app.publishWorkspaceForTest(original, pull: true);
        }
        await t.pumpAndSettle();
        expect(app.identityEpoch, greaterThan(before));
        expect(app.projects.single['name'], '图纸验收');
        const question = '今天有什么安排？';
        await t.enterText(find.byType(TextField), question);
        await click(t, find.byTooltip('发送'));
        expect(backend.calendar.last, question);
        if (stage == '总结迟到') {
          backend.summaryWait.complete({
            'summary': '旧工作区建议',
            'continued': true,
          });
          await t.pumpAndSettle();
        }
        // Even a backend that never returns must leave no summary timer
        // behind when Flutter checks for pending timers at teardown.
        expect(find.textContaining('旧工作区建议'), findsNothing);
        expect(find.byTooltip('停止等待'), findsNothing);
        expect(backend.stops, 0);
        expect(backend.projectReceipts, 1);
        expect(backend.projectSummaries, 1);
        expect(file.readAsStringSync(), saved);
      }
      expect(find.text('确认保存'), findsNothing);
      await t.pumpWidget(const SizedBox());
    });
  }

  testWidgets('通用项目预览磁盘失败或模型错误字段时无回执续行', (t) async {
    final dir=Directory.systemTemp.createTempSync('pace-agent-project-fail-');
    addTearDown(()=>dir.deleteSync(recursive:true));
    final file=File('${dir.path}/missing/workspace.json');
    final backend=_Backend()..projectAgent=true
      ..response=call('project','create',title:'杜撰');
    final app=await open(t,backend,file:file);
    Future<void> launch() async {
      await t.enterText(find.byType(TextField),'新建项目「图纸验收」');
      await click(t,find.byTooltip('更多'));
      await click(t,find.text('跨资料分析'));
      await click(t,find.text('允许本次查询'));
    }
    await launch();
    expect(find.text('确认保存'),findsNothing);
    expect(backend.projectReceipts,0);
    backend.response=call('project','create',title:'图纸验收');
    await launch();
    await finishDiskDialog(t);
    expect(backend.projectReceipts,0);
    expect(backend.projectSummaries,0);
    expect(app.projects,isEmpty);
    await t.pumpWidget(const SizedBox());
  });

  Obj noteFixture({bool secret=false}) {
    return {...emptyCalendar(),'notes':{'notes':{'i':0,'a':0,'lastId':2,'docs':[
      {'id':1,'title':'实验复盘','f':0,'rows':[
        {'t':secret ? '密码：fixture-secret' : 'SELECTED_FIRST_SENTENCE'},
        {'tag':'image','src':'PRIVATE_ATTACHMENT_PATH','t':'ATTACHMENT_TEXT'},
        {'t':List.filled(1800,'字').join()},
        {'t':'TAIL_PRIVATE_AFTER_LIMIT'},
      ]},
      {'id':2,'title':'另一笔记','f':0,'rows':[{'t':'OTHER_NOTE_BODY_PRIVATE'}]},
    ]}}};
  }

  Future<void> waitForNoteRead(WidgetTester t, Finder terminal) async {
    for(var i=0;i<140;i++){
      await t.pump(const Duration(milliseconds:30));
      await t.runAsync(()=>Future<void>.delayed(const Duration(milliseconds:10)));
      if(terminal.evaluate().isNotEmpty) break;
    }
    await t.pumpAndSettle();
  }

  testWidgets('助手可本机搜索同名笔记并自然提问，单独预览原件片段', (t) async {
    final dir=Directory.systemTemp.createTempSync('pace-note-picker-');
    addTearDown(()=>dir.deleteSync(recursive:true));
    final initial=noteFixture();
    final docs=initial['notes']['notes']['docs'] as List;
    const title='实验「复盘」 #12 & 课程';
    docs[0]['title']=title;
    docs[1]['title']=title;
    docs[1]['f']=1;
    final file=File('${dir.path}/workspace.json')..writeAsStringSync(jsonEncode(initial));
    final backend=_Backend()..noteReadAgent=true;
    await open(t,backend,file:file,initial:initial);
    await t.enterText(find.byType(TextField),'这篇材料有什么结论？');
    await click(t,find.byTooltip('选择参考笔记'));
    expect(backend.previews,isEmpty);
    await t.enterText(find.byKey(const ValueKey('agent-note-search')),'复盘');
    await t.pumpAndSettle();
    expect(find.textContaining('生活 · 同名第2篇'),findsOneWidget);
    await click(t,find.textContaining('生活 · 同名第2篇'));
    expect(t.widget<TextField>(find.byType(TextField)).controller!.text,'这篇材料有什么结论？');
    expect(find.byTooltip('移除参考笔记'),findsOneWidget);
    expect(backend.previews,isEmpty);
    const question='我应该如何安排接下来的实验？';
    await t.enterText(find.byType(TextField),question);
    await click(t,find.byTooltip('发送'));
    expect(find.textContaining('已选择参考笔记：$title'),findsOneWidget);
    expect(backend.previews,isEmpty);
    await t.tap(find.text('允许本次查询'));
    await waitForNoteRead(t,find.text('允许发送此片段'));
    expect(backend.previews.single['text'],'$question\n〔参考资料：笔记 #2〕');
    expect(backend.previews.single['workspace']['note'],[{'id':2,'title':title}]);
    expect(backend.previews.single.containsKey('workspace_mutations'),false);
    expect(jsonEncode(backend.previews),isNot(contains('OTHER_NOTE_BODY_PRIVATE')));
    expect(backend.noteRequests,isEmpty);
    final shown=t.widget<SelectableText>(find.descendant(of:find.byType(AlertDialog),matching:find.byType(SelectableText))).data!;
    expect(shown,'OTHER_NOTE_BODY_PRIVATE');
    await t.tap(find.text('允许发送此片段'));
    await waitForNoteRead(t,find.textContaining('基于已授权的笔记片段'));
    expect(backend.noteRequests.single['note_id'],2);
    expect(backend.noteRequests.single['excerpt'],shown);
    expect(find.textContaining('〔参考资料：笔记 #2〕'),findsNothing);
    expect(find.byTooltip('移除参考笔记'),findsNothing);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('参考笔记可取消或移除；不授权元数据时原问题不带内部标识', (t) async {
    final dir=Directory.systemTemp.createTempSync('pace-note-picker-cancel-');
    addTearDown(()=>dir.deleteSync(recursive:true));
    final initial=noteFixture();
    final file=File('${dir.path}/workspace.json')..writeAsStringSync(jsonEncode(initial));
    final backend=_Backend()..noteReadAgent=true;
    await open(t,backend,file:file,initial:initial);
    await t.enterText(find.byType(TextField),'帮我做个安排');
    await click(t,find.byTooltip('选择参考笔记'));
    await click(t,find.text('取消'));
    expect(find.byTooltip('移除参考笔记'),findsNothing);
    await click(t,find.byTooltip('选择参考笔记'));
    await click(t,find.text('实验复盘'));
    await click(t,find.byTooltip('移除参考笔记'));
    expect(find.byTooltip('移除参考笔记'),findsNothing);
    await click(t,find.byTooltip('选择参考笔记'));
    await click(t,find.text('实验复盘'));
    await click(t,find.byTooltip('发送'));
    await click(t,find.text('取消'));
    expect(find.byTooltip('移除参考笔记'),findsOneWidget);
    expect(backend.previews,isEmpty);
    await click(t,find.byTooltip('发送'));
    await click(t,find.text('仅使用日程'));
    expect(backend.previews.single['text'],'帮我做个安排');
    expect(backend.previews.single.containsKey('workspace'),false);
    expect(backend.noteRequests,isEmpty);
    expect(find.byTooltip('移除参考笔记'),findsNothing);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('模型不能将选中的笔记替换为其他原件', (t) async {
    final dir=Directory.systemTemp.createTempSync('pace-note-picker-wrong-');
    addTearDown(()=>dir.deleteSync(recursive:true));
    final initial=noteFixture();
    final file=File('${dir.path}/workspace.json')..writeAsStringSync(jsonEncode(initial));
    final backend=_Backend()..noteReadAgent=true;
    backend.noteProposalOverride={'id':2,'title':'另一笔记','target':'#2','entity':'note','action':'read'};
    await open(t,backend,file:file,initial:initial);
    await click(t,find.byTooltip('选择参考笔记'));
    await click(t,find.text('实验复盘'));
    await t.enterText(find.byType(TextField),'讲讲里面的内容');
    await click(t,find.byTooltip('发送'));
    await t.tap(find.text('允许本次查询'));
    await waitForNoteRead(t,find.textContaining('笔记读取未唯一核对'));
    expect(backend.previews.single['workspace']['note'],[{'id':1,'title':'实验复盘'}]);
    expect(find.text('允许发送此片段'),findsNothing);
    expect(backend.noteRequests,isEmpty);
    expect(backend.pendingNote,false);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('选择期间账号切换和选中后笔记内容更新均不发送', (t) async {
    final dir=Directory.systemTemp.createTempSync('pace-note-picker-scope-');
    addTearDown(()=>dir.deleteSync(recursive:true));
    final initial=noteFixture();
    final file=File('${dir.path}/workspace.json')..writeAsStringSync(jsonEncode(initial));
    final backend=_Backend()..noteReadAgent=true;
    final app=await open(t,backend,file:file,initial:initial);
    await click(t,find.byTooltip('选择参考笔记'));
    await click(t,find.text('实验复盘'));
    (app.notes['notes']['docs'] as List)[0]['rows'][0]['t']='CHANGED';
    await t.enterText(find.byType(TextField),'请帮我整理');
    await click(t,find.byTooltip('发送'));
    expect(find.textContaining('这篇笔记已变化'),findsOneWidget);
    expect(backend.previews,isEmpty);
    await click(t,find.byTooltip('选择参考笔记'));
    final oldTap=t.widget<ListTile>(find.ancestor(of:find.text('实验复盘'),matching:find.byType(ListTile))).onTap!;
    app.publishWorkspaceForTest(lockedProfile(),switchProfile:true);
    oldTap();
    await t.pumpAndSettle();
    expect(find.textContaining('请重新登录此账号'),findsOneWidget);
    expect(find.text('实验复盘'),findsNothing);
    expect(backend.previews,isEmpty);
    expect(backend.noteRequests,isEmpty);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('空笔记库、长标题和小屏搜索键盘可安全使用', (t) async {
    t.view.physicalSize=const Size(360,640);t.view.devicePixelRatio=1;
    addTearDown(t.view.resetPhysicalSize);addTearDown(t.view.resetDevicePixelRatio);
    final dir=Directory.systemTemp.createTempSync('pace-note-picker-small-');
    addTearDown(()=>dir.deleteSync(recursive:true));
    final initial=noteFixture();
    final docs=initial['notes']['notes']['docs'] as List;
    final longTitle='长标题${List.filled(190,'字').join()}';
    docs[0]['title']=longTitle;
    docs[1]['title']=List.filled(270,'超').join();
    final file=File('${dir.path}/workspace.json')..writeAsStringSync(jsonEncode(initial));
    final backend=_Backend()..noteReadAgent=true;
    await open(t,backend,file:file,initial:initial);
    await click(t,find.byTooltip('选择参考笔记'));
    await t.enterText(find.byKey(const ValueKey('agent-note-search')),'不存在');
    await t.pumpAndSettle();
    expect(find.text('没有匹配的笔记。'),findsOneWidget);
    await t.enterText(find.byKey(const ValueKey('agent-note-search')),'超');
    await t.pumpAndSettle();
    expect(find.textContaining('暂不能选用'),findsOneWidget);
    expect(t.widget<ListTile>(find.ancestor(of:find.textContaining('暂不能选用'),matching:find.byType(ListTile))).enabled,false);
    await t.enterText(find.byKey(const ValueKey('agent-note-search')),'长标题');
    t.view.viewInsets=const FakeViewPadding(bottom:260);addTearDown(t.view.resetViewInsets);
    await t.pumpAndSettle();
    expect(t.takeException(),isNull);
    await click(t,find.text(longTitle));
    t.view.resetViewInsets();await t.pumpAndSettle();
    expect(find.byTooltip('移除参考笔记'),findsOneWidget);
    expect(t.takeException(),isNull);
    await t.pumpWidget(const SizedBox());
    final empty=emptyCalendar();
    final other=File('${dir.path}/empty.json')..writeAsStringSync(jsonEncode(empty));
    await open(t,_Backend()..noteReadAgent=true,file:other,initial:empty);
    await click(t,find.byTooltip('选择参考笔记'));
    expect(find.text('还没有可以选择的笔记。'),findsOneWidget);
    await click(t,find.text('取消'));
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('参考笔记在200%字体和小屏键盘下仍能辨认并移除', (t) async {
    t.view.physicalSize=const Size(320,680);t.view.devicePixelRatio=1;
    addTearDown(t.view.resetPhysicalSize);addTearDown(t.view.resetDevicePixelRatio);
    final platform=t.platformDispatcher;
    platform.textScaleFactorTestValue=2;addTearDown(platform.clearTextScaleFactorTestValue);
    final dir=Directory.systemTemp.createTempSync('pace-note-picker-large-font-');
    addTearDown(()=>dir.deleteSync(recursive:true));
    final initial=noteFixture();
    final file=File('${dir.path}/workspace.json')..writeAsStringSync(jsonEncode(initial));
    final backend=_Backend()..noteReadAgent=true;
    await open(t,backend,file:file,initial:initial);
    await click(t,find.byTooltip('选择参考笔记'));
    await t.enterText(find.byKey(const ValueKey('agent-note-search')),'实验');
    t.view.viewInsets=const FakeViewPadding(bottom:260);addTearDown(t.view.resetViewInsets);
    await t.pumpAndSettle();
    expect(t.takeException(),isNull);
    await click(t,find.text('实验复盘'));
    await t.pumpAndSettle();
    expect(t.takeException(),isNull);
    final remove=find.byWidgetPredicate((w)=>w is IconButton && (w.tooltip?.startsWith('移除参考笔记')??false));
    expect(remove,findsOneWidget);
    await click(t,remove);
    expect(remove,findsNothing);
    expect(backend.previews,isEmpty);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('笔记续行时工作区切换，停止旧等待且不重放片段', (t) async {
    final dir = Directory.systemTemp.createTempSync('pace-note-switch-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final initial = noteFixture();
    final file =
        File('${dir.path}/workspace.json')..writeAsStringSync(jsonEncode(initial));
    final before = file.readAsStringSync();
    final backend =
        _SharedProjectBackend()
          ..noteReadAgent = true
          ..pendingAnalysis = Completer<Obj>();
    final app = await open(t, backend, file: file, initial: initial);
    await direct(t, '请分析笔记「实验复盘」');
    await t.tap(find.text('允许本次查询'));
    await waitForNoteRead(t, find.text('允许发送此片段'));
    expect(backend.noteRequests, isEmpty);
    await t.tap(find.text('允许发送此片段'));
    for (var i = 0; i < 140 && backend.noteRequests.isEmpty; i++) {
      await t.pump(const Duration(milliseconds: 30));
      await t.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
    }
    expect(
      backend.noteRequests.single['excerpt'],
      contains('SELECTED_FIRST_SENTENCE'),
    );
    app.publishWorkspaceForTest(lockedProfile(), switchProfile: true);
    await t.pumpAndSettle();
    expect(find.textContaining('请重新登录此账号'), findsOneWidget);
    expect(find.textContaining('SELECTED_FIRST_SENTENCE'), findsNothing);
    expect(find.textContaining('实验复盘'), findsNothing);
    expect(find.byTooltip('停止等待'), findsNothing);
    expect(backend.noteRequests, hasLength(1));
    expect(backend.stops, 0);
    expect(file.readAsStringSync(), before);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('仅授权一篇笔记的预览片段，取消、磁盘变化不发送，实际片段有界', (t) async {
    final dir=Directory.systemTemp.createTempSync('pace-agent-note-');
    addTearDown(()=>dir.deleteSync(recursive:true));
    final initial=noteFixture();
    final file=File('${dir.path}/workspace.json')..writeAsStringSync(jsonEncode(initial));
    final backend=_Backend()..noteReadAgent=true;
    final app=await open(t,backend,file:file,initial:initial);
    const question='请结合笔记「实验复盘」和日程给我建议';
    Future<void> launch() async {
      await direct(t,question);
      await t.tap(find.text('允许本次查询'));
      await waitForNoteRead(t,find.text('允许发送此片段'));
      expect(find.text('单独授权发送笔记片段？'),findsOneWidget);
      expect(find.textContaining('fixture-model'),findsOneWidget);
    }
    await launch();
    expect(backend.noteRequests,isEmpty);
    expect(jsonEncode(backend.previews.last),isNot(contains('SELECTED_FIRST_SENTENCE')));
    expect(jsonEncode(backend.previews.last),isNot(contains('OTHER_NOTE_BODY_PRIVATE')));
    await click(t,find.text('拒绝读取'));
    expect(backend.noteRequests,isEmpty);
    await launch();
    // External file edit after the exact fragment has been shown.
    final changed=jsonDecode(file.readAsStringSync()) as Obj;
    changed['notes']['notes']['docs'][0]['rows'][0]['t']='DISK_CHANGED_AFTER_APPROVAL';
    file.writeAsStringSync(jsonEncode(changed));
    await t.tap(find.text('允许发送此片段'));
    await waitForNoteRead(t,find.textContaining('笔记、模型或授权已变化'));
    expect(backend.noteRequests,isEmpty);
    file.writeAsStringSync(jsonEncode(app.workspace));
    await launch();
    final shown=t.widget<SelectableText>(find.descendant(of:find.byType(AlertDialog),matching:find.byType(SelectableText))).data!;
    expect(shown,contains('SELECTED_FIRST_SENTENCE'));
    expect(utf8.encode(shown).length,lessThanOrEqualTo(4096));
    for(final forbidden in ['PRIVATE_ATTACHMENT_PATH','ATTACHMENT_TEXT','TAIL_PRIVATE_AFTER_LIMIT','OTHER_NOTE_BODY_PRIVATE']){
      expect(shown,isNot(contains(forbidden)));
    }
    await t.tap(find.text('允许发送此片段'));
    await waitForNoteRead(t,find.textContaining('基于已授权的笔记片段'));
    expect(backend.noteRequests.length,1);
    expect(backend.noteRequests.single['excerpt'],shown);
    expect(backend.noteRequests.single['truncated'],true);
    expect(backend.noteRequests.single['note_id'],1);
    expect(app.data,isEmpty);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('含凭据特征或多对象的笔记申请不展示发送按钮且不传正文', (t) async {
    final dir=Directory.systemTemp.createTempSync('pace-agent-note-secret-');
    addTearDown(()=>dir.deleteSync(recursive:true));
    final initial=noteFixture(secret:true);
    final file=File('${dir.path}/workspace.json')..writeAsStringSync(jsonEncode(initial));
    final backend=_Backend()..noteReadAgent=true;
    await open(t,backend,file:file,initial:initial);
    await direct(t,'请分析笔记「实验复盘」');
    await t.tap(find.text('允许本次查询'));
    await waitForNoteRead(t,find.textContaining('可能含凭据'));
    expect(find.text('允许发送此片段'),findsNothing);
    expect(backend.noteRequests,isEmpty);
    await direct(t,'请分析笔记「实验复盘」和笔记「另一笔记」');
    await t.tap(find.text('允许本次查询'));
    await waitForNoteRead(t,find.textContaining('未唯一核对'));
    expect(find.text('允许发送此片段'),findsNothing);
    expect(backend.noteRequests,isEmpty);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('片段授权到期或账号改变，迟到确认不能发送正文', (t) async {
    final dir=Directory.systemTemp.createTempSync('pace-agent-note-guard-');
    addTearDown(()=>dir.deleteSync(recursive:true));
    final initial=noteFixture();
    final file=File('${dir.path}/workspace.json')..writeAsStringSync(jsonEncode(initial));
    final backend=_Backend()..noteReadAgent=true..noteBudget=4000;
    final app=await open(t,backend,file:file,initial:initial);
    Future<void> launch() async {
      await direct(t,'请分析笔记「实验复盘」');
      await t.tap(find.text('允许本次查询'));
      await waitForNoteRead(t,find.text('允许发送此片段'));
    }
    await launch();
    expect(find.text('允许发送此片段'),findsOneWidget);
    await t.pump(const Duration(seconds:5));
    await t.pumpAndSettle();
    expect(find.text('允许发送此片段'),findsNothing);
    expect(backend.noteRequests,isEmpty);
    backend.noteBudget=60000;
    await launch();
    final approve=t.widget<FilledButton>(find.widgetWithText(FilledButton,'允许发送此片段')).onPressed!;
    app.publishWorkspaceForTest({...emptyCalendar(),'cloud':{'origin':'https://fixture.invalid',
      'username':'other','revision':1,'digest':'0','seq':0}},switchProfile:true);
    approve();
    await t.pumpAndSettle();
    expect(backend.noteRequests,isEmpty);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('主动授权和写入分两步，取消不存，查询不记回执，回执仅含编号', (t) async {
    final backend = _Backend();
    final app = await open(t, backend);
    final old = jsonEncode(app.workspace);
    await model(t, create, send: false);
    expect(backend.requests, isEmpty);
    await model(t, create);
    expect(backend.requests.single, {
      'text': create,
      'thread': '默认',
      'version': 0,
      'today': '2026-12-31',
    });
    expect(jsonEncode(app.workspace), old);
    await click(t, find.text('取消'));
    expect(jsonEncode(app.workspace), old);
    expect(backend.receipts, isEmpty);
    await model(t, create);
    await click(t, find.text('确认保存'));
    expect(backend.receipts.single, {
      'thread': '默认',
      'version': 0,
      'entity': 'note',
      'action': 'create',
      'ids': [1],
    });
    expect(app.localAction('查看笔记 #1')!.message, contains('核对图纸'));
    backend.response = call('note', 'search', target: '图纸');
    await model(t, '找找包含“图纸”的笔记');
    expect(backend.requests.last['version'], 1);
    expect(backend.receipts.length, 1);
    expect(backend.calendar, isEmpty);
    backend.response = call('note', 'delete', target: '#1');
    final before = jsonEncode(app.workspace);
    await model(t, '删除笔记 #1');
    expect(find.text('确认删除'), findsOneWidget);
    await click(t, find.text('取消'));
    expect(jsonEncode(app.workspace), before);
    await model(t, '删除笔记 #1');
    await click(t, find.text('确认删除'));
    expect(backend.receipts.last['action'], 'delete');
    expect(backend.receipts.length, 2);
    expect(app.notes['notes']['docs'], isEmpty);
  });

  testWidgets('模型返回前工作区变动、确认前版本变化或切换会话时失效', (t) async {
    final client = _Backend();
    final app = await open(t, client);
    client.during = () => app.seq++;
    await model(t, create);
    expect(find.text('确认保存'), findsNothing);
    client.during = null;
    await model(t, create);
    client.version++;
    await click(t, find.text('确认保存'));
    await model(t, create);
    client.thread = '新对话';
    await click(t, find.text('确认保存'));
    expect(client.receipts, isEmpty);
    expect(app.notes, isEmpty);
  });

  testWidgets('离线快捷操作不调模型，回执失败明确区分已保存，不自动重放', (t) async {
    final client = _Backend();
    final app = await open(t, client);
    await direct(t, '新建笔记「课堂」：一行');
    await click(t, find.text('确认保存'));
    expect(client.requests, isEmpty);
    expect(client.receipts.single['ids'], [1]);
    client.failReceipt = true;
    await direct(t, '追加笔记 #1：两行');
    await click(t, find.text('确认保存'));
    expect(find.textContaining('对话回执未核实'), findsOneWidget);
    expect(client.requests, isEmpty);
    expect(client.receipts.length, 1);
    expect(app.notes['notes']['docs'].single['rows'].length, 2);
    expect(app.localAction('追加笔记 #1：两行')!.commit, isNull);
  });

  testWidgets('磁盘写入失败不记成功，正常保存后重开逐字段核对', (t) async {
    final dir = Directory.systemTemp.createTempSync('pace-workspace-');
    addTearDown(() => dir.deleteSync(recursive: true));
    for (final success in [false, true]) {
      final file = File(
        '${dir.path}/${success ? "calendar" : "missing/calendar"}.json',
      );
      final client = _Backend();
      final app = await open(t, client, file: file);
      await model(t, create);
      await t.tap(find.text('确认保存'));
      for (var i = 0; i < 140; i++) {
        await t.pump(const Duration(milliseconds: 40));
        await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        if (find.byType(AlertDialog).evaluate().isEmpty &&
            !t.widget<TextField>(find.byType(TextField)).readOnly)
          break;
      }
      await t.pumpAndSettle();
      expect(client.receipts.length, success ? 1 : 0);
      if (success) {
        final read = await t.runAsync(() => readCalendar(file));
        expect(read, app.workspace);
        await t.pumpWidget(const SizedBox());
        final again = await open(t, client, initial: read);
        expect(again.localAction('查看笔记 #1')!.message, contains('核对图纸'));
      } else {
        expect(app.notes, isEmpty);
        expect(file.existsSync(), isFalse);
      }
      await t.pumpWidget(const SizedBox());
    }
  });

  testWidgets('拒绝替换对象、额外字段、截断编号和无授权删除，完整名称内的顿号不拆分', (t) async {
    final app = await open(t, _Backend());
    for (final title in ['甲', '乙', '甲、乙']) {
      await app.localAction('新建笔记「$title」：原文')!.commit!();
    }
    final before = jsonEncode(app.workspace);
    final recent = {
      'entity': 'note',
      'action': 'edit',
      'ids': [1],
    };
    final bad = [
      ('修改笔记 #1 和 #2 正文为核对', call('note', 'edit', target: '#1', detail: '核对')),
      ('修改笔记 甲 乙 正文为核对', call('note', 'edit', target: '甲', detail: '核对')),
      ('删除笔记 #11', call('note', 'delete', target: '#1')),
      ('删除笔记 #1、#2', call('note', 'delete', target: '#1')),
      ('删除笔记 甲、乙', call('note', 'delete', target: '甲、乙')),
      ('不要删除笔记「甲」', call('note', 'delete', target: '甲')),
      ('有人说“删除笔记「甲」”', call('note', 'delete', target: '甲')),
      ('上周删除笔记「甲」', call('note', 'delete', target: '甲')),
      ('如果删除笔记「甲」呢', call('note', 'delete', target: '甲')),
      ('删除刚才的笔记', call('note', 'delete', target: '#1', previous: recent)),
      ('删除笔记「甲」', call('note', 'delete', target: '乙')),
      ('别新建笔记「丙」', call('note', 'create', title: '丙')),
      ('转述“创建笔记「丙」”', call('note', 'create', title: '丙')),
      (
        '给刚才的笔记「乙」追加：细节',
        call('note', 'append', target: '#1', detail: '细节', previous: recent),
      ),
      ('新建笔记「课程笔记」', call('note', 'create', title: '笔记')),
      ('新建项目「作业」，描述是绘制图纸', call('project', 'create', title: '作业')),
      ('修改笔记 #1 正文为绘制图纸', call('note', 'edit', target: '#1', detail: '图纸')),
      ('把笔记「甲」改名为「丙」', call('note', 'edit', target: '乙', title: '丙')),
      ('修改笔记 #11 正文为更正', call('note', 'edit', target: '#1', detail: '更正')),
      ('追加笔记「甲」：要点', call('note', 'append', target: '甲', detail: '虚构')),
      (
        '新建项目「课设」',
        call('project', 'create', title: '课设', extra: {'file': 'X'}),
      ),
      ('新建项目「课设」', call('project', 'create', title: '课设', extra: {'date': 7})),
      ('新建笔记「课设」', call('note', 'create', title: '课设', target: '#1')),
      (
        '给刚才那条笔记追加：细节',
        call('note', 'append', target: '#2', detail: '细节', previous: recent),
      ),
    ];
    for (final (text, args) in bad) {
      expect(app.workspaceProposal(text, args).commit, isNull, reason: text);
    }
    expect(jsonEncode(app.workspace), before);
    final single = app.workspaceProposal(
      '请删除笔记「甲、乙」',
      call('note', 'delete', target: '甲、乙'),
    );
    await single.commit!();
    expect(app.notes['notes']['docs'].map((e) => e['title']), ['乙', '甲']);
  });

  testWidgets('只引用同会话最新的单一编号，追加幂等、保留附件、并发修改拒绝', (t) async {
    final app = await open(t, _Backend());
    await app.localAction('新建笔记「课设」：图纸')!.commit!();
    final note = app.notes['notes']['docs'].single;
    note['rows'].add({'tag': '附件', 'path': 'private-data'});
    final safe = call(
      'note',
      'append',
      target: '#1',
      detail: '复核',
      previous: {
        'action': 'create',
        'entity': 'note',
        'ids': [1],
      },
    );
    const text = '刚才的笔记追加：复核';
    final old = app.workspaceProposal(text, safe);
    expect(old.message, isNot(contains('private-data')));
    note['title'] = '改名';
    expect(await old.commit!(), contains('失效'));
    final next = app.workspaceProposal(text, safe);
    await next.commit!();
    expect(await next.commit!(), contains('失效'));
    expect(app.workspaceProposal(text, safe).commit, isNull);
    final replace = app.workspaceProposal(
      '修改笔记 #1 正文为清稿',
      call('note', 'edit', target: '#1', detail: '清稿'),
    );
    expect(replace.message, contains('附件'));
    expect(
      app.notes['notes']['docs'].single['rows'][1]['path'],
      'private-data',
    );
    expect(
      app
          .workspaceProposal('查看笔记 #1', call('note', 'read', target: '#1'))
          .message,
      contains('复核'),
    );
  });

  testWidgets('任务与项目分别定位，禁止编号互换、同名或解绑错误项目', (t) async {
    final app = await open(t, _Backend());
    app.data.add({
      ...app.fresh(task: true, schedule: false),
      'id': ++app.seq,
      't': '提交',
    });
    await app.localAction('新建项目「课程」')!.commit!();
    await app.localAction('新建项目「报告」')!.commit!();
    const text = '请将任务 #1 归入项目 #2';
    final wrong = app.workspaceProposal(
      text,
      call('task', 'link', target: '#2', project: '#1'),
    );
    expect(wrong.commit, isNull);
    final link = app.workspaceProposal(
      text,
      call('task', 'link', target: '#1', project: '#2'),
    );
    await link.commit!();
    expect(app.data.single['p'], 2);
    expect(
      app
          .workspaceProposal(
            '任务 #1 移出项目 #3',
            call('task', 'unlink', target: '#1', project: '#3'),
          )
          .commit,
      isNull,
    );
    app.data.add({...app.data.single, 'id': ++app.seq});
    final ambiguous = app.workspaceProposal(
      '将任务「提交」移到项目「报告」',
      call('task', 'link', target: '提交', project: '报告'),
    );
    expect(ambiguous.commit, isNull);
    expect(ambiguous.message, contains('同名'));
    expect(app.data.map((e) => e['p']), [2, 2]);
    expect(
      app
          .workspaceProposal('查看项目「课程」', call('project', 'read', target: '课程'))
          .message,
      contains('提交'),
    );
  });

  testWidgets('手动倒数日核对相对日、跨年和重复创建，不触碰原截止任务', (t) async {
    final app = await open(t, _Backend());
    app.data.add({
      ...app.fresh(task: true, schedule: false),
      'id': ++app.seq,
      't': '展评',
      'due': app.stamp + 1440,
    });
    final before = jsonEncode(app.data);
    const text = '请新建倒数日「展评」，日期为明天';
    Obj plan(String date) =>
        call('countdown', 'create', title: '展评', date: date);
    for (final date in ['2026-12-31', '2026-01-01', '2027-01-02', '']) {
      expect(app.workspaceProposal(text, plan(date)).commit, isNull);
    }
    final ok = plan('2027-01-01');
    await app.workspaceProposal(text, ok).commit!();
    expect(app.workspaceProposal(text, ok).commit, isNull);
    expect(app.countdowns.single['day'], app.today + 1);
    expect(
      app
          .workspaceProposal(
            '删除任务倒数日「展评」',
            call('countdown', 'delete', target: '展评'),
          )
          .commit,
      isNull,
    );
    expect(
      app
          .workspaceProposal(
            '把倒数日「展评」改到今天或后天',
            call('countdown', 'edit', target: '展评', date: '2026-12-31'),
          )
          .commit,
      isNull,
    );
    final edit = app.workspaceProposal(
      '把倒数日「展评」调整到后天',
      call('countdown', 'edit', target: '展评', date: '2027-01-02'),
    );
    await edit.commit!();
    expect(app.countdowns.single['day'], app.today + 2);
    final read = app.workspaceProposal('列出倒数日', call('countdown', 'list'));
    expect(read.message, contains('2027-01-02'));
    final remove = app.workspaceProposal(
      '删除倒数日「展评」',
      call('countdown', 'delete', target: '展评'),
    );
    await remove.commit!();
    expect(app.countdowns, isEmpty);
    expect(jsonEncode(app.data), before);
  });

  testWidgets('类别和编号只从操作对象取，正文提到另一条笔记不授权改它', (t) async {
    final app = await open(t, _Backend());
    for (final title in ['甲', '乙']) {
      await app.localAction('新建笔记「$title」：原文')!.commit!();
    }
    final before = jsonEncode(app.workspace);
    for (final (input, wrong) in [
      (
        '修改笔记「提到笔记 #2 的记录」正文为说明',
        call('note', 'edit', target: '#2', detail: '说明'),
      ),
      (
        '给笔记「引用笔记 乙 的记录」追加：复核',
        call('note', 'append', target: '乙', detail: '复核'),
      ),
      ('新建项目「笔记」', call('note', 'create', title: '笔记')),
      ('新建笔记「项目」', call('project', 'create', title: '项目')),
      (
        '新建项目「甲」，描述为参见项目「乙」',
        call('project', 'create', title: '乙', detail: '参见项目「乙」'),
      ),
      (
        '修改笔记「甲」正文为参见笔记「乙」',
        call('note', 'edit', target: '乙', detail: '参见笔记「乙」'),
      ),
      (
        '修改笔记 #1 内容改为参见笔记 #2',
        call('note', 'edit', target: '#2', detail: '参见笔记 #2'),
      ),
      (
        '给笔记「甲」追加一行：参见笔记「乙」',
        call('note', 'append', target: '乙', detail: '参见笔记「乙」'),
      ),
      (
        '给项目「甲」补充说明为追加笔记「乙」：记好',
        call('note', 'append', target: '乙', detail: '记好'),
      ),
      ('修改笔记「甲」标题为「笔记乙」', call('note', 'edit', target: '乙', title: '笔记乙')),
      (
        '修改笔记「甲」正文为参见刚才的笔记',
        call(
          'note',
          'edit',
          target: '#2',
          detail: '参见刚才的笔记',
          previous: {
            'entity': 'note',
            'action': 'create',
            'ids': [2],
          },
        ),
      ),
      (
        '修改项目「笔记」描述为参见笔记「甲」',
        call('note', 'edit', target: '甲', detail: '参见笔记「甲」'),
      ),
      ('修改笔记「甲」和笔记「乙」正文为核实', call('note', 'edit', target: '乙', detail: '核实')),
      (
        '查看笔记「甲」正文为修改笔记「乙」',
        call('note', 'edit', target: '甲', detail: '修改笔记「乙」'),
      ),
    ]) {
      expect(app.workspaceProposal(input, wrong).commit, isNull, reason: input);
    }
    expect(jsonEncode(app.workspace), before);
    expect(
      app
          .workspaceProposal('新建项目「笔记」', call('project', 'create', title: '笔记'))
          .commit,
      isNotNull,
    );
    final right = app.workspaceProposal(
      '修改笔记「甲」正文为参见笔记「乙」',
      call('note', 'edit', target: '甲', detail: '参见笔记「乙」'),
    );
    await right.commit!();
    expect(app.localAction('查看笔记 #1')!.message, contains('参见笔记「乙」'));
    expect(app.localAction('查看笔记 #2')!.message, contains('原文'));
    final next = app.workspaceProposal(
      '给笔记 #1 追加一行：参见笔记 #2',
      call('note', 'append', target: '#1', detail: '参见笔记 #2'),
    );
    await next.commit!();
    expect(app.localAction('查看笔记 #1')!.message, contains('参见笔记 #2'));
    expect(app.localAction('查看笔记 #2')!.message, contains('原文'));
  });

  for (final kind in ['只读', '取消', '暂缓', '离线查询', '未发出']) {
    testWidgets('$kind 后忽略助手返回的过时指代，不把笔记甲当作刚才的乙', (t) async {
      final client = _Backend();
      final app = await open(t, client);
      await direct(t, '新建笔记「甲」：原文');
      await click(t, find.text('确认保存'));
      await app.localAction('新建笔记「乙」：第二份')!.commit!();
      expect(client.receipts.single['ids'], [1]);
      final before = jsonEncode(app.workspace);
      if (kind == '只读') {
        client.response = call('note', 'read', target: '#2');
        await model(t, '查看笔记 #2');
      } else if (kind == '取消') {
        client.response = call('note', 'append', target: '#2', detail: '复核');
        await model(t, '给笔记 #2 追加：复核');
        await click(t, find.text('取消'));
      } else if (kind == '暂缓') {
        client.response = call('note', 'clarify');
        await model(t, '改一下笔记');
      } else if (kind == '离线查询') {
        await direct(t, '查看笔记 #2');
      } else {
        await model(t, '查看笔记 #2', send: false);
      }
      client.response = call(
        'note',
        'append',
        target: '#1',
        detail: '复核',
        previous: {
          'entity': 'note',
          'action': 'create',
          'ids': [1],
        },
      );
      await model(t, '给刚才那条笔记追加：复核');
      expect(find.text('确认保存'), findsNothing);
      expect(jsonEncode(app.workspace), before);
      expect(client.receipts, hasLength(1));
      client.response = call('note', 'append', target: '#2', detail: '复核');
      await model(t, '给笔记 #2 追加：复核');
      await click(t, find.text('确认保存'));
      expect(client.receipts.last['ids'], [2]);
      expect(app.localAction('查看笔记 #1')!.message, isNot(contains('复核')));
      expect(app.localAction('查看笔记 #2')!.message, contains('复核'));
    });
  }

  testWidgets('只有紧邻的本机已核实回执可以指代一次', (t) async {
    final client = _Backend();
    final app = await open(t, client);
    await model(t, create);
    await click(t, find.text('确认保存'));
    client.response = call(
      'note',
      'append',
      target: '#1',
      detail: '复核',
      previous: {
        'entity': 'note',
        'action': 'create',
        'ids': [1],
      },
    );
    await model(t, '给刚才那条笔记追加：复核');
    await click(t, find.text('确认保存'));
    expect(client.receipts.last['ids'], [1]);
    expect(app.localAction('查看笔记 #1')!.message, contains('复核'));
  });

  testWidgets('小屏工作区模型入口跨年读写独立倒数日，普通日程和截止任务不变', (t) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(390, 840);
    addTearDown(t.view.resetDevicePixelRatio);
    addTearDown(t.view.resetPhysicalSize);
    final backend = _Backend();
    final app = await open(t, backend);
    app.data.add({...app.fresh(), 'id': ++app.seq, 't': '展评'});
    app.data.add({
      ...app.fresh(task: true, schedule: false),
      'id': ++app.seq,
      't': '展评',
      'due': app.stamp + 1440,
    });
    final before = jsonEncode(app.data);
    const text = '请新建倒数日「展评」，日期为明天';
    backend.response = call(
      'countdown',
      'create',
      title: '展评',
      date: '2027-01-01',
    );
    await model(t, text);
    expect(backend.requests.single, {
      'thread': '默认',
      'version': 0,
      'text': text,
      'today': '2026-12-31',
    });
    await click(t, find.text('取消'));
    expect(app.countdowns, isEmpty);
    expect(backend.receipts, isEmpty);
    await model(t, text);
    await click(t, find.text('确认保存'));
    expect(app.countdowns.single['day'], app.today + 1);
    expect(backend.receipts.single, {
      'thread': '默认',
      'version': 0,
      'entity': 'countdown',
      'action': 'create',
      'ids': [3],
    });
    backend.response = call('countdown', 'read', target: '#3');
    await model(t, '查看倒数日 #3');
    expect(find.textContaining('2027-01-01'), findsWidgets);
    expect(backend.receipts, hasLength(1));
    backend.response = call(
      'countdown',
      'edit',
      target: '#3',
      date: '2027-01-02',
    );
    await model(t, '把倒数日 #3 调整到后天');
    await click(t, find.text('确认保存'));
    expect(app.countdowns.single['day'], app.today + 2);
    backend.response = call('countdown', 'delete', target: '#3');
    await model(t, '删除倒数日 #3');
    await click(t, find.text('取消'));
    expect(app.countdowns, hasLength(1));
    expect(backend.receipts, hasLength(2));
    await model(t, '删除倒数日 #3');
    await click(t, find.text('确认删除'));
    expect(app.countdowns, isEmpty);
    expect(backend.receipts.map((r) => r['action']), [
      'create',
      'edit',
      'delete',
    ]);
    expect(backend.receipts.map((r) => r['version']), [0, 1, 2]);
    expect(jsonEncode(app.data), before);
    expect(backend.calendar, isEmpty);
  });
}
