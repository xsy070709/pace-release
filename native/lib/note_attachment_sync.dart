import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'note_incremental_sync.dart';
import 'workspace_incremental_sync.dart';

const int maxAttachmentBytes = 8 * 1024 * 1024;
const int _v2MaxTitleCodePoints = 200;
const int _v2MaxRows = 500;
const int _v2MaxPayloadBytes = 16 * 1024;
const String _attTestCert = String.fromEnvironment('PACE_LOCAL_CLOUD_CERT');

final RegExp _sha256Hex = RegExp(r'^[0-9a-f]{64}$');
final RegExp _forbiddenFilenameChars = RegExp(r'[<>:"/\\|?*\x00-\x1f\x7f]');
final RegExp _reservedWindowsStem = RegExp(
  r'^(?:CON|PRN|AUX|NUL|CONIN\$|CONOUT\$|(?:COM|LPT)[1-9¹²³])$',
  caseSensitive: false,
);

class AttachmentIntegrityException implements Exception {
  const AttachmentIntegrityException(this.message);
  final String message;
  @override
  String toString() => message;
}

class AttachmentMigrationException implements Exception {
  const AttachmentMigrationException(this.message);
  final String message;
  @override
  String toString() => message;
}

String validateAttachmentFilename(String name) {
  if (name.isEmpty ||
      name.runes.length > 120 ||
      name == '.' ||
      name == '..' ||
      name.endsWith('.') ||
      name.endsWith(' ') ||
      _forbiddenFilenameChars.hasMatch(name)) {
    throw const FormatException('附件文件名包含非法字符或长度无效');
  }
  final stem = name.split('.').first.trimRight();
  if (_reservedWindowsStem.hasMatch(stem)) {
    throw const FormatException('附件文件名使用了平台保留设备名');
  }
  return name;
}

class NoteAttachmentRow {
  NoteAttachmentRow({
    required this.sha256,
    required this.filename,
    required this.media,
  }) {
    if (!_sha256Hex.hasMatch(sha256)) {
      throw const FormatException('附件 SHA-256 摘要格式无效');
    }
    if (!const {'image', 'audio', 'video', 'file'}.contains(media)) {
      throw const FormatException('附件媒体类型无效');
    }
    validateAttachmentFilename(filename);
  }

  final String sha256;
  final String filename;
  final String media;

  Map<String, dynamic> toJson() => {
    'kind': 'attachment',
    'sha256': sha256,
    'filename': filename,
    'media': media,
  };

  factory NoteAttachmentRow.fromJson(Map<String, dynamic> json) {
    if (json['kind'] != 'attachment') {
      throw const FormatException('不是有效的附件行');
    }
    return NoteAttachmentRow(
      sha256: json['sha256'] as String,
      filename: json['filename'] as String,
      media: json['media'] as String,
    );
  }
}

/// Note schema 2 payload supporting interleaved text rows and attachment rows.
/// Once schema 2, even removing the last attachment keeps `schema: 2`.
class NoteV2Payload {
  NoteV2Payload({
    required this.title,
    required this.folder,
    required List<Object> rows,
  }) : rows = List.unmodifiable(rows) {
    if (title.runes.length > _v2MaxTitleCodePoints) {
      throw const FormatException('笔记标题超过 200 字符上限');
    }
    if (folder < 0 || folder > 2) {
      throw const FormatException('笔记文件夹编号无效');
    }
    if (rows.length > _v2MaxRows) {
      throw const FormatException('笔记行数超过 500 行上限');
    }
    for (final row in rows) {
      if (row is! NoteSyncRow && row is! NoteAttachmentRow) {
        throw const FormatException('schema 2 笔记行类型无效');
      }
    }
    final encoded = utf8.encode(jsonEncode(toJson()));
    if (encoded.length > _v2MaxPayloadBytes) {
      throw const FormatException('笔记正文超过 16 KiB 同步上限');
    }
  }

