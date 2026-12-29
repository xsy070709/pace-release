part of 'main.dart';

// Dialog already removes its keyboard inset. Use the space left by the
// actual container so bottom sheets and desktop forms share one layout.
Widget _editorPanel({
  required Widget Function(BuildContext, StateSetter, BoxConstraints) builder,
}) => LayoutBuilder(
  builder:
      (_, bounds) => StatefulBuilder(
        builder: (context, refresh) => builder(context, refresh, bounds),
      ),
);

// Keep the native preview and calendar protocol's four-week upper bound.
// Zero is the existing explicit "off" preset, never a custom quantity.
const _reminderUnits = {1: '分钟', 60: '小时', 1440: '天'};
const _reminderPresets = [0, 15, 30, 60];

Future<int?> _customReminder(BuildContext context, int current) {
  var unit =
      current > 0 && current % 1440 == 0
          ? 1440
          : current > 0 && current % 60 == 0
          ? 60
          : 1;
  var input = current > 0 ? '${current ~/ unit}' : '';
  String? error;
  return showDialog<int>(
    context: context,
    builder:
        (dialog) => StatefulBuilder(
          builder: (context, refresh) {
            final limit = 40320 ~/ unit;
            final label = _reminderUnits[unit]!;
            void apply() {
              final text = input.trim();
              final amount =
                  RegExp(r'^[0-9]+$').hasMatch(text)
                      ? int.tryParse(text)
                      : null;
              if (amount == null || amount < 1 || amount > limit) {
                refresh(() => error = '请输入 1 至 $limit 的整数');
                return;
              }
              Navigator.pop(dialog, amount * unit);
            }

            return AlertDialog(
              scrollable: true,
              title: const Text('自定义提醒'),
              content: SizedBox(
                width: 300,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    TextFormField(
                      key: const ValueKey('reminder-amount'),
                      initialValue: input,
                      keyboardType: TextInputType.number,
                      textInputAction: TextInputAction.done,
                      decoration: InputDecoration(
                        labelText: '提前时长',
                        helperText: '最多 $limit $label',
                        errorText: error,
                        errorMaxLines: 3,
                      ),
                      onChanged: (value) {
                        input = value;
                        if (error != null) refresh(() => error = null);
                      },
                      onFieldSubmitted: (_) => apply(),
                    ),
                    const SizedBox(height: 8),
                    DropdownButton<int>(
                      key: const ValueKey('reminder-unit'),
                      value: unit,
                      isExpanded: true,
                      items: [
                        for (final entry in _reminderUnits.entries)
                          DropdownMenuItem(
                            value: entry.key,
                            child: Text(entry.value),
                          ),
                      ],
                      onChanged: (value) {
                        if (value == null) return;
                        refresh(() {
                          unit = value;
                          error = null;
                        });
                      },
                    ),
                  ],
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(dialog),
                  child: const Text('取消'),
                ),
                FilledButton(onPressed: apply, child: const Text('使用此时长')),
              ],
            );
          },
        ),
  );
}

extension EventEditor on PaceState {
  // A pointer can be released before a scope change rebuilds the panel.
  // Capture the actual row, since a scheduling proposal may be a copy of it.
  bool Function() _recordGuard(Obj item) {
    final session = activeScope;
    final id = item['id'];
    final original = id is int ? byId(id) : null;
    return () {
      if (!mounted || !sameScope(session)) return false;
      if (id is int && (original == null || !identical(byId(id), original))) {
        toast('事项已变化，请重新打开');
        return false;
      }
      return true;
    };
  }

