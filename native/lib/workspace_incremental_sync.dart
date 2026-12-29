import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'cloud_route.dart';
import 'note_incremental_sync.dart';

const int _wsMaxPayloadBytes = 16 * 1024;
const int _wsMaxBatchMutations = 50;
const int _wsMaxResponseBytes = 8 * 1024 * 1024;
const String _wsTestCert = String.fromEnvironment('PACE_LOCAL_CLOUD_CERT');
const String _wsPrivateCert = String.fromEnvironment('PACE_PRIVATE_CLOUD_CERT');
const String _wsDefaultOrigin = String.fromEnvironment('PACE_CLOUD_ORIGIN');

final RegExp _wsUuidV4 = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
);
final RegExp _wsScheduleUuid = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-[45][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
);
final RegExp _wsCivilDay = RegExp(r'^([0-9]{4})-([0-9]{2})-([0-9]{2})$');
final RegExp _wsSensitivePattern = RegExp(
  r'密码|口令|私钥|验证码|配对码|密钥|api[_ -]?key|bearer\s|sk-[a-z0-9_-]{12,}|password|token\s*[:=]',
  caseSensitive: false,
);

bool containsSyncSecret(String value) =>
    _wsSensitivePattern.hasMatch(value) ||
    RegExp(
      r'authorization\s*:|(?:access|refresh|session)[_-]?token\b|gh[pousr]_[A-Za-z0-9_]{16,}|-----BEGIN [^-]*PRIVATE KEY|(?:https?://)[^/\s]*@',
      caseSensitive: false,
    ).hasMatch(value);

bool sameSyncValue(Object? a, Object? b) {
  if (a is Map && b is Map) {
    return a.length == b.length &&
        a.keys.every(
          (key) => b.containsKey(key) && sameSyncValue(a[key], b[key]),
        );
  }
  if (a is List && b is List) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!sameSyncValue(a[i], b[i])) return false;
    }
    return true;
  }
  return a == b;
}

// Only a definite transaction rollback permits issuing a new operation ID.
// An uncertain receipt (including a generic proxy 413) must be replayed.
bool isRejectedScheduleWrite(int? status, String? code) =>
    status == 413 && code == 'group_history_quota_exceeded' ||
    status == 409 &&
        const {
          'schedule_groups_append_only',
          'schedule_groups_in_use',
          'schedule_project_missing',
          'schedule_group_missing',
          'group_schema_conflict',
          'group_id_reused',
          'group_upgrade_required',
        }.contains(code);

class SyncSanitizationException implements Exception {
  const SyncSanitizationException(this.message);
  final String message;
  @override
  String toString() => message;
}

class SyncRecordKind {
  static const String note = 'note';
  static const String assistantTurn = 'assistant_turn';
  static const String memory = 'memory';
  static const String focusEntry = 'focus_entry';
  static const String scheduleItem = 'schedule_item';
  static const String scheduleProject = 'schedule_project';
  static const String scheduleCountdown = 'schedule_countdown';

  static const Set<String> scheduleKinds = {
    scheduleItem,
    scheduleProject,
    scheduleCountdown,
  };

  static const Set<String> all = {
    note,
    assistantTurn,
    memory,
    focusEntry,
    scheduleItem,
    scheduleProject,
    scheduleCountdown,
  };

  static bool isSchedule(String kind) => scheduleKinds.contains(kind);
}

class ScheduleCutoverMode {
  const ScheduleCutoverMode({
    required this.namespace,
    required this.revision,
    required this.stamp,
    required this.legacySeq,
  });

  final String namespace;
  final int revision;
  final String stamp;
  final int legacySeq;

  Map<String, dynamic> toJson() => {
    'namespace': namespace,
    'revision': revision,
    'stamp': stamp,
    'legacy_seq': legacySeq,
  };

  factory ScheduleCutoverMode.fromJson(Map<String, dynamic> json) =>
      ScheduleCutoverMode(
        namespace: json['namespace'] as String,
        revision: json['revision'] as int,
        stamp: json['stamp'] as String,
        legacySeq: json['legacy_seq'] as int,
      );
}

void _checkPayloadBytes(Map<String, dynamic> payload) {
  final encoded = utf8.encode(jsonEncode(payload));
  if (encoded.length > _wsMaxPayloadBytes) {
    throw const FormatException('同步记录载荷超过 16 KiB 上限');
  }
}

/// Completed display-only assistant turn payload. Never contains pending
/// previews, credentials, or executable tool invocations.
class AssistantTurnPayload {
  AssistantTurnPayload({
    required this.threadId,
    required this.threadName,
    required this.position,
    required this.user,
    required this.assistant,
    this.calendarWrite,
    this.workspaceWrite,
  }) {
    if (!_wsUuidV4.hasMatch(threadId)) {
      throw const FormatException('对话线程 ID 须为小写 UUIDv4');
    }
    if (threadName.trim().isEmpty || threadName.runes.length > 200) {
      throw const FormatException('对话线程名称无效');
    }
    if (position < 1 || position > 9007199254740991) {
      throw const FormatException('对话序号超出有效范围');
    }
    if (user.trim().isEmpty || assistant.trim().isEmpty) {
      throw const FormatException('助手显示历史文本不能为空');
    }
    if (calendarWrite != null && !validDisplayReceipt(calendarWrite!)) {
      throw const FormatException('只同步已结束的日历回执');
    }
    if (workspaceWrite != null &&
        (calendarWrite != null ||
            !validWorkspaceReceipt(workspaceWrite!) ||
            user != '工作区操作' ||
            assistant != '工作区回执')) {
      throw const FormatException('只同步已确认的工作区操作摘要');
    }
    _checkPayloadBytes(toJson());
  }

  static bool validWorkspaceReceipt(Map<String, dynamic> receipt) {
    final entity = receipt['entity'],
        action = receipt['action'],
        n = receipt['count'];
    if (receipt.length != 3 ||
        n is! int ||
        n < 1 ||
        n > 20 ||
        (n > 1 && !const {'delete', 'link', 'unlink'}.contains(action)))
      return false;
    if (entity == 'task') return action == 'link' || action == 'unlink';
    return const {'note', 'project', 'countdown'}.contains(entity) &&
        (const {'create', 'edit', 'delete'}.contains(action) ||
            (entity == 'note' && action == 'append'));
  }

  static bool validDisplayReceipt(Map<String, dynamic> receipt) {
    final state = receipt['state'];
    final n = receipt['count'], total = receipt['editable_count'];
    if (receipt.length != 3 ||
        n is! int ||
        total is! int ||
        n < 0 ||
        total < n ||
        total > 0x7fffffff)
      return false;
    return state == 'not_written'
        ? total == 0
        : (state == 'saved' || state == 'failed') && n > 0;
  }

  /// Strips pending unconfirmed previews and rejects credential-bearing turns.
  factory AssistantTurnPayload.sanitized({
    required String threadId,
    required String threadName,
    required int position,
    required String user,
    required String assistant,
    Map<String, dynamic>? calendarWrite,
    Map<String, dynamic>? workspaceWrite,
  }) {
    if (containsSyncSecret(threadName) ||
        containsSyncSecret(user) ||
        containsSyncSecret(assistant)) {
      throw const SyncSanitizationException('包含凭据或敏感信息的对话不纳入云同步');
    }
    final cleanAssistant = assistant.split('\n待确认的预览，未核实写入：').first.trim();
    final cleanUser = user.trim();
    return AssistantTurnPayload(
      threadId: threadId,
      threadName: threadName.trim(),
      position: position,
      user: cleanUser,
      assistant: cleanAssistant,
      calendarWrite: calendarWrite,
      workspaceWrite: workspaceWrite,
    );
  }

