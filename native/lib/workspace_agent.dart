part of 'main.dart';

// Treat the tool result as an untrusted, typed suggestion. Never concatenate
// model strings into an offline command or interpret them as several targets.
const _workspaceLabels = {
  'note': '笔记',
  'project': '项目',
  'task': '任务',
  'countdown': '倒数日',
};
const _workspaceFields = {
  'entity',
  'action',
  'target',
  'title',
  'detail',
  'date',
  'project',
};
const _incomplete = '无法从本轮指令唯一核对操作和字段。请一次指定一项，名称可用「」或 #编号。';
final _workspaceNumber = RegExp(r'^[#＃]([1-9]\d*)$');
final _workspacePrevious = RegExp(
  r'(?:刚才|方才|上一个|上一条|上一份|这条|这个|这篇|这份|这项|刚建的|刚创建的)',
);

// Keep offsets into the original instruction, but do not parse labels or
// verbs inside quoted user values. A field's contents cannot select a row.
final _quotedValue = RegExp(r'「[^」]*」|“[^”]*”|"[^"]*"|《[^》]*》');
final _objectLabel = RegExp('笔记|项目|任务|倒数日|倒计时');
final _objectEnd = RegExp(
  r'正文|内容|描述|说明|标题|名称|名字|日期|改名|更名|重命名|追加|补充|加一|添一|附上|补一|'
  r'修改|更新|替换|调整|推迟|提前|改为|改到|改成|设为|[，,。:：！!？?\n]',
);
final _contentStart = RegExp(
  r'(?:正文|内容|描述|说明|标题|名称|名字|更名|改名|重命名)\s*(?:改为|改成|替换为|设置为|设为|是|为|成|[:：])|'
  r'(?:追加|补充|写下|写上|附上)(?:一行|一句)?[:：]|[:：]',
);

class _WorkspaceIntent {
  _WorkspaceIntent(this.input, this.args, this.previous);
  final String input;
  final Obj args;
  final Object? previous;
  String get entity => args['entity'];
  String get action => args['action'];
  String get target => args['target'];
  String get title => args['title'];
  String get detail => args['detail'];
  String get project => args['project'];
  String get day => args['date'];
  bool get reading => const {'list', 'read', 'search'}.contains(action);
  String get label => _workspaceLabels[entity]!;

  void require(bool ok) {
    if (!ok) throw const FormatException(_incomplete);
  }

  late final String _masked = input.replaceAllMapped(
    _quotedValue,
    (m) => '·' * m[0]!.length,
  );
  late final String _subject = _subjectText();

  String _subjectText() {
    final first = _objectLabel.firstMatch(_masked);
    final field = _contentStart.firstMatch(_masked);
    if (first == null) {
      final ref = _workspacePrevious.firstMatch(_masked);
      require(ref != null);
      final end = _objectEnd.allMatches(_masked, ref!.end).firstOrNull;
      return input.substring(0, end?.start).trim();
    }
    require(field == null || field.start >= first.start);
    final end = _objectEnd.allMatches(_masked, first.end).firstOrNull;
    return input.substring(0, end?.start).trim();
  }

  void _requireRole() {
    final masked = _subject.replaceAll(_quotedValue, '');
    final roles =
        _objectLabel
            .allMatches(masked)
            .map((m) => m[0] == '倒计时' ? '倒数日' : m[0])
            .toList();
    if (roles.isEmpty) {
      require(_recent());
      return;
    }
    if (entity == 'task' && (action == 'link' || action == 'unlink')) {
      require(
        roles.where((v) => v == '任务').length == 1 &&
            roles.where((v) => v == '项目').length == (project.isEmpty ? 0 : 1) &&
            roles.length == (project.isEmpty ? 1 : 2),
      );
      return;
    }
    require(roles.length == 1 && roles.single == label);
  }

