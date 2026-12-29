part of 'main.dart';

extension RecordActions on PaceState {
  Future<bool> _commitManual(
    List<Obj> rows, {
    List<Obj>? revisedProjects,
  }) async {
    final scope = activeScope;
    try {
      await _saveRecords(
        rows,
        revisedProjects == null ? seq : nextProjectId - 1,
        revisedProjects: revisedProjects,
        manual: true,
      );
      return mounted && sameScope(scope);
    } on _CalendarInvalidated catch (error) {
      if (mounted && sameScope(scope)) {
        toast(error.uncertain ? '保存结果无法核实，请重启检查' : '内容已变化，请重新核对');
      }
    } on FormatException catch (error) {
      if (mounted && sameScope(scope)) toast(error.message);
    }
    return false;
  }

  Widget _deleteButton(Obj item, BuildContext sheet, bool Function() current) =>
      IconButton(
        tooltip: item['task'] == true ? '删除任务' : '删除日程',
        icon: Icon(Icons.delete_outline, color: tone('rose'), size: 21),
        onPressed: () {
          if (current()) _deleteRecord(item, sheet);
        },
      );

  Future<void> _deleteRecord(Obj item, BuildContext sheet) async {
    final scope = activeScope, id = item['id'];
    final baseline = jsonEncode(workspace);
    if (id is! int ||
        data.where((e) => e['id'] == id).length != 1 ||
        !sameSyncValue(byId(id), item)) {
      toast('事项已变化，请重新打开');
      return;
    }
    final kind = item['task'] == true ? '任务' : '日程';
    String range = 'one';
    final series = item['series'];
    int slot(Obj e) => (e['seriesDay'] ?? e['d']) as int;
    bool selected(Obj e) =>
        range == 'one'
            ? e['id'] == id
            : series != null &&
                e['series'] == series &&
                (range == 'all' || slot(e) >= slot(item));
    final confirm = await _workspaceDialog<bool>(
      context: context,
      builder:
          (ctx) => StatefulBuilder(
            builder:
                (ctx, update) => AlertDialog(
                  scrollable: true,
                  title: Text('删除$kind？'),
                  content: SizedBox(
                    width: 390,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          '「${item['t']}」',
                          style: const TextStyle(fontWeight: FontWeight.bold),
                        ),
                        if (item['d'] is int)
                          Text('${ymd(item['d'])}  ${span(item)}')
                        else
                          const Text('未排期'),
                        if (series != null)
                          DropdownButton<String>(
                            value: range,
                            isExpanded: true,
                            items: const [
                              DropdownMenuItem(
                                value: 'one',
                                child: Text('仅此次'),
                              ),
                              DropdownMenuItem(
                                value: 'later',
                                child: Text('此次及以后'),
                              ),
                              DropdownMenuItem(
                                value: 'all',
                                child: Text('整个系列'),
                              ),
                            ],
                            onChanged: (v) => update(() => range = v!),
                          ),
                        const SizedBox(height: 10),
                        if (data.any(
                          (e) => selected(e) && e['device_uid'] != null,
                        ))
                          const Text('已关联系统日历。保留来源和权限设置，保留的原件可能在重新导入时写回云端。'),
                        const Text(
                          '删除会随账号同步。若已授权「传播已核实的删除」，后续同步也可能删除系统日历原件。如需保留原件，请先关闭该选项。',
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
                      style: FilledButton.styleFrom(
                        backgroundColor: tone('rose'),
                      ),
                      onPressed: () => Navigator.pop(ctx, true),
                      child: const Text('确认删除'),
                    ),
                  ],
                ),
          ),
    );
    if (confirm != true || !mounted || !sheet.mounted || !sameScope(scope))
      return;
    if (baseline != jsonEncode(workspace)) {
      toast('内容已变化，请重新核对');
      return;
    }
    final victims = data.where(selected).toList();
    for (final row in victims) {
      final uid = row['device_uid'];
      if (uid != null &&
          deviceCalendars.values.any(
            (m) => m[uid] != null && m[uid]['id'] == null,
          )) {
        toast('有待核实的写入，请先到日历同步核对');
        return;
      }
    }
    // Keep device mappings for the existing permission and conflict checks.
    final rows = [
      for (final row in data)
        if (!selected(row))
          if (range == 'later' && row['series'] == series)
            {...row, 'until': slot(item) - 1}
          else
            row,
    ];
    if (await _commitManual(rows)) {
      if (sheet.mounted && ModalRoute.of(sheet)?.isCurrent == true) {
        Navigator.pop(sheet);
      }
      toast('已删除 ${victims.length} 条$kind');
    }
  }

  Widget _projectMenu(Obj project) {
    final scope = activeScope;
    return PopupMenuButton<String>(
      tooltip: '项目操作',
      icon: const Icon(Icons.more_horiz, size: 20),
      padding: EdgeInsets.zero,
      onSelected: (choice) {
        if (mounted && sameScope(scope))
          _manageProject(project, choice == 'delete');
      },
      itemBuilder:
          (_) => const [
            PopupMenuItem(value: 'edit', child: Text('编辑项目')),
            PopupMenuItem(value: 'delete', child: Text('删除项目')),
          ],
    );
  }

  Future<void> _manageProject(Obj project, bool deleting) async {
    final scope = activeScope,
        before = jsonEncode(workspace),
        id = project['idx'];
    if (id is! int ||
        id <= 0 ||
        projects.where((p) => p['idx'] == id).length != 1 ||
        !sameSyncValue(proj(id), project)) {
      toast('项目已变化，请重新打开');
      return;
    }
    final linked = data.where((e) => e['p'] == id);
    final count = linked.length;
    final tasks = linked.where((e) => e['task'] == true).length;
    String name = project['name'],
        description = project['description'] ?? project['desc'] ?? '',
        color = project['c'];
    int first = project['start'], last = project['end'];
    bool visible = project['visible'] != false;
    String? error;
    final accepted = await _workspaceDialog<bool>(
      context: context,
      builder:
          (ctx) => StatefulBuilder(
            builder: (ctx, update) {
              Future<void> pick(bool start) async {
                final d = start ? first : last;
                final chosen = await showDatePicker(
                  context: ctx,
                  initialDate: date(d),
                  firstDate: DateTime(1900),
                  lastDate: DateTime(2200),
                );
                if (chosen != null && ctx.mounted)
                  update(() {
                    final day = num(chosen.year, chosen.month - 1, chosen.day);
                    if (start) {
                      first = day;
                    } else {
                      last = day;
                    }
                  });
              }

              return AlertDialog(
                scrollable: true,
                title: Text(deleting ? '删除项目？' : '编辑项目'),
                content:
                    deleting
                        ? Text(
                          '删除「$name」及其分组？将保留 $tasks 条任务和 ${count - tasks} 条日程，并解除它们与项目和分组的关联。',
                        )
                        : SizedBox(
                          width: 400,
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              TextFormField(
                                initialValue: name,
                                maxLength: 24,
                                decoration: const InputDecoration(
                                  labelText: '项目名称',
                                ),
                                onChanged: (v) => name = v,
                              ),
                              TextFormField(
                                initialValue: description,
                                maxLength: 2000,
                                maxLines: 3,
                                decoration: const InputDecoration(
                                  labelText: '项目说明（仅本机）',
                                ),
                                onChanged: (v) => description = v,
                              ),
                              ListTile(
                                contentPadding: EdgeInsets.zero,
                                title: const Text('开始'),
                                trailing: Text(ymd(first)),
                                onTap: () => pick(true),
                              ),
                              ListTile(
                                contentPadding: EdgeInsets.zero,
                                title: const Text('结束'),
                                trailing: Text(ymd(last)),
                                onTap: () => pick(false),
                              ),
                              Wrap(
                                children: [
                                  for (final key in {
                                    'violet',
                                    'rose',
                                    'jade',
                                    'blueP',
                                    color,
                                  })
                                    IconButton(
                                      tooltip:
                                          const {
                                            'violet': '紫色',
                                            'rose': '玫红',
                                            'jade': '绿色',
                                            'blueP': '蓝色',
                                          }[key] ??
                                          key,
                                      onPressed:
                                          () => update(() => color = key),
                                      icon: Icon(
                                        key == color
                                            ? Icons.check_circle
                                            : Icons.circle,
                                        color: tone(key),
                                      ),
                                    ),
                                ],
                              ),
                              SwitchListTile.adaptive(
                                contentPadding: EdgeInsets.zero,
                                title: const Text('在日历显示项目线'),
                                value: visible,
                                onChanged: (v) => update(() => visible = v),
                              ),
                              if (error != null)
                                Text(
                                  error!,
                                  style: TextStyle(color: tone('rose')),
                                ),
                            ],
                          ),
                        ),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(ctx),
                    child: const Text('取消'),
                  ),
                  FilledButton(
                    onPressed: () {
                      if (!deleting && (name.trim().isEmpty || last < first)) {
                        update(() => error = '请输入项目名称并检查起止日期');
                        return;
                      }
                      Navigator.pop(ctx, true);
                    },
                    child: Text(deleting ? '确认删除' : '保存'),
                  ),
                ],
              );
            },
          ),
    );
    if (accepted != true || !mounted || !sameScope(scope)) return;
    if (before != jsonEncode(workspace)) {
      toast('项目已变化，请重新打开');
      return;
    }
    final edited =
        {
            ...project,
            'name': name.trim(),
            'start': first,
            'end': last,
            'visible': visible,
            'c': color,
          }
          ..remove('desc')
          ..remove('description');
    if (description.trim().isNotEmpty)
      edited['description'] = description.trim();
    final revised = [
      for (final p in projects)
        if (p['idx'] != id) p else if (!deleting) edited,
    ];
    final rows =
        deleting
            ? [
              for (final row in data)
                if (row['p'] == id) {...row, 'p': 0, 'group': 0} else row,
            ]
            : data;
    if (await _commitManual(rows, revisedProjects: revised)) {
      toast(deleting ? '已解除 $count 条关联，任务和日程均已保留' : '项目已更新');
    }
  }
}