  final String threadId;
  final String threadName;
  final int position;
  final String user;
  final String assistant;
  final Map<String, dynamic>? calendarWrite;
  final Map<String, dynamic>? workspaceWrite;

  Map<String, dynamic> toJson() => {
    'thread_id': threadId,
    'thread_name': threadName,
    'position': position,
    'user': user,
    'assistant': assistant,
    if (calendarWrite != null) 'calendar_write': calendarWrite,
    if (workspaceWrite != null) 'workspace_write': workspaceWrite,
  };

  factory AssistantTurnPayload.fromJson(Map<String, dynamic> json) =>
      AssistantTurnPayload(
        threadId: json['thread_id'] as String,
        threadName: json['thread_name'] as String,
        position: json['position'] as int,
        user: json['user'] as String,
        assistant: json['assistant'] as String,
        calendarWrite: json['calendar_write'] as Map<String, dynamic>?,
        workspaceWrite: json['workspace_write'] as Map<String, dynamic>?,
      );
}

class MemorySyncPayload {
  MemorySyncPayload({required this.key, required this.value}) {
    if (key.trim().isEmpty || key.runes.length > 200) {
      throw const FormatException('记忆键无效');
    }
    if (value.trim().isEmpty || value.runes.length > 4000) {
      throw const FormatException('记忆值无效');
    }
    _checkPayloadBytes(toJson());
  }

  final String key;
  final String value;

  Map<String, dynamic> toJson() => {'key': key, 'value': value};

  factory MemorySyncPayload.fromJson(Map<String, dynamic> json) =>
      MemorySyncPayload(
        key: json['key'] as String,
        value: json['value'] as String,
      );
}

class FocusEntryPayload {
  FocusEntryPayload({required this.day, required this.minutes}) {
    final m = _wsCivilDay.firstMatch(day);
    if (m == null) throw const FormatException('专注日期格式无效');
    final y = int.parse(m[1]!);
    final mo = int.parse(m[2]!);
    final d = int.parse(m[3]!);
    final parsed = DateTime.utc(y, mo, d);
    if (parsed.year != y || parsed.month != mo || parsed.day != d) {
      throw const FormatException('专注日期无效');
    }
    if (minutes < 1 || minutes > 1440) {
      throw const FormatException('专注时长须在 1 到 1440 分钟之间');
    }
  }

  final String day;
  final int minutes;

  Map<String, dynamic> toJson() => {'day': day, 'minutes': minutes};

  factory FocusEntryPayload.fromJson(Map<String, dynamic> json) =>
      FocusEntryPayload(
        day: json['day'] as String,
        minutes: json['minutes'] as int,
      );
}

class SyncedWorkspaceRecord {
  const SyncedWorkspaceRecord({
    required this.kind,
    required this.id,
    required this.seq,
    required this.version,
    required this.deleted,
    required this.payload,
    this.legacyPosition,
  });

  final String kind;
  final String id;
  final int seq;
  final int version;
  final bool deleted;
  final Map<String, dynamic>? payload;
  final int? legacyPosition;

  String get compositeKey => '$kind:$id';

  Map<String, dynamic> toJson() => {
    'kind': kind,
    'id': id,
    'seq': seq,
    'version': version,
    'deleted': deleted,
    'payload': payload,
    if (legacyPosition != null) 'legacy_position': legacyPosition,
  };

  factory SyncedWorkspaceRecord.fromJson(Map<String, dynamic> json) {
    final kind = json['kind'] as String;
    final id = json['id'] as String;
    final validId =
        SyncRecordKind.isSchedule(kind)
            ? _wsScheduleUuid.hasMatch(id)
            : _wsUuidV4.hasMatch(id);
    if (!SyncRecordKind.all.contains(kind) || !validId) {
      throw const FormatException('增量同步记录标识无效');
    }
    final deleted = json['deleted'] == true;
    final rawPayload = json['payload'];
    if (json['deleted'] is! bool ||
        json['version'] is! int ||
        json['version'] < 1 ||
        json['seq'] is! int ||
        json['seq'] < 1 ||
        (deleted ? rawPayload != null : rawPayload is! Map)) {
      throw const FormatException('增量记录版本、正文或删除标志无效');
    }
    final rawPos = json['legacy_position'];
    return SyncedWorkspaceRecord(
      kind: kind,
      id: id,
      seq: json['seq'] as int,
      version: json['version'] as int,
      deleted: deleted,
      payload:
          deleted || rawPayload == null
              ? null
              : Map<String, dynamic>.from(rawPayload as Map),
      legacyPosition: rawPos is int ? rawPos : null,
    );
  }
}

class WorkspaceSyncPage {
  const WorkspaceSyncPage({
    required this.epoch,
    required this.receiptFloor,
    required this.changes,
    required this.cursor,
    required this.hasMore,
    this.schedule,
    this.assistantHistory = false,
  });

  final String epoch;
  final int receiptFloor;
  final List<SyncedWorkspaceRecord> changes;
  final String? cursor;
  final bool hasMore;
  final ScheduleCutoverMode? schedule;
  final bool assistantHistory;
}

class PendingWorkspaceMutation {
  const PendingWorkspaceMutation({
    required this.opId,
    required this.kind,
    required this.id,
    required this.baseVersion,
    required this.payload,
    this.boundEpoch,
    this.boundReceiptFloor,
  });

  final String opId;
  final String kind;
  final String id;
  final int baseVersion;
  final Map<String, dynamic>? payload;
  final String? boundEpoch;
  final int? boundReceiptFloor;

  String get compositeKey => '$kind:$id';

  PendingWorkspaceMutation bind(String epoch, int receiptFloor) =>
      PendingWorkspaceMutation(
        opId: opId,
        kind: kind,
        id: id,
        baseVersion: baseVersion,
        payload: payload,
        boundEpoch: epoch,
        boundReceiptFloor: receiptFloor,
      );

  PendingWorkspaceMutation rekey({
    required String epoch,
    required int receiptFloor,
    required int nextBaseVersion,
  }) => PendingWorkspaceMutation(
    opId: newSyncUuidV4(),
    kind: kind,
    id: id,
    baseVersion: nextBaseVersion,
    payload: payload,
    boundEpoch: epoch,
    boundReceiptFloor: receiptFloor,
  );

  Map<String, dynamic> toWireJson() => {
    'op_id': opId,
    'kind': kind,
    'id': id,
    'base_version': baseVersion,
    'payload': payload,
  };

  Map<String, dynamic> toStorageJson() => {
    'op_id': opId,
    'kind': kind,
    'id': id,
    'base_version': baseVersion,
    'payload': payload,
    'bound_epoch': boundEpoch,
    'bound_receipt_floor': boundReceiptFloor,
  };

