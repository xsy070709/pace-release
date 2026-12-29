part of 'main.dart';

const _labels = ['日历', '项目', '笔记', '四象限', '助手', '概览', '倒数日', '专注', '任务'];
const _icons = [
  Icons.calendar_today_outlined,
  Icons.folder_outlined,
  Icons.edit_note,
  Icons.grid_view_outlined,
  Icons.auto_awesome_outlined,
  Icons.dashboard_outlined,
  Icons.hourglass_empty,
  Icons.timer_outlined,
  Icons.checklist_rounded,
];

extension OverviewViews on PaceState {
  _WorkspacePalette get _workspaceColors => _WorkspacePalette(context);
  Color get _black => _workspaceColors.text;
  Color get _gray => _workspaceColors.secondary;
  TextStyle get _small => _WorkspaceType.annotation.copyWith(color: _gray);
  TextStyle get _title => _WorkspaceType.section.copyWith(color: _black);

  List<Obj> get _tasks => data.where((e) => e['task'] == true).toList();
  List<Obj> get _openTasks {
    int due(Obj e) => (e['due'] ?? 0) == 0 ? 1 << 50 : e['due'];
    return _tasks.where((e) => e['done'] != true).toList()
      ..sort((a, b) => due(a).compareTo(due(b)));
  }

  bool _todayTask(Obj e) =>
      occursOn(e, today) ||
      ((e['due'] ?? 0) != 0 && (e['due'] / 1440).floor() == today);

