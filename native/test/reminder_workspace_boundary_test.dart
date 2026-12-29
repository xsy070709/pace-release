import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';

Obj _ws(String origin, String user, String title, {String? reminderGen}) => {
  ...emptyCalendar(),
  'seq': 1,
  'data': <Obj>[
    {
      'id': 1,
      't': title,
      'd': dayOf('2027-03-01'),
      's': 540,
      'e': 600,
      'rem': 15,
    },
  ],
  if (reminderGen != null) 'reminderGeneration': reminderGen,
  'cloud': {
    'origin': origin,
    'username': user,
    'revision': 1,
    'digest': '0',
    'seq': 1,
  },
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'switchProfile 与整库 pull 在落盘前原子轮换 reminderGeneration，普通改名和纯版本更新不轮换，失败不提前切换，重启一致',
    (tester) async {
      final dir = Directory.systemTemp.createTempSync('pace-rem-gen-');
      addTearDown(() {
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      });
      final file = File('${dir.path}/pace-v1.json');
      const initialGen = '11111111111111111111111111111111';
      final wsA = _ws(
        'https://one.example',
        'alice',
        '甲原日程',
        reminderGen: initialGen,
      );

      await tester.pumpWidget(PaceApp(initial: wsA, store: file));
      await tester.pumpAndSettle();
      final state = tester.state<PaceState>(find.byType(PaceHome));

      // Initial generation loaded and never leaked into syncWorkspace.
      expect(state.reminderGeneration, initialGen);
      expect(state.syncWorkspace.containsKey('reminderGeneration'), isFalse);

      // 1. Ordinary local rename must NOT rotate reminderGeneration.
      state.data.single['t'] = '甲改名日程';
      final savedLocal = await tester.runAsync(() => state.persistWorkspace());
      expect(savedLocal, isTrue);
      expect(state.reminderGeneration, initialGen);
      final diskAfterRename = jsonDecode(file.readAsStringSync()) as Obj;
      expect(diskAfterRename['reminderGeneration'], initialGen);

      // 2. Pure revision/digest metadata commit (switchProfile=false, pull=false) must NOT rotate.
      final metaOnly = {
        ...state.workspace,
        'cloud': {
          ...(state.cloudBinding!),
          'revision': 2,
          'digest': 'updated-digest',
        },
      };
      await tester.runAsync(
        () => state.commitCloudForTest(
          metaOnly,
          switchProfile: false,
          pull: false,
        ),
      );
      await tester.pump();
      expect(state.reminderGeneration, initialGen);
      expect(
        (jsonDecode(file.readAsStringSync()) as Obj)['reminderGeneration'],
        initialGen,
      );

      // 3. Full pull replacement (pull=true) MUST rotate reminderGeneration atomically on disk + memory.
      final pulled = {
        ...state.workspace,
        'data': <Obj>[
          {
            'id': 1,
            't': '云端整库覆盖日程',
            'd': dayOf('2027-03-01'),
            's': 540,
            'e': 600,
            'rem': 15,
          },
        ],
        'cloud': {...(state.cloudBinding!), 'revision': 3},
      };
      await tester.runAsync(
        () =>
            state.commitCloudForTest(pulled, switchProfile: false, pull: true),
      );
      await tester.pump();
      final genAfterPull = state.reminderGeneration;
      expect(genAfterPull, isNotNull);
      expect(genAfterPull, isNot(initialGen));
      expect(genAfterPull, matches(RegExp(r'^[0-9a-f]{32}$')));
      final diskAfterPull = jsonDecode(file.readAsStringSync()) as Obj;
      expect(diskAfterPull['reminderGeneration'], genAfterPull);
      expect(state.syncWorkspace.containsKey('reminderGeneration'), isFalse);

      // 4. Account switch (switchProfile=true) rotates reminderGeneration atomically on disk + memory.
      final wsB = _ws('https://one.example', 'bob', '乙同ID日程');
      await tester.runAsync(
        () => state.commitCloudForTest(wsB, switchProfile: true, pull: false),
      );
      await tester.pump();
      final genAfterSwitch = state.reminderGeneration;
      expect(genAfterSwitch, isNotNull);
      expect(genAfterSwitch, isNot(genAfterPull));
      final diskAfterSwitch = jsonDecode(file.readAsStringSync()) as Obj;
      expect(diskAfterSwitch['reminderGeneration'], genAfterSwitch);
      expect((diskAfterSwitch['cloud'] as Map)['username'], 'bob');

      // 5. Commit failure when target path is unwritable must NOT switch identity or generation.
      final badStore = File('${dir.path}/missing-dir/pace-v1.json');
      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(PaceApp(initial: wsB, store: badStore));
      await tester.pumpAndSettle();
      final stateBad = tester.state<PaceState>(find.byType(PaceHome));
      final beforeFailProfile = stateBad.profileKey;
      final beforeFailGen = stateBad.reminderGeneration;
      final err = await tester.runAsync<Object?>(() async {
        try {
          await stateBad.commitCloudForTest(
            wsA,
            switchProfile: true,
            pull: false,
          );
          return null;
        } catch (e) {
          return e;
        }
      });
      expect(err, isA<CloudException>());
      expect(stateBad.profileKey, beforeFailProfile);
      expect(stateBad.reminderGeneration, beforeFailGen);

      // 6. Restart from disk restores exact identity and reminderGeneration.
      final restored = (await tester.runAsync(() => readCalendar(file)))!;
      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(PaceApp(initial: restored, store: file));
      await tester.pumpAndSettle();
      final reopened = tester.state<PaceState>(find.byType(PaceHome));
      expect(reopened, isNot(same(stateBad)));
      expect(reopened.reminderGeneration, genAfterSwitch);
      expect(reopened.cloudBinding?['username'], 'bob');
      expect(reopened.data.single['t'], '乙同ID日程');

      await tester.pumpWidget(const SizedBox());
    },
  );
}
