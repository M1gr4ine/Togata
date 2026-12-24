import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:togata_next/ui/player.dart';
import 'package:togata_next/ui/theme.dart';

class _Harness extends StatefulWidget {
  const _Harness({this.enabled = true, this.width = 600, super.key});
  final bool enabled;
  final double width;

  @override
  State<_Harness> createState() => _HarnessState();
}

class _HarnessState extends State<_Harness> {
  double position = 30;
  double? dragging;
  final changes = <double?>[];
  final jumps = <double>[];

  @override
  Widget build(BuildContext context) => MaterialApp(
    theme: magazineTheme(false),
    home: Scaffold(
      body: Center(
        child: SizedBox(
          width: widget.width,
          child: Row(
            children: [
              SizedBox(
                key: const ValueKey('left-time'),
                width: 74,
                child: Text(clockText(dragging ?? position)),
              ),
              Expanded(
                child: PlayerTimeline(
                  enabled: widget.enabled,
                  position: dragging ?? position,
                  buffer: 50,
                  duration: 120,
                  change: (value) => setState(() {
                    changes.add(value);
                    dragging = value;
                  }),
                  jump: (value) => setState(() {
                    jumps.add(value);
                    position = value;
                    dragging = null;
                  }),
                ),
              ),
              const SizedBox(key: ValueKey('right-time'), width: 74, child: Text('02:00')),
              IconButton(
                key: const ValueKey('adjacent-button'),
                onPressed: () {},
                icon: const Icon(Icons.play_arrow),
              ),
            ],
          ),
        ),
      ),
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final track = find.byKey(const ValueKey('player-timeline-track'));
  final thumb = find.byKey(const ValueKey('player-timeline-thumb'));
  final preview = find.byKey(const ValueKey('player-timeline-preview'));
  final left = find.byKey(const ValueKey('left-time'));
  final right = find.byKey(const ValueKey('right-time'));
  final button = find.byKey(const ValueKey('adjacent-button'));

  testWidgets('鼠标悬停和移出只显示预览，不移动轨道、指示柄、时间及按钮', (tester) async {
    final key = GlobalKey<_HarnessState>();
    await tester.pumpWidget(_Harness(key: key));
    final beforeTrack = tester.getRect(track);
    final beforeThumb = tester.getRect(thumb);
    final beforeLeft = tester.getRect(left);
    final beforeRight = tester.getRect(right);
    final beforeButton = tester.getRect(button);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    await mouse.moveTo(beforeTrack.center);
    await tester.pump();
    expect(preview, findsOneWidget);
    expect(
      tester.getRect(preview).top,
      greaterThanOrEqualTo(tester.getTopLeft(find.byType(PlayerTimeline)).dy),
    );
    expect(tester.getRect(preview).bottom, lessThanOrEqualTo(beforeTrack.top));
    expect(tester.getRect(track), beforeTrack);
    expect(tester.getRect(thumb), beforeThumb);
    expect(tester.getRect(left), beforeLeft);
    expect(tester.getRect(right), beforeRight);
    expect(tester.getRect(button), beforeButton);
    expect(key.currentState!.position, 30);
    expect(key.currentState!.changes, isEmpty);
    expect(key.currentState!.jumps, isEmpty);
    await mouse.moveTo(Offset.zero);
    await tester.pump();
    expect(preview, findsNothing);
    expect(tester.getRect(track), beforeTrack);
    expect(tester.getRect(thumb), beforeThumb);
    await mouse.removePointer();
  });

  testWidgets('点击和拖动只在释放时定位，按轨道准确换算', (tester) async {
    final key = GlobalKey<_HarnessState>();
    await tester.pumpWidget(_Harness(key: key));
    final line = tester.getRect(track);
    final start = Offset(line.left + line.width * .25, line.center.dy);
    final end = Offset(line.left + line.width * .75, line.center.dy);
    final gesture = await tester.startGesture(start);
    await tester.pump();
    expect(key.currentState!.changes.last, closeTo(30, .01));
    expect(key.currentState!.jumps, isEmpty);
    await gesture.moveTo(end);
    await tester.pump();
    expect(key.currentState!.changes.last, closeTo(90, .01));
    expect(key.currentState!.jumps, isEmpty);
    expect(key.currentState!.position, 30);
    await gesture.up();
    await tester.pump();
    expect(key.currentState!.jumps.single, closeTo(90, .01));
    expect(key.currentState!.position, closeTo(90, .01));
    await tester.tapAt(Offset(line.left, line.center.dy));
    await tester.pump();
    expect(key.currentState!.jumps.last, closeTo(0, .01));
    await tester.tapAt(Offset(line.right, line.center.dy));
    await tester.pump();
    expect(key.currentState!.jumps.last, closeTo(120, .01));
  });

  testWidgets('其他指针取消不终止当前拖动；自身取消不会定位', (tester) async {
    final key = GlobalKey<_HarnessState>();
    await tester.pumpWidget(_Harness(key: key));
    final line = tester.getRect(track);
    final first = await tester.startGesture(line.center, pointer: 11);
    await tester.pump();
    final second = await tester.startGesture(line.center + const Offset(15, 0), pointer: 12);
    await tester.pump();
    await second.cancel();
    await tester.pump();
    expect(key.currentState!.dragging, isNotNull);
    await first.up();
    await tester.pump();
    expect(key.currentState!.jumps, hasLength(1));
    final third = await tester.startGesture(line.center, pointer: 13);
    await third.cancel();
    await tester.pump();
    expect(key.currentState!.dragging, isNull);
    expect(key.currentState!.jumps, hasLength(1));
  });

  testWidgets('较窄轨道上的悬停预览不引发布局错误', (tester) async {
    await tester.pumpWidget(const _Harness(width: 260));
    final line = tester.getRect(track);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    await mouse.moveTo(line.center);
    await tester.pump();
    expect(preview, findsOneWidget);
    expect(tester.takeException(), isNull);
    await mouse.removePointer();
  });

  testWidgets('拖动期间变为不可定位时释放会取消', (tester) async {
    final key = GlobalKey<_HarnessState>();
    await tester.pumpWidget(_Harness(key: key));
    final line = tester.getRect(track);
    final pointer = await tester.startGesture(line.center);
    await tester.pump();
    await tester.pumpWidget(_Harness(key: key, enabled: false));
    await pointer.up();
    await tester.pump();
    expect(key.currentState!.dragging, isNull);
    expect(key.currentState!.jumps, isEmpty);
  });

  testWidgets('不可定位时悬停、点击和拖动无动作', (tester) async {
    final key = GlobalKey<_HarnessState>();
    await tester.pumpWidget(_Harness(key: key, enabled: false));
    final line = tester.getRect(track);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    await mouse.moveTo(line.center);
    await tester.pump();
    expect(preview, findsNothing);
    await tester.tapAt(line.center);
    await tester.pump();
    expect(key.currentState!.changes, isEmpty);
    expect(key.currentState!.jumps, isEmpty);
    await mouse.removePointer();
  });
}