  bool _recent() {
    final last = previous;
    return action != 'delete' &&
        RegExp(
          r'^(?:请|帮我|麻烦|给|替我|将|把|为|修改|编辑|打开|查看|追加|\s)*'
          '${_workspacePrevious.pattern}'
          r'(?:那|的|一|个|篇|项|份|条|这|\s)*(?:笔记|项目|任务|倒数日|倒计时)?的?\s*$',
        ).hasMatch(_subject) &&
        last is Obj &&
        last['entity'] == entity &&
        const {
          'create',
          'edit',
          'append',
          'link',
          'unlink',
        }.contains(last['action']) &&
        last['ids'] is List &&
        last['ids'].length == 1 &&
        last['ids'].first is int &&
        last['ids'].first > 0 &&
        target == '#${last["ids"].first}';
  }

  // Match a complete selector. In particular #1 is neither #11 nor a number
  // that happens to occur in a date, note body, or second role of a link.
  String _literal(String value) {
    final q = RegExp.escape(value);
    if (_workspaceNumber.hasMatch(value)) return '$q(?![0-9])';
    require(!value.startsWith('#') && !value.startsWith('＃'));
    return '(?:「$q」|“$q”|"$q"|《$q》|$q)';
  }

  bool _named(String type, String value) {
    if (value.isEmpty) return false;
    final tokens =
        type == 'countdown' ? '(?:倒数日|倒计时)' : _workspaceLabels[type]!;
    final exact = _literal(value);
    final role = RegExp(
      tokens,
    ).firstMatch(_masked.substring(0, _subject.length));
    if (role == null) return false;
    final after = _subject.substring(role.end);
    final prefix = RegExp(
      r'^\s*(?:名为|叫做|叫|编号为|编号)?\s*'
      '$exact'
      r'(?=$|[\s，,。:：！!？?]|的|改|调|移入|移出|移到|归入|放入|放到|加入|关联|解除|从|分配|删|移除)',
    );
    final name = prefix.firstMatch(after);
    if (name != null) {
      final rest = after.substring(name.end).trim();
      if (entity == 'task' && (action == 'link' || action == 'unlink')) {
        return rest.isEmpty ||
            RegExp(
              r'^(?:的)?(?:移入|移出|移到|归入|放入|放到|加入|关联|解除|从|分配)',
            ).hasMatch(rest);
      }
      return rest.isEmpty ||
          rest == '的' ||
          (action == 'delete' && const {'删除', '移除', '删掉'}.contains(rest));
    }
    return after.trim().isEmpty &&
        RegExp(
          r'(?:^|[，,\s]|将|把|查|查看|打开|修改|对|给|为)'
          '$exact'
          r'\s*的?(?:这条|这个|这份|这项)?$',
        ).hasMatch(_subject.substring(0, role.start));
  }

