part of 'main.dart';

extension _WorkspaceSettingsEntry on PaceState {
  void openWorkspaceSettings() {
    if (_workspaceSettingsRoute?.isActive == true) return;
    final route = MaterialPageRoute<void>(
      builder: (_) => _WorkspaceSettingsPage(owner: this),
    );
    _workspaceSettingsRoute = route;
    unawaited(
      Navigator.of(context).push<void>(route).whenComplete(() {
        if (identical(_workspaceSettingsRoute, route)) {
          _workspaceSettingsRoute = null;
        }
      }),
    );
  }

  Widget workspaceSettingsButton({bool labeled = false}) => IconButton(
    tooltip: '步调设置',
    onPressed: openWorkspaceSettings,
    icon: Semantics(
      excludeSemantics: true,
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            CircleAvatar(
              radius: 15,
              backgroundColor: _workspaceColors.blue,
              foregroundColor: _workspaceColors.scheme.onPrimary,
              child: const Text(
                '步',
                style: TextStyle(fontWeight: FontWeight.w700),
              ),
            ),
            if (labeled) Text('步调', style: _WorkspaceType.annotation),
          ],
        ),
      ),
    ),
  );
}

class _WorkspaceSettingsPage extends StatelessWidget {
  const _WorkspaceSettingsPage({required this.owner});
  final PaceState owner;

  @override
  Widget build(BuildContext context) {
    final scope = _WorkspacePreferencesScope.of(context);
    final colors = _WorkspacePalette(context);
    final preferences = scope.preferences;
    final cloud = owner._cloud;
    return Scaffold(
      appBar: AppBar(title: const Text('设置')),
      body: SafeArea(
        top: false,
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 640),
            child: ListView(
              padding: const EdgeInsets.fromLTRB(18, 12, 18, 24),
              children: [
                const Text('外观', style: _WorkspaceType.section),
                const SizedBox(height: 8),
                Wrap(
                  children: [
                    for (final style in _Appearance.values)
                      Tooltip(
                        message: style.label,
                        child: Semantics(
                          label: style.label,
                          selected: preferences.style == style,
                          button: true,
                          excludeSemantics: false,
                          child: InkResponse(
                            onTap:
                                () => scope.update(
                                  preferences.copyWith(style: style),
                                ),
                            radius: 24,
                            child: SizedBox.square(
                              key: ValueKey('appearance-${style.name}'),
                              dimension: 54,
                              child: Center(
                                child: DecoratedBox(
                                  decoration: BoxDecoration(
                                    color: style.swatch,
                                    shape: BoxShape.circle,
                                    border: Border.all(
                                      color:
                                          preferences.style == style
                                              ? colors.blue
                                              : colors.border,
                                      width: preferences.style == style ? 3 : 1,
                                    ),
                                  ),
                                  child: SizedBox.square(
                                    dimension: 36,
                                    child:
                                        preferences.style == style
                                            ? Icon(
                                              Icons.check,
                                              size: 18,
                                              color:
                                                  style == _Appearance.dark
                                                      ? Colors.white
                                                      : const Color(0xff202936),
                                            )
                                            : null,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
                SwitchListTile(
                  key: const ValueKey('follow-system-appearance'),
                  contentPadding: EdgeInsets.zero,
                  title: const Text('夜间跟随系统'),
                  subtitle: const Text('选择浅色时，夜间自动使用深色，白天恢复所选配色。'),
                  value: preferences.followSystem,
                  onChanged:
                      (value) => scope.update(
                        preferences.copyWith(followSystem: value),
                      ),
                ),
                const Divider(),
                ListenableBuilder(
                  listenable: cloud,
                  builder:
                      (context, _) => ListTile(
                        contentPadding: EdgeInsets.zero,
                        leading: const Icon(Icons.cloud_outlined),
                        title: const Text('步调账号与云同步'),
                        subtitle: Text(cloud.status),
                        trailing: const Icon(Icons.chevron_right_rounded),
                        onTap: () => cloud.openPanel(context),
                      ),
                ),
                ListTile(
                  key: const ValueKey('local-duplicate-diagnostics'),
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.event_available_outlined),
                  title: const Text('检查重复日程'),
                  subtitle: const Text('只查看已保存的日程，不改动手机日历'),
                  trailing: const Icon(Icons.chevron_right_rounded),
                  onTap: () => owner.openDuplicateDiagnostics(context),
                ),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.apps_rounded),
                  title: const Text('手机快捷栏'),
                  trailing: const Icon(Icons.chevron_right_rounded),
                  onTap: () => owner.editWorkspaceShortcuts(context),
                ),
                if (Platform.isAndroid)
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.notifications_outlined),
                    title: const Text('手机提醒'),
                    trailing: const Icon(Icons.chevron_right_rounded),
                    onTap:
                        () => showDialog<void>(
                          context: context,
                          builder: (_) => const AndroidReminderSettings(),
                        ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
