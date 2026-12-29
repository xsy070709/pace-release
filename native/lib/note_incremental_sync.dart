import 'dart:convert';
import 'dart:math' as math;

const int _syncMaxTitleCodePoints = 200;
const int _syncMaxRows = 500;
const int _syncMaxPayloadBytes = 16 * 1024;

String newSyncUuidV4() {
  final random = math.Random.secure();
  final bytes = List<int>.generate(16, (_) => random.nextInt(256));
  bytes[6] = (bytes[6] & 0x0f) | 0x40;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  String hex(int from, int to) =>
      bytes
          .sublist(from, to)
          .map((b) => b.toRadixString(16).padLeft(2, '0'))
          .join();
  return '${hex(0, 4)}-${hex(4, 6)}-${hex(6, 8)}-${hex(8, 10)}-${hex(10, 16)}';
}

class NoteSyncUnsupportedException implements Exception {
  const NoteSyncUnsupportedException(this.message);
  final String message;
  @override
  String toString() => message;
}

class IncrementalSyncException implements Exception {
  const IncrementalSyncException(this.statusCode, this.code, this.message);
  final int statusCode;
  final String code;
  final String message;
  @override
  String toString() => 'IncrementalSyncException($statusCode, $code): $message';
}

class NoteSyncRow {
  const NoteSyncRow({
    required this.text,
    this.kind = 'paragraph',
    this.checked,
  });

  final String text;
  final String kind;
  final bool? checked;

  Map<String, dynamic> toJson() {
    if (!const {'paragraph', 'heading', 'bullet', 'check'}.contains(kind)) {
      throw const FormatException('笔记行类型无效');
    }
    if (checked != null && kind != 'check') {
      throw const FormatException('仅待办行允许包含完成状态');
    }
    return {
      'text': text,
      if (kind != 'paragraph') 'kind': kind,
      if (kind == 'check' && checked != null) 'checked': checked,
    };
  }

  factory NoteSyncRow.fromJson(Map<String, dynamic> json) {
    final text = json['text'];
    final kind = (json['kind'] as String?) ?? 'paragraph';
    final checked = json['checked'];
    if (text is! String ||
        !const {'paragraph', 'heading', 'bullet', 'check'}.contains(kind) ||
        (checked != null && (kind != 'check' || checked is! bool))) {
      throw const FormatException('笔记行格式无效');
    }
    return NoteSyncRow(text: text, kind: kind, checked: checked as bool?);
  }
}

class NoteSyncPayload {
  NoteSyncPayload({
    required this.title,
    required this.folder,
    required List<NoteSyncRow> rows,
  }) : rows = List.unmodifiable(rows) {
    _validate();
  }

  final String title;
  final int folder;
  final List<NoteSyncRow> rows;

  void _validate() {
    if (title.runes.length > _syncMaxTitleCodePoints) {
      throw const FormatException('笔记标题超过 200 字符上限');
    }
    if (folder < 0 || folder > 2) {
      throw const FormatException('笔记文件夹编号无效');
    }
    if (rows.length > _syncMaxRows) {
      throw const FormatException('笔记行数超过 500 行上限');
    }
    final encoded = utf8.encode(jsonEncode(toJson()));
    if (encoded.length > _syncMaxPayloadBytes) {
      throw const FormatException('笔记正文超过 16 KiB 同步上限');
    }
  }

  Map<String, dynamic> toJson() => {
    'title': title,
    'folder': folder,
    'rows': [for (final row in rows) row.toJson()],
  };

  factory NoteSyncPayload.fromJson(Map<String, dynamic> json) {
    final title = json['title'];
    final folder = json['folder'];
    final rawRows = json['rows'];
    if (title is! String || folder is! int || rawRows is! List) {
      throw const FormatException('笔记载荷格式无效');
    }
    return NoteSyncPayload(
      title: title,
      folder: folder,
      rows: [
        for (final row in rawRows)
          NoteSyncRow.fromJson(Map<String, dynamic>.from(row as Map)),
      ],
    );
  }

  /// Converts a local note document to plain-text sync payload.
  /// Rejects documents containing local attachments so originals remain local.
  factory NoteSyncPayload.fromLocalNoteDoc(Map<String, dynamic> doc) {
    final rawRows = doc['rows'] as List? ?? const [];
    final converted = <NoteSyncRow>[];
    for (final raw in rawRows) {
      final row = Map<String, dynamic>.from(raw as Map);
      if (row['tag'] != null || row['src'] != null) {
        throw const NoteSyncUnsupportedException('含附件的笔记暂留本机，等待附件契约');
      }
      final kind = switch (row['k']) {
        'h' => 'heading',
        'u' => 'bullet',
        'c' => 'check',
        _ => 'paragraph',
      };
      converted.add(
        NoteSyncRow(
          text: row['t'] as String? ?? '',
          kind: kind,
          checked: kind == 'check' ? row['ok'] == true : null,
        ),
      );
    }
    return NoteSyncPayload(
      title: doc['title'] as String? ?? '',
      folder: (doc['f'] as int? ?? 0).clamp(0, 2),
      rows: converted,
    );
  }

  String canonicalJson() => jsonEncode(toJson());
}

class SyncMutationResult {
  const SyncMutationResult({
    required this.opId,
    required this.status,
    required this.recordMeta,
  });

  final String opId;
  final String status;
  final Map<String, dynamic>? recordMeta;

  factory SyncMutationResult.fromJson(Map<String, dynamic> json) =>
      SyncMutationResult(
        opId: json['op_id'] as String,
        status: json['status'] as String,
        recordMeta:
            json['record'] == null
                ? null
                : Map<String, dynamic>.from(json['record'] as Map),
      );
}

class SyncPushResponse {
  const SyncPushResponse({
    required this.epoch,
    required this.receiptFloor,
    required this.results,
  });

  final String epoch;
  final int receiptFloor;
  final List<SyncMutationResult> results;
}
