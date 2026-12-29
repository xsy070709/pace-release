import 'dart:io';
import 'dart:math';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const simulator = String.fromEnvironment('PACE_EVENTKIT_TEST_SIMULATOR');

  testWidgets('EventKit 新增可重试，更新保留标识，旧快照不得覆盖新内容', (tester) async {
    // Never select a real device or a developer's normal calendar for this test.
    final dir = await getApplicationSupportDirectory();
    expect(simulator, matches(RegExp(r'^[0-9A-Fa-f-]{36}$')));
    expect(dir.path, contains('/CoreSimulator/Devices/$simulator/'));
    const channel = MethodChannel('pace/device_calendar');
    Future<Map> call(String method, [Map? args]) async =>
        (await channel.invokeMethod<Map>(method, args))!;
    expect((await call('access'))['write'], isTrue);
    final calendars = (await channel.invokeListMethod('calendars'))!;
    final key = calendars.firstWhere((row) => row['writable'] == true)['key'];
    final random = Random.secure();
    final uid =
        List.generate(
          16,
          (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
        ).join();
    final marker = 'pace://event/$uid';
    final now = DateTime.now();
    final start =
        DateTime(now.year, now.month, now.day, 12).millisecondsSinceEpoch;
    final event = {
      'title': 'PACE EventKit test',
      'start': start,
      'end': start + 3600000,
      'location': 'Test room',
      'description': 'Test note',
    };
    final insert = {'calendar': key, 'event': event, 'marker': marker};
    final id = (await call('insert', insert))['id'];
    expect(id, isNotEmpty);
    expect((await call('insert', insert))['id'], id);
    Future<Map> read() async {
      final snapshot = await call('snapshot', {
        'calendar': key,
        'includeDescription': true,
      });
      expect(snapshot['writeStartMs'], lessThan(start));
      expect(snapshot['writeEndMs'], greaterThan(start));
      return (snapshot['events'] as List).singleWhere(
        (row) => row['marker'] == marker,
      );
    }

    final before = await read();
    expect(before['id'], id);
    expect(before['sourceUid'], isNot(id));
    expect(before['description'], event['description']);
    final update = {
      'calendar': key,
      'id': id,
      'previousId': id,
      'localMarker': marker,
      'before': before,
      'event': {...event, 'title': 'Updated'},
    };
    expect((await call('update', update))['id'], id);
    await expectLater(
      call('update', {
        ...update,
        'event': {...event, 'title': 'Stale'},
      }),
      throwsA(
        isA<PlatformException>().having(
          (e) => e.code,
          'code',
          'calendar_changed',
        ),
      ),
    );
    final after = await read();
    expect(after['id'], id);
    expect(after['title'], 'Updated');
    expect(after['location'], event['location']);
  }, skip: !Platform.isIOS || simulator.isEmpty);
}
