import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';

Future<PaceState> openNotes(
  WidgetTester t, {
  Size size = const Size(1100, 800),
  double scale = 1,
}) async {
  t.view.devicePixelRatio = 1;
  t.view.physicalSize = size;
  t.platformDispatcher.textScaleFactorTestValue = scale;
  addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
  addTearDown(t.view.resetPhysicalSize);
  addTearDown(t.view.resetDevicePixelRatio);
  addTearDown(t.view.resetViewInsets);
  final seed = emptyCalendar();
  seed['notes'] = {
    'notes': {
      'i': 0,
      'a': 0,
      'docs': <Obj>[
        {
          'title': '展板配色',
          'f': 1,
          'rows': <Obj>[
            {'t': '记录备选方案'},
          ],
        },
        {
          'title': '设备清单',
          'f': 0,
          'rows': <Obj>[
            {'t': '演示器材'},
            {'t': 'HDMI 转接头 · B17', 'k': 'c', 'ok': true},
          ],
        },
        {
          'title': '设备清单',
          'f': 2,
          'rows': <Obj>[
            {'t': '投影仪 · B15'},
          ],
        },
        {
          'title': '',
          'f': 1,
          'rows': <Obj>[
            {'t': '无标题时看第一行'},
            {'t': '草图 · A21'},
          ],
        },
        {
          'title': '图册',
          'f': 2,
          'rows': <Obj>[
            {'t': '附件'},
            {'tag': 'audio', 'src': 'internal-placeholder-B18'},
          ],
        },
      ],
    },
  };
  await t.pumpWidget(
    PaceApp(initial: seed, time: () => DateTime(2026, 12, 24, 14)),
  );
  final state = t.state<PaceState>(find.byType(PaceHome));
  state.showPage(2);
  await t.pumpAndSettle();
  return state;
}

final search = find.byKey(const ValueKey('find-note'));
Future<void> showDrawer(WidgetTester t) async {
  await t.tap(find.byTooltip('文件夹'));
  await t.pumpAndSettle();
  expect(search.hitTestable(), findsOneWidget);
}

Future<void> query(WidgetTester t, String term) async {
  await t.enterText(search, term);
  await t.pumpAndSettle();
}

