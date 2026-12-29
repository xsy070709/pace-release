import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

const Set<String> _portableCloudEventFields = {
  't',
  'd',
  's',
  'e',
  'task',
  'priority',
  'p',
  'group',
  'rem',
  'loc',
  'remark',
  'due',
  'done',
  'short',
  'rep',
  'until',
  'series',
  'seriesDay',
  'all_day',
  'endDay',
  'device_uid',
};

/// Strips device-local calendar metadata (`providerEventId`, `sourceUid`,
/// `calendarKey`, auth flags) before uploading an event to cloud sync.
Map<String, dynamic> sanitizeEventFieldsForCloud(Map<String, dynamic> raw) => {
  for (final entry in raw.entries)
    if (_portableCloudEventFields.contains(entry.key)) entry.key: entry.value,
};

enum WritebackHaltReason {
  permissionRevoked,
  targetCalendarMissing,
  serverEpochChanged,
  sourceMissing,
  zoneChanged,
}

enum DeviceCalendarActionKind {
  skipSelfEcho,
  updateCloudFromDevice,
  importNewFromDevice,
  deleteFromCloud,
  holdUnconfirmed,
  bindExistingByDeviceUid,
  exportToTarget,
  updateTargetFromCloud,
  deleteFromTarget,
}

class DeviceCalendarLink {
  const DeviceCalendarLink({
    required this.calendarKey,
    required this.cloudRecordId,
    required this.deviceUid,
    required this.providerEventId,
    required this.sourceUid,
    required this.confirmedCloudVersion,
    required this.lastReadbackFingerprint,
    required this.confirmed,
    this.requiresMarker = false,
  });

  final String calendarKey;
  final String cloudRecordId;
  final String deviceUid;
  final String? providerEventId;
  final String sourceUid;
  final int confirmedCloudVersion;
  final String lastReadbackFingerprint;
  final bool confirmed;
  // Some providers assign their own UID after insertion. A confirmed PACE
  // marker must not silently disappear when that secondary UID is present.
  final bool requiresMarker;

  String get compositeKey => '$calendarKey::$cloudRecordId';

  Map<String, dynamic> toJson() => {
    'calendar_key': calendarKey,
    'cloud_record_id': cloudRecordId,
    'device_uid': deviceUid,
    'provider_event_id': providerEventId,
    'source_uid': sourceUid,
    'confirmed_cloud_version': confirmedCloudVersion,
    'last_readback_fingerprint': lastReadbackFingerprint,
    'confirmed': confirmed,
    if (requiresMarker) 'requires_marker': true,
  };

  factory DeviceCalendarLink.fromJson(Map<String, dynamic> json) =>
      DeviceCalendarLink(
        calendarKey: json['calendar_key'] as String,
        cloudRecordId: json['cloud_record_id'] as String,
        deviceUid: json['device_uid'] as String,
        providerEventId: json['provider_event_id'] as String?,
        sourceUid: json['source_uid'] as String? ?? '',
        confirmedCloudVersion: json['confirmed_cloud_version'] as int? ?? 0,
        lastReadbackFingerprint:
            json['last_readback_fingerprint'] as String? ?? '',
        confirmed: json['confirmed'] == true,
        requiresMarker: json['requires_marker'] == true,
      );
}

class ProviderCalendarEvent {
  const ProviderCalendarEvent({
    required this.providerEventId,
    required this.sourceUid,
    required this.deviceUid,
    required this.fields,
    this.deleted = false,
  });

  final String providerEventId;
  final bool deleted;
  final String sourceUid;
  final String? deviceUid;
  final Map<String, dynamic> fields;
}

class CloudScheduleEventSnapshot {
  const CloudScheduleEventSnapshot({
    required this.cloudRecordId,
    required this.version,
    required this.deviceUid,
    required this.fields,
    this.deleted = false,
  });

  final String cloudRecordId;
  final int version;
  final String? deviceUid;
  final Map<String, dynamic> fields;
  final bool deleted;
}

class DeviceCalendarAction {
  const DeviceCalendarAction({
    required this.kind,
    required this.calendarKey,
    this.cloudRecordId,
    this.providerEventId,
    this.deviceUid,
    this.fields,
  });

  final DeviceCalendarActionKind kind;
  final String calendarKey;
  final String? cloudRecordId;
  final String? providerEventId;
  final String? deviceUid;
  final Map<String, dynamic>? fields;
}

