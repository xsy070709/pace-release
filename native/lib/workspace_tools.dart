part of 'main.dart';

// A document number stays with its contents when the user changes folders,
// inserts at the front, or deletes a sibling. It is local to the notebook.
List<Obj> _paragraphs(String text) => [
  for (final line in text.replaceAll('\r\n', '\n').split('\n')) {'t': line},
];

Obj newDocument(
  Obj book, {
  String title = '',
  String body = '',
  int folder = 0,
}) {
  book['lastId'] = (book['lastId'] as int? ?? 0) + 1;
  return {
    'id': book['lastId'],
    'title': title,
    'f': folder,
    'rows': _paragraphs(body),
  };
}

enum _Entity {
  note('笔记', 'id', 'title'),
  project('项目', 'idx', 'name'),
  task('任务', 'id', 't');

  const _Entity(this.label, this.id, this.name);
  final String label, id, name;
  String display(Obj item) {
    final title = item[name] as String? ?? '';
    return '$label #${item[id]}「${title.isEmpty ? "无标题" : title}」';
  }
}

String _key(String value) => value.trim().toLowerCase();
String _unquote(String value) {
  final s = value.trim();
  for (final pair in ['「」', '“”', '""', '《》']) {
    if (s.length > 1 && s.startsWith(pair[0]) && s.endsWith(pair[1]))
      return s.substring(1, s.length - 1).trim();
  }
  return s;
}

String _noteText(Obj note) => (note['rows'] as List)
    .map(
      (r) =>
          r['tag'] != null
              ? '[附件]'
              : r['k'] == 'c'
              ? '${r['ok'] == true ? "[已完成]" : "[待办]"} ${r['t']}'
              : r['t'] ?? '',
    )
    .join('\n');

extension WorkspaceTools on PaceState {
  int get nextProjectId =>
      [
        seq,
        for (final p in projects) p['idx'] as int,
        for (final item in data) item['p'] as int? ?? 0,
      ].reduce(math.max) +
      1;

  void ensureNoteIds() {
    final book = notes['notes'] as Obj?;
    if (book == null) return;
    final docs = List<Obj>.from(book['docs'] ?? const []);
    var high = book['lastId'] as int? ?? 0;
    for (final item in docs) {
      if (item['id'] is int) high = math.max(high, item['id'] as int);
    }
    final seen = <int>{};
    final migrated = <Obj>[];
    for (final doc in docs) {
      final id = doc['id'];
      if (id is int && id > 0 && seen.add(id)) {
        migrated.add(doc);
      } else {
        migrated.add({...doc, 'id': ++high});
      }
    }
    notes = {
      ...notes,
      'notes': {...book, 'docs': migrated, 'lastId': high},
    };
  }

  List<Obj> _records(_Entity kind) => switch (kind) {
    _Entity.project => projects,
    _Entity.task => data.where((e) => e['task'] == true).toList(),
    _Entity.note =>
      List<Obj>.from(notes['notes']?['docs'] ?? const [])
          .where(
            (doc) =>
                (doc['title'] ?? '').trim().isNotEmpty ||
                _noteText(doc).trim().isNotEmpty,
          )
          .toList(),
  };

  Obj _locate(_Entity kind, String raw) {
    final value = _unquote(raw);
    final number = RegExp(r'^[#＃](\d+)$').firstMatch(raw.trim());
    if (value.isEmpty ||
        const ['全部', '所有', '所有的', '全部的', '*'].contains(value)) {
      throw FormatException('请逐项指定${kind.label}名称或 #编号。');
    }
    final matches =
        _records(kind)
            .where(
              (e) =>
                  number == null
                      ? _key(e[kind.name] ?? '') == _key(value)
                      : e[kind.id] == int.parse(number[1]!),
            )
            .toList();
    if (matches.isEmpty)
      throw FormatException('没有找到${kind.label}「$value」，请先查询列表。');
    if (matches.length != 1)
      throw FormatException(
        '有同名或编号冲突，请用唯一的 #编号指定。\n${matches.map(kind.display).join("\n")}',
      );
    final id = matches.single[kind.id];
    final records = kind == _Entity.task ? data : _records(kind);
    if (id is! int ||
        id <= 0 ||
        records.where((e) => e[kind.id] == id).length != 1) {
      throw const FormatException('原记录编号缺失或冲突，请在应用中核对。');
    }
    return matches.single;
  }

