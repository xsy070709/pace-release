part of 'main.dart';

extension GridViews on PaceState {
  Widget grid() => _CalendarGrid(owner: this, scope: activeScope);
}

class _CalendarGrid extends StatefulWidget {
  const _CalendarGrid({required this.owner, required this.scope});
  final PaceState owner;
  final _WorkspaceScope scope;
  @override
  State<_CalendarGrid> createState() => _CalendarGridState();
}

class _GridLane {
  _GridLane(this.event, this.source, this.lane);
  final Obj event;
  final Obj source;
  final int lane;
  int lanes = 1;
}

class _CalendarGridState extends State<_CalendarGrid> {
  final ScrollController scroll = ScrollController();
  final GlobalKey viewportKey = GlobalKey();
  int? activePointer;
  Obj? dragStart;
  Obj? dragPreview;
  String dragKind = 'move';
  Offset dragDistance = Offset.zero;
  double dragScroll = 0;
  double dragWidth = 0;
  bool isTouch = false, scrollingCard = false, modeChosen = false;
  DateTime? pointerDownAt;
  Timer? edgeTimer;
  int edgeDirection = 0;
  DateTime? edgeSince;
  int? shownView;
  Obj? lastTapped;
  DateTime? lastTap;
  int? lastHeaderDay;
  DateTime? lastHeaderTap;
  double? zoom;
  int? shownDay;
  int get count => widget.owner.v == 3 ? 1 : 7;
  bool get rolling => widget.owner.v == 5;
  int get first => switch (widget.owner.v) {
    3 => widget.owner.day,
    5 => widget.owner._rollingStart,
    _ => week(widget.owner.day),
  };
  double get step => (count == 1 ? 83 : 64) * (zoom ?? 1);

  void scrollToCurrentTime() {
    if (!mounted || !scroll.hasClients) return;
    final state = widget.owner;
    final selected =
        state
            .events(state.day)
            .where(isTimed)
            .map((e) => timedSlice(e, state.day)!)
            .toList();
    final weekEvents = [
      for (var date = first; date < first + count; date++)
        ...state.events(date).where(isTimed).map((e) => timedSlice(e, date)!),
    ]..sort((a, b) {
      final day = (a['d'] as int).compareTo(b['d'] as int);
      return day == 0 ? (a['s'] as int).compareTo(b['s'] as int) : day;
    });
    final visible = selected.isNotEmpty ? selected : weekEvents;
    final upcoming = visible.where(
      (event) =>
          event['d'] > state.today ||
          event['d'] == state.today && event['s'] >= state.now,
    );
    final minute =
        visible.isEmpty
            ? state.now
            : (upcoming.firstOrNull ?? visible.first)['s'] as int;
    final offset = math.max(0.0, (minute / 60 - 1) * step);
    scroll.jumpTo(math.min(scroll.position.maxScrollExtent, offset));
  }

