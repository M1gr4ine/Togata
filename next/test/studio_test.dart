import 'dart:io';
import 'dart:ui' show PointerDeviceKind;

import 'package:flutter/gestures.dart' show kSecondaryMouseButton;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:togata_next/desk.dart';
import 'package:togata_next/desktop.dart';
import 'package:togata_next/environment.dart';
import 'package:togata_next/profile.dart';
import 'package:togata_next/ui/artwork.dart';
import 'package:togata_next/ui/studio.dart';
import 'package:togata_next/ui/theme.dart';

class _Window extends Fake implements Desktop {
  @override
  bool get maximized => false;
}

Rect _marker(WidgetTester tester, Axis axis, {bool? outlined}) {
  final track = find.byKey(ValueKey(axis));
  late Rect rect;
  expect(
    track,
    paints..something((method, args) {
      if (method != #drawRRect) return false;
      rect = (args.first as RRect).outerRect;
      return true;
    }),
  );
  if (outlined != null) {
    final border = paints
      ..rrect(style: PaintingStyle.fill)
      ..rrect(style: PaintingStyle.stroke);
    expect(track, outlined ? border : isNot(border));
  }
  return rect.shift(tester.getTopLeft(track));
}

Future<void> _switchTabs(WidgetTester tester) async {
  final initial = _marker(tester, Axis.vertical);
  final saved = find.byTooltip('想看');
  final target = tester.getCenter(saved).dy;
  await tester.tap(find.byTooltip('历史与留影'));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 24));
  final moving = _marker(tester, Axis.vertical);
  expect(moving.center.dy, inExclusiveRange(initial.center.dy, target));
  expect(moving.height, greaterThan(initial.height));
  expect(moving.width, initial.width);

  await tester.tap(saved);
  await tester.pump();
  expect(_marker(tester, Axis.vertical), moving);
  final empty = find.text('还没有想看的电影');
  final before = tester.getCenter(empty).dy;
  await tester.pump(const Duration(milliseconds: 295));
  final landed = _marker(tester, Axis.vertical);
  expect(landed.center.dy, closeTo(target, .01));
  expect(landed.size, initial.size);
  expect(tester.getCenter(empty).dy, greaterThan(before));

  await tester.tap(find.byTooltip('片库 · Ctrl+B 打开 BT'));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
  final ordinary = _marker(tester, Axis.horizontal, outlined: true);
  final grid = find.byType(GridView);
  final rest = tester.getTopLeft(grid).dx;
  await tester.tap(find.text('BT 片库'));
  await tester.pump();
  final entering = tester.getTopLeft(grid).dx;
  expect(entering, lessThan(rest));
  final card = tester.widget<Poster>(find.byType(Poster).first);
  await tester.pump(const Duration(milliseconds: 78));
  final stretched = _marker(tester, Axis.horizontal, outlined: false);
  expect(stretched.center.dx, inExclusiveRange(ordinary.center.dx, tester.getCenter(find.text('BT 片库')).dx));
  expect(stretched.width, greaterThan(ordinary.width));
  expect(stretched.height, ordinary.height);
  expect(tester.getTopLeft(grid).dx, inExclusiveRange(entering, rest));
  expect(tester.widget<Poster>(find.byType(Poster).first), same(card));

  await tester.tap(find.text('普通片库'));
  await tester.pump();
  expect(_marker(tester, Axis.horizontal, outlined: false), stretched);
  expect(tester.getTopLeft(grid).dx, greaterThan(rest));
  await tester.pump(const Duration(milliseconds: 295));
  expect(_marker(tester, Axis.horizontal, outlined: true), ordinary);
  expect(tester.getTopLeft(grid).dx, rest);
}

Future<void> _hoverPoster(WidgetTester tester) async {
  final poster = find.byType(Poster).first;
  final play = find.descendant(of: poster, matching: find.byIcon(Icons.play_circle_fill_rounded));
  final details = find.descendant(of: poster, matching: find.byTooltip('版本与详情'));
  final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
  const outside = Offset(5, 5);
  await mouse.addPointer(location: outside);
  expect(play, findsNothing);
  await mouse.moveTo(tester.getCenter(poster));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 90));
  expect(tester.widget<Icon>(play).color!.a, inExclusiveRange(0, 1));
  await tester.pump(const Duration(milliseconds: 100));
  expect(tester.widget<Icon>(play).color!.a, 1);
  expect(details, findsOneWidget);
  await mouse.moveTo(outside);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 160));
  expect(play, findsNothing);
  expect(details, findsNothing);
  await mouse.removePointer();
}