  final String title;
  final int folder;
  final List<Object> rows;

  List<String> get referencedDigests => [
    for (final row in rows)
      if (row is NoteAttachmentRow) row.sha256,
  ];

  NoteV2Payload withoutAttachments() => NoteV2Payload(
    title: title,
    folder: folder,
    rows: [
      for (final row in rows)
        if (row is NoteSyncRow) row,
    ],
  );

  Map<String, dynamic> toJson() => {
    'schema': 2,
    'title': title,
    'folder': folder,
    'rows': [
      for (final row in rows)
        if (row is NoteSyncRow)
          row.toJson()
        else
          (row as NoteAttachmentRow).toJson(),
    ],
  };

  factory NoteV2Payload.fromJson(Map<String, dynamic> json) {
    if (json['schema'] != 2) {
      throw const FormatException('缺少 schema: 2 标识');
    }
    final rawRows = json['rows'] as List;
    final parsed = <Object>[];
    for (final raw in rawRows) {
      final map = Map<String, dynamic>.from(raw as Map);
      if (map['kind'] == 'attachment') {
        parsed.add(NoteAttachmentRow.fromJson(map));
      } else {
        parsed.add(NoteSyncRow.fromJson(map));
      }
    }
    return NoteV2Payload(
      title: json['title'] as String,
      folder: json['folder'] as int,
      rows: parsed,
    );
  }
}

class AttachmentUploadReceipt {
  const AttachmentUploadReceipt({
    required this.sha256,
    required this.size,
    required this.created,
  });

  final String sha256;
  final int size;
  final bool created;
}

class PendingAttachmentBlob {
  const PendingAttachmentBlob({required this.sha256, required this.bytes});
  final String sha256;
  final Uint8List bytes;
}

abstract interface class AttachmentSyncTransport {
  Future<AttachmentUploadReceipt> upload(String digest, Uint8List bytes);
  Future<Uint8List> download(String digest);
  Future<void> delete(String digest);
  Future<int> collectGarbage();
}

