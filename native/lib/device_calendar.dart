part of 'main.dart';

const _deviceCalendarChannel = MethodChannel('pace/device_calendar');

String _newDeviceEventId() {
  final random = math.Random.secure();
  return List.generate(
    16,
    (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();
}

final _deviceDates = DeviceDates();

// EventKit can only verify writes inside its snapshot window. Check before
// recording a pending insertion, which would otherwise block later exports.
bool _inCalendarWriteWindow(Obj snapshot, Obj event) {
  final start = snapshot['writeStartMs'], end = snapshot['writeEndMs'];
  if (start == null && end == null) return true;
  if (start is! int || end is! int) return false;
  // All-day values are local civil dates with an exclusive end date.
  int instant(dynamic value) =>
      value is int
          ? value
          : DateTime.parse(value as String).millisecondsSinceEpoch;
  return instant(event['start']) >= start && instant(event['end']) <= end;
}

Obj _deviceSource(Obj row) => {
  for (final field in ['sourceUid', 'marker', 'zone', 'endZone'])
    field: row[field] ?? '',
};

Obj _deviceMapping(Obj row, Obj event, {bool exported = false}) => {
  'id': row['id'],
  'base': event,
  'wall': _deviceDates.bounds(event),
  ..._deviceSource(row),
  if (exported) 'exported': true,
};

// Provenance stays in this account's deviceCalendars, never in cloud records.
// Old versions already stored a PACE marker on their write receipts.
bool _writebackOrigin(String uid, Map record) =>
    record['exported'] == true ||
    record['marker'] == 'pace://event/$uid' ||
    record['id'] == null && record['base'] is Map;

bool _samePhoneContent(Map? a, Map? b) {
  if (a == null || b == null) return false;
  // Older receipts omitted description. Empty and absent are equivalent, but
  // non-empty text, full bounds and location must agree.
  return sameSyncValue(
    {...a, 'description': a['description'] ?? ''},
    {...b, 'description': b['description'] ?? ''},
  );
}

Obj? _writeableSchedule(Obj item, {Map? base}) {
  if (item['task'] == true ||
      item['series'] != null ||
      item['rep'] != null && item['rep'] != 0 && item['rep'] != '') {
    return null;
  }
  return _deviceDates.write(item, base: base);
}

bool _mappedUid(Obj mappings, Object? uid) =>
    uid is String && mappings.values.any((m) => m is Map && m.containsKey(uid));

bool _unlinkedTargetMatch(Obj mappings, List<Obj> data, Obj phone) => data.any(
  (item) =>
      !_mappedUid(mappings, item['device_uid']) &&
      _samePhoneContent(_writeableSchedule(item, base: phone), phone),
);

// A provider may copy an outbound event, replace its numeric ID, strip the
// custom URI, or reassign the provider UID. Never infer *identity* from
// content in these cases. Hold only plausible echoes for review, rather
// than creating another cloud event or deleting either original.
bool _possibleWritebackEcho(Obj mappings, String key, Obj row, Obj phone) {
  for (final sourceCalendar in mappings.entries) {
    if (sourceCalendar.value is! Map) continue;
    for (final entry in (sourceCalendar.value as Map).entries) {
      if (entry.key is! String || entry.value is! Map) continue;
      final record = entry.value as Map;
      if (!_writebackOrigin(entry.key as String, record)) continue;
      final source = row['sourceUid'];
      // Comparable content alone in a different calendar is not evidence:
      // independently scheduled meetings across two accounts are real data.
      if ((source is String &&
              source.isNotEmpty &&
              source == record['sourceUid'] &&
              (sourceCalendar.key == key ||
                  _samePhoneContent(record['base'] as Map?, phone))) ||
          (sourceCalendar.key == key &&
              _samePhoneContent(record['base'] as Map?, phone))) {
        return true;
      }
    }
  }
  return false;
}

// An existing provider row already bound to some independent PACE record
// does not prohibit another separately created PACE appointment.
bool _hasProviderMapping(Obj map, Obj row) => map.entries.any((entry) {
  final record = entry.value as Map;
  return record['id'] == row['id'] ||
      (row['sourceUid'] is String &&
          row['sourceUid'] != '' &&
          record['sourceUid'] == row['sourceUid']) ||
      row['marker'] == 'pace://event/${entry.key}';
});

Set<String> _duplicates(List<Obj> rows, String field) {
  final seen = <String>{};
  return {
    for (final value in rows.map((row) => row[field]).whereType<String>())
      if (value.isNotEmpty && !seen.add(value)) value,
  };
}

extension DeviceCalendarView on PaceState {
  void openDeviceCalendar() {
    if (_phoneRunning) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('正在核对手机日历，请稍后打开')));
      return;
    }
    _workspaceDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _DeviceCalendarDialog(owner: this),
    );
  }
}

class _DeviceCalendarDialog extends StatefulWidget {
  const _DeviceCalendarDialog({required this.owner});
  final PaceState owner;

  @override
  State<_DeviceCalendarDialog> createState() => _DeviceCalendarDialogState();
}

class _DeviceCalendarDialogState extends State<_DeviceCalendarDialog> {
  late final _WorkspaceScope _scope;
  DeviceCalendarSyncLedger? _ledger;

  bool get _active =>
      mounted && widget.owner.mounted && widget.owner.sameScope(_scope);
  List<Obj> calendars = [];
  final selected = <String>{};
  final results = <String, String>{};
  final failures = <String>{};
  final _echoRows = <String, List<Obj>>{};
  bool busy = false;
  String status = '选择要整合的手机日历。';

  String? get _haltMessage => switch (_ledger?.haltReason) {
    WritebackHaltReason.permissionRevoked => '写入权限已撤销，已暂停写回手机日历，请重新授权并核对。',
    WritebackHaltReason.targetCalendarMissing => '原写回目标日历已从设备消失，已暂停写回，请重新核对。',
    WritebackHaltReason.serverEpochChanged => '云端数据已恢复，已暂停写回手机日历，请先重新核对。',
    WritebackHaltReason.sourceMissing => '授权的读取来源已变化，请重新核对日历。',
    WritebackHaltReason.zoneChanged => '设备时区已变化。请关闭自动同步并核对日程时间后重新配置。',
    null => null,
  };

  @override
  void initState() {
    super.initState();
    _scope = widget.owner.activeScope;
    unawaited(load());
  }

