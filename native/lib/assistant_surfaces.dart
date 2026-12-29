part of 'main.dart';

class _ConversationGlass extends StatelessWidget {
  const _ConversationGlass({
    required this.palette,
    required this.focused,
    required this.compact,
    required this.child,
  });

  final _WorkspacePalette palette;
  final bool focused;
  final bool compact;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final motion = _WorkspacePalette.motionOf(context, 180);
    final still = motion == Duration.zero;
    final solid = still || palette.dark || compact || !palette.polish;
    final radius = BorderRadius.circular(_WorkspacePalette.cardRadius);
    final surface = AnimatedContainer(
      duration: compact ? Duration.zero : motion,
      curve: Curves.easeOutCubic,
      padding: const EdgeInsets.fromLTRB(16, 6, 8, 8),
      decoration: BoxDecoration(
        color: solid ? palette.surface : null,
        gradient:
            solid
                ? null
                : LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [
                    palette.surface.withValues(alpha: .98),
                    palette.bubble.withValues(alpha: .88),
                    palette.surface.withValues(alpha: .96),
                  ],
                ),
        border: Border.all(color: focused ? palette.blue : palette.border),
        borderRadius: radius,
      ),
      child: child,
    );
    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: radius,
        boxShadow:
            solid
                ? null
                : const [
                  BoxShadow(
                    color: Color(0x1c273444),
                    blurRadius: 22,
                    offset: Offset(0, 7),
                  ),
                ],
      ),
      // The composer sits beside the scrolling list, over a static tint.
      // A painted highlight avoids reading and filtering the backdrop.
      child: surface,
    );
  }
}

/// Paint-only entry for newly sent text and a fresh preview. The child is laid
/// out and interactive from the first frame, so scroll and review stay live.
class _ConversationArrival extends StatelessWidget {
  const _ConversationArrival({required super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final motion = _WorkspacePalette.motionOf(context, 160);
    return TweenAnimationBuilder<double>(
      duration: motion,
      curve: Curves.easeOutCubic,
      tween: Tween(begin: 5, end: 0),
      child: child,
      builder:
          (_, offset, child) => Transform.translate(
            offset: Offset(0, motion == Duration.zero ? 0 : offset),
            child: child,
          ),
    );
  }
}

/// Formats plain assistant replies without opening links or interpreting HTML.
class _AssistantReplyText extends StatelessWidget {
  const _AssistantReplyText(this.text, {required this.style});

  final String text;
  final TextStyle style;

  @override
  Widget build(BuildContext context) {
    final spans = <InlineSpan>[];
    final lines = text.split('\n');
    final emphasis = RegExp(r'\*\*(.+?)\*\*');
    final headings = RegExp(r'^(#{1,6})\s+(.+)$');
    final lists = RegExp(r'^(\s*)[-*+]\s+(.+)$');
    if (!emphasis.hasMatch(text) &&
        !lines.any((line) => headings.hasMatch(line) || lists.hasMatch(line))) {
      return SelectableText(text, style: style);
    }
    for (var i = 0; i < lines.length; i++) {
      final line = lines[i];
      final heading = headings.firstMatch(line);
      final list = lists.firstMatch(line);
      final content = heading?.group(2) ?? list?.group(2) ?? line;
      final lineStyle = heading == null
          ? style
          : style.copyWith(fontWeight: FontWeight.w700, fontSize: (style.fontSize ?? 15) * 1.12);
      if (list != null) spans.add(TextSpan(text: '${list.group(1)}• ', style: style));
      var offset = 0;
      for (final match in emphasis.allMatches(content)) {
        if (match.start > offset) {
          spans.add(TextSpan(text: content.substring(offset, match.start), style: lineStyle));
        }
        spans.add(TextSpan(text: match.group(1), style: lineStyle.copyWith(fontWeight: FontWeight.w700)));
        offset = match.end;
      }
      if (offset < content.length) spans.add(TextSpan(text: content.substring(offset), style: lineStyle));
      if (i < lines.length - 1) spans.add(const TextSpan(text: '\n'));
    }
    return SelectableText.rich(TextSpan(children: spans), style: style);
  }
}
