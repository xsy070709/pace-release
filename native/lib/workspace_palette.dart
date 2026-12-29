part of 'main.dart';

/// Semantic colors shared by navigation, overview and conversation.
class _WorkspacePalette {
  _WorkspacePalette(BuildContext context, {_Appearance? appearance})
    : appearance = appearance ?? _AppearanceScope.of(context),
      contrast = MediaQuery.highContrastOf(context);

  static const cardRadius = 20.0;
  static const navigationRadius = 16.0;

  final _Appearance appearance;
  final bool contrast;

  bool get dark => appearance == _Appearance.dark;
  Color get canvas => switch (appearance) {
    _Appearance.cool => const Color(0xfff0f2f4),
    _Appearance.warm => const Color(0xfff5f0e7),
    _Appearance.green => const Color(0xffeef3ed),
    _Appearance.dark => const Color(0xff191d24),
  };
  Color get surface => switch (appearance) {
    _Appearance.cool => Colors.white,
    _Appearance.warm => const Color(0xfffffbf4),
    _Appearance.green => const Color(0xfff9fdf8),
    _Appearance.dark => const Color(0xff232a34),
  };
  Color get text => dark ? const Color(0xffeff2f7) : const Color(0xff202936);
  Color get secondary =>
      dark ? const Color(0xffb9c4d2) : const Color(0xff526071);
  Color get border =>
      contrast
          ? secondary
          : dark
          ? const Color(0xff59697e)
          : switch (appearance) {
            _Appearance.warm => const Color(0xffdcd2c1),
            _Appearance.green => const Color(0xffcddccc),
            _ => const Color(0xffd6dce4),
          };
  Color get blue => dark ? const Color(0xffa9ceff) : const Color(0xff155595);
  Color get bubble =>
      dark
          ? const Color(0xff263950)
          : switch (appearance) {
            _Appearance.warm => const Color(0xffeae5d7),
            _Appearance.green => const Color(0xffdcebdc),
            _ => const Color(0xffe3ebf5),
          };
  Color get review => dark ? const Color(0xff25303e) : inset;
  Color get error => dark ? const Color(0xffffb4ad) : const Color(0xffa22926);
  Color get warning => dark ? const Color(0xffffd18b) : const Color(0xff804900);

  Color get rail =>
      dark
          ? const Color(0xff1e242d)
          : switch (appearance) {
            _Appearance.warm => const Color(0xffeee7db),
            _Appearance.green => const Color(0xffe7efe5),
            _ => const Color(0xffeceef0),
          };
  Color get inset =>
      dark
          ? const Color(0xff2b3441)
          : switch (appearance) {
            _Appearance.warm => const Color(0xffeee8de),
            _Appearance.green => const Color(0xffe5eee3),
            _ => const Color(0xffeceff3),
          };
  Color category(Color value) =>
      dark ? Color.lerp(value, Colors.white, .52)! : value;

  Color get selected => bubble;
  Color get selectedText => contrast ? text : blue;
  Color get cardTone => dark ? const Color(0xff252d38) : surface;

  static Duration motionOf(BuildContext context, int milliseconds) =>
      MediaQuery.disableAnimationsOf(context) ||
              MediaQuery.accessibleNavigationOf(context) ||
              MediaQuery.highContrastOf(context)
          ? Duration.zero
          : Duration(milliseconds: milliseconds);

  bool get polish =>
      !contrast && !const bool.fromEnvironment('PACE_DISABLE_GLASS');

  BoxDecoration get backdrop => BoxDecoration(
    color: canvas,
    gradient:
        !polish
            ? null
            : RadialGradient(
              center: const Alignment(-.52, -1),
              radius: 1.08,
              colors: [
                Color.lerp(canvas, surface, .72)!,
                canvas,
                Color.lerp(canvas, rail, .55)!,
              ],
            ),
  );

  BoxDecoration chrome({Border? edge}) => BoxDecoration(
    color: polish ? null : rail,
    border: edge,
    gradient:
        polish
            ? LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [
                surface.withValues(alpha: .80),
                rail.withValues(alpha: .90),
              ],
            )
            : null,
  );

  BoxDecoration panel({
    Color? tone,
    Color? light,
    Color? edge,
    BorderRadius? radius,
    bool raised = false,
  }) => BoxDecoration(
    color: tone ?? surface,
    gradient:
        polish
            ? LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [
                light ??
                    Color.lerp(
                      surface,
                      dark ? Colors.white : canvas,
                      dark ? .06 : .12,
                    )!,
                tone ?? cardTone,
              ],
            )
            : null,
    borderRadius: radius ?? BorderRadius.circular(cardRadius),
    border: Border.all(color: edge ?? border),
    boxShadow:
        polish && raised
            ? [
              BoxShadow(
                color: dark ? const Color(0x400b111c) : const Color(0x14294266),
                blurRadius: 20,
                offset: const Offset(0, 7),
              ),
            ]
            : null,
  );

  ThemeData theme(ThemeData base) => ThemeData(
    colorScheme: scheme,
    fontFamily: base.textTheme.bodyMedium?.fontFamily,
    fontFamilyFallback: base.textTheme.bodyMedium?.fontFamilyFallback,
    useMaterial3: true,
  );

  ColorScheme get scheme => ColorScheme.fromSeed(
    seedColor: accent,
    brightness: dark ? Brightness.dark : Brightness.light,
  ).copyWith(
    primary: dark ? blue : accent,
    onPrimary: dark ? const Color(0xff102744) : Colors.white,
    surface: surface,
    surfaceDim: canvas,
    surfaceBright: surface,
    surfaceContainerLowest: surface,
    surfaceContainerLow: surface,
    surfaceContainer: cardTone,
    surfaceContainerHigh: inset,
    surfaceContainerHighest: inset,
    outline: border,
    outlineVariant: border,
    onSurface: text,
    onSurfaceVariant: secondary,
    error: error,
  );
}
