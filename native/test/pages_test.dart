import 'dart:convert';
import 'package:flutter/material.dart';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late String sampleJson;
  setUpAll(() async {
    sampleJson = File('test/fixtures/sample.json').readAsStringSync();
  });
  Future<PaceState> open(WidgetTester tester) async {
    final sample = jsonDecode(sampleJson);
    await tester.pumpWidget(
      PaceApp(initial: sample, time: () => DateTime(2026, 12, 23, 10, 50)),
    );
    await tester.pumpAndSettle();
    return tester.state<PaceState>(find.byType(PaceHome));
  }

  testWidgets('项目页切换项目线和新建子项目', (tester) async {
    final state = await open(tester);
    state.page = 1;
    state.changed();
    await tester.pumpAndSettle();
    expect(find.text('项目'), findsWidgets);
    expect(find.text('课程答辩'), findsWidgets);
    final project = state.projects.firstWhere((p) => p['name'] == '课程答辩');
    final before = project['visible'];
    await tester.tap(find.byIcon(Icons.visibility_outlined).first);
    await tester.pumpAndSettle();
    expect(project['visible'], isNot(before));
    await tester.ensureVisible(find.text('＋ 子项目').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('＋ 子项目').first);
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).last, '测试子项目');
    await tester.tap(find.text('创建'));
    await tester.pumpAndSettle();
    expect(project['groups'], contains('测试子项目'));
  });

  testWidgets('四象限列出任务并可打开详情', (tester) async {
    final state = await open(tester);
    state.page = 3;
    state.changed();
    await tester.pumpAndSettle();
    expect(find.text('重要且紧急'), findsOneWidget);
    expect(find.text('不重要不紧急'), findsOneWidget);
    await tester.tap(find.textContaining('全部任务').first);
    await tester.pumpAndSettle();
    expect(find.text('待办任务'), findsOneWidget);
    final task = state.data.firstWhere(
      (item) => item['task'] == true && item['done'] != true,
    );
    expect(find.text(task['t'] as String), findsWidgets);
  });

  testWidgets('笔记可编辑、新建和通过文件夹切回', (tester) async {
    final state = await open(tester);
    state.page = 2;
    state.changed();
    await tester.pumpAndSettle();
    expect(find.text('笔记'), findsWidgets);
    await tester.tap(find.byTooltip('新建笔记'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextFormField).first, '复习笔记');
    await tester.pumpAndSettle();
    expect((state.notes['notes']['docs'] as List).first['title'], '复习笔记');
    await tester.enterText(find.byType(TextFormField).last, '第一行\n第二行');
    await tester.pumpAndSettle();
    final rows = (state.notes['notes']['docs'] as List).first['rows'] as List;
    expect(rows.map((r) => r['t']).toList(), ['第一行', '第二行']);
    await tester.tap(find.byTooltip('待办'));
    await tester.pumpAndSettle();
    expect(rows.last['k'], 'c');
    await tester.tap(find.byType(Checkbox).last);
    await tester.pumpAndSettle();
    expect(rows.last['ok'], isTrue);
    await tester.tap(find.byTooltip('文件夹'));
    await tester.pumpAndSettle();
    expect(find.text('复习笔记'), findsWidgets);
  });
}
