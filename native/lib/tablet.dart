part of 'main.dart';

// The Android window can change independently of the physical display.
// Insets from the IME shrink the editor, not the navigation mode.
bool get _androidHost =>
    Platform.isAndroid ||
    debugDefaultTargetPlatformOverride == TargetPlatform.android;

bool _tabletWindow(BuildContext context) {
  if (!_androidHost) return false;
  final size = MediaQuery.sizeOf(context);
  final safe = MediaQuery.viewPaddingOf(context);
  return size.width - safe.horizontal >= 720 &&
      size.height - safe.vertical >= 480;
}

extension _TabletViews on PaceState {
  bool get _tablet => _tabletWindow(context);

  Widget _tabletNavigation() {
    final labeled =
        MediaQuery.sizeOf(context).width >= 1100 &&
        MediaQuery.textScalerOf(context).scale(15) <= 22;
    final width =
        labeled
            ? 172.0
            : (MediaQuery.textScalerOf(context).scale(12) * 3 + 28).clamp(
              88.0,
              116.0,
            );
    return DecoratedBox(
      key: const ValueKey('tablet-navigation'),
      decoration: _workspaceColors.chrome(
        edge: Border(right: BorderSide(color: _workspaceColors.border)),
      ),
      child: Material(
        type: MaterialType.transparency,
        child: SizedBox(
          width: width,
          child: ListView(
            primary: false,
            padding: const EdgeInsets.symmetric(vertical: 18, horizontal: 8),
            children: [
              Center(child: workspaceSettingsButton(labeled: true)),
              const SizedBox(height: 18),
              for (final i in [5, 0, 8, 3, 6, 7, 1, 2, 4])
                Padding(
                  padding: const EdgeInsets.only(bottom: 5),
                  child: Semantics(
                    selected: i == page,
                    button: true,
                    child: Material(
                      color:
                          i == page
                              ? _workspaceColors.selected
                              : Colors.transparent,
                      animationDuration: _WorkspacePalette.motionOf(
                        context,
                        160,
                      ),
                      borderRadius: BorderRadius.circular(
                        _WorkspacePalette.navigationRadius,
                      ),
                      child: InkWell(
                        borderRadius: BorderRadius.circular(
                          _WorkspacePalette.navigationRadius,
                        ),
                        onTap: () => showPage(i),
                        child: Padding(
                          padding: EdgeInsets.symmetric(
                            horizontal: labeled ? 16 : 4,
                            vertical: labeled ? 15 : 10,
                          ),
                          child: Flex(
                            direction:
                                labeled ? Axis.horizontal : Axis.vertical,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                _icons[i],
                                size: 21,
                                color:
                                    i == page
                                        ? _workspaceColors.selectedText
                                        : _workspaceColors.secondary,
                              ),
                              SizedBox(
                                width: labeled ? 12 : 0,
                                height: labeled ? 0 : 4,
                              ),
                              Text(
                                _labels[i],
                                textAlign: TextAlign.center,
                                style: _WorkspaceType.navigation.copyWith(
                                  fontSize: labeled ? 15 : 12,
                                  fontWeight:
                                      i == page
                                          ? FontWeight.w600
                                          : FontWeight.normal,
                                  color:
                                      i == page
                                          ? _workspaceColors.selectedText
                                          : _workspaceColors.secondary,
                                ),
                              ),
                            ],
                          ),
                        ),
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

  Widget _windowBody(Widget body) {
    if (!_androidHost) return body;
    // Keep the same element path through rotation and split-screen. In
    // particular, focus, TextEditingValue and grid zoom belong to this child.
    return Center(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: _tablet ? 1440 : double.infinity),
        child: LayoutBuilder(
          builder:
              (_, box) => Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(child: body),
                  if (page == 0 && _tablet && box.maxWidth >= 970)
                    _tabletAgenda(box.maxWidth),
                ],
              ),
        ),
      ),
    );
  }

  Widget _tabletAgenda(double width) {
    final items = events(day);
    return Container(
      key: const ValueKey('tablet-agenda'),
      width: (width * .28).clamp(274.0, 360.0),
      decoration: _workspaceColors.chrome(
        edge: Border(left: BorderSide(color: _workspaceColors.border)),
      ),
      child: ListView(
        primary: false,
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 20),
        children: [
          Text('${md(day)}  ${wk(day)}', style: _title),
          const SizedBox(height: 6),
          Text(
            items.isEmpty ? '当天没有日程' : '共 ${items.length} 项安排',
            style: _small,
          ),
          const SizedBox(height: 12),
          for (final event in items)
            Card(
              elevation: 0,
              color: _workspaceColors.surface,
              margin: const EdgeInsets.only(bottom: 8),
              child: ListTile(
                title: Text(
                  event['t'],
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
                subtitle: Text(
                  span(event),
                  style: _WorkspaceType.time.copyWith(color: _gray),
                ),
                onTap: () => detail(event),
              ),
            ),
        ],
      ),
    );
  }

  Widget _tabletTasks(List<Obj> tasks) {
    Widget group(bool hasDue) {
      final items =
          tasks.where((item) => ((item['due'] ?? 0) != 0) == hasDue).toList();
      return Expanded(
        child: ListView.builder(
          primary: false,
          key: PageStorageKey('task-due-$hasDue'),
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 24),
          itemCount: items.length + 1,
          itemBuilder:
              (_, i) =>
                  i == 0
                      ? Padding(
                        padding: const EdgeInsets.only(bottom: 16),
                        child: Text(
                          '${hasDue ? "有截止日期" : "无截止日期"} · ${items.length}',
                          style: _title,
                        ),
                      )
                      : Padding(
                        padding: const EdgeInsets.only(bottom: 12),
                        child: _todoRow(items[i - 1]),
                      ),
        ),
      );
    }

    return Row(
      key: const ValueKey('tablet-tasks'),
      children: [
        group(true),
        VerticalDivider(width: 1, color: _workspaceColors.border),
        group(false),
      ],
    );
  }

  Widget _projectLayout({
    required Widget timeline,
    required List<Widget> children,
  }) {
    const padding = EdgeInsets.only(bottom: 75);
    if (!_tablet)
      return ListView(padding: padding, children: [timeline, ...children]);
    return LayoutBuilder(
      builder: (_, bounds) {
        if (bounds.maxWidth < 760)
          return ListView(padding: padding, children: [timeline, ...children]);
        return Row(
          key: const ValueKey('tablet-projects'),
          children: [
            Expanded(
              flex: 2,
              child: ListView(
                primary: false,
                padding: padding,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(18, 8, 18, 12),
                    child: Text(
                      '${md(week(day))} – ${md(week(day) + 6)}',
                      style: _title,
                    ),
                  ),
                  timeline,
                ],
              ),
            ),
            VerticalDivider(width: 1, color: _workspaceColors.border),
            Expanded(
              flex: 3,
              child: ListView(
                primary: false,
                padding: padding,
                children: children,
              ),
            ),
          ],
        );
      },
    );
  }
}