  factory PendingWorkspaceMutation.fromStorageJson(Map<String, dynamic> json) =>
      PendingWorkspaceMutation(
        opId: json['op_id'] as String,
        kind: json['kind'] as String,
        id: json['id'] as String,
        baseVersion: json['base_version'] as int,
        payload:
            json['payload'] == null
                ? null
                : Map<String, dynamic>.from(json['payload'] as Map),
        boundEpoch: json['bound_epoch'] as String?,
        boundReceiptFloor: json['bound_receipt_floor'] as int?,
      );
}

class WorkspaceConflictDraft {
  const WorkspaceConflictDraft({
    required this.kind,
    required this.id,
    required this.localPayload,
    required this.localDeleted,
    required this.remoteRecord,
  });

  final String kind;
  final String id;
  final Map<String, dynamic>? localPayload;
  final bool localDeleted;
  final SyncedWorkspaceRecord? remoteRecord;

  String get compositeKey => '$kind:$id';

  Map<String, dynamic> toJson() => {
    'kind': kind,
    'id': id,
    'local_payload': localPayload,
    'local_deleted': localDeleted,
    'remote_record': remoteRecord?.toJson(),
  };

  factory WorkspaceConflictDraft.fromJson(Map<String, dynamic> json) =>
      WorkspaceConflictDraft(
        kind: json['kind'] as String,
        id: json['id'] as String,
        localPayload:
            json['local_payload'] == null
                ? null
                : Map<String, dynamic>.from(json['local_payload'] as Map),
        localDeleted: json['local_deleted'] == true,
        remoteRecord:
            json['remote_record'] == null
                ? null
                : SyncedWorkspaceRecord.fromJson(
                  Map<String, dynamic>.from(json['remote_record'] as Map),
                ),
      );
}

abstract interface class WorkspaceSyncTransport {
  Future<WorkspaceSyncPage> pullPage({String? cursor, int limit = 50});
  Future<SyncPushResponse> pushBatch({
    required String epoch,
    required int receiptFloor,
    required List<Map<String, dynamic>> mutations,
    String? scheduleNamespace,
  });
}

class HttpWorkspaceSyncTransport implements WorkspaceSyncTransport {
  HttpWorkspaceSyncTransport({
    required this.origin,
    required this.token,
    this.pinnedCertificateBase64,
  });

  final Uri origin;
  final String token;
  final String? pinnedCertificateBase64;
  final Set<HttpClient> _active = {};

  void abort() {
    for (final http in _active.toList()) {
      http.close(force: true);
    }
    _active.clear();
  }

  static Future<HttpWorkspaceSyncTransport> signIn({
    required Uri origin,
    required String username,
    required String password,
    String? pinnedCertificateBase64,
  }) async {
    final cert = pinnedCertificateBase64 ?? _wsTestCert;
    final auth = 'Basic ${base64Encode(utf8.encode('$username:$password'))}';
    final decoded = await exchangeJson(
      origin: origin,
      method: 'POST',
      path: '/v1/session',
      authorization: auth,
      pinnedCertificateBase64: cert,
    );
    final token = decoded['token'];
    if (token is! String || token.isEmpty) {
      throw const FormatException('登录响应缺少会话令牌');
    }
    return HttpWorkspaceSyncTransport(
      origin: origin,
      token: token,
      pinnedCertificateBase64: cert,
    );
  }

  @override
  Future<WorkspaceSyncPage> pullPage({String? cursor, int limit = 50}) async {
    final query = <String, String>{
      if (cursor != null) 'cursor': cursor,
      'limit': '$limit',
    };
    final path = Uri(path: '/v1/sync', queryParameters: query).toString();
    final decoded = await exchangeJson(
      origin: origin,
      method: 'GET',
      path: path,
      authorization: 'Bearer $token',
      pinnedCertificateBase64: pinnedCertificateBase64 ?? _wsTestCert,
      active: _active,
    );
    final rawChanges = decoded['changes'] as List? ?? const [];
    final changes = <SyncedWorkspaceRecord>[];
    for (final raw in rawChanges) {
      final map = Map<String, dynamic>.from(raw as Map);
      if (!SyncRecordKind.all.contains(map['kind'])) {
        throw const FormatException('此客户端不支持新的同步记录，请升级后再拉取');
      }
      changes.add(SyncedWorkspaceRecord.fromJson(map));
    }
    final rawSchedule = decoded['schedule'];
    return WorkspaceSyncPage(
      epoch: decoded['epoch'] as String,
      receiptFloor: decoded['receipt_floor'] as int,
      changes: changes,
      cursor: decoded['cursor'] as String?,
      hasMore: decoded['has_more'] == true,
      assistantHistory: decoded['assistant_history'] == 1,
      schedule:
          rawSchedule is Map
              ? ScheduleCutoverMode.fromJson(
                Map<String, dynamic>.from(rawSchedule),
              )
              : null,
    );
  }

  @override
  Future<SyncPushResponse> pushBatch({
    required String epoch,
    required int receiptFloor,
    required List<Map<String, dynamic>> mutations,
    String? scheduleNamespace,
  }) async {
    final decoded = await exchangeJson(
      origin: origin,
      method: 'POST',
      path: '/v1/sync',
      authorization: 'Bearer $token',
      body: {
        'epoch': epoch,
        'receipt_floor': receiptFloor,
        if (scheduleNamespace != null) 'schedule_namespace': scheduleNamespace,
        'mutations': mutations,
      },
      pinnedCertificateBase64: pinnedCertificateBase64 ?? _wsTestCert,
      active: _active,
    );
    final rawResults = decoded['results'] as List? ?? const [];
    return SyncPushResponse(
      epoch: decoded['epoch'] as String,
      receiptFloor: decoded['receipt_floor'] as int,
      results: [
        for (final r in rawResults)
          SyncMutationResult.fromJson(Map<String, dynamic>.from(r as Map)),
      ],
    );
  }

  static HttpClient createClient(
    Uri origin, {
    String pinnedCertificateBase64 = '',
  }) {
    if (origin.scheme != 'https' ||
        origin.host.isEmpty ||
        origin.userInfo.isNotEmpty ||
        origin.hasFragment ||
        origin.hasQuery ||
        (origin.path.isNotEmpty && origin.path != '/')) {
      throw const FormatException('同步服务需要有效的 HTTPS 地址');
    }
    final isTestLoopback =
        pinnedCertificateBase64.isNotEmpty &&
        origin.host == '127.0.0.1' &&
        (_wsDefaultOrigin.isEmpty || origin == Uri.parse(_wsDefaultOrigin));
    final isPrivateOrigin =
        _wsPrivateCert.isNotEmpty &&
        _wsDefaultOrigin.isNotEmpty &&
        origin == Uri.parse(_wsDefaultOrigin);
    final certificate =
        isPrivateOrigin
            ? _wsPrivateCert
            : (isTestLoopback ? pinnedCertificateBase64 : '');
    final context =
        certificate.isNotEmpty
            ? SecurityContext(withTrustedRoots: false)
            : null;
    final client = HttpClient(context: context)
      ..connectionTimeout = const Duration(seconds: 8);
    if (context != null) {
      final pem = utf8.decode(base64Decode(certificate));
      final match = RegExp(
        r'^\s*-----BEGIN CERTIFICATE-----([A-Za-z0-9+/=\s]+)-----END CERTIFICATE-----\s*$',
      ).firstMatch(pem);
      if (match == null) throw const FormatException('联调证书必须是单个 PEM 证书');
      final fingerprint = sha256.convert(
        base64Decode(match[1]!.replaceAll(RegExp(r'\s'), '')),
      );
      client.findProxy = (_) => 'DIRECT';
      configurePrivateCloudRoute(client, origin);
      client.badCertificateCallback = (cert, host, port) {
        final now = DateTime.now();
        return host.toLowerCase() == origin.host &&
            port == origin.port &&
            !now.isBefore(cert.startValidity) &&
            !now.isAfter(cert.endValidity) &&
            sha256.convert(cert.der) == fingerprint;
      };
    }
    return client;
  }