/// Account-scoped local device-calendar mapping ledger. Keeps provider row IDs,
/// source UIDs, read/write target policies, and writeback halt states strictly
/// on-device and isolated per account scope.
class DeviceCalendarSyncLedger {
  DeviceCalendarSyncLedger({required this.scope, required this.storeFile}) {
    _load();
  }

  final String scope;
  final File storeFile;

  final Set<String> readSourceKeys = {};
  String? writeTargetKey;
  String? syncEpoch;
  bool automatic = false;
  bool updateOrigins = false;
  bool propagateDeletes = false;
  String? deviceZone;
  bool _wrongFile = false;
  bool get needsWrite => writeTargetKey != null || updateOrigins;
  bool reads(String key) =>
      readSourceKeys.contains(key) || key == writeTargetKey;
  bool writes(String key) =>
      writeTargetKey == key || updateOrigins && readSourceKeys.contains(key);
  Iterable<DeviceCalendarLink> get links => _links.values;
  bool unique(DeviceCalendarLink link) =>
      _links.values
          .where(
            (other) =>
                other.cloudRecordId == link.cloudRecordId ||
                other.deviceUid == link.deviceUid ||
                (other.calendarKey == link.calendarKey &&
                    (link.providerEventId != null &&
                            other.providerEventId == link.providerEventId ||
                        link.sourceUid.isNotEmpty &&
                            other.sourceUid == link.sourceUid)),
          )
          .length ==
      1;
  WritebackHaltReason? haltReason;
  final Map<String, DeviceCalendarLink> _links = {};

  bool get writebackHalted => haltReason != null;

  void _requireScope(String activeScope) {
    if (_wrongFile || activeScope != scope) {
      throw StateError('系统日历映射作用域不匹配，已拒绝跨账号访问');
    }
  }

  List<DeviceCalendarLink> linksForCalendar(String calendarKey) =>
      _links.values.where((l) => l.calendarKey == calendarKey).toList();

  DeviceCalendarLink? linkForCloudId(String cloudRecordId) {
    for (final link in _links.values) {
      if (link.cloudRecordId == cloudRecordId) return link;
    }
    return null;
  }

  DeviceCalendarLink? linkFor(String calendarKey, String cloudRecordId) =>
      _links['$calendarKey::$cloudRecordId'];

  void _load() {
    if (!storeFile.existsSync()) return;
    final raw = jsonDecode(storeFile.readAsStringSync());
    if (raw is! Map || raw['scope'] != scope) {
      _wrongFile = true;
      return;
    }
    automatic = raw['automatic'] == true;
    updateOrigins = raw['update_origins'] == true;
    propagateDeletes = raw['propagate_deletes'] == true;
    deviceZone = raw['zone'] as String?;
    readSourceKeys
      ..clear()
      ..addAll((raw['read_sources'] as List? ?? const []).cast<String>());
    writeTargetKey = raw['write_target'] as String?;
    syncEpoch = raw['sync_epoch'] as String?;
    final haltName = raw['halt_reason'] as String?;
    haltReason =
        haltName == null
            ? null
            : WritebackHaltReason.values
                .cast<WritebackHaltReason?>()
                .firstWhere(
                  (r) => r!.name == haltName,
                  orElse: () => throw const FormatException('未识别的停写状态'),
                );
    _links.clear();
    for (final entry in (raw['links'] as Map? ?? const {}).entries) {
      final link = DeviceCalendarLink.fromJson(
        Map<String, dynamic>.from(entry.value as Map),
      );
      if (entry.key != link.compositeKey)
        throw const FormatException('日历映射文件损坏');
      _links[link.compositeKey] = link;
    }
  }

  Future<void> _persist() async {
    _requireScope(scope);
    try {
      storeFile.parent.createSync(recursive: true);
      final tmp = File('${storeFile.path}.tmp');
      tmp.writeAsStringSync(
        jsonEncode({
          'scope': scope,
          'read_sources': readSourceKeys.toList()..sort(),
          'write_target': writeTargetKey,
          'sync_epoch': syncEpoch,
          'automatic': automatic,
          'update_origins': updateOrigins,
          'propagate_deletes': propagateDeletes,
          'zone': deviceZone,
          'halt_reason': haltReason?.name,
          'links': {
            for (final entry in _links.entries) entry.key: entry.value.toJson(),
          },
        }),
        flush: true,
      );
      tmp.renameSync(storeFile.path);
    } catch (_) {
      // Never expose a policy or permission in memory that was not saved.
      readSourceKeys.clear();
      _links.clear();
      writeTargetKey = syncEpoch = deviceZone = null;
      haltReason = null;
      automatic = updateOrigins = propagateDeletes = false;
      _load();
      rethrow;
    }
  }