  // A single change keeps its original recurrence slot even when moved across days.
  // An explicit series edit replaces the exceptions in the chosen range.
  List<Obj> _saveSchedule(Obj proposal, String scope) {
    final value = Obj.from(proposal)..remove('seriesDay');
    final prev = value['id'] == null ? null : byId(value['id'] as int);
    final staged = data.map(Obj.from).toList();
    var next = seq;
    final id = value['id'] as int? ?? ++next;
    final additions = <Obj>[];
    int slot(Obj item) => (item['seriesDay'] ?? item['d']) as int;
    if (scope == 'one' && prev != null) {
      if (value['d'] == null) {
        throw const FormatException('系列中的单次事项需保留日期');
      }
      staged.removeWhere((e) => e['id'] == id);
      additions.add({
        ...value,
        'series': prev['series'],
        'rep': prev['rep'],
        'until': prev['until'],
        if (slot(prev) != value['d']) 'seriesDay': slot(prev),
      });
    } else {
      var first = value['d'] as int?;
      var until = value['until'] as int? ?? 0;
      var shift = 0;
      final originals = <int, Obj>{};
      if (prev != null && prev['series'] != null) {
        final anchor = slot(prev);
        for (final item in staged.where((e) => e['series'] == prev['series'])) {
          if (scope == 'later' && slot(item) < anchor) {
            item['until'] = anchor - 1;
          } else {
            originals[slot(item)] = item;
          }
        }
        staged.removeWhere(
          (e) =>
              e['series'] == prev['series'] &&
              (scope != 'later' || slot(e) >= anchor),
        );
        if (first != null && value['rep'] != null) {
          // A title/time-only edit of a moved exception uses the original date.
          shift = first == prev['d'] ? 0 : first - anchor;
          first = originals.keys.reduce(math.min) + shift;
          if (until == prev['until']) until += shift;
          value['until'] = until;
        }
      } else if (prev != null) {
        staged.removeWhere((e) => e['id'] == id);
      }
      final series = value['rep'] == null ? null : ++next;
      if (series == null || first == null) {
        additions.add({...value, 'id': id, 'series': null});
      } else {
        if (until < first ||
            (until == first && prev?['series'] == null) ||
            until > num(yr(first) + 1, mo(first), dt(first))) {
          throw const FormatException('请检查重复结束日期，跨度最长一年');
        }
        for (var i = 0; i <= 366; i++) {
          final current =
              value['rep'] == '每月'
                  ? num(yr(first), mo(first) + i, dt(first))
                  : first + i * (value['rep'] == '每天' ? 1 : 7);
          if (current > until) break;
          if (value['rep'] == '每月' && dt(current) != dt(first)) continue;
          final old = originals[current - shift];
          final keepDue =
              old != null &&
              value['task'] == true &&
              old['task'] == true &&
              value['due'] == prev?['due'];
          additions.add({
            ...onDay(value, current),
            'id': old?['id'] ?? (i == 0 ? id : ++next),
            'series': series,
            'due':
                keepDue
                    ? old['due']
                    : (value['due'] as int? ?? 0) == 0
                    ? 0
                    : (value['due'] as int) +
                        (current - (value['d'] as int)) * 1440,
          });
        }
      }
    }
    for (final item in additions) {
      if (overflow(item, staged)) {
        throw FormatException('${md(item["d"] as int)} 已有两项并列日程，本次未保存');
      }
      staged.add(item);
    }
    snapshot();
    data = staged;
    seq = next;
    return additions;
  }