  Future<void> load() async {
    setState(() {
      busy = true;
      status = '正在读取手机日历…';
    });
    try {
      final granted = await _deviceCalendarChannel.invokeMethod<bool>(
        'permission',
      );
      if (!_active) return;
      if (granted != true) {
        _ledger = widget.owner.deviceCalendarLedger();
        if (_ledger != null && _ledger!.automatic) {
          await _guardPhone(_ledger!, widget.owner, {}, []);
        }
        throw const FormatException('请在系统设置中允许步调读取日历。');
      }
      final rows = await _phoneSources();
      if (!_active) return;
      calendars = rows;
      _echoRows.addAll(
        widget.owner._phoneEchoRows.map(
          (key, rows) => MapEntry(key, rows.map(Obj.from).toList()),
        ),
      );
      _ledger = widget.owner.deviceCalendarLedger();
      final ledger = _ledger;
      if (ledger != null &&
          (ledger.automatic || ledger.needsWrite || ledger.writebackHalted)) {
        final access = await _calendarAccess();
        if (!_active) return;
        await _guardPhone(ledger, widget.owner, access, rows);
        if (!_active) return;
        selected.addAll(
          ledger.readSourceKeys.where((k) => rows.any((r) => r['key'] == k)),
        );
      }
      if (calendars.isEmpty)
        status = '没有可读取的手机日历。';
      else {
        if (calendars.length == 1 && _ledger?.automatic != true)
          selected.add(calendars.single['key']);
        status = '批量读取不会改动手机日历。写入时单独确认一个目标。';
      }
    } on PlatformException {
      status = '无法读取手机日历。';
    } on FormatException catch (e) {
      status = e.message;
    } catch (_) {
      status = '无法核对本地日历策略，已暂停写入。';
      calendars = [];
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<String?> confirmExport() async {
    final writable = calendars.where((c) => c['writable'] == true).toList();
    // Reading selections are never reused as write destinations.
    String? target =
        calendars.length == 1 ? writable.single['key'] as String : null;
    return _workspaceDialog<String>(
      owner: widget.owner,
      context: context,
      builder:
          (ctx) => StatefulBuilder(
            builder:
                (ctx, refresh) => AlertDialog(
                  scrollable: true,
                  title: const Text('写入手机日历'),
                  content: SizedBox(
                    width: 360,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        const Text(
                          '只写入一个目标日历。包括未关联的本机日程和已关联此日历的修改，其他来源的日程不会转写。',
                        ),
                        const SizedBox(height: 12),
                        if (calendars.length == 1)
                          Text('写入目标 · ${writable.single['label']}')
                        else ...[
                          const Text('请选择写入目标'),
                          for (final c in writable)
                            CheckboxListTile(
                              key: ValueKey('target-${c['key']}'),
                              contentPadding: EdgeInsets.zero,
                              title: Text(c['label']),
                              value: target == c['key'],
                              onChanged:
                                  (on) => refresh(
                                    () => target = on == true ? c['key'] : null,
                                  ),
                            ),
                        ],
                      ],
                    ),
                  ),
                  actions: [
                    TextButton(
                      onPressed: () => Navigator.pop(ctx),
                      child: const Text('取消'),
                    ),
                    FilledButton(
                      onPressed:
                          target == null
                              ? null
                              : () => Navigator.pop(ctx, target),
                      child: const Text('继续'),
                    ),
                  ],
                ),
          ),
    );
  }

  Future<void> readSelected({bool retry = false}) async {
    if (busy || !_active) return;
    final chosen =
        calendars
            .where(
              (c) =>
                  selected.contains(c['key']) &&
                  (!retry || failures.contains(c['key'])),
            )
            .toList();
    if (chosen.isEmpty) return;
    await runSources(chosen, export: false);
  }

  Future<void> writeOne() async {
    if (busy || !_active) return;
    final key = await confirmExport();
    if (!_active || busy || key == null) return;
    final targets =
        calendars
            .where((c) => c['writable'] == true && c['key'] == key)
            .toList();
    if (targets.length == 1) await runSources(targets, export: true);
  }

  Iterable<String> pendingFor(Obj source) {
    final records = widget.owner.deviceCalendars[source['key']] as Map? ?? {};
    return records.keys.whereType<String>().where(
      (key) => records[key]['id'] == null,
    );
  }

