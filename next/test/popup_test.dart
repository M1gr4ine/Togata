import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:togata_next/ui/theme.dart';

void main() {
  testWidgets('播放菜单紧靠触发按钮，跟随缩放，播放子菜单不会变成长侧栏', (tester) async {
    addTearDown(tester.view.reset);
    tester.view.devicePixelRatio = 1.5;
    tester.view.physicalSize = const Size(1980, 1275);
    final bottom = GlobalKey(), top = GlobalKey();
    final covered = <Object, Rect>{};
    const nested = ValueKey('nested');
    await tester.pumpWidget(
      MaterialApp(
        theme: magazineTheme(false),
        builder: (ctx, child) => VideoOverlayHost(
          report: (id, box, radius) {
            if (box == null) {
              covered.remove(id);
            } else {
              covered[id] = box;
            }
          },
          child: child!,
        ),
        home: Scaffold(
          body: Builder(
            builder: (ctx) => Stack(
              children: [
                Positioned(
                  right: 35,
                  bottom: 25,
                  child: TextButton(
                    key: bottom,
                    onPressed: () => anchoredPanel<void>(
                      ctx,
                      (menu) => Panel.list('字幕与翻译', [
                        TextButton(
                          onPressed: () => sideSheet<void>(
                            menu,
                            (_) => const Panel('文件与时间', body: SizedBox(height: 80, key: nested)),
                          ),
                          child: const Text('子菜单'),
                        ),
                        for (int i = 0; i < 22; ++i) ActionRow('字幕 $i'),
                      ]),
                      anchor: bottom,
                      controlBar: true,
                    ),
                    child: const Text('显示字幕'),
                  ),
                ),
                Positioned(
                  top: 10,
                  left: 100,
                  child: TextButton(
                    key: top,
                    onPressed: () => anchoredPanel<void>(
                      ctx,
                      (menu) => Panel.list('信息', [const Hint('分辨率')]),
                      anchor: top,
                      width: 300,
                    ),
                    child: const Text('显示信息'),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    Future<void> close() async {
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
    }

    await tester.tap(find.byKey(bottom));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 48));
    final midway = covered.values.single;
    await tester.pumpAndSettle();
    final popup = tester.getRect(find.byType(Panel));
    expect(popup.width, 430);
    expect(popup.height, 460);
    expect(popup.right, 1320 - 12);
    expect(popup.bottom, 850 - playerBarHeight - 8);
    expect(covered.values.single, Rect.fromPoints(popup.topLeft * 1.5, popup.bottomRight * 1.5));
    expect(midway.bottom, greaterThan(covered.values.single.bottom));
    expect(midway.width, lessThan(covered.values.single.width));

    tester.view.physicalSize = const Size(1320, 750);
    await tester.pumpAndSettle();
    final compact = tester.getRect(find.byType(Panel));
    expect(compact.bottom, 500 - playerBarHeight - 8);
    expect(compact.right, 880 - 12);
    expect(compact.top, greaterThanOrEqualTo(12));
    expect(covered.values.single.right, compact.right * 1.5);
    await tester.tap(find.text('子菜单'));
    await tester.pumpAndSettle();
    final sub = tester.getRect(find.ancestor(of: find.byKey(nested), matching: find.byType(Panel)));
    expect(sub.bottomRight, compact.bottomRight);
    expect(sub.height, lessThan(200));
    expect(find.text('字幕与翻译'), findsNothing);
    expect(covered.length, 1);
    expect(covered.values.single.height, closeTo(sub.height * 1.5, .01));
    await close();
    expect(find.text('子菜单'), findsOneWidget);
    expect(covered.length, 1);
    await close();
    expect(covered, isEmpty);
    await tester.tap(find.byKey(top));
    await tester.pumpAndSettle();
    final info = tester.getRect(find.byType(Panel));
    expect(info.top, tester.getBottomLeft(find.byKey(top)).dy + 8);
    expect(info.left, 12);
    expect(info.height, lessThan(130));
    await tester.tapAt(const Offset(25, 410));
    await tester.pumpAndSettle();
    expect(covered, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('居中弹窗与侧栏分别缩放和滑入，快速关闭时不突跳', (tester) async {
    addTearDown(tester.view.reset);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1150, 650);
    final covers = <Object, Rect>{};
    await tester.pumpWidget(
      MaterialApp(
        theme: magazineTheme(false),
        builder: (_, child) => VideoOverlayHost(
          report: (id, box, radius) {
            if (box == null) {
              covers.remove(id);
            } else {
              covers[id] = box;
            }
          },
          child: child!,
        ),
        home: Scaffold(
          body: Builder(
            builder: (ctx) => Column(
              children: [
                TextButton(
                  onPressed: () => centeredPanel<void>(ctx, (_) => Panel.list('外观', [const Hint('主题')])),
                  child: const Text('居中'),
                ),
                TextButton(
                  onPressed: () => sideSheet<void>(ctx, (_) => Panel.list('详情', [const Hint('影片')])),
                  child: const Text('右侧'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    for (final side in [false, true]) {
      await tester.tap(find.text(side ? '右侧' : '居中'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 48));
      final opening = covers.values.single;
      await tester.pumpAndSettle();
      final open = covers.values.single;
      if (side) {
        expect(open.right, 1150);
        expect(open.height, 650);
        expect(opening.left, greaterThan(open.left));
      } else {
        expect(open.center, const Offset(575, 325));
        expect(opening.width, lessThan(open.width));
        expect(opening.center.dy, greaterThan(open.center.dy));
      }
      await tester.tapAt(const Offset(60, 350));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 126));
      final closing = covers.values.single;
      expect(side ? closing.left > open.left : closing.width < open.width, isTrue);
      await tester.pumpAndSettle();
      expect(covers, isEmpty);
    }
    await tester.tap(find.text('居中'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 70));
    final midway = covers.values.single;
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(covers.values.single, midway);
    await tester.pumpAndSettle();
    expect(covers, isEmpty);
  });
}
