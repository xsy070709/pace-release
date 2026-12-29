part of 'main.dart';

extension WorkspaceNavigation on PaceState {
  Widget workspaceBottom() {
    final preferences = _WorkspacePreferencesScope.of(context).preferences;
    final shortcuts = preferences.shortcuts;
    final colors = _workspaceColors;
    return DecoratedBox(
      decoration: colors.chrome(
        edge: Border(top: BorderSide(color: colors.border)),
      ),
      child: Material(
        type: MaterialType.transparency,
        child: SizedBox(
          height: math.max(
            60,
            32 + MediaQuery.textScalerOf(context).scale(12) * 1.5,
          ),
          child: Row(
            children: [
              for (final index in shortcuts)
                Expanded(
                  child: Semantics(
                    selected: index == page,
                    button: true,
                    child: InkWell(
                      key: ValueKey('shortcut-$index'),
                      onTap: () => showPage(index),
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Icon(
                            _icons[index],
                            size: 22,
                            color:
                                index == page
                                    ? colors.selectedText
                                    : colors.secondary,
                          ),
                          const SizedBox(height: 3),
                          Flexible(
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Text(
                                _labels[index],
                                maxLines: 1,
                                style: _WorkspaceType.navigation.copyWith(
                                  fontSize: 12,
                                  color:
                                      index == page
                                          ? colors.selectedText
                                          : colors.secondary,
                                  fontWeight:
                                      index == page
                                          ? FontWeight.w700
                                          : FontWeight.w500,
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              Expanded(
                child: Tooltip(
                  message: '全部功能，长按自定义快捷栏',
                  child: Semantics(
                    button: true,
                    label: '全部功能',
                    hint: '长按自定义快捷栏',
                    child: InkWell(
                      key: const ValueKey('all-features'),
                      onTap: () => showWorkspaceFeatures(context),
                      onLongPress: () => editWorkspaceShortcuts(context),
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Container(
                            width: 32,
                            height: 32,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: colors.selected,
                            ),
                            child: Icon(
                              Icons.apps_rounded,
                              size: 21,
                              color: colors.blue,
                            ),
                          ),
                          Flexible(
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Text(
                                '全部',
                                style: _WorkspaceType.navigation.copyWith(
                                  color: colors.secondary,
                                  fontSize: 12,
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
            ],
          ),
        ),
      ),
    );
  }

  Future<void> showWorkspaceFeatures(BuildContext context) async {
    final colors = _workspaceColors;
    final duration = _WorkspacePalette.motionOf(context, 180);
    await showModalBottomSheet<void>(
      context: context,
      useSafeArea: true,
      isScrollControlled: true,
      backgroundColor: colors.surface,
      sheetAnimationStyle: AnimationStyle(
        duration: duration,
        reverseDuration: duration,
      ),
      builder:
          (sheetContext) => SafeArea(
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxHeight: MediaQuery.sizeOf(sheetContext).height * .72,
              ),
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(20, 20, 20, 24),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      '全部功能',
                      style: _WorkspaceType.section.copyWith(
                        color: colors.text,
                      ),
                    ),
                    const SizedBox(height: 16),
                    _featureMenu(sheetContext, colors, duration),
                    const SizedBox(height: 12),
                    Align(
                      alignment: Alignment.centerRight,
                      child: TextButton.icon(
                        onPressed: () {
                          Navigator.pop(sheetContext);
                          editWorkspaceShortcuts(context);
                        },
                        icon: const Icon(Icons.tune_rounded),
                        label: const Text('自定义快捷栏'),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
    );
  }

  Widget _featureMenu(
    BuildContext sheetContext,
    _WorkspacePalette colors,
    Duration motion,
  ) {
    final size = MediaQuery.sizeOf(sheetContext);
    final scale = MediaQuery.textScalerOf(sheetContext);
    final wheel =
        motion != Duration.zero &&
        size.width >= 360 &&
        size.height >= 620 &&
        scale.scale(14) <= 17;
    final routes = [5, 0, 8, 3, 6, 7, 1, 2, 4];
    final width = wheel ? 60.0 : math.max(80.0, scale.scale(16) * 3.1);
    final buttons = [
      for (final index in routes)
        _featureButton(
          colors: colors,
          icon: _icons[index],
          label: _labels[index],
          width: width,
          onTap: () {
            Navigator.pop(sheetContext);
            showPage(index);
          },
        ),
    ];
    final settings = _featureButton(
      colors: colors,
      icon: Icons.settings_outlined,
      label: '设置',
      width: width,
      onTap: () {
        Navigator.pop(sheetContext);
        openWorkspaceSettings();
      },
    );
    if (!wheel) {
      return Center(
        child: Wrap(
          alignment: WrapAlignment.center,
          spacing: 8,
          runSpacing: 12,
          children: [...buttons, settings],
        ),
      );
    }

    const radius = 124.0;
    const diameter = 316.0;
    return Center(
      child: TweenAnimationBuilder<double>(
        tween: Tween(begin: .86, end: 1),
        duration: motion,
        curve: Curves.easeOutCubic,
        child: SizedBox.square(
          key: const ValueKey('feature-wheel'),
          dimension: diameter,
          child: Stack(
            children: [
              Center(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    border: Border.all(color: colors.border),
                  ),
                  child: const SizedBox.square(dimension: radius * 2),
                ),
              ),
              for (final (index, button) in buttons.indexed)
                Align(
                  alignment: Alignment(
                    math.sin(index * math.pi * 2 / buttons.length) * .96,
                    -math.cos(index * math.pi * 2 / buttons.length) * .99,
                  ),
                  child: button,
                ),
              Center(child: settings),
            ],
          ),
        ),
        builder:
            (_, scale, child) => Transform.scale(scale: scale, child: child),
      ),
    );
  }

  Widget _featureButton({
    required _WorkspacePalette colors,
    required IconData icon,
    required String label,
    required double width,
    required VoidCallback onTap,
  }) => SizedBox(
    width: width,
    child: InkWell(
      key: ValueKey('feature-$label'),
      borderRadius: BorderRadius.circular(16),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            CircleAvatar(
              radius: 23,
              backgroundColor: colors.selected,
              foregroundColor: colors.blue,
              child: Icon(icon),
            ),
            const SizedBox(height: 5),
            Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
          ],
        ),
      ),
    ),
  );

  Future<void> editWorkspaceShortcuts(BuildContext context) async {
    final scope = _WorkspacePreferencesScope.of(context);
    var chosen = List<int>.from(scope.preferences.shortcuts);
    await showDialog<void>(
      context: context,
      builder:
          (dialogContext) => StatefulBuilder(
            builder:
                (dialogContext, refresh) => AlertDialog(
                  title: const Text('自定义快捷栏'),
                  content: SizedBox(
                    width: 420,
                    child: SingleChildScrollView(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Text('拖动或使用调整菜单排序，最多显示六项。全部功能始终可用。'),
                          const SizedBox(height: 8),
                          ConstrainedBox(
                            constraints: BoxConstraints(
                              maxHeight:
                                  MediaQuery.sizeOf(context).height * .38,
                            ),
                            child: ReorderableListView(
                              shrinkWrap: true,
                              buildDefaultDragHandles: false,
                              onReorder: (oldIndex, newIndex) {
                                refresh(() {
                                  if (newIndex > oldIndex) newIndex--;
                                  chosen.insert(
                                    newIndex,
                                    chosen.removeAt(oldIndex),
                                  );
                                });
                              },
                              children: [
                                for (var i = 0; i < chosen.length; i++)
                                  ListTile(
                                    key: ValueKey('edit-shortcut-${chosen[i]}'),
                                    leading: Icon(_icons[chosen[i]]),
                                    title: Text(_labels[chosen[i]]),
                                    trailing: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        PopupMenuButton<String>(
                                          tooltip: '调整${_labels[chosen[i]]}',
                                          onSelected: (action) {
                                            refresh(() {
                                              if (action == 'remove') {
                                                chosen.removeAt(i);
                                              } else {
                                                final target =
                                                    action == 'up'
                                                        ? i - 1
                                                        : i + 1;
                                                chosen.insert(
                                                  target,
                                                  chosen.removeAt(i),
                                                );
                                              }
                                            });
                                          },
                                          itemBuilder:
                                              (_) => [
                                                if (i > 0)
                                                  const PopupMenuItem(
                                                    value: 'up',
                                                    child: Text('上移'),
                                                  ),
                                                if (i < chosen.length - 1)
                                                  const PopupMenuItem(
                                                    value: 'down',
                                                    child: Text('下移'),
                                                  ),
                                                const PopupMenuItem(
                                                  value: 'remove',
                                                  child: Text('移除'),
                                                ),
                                              ],
                                        ),
                                        ReorderableDragStartListener(
                                          index: i,
                                          child: const Padding(
                                            padding: EdgeInsets.all(12),
                                            child: Icon(Icons.drag_handle),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                              ],
                            ),
                          ),
                          if (chosen.length < 6)
                            Wrap(
                              spacing: 6,
                              children: [
                                for (final index in [5, 0, 8, 3, 6, 7, 1, 2, 4])
                                  if (!chosen.contains(index))
                                    ActionChip(
                                      label: Text('添加${_labels[index]}'),
                                      onPressed:
                                          () =>
                                              refresh(() => chosen.add(index)),
                                    ),
                              ],
                            ),
                        ],
                      ),
                    ),
                  ),
                  actions: [
                    TextButton(
                      onPressed:
                          () => refresh(
                            () => chosen = List<int>.from(_defaultShortcuts),
                          ),
                      child: const Text('恢复默认'),
                    ),
                    TextButton(
                      onPressed: () => Navigator.pop(dialogContext),
                      child: const Text('取消'),
                    ),
                    FilledButton(
                      onPressed: () {
                        scope.update(
                          scope.preferences.copyWith(shortcuts: chosen),
                        );
                        Navigator.pop(dialogContext);
                      },
                      child: const Text('完成'),
                    ),
                  ],
                ),
          ),
    );
  }
}