  Future<void> setPolicy({
    required String activeScope,
    required Set<String> readSourceKeys,
    required String? writeTargetKey,
    required String? syncEpoch,
    bool automatic = false,
    bool updateOrigins = false,
    bool propagateDeletes = false,
    String? deviceZone,
  }) async {
    _requireScope(activeScope);
    if (writebackHalted ||
        readSourceKeys.any((key) => key.isEmpty) ||
        writeTargetKey?.isEmpty == true ||
        automatic &&
            ((readSourceKeys.isEmpty && writeTargetKey == null) ||
                syncEpoch == null ||
                syncEpoch.isEmpty ||
                deviceZone == null ||
                deviceZone.isEmpty)) {
      throw StateError('请先核对授权、来源及云端版本');
    }
    // The workspace keeps the local provider mappings. Their last confirmed
    // cloud version cannot authorize any write after restore or a zone change.
    if (this.syncEpoch != syncEpoch || this.deviceZone != deviceZone)
      _links.clear();
    this.automatic = automatic;
    this.updateOrigins = automatic && updateOrigins;
    this.propagateDeletes = automatic && propagateDeletes;
    this.deviceZone = deviceZone;
    final sources = Set.of(readSourceKeys);
    this.readSourceKeys
      ..clear()
      ..addAll(sources);
    this.writeTargetKey = writeTargetKey;
    this.syncEpoch = syncEpoch;
    await _persist();
  }

  Future<void> disable(String activeScope) async {
    _requireScope(activeScope);
    automatic = updateOrigins = propagateDeletes = false;
    readSourceKeys.clear();
    // Retain the epoch and zone tied to the old links, even when disabled.
    writeTargetKey = null;
    haltReason = null;
    await _persist();
  }

  Future<void> upsertLink({
    required String activeScope,
    required DeviceCalendarLink link,
  }) async {
    _requireScope(activeScope);
    _links[link.compositeKey] = link;
    await _persist();
  }

  Future<void> removeLink({
    required String activeScope,
    required String calendarKey,
    required String cloudRecordId,
  }) async {
    _requireScope(activeScope);
    _links.remove('$calendarKey::$cloudRecordId');
    await _persist();
  }

  Future<void> checkEnvironmentAndGuardWriteback({
    required String activeScope,
    required bool hasWritePermission,
    required Set<String> availableCalendarKeys,
    required String? currentSyncEpoch,
    Set<String>? writableCalendarKeys,
    bool hasReadPermission = true,
    String? currentZone,
    bool reviewed = false,
  }) async {
    _requireScope(activeScope);
    final target = writeTargetKey;
    final next =
        !hasReadPermission
            ? WritebackHaltReason.permissionRevoked
            : target != null && !availableCalendarKeys.contains(target)
            ? WritebackHaltReason.targetCalendarMissing
            : automatic && !availableCalendarKeys.containsAll(readSourceKeys)
            ? WritebackHaltReason.sourceMissing
            : needsWrite &&
                (!hasWritePermission ||
                    target != null &&
                        writableCalendarKeys != null &&
                        !writableCalendarKeys.contains(target))
            ? WritebackHaltReason.permissionRevoked
            : syncEpoch != null &&
                (currentSyncEpoch == null ||
                    syncEpoch != currentSyncEpoch && !reviewed)
            ? WritebackHaltReason.serverEpochChanged
            : automatic && (currentZone == null || currentZone != deviceZone)
            ? WritebackHaltReason.zoneChanged
            : null;
    if (next != null) {
      if (haltReason != next) {
        haltReason = next;
        await _persist();
      }
      return;
    }
    if (!reviewed) return;
    if (syncEpoch != currentSyncEpoch) {
      // Previous versions cannot authorize a write in a restored epoch.
      // Rebind only after a fresh, matching provider and cloud readback.
      _links.clear();
    }
    syncEpoch = currentSyncEpoch;
    haltReason = null;
    await _persist();
  }
}

