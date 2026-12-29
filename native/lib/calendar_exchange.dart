part of 'main.dart';

String? _phoneEpoch(PaceState owner) {
  final account = owner._cloud;
  final engine = account._incremental?.engine;
  if (account.client?.account != owner.profileKey ||
      account._legacyReview ||
      account._recoveryReview ||
      engine == null ||
      engine.reconcileRequired)
    return null;
  return engine.epoch;
}

Future<Obj> _calendarAccess() async {
  final value = await _deviceCalendarChannel.invokeMethod<Map>('access');
  return value == null ? <String, dynamic>{} : Obj.from(value);
}

Future<List<Obj>> _phoneSources() async {
  final raw = await _deviceCalendarChannel.invokeListMethod<dynamic>(
    'calendars',
  );
  if (raw == null) throw const FormatException('无法获取手机日历列表');
  final rows = raw.map((e) => Obj.from(e as Map)).toList();
  final keys = <String>{};
  for (final row in rows) {
    final key = row['key'];
    if (key is! String ||
        key.isEmpty ||
        !keys.add(key) ||
        row['label'] is! String) {
      throw const FormatException('日历来源标识缺失或重复，请重新读取。');
    }
  }
  return rows;
}

Future<void> _guardPhone(
  DeviceCalendarSyncLedger ledger,
  PaceState owner,
  Obj access,
  List<Obj> sources, {
  bool reviewed = false,
}) => ledger.checkEnvironmentAndGuardWriteback(
  activeScope: owner.assistantScope,
  hasReadPermission: access['read'] == true,
  hasWritePermission: access['write'] == true,
  availableCalendarKeys: {for (final row in sources) row['key'] as String},
  writableCalendarKeys: {
    for (final row in sources)
      if (row['writable'] == true) row['key'] as String,
  },
  currentSyncEpoch: _phoneEpoch(owner),
  currentZone: access['zone'] as String?,
  reviewed: reviewed,
);

enum _PhoneDecision { keepPace, keepPhone }

// Never persist choices or use the event title as an identity. A selection
// applies only to the two exact versions shown in the dialog, on the next
// successful cloud pull and fresh provider scan.
typedef _PhoneDifference =
    ({String token, String calendar, Obj pace, Obj phone, bool canWrite});

/// Runs only from the serialized account sync, after a successful cloud pull.
/// Phone edits use the same durable workspace + outbox as ordinary local edits.
class _PhoneRound {
  _PhoneRound(
    this.owner,
    this.ledger,
    this.engine, {
    this.allowBackgroundReadOnly = false,
  }) : scope = owner.activeScope,
       before = jsonEncode(owner.workspace);
  final PaceState owner;
  final bool allowBackgroundReadOnly;
  final DeviceCalendarSyncLedger ledger;
  final WorkspaceIncrementalSyncEngine engine;
  final _WorkspaceScope scope;
  String before;
  int held = 0, read = 0, written = 0, removed = 0, skippedPrecision = 0;
  final differences = <_PhoneDifference>[];
  final echoRows = <String, List<Obj>>{};
  final decisions = <String, _PhoneDecision>{};
  late final data = owner.data.map(Obj.from).toList();
  late final mappings = jsonDecode(jsonEncode(owner.deviceCalendars)) as Obj;
  late int seq = owner.seq;

  bool current() =>
      owner.mounted &&
      !owner._writeBlocked &&
      (allowBackgroundReadOnly
          ? owner._cloud._allowsReadOnlyCalendar(ledger) &&
              owner._cloud._observedCalendarRouteOpen
          : !owner._cloud._paused) &&
      owner.sameScope(scope) &&
      owner._cloud._incremental?.engine == engine &&
      engine.epoch == ledger.syncEpoch &&
      _phoneEpoch(owner) == engine.epoch &&
      !ledger.writebackHalted &&
      ledger.automatic &&
      owner._cloudReadRouteOpen &&
      owner.queue == null &&
      owner.ghost == null &&
      before == jsonEncode(owner.workspace);
  void check() {
    if (!current()) throw const _CalendarInvalidated();
  }

  Future<void> persist() async {
    check();
    final raw = jsonEncode({
      ...owner.workspace,
      'data': data,
      'seq': seq,
      if (mappings.isNotEmpty) 'deviceCalendars': mappings,
    });
    if (raw == before) return;
    if (!await owner._writeWorkspace(
      owner.widget.store!,
      raw,
      current: current,
      expectedScope: scope,
      publish: () {
        owner._publishPhone(data, mappings, seq);
        before = jsonEncode(owner.workspace);
      },
    ))
      throw const FormatException('日历映射未保存，已停止写回');
    check();
  }

