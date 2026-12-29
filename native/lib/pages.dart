part of 'main.dart';

extension Pages on PaceState {
  Widget noteView() => _NotesPage(
    key: ValueKey('notes-$assistantScope-$_identityEpoch'),
    owner: this,
  );
  // Keys detach a gesture on rebuild. The callback also guards a release
  // that arrives before the new frame, when the old element is still mounted.
  VoidCallback _pageAction(
    VoidCallback action, {
    Obj? record,
    Obj? project,
    Obj? countdown,
  }) {
    final scope = activeScope;
    return () {
      if (!mounted || !sameScope(scope)) return;
      if (record != null && !data.contains(record)) return;
      if (project != null && !projects.contains(project)) return;
      if (countdown != null && !countdowns.contains(countdown)) return;
      action();
    };
  }

  Key _rowKey(Obj item) => ValueKey((_identityEpoch, ObjectKey(item)));

  Widget _pageIcon(
    IconData icon,
    String label,
    VoidCallback action, {
    Color? color,
  }) => IconButton(
    tooltip: label,
    padding: EdgeInsets.zero,
    constraints: const BoxConstraints(minWidth: 36, minHeight: 40),
    icon: Icon(icon, size: 20, color: color ?? _workspaceColors.text),
    onPressed: action,
  );