  Future<void> configureAuto({bool readOnly = false}) async {
    final owner = widget.owner;
    final ledger = _ledger;
    var epoch = _phoneEpoch(owner);
    final initialize = readOnly && owner._cloud.canInitializeEmptySchedule;
    if (!_active ||
        busy ||
        ledger == null ||
        ledger.writebackHalted ||
        (!initialize && (!owner._cloud.scheduleCutoverActive || epoch == null)))
      return;
    // The primary action explicitly authorizes the sources named on its label.
    // Never infer write or delete permission from a calendar read selection.
    final chosen = <String>{
      if (readOnly && selected.isEmpty)
        ...calendars.map((r) => r['key'] as String)
      else
        ...selected,
    };
    if (readOnly && chosen.isEmpty) return;
    String? target;
    var origins = false, deletions = false;
    final approved =
        readOnly
            ? true
            : await _workspaceDialog<bool>(
              owner: owner,
              context: context,
              builder:
                  (ctx) => StatefulBuilder(
                    builder:
                        (ctx, refresh) => AlertDialog(
                          scrollable: true,
                          title: const Text('配置前台自动同步'),
                          content: SizedBox(
                            width: 380,
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  '账号 ${owner._cloud.client?.username}。已选来源和目标中的日程会同步到该账号的其他设备。',
                                ),
                                Text(
                                  '读取来源 · ${calendars.where((r) => chosen.contains(r['key'])).map((r) => r['label']).join('、')}',
                                ),
                                const Text('可选一个新增写入目标。未选择时只向云端汇总。'),
                                for (final row in calendars.where(
                                  (r) => r['writable'] == true,
                                ))
                                  CheckboxListTile(
                                    key: ValueKey('auto-target-${row['key']}'),
                                    value: target == row['key'],
                                    title: Text(row['label']),
                                    onChanged:
                                        (on) => refresh(
                                          () =>
                                              target =
                                                  on == true
                                                      ? row['key']
                                                      : null,
                                        ),
                                  ),
                                if (chosen.isNotEmpty)
                                  CheckboxListTile(
                                    key: const ValueKey('auto-update-origins'),
                                    value: origins,
                                    title: const Text('允许更新已选可写来源中唯一关联的原件'),
                                    onChanged:
                                        (v) =>
                                            refresh(() => origins = v == true),
                                  ),
                                if (!_appleHost)
                                  CheckboxListTile(
                                    key: const ValueKey('auto-deletions'),
                                    value: deletions,
                                    title: const Text('传播已核实的删除'),
                                    subtitle: const Text(
                                      '可能删除账号日程或已授权日历中的原件。仅列表缺失时不删除。',
                                    ),
                                    onChanged:
                                        (v) => refresh(
                                          () => deletions = v == true,
                                        ),
                                  ),
                                const Text(
                                  '仅限同一设备时区的合成测试。支持标题、日期、时间、地点和说明。全天结束日不含当天。循环与例外、邀请、任务、取消状态和系统提醒不自动复制。起止含秒或毫秒的日程将被跳过。请保持步调在前台。',
                                ),
                              ],
                            ),
                          ),
                          actions: [
                            TextButton(
                              onPressed: () => Navigator.pop(ctx, false),
                              child: const Text('取消'),
                            ),
                            FilledButton(
                              onPressed:
                                  target == null && chosen.isEmpty
                                      ? null
                                      : () => Navigator.pop(ctx, true),
                              child: const Text('确认开启自动同步'),
                            ),
                          ],
                        ),
                  ),
            );
    if (approved != true || !_active || epoch != _phoneEpoch(owner)) return;
    setState(() => busy = true);
    try {
      if (initialize) {
        final session = owner._cloud.client;
        await owner._cloud.migrateScheduleToIncremental(emptyOnly: true);
        if (!_active || session != owner._cloud.client) return;
        epoch = _phoneEpoch(owner);
        if (!owner._cloud.scheduleCutoverActive || epoch == null) {
          throw const FormatException('暂时无法启用日历同步，请稍后再试。原日历未修改。');
        }
      }
      if ((target != null || origins) &&
          await _deviceCalendarChannel.invokeMethod<bool>('writePermission') !=
              true) {
        throw const FormatException('未获得写权限，未启用自动同步。');
      }
      if (!_active) return;
      final access = await _calendarAccess();
      if (!_active) return;
      final sources = await _phoneSources();
      if (!_active) return;
      if (epoch != _phoneEpoch(owner) ||
          access['read'] != true ||
          access['zone'] is! String ||
          (target != null || origins) && access['write'] != true ||
          !sources.map((r) => r['key']).toSet().containsAll(chosen) ||
          target != null &&
              !sources.any(
                (r) => r['key'] == target && r['writable'] == true,
              )) {
        throw const FormatException('授权、目标或云端版本已变化，请重新核对。');
      }
      await ledger.setPolicy(
        activeScope: _scope.scope,
        readSourceKeys: chosen,
        writeTargetKey: target,
        syncEpoch: epoch,
        automatic: true,
        updateOrigins: origins,
        propagateDeletes: deletions,
        deviceZone: access['zone'],
      );
      status = '已连接日历，关闭此窗口后开始自动同步。';
      owner._cloud.refreshCalendarObservation();
      owner._cloud._schedule(_cloudDebounce);
    } on FormatException catch (e) {
      status = e.message;
    } catch (_) {
      status = '未能保存自动同步设置，请核对权限和本机文件。';
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  String details(Obj e) {
    String time(dynamic value) =>
        value is int
            ? DateTime.fromMillisecondsSinceEpoch(
              value,
            ).toIso8601String().substring(0, 16).replaceFirst('T', ' ')
            : value.toString();
    return [
      e['title'],
      '${time(e['start'])} 至 ${time(e['end'])}${e['allDay'] == true ? '（不含结束日）' : ''}',
      '地点  ${e['location'] == '' ? '未填写' : e['location']}',
      '说明  ${e['description'] == '' ? '未填写' : e['description']}',
    ].join('\n');
  }

  Map<String, String> get _diagnosticLabels => {
    for (final c in calendars)
      if (c['key'] is String && c['label'] is String) c['key']: c['label'],
  };

  Future<void> reviewDifference(_PhoneDifference difference) async {
    final owner = widget.owner;
    if (!_active ||
        busy ||
        _ledger?.writebackHalted != false ||
        owner._phoneRunning)
      return;
    final selection = await _workspaceDialog<_PhoneDecision>(
      owner: owner,
      context: context,
      builder:
          (ctx) => AlertDialog(
            scrollable: true,
            title: const Text('两端都改过这条日程'),
            content: SizedBox(
              width: 400,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '步调 · ${owner._cloud.client?.username}',
                    style: Theme.of(ctx).textTheme.titleSmall,
                  ),
                  Text(details(difference.pace)),
                  const Divider(),
                  Text(
                    '手机 · ${calendars.where((c) => c['key'] == difference.calendar).firstOrNull?['label'] ?? '来源待核实'}',
                    style: Theme.of(ctx).textTheme.titleSmall,
                  ),
                  Text(details(difference.phone)),
                  const Divider(),
                  const Text('关闭日历窗口后，两端内容和授权仍与此处一致才会替换另一份。'),
                  if (!difference.canWrite)
                    const Text('未授权更新该来源，只能保留手机内容或暂不处理。'),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('暂不处理'),
              ),
              if (difference.canWrite)
                TextButton(
                  onPressed: () => Navigator.pop(ctx, _PhoneDecision.keepPace),
                  child: const Text('用步调更新手机'),
                ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, _PhoneDecision.keepPhone),
                child: const Text('用手机更新步调'),
              ),
            ],
          ),
    );
    if (selection == null ||
        !_active ||
        !owner._phoneDifferences.contains(difference))
      return;
    setState(() {
      owner._phoneDecisions[difference.token] = selection;
      status = '已选择，关闭后重新核对。内容变化时请再次选择。';
    });
  }

  Future<void> disableAuto() async {
    if (!_active || busy || _ledger == null) return;
    setState(() => busy = true);
    try {
      await _ledger!.disable(_scope.scope);
      if (!_active) return;
      widget.owner._clearPhoneReview();
      widget.owner._cloud.refreshCalendarObservation();
      status = '已停用自动同步，原件和映射已保留。';
    } catch (_) {
      status = '设置未保存，请重试。';
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> reconcileWriteback() async {
    if (busy || !widget.owner.sameScope(_scope)) return;
    setState(() {
      busy = true;
      status = '正在重新核对手机日历权限与目标…';
    });
    try {
      final granted = await _deviceCalendarChannel.invokeMethod<bool>(
        'permission',
      );
      if (granted != true) throw const FormatException('请在系统设置中允许步调读取日历。');
      if (!_active) return;
      final ledger = widget.owner.deviceCalendarLedger();
      if (ledger == null) throw const FormatException('无法读取本地日历策略');
      _ledger = ledger;
      if (ledger.needsWrite)
        await _deviceCalendarChannel.invokeMethod<bool>('writePermission');
      if (!_active) return;
      final access = await _calendarAccess();
      if (!_active) return;
      calendars = await _phoneSources();
      if (!_active) return;
      // Fetch the chosen sources again before lifting the guard. In
      // particular, an unavailable target must not briefly become writable.
      if (ledger.automatic) {
        for (final row in calendars.where((c) => ledger.reads(c['key']))) {
          final snap = await _deviceCalendarChannel.invokeMethod<Map>(
            'snapshot',
            {'calendar': row['key']},
          );
          if (!_active) return;
          if (snap?['events'] is! List || snap?['skipped'] is! int) {
            throw const FormatException('重新读取未核实，已保持停写');
          }
        }
      }
      await _guardPhone(
        ledger,
        widget.owner,
        access,
        calendars,
        reviewed: true,
      );
      status =
          _ledger?.writebackHalted == true
              ? (_haltMessage ?? '仍需核对手机日历权限与目标。')
              : '核对完成，已恢复写入手机日历。';
    } on PlatformException {
      status = '无法读取手机日历。';
    } on FormatException catch (e) {
      status = e.message;
    } catch (_) {
      status = '无法核对本地日历策略，已暂停写入。';
      calendars = [];
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> runSources(
    List<Obj> sources, {
    required bool export,
    String? review,
  }) async {
    if (busy ||
        !_active ||
        widget.owner._phoneRunning ||
        (export && (sources.length != 1 || _ledger?.writebackHalted == true)))
      return;
    if (_ledger?.automatic == true && review == null) {
      setState(() => status = '自动同步已开启。请先暂停自动同步再调整手动读写。');
      return;
    }
    setState(() {
      busy = true;
      status = export ? '正在申请写入权限…' : '正在读取，手机日历不会被修改。';
    });
    int completed = 0;
    try {
      if (export &&
          await _deviceCalendarChannel.invokeMethod<bool>('writePermission') !=
              true) {
        if (_ledger != null && widget.owner.sameScope(_scope)) {
          await _ledger!.checkEnvironmentAndGuardWriteback(
            activeScope: _scope.scope,
            hasWritePermission: false,
            availableCalendarKeys: {
              for (final c in calendars) c['key'] as String,
            },
            currentSyncEpoch: _phoneEpoch(widget.owner),
          );
        }
        status = '未获写入权限。仍可单独读取手机日历。';
        return;
      }
      if (export &&
          sources.length == 1 &&
          _ledger != null &&
          widget.owner.sameScope(_scope)) {
        await _ledger!.setPolicy(
          activeScope: _scope.scope,
          readSourceKeys: selected,
          writeTargetKey: sources.single['key'] as String,
          syncEpoch: _phoneEpoch(widget.owner),
        );
      }
      for (final source in sources) {
        if (!_active) return;
        final key = source['key'] as String;
        setState(() => results[key] = export ? '核对写入目标…' : '正在读取…');
        try {
          results[key] = await syncOne(source, export: export, review: review);
          failures.remove(key);
          completed++;
        } on PlatformException catch (e) {
          results[key] =
              e.code == 'permission'
                  ? '权限不足，请重新授权后读取。'
                  : export
                  ? '写入未核实，请先重新读取。'
                  : '读取失败，可单独重试。';
          failures.add(key);
        } on _CalendarInvalidated {
          results[key] = '本机内容已变化或写入未核实，请重开核对。';
          failures.add(key);
          break;
        } on FormatException catch (e) {
          results[key] = e.message;
          failures.add(key);
        } catch (_) {
          results[key] = export ? '写入未核实，请先重新读取。' : '来源数据异常，请重新读取。';
          failures.add(key);
        }
        if (mounted) setState(() {});
      }
      status =
          export || review != null
              ? '请核对目标日历下方的结果。'
              : '已读取 $completed/${sources.length} 个日历。详情见各来源。';
    } catch (_) {
      status = '无法申请日历权限，请稍后重试。';
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<String> syncOne(
    Obj source, {
    required bool export,
    String? review,
  }) async {
    final owner = widget.owner;
    final calendar = source['key'] as String;
    if (export && source['writable'] != true)
      throw const FormatException('此日历只读。');
    final data = owner.data.map(Obj.from).toList();
    var seq = owner.seq;
    var before = jsonEncode(owner.workspace);
    final mappings = Obj.from(owner.deviceCalendars[calendar] as Map? ?? {});
    final foreign = {
      for (final entry in owner.deviceCalendars.entries)
        if (entry.key != calendar)
          ...(entry.value as Map).keys.whereType<String>(),
    };
    bool current() =>
        mounted &&
        owner.mounted &&
        !owner._writeBlocked &&
        owner.sameScope(_scope) &&
        jsonEncode(owner.workspace) == before;
    void checkCurrent() {
      if (!current()) throw const _CalendarInvalidated();
    }

    // A read stages an entire source, then publishes its rows and source
    // mappings only after the existing serialized file write/readback.
    Future<void> persist() async {
      checkCurrent();
      final calendars = {
        ...owner.deviceCalendars,
        if (mappings.isNotEmpty || owner.deviceCalendars.containsKey(calendar))
          calendar: Obj.from(mappings),
      };
      final raw = jsonEncode({
        ...owner.workspace,
        'data': data,
        'seq': seq,
        if (calendars.isNotEmpty) 'deviceCalendars': calendars,
      });
      if (before == raw) return;
      void publish() {
        owner.setState(() {
          owner.data = data.map(Obj.from).toList();
          owner.seq = seq;
          owner.deviceCalendars = calendars;
          owner.undo = null;
          owner.resetSelection();
          before = jsonEncode(owner.workspace);
        });
      }

      final file = owner.widget.store;
      if (file == null) {
        if (!current()) throw const _CalendarInvalidated();
        publish();
      } else if (!await owner._writeWorkspace(
        file,
        raw,
        current: current,
        publish: publish,
        expectedScope: _scope,
      )) {
        throw const FormatException('本机保存失败，请核对后重新读取。');
      }
    }

    var imported = 0,
        updated = 0,
        written = 0,
        conflicts = 0,
        skipped = 0,
        pending = 0;
    checkCurrent();
    final snapshot = Obj.from(
      (await _deviceCalendarChannel.invokeMethod<Map>('snapshot', {
        'calendar': calendar,
        'includeDescription': true,
      }))!,
    );
    checkCurrent();
    skipped = snapshot['skipped'] as int;
    final rows =
        (snapshot['events'] as List).map((e) => Obj.from(e as Map)).toList();
    final hidden =
        (snapshot['skippedIdentities'] as List? ?? [])
            .map((e) => Obj.from(e as Map))
            .toList();
    if (hidden.length != skipped ||
        hidden.any(
          (e) =>
              e['id'] is! String ||
              e['sourceUid'] is! String ||
              e['marker'] is! String,
        )) {
      throw const FormatException('无法确认被跳过的日程身份，请手动核对。');
    }
    final identities = [...rows, ...hidden];
    final allMappings = <String, dynamic>{
      ...owner.deviceCalendars,
      calendar: mappings,
    };
    final priorEcho =
        review?.startsWith('echo:') == true
            ? _echoRows[calendar]
                ?.where((row) => row['id'] == review!.substring(5))
                .singleOrNull
            : null;
    if (review?.startsWith('echo:') == true) {
      _echoRows[calendar]?.removeWhere(
        (row) => row['id'] == review!.substring(5),
      );
    } else {
      _echoRows.remove(calendar);
    }
    void holdEcho(Obj row) {
      final held = _echoRows.putIfAbsent(calendar, () => []);
      if (!held.any((r) => r['id'] == row['id'])) {
        held.add(Obj.from(row));
      }
    }

    final allIds = identities.map((e) => e['id']).toSet();
    final markerIds = {
      for (final e in identities)
        if ((e['marker'] as String? ?? '').startsWith('pace://event/'))
          e['marker']: e['id'],
    };
    // A provider can accept an insert, drop the app marker and lose the
    // response. In that case neither matching by title nor inserting again
    // is safe. Continue reading known links; hold only new associations.
    final seen = <String>{};
    final repeatedIds = _duplicates(identities, 'id');
    final repeatedUids = _duplicates(identities, 'sourceUid');
    final repeatedMarkers = _duplicates(identities, 'marker');
    final unresolved =
        mappings.entries
            .where(
              (e) =>
                  (e.value as Map)['id'] == null &&
                  !markerIds.containsKey('pace://event/${e.key}'),
            )
            .map((e) => e.key)
            .toSet();
    if (review?.startsWith('echo:') == true) {
      // Recheck the exact observed row, including provider identity and
      // content. An explicit independent import is never a phone mutation.
      final candidate =
          rows.where((row) => row['id'] == review!.substring(5)).singleOrNull;
      if (priorEcho == null ||
          candidate == null ||
          !sameSyncValue(priorEcho, candidate) ||
          repeatedIds.contains(candidate['id']) ||
          repeatedUids.contains(candidate['sourceUid']) ||
          (candidate['marker'] ?? '') != '' ||
          _hasProviderMapping(mappings, candidate)) {
        return '日历身份已变化，请先重新读取。';
      }
      final phone = _deviceDates.read(candidate);
      if (phone == null) return '日历内容已变化，请先重新读取。';
      final association =
          data
              .where(
                (item) =>
                    !_mappedUid(allMappings, item['device_uid']) &&
                    _samePhoneContent(
                      _writeableSchedule(item, base: phone),
                      phone,
                    ),
              )
              .singleOrNull;
      final choice = await _workspaceDialog<String>(
        owner: owner,
        context: context,
        builder:
            (ctx) => AlertDialog(
              scrollable: true,
              title: const Text('核对可能重复的日程'),
              content: Text(
                '${source['label']}\n${details(phone)}\n\n'
                '这条手机日程可能来自步调之前的写回，也可能是真正独立的安排。'
                '暂不处理不会改动任何原件；只有确认它是独立安排时才导入。',
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(ctx, 'hold'),
                  child: const Text('暂不处理'),
                ),
                if (association != null)
                  TextButton(
                    onPressed: () => Navigator.pop(ctx, 'link'),
                    child: const Text('确认是同一日程'),
                  ),
                FilledButton(
                  onPressed: () => Navigator.pop(ctx, 'separate'),
                  child: const Text('作为独立日程导入'),
                ),
              ],
            ),
      );
      if (choice != 'separate' && choice != 'link') {
        holdEcho(candidate);
        return '已保留两端原件，未重复导入。';
      }
      checkCurrent();
      final check = await _deviceCalendarChannel.invokeMethod<Map>('snapshot', {
        'calendar': calendar,
        'includeDescription': true,
      });
      checkCurrent();
      if (!sameSyncValue(check, snapshot)) return '日历已变化，请重新核对。';
      if (choice == 'link' && association != null) {
        final existing = association['device_uid'];
        if (existing != null &&
            (existing is! String ||
                !RegExp(r'^[0-9a-f]{32}$').hasMatch(existing) ||
                data.where((item) => item['device_uid'] == existing).length !=
                    1)) {
          return '本机标识不唯一，请手动核对。';
        }
        final uid = existing as String? ?? _newDeviceEventId();
        association['device_uid'] = uid;
        mappings[uid] = _deviceMapping(candidate, phone);
        await persist();
        return '已关联同一日程，未改动手机。';
      }
      if (choice != 'separate') return '日历已变化，请重新读取。';
      final uid = _newDeviceEventId();
      final item = owner.fresh(schedule: true)..['rem'] = 0;
      _deviceDates.apply(item, phone);
      item.addAll({'id': ++seq, 'device_uid': uid});
      data.add(item);
      mappings[uid] = _deviceMapping(candidate, phone);
      await persist();
      return '已作为独立日程导入，未改动手机。';
    }
    if (review != null) {
      if (!unresolved.contains(review)) return '标记已变化，请先重新读取。';
      final own = data.where((e) => e['device_uid'] == review).toList();
      if (own.length > 1 || foreign.contains(review)) return '本机标识不唯一，请手动核对。';
      final original = Obj.from(mappings[review]['base']);
      final matches =
          rows.where((row) {
            final sourceUid = row['sourceUid'] as String? ?? '';
            return (row['marker'] ?? '') == '' &&
                row['id'] is String &&
                !repeatedIds.contains(row['id']) &&
                !repeatedUids.contains(sourceUid) &&
                !mappings.values.any(
                  (saved) =>
                      saved['id'] == row['id'] ||
                      (sourceUid.isNotEmpty && saved['sourceUid'] == sourceUid),
                ) &&
                mapEquals(_deviceDates.read(row), original);
          }).toList();
      final candidate =
          matches.length == 1 && own.length == 1 ? matches.single : null;
      final choice = await _workspaceDialog<String>(
        owner: owner,
        context: context,
        builder:
            (ctx) => AlertDialog(
              scrollable: true,
              title: const Text('核对待写日程'),
              content: Text(
                '${source['label']}\n${original['title']}\n'
                '上次写入结果未知。请先在手机日历核对。这里不会写入或删除手机日程。'
                '${candidate == null ? '' : '\n找到一条标题、起止和地点一致的未关联日程，手机编号 #${candidate['id']}。'}'
                '\n仅在确认手机没有新增时放弃本次写入，本机记录会保留。',
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(ctx),
                  child: const Text('暂不处理'),
                ),
                TextButton(
                  onPressed: () => Navigator.pop(ctx, 'abandon'),
                  child: const Text('确认未新增，放弃写入'),
                ),
                if (candidate != null)
                  FilledButton(
                    onPressed: () => Navigator.pop(ctx, 'link'),
                    child: const Text('关联这一条'),
                  ),
              ],
            ),
      );
      if (choice == null) return '上次写入仍待核对，勿重复写入。';
      checkCurrent();
      final check = await _deviceCalendarChannel.invokeMethod<Map>('snapshot', {
        'calendar': calendar,
        'includeDescription': true,
      });
      checkCurrent();
      if (jsonEncode(check) != jsonEncode(snapshot)) return '日历已变化，请重新核对。';
      if (choice == 'link' && candidate != null) {
        mappings[review] = _deviceMapping(candidate, original, exported: true);
      } else if (choice == 'abandon') {
        mappings.remove(review);
        if (own.isNotEmpty) own.single.remove('device_uid');
      } else {
        return '本次未处理。';
      }
      await persist();
      return choice == 'link' ? '已在本机关联原件，未写入手机。' : '已放弃本次写入，未改动手机。';
    }

    for (final row in rows) {
      final phone = _deviceDates.read(row);
      if (phone == null) {
        skipped++;
        continue;
      }
      final marker = row['marker'] as String? ?? '';
      final sourceUid = row['sourceUid'] as String? ?? '';
      if (row['id'] is! String ||
          (row['id'] as String).isEmpty ||
          repeatedIds.contains(row['id']) ||
          repeatedUids.contains(sourceUid) ||
          (marker.startsWith('pace://event/') &&
              repeatedMarkers.contains(marker))) {
        conflicts++;
        continue;
      }
      // Provider row ids may change after re-sync. Match a provider UID
      // only inside this calendar. Disagreeing identities require review.
      final match =
          mappings.entries.where((entry) {
            final previous = entry.value as Map;
            return previous['id'] == row['id'] ||
                (sourceUid.isNotEmpty && previous['sourceUid'] == sourceUid);
          }).toList();
      if (match.length > 1) {
        conflicts++;
        continue;
      }
      String? uid = match.isEmpty ? null : match.single.key;
      if (uid != null &&
          marker.startsWith('pace://event/') &&
          marker != 'pace://event/$uid') {
        conflicts++;
        continue;
      }
      if (uid == null &&
          RegExp(r'^pace://event/[0-9a-f]{32}$').hasMatch(marker)) {
        final candidate = marker.substring('pace://event/'.length);
        if (foreign.contains(candidate)) {
          conflicts++;
          continue;
        }
        if (mappings.containsKey(candidate)) {
          uid = candidate;
        } else {
          final known =
              data.where((e) => e['device_uid'] == candidate).toList();
          if (known.length > 1 ||
              (known.length == 1 &&
                  !mapEquals(
                    _deviceDates.write(known.single, base: phone),
                    phone,
                  ))) {
            conflicts++;
            continue;
          }
          if (known.length == 1) {
            if (!seen.add(candidate)) {
              conflicts++;
              continue;
            }
            mappings[candidate] = _deviceMapping(row, phone, exported: true);
            continue;
          }
          // Unknown foreign/account marker is never a new local event.
          conflicts++;
          continue;
        }
      }
      if (uid != null && foreign.contains(uid)) {
        conflicts++;
        continue;
      }
      if (uid != null && !seen.add(uid)) {
        conflicts++;
        continue;
      }
      if (uid == null || !mappings.containsKey(uid)) {
        if (export || unresolved.isNotEmpty) continue;
        if (_possibleWritebackEcho(allMappings, calendar, row, phone) ||
            (_ledger?.writeTargetKey == calendar &&
                _unlinkedTargetMatch(allMappings, data, phone))) {
          holdEcho(row);
          conflicts++;
          continue;
        }
        uid ??= _newDeviceEventId();
        // Reminders belong to the provider. Never create an extra PACE
        // reminder from the new-event editor's 15-minute default.
        final item = owner.fresh(schedule: true)..['rem'] = 0;
        _deviceDates.apply(item, phone);
        // Preserve every valid provider event, including overlapping appointments.
        item.addAll({'id': ++seq, 'device_uid': uid});
        data.add(item);
        mappings[uid] = _deviceMapping(row, phone);
        seen.add(uid);
        imported++;
        continue;
      }
      final item = data.where((e) => e['device_uid'] == uid).toList();
      if (item.length != 1) {
        conflicts++;
        continue;
      }
      final record = Obj.from(mappings[uid] as Map);
      final base = record['base'];
      final previousId = record['id'];
      final localMarker = 'pace://event/$uid';
      if ((previousId != null &&
              previousId != row['id'] &&
              allIds.contains(previousId)) ||
          (markerIds.containsKey(localMarker) &&
              markerIds[localMarker] != row['id']) ||
          repeatedMarkers.contains(localMarker) ||
          base is! Map ||
          (record['sourceUid'] != null &&
              record['sourceUid'] != '' &&
              record['sourceUid'] != sourceUid) ||
          (record['marker'] != null &&
              record['marker'] != '' &&
              record['marker'] != marker)) {
        conflicts++;
        continue;
      }
      final old = _deviceDates.read(Obj.from(base));
      if (old == null) {
        conflicts++;
        continue;
      }
      // Old manual links did not store a description. Treat a non-empty
      // local note as an independent edit, never as proof it can be erased.
      if (phone.containsKey('description') && !old.containsKey('description')) {
        final localText = item.single['remark'] ?? '';
        if (localText != '' &&
            phone['description'] != '' &&
            localText != phone['description']) {
          conflicts++;
          continue;
        }
        old['description'] = localText == phone['description'] ? localText : '';
      } else if (!phone.containsKey('description') &&
          old.containsKey('description')) {
        conflicts++;
        continue;
      }
      final wall = record['wall'] as Map?;
      final movedZone =
          wall != null && !mapEquals(Obj.from(wall), _deviceDates.bounds(old));
      // A device-zone change alone is not a user edit. Refresh the display,
      // but never overwrite edits made before re-reading in the new zone.
      if (movedZone &&
          (wall.entries.any((e) => item.single[e.key] != e.value) ||
              item.single['t'] != old['title'] ||
              (item.single['loc'] ?? '') != old['location'] ||
              old.containsKey('description') &&
                  (item.single['remark'] ?? '') != old['description'])) {
        conflicts++;
        continue;
      }
      final local =
          movedZone ? old : _deviceDates.write(item.single, base: old);
      if (local == null) {
        conflicts++;
        continue;
      }
      final phoneChanged = !mapEquals(phone, old);
      final localChanged = !mapEquals(local, old);
      if (phoneChanged && localChanged && !mapEquals(phone, local)) {
        conflicts++;
        continue;
      }
      if ((phoneChanged || movedZone) && !localChanged) {
        if (export) {
          conflicts++;
          continue;
        }
        final next = Obj.from(item.single);
        _deviceDates.apply(next, phone);
        // Preserve every valid provider event, including overlapping appointments.
        item.single
          ..clear()
          ..addAll(next);
        updated++;
      } else if (localChanged && !phoneChanged) {
        if (calendars.firstWhere((c) => c['key'] == calendar)['writable'] !=
            true) {
          conflicts++;
          continue;
        }
        if (!export) {
          pending++;
          continue;
        }
        if (!_inCalendarWriteWindow(snapshot, local)) {
          skipped++;
          continue;
        }
        checkCurrent();
        // LOCAL calendars often lack a UID. Never grant automatic or
        // deletion authority to a numeric ID. Ask about this exact edit.
        final needsReview =
            phone.containsKey('description') &&
            sourceUid.isEmpty &&
            marker.isEmpty;
        if (needsReview) {
          if (previousId != row['id']) {
            conflicts++;
            continue;
          }
          final approved = await _workspaceDialog<bool>(
            owner: owner,
            context: context,
            builder:
                (ctx) => AlertDialog(
                  scrollable: true,
                  title: const Text('核对手机原件'),
                  content: Text(
                    "${source['label']} · #${row['id']}\n${details(phone)}\n\n"
                    "步调将写入\n${details(local)}\n\n"
                    '系统日历未提供稳定标识。请先在手机确认日程和说明，确认后仅更新这一条。',
                  ),
                  actions: [
                    TextButton(
                      onPressed: () => Navigator.pop(ctx, false),
                      child: const Text('暂不写入'),
                    ),
                    FilledButton(
                      onPressed: () => Navigator.pop(ctx, true),
                      child: const Text('确认这条原件'),
                    ),
                  ],
                ),
          );
          checkCurrent();
          if (approved != true) {
            pending++;
            continue;
          }
        }
        final response = await _deviceCalendarChannel.invokeMethod<Map>(
          'update',
          {
            'calendar': calendar,
            'id': row['id'],
            'previousId': previousId,
            'localMarker': localMarker,
            if (needsReview) 'manualOriginalConfirmed': true,
            'before': {...phone, ..._deviceSource(row)},
            'event': local,
          },
        );
        if (response?['id'] != row['id']) {
          throw const FormatException('更新回执不符，请先重新读取。');
        }
        written++;
      }
      mappings[uid] = _deviceMapping(
        row,
        localChanged ? local : phone,
        exported: _writebackOrigin(uid, record),
      );
    }
    conflicts +=
        mappings.entries
            .where(
              (entry) =>
                  (entry.value as Map)['id'] != null &&
                  !seen.contains(entry.key),
            )
            .length;
    if (export && unresolved.isEmpty) {
      final counts = <String, int>{};
      for (final item in data) {
        final uid = item['device_uid'];
        if (uid is String) counts[uid] = (counts[uid] ?? 0) + 1;
      }
      final reported = <String>{};
      for (final item in data) {
        if (foreign.contains(item['device_uid'])) continue;
        final event = _writeableSchedule(item);
        if (event == null || !_inCalendarWriteWindow(snapshot, event)) {
          if (item['d'] != null && !mappings.containsKey(item['device_uid']))
            skipped++;
          continue;
        }
        final storedUid = item['device_uid'];
        if (storedUid != null &&
            (storedUid is! String ||
                !RegExp(r'^[0-9a-f]{32}$').hasMatch(storedUid))) {
          conflicts++;
          continue;
        }
        var uid = storedUid as String?;
        if (uid == null || !mappings.containsKey(uid)) {
          final collisions =
              rows
                  .where(
                    (row) =>
                        !_hasProviderMapping(mappings, row) &&
                        _samePhoneContent(_deviceDates.read(row), event),
                  )
                  .toList();
          if (collisions.isNotEmpty) {
            for (final row in collisions) holdEcho(row);
            conflicts++;
            continue;
          }
        }
        if (uid != null && counts[uid]! > 1) {
          if (reported.add(uid)) conflicts++;
          continue;
        }
        if (uid == null) {
          uid = _newDeviceEventId();
          item['device_uid'] = uid;
        }
        if (mappings.containsKey(uid) && (mappings[uid] as Map)['id'] != null)
          continue;
        if (markerIds.containsKey('pace://event/$uid')) {
          conflicts++;
          continue;
        }
        if (storedUid != null && !mappings.containsKey(uid)) {
          conflicts++;
          continue;
        }
        mappings[uid] = {'base': event, 'exported': true};
        await persist();
        checkCurrent();
        final Obj value;
        try {
          value = Obj.from(
            (await _deviceCalendarChannel.invokeMethod<Map>('insert', {
              'calendar': calendar,
              'marker': 'pace://event/$uid',
              'event': event,
            }))!,
          );
        } on PlatformException catch (error) {
          // Only the explicit pre-dispatch refusal proves no insert occurred.
          // A generic permission or transport error could follow a real write.
          if (error.code != 'insert_not_started' || storedUid != null) rethrow;
          mappings.remove(uid);
          item.remove('device_uid');
          await persist();
          throw const FormatException('写入前权限已失效，本次未新增，请恢复权限后重试。');
        }
        if (value['id'] is! String || (value['id'] as String).isEmpty) {
          throw const FormatException('新增回执不符，请先重新读取。');
        }
        // The returned row number alone is not proof of identity. Record
        // the actual provider source UID and complete readback so later
        // provider re-keying cannot look like a new external appointment.
        final readback = Obj.from(
          (await _deviceCalendarChannel.invokeMethod<Map>('snapshot', {
            'calendar': calendar,
            'includeDescription': true,
          }))!,
        );
        checkCurrent();
        final readRows =
            (readback['events'] as List? ?? const [])
                .map((r) => Obj.from(r as Map))
                .toList();
        final readHidden =
            (readback['skippedIdentities'] as List? ?? const [])
                .map((r) => Obj.from(r as Map))
                .toList();
        final claimed =
            [...readRows, ...readHidden]
                .where(
                  (row) =>
                      row['id'] == value['id'] ||
                      row['marker'] == 'pace://event/$uid',
                )
                .toList();
        final actual = claimed.singleOrNull;
        if (readback['skipped'] != readHidden.length ||
            actual == null ||
            actual['id'] != value['id'] ||
            allIds.contains(actual['id']) ||
            mappings.entries.any(
              (entry) => entry.key != uid && entry.value['id'] == actual['id'],
            ) ||
            (actual['marker'] ?? '') != 'pace://event/$uid' ||
            !_samePhoneContent(_deviceDates.read(actual), event) ||
            _duplicates([
              ...readRows,
              ...readHidden,
            ], 'sourceUid').contains(actual['sourceUid'])) {
          // Keep the durable pending record. Never guess which copied row
          // is ours or try another insert after a possible successful write.
          throw const FormatException('写入未核实，请先重新读取并核对；勿重复写入。');
        }
        mappings[uid] = _deviceMapping(actual, event, exported: true);
        await persist();
        written++;
      }
    }
    await persist();
    var summary = '导入 $imported 项，更新步调 $updated 项，写入手机 $written 项。';
    if (conflicts > 0) summary += '\n有 $conflicts 项需手动核对，两端数据已保留。';
    if (pending > 0) summary += '\n有 $pending 项步调修改待写入手机日历。';
    if (skipped > 0) summary += '\n跳过 $skipped 项重复、邀请或日期时间不支持的日程。';
    final precision = snapshot['skippedPrecision'];
    if (precision is int && precision > 0)
      summary += '\n其中 $precision 项起止含秒或毫秒，已保留手机原件。';
    if (unresolved.isNotEmpty) summary += '\n上次写入未核实，暂停新增关联，勿重复写入。';
    return summary;
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !busy,
    child: AlertDialog(
      scrollable: true,
      title: Text(_appleHost ? '系统日历' : '手机日历'),
      content: SizedBox(
        width: 420,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (_haltMessage != null)
              Container(
                margin: const EdgeInsets.only(bottom: 10),
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: tone('amber').withValues(alpha: .12),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                      _haltMessage!,
                      style: TextStyle(color: tone('amber'), fontSize: 13),
                    ),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: TextButton(
                        onPressed: busy ? null : reconcileWriteback,
                        child: const Text('重新核对恢复写回'),
                      ),
                    ),
                  ],
                ),
              ),
            if (_ledger?.automatic == true) ...[
              Text(
                _ledger!.needsWrite || _ledger!.propagateDeletes
                    ? '步调打开时同步 · ${_ledger!.readSourceKeys.length} 个日历'
                    : '自动同步 · ${_ledger!.readSourceKeys.length} 个日历',
              ),
              Text(
                _ledger!.writeTargetKey == null
                    ? (_ledger!.needsWrite ? '不写入新的目标日历' : '保留原日历不变')
                    : '新增写入目标 · ${calendars.where((r) => r['key'] == _ledger!.writeTargetKey).firstOrNull?['label'] ?? '暂不可用'}',
              ),
              if (widget.owner._phoneReport != null)
                Text(widget.owner._phoneReport!),
              if (_ledger?.writebackHalted == false)
                for (final difference in widget.owner._phoneDifferences)
                  TextButton(
                    onPressed: busy ? null : () => reviewDifference(difference),
                    child: Text(
                      '${widget.owner._phoneDecisions.containsKey(difference.token) ? '待复核' : '核对冲突'} · ${difference.pace['title']}',
                    ),
                  ),
              for (final c in calendars)
                for (final row in _echoRows[c['key']] ?? const <Obj>[])
                  TextButton(
                    onPressed:
                        busy
                            ? null
                            : () => runSources(
                              [c],
                              export: false,
                              review: 'echo:${row['id']}',
                            ),
                    child: Text('核对可能重复 · ${row['title']}'),
                  ),
              TextButton(
                onPressed: busy ? null : disableAuto,
                child: const Text('停用自动同步'),
              ),
            ] else if ((widget.owner._cloud.canInitializeEmptySchedule ||
                    (widget.owner._cloud.scheduleCutoverActive &&
                        _phoneEpoch(widget.owner) != null)) &&
                _ledger != null &&
                !_ledger!.writebackHalted &&
                calendars.isNotEmpty) ...[
              Text(
                _appleHost
                    ? '将所选日历同步到步调账号。请保持应用在前台，系统日历的删除不会自动传播。'
                    : '将手机日历同步到所有已登录步调的设备，不改动原日历。后台同步由系统安排；若步调被系统关闭，再次打开会继续同步，遇到冲突时请核对。',
              ),
              if (!widget.owner._cloud.scheduleCutoverActive)
                const Text('第一次连接后，其他设备也请使用最新版步调。'),
              const SizedBox(height: 8),
              FilledButton.icon(
                key: const ValueKey('connect-system-calendars'),
                onPressed: busy ? null : () => configureAuto(readOnly: true),
                icon: const Icon(Icons.sync),
                label: Text(
                  selected.isEmpty || selected.length == calendars.length
                      ? '连接全部日历'
                      : '连接所选 ${selected.length} 个日历',
                ),
              ),
              if (widget.owner._cloud.scheduleCutoverActive)
                TextButton(
                  onPressed: busy ? null : configureAuto,
                  child: const Text('高级同步设置'),
                ),
            ],
            if (calendars.isNotEmpty && _ledger?.automatic != true) ...[
              Text('选择要同步的日历（${selected.length}/${calendars.length}）'),
              Wrap(
                children: [
                  TextButton(
                    onPressed:
                        busy
                            ? null
                            : () => setState(() {
                              selected.addAll(
                                calendars.map((e) => e['key'] as String),
                              );
                            }),
                    child: const Text('全选'),
                  ),
                  TextButton(
                    onPressed: busy ? null : () => setState(selected.clear),
                    child: const Text('取消全选'),
                  ),
                  if (failures.any(selected.contains))
                    TextButton(
                      onPressed: busy ? null : () => readSelected(retry: true),
                      child: const Text('重试失败来源'),
                    ),
                ],
              ),
              for (final c in calendars) ...[
                CheckboxListTile(
                  key: ValueKey('read-${c['key']}'),
                  contentPadding: EdgeInsets.zero,
                  controlAffinity: ListTileControlAffinity.leading,
                  title: Text(c['label']),
                  subtitle: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(c['writable'] == true ? '支持写回' : '只读'),
                      if (results.containsKey(c['key']))
                        Text(
                          results[c['key']]!,
                          key: ValueKey('result-${c['key']}'),
                        ),
                    ],
                  ),
                  value: selected.contains(c['key']),
                  onChanged:
                      busy
                          ? null
                          : (on) => setState(() {
                            if (on == true) {
                              selected.add(c['key']);
                            } else {
                              selected.remove(c['key']);
                            }
                          }),
                ),
                for (final row in _echoRows[c['key']] ?? const <Obj>[])
                  TextButton(
                    onPressed:
                        busy
                            ? null
                            : () => runSources(
                              [c],
                              export: false,
                              review: 'echo:${row['id']}',
                            ),
                    child: Text('核对可能重复 · ${row['title']}'),
                  ),
                for (final uid in pendingFor(c))
                  TextButton(
                    onPressed:
                        busy
                            ? null
                            : () => runSources([c], export: false, review: uid),
                    child: const Text('核对待写日程'),
                  ),
              ],
            ],
            if (_active && widget.owner.data.length > 1)
              TextButton(
                key: const ValueKey('phone-duplicate-diagnostics'),
                onPressed: busy ? null : () {
                  if (!_active) return;
                  widget.owner.openDuplicateDiagnostics(
                    context, cachedLabels: _diagnosticLabels,
                  );
                },
                child: const Text('检查重复日程（只读）'),
              ),
            if (calendars.isNotEmpty)
              const Text(
                '会同步标题、时间、地点和说明。非整分钟的日程会跳过。系统的单条或多条提醒留在原日历，新导入时不开启步调提醒。旧版导入的提醒请自行核对。',
              ),
            const SizedBox(height: 12),
            Text(status),
            if (calendars.isEmpty && !busy)
              TextButton(onPressed: load, child: const Text('重新读取')),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed:
              busy
                  ? null
                  : () {
                    if (_ledger?.automatic == true)
                      widget.owner._cloud._schedule(_cloudDebounce);
                    Navigator.pop(context);
                  },
          child: const Text('关闭'),
        ),
        TextButton(
          onPressed:
              busy || selected.isEmpty || _ledger?.automatic == true
                  ? null
                  : () => readSelected(),
          child: const Text('读取并同步'),
        ),
        if (calendars.any((c) => c['writable'] == true))
          FilledButton(
            onPressed:
                busy ||
                        _ledger?.automatic == true ||
                        (_ledger?.writebackHalted == true)
                    ? null
                    : writeOne,
            child: const Text('写入手机日历'),
          ),
      ],
    ),
  );
}