  List<Obj> _targets(_Entity kind, String text) {
    // Do not reinterpret a comma inside one quoted title as bulk deletion.
    final parts = <String>[];
    const close = {'「': '」', '“': '”', '"': '"', '《': '》'};
    String? end;
    var start = 0;
    for (var i = 0; i < text.length; i++) {
      final c = text[i];
      if (end != null) {
        if (c == end) end = null;
      } else if (close.containsKey(c)) {
        end = close[c];
      } else if ('、，,'.contains(c)) {
        parts.add(text.substring(start, i));
        start = i + 1;
      }
    }
    if (end != null) throw const FormatException('请补全名称的引号。');
    parts.add(text.substring(start));
    if (parts.length > 20) throw const FormatException('一次最多处理 20 项。');
    final items = parts.map((s) => _locate(kind, s)).toList();
    if (items.map((item) => item[kind.id]).toSet().length != items.length) {
      throw const FormatException('同一对象出现了多次，请重新核对。');
    }
    return items;
  }

  LocalAction _lookup(_Entity kind, String query, {bool search = false}) {
    final key = _key(_unquote(query));
    final all = _records(kind);
    String content(Obj e) => switch (kind) {
      _Entity.note => _noteText(e),
      _Entity.project => e['description'] ?? '',
      _Entity.task => dueText(e),
    };
    if (key.isEmpty || search) {
      final rows = all.where(
        (e) =>
            key.isEmpty || _key('${e[kind.name]}\n${content(e)}').contains(key),
      );
      if (rows.isEmpty) return LocalAction('暂无匹配的${kind.label}。');
      return LocalAction(
        rows
            .map((e) {
              final hint =
                  kind == _Entity.note
                      ? _NotesPageState.folders[(e['f'] as int? ?? 0).clamp(
                        0,
                        2,
                      )]
                      : kind == _Entity.task
                      ? dueText(e)
                      : '${ymd(e["start"])} – ${ymd(e["end"])}';
              return '${kind.display(e)} · $hint';
            })
            .join('\n'),
      );
    }
    final item = _locate(kind, query);
    final links =
        kind == _Entity.project
            ? data
                .where((e) => e['p'] == item['idx'] && e['task'] == true)
                .map(_Entity.task.display)
            : const <String>[];
    return LocalAction(
      [
        kind.display(item),
        content(item),
        ...links,
      ].where((s) => s.isNotEmpty).join('\n'),
    );
  }