  void validate() {
    require(
      args.length == _workspaceFields.length &&
          args.keys.every(_workspaceFields.contains) &&
          args.values.every(
            (v) => v is String && v.length <= 4000 && v == v.trim(),
          ),
    );
    require(_workspaceLabels.containsKey(entity));
    if (action == 'clarify')
      throw const FormatException('请补充要操作的类别、一个明确目标和需要更改的字段。');
    final allowed = switch (action) {
      'list' => <String>{},
      'read' || 'search' || 'delete' => {'target'},
      'create' => {'title', if (entity == 'countdown') 'date' else 'detail'},
      'edit' => {
        'target',
        'title',
        if (entity == 'countdown') 'date' else 'detail',
      },
      'append' => {'target', 'detail'},
      'link' || 'unlink' => {'target', 'project'},
      _ => throw const FormatException(_incomplete),
    };
    for (final key in _workspaceFields.difference({
      'action',
      'entity',
      ...allowed,
    })) {
      require(args[key] == '');
    }
    _requireRole();
    if (action == 'list') return;
    if (action == 'search') {
      require(target.isNotEmpty && input.contains(target));
      return;
    }
    if (action != 'create') {
      require(target.isNotEmpty && (_named(entity, target) || _recent()));
    }
    if (action == 'read') return;
    require((entity == 'task') == (action == 'link' || action == 'unlink'));
    final field = _contentStart.firstMatch(_masked);
    final command = _masked.substring(0, field?.end);
    // Quoted text can be a field, never the authorization itself.
    require(
      RegExp(
        '创|建|增|加|记录|记一|开一|做一|设|补|添|附|改|更|替换|调整|推迟|提前|重命名|移|归入|分配|放|关联|解除|删',
      ).hasMatch(command),
    );
    require(
      !RegExp(
        '不再|不要|不准|别|勿|上周|昨天我|之前|刚才我|曾|早已|刚刚已|已经|要求我|他说|她说|同学说|老师说|例如|示例|演示一下|假设|是不是|能不能|如何|怎么|可不可以',
      ).hasMatch(command),
    );
    require(
      !RegExp(
        r'不要|不用|不许|不能|先别|别再|不想|不需要|暂不|不必|请勿|取消|撤回|待定|暂定|如果|假如|假设|是否|能否|可以吗|[?？；;\n]|吗[。！!]?$|之前|曾经|原话|转发|引用|说过|示例|例如|然后|并且|同时|全部|所有',
      ).hasMatch(input),
    );
    if (action == 'delete') {
      final type = entity == 'countdown' ? '(?:倒数日|倒计时)' : label;
      final object =
          '$type'
              r'\s*' +
          _literal(target);
      const verb = '(?:删除|删掉|移除)';
      require(
        !RegExp(r'[，,、]').hasMatch(target) ||
            [
              '「$target」',
              '“$target”',
              '"$target"',
              '《$target》',
            ].any(input.contains),
      );
      require(
        RegExp(
          r'^(?:请|麻烦|帮我|给我|替我|\s)*'
          '(?:$verb'
          r'\s*'
          '$object|(?:把|将)'
          r'\s*'
          '$object'
          r'\s*'
          '$verb)'
          r'[。！!]?$',
        ).hasMatch(input),
      );
      return;
    }
    require(!RegExp(r'删除|移除|删掉|清空').hasMatch(input));
    if (entity == 'task') {
      require(
        action == 'link'
            ? RegExp('关联|加入|移入|归入|放到|分配|放入|移到').hasMatch(command) &&
                !RegExp('解除|移出|取消').hasMatch(command)
            : RegExp('解除|移出').hasMatch(command),
      );
      if (project.isNotEmpty) {
        require(_named('project', project));
      } else {
        require(
          action == 'unlink' && !RegExp(r'项目\s*[^，,。！!\s]').hasMatch(input),
        );
      }
      return;
    }
    if (action == 'create') {
      require(
        title.isNotEmpty &&
            _named(entity, title) &&
            RegExp('新建|新增|建一|创建|设一|设置|添加|记一|开一|做一|建个').hasMatch(command),
      );
      require(entity != 'countdown' || day.isNotEmpty);
    } else if (action == 'append') {
      require(
        entity == 'note' &&
            detail.isNotEmpty &&
            RegExp('追加|补充|加一|添一|附上|补一').hasMatch(command),
      );
    } else {
      require(
        action == 'edit' &&
            (title.isNotEmpty || detail.isNotEmpty || day.isNotEmpty),
      );
      require(RegExp('改|更名|重命名|修改|更新|设为|替换|调整|推迟|提前').hasMatch(command));
      require(!RegExp('追加|补充|加一|添一|附上|补一').hasMatch(command));
      if (title.isNotEmpty)
        require(RegExp('标题|名称|名字|改名|更名|重命名').hasMatch(input));
      if (detail.isNotEmpty)
        require(RegExp(entity == 'note' ? '正文|内容' : '描述|说明').hasMatch(input));
    }
    if (title.isNotEmpty) {
      final name = RegExp.escape(title);
      require(
        RegExp('(?:「$name」|“$name”|"$name"|《$name》)').hasMatch(input) ||
            RegExp(
              r'(?:笔记|项目|倒数日|倒计时|名称|名字|标题|叫|为|成|[\s:：])\s*'
              '$name'
              r'(?=$|[\s，,。!！:：]|的倒数日|倒数日|笔记|项目)',
            ).hasMatch(input),
      );
      if (action == 'edit' && !_recent())
        require(input.lastIndexOf(title) > input.indexOf(target));
    }
    if (entity == 'note' || entity == 'project') {
      final field = entity == 'note' ? r'(?:正文|内容)' : r'(?:描述|说明)';
      if (RegExp(
        '$field'
        r'\s*(?:是|为|改为|改成|替换为|[:：])',
      ).hasMatch(command)) {
        require(detail.isNotEmpty);
      }
    }
    if (detail.isNotEmpty) {
      require(input.contains(detail));
      final text = RegExp.escape(detail);
      require(
        RegExp(
          r'(?:正文|内容|说明|描述|为|成|是|写下|写上|追加|补充|一行|[:：])\s*[“「《"]?'
          '$text'
          r'[”」》"]?[。！!]?$',
        ).hasMatch(input),
      );
      if (title.isNotEmpty)
        require(input.lastIndexOf(detail) > input.indexOf(title));
    }
    if (entity == 'countdown') {
      require(!RegExp(r'任务|截止|时间段|\d[:：]\d|\d点').hasMatch(input));
      require(day.isNotEmpty || !_countdownDate.hasMatch(input));
    }
  }
}

