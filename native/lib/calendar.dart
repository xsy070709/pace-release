part of 'main.dart';

extension CalendarViews on PaceState {
  Widget yearView() => Padding(
    padding: const EdgeInsets.fromLTRB(12, 0, 12, 9),
    child: LayoutBuilder(
      builder: (context, constraints) {
        final columns = constraints.maxWidth >= 900 ? 4 : 3;
        final rowCount = (12 / columns).ceil();
        final tileHeight =
            (constraints.maxHeight - (rowCount - 1) * 6) / rowCount;
        return GridView.builder(
          physics: const ClampingScrollPhysics(),
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: columns,
            crossAxisSpacing: 9,
            mainAxisSpacing: 6,
            mainAxisExtent: tileHeight.clamp(179, 220).toDouble(),
          ),
          itemCount: 12,
          itemBuilder: (context, month) {
            final first = num(yr(day), month, 1);
            final count = num(yr(day), month + 1, 1) - first;
            return GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => go(1, first),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '${month + 1}月',
                    style: const TextStyle(
                      color: accent,
                      fontWeight: FontWeight.w600,
                      fontSize: 15,
                    ),
                  ),
                  const SizedBox(height: 3),
                  Expanded(
                    child: GridView(
                      physics: const NeverScrollableScrollPhysics(),
                      gridDelegate:
                          const SliverGridDelegateWithFixedCrossAxisCount(
                            crossAxisCount: 7,
                            mainAxisExtent: 22,
                          ),
                      children: [
                        ...weekdays.map(
                          (w) => Center(
                            child: Text(
                              w,
                              style: TextStyle(
                                color: _workspaceColors.secondary,
                                fontSize: 9,
                              ),
                            ),
                          ),
                        ),
                        ...List.generate(wd(first), (_) => const SizedBox()),
                        ...List.generate(count, (i) {
                          final current = first + i;
                          return _yearDate(current);
                        }),
                      ],
                    ),
                  ),
                ],
              ),
            );
          },
        );
      },
    ),
  );

  Widget _yearDate(int date) {
    final palette = _workspaceColors;
    final day = dt(date);
    final festival = switch ((mo(date), day)) {
      (0, 1) => '元旦',
      (4, 1) => '劳动节',
      (9, 1) => '国庆节',
      _ => null,
    };
    final hasCountdown = countdowns.any((item) => item['day'] == date);
    final marked = festival != null || hasCountdown;
    final count = data.where((event) => occursOn(event, date)).take(4).length;
    final numberColor = date == today ? palette.scheme.onPrimary : palette.text;
    final semantics = [
      md(date),
      if (festival != null) festival,
      if (hasCountdown) '倒数日',
      if (count > 0) count > 3 ? '超过三项日程' : '$count 项日程',
    ].join('，');
    return Semantics(
      key: ValueKey('year-date-$date'),
      button: true,
      label: semantics,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => go(1, date),
        child: ExcludeSemantics(
          child: Column(
            children: [
              Expanded(
                child: Container(
                  key: marked ? ValueKey('year-circle-$date') : null,
                  width: 17,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: date == today ? palette.scheme.primary : null,
                    shape: BoxShape.circle,
                    border:
                        marked
                            ? Border.all(
                              color:
                                  date == today
                                      ? palette.scheme.onPrimary
                                      : palette.blue,
                            )
                            : null,
                  ),
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(
                      '$day',
                      style: TextStyle(fontSize: 10, color: numberColor),
                    ),
                  ),
                ),
              ),
              SizedBox(
                height: 6,
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Row(
                    key: ValueKey('year-marks-$date'),
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      for (var i = 0; i < (count > 3 ? 2 : count); i++)
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: .8),
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              color: palette.blue,
                              shape: BoxShape.circle,
                            ),
                            child: const SizedBox.square(dimension: 3),
                          ),
                        ),
                      if (count > 3)
                        Text(
                          '+',
                          style: TextStyle(
                            fontSize: 7,
                            height: 1,
                            color: palette.blue,
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget monthView() {
    final first = num(yr(day), mo(day), 1);
    final start = week(first);
    final rows = ((num(yr(day), mo(day) + 1, 1) - start) / 7).ceil();
    final dayEvents = events(day);
    final upcoming = dayEvents.where((e) => !past(e)).toList();
    final visible = upcoming.isNotEmpty ? upcoming : dayEvents;
    return Column(
      children: [
        SizedBox(
          height: 27,
          child: Row(
            children: List.generate(
              7,
              (i) => Expanded(
                child: Center(
                  child: Text(
                    weekdays[i],
                    style: TextStyle(
                      fontSize: 12,
                      color:
                          i > 4
                              ? const Color(0xffd34753)
                              : _workspaceColors.secondary,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
        Expanded(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6),
            child: Column(
              children: List.generate(rows, (row) {
                final base = start + row * 7;
                return Expanded(
                  child: Container(
                    decoration: BoxDecoration(
                      border: Border(
                        top: BorderSide(color: _workspaceColors.border),
                      ),
                    ),
                    child: Stack(
                      children: [
                        Row(
                          children: List.generate(7, (i) {
                            final current = base + i;
                            final entries = events(current);
                            final hot =
                                entries
                                    .where(
                                      (e) => (e['priority'] as int? ?? 3) >= 4,
                                    )
                                    .toList()
                                  ..sort(
                                    (a, b) => (b['priority'] as int).compareTo(
                                      a['priority'] as int,
                                    ),
                                  );
                            final ordered =
                                hot.isEmpty
                                    ? entries
                                    : [
                                      hot.first,
                                      ...entries.where((e) => e != hot.first),
                                    ];
                            final count =
                                rows == 6 || entries.length > 2 ? 1 : 2;
                            return Expanded(
                              child: GestureDetector(
                                behavior: HitTestBehavior.opaque,
                                onTap: () => go(2, current),
                                child: Opacity(
                                  opacity: mo(current) == mo(day) ? 1 : .39,
                                  child: Container(
                                    margin: const EdgeInsets.symmetric(
                                      horizontal: 1,
                                    ),
                                    decoration: BoxDecoration(
                                      color:
                                          current == day
                                              ? accent.withOpacity(.10)
                                              : Colors.transparent,
                                      borderRadius: BorderRadius.circular(9),
                                    ),
                                    child: Column(
                                      children: [
                                        const SizedBox(height: 2),
                                        Container(
                                          width: 26,
                                          height: 26,
                                          alignment: Alignment.center,
                                          decoration: BoxDecoration(
                                            shape: BoxShape.circle,
                                            color:
                                                current == today
                                                    ? accent
                                                    : Colors.transparent,
                                          ),
                                          child: Text(
                                            '${dt(current)}',
                                            style: TextStyle(
                                              fontSize: 15,
                                              fontWeight: FontWeight.w600,
                                              color:
                                                  current == today
                                                      ? Colors.white
                                                      : wd(current) > 4
                                                      ? const Color(0xffd34753)
                                                      : _workspaceColors.text,
                                            ),
                                          ),
                                        ),
                                        ...ordered
                                            .take(count)
                                            .map(
                                              (e) => Container(
                                                width: double.infinity,
                                                height: 15,
                                                margin:
                                                    const EdgeInsets.symmetric(
                                                      horizontal: 2,
                                                      vertical: .5,
                                                    ),
                                                decoration: BoxDecoration(
                                                  color: color(e).withOpacity(
                                                    e ==
                                                            (hot.isNotEmpty
                                                                ? hot.first
                                                                : null)
                                                        ? 1
                                                        : .12,
                                                  ),
                                                  borderRadius:
                                                      BorderRadius.circular(4),
                                                ),
                                                child: Text(
                                                  '${e['short'] ?? e['t']}',
                                                  maxLines: 1,
                                                  textAlign: TextAlign.center,
                                                  overflow:
                                                      TextOverflow.ellipsis,
                                                  style: TextStyle(
                                                    fontSize: 10,
                                                    color:
                                                        e ==
                                                                (hot.isNotEmpty
                                                                    ? hot.first
                                                                    : null)
                                                            ? Colors.white
                                                            : color(e),
                                                  ),
                                                ),
                                              ),
                                            ),
                                        if (entries.length > count)
                                          GestureDetector(
                                            onTap: () => _monthPeek(current),
                                            child: Text(
                                              '+${entries.length - count}',
                                              style: const TextStyle(
                                                color: accent,
                                                fontWeight: FontWeight.w600,
                                                fontSize: 11,
                                              ),
                                            ),
                                          ),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                            );
                          }),
                        ),
                        LayoutBuilder(
                          builder: (context, box) {
                            final sorted =
                                projects
                                    .where(
                                      (p) =>
                                          p['visible'] != false &&
                                          (p['start'] as int) <= base + 6 &&
                                          (p['end'] as int) >= base,
                                    )
                                    .toList()
                                  ..sort(
                                    (a, b) => (a['start'] as int).compareTo(
                                      b['start'] as int,
                                    ),
                                  );
                            final ends = <int>[];
                            final bars = <Widget>[];
                            for (final p in sorted) {
                              final left = math.max(base, p['start'] as int);
                              final right = math.min(base + 6, p['end'] as int);
                              var lane = ends.indexWhere((end) => end < left);
                              if (lane < 0) {
                                lane = ends.length;
                                ends.add(right);
                              } else {
                                ends[lane] = right;
                              }
                              if (lane >= 7) continue;
                              bars.add(
                                Positioned(
                                  left: (left - base) * box.maxWidth / 7 + 2,
                                  width:
                                      (right - left + 1) * box.maxWidth / 7 - 4,
                                  bottom: 2 + lane * 4,
                                  height: 3,
                                  child: DecoratedBox(
                                    decoration: BoxDecoration(
                                      color: tone(p['c'] as String),
                                      borderRadius: BorderRadius.circular(3),
                                    ),
                                  ),
                                ),
                              );
                            }
                            return IgnorePointer(child: Stack(children: bars));
                          },
                        ),
                      ],
                    ),
                  ),
                );
              }),
            ),
          ),
        ),
        Container(
          width: double.infinity,
          constraints: const BoxConstraints(minHeight: 126),
          decoration: BoxDecoration(
            border: Border(top: BorderSide(color: _workspaceColors.border)),
          ),
          padding: const EdgeInsets.fromLTRB(17, 11, 74, 11),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              InkWell(
                onTap: () => _monthPeek(day),
                child: Wrap(
                  spacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      '${day == today ? '今天' : md(day)} · ${wk(day)}',
                      style: const TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    Text(
                      '${dayEvents.length} 项日程',
                      style: TextStyle(
                        fontSize: 12,
                        color: _workspaceColors.secondary,
                      ),
                    ),
                    Icon(
                      Icons.keyboard_arrow_up,
                      size: 18,
                      color: _workspaceColors.secondary,
                    ),
                  ],
                ),
              ),
              if (visible.isEmpty)
                Padding(
                  padding: EdgeInsets.only(top: 8),
                  child: Text(
                    '还没有日程',
                    style: TextStyle(
                      fontSize: 12,
                      color: _workspaceColors.secondary,
                    ),
                  ),
                ),
              ...visible
                  .take(2)
                  .map(
                    (e) => InkWell(
                      key: _rowKey(e),
                      onTap: _pageAction(() => detail(e), record: e),
                      child: SizedBox(
                        height: 32,
                        child: Row(
                          children: [
                            Container(
                              width: 3,
                              height: 17,
                              decoration: BoxDecoration(
                                color: color(e),
                                borderRadius: BorderRadius.circular(3),
                              ),
                            ),
                            const SizedBox(width: 9),
                            SizedBox(
                              width: 73,
                              child: Text(
                                span(e),
                                style: const TextStyle(fontSize: 11),
                              ),
                            ),
                            Expanded(
                              child: Text(
                                '${e['t']}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: 14,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                            if (cur(e))
                              Text(
                                '进行中',
                                style: TextStyle(fontSize: 10, color: color(e)),
                              ),
                          ],
                        ),
                      ),
                    ),
                  ),
            ],
          ),
        ),
      ],
    );
  }

  void _monthPeek(int current) {
    final list = events(current);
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
              padding: const EdgeInsets.fromLTRB(19, 16, 19, 26),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '${md(current)} ${wk(current)}',
                    style: const TextStyle(
                      fontSize: 20,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  if (list.isEmpty)
                    Padding(
                      padding: EdgeInsets.all(18),
                      child: Text(
                        '当天没有日程',
                        style: TextStyle(color: _workspaceColors.secondary),
                      ),
                    ),
                  ...list.map(
                    (e) => ListTile(
                      contentPadding: EdgeInsets.zero,
                      title: Text('${e['t']}'),
                      subtitle: Text(span(e)),
                      leading: Icon(Icons.circle, color: color(e), size: 10),
                      key: _rowKey(e),
                      onTap: _pageAction(() {
                        Navigator.pop(sheetContext);
                        detail(e);
                      }, record: e),
                    ),
                  ),
                ],
              ),
            ),
          ),
    );
  }

  Widget agenda() {
    final dates =
        <int>{
            day,
            for (final e in data.where((e) => e['d'] != null))
              for (
                var d = math.max(day + 1, e['d'] as int);
                d <= lastDay(e);
                d++
              )
                d,
          }.toList()
          ..sort();
    final start = week(day);
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14),
          child: Container(
            decoration: BoxDecoration(
              border: Border(
                bottom: BorderSide(color: _workspaceColors.border),
              ),
            ),
            child: Row(
              children: List.generate(7, (i) {
                final d = start + i;
                return Expanded(
                  child: InkWell(
                    onTap: () {
                      day = d;
                      changed();
                    },
                    child: Container(
                      decoration: BoxDecoration(
                        border: Border(
                          bottom: BorderSide(
                            color: d == day ? accent : Colors.transparent,
                            width: 3,
                          ),
                        ),
                      ),
                      padding: const EdgeInsets.fromLTRB(0, 4, 0, 7),
                      child: Column(
                        children: [
                          Text(
                            weekdays[i],
                            style: TextStyle(
                              fontSize: 12,
                              color:
                                  d == day
                                      ? accent
                                      : _workspaceColors.secondary,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            '${dt(d)}',
                            style: TextStyle(
                              fontSize: 20,
                              fontWeight: FontWeight.w600,
                              color: d == day ? accent : _workspaceColors.text,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                );
              }),
            ),
          ),
        ),
        Expanded(
          child: ListView.builder(
            padding: const EdgeInsets.fromLTRB(14, 0, 14, 120),
            itemCount: dates.length,
            itemBuilder: (_, index) {
              final d = dates[index];
              final items = events(d);
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  InkWell(
                    onTap: () => go(3, d),
                    child: Container(
                      constraints: const BoxConstraints(minHeight: 49),
                      margin: const EdgeInsets.only(top: 15, bottom: 9),
                      padding: const EdgeInsets.symmetric(horizontal: 11),
                      decoration: BoxDecoration(
                        color: accent.withOpacity(.1),
                        border: const Border(
                          left: BorderSide(color: accent, width: 4),
                        ),
                      ),
                      child: Row(
                        children: [
                          Text(
                            '${dt(d).toString().padLeft(2, '0')}',
                            style: const TextStyle(
                              color: accent,
                              fontSize: 30,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              '${mo(d) + 1}月 · ${wk(d)}',
                              style: const TextStyle(
                                color: accent,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                          Text(
                            d == today ? '今天' : '${items.length} 项',
                            style: const TextStyle(fontSize: 12, color: accent),
                          ),
                          const Icon(
                            Icons.chevron_right,
                            color: accent,
                            size: 18,
                          ),
                        ],
                      ),
                    ),
                  ),
                  if (items.isEmpty)
                    Padding(
                      padding: EdgeInsets.all(18),
                      child: Text(
                        '当天没有日程',
                        textAlign: TextAlign.center,
                        style: TextStyle(color: _workspaceColors.secondary),
                      ),
                    ),
                  ...items.map(
                    (e) => Opacity(
                      opacity: past(e) ? .51 : 1,
                      child: InkWell(
                        key: _rowKey(e),
                        onTap: _pageAction(() => detail(e), record: e),
                        child: Container(
                          margin: const EdgeInsets.symmetric(vertical: 4),
                          padding: const EdgeInsets.all(9),
                          constraints: const BoxConstraints(minHeight: 61),
                          decoration: BoxDecoration(
                            color: color(e).withOpacity(.12),
                            borderRadius: BorderRadius.circular(12),
                            border:
                                cur(e)
                                    ? Border(
                                      left: BorderSide(
                                        color: color(e),
                                        width: 3,
                                      ),
                                    )
                                    : null,
                          ),
                          child: Row(
                            children: [
                              Container(
                                width: 57,
                                padding: const EdgeInsets.only(right: 8),
                                decoration: BoxDecoration(
                                  border: Border(
                                    right: BorderSide(
                                      color: color(e).withOpacity(.25),
                                    ),
                                  ),
                                ),
                                child: Column(
                                  children: [
                                    Text(
                                      dayStartLabel(e, d),
                                      style: const TextStyle(fontSize: 13),
                                    ),
                                    Text(
                                      dayEndLabel(e, d),
                                      style: const TextStyle(fontSize: 11),
                                    ),
                                  ],
                                ),
                              ),
                              if (e['task'] == true)
                                IconButton(
                                  iconSize: 18,
                                  onPressed: _pageAction(
                                    () => toggle(e),
                                    record: e,
                                  ),
                                  icon: Icon(
                                    e['done'] == true
                                        ? Icons.check_circle_outline
                                        : Icons.circle_outlined,
                                    color: color(e),
                                  ),
                                ),
                              const SizedBox(width: 6),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      '${e['t']}',
                                      style: TextStyle(
                                        fontSize: 15,
                                        fontWeight: FontWeight.w600,
                                        decoration:
                                            e['done'] == true
                                                ? TextDecoration.lineThrough
                                                : null,
                                      ),
                                    ),
                                    const SizedBox(height: 3),
                                    Text(
                                      (e['due'] as int? ?? 0) != 0
                                          ? '${dueText(e)} 截止'
                                          : (e['loc'] as String? ?? '')
                                              .isNotEmpty
                                          ? e['loc'] as String
                                          : (e['remark'] as String? ?? '')
                                              .isNotEmpty
                                          ? e['remark'] as String
                                          : '个人日程',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        color: color(e),
                                        fontSize: 12,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              if (cur(e))
                                Text(
                                  '进行中',
                                  style: TextStyle(
                                    color: color(e),
                                    fontSize: 11,
                                  ),
                                ),
                            ],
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
    );
  }
}
