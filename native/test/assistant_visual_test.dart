import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';

class _SyntheticConversation implements AssistantClient {
  @override
  Future<Obj> request(String op, Obj body) async => switch (op) {
    'provider_get' => {'provider': 'chatgpt', 'chatgpt': 'ready', 'model': ''},
    'assistant_state' => {
      'current': '周末复习',
      'conversations': ['周末复习'],
      'memories': [],
      'messages': [
        {'role': 'user', 'text': '周六上午帮我安排一小时复习，留出午饭时间。'},
        {
          'role': 'assistant',
          'text':
              '周六上午可以留一小时复习。先用 35 分钟重做错题，遇到卡住的题目就标记下来，暂时继续往下做。\n\n'
              '接着用 15 分钟回顾容易混淆的概念，最后 10 分钟整理下周要重看的清单。午饭时间保持空闲。',
        },
      ],
    },
    'assistant_preview' => {
      'notes': '我把复习放在周六 10:00–11:00。你可以先检查下面的安排。',
      'conflicts': [],
      'editable': [1],
      'rows': [
        {
          'id': 1,
          'kind': 'add',
          'after': {
            'type': 'event',
            'uid': 'synthetic-review',
            'title': '复习错题',
            'start': '2027-01-02T02:00:00Z',
            'end': '2027-01-02T03:00:00Z',
          },
        },
      ],
    },
    _ => throw StateError(op),
  };
}

void main() {
  final capture = Platform.environment['PACE_UI_CAPTURE'];
  final compare = Platform.environment['PACE_SHELL_CAPTURE'];
  for (final (name, size, platform, dark) in [
    ('windows', const Size(1366, 880), TargetPlatform.windows, false),
    ('windows-dark', const Size(1366, 880), TargetPlatform.windows, true),
    ('phone', const Size(390, 844), TargetPlatform.android, false),
    ('tablet', const Size(800, 720), TargetPlatform.android, false),
  ]) {
    testWidgets('助手入口与合成预览 · $name', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      debugDefaultTargetPlatformOverride = platform;
      tester.platformDispatcher.platformBrightnessTestValue =
          dark ? Brightness.dark : Brightness.light;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
      if ((capture != null || compare != null) && Platform.isWindows) {
        await tester.runAsync(() async {
          Future<void> loadSystemFont(String family, List<String> files) async {
            final loader = FontLoader(family);
            for (final name in files) {
              final file = File('C:/Windows/Fonts/$name');
              if (file.existsSync()) {
                loader.addFont(
                  Future.value(ByteData.sublistView(file.readAsBytesSync())),
                );
              }
            }
            await loader.load();
          }

          await loadSystemFont('Segoe UI', ['segoeui.ttf', 'segoeuib.ttf']);
          await loadSystemFont('Microsoft YaHei UI', [
            'msyh.ttc',
            'msyhbd.ttc',
          ]);
          await (FontLoader('MaterialIcons')..addFont(
            rootBundle.load('fonts/MaterialIcons-Regular.otf'),
          )).load();
        });
      }
      if (capture != null || compare != null) {
        final previous = debugDisableShadows;
        debugDisableShadows = false;
        addTearDown(() => debugDisableShadows = previous);
      }
      final boundaryKey = GlobalKey();
      await tester.pumpWidget(
        RepaintBoundary(
          key: boundaryKey,
          child: PaceApp(
            initial: {
              ...emptyCalendar(),
              'seq': 2,
              'data': <Obj>[
                {
                  'id': 1,
                  't': '整理复习笔记',
                  'd': num(2026, 11, 27),
                  's': 630,
                  'e': 690,
                },
                {'id': 2, 't': '核对下周计划', 'task': true, 's': 0, 'e': 0},
              ],
            },
            time: () => DateTime(2026, 12, 27, 10),
            assistant: _SyntheticConversation(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      Future<void> saveImage(String output, String label) async {
        final boundary =
            boundaryKey.currentContext!.findRenderObject()!
                as RenderRepaintBoundary;
        await tester.runAsync(() async {
          final rendered = await boundary.toImage();
          try {
            final png =
                (await rendered.toByteData(format: ui.ImageByteFormat.png))!;
            Directory(output).createSync(recursive: true);
            File(
              '$output/$label.png',
            ).writeAsBytesSync(png.buffer.asUint8List());
          } finally {
            rendered.dispose();
          }
        });
      }

      if (compare != null) await saveImage(compare, '$name-overview');
      await tester.tap(find.text('助手').first);
      await tester.pumpAndSettle();
      expect(find.text('周末复习'), findsOneWidget);
      expect(find.textContaining('最后 10 分钟整理下周要重看的清单'), findsOneWidget);
      if (compare != null) await saveImage(compare, '$name-conversation');
      await tester.enterText(find.byType(TextField), '安排一次读书');
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('发送'));
      if (name == 'windows') {
        // Exercise the preview's first action before the entrance settles.
        await tester.pump();
        await tester.pump();
      } else {
        await tester.pumpAndSettle();
      }
      expect(find.text('日程预览'), findsOneWidget);
      expect(
        tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, '确认写入日历'))
            .onPressed,
        isNull,
      );
      await tester.tap(find.text('全选'));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, '确认写入日历'))
            .onPressed,
        isNotNull,
      );
      if (capture != null) await saveImage(capture, name);
      if (compare != null) await saveImage(compare, '$name-assistant');
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(find.text('日程预览'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  }

  for (final (name, brightness, contrast, reduce) in [
    ('dark', Brightness.dark, false, false),
    ('contrast', Brightness.light, true, false),
    ('reduce motion', Brightness.light, false, true),
  ]) {
    testWidgets('助手实体底色 · $name', (tester) async {
      final platform = tester.platformDispatcher;
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(641, 780);
      platform.platformBrightnessTestValue = brightness;
      platform.accessibilityFeaturesTestValue = FakeAccessibilityFeatures(
        highContrast: contrast,
        disableAnimations: reduce,
      );
      platform.textScaleFactorTestValue = 2;
      addTearDown(platform.clearPlatformBrightnessTestValue);
      addTearDown(platform.clearAccessibilityFeaturesTestValue);
      addTearDown(platform.clearTextScaleFactorTestValue);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetViewInsets);
      final selectedApp = PaceApp(
        initial: emptyCalendar(),
        openAssistant: true,
        assistant: _SyntheticConversation(),
      );
      await tester.pumpWidget(selectedApp);
      await tester.pumpAndSettle();
      final input = find.byType(TextField);
      expect(Theme.of(tester.element(input)).brightness, brightness);
      expect(find.byType(BackdropFilter), findsNothing);
      if (reduce) {
        final glass =
            find
                .ancestor(of: input, matching: find.byType(AnimatedContainer))
                .first;
        expect(tester.widget<AnimatedContainer>(glass).duration, Duration.zero);
      }
      await tester.enterText(input, '合成草稿');
      tester.view.viewInsets = const FakeViewPadding(bottom: 310);
      await tester.pumpAndSettle();
      expect(find.byTooltip('发送').hitTestable(), findsOneWidget);
      expect(tester.widget<TextField>(input).controller!.text, '合成草稿');
      expect(tester.takeException(), isNull);
    });
  }
}