  static Future<Map<String, dynamic>> exchangeJson({
    required Uri origin,
    required String method,
    required String path,
    required String authorization,
    Map<String, dynamic>? body,
    String pinnedCertificateBase64 = '',
    Set<HttpClient>? active,
  }) async {
    final client = createClient(
      origin,
      pinnedCertificateBase64: pinnedCertificateBase64,
    );
    active?.add(client);
    try {
      final request = await client
          .openUrl(method, origin.resolve(path))
          .timeout(const Duration(seconds: 10));
      request.followRedirects = false;
      request.headers.set(HttpHeaders.authorizationHeader, authorization);
      if (body != null) {
        request.headers.contentType = ContentType.json;
        final bytes = utf8.encode(jsonEncode(body));
        request.contentLength = bytes.length;
        request.add(bytes);
      }
      final response = await request.close().timeout(
        const Duration(seconds: 12),
      );
      final received = BytesBuilder();
      await (() async {
        await for (final part in response) {
          if (received.length + part.length > _wsMaxResponseBytes) {
            throw const IncrementalSyncException(
              413,
              'response_too_large',
              '响应过大',
            );
          }
          received.add(part);
        }
      })().timeout(const Duration(seconds: 12));
      final decoded = jsonDecode(utf8.decode(received.takeBytes()));
      if (decoded is! Map) throw const FormatException('增量同步响应格式无效');
      final map = Map<String, dynamic>.from(decoded);
      if (response.statusCode != 200) {
        final errCode =
            map['error'] as String? ?? 'http_${response.statusCode}';
        throw IncrementalSyncException(
          response.statusCode,
          errCode,
          '增量同步失败 ($errCode)',
        );
      }
      return map;
    } finally {
      active?.remove(client);
      client.close(force: true);
    }
  }
}

/// A later edit changes seq, but must not break a tie between two offline turns.
int compareAssistantTurns(SyncedWorkspaceRecord a, SyncedWorkspaceRecord b) {
  final position = (a.payload?['position'] as int? ?? 0).compareTo(
    b.payload?['position'] as int? ?? 0,
  );
  return position != 0 ? position : a.id.compareTo(b.id);
}

/// Unified account-scoped incremental sync engine for all /v1/sync v1 domains:
/// note (schema 1 & 2), assistant_turn (display-only), memory, and focus_entry.
class WorkspaceIncrementalSyncEngine {
  WorkspaceIncrementalSyncEngine({
    required this.scope,
    required this.storeFile,
    required this.transport,
    this.pageSize = 50,
    this.beforePersist,
  }) {
    _loadFromDisk();
  }

  final String scope;
  final File storeFile;
  final WorkspaceSyncTransport transport;
  final int pageSize;
  final void Function()? beforePersist;

  String? epoch;
  int receiptFloor = 0;
  String? cursor;
  bool reconcileRequired = false;
  // Negotiate on every live connection. Never infer support from a cached page.
  bool assistantHistory = false;
  // Assistant edits are re-exported from the active native store on every
  // retry. Persist identity and a digest, never a replayable copy of the edit.
  final _historyRetry = <String, Map<String, dynamic>>{};
  int _historyGeneration = 0;
  String? retryThread(String id) =>
      _historyRetry[keyOf(SyncRecordKind.assistantTurn, id)]?['thread']
          as String?;
  ScheduleCutoverMode? scheduleMode;
  final Map<String, SyncedWorkspaceRecord> records = {};
  final List<PendingWorkspaceMutation> outbox = [];
  final Map<String, WorkspaceConflictDraft> conflicts = {};

  static String keyOf(String kind, String id) => '$kind:$id';

  SyncedWorkspaceRecord? record(String kind, String id) =>
      records[keyOf(kind, id)];

  List<SyncedWorkspaceRecord> recordsOf(
    String kind, {
    bool includeDeleted = false,
  }) =>
      records.values
          .where((r) => r.kind == kind && (includeDeleted || !r.deleted))
          .toList()
        ..sort((a, b) => a.seq.compareTo(b.seq));

  /// Returns ordered display-only turns for a thread. Never executes tools.
  List<AssistantTurnPayload> displayAssistantTurns(String threadId) {
    final turns =
        recordsOf(
            SyncRecordKind.assistantTurn,
          ).where((rec) => rec.payload?['thread_id'] == threadId).toList()
          ..sort(compareAssistantTurns);
    return turns
        .map((rec) => AssistantTurnPayload.fromJson(rec.payload!))
        .toList();
  }

  /// Aggregates completed focus_entry minutes for a civil day (YYYY-MM-DD).
  int dailyFocusMinutes(String day) {
    var total = 0;
    for (final rec in recordsOf(SyncRecordKind.focusEntry)) {
      final p = rec.payload;
      if (p != null && p['day'] == day) total += p['minutes'] as int;
    }
    return total;
  }

  void _loadFromDisk() {
    if (!storeFile.existsSync()) return;
    final raw = jsonDecode(storeFile.readAsStringSync());
    if (raw is! Map || raw['scope'] != scope) {
      throw const FormatException('增量缓存账号不匹配，已暂停');
    }
    epoch = raw['epoch'] as String?;
    receiptFloor = raw['receipt_floor'] as int? ?? 0;
    cursor = raw['cursor'] as String?;
    reconcileRequired = raw['reconcile_required'] == true;
    _historyRetry
      ..clear()
      ..addAll(
        (raw['history_retry'] as Map? ?? const {}).map(
          (key, value) =>
              MapEntry(key as String, Map<String, dynamic>.from(value as Map)),
        ),
      );
    final rawSched = raw['schedule_mode'];
    scheduleMode =
        rawSched is Map
            ? ScheduleCutoverMode.fromJson(Map<String, dynamic>.from(rawSched))
            : null;
    records.clear();
    for (final entry in (raw['records'] as Map? ?? const {}).entries) {
      records[entry.key as String] = SyncedWorkspaceRecord.fromJson(
        Map<String, dynamic>.from(entry.value as Map),
      );
    }
    outbox
      ..clear()
      ..addAll(
        (raw['outbox'] as List? ?? const []).map(
          (e) => PendingWorkspaceMutation.fromStorageJson(
            Map<String, dynamic>.from(e as Map),
          ),
        ),
      );
    conflicts.clear();
    for (final entry in (raw['conflicts'] as Map? ?? const {}).entries) {
      conflicts[entry.key as String] = WorkspaceConflictDraft.fromJson(
        Map<String, dynamic>.from(entry.value as Map),
      );
    }
  }