class DeviceCalendarReconciler {
  static Object? _canonical(Object? value) {
    if (value is Map) {
      final keys = value.keys.cast<String>().toList()..sort();
      return {for (final k in keys) k: _canonical(value[k])};
    }
    if (value is List) return value.map(_canonical).toList();
    return value;
  }

  /// Computes a canonical SHA-256 fingerprint of portable event fields so
  /// readback of our own writeback is skipped cleanly without echo loops.
  static String fingerprint(Map<String, dynamic> fields) {
    final clean = sanitizeEventFieldsForCloud(fields)..remove('device_uid');
    return sha256
        .convert(utf8.encode(jsonEncode(_canonical(clean))))
        .toString();
  }

  /// Read only explicitly selected sources and the chosen target. A missing
  /// row may just be filtered by the provider. Require a separate deletion
  /// record with the same confirmed identity before planning a removal.
  static List<DeviceCalendarAction> planFromProviderReadback({
    required DeviceCalendarSyncLedger ledger,
    required String calendarKey,
    required List<ProviderCalendarEvent> providerEvents,
    Map<String, String> cloudRecordsByDeviceUid = const {},
  }) {
    if (ledger.writebackHalted || !ledger.reads(calendarKey)) return const [];
    final links = ledger.linksForCalendar(calendarKey);
    final seen = <String>{};
    final actions = <DeviceCalendarAction>[];
    Set<String> duplicates(Iterable<String?> values) {
      final once = <String>{};
      return {
        for (final id in values.whereType<String>())
          if (id.isNotEmpty && !once.add(id)) id,
      };
    }

    bool matchesLink(DeviceCalendarLink link, ProviderCalendarEvent ev) =>
        link.providerEventId == ev.providerEventId ||
        ev.sourceUid.isNotEmpty && ev.sourceUid == link.sourceUid ||
        ev.deviceUid != null && ev.deviceUid == link.deviceUid;
    // Different rows can claim different parts of a single link, with no
    // duplicate column on either one. Neither can authorize a mutation.
    final ambiguous = {
      for (final link in links)
        if (providerEvents.where((ev) => matchesLink(link, ev)).take(2).length >
            1)
          link.compositeKey,
    };
    final ids = duplicates(providerEvents.map((ev) => ev.providerEventId));
    final sources = duplicates(providerEvents.map((ev) => ev.sourceUid));
    final markers = duplicates(providerEvents.map((ev) => ev.deviceUid));
    for (final ev in providerEvents) {
      final matches = links.where((link) => matchesLink(link, ev)).toList();
      seen.addAll(matches.map((link) => link.compositeKey));
      final prior = matches.singleOrNull;
      final cloud = cloudRecordsByDeviceUid[ev.deviceUid];
      void add(DeviceCalendarActionKind kind) => actions.add(
        DeviceCalendarAction(
          kind: kind,
          calendarKey: calendarKey,
          cloudRecordId: prior?.cloudRecordId ?? cloud,
          providerEventId: ev.providerEventId,
          deviceUid: prior?.deviceUid ?? ev.deviceUid,
          fields: ev.deleted ? null : sanitizeEventFieldsForCloud(ev.fields),
        ),
      );
      if (ev.providerEventId.isEmpty ||
          ids.contains(ev.providerEventId) ||
          sources.contains(ev.sourceUid) ||
          markers.contains(ev.deviceUid) ||
          matches.length > 1 ||
          ev.deviceUid != null && !_uid.hasMatch(ev.deviceUid!)) {
        add(DeviceCalendarActionKind.holdUnconfirmed);
        continue;
      }
      if (prior != null) {
        final sameSource =
            prior.sourceUid.isNotEmpty && prior.sourceUid == ev.sourceUid;
        final sameMarker =
            ev.deviceUid != null && prior.deviceUid == ev.deviceUid;
        if (ambiguous.contains(prior.compositeKey) ||
            prior.requiresMarker && !sameMarker ||
            !ledger.unique(prior) ||
            !prior.confirmed ||
            prior.providerEventId == null ||
            prior.sourceUid.isNotEmpty && !sameSource ||
            ev.deviceUid != null && !sameMarker ||
            cloud != null && cloud != prior.cloudRecordId ||
            prior.providerEventId != ev.providerEventId &&
                !sameSource &&
                !sameMarker) {
          add(DeviceCalendarActionKind.holdUnconfirmed);
        } else if (ev.deleted) {
          add(
            ledger.propagateDeletes &&
                    prior.confirmedCloudVersion > 0 &&
                    prior.providerEventId == ev.providerEventId &&
                    (sameSource || sameMarker)
                ? DeviceCalendarActionKind.deleteFromCloud
                : DeviceCalendarActionKind.holdUnconfirmed,
          );
        } else if (prior.lastReadbackFingerprint == fingerprint(ev.fields)) {
          add(DeviceCalendarActionKind.skipSelfEcho);
        } else {
          add(
            sameSource || sameMarker
                ? DeviceCalendarActionKind.updateCloudFromDevice
                : DeviceCalendarActionKind.holdUnconfirmed,
          );
        }
      } else if (ev.deleted ||
          ev.deviceUid != null &&
              ledger.links.any((l) => l.deviceUid == ev.deviceUid)) {
        add(DeviceCalendarActionKind.holdUnconfirmed);
      } else if (cloud != null && ledger.linkForCloudId(cloud) == null) {
        add(DeviceCalendarActionKind.bindExistingByDeviceUid);
      } else if (ev.deviceUid != null) {
        // A marker by itself may have been written under another account.
        add(DeviceCalendarActionKind.holdUnconfirmed);
      } else {
        add(DeviceCalendarActionKind.importNewFromDevice);
      }
    }
    for (final link in links.where((l) => !seen.contains(l.compositeKey))) {
      actions.add(
        DeviceCalendarAction(
          kind: DeviceCalendarActionKind.holdUnconfirmed,
          calendarKey: calendarKey,
          cloudRecordId: link.cloudRecordId,
          providerEventId: link.providerEventId,
          deviceUid: link.deviceUid,
        ),
      );
    }
    return actions;
  }

