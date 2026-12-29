import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';

final _now = DateTime(2026, 12, 27, 10);

Finder _button(String control) =>
    find.descendant(of: find.byType(Wrap), matching: find.text(control));

Obj _profile(String name, String control) => {
  ...emptyCalendar(),
  'countdowns': <Obj>[],
  'cloud': {
    'origin': 'https://example.org',
    'username': name,
    'revision': 1,
    'digest': '0',
  },
  'focus': {
    'minutes': 25,
    if (control == '暂停' || control == '重置')
      'end': _now.add(const Duration(minutes: 12)).millisecondsSinceEpoch,
    if (control == '继续') 'remaining': 720,
    'history': {'2026-12-26': 15},
  },
};

Future<PaceState> _open(
  WidgetTester t,
  String control, {
  DateTime Function()? clock,
  File? file,
}) async {
  t.view.devicePixelRatio = 1;
  t.view.physicalSize = const Size(1200, 900);
  addTearDown(t.view.resetDevicePixelRatio);
  addTearDown(t.view.resetPhysicalSize);
  await t.pumpWidget(
    PaceApp(
      initial: _profile('alice', control),
      time: clock ?? () => _now,
      store: file,
    ),
  );
  final s = t.state<PaceState>(find.byType(PaceHome));
  s.showPage(7);
  await t.pumpAndSettle();
  expect(_button(control), findsOneWidget);
  return s;
}

Future<void> _drain(WidgetTester t, PaceState s) async {
  var done = false;
  s.saving.then((_) => done = true);
  for (var retry = 0; !done && retry < 200; retry++) {
    await t.pump();
    await t.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
  }
  await t.pumpAndSettle();
  expect(done, isTrue, reason: '本机保存队列没有完成');
}

void main() {
  for (final control in ['15 分钟', '开始专注', '暂停', '继续', '重置']) {
    for (final redraw in [false, true]) {
      testWidgets('专注 $control：换号后松手，重绘=$redraw', (t) async {
        final s = await _open(t, control);
        final gesture = await t.startGesture(t.getCenter(_button(control)));
        s.publishWorkspaceForTest(
          _profile('bob', control),
          switchProfile: true,
        );
        final before = jsonEncode(s.workspace);
        if (redraw) await t.pump();
        await gesture.up();
        await t.pumpAndSettle();
        expect(jsonEncode(s.workspace), before);
        // The new account may still intentionally perform the same action.
        await t.tap(_button(control));
        await t.pumpAndSettle();
        expect(jsonEncode(s.workspace), isNot(before));
        expect(s.focusData['history'], {'2026-12-26': 15});
        await t.pumpWidget(const SizedBox());
      });
    }
  }

  for (final change in ['切回同账号', '整库拉取', '会话失效', '同账号更换计时器']) {
    testWidgets('专注：$change 后旧重置不生效', (t) async {
      final s = await _open(t, '重置');
      final gesture = await t.startGesture(t.getCenter(find.text('重置')));
      switch (change) {
        case '切回同账号':
          s.publishWorkspaceForTest(_profile('bob', '重置'), switchProfile: true);
          s.publishWorkspaceForTest(
            _profile('alice', '重置'),
            switchProfile: true,
          );
        case '整库拉取':
          s.publishWorkspaceForTest(_profile('alice', '重置'), pull: true);
        case '会话失效':
          s.invalidateSessionForTest();
        case '同账号更换计时器':
          s.focusData = Obj.from(s.focusData);
      }
      final before = jsonEncode(s.workspace);
      await gesture.up();
      await t.pumpAndSettle();
      expect(jsonEncode(s.workspace), before);
      await t.pumpWidget(const SizedBox());
    });
  }

  for (final redraw in [false, true]) {
    testWidgets('专注：计时结束后松开暂停不会开始下一轮，重绘=$redraw', (t) async {
      var now = _now;
      final s = await _open(t, '暂停', clock: () => now);
      final gesture = await t.startGesture(t.getCenter(find.text('暂停')));
      now = now.add(const Duration(minutes: 12));
      s.tickFocus();
      if (redraw) await t.pump();
      await gesture.up();
      await t.pumpAndSettle();
      expect(s.focusRunning, isFalse);
      expect(s.focusData['history']['2026-12-27'], 25);
      expect(find.text('开始专注'), findsOneWidget);
      await t.pumpWidget(const SizedBox());
    });
  }

  testWidgets('专注：正常走秒和重绘不打断当前用户暂停', (t) async {
    var now = _now;
    final s = await _open(t, '暂停', clock: () => now);
    final gesture = await t.startGesture(t.getCenter(find.text('暂停')));
    now = now.add(const Duration(seconds: 1));
    await t.pump(const Duration(seconds: 1));
    await gesture.up();
    await t.pumpAndSettle();
    expect(s.focusRunning, isFalse);
    expect(s.focusData['remaining'], 719);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('专注：旧开始操作不写乙的文件，新点击才写入并在重开后继续', (t) async {
    final dir = Directory.systemTemp.createTempSync('pace-focus-scope-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/pace-v1.json');
    final s = await _open(t, '开始专注', file: file);
    final gesture = await t.startGesture(t.getCenter(_button('开始专注')));
    final bob = _profile('bob', '开始专注');
    s.publishWorkspaceForTest(bob, switchProfile: true);
    final before = jsonEncode(s.workspace);
    file.writeAsStringSync(before, flush: true);
    await gesture.up();
    await _drain(t, s);
    expect(file.readAsStringSync(), before);
    expect(File('${file.path}.bak').existsSync(), isFalse);
    expect(File('${file.path}.tmp').existsSync(), isFalse);
    await t.tap(_button('开始专注'));
    await _drain(t, s);
    expect(File('${file.path}.bak').readAsStringSync(), before);
    await t.pumpWidget(const SizedBox());
    final restored = await t.runAsync(() => readCalendar(file));
    await t.pumpWidget(PaceApp(initial: restored!, time: () => _now));
    final reopened = t.state<PaceState>(find.byType(PaceHome));
    expect(reopened.workspace['cloud']['username'], 'bob');
    expect(reopened.focusData, {
      ...Map<String, dynamic>.from(bob['focus']),
      'end': _now.add(const Duration(minutes: 25)).millisecondsSinceEpoch,
    });
    await t.pumpWidget(const SizedBox());
  });
}