  Future<String> run() async {
    final access = await _calendarAccess();
    if (!owner.sameScope(scope)) throw const _CalendarInvalidated();
    final sources = access['read'] == true ? await _phoneSources() : <Obj>[];
    if (!owner.sameScope(scope)) throw const _CalendarInvalidated();
    if (allowBackgroundReadOnly) check();
    await _guardPhone(ledger, owner, access, sources);
    if (ledger.writebackHalted) return '手机日历已停写，请重新核对授权和版本';
    check();
    final keys = {
      ...ledger.readSourceKeys,
      if (ledger.writeTargetKey != null) ledger.writeTargetKey!,
    };
    for (final key in keys) {
      check();
      await scan(
        key,
        sources.singleWhere((row) => row['key'] == key)['writable'] == true,
      );
      await persist();
    }
    // A missing link and a possible echo are separate holds. Only provider
    // rows in echoRows have a "核对可能重复" action.
    final echoCount = echoRows.values.expand((rows) => rows).length;
    final review =
        echoCount == 0
            ? '待核对 $held 项。'
            : '暂缓 $held 项同步操作。待核对的疑似重复日程有 $echoCount 条。';
    return '手机日历读取变更 $read 项，写回 $written 项，删除 $removed 项，$review' +
        (skippedPrecision > 0 ? '有 $skippedPrecision 项起止含秒或毫秒，已跳过。' : '');
  }

  Future<Obj> snapshot(String key) async {
    check();
    final result = await _deviceCalendarChannel.invokeMethod<Map>('snapshot', {
      'calendar': key,
      'includeDescription': true,
      'includeRemoved': ledger.propagateDeletes,
    });
    check();
    if (result == null ||
        result['events'] is! List ||
        result['skipped'] is! int ||
        (result['skippedIdentities'] as List? ?? const []).length !=
            result['skipped']) {
      throw const FormatException('未取得完整的手机日历身份列表');
    }
    return Obj.from(result);
  }

  List<Obj> rows(Obj snap, String field) =>
      (snap[field] as List? ?? const [])
          .map((r) => Obj.from(r as Map))
          .toList();
  String? marker(Obj row) {
    final uri = row['marker'] as String? ?? '';
    return uri.startsWith('pace://event/')
        ? uri.substring('pace://event/'.length)
        : null;
  }

  Obj? fromPhone(Obj row) {
    // The current schedule contract only carries local wall times. A foreign
    // provider zone must not silently become a floating local appointment.
    if (row['allDay'] != true &&
        ['zone', 'endZone'].any(
          (k) => row[k] != null && row[k] != '' && row[k] != ledger.deviceZone,
        ))
      return null;
    final content = _deviceDates.read(row);
    if (content == null || row['description'] is! String) return null;
    return {...content, 'description': row['description']};
  }

  Obj? toPhone(Obj item, {Map? base}) {
    if (item['task'] == true ||
        item['series'] != null ||
        item['rep'] != null && item['rep'] != 0 && item['rep'] != '')
      return null;
    final value = _deviceDates.write(item, base: base);
    if (value == null) return null;
    return {...value, 'description': item['remark'] ?? ''};
  }

  Obj fields(Obj phone) => {
    't': phone['title'],
    ..._deviceDates.bounds(phone),
    'loc': phone['location'],
    'remark': phone['description'],
  };
  String fingerprint(Obj phone) =>
      DeviceCalendarReconciler.fingerprint(fields(phone));

  // Re-read the actual provider, including hidden identities. A method-channel
  // acknowledgement alone does not establish either identity or field fidelity.
  Future<Obj?> readback(
    String key,
    String id,
    String uid,
    Obj? expected, {
    String? source,
  }) async {
    final snap = await snapshot(key);
    final visible = rows(snap, 'events');
    bool matches(Obj row) =>
        row['id'] == id ||
        marker(row) == uid ||
        (source != null && source.isNotEmpty && row['sourceUid'] == source);
    final identities =
        [
          ...visible,
          ...rows(snap, 'skippedIdentities'),
        ].where(matches).toList();
    if (expected == null) {
      if (identities.isNotEmpty) throw const FormatException('删除未通过系统日历读回核对');
      return null;
    }
    final actual = identities.singleOrNull;
    if (actual == null ||
        actual['id'] != id ||
        (source == null || source.isEmpty
            ? marker(actual) != uid
            : actual['sourceUid'] != source ||
                marker(actual) != null && marker(actual) != uid) ||
        !sameSyncValue(fromPhone(actual), expected)) {
      throw const FormatException('系统日历读回与预期不符，请核对后再同步');
    }
    return actual;
  }