  // The account controller is the single writer. Group related queue edits
  // into one durable replacement so an interrupted rebind cannot escape
  // without its corresponding deletion.
  bool _staging = false;
  Future<void> stageSchedule(Future<void> Function() edit) async {
    if (_staging) throw StateError('已有日程正在入队');
    final prior = List.of(outbox);
    final drafts = Map.of(conflicts);
    _staging = true;
    try {
      await edit();
      final deleting = outbox.any(
        (m) =>
            m.kind == SyncRecordKind.scheduleProject &&
            m.payload == null &&
            m.boundEpoch == null,
      );
      if (deleting &&
          (outbox.length > _wsMaxBatchMutations ||
              outbox.any((m) => m.boundEpoch != null) ||
              outbox.map((m) => m.compositeKey).toSet().length !=
                  outbox.length)) {
        throw const FormatException('项目改绑和删除必须同批，请先同步其他更改并分批改绑');
      }
    } catch (_) {
      outbox
        ..clear()
        ..addAll(prior);
      conflicts
        ..clear()
        ..addAll(drafts);
      rethrow;
    } finally {
      _staging = false;
    }
    await _persist();
  }

  Future<void> _persist() async {
    if (_staging) return;
    try {
      await _save();
    } catch (_) {
      // A failed write must not leave a cursor, receipt, or empty outbox
      // visible in memory that was never committed to the state file.
      records.clear();
      conflicts.clear();
      outbox.clear();
      epoch = cursor = null;
      receiptFloor = 0;
      reconcileRequired = false;
      _historyRetry.clear();
      assistantHistory = false;
      scheduleMode = null;
      _loadFromDisk();
      rethrow;
    }
  }

  Future<void> _save() async {
    beforePersist?.call();
    final payload = {
      'scope': scope,
      'epoch': epoch,
      'receipt_floor': receiptFloor,
      'cursor': cursor,
      'reconcile_required': reconcileRequired,
      if (_historyRetry.isNotEmpty) 'history_retry': _historyRetry,
      if (scheduleMode != null) 'schedule_mode': scheduleMode!.toJson(),
      'records': {
        for (final entry in records.entries) entry.key: entry.value.toJson(),
      },
      'outbox': [for (final item in outbox) item.toStorageJson()],
      'conflicts': {
        for (final entry in conflicts.entries) entry.key: entry.value.toJson(),
      },
    };
    await storeFile.parent.create(recursive: true);
    final tmp = File('${storeFile.path}.tmp');
    await tmp.writeAsString(jsonEncode(payload), flush: true);
    await tmp.rename(storeFile.path);
  }

  void _validatePayload(String kind, Map<String, dynamic> payload) {
    if (!SyncRecordKind.all.contains(kind)) {
      throw const FormatException('不支持的增量同步类型');
    }
    switch (kind) {
      case SyncRecordKind.assistantTurn:
        final turn = AssistantTurnPayload.fromJson(payload);
        final safe = AssistantTurnPayload.sanitized(
          threadId: turn.threadId,
          threadName: turn.threadName,
          position: turn.position,
          user: turn.user,
          assistant: turn.assistant,
          calendarWrite: turn.calendarWrite,
          workspaceWrite: turn.workspaceWrite,
        );
        if (!sameSyncValue(payload, safe.toJson())) {
          throw const SyncSanitizationException('只同步已完成的显示文本');
        }
      case SyncRecordKind.memory:
        final memory = MemorySyncPayload.fromJson(payload);
        if (containsSyncSecret(memory.key) ||
            containsSyncSecret(memory.value)) {
          throw const SyncSanitizationException('包含凭据的记忆不纳入云同步');
        }
      case SyncRecordKind.focusEntry:
        FocusEntryPayload.fromJson(payload);
      case SyncRecordKind.note:
      case SyncRecordKind.scheduleItem:
      case SyncRecordKind.scheduleProject:
      case SyncRecordKind.scheduleCountdown:
        _checkPayloadBytes(payload);
    }
  }

  bool pending(String kind, String id) =>
      outbox.any((m) => m.kind == kind && m.id == id);

  // Only coalesce edits that have not left this device. A bound operation
  // may already have been applied and must be replayed byte-for-byte.
  Future<void> _queue(
    String kind,
    String id,
    Map<String, dynamic>? payload,
  ) async {
    final existing = record(kind, id);
    if (conflicts.containsKey(keyOf(kind, id))) {
      throw StateError('记录冲突尚未解决');
    }
    final idx = outbox.lastIndexWhere((m) => m.kind == kind && m.id == id);
    final prev = idx < 0 ? null : outbox[idx];
    if (prev != null && sameSyncValue(prev.payload, payload)) return;
    if (existing?.deleted == true) throw StateError('已删除记录不能复用原 ID');
    if (existing == null && prev == null && payload == null) {
      throw StateError('记录不存在或已删除');
    }
    if (payload != null) {
      _validatePayload(kind, payload);
      if (kind == SyncRecordKind.note &&
          (existing?.payload?['schema'] == 2 ||
              prev?.payload?['schema'] == 2) &&
          payload['schema'] != 2) {
        throw const FormatException('schema 2 笔记不能降级为旧格式');
      }
    }
    final base =
        prev == null
            ? existing?.version ?? 0
            : prev.baseVersion + (prev.boundEpoch == null ? 0 : 1);
    if (prev != null && prev.boundEpoch == null) {
      outbox.removeAt(idx);
      if (base == 0 && payload == null) {
        await _persist();
        return;
      }
    }
    outbox.add(
      PendingWorkspaceMutation(
        opId: newSyncUuidV4(),
        kind: kind,
        id: id,
        baseVersion: base,
        payload:
            payload == null
                ? null
                : jsonDecode(jsonEncode(payload)) as Map<String, dynamic>,
      ),
    );
    await _persist();
  }

  Future<String> enqueueCreate(
    String kind,
    Map<String, dynamic> payload, {
    String? explicitId,
  }) async {
    final id = explicitId ?? newSyncUuidV4();
    if (!_wsUuidV4.hasMatch(id))
      throw const FormatException('记录 ID 须为小写 UUIDv4');
    if (records.containsKey(keyOf(kind, id)))
      throw StateError('记录 ID 已存在或已删除，不能复用');
    await _queue(kind, id, payload);
    return id;
  }

  Future<void> enqueueUpdate(
    String kind,
    String id,
    Map<String, dynamic> payload,
  ) async {
    if (record(kind, id) == null && !pending(kind, id))
      throw StateError('未核对原件，不能更新');
    await _queue(kind, id, payload);
  }

  Future<void> enqueueDelete(String kind, String id) => _queue(kind, id, null);