  Widget _pageHeader(String title, List<Widget> actions) => SizedBox(
    height: 50,
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 15),
      child: Row(
        children: [
          Expanded(
            child: Text(
              title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: _WorkspaceType.page.copyWith(fontSize: 22),
            ),
          ),
          ...actions,
        ],
      ),
    ),
  );

  Widget _pageFab(VoidCallback action) => Positioned(
    right: 15,
    bottom: 15,
    child: Material(
      color: accent,
      shape: const CircleBorder(),
      elevation: 3,
      child: InkWell(
        customBorder: const CircleBorder(),
        onTap: action,
        child: const SizedBox(
          width: 48,
          height: 48,
          child: Icon(Icons.add, color: Colors.white, size: 28),
        ),
      ),
    ),
  );

  Widget _taskRow(Obj e, {VoidCallback? refreshModal}) => ConstrainedBox(
    key: _rowKey(e),
    constraints: const BoxConstraints(minHeight: 52),
    child: Row(
      children: [
        _pageIcon(
          e['done'] == true
              ? Icons.check_circle_outline
              : Icons.radio_button_unchecked,
          e['done'] == true ? '取消完成' : '完成任务',
          _pageAction(() {
            toggle(e);
            refreshModal?.call();
          }, record: e),
          color: e['done'] == true ? accent : _workspaceColors.secondary,
        ),
        Expanded(
          child: InkWell(
            onTap: _pageAction(() => detail(e), record: e),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Text(
                  '${e['t']}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 14,
                    color:
                        e['done'] == true
                            ? _workspaceColors.secondary
                            : _workspaceColors.text,
                    decoration:
                        e['done'] == true ? TextDecoration.lineThrough : null,
                  ),
                ),
                Text(
                  '${e['d'] == null ? '待安排' : '${md(e['d'] as int)} ${span(e)}'}${(e['due'] as int? ?? 0) != 0 ? ' · ${dueText(e)} 截止' : ''}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    color: _workspaceColors.secondary,
                  ),
                ),
                _deadlineText(e),
              ],
            ),
          ),
        ),
        if (e['d'] == null && e['done'] != true)
          TextButton(
            onPressed: _pageAction(() {
              final slot = fresh();
              edit({...e, 'd': day, 's': slot['s'], 'e': slot['e']});
            }, record: e),
            style: TextButton.styleFrom(
              minimumSize: const Size(60, 32),
              backgroundColor: accent.withValues(alpha: .1),
            ),
            child: const Text(
              '排日程',
              style: TextStyle(fontSize: 12, color: accent),
            ),
          )
        else
          _pageIcon(
            Icons.chevron_right,
            '查看详情',
            _pageAction(() => detail(e), record: e),
            color: _workspaceColors.secondary,
          ),
      ],
    ),
  );

  void _showProjectAdd() {
    final scope = activeScope;
    showPanel<void>(
      context: context,
      backgroundColor: _workspaceColors.surface,
      showDragHandle: true,
      builder:
          (ctx) => SafeArea(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                ListTile(
                  title: const Text('新建项目'),
                  onTap: () {
                    if (!mounted || !sameScope(scope)) return;
                    Navigator.pop(ctx);
                    addProject();
                  },
                ),
                ListTile(
                  title: const Text('新建任务'),
                  onTap: () {
                    if (!mounted || !sameScope(scope)) return;
                    Navigator.pop(ctx);
                    edit(fresh(task: true, schedule: false));
                  },
                ),
              ],
            ),
          ),
    );
  }

  void addProject([int index = 0]) {
    final scope = activeScope;
    final project = proj(index);
    bool current() =>
        mounted &&
        sameScope(scope) &&
        (index == 0 || (project != null && identical(proj(index), project)));
    final name = TextEditingController();
    DateTime first = DateTime(yr(day), mo(day) + 1, dt(day));
    DateTime last = first.add(const Duration(days: 6));
    bool visible = true;
    showPanel<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      backgroundColor: _workspaceColors.surface,
      builder:
          (ctx) => StatefulBuilder(
            builder:
                (ctx, update) => Padding(
                  padding: EdgeInsets.fromLTRB(
                    20,
                    0,
                    20,
                    20 +
                        math.max(
                          MediaQuery.viewInsetsOf(ctx).bottom,
                          MediaQuery.viewPaddingOf(ctx).bottom,
                        ),
                  ),
                  child: ListView(
                    shrinkWrap: true,
                    padding: EdgeInsets.zero,
                    children: [
                      Text(
                        project == null ? '新建项目' : '新建子项目',
                        style: const TextStyle(
                          fontSize: 19,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      TextField(
                        controller: name,
                        autofocus: true,
                        maxLength: 24,
                        decoration: const InputDecoration(labelText: '项目名称'),
                      ),
                      if (project == null) ...[
                        ListTile(
                          contentPadding: EdgeInsets.zero,
                          title: const Text('开始'),
                          trailing: Text(
                            '${first.year}-${first.month}-${first.day}',
                          ),
                          onTap: () async {
                            final value = await showDatePicker(
                              context: ctx,
                              initialDate: first,
                              firstDate: DateTime(2000),
                              lastDate: DateTime(2100),
                            );
                            if (value != null && ctx.mounted && current())
                              update(() => first = value);
                          },
                        ),
                        ListTile(
                          contentPadding: EdgeInsets.zero,
                          title: const Text('结束'),
                          trailing: Text(
                            '${last.year}-${last.month}-${last.day}',
                          ),
                          onTap: () async {
                            final value = await showDatePicker(
                              context: ctx,
                              initialDate: last,
                              firstDate: DateTime(2000),
                              lastDate: DateTime(2100),
                            );
                            if (value != null && ctx.mounted && current())
                              update(() => last = value);
                          },
                        ),
                        SwitchListTile(
                          contentPadding: EdgeInsets.zero,
                          title: const Text('在日历显示项目线'),
                          value: visible,
                          activeThumbColor: accent,
                          onChanged: (value) => update(() => visible = value),
                        ),
                      ],
                      SizedBox(
                        width: double.infinity,
                        child: FilledButton(
                          onPressed: () {
                            if (!current()) return;
                            final text = name.text.trim();
                            if (text.isEmpty) return;
                            if (project != null) {
                              if (project['cloudGroupIds']
                                  case final List ids) {
                                final next = {
                                  ...project,
                                  'groups': [
                                    ...project['groups'] as List,
                                    text,
                                  ],
                                  'cloudGroupIds': [...ids, newSyncUuidV4()],
                                };
                                try {
                                  packScheduleProject(next);
                                } on FormatException {
                                  toast('分组标识或内容超出限制，请核对后重试');
                                  return;
                                }
                                project.addAll(next);
                              } else {
                                (project['groups'] as List).add(text);
                              }
                            } else {
                              if (first.isAfter(last)) {
                                toast('请检查起止日期');
                                return;
                              }
                              final nextId = nextProjectId;
                              seq = nextId;
                              projects.insert(0, {
                                'name': text,
                                'idx': nextId,
                                'start': num(
                                  first.year,
                                  first.month - 1,
                                  first.day,
                                ),
                                'end': num(last.year, last.month - 1, last.day),
                                'c':
                                    [
                                      'violet',
                                      'rose',
                                      'jade',
                                      'blueP',
                                    ][projects.length % 4],
                                'groups': ['待办'],
                                'visible': visible,
                                'fold': false,
                              });
                            }
                            Navigator.pop(ctx);
                            changed();
                          },
                          child: const Text('创建'),
                        ),
                      ),
                    ],
                  ),
                ),
          ),
    );
  }

  Widget projectView() {
    final start = week(day);
    final current =
        projects
            .where(
              (p) =>
                  (p['end'] as int) >= start && (p['start'] as int) < start + 7,
            )
            .toList();
    return Stack(
      key: ValueKey(_identityEpoch),
      children: [
        Column(
          children: [
            _pageHeader('项目', [
              _pageIcon(Icons.chevron_left, '上周', () {
                day -= 7;
                changed();
              }),
              Text(
                '${mo(day) + 1}月',
                style: TextStyle(
                  color: _workspaceColors.secondary,
                  fontSize: 12,
                ),
              ),
              _pageIcon(Icons.chevron_right, '下周', () {
                day += 7;
                changed();
              }),
              if (_tablet)
                IconButton.filled(
                  tooltip: '新建项目或任务',
                  onPressed: _showProjectAdd,
                  icon: const Icon(Icons.add),
                ),
            ]),
            Expanded(
              child: _projectLayout(
                timeline: Container(
                  margin: const EdgeInsets.symmetric(horizontal: 15),
                  padding: const EdgeInsets.fromLTRB(12, 11, 12, 14),
                  decoration: BoxDecoration(
                    color: _workspaceColors.inset,
                    borderRadius: BorderRadius.circular(16),
                  ),
                  child: Column(
                    children: [
                      Row(
                        children: List.generate(
                          7,
                          (i) => Expanded(
                            child: Text(
                              '${dt(start + i)}',
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                fontSize: 12,
                                color:
                                    start + i == today
                                        ? accent
                                        : _workspaceColors.secondary,
                                fontWeight:
                                    start + i == today
                                        ? FontWeight.bold
                                        : FontWeight.normal,
                              ),
                            ),
                          ),
                        ),
                      ),
                      for (final p in current)
                        Padding(
                          padding: const EdgeInsets.only(top: 6),
                          child: LayoutBuilder(
                            builder: (context, box) {
                              final a = math.max(
                                0,
                                (p['start'] as int) - start,
                              );
                              final b = math.min(
                                7,
                                (p['end'] as int) - start + 1,
                              );
                              return Row(
                                children: [
                                  SizedBox(width: box.maxWidth * a / 7),
                                  SizedBox(
                                    width: box.maxWidth * (b - a) / 7,
                                    child: InkWell(
                                      onTap: () {
                                        p['fold'] = p['fold'] != true;
                                        changed();
                                      },
                                      child: Container(
                                        padding: const EdgeInsets.symmetric(
                                          vertical: 5,
                                        ),
                                        decoration: BoxDecoration(
                                          color: tone(
                                            p['c'] as String,
                                          ).withValues(alpha: .1),
                                          borderRadius: BorderRadius.circular(
                                            6,
                                          ),
                                        ),
                                        child: Text(
                                          '${p['name']}',
                                          textAlign: TextAlign.center,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 12,
                                            fontWeight: FontWeight.w600,
                                            color: tone(p['c'] as String),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ],
                              );
                            },
                          ),
                        ),
                    ],
                  ),
                ),
                children: [
                  for (final p in projects) _projectBox(p),
                  if (data.any(
                    (e) => (e['p'] as int? ?? 0) == 0 && e['task'] == true,
                  ))
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 14),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text(
                            '收集箱',
                            style: TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          for (final e in data.where(
                            (e) =>
                                (e['p'] as int? ?? 0) == 0 && e['task'] == true,
                          ))
                            _taskRow(e),
                        ],
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
        if (!_tablet) _pageFab(_showProjectAdd),
      ],
    );
  }

  Widget _projectBox(Obj p) {
    final all =
        data
            .where(
              (e) =>
                  e['p'] == p['idx'] && (e['task'] == true || e['d'] == null),
            )
            .toList();
    final c = _workspaceColors.category(tone(p['c'] as String));
    return Container(
      key: _rowKey(p),
      margin: const EdgeInsets.fromLTRB(14, 8, 14, 18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          InkWell(
            onTap: _pageAction(() {
              p['fold'] = p['fold'] != true;
              changed();
            }, project: p),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 8),
              decoration: _workspaceColors.panel(
                tone: Color.alphaBlend(
                  c.withValues(alpha: .08),
                  _workspaceColors.surface,
                ),
                light: _workspaceColors.surface,
                radius: BorderRadius.circular(14),
              ),
              child: Row(
                children: [
                  Icon(Icons.folder_open_outlined, color: c, size: 21),
                  const SizedBox(width: 9),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '${p['name']}',
                          style: _WorkspaceType.section.copyWith(
                            color: _workspaceColors.text,
                          ),
                        ),
                        Text(
                          '${md(p['start'] as int)} – ${md(p['end'] as int)}',
                          style: TextStyle(
                            color: _workspaceColors.secondary,
                            fontSize: 12,
                          ),
                        ),
                      ],
                    ),
                  ),
                  Text(
                    '${all.where((e) => e['done'] == true).length} / ${all.length}',
                    style: TextStyle(color: c, fontSize: 12),
                  ),
                  _projectMenu(p),
                  Icon(
                    p['fold'] == true
                        ? Icons.chevron_right
                        : Icons.keyboard_arrow_down,
                    color: c,
                  ),
                  GestureDetector(
                    onTap: _pageAction(() {
                      p['visible'] = p['visible'] == false;
                      changed();
                    }, project: p),
                    child: Padding(
                      padding: const EdgeInsets.all(6),
                      child: Icon(
                        p['visible'] == false
                            ? Icons.visibility_off_outlined
                            : Icons.visibility_outlined,
                        size: 19,
                        color: c,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          if (p['fold'] != true &&
              (p['description'] as String? ?? '').isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 10, 12, 4),
              child: SelectableText(
                p['description'],
                style: TextStyle(
                  color: _workspaceColors.secondary,
                  height: 1.5,
                ),
              ),
            ),
          if (p['fold'] != true)
            Container(
              margin: const EdgeInsets.only(left: 13),
              padding: const EdgeInsets.only(left: 15),
              decoration: BoxDecoration(
                border: Border(
                  left: BorderSide(color: _workspaceColors.border),
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (var i = 0; i < (p['groups'] as List).length; i++) ...[
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            '${(p['groups'] as List)[i]}',
                            style: const TextStyle(
                              fontWeight: FontWeight.w600,
                              fontSize: 14,
                            ),
                          ),
                        ),
                        _pageIcon(
                          Icons.add,
                          '添加子任务',
                          _pageAction(
                            () => edit({
                              ...fresh(task: true, schedule: false),
                              'p': p['idx'],
                              'group': i,
                            }),
                            project: p,
                          ),
                        ),
                      ],
                    ),
                    for (final e in all.where(
                      (e) => (e['group'] as int? ?? 0) == i,
                    ))
                      _taskRow(e),
                  ],
                  if (_cloud.scheduleCutoverActive &&
                      p['cloudId'] is String &&
                      _cloud.client != null)
                    TextButton(
                      key: ValueKey('manage-groups-${p['cloudId']}'),
                      onPressed: _pageAction(() => manageGroups(p), project: p),
                      child: Text(
                        p['cloudGroupIds'] == null ? '升级项目分组' : '管理分组',
                      ),
                    ),
                  TextButton(
                    onPressed: _pageAction(
                      () => addProject(p['idx'] as int),
                      project: p,
                    ),
                    child: const Text(
                      '＋ 子项目',
                      style: TextStyle(color: accent, fontSize: 13),
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  void _allTasks() => showPanel<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: _workspaceColors.surface,
    showDragHandle: true,
    builder:
        (ctx) => StatefulBuilder(
          builder: (ctx, refreshModal) {
            final todo =
                data
                    .where((e) => e['task'] == true && e['done'] != true)
                    .toList()
                  ..sort(
                    (a, b) => ((a['due'] as int? ?? 0) == 0
                            ? 1 << 60
                            : a['due'] as int)
                        .compareTo(
                          (b['due'] as int? ?? 0) == 0
                              ? 1 << 60
                              : b['due'] as int,
                        ),
                  );
            return SafeArea(
              child: SizedBox(
                height: MediaQuery.sizeOf(ctx).height * .65,
                child: Column(
                  children: [
                    const Text(
                      '待办任务',
                      style: TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    Expanded(
                      child:
                          todo.isEmpty
                              ? Center(
                                child: Text(
                                  '所有任务已完成',
                                  style: TextStyle(
                                    color: _workspaceColors.secondary,
                                  ),
                                ),
                              )
                              : ListView(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 20,
                                ),
                                children:
                                    todo
                                        .map(
                                          (e) => _taskRow(
                                            e,
                                            refreshModal:
                                                () => refreshModal(() {}),
                                          ),
                                        )
                                        .toList(),
                              ),
                    ),
                  ],
                ),
              ),
            );
          },
        ),
  );

  Widget quadView() {
    final todo =
        data.where((e) => e['task'] == true && e['done'] != true).toList();
    final due =
        todo
            .where(
              (e) =>
                  (e['due'] as int? ?? 0) != 0 &&
                  (e['due'] as int) - stamp <= 365 * 1440,
            )
            .toList()
          ..sort((a, b) => (a['due'] as int).compareTo(b['due'] as int));
    final placements = <({double x, double y, Obj item})>[];
    var extra = 0;
    for (final e in due) {
      final hours = math.max(0, ((e['due'] as int) - stamp) / 60).toDouble();
      var x =
          hours <= 72
              ? 18 + 14 * hours / 72
              : 68 + 14 * math.log(hours / 72) / math.log(365 * 24 / 72);
      final priority = (e['priority'] as int? ?? 3).clamp(1, 5);
      var y = [0.0, 86.0, 73.0, 59.0, 23.0, 10.0][priority];
      bool collision() =>
          placements.any((p) => (p.x - x).abs() < 33 && (p.y - y).abs() < 12.8);
      if (collision()) {
        x = x < 50 ? 32 : 68;
        y = priority >= 4 ? 36 : 86;
      }
      if (collision()) y = priority >= 4 ? 10 : 59;
      if (collision()) {
        extra++;
        continue;
      }
      placements.add((x: x, y: y, item: e));
    }
    final shades =
        [
          tone('rose'),
          tone('blueP'),
          tone('amber'),
          tone('jade'),
        ].map(_workspaceColors.category).toList();
    return Stack(
      children: [
        Column(
          children: [
            _pageHeader('四象限', [
              TextButton(
                onPressed: _allTasks,
                child: Text(
                  '全部任务 ${todo.length} ›',
                  style: const TextStyle(fontSize: 12, color: accent),
                ),
              ),
            ]),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 17),
              child: Row(
                children: [
                  Text(
                    '重要性 ↑',
                    style: TextStyle(
                      fontSize: 12,
                      color: _workspaceColors.secondary,
                    ),
                  ),
                  const Expanded(child: Divider(indent: 8, endIndent: 8)),
                  Text(
                    '5 级',
                    style: TextStyle(
                      fontSize: 12,
                      color: _workspaceColors.secondary,
                    ),
                  ),
                ],
              ),
            ),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 7,
                ),
                child: LayoutBuilder(
                  builder:
                      (ctx, size) => Stack(
                        children: [
                          Column(
                            children: List.generate(
                              2,
                              (row) => Expanded(
                                child: Row(
                                  children: List.generate(2, (col) {
                                    final i = row * 2 + col;
                                    return Expanded(
                                      child: Container(
                                        margin: EdgeInsets.only(
                                          right: col == 0 ? 3 : 0,
                                          left: col == 1 ? 3 : 0,
                                          bottom: row == 0 ? 3 : 0,
                                          top: row == 1 ? 3 : 0,
                                        ),
                                        padding: const EdgeInsets.all(12),
                                        alignment: Alignment.topLeft,
                                        decoration: BoxDecoration(
                                          color: Color.alphaBlend(
                                            shades[i].withValues(alpha: .07),
                                            _workspaceColors.surface,
                                          ),
                                          borderRadius: BorderRadius.circular(
                                            14,
                                          ),
                                        ),
                                        child: Text(
                                          [
                                            '重要且紧急',
                                            '重要不紧急',
                                            '紧急不重要',
                                            '不重要不紧急',
                                          ][i],
                                          style: TextStyle(
                                            color: shades[i],
                                            fontSize: 12,
                                            fontWeight: FontWeight.w600,
                                          ),
                                        ),
                                      ),
                                    );
                                  }),
                                ),
                              ),
                            ),
                          ),
                          for (final p in placements)
                            Positioned(
                              left:
                                  size.maxWidth * p.x / 100 -
                                  math.min(size.maxWidth * .33, 240) / 2,
                              top: size.maxHeight * p.y / 100,
                              width: math.min(size.maxWidth * .33, 240),
                              child: _quadDot(p.item),
                            ),
                        ],
                      ),
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 17),
              child: Row(
                children: [
                  Text(
                    '现在',
                    style: TextStyle(
                      fontSize: 12,
                      color: _workspaceColors.secondary,
                    ),
                  ),
                  const Expanded(child: Divider(indent: 8, endIndent: 8)),
                  Text(
                    '3 天',
                    style: TextStyle(
                      fontSize: 12,
                      color: _workspaceColors.secondary,
                    ),
                  ),
                  const Expanded(child: Divider(indent: 8, endIndent: 8)),
                  Text(
                    '1 年 →',
                    style: TextStyle(
                      fontSize: 12,
                      color: _workspaceColors.secondary,
                    ),
                  ),
                ],
              ),
            ),
            SizedBox(
              height: 72,
              child: Align(
                alignment: Alignment.topLeft,
                child: Padding(
                  padding: const EdgeInsets.only(left: 17, top: 10),
                  child: TextButton(
                    onPressed: _allTasks,
                    child: Text(
                      extra > 0 ? '另有 $extra 项重叠 · 展开' : '按截止时间排列 ›',
                      style: const TextStyle(color: accent, fontSize: 13),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
        _pageFab(() => edit(fresh(task: true))),
      ],
    );
  }

  Widget _quadDot(Obj e) {
    final hours = math.max(0, ((e['due'] as int) - stamp) / 60).toDouble();
    final priority = e['priority'] as int? ?? 3;
    final c = tone(
      priority >= 4
          ? (hours <= 72 ? 'rose' : 'blueP')
          : (hours <= 72 ? 'amber' : 'jade'),
    );
    return Material(
      key: _rowKey(e),
      color: _workspaceColors.surface,
      borderRadius: BorderRadius.circular(10),
      elevation: 1,
      child: InkWell(
        onTap: _pageAction(() => detail(e), record: e),
        borderRadius: BorderRadius.circular(10),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
          decoration: BoxDecoration(
            border: Border(left: BorderSide(color: c, width: 3)),
            borderRadius: BorderRadius.circular(10),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                '${e['t']}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
              ),
              _deadlineText(e, compact: true),
            ],
          ),
        ),
      ),
    );
  }
}

class _NotesPage extends StatefulWidget {
  const _NotesPage({super.key, required this.owner});
  final PaceState owner;
  @override
  State<_NotesPage> createState() => _NotesPageState();
}

class _NotesPageState extends State<_NotesPage> {
  static const folders = ['工作', '生活', '随手记'];
  int active = 0;
  int? drawerFolder;
  final noteQuery = TextEditingController();
  late final _WorkspaceScope _session;
  final Map<Obj, TextEditingController> controllers = Map.identity();
  final Map<Obj, FocusNode> focusNodes = Map.identity();

  @override
  void initState() {
    super.initState();
    _session = widget.owner.activeScope;
    active = ((widget.owner.notes['notes'] as Obj?)?['a'] as int?) ?? 0;
  }

  @override
  void dispose() {
    noteQuery.dispose();
    for (final c in controllers.values) {
      c.dispose();
    }
    for (final f in focusNodes.values) {
      f.dispose();
    }
    super.dispose();
  }

  Obj get state {
    widget.owner.notes['notes'] ??= {'docs': <Obj>[], 'i': 0, 'a': 0};
    return widget.owner.notes['notes'] as Obj;
  }

  List get docs => state['docs'] as List;
  Obj get doc =>
      docs[(state['i'] as int? ?? 0).clamp(0, docs.length - 1)] as Obj;
  List get rows => doc['rows'] as List;

  // A dialog or an IME update may outlive its original document. Resolve
  // against the captured row too: a new paragraph can reuse the same index.
  bool Function() _noteGuard([int? index]) {
    final document = doc;
    final row = index == null ? null : rows[index];
    return () {
      if (!mounted ||
          !widget.owner.sameScope(_session) ||
          widget.owner.page != 2 ||
          widget.owner.notes['notes'] == null ||
          docs.isEmpty ||
          !identical(doc, document))
        return false;
      return index == null ||
          (index < rows.length && identical(rows[index], row));
    };
  }

  void refresh() {
    state['a'] = active;
    setState(() {});
    widget.owner.markNotesDirtyForSync();
    widget.owner.changed();
  }

  void leaveEmpty() {
    if (docs.length <= 1) return;
    final content = rows.any(
      (r) => ((r['t'] as String? ?? '').trim().isNotEmpty || r['src'] != null),
    );
    if (doc['cloudId'] == null &&
        (doc['title'] as String? ?? '').trim().isEmpty &&
        !content) {
      docs.removeAt(state['i'] as int? ?? 0);
      state['i'] = 0;
    }
  }

  void newNote([int? folder]) {
    final previousFolder = doc['f'] as int? ?? 0;
    leaveEmpty();
    docs.insert(0, newDocument(state, folder: folder ?? previousFolder));
    state['i'] = 0;
    active = 0;
    refresh();
  }

  void drawer([int? folder]) {
    FocusScope.of(context).unfocus();
    noteQuery.clear();
    setState(() => drawerFolder = folder ?? (doc['f'] as int? ?? 0));
  }

  void closeDrawer() {
    FocusScope.of(context).unfocus();
    noteQuery.clear();
    setState(() => drawerFolder = null);
  }

  void openDocument(Obj item) {
    if (!mounted || !widget.owner.sameScope(_session) || !docs.contains(item))
      return;
    if (!identical(item, doc)) {
      // Closing an empty draft may shift every list index.
      leaveEmpty();
      state['i'] = docs.indexOf(item);
      active = 0;
    }
    closeDrawer();
    refresh();
  }

  Widget? noteResult(Obj item, String query, int selectedFolder) {
    final folder = (item['f'] as int? ?? 0).clamp(0, folders.length - 1);
    if (query.isEmpty && folder != selectedFolder) return null;
    final title = (item['title'] as String? ?? '').trim();
    String first = '', hit = '';
    for (final row in item['rows'] as List) {
      if (row['tag'] != null || row['src'] != null) continue;
      final text = (row['t'] as String? ?? '').trim();
      if (text.isEmpty) continue;
      if (first.isEmpty) first = text;
      if (query.isEmpty) break;
      final at = text.toLowerCase().indexOf(query);
      if (at >= 0) {
        // Keep the match visible even near the end of a long paragraph.
        final start = text.substring(0, math.min(at, text.length)).characters;
        hit =
            start.length <= 16
                ? text
                : '…${text.characters.skip(start.length - 8)}';
        break;
      }
    }
    if (query.isNotEmpty && !title.toLowerCase().contains(query) && hit.isEmpty)
      return null;
    final preview = hit.isEmpty ? first : hit;
    return ListTile(
      key: ObjectKey(item),
      dense: true,
      title: Text(
        title.isNotEmpty
            ? title
            : first.isEmpty
            ? '无标题'
            : first,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
      ),
      subtitle:
          query.isEmpty
              ? null
              : Text(
                [folders[folder], if (preview.isNotEmpty) preview].join(' · '),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
      selected: identical(item, doc),
      selectedColor: accent,
      selectedTileColor: accent.withValues(alpha: .08),
      onTap: () => openDocument(item),
    );
  }

  Widget drawerContent({bool pinned = false}) {
    final folder =
        drawerFolder ?? (doc['f'] as int? ?? 0).clamp(0, folders.length - 1);
    final query = noteQuery.text.trim().toLowerCase();
    final current = _noteGuard();
    final matches =
        docs
            .cast<Obj>()
            .map((item) => noteResult(item, query, folder))
            .whereType<Widget>()
            .toList();
    return SizedBox.expand(
      child: LayoutBuilder(
        builder:
            (context, size) => Row(
              children: [
                SizedBox(
                  width:
                      pinned
                          ? size.maxWidth
                          : math.min(size.maxWidth * .88, 370),
                  child: Material(
                    color: _WorkspacePalette(context).surface,
                    child: ListView(
                      primary: false,
                      padding: const EdgeInsets.fromLTRB(12, 8, 12, 20),
                      children: [
                        Row(
                          children: [
                            const SizedBox(width: 12),
                            const Expanded(
                              child: Text(
                                '文件夹',
                                style: TextStyle(
                                  fontSize: 17,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                            if (!pinned)
                              noteButton(Icons.close, '关闭文件夹', closeDrawer),
                          ],
                        ),
                        TextField(
                          key: const ValueKey('find-note'),
                          controller: noteQuery,
                          textInputAction: TextInputAction.search,
                          decoration: InputDecoration(
                            hintText: '搜索全部笔记',
                            hintMaxLines: 1,
                            filled: true,
                            fillColor: _WorkspacePalette(context).inset,
                            prefixIcon: const Icon(Icons.search, size: 20),
                            suffixIcon:
                                noteQuery.text.isEmpty
                                    ? null
                                    : IconButton(
                                      tooltip: '清空搜索',
                                      icon: const Icon(Icons.clear, size: 18),
                                      onPressed:
                                          () => setState(noteQuery.clear),
                                    ),
                            isDense: true,
                            border: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(12),
                              borderSide: BorderSide.none,
                            ),
                          ),
                          onChanged: (_) => setState(() {}),
                        ),
                        const SizedBox(height: 6),
                        if (query.isNotEmpty) ...[
                          if (matches.isEmpty)
                            Padding(
                              padding: EdgeInsets.symmetric(
                                vertical: 24,
                                horizontal: 8,
                              ),
                              child: Text(
                                '没有匹配的笔记',
                                textAlign: TextAlign.center,
                                style: TextStyle(
                                  color: _WorkspacePalette(context).secondary,
                                ),
                              ),
                            ),
                          ...matches,
                        ] else ...[
                          for (var i = 0; i < folders.length; i++)
                            ListTile(
                              dense: true,
                              leading: const Icon(Icons.folder_outlined),
                              title: Text(folders[i]),
                              selected: folder == i,
                              selectedColor: accent,
                              selectedTileColor: accent.withValues(alpha: .08),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(12),
                              ),
                              onTap: () => setState(() => drawerFolder = i),
                            ),
                          const Divider(),
                          ...matches,
                          ListTile(
                            leading: const Icon(Icons.add),
                            title: const Text('新建笔记'),
                            onTap: () {
                              if (!current()) return;
                              drawerFolder = null;
                              newNote(folder);
                            },
                          ),
                          if ((doc['f'] as int? ?? 0) != folder)
                            ListTile(
                              title: const Text('将当前笔记移入此处'),
                              onTap: () {
                                if (!current()) return;
                                doc['f'] = folder;
                                drawerFolder = null;
                                refresh();
                              },
                            ),
                        ],
                      ],
                    ),
                  ),
                ),
                if (!pinned)
                  Expanded(
                    child: GestureDetector(
                      onTap: closeDrawer,
                      child: Container(
                        color: _WorkspacePalette(
                          context,
                        ).text.withValues(alpha: .23),
                      ),
                    ),
                  ),
              ],
            ),
      ),
    );
  }

  Future<void> addAttachment(bool media) async {
    final position = active.clamp(0, rows.length - 1);
    final current = _noteGuard(position);
    const videos = ['mp4', 'mov', 'webm'];
    final allowed =
        media
            ? ['jpg', 'jpeg', 'png', 'gif', 'webp', 'bmp', ...videos]
            : ['mp3', 'm4a', 'wav', 'aac', 'ogg'];
    File? pending;
    late final String target;
    late final String tag;
    try {
      final selection = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: allowed,
      );
      if (!current() || selection == null || selection.files.isEmpty) return;
      final file = selection.files.singleOrNull;
      final path = file?.path;
      final ext = file?.extension?.toLowerCase();
      if (path == null || path.isEmpty || !allowed.contains(ext)) {
        widget.owner.toast('未添加附件，请重新选择一个支持的文件');
        return;
      }
      tag = media ? (videos.contains(ext) ? 'video' : 'img') : 'audio';
      final source = File(path);
      // Picker metadata can report zero for an unknown size. Check the file.
      final length = await source.length();
      if (!current()) return;
      if (length == 0) {
        widget.owner.toast('文件为空，未添加附件');
        return;
      }
      final root = await getApplicationSupportDirectory();
      if (!current()) return;
      final directory = Directory(
        '${root.path}${Platform.pathSeparator}attachments',
      );
      await directory.create(recursive: true);
      if (!current()) return;
      target =
          '${directory.path}${Platform.pathSeparator}${DateTime.now().microsecondsSinceEpoch}.$ext';
      // Only clean up a file reserved by this import, never an existing copy.
      pending = await File(target).create(exclusive: true);
      if (!current()) return;
      await source.copy(target);
      final copied = await pending.length();
      if (!current()) return;
      if (copied != length) {
        widget.owner.toast('文件已变化，未添加附件，请重新选择');
        return;
      }
      pending = null;
    } on PathNotFoundException {
      if (current()) widget.owner.toast('找不到文件，未添加附件，请重新选择');
      return;
    } on Exception {
      // A late failure must not surface the old account's path or message.
      if (current()) widget.owner.toast('未添加附件，请检查文件权限和可用空间后重试');
      return;
    } finally {
      if (pending != null) {
        try {
          await pending.delete();
        } on FileSystemException {
          // The platform may already have removed the unsuccessful copy.
        }
      }
    }
    rows.insert(position + 1, {'tag': tag, 'src': target});
    rows.insert(position + 2, <String, dynamic>{'t': ''});
    active = position + 2;
    refresh();
  }

  void showAttachment(int i) {
    final row = rows[i] as Obj;
    final attached = _noteGuard(i);
    final source = row['src'];
    final tag = row['tag'];
    bool current() => attached() && row['src'] == source && row['tag'] == tag;
    bool validate(BuildContext ctx) {
      if (!ctx.mounted || ModalRoute.isCurrentOf(ctx) != true) return false;
      if (current()) return true;
      Navigator.pop(ctx);
      if (mounted && widget.owner.sameScope(_session)) {
        widget.owner.toast('附件已变化，请重新打开');
      }
      return false;
    }

    _workspaceDialog<void>(
      context: context,
      builder:
          (ctx) => AlertDialog(
            content:
                row['tag'] == 'img'
                    ? Image.file(
                      File(row['src'] as String),
                      fit: BoxFit.contain,
                      errorBuilder: (_, __, ___) => const Text('附件无法打开'),
                    )
                    : TextButton.icon(
                      onPressed: () async {
                        if (!validate(ctx)) return;
                        final result = await OpenFilex.open(
                          row['src'] as String,
                        );
                        if (result.type != ResultType.done &&
                            ctx.mounted &&
                            current()) {
                          ScaffoldMessenger.of(ctx).showSnackBar(
                            const SnackBar(content: Text('没有可用的播放应用')),
                          );
                        }
                      },
                      icon: const Icon(Icons.play_circle_outline),
                      label: Text(row['tag'] == 'audio' ? '播放音频' : '播放视频'),
                    ),
            actions: [
              TextButton(
                onPressed: () {
                  if (!validate(ctx)) return;
                  rows.removeAt(i);
                  if (rows.isEmpty) rows.add(<String, dynamic>{'t': ''});
                  active = 0;
                  Navigator.pop(ctx);
                  widget.owner.requestAttachmentGcForSync();
                  refresh();
                },
                child: const Text('移除附件'),
              ),
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('关闭'),
              ),
            ],
          ),
    );
  }

  void toTask(bool schedule) {
    if (active >= rows.length) return;
    final text = rows[active]['t'] as String? ?? '';
    if (text.trim().isEmpty) return;
    widget.owner.edit({
      ...widget.owner.fresh(task: true, schedule: schedule),
      't': text,
      'p': 0,
      'fromNote': true,
    });
  }

  VoidCallback _noteAction(VoidCallback action) {
    final current = _noteGuard();
    return () {
      if (current()) action();
    };
  }

  Widget noteButton(
    IconData icon,
    String label,
    VoidCallback onTap, {
    Color? color,
  }) => IconButton(
    onPressed: _noteAction(onTap),
    tooltip: label,
    icon: Icon(icon, size: 20, color: color ?? _WorkspacePalette(context).text),
    constraints: const BoxConstraints(minWidth: 40, minHeight: 42),
    padding: EdgeInsets.zero,
  );

  @override
  Widget build(BuildContext context) {
    if (docs.isEmpty) docs.add(newDocument(state));
    if (rows.isEmpty) rows.add(<String, dynamic>{'t': ''});
    return LayoutBuilder(
      builder: (ctx, box) {
        final pinned = widget.owner._tablet && box.maxWidth >= 780;
        return Row(
          children: [
            if (pinned) ...[
              SizedBox(
                key: const ValueKey('tablet-folders'),
                width: (box.maxWidth * .3).clamp(250.0, 338.0),
                child: drawerContent(pinned: true),
              ),
              VerticalDivider(
                width: 1,
                color: _WorkspacePalette(context).border,
              ),
            ],
            Expanded(
              key: const ValueKey('note-editor'),
              child: LayoutBuilder(
                builder:
                    (ctx, bounds) => buildEditor(ctx, bounds, pinned: pinned),
              ),
            ),
          ],
        );
      },
    );
  }

  Future<void> reviewNoteConflict(WorkspaceConflictDraft conflict) async {
    String summarize(Map<String, dynamic>? payload, bool deleted) {
      if (deleted || payload == null) return '（已删除）';
      final title = (payload['title'] as String? ?? '').trim();
      final rows = (payload['rows'] as List?) ?? const [];
      final preview = rows
          .map(
            (r) =>
                (r as Map)['kind'] == 'attachment'
                    ? '[附件 ${(r)['filename'] ?? ''}]'
                    : ((r)['text'] as String? ?? ''),
          )
          .where((s) => s.trim().isNotEmpty)
          .take(3)
          .join('\n');
      return '${title.isEmpty ? '无标题' : title}${preview.isEmpty ? '' : '\n$preview'}';
    }

    if (!mounted || !widget.owner.sameScope(_session)) return;
    final scope = widget.owner.activeScope;
    final before = jsonEncode(widget.owner.notes);
    final keepLocal = await _workspaceDialog<bool>(
      context: context,
      builder:
          (ctx) => AlertDialog(
            title: const Text('处理笔记冲突'),
            content: SingleChildScrollView(
              child: Text(
                '本地草稿：\n${summarize(conflict.localPayload, conflict.localDeleted)}\n\n'
                '云端最新版本：\n${summarize(conflict.remoteRecord?.payload, conflict.remoteRecord?.deleted == true)}',
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('稍后处理'),
              ),
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('采用云端版本'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: Text(conflict.localDeleted ? '确认删除云端版本' : '保留本地草稿'),
              ),
            ],
          ),
    );
    if (keepLocal != null && mounted) {
      if (!widget.owner.sameScope(scope) ||
          before != jsonEncode(widget.owner.notes)) {
        widget.owner._cloud._setStatus('笔记已变化，请重新核对冲突', canRetry: true);
        return;
      }
      await widget.owner._cloud.resolveNoteConflict(
        conflict,
        keepLocal: keepLocal,
      );
    }
  }

  Widget buildEditor(
    BuildContext context,
    BoxConstraints bounds, {
    required bool pinned,
  }) {
    final own = widget.owner;
    final activeEvent =
        own.noteSource == null
            ? (own.events(own.day).isEmpty ? null : own.events(own.day).first)
            : own.byId(own.noteSource!);
    final current = _noteGuard();
    final selected = active.clamp(0, rows.length - 1);
    final selectedRow = _noteGuard(selected);
    bool sameRow() =>
        selectedRow() && active.clamp(0, rows.length - 1) == selected;
    final content = rows[selected]['t'] as String? ?? '';
    final selectedKind = rows[selected]['k'] as String? ?? '';
    // When there is little room below the keyboard, scroll secondary
    // actions with the note instead of hiding them or clipping the editor.
    final short =
        bounds.maxHeight < 224 + 6 * MediaQuery.textScalerOf(context).scale(16);
    final dayCard = Padding(
      padding: const EdgeInsets.fromLTRB(15, 2, 15, 0),
      child: InkWell(
        onTap: () {
          own.page = 0;
          own.go(3);
        },
        borderRadius: BorderRadius.circular(13),
        child: DecoratedBox(
          decoration: own._workspaceColors.panel(
            tone: own._workspaceColors.bubble,
            light: _WorkspacePalette(context).surface,
            radius: BorderRadius.circular(13),
          ),
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              children: [
                Row(
                  children: [
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          md(own.day),
                          style: const TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        Text(
                          wk(own.day),
                          style: TextStyle(
                            fontSize: 12,
                            color: _WorkspacePalette(context).secondary,
                          ),
                        ),
                      ],
                    ),
                    Container(
                      height: 36,
                      margin: const EdgeInsets.symmetric(horizontal: 12),
                      width: 3,
                      color: accent,
                    ),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            activeEvent?['t'] as String? ?? '查看当日',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          Text(
                            activeEvent == null ? '暂无安排' : span(activeEvent),
                            style: TextStyle(
                              fontSize: 12,
                              color: _WorkspacePalette(context).secondary,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const Icon(Icons.chevron_right, size: 20),
                  ],
                ),
                if (activeEvent != null &&
                    isTimed(activeEvent) &&
                    (activeEvent['s'] as int) >= 360 &&
                    (activeEvent['e'] as int) <= 1320 &&
                    (activeEvent['e'] as int) > (activeEvent['s'] as int))
                  Padding(
                    padding: const EdgeInsets.only(top: 9),
                    child: LayoutBuilder(
                      builder:
                          (ctx, box) => SizedBox(
                            height: 5,
                            child: Stack(
                              children: [
                                Row(
                                  children: List.generate(
                                    16,
                                    (i) => Expanded(
                                      child: Container(
                                        margin: const EdgeInsets.only(
                                          right: 1.5,
                                        ),
                                        color: accent.withValues(alpha: .14),
                                      ),
                                    ),
                                  ),
                                ),
                                Positioned(
                                  left:
                                      box.maxWidth *
                                      ((activeEvent['s'] as int) - 360) /
                                      960,
                                  width:
                                      box.maxWidth *
                                      ((activeEvent['e'] as int) -
                                          (activeEvent['s'] as int)) /
                                      960,
                                  top: 0,
                                  bottom: 0,
                                  child: Container(
                                    decoration: BoxDecoration(
                                      color: accent,
                                      borderRadius: BorderRadius.circular(3),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
    final actions =
        content.trim().isEmpty
            ? null
            : Container(
              color: _WorkspacePalette(context).inset,
              child: Wrap(
                alignment: WrapAlignment.center,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  TextButton.icon(
                    onPressed: () {
                      if (sameRow()) toTask(false);
                    },
                    icon: const Icon(Icons.folder_outlined, size: 16),
                    label: const Text('移入项目'),
                  ),

                  TextButton.icon(
                    onPressed: () {
                      if (sameRow()) toTask(true);
                    },
                    icon: const Icon(Icons.calendar_today_outlined, size: 16),
                    label: const Text('加入日程'),
                  ),
                ],
              ),
            );
    return Stack(
      key: ObjectKey(doc),
      children: [
        Column(
          children: [
            SizedBox(
              height: 54,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                child: Row(
                  children: [
                    if (!pinned) noteButton(Icons.menu, '文件夹', drawer),
                    const Expanded(
                      child: Text('笔记', style: _WorkspaceType.section),
                    ),
                    if (!pinned)
                      TextButton(
                        onPressed: drawer,
                        child: Text(
                          folders[(doc['f'] as int? ?? 0).clamp(0, 2)],
                          style: TextStyle(
                            color: _WorkspacePalette(context).text,
                          ),
                        ),
                      ),
                    noteButton(Icons.add, '新建笔记', () => newNote()),
                    TextButton(
                      onPressed: () {
                        if (!current()) return;
                        leaveEmpty();
                        own.page = own.backPage;
                        own.changed();
                      },
                      child: const Text('完成', style: TextStyle(color: accent)),
                    ),
                  ],
                ),
              ),
            ),
            if (!short) dayCard,
            ListenableBuilder(
              listenable: own._cloud,
              builder: (context, _) {
                final conflicts = own._cloud.noteConflicts.values.toList();
                if (conflicts.isEmpty) return const SizedBox.shrink();
                return Container(
                  margin: const EdgeInsets.fromLTRB(15, 8, 15, 0),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    color: _WorkspacePalette(
                      context,
                    ).warning.withValues(alpha: .12),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          '有 ${conflicts.length} 篇笔记发生云端冲突，本地草稿已保留',
                          style: TextStyle(
                            color: _WorkspacePalette(context).warning,
                            fontSize: 13,
                          ),
                        ),
                      ),
                      FilledButton(
                        onPressed:
                            own._cloud.busy
                                ? null
                                : () => reviewNoteConflict(conflicts.first),
                        child: const Text('处理笔记冲突'),
                      ),
                    ],
                  ),
                );
              },
            ),
            Expanded(
              // When both the date card and actions move into the list,
              // keep the focused editable attached across the IME resize.
              key: const ValueKey('note-fields'),
              child: LayoutBuilder(
                builder:
                    (context, size) => ListView(
                      padding: EdgeInsets.fromLTRB(
                        math.max(20, (size.maxWidth - 900) / 2),
                        16,
                        math.max(20, (size.maxWidth - 900) / 2),
                        16,
                      ),
                      children: [
                        TextFormField(
                          key: ValueKey('title-${identityHashCode(doc)}'),
                          initialValue: doc['title'] as String? ?? '',
                          decoration: const InputDecoration(
                            hintText: '标题',
                            border: InputBorder.none,
                            isDense: true,
                          ),
                          style: const TextStyle(
                            fontSize: 23,
                            fontWeight: FontWeight.w700,
                          ),
                          onChanged: (value) {
                            if (!current()) return;
                            doc['title'] = value;
                            own.markNotesDirtyForSync();
                            own.changed();
                          },
                        ),
                        for (var i = 0; i < rows.length; i++) _noteRow(i),
                        if (short && actions != null) actions,
                        if (short) dayCard,
                      ],
                    ),
              ),
            ),
            if (!short && actions != null) actions,
            Container(
              decoration: BoxDecoration(
                border: Border(
                  top: BorderSide(color: _WorkspacePalette(context).border),
                ),
              ),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceAround,
                children: [
                  for (final item in <(String, IconData, String)>[
                    ('h', Icons.format_size, '标题'),
                    ('u', Icons.format_list_bulleted, '列表'),
                    ('c', Icons.check_box_outlined, '待办'),
                  ])
                    noteButton(
                      item.$2,
                      item.$3,
                      () {
                        if (!sameRow() || rows[selected]['tag'] != null) return;
                        rows[selected]['k'] =
                            selectedKind == item.$1 ? '' : item.$1;
                        refresh();
                      },
                      color:
                          selectedKind == item.$1
                              ? accent
                              : _WorkspacePalette(context).text,
                    ),
                  noteButton(Icons.image_outlined, '添加照片或视频', () {
                    if (sameRow()) addAttachment(true);
                  }),
                  noteButton(Icons.mic_none_outlined, '插入音频', () {
                    if (sameRow()) addAttachment(false);
                  }),
                ],
              ),
            ),
          ],
        ),
        if (!pinned && drawerFolder != null)
          Positioned.fill(child: drawerContent()),
      ],
    );
  }

  Widget _noteRow(int i) {
    final row = rows[i] as Obj;
    final current = _noteGuard(i);
    if (row['tag'] != null) {
      return Align(
        key: ObjectKey(row),
        alignment: Alignment.centerLeft,
        child: InkWell(
          onTap: () {
            if (current()) showAttachment(i);
          },
          child: Container(
            margin: const EdgeInsets.symmetric(vertical: 6),
            width: 90,
            height: 70,
            decoration: BoxDecoration(
              color: _WorkspacePalette(context).inset,
              borderRadius: BorderRadius.circular(8),
            ),
            clipBehavior: Clip.antiAlias,
            child:
                row['tag'] == 'img'
                    ? Image.file(
                      File(row['src'] as String),
                      fit: BoxFit.cover,
                      errorBuilder:
                          (_, __, ___) =>
                              const Icon(Icons.broken_image_outlined),
                    )
                    : Center(child: Text(row['tag'] == 'audio' ? '音频' : '视频')),
          ),
        ),
      );
    }
    final kind = row['k'] as String? ?? '';
    final controller = controllers.putIfAbsent(
      row,
      () => TextEditingController(text: row['t'] as String? ?? ''),
    );
    final focus = focusNodes.putIfAbsent(row, FocusNode.new);
    return Container(
      key: ObjectKey(row),
      padding: EdgeInsets.only(top: kind == 'h' ? 14 : 0),
      constraints: BoxConstraints(minHeight: kind == 'c' ? 42 : 36),
      child: Row(
        children: [
          if (kind == 'c')
            SizedBox(
              width: 27,
              child: Checkbox(
                value: row['ok'] == true,
                activeColor: accent,
                onChanged: (value) {
                  if (!current()) return;
                  row['ok'] = value;
                  active = i;
                  refresh();
                },
              ),
            ),
          if (kind == 'u')
            const Padding(
              padding: EdgeInsets.only(right: 9),
              child: Text('•', style: TextStyle(color: accent)),
            ),
          Expanded(
            child: Focus(
              onKeyEvent: (node, event) {
                if (event is! KeyDownEvent ||
                    controller.text.isNotEmpty ||
                    !current())
                  return KeyEventResult.ignored;
                if (kind.isNotEmpty &&
                    (event.logicalKey == LogicalKeyboardKey.enter ||
                        event.logicalKey == LogicalKeyboardKey.backspace)) {
                  row['k'] = '';
                  refresh();
                  return KeyEventResult.handled;
                }
                if (i > 0 &&
                    event.logicalKey == LogicalKeyboardKey.backspace &&
                    rows[i - 1]['tag'] == null) {
                  final previous = rows[i - 1] as Obj;
                  rows.removeAt(i);
                  active = i - 1;
                  refresh();
                  WidgetsBinding.instance.addPostFrameCallback((_) {
                    if (!mounted) return;
                    focusNodes[previous]?.requestFocus();
                    final previousController = controllers[previous];
                    if (previousController != null)
                      previousController.selection = TextSelection.collapsed(
                        offset: previousController.text.length,
                      );
                  });
                  return KeyEventResult.handled;
                }
                return KeyEventResult.ignored;
              },
              child: TextFormField(
                key: ObjectKey(row),
                controller: controller,
                focusNode: focus,
                minLines: 1,
                maxLines: null,
                style: TextStyle(
                  fontSize: 16,
                  fontWeight: kind == 'h' ? FontWeight.w700 : FontWeight.normal,
                  color:
                      row['ok'] == true
                          ? _WorkspacePalette(context).secondary
                          : _WorkspacePalette(context).text,
                  decoration:
                      row['ok'] == true ? TextDecoration.lineThrough : null,
                ),
                decoration: InputDecoration(
                  hintText: kind == 'c' ? '待办' : '记录想法…',
                  border: InputBorder.none,
                  isDense: true,
                ),
                onTap: () {
                  if (!current()) return;
                  if (active != i) {
                    setState(() => active = i);
                    state['a'] = i;
                  }
                },
                onChanged: (value) {
                  if (!current()) return;
                  active = i;
                  final pieces = value.split('\n');
                  row['t'] = pieces.first;
                  if (pieces.length > 1) {
                    controller.value = TextEditingValue(
                      text: pieces.first,
                      selection: TextSelection.collapsed(
                        offset: pieces.first.length,
                      ),
                    );
                    for (var j = 1; j < pieces.length; j++) {
                      rows.insert(i + j, <String, dynamic>{
                        't': pieces[j],
                        if (kind != 'h' && kind.isNotEmpty) 'k': kind,
                      });
                    }
                    active = i + pieces.length - 1;
                    refresh();
                    final nextRow = rows[active] as Obj;
                    WidgetsBinding.instance.addPostFrameCallback((_) {
                      if (!mounted) return;
                      focusNodes[nextRow]?.requestFocus();
                      final next = controllers[nextRow];
                      if (next != null)
                        next.selection = TextSelection.collapsed(
                          offset: next.text.length,
                        );
                    });
                  } else {
                    widget.owner.markNotesDirtyForSync();
                    widget.owner.changed();
                  }
                },
              ),
            ),
          ),
          if (kind == 'c')
            noteButton(Icons.more_horiz, '安排这项待办', () {
              if (!current()) return;
              setState(() => active = i);
            }),
        ],
      ),
    );
  }
}
