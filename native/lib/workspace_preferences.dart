part of 'main.dart';

enum _Appearance {
  cool('冷浅色', Color(0xffe7edf5)),
  warm('暖米色', Color(0xfff3e4ca)),
  green('淡绿色', Color(0xffdcebdd)),
  dark('深色', Color(0xff293448));

  const _Appearance(this.label, this.swatch);
  final String label;
  final Color swatch;
}

const _defaultShortcuts = [5, 0, 1, 2, 3, 4];

class _WorkspacePreferences {
  const _WorkspacePreferences({
    this.style = _Appearance.cool,
    this.followSystem = true,
    this.shortcuts = _defaultShortcuts,
    this.firstRunDismissed = false,
  });

  final _Appearance style;
  final bool followSystem;
  final List<int> shortcuts;
  final bool firstRunDismissed;

  _Appearance effective(Brightness brightness) =>
      style == _Appearance.dark ||
              (followSystem && brightness == Brightness.dark)
          ? _Appearance.dark
          : style;

  _WorkspacePreferences copyWith({
    _Appearance? style,
    bool? followSystem,
    List<int>? shortcuts,
    bool? firstRunDismissed,
  }) => _WorkspacePreferences(
    style: style ?? this.style,
    followSystem: followSystem ?? this.followSystem,
    firstRunDismissed: firstRunDismissed ?? this.firstRunDismissed,
    shortcuts:
        shortcuts == null ? this.shortcuts : List.unmodifiable(shortcuts),
  );

  Obj toJson() => {
    'style': style.name,
    'followSystem': followSystem,
    'shortcuts': shortcuts,
    if (firstRunDismissed) 'firstRunDismissed': true,
  };

  static _WorkspacePreferences read(File file) {
    try {
      final json = jsonDecode(file.readAsStringSync());
      if (json is! Map) return const _WorkspacePreferences();
      final raw = json['shortcuts'];
      return _WorkspacePreferences(
        style: _Appearance.values.firstWhere(
          (style) => style.name == json['style'],
          orElse: () => _Appearance.cool,
        ),
        followSystem: json['followSystem'] != false,
        firstRunDismissed: json['firstRunDismissed'] == true,
        shortcuts:
            raw is List
                ? List.unmodifiable(
                  raw
                      .whereType<int>()
                      .where((id) => id >= 0 && id < _labels.length)
                      .toSet()
                      .take(_defaultShortcuts.length),
                )
                : _defaultShortcuts,
      );
    } on FileSystemException {
      return const _WorkspacePreferences();
    } on FormatException {
      return const _WorkspacePreferences();
    }
  }
}

class _AppearanceScope extends InheritedWidget {
  const _AppearanceScope({required this.effective, required super.child});

  final _Appearance effective;

  static _Appearance of(BuildContext context) =>
      context
          .dependOnInheritedWidgetOfExactType<_AppearanceScope>()
          ?.effective ??
      (MediaQuery.maybePlatformBrightnessOf(context) == Brightness.dark
          ? _Appearance.dark
          : _Appearance.cool);

  @override
  bool updateShouldNotify(_AppearanceScope oldWidget) =>
      effective != oldWidget.effective;
}

class _WorkspacePreferencesScope extends InheritedWidget {
  const _WorkspacePreferencesScope({
    required this.preferences,
    required this.update,
    required super.child,
  });

  final _WorkspacePreferences preferences;
  final Future<void> Function(_WorkspacePreferences) update;

  static _WorkspacePreferencesScope of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_WorkspacePreferencesScope>()!;

  @override
  bool updateShouldNotify(_WorkspacePreferencesScope oldWidget) =>
      preferences != oldWidget.preferences;
}