void main() {
  testWidgets('侧栏与片库动效可中断，搜索、位置和返回在最小窗口可用', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1318, 826);
    addTearDown(tester.view.reset);
    final sandbox = Directory(p.absolute('..', '_work', 'win3'))..createSync(recursive: true);
    final testRoot = sandbox.createTempSync('studio-');
    final data = Paths(p.normalize(p.absolute('..')), testRoot.path, offlineCovers: true);
    final profile = Profile(data)
      ..selectedSites = {}
      ..online = false
      ..useArchive = false
      ..warmup = false;
    final desk = FilmDesk(data, profile);
    final key = GlobalKey<StudioState>();
    final theme = ValueNotifier(false);
    Future<void> step() => tester.pump(const Duration(milliseconds: 320));
    try {
      await tester.runAsync(() async {
        await desk.load();
        await desk.torrents();
      });
      await tester.pumpWidget(
        MaterialApp(
          theme: magazineTheme(false),
          home: Studio(key: key, desk: desk, desktop: _Window(), appearance: theme),
        ),
      );
      await step();
      final studio = key.currentState!;
      expect(studio.mode, PageMode.home);
      expect(studio.focus, isNotEmpty);
      expect(studio.focus.every((f) => f.durationSeconds >= 900 || f.durationSeconds <= 0), isTrue);
      expect(studio.shelves.first.name, '外网 · 电影与纪录片');
      final first = studio.focus[studio.heroIndex];
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await step();
      expect(studio.focus[studio.heroIndex].id, isNot(first.id));
      await _switchTabs(tester);
      expect(studio.normal.scope, '典藏');
      await _hoverPoster(tester);
      final offlineCount = studio.movies.length;
      expect(offlineCount, greaterThan(200));
      final field = find.byType(TextField);
      profile.online = true;
      profile.selectedSites = desk.catalog.recommended;
      await tester.enterText(field, '福尔摩斯');
      await step();
      await tester.pump(const Duration(seconds: 2));
      expect(studio.mode, PageMode.search);
      expect(find.text('搜索片源'), findsOneWidget);
      expect(studio.thinking, isFalse);
      expect(studio.notice, isEmpty);
      expect(studio.problem, isEmpty);
      expect(profile.queries, isEmpty);
      expect(studio.movies, isNotEmpty);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyB);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await step();
      expect(studio.mode, PageMode.bt);
      expect(studio.titles.length, 32647);
      expect(studio.search.text, isEmpty);
      expect(identical(studio.titles, desk.bt!.titles), isTrue);
      await tester.tap(
        find.byType(Poster).first,
        kind: PointerDeviceKind.mouse,
        buttons: kSecondaryMouseButton,
      );
      await step();
      await step();
      expect(find.text('影片详情'), findsOneWidget);
      expect(find.byTooltip('加入想看'), findsOneWidget);
      expect(find.text('查找 BT 版本'), findsOneWidget);
      expect(find.textContaining('确认后才会连接 BT 节点'), findsOneWidget);
      expect(studio.watching, isNull);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
      await step();
      await step();
      expect(find.text('影片详情'), findsNothing);
      await tester.enterText(field, '沙丘');
      await step();
      expect(studio.titles.length, 3);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      expect(studio.searchIndex, 0);
      await tester.tap(find.text('普通片库'));
      await step();
      expect(studio.mode, PageMode.search);
      expect(studio.search.text, '福尔摩斯');
      profile.online = false;
      profile.selectedSites = {};
      await tester.tap(find.byTooltip('清空搜索'));
      await step();
      expect(studio.mode, PageMode.library);
      expect(studio.movies.length, offlineCount);
      tester.view.physicalSize = const Size(800, 530);
      await step();
      await tester.tap(find.text('BT 片库'));
      await step();
      expect(studio.search.text, '沙丘');
      expect(studio.titles.length, 3);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await step();
      expect(studio.titles.length, 32647);
      expect(studio.search.text, isEmpty);
      await tester.tap(field);
      await step();
      for (int i = 0; i < 12; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pump();
      }
      expect(studio.scroll.offset, greaterThan(0));
      final position = studio.scroll.offset;
      Future<void> swap() async {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyB);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await step();
      }

      await swap();
      expect(studio.mode, PageMode.library);
      await swap();
      expect(studio.mode, PageMode.bt);
      expect(studio.scroll.offset, closeTo(position, 1));
      await tester.tap(find.textContaining('跳页'));
      await step();
      await step();
      final number = find.descendant(of: find.byType(AlertDialog), matching: field);
      await tester.enterText(number, '0');
      await tester.tap(find.text('跳转'));
      await step();
      expect(find.textContaining('页码范围'), findsOneWidget);
      await tester.enterText(number, '577');
      await tester.tap(find.text('跳转'));
      await step();
      await step();
      expect(find.textContaining('577 / '), findsOneWidget);
      for (final film in desk.catalog.featured.take(12)) {
        profile.record(film, 35, 5400);
      }
      profile.record(first, 35, 5400);
      profile.mark(Frame.capture(first, 35, 5400));
      await tester.tap(find.byTooltip('历史与留影'));
      await step();
      studio.scroll.jumpTo(350);
      await step();
      final tabs = find.text('我的留影');
      final tabLocation = tester.getCenter(tabs);
      final clearLocation = tester.getCenter(find.byTooltip('清空观看记录'));
      await tester.tap(tabs);
      await step();
      expect(tester.getCenter(tabs), tabLocation);
      expect(tester.getCenter(find.byTooltip('清空留影标记')), clearLocation);
      await tester.tap(find.byTooltip('清空留影标记'));
      await step();
      await step();
      expect(find.text('清空留影标记？'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await step();
      await step();
      expect(profile.frames, hasLength(1));
      expect(profile.last(first)?.position, 35);
      await tester.enterText(field, first.title);
      await step();
      expect(studio.mode, PageMode.search);
      expect(tester.widgetList<Poster>(find.byType(Poster)).map((p) => p.movie.id), contains(first.id));
      await tester.tap(find.byTooltip('清空搜索'));
      await step();
      expect(find.byTooltip('清空留影标记'), findsOneWidget);
      expect(find.byType(Poster), findsNothing);
      await tester.tap(find.text('观看记录'));
      await step();
      expect(studio.scroll.offset, closeTo(350, 1));
      expect(tester.takeException(), isNull);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      theme.dispose();
      await tester.runAsync(desk.shutdown);
      testRoot.deleteSync(recursive: true);
    }
  });
}