// Note excerpts never go in the initial registry snapshot. Refuse known
// credential patterns, and make the actual selected text visible before send.
final _agentNoteSecret = RegExp(
  r'密码|口令|私钥|验证码|配对码|密钥|api[_ -]?key|bearer\s|sk-[a-z0-9_-]{12,}|'
  r'password|token\s*[:=]|secret\s*[:=]|-----BEGIN[^\n]*PRIVATE KEY-----|'
  r'gh[pousr]_[a-z0-9_]{12,}|github_pat_[a-z0-9_]{12,}|AKIA[A-Z0-9]{16}|AIza[a-z0-9_-]{20,}',
  caseSensitive: false,
);
final _explicitAgentNote = RegExp(r'笔记\s*(?:「[^」]+」|“[^”]+”|"[^"]+"|《[^》]+》|#[1-9]\d*)');

// Local picker selection is not itself permission to send text. The existing
// two-stage harness still validates the exact ID and gets a separate consent.
// The suffix is an ordinary explicit selector on the internal wire only; it is
// not an authorization token and never appears in the composer.
String _noteChoiceWireText(String question, int id) =>
    '$question\n〔参考资料：笔记 #$id〕';

class _AgentNoteChoice {
  const _AgentNoteChoice(this.id, this.title, this.folder, this.revision,
      this.thread, this.duplicate, this.hint, this.enabled, this.record);
  final int id, folder, duplicate;
  final String title, thread, hint;
  final String? revision;
  final Obj record;
  _AgentNoteChoice capture() => _AgentNoteChoice(id,title,folder,jsonEncode(record),thread,duplicate,hint,enabled,record);
  final bool enabled;
}

extension _AgentNotePicker on _AssistantState {
  List<_AgentNoteChoice> _localNoteChoices() {
    final rows = app.notes['notes']?['docs'];
    if (rows is! List) return [];
    final docs = rows.whereType<Obj>().toList();
    final counts = <String,int>{}, ids = <int,int>{};
    for (final row in docs) {
      if (row['title'] is String) counts.update(row['title'], (v) => v+1, ifAbsent: () => 1);
      if (row['id'] is int) ids.update(row['id'], (v) => v+1, ifAbsent: () => 1);
    }
    final seen = <String,int>{};
    return [for (final row in docs) if (row['id'] is int && row['id'] > 0 &&
      row['title'] is String && (row['title'] as String).trim().isNotEmpty)
      _AgentNoteChoice(row['id'],row['title'],(row['f'] is int ? row['f'] as int : 0).clamp(0,2),
        null,thread,
        counts[row['title']] == 1 ? 0 : seen.update(row['title'], (v)=>v+1,ifAbsent:()=>1),
        counts[row['title']] == 1 ? '' : _localNoteHint(row),
        ids[row['id']] == 1 && (row['title'] as String).length <= 240 && !_agentNoteSecret.hasMatch(row['title']),row)];
  }