  void changeZoom(double value) {
    if (value == zoom) return;
    final position =
        scroll.hasClients
            ? (scroll.offset + scroll.position.viewportDimension / 2) / step
            : 0.0;
    setState(() => zoom = value);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !scroll.hasClients) return;
      final offset = position * step - scroll.position.viewportDimension / 2;
      scroll.jumpTo(offset.clamp(0.0, scroll.position.maxScrollExtent));
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    zoom ??= widget.owner.wide ? 1 : .5;
  }

  @override
  void initState() {
    super.initState();
    shownView = widget.owner.v;
    shownDay = widget.owner.day;
    WidgetsBinding.instance.addPostFrameCallback((_) => scrollToCurrentTime());
  }

  // A refreshed calendar can reuse the same ID, including within one account.
  // A retained local row can also outlive its session. Check both boundaries.
  bool _current(Obj source) {
    if (!mounted) return false;
    final state = widget.owner;
    return state.page == 0 &&
        state.sameScope(widget.scope) &&
        (identical(source, state.ghost) ||
            state.data.any((row) => identical(row, source)));
  }

  void _cancelDrag() {
    edgeTimer?.cancel();
    edgeTimer = null;
    edgeDirection = 0;
    edgeSince = null;
    activePointer = null;
    dragStart = null;
    dragPreview = null;
  }

  @override
  void didUpdateWidget(_CalendarGrid oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.scope != widget.scope) {
      lastTapped = null;
      lastHeaderDay = null;
      _cancelDrag();
    } else if (dragStart != null && !_current(dragStart!)) {
      _cancelDrag();
    }
  }

  @override
  void dispose() {
    _cancelDrag();
    scroll.dispose();
    super.dispose();
  }

  List<_GridLane> layout(List<(Obj, Obj)> source) {
    final entries =
        source.where((e) => e.$1['s'] < e.$1['e']).toList()..sort((a, b) {
          final c = (a.$1['s'] as int).compareTo(b.$1['s'] as int);
          return c != 0 ? c : (a.$1['e'] as int).compareTo(b.$1['e'] as int);
        });
    final output = <_GridLane>[];
    final ends = <int>[];
    var groupStart = 0, groupEnd = -1;
    void finish() {
      for (var i = groupStart; i < output.length; i++) {
        output[i].lanes = ends.length;
      }
      groupStart = output.length;
      ends.clear();
    }

    for (final (e, original) in entries) {
      if ((e['s'] as int) >= groupEnd) finish();
      var laneIndex = ends.indexWhere((end) => end <= (e['s'] as int));
      if (laneIndex < 0) {
        laneIndex = ends.length;
        ends.add(e['e'] as int);
      } else {
        ends[laneIndex] = e['e'] as int;
      }
      output.add(_GridLane(e, original, laneIndex));
      groupEnd = math.max(groupEnd, e['e'] as int);
    }
    finish();
    return output;
  }

  void chooseDay(int d) {
    final state = widget.owner;
    final now = DateTime.now();
    if (count == 7 &&
        lastHeaderDay == d &&
        lastHeaderTap != null &&
        now.difference(lastHeaderTap!).inMilliseconds < 380) {
      lastHeaderDay = null;
      state.go(3, d);
      return;
    }
    lastHeaderDay = d;
    lastHeaderTap = now;
    state.setState(() {
      state.day = d;
      state.selected = null;
      state.ghost = null;
      state.queue = null;
    });
  }

  Widget strip() {
    final state = widget.owner;
    final base = rolling ? first : week(state.day);
    final scale = MediaQuery.textScalerOf(context);
    final dateSize = scale.scale(16).clamp(16.0, 22.0) + 13;
    return Padding(
      padding: EdgeInsets.only(
        left: count == 7 ? 42 : 10,
        right: count == 7 ? 7 : 10,
        top: 4,
        bottom: 8,
      ),
      child: Row(
        children: List.generate(7, (i) {
          final d = base + i;
          final chosen = d == state.day, isToday = d == state.today;
          final active = chosen || isToday;
          return Expanded(
            child: GestureDetector(
              key: rolling ? ValueKey('rolling-header-$d') : null,
              behavior: HitTestBehavior.opaque,
              onTap: () => chooseDay(d),
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  minHeight: dateSize + 2 + (scale.scale(12) * 1.1).ceil(),
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(
                        count == 7 ? weekdays[wd(d)] : '周${weekdays[wd(d)]}',
                        style: TextStyle(
                          fontSize: 12,
                          height: 1.1,
                          color:
                              chosen
                                  ? accent
                                  : i >= 5
                                  ? const Color(0xffd34753)
                                  : _WorkspacePalette(context).secondary,
                          fontWeight:
                              chosen ? FontWeight.w600 : FontWeight.normal,
                        ),
                      ),
                    ),
                    const SizedBox(height: 2),
                    Container(
                      width: dateSize,
                      height: dateSize,
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color:
                            chosen
                                ? accent
                                : (isToday ? Colors.transparent : null),
                        border:
                            isToday && !chosen
                                ? Border.all(color: accent, width: 1.5)
                                : null,
                      ),
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(
                          '${dt(d)}',
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight:
                                active ? FontWeight.w600 : FontWeight.w500,
                            color:
                                chosen
                                    ? Colors.white
                                    : isToday
                                    ? accent
                                    : _WorkspacePalette(context).text,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          );
        }),
      ),
    );
  }

  Widget projectBand() {
    final state = widget.owner;
    final start = first, end = first + count - 1;
    final projects =
        state.projects
            .where(
              (p) =>
                  p['visible'] != false &&
                  p['start'] <= end &&
                  p['end'] >= start &&
                  p['start'] <= p['end'],
            )
            .toList()
          ..sort((a, b) => (a['start'] as int).compareTo(b['start'] as int));
    final lanes = <int>[], bars = <(Obj, int, int, int)>[];
    var overflow = 0;
    for (final p in projects) {
      final a = math.max(start, p['start'] as int),
          b = math.min(end, p['end'] as int);
      var l = lanes.indexWhere((x) => x <= a);
      if (l < 0) l = lanes.length;
      if (l >= 7) {
        overflow++;
        continue;
      }
      if (l == lanes.length) {
        lanes.add(b + 1);
      } else {
        lanes[l] = b + 1;
      }
      bars.add((p, a, b, l));
    }
    final height = math.max(count == 1 ? 25.0 : 28.0, lanes.length * 6.0 + 8);
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: state.projectLines,
      child: SizedBox(
        height: height,
        child: Row(
          children: [
            SizedBox(
              width: 42,
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  '项目线${overflow > 0 ? ' +$overflow' : ''}',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 10.5,
                    color: _WorkspacePalette(context).secondary,
                  ),
                ),
              ),
            ),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.only(right: 7),
                child: LayoutBuilder(
                  builder: (context, c) {
                    return Stack(
                      children: [
                        if (bars.isEmpty)
                          Center(
                            child: Text(
                              '选择项目 ⌄',
                              style: TextStyle(
                                fontSize: 11,
                                color: _WorkspacePalette(context).secondary,
                              ),
                            ),
                          ),
                        for (final bar in bars)
                          Positioned(
                            left: c.maxWidth * (bar.$2 - start) / count + 2,
                            width: math.max(
                              0.0,
                              c.maxWidth * (bar.$3 - bar.$2 + 1) / count - 4,
                            ),
                            top: (count == 1 ? 4.0 : 7.0) + bar.$4 * 6,
                            child: Container(
                              height: 4,
                              decoration: BoxDecoration(
                                color: tone(bar.$1['c'] as String),
                                borderRadius: BorderRadius.circular(3),
                              ),
                            ),
                          ),
                      ],
                    );
                  },
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget allDayBand() {
    final state = widget.owner;
    final columns = [
      for (var d = first; d < first + count; d++)
        state.events(d).where(isAllDay).toList(),
    ];
    if (columns.every((column) => column.isEmpty))
      return const SizedBox.shrink();
    return SizedBox(
      height: math.min(
        78,
        columns.map((column) => column.length).reduce(math.max) * 26.0,
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 42,
            child: Text(
              '全天',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 11,
                color: _WorkspacePalette(context).secondary,
              ),
            ),
          ),
          for (var i = 0; i < count; i++)
            Expanded(
              child: ListView(
                padding: const EdgeInsets.only(right: 2),
                children: [
                  for (final event in columns[i])
                    InkWell(
                      key: ValueKey('all-day-${event['id']}-${first + i}'),
                      onTap: () => tapEvent(event, displayDay: first + i),
                      child: Container(
                        height: 24,
                        margin: const EdgeInsets.only(bottom: 2),
                        padding: const EdgeInsets.symmetric(horizontal: 4),
                        alignment: Alignment.centerLeft,
                        decoration: BoxDecoration(
                          color: state.color(event).withValues(alpha: .15),
                          borderRadius: BorderRadius.circular(4),
                        ),
                        child: Text(
                          event['t'].toString(),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 11),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          const SizedBox(width: 7),
        ],
      ),
    );
  }

  Obj shift(Obj e, String kind, double dy, double dx, double width) {
    final delta = (dy / step * 4).round() * 15;
    final after = Map<String, dynamic>.from(e);
    final s = e['s'] as int, end = e['e'] as int;
    if (kind == 'start') {
      after['s'] = (s + delta).clamp(0, end - 15);
    } else if (kind == 'end') {
      after['e'] = (end + delta).clamp(s + 15, 1439);
    } else {
      after['s'] = (s + delta).clamp(0, 1439 - (end - s));
      after['e'] = after['s'] + end - s;
      after['d'] = ((e['d'] as int) + (dx / (width / count)).round()).clamp(
        first,
        first + count - 1,
      );
    }
    return after;
  }

  void apply(Obj original, Obj after) {
    if (!_current(original)) return;
    final state = widget.owner;
    if (state.overflow(after)) {
      state.setState(() {
        dragPreview = null;
        dragStart = null;
      });
      state.toast('最多并列两项，已保留原时间');
      return;
    }
    if (original['s'] == after['s'] &&
        original['e'] == after['e'] &&
        original['d'] == after['d']) {
      state.setState(() {
        dragPreview = null;
        dragStart = null;
      });
      return;
    }
    if (!identical(original, state.ghost) && original['series'] != null) {
      state.setState(() {
        dragPreview = null;
        dragStart = null;
      });
      state.confirmSeries(after);
      return;
    }
    if (identical(original, state.ghost)) {
      state.setState(() {
        state.ghost = after;
        state.day = after['d'] as int;
        dragPreview = null;
        dragStart = null;
      });
    } else {
      state.snapshot();
      state.setState(() {
        original.addAll(after);
        state.day = after['d'] as int;
        state.selected = original['id'] as int?;
        state.ghost = null;
        state.queue = null;
        dragPreview = null;
        dragStart = null;
      });
      state.changed();
      state.toast('${wk(after['d'] as int)} ${span(after)}', true);
    }
  }

  void tapEvent(Obj e, {int? displayDay}) {
    if (!_current(e)) return;
    final state = widget.owner;
    if (identical(e, state.ghost)) {
      state.edit(e);
      return;
    }
    final current = DateTime.now();
    final id = e['id'] as int;
    if (identical(lastTapped, e) &&
        lastTap != null &&
        current.difference(lastTap!).inMilliseconds < 360) {
      lastTapped = null;
      state.edit(e);
      return;
    }
    lastTapped = e;
    lastTap = current;
    state.setState(() {
      state.selected = id;
      state.day = displayDay ?? e['d'] as int;
      state.ghost = null;
      state.queue = null;
    });
  }

  void beginDrag(Obj source, double y, double height, double width) {
    dragStart = source;
    dragDistance = Offset.zero;
    dragScroll = scroll.hasClients ? scroll.offset : 0;
    dragWidth = width;
    scrollingCard = false;
    modeChosen = false;
    final picked =
        count == 1 ||
        identical(source, widget.owner.ghost) ||
        source['id'] == widget.owner.selected;
    dragKind =
        picked && y <= math.min(17, height * .39)
            ? 'start'
            : picked && y >= height - math.min(17, height * .39)
            ? 'end'
            : 'move';
  }

  void edgeScroll(Offset global) {
    final box = viewportKey.currentContext?.findRenderObject() as RenderBox?;
    if (box == null || !scroll.hasClients) return;
    final local = box.globalToLocal(global);
    final direction =
        local.dy < 16
            ? -1
            : local.dy > box.size.height - 16
            ? 1
            : 0;
    if (direction != edgeDirection) {
      edgeDirection = direction;
      edgeSince = DateTime.now();
    }
    edgeTimer ??= Timer.periodic(const Duration(milliseconds: 30), (_) {
      if (!mounted ||
          dragStart == null ||
          edgeDirection == 0 ||
          edgeSince == null ||
          DateTime.now().difference(edgeSince!).inMilliseconds < 380 ||
          !scroll.hasClients)
        return;
      final next = (scroll.offset + edgeDirection * 4.2).clamp(
        0.0,
        scroll.position.maxScrollExtent,
      );
      scroll.jumpTo(next);
      setState(
        () =>
            dragPreview = shift(
              dragStart!,
              dragKind,
              dragDistance.dy + scroll.offset - dragScroll,
              dragDistance.dx,
              dragWidth,
            ),
      );
    });
  }

  void updateDrag(Offset delta, Offset global, {bool longPress = false}) {
    if (dragStart == null) return;
    dragDistance += delta;
    if ((dragStart!['e'] as int) >= 1440) {
      if (dragDistance.distance >= 5) modeChosen = true;
      return;
    }
    if (!modeChosen && dragDistance.distance >= 5) {
      final picked =
          identical(dragStart, widget.owner.ghost) ||
          dragStart!['id'] == widget.owner.selected;
      final elapsed =
          pointerDownAt == null
              ? 1000
              : DateTime.now().difference(pointerDownAt!).inMilliseconds;
      scrollingCard =
          !longPress &&
          isTouch &&
          !picked &&
          dragKind == 'move' &&
          dragDistance.dy.abs() > dragDistance.dx.abs() &&
          elapsed < 220;
      modeChosen = true;
    }
    if (!modeChosen) return;
    if (scrollingCard && scroll.hasClients) {
      scroll.jumpTo(
        (dragScroll - dragDistance.dy).clamp(
          0.0,
          scroll.position.maxScrollExtent,
        ),
      );
      return;
    }
    final diff = scroll.hasClients ? scroll.offset - dragScroll : 0.0;
    setState(
      () =>
          dragPreview = shift(
            dragStart!,
            dragKind,
            dragDistance.dy + diff,
            dragDistance.dx,
            dragWidth,
          ),
    );
    edgeScroll(global);
  }

  void endDrag() {
    edgeTimer?.cancel();
    edgeTimer = null;
    edgeDirection = 0;
    if (dragStart != null && dragPreview != null && !scrollingCard) {
      apply(dragStart!, dragPreview!);
    } else {
      setState(() {
        dragStart = null;
        dragPreview = null;
      });
    }
  }

  void pickBlank(int d, double y) {
    final state = widget.owner;
    final s = ((y / step * 4).round() * 15).clamp(0, 1424);
    final candidate = <String, dynamic>{
      ...(state.queue ?? state.fresh()),
      'd': d,
      's': s,
      'e': math.min(1439, s + 60),
    };
    if (state.overflow(candidate)) {
      state.toast('这个时段已有两项日程');
      return;
    }
    state.setState(() {
      state.day = d;
      state.selected = null;
      state.ghost = candidate;
    });
  }

  Widget eventCard(Obj e, _GridLane lane, double gridWidth) {
    final state = widget.owner;
    final source = lane.source;
    final isPreview = identical(source, dragPreview);
    final isGhost =
        identical(source, state.ghost) ||
        isPreview && identical(dragStart, state.ghost);
    final selected = isGhost || e['id'] == state.selected;
    final c =
        isGhost
            ? _WorkspacePalette(context).blue
            : _WorkspacePalette(context).category(state.color(e));
    final laneWidth = gridWidth / count / lane.lanes;
    final left =
        (e['d'] - first) * gridWidth / count + lane.lane * laneWidth + 1.5;
    final top = e['s'] * step / 60 + 1.0;
    final height = math.max(
      12.0,
      (e['e'] - e['s']) * step / 60 - (count == 1 ? 2 : 3),
    );
    final wideLane = count == 7 && laneWidth >= 62;
    final compact = count == 7 && lane.lanes == 2 && !wideLane;
    final twoDay = count == 1 && lane.lanes == 2;
    final brief = (e['e'] - e['s']) <= 30 || height < 32;
    final title = (e['t'] as String? ?? '').replaceAll(' ', '');
    final weekTitle = String.fromCharCodes(title.runes.take(4));
    final narrowWeek = count == 7 && !wideLane;
    final cellFont = math.min(
      MediaQuery.textScalerOf(context).scale(brief ? 11 : 12),
      math.min(compact ? 13.0 : 18.0, (height - (brief ? 1 : 6)) / 1.3),
    );
    final lines = ((height - (brief ? 1 : 6)) / (cellFont * 1.3)).floor().clamp(
      1,
      3,
    );
    final text =
        isGhost
            ? (count == 1
                ? (e['t']?.toString().isNotEmpty == true ? e['t'] : '新建日程')
                : '+')
            : (count == 1
                ? e['t']
                : wideLane
                ? e['t']
                : compact
                ? e['short']
                : weekTitle);
    final description =
        e['remark']?.toString().isNotEmpty == true
            ? e['remark'].toString()
            : e['loc']?.toString().isNotEmpty == true
            ? e['loc'].toString()
            : state.proj(e['p'] as int? ?? 0)?['name']?.toString() ?? '';
    final past =
        !isGhost && !selected && (state.past(source) || e['done'] == true);
    return Positioned(
      key: ValueKey(
        'event-${isGhost ? 'draft' : e['id']}${!isGhost && (source['e'] as int) > 1440 ? '-${e['d']}' : ''}',
      ),
      left: left.toDouble(),
      top: top.toDouble(),
      width: math.max(1.0, laneWidth - 3),
      height: height,
      child: Listener(
        behavior: HitTestBehavior.opaque,
        onPointerDown: (event) {
          if (!_current(source)) return;
          if (event.buttons == kSecondaryButton && !isGhost) {
            final scope = widget.scope;
            final overlay =
                Overlay.of(context).context.findRenderObject() as RenderBox;
            showMenu<String>(
              context: context,
              position: RelativeRect.fromSize(
                event.position & Size.zero,
                overlay.size,
              ),
              items: const [
                PopupMenuItem(value: 'view', child: Text('查看详情')),
                PopupMenuItem(value: 'edit', child: Text('编辑日程')),
              ],
            ).then((choice) {
              if (!mounted ||
                  choice == null ||
                  scope != widget.scope ||
                  !_current(source)) {
                return;
              }
              if (choice == 'edit') {
                state.edit(source);
              } else {
                state.detail(source);
              }
            });
            return;
          }
          if (activePointer != null || event.buttons != kPrimaryButton) return;
          activePointer = event.pointer;
          isTouch = event.kind == PointerDeviceKind.touch;
          pointerDownAt = DateTime.now();
          beginDrag(source, event.localPosition.dy, height, gridWidth);
        },
        onPointerMove: (event) {
          if (event.pointer != activePointer) return;
          updateDrag(event.delta, event.position);
        },
        onPointerUp: (event) {
          if (event.pointer != activePointer) return;
          // The session can end before Flutter rebuilds the calendar.
          if (dragStart == null || !_current(dragStart!)) {
            setState(_cancelDrag);
            return;
          }
          activePointer = null;
          final tapped = modeChosen ? null : dragStart;
          endDrag();
          if (tapped != null) tapEvent(tapped, displayDay: e['d'] as int);
        },
        onPointerCancel: (event) {
          if (event.pointer != activePointer) return;
          activePointer = null;
          dragPreview = null;
          endDrag();
        },
        child: RawGestureDetector(
          behavior: HitTestBehavior.opaque,
          gestures: {
            EagerGestureRecognizer:
                GestureRecognizerFactoryWithHandlers<EagerGestureRecognizer>(
                  EagerGestureRecognizer.new,
                  (_) {},
                ),
          },
          child: Stack(
            children: [
              Positioned.fill(
                child: Opacity(
                  opacity: past ? .51 : 1,
                  child: Container(
                    decoration: BoxDecoration(
                      color: Color.alphaBlend(
                        c.withValues(alpha: selected ? .20 : .13),
                        _WorkspacePalette(context).surface,
                      ),
                      borderRadius: BorderRadius.circular(count == 1 ? 10 : 7),
                      border:
                          isGhost ? Border.all(color: accent, width: 2) : null,
                      boxShadow:
                          selected && !isGhost
                              ? [
                                BoxShadow(
                                  color: c.withValues(alpha: .6),
                                  spreadRadius: 1.2,
                                ),
                              ]
                              : null,
                    ),
                    foregroundDecoration:
                        isGhost
                            ? null
                            : BoxDecoration(
                              border: Border(
                                left: BorderSide(
                                  color: c,
                                  width: compact ? 2 : 3,
                                ),
                              ),
                            ),
                    padding: EdgeInsets.fromLTRB(
                      compact
                          ? 1
                          : count == 1
                          ? 10
                          : 4,
                      brief
                          ? 0
                          : count == 1
                          ? 8
                          : 5,
                      2,
                      1,
                    ),
                    child: ClipRect(
                      child:
                          isGhost
                              ? Center(
                                child: Text(
                                  text.toString(),
                                  style: const TextStyle(
                                    color: accent,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              )
                              : Row(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Expanded(
                                    child: SingleChildScrollView(
                                      physics:
                                          const NeverScrollableScrollPhysics(),
                                      child: Column(
                                        crossAxisAlignment:
                                            compact
                                                ? CrossAxisAlignment.center
                                                : CrossAxisAlignment.start,
                                        children: [
                                          SizedBox(
                                            width:
                                                count == 1 || brief || wideLane
                                                    ? double.infinity
                                                    : compact
                                                    ? 13
                                                    : 25,
                                            child: Text(
                                              text.toString(),
                                              semanticsLabel:
                                                  narrowWeek ? title : null,
                                              textScaler:
                                                  narrowWeek
                                                      ? TextScaler.noScaling
                                                      : null,
                                              maxLines:
                                                  brief
                                                      ? 1
                                                      : count == 1
                                                      ? 2
                                                      : narrowWeek
                                                      ? lines
                                                      : 3,
                                              overflow:
                                                  narrowWeek
                                                      ? TextOverflow.clip
                                                      : TextOverflow.ellipsis,
                                              style: TextStyle(
                                                color: c,
                                                fontSize:
                                                    narrowWeek
                                                        ? cellFont
                                                        : brief
                                                        ? 11
                                                        : count == 1
                                                        ? (twoDay ? 14 : 15)
                                                        : 12,
                                                fontWeight: FontWeight.w700,
                                                height: 1.3,
                                                decoration:
                                                    e['done'] == true
                                                        ? TextDecoration
                                                            .lineThrough
                                                        : null,
                                              ),
                                            ),
                                          ),
                                          if (!brief &&
                                              (count == 1 ||
                                                  !narrowWeek &&
                                                      e['e'] - e['s'] >= 60))
                                            Text(
                                              count == 1
                                                  ? span(source)
                                                  : hm(e['s'] as int),
                                              maxLines: 1,
                                              style: TextStyle(
                                                color: c,
                                                fontSize: count == 1 ? 12 : 10,
                                              ),
                                            ),
                                          if (!brief &&
                                              twoDay &&
                                              description.isNotEmpty) ...[
                                            const SizedBox(height: 4),
                                            Text(
                                              description,
                                              style: TextStyle(
                                                color: c,
                                                fontSize: 12,
                                              ),
                                              maxLines: 3,
                                              overflow: TextOverflow.ellipsis,
                                            ),
                                          ],
                                          if (!brief &&
                                              twoDay &&
                                              (e['due'] as int? ?? 0) != 0)
                                            Text(
                                              '${state.dueText(e)} 截止',
                                              style: TextStyle(
                                                color: c,
                                                fontSize: 12,
                                              ),
                                            ),
                                        ],
                                      ),
                                    ),
                                  ),
                                  if (count == 1 && !brief && !twoDay)
                                    Expanded(
                                      child: SingleChildScrollView(
                                        physics:
                                            const NeverScrollableScrollPhysics(),
                                        child: Container(
                                          padding: const EdgeInsets.only(
                                            left: 11,
                                          ),
                                          decoration: BoxDecoration(
                                            border: Border(
                                              left: BorderSide(
                                                color: c.withValues(alpha: .3),
                                              ),
                                            ),
                                          ),
                                          child: Column(
                                            crossAxisAlignment:
                                                CrossAxisAlignment.start,
                                            children: [
                                              Text(
                                                description,
                                                style: TextStyle(
                                                  color: c,
                                                  fontSize: 13,
                                                ),
                                                maxLines: 3,
                                                overflow: TextOverflow.ellipsis,
                                              ),
                                              if ((e['due'] as int? ?? 0) != 0)
                                                Text(
                                                  '${state.dueText(e)} 截止',
                                                  style: TextStyle(
                                                    color: c,
                                                    fontSize: 12,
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
              ),
              if ((selected || count == 1) &&
                  !isGhost &&
                  (source['e'] as int) < 1440)
                for (final alignment in [
                  Alignment.topCenter,
                  Alignment.bottomCenter,
                ])
                  Align(
                    alignment: alignment,
                    child: IgnorePointer(
                      child: Container(
                        width: count == 1 ? 28 : 12,
                        height: 5,
                        decoration: BoxDecoration(
                          color: c,
                          border: Border.all(
                            color: _WorkspacePalette(context).surface,
                          ),
                          borderRadius: BorderRadius.circular(4),
                        ),
                      ),
                    ),
                  ),
            ],
          ),
        ),
      ),
    );
  }

  Widget board(double width) {
    final state = widget.owner;
    final gridWidth = math.max(1.0, width - 49);
    final rows = <_GridLane>[];
    for (var d = first; d < first + count; d++) {
      final list =
          state
              .events(d)
              .where(
                (e) =>
                    isTimed(e) &&
                    (dragPreview == null || !identical(e, dragStart)),
              )
              .map((e) => (timedSlice(e, d)!, e))
              .toList();
      if (state.ghost != null &&
          state.ghost!['d'] == d &&
          (dragPreview == null || !identical(state.ghost, dragStart)))
        list.add((state.ghost!, state.ghost!));
      if (dragPreview?['d'] == d) list.add((dragPreview!, dragPreview!));
      rows.addAll(layout(list));
    }
    return SizedBox(
      height: step * 24,
      child: Stack(
        children: [
          Positioned(
            left: 42,
            right: 7,
            top: 0,
            bottom: 0,
            child: Row(
              children: List.generate(
                count,
                (i) => Expanded(
                  child: GestureDetector(
                    key: ValueKey('calendar-column-${first + i}'),
                    behavior: HitTestBehavior.opaque,
                    onTapUp:
                        (tap) => pickBlank(first + i, tap.localPosition.dy),
                    child: Container(
                      decoration: BoxDecoration(
                        color:
                            first + i == state.day
                                ? accent.withValues(alpha: .04)
                                : Colors.transparent,
                        border: Border(
                          left: BorderSide(
                            color: _WorkspacePalette(context).border,
                            width: .7,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
          for (var hour = 0; hour < 24; hour++) ...[
            Positioned(
              left: 0,
              top: hour * step - 7,
              width: 36,
              child: FittedBox(
                fit: BoxFit.scaleDown,
                alignment: Alignment.centerRight,
                child: Text(
                  hm(hour * 60),
                  textAlign: TextAlign.right,
                  style: TextStyle(
                    fontSize: 11,
                    color: _WorkspacePalette(context).secondary,
                  ),
                ),
              ),
            ),
            Positioned(
              left: 42,
              right: 7,
              top: hour * step,
              child: Container(
                height: .7,
                color: _WorkspacePalette(context).border,
              ),
            ),
            Positioned(
              left: 42,
              right: 7,
              top: hour * step + step / 2,
              child: CustomPaint(
                painter: _DashedLine(_WorkspacePalette(context).border),
              ),
            ),
          ],
          Positioned(
            left: 42,
            top: 0,
            width: gridWidth,
            height: step * 24,
            child: Stack(
              children: [
                for (final row in rows) eventCard(row.event, row, gridWidth),
              ],
            ),
          ),
          if (state.today >= first && state.today < first + count) ...[
            Positioned(
              left: 42,
              right: 16,
              top: state.now * step / 60,
              child: Container(height: 1.5, color: const Color(0xffd34753)),
            ),
            Positioned(
              left: 39,
              top: state.now * step / 60 - 2.75,
              child: Container(
                width: 7,
                height: 7,
                decoration: const BoxDecoration(
                  shape: BoxShape.circle,
                  color: Color(0xffd34753),
                ),
              ),
            ),
            Positioned(
              left: 0,
              width: 36,
              top: state.now * step / 60 - 8,
              child: FittedBox(
                fit: BoxFit.scaleDown,
                alignment: Alignment.centerRight,
                child: Text(
                  hm(state.now),
                  textAlign: TextAlign.right,
                  style: const TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.bold,
                    color: Color(0xffd34753),
                  ),
                ),
              ),
            ),
            Positioned(
              right: 2,
              top: state.now * step / 60 - 15,
              child: GestureDetector(
                onTap: state.openNotes,
                child: Container(
                  width: 30,
                  height: 30,
                  decoration: BoxDecoration(
                    color: _WorkspacePalette(context).surface,
                    border: Border.all(color: const Color(0xffe4b6b9)),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: const Icon(
                    Icons.edit_note_outlined,
                    size: 20,
                    color: Color(0xffd34753),
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget dock() {
    final state = widget.owner;
    final queue = state.queue;
    final e =
        state.ghost ??
        (state.selected == null ? null : state.byId(state.selected!));
    final pending = state.pending();
    Widget button(String title, VoidCallback action, {bool primary = false}) =>
        InkWell(
          onTap: () {
            if (!mounted || !state.sameScope(widget.scope)) return;
            if (e == null ? identical(queue, state.queue) : _current(e)) {
              action();
            }
          },
          borderRadius: BorderRadius.circular(primary ? 24 : 11),
          child: Container(
            height: primary ? 43 : 34,
            alignment: Alignment.center,
            padding: EdgeInsets.symmetric(horizontal: primary ? 14 : 3),
            decoration: BoxDecoration(
              color: primary ? accent : accent.withValues(alpha: .1),
              borderRadius: BorderRadius.circular(primary ? 24 : 11),
            ),
            child: Text(
              title,
              style: TextStyle(
                color: primary ? Colors.white : accent,
                fontSize: primary ? 14 : 12,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        );
    if (e == null && queue == null) {
      return Container(
        height: 62,
        decoration: BoxDecoration(
          color: _WorkspacePalette(context).surface,
          border: Border(
            top: BorderSide(color: _WorkspacePalette(context).border),
          ),
        ),
        padding: const EdgeInsets.symmetric(horizontal: 14),
        child: Row(
          children: [
            Expanded(
              child: GestureDetector(
                onVerticalDragEnd: (d) {
                  if ((d.primaryVelocity ?? 0) < -60) state.taskSheet();
                },
                child: InkWell(
                  onTap: state.taskSheet,
                  child: Stack(
                    children: [
                      if (!widget.owner.wide)
                        Align(
                          alignment: Alignment.topCenter,
                          child: Container(
                            width: 36,
                            height: 4,
                            decoration: BoxDecoration(
                              color: _WorkspacePalette(context).border,
                              borderRadius: BorderRadius.circular(3),
                            ),
                          ),
                        ),
                      Align(
                        alignment: Alignment.center,
                        child: Row(
                          children: [
                            const Icon(
                              Icons.inbox_outlined,
                              color: accent,
                              size: 22,
                            ),
                            const SizedBox(width: 8),
                            Flexible(
                              flex: 2,
                              child: FittedBox(
                                fit: BoxFit.scaleDown,
                                child: Text(
                                  '待安排 ${pending.length}',
                                  style: TextStyle(
                                    color: _WorkspacePalette(context).text,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                            ),
                            if (MediaQuery.sizeOf(context).width > 350) ...[
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  pending.isEmpty
                                      ? ''
                                      : pending.first['t'].toString(),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    color: _WorkspacePalette(context).secondary,
                                    fontSize: 12,
                                  ),
                                ),
                              ),
                            ] else
                              const Spacer(),
                            const Icon(
                              Icons.keyboard_arrow_up,
                              size: 18,
                              color: accent,
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            const SizedBox(width: 8),
            button('+ 新建日程', () => state.edit(state.fresh()), primary: true),
          ],
        ),
      );
    }
    void dismiss() => state.setState(() {
      state.selected = null;
      state.ghost = null;
      state.queue = null;
    });
    if (e == null) {
      return Container(
        height: 64,
        padding: const EdgeInsets.symmetric(horizontal: 12),
        child: Row(
          children: [
            IconButton(
              onPressed: dismiss,
              icon: Icon(
                Icons.close,
                size: 18,
                color: _WorkspacePalette(context).secondary,
              ),
            ),
            Expanded(
              child: Text(
                queue!['t'].toString(),
                overflow: TextOverflow.ellipsis,
              ),
            ),
            const Text('选择空档'),
            const SizedBox(width: 8),
            button('填时间', () => state.edit(queue), primary: true),
          ],
        ),
      );
    }
    final ghost = identical(e, state.ghost);
    final collisions =
        state.data
            .where(
              (other) =>
                  other['id'] != e['id'] && timedOverlapMinutes(e, other) > 0,
            )
            .toList();
    final remark =
        collisions.isNotEmpty
            ? '与「${collisions.first['t']}」重叠 ${timedOverlapMinutes(e, collisions.first)} 分钟'
            : (e['loc']?.toString().isNotEmpty == true ? e['loc'] : e['remark'])
                    ?.toString() ??
                '';
    return Container(
      decoration: BoxDecoration(
        color: _WorkspacePalette(context).surface,
        border: Border(
          top: BorderSide(color: _WorkspacePalette(context).border),
        ),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(9, 5, 13, 0),
            child: Row(
              children: [
                IconButton(
                  onPressed: dismiss,
                  icon: Icon(
                    Icons.cancel_outlined,
                    size: 25,
                    color: _WorkspacePalette(context).secondary,
                  ),
                ),
                Expanded(
                  child: InkWell(
                    onTap: () {
                      if (!_current(e)) return;
                      ghost ? state.edit(e) : state.detail(e);
                    },
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          e['t']?.toString().isNotEmpty == true
                              ? e['t']
                              : '新建日程',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontWeight: FontWeight.w600),
                        ),
                        Text(
                          '${wk(e['d'] as int)}　${span(e)}',
                          style: const TextStyle(color: accent, fontSize: 13),
                        ),
                      ],
                    ),
                  ),
                ),
                button(
                  ghost ? '填写日程' : '编辑',
                  () => state.edit(e),
                  primary: true,
                ),
              ],
            ),
          ),
          if (!ghost && remark.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(left: 54, right: 13),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  remark,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    color:
                        collisions.isEmpty
                            ? _WorkspacePalette(context).secondary
                            : const Color(0xffbb620f),
                  ),
                ),
              ),
            ),
          if (isTimed(e) && (e['e'] as int) < 1440)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 7, 12, 10),
              child: Row(
                children: [
                  for (final (label, kind, dy) in [
                    ('提前 15 分', 'move', -step / 4),
                    ('推迟 15 分', 'move', step / 4),
                    ('缩短 15 分', 'end', -step / 4),
                    ('延长 15 分', 'end', step / 4),
                  ]) ...[
                    Expanded(
                      child: button(
                        label,
                        () => apply(e, shift(e, kind, dy, 0, 1)),
                      ),
                    ),
                    if (label != '延长 15 分') const SizedBox(width: 6),
                  ],
                ],
              ),
            ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (shownView != widget.owner.v ||
        (!rolling && shownDay != widget.owner.day)) {
      shownView = widget.owner.v;
      shownDay = widget.owner.day;
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => scrollToCurrentTime(),
      );
    }
    final compact = shortLandscape(context);
    return Column(
      children: [
        if (!compact) ...[strip(), projectBand()],
        Row(
          mainAxisAlignment: MainAxisAlignment.end,
          children: [
            if (compact) Expanded(child: strip()),
            IconButton(
              tooltip: '定位日程',
              onPressed: scrollToCurrentTime,
              visualDensity: VisualDensity.compact,
              icon: const Icon(Icons.my_location, size: 19),
            ),
            IconButton(
              tooltip: '缩小时间轴',
              onPressed: zoom == .5 ? null : () => changeZoom(zoom! - .5),
              visualDensity: VisualDensity.compact,
              icon: const Icon(Icons.remove, size: 19),
            ),
            IconButton(
              tooltip: '放大时间轴',
              onPressed: zoom == 1.5 ? null : () => changeZoom(zoom! + .5),
              visualDensity: VisualDensity.compact,
              icon: const Icon(Icons.add, size: 19),
            ),
          ],
        ),
        if (compact) projectBand(),
        Expanded(
          child: LayoutBuilder(
            builder:
                (context, constraints) => Column(
                  children: [
                    allDayBand(),
                    Expanded(
                      child: SizedBox(
                        key: viewportKey,
                        child: Stack(
                          children: [
                            SingleChildScrollView(
                              controller: scroll,
                              child: board(constraints.maxWidth),
                            ),
                            Positioned(
                              left: 0,
                              top: 0,
                              width: 42,
                              height: 7,
                              child: IgnorePointer(
                                child: Container(
                                  color: _WorkspacePalette(context).surface,
                                ),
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
        dock(),
      ],
    );
  }
}

class _DashedLine extends CustomPainter {
  _DashedLine(this.color);

  final Color color;
  @override
  void paint(Canvas canvas, Size size) {
    final p =
        Paint()
          ..color = color.withValues(alpha: .62)
          ..strokeWidth = .7;
    for (double x = 0; x < size.width; x += 6) {
      canvas.drawLine(Offset(x, 0), Offset(math.min(x + 3, size.width), 0), p);
    }
  }

  @override
  bool shouldRepaint(covariant _DashedLine oldDelegate) =>
      color != oldDelegate.color;
}