  LocalAction _deleteRecords(_Entity kind, String selectors) {
    final targets = _targets(kind, selectors);
    final description =
        '删除 ${targets.length} 条${kind.label}\n${targets.map(kind.display).join("\n")}';
    if (kind == _Entity.note) {
      final old = notes;
      final Obj book = notes['notes'];
      final docs = List<Obj>.from(book['docs']);
      final current = docs[(book['i'] as int? ?? 0).clamp(0, docs.length - 1)];
      docs.removeWhere(targets.contains);
      final index = math.max(0, docs.indexOf(current));
      return localWrite(
        preview: '$description\n删除正文及附件引用，不删除本机附件文件。',
        receipt: '已删除 ${targets.length} 条笔记。',
        operation: {
          'entity': 'note',
          'action': 'delete',
          'ids': [for (final note in targets) note['id']],
        },
        deleting: true,
        read: () => notes,
        apply: () {
          notes = {
            ...old,
            'notes': {...book, 'docs': docs, 'i': index, 'a': 0},
          };
          for (final note in targets) {
            if (note['localOnly'] == true) continue;
            final version = note['syncVersion'];
            queueDeleteSyncedNoteForSync(
              note['cloudId'] as String?,
              localId: note['id'] as int?,
              baseVersion: version is int ? version : null,
            );
          }
        },
        rollback: () {
          notes = old;
        },
      );
    }
    final ids = targets.map((p) => p['idx']).toSet();
    final linked = data.where((e) => ids.contains(e['p'])).toList();
    final high = nextProjectId - 1;
    return _projectChange(
      preview: [
        description,
        '保留以下 ${linked.length} 个事项，解除项目和分组关联。',
        for (final e in linked) '#${e["id"]}「${e["t"]}」',
      ].join('\n'),
      receipt: '已删除 ${targets.length} 个项目，保留 ${linked.length} 个关联事项。',
      operation: {'entity': 'project', 'action': 'delete', 'ids': ids.toList()},
      deleting: true,
      newProjects: projects.where((p) => !ids.contains(p['idx'])).toList(),
      high: high,
      changes: {for (final e in linked) e['id'] as int: 0},
    );
  }

  LocalAction _link(String selectors, String? project, {bool remove = false}) {
    final tasks = _targets(_Entity.task, selectors);
    final target = project == null ? null : _locate(_Entity.project, project);
    if (remove && target != null && tasks.any((e) => e['p'] != target['idx'])) {
      return const LocalAction('有任务不属于该项目，未解除任何关联。');
    }
    final int to = remove ? 0 : target!['idx'];
    final affected = tasks.where((e) => (e['p'] ?? 0) != to).toList();
    if (affected.isEmpty) return const LocalAction('关联未变化，无需写入。');
    String projectName(int id) =>
        id == 0 ? '无项目' : '#$id「${proj(id)?["name"] ?? "原项目"}」';
    return _projectChange(
      preview: [
        '变更 ${affected.length} 条任务的项目关联',
        for (final e in affected)
          '${_Entity.task.display(e)}\n${projectName(e["p"] ?? 0)} → ${projectName(to)}',
        if (!remove) '移入目标项目的首个分组。',
      ].join('\n'),
      receipt: '已更新 ${affected.length} 条关联，目标为${projectName(to)}。',
      operation: {
        'entity': 'task',
        'action': remove ? 'unlink' : 'link',
        'ids': [for (final e in affected) e['id']],
      },
      changes: {for (final e in affected) e['id'] as int: to},
    );
  }

  LocalAction _projectChange({
    required String preview,
    required String receipt,
    required Obj operation,
    required Map<int, int> changes,
    List<Obj>? newProjects,
    int? high,
    bool deleting = false,
  }) {
    final oldProjects = projects, oldData = data, oldSeq = seq, oldUndo = undo;
    if (data.where((e) => changes.containsKey(e['id'])).length !=
        changes.length) {
      throw const FormatException('原事项编号冲突，请先核对。');
    }
    final selectedBefore = selected, oldQueue = queue, oldGhost = ghost;
    return localWrite(
      preview: preview,
      receipt: receipt,
      operation: operation,
      deleting: deleting,
      read: () => [seq, projects, data],
      apply: () {
        projects = newProjects ?? projects;
        seq = high ?? seq;
        data = [
          for (final e in data)
            changes.containsKey(e['id'])
                ? {...e, 'p': changes[e['id']], 'group': 0}
                : e,
        ];
        // An older, calendar-only undo must not resurrect removed project links.
        undo = null;
        resetSelection();
      },
      rollback: () {
        projects = oldProjects;
        data = oldData;
        seq = oldSeq;
        undo = oldUndo;
        selected = selectedBefore;
        queue = oldQueue;
        ghost = oldGhost;
      },
    );
  }