  String _localNoteHint(Obj row) {
    // Only a local visual aid for same-title documents; never sent via IPC.
    final rows = row['rows'];
    if (rows is! List) return '';
    for (final raw in rows.whereType<Obj>()) {
      final text = raw['t'];
      if (text is String && text.trim().isNotEmpty && raw['src'] == null &&
          raw['tag'] == null && !_agentNoteSecret.hasMatch(text)) {
        return String.fromCharCodes(text.runes.take(55));
      }
    }
    return '';
  }

  bool _validAgentNoteChoice(_AgentNoteChoice choice) {
    if (!_current || !widget.active || !choice.enabled || choice.thread != thread ||
        !noteReadAvailable || app.widget.store == null) return false;
    final rows = app.notes['notes']?['docs'];
    if (rows is! List) return false;
    final matches = rows.whereType<Obj>().where((e) => e['id'] == choice.id).toList();
    return matches.length == 1 && matches.single['title'] == choice.title &&
        (choice.revision == null ? identical(choice.record,matches.single) : jsonEncode(matches.single) == choice.revision);
  }

  Future<void> _chooseAgentNote() async {
    if (!_current || !widget.active || busy || _metadataApprovalPending || _notePickerPending ||
        !noteReadAvailable || app.widget.store == null) return;
    final choices = _localNoteChoices();
    final initialThread = thread, generation = _agentGeneration;
    var query = '';
    FocusScope.of(context).unfocus();
    _notePickerPending = true;
    _notePickerInvalidated = false;
    _AgentNoteChoice? selected;
    try {
      selected = await _workspaceDialog<_AgentNoteChoice>(context:context,builder:(ctx) =>
        StatefulBuilder(builder:(ctx, update) {
          final filtered = choices.where((choice) => choice.title.toLowerCase().contains(query)).toList();
          return AlertDialog(
            title: const Text('选择参考笔记'),
            scrollable: true,
            content: SizedBox(width: 420, child: Column(mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start, children: [
              const Text('选一篇笔记，然后像平常一样提问。现在不会发送笔记或问题。'),
              const SizedBox(height: 10),
              TextField(key: const ValueKey('agent-note-search'),
                decoration: const InputDecoration(prefixIcon: Icon(Icons.search), hintText: '搜索笔记标题'),
                onChanged: (value) => update(() => query = value.trim().toLowerCase())),
              const SizedBox(height: 8),
              if (filtered.isEmpty) Padding(padding: const EdgeInsets.symmetric(vertical: 18),
                child: Text(choices.isEmpty ? '还没有可以选择的笔记。' : '没有匹配的笔记。'))
              else SizedBox(height: (MediaQuery.sizeOf(ctx).height * .35).clamp(100.0,260.0),
                child: ListView.builder(itemCount:filtered.length,itemBuilder:(_,index) {
                  final choice = filtered[index];
                  final folder = const ['工作','生活','随手记'][choice.folder];
                  return ListTile(key: ValueKey('agent-note-choice-${choice.id}-$index'),
                    leading: const Icon(Icons.description_outlined), enabled: choice.enabled,
                    title: Text(choice.title, maxLines: 3, overflow: TextOverflow.ellipsis),
                    subtitle: Text('$folder${choice.duplicate == 0 ? '' : ' · 同名第${choice.duplicate}篇'}'
                      '${choice.enabled ? '' : ' · 标题过长、敏感或编号冲突，暂不能选用'}'
                      '${choice.hint.isEmpty ? '' : '\n${choice.hint}'}', maxLines:2, overflow:TextOverflow.ellipsis),
                    onTap: choice.enabled && _validAgentNoteChoice(choice)
                      ? () { if (_validAgentNoteChoice(choice) && ctx.mounted && ModalRoute.of(ctx)?.isCurrent==true)
                          Navigator.pop(ctx,choice.capture()); } : null);
                })),
              ])),
            actions:[TextButton(onPressed:()=>Navigator.pop(ctx),child:const Text('取消'))],
          );
        }));
    } finally { _notePickerPending = false; }
    if (selected == null || !_current || !widget.active || busy || _notePickerInvalidated ||
        thread != initialThread || generation != _agentGeneration || !_validAgentNoteChoice(selected)) return;
    setState(() { _noteChoice = selected; error = ''; });
    focus.requestFocus();
  }
}