  // A refresh may already have seen an edit the user did not see. Never
  // rebase a delete onto that edit, even if an attachment forced the pull.
  Future<void> enqueueReviewedNoteDelete(String id, int? baseVersion) async {
    const kind = SyncRecordKind.note;
    final key = keyOf(kind, id);
    final existing = record(kind, id);
    final previous = outbox.where((m) => m.compositeKey == key).toList();
    final verified =
        baseVersion != null &&
        baseVersion > 0 &&
        existing?.version == baseVersion &&
        !conflicts.containsKey(key);
    if (verified &&
        previous.length == 1 &&
        previous.single.payload == null &&
        previous.single.baseVersion == baseVersion &&
        existing?.deleted == false) {
      return; // Preserve the original operation ID when retrying a delete.
    }
    // Supersede unsent edits atomically. A possibly delivered write needs
    // review, never a guessed baseVersion + 1 or a second implicit upload.
    outbox.removeWhere((m) => m.compositeKey == key);
    if (existing?.deleted == true ||
        (existing == null &&
            previous.isNotEmpty &&
            previous.every(
              (m) => m.boundEpoch == null && m.baseVersion == 0,
            ))) {
      conflicts.remove(key);
    } else if (!verified || previous.any((m) => m.boundEpoch != null)) {
      conflicts[key] = WorkspaceConflictDraft(
        kind: kind,
        id: id,
        localDeleted: true,
        localPayload: null,
        remoteRecord: existing,
      );
    } else {
      outbox.add(
        PendingWorkspaceMutation(
          opId: newSyncUuidV4(),
          kind: kind,
          id: id,
          baseVersion: baseVersion,
          payload: null,
        ),
      );
    }
    await _persist();
  }

  // A rejected schedule transaction was rolled back. Keep unrelated
  // notes/focus records and all operations with an uncertain outcome intact.
  Future<void> releaseRejectedSchedule() async {
    if (_rejected.isEmpty) return;
    if (const {
      'group_history_quota_exceeded',
      'group_id_reused',
      'schedule_group_missing',
    }.contains(_rejectedCode)) {
      // Restoring a rejected group list locally would cause an endless retry.
      // Keep it as a reviewable draft while rendering the server's actual IDs.
      for (final m in outbox.where((m) => _rejected.contains(m.opId))) {
        if (m.kind != SyncRecordKind.scheduleProject ||
            m.payload?['group_schema'] != 2)
          continue;
        final remote = record(m.kind, m.id);
        if (remote?.payload?['group_schema'] != 2) continue;
        conflicts[m.compositeKey] = WorkspaceConflictDraft(
          kind: m.kind,
          id: m.id,
          localPayload: m.payload,
          localDeleted: false,
          remoteRecord: remote,
        );
      }
    }
    outbox.removeWhere((m) => _rejected.contains(m.opId));
    await _persist();
    _rejected.clear();
    _rejectedCode = null;
  }

  String? _rejectedCode;
  final _rejected = <String>{};

  Future<WorkspaceConflictDraft?> clearConflict(String kind, String id) async {
    final removed = conflicts.remove(keyOf(kind, id));
    if (removed != null) await _persist();
    return removed;
  }

  Future<void> retainDraft(
    String kind,
    String id,
    Map<String, dynamic>? payload,
  ) async {
    final previous = conflicts[keyOf(kind, id)];
    if (previous != null &&
        sameSyncValue(previous.localPayload, payload) &&
        sameSyncValue(
          previous.remoteRecord?.toJson(),
          record(kind, id)?.toJson(),
        ))
      return;
    conflicts[keyOf(kind, id)] = WorkspaceConflictDraft(
      kind: kind,
      id: id,
      localPayload: payload,
      localDeleted: payload == null,
      remoteRecord: record(kind, id),
    );
    await _persist();
  }

  Future<void> resolveDraft(
    WorkspaceConflictDraft draft, {
    required bool keepLocal,
    String? selectedGroupId,
  }) async {
    final current = conflicts[draft.compositeKey];
    if (current == null || !sameSyncValue(current.toJson(), draft.toJson())) {
      throw StateError('冲突已更新，请重新核对');
    }
    final remote = record(draft.kind, draft.id);
    if (!sameSyncValue(draft.remoteRecord?.toJson(), remote?.toJson()) ||
        pending(draft.kind, draft.id)) {
      throw StateError('冲突版本已变化，请重新核对');
    }
    if (keepLocal) {
      final deleting = draft.localDeleted;
      final payload =
          draft.localPayload == null
              ? null
              : Map<String, dynamic>.from(draft.localPayload!);
      if (draft.kind == SyncRecordKind.note &&
          remote?.payload?['schema'] == 2 &&
          payload != null)
        payload['schema'] = 2;
      if (!deleting && payload == null) throw StateError('缺少本地草稿');
      if (payload != null &&
          draft.kind == SyncRecordKind.scheduleItem &&
          payload['project_id'] is String) {
        final project = record(
          SyncRecordKind.scheduleProject,
          payload['project_id'],
        );
        if (project == null || project.deleted) {
          throw StateError('原项目已删除，请重新分配或解除关联');
        }
        final fields = Map<String, dynamic>.from(payload['fields'] as Map);
        if (project.payload?['group_schema'] == 2 &&
            (fields['task'] == true || fields['d'] == null)) {
          final group = selectedGroupId ?? payload['group_id'];
          if (group is! String ||
              !(project.payload!['groups'] as List).any(
                (g) => g['id'] == group,
              )) {
            throw StateError('原分组已变化，请重新选择');
          }
          payload['fields'] = fields..remove('group');
          payload['group_id'] = group;
        }
      }
      if (payload != null &&
          draft.kind == SyncRecordKind.scheduleProject &&
          remote?.payload?['group_schema'] == 2) {
        // The conflict dialog explicitly confirms that the cloud's current
        // stable grouping is retained, including changes made on other devices.
        payload['fields'] = Map<String, dynamic>.from(payload['fields'] as Map)
          ..remove('groups');
        payload['group_schema'] = 2;
        payload['groups'] = remote!.payload!['groups'];
      }
      final absent = remote == null || remote.deleted;
      if (absent &&
          draft.kind == SyncRecordKind.scheduleProject &&
          payload?['group_schema'] == 2) {
        // A restored project is created under a fresh ID. Imported v5
        // groups only belong to the original project.
        payload!['groups'] = [
          for (final g in payload['groups'] as List)
            {'name': g['name'], 'id': newSyncUuidV4()},
        ];
      }
      if (payload != null) _validatePayload(draft.kind, payload);
      if (!deleting || !absent) {
        outbox.add(
          PendingWorkspaceMutation(
            opId: newSyncUuidV4(),
            kind: draft.kind,
            id: absent ? newSyncUuidV4() : draft.id,
            baseVersion: absent ? 0 : remote.version,
            payload: deleting ? null : payload,
          ),
        );
      }
    }
    conflicts.remove(draft.compositeKey);
    await _persist();
  }

  /// Atomically queues memory deletion (or correction) together with redacted
  /// assistant_turn revisions that contained the forgotten/obsolete value.
  Future<void> enqueueMemoryForgetWithHistoryRedaction({
    required String memoryId,
    required String redactedValue,
    String replacement = '[已移除]',
  }) async {
    final mem = record(SyncRecordKind.memory, memoryId);
    if (mem == null || mem.deleted) {
      throw StateError('目标记忆不存在或已删除');
    }
    if (outbox.isNotEmpty || conflicts.isNotEmpty || _staging) {
      throw StateError('请先处理未同步的改动');
    }
    final changes = <PendingWorkspaceMutation>[];
    changes.add(
      PendingWorkspaceMutation(
        opId: newSyncUuidV4(),
        kind: SyncRecordKind.memory,
        id: memoryId,
        baseVersion: mem.version,
        payload: null,
      ),
    );
    if (redactedValue.isNotEmpty) {
      for (final turn in recordsOf(SyncRecordKind.assistantTurn)) {
        final p = turn.payload;
        if (p == null || p['workspace_write'] != null) continue;
        final user = p['user'] as String;
        final assistant = p['assistant'] as String;
        if (!user.contains(redactedValue) &&
            !assistant.contains(redactedValue)) {
          continue;
        }
        final updated =
            AssistantTurnPayload(
              threadId: p['thread_id'] as String,
              threadName: p['thread_name'] as String,
              position: p['position'] as int,
              user: user.replaceAll(redactedValue, replacement),
              assistant: assistant.replaceAll(redactedValue, replacement),
              calendarWrite: p['calendar_write'] as Map<String, dynamic>?,
            ).toJson();
        _validatePayload(SyncRecordKind.assistantTurn, updated);
        changes.add(
          PendingWorkspaceMutation(
            opId: newSyncUuidV4(),
            kind: SyncRecordKind.assistantTurn,
            id: turn.id,
            baseVersion: turn.version,
            payload: updated,
          ),
        );
      }
    }
    if (changes.length > _wsMaxBatchMutations) {
      throw StateError('需同时修订的历史超过单批上限，已保留原记录');
    }
    outbox.addAll(changes);
    await _persist();
  }

