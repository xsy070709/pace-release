part of 'main.dart';

/// The system's UI face handles Latin text; zh-CN chooses the local CJK face.
abstract final class _WorkspaceType {
  static String? get family => Platform.isWindows ? 'Segoe UI' : null;

  static List<String>? get fallback {
    if (Platform.isWindows)
      return const ['Microsoft YaHei UI', 'Microsoft YaHei'];
    if (Platform.isMacOS || Platform.isIOS) return const ['PingFang SC'];
    return null;
  }

  static const page = TextStyle(
    fontSize: 26,
    height: 1.18,
    fontWeight: FontWeight.w700,
    letterSpacing: 0,
  );
  static const section = TextStyle(
    fontSize: 17,
    height: 1.3,
    fontWeight: FontWeight.w700,
    letterSpacing: .1,
  );
  static const navigation = TextStyle(
    fontSize: 15,
    height: 1.2,
    fontWeight: FontWeight.w500,
    letterSpacing: .1,
  );
  static const body = TextStyle(fontSize: 15, height: 1.42, letterSpacing: .1);
  static const conversation = TextStyle(
    fontSize: 16,
    height: 1.65,
    letterSpacing: .12,
  );
  static const annotation = TextStyle(
    fontSize: 13,
    height: 1.34,
    letterSpacing: .1,
  );
  static const time = TextStyle(
    fontSize: 13,
    height: 1.25,
    fontWeight: FontWeight.w600,
    letterSpacing: .12,
    fontFeatures: [ui.FontFeature.tabularFigures()],
  );
  static const metric = TextStyle(
    fontWeight: FontWeight.w700,
    fontFeatures: [ui.FontFeature.tabularFigures()],
  );

  static TextStyle display({required bool wide}) =>
      page.copyWith(fontSize: wide ? 34 : 26, height: 1.33);
}
