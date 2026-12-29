import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pace/device_calendar_bridge.dart';

void main() {
  group('日历授权与已核实关联', () {
    late File file;
    const uid = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
    const link = DeviceCalendarLink(
      calendarKey: 'source',
      cloudRecordId: 'r1',
      deviceUid: uid,
      providerEventId: '17',
      sourceUid: 'issuer-1',
      confirmedCloudVersion: 2,
      lastReadbackFingerprint: 'known',
      confirmed: true,
    );
    DeviceCalendarSyncLedger open() =>
        DeviceCalendarSyncLedger(scope: 'scope', storeFile: file);
    Future<void> configure(DeviceCalendarSyncLedger ledger, String epoch) =>
        ledger.setPolicy(
          activeScope: 'scope',
          readSourceKeys: {'source'},
          writeTargetKey: 'other',
          syncEpoch: epoch,
          automatic: true,
          deviceZone: 'Asia/Shanghai',
          updateOrigins: true,
          propagateDeletes: true,
        );
    setUp(() async {
      file = File(
        '${Directory.systemTemp.createTempSync('pace-guard-').path}/ledger.json',
      );
      final ledger = open();
      await configure(ledger, 'old');
      await ledger.upsertLink(activeScope: 'scope', link: link);
    });
    tearDown(() => file.parent.deleteSync(recursive: true));
    test('关闭再启用不能以旧代次的关联授权云端墓碑删除原件', () async {
      await open().disable('scope');
      expect(open().links, hasLength(1));
      await configure(open(), 'restored');
      expect(
        DeviceCalendarReconciler.planCloudToDeviceWriteback(
          ledger: open(),
          calendarKey: 'source',
          existingTargetDeviceUids: {},
          cloudEvents: [
            const CloudScheduleEventSnapshot(
              cloudRecordId: 'r1',
              version: 4,
              deviceUid: null,
              fields: {},
              deleted: true,
            ),
          ],
        ),
        isEmpty,
      );
    });
    test('停写状态跨重启保留，刷新权限本身不自动恢复，不清除同代次关联', () async {
      Future<void> access(bool write, {bool checked = false}) =>
          open().checkEnvironmentAndGuardWriteback(
            activeScope: 'scope',
            hasWritePermission: write,
            availableCalendarKeys: {'source', 'other'},
            currentZone: 'Asia/Shanghai',
            currentSyncEpoch: 'old',
            reviewed: checked,
          );
      await access(false);
      await access(true);
      expect(open().writebackHalted, isTrue);
      await access(true, checked: true);
      expect(open().writebackHalted, isFalse);
      expect(open().links.single.toJson(), link.toJson());
    });
    test('同一关联被拆成两行，即使其中一行有删除标记也不得修改原件', () {
      final actions = DeviceCalendarReconciler.planFromProviderReadback(
        ledger: open(),
        calendarKey: 'source',
        providerEvents: [
          const ProviderCalendarEvent(
            providerEventId: '17',
            sourceUid: 'issuer-1',
            deviceUid: null,
            fields: {},
            deleted: true,
          ),
          const ProviderCalendarEvent(
            providerEventId: '18',
            sourceUid: 'other',
            deviceUid: uid,
            fields: {'t': '可能的另一行'},
          ),
        ],
      );
      expect(actions, hasLength(2));
      expect(
        actions.map((a) => a.kind),
        everyElement(DeviceCalendarActionKind.holdUnconfirmed),
      );
    });
    test('提供方保留相同行号和 UID 但丢失已确认标记，不据此删除', () async {
      await open().upsertLink(
        activeScope: 'scope',
        link: DeviceCalendarLink.fromJson({
          ...link.toJson(),
          'requires_marker': true,
        }),
      );
      final action =
          DeviceCalendarReconciler.planFromProviderReadback(
            ledger: open(),
            calendarKey: 'source',
            providerEvents: [
              const ProviderCalendarEvent(
                providerEventId: '17',
                sourceUid: 'issuer-1',
                deviceUid: null,
                fields: {},
                deleted: true,
              ),
            ],
          ).single;
      expect(action.kind, DeviceCalendarActionKind.holdUnconfirmed);
    });
    test('同一云端标识换了手机日历，禁止向两个来源执行删除', () async {
      await open().upsertLink(
        activeScope: 'scope',
        link: const DeviceCalendarLink(
          calendarKey: 'other',
          cloudRecordId: 'r1',
          deviceUid: uid,
          providerEventId: '52',
          sourceUid: 'issuer-2',
          confirmedCloudVersion: 2,
          lastReadbackFingerprint: 'known',
          confirmed: true,
        ),
      );
      for (final key in ['source', 'other']) {
        expect(
          DeviceCalendarReconciler.planCloudToDeviceWriteback(
            ledger: open(),
            calendarKey: key,
            existingTargetDeviceUids: {},
            cloudEvents: [
              const CloudScheduleEventSnapshot(
                cloudRecordId: 'r1',
                version: 3,
                deviceUid: uid,
                fields: {},
                deleted: true,
              ),
            ],
          ),
          isEmpty,
        );
      }
    });
  });
  test('按账号隔离映射持久化、禁止跨账号访问、云端导出载荷不含本机 providerEventId 与 sourceUid', () async {
    final dir = Directory.systemTemp.createTempSync('pace-cal64-scope-');
    try {
      final ledgerA = DeviceCalendarSyncLedger(
        scope: 'acct_alice',
        storeFile: File('${dir.path}/alice-cal.json'),
      );
      await ledgerA.upsertLink(
        activeScope: 'acct_alice',
        link: DeviceCalendarLink(
          calendarKey: 'cal-work',
          cloudRecordId: '11111111-1111-4111-8111-111111111111',
          deviceUid: '0123456789abcdef0123456789abcdef',
          providerEventId: 'android-row-99',
          sourceUid: 'ics-uid-secret',
          confirmedCloudVersion: 3,
          lastReadbackFingerprint: 'fp-v3',
          confirmed: true,
        ),
      );

      // 跨账号调用立即抛 StateError
      expect(
        () => ledgerA.upsertLink(
          activeScope: 'acct_bob',
          link: DeviceCalendarLink(
            calendarKey: 'cal-work',
            cloudRecordId: '22222222-2222-4222-8222-222222222222',
            deviceUid: 'fedcba9876543210fedcba9876543210',
            providerEventId: 'android-row-100',
            sourceUid: '',
            confirmedCloudVersion: 1,
            lastReadbackFingerprint: 'fp-1',
            confirmed: true,
          ),
        ),
        throwsStateError,
      );

      // 重启从磁盘恢复，且 Bob 作用域读取 Alice 文件时拒载
      final reloadedA = DeviceCalendarSyncLedger(
        scope: 'acct_alice',
        storeFile: File('${dir.path}/alice-cal.json'),
      );
      expect(reloadedA.linksForCalendar('cal-work'), hasLength(1));
      final loadedLink = reloadedA.linksForCalendar('cal-work').single;
      expect(loadedLink.providerEventId, 'android-row-99');

      final bobWrongFile = DeviceCalendarSyncLedger(
        scope: 'acct_bob',
        storeFile: File('${dir.path}/alice-cal.json'),
      );
      expect(bobWrongFile.linksForCalendar('cal-work'), isEmpty);
      await expectLater(bobWrongFile.disable('acct_bob'), throwsStateError);
      expect(
        DeviceCalendarSyncLedger(
          scope: 'acct_alice',
          storeFile: ledgerA.storeFile,
        ).linksForCalendar('cal-work'),
        hasLength(1),
      );

      // 生成给云端同步的字段仅保留 portable device_uid，不含 providerEventId / sourceUid
      final cloudFields = sanitizeEventFieldsForCloud({
        't': '例会',
        'd': 20812,
        's': 540,
        'e': 600,
        'device_uid': loadedLink.deviceUid,
        'providerEventId': 'android-row-99',
        'sourceUid': 'ics-uid-secret',
        'calendarKey': 'cal-work',
      });
      expect(cloudFields['device_uid'], '0123456789abcdef0123456789abcdef');
      expect(cloudFields.containsKey('providerEventId'), isFalse);
      expect(cloudFields.containsKey('sourceUid'), isFalse);
      expect(cloudFields.containsKey('calendarKey'), isFalse);
    } finally {
      dir.deleteSync(recursive: true);
    }
  });

  test('读写来源显式分离、防自己回写死循环、删除仅作用于已确认映射且跨端 device_uid 防重复导出', () async {
    final dir = Directory.systemTemp.createTempSync('pace-cal64-reconcile-');
    try {
      final ledger = DeviceCalendarSyncLedger(
        scope: 'acct_alice',
        storeFile: File('${dir.path}/ledger.json'),
      );
      await ledger.setPolicy(
        activeScope: 'acct_alice',
        readSourceKeys: {'cal-readonly', 'cal-target'},
        automatic: true,
        deviceZone: 'Asia/Shanghai',
        propagateDeletes: true,
        writeTargetKey: 'cal-target',
        syncEpoch: 'epoch-1',
      );

      // 一条已确认映射 + 一条未确认占位映射 + 一条来自另一读取来源的只读映射
      final confirmedLink = DeviceCalendarLink(
        calendarKey: 'cal-target',
        cloudRecordId: '11111111-1111-4111-8111-111111111111',
        deviceUid: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
        providerEventId: 'row-1',
        sourceUid: 'uid-1',
        confirmedCloudVersion: 2,
        lastReadbackFingerprint: DeviceCalendarReconciler.fingerprint({
          't': '已回写日程',
          'd': 20812,
          's': 540,
          'e': 600,
        }),
        confirmed: true,
      );
      final unconfirmedLink = DeviceCalendarLink(
        calendarKey: 'cal-target',
        cloudRecordId: '22222222-2222-4222-8222-222222222222',
        deviceUid: 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
        providerEventId: null,
        sourceUid: '',
        confirmedCloudVersion: 1,
        lastReadbackFingerprint: '',
        confirmed: false,
      );
      final deletedOnDeviceLink = DeviceCalendarLink(
        calendarKey: 'cal-target',
        cloudRecordId: '33333333-3333-4333-8333-333333333333',
        deviceUid: 'cccccccccccccccccccccccccccccccc',
        providerEventId: 'row-3',
        sourceUid: 'uid-3',
        confirmedCloudVersion: 4,
        lastReadbackFingerprint: 'fp-old',
        confirmed: true,
      );
      final otherSourceLink = DeviceCalendarLink(
        calendarKey: 'cal-readonly',
        cloudRecordId: '44444444-4444-4444-8444-444444444444',
        deviceUid: 'dddddddddddddddddddddddddddddddd',
        providerEventId: 'ro-1',
        sourceUid: 'ro-uid-1',
        confirmedCloudVersion: 1,
        lastReadbackFingerprint: 'fp-ro',
        confirmed: true,
      );
      for (final link in [
        confirmedLink,
        unconfirmedLink,
        deletedOnDeviceLink,
        otherSourceLink,
      ]) {
        await ledger.upsertLink(activeScope: 'acct_alice', link: link);
      }

      // 1. 读回对账：row-1 与上次自己回写指纹完全一致 -> 跳过回声；row-3 返回明确删除记录 -> 删除云端；未确认占位 -> 挂起不删；
      //    系统日历中存在另一端同步来的 device_uid='eeeeeeee...' -> 绑定已有行而不是新建重复
      final readPlan = DeviceCalendarReconciler.planFromProviderReadback(
        ledger: ledger,
        calendarKey: 'cal-target',
        providerEvents: [
          ProviderCalendarEvent(
            providerEventId: 'row-1',
            sourceUid: 'uid-1',
            deviceUid: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
            fields: {'t': '已回写日程', 'd': 20812, 's': 540, 'e': 600},
          ),
          ProviderCalendarEvent(
            providerEventId: 'row-3',
            sourceUid: 'uid-3',
            deviceUid: null,
            fields: {},
            deleted: true,
          ),
          ProviderCalendarEvent(
            providerEventId: 'row-9',
            sourceUid: 'uid-9',
            deviceUid: 'eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee',
            fields: {
              't': '他端同步来已存在',
              'd': 20815,
              'all_day': true,
              'endDay': 20816,
            },
          ),
        ],
        cloudRecordsByDeviceUid: {
          'eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee':
              '55555555-5555-4555-8555-555555555555',
        },
      );

      expect(
        readPlan.any(
          (a) =>
              a.kind == DeviceCalendarActionKind.skipSelfEcho &&
              a.cloudRecordId == confirmedLink.cloudRecordId,
        ),
        isTrue,
      );
      expect(
        readPlan.any(
          (a) =>
              a.kind == DeviceCalendarActionKind.deleteFromCloud &&
              a.cloudRecordId == deletedOnDeviceLink.cloudRecordId,
        ),
        isTrue,
      );
      expect(
        readPlan.any(
          (a) =>
              a.kind == DeviceCalendarActionKind.holdUnconfirmed &&
              a.cloudRecordId == unconfirmedLink.cloudRecordId,
        ),
        isTrue,
      );
      expect(
        readPlan.any(
          (a) =>
              a.kind == DeviceCalendarActionKind.bindExistingByDeviceUid &&
              a.cloudRecordId == '55555555-5555-4555-8555-555555555555' &&
              a.providerEventId == 'row-9',
        ),
        isTrue,
      );

      // 2. 写回计划：绝不把 cal-readonly 的记录转写到 cal-target；对已带相同 device_uid 的系统行也不重复导出
      final writePlan = DeviceCalendarReconciler.planCloudToDeviceWriteback(
        ledger: ledger,
        cloudEvents: [
          CloudScheduleEventSnapshot(
            cloudRecordId: otherSourceLink.cloudRecordId,
            version: 2,
            deviceUid: otherSourceLink.deviceUid,
            fields: {'t': '只读来源变更', 'd': 20812, 's': 600, 'e': 660},
          ),
          CloudScheduleEventSnapshot(
            cloudRecordId: '66666666-6666-4666-8666-666666666666',
            version: 1,
            deviceUid: 'ffffffffffffffffffffffffffffffff',
            fields: {'t': '全新云端日程', 'd': 20816, 's': 600, 'e': 660},
          ),
        ],
        existingTargetDeviceUids: {'eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee'},
      );
      expect(writePlan.map((a) => a.cloudRecordId).toList(), [
        '66666666-6666-4666-8666-666666666666',
      ]);
      expect(writePlan.single.kind, DeviceCalendarActionKind.exportToTarget);
    } finally {
      dir.deleteSync(recursive: true);
    }
  });

  test('权限撤销、目标日历从列表缺失或服务端恢复换 epoch 时立即停止写回并要求重新核对', () async {
    final dir = Directory.systemTemp.createTempSync('pace-cal64-halt-');
    try {
      final ledger = DeviceCalendarSyncLedger(
        scope: 'acct_alice',
        storeFile: File('${dir.path}/halt.json'),
      );
      await ledger.setPolicy(
        activeScope: 'acct_alice',
        readSourceKeys: {'cal-target'},
        writeTargetKey: 'cal-target',
        syncEpoch: 'epoch-1',
      );
      final sampleCloud = [
        CloudScheduleEventSnapshot(
          cloudRecordId: '77777777-7777-4777-8777-777777777777',
          version: 1,
          deviceUid: '11111111111111111111111111111111',
          fields: {'t': '待写回日程', 'd': 20820, 's': 540, 'e': 600},
        ),
      ];

      // 1. 撤销权限 -> 停止写回
      await ledger.checkEnvironmentAndGuardWriteback(
        activeScope: 'acct_alice',
        hasWritePermission: false,
        availableCalendarKeys: {'cal-target'},
        currentSyncEpoch: 'epoch-1',
      );
      expect(ledger.writebackHalted, isTrue);
      expect(ledger.haltReason, WritebackHaltReason.permissionRevoked);
      expect(
        DeviceCalendarReconciler.planCloudToDeviceWriteback(
          ledger: ledger,
          cloudEvents: sampleCloud,
          existingTargetDeviceUids: const {},
        ),
        isEmpty,
      );

      // 核对恢复后正常
      await ledger.checkEnvironmentAndGuardWriteback(
        activeScope: 'acct_alice',
        hasWritePermission: true,
        availableCalendarKeys: {'cal-target'},
        currentSyncEpoch: 'epoch-1',
        reviewed: true,
      );
      expect(ledger.writebackHalted, isFalse);

      // 2. 目标日历消失 -> 停止写回
      await ledger.checkEnvironmentAndGuardWriteback(
        activeScope: 'acct_alice',
        hasWritePermission: true,
        availableCalendarKeys: {'cal-other'},
        currentSyncEpoch: 'epoch-1',
      );
      expect(ledger.writebackHalted, isTrue);
      expect(ledger.haltReason, WritebackHaltReason.targetCalendarMissing);

      await ledger.checkEnvironmentAndGuardWriteback(
        activeScope: 'acct_alice',
        hasWritePermission: true,
        availableCalendarKeys: {'cal-target'},
        currentSyncEpoch: 'epoch-1',
        reviewed: true,
      );

      // 3. 服务端恢复换 epoch -> 停止写回
      await ledger.checkEnvironmentAndGuardWriteback(
        activeScope: 'acct_alice',
        hasWritePermission: true,
        availableCalendarKeys: {'cal-target'},
        currentSyncEpoch: 'epoch-2-restored',
      );
      expect(ledger.writebackHalted, isTrue);
      expect(ledger.haltReason, WritebackHaltReason.serverEpochChanged);
      expect(
        DeviceCalendarReconciler.planCloudToDeviceWriteback(
          ledger: ledger,
          cloudEvents: sampleCloud,
          existingTargetDeviceUids: const {},
        ),
        isEmpty,
      );
    } finally {
      dir.deleteSync(recursive: true);
    }
  });
}