void main() {
  testWidgets('按标题跨目录查找同名项，正文片段区分并打开原笔记', (t) async {
    final app = await openNotes(t);
    final before = jsonEncode(app.notes['notes']['docs']);
    await showDrawer(t);
    await query(t, ' 设备清单 ');
    expect(find.text('设备清单'), findsNWidgets(2));
    expect(find.text('工作 · 演示器材'), findsOneWidget);
    expect(find.text('随手记 · 投影仪 · B15'), findsOneWidget);
    expect(find.text('新建笔记'), findsNothing);
    expect(find.text('将当前笔记移入此处'), findsNothing);
    await t.tap(find.text('随手记 · 投影仪 · B15'));
    await t.pumpAndSettle();
    expect(search, findsNothing);
    expect(app.notes['notes']['i'], 2);
    expect(find.text('投影仪 · B15'), findsOneWidget);
    expect(jsonEncode(app.notes['notes']['docs']), before);
    await showDrawer(t);
    expect(t.widget<TextField>(search).controller!.text, isEmpty);
    expect(find.text('设备清单'), findsNWidgets(2));
    await t.pumpWidget(const SizedBox());
  });
  testWidgets('按正文查找忽略大小写，清空、无匹配和关闭不改工作区，不搜索附件路径', (t) async {
    final app = await openNotes(t);
    final before = jsonEncode(app.workspace);
    await showDrawer(t);
    await query(t, 'A21');
    expect(find.text('无标题时看第一行'), findsOneWidget);
    expect(find.text('生活 · 草图 · A21'), findsOneWidget);
    await query(t, 'B18');
    expect(find.text('没有匹配的笔记'), findsOneWidget);
    await t.tap(find.byTooltip('清空搜索'));
    await t.pumpAndSettle();
    expect(find.text('新建笔记'), findsOneWidget);
    expect(find.text('无标题时看第一行'), findsOneWidget);
    await query(t, 'hdmi');
    expect(find.text('工作 · HDMI 转接头 · B17'), findsOneWidget);
    expect(find.text('设备清单'), findsOneWidget);
    await t.tap(find.byTooltip('关闭文件夹'));
    await t.pumpAndSettle();
    expect(jsonEncode(app.workspace), before);
    await t.pumpWidget(const SizedBox());
  });
  testWidgets('临时空白草稿移除后按原对象打开，搜索不截断长段落的命中部分', (t) async {
    final app = await openNotes(t);
    final docs = app.notes['notes']['docs'] as List;
    final item = docs[2] as Obj;
    (item['rows'] as List).add(<String, dynamic>{
      't': '准备材料📝' * 40 + '配件编号Z82',
    });
    final before = jsonEncode(docs);
    await t.tap(find.byTooltip('新建笔记'));
    await t.pumpAndSettle();
    expect(docs.length, 6);
    await showDrawer(t);
    await query(t, 'z82');
    final hit = find.textContaining('配件编号Z82');
    expect(hit, findsOneWidget);
    expect(t.widget<Text>(hit).data!.length, lessThan(45));
    await t.tap(hit);
    await t.pumpAndSettle();
    expect(docs[app.notes['notes']['i']], same(item));
    expect(jsonEncode(docs), before);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('短窗口中原有的项目、日程、关联当天入口仍可滚动到达', (t) async {
    await openNotes(t, size: const Size(896, 205));
    for (final label in ['移入项目', '加入日程', '查看当日']) {
      final entry = find.text(label);
      await t.ensureVisible(entry);
      await t.pumpAndSettle();
      expect(entry.hitTestable(), findsOneWidget);
    }
    await t.pumpWidget(const SizedBox());
  });

  for (final spec in [
    (const Size(320, 640), 300.0, 2.0),
    (const Size(568, 320), 156.0, 1.0),
    (const Size(896, 414), 230.0, 1.0),
  ]) {
    testWidgets('笔记查找在 ${spec.$1} 大字号或软键盘下可以打开正文命中项', (t) async {
      final app = await openNotes(t, size: spec.$1, scale: spec.$3);
      await showDrawer(t);
      t.view.viewInsets = FakeViewPadding(bottom: spec.$2);
      await query(t, 'b17');
      final hit = find.text('工作 · HDMI 转接头 · B17');
      await t.ensureVisible(hit);
      await t.pumpAndSettle();
      expect(hit.hitTestable(), findsOneWidget);
      await t.tap(hit);
      t.view.resetViewInsets();
      await t.pumpAndSettle();
      expect(app.notes['notes']['i'], 1);
      expect(find.text('HDMI 转接头 · B17'), findsOneWidget);
      expect(app.notes['notes']['docs'][1]['rows'][1]['ok'], true);
      expect(find.text('移入项目'), findsOneWidget);
      expect(find.text('加入日程'), findsOneWidget);
      await t.pumpWidget(const SizedBox());
    });
  }
  testWidgets('保存原任务反馈更新，首次保存仍反馈加入任务列表', (t) async {
    final app = await openNotes(t);
    app.showPage(1);
    await t.pumpAndSettle();
    final fresh = {
      ...app.fresh(task: true, schedule: false),
      't': '核对图册',
      'due': app.today * 1440 + 900,
      'rem': 90,
    };
    for (final edit in [false, true]) {
      app.edit(edit ? app.data.single : fresh);
      await t.pumpAndSettle();
      await t.tap(find.text('保存').last);
      await t.pumpAndSettle();
      expect(app.data.length, 1);
      expect(app.data.single['rem'], 90);
      expect(find.text(edit ? '已更新任务' : '已加入任务列表'), findsOneWidget);
      await t.pump(const Duration(seconds: 6));
      await t.pumpAndSettle();
    }
    await t.pumpWidget(const SizedBox());
  });
}