  Future<Never> _requireReconciliation() async {
    reconcileRequired = true;
    await _persist();
    throw const IncrementalSyncException(
      409,
      'reset_required',
      '云端已恢复，请重新登录并核对本机草稿',
    );
  }

  Future<void> _pullAll() async {
    assistantHistory = false;
    var supportsHistory = true;
    while (true) {
      final WorkspaceSyncPage page;
      try {
        page = await transport.pullPage(cursor: cursor, limit: pageSize);
      } on IncrementalSyncException catch (error) {
        if (error.code == 'reset_required') await _requireReconciliation();
        rethrow;
      }
      if ((epoch != null && page.epoch != epoch) ||
          (scheduleMode != null &&
              page.schedule != null &&
              scheduleMode!.namespace != page.schedule!.namespace)) {
        await _requireReconciliation();
      }
      if (page.hasMore && (page.cursor == null || page.cursor == cursor)) {
        throw const FormatException('同步游标没有前进');
      }
      epoch = page.epoch;
      receiptFloor = page.receiptFloor;
      supportsHistory = supportsHistory && page.assistantHistory;
      if (page.schedule != null) scheduleMode = page.schedule;
      for (final change in page.changes) {
        final prior = records[change.compositeKey];
        if (prior != null && prior.version > change.version) continue;
        if ((change.kind == SyncRecordKind.assistantTurn ||
                change.kind == SyncRecordKind.memory) &&
            prior?.version != change.version) {
          _historyGeneration++;
        }
        records[change.compositeKey] = change;
        final draft = conflicts[change.compositeKey];
        if (draft != null) {
          conflicts[change.compositeKey] = WorkspaceConflictDraft(
            kind: change.kind,
            id: change.id,
            localPayload: draft.localPayload,
            localDeleted: draft.localDeleted,
            remoteRecord: change,
          );
        }
      }
      // One atomic rename publishes both the page and its matching cursor.
      cursor = page.cursor;
      await _persist();
      if (!page.hasMore) {
        assistantHistory = supportsHistory;
        return;
      }
    }
  }

  // Called only after a fresh sign-in and explicit review. Download into a
  // separate snapshot. Missing IDs become drafts, never external deletes.
  Future<void> reconcileAfterLogin() async {
    if (!reconcileRequired) return;
    final fresh = <String, SyncedWorkspaceRecord>{};
    String? next;
    WorkspaceSyncPage? last;
    do {
      final p = await transport.pullPage(cursor: next, limit: pageSize);
      if ((last != null && last.epoch != p.epoch) ||
          (scheduleMode != null &&
              scheduleMode!.namespace != p.schedule?.namespace) ||
          (p.hasMore && (p.cursor == null || p.cursor == next))) {
        throw const IncrementalSyncException(
          409,
          'reset_required',
          '恢复版本或迁移标识不一致',
        );
      }
      for (final item in p.changes) {
        fresh[item.compositeKey] = item;
      }
      next = p.cursor;
      last = p;
    } while (last.hasMore);
    final prior = Map.of(records);
    for (final r in prior.values) {
      final now = fresh[r.compositeKey];
      if (r.deleted ||
          (now != null &&
              !now.deleted &&
              sameSyncValue(r.payload, now.payload)))
        continue;
      conflicts.putIfAbsent(
        r.compositeKey,
        () => WorkspaceConflictDraft(
          kind: r.kind,
          id: r.id,
          localPayload: r.payload,
          localDeleted: false,
          remoteRecord: now,
        ),
      );
    }
    for (final item in outbox) {
      final now = fresh[item.compositeKey];
      if (now != null &&
          now.deleted == (item.payload == null) &&
          sameSyncValue(now.payload, item.payload)) {
        conflicts.remove(item.compositeKey);
      } else {
        conflicts[item.compositeKey] = WorkspaceConflictDraft(
          kind: item.kind,
          id: item.id,
          localPayload: item.payload,
          localDeleted: item.payload == null,
          remoteRecord: now,
        );
      }
    }
    for (final d in conflicts.values.toList()) {
      conflicts[d.compositeKey] = WorkspaceConflictDraft(
        kind: d.kind,
        id: d.id,
        localPayload: d.localPayload,
        localDeleted: d.localDeleted,
        remoteRecord: fresh[d.compositeKey],
      );
    }
    epoch = last.epoch;
    receiptFloor = last.receiptFloor;
    cursor = last.cursor;
    scheduleMode = last.schedule;
    assistantHistory = false;
    _historyRetry.clear();
    records
      ..clear()
      ..addAll(fresh);
    outbox.clear();
    reconcileRequired = false;
    await _persist();
  }

  Future<void> _reconcileExpired(List<PendingWorkspaceMutation> batch) async {
    final affected = batch.map((item) => item.opId).toSet();
    final next = <PendingWorkspaceMutation>[];
    for (final item in outbox) {
      if (!affected.contains(item.opId)) {
        final draft = conflicts[item.compositeKey];
        if (draft == null) {
          next.add(item);
        } else {
          // A follow-up edit to the same disputed record is the latest draft.
          conflicts[item.compositeKey] = WorkspaceConflictDraft(
            kind: item.kind,
            id: item.id,
            localPayload: item.payload,
            localDeleted: item.payload == null,
            remoteRecord: draft.remoteRecord,
          );
        }
        continue;
      }
      final remote = record(item.kind, item.id);
      if (remote != null &&
          remote.version > item.baseVersion &&
          remote.deleted == (item.payload == null) &&
          sameSyncValue(remote.payload, item.payload))
        continue;
      if ((remote?.version ?? 0) != item.baseVersion ||
          remote?.deleted == true) {
        conflicts[item.compositeKey] = WorkspaceConflictDraft(
          kind: item.kind,
          id: item.id,
          localPayload: item.payload,
          localDeleted: item.payload == null,
          remoteRecord: remote,
        );
      } else {
        next.add(
          item.rekey(
            epoch: epoch!,
            receiptFloor: receiptFloor,
            nextBaseVersion: item.baseVersion,
          ),
        );
      }
    }
    outbox
      ..clear()
      ..addAll(next.where((m) => !conflicts.containsKey(m.compositeKey)));
    await _persist();
  }

