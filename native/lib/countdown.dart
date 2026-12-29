part of 'main.dart';

extension CountdownViews on PaceState {
  List<Obj> get _orderedCountdowns {
    final result = List<Obj>.from(countdowns);
    result.sort((a, b) {
      final ad = (a['day'] as int) - today;
      final bd = (b['day'] as int) - today;
      if ((ad >= 0) != (bd >= 0)) return ad >= 0 ? -1 : 1;
      return ad >= 0 ? ad.compareTo(bd) : bd.compareTo(ad);
    });
    return result;
  }

  String _countdownLabel(int target) {
    final remaining = target - today;
    if (remaining == 0) return '就是今天';
    return remaining > 0 ? '$remaining 天后' : '已过 ${-remaining} 天';
  }

  Future<void> _editCountdown([Obj? item]) async {
    final scope = activeScope;
    bool current() =>
        mounted &&
        sameScope(scope) &&
        (item == null || countdowns.contains(item));
    var name = item?['title'] as String? ?? '';
    final initial = item?['day'] as int? ?? today;
    var chosen = DateTime(yr(initial), mo(initial) + 1, dt(initial));
    await showPanel<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder:
          (ctx) => StatefulBuilder(
            builder:
                (ctx, refresh) => SafeArea(
                  child: Padding(
                    padding: EdgeInsets.fromLTRB(
                      24,
                      20,
                      24,
                      MediaQuery.viewInsetsOf(ctx).bottom + 24,
                    ),
                    child: SingleChildScrollView(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            item == null ? '新建倒数日' : '编辑倒数日',
                            style: const TextStyle(
                              fontSize: 20,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          const SizedBox(height: 12),
                          TextFormField(
                            initialValue: name,
                            onChanged: (value) => name = value,
                            autofocus: true,
                            maxLength: 40,
                            decoration: const InputDecoration(
                              labelText: '名称',
                              hintText: '例如 旅行出发',
                            ),
                          ),
                          ListTile(
                            contentPadding: EdgeInsets.zero,
                            title: const Text('日期'),
                            trailing: Text(
                              '${chosen.year}-${pad(chosen.month)}-${pad(chosen.day)}  ›',
                            ),
                            onTap: () async {
                              final value = await showDatePicker(
                                context: ctx,
                                initialDate: chosen,
                                firstDate: DateTime(1900),
                                lastDate: DateTime(2100, 12, 31),
                              );
                              if (value != null && ctx.mounted && current())
                                refresh(() => chosen = value);
                            },
                          ),
                          const SizedBox(height: 12),
                          Row(
                            children: [
                              if (item != null)
                                TextButton(
                                  onPressed: () {
                                    if (!current()) return;
                                    countdowns.remove(item);
                                    Navigator.pop(ctx);
                                    changed();
                                  },
                                  child: const Text(
                                    '删除',
                                    style: TextStyle(color: Color(0xffb43b3b)),
                                  ),
                                ),
                              const Spacer(),
                              TextButton(
                                onPressed: () => Navigator.pop(ctx),
                                child: const Text('取消'),
                              ),
                              const SizedBox(width: 8),
                              FilledButton(
                                onPressed: () {
                                  if (!current()) return;
                                  final title = name.trim();
                                  if (title.isEmpty) {
                                    toast('请输入倒数日名称');
                                    return;
                                  }
                                  final value = {
                                    'title': title,
                                    'day': num(
                                      chosen.year,
                                      chosen.month - 1,
                                      chosen.day,
                                    ),
                                  };
                                  if (item == null) {
                                    countdowns.add({...value, 'id': ++seq});
                                  } else {
                                    item.addAll(value);
                                  }
                                  Navigator.pop(ctx);
                                  changed();
                                },
                                child: const Text('保存'),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
          ),
    );
  }

  Widget countdownCard() {
    final ordered = _orderedCountdowns;
    final item = ordered.isEmpty ? null : ordered.first;
    final target = item?['day'] as int?;
    final remaining = target == null ? null : target - today;
    return Material(
      color: Colors.transparent,
      child: InkWell(
        borderRadius: BorderRadius.circular(_WorkspacePalette.cardRadius),
        onTap: () => showPage(6),
        child: Ink(
          padding: const EdgeInsets.all(24),
          decoration: BoxDecoration(
            color: _workspaceColors.surface,
            borderRadius: BorderRadius.circular(_WorkspacePalette.cardRadius),
            border: Border.all(color: _workspaceColors.border),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      item?['title'] as String? ?? '倒数日',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: _workspaceColors.secondary,
                        fontSize: 15,
                      ),
                    ),
                  ),
                  if (target != null)
                    Text(
                      ymd(target),
                      style: TextStyle(
                        color: _workspaceColors.secondary,
                        fontSize: 13,
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 18),
              if (remaining == null)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 15),
                  child: Text('记录值得期待的日子', style: TextStyle(fontSize: 18)),
                )
              else if (remaining == 0)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 12),
                  child: Text(
                    '就是今天',
                    style: TextStyle(fontSize: 32, fontWeight: FontWeight.w400),
                  ),
                )
              else
                Row(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Text(
                      '${remaining.abs()}',
                      style: TextStyle(
                        fontSize: 62,
                        height: 1,
                        fontWeight: FontWeight.w300,
                        color: _workspaceColors.text,
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.only(bottom: 6, left: 5),
                      child: Text(
                        remaining > 0 ? '天后' : '天前',
                        style: TextStyle(
                          color: _workspaceColors.secondary,
                          fontSize: 16,
                        ),
                      ),
                    ),
                  ],
                ),
              const SizedBox(height: 18),
              Text(
                item == null ? '添加倒数日 →' : '全部倒数日 →',
                style: TextStyle(
                  color: _workspaceColors.secondary,
                  fontSize: 14,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget countdownPage() {
    return Scaffold(
      backgroundColor: _workspaceColors.canvas,
      appBar: AppBar(
        backgroundColor: _workspaceColors.canvas,
        leading: IconButton(
          onPressed: () => showPage(5),
          icon: const Icon(Icons.arrow_back),
          tooltip: '返回概览',
        ),
        title: const Text('倒数日'),
        actions: [
          IconButton(
            onPressed: _editCountdown,
            icon: const Icon(Icons.add),
            tooltip: '新建倒数日',
          ),
          const SizedBox(width: 12),
        ],
      ),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 850),
          child: DefaultTabController(
            key: _deadlineRequest,
            initialIndex: _deadlineRequest == null ? 0 : 1,
            length: 2,
            child: Column(
              children: [
                const TabBar(tabs: [Tab(text: '倒数日'), Tab(text: '截止日期')]),
                Expanded(
                  child: TabBarView(
                    children: [_manualList(), _Deadlines(owner: this)],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _manualList() {
    final ordered = _orderedCountdowns;
    return ordered.isEmpty
        ? Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.hourglass_empty_rounded,
                size: 42,
                color: _workspaceColors.secondary,
              ),
              const SizedBox(height: 16),
              const Text('还没有倒数日', style: TextStyle(fontSize: 18)),
              const SizedBox(height: 8),
              Text(
                '记录你期待的重要日子',
                style: TextStyle(color: _workspaceColors.secondary),
              ),
              const SizedBox(height: 16),
              FilledButton.icon(
                onPressed: _editCountdown,
                icon: const Icon(Icons.add),
                label: const Text('新建倒数日'),
              ),
            ],
          ),
        )
        : ListView.separated(
          padding: const EdgeInsets.all(20),
          itemCount: ordered.length,
          separatorBuilder: (_, _) => const SizedBox(height: 10),
          itemBuilder: (ctx, index) {
            final item = ordered[index];
            final target = item['day'] as int;
            return Card(
              key: _rowKey(item),
              margin: EdgeInsets.zero,
              color: _workspaceColors.surface,
              elevation: 0,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(18),
                side: BorderSide(color: _workspaceColors.border),
              ),
              child: ListTile(
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 20,
                  vertical: 8,
                ),
                title: Text(
                  item['title'] as String,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                subtitle: Text(ymd(target)),
                trailing: Text(
                  _countdownLabel(target),
                  style: const TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                onTap: _pageAction(() => _editCountdown(item), countdown: item),
              ),
            );
          },
        );
  }

  List<Obj> deadlines({bool completed = false}) {
    return data
        .where(
          (e) =>
              e['task'] == true &&
              (e['due'] ?? 0) != 0 &&
              (e['done'] == true) == completed,
        )
        .toList()
      ..sort((a, b) {
        final byTime = (a['due'] as int).compareTo(b['due']);
        return byTime != 0 ? byTime : (a['id'] as int).compareTo(b['id']);
      });
  }

  String deadlineLabel(Obj task) => _deadline(task, currentTime).label;

  Widget _deadlineText(Obj task, {bool compact = false}) {
    if (task['task'] != true || (task['due'] ?? 0) == 0) {
      return const SizedBox.shrink();
    }
    return ListenableBuilder(
      listenable: _deadlineClock,
      builder: (_, _) {
        final status = _deadline(
          task,
          currentTime,
          normal: _workspaceColors.secondary,
          palette: _workspaceColors,
        );
        final text = Text(
          compact
              ? "${task['priority'] ?? 3}级 · ${status.label}"
              : status.label,
          style: TextStyle(
            color: status.color,
            fontSize: compact ? 11 : 13,
            fontWeight: FontWeight.w600,
          ),
        );
        return compact
            ? FittedBox(
              alignment: Alignment.centerLeft,
              fit: BoxFit.scaleDown,
              child: text,
            )
            : text;
      },
    );
  }
}

// Task deadlines are local calendar minutes. Construct the local wall time
// first so a daylight-saving change does not add a fictitious hour.
({String label, Color color}) _deadline(
  Obj task,
  DateTime now, {
  Color normal = muted,
  _WorkspacePalette? palette,
}) {
  if (task['done'] == true)
    return (
      label: '已完成',
      color: palette?.dark == true ? const Color(0xff8bd8bb) : tone('jade'),
    );
  final int due = task['due'];
  final day = date((due / 1440).floor());
  final target = DateTime(day.year, day.month, day.day, 0, due % 1440);
  final seconds =
      target.millisecondsSinceEpoch ~/ 1000 -
      now.millisecondsSinceEpoch ~/ 1000;
  if (seconds == 0) return (label: '到期', color: palette?.error ?? tone('rose'));
  final overdue = seconds < 0;
  final span = Duration(seconds: seconds.abs());
  final days = span.inDays;
  final hours = span.inHours % 24;
  final minutes = span.inMinutes % 60;
  final String value;
  final Color color;
  if (span > const Duration(days: 7)) {
    value = '$days 天';
    color = normal;
  } else if (days > 0) {
    value = '$days 天' + (hours == 0 ? '' : ' $hours 小时');
    color = palette?.blue ?? accent;
  } else if (hours > 0) {
    value = '$hours 小时' + (minutes == 0 ? '' : ' $minutes 分钟');
    color = palette?.warning ?? tone('amber');
  } else {
    value = minutes > 0 ? '$minutes 分钟' : '${span.inSeconds} 秒';
    color = palette?.error ?? tone('rose');
  }
  return (
    label: overdue ? '已逾期 $value' : '还剩 $value',
    color: overdue ? (palette?.error ?? const Color(0xffa52732)) : color,
  );
}

class _Deadlines extends StatefulWidget {
  const _Deadlines({required this.owner});
  final PaceState owner;
  @override
  State<_Deadlines> createState() => _DeadlinesState();
}

class _DeadlinesState extends State<_Deadlines> {
  bool completed = false;

  @override
  Widget build(BuildContext context) {
    final app = widget.owner;
    final rows = app.deadlines(completed: completed);
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
          child: Row(
            children: [
              for (final status in [false, true])
                Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: ChoiceChip(
                    label: Text(status ? '已完成' : '未完成'),
                    selected: completed == status,
                    onSelected: (_) => setState(() => completed = status),
                  ),
                ),
            ],
          ),
        ),
        Expanded(
          child:
              rows.isEmpty
                  ? Center(
                    child: Text(
                      completed ? '暂无已完成的截止任务' : '暂无待截止任务',
                      style: TextStyle(
                        color: _WorkspacePalette(context).secondary,
                      ),
                    ),
                  )
                  : ListView.separated(
                    key: ValueKey(completed),
                    padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
                    itemCount: rows.length,
                    separatorBuilder: (_, _) => const SizedBox(height: 8),
                    itemBuilder: (_, i) {
                      final item = rows[i];
                      final int due = item['due'];
                      return Material(
                        key: ValueKey("deadline-${item['id']}"),
                        color: _WorkspacePalette(context).surface,
                        borderRadius: BorderRadius.circular(16),
                        clipBehavior: Clip.antiAlias,
                        child: ListTile(
                          key: app._rowKey(item),
                          title: Text(
                            item['t'],
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                          ),
                          subtitle: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                '${ymd((due / 1440).floor())} ${hm(due % 1440)}',
                              ),
                              app._deadlineText(item),
                            ],
                          ),
                          onTap: app._pageAction(
                            () => app.detail(item),
                            record: item,
                          ),
                        ),
                      );
                    },
                  ),
        ),
      ],
    );
  }
}
