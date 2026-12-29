import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/device_calendar_bridge.dart';
import 'package:pace/main.dart';

void main() {
  testWidgets(
    '原写回目标日历消失或权限被撤销时，UI 立即展示停写警示横幅并禁用写入按钮，恢复条件后点击重新核对恢复写回且跨账号隔离',
    (tester) async {
      final dir = Directory.systemTemp.createTempSync('pace-cal64-ui-');
      final store = File('${dir.path}/pace-v1.json');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const channel = MethodChannel('pace/device_calendar');

      var writePermGranted = true;
      var calendars = <Map<String, dynamic>>[
        {'key': 'cal-a', 'label': '工作历', 'writable': true},
        {'key': 'cal-b', 'label': '个人历', 'writable': true},
      ];
      var insertCalls = 0;

      messenger.setMockMethodCallHandler(channel, (call) async {
        switch (call.method) {
          case 'permission':
            return true;
          case 'access':
            return {'read': true, 'write': writePermGranted, 'zone': 'Asia/Shanghai'};
          case 'writePermission':
            return writePermGranted;
          case 'calendars':
            return calendars;
          case 'events':
            return <Map<String, dynamic>>[];
          case 'insert':
            insertCalls++;
            return {'id': 'row-$insertCalls'};
          default:
            return null;
        }
      });

      try {
        // 预置本机作用域已有已授权写回目标 cal-a
        final preLedger = DeviceCalendarSyncLedger(
          scope: 'local',
          storeFile: File('${dir.path}/pace-v1.json.sync/local/phone.json'),
        );
        await preLedger.setPolicy(
          activeScope: 'local',
          readSourceKeys: {'cal-a'},
          writeTargetKey: 'cal-a',
          syncEpoch: null,
        );

        // 1. 模拟目标日历 cal-a 从设备消失 -> 打开手机日历弹窗 -> 停写横幅出现且禁用写入按钮
        calendars = [
          {'key': 'cal-b', 'label': '个人历', 'writable': true},
        ];
        await tester.pumpWidget(
          PaceApp(
            initial: emptyCalendar(),
            store: store,
            time: () => DateTime(2026, 12, 25, 14, 0),
          ),
        );
        await tester.pump();
        final app = tester.state<PaceState>(find.byType(PaceHome));
        Future<void> settle() async {
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 250));
          await tester.pump(const Duration(milliseconds: 250));
        }

        app.openDeviceCalendar();
        await settle();

        expect(find.textContaining('原写回目标日历已从设备消失'), findsOneWidget);
        final writeBtnFinder = find.ancestor(
          of: find.text('写入手机日历'),
          matching: find.byWidgetPredicate((w) => w is ButtonStyleButton),
        );
        expect(
          tester.widget<ButtonStyleButton>(writeBtnFinder).onPressed,
          isNull,
        );

        // 恢复 cal-a 后点击“重新核对恢复写回” -> 横幅消失、写入按钮重新启用
        calendars = [
          {'key': 'cal-a', 'label': '工作历', 'writable': true},
          {'key': 'cal-b', 'label': '个人历', 'writable': true},
        ];
        await tester.tap(find.text('重新核对恢复写回'));
        await settle();
        expect(find.textContaining('原写回目标日历已从设备消失'), findsNothing);
        expect(
          tester.widget<ButtonStyleButton>(writeBtnFinder).onPressed,
          isNotNull,
        );

        // 2. 撤销写入权限后点击写入 -> 立即触发权限撤销停写横幅且不调用 insert
        writePermGranted = false;
        await tester.tap(find.text('写入手机日历'));
        await settle();
        await tester.tap(find.byKey(const ValueKey('target-cal-a')));
        await settle();
        await tester.tap(find.text('继续'));
        await settle();

        expect(insertCalls, 0);
        expect(find.textContaining('写入权限已撤销'), findsOneWidget);
        expect(
          tester.widget<ButtonStyleButton>(writeBtnFinder).onPressed,
          isNull,
        );

        // 恢复权限并重新核对 -> 解除停写
        writePermGranted = true;
        await tester.tap(find.text('重新核对恢复写回'));
        await settle();
        expect(find.textContaining('写入权限已撤销'), findsNothing);
        expect(
          tester.widget<ButtonStyleButton>(writeBtnFinder).onPressed,
          isNotNull,
        );

        await tester.tap(find.text('关闭'));
        await settle();
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        messenger.setMockMethodCallHandler(channel, null);
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      }
    },
  );
}
