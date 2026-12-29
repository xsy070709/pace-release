import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';

class _MockCalendarAssistant implements AssistantClient {
  int previews = 0;
  String thread = '合成对话';
  bool proposeDeletion = false;

  @override
  Future<Obj> request(String op, Obj body) async {
    if (op == 'provider_get') return {'provider': 'custom'};
    if (op == 'assistant_state') {
      return {
        'current': thread,
        'conversations': [thread],
        'messages': [],
        'memories': [],
      };
    }
    expect(op, 'assistant_preview');
    previews++;
    final text = body['text'] as String;
    if (text == '合成失败') throw const FormatException('旧轮的合成错误');
    final events = List<Obj>.from(body['events']);
    return {
      'rows': [
        if (proposeDeletion)
          {'id': 0, 'kind': 'delete', 'before': events.first, 'after': null},
      ],
      'editable': [if (proposeDeletion) 0],
      'conflicts': [],
      'notes': text.contains('取消') ? '请核对下面的事项。' : '### 最近安排\n\n- **两个时段**可核对',
      'calendar_query': {
        'first': '2026-12-28',
        'last': '2027-01-03',
        'uids': [
          for (final event in events)
            if ((event['start'] as String).compareTo('2027-01-03') < 0)
              event['uid'],
        ],
      },
      if (text.contains('取消')) 'calendar_review': true,
    };
  }
}

Obj course(int id, String title, int offset, int start, {String? device}) => {
  'id': id,
  't': title,
  'd': dayOf('2026-12-28') + offset,
  's': start,
  'e': start + 60,
  'rem': 0,
  'p': 0,
  'group': 0,
  if (device != null) 'device_uid': device,
};