  // Create and edit use the same record shape as the projects and notes pages.
  LocalAction _upsert(
    _Entity kind, {
    String? selector,
    String? title,
    String? text,
    bool append = false,
  }) {
    final item = selector == null ? null : _locate(kind, selector);
    final isNote = kind == _Entity.note;
    if (title != null) {
      final limit = isNote ? 120 : 24;
      if (title.isEmpty ||
          title.characters.length > limit ||
          title.contains('\n')) {
        return LocalAction('名称须为 1 到 $limit 个字符。');
      }
      if (_records(
        kind,
      ).any((e) => e != item && _key(e[kind.name] ?? '') == _key(title))) {
        return LocalAction('已经有同名${kind.label}，请先查询，未重复写入。');
      }
    }
    final oldSeq = seq;
    final oldNotes = notes;
    final oldProjects = projects;
    final book = Obj.from(notes['notes'] ?? {});
    final documents = List<Obj>.from(book['docs'] ?? const []);
    final nextProjects = List<Obj>.of(projects);
    final Obj next;
    if (item == null) {
      if (isNote) {
        next = newDocument(book, title: title!, body: text ?? '');
        documents.insert(0, next);
      } else {
        next = {
          'idx': nextProjectId,
          'name': title,
          'description': text ?? '',
          'start': today,
          'end': today + 6,
          'groups': <String>['待办'],
          'visible': true,
          'fold': false,
          'c': const ['violet', 'rose', 'jade', 'blueP'][projects.length % 4],
        };
        nextProjects.insert(0, next);
      }
    } else {
      next = {...item, if (title != null) kind.name: title};
      if (isNote) {
        if (text != null) {
          final rows = List<Obj>.from(item['rows']);
          if (append) {
            final lines = _paragraphs(text);
            if (rows.length >= lines.length &&
                jsonEncode(rows.sublist(rows.length - lines.length)) ==
                    jsonEncode(lines)) {
              return const LocalAction('末尾已有相同内容，未重复追加。');
            }
          }
          if (!append &&
              rows.any((r) => r['tag'] != null || (r['k'] ?? '') != '')) {
            return const LocalAction('笔记含附件、格式或待办。请用「追加笔记」保留原行，或到笔记页逐行编辑。');
          }
          next['rows'] =
              append ? [...rows, ..._paragraphs(text)] : _paragraphs(text);
        }
        documents[documents.indexOf(item)] = next;
      } else {
        if (text != null) next['description'] = text;
        nextProjects[nextProjects.indexOf(item)] = next;
      }
      if (jsonEncode(item) == jsonEncode(next))
        return const LocalAction('内容未变化，无需写入。');
    }
    final verb =
        item == null
            ? '新建'
            : append
            ? '追加'
            : '修改';
    String summary(Obj e) => [
      kind.display(e),
      if (!isNote) '${ymd(e["start"])} – ${ymd(e["end"])}',
      if (text != null)
        isNote ? _noteText(e) : '描述 · ${e["description"] ?? ""}',
    ].join('\n');
    return localWrite(
      preview:
          '$verb${kind.label}\n${item == null ? "" : "${summary(item)}\n→\n"}${summary(next)}',
      receipt: '已$verb${kind.display(next)}。',
      operation: {
        'entity': isNote ? 'note' : 'project',
        'action':
            item == null
                ? 'create'
                : append
                ? 'append'
                : 'edit',
        'ids': [next[kind.id]],
      },
      read: () => isNote ? notes : [seq, projects, data],
      apply: () {
        if (isNote) {
          notes = {
            ...notes,
            'notes': {
              ...book,
              'docs': documents,
              'i': documents.indexOf(next),
              'a': 0,
            },
          };
        } else {
          projects = nextProjects;
          if (item == null) seq = next['idx'];
        }
      },
      rollback: () {
        if (isNote) {
          notes = oldNotes;
        } else {
          projects = oldProjects;
          seq = oldSeq;
        }
      },
    );
  }
}
