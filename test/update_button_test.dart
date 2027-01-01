import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:togata/ui/settings_ui.dart';
import 'package:togata/ui/theme.dart';

void main() {
  for (final light in [false, true]) {
    testWidgets('更新下载按钮从左向右变亮，明暗两侧都可取消（${light ? '浅色' : '深色'}）', (tester) async {
      final frame = GlobalKey();
      var taps = 0;
      Future<void> show(double progress) async {
        await tester.pumpWidget(
          MaterialApp(
            theme: magazineTheme(light),
            home: Center(
              child: RepaintBoundary(
                key: frame,
                child: SizedBox(
                  width: 300,
                  child: SettingsButton('取消', progress: progress, onPressed: () => taps++),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
      }

      // Compare pixels above the label, away from the rounded corners.
      Future<List<int>> sample() async {
        final boundary = tester.renderObject<RenderRepaintBoundary>(find.byKey(frame));
        return (await tester.runAsync(() async {
          final image = await boundary.toImage();
          try {
            final bytes = (await image.toByteData())!;
            return [
              for (final x in [50, 150, 250]) bytes.getUint8((image.width * 8 + x) * 4),
            ];
          } finally {
            image.dispose();
          }
        }))!;
      }

      final button = find.byType(FilledButton);
      await show(0);
      final empty = await sample();
      await show(.25);
      expect(tester.getSemantics(button).label, '取消');
      expect(tester.getSemantics(button).value, '25%');
      final [bright, dim, right] = await sample();
      expect(bright, greaterThan(dim));
      expect(empty, [dim, dim, dim]);
      expect(right, dim);
      await show(.75);
      expect(await sample(), [bright, bright, dim]);
      expect(tester.getSemantics(button).value, '75%');
      final rect = tester.getRect(button);
      await tester.tapAt(rect.centerLeft + const Offset(25, 0));
      await tester.tapAt(rect.centerRight - const Offset(25, 0));
      expect(taps, 2);
      await show(1);
      expect(await sample(), [bright, bright, bright]);
      expect(tester.getSemantics(button).value, '100%');
    });
  }
}