class HttpAttachmentSyncTransport implements AttachmentSyncTransport {
  HttpAttachmentSyncTransport({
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

  String get _cert => pinnedCertificateBase64 ?? _attTestCert;

  @override
  Future<AttachmentUploadReceipt> upload(String digest, Uint8List bytes) async {
    if (!_sha256Hex.hasMatch(digest)) {
      throw const FormatException('附件摘要格式无效');
    }
    if (bytes.isEmpty || bytes.length > maxAttachmentBytes) {
      throw const FormatException('附件大小须为 1 字节至 8 MiB');
    }
    final client = HttpWorkspaceSyncTransport.createClient(
      origin,
      pinnedCertificateBase64: _cert,
    );
    _active.add(client);
    try {
      final request = await client
          .openUrl('PUT', origin.resolve('/v1/attachments/$digest'))
          .timeout(const Duration(seconds: 12));
      request.followRedirects = false;
      request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
      request.headers.set(
        HttpHeaders.contentTypeHeader,
        'application/octet-stream',
      );
      request.contentLength = bytes.length;
      request.add(bytes);
      final response = await request.close().timeout(
        const Duration(seconds: 30),
      );
      final received = BytesBuilder();
      await for (final part in response.timeout(const Duration(seconds: 15))) {
        if (received.length + part.length > 16384)
          throw const FormatException('附件回执过大');
        received.add(part);
      }
      final decoded =
          jsonDecode(utf8.decode(received.takeBytes())) as Map<String, dynamic>;
      if (response.statusCode != 200 && response.statusCode != 201) {
        final code =
            decoded['error'] as String? ?? 'http_${response.statusCode}';
        throw IncrementalSyncException(
          response.statusCode,
          code,
          '附件上传失败 ($code)',
        );
      }
      if (decoded['sha256'] != digest || decoded['size'] != bytes.length) {
        throw const AttachmentIntegrityException('附件回执不符');
      }
      return AttachmentUploadReceipt(
        sha256: decoded['sha256'] as String,
        size: decoded['size'] as int,
        created: response.statusCode == 201,
      );
    } finally {
      _active.remove(client);
      client.close(force: true);
    }
  }

  @override
  Future<Uint8List> download(String digest) async {
    if (!_sha256Hex.hasMatch(digest)) {
      throw const FormatException('附件摘要格式无效');
    }
    final client = HttpWorkspaceSyncTransport.createClient(
      origin,
      pinnedCertificateBase64: _cert,
    );
    _active.add(client);
    try {
      final request = await client
          .openUrl('GET', origin.resolve('/v1/attachments/$digest'))
          .timeout(const Duration(seconds: 12));
      request.followRedirects = false;
      request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
      final response = await request.close().timeout(
        const Duration(seconds: 30),
      );
      final received = BytesBuilder();
      await for (final part in response.timeout(const Duration(seconds: 30))) {
        if (received.length + part.length > maxAttachmentBytes) {
          throw const IncrementalSyncException(
            413,
            'attachment_too_large',
            '下载附件超过 8 MiB 上限',
          );
        }
        received.add(part);
      }
      final raw = received.takeBytes();
      if (response.statusCode != 200) {
        String code = 'http_${response.statusCode}';
        try {
          final parsed = jsonDecode(utf8.decode(raw));
          if (parsed is Map && parsed['error'] is String) {
            code = parsed['error'] as String;
          }
        } catch (_) {}
        throw IncrementalSyncException(
          response.statusCode,
          code,
          '附件下载失败 ($code)',
        );
      }
      if (raw.isEmpty || sha256.convert(raw).toString() != digest) {
        throw const AttachmentIntegrityException('附件内容未通过核验');
      }
      return raw;
    } finally {
      _active.remove(client);
      client.close(force: true);
    }
  }

  @override
  Future<void> delete(String digest) async {
    if (!_sha256Hex.hasMatch(digest)) {
      throw const FormatException('附件摘要格式无效');
    }
    final client = HttpWorkspaceSyncTransport.createClient(
      origin,
      pinnedCertificateBase64: _cert,
    );
    _active.add(client);
    try {
      final request = await client
          .openUrl('DELETE', origin.resolve('/v1/attachments/$digest'))
          .timeout(const Duration(seconds: 10));
      request.followRedirects = false;
      request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
      final response = await request.close().timeout(
        const Duration(seconds: 12),
      );
      final received = BytesBuilder();
      await for (final part in response.timeout(const Duration(seconds: 15))) {
        if (received.length + part.length > 16384)
          throw const FormatException('附件回执过大');
        received.add(part);
      }
      if (response.statusCode == 204) return;
      final decoded =
          jsonDecode(utf8.decode(received.takeBytes())) as Map<String, dynamic>;
      final code = decoded['error'] as String? ?? 'http_${response.statusCode}';
      throw IncrementalSyncException(
        response.statusCode,
        code,
        '删除附件失败 ($code)',
      );
    } finally {
      _active.remove(client);
      client.close(force: true);
    }
  }

  @override
  Future<int> collectGarbage() async {
    final decoded = await HttpWorkspaceSyncTransport.exchangeJson(
      origin: origin,
      method: 'POST',
      path: '/v1/attachments/gc',
      authorization: 'Bearer $token',
      pinnedCertificateBase64: _cert,
      active: _active,
    );
    return decoded['deleted'] as int;
  }
}

/// Account- and digest-scoped attachment cache. Never uses untrusted filenames
/// for filesystem paths, and always verifies SHA-256 before caching or serving.
class AccountAttachmentCache {
  AccountAttachmentCache({required this.scope, required this.rootDir});

  final String scope;
  final Directory rootDir;

  File _blobFile(String digest) {
    if (!_sha256Hex.hasMatch(digest)) {
      throw const FormatException('附件摘要格式无效');
    }
    return File(
      '${rootDir.path}${Platform.pathSeparator}$scope${Platform.pathSeparator}$digest.blob',
    );
  }

  bool hasValidCached(String digest) {
    final file = _blobFile(digest);
    if (!file.existsSync() ||
        file.lengthSync() > maxAttachmentBytes ||
        file.lengthSync() == 0)
      return false;
    final bytes = file.readAsBytesSync();
    return sha256.convert(bytes).toString() == digest;
  }

  Future<File> putVerified(String digest, Uint8List bytes) async {
    final target = _blobFile(digest);
    final actual = sha256.convert(bytes).toString();
    if (bytes.isEmpty ||
        bytes.length > maxAttachmentBytes ||
        actual != digest) {
      throw const AttachmentIntegrityException('附件的 SHA-256 校验不匹配，已拒收');
    }
    if (hasValidCached(digest)) return target;
    await target.parent.create(recursive: true);
    final tmp = File('${target.path}.tmp');
    await tmp.writeAsBytes(bytes, flush: true);
    await tmp.rename(target.path);
    return target;
  }

  Future<File> fetchOrDownload(
    String digest,
    AttachmentSyncTransport transport,
  ) async {
    final target = _blobFile(digest);
    if (hasValidCached(digest)) return target;
    final downloaded = await transport.download(digest);
    final actual = sha256.convert(downloaded).toString();
    if (downloaded.isEmpty ||
        downloaded.length > maxAttachmentBytes ||
        actual != digest) {
      throw const AttachmentIntegrityException('下载附件的 SHA-256 校验不匹配，已拒收');
    }
    await target.parent.create(recursive: true);
    final tmp = File('${target.path}.tmp');
    await tmp.writeAsBytes(downloaded, flush: true);
    await tmp.rename(target.path);
    return target;
  }
}

class PreparedLegacyNote {
  const PreparedLegacyNote({
    required this.cloudId,
    required this.payload,
    required this.uploads,
  });

  final String cloudId;
  final NoteV2Payload payload;
  final List<PendingAttachmentBlob> uploads;
}

/// Migrates legacy local notes (with optional local attachment paths) into
/// schema 2 notes while keeping local paths strictly on-device.
class LocalNoteMigrator {
  LocalNoteMigrator({required this.scope, required this.mappingFile}) {
    _loadMapping();
  }

  final String scope;
  final File mappingFile;
  final Map<String, String> _localToCloudId = {};

  void _loadMapping() {
    if (!mappingFile.existsSync()) return;
    final raw = jsonDecode(mappingFile.readAsStringSync());
    if (raw is! Map || raw['scope'] != scope)
      throw const FormatException('笔记映射与账号不符');
    final entries = raw['notes'] as Map? ?? const {};
    for (final entry in entries.entries) {
      _localToCloudId[entry.key as String] = entry.value as String;
    }
  }

  Future<void> _saveMapping() async {
    await mappingFile.parent.create(recursive: true);
    final tmp = File('${mappingFile.path}.tmp');
    await tmp.writeAsString(
      jsonEncode({'scope': scope, 'notes': _localToCloudId}),
      flush: true,
    );
    await tmp.rename(mappingFile.path);
  }

  // A first upload can have reached the server before its receipt or cloudId
  // reached the workspace. Never allocate an ID while processing a deletion.
  String? knownCloudId(int localId) => _localToCloudId['$localId'];

  Future<String> _cloudIdFor(int localId) async {
    final key = '$localId';
    final existing = _localToCloudId[key];
    if (existing != null) return existing;
    final created = newSyncUuidV4();
    _localToCloudId[key] = created;
    try {
      await _saveMapping();
    } catch (_) {
      _localToCloudId.remove(key);
      rethrow;
    }
    return created;
  }

  Future<PreparedLegacyNote> prepareLegacyNote({
    required Map<String, dynamic> localDoc,
  }) async {
    final localId = localDoc['id'] as int;
    final cloudId =
        localDoc['cloudId'] as String? ?? await _cloudIdFor(localId);
    final rawRows = localDoc['rows'] as List? ?? const [];
    final rows = <Object>[];
    final uploadsByDigest = <String, PendingAttachmentBlob>{};
    var attachmentIndex = 0;

    for (final raw in rawRows) {
      final row = Map<String, dynamic>.from(raw as Map);
      final tag = row['tag'] as String?;
      final src = row['src'] as String?;
      if (tag != null || src != null) {
        attachmentIndex++;
        if (src == null || src.isEmpty) {
          throw const AttachmentMigrationException('旧笔记附件路径缺失，整篇保留在本机');
        }
        final file = File(src);
        if (!await file.exists()) {
          throw AttachmentMigrationException(
            '附件文件不存在，整篇笔记保留在本机 ($attachmentIndex)',
          );
        }
        final size = await file.length();
        if (size < 1 || size > maxAttachmentBytes) {
          throw const AttachmentMigrationException('附件为空或超过 8 MiB，整篇笔记保留在本机');
        }
        final bytes = await file.readAsBytes();
        if (bytes.isEmpty || bytes.length > maxAttachmentBytes) {
          throw const AttachmentMigrationException('附件为空或超过 8 MiB，整篇笔记保留在本机');
        }
        final digest = sha256.convert(bytes).toString();
        final media = switch (tag) {
          'img' => 'image',
          'audio' => 'audio',
          'video' => 'video',
          _ => 'file',
        };
        final extMatch = RegExp(r'\.([A-Za-z0-9]{1,8})$').firstMatch(src);
        final ext = extMatch == null ? 'bin' : extMatch[1]!.toLowerCase();
        if (row['sha256'] != null && row['sha256'] != digest) {
          throw const AttachmentMigrationException('缓存附件已变化，请重新下载');
        }
        final displayName =
            row['filename'] as String? ?? '附件-$attachmentIndex.$ext';
        rows.add(
          NoteAttachmentRow(
            sha256: digest,
            filename: displayName,
            media: media,
          ),
        );
        uploadsByDigest.putIfAbsent(
          digest,
          () => PendingAttachmentBlob(sha256: digest, bytes: bytes),
        );
      } else {
        final kind = switch (row['k']) {
          'h' => 'heading',
          'u' => 'bullet',
          'c' => 'check',
          _ => 'paragraph',
        };
        rows.add(
          NoteSyncRow(
            text: row['t'] as String? ?? '',
            kind: kind,
            checked: kind == 'check' ? row['ok'] == true : null,
          ),
        );
      }
    }

    final payload = NoteV2Payload(
      title: localDoc['title'] as String? ?? '',
      folder: (localDoc['f'] as int? ?? 0).clamp(0, 2),
      rows: rows,
    );
    return PreparedLegacyNote(
      cloudId: cloudId,
      payload: payload,
      uploads: uploadsByDigest.values.toList(),
    );
  }
}

/// Uploads all referenced attachment binaries first, then commits the schema 2
/// note mutation so the server transaction sees all digests present.
Future<void> uploadAndSyncNoteV2({
  required WorkspaceIncrementalSyncEngine engine,
  required AttachmentSyncTransport attachments,
  required String noteId,
  required NoteV2Payload payload,
  required List<PendingAttachmentBlob> uploads,
}) async {
  for (final blob in uploads) {
    await attachments.upload(blob.sha256, blob.bytes);
  }
  final existing = engine.record(SyncRecordKind.note, noteId);
  if (existing == null) {
    await engine.enqueueCreate(
      SyncRecordKind.note,
      payload.toJson(),
      explicitId: noteId,
    );
  } else {
    await engine.enqueueUpdate(SyncRecordKind.note, noteId, payload.toJson());
  }
  await engine.sync();
}