  Future<void> checkWrite(String key) async {
    check();
    final fresh = owner.deviceCalendarLedger();
    if (fresh == null ||
        !fresh.automatic ||
        fresh.writebackHalted ||
        fresh.syncEpoch != engine.epoch ||
        !fresh.writes(key) ||
        fresh.writeTargetKey != ledger.writeTargetKey ||
        fresh.propagateDeletes != ledger.propagateDeletes) {
      throw const _CalendarInvalidated();
    }
    final access = await _calendarAccess();
    check();
    final sources = access['read'] == true ? await _phoneSources() : <Obj>[];
    check();
    await _guardPhone(ledger, owner, access, sources);
    check();
    if (!sources.any((r) => r['key'] == key && r['writable'] == true)) {
      throw const FormatException('目标已变为只读，已暂停手机日历写入');
    }
  }

  Future<void> bind(
    String key,
    Obj map,
    String uid,
    Obj item,
    Obj row,
    Obj phone,
    int version,
  ) async {
    check();
    final cid = item['cloudId'] as String;
    final priorMapping = map[uid] as Map?;
    map[uid] = _deviceMapping(
      row,
      phone,
      exported:
          marker(row) == uid ||
          priorMapping != null && _writebackOrigin(uid, priorMapping),
    );
    await persist();
    final link = DeviceCalendarLink(
      calendarKey: key,
      cloudRecordId: cid,
      deviceUid: uid,
      providerEventId: row['id'],
      sourceUid: row['sourceUid'] ?? '',
      confirmedCloudVersion: version,
      lastReadbackFingerprint: fingerprint(phone),
      confirmed: true,
      requiresMarker: marker(row) == uid,
    );
    if (!sameSyncValue(ledger.linkFor(key, cid)?.toJson(), link.toJson())) {
      await ledger.upsertLink(activeScope: scope.scope, link: link);
    }
  }