  Future<void> refresh() async {
    if (_staging) throw StateError('本机编辑尚未保存');
    if (reconcileRequired) {
      throw const IncrementalSyncException(
        409,
        'reset_required',
        '请重新登录并核对恢复版本',
      );
    }
    await _pullAll();
  }

  Future<void> sync() async {
    await refresh();
    await _drain(outbox);
  }

  /// Automatic assistant uploads require a fresh account snapshot and a
  /// capable server. Other domains' background flushes cannot send them.
  Future<bool> syncDisplayChanges(
    List<({String kind, String id, Map<String, dynamic>? payload})> edits,
    Future<bool> Function() current,
  ) async {
    if (!assistantHistory || reconcileRequired) return false;
    if (edits.isEmpty) {
      if (_historyRetry.isNotEmpty) {
        _historyRetry.clear();
        await _persist();
      }
      return true;
    }
    final generation = _historyGeneration;
    await refresh();
    if (!assistantHistory || _historyGeneration != generation) return false;
    final queue = <PendingWorkspaceMutation>[];
    for (final edit in edits) {
      final kind = edit.kind, id = edit.id, payload = edit.payload;
      final key = keyOf(kind, id);
      final original = records[key];
      if ((kind != SyncRecordKind.assistantTurn &&
              kind != SyncRecordKind.memory) ||
          !_wsUuidV4.hasMatch(id) ||
          original?.deleted == true ||
          (original == null && payload == null) ||
          conflicts.containsKey(key) ||
          pending(kind, id)) {
        throw const FormatException('助手历史版本需核对');
      }
      if (payload != null) _validatePayload(kind, payload);
      final version = original?.version ?? 0;
      final retry = _historyRetry[key];
      final matches =
          retry != null &&
          retry['epoch'] == epoch &&
          retry['version'] == version &&
          retry['digest'] == _editDigest(payload);
      queue.add(
        PendingWorkspaceMutation(
          kind: kind,
          id: id,
          payload: payload,
          baseVersion: version,
          opId: matches ? retry['op_id'] as String : newSyncUuidV4(),
          boundEpoch: matches ? epoch : null,
          boundReceiptFloor: matches ? retry['floor'] as int : null,
        ),
      );
    }
    return _drain(
      queue,
      current:
          () async =>
              assistantHistory &&
              generation == _historyGeneration &&
              await current(),
    );
  }

  String _editDigest(Map<String, dynamic>? payload) =>
      sha256.convert(utf8.encode(jsonEncode(payload))).toString();

  Future<bool> _drain(
    List<PendingWorkspaceMutation> queue, {
    Future<bool> Function()? current,
  }) async {
    var refreshes = 0;
    while (queue.isNotEmpty) {
      final targetEpoch = queue.first.boundEpoch ?? epoch!;
      final floor = queue.first.boundReceiptFloor ?? receiptFloor;
      if (targetEpoch != epoch) await _requireReconciliation();
      final batch = <PendingWorkspaceMutation>[];
      final keys = <String>{};
      for (var i = 0; i < math.min(_wsMaxBatchMutations, queue.length); i++) {
        var m = queue[i];
        if (!keys.add(m.compositeKey) ||
            (m.boundEpoch != null &&
                (m.boundEpoch != targetEpoch || m.boundReceiptFloor != floor)))
          break;
        if (m.boundEpoch == null) queue[i] = m = m.bind(targetEpoch, floor);
        batch.add(m);
      }
      if (current != null) {
        for (final m in batch) {
          _historyRetry[m.compositeKey] = {
            'epoch': targetEpoch,
            'floor': floor,
            'op_id': m.opId,
            'digest': _editDigest(m.payload),
            'version': m.baseVersion,
            if (m.kind == SyncRecordKind.assistantTurn && m.payload != null)
              'thread': m.payload!['thread_id'],
          };
        }
      }
      await _persist();
      if (current != null && !await current()) return false;
      final scheduling = batch.any((m) => SyncRecordKind.isSchedule(m.kind));
      if (scheduling && scheduleMode == null) await _requireReconciliation();
      SyncPushResponse response;
      try {
        response = await transport.pushBatch(
          epoch: targetEpoch,
          receiptFloor: floor,
          mutations: [for (final m in batch) m.toWireJson()],
          scheduleNamespace: scheduling ? scheduleMode?.namespace : null,
        );
      } on IncrementalSyncException catch (error) {
        if (error.code == 'reset_required') await _requireReconciliation();
        if (error.code == 'receipt_window_expired' && refreshes++ < 2) {
          await _pullAll();
          if (current != null) {
            // Re-export on the next poll after comparing the new versions.
            for (final m in batch) {
              _historyRetry.remove(m.compositeKey);
            }
            await _persist();
            return false;
          }
          await _reconcileExpired(batch);
          continue;
        }
        if (isRejectedScheduleWrite(error.statusCode, error.code)) {
          _rejectedCode = error.code;
          _rejected.addAll(
            batch
                .where((m) => SyncRecordKind.isSchedule(m.kind))
                .map((m) => m.opId),
          );
        }
        rethrow;
      }
      if (response.epoch != epoch) await _requireReconciliation();
      final results = {for (final r in response.results) r.opId: r};
      if (results.length != batch.length ||
          response.results.length != batch.length) {
        throw const FormatException('同步回执数量不符，保留原操作');
      }
      for (final m in batch) {
        final r = results[m.opId];
        final meta = r?.recordMeta;
        if (r == null ||
            !const {'applied', 'conflict'}.contains(r.status) ||
            (meta != null &&
                (meta['id'] != m.id ||
                    meta['kind'] != m.kind ||
                    meta['version'] is! int ||
                    meta['seq'] is! int ||
                    meta['deleted'] is! bool)) ||
            (r.status == 'applied' &&
                (meta == null ||
                    meta['version'] != m.baseVersion + 1 ||
                    meta['deleted'] != (m.payload == null)))) {
          throw const FormatException('同步回执身份或版本不符，保留原操作');
        }
      }
      receiptFloor = math.max(receiptFloor, response.receiptFloor);
      queue.removeRange(0, batch.length);
      var conflicted = false;
      for (final m in batch) {
        if (current != null) _historyRetry.remove(m.compositeKey);
        final r = results[m.opId]!;
        final prev = records[m.compositeKey];
        if (r.status == 'applied') {
          final meta = r.recordMeta!;
          // Replayed receipts describe the *original* commit. A fresh pull
          // may already contain a later version or a tombstone.
          if ((prev?.version ?? 0) >= (meta['version'] as int)) continue;
          records[m.compositeKey] = SyncedWorkspaceRecord(
            kind: m.kind,
            id: m.id,
            seq: meta['seq'],
            version: meta['version'],
            deleted: meta['deleted'],
            payload: m.payload,
            legacyPosition: prev?.legacyPosition,
          );
        } else {
          conflicted = true;
          final latest =
              queue
                  .where((item) => item.compositeKey == m.compositeKey)
                  .lastOrNull ??
              m;
          queue.removeWhere((item) => item.compositeKey == m.compositeKey);
          conflicts[m.compositeKey] = WorkspaceConflictDraft(
            kind: m.kind,
            id: m.id,
            localPayload: latest.payload,
            localDeleted: latest.payload == null,
            remoteRecord: prev,
          );
        }
      }
      await _persist();
      if (conflicted) await _pullAll();
    }
    return true;
  }
}