bool _agentNoteNamed(String text, String target) {
  final refs = _explicitAgentNote.allMatches(text).toList();
  if (refs.length != 1 || _agentNoteSecret.hasMatch(text) ||
      RegExp(r'不要|不能|不许|先别|假设|例如|示例|转述|引用|所有笔记|全部笔记|多篇笔记|两篇笔记').hasMatch(text) ||
      RegExp(r'(?:和|及|与|、)\s*(?:「|“|"|《|#)').hasMatch(text.substring(refs.single.end))) return false;
  final raw=refs.single[0]!.replaceFirst(RegExp(r'^笔记\s*'),'');
  return _unquote(raw)==target;
}

Obj? _agentNoteRecord(Obj notebook, Obj proposal) {
  final rows=notebook['notes']?['docs'];
  if (rows is! List || proposal['id'] is! int || proposal['title'] is! String || proposal['target'] is! String) return null;
  final id=proposal['id'];
  final target=proposal['target'] as String;
  final title=proposal['title'];
  final candidates=rows.whereType<Obj>().where((e) =>
      target.startsWith('#') ? '#${e['id']}'==target : e['title']==target).toList();
  if (candidates.length!=1 || candidates.single['id']!=id || candidates.single['title']!=title ||
      rows.whereType<Obj>().where((e)=>e['id']==id).length!=1) return null;
  return candidates.single;
}

({String text, bool truncated}) _agentNoteExcerpt(Obj note) {
  const limit=4096;
  final rows=note['rows'];
  if (rows is! List) throw const FormatException('笔记内容无效。');
  final output=StringBuffer();
  var bytes=0, omitted=false;
  for (final raw in rows) {
    if (raw is! Obj || raw['t'] is! String ||
        raw.keys.any((k)=>!const {'t','k','ok'}.contains(k)) ||
        !const {null,'','c','u','h'}.contains(raw['k'])) {
      omitted=true;
      continue;
    }
    final line=raw['t'] as String;
    // Scan each selected paragraph before cutting the string, including
    // credential markers that might cross the byte cutoff.
    if (_agentNoteSecret.hasMatch(line)) {
      throw const FormatException('选取片段可能含凭据，未发送。请另选不含敏感信息的笔记。');
    }
    final value=(output.isEmpty ? '' : '\n') +
      (raw['k']=='c' ? (raw['ok']==true ? '[已完成] ' : '[待办] ') : '') + line;
    for (final rune in value.runes) {
      final character=String.fromCharCode(rune);
      final size=utf8.encode(character).length;
      if (bytes+size>limit) {
        omitted=true;
        final text=output.toString();
        if (text.trim().isEmpty || _agentNoteSecret.hasMatch(text)) throw const FormatException('没有安全可发送的正文片段。');
        return (text:text,truncated:true);
      }
      output.write(character); bytes+=size;
    }
  }
  final text=output.toString();
  if (text.trim().isEmpty || _agentNoteSecret.hasMatch(text)) throw const FormatException('没有安全可发送的正文片段。');
  return (text:text,truncated:omitted);
}