  Future<void> confirmSeries(Obj after) async {
    final prev = byId(after['id'] as int);
    if (prev == null || prev['series'] == null) return;
    final current = _recordGuard(prev);
    final scope = await showPanel<String>(
      context: context,
      backgroundColor: _workspaceColors.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder:
          (c) => SafeArea(
            child: Padding(
              padding: const EdgeInsets.all(20),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    '应用到哪些日程？',
                    style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700),
                  ),
                  for (final row in [
                    ['仅此次', 'one'],
                    ['此次及以后', 'later'],
                    ['整个系列', 'all'],
                  ])
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      title: Text(row[0]),
                      onTap: () => Navigator.pop(c, row[1]),
                    ),
                ],
              ),
            ),
          ),
    );
    if (scope == null || !current()) return;
    final List<Obj> additions;
    try {
      additions = _saveSchedule(after, scope);
    } on FormatException catch (err) {
      toast(err.message);
      return;
    }
    day = after['d'] as int;
    selected =
        additions.firstWhere(
              (e) => e['d'] == day,
              orElse: () => additions.first,
            )['id']
            as int;
    ghost = queue = null;
    changed();
    toast('${wk(day)} ${span(after)}', true);
  }

  void detail(Obj event) {
    final current = _recordGuard(event);
    final project = proj((event['p'] as int?) ?? 0);
    final clashes = data.where(
      (e) => e['id'] != event['id'] && timedOverlapMinutes(e, event) > 0,
    );
    Widget row(IconData icon, String text) => Container(
      padding: const EdgeInsets.symmetric(vertical: 13),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: _workspaceColors.border)),
      ),
      child: Row(
        children: [
          Icon(icon, size: 18, color: _workspaceColors.secondary),
          const SizedBox(width: 12),
          Expanded(child: Text(text, style: const TextStyle(fontSize: 14))),
        ],
      ),
    );
    showPanel<void>(
      context: context,
      backgroundColor: _workspaceColors.surface,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder:
          (sheetContext) => SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(19, 10, 19, 26),
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (!wide)
                      Center(
                        child: Container(
                          width: 36,
                          height: 4,
                          decoration: BoxDecoration(
                            color: _workspaceColors.border,
                            borderRadius: BorderRadius.circular(4),
                          ),
                        ),
                      ),
                    const SizedBox(height: 12),
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            '${event['t']}',
                            style: const TextStyle(
                              fontSize: 20,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                        IconButton(
                          onPressed: () => Navigator.pop(sheetContext),
                          icon: const Icon(Icons.close, size: 18),
                        ),
                      ],
                    ),
                    if (event['d'] != null)
                      row(
                        Icons.access_time,
                        '${md(event['d'] as int)} ${wk(event['d'] as int)}　${span(event)}',
                      )
                    else
                      row(Icons.inbox_outlined, '待安排'),
                    if ((event['due'] as int? ?? 0) != 0)
                      row(
                        Icons.outlined_flag,
                        '${dueText(event)} 截止　·　重要性 ${event['priority'] ?? 3} 级',
                      ),
                    if (event['task'] == true && (event['due'] ?? 0) != 0)
                      Padding(
                        padding: const EdgeInsets.only(left: 28),
                        child: _deadlineText(event),
                      ),
                    if (project != null)
                      row(
                        Icons.folder_outlined,
                        '${project['name']}${event['task'] == true && (project['groups'] as List).length > (event['group'] as int? ?? 0) ? ' / ${(project['groups'] as List)[event['group'] as int? ?? 0]}' : ''}',
                      ),
                    if ((event['loc'] as String? ?? '').isNotEmpty)
                      row(Icons.place_outlined, event['loc'] as String),
                    if ((event['remark'] as String? ?? '').isNotEmpty)
                      row(Icons.notes, event['remark'] as String),
                    if (event['rep'] != null)
                      row(
                        Icons.event_repeat,
                        '${event['rep']}重复至 ${md(event['until'] as int)}',
                      ),
                    for (final c in clashes)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 8),
                        child: Text(
                          '与「${c['t']}」重叠 ${timedOverlapMinutes(c, event)} 分钟',
                          style: const TextStyle(color: Color(0xffd34753)),
                        ),
                      ),
                    if (event['task'] == true)
                      TextButton.icon(
                        onPressed: () {
                          if (!current()) return;
                          Navigator.pop(sheetContext);
                          toggle(event);
                        },
                        icon: Icon(
                          event['done'] == true
                              ? Icons.check_circle_outline
                              : Icons.circle_outlined,
                        ),
                        label: Text(event['done'] == true ? '已完成' : '标为完成'),
                      ),
                    const SizedBox(height: 10),
                    Row(
                      children: [
                        _deleteButton(event, sheetContext, current),
                        Expanded(
                          child: OutlinedButton(
                            onPressed: () {
                              if (!current()) return;
                              Navigator.pop(sheetContext);
                              if (event['d'] == null) {
                                go(2, day);
                                queue = event;
                                changed();
                                toast('请选择空档');
                              } else {
                                openNotes(event['id'] as int);
                              }
                            },
                            child: Text(event['d'] == null ? '排入日程' : '记笔记'),
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: FilledButton(
                            onPressed: () {
                              if (!current()) return;
                              Navigator.pop(sheetContext);
                              edit(event);
                            },
                            child: const Text('编辑'),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
    );
  }

  void edit(Obj original) {
    final canEdit = _recordGuard(original);
    final source = Map<String, dynamic>.from(original);
    final title = TextEditingController(text: source['t'] as String? ?? '');
    final startText = TextEditingController(
      text: hm(source['s'] as int? ?? 540),
    );
    final endText = TextEditingController(
      text: hm((source['e'] as int? ?? 600) % 1440),
    );
    final location = TextEditingController(
      text: source['loc'] as String? ?? '',
    );
    final remark = TextEditingController(
      text: source['remark'] as String? ?? '',
    );
    var plan = source['d'] != null;
    var task = source['task'] == true;
    var date = source['d'] as int? ?? day;
    var allDay = isAllDay(source);
    var finish =
        allDay ? lastDay(source) : date + (source['e'] as int? ?? 0) ~/ 1440;
    var due = source['due'] as int? ?? 0;
    var endDate = source['until'] as int? ?? 0;
    if (endDate == 0) endDate = date + 28;
    var priority = source['priority'] as int? ?? 3;
    var project = source['p'] as int? ?? 0;
    var group = source['group'] as int? ?? 0;
    var reminder = source['rem'] as int? ?? 15;
    var repeat = source['rep'] as String? ?? '不重复';
    var repeatOpen = repeat != '不重复', detailOpen = false;
    var error = '';

    int? parseTime(String value) {
      final m = RegExp(
        r'^(\d{1,2})(?::?(\d{2}))?$',
      ).firstMatch(value.trim().replaceAll('：', ':'));
      if (m == null) return null;
      final hour = int.parse(m[1]!);
      final minute = int.tryParse(m[2] ?? '0') ?? 0;
      return hour > 23 || minute > 59 ? null : hour * 60 + minute;
    }

    Future<int?> pickDay(int value) async {
      final current = DateTime.tryParse(ymd(value)) ?? DateTime.now();
      final result = await showDatePicker(
        context: context,
        initialDate: current,
        firstDate: DateTime(math.min(1900, current.year)),
        lastDate: DateTime(math.max(2100, current.year), 12, 31),
        locale: const Locale('zh', 'CN'),
      );
      if (result == null) return null;
      return num(result.year, result.month - 1, result.day);
    }

    Future<int?> pickDue(int value) async {
      final current = value == 0 ? date * 1440 + 1080 : value;
      final d = await pickDay(minuteDay(current));
      if (d == null || !mounted || !canEdit()) return null;
      final t = await showTimePicker(
        context: context,
        initialTime: TimeOfDay(
          hour: (current % 1440) ~/ 60,
          minute: current % 60,
        ),
      );
      return t == null ? null : d * 1440 + t.hour * 60 + t.minute;
    }

    Future<void> save(
      Obj value,
      String scope,
      BuildContext sheetContext,
      void Function(void Function()) refresh,
    ) async {
      final List<Obj> additions;
      try {
        additions = _saveSchedule(value, scope);
      } on FormatException catch (err) {
        refresh(() => error = err.message);
        return;
      }
      ghost = queue = null;
      if (value['d'] != null) day = value['d'] as int;
      if (value['d'] == null && (page == 0 || page == 2)) page = 1;
      if (value['d'] != null &&
          (page == 2 || page == 1 || (value['task'] != true && page == 3))) {
        page = 0;
        v = 3;
      }
      if (page == 0 && (v == 2 || v == 3))
        selected =
            additions.firstWhere(
                  (e) => e['d'] == day,
                  orElse: () => additions.first,
                )['id']
                as int;
      if (sheetContext.mounted) Navigator.pop(sheetContext);
      changed();
      if (value['d'] == null &&
          original['id'] != null &&
          original['task'] == true) {
        toast('已更新任务', true);
        return;
      }
      toast(
        value['d'] == null
            ? '已加入任务列表'
            : additions.first['series'] != null
            ? '已保存重复日程'
            : '已保存 · ${span(value)}',
        true,
      );
    }

    showPanel<void>(
      context: context,
      backgroundColor: _workspaceColors.surface,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder:
          (sheetContext) => _editorPanel(
            builder: (context, refresh, bounds) {
              Widget label(String text, Widget child) => Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      text,
                      style: TextStyle(
                        fontSize: 12,
                        color: _workspaceColors.secondary,
                      ),
                    ),
                    const SizedBox(height: 6),
                    child,
                  ],
                ),
              );
              Widget field(
                TextEditingController controller,
                String hint, {
                int maxLines = 1,
              }) => TextField(
                controller: controller,
                maxLines: maxLines,
                style: const TextStyle(fontSize: 14),
                decoration: InputDecoration(
                  hintText: hint,
                  isDense: true,
                  filled: true,
                  fillColor: _workspaceColors.inset,
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 12,
                  ),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(9),
                    borderSide: BorderSide.none,
                  ),
                ),
              );
              Widget chooser(String value, VoidCallback action) => InkWell(
                onTap: action,
                child: Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 12,
                  ),
                  decoration: BoxDecoration(
                    color: _workspaceColors.inset,
                    borderRadius: BorderRadius.circular(9),
                  ),
                  child: Text(value, style: const TextStyle(fontSize: 14)),
                ),
              );
              Widget selection<T>(
                T value,
                List<DropdownMenuItem<T>> choices,
                void Function(T?) change,
              ) => DropdownButtonFormField<T>(
                value: value,
                isDense: true,
                items: choices,
                onChanged: change,
                decoration: InputDecoration(
                  isDense: true,
                  filled: true,
                  fillColor: _workspaceColors.inset,
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 10,
                  ),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(9),
                    borderSide: BorderSide.none,
                  ),
                ),
              );
              Future<void> submit() async {
                if (!canEdit()) return;
                final s = parseTime(startText.text),
                    endTime = parseTime(endText.text);
                final e =
                    endTime == null ? null : (finish - date) * 1440 + endTime;
                if (title.text.trim().isEmpty) {
                  refresh(() => error = '请填写标题');
                  return;
                }
                if (plan && finish < date) {
                  refresh(() => error = '结束日期不能早于开始日期');
                  return;
                }
                if (plan && !allDay && (s == null || e == null || e - s < 15)) {
                  refresh(() => error = '请检查日期和时间，日程至少 15 分钟');
                  return;
                }
                if (plan &&
                    source['series'] == null &&
                    repeat != '不重复' &&
                    (endDate <= date ||
                        endDate > num(yr(date) + 1, mo(date), dt(date)))) {
                  refresh(() => error = '重复结束日期须晚于开始日期，跨度最长一年');
                  return;
                }
                final value = <String, dynamic>{
                  ...source,
                  't': title.text.trim(),
                  'd': plan ? date : null,
                  'short':
                      title.text.trim() == source['t'] &&
                              (source['short'] as String? ?? '').isNotEmpty
                          ? source['short']
                          : String.fromCharCodes(
                            title.text.trim().runes.take(2),
                          ),
                  'priority': priority,
                  'p': project,
                  'group': group,
                  'rem': reminder,
                  'loc': location.text.trim(),
                  'remark': remark.text,
                  'task': task,
                  'due': task ? due : 0,
                  'rep': plan && repeat != '不重复' ? repeat : null,
                  'until': plan && repeat != '不重复' ? endDate : 0,
                  'done': task && source['done'] == true,
                };
                if (plan && allDay) {
                  value
                    ..remove('s')
                    ..remove('e')
                    ..addAll({'all_day': true, 'endDay': finish + 1});
                } else {
                  value
                    ..remove('all_day')
                    ..remove('endDay')
                    ..addAll({'s': s ?? 0, 'e': e ?? 0});
                }
                if (plan && source['series'] == null && overflow(value)) {
                  refresh(() => error = '这个时段已经有两项并行日程，请调整时间');
                  return;
                }
                var scope = '';
                if (source['series'] != null) {
                  final choice = await showPanel<String>(
                    context: context,
                    backgroundColor: _workspaceColors.surface,
                    shape: const RoundedRectangleBorder(
                      borderRadius: BorderRadius.vertical(
                        top: Radius.circular(24),
                      ),
                    ),
                    builder:
                        (c) => SafeArea(
                          child: Padding(
                            padding: const EdgeInsets.all(20),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                const Text(
                                  '应用到哪些日程？',
                                  style: TextStyle(
                                    fontSize: 20,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                                for (final row in [
                                  ['仅此次', 'one'],
                                  ['此次及以后', 'later'],
                                  ['整个系列', 'all'],
                                ])
                                  ListTile(
                                    contentPadding: EdgeInsets.zero,
                                    title: Text(row[0]),
                                    onTap: () => Navigator.pop(c, row[1]),
                                  ),
                              ],
                            ),
                          ),
                        ),
                  );
                  if (choice == null || !canEdit()) return;
                  scope = choice;
                }
                if (sheetContext.mounted && context.mounted)
                  await save(value, scope, sheetContext, refresh);
              }

              final keyboard = MediaQuery.viewInsetsOf(context).bottom;
              final compact = bounds.maxHeight - keyboard < 220;
              final actions = [
                OutlinedButton(
                  onPressed: () => Navigator.pop(sheetContext),
                  child: const Text('取消'),
                ),
                FilledButton(onPressed: submit, child: const Text('保存')),
              ];
              return SafeArea(
                child: Padding(
                  padding: EdgeInsets.fromLTRB(
                    19,
                    compact ? 0 : 10,
                    19,
                    compact
                        ? keyboard
                        : keyboard > 0
                        ? keyboard + 6
                        : 20,
                  ),
                  child: FractionallySizedBox(
                    heightFactor: compact ? 1 : .94,
                    child: Column(
                      children: [
                        if (!wide && !compact)
                          Container(
                            width: 36,
                            height: 4,
                            decoration: BoxDecoration(
                              color: _workspaceColors.border,
                              borderRadius: BorderRadius.circular(4),
                            ),
                          ),
                        if (!compact) const SizedBox(height: 10),
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                source['id'] != null
                                    ? '编辑事项'
                                    : plan
                                    ? '新建日程'
                                    : '新建任务',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: 20,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                            if (source['id'] != null)
                              _deleteButton(source, sheetContext, canEdit),
                            if (compact) ...[
                              actions.first,
                              const SizedBox(width: 8),
                              actions.last,
                            ] else
                              IconButton(
                                onPressed: () => Navigator.pop(sheetContext),
                                icon: const Icon(Icons.close, size: 18),
                              ),
                          ],
                        ),
                        Expanded(
                          child: ListView(
                            children: [
                              field(title, '标题'),
                              Wrap(
                                spacing: 12,
                                children: [
                                  Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Checkbox(
                                        value: plan,
                                        onChanged:
                                            (x) => refresh(() {
                                              plan = x!;
                                              if (!plan && !task) task = true;
                                            }),
                                      ),
                                      const Text('日程'),
                                    ],
                                  ),
                                  Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Checkbox(
                                        value: task,
                                        onChanged:
                                            (x) => refresh(() {
                                              task = x!;
                                              if (!task && !plan) plan = true;
                                              if (task && due == 0)
                                                due = date * 1440 + 1080;
                                            }),
                                      ),
                                      const Text('任务'),
                                    ],
                                  ),
                                  if (plan)
                                    Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Checkbox(
                                          key: const ValueKey('event-all-day'),
                                          value: allDay,
                                          onChanged:
                                              (value) => refresh(
                                                () => allDay = value!,
                                              ),
                                        ),
                                        const Text('全天'),
                                      ],
                                    ),
                                ],
                              ),
                              if (plan) ...[
                                Row(
                                  children: [
                                    Expanded(
                                      child: label(
                                        '开始日期',
                                        chooser(ymd(date), () async {
                                          final value = await pickDay(date);
                                          if (value != null && context.mounted)
                                            refresh(() {
                                              finish += value - date;
                                              date = value;
                                              if (repeat == '不重复')
                                                endDate = date + 28;
                                            });
                                        }),
                                      ),
                                    ),
                                    const SizedBox(width: 10),
                                    Expanded(
                                      child: label(
                                        allDay ? '结束日期（含）' : '结束日期',
                                        chooser(ymd(finish), () async {
                                          final value = await pickDay(finish);
                                          if (value != null && context.mounted)
                                            refresh(() => finish = value);
                                        }),
                                      ),
                                    ),
                                  ],
                                ),
                                if (!allDay)
                                  Row(
                                    children: [
                                      Expanded(
                                        child: label(
                                          '开始',
                                          field(startText, '开始'),
                                        ),
                                      ),
                                      const SizedBox(width: 10),
                                      Expanded(
                                        child: label(
                                          '结束',
                                          field(endText, '结束'),
                                        ),
                                      ),
                                    ],
                                  ),
                                if (!allDay)
                                  Wrap(
                                    spacing: 6,
                                    children:
                                        [15, 30, 45, 60, 90]
                                            .map(
                                              (n) => OutlinedButton(
                                                onPressed: () {
                                                  final s = parseTime(
                                                    startText.text,
                                                  );
                                                  if (s != null)
                                                    refresh(() {
                                                      finish =
                                                          date +
                                                          (s + n) ~/ 1440;
                                                      endText.text = hm(
                                                        (s + n) % 1440,
                                                      );
                                                    });
                                                },
                                                style: OutlinedButton.styleFrom(
                                                  padding:
                                                      const EdgeInsets.symmetric(
                                                        horizontal: 9,
                                                      ),
                                                  minimumSize: const Size(
                                                    0,
                                                    32,
                                                  ),
                                                ),
                                                child: Text(
                                                  '$n 分钟',
                                                  style: const TextStyle(
                                                    fontSize: 12,
                                                  ),
                                                ),
                                              ),
                                            )
                                            .toList(),
                                  ),
                              ],
                              if (task)
                                label(
                                  '截止时间',
                                  chooser(
                                    due == 0
                                        ? '选择截止时间'
                                        : '${ymd(minuteDay(due))} ${hm(due % 1440)}',
                                    () async {
                                      final value = await pickDue(due);
                                      if (value != null && context.mounted)
                                        refresh(() => due = value);
                                    },
                                  ),
                                ),
                              label(
                                '重要性',
                                selection<int>(
                                  priority,
                                  List.generate(
                                    5,
                                    (i) => DropdownMenuItem(
                                      value: i + 1,
                                      child: Text(
                                        '${i + 1} 级${i == 2 ? ' · 一般' : ''}',
                                        style: const TextStyle(fontSize: 14),
                                      ),
                                    ),
                                  ),
                                  (x) => refresh(() => priority = x!),
                                ),
                              ),
                              label(
                                '所属项目',
                                selection<int>(
                                  project,
                                  [
                                    const DropdownMenuItem(
                                      value: 0,
                                      child: Text('无项目'),
                                    ),
                                    ...projects.map(
                                      (p) => DropdownMenuItem(
                                        value: p['idx'] as int,
                                        child: Text('${p['name']}'),
                                      ),
                                    ),
                                  ],
                                  (x) => refresh(() {
                                    project = x!;
                                    group = 0;
                                  }),
                                ),
                              ),
                              if (task &&
                                  proj(project) != null &&
                                  (proj(project)!['groups'] as List).isNotEmpty)
                                label(
                                  '子项目',
                                  selection<int>(
                                    group,
                                    List.generate(
                                      (proj(project)!['groups'] as List).length,
                                      (i) => DropdownMenuItem(
                                        value: i,
                                        child: Text(
                                          '${(proj(project)!['groups'] as List)[i]}',
                                        ),
                                      ),
                                    ),
                                    (x) => refresh(() => group = x!),
                                  ),
                                ),
                              InkWell(
                                onTap:
                                    () =>
                                        refresh(() => repeatOpen = !repeatOpen),
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(
                                    vertical: 12,
                                  ),
                                  child: Row(
                                    children: [
                                      Icon(
                                        repeatOpen
                                            ? Icons.arrow_drop_down
                                            : Icons.arrow_right,
                                      ),
                                      const Text('重复与提醒'),
                                    ],
                                  ),
                                ),
                              ),
                              if (repeatOpen) ...[
                                label(
                                  '提醒',
                                  Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.stretch,
                                    children: [
                                      KeyedSubtree(
                                        key: ValueKey(
                                          'reminder-value-$reminder',
                                        ),
                                        child: selection<int>(reminder, [
                                          for (final x in {
                                            ..._reminderPresets,
                                            reminder,
                                          })
                                            DropdownMenuItem(
                                              value: x,
                                              child: Text(
                                                x == 0 ? '不提醒' : '提前 $x 分钟',
                                                overflow: TextOverflow.ellipsis,
                                              ),
                                            ),
                                        ], (x) => refresh(() => reminder = x!)),
                                      ),
                                      Align(
                                        alignment: Alignment.centerLeft,
                                        child: TextButton.icon(
                                          key: const ValueKey(
                                            'reminder-custom',
                                          ),
                                          onPressed: () async {
                                            final minutes =
                                                await _customReminder(
                                                  context,
                                                  reminder,
                                                );
                                            if (minutes != null &&
                                                context.mounted) {
                                              refresh(() => reminder = minutes);
                                            }
                                          },
                                          icon: const Icon(
                                            Icons.tune,
                                            size: 18,
                                          ),
                                          label: const Text('自定义提醒'),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                if (plan)
                                  label(
                                    '重复',
                                    selection<String>(
                                      repeat,
                                      ['不重复', '每天', '每周', '每月']
                                          .map(
                                            (x) => DropdownMenuItem(
                                              value: x,
                                              child: Text(x),
                                            ),
                                          )
                                          .toList(),
                                      (x) => refresh(() => repeat = x!),
                                    ),
                                  ),
                                if (plan && repeat != '不重复')
                                  label(
                                    '重复至',
                                    chooser(ymd(endDate), () async {
                                      final value = await pickDay(endDate);
                                      if (value != null && context.mounted)
                                        refresh(() => endDate = value);
                                    }),
                                  ),
                              ],
                              InkWell(
                                onTap:
                                    () =>
                                        refresh(() => detailOpen = !detailOpen),
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(
                                    vertical: 12,
                                  ),
                                  child: Row(
                                    children: [
                                      Icon(
                                        detailOpen
                                            ? Icons.arrow_drop_down
                                            : Icons.arrow_right,
                                      ),
                                      const Text('地点与详情'),
                                    ],
                                  ),
                                ),
                              ),
                              if (detailOpen) ...[
                                label('地点', field(location, '添加地点')),
                                field(remark, '添加详情', maxLines: 3),
                              ],
                            ],
                          ),
                        ),
                        if (error.isNotEmpty)
                          ConstrainedBox(
                            constraints: const BoxConstraints(maxHeight: 52),
                            child: SingleChildScrollView(
                              child: Text(
                                error,
                                style: const TextStyle(
                                  color: Color(0xffd34753),
                                ),
                              ),
                            ),
                          ),
                        if (!compact) ...[
                          const SizedBox(height: 8),
                          Row(
                            children: [
                              Expanded(child: actions.first),
                              const SizedBox(width: 10),
                              Expanded(child: actions.last),
                            ],
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              );
            },
          ),
    );
  }
}
