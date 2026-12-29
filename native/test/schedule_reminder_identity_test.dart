import 'package:flutter_test/flutter_test.dart';
import 'package:pace/schedule_cutover_sync.dart';

const _scope = 'ab230000-0000-4444-8000-000000000001';
const _task = 'ab230000-0000-5444-8000-000000000002';
const _meeting = 'ab230000-0000-4444-8000-000000000003';
const _countdown = 'ab230000-0000-4444-8000-000000000004';
const _extra = 'ab230000-0000-4444-8000-000000000005';

Map<String, dynamic> _row(int id, String uuid) => {
  'id': id,
  'cloudId': uuid,
  't': '同名事项',
};

Map<String, dynamic> _workspace() => {
  'seq': 6,
  'reminderGeneration': '1' * 32,
  'cloud': {
    'origin': 'https://example.invalid',
    'username': 'alice',
    'scheduleNamespace': _scope,
  },
  'data': [_row(2, _task), _row(3, _meeting)],
  'countdowns': [_row(4, _countdown)],
};

void main() {
  test('常规增量允许同云 ID 的改名、重新排序及使用新编号的新增', () {
    final before = _workspace();
    final after = _workspace();
    after['data'] = [_row(3, _meeting), _row(2, _task)..['t'] = '改名后'];
    expect(preservesScheduleTargets(before, after), isTrue);
    after['data'] = [_row(2, _task), _row(7, _extra)];
    after['seq'] = 7;
    expect(preservesScheduleTargets(before, after), isTrue);
    after['data'] = [_row(7, _extra)];
    expect(preservesScheduleTargets(before, after), isFalse);
  });

  test('同名同编号不能替代账号、服务、迁移批次或已有本机标识', () {
    final before = _workspace();
    for (final field
        in {
          'origin': 'https://another.invalid',
          'username': 'bob',
          'scheduleNamespace': _extra,
        }.entries) {
      final after = _workspace();
      after['cloud'][field.key] = field.value;
      expect(
        preservesScheduleTargets(before, after),
        isFalse,
        reason: field.key,
      );
      after['cloud'].remove(field.key);
      expect(
        preservesScheduleTargets(after, after),
        isFalse,
        reason: field.key,
      );
    }
    for (final marker in [null, '', 'a' * 31, 'a' * 32]) {
      final after = _workspace()..['reminderGeneration'] = marker;
      expect(preservesScheduleTargets(before, after), isFalse);
    }
    final missing = _workspace()..remove('reminderGeneration');
    expect(preservesScheduleTargets(missing, missing), isFalse);
  });

  test('拒绝复用旧编号、调换云 ID、重复和缺失的日程映射', () {
    final before = _workspace();
    for (final rows in [
      [_row(2, _meeting), _row(3, _task)],
      [_row(2, _task), _row(3, _extra)],
      [_row(2, _task), _row(1, _extra)],
      [_row(2, _task), _row(7, _meeting)],
      [_row(2, _task), _row(7, _task)],
      [_row(2, _task), _row(2, _extra)],
      [_row(2, _task), _row(7, '')],
      [_row(2, _task), _row(7, _extra)..remove('cloudId')],
      [_row(2, _task), _row(8, _extra)],
    ]) {
      final after =
          _workspace()
            ..['seq'] = 7
            ..['data'] = rows;
      expect(
        preservesScheduleTargets(before, after),
        isFalse,
        reason: rows.toString(),
      );
    }
    final duplicate = _workspace()..['data'] = [_row(2, _task), _row(2, _task)];
    expect(preservesScheduleTargets(duplicate, before), isFalse);
    expect(
      preservesScheduleTargets(before, _workspace()..['seq'] = 5),
      isFalse,
    );
  });

  test('日程保持原样也要核对共用标识的桌面倒数日', () {
    final before = _workspace();
    final replaced = _workspace()..['countdowns'] = [_row(4, _extra)];
    expect(preservesScheduleTargets(before, replaced), isFalse);
    final malformed = _workspace()..['countdowns'] = [null];
    expect(preservesScheduleTargets(before, malformed), isFalse);
  });
}
