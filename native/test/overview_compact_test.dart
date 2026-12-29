import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride;
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';

void main() {
  for (final (width, scale) in [
    (320.0, 1.0),
    (360.0, 1.0),
    (360.0, 1.35),
    (320.0, 2.0),
    (430.0, 1.0),
    (1280.0, 1.0),
  ]) {
    testWidgets('Android 概览 $width × $scale 标题及操作完整，待办数量与单位同一行', (t) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = Size(width, 800);
      t.platformDispatcher.textScaleFactorTestValue = scale;
      addTearDown(() {
        debugDefaultTargetPlatformOverride = null;
        t.view.resetPhysicalSize();
        t.view.resetDevicePixelRatio();
        t.platformDispatcher.clearTextScaleFactorTestValue();
      });
      await t.pumpWidget(
        PaceApp(
          initial: emptyCalendar(),
          time: () => DateTime(2026, 12, 28, 8),
        ),
      );
      await t.pumpAndSettle();

      void oneLine(Finder finder, String text) {
        final paragraph = t.renderObject<RenderParagraph>(finder);
        final offset = paragraph.text.toPlainText().indexOf(text);
        expect(offset, greaterThanOrEqualTo(0));
        final boxes = paragraph.getBoxesForSelection(
          TextSelection(baseOffset: offset, extentOffset: offset + text.length),
        );
        expect(boxes, isNotEmpty);
        expect(
          boxes.map((b) => b.top.round()).toSet(),
          hasLength(1),
          reason: text,
        );
        expect(paragraph.didExceedMaxLines, isFalse);
      }

      oneLine(
        find.byWidgetPredicate(
          (w) =>
              w is RichText &&
              w.text.toPlainText() == '概览' &&
              w.text.style?.fontSize == 26,
        ),
        '概览',
      );
      oneLine(
        find.byWidgetPredicate(
          (w) => w is RichText && w.text.toPlainText().contains('0 件待办'),
        ),
        '0 件待办',
      );
      expect(find.byTooltip('手机日历').hitTestable(), findsOneWidget);
      final add =
          find.byTooltip('新建日程').evaluate().isNotEmpty
              ? find.byTooltip('新建日程')
              : find.text('新建日程');
      expect(add.hitTestable(), findsOneWidget);
      await t.tap(add);
      await t.pumpAndSettle();
      expect(find.text('新建日程'), findsWidgets);
      expect(find.text('取消').last.hitTestable(), findsOneWidget);
      await t.tap(find.text('取消').last);
      await t.pumpAndSettle();
      expect(t.state<PaceState>(find.byType(PaceHome)).data, isEmpty);
      await t.pumpWidget(const SizedBox());
    });
  }
}