extension WorkspaceAgent on PaceState {
  /// Minimal local IPC metadata only. No note text, project description,
  /// attachment, identity, or provider settings crosses this boundary.
  Obj _agentMetadata() {
    List<Obj> metadata(
      List<Obj> rows,
      String key,
      String title, {
      bool dates = false,
    }) => [
      for (final row in rows)
        if (row[key] is int &&
            row[key] > 0 &&
            row[title] is String &&
            (row[title] as String).trim().isNotEmpty &&
            (row[title] as String).length <= 240 &&
            (!dates || row['day'] is int))
          {
            'id': row[key],
            'title': row[title],
            if (dates) 'date': ymd(row['day']),
          },
    ];
    return {
      'note': metadata(
        List<Obj>.from(notes['notes']?['docs'] ?? const []),
        'id',
        'title',
      ),
      'project': metadata(projects, 'idx', 'name'),
      'countdown': metadata(countdowns, 'id', 'title', dates: true),
    };
  }

  LocalAction workspaceProposal(String text, Obj response) {
    try {
      final p = response['proposal'];
      if (p is! Obj) throw const FormatException(_incomplete);
      final cmd = _WorkspaceIntent(text.trim(), p, response['previous'])
        ..validate();
      if (cmd.entity == 'countdown') return _countdownProposal(cmd);
      final kind = switch (cmd.entity) {
        'note' => _Entity.note,
        'project' => _Entity.project,
        _ => _Entity.task,
      };
      if (cmd.reading)
        return _lookup(kind, cmd.target, search: cmd.action == 'search');
      String number(_Entity type, String name) =>
          '#${_locate(type, name)[type.id]}';
      if (cmd.action == 'delete')
        return _deleteRecords(kind, number(kind, cmd.target));
      if (kind == _Entity.task) {
        return _link(
          number(kind, cmd.target),
          cmd.project.isEmpty ? null : number(_Entity.project, cmd.project),
          remove: cmd.action == 'unlink',
        );
      }
      return _upsert(
        kind,
        selector: cmd.target.isEmpty ? null : cmd.target,
        title: cmd.title.isEmpty ? null : cmd.title,
        text: cmd.detail.isEmpty ? null : cmd.detail,
        append: cmd.action == 'append',
      );
    } on FormatException catch (e) {
      return LocalAction(e.message);
    }
  }

  LocalAction _countdownProposal(_WorkspaceIntent cmd) {
    String summary(Obj row) => '#${row["id"]} · ${_countdownSummary(row)}';
    if (cmd.action == 'list' || cmd.action == 'search') {
      final rows = _orderedCountdowns.where(
        (e) => _key(e['title']).contains(_key(cmd.target)),
      );
      return LocalAction(
        rows.isEmpty ? '没有匹配的倒数日。' : rows.map(summary).join('\n'),
      );
    }
    Obj? found;
    if (cmd.action != 'create') {
      final id = _workspaceNumber.firstMatch(cmd.target);
      final rows = countdowns.where(
        (e) =>
            id == null
                ? _key(e['title']) == _key(cmd.target)
                : e['id'] == int.tryParse(id[1]!),
      );
      if (rows.length != 1)
        return const LocalAction('未找到唯一的倒数日，请查询列表后用 #编号指定。');
      found = rows.single;
      if (cmd.action == 'read') return LocalAction(summary(found));
    }
    int? target;
    if (cmd.day.isNotEmpty) {
      final dates = _countdownDate.allMatches(cmd.input).toList();
      if (dates.length != 1 ||
          ymd(target = _targetDay(dates.single)) != cmd.day) {
        return const LocalAction('模型日期与指令不符，请明确指定一个完整日期。');
      }
    }
    return _saveCountdown(
      newName: cmd.title.isEmpty ? found!['title'] : cmd.title,
      found: found,
      target: target,
      removing: cmd.action == 'delete',
    );
  }
}
