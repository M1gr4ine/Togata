import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:togata_next/ui/player.dart';
import 'package:togata_next/ui/theme.dart';

class _Harness extends StatefulWidget {
  const _Harness({required this.initial, super.key});
  final double initial;

  @override
  State<_Harness> createState() => _HarnessState();
}

class _HarnessState extends State<_Harness> {
  late double speed = widget.initial;
  final updates = <double>[];
  int closed = 0;

  void setSpeed(double value) => setState(() => speed = value);

  @override
  Widget build(BuildContext context) => MaterialApp(
    theme: magazineTheme(false),
    home: Scaffold(
      body: Center(
        child: PlayerSpeedMenu(
          speed: speed,
          onRate: (value) => setState(() {
            speed = value;
            updates.add(value);
          }),
          onClose: () => setState(() => closed++),
        ),
      ),
    ),
  );
}

void main() {
  testWidgets('速度小窗保持紧凑，2.75 倍完整显示，没有预设按钮', (tester) async {
    final key = GlobalKey<_HarnessState>();
    await tester.pumpWidget(_Harness(key: key, initial: 2.75));

    final bounds = tester.getRect(find.byType(PlayerSpeedMenu));
    expect(bounds.width, 154);
    expect(bounds.height, 73);
    expect(find.text('播放速度'), findsOneWidget);
    final value = tester.getRect(find.text('2.75×'));
    expect(value.left, greaterThanOrEqualTo(bounds.left));
    expect(value.right, lessThanOrEqualTo(bounds.right));
    expect(find.byType(Pill), findsNothing);
    expect(find.textContaining('英文逗号'), findsNothing);
    expect(tester.getSize(find.byTooltip('放慢 0.25 倍')), const Size(32, 30));
    expect(tester.getSize(find.byTooltip('加快 0.25 倍')), const Size(32, 30));
    expect(tester.takeException(), isNull);

    await tester.tap(find.byTooltip('加快 0.25 倍'));
    await tester.pump();
    expect(find.text('3×'), findsOneWidget);
    expect(key.currentState!.updates, [3.0]);
    final plus = tester.widget<TextButton>(find.widgetWithText(TextButton, '+'));
    expect(plus.onPressed, isNull);
    await tester.tap(find.byTooltip('放慢 0.25 倍'));
    await tester.pump();
    expect(find.text('2.75×'), findsOneWidget);
    expect(key.currentState!.updates, [3.0, 2.75]);
    await tester.tap(find.byTooltip('关闭 · Esc'));
    await tester.pump();
    expect(key.currentState!.closed, 1);
  });

  testWidgets('最低速度不可再减，增加按 0.25 步进并同步外部变化', (tester) async {
    final key = GlobalKey<_HarnessState>();
    await tester.pumpWidget(_Harness(key: key, initial: .5));
    final minus = tester.widget<TextButton>(find.widgetWithText(TextButton, '−'));
    expect(minus.onPressed, isNull);
    await tester.tap(find.byTooltip('加快 0.25 倍'));
    await tester.pump();
    expect(find.text('0.75×'), findsOneWidget);
    expect(key.currentState!.updates, [.75]);
    key.currentState!.setSpeed(1.5);
    await tester.pump();
    expect(find.text('1.5×'), findsOneWidget);
  });
}