  Future<void> scan(String key, bool writable) async {
    final snapshotData = await snapshot(key);
    final visible = rows(snapshotData, 'events');
    skippedPrecision += snapshotData['skippedPrecision'] as int? ?? 0;
    final hidden = rows(snapshotData, 'skippedIdentities');
    final map = mappings.putIfAbsent(key, () => <String, dynamic>{}) as Obj;
    final foreign = {
      for (final entry in mappings.entries)
        if (entry.key != key) ...(entry.value as Map).keys.whereType<String>(),
    };
    final existing = ledger.linksForCalendar(key);
    final deleted =
        rows(snapshotData, 'removed')
            .where(
              (r) => existing.any(
                (l) =>
                    l.providerEventId == r['id'] ||
                    l.sourceUid.isNotEmpty && l.sourceUid == r['sourceUid'] ||
                    l.deviceUid == marker(r),
              ),
            )
            .toList();
    final identities = [...visible, ...hidden, ...deleted];
    final duplicateIds = _duplicates(identities, 'id');
    final duplicateSources = _duplicates(identities, 'sourceUid');
    final duplicateMarkers = _duplicates(identities, 'marker');
    final duplicateUids = _duplicates(data, 'device_uid');
    final known = <String, String>{
      for (final item in data)
        if (item['cloudId'] is String &&
            item['device_uid'] is String &&
            !duplicateUids.contains(item['device_uid']))
          item['device_uid']: item['cloudId'],
    };
    final events = <ProviderCalendarEvent>[];
    final phones = <String, Obj>{};
    final blocked = <String>{};
    for (final row in identities) {
      final id = row['id'];
      if (id is! String ||
          id.isEmpty ||
          row['sourceUid'] is! String ||
          row['marker'] is! String) {
        throw const FormatException('来源标识缺失，已暂停自动写回');
      }
      final uid = marker(row);
      final tombstone = deleted.contains(row);
      final phone = tombstone ? null : fromPhone(row);
      if (duplicateIds.contains(id) ||
          duplicateSources.contains(row['sourceUid']) ||
          duplicateMarkers.contains(row['marker']) ||
          foreign.contains(uid) ||
          duplicateUids.contains(uid) ||
          !tombstone && phone == null) {
        held++;
        blocked.add(id);
        continue;
      }
      if (phone != null) phones[id] = phone;
      events.add(
        ProviderCalendarEvent(
          providerEventId: id,
          sourceUid: row['sourceUid'],
          deviceUid: uid,
          fields: phone == null ? {} : fields(phone),
          deleted: tombstone,
        ),
      );
    }
    // Never silently rebind a filtered or duplicate row by an alternate ID.
    final uncertain =
        identities.where((row) => blocked.contains(row['id'])).toList();
    final unsafe = {
      for (final l in existing)
        if (uncertain.any(
          (r) =>
              l.providerEventId == r['id'] ||
              l.sourceUid.isNotEmpty && l.sourceUid == r['sourceUid'] ||
              l.deviceUid == marker(r),
        ))
          l.deviceUid,
    };
    final cloud = engine.recordsOf('schedule_item', includeDeleted: true);
    final cloudEvents = <CloudScheduleEventSnapshot>[];
    for (final rec in cloud) {
      final content = Obj.from(rec.payload?['fields'] as Map? ?? const {});
      final uid = content['device_uid'] as String?;
      if (!rec.deleted && (uid == null || duplicateUids.contains(uid)))
        continue;
      cloudEvents.add(
        CloudScheduleEventSnapshot(
          cloudRecordId: rec.id,
          version: rec.version,
          deviceUid: uid,
          fields: content,
          deleted: rec.deleted,
        ),
      );
    }
    final outbound = DeviceCalendarReconciler.planCloudToDeviceWriteback(
      ledger: ledger,
      calendarKey: key,
      cloudEvents: cloudEvents,
      existingTargetDeviceUids: {
        for (final row in identities)
          if (marker(row) != null) marker(row)!,
      },
    );
    final inbound = DeviceCalendarReconciler.planFromProviderReadback(
      ledger: ledger,
      calendarKey: key,
      providerEvents: events,
      cloudRecordsByDeviceUid: known,
    );
    final pending = map.values.any((m) => m['id'] == null);
    final byId = {for (final row in identities) row['id']: row};
    for (final action in inbound) {
      check();
      if (action.kind == DeviceCalendarActionKind.holdUnconfirmed) {
        held++;
        continue;
      }
      final id = action.providerEventId!;
      final row = byId[id]!;
      final phone = phones[id];
      final source = row['sourceUid'] as String;
      final previous =
          action.cloudRecordId == null
              ? null
              : ledger.linkFor(key, action.cloudRecordId!);
      String? uid = action.deviceUid;
      if (uid != null &&
          (unsafe.contains(uid) ||
              duplicateUids.contains(uid) ||
              foreign.contains(uid))) {
        held++;
        continue;
      }
      if (action.kind == DeviceCalendarActionKind.deleteFromCloud) {
        final rec = engine.record('schedule_item', action.cloudRecordId!);
        final old =
            data
                .where(
                  (r) =>
                      r['cloudId'] == action.cloudRecordId &&
                      r['device_uid'] == uid,
                )
                .singleOrNull;
        if (previous == null ||
            rec == null ||
            previous.providerEventId != id ||
            map[uid]?['id'] != id ||
            map[uid]?['marker'] == 'pace://event/$uid' && marker(row) != uid ||
            (!rec.deleted &&
                (rec.version != previous.confirmedCloudVersion ||
                    old == null ||
                    !sameSyncValue(
                      toPhone(old, base: map[uid]?['base']),
                      map[uid]?['base'],
                    )))) {
          held++;
          continue;
        }
        if (!rec.deleted) {
          data.remove(old);
          removed++;
        }
        map.remove(uid);
        await persist();
        await ledger.removeLink(
          activeScope: scope.scope,
          calendarKey: key,
          cloudRecordId: rec.id,
        );
        continue;
      }
      if (phone == null) {
        held++;
        continue;
      }
      final manual =
          map.entries
              .where(
                (e) =>
                    e.value['id'] == id ||
                    source.isNotEmpty && e.value['sourceUid'] == source ||
                    e.key == marker(row),
              )
              .toList();
      if (manual.length > 1 ||
          manual.isNotEmpty && uid != null && manual.single.key != uid) {
        held++;
        continue;
      }
      uid ??= manual.singleOrNull?.key;
      if (uid == null) {
        if (pending || uncertain.any((r) => r['id'] == id)) {
          held++;
          continue;
        }
        if (_possibleWritebackEcho(mappings, key, row, phone) ||
            (key == ledger.writeTargetKey &&
                _unlinkedTargetMatch(mappings, data, phone))) {
          echoRows.putIfAbsent(key, () => []).add(Obj.from(row));
          held++;
          continue;
        }
        uid = _newDeviceEventId();
        final added = owner.fresh(schedule: true);
        _deviceDates.apply(added, phone);
        added.addAll({
          'device_uid': uid,
          'cloudId': newSyncUuidV4(),
          'remark': phone['description'],
          'rem': 0,
        });
        // Preserve every valid provider event; overlapping appointments are real data.
        added['id'] = ++seq;
        data.add(added);
        await bind(key, map, uid, added, row, phone, 0);
        read++;
        continue;
      }
      final local =
          data.where((item) => item['device_uid'] == uid).singleOrNull;
      final cid = local?['cloudId'] as String? ?? action.cloudRecordId;
      final rec = cid == null ? null : engine.record('schedule_item', cid);
      if (rec == null ||
          previous != null && previous.cloudRecordId != cid ||
          rec.payload != null && rec.payload!['fields']['device_uid'] != uid) {
        held++;
        continue;
      }
      final remembered = map[uid] as Map?;
      final base = remembered?['base'] as Map?;
      final markerLost =
          remembered?['marker'] != null &&
          remembered?['marker'] != '' &&
          remembered?['marker'] != row['marker'];
      final sourceChanged =
          remembered?['sourceUid'] != null &&
          remembered?['sourceUid'] != '' &&
          remembered?['sourceUid'] != source;
      if (markerLost ||
          sourceChanged ||
          foreign.contains(uid) ||
          unsafe.contains(uid)) {
        held++;
        continue;
      }
      final remoteAction =
          outbound.where((a) => a.cloudRecordId == cid).singleOrNull;
      if (rec.deleted) {
        if (previous == null ||
            !writable ||
            local != null ||
            previous.providerEventId != id ||
            remoteAction?.kind != DeviceCalendarActionKind.deleteFromTarget ||
            previous.lastReadbackFingerprint != fingerprint(phone) ||
            !sameSyncValue(base, phone) ||
            source.isEmpty && marker(row) != uid) {
          held++;
          continue;
        }
        await checkWrite(key);
        final ack = await _deviceCalendarChannel.invokeMethod<Map>(
          'removeLinked',
          {
            'calendar': key,
            'id': id,
            'previousId': id,
            'localMarker': 'pace://event/$uid',
            'before': {...phone, ..._deviceSource(row)},
          },
        );
        if (ack?['id'] != id) throw const FormatException('日历删除回执无法核对');
        await readback(key, id, uid, null, source: source);
        map.remove(uid);
        await persist();
        await ledger.removeLink(
          activeScope: scope.scope,
          calendarKey: key,
          cloudRecordId: rec.id,
        );
        removed++;
        continue;
      }
      if (local == null) {
        held++;
        continue;
      }
      final wanted = toPhone(local, base: base);
      if (wanted == null) {
        held++;
        continue;
      }
      if (sameSyncValue(phone, wanted)) {
        // A prior manual read, an interrupted insert, or a renamed provider
        // row may be adopted only on a unique, exact content match.
        if (previous == null &&
            marker(row) != uid &&
            (source.isEmpty ||
                remembered?['sourceUid'] != source ||
                remembered?['id'] != id)) {
          held++;
          continue;
        }
        await bind(key, map, uid, local, row, phone, rec.version);
        continue;
      }
      if (previous == null ||
          base == null ||
          previous.providerEventId != id ||
          previous.lastReadbackFingerprint != fingerprint(Obj.from(base)) ||
          source.isEmpty && marker(row) != uid) {
        held++;
        continue;
      }
      final canWrite =
          writable &&
          _inCalendarWriteWindow(snapshotData, wanted) &&
          remoteAction?.kind == DeviceCalendarActionKind.updateTargetFromCloud;
      final diverged =
          !sameSyncValue(base, wanted) && !sameSyncValue(phone, base);
      _PhoneDecision? decision;
      if (diverged &&
          action.kind == DeviceCalendarActionKind.updateCloudFromDevice &&
          rec.version > previous.confirmedCloudVersion) {
        final token =
            sha256
                .convert(
                  utf8.encode(
                    jsonEncode([
                      scope.scope,
                      scope.epoch,
                      ledger.syncEpoch,
                      key,
                      cid,
                      uid,
                      id,
                      _deviceSource(row),
                      previous.toJson(),
                      rec.version,
                      wanted,
                      phone,
                      canWrite,
                    ]),
                  ),
                )
                .toString();
        decision = decisions.remove(token);
        if (decision == null ||
            decision == _PhoneDecision.keepPace && !canWrite) {
          differences.add((
            token: token,
            calendar: key,
            pace: wanted,
            phone: phone,
            canWrite: canWrite,
          ));
          held++;
          continue;
        }
      }
      if ((sameSyncValue(base, wanted) ||
              decision == _PhoneDecision.keepPhone) &&
          action.kind == DeviceCalendarActionKind.updateCloudFromDevice) {
        final next = Obj.from(local);
        _deviceDates.apply(next, phone);
        next['remark'] = phone['description'];
        // Preserve every valid provider event; overlapping appointments are real data.
        local
          ..clear()
          ..addAll(next);
        await bind(key, map, uid, local, row, phone, rec.version);
        read++;
      } else if ((sameSyncValue(phone, base) ||
              decision == _PhoneDecision.keepPace) &&
          canWrite) {
        await checkWrite(key);
        final ack = await _deviceCalendarChannel.invokeMethod<Map>('update', {
          'calendar': key,
          'id': id,
          'previousId': id,
          'localMarker': 'pace://event/$uid',
          'before': {...phone, ..._deviceSource(row)},
          'event': wanted,
        });
        if (ack?['id'] != id) throw const FormatException('日历更新回执无法核对');
        final actual = await readback(key, id, uid, wanted, source: source);
        if (previous.requiresMarker && marker(actual!) != uid) {
          throw const FormatException('原件的关联标识已变化，请核对手机日历。');
        }
        await bind(key, map, uid, local, actual!, wanted, rec.version);
        written++;
      } else {
        // Both sides changed or this is a read-only origin. Preserve both.
        held++;
      }
    }
    if (!writable || key != ledger.writeTargetKey || pending) return;
    for (final local in data) {
      final cid = local['cloudId'] as String?;
      final rec = cid == null ? null : engine.record('schedule_item', cid);
      if (rec == null || rec.deleted || ledger.linkForCloudId(rec.id) != null)
        continue;
      final event = toPhone(local);
      if (event == null || !_inCalendarWriteWindow(snapshotData, event))
        continue;
      // Importing an existing unbound target original or exporting the
      // indistinguishable cloud row would make two records. Hold this pair
      // without assuming titles or times are identities.
      if (visible.any(
        (row) =>
            !_hasProviderMapping(map, row) &&
            _samePhoneContent(fromPhone(row), event),
      )) {
        held++;
        continue;
      }
      final uid = local['device_uid'] as String?;
      if (uid == null) {
        // Deterministic per account and cloud record. Publish this field via
        // the regular CAS queue before dispatching the first provider write.
        local['device_uid'] = sha256
            .convert(utf8.encode('${scope.scope}:${rec.id}'))
            .toString()
            .substring(0, 32);
        continue;
      }
      if (foreign.contains(uid) ||
          map.containsKey(uid) ||
          duplicateUids.contains(uid) ||
          identities.any((row) => marker(row) == uid) ||
          !outbound.any(
            (a) =>
                a.kind == DeviceCalendarActionKind.exportToTarget &&
                a.cloudRecordId == rec.id &&
                a.deviceUid == uid,
          ))
        continue;
      map[uid] = {'base': event, 'exported': true};
      await persist();
      await checkWrite(key);
      final ack = await _deviceCalendarChannel.invokeMethod<Map>('insert', {
        'calendar': key,
        'marker': 'pace://event/$uid',
        'event': event,
      });
      final id = ack?['id'];
      if (id is! String || id.isEmpty)
        throw const FormatException('手机新增回执无法核对');
      final actual = await readback(key, id, uid, event);
      await bind(key, map, uid, local, actual!, event, rec.version);
      written++;
    }
  }
}