void main() {
  final items = [
    course(1, '课程甲', 0, 540),
    course(2, '课程甲', 0, 540, device: '0123456789abcdef0123456789abcdef'),
    course(3, '课程乙', 1, 600),
    course(4, '课程乙', 1, 600, device: 'fedcba9876543210fedcba9876543210'),
    course(5, '课程甲', 2, 780),
    course(6, '课程乙', 3, 840),
    course(7, '下周讲座', 9, 600),
  ];

  Future<PaceState> launch(
    WidgetTester t,
    _MockCalendarAssistant service, {
    File? store,
  }) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(1050, 1500);
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    await t.pumpWidget(
      PaceApp(
        initial: {
          ...emptyCalendar(),
          'seq': 7,
          'data': [for (final item in items) Obj.from(item)],
        },
        assistant: service,
        store: store,
        openAssistant: true,
        time: () => DateTime(2026, 12, 28, 10),
      ),
    );
    await t.pumpAndSettle();
    return t.state<PaceState>(find.byType(PaceHome));
  }

  Future<void> tap(WidgetTester t, Finder finder, {bool settle = true}) async {
    await t.ensureVisible(finder);
    await t.pumpAndSettle();
    await t.tap(finder);
    if (settle) await t.pumpAndSettle();
  }

  Future<void> send(WidgetTester t, String text) async {
    await t.enterText(find.byType(TextField), text);
    await tap(t, find.byTooltip('发送'));
  }

  Future<void> disk(WidgetTester t, PaceState app) async {
    await t.pump();
    var done = false;
    app.saving.then((_) => done = true);
    for (var attempt = 0; !done && attempt < 120; attempt++) {
      await t.pump(const Duration(milliseconds: 10));
      await t.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
    }
    expect(done, isTrue);
    await t.pumpAndSettle();
  }

  testWidgets('查询冲突到未来两周，核对并取消两项，再检查重复', (t) async {
    final service = _MockCalendarAssistant();
    final dir = Directory.systemTemp.createTempSync('pace-dialog-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/calendar.json');
    final app = await launch(t, service, store: file);
    final original = jsonEncode(app.workspace);
    file.writeAsStringSync(original);

    await send(t, '合成失败');
    expect(find.text('旧轮的合成错误'), findsOneWidget);
    await send(t, '未来安排有冲突吗？');
    expect(find.text('旧轮的合成错误'), findsNothing);
    expect(find.textContaining('最近安排'), findsWidgets);
    expect(find.textContaining('###'), findsNothing);
    await send(t, '未来两周');
    expect(find.text('2026-12-28 至 2027-01-10'), findsOneWidget);
    expect(find.textContaining('下周讲座'), findsWidgets);
    expect(find.textContaining('2 对定时日程重叠'), findsOneWidget);
    expect(service.previews, 2);

    await send(t, '把这周和下周明显错误的重复日程删除掉');
    expect(find.textContaining('找到 2 组'), findsOneWidget);
    expect(find.text('选择要取消的本机日程'), findsNothing);
    expect(file.readAsStringSync(), original);
    expect(service.previews, 2);

    await send(t, '这周课程甲和课程乙的日程取消');
    await tap(t, find.text('选择要取消的本机日程'));
    final dialog = find.byType(AlertDialog);
    final checks = find.descendant(
      of: dialog,
      matching: find.byType(CheckboxListTile),
    );
    expect(checks, findsNWidgets(4));
    expect(file.readAsStringSync(), original);
    await tap(t, checks.at(2));
    await tap(t, checks.at(3));
    await tap(t, find.text('核对已选日程'));
    expect(file.readAsStringSync(), original);
    expect(find.text('确认取消 2 项？'), findsOneWidget);
    await tap(t, find.text('返回核对'));
    expect(file.readAsStringSync(), original);
    await tap(t, find.text('核对删除项'));
    await tap(t, find.text('确认取消日程'), settle: false);
    await disk(t, app);
    expect(app.data.map((item) => item['id']), [1, 2, 3, 4, 7]);
    expect(jsonDecode(file.readAsStringSync()), app.workspace);

    await send(t, '删除两门课各时段重复记录，每个时段保留一条');
    expect(find.textContaining('找到 2 组'), findsNWidgets(2));
    expect(find.textContaining('原记录已保留'), findsOneWidget);
    expect(find.text('选择要取消的本机日程'), findsNothing);
    expect(service.previews, 3);
    expect(jsonDecode(file.readAsStringSync()), app.workspace);
    expect(app.data.map((item) => item['id']), [1, 2, 3, 4, 7]);
  });

  testWidgets('引用和否定只显示记录，过期候选无法选择', (t) async {
    final service = _MockCalendarAssistant();
    final app = await launch(t, service);
    await send(t, '引用：“这周课程甲取消”');
    expect(find.text('选择要取消的本机日程'), findsNothing);
    await send(t, '不要取消课程甲');
    expect(find.text('选择要取消的本机日程'), findsNothing);
    await send(t, '这周课程甲和课程乙的日程取消');
    app.data.first['p'] = 2;
    await tap(t, find.text('选择要取消的本机日程'));
    expect(find.text('日历已变化，请重新查询后选择。'), findsOneWidget);
    expect(find.byType(CheckboxListTile), findsNothing);
    expect(app.data, hasLength(7));
    service.thread = '另一个对话';
    await send(t, '未来两周');
    expect(find.text('对话已切换，请在当前对话重新询问。'), findsOneWidget);
    expect(find.text('2026-12-28 至 2027-01-10'), findsNothing);
  });

  testWidgets('去重首轮即使模型给出合法删除形状，也只展示来源线索', (t) async {
    final service = _MockCalendarAssistant()..proposeDeletion = true;
    final app = await launch(t, service);
    await send(t, '删除重复记录');
    expect(find.textContaining('原记录已保留'), findsOneWidget);
    expect(find.text('核对删除项'), findsNothing);
    expect(find.byType(CheckboxListTile), findsNothing);
    expect(app.data, hasLength(7));
  });

  testWidgets('选中后对话已切换，最终确认也不会写入', (t) async {
    final service = _MockCalendarAssistant();
    final app = await launch(t, service);
    await send(t, '这周课程甲和课程乙的日程取消');
    await tap(t, find.text('选择要取消的本机日程'));
    await tap(t, find.byType(CheckboxListTile).first);
    await tap(t, find.text('核对已选日程'));
    service.thread = '新对话';
    await tap(t, find.text('确认取消日程'));
    expect(app.data, hasLength(7));
    expect(find.textContaining('本次未保存'), findsOneWidget);
  });
}