  static final _uid = RegExp(r'^[a-f0-9]{32}$');
  static List<DeviceCalendarAction> planCloudToDeviceWriteback({
    required DeviceCalendarSyncLedger ledger,
    required List<CloudScheduleEventSnapshot> cloudEvents,
    required Set<String> existingTargetDeviceUids,
    String? calendarKey,
  }) {
    final target = calendarKey ?? ledger.writeTargetKey;
    if (ledger.writebackHalted || target == null || !ledger.writes(target))
      return const [];
    final actions = <DeviceCalendarAction>[];
    final unique = <String>{}, duplicates = <String>{};
    for (final event in cloudEvents) {
      for (final value
          in [event.cloudRecordId, event.deviceUid].whereType<String>()) {
        if (!unique.add(value)) duplicates.add(value);
      }
    }
    for (final ev in cloudEvents) {
      if (ev.version < 1 ||
          ev.cloudRecordId.isEmpty ||
          duplicates.contains(ev.cloudRecordId) ||
          duplicates.contains(ev.deviceUid) ||
          ev.deviceUid != null && !_uid.hasMatch(ev.deviceUid!))
        continue;
      final link = ledger.linkForCloudId(ev.cloudRecordId);
      if (link != null) {
        if (link.calendarKey != target ||
            !ledger.unique(link) ||
            !link.confirmed ||
            link.providerEventId == null ||
            link.providerEventId!.isEmpty ||
            link.confirmedCloudVersion < 1 ||
            ev.version <= link.confirmedCloudVersion ||
            ev.deviceUid != null && link.deviceUid != ev.deviceUid ||
            ev.deleted && !ledger.propagateDeletes)
          continue;
        actions.add(
          DeviceCalendarAction(
            kind:
                ev.deleted
                    ? DeviceCalendarActionKind.deleteFromTarget
                    : DeviceCalendarActionKind.updateTargetFromCloud,
            calendarKey: target,
            cloudRecordId: ev.cloudRecordId,
            providerEventId: link.providerEventId,
            deviceUid: link.deviceUid,
            fields: ev.deleted ? null : sanitizeEventFieldsForCloud(ev.fields),
          ),
        );
      } else if (!ev.deleted &&
          target == ledger.writeTargetKey &&
          ev.deviceUid != null &&
          !existingTargetDeviceUids.contains(ev.deviceUid) &&
          !ledger.links.any((l) => l.deviceUid == ev.deviceUid)) {
        actions.add(
          DeviceCalendarAction(
            kind: DeviceCalendarActionKind.exportToTarget,
            calendarKey: target,
            cloudRecordId: ev.cloudRecordId,
            deviceUid: ev.deviceUid,
            fields: sanitizeEventFieldsForCloud(ev.fields),
          ),
        );
      }
    }
    return actions;
  }
}