  Widget _progress() {
    final tasks = _tasks.where(_todayTask);
    final done = tasks.where((e) => e['done'] == true).length;
    final ratio = tasks.isEmpty ? 0.0 : done / tasks.length;
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: _workspaceColors.cardTone,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: _workspaceColors.border),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text('今日完成', style: _small),
              const Spacer(),
              Text(
                '${(100 * ratio).round()}%',
                style: _WorkspaceType.metric.copyWith(color: _black),
              ),
            ],
          ),
          const SizedBox(height: 10),
          LinearProgressIndicator(
            value: ratio,
            color: _black,
            backgroundColor: _workspaceColors.border,
            minHeight: 6,
            borderRadius: BorderRadius.circular(8),
          ),
          const SizedBox(height: 8),
          Text('$done/${tasks.length} 项任务', style: _small),
        ],
      ),
    );
  }

  Widget sidebar() => Container(
    width: MediaQuery.sizeOf(context).width > 1250 ? 224 : 182,
    decoration: _workspaceColors.chrome(
      edge: Border(right: BorderSide(color: _workspaceColors.border)),
    ),
    child: CustomScrollView(
      slivers: [
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(12, 25, 12, 0),
          sliver: SliverList.list(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(8, 0, 0, 30),
                child: Tooltip(
                  message: '步调设置',
                  child: InkWell(
                    borderRadius: BorderRadius.circular(12),
                    onTap: openWorkspaceSettings,
                    child: Row(
                      children: [
                        CircleAvatar(
                          radius: 18,
                          backgroundColor: _workspaceColors.blue,
                          foregroundColor: _workspaceColors.scheme.onPrimary,
                          child: const Text(
                            '步',
                            style: TextStyle(fontWeight: FontWeight.bold),
                          ),
                        ),
                        const SizedBox(width: 10),
                        Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text('步调', style: _title),
                            Text(
                              'PACE',
                              style: _small.copyWith(
                                fontSize: 11,
                                letterSpacing: 1.1,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              if (Platform.isWindows && _desktopWidgets != null)
                desktopWidgetMenu(),
              for (final i in [5, 0, 8, 3, 6, 7, 1, 2, 4])
                Padding(
                  padding: const EdgeInsets.only(bottom: 5),
                  child: Material(
                    color:
                        i == page
                            ? _workspaceColors.selected
                            : Colors.transparent,
                    animationDuration: _WorkspacePalette.motionOf(context, 160),
                    borderRadius: BorderRadius.circular(
                      _WorkspacePalette.navigationRadius,
                    ),
                    child: InkWell(
                      borderRadius: BorderRadius.circular(
                        _WorkspacePalette.navigationRadius,
                      ),
                      onTap: () => showPage(i),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          vertical: 11,
                          horizontal: 12,
                        ),
                        child: Row(
                          children: [
                            Icon(
                              _icons[i],
                              size: 19,
                              color:
                                  i == page
                                      ? _workspaceColors.selectedText
                                      : _gray,
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: FittedBox(
                                fit: BoxFit.scaleDown,
                                alignment: Alignment.centerLeft,
                                child: Text(
                                  _labels[i],
                                  style: _WorkspaceType.navigation.copyWith(
                                    fontWeight:
                                        i == page
                                            ? FontWeight.w600
                                            : FontWeight.w500,
                                    color:
                                        i == page
                                            ? _workspaceColors.selectedText
                                            : _gray,
                                  ),
                                ),
                              ),
                            ),
                            if (i == 4)
                              Flexible(
                                child: FittedBox(
                                  fit: BoxFit.scaleDown,
                                  child: Text(
                                    'Ctrl+K',
                                    style: TextStyle(
                                      fontSize: 11,
                                      color: _gray,
                                    ),
                                  ),
                                ),
                              )
                            else if (i == page || (i == 7 && focusRunning))
                              Icon(
                                Icons.circle,
                                size: 7,
                                color:
                                    i == page
                                        ? _workspaceColors.selectedText
                                        : accent,
                              ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
        SliverFillRemaining(
          hasScrollBody: false,
          child: Align(
            alignment: Alignment.bottomCenter,
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: _progress(),
            ),
          ),
        ),
      ],
    ),
  );

  Widget compactRail() => Container(
    decoration: _workspaceColors.chrome(),
    width: 48,
    child: Column(
      children: [
        Expanded(child: workspaceSettingsButton()),
        Expanded(
          child: IconButton(
            tooltip: '全部功能',
            icon: const Icon(Icons.apps_rounded, size: 20),
            onPressed: () => showWorkspaceFeatures(context),
            onLongPress: () => editWorkspaceShortcuts(context),
          ),
        ),
        for (final i in [5, 0, 1, 2, 3, 4])
          Expanded(
            child: IconButton(
              tooltip: _labels[i],
              isSelected: i == page,
              onPressed: () => showPage(i),
              icon: Icon(
                _icons[i],
                size: 21,
                color: i == page ? _workspaceColors.selectedText : _gray,
              ),
            ),
          ),
      ],
    ),
  );

  void searchAgenda() {
    var query = '';
    sheet('搜索日程与任务', (refresh) {
      final matches =
          data
              .where(
                (e) => [e['t'], e['loc'], e['remark']].any(
                  (s) =>
                      s != null && s.toString().toLowerCase().contains(query),
                ),
              )
              .toList();
      return Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            autofocus: true,
            decoration: const InputDecoration(
              prefixIcon: Icon(Icons.search),
              hintText: '标题、地点或备注',
            ),
            onChanged: (s) => refresh(() => query = s.trim().toLowerCase()),
          ),
          SizedBox(
            height: MediaQuery.sizeOf(context).height * .35,
            child:
                matches.isEmpty
                    ? const Center(child: Text('没有匹配的日程或任务'))
                    : ListView.builder(
                      itemCount: matches.length,
                      itemBuilder: (ctx, i) {
                        final e = matches[i];
                        return ListTile(
                          key: _rowKey(e),
                          title: Text(e['t']),
                          subtitle: Text(
                            e['d'] == null
                                ? '待安排  ${dueText(e)}'
                                : '${ymd(e['d'])}  ${span(e)}',
                          ),
                          onTap: _pageAction(() {
                            Navigator.pop(ctx);
                            detail(e);
                          }, record: e),
                        );
                      },
                    ),
          ),
        ],
      );
    });
  }

  Widget _card(List<Widget> children, {double? inset}) => Container(
    width: double.infinity,
    padding: EdgeInsets.all(inset ?? (wide ? 24 : 18)),
    decoration: _workspaceColors.panel(raised: true),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: children,
    ),
  );

  Widget _heading(String title, String action, VoidCallback onTap) => Row(
    children: [
      Expanded(child: Text(title, style: _title)),
      TextButton(
        onPressed: onTap,
        style: TextButton.styleFrom(
          foregroundColor: _gray,
          padding: EdgeInsets.zero,
        ),
        child: Text('$action →'),
      ),
    ],
  );

  Widget _toolbar(bool large, double width) {
    final settings = !wide && !shortLandscape(context);
    final scale = MediaQuery.textScalerOf(context);
    // Reserve both title glyphs and every icon's tap target. The filled
    // button adds 34 dp padding, a 17 dp icon and a gap to its label.
    final showCalendar = _androidHost || _appleHost;
    final otherIcons = 2 + (settings ? 1 : 0) + (showCalendar ? 1 : 0);
    final titleWidth = 2 * scale.scale(_WorkspaceType.page.fontSize!);
    final actionWidth = 34 + 17 + 8 + 4 * scale.scale(14);
    final compact =
        !large &&
        width <
            otherIcons * kMinInteractiveDimension +
                titleWidth +
                10 +
                actionWidth;
    final actions = <Widget>[
      cloudButton(),
      if (showCalendar)
        IconButton(
          tooltip: _androidHost ? '手机日历' : '系统日历',
          onPressed: openDeviceCalendar,
          icon: const Icon(Icons.event_available_outlined),
        ),
      if (large)
        hit(
          Container(
            width: 280,
            height: 40,
            padding: const EdgeInsets.symmetric(horizontal: 14),
            decoration: BoxDecoration(
              color: _workspaceColors.surface,
              borderRadius: BorderRadius.circular(30),
              border: Border.all(color: _workspaceColors.border),
            ),
            child: Row(
              children: [
                Icon(Icons.search, size: 17, color: _gray),
                SizedBox(width: 8),
                Text('搜索日程与任务', style: _small),
                Spacer(),
                Text('/', style: _small),
              ],
            ),
          ),
          searchAgenda,
        )
      else
        IconButton(
          tooltip: '搜索日程与任务',
          onPressed: searchAgenda,
          icon: const Icon(Icons.search),
        ),
      const SizedBox(width: 10),
      if (compact)
        IconButton.filled(
          tooltip: '新建日程',
          style: IconButton.styleFrom(
            backgroundColor: _workspaceColors.scheme.primary,
            foregroundColor: _workspaceColors.scheme.onPrimary,
          ),
          onPressed: () => edit(fresh()),
          icon: const Icon(Icons.add),
        )
      else
        FilledButton.icon(
          style: FilledButton.styleFrom(
            backgroundColor: _workspaceColors.scheme.primary,
            foregroundColor: _workspaceColors.scheme.onPrimary,
            padding: const EdgeInsets.symmetric(horizontal: 17),
          ),
          onPressed: () => edit(fresh()),
          icon: const Icon(Icons.add, size: 17),
          label: const Text('新建日程'),
        ),
    ];
    // On narrow windows at large text sizes keep the title intact and
    // move the actions below it without reducing the usable button area.
    return SizedBox(
      width: width,
      child: Wrap(
        alignment: WrapAlignment.spaceBetween,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (settings) workspaceSettingsButton(),
              Text('概览', style: _WorkspaceType.page.copyWith(color: _black)),
            ],
          ),
          Row(mainAxisSize: MainAxisSize.min, children: actions),
        ],
      ),
    );
  }

  Widget _summary(List<Obj> items, int count, bool large) {
    final greeting =
        now < 360
            ? '凌晨好'
            : now < 720
            ? '上午好'
            : now < 840
            ? '中午好'
            : now < 1080
            ? '下午好'
            : '晚上好';
    final metric = _WorkspaceType.metric.copyWith(color: _workspaceColors.blue);
    final display = _WorkspaceType.display(wide: large).copyWith(color: _black);
    final inset =
        large
            ? 30.0
            : MediaQuery.sizeOf(context).width < 360
            ? 14.0
            : 18.0;
    return _card([
      Text('${yr(today)}年${md(today)} · ${wk(today)}', style: _small),
      const SizedBox(height: 10),
      if (!large) Text('$greeting，', style: display),
      Wrap(
        children: [
          if (large) Text('$greeting，', style: display),
          Text.rich(
            TextSpan(
              children: [
                const TextSpan(text: '今天有 '),
                TextSpan(text: '${items.length}', style: metric),
                const TextSpan(text: ' 项安排，'),
              ],
            ),
            style: display,
          ),
          Text.rich(
            TextSpan(
              children: [
                TextSpan(text: '$count', style: metric),
                const TextSpan(text: ' 件待办'),
              ],
            ),
            style: display,
          ),
        ],
      ),
      SizedBox(height: large ? 32 : 20),
      ClipRRect(
        borderRadius: BorderRadius.circular(15),
        child: ColoredBox(
          color: _workspaceColors.inset,
          child: SizedBox(
            height: large ? 58 : 44,
            child: LayoutBuilder(
              builder: (_, box) {
                final width = box.maxWidth;
                final segments = {
                  for (final e in items.where(isTimed))
                    timedSlice(e, today)!: e,
                };
                final lanes = <Obj, int>{};
                final ends = <int>[];
                final ordered =
                    segments.keys.toList()..sort(
                      (a, b) => (a['s'] as int).compareTo(b['s'] as int),
                    );
                for (final e in ordered) {
                  var lane = ends.indexWhere((end) => end <= e['s']);
                  if (lane < 0) {
                    lane = ends.length;
                    ends.add(e['e'] as int);
                  } else {
                    ends[lane] = e['e'] as int;
                  }
                  lanes[e] = lane;
                }
                final laneCount = math.max(1, ends.length);
                final inset = math.min(6.0, box.maxHeight / (laneCount * 5));
                final laneHeight = (box.maxHeight - inset * 2) / laneCount;
                final pos = (now / 1440 * width).clamp(1.0, width - 1);
                return Stack(
                  children: [
                    for (int i = 1; i < 4; i++)
                      Positioned(
                        left: width * i / 4,
                        top: 0,
                        bottom: 0,
                        width: 1,
                        child: ColoredBox(color: _workspaceColors.border),
                      ),
                    for (final e in segments.keys)
                      Positioned(
                        left: width * e['s'] / 1440,
                        width: math.max(4.0, width * (e['e'] - e['s']) / 1440),
                        top: inset + lanes[e]! * laneHeight,
                        height: math.max(
                          0.5,
                          laneHeight - math.min(2.0, laneHeight / 6),
                        ),
                        child: Tooltip(
                          message: '${e['t']} · ${span(segments[e]!)}',
                          child: GestureDetector(
                            key: _rowKey(segments[e]!),
                            onTap: _pageAction(
                              () => detail(segments[e]!),
                              record: segments[e]!,
                            ),
                            child: DecoratedBox(
                              decoration: BoxDecoration(
                                color: color(e).withValues(alpha: .84),
                                borderRadius: BorderRadius.circular(8),
                              ),
                            ),
                          ),
                        ),
                      ),
                    Positioned(
                      left: pos - 1,
                      top: 0,
                      bottom: 0,
                      width: 2,
                      child: IgnorePointer(child: ColoredBox(color: _black)),
                    ),
                    Positioned(
                      left: pos - 5,
                      top: -3,
                      child: Icon(Icons.circle, size: 10, color: _black),
                    ),
                  ],
                );
              },
            ),
          ),
        ),
      ),
      const SizedBox(height: 7),
      LayoutBuilder(
        builder: (ctx, box) {
          final compact =
              box.maxWidth < MediaQuery.textScalerOf(ctx).scale(11) * 22;
          return Row(
            children: [
              for (var h = 0; h <= 24; h += compact ? 12 : 6)
                Expanded(
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment:
                        h == 0
                            ? Alignment.centerLeft
                            : h == 24
                            ? Alignment.centerRight
                            : Alignment.center,
                    child: Text(
                      hm(h * 60),
                      style: _WorkspaceType.time.copyWith(
                        fontSize: 11,
                        color: _gray,
                      ),
                    ),
                  ),
                ),
            ],
          );
        },
      ),
    ], inset: inset);
  }

  Widget _schedule(List<Obj> items) => _card([
    _heading('今日日程', '打开日历', () => go(3, today)),
    if (items.isEmpty)
      Padding(
        padding: const EdgeInsets.symmetric(vertical: 18),
        child: Text('今天还没有安排', style: _small),
      ),
    for (final e in items)
      hit(
        Opacity(
          opacity: past(e) ? 0.52 : 1,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 14),
            child: Row(
              children: [
                SizedBox(
                  width: wide ? 74 : 56,
                  child: Text(
                    dayStartLabel(e, today),
                    style: _WorkspaceType.time.copyWith(color: _gray),
                  ),
                ),
                Container(
                  width: 3,
                  height: 36,
                  decoration: BoxDecoration(
                    color: color(e),
                    borderRadius: BorderRadius.circular(3),
                  ),
                ),
                const SizedBox(width: 15),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Flexible(
                            child: Text(
                              e['t'],
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: _WorkspaceType.body.copyWith(
                                fontWeight: FontWeight.w600,
                                decoration:
                                    e['done'] == true
                                        ? TextDecoration.lineThrough
                                        : null,
                              ),
                            ),
                          ),
                          if (cur(e))
                            Padding(
                              padding: const EdgeInsets.only(left: 8),
                              child: Icon(
                                Icons.circle,
                                color: color(e),
                                size: 7,
                              ),
                            ),
                        ],
                      ),
                      Text(
                        [
                          if (isAllDay(e) || e['e'] >= 1440)
                            span(e)
                          else
                            '${hm(e['e'])} 结束',
                          if ((e['loc'] ?? '') != '') e['loc'],
                        ].join(' · '),
                        style: _small,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
        _pageAction(() => detail(e), record: e),
        key: _rowKey(e),
      ),
  ]);

  Widget _todoRow(Obj e) => hit(
    Row(
      children: [
        IconButton(
          tooltip: '完成「${e['t']}」',
          onPressed: _pageAction(() => toggle(e), record: e),
          icon: Icon(Icons.circle_outlined, color: _gray, size: 20),
        ),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                e['t'],
                style: _WorkspaceType.body,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              if ((e['due'] ?? 0) != 0)
                Wrap(
                  spacing: 8,
                  children: [Text(dueText(e), style: _small), _deadlineText(e)],
                ),
            ],
          ),
        ),
      ],
    ),
    _pageAction(() => detail(e), record: e),
    key: _rowKey(e),
  );
  Widget taskListPage() {
    final tasks = _openTasks;
    return Scaffold(
      appBar: AppBar(
        leading: BackButton(onPressed: () => showPage(5)),
        title: const Text('任务', style: _WorkspaceType.page),
        actions: [
          TextButton.icon(
            onPressed: () => edit(fresh(task: true, schedule: false)),
            icon: const Icon(Icons.add),
            label: const Text('新建任务'),
          ),
        ],
      ),
      body:
          tasks.isEmpty
              ? const Center(child: Text('暂无待办'))
              : _tablet
              ? _tabletTasks(tasks)
              : ListView.builder(
                padding: const EdgeInsets.all(16),
                itemCount: tasks.length,
                itemBuilder: (_, i) => _todoRow(tasks[i]),
              ),
    );
  }

  Widget _quadrants(List<Obj> tasks) {
    final counts = List.filled(4, 0);
    for (final e in tasks) {
      final urgent = (e['due'] ?? 0) != 0 && e['due'] - stamp <= 72 * 60;
      counts[((e['priority'] ?? 3) >= 4 ? 0 : 2) + (urgent ? 0 : 1)]++;
    }
    return _card([
      _heading('四象限', '查看', () => showPage(3)),
      for (int row = 0; row < 2; row++)
        Row(
          children: [
            for (int i = row * 2; i < row * 2 + 2; i++)
              Expanded(
                child: Container(
                  margin: const EdgeInsets.all(3),
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: _workspaceColors.inset,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        ['重要紧急', '重要不紧急', '紧急不重要', '不紧急不重要'][i],
                        style: _small,
                      ),
                      Text('${counts[i]}', style: _title),
                    ],
                  ),
                ),
              ),
          ],
        ),
    ]);
  }

  bool get _showFirstRun =>
      widget.firstRun &&
      !widget.calendarWake &&
      !MediaQuery.sizeOf(context).isEmpty &&
      !_WorkspacePreferencesScope.of(context).preferences.firstRunDismissed &&
      _cloud.client == null &&
      cloudBinding == null &&
      _cloudProfiles.isEmpty &&
      seq == 0 &&
      data.isEmpty &&
      projects.isEmpty &&
      notes.isEmpty &&
      countdowns.isEmpty &&
      focusData.isEmpty &&
      deviceCalendars.isEmpty &&
      sharedLinks.isEmpty;

  Future<void> _dismissFirstRun() {
    final settings = _WorkspacePreferencesScope.of(context);
    return settings.update(
      settings.preferences.copyWith(firstRunDismissed: true),
    );
  }

  Widget _firstRunCard() {
    final colors = _workspaceColors;
    final introduction = Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          width: 44,
          height: 44,
          decoration: BoxDecoration(
            color: colors.inset,
            borderRadius: BorderRadius.circular(12),
          ),
          child: Icon(Icons.devices_outlined, color: colors.blue),
        ),
        const SizedBox(width: 14),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('在多台设备上查看日程', style: _title),
              const SizedBox(height: 6),
              Text('在手机、平板和电脑登录同一账号，日程会自动同步。', style: _small),
            ],
          ),
        ),
      ],
    );
    final actions = Wrap(
      spacing: 8,
      runSpacing: 4,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        FilledButton(
          onPressed: () async {
            await _cloud.openPanel(context);
            if (mounted &&
                (cloudBinding != null || _cloudProfiles.isNotEmpty)) {
              await _dismissFirstRun();
            }
          },
          child: const Text('登录或注册'),
        ),
        TextButton(onPressed: _dismissFirstRun, child: const Text('先在本机使用')),
      ],
    );
    return _card([
      LayoutBuilder(
        builder:
            (context, constraints) =>
                constraints.maxWidth >=
                        MediaQuery.textScalerOf(context).scale(640)
                    ? Row(
                      children: [
                        Expanded(child: introduction),
                        const SizedBox(width: 20),
                        actions,
                      ],
                    )
                    : Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        introduction,
                        const SizedBox(height: 14),
                        actions,
                      ],
                    ),
      ),
    ]);
  }

  Widget overview() => Theme(
    data: _workspaceColors.theme(Theme.of(context)),
    child: Material(
      type: MaterialType.transparency,
      child: DefaultTextStyle.merge(
        style: TextStyle(color: _black),
        child: LayoutBuilder(
          builder: (_, box) {
            final enlarged =
                _tablet && MediaQuery.textScalerOf(context).scale(14) > 20;
            final large = wide && box.maxWidth >= (enlarged ? 970 : 800);
            final gap = large ? 22.0 : 14.0;
            final tasks = _openTasks;
            final items = events(today);
            final summary = _summary(
              items,
              tasks.where(_todayTask).length,
              large,
            );
            final agenda = _schedule(items);
            final todo = _card([
              _heading('待办', '全部', () => showPage(8)),
              if (tasks.isEmpty)
                TextButton.icon(
                  onPressed: () => edit(fresh(task: true, schedule: false)),
                  icon: const Icon(Icons.add, size: 16),
                  label: const Text('新建任务'),
                ),
              for (final e in tasks.take(4)) _todoRow(e),
            ]);
            final focus = _card([
              _heading(
                '近 7 天专注',
                focusRunning
                    ? '进行中'
                    : focusData['remaining'] != null
                    ? '继续'
                    : '开始',
                () => showPage(7),
              ),
              Text('$focusWeekMinutes 分钟', style: _small),
              const SizedBox(height: 12),
              focusChart(colors: _workspaceColors),
            ]);
            Widget stack(List<Widget> cards) => Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final card in cards)
                  Padding(padding: EdgeInsets.only(bottom: gap), child: card),
              ],
            );
            final horizontal = large ? 32.0 : 14.0;
            return SingleChildScrollView(
              key: const PageStorageKey('overview'),
              padding: EdgeInsets.fromLTRB(
                horizontal,
                large ? 24 : 12,
                horizontal,
                12,
              ),
              child: Column(
                children: [
                  _toolbar(large && !enlarged, box.maxWidth - horizontal * 2),
                  SizedBox(height: gap),
                  if (_showFirstRun) ...[
                    _firstRunCard(),
                    SizedBox(height: gap),
                  ],
                  if (large)
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(
                          flex: _tablet ? 18 : 21,
                          child: stack([summary, agenda]),
                        ),
                        SizedBox(width: gap),
                        Expanded(
                          flex: _tablet ? 14 : 11,
                          child: stack([
                            countdownCard(),
                            todo,
                            if (_tablet) _progress(),
                            focus,
                            _quadrants(tasks),
                          ]),
                        ),
                      ],
                    )
                  else
                    stack([
                      summary,
                      if (!wide)
                        Row(
                          children: [
                            for (final i in [8, 6, 7])
                              Expanded(
                                child: TextButton.icon(
                                  style: TextButton.styleFrom(
                                    foregroundColor: _black,
                                    padding: EdgeInsets.zero,
                                  ),
                                  onPressed: () => showPage(i),
                                  icon: Icon(_icons[i], size: 19),
                                  label: Text(
                                    i == 7 && focusRunning ? '专注中' : _labels[i],
                                  ),
                                ),
                              ),
                          ],
                        ),
                      agenda,
                      todo,
                      countdownCard(),
                      focus,
                      _quadrants(tasks),
                      if (!wide || _tablet) _progress(),
                    ]),
                ],
              ),
            );
          },
        ),
      ),
    ),
  );
}
