import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';

class _CalendarClient implements AssistantClient {
  final requests = <String>[];
  @override
  Future<Obj> request(String op, Obj body) async {
    if (op == 'provider_get') return {'provider': 'paratera'};
    if (op == 'assistant_state') {
      return {
        'current': '日历',
        'conversations': ['日历'],
        'memories': [],
        'messages': [],
      };
    }
    expect(op, 'assistant_preview');
    requests.add(body['text']);
    return {'notes': '由日历助手核对', 'rows': [], 'editable': [], 'conflicts': []};
  }
}

void main() {
  for (final name in ['项目报告', '未知目标']) {
    testWidgets('泛化距离问题「$name」转交日历助手，不被倒数日拦截', (t) async {
      final client = _CalendarClient();
      await t.pumpWidget(
        PaceApp(
          initial: emptyCalendar(),
          openAssistant: true,
          assistant: client,
        ),
      );
      await t.pumpAndSettle();
      final app = t.state<PaceState>(find.byType(PaceHome));
      app.data.add({...app.fresh(), 'id': ++app.seq, 't': '项目报告'});
      final input = '距离$name还有多久？';
      final before = jsonEncode(app.workspace);
      await t.enterText(find.byType(TextField), input);
      await t.pumpAndSettle();
      await t.tap(find.byTooltip('发送'));
      await t.pumpAndSettle();
      expect(client.requests, [input]);
      expect(jsonEncode(app.workspace), before);
      expect(app.localAction('距离明天的$name还有多久？'), isNull);
      expect(app.localAction('距离$name倒数日还有多久？')!.commit, isNull);
      expect(app.localAction('距离$name还有多久？另外帮我修改时间'), isNull);
      await t.pumpWidget(const SizedBox());
    });
  }

  testWidgets('同名跨类别不猜测，明确指定倒数日才走手动列表', (t) async {
    await t.pumpWidget(
      PaceApp(initial: emptyCalendar(), time: () => DateTime(2026, 12, 15, 12)),
    );
    final app = t.state<PaceState>(find.byType(PaceHome));
    app.countdowns.add({'title': '走查', 'day': app.today + 3});
    app.data.add({
      ...app.fresh(task: true, schedule: false),
      'id': ++app.seq,
      't': '走查',
      'due': app.stamp + 1440,
    });
    expect(app.localAction('距离走查还有多久？'), isNull);
    expect(app.localAction('距离走查倒数日还有多久？')!.message, contains('3 天后'));
    app.countdowns.clear();
    expect(app.localAction('距离走查还有多久？')!.message, contains('还剩 1 天'));
    app.data.add({...app.fresh(), 'id': ++app.seq, 't': '走查'});
    expect(app.localAction('距离走查还有多久？'), isNull);
    await t.pumpWidget(const SizedBox());
  });
  testWidgets('助手离线创建、查询、改名、改期和删除，取消没有副作用', (t) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(390, 840);
    addTearDown(t.view.resetDevicePixelRatio);
    addTearDown(t.view.resetPhysicalSize);
    await t.pumpWidget(
      PaceApp(
        initial: emptyCalendar(),
        openAssistant: true,
        time: () => DateTime(2026, 12, 31, 23),
      ),
    );
    await t.pumpAndSettle();
    final app = t.state<PaceState>(find.byType(PaceHome));
    Future<void> send(String text) async {
      await t.enterText(find.byType(TextField), text);
      await t.pumpAndSettle();
      await t.tap(find.byTooltip('发送'));
      await t.pumpAndSettle();
    }

    Future<void> press(String label) async {
      await t.tap(find.text(label).last);
      await t.pumpAndSettle();
    }

    const prompt = '帮我新建一个倒数日「旅行」，2027年1月1日';
    expect(app.localAction(prompt)!.message, contains('新增倒数日'));
    await send(prompt);
    expect(app.countdowns, isEmpty);
    expect(find.textContaining('新增倒数日'), findsOneWidget);
    await press('取消');
    expect(app.countdowns, isEmpty);
    await send(prompt);
    await press('确认保存');
    final id = app.countdowns.single['id'];
    expect(id, isNotNull);
    expect(app.countdowns.single['day'], dayOf('2027-01-01'));
    await send('距离旅行还有多久？');
    expect(
      find.text('旅行 · 2027-01-01 · 1 天后', findRichText: true),
      findsWidgets,
    );
    await send('把旅行倒数日改到2027-01-05');
    await press('确认保存');
    expect(app.countdowns.single['day'], dayOf('2027-01-05'));
    await send('把倒数日旅行改名为出发');
    await press('确认保存');
    expect(app.countdowns.single['id'], id);
    expect(app.countdowns.single['title'], '出发');
    await send('删除倒数日出发');
    expect(app.countdowns.length, 1);
    await press('取消');
    expect(app.countdowns.length, 1);
    await send('删除倒数日出发');
    await press('确认删除');
    expect(app.countdowns, isEmpty);
    expect(app.data, isEmpty);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('日期按设备自然日计算，含准确闰日和跨年，拒绝不明或过期请求', (t) async {
    final root = emptyCalendar();
    root['countdowns'] = <Obj>[
      {'title': '旅行', 'day': dayOf('2026-12-31')},
    ];
    await t.pumpWidget(
      PaceApp(initial: root, time: () => DateTime(2026, 12, 31, 16)),
    );
    final app = t.state<PaceState>(find.byType(PaceHome));
    String reply(String text) => app.localAction(text)!.message;
    expect(reply('距离2027年1月1日还有多少天？'), contains('1 天后'));
    expect(reply('离1月1日还有多久'), contains('2027-01-01'));
    expect(reply('距离2026-12-31还有多久'), contains('就是今天'));
    expect(reply('距离昨天还有几天'), contains('已过 1 天'));
    expect(reply('距离2028年2月29日还有几天'), contains('2028-02-29'));
    expect(reply('距离2027年2月29日还有几天'), contains('无效'));
    expect(reply('查看倒数日'), contains('旅行'));
    expect(app.localAction('明早九点开会'), isNull);
    for (final request in [
      '添加倒数日 旅行 2027年1月1日',
      '删除倒数日旅行 2027-01-03',
      '不要删除倒数日旅行',
      '删除倒数日',
      '添加倒数日考试',
      '新增倒数日 2027-02-30 旅行',
      '把倒数日旅行改到明天或后天',
      '新增倒数日 考试 2027-01-01 09:00',
    ]) {
      expect(app.localAction(request)!.commit, isNull, reason: request);
    }
    final stale = app.localAction('删除旅行倒数日')!;
    app.countdowns.add({'title': '旅行', 'day': app.today + 3});
    expect(await stale.commit!(), contains('失效'));
    expect(reply('删除倒数日旅行'), contains('同名'));
    final proposal = app.localAction('添加倒数日 考试 2027-01-01')!;
    await proposal.commit!();
    expect(await proposal.commit!(), contains('失效'));
    expect(app.countdowns.length, 3);
    expect(app.data, isEmpty);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('本地文件重开后仍为独立倒数日，磁盘写入失败回滚', (t) async {
    final dir = Directory.systemTemp.createTempSync('pace-countdown-');
    addTearDown(() => dir.deleteSync(recursive: true));
    for (final ok in [true, false]) {
      final file = File(
        '${dir.path}/${ok ? "calendar" : "missing/calendar"}.json',
      );
      await t.pumpWidget(PaceApp(initial: emptyCalendar(), store: file));
      await t.pumpAndSettle();
      final app = t.state<PaceState>(find.byType(PaceHome));
      final change = app.localAction('添加 2027年5月1日 的旅行倒数日')!;
      final pending = change.commit!();
      var finished = false;
      pending.then((_) {
        finished = true;
      });
      for (var i = 0; i < 100 && !finished; i++) {
        await t.pump();
        await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 15)),
        );
      }
      await t.pumpAndSettle();
      expect(finished, isTrue);
      expect(app.countdowns.length, ok ? 1 : 0);
      expect(app.data, isEmpty);
      if (ok) {
        final loaded = await t.runAsync(() => readCalendar(file));
        expect(loaded!['countdowns'], app.countdowns);
        expect(loaded['data'], isEmpty);
        expect(jsonEncode(loaded['countdowns']), contains('"title":"旅行"'));
      } else {
        expect(await pending, contains('失败'));
        expect(app.seq, 0);
      }
      await t.pumpWidget(const SizedBox());
    }
  });

  testWidgets('任务倒数来自原记录，只读查询不会另建日程', (t) async {
    await t.pumpWidget(
      PaceApp(initial: emptyCalendar(), time: () => DateTime(2026, 12, 31, 16)),
    );
    final app = t.state<PaceState>(find.byType(PaceHome));
    app.data.add({
      ...app.fresh(task: true, schedule: false),
      'id': ++app.seq,
      't': '交图纸',
      'due': app.stamp + 1440,
    });
    final original = jsonEncode(app.workspace);
    expect(app.localAction('查看任务倒数日')!.message, contains('交图纸'));
    expect(app.localAction('距离交图纸还有几天')!.message, contains('还剩 1 天'));
    expect(app.localAction('2027-01-01还有几天？')!.message, contains('1 天后'));
    expect(app.localAction('删除倒数日交图纸')!.commit, isNull);
    expect(jsonEncode(app.workspace), original);
    await t.pumpWidget(const SizedBox());
  });
}
