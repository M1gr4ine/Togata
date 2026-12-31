import 'dart:async';
import 'dart:io';
import 'dart:ui' show PointerDeviceKind;

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/gestures.dart' show kSecondaryMouseButton;
import 'package:flutter/rendering.dart' show OffsetLayer;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:togata/catalog/catalog.dart';
import 'package:togata/desk.dart';
import 'package:togata/desktop.dart';
import 'package:togata/environment.dart';
import 'package:togata/mobile/library.dart';
import 'package:togata/player/ticket.dart';
import 'package:togata/profile.dart';
import 'package:togata/ui/artwork.dart';
import 'package:togata/ui/studio.dart';
import 'package:togata/ui/theme.dart';
import 'package:togata/update.dart';

class _Window extends Fake implements Desktop {
  @override
  bool get mini => false;

  @override
  bool get maximized => false;

  int trayRequests = 0;
  StateError? trayFailure;

  @override
  Future<void> hideToTray() async {
    trayRequests++;
    if (trayFailure case final error?) throw error;
  }

  String? folder;
  @override
  Future<String?> pickDownloadFolder() async => folder;
}

// 两端的离线测试都从源码目录读取片库，无需先生成 macOS 应用包。
class _StudioPaths extends Paths {
  _StudioPaths(String profile)
    : super(
        p.normalize(p.absolute('.')),
        profile,
        offlineCovers: true,
        macOS: defaultTargetPlatform == TargetPlatform.macOS,
      );

  @override
  String get content => p.join(installation, 'content');
}

// Widget tests pump a simulated clock. Record the persisted theme choice
// here rather than waiting on the profile writer's real filesystem isolate.
class _StudioProfile extends Profile {
  _StudioProfile(super.paths);
  final savedThemes = <bool>[];
  FileSystemException? saveFailure;
  @override
  Future<void> save() async {
    if (saveFailure case final error?) throw error;
    savedThemes.add(light);
  }
}

class _OfflineStudioDesk extends FilmDesk {
  _OfflineStudioDesk(super.paths, super.profile);

  @override
  final CatalogWeb net = CatalogWeb(
    {},
    '',
    diskBytes: 0,
    transport: (_, _, _) async => throw const SocketException('Offline fixture'),
  );
}

class _DelayedDirectoryDesk extends _OfflineStudioDesk {
  _DelayedDirectoryDesk(super.paths, super.profile);

  final _directoryReady = Completer<void>();
  final _btReady = Completer<BtCatalog>();

  @override
  Future<void> indexSites() => _directoryReady.future;

  @override
  Future<BtCatalog> torrents() => _btReady.future;

  Future<void> loadDirectory() async {
    await super.indexSites();
    _directoryReady.complete();
  }
}

class _DownloadDesk extends _DelayedDirectoryDesk {
  _DownloadDesk(super.paths, super.profile);

  final downloadsRequested = <Ticket>[];
  late Future<void> directoryChange;

  @override
  Future<void> setDownloadDirectory(String? path) => directoryChange = super.setDownloadDirectory(path);

  @override
  Stream<OnlineUpdate> resolve(Film film, int tier) async* {
    final route = index.observe(
      MovieSource(
        label: '多画质线路',
        url: 'https://media.example.org/show.m3u8',
        width: 1920,
        height: 1080,
        measured: true,
        verified: true,
        targetHeight: 2160,
        availableTiers: [1080, 720],
      ),
    );
    final found = film.copyWith(indexed: false, sources: [route]);
    index.remember(found);
    yield OnlineUpdate('测试片源', film: found);
  }

  @override
  Future<String> download(Ticket ticket) async {
    downloadsRequested.add(ticket);
    return '已下载';
  }
}

Rect _marker(WidgetTester tester) {
  final track = find.byKey(const ValueKey(Axis.vertical));
  late Rect rect;
  expect(
    track,
    paints..something((method, args) {
      if (method != #drawRRect) return false;
      rect = (args.first as RRect).outerRect;
      return true;
    }),
  );
  return rect.shift(tester.getTopLeft(track));
}

Future<void> _switchTabs(WidgetTester tester) async {
  final initial = _marker(tester);
  final saved = find.byTooltip('想看');
  final target = tester.getCenter(saved).dy;
  await tester.tap(find.byTooltip('历史与留影'));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 24));
  final moving = _marker(tester);
  expect(moving.center.dy, inExclusiveRange(initial.center.dy, target));
  expect(moving.height, greaterThan(initial.height));
  expect(moving.width, initial.width);

  await tester.tap(saved);
  await tester.pump();
  expect(_marker(tester), moving);
  final empty = find.text('还没有想看的影片');
  final before = tester.getCenter(empty).dy;
  await tester.pump(const Duration(milliseconds: 295));
  final landed = _marker(tester);
  expect(landed.center.dy, closeTo(target, .01));
  expect(landed.size, initial.size);
  expect(tester.getCenter(empty).dy, greaterThan(before));

  await tester.tap(find.byTooltip('片库 · Ctrl+B'));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
  expect(find.text('普通片库'), findsNothing);
  expect(find.text('BT 片库'), findsNothing);
  expect(find.text('片库'), findsOneWidget);
  expect(find.textContaining('核验'), findsNothing);
  final cards = tester.widgetList<Poster>(find.byType(Poster));
  expect(cards.any((card) => card.bt != null), isTrue);
  expect(cards.any((card) => !card.movie.id.startsWith('bt-')), isTrue);
}

Future<void> _checkPages(WidgetTester tester, StudioState studio) async {
  Future<void> settle() async {
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 330));
  }

  Future<void> tap(Finder target) async {
    await tester.tap(target.hitTestable().first);
    await settle();
  }

  final pages = (studio.movies.length / 36).ceil();
  final prev = find.byTooltip('上一页');
  final next = find.byTooltip('下一页');
  final jump = find.byTooltip('跳转页码');
  final number = find.descendant(of: find.byType(Panel), matching: find.byType(TextField));
  final clear = find.widgetWithText(TextButton, '清空筛选');
  int shown() => tester.widget<SliverGrid>(find.byType(SliverGrid)).delegate.estimatedChildCount!;
  String firstId() => tester.widget<Poster>(find.byType(Poster).first).movie.id;
  expect(find.text('1   /   $pages').hitTestable(), findsOneWidget);
  expect(shown(), 36);
  expect(tester.widget<TextButton>(clear).onPressed, isNull);
  expect(
    tester.widget<IconButton>(find.widgetWithIcon(IconButton, Icons.chevron_left_rounded).first).onPressed,
    isNull,
  );
  expect(find.text('全部类型'), findsOneWidget);
  expect(find.text('不限地区'), findsOneWidget);
  expect(
    tester.getCenter(next.hitTestable().first).dy,
    lessThan(tester.getTopLeft(find.byType(Poster).first).dy),
  );
  await tap(next);
  expect(firstId(), studio.movies[36].id);
  expect(studio.scroll.offset, 0);
  final width = tester.view.physicalSize;
  tester.view.physicalSize = const Size(800, 530);
  await settle();
  expect(find.text('2   /   $pages').hitTestable(), findsOneWidget);
  expect(firstId(), studio.movies[36].id);
  await tap(find.byTooltip('类型'));
  await tap(find.text('全部类型').last);
  expect(studio.normal.page, 2);
  expect(studio.expanded, isEmpty);

  studio.scroll.jumpTo(studio.scroll.position.maxScrollExtent);
  await settle();
  final gridCenter = tester.getCenter(find.byType(CustomScrollView)).dx - 8;
  expect(tester.getCenter(jump.hitTestable().first).dx, closeTo(gridCenter, 1));
  await tap(next);
  expect(studio.normal.page, 3);
  expect(studio.scroll.offset, 0);
  expect(firstId(), studio.movies[72].id);
  await tap(jump);
  expect(find.text('跳到哪一页？'), findsOneWidget);
  expect(tester.getCenter(find.byType(Panel)), const Offset(400, 265));
  expect(tester.getSize(find.byType(Panel)), const Size(490, 290));
  final input = tester.widget<TextField>(number).controller!;
  expect(input.selection.textInside(input.text), '3');
  await tester.enterText(number, '0');
  await tap(find.text('跳转'));
  expect(find.text('请输入 1 到 $pages 之间的页码。'), findsOneWidget);
  await tester.enterText(number, '4');
  await tester.testTextInput.receiveAction(TextInputAction.done);
  await settle();
  await settle();
  expect(firstId(), studio.movies[108].id);
  await tap(jump);
  await tap(find.text('最后一页'));
  await settle();
  expect(studio.normal.page, pages);
  expect(shown(), studio.movies.length - 36 * (pages - 1));
  expect(
    tester.widget<IconButton>(find.widgetWithIcon(IconButton, Icons.chevron_right_rounded).first).onPressed,
    isNull,
  );
  await tap(prev);
  expect(studio.normal.page, pages - 1);
  await tap(jump);
  await tap(find.text('第一页'));
  await settle();
  expect(firstId(), studio.movies.first.id);
  await tap(next);
  await tap(find.byTooltip('类型'));
  await tap(find.text('喜剧'));
  expect(studio.normal.page, 1);
  expect(studio.normal.genre, '喜剧');
  expect(tester.widget<TextButton>(clear).onPressed, isNotNull);
  await tap(clear);
  expect(studio.normal.genre, '全部类型');
  tester.view.physicalSize = width;
  await settle();
}

Future<void> _leftClick(WidgetTester tester, Finder target) async {
  final mouse = await tester.startGesture(tester.getCenter(target), kind: PointerDeviceKind.mouse);
  await mouse.up();
  await mouse.removePointer();
}

Future<void> _showBtRow(WidgetTester tester) async {
  final versions = find.widgetWithText(ActionRow, '查找 BT 版本');
  await tester.scrollUntilVisible(
    versions,
    260,
    scrollable: find.descendant(of: find.byType(Panel), matching: find.byType(Scrollable)).first,
  );
  await tester.pumpAndSettle();
  expect(
    find.descendant(of: versions, matching: find.byIcon(Icons.chevron_right_rounded)).hitTestable(),
    findsOneWidget,
  );
}

Future<void> _hoverPoster(WidgetTester tester) async {
  final poster = find.byType(Poster).first;
  final play = find.descendant(of: poster, matching: find.byIcon(Icons.video_library_rounded));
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

Future<void> _checkHomeHeader(WidgetTester tester, StudioState studio) async {
  final logo = find.byWidgetPredicate((w) => w is CustomPaint && w.painter is Wordmark);
  final search = find.byType(TextField);
  final start = tester.getRect(logo);
  final pinned = tester.getRect(search);
  studio.scroll.jumpTo(12);
  await tester.pump();
  expect(tester.getRect(logo), start.shift(const Offset(0, -12)));
  expect(tester.getRect(search), pinned);

  studio.scroll.jumpTo(300);
  await tester.pump();
  expect(logo.hitTestable(), findsNothing);
  expect(tester.getRect(search), pinned);
  await tester.tap(search);
  await tester.pump();
  expect(studio.searchFocus.hasFocus, isTrue);
  studio.scroll.jumpTo(0);
  await tester.pump();
  expect(tester.getRect(logo.hitTestable()), start);
  expect(tester.getRect(search), pinned);

  await tester.tap(find.byTooltip('想看'));
  await tester.pumpAndSettle();
  expect(tester.getRect(logo), start);
  await tester.tap(logo);
  await tester.pumpAndSettle();
  expect(studio.mode, PageMode.home);
  expect(studio.scroll.offset, 0);
  expect(tester.getRect(logo), start);
}

void main() {
  testWidgets('桌面关闭可取消或记住收起，写入和收起失败时能重新选择', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1318, 826);
    addTearDown(tester.view.reset);
    final folder = Directory.systemTemp.createTempSync('togata-studio-close-');
    final paths = _StudioPaths(folder.path);
    final profile = _StudioProfile(paths)
      ..selectedSites = {}
      ..online = false
      ..warmup = false;
    final desk = _OfflineStudioDesk(paths, profile);
    final desktop = _Window();
    final theme = ValueNotifier(false);
    final key = GlobalKey<StudioState>();
    final remember = find.byType(CheckboxListTile);
    final dialog = find.ancestor(of: remember, matching: find.byType(Panel));
    final cancel = find.descendant(of: dialog, matching: find.widgetWithText(TextButton, '取消'));
    final tray = find.descendant(of: dialog, matching: find.byType(FilledButton));
    try {
      await tester.runAsync(desk.load);
      await tester.pumpWidget(
        MaterialApp(
          theme: magazineTheme(false),
          home: Studio(key: key, desk: desk, desktop: desktop, appearance: theme),
        ),
      );
      await tester.pumpAndSettle();
      final studio = key.currentState!;

      Future<void> requestClose() async {
        if (paths.macOS) {
          unawaited(studio.requestClose());
        } else {
          await tester.tap(find.byTooltip('关闭'));
        }
        await tester.pumpAndSettle();
      }

      await requestClose();
      await tester.tap(remember);
      await tester.tap(cancel);
      await tester.pumpAndSettle();
      expect(profile.closeAction, WindowCloseAction.ask);
      expect(desktop.trayRequests, 0);

      profile.saveFailure = const FileSystemException('测试偏好不可写');
      await requestClose();
      expect(tester.widget<CheckboxListTile>(remember).value, isFalse);
      await tester.tap(remember);
      await tester.tap(tray);
      await tester.pumpAndSettle();
      expect(profile.closeAction, WindowCloseAction.ask);
      expect(desktop.trayRequests, 0);
      expect(studio.toast, contains('测试偏好不可写'));
      profile.saveFailure = null;

      await requestClose();
      await tester.tap(remember);
      await tester.tap(tray);
      await tester.pumpAndSettle();
      expect(profile.closeAction, WindowCloseAction.tray);
      expect(desktop.trayRequests, 1);

      await requestClose();
      expect(remember, findsNothing);
      expect(desktop.trayRequests, 2);

      desktop.trayFailure = StateError('模拟托盘暂不可用');
      await requestClose();
      expect(desktop.trayRequests, 3);
      expect(studio.toast, '模拟托盘暂不可用');
      expect(studio.quitting, isFalse);
      desktop.trayFailure = null;
      await requestClose();
      expect(remember, findsOneWidget);
      await tester.tap(tray);
      await tester.pumpAndSettle();
      expect(desktop.trayRequests, 4);

      await tester.tap(find.byTooltip('片源与设置'));
      await tester.pumpAndSettle();
      final selector = find.byType(SegmentedButton<WindowCloseAction>);
      final choices = tester.widget<SegmentedButton<WindowCloseAction>>(selector);
      expect(choices.selected, {WindowCloseAction.tray});
      final ask = choices.segments.singleWhere((segment) => segment.value == WindowCloseAction.ask);
      await tester.tap(find.byWidget(ask.label!));
      await tester.pumpAndSettle();
      expect(tester.widget<SegmentedButton<WindowCloseAction>>(selector).selected, {WindowCloseAction.ask});
      await tester.tap(find.byTooltip('关闭 · Esc'));
      await tester.pumpAndSettle();

      await requestClose();
      expect(remember, findsOneWidget);
      expect(desktop.trayRequests, 4);
      await tester.tap(cancel);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      theme.dispose();
      await tester.runAsync(desk.shutdown);
      folder.deleteSync(recursive: true);
    }
  }, variant: const TargetPlatformVariant({TargetPlatform.windows, TargetPlatform.macOS}));

  testWidgets('桌面最近搜索跟随搜索框，键盘选词后提交且不选择海报', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(800, 530);
    addTearDown(tester.view.reset);
    final sandbox = Directory(p.absolute('.', '_work', 'win3'))..createSync(recursive: true);
    final folder = sandbox.createTempSync('studio-recent-');
    final paths = _StudioPaths(folder.path);
    final profile = _StudioProfile(paths)
      ..selectedSites = {}
      ..online = false
      ..warmup = false
      ..queries.addAll(['沙丘', '流浪地球']);
    final desk = _OfflineStudioDesk(paths, profile);
    final key = GlobalKey<StudioState>();
    final theme = ValueNotifier(false);
    try {
      await tester.runAsync(desk.load);
      await tester.pumpWidget(MaterialApp(
        theme: magazineTheme(false),
        home: Studio(key: key, desk: desk, desktop: _Window(), appearance: theme),
      ));
      await tester.pumpAndSettle();
      final studio = key.currentState!;
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(find.text('最近搜索'), findsOneWidget);
      expect(tester.getTopLeft(find.text('最近搜索')).dy, greaterThan(tester.getTopLeft(find.byType(TextField)).dy));
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      expect(studio.searchIndex, -1);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(studio.search.text, '流浪地球');
      expect(studio.mode, PageMode.search);
      expect(profile.queries.first, '流浪地球');
      expect(find.text('最近搜索'), findsNothing);
      expect(studio.searchFocus.hasFocus, isFalse);
      await tester.tap(find.byType(TextField));
      await tester.pump();
      expect(find.text('最近搜索'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(find.text('最近搜索'), findsNothing);
      expect(studio.mode, PageMode.search);
      expect(studio.search.text, '流浪地球');
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      theme.dispose();
      await tester.runAsync(desk.shutdown);
      folder.deleteSync(recursive: true);
    }
  });

  testWidgets('桌面关于可切换更新渠道，关闭再打开会显示已保存的选择', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1318, 826);
    addTearDown(tester.view.reset);
    final folder = Directory.systemTemp.createTempSync('togata-studio-update-');
    final paths = _StudioPaths(folder.path);
    final profile = Profile(paths)
      ..selectedSites = {}
      ..warmup = false;
    final desk = _OfflineStudioDesk(paths, profile);
    final theme = ValueNotifier(false);
    try {
      await tester.runAsync(desk.load);
      await tester.pumpWidget(
        MaterialApp(
          theme: magazineTheme(false),
          home: Studio(desk: desk, desktop: _Window(), appearance: theme),
        ),
      );
      final selector = find.byType(SegmentedButton<bool>);
      Future<void> openAbout() async {
        await tester.tap(find.byTooltip('片源与设置'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('关于'));
        await tester.pumpAndSettle();
      }

      await tester.pumpAndSettle();
      await openAbout();
      expect(find.text('Togata $desktopVersion'), findsOneWidget);
      expect(tester.widget<SegmentedButton<bool>>(selector).selected, {false});
      await tester.tap(find.text('Beta'));
      await tester.pump();
      for (var turn = 0; turn < 100 && find.text('检查更新').evaluate().isEmpty; turn++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump(const Duration(milliseconds: 20));
      }
      expect(find.text('检查更新'), findsOneWidget);
      expect(Profile.read(paths).betaUpdates, isTrue);
      await tester.tap(find.byTooltip('关闭 · Esc'));
      await tester.pumpAndSettle();
      await openAbout();
      expect(tester.widget<SegmentedButton<bool>>(selector).selected, {true});
      expect(tester.takeException(), isNull);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      theme.dispose();
      await tester.runAsync(desk.shutdown);
      folder.deleteSync(recursive: true);
    }
  }, variant: const TargetPlatformVariant({TargetPlatform.windows, TargetPlatform.macOS}));

  testWidgets('桌面电视剧从右侧选集，想看保存整季并按加入时的片库重新打开', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1320, 850);
    addTearDown(tester.view.reset);
    final folder = Directory.systemTemp.createTempSync('togata-series-sheet-');
    final data = _StudioPaths(folder.path);
    final profile = _StudioProfile(data)
      ..selectedSites = {}
      ..warmup = false;
    final desk = _OfflineStudioDesk(data, profile);
    final key = GlobalKey<StudioState>();
    final theme = ValueNotifier(false);
    final sheet = find.byType(Panel);
    final card = find.byWidgetPredicate((w) => w is Poster && w.movie.title == '是，首相第一季');
    Future<void> tap(Finder target) async {
      await tester.tap(target);
      await tester.pumpAndSettle();
    }

    try {
      await tester.runAsync(() async {
        await desk.load();
        await desk.indexSites();
        await desk.torrents();
      });
      await tester.pumpWidget(
        MaterialApp(
          theme: magazineTheme(false),
          home: Studio(key: key, desk: desk, desktop: _Window(), appearance: theme),
        ),
      );
      await tester.pumpAndSettle();
      await tap(find.byTooltip('片库 · Ctrl+B'));
      await tap(find.byKey(const ValueKey('kind-电视剧')));
      await tester.enterText(find.byType(TextField), '是，首相');
      await tester.pump(const Duration(milliseconds: 160));
      await tester.pumpAndSettle();
      final series = tester.widget<Poster>(card).movie;
      await tap(card);
      expect(tester.getRect(sheet), Rect.fromLTWH(1320 - sheetWidth, 0, sheetWidth, 850));
      expect(find.byType(Dialog), findsNothing);
      expect(find.text('BT 选集'), findsOneWidget);
      expect(find.byTooltip('刷新选集'), findsNothing);
      expect(find.text('第8集').hitTestable(), findsOneWidget);
      await tap(find.text('加入想看'));
      expect(profile.watchlist.single.id, series.id);
      expect(profile.savedFromBt(series), isTrue);
      expect(find.text('移出想看'), findsOneWidget);
      expect(find.text('BT 片源'), findsOneWidget);
      await tap(find.text('在线播放'));
      expect(find.text('选择片源'), findsOneWidget);
      await tap(find.text('BT 片源'));
      expect(key.currentState!.watching, isNull);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(sheet, findsNothing);
      expect(key.currentState!.search.text, '是，首相');

      await tap(find.byTooltip('想看'));
      await tap(card);
      expect(find.text('BT 选集'), findsOneWidget);
      expect(find.text('移出想看'), findsOneWidget);
      await tester.enterText(find.descendant(of: sheet, matching: find.byType(TextField)), '8');
      await tester.pump();
      expect(find.text('第1集'), findsNothing);
      await tap(find.text('第8集'));
      expect(find.text('BT 片源'), findsOneWidget);
      expect(find.text('是，首相第一季 · 第8集'), findsOneWidget);
      expect(key.currentState!.watching, isNull);
      await tap(find.byTooltip('关闭 · Esc'));
      await tap(card);
      await tap(find.text('移出想看'));
      expect(profile.watchlist, isEmpty);
      expect(find.text('加入想看'), findsOneWidget);
      await tap(find.byTooltip('关闭 · Esc'));
      expect(card, findsNothing);

      profile.selectedSites = desk.catalog.recommended;
      await tester.runAsync(() => desk.catalog.prepareDirectory(profile.selectedSites));
      await tap(find.byTooltip('片库 · Ctrl+B'));
      await tap(find.byKey(const ValueKey('kind-电视剧')));
      await tester.enterText(find.byType(TextField), '是，首相');
      await tester.pump(const Duration(milliseconds: 160));
      await tester.pumpAndSettle();
      await tester.tap(card, kind: PointerDeviceKind.mouse, buttons: kSecondaryMouseButton);
      await tester.pumpAndSettle();
      expect(tester.getRect(sheet), Rect.fromLTWH(1320 - sheetWidth, 0, sheetWidth, 850));
      expect(find.byTooltip('刷新选集'), findsOneWidget);
      await tap(find.text('BT 片源'));
      expect(find.byTooltip('刷新选集'), findsNothing);
      await tap(find.text('在线播放'));
      expect(find.byTooltip('刷新选集'), findsOneWidget);
      await tap(find.text('加入想看'));
      expect(profile.watchlist.single.id, series.id);
      expect(profile.savedFromBt(series), isFalse);
      await tap(find.text('第1集'));
      expect(find.text('影片详情'), findsOneWidget);
      expect(find.widgetWithText(Section, '是，首相第一季 · 第1集'), findsOneWidget);
      expect(key.currentState!.watching, isNull);
      await tap(find.byTooltip('关闭 · Esc'));
      await tap(find.byTooltip('想看'));
      await tap(card);
      expect(find.text('电视剧选集'), findsOneWidget);
      expect(find.text('移出想看'), findsOneWidget);
      expect(find.byTooltip('刷新选集'), findsOneWidget);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      theme.dispose();
      await tester.runAsync(desk.shutdown);
      folder.deleteSync(recursive: true);
    }
  });

  testWidgets('桌面影片详情的长简介展示四行，鼠标展开和收起后仍能看到在线线路', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1320, 850);
    addTearDown(tester.view.reset);
    final folder = Directory.systemTemp.createTempSync('togata-synopsis-');
    final paths = _StudioPaths(folder.path);
    final profile = _StudioProfile(paths)
      ..selectedSites = {}
      ..warmup = false;
    final desk = _DelayedDirectoryDesk(paths, profile);
    final theme = ValueNotifier(false);
    final key = GlobalKey<StudioState>();
    final film = Film(id: 'feature:synopsis', title: '长简介测试', description: '渡船停航了，旅客们在港口等待天亮。' * 100);
    try {
      await tester.runAsync(desk.load);
      await tester.pumpWidget(
        MaterialApp(
          theme: magazineTheme(false),
          home: Studio(key: key, desk: desk, desktop: _Window(), appearance: theme),
        ),
      );
      await tester.pumpAndSettle();
      final studio = key.currentState!;
      studio.change(() => studio.focus = [film]);
      await tester.pumpAndSettle();
      final hero = find.byWidgetPredicate((w) => w is Artwork && w.film == film && w.wide);
      await _leftClick(tester, hero.first);
      await tester.pumpAndSettle();

      expect(find.text('影片详情'), findsOneWidget);
      final panel = find.byType(Panel);
      final body = find.descendant(of: panel, matching: find.text(film.description));
      final expand = find.text('展开全文');
      expect(body, findsOneWidget);
      expect(expand, findsOneWidget);
      final preview = tester.getSize(body);
      expect(tester.widget<Text>(body).maxLines, 4);
      expect(tester.getTopLeft(expand).dx, tester.getTopLeft(body).dx);
      expect(tester.getTopLeft(expand).dy, greaterThanOrEqualTo(tester.getBottomLeft(body).dy));
      expect(find.text('在线线路').hitTestable(), findsOneWidget);
      await _leftClick(tester, expand);
      await tester.pumpAndSettle();
      expect(tester.getSize(body).height, greaterThan(preview.height));
      final collapse = find.text('收起');
      await Scrollable.ensureVisible(tester.element(collapse), alignment: .5);
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(body).dy, lessThan(0));
      await _leftClick(tester, collapse);
      await tester.pumpAndSettle();
      expect(tester.getSize(body), preview);
      expect(expand.hitTestable(), findsOneWidget);
      expect(find.text('在线线路').hitTestable(), findsOneWidget);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      theme.dispose();
      await tester.runAsync(desk.shutdown);
      folder.deleteSync(recursive: true);
    }
  }, variant: const TargetPlatformVariant({TargetPlatform.windows, TargetPlatform.macOS}));

  testWidgets('详情下载总是先选版本，支持查找线路和指定 HLS 画质，不打开放映', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1318, 826);
    addTearDown(tester.view.reset);
    final folder = Directory.systemTemp.createTempSync('togata-studio-download-');
    final paths = _StudioPaths(folder.path);
    final profile = _StudioProfile(paths)
      ..selectedSites = {}
      ..warmup = false;
    final desk = _DownloadDesk(paths, profile);
    final desktop = _Window();
    final key = GlobalKey<StudioState>();
    final theme = ValueNotifier(false);
    try {
      await tester.runAsync(desk.load);
      await tester.pumpWidget(
        MaterialApp(
          theme: magazineTheme(false),
          home: Studio(key: key, desk: desk, desktop: desktop, appearance: theme),
        ),
      );
      await tester.pumpAndSettle();
      final studio = key.currentState!;
      Future<void> openDetails(Film film) async {
        studio.change(() => studio.focus = [film]);
        await tester.pumpAndSettle();
        final hero = find.byWidgetPredicate(
          (widget) => widget is Artwork && widget.film == film && widget.wide,
        );
        await tester.tap(hero.first);
        await tester.pumpAndSettle();
      }

      final other = MovieSource(label: '第二条线路', url: 'https://example.org/other.mp4');
      final film = Film(
        id: 'personal:download-test',
        title: '下载线路测试',
        personal: true,
        sources: [
          MovieSource(label: '第一条线路', url: 'https://example.org/first.mp4'),
          other,
        ],
      );
      await openDetails(film);
      final download = find.widgetWithText(TextButton, '下载');
      final bookmark = find.descendant(of: find.byType(Panel), matching: find.byTooltip('加入想看'));
      expect(tester.getCenter(download).dy, tester.getCenter(bookmark).dy);
      await tester.tap(download);
      await tester.pumpAndSettle();
      expect(find.text('选择下载版本'), findsOneWidget);
      expect(desk.downloadsRequested, isEmpty);
      await tester.tap(find.textContaining('第二条线路').hitTestable().first);
      await tester.pumpAndSettle();
      expect(desk.downloadsRequested.single.route, same(other));
      expect(desk.downloadsRequested.single.film, same(film));
      expect(studio.watching, isNull);
      expect(find.descendant(of: find.byType(Panel), matching: find.text('已下载')), findsOneWidget);
      await tester.tap(find.byTooltip('关闭 · Esc'));
      await tester.pumpAndSettle();
      await openDetails(film.copyWith(sources: [other]));
      await tester.tap(download);
      await tester.pumpAndSettle();
      expect(find.text('选择下载版本'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(desk.downloadsRequested, hasLength(1));
      expect(find.text('影片详情'), findsOneWidget);
      await tester.tap(find.byTooltip('关闭 · Esc'));
      await tester.pumpAndSettle();
      profile.selectedSites = {'test'};
      await openDetails(Film(id: 'feature:test', title: '在线下载测试', indexed: true));
      await tester.tap(download);
      await tester.pumpAndSettle();
      expect(find.text('选择 BT 下载版本'), findsOneWidget);
      expect(find.textContaining('播放列表标称'), findsOneWidget);
      expect(desk.downloadsRequested, hasLength(1));
      await tester.tap(find.textContaining('720p').hitTestable());
      await tester.pumpAndSettle();
      final selected = desk.downloadsRequested.last;
      expect(selected.route!.url, 'https://media.example.org/show.m3u8');
      expect(selected.route!.targetHeight, 720);
      await tester.tap(download);
      await tester.pumpAndSettle();
      await tester.tap(find.textContaining('1080p').hitTestable());
      await tester.pumpAndSettle();
      expect(desk.downloadsRequested.last.route!.targetHeight, 1080);
      expect(studio.watching, isNull);
      await tester.tap(find.byTooltip('关闭 · Esc'));
      await tester.pumpAndSettle();
      await openDetails(
        film.copyWith(
          sources: [
            MovieSource(url: 'http://example.org/first.mp4'),
            MovieSource(url: 'https://example.org/second.mpd'),
          ],
        ),
      );
      expect(tester.widget<TextButton>(download).onPressed, isNull);
      expect(find.byTooltip('该线路不支持下载'), findsOneWidget);
      await tester.tap(find.byTooltip('关闭 · Esc'));
      await tester.pumpAndSettle();
      tester.view.physicalSize = const Size(800, 530);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await tester.tap(find.byTooltip('影片下载'));
      await tester.pumpAndSettle();
      expect(find.text('影片下载'), findsOneWidget);
      final original = p.join(folder.path, 'downloads');
      expect(find.text(original), findsOneWidget);
      final chosen = p.join(folder.path, '电影 下载');
      Directory(chosen).createSync();
      desktop.folder = chosen;
      await tester.runAsync(() async {
        await tester.tap(find.text('选择文件夹'));
        await desk.directoryChange;
      });
      await tester.pumpAndSettle();
      expect(find.text(chosen), findsOneWidget);
      desktop.folder = null;
      await tester.tap(find.text('选择文件夹'));
      await tester.pumpAndSettle();
      expect(find.text(chosen), findsOneWidget);
      await tester.tap(find.text('恢复默认'));
      await tester.pumpAndSettle();
      expect(find.text(original), findsOneWidget);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      theme.dispose();
      await tester.runAsync(desk.shutdown);
      folder.deleteSync(recursive: true);
    }
  });

  testWidgets('首页横幅底部平滑过渡到片架，滚动时字标随横幅移走、搜索框固定', (tester) async {
    addTearDown(tester.view.reset);
    final folder = Directory.systemTemp.createTempSync('togata-hero-');
    final data = _StudioPaths(folder.path);
    final profile = _StudioProfile(data)..warmup = false;
    final desk = _DelayedDirectoryDesk(data, profile);
    final theme = ValueNotifier(false);
    final frame = GlobalKey();
    final key = GlobalKey<StudioState>();
    try {
      await tester.runAsync(desk.load);
      profile.selectedSites = desk.catalog.recommended;
      profile.record(desk.catalog.featured.first, 35, 5400);
      for (final (scale, height, light) in [
        (1.0, 850.0, false),
        (1.25, 1060.0, true),
        (1.5, 1270.0, false),
        (2.0, 1700.0, true),
      ]) {
        tester.view.devicePixelRatio = scale;
        tester.view.physicalSize = Size(1320 * scale, height);
        await tester.pumpWidget(
          MaterialApp(
            theme: magazineTheme(light),
            home: RepaintBoundary(
              key: frame,
              child: Studio(key: key, desk: desk, desktop: _Window(), appearance: theme, homeSeed: 1),
            ),
          ),
        );
        final studio = key.currentState!;
        final art = find.byWidgetPredicate((w) => w is Artwork && w.dissolve);
        final rect = tester.getRect(art);
        final width = (rect.width * scale).round();
        final path = p.absolute('docs', 'images', 'player-editorial.png');
        await precacheTestImage(ResizeImage(FileImage(File(path)), width: width));
        studio.change(() => studio.focus[0] = studio.focus.first.copyWith(backdrop: path));
        await tester.pumpAndSettle();
        expect(find.descendant(of: art, matching: find.byType(RawImage)), findsOneWidget);
        // 只取跨过横幅底边的四行物理像素，避开侧栏和滚动条。
        final top = (rect.bottom * scale).floor() - 1;
        final strip = Rect.fromLTWH(rect.left + 12, top / scale, rect.width - 24, 4 / scale);
        final layer = frame.currentContext!.findRenderObject()!.debugLayer! as OffsetLayer;
        final colors = await tester.runAsync(() async {
          final image = await layer.toImage(strip, pixelRatio: scale);
          try {
            return (await image.toByteData())!.buffer.asUint32List().toSet();
          } finally {
            image.dispose();
          }
        });
        expect(colors, hasLength(1), reason: 'scale=$scale, height=$height');
        await _checkHomeHeader(tester, studio);
        await tester.pumpWidget(const SizedBox.shrink());
      }
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      theme.dispose();
      await tester.runAsync(desk.shutdown);
      folder.deleteSync(recursive: true);
    }
  }, variant: const TargetPlatformVariant({TargetPlatform.windows, TargetPlatform.macOS}));

  testWidgets('首页滚动后可原地换批，收藏、返回和加载目录保留当前批次', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1318, 826);
    addTearDown(tester.view.reset);
    final folder = Directory.systemTemp.createTempSync('togata-home-');
    final data = Paths(p.normalize(p.absolute('.')), folder.path, offlineCovers: true);
    final profile = _StudioProfile(data)..warmup = false;
    final desk = _DelayedDirectoryDesk(data, profile);
    final theme = ValueNotifier(false);
    Future<StudioState> start(int seed) async {
      final key = GlobalKey<StudioState>();
      await tester.pumpWidget(
        MaterialApp(
          theme: magazineTheme(false),
          home: Studio(key: key, desk: desk, desktop: _Window(), appearance: theme, homeSeed: seed),
        ),
      );
      await tester.pumpAndSettle();
      return key.currentState!;
    }

    Future<void> tap(String hint) async {
      await tester.tap(find.byTooltip(hint).hitTestable().first);
      await tester.pumpAndSettle();
    }

    List<String> ids(Iterable<Film> films) => films.map((f) => f.identity).toList();
    Map<String, List<String>> shelves(StudioState studio) => {
      for (final shelf in studio.shelves) shelf.name: ids(shelf.films),
    };

    try {
      await tester.runAsync(desk.load);
      profile.selectedSites = desk.catalog.recommended;
      for (final film in desk.catalog.featured.take(8)) {
        profile.record(film, 35, 5400);
      }
      final studio = await start(1);
      final heroes = ids(studio.focus);
      final rows = shelves(studio);
      expect(heroes.toSet(), hasLength(5));
      expect(studio.focus.every((f) => f.backdrop.isNotEmpty && f.browseable), isTrue);
      expect(rows['继续观看'], ids(profile.history.take(6).map((v) => v.film)));
      expect(rows['本期片单']!.toSet().intersection(heroes.toSet()), isEmpty);
      await tap('下一部 · →');
      await tap('加入想看');
      expect(profile.watchlist.single.identity, heroes[1]);
      await tap('想看');
      await tap('发现');
      expect(studio.heroIndex, 1);
      expect(ids(studio.focus), heroes);
      expect(shelves(studio), rows);
      await tester.runAsync(desk.loadDirectory);
      await tester.pumpAndSettle();
      final indexed = shelves(studio);
      expect(indexed.remove('片源目录'), isNotEmpty);
      expect(indexed.remove('电视剧'), isNotEmpty);
      expect(studio.shelves.singleWhere((s) => s.name == '电视剧').films.every((film) => film.isSeries), isTrue);
      expect(indexed, rows);
      expect(ids(studio.focus), heroes);

      await _leftClick(tester, find.byType(Poster).hitTestable().first);
      await tester.pumpAndSettle();
      expect(find.textContaining('继续上次版本'), findsOneWidget);
      expect(find.text('在线线路'), findsOneWidget);
      await _showBtRow(tester);
      expect(studio.watching, isNull);
      await tap('关闭 · Esc');

      final before = shelves(studio);
      tester.view.physicalSize = const Size(800, 530);
      await tester.pumpAndSettle();
      final changeBatch = find.byTooltip('换一批');
      final button = tester.getRect(changeBatch);
      expect(button.center.dx, greaterThan(730));
      expect(button.center.dy, greaterThan(460));
      expect(find.descendant(of: changeBatch, matching: find.byIcon(Icons.refresh_rounded)), findsOneWidget);
      expect(find.text('换一批'), findsNothing);
      studio.scroll.jumpTo(650);
      await tester.pumpAndSettle();
      expect(find.byTooltip('下一部 · →').hitTestable(), findsNothing);
      expect(tester.getRect(changeBatch.hitTestable()), button);
      expect(tester.getRect(find.byTooltip('更多').hitTestable().first).right, lessThan(button.left));
      await tap('换一批');
      expect(studio.scroll.offset, 650);
      expect(tester.getRect(changeBatch), button);
      final refreshed = ids(studio.focus);
      final after = shelves(studio);
      expect(studio.heroIndex, 0);
      expect(refreshed.toSet(), hasLength(5));
      expect(refreshed.toSet().intersection(heroes.toSet()), isEmpty);
      expect(after['本期片单'], isNot(before['本期片单']));
      expect(after['本期片单']!.toSet().intersection(refreshed.toSet()), isEmpty);
      expect(after['继续观看'], before['继续观看']);
      expect(after['电视剧'], before['电视剧']);
      expect(find.text('影片详情'), findsNothing);
      await tap('想看');
      expect(changeBatch, findsNothing);
      await tap('发现');
      expect(ids(studio.focus), refreshed);
      expect(shelves(studio), after);
      tester.view.physicalSize = const Size(1318, 826);

      final next = await start(2);
      expect(ids(next.focus), isNot(heroes));
      final other = shelves(next);
      expect(other['本期片单'], isNot(rows['本期片单']));
      expect(other['继续观看'], rows['继续观看']);

      profile.qualityPicked = true;
      await tap('发现');
      expect(next.focus, isNotEmpty);
      expect(next.focus.every((f) => desk.grades(f).contains(profile.tier)), isTrue);

      profile.qualityPicked = false;
      profile.selectedSites = {};
      Film localFilm(int i) => Film(id: 'local:$i', title: '本机影片$i', personal: true);
      profile.imports.addAll(List.generate(5, localFilm));
      await tap('发现');
      expect(next.focus, hasLength(5));
      expect(changeBatch, findsNothing);
      profile.imports.add(localFilm(5));
      await tap('发现');
      final local = ids(next.focus);
      await tap('换一批');
      expect(local, isNot(contains(next.focus.first.identity)));
      expect(shelves(next)['本机与片单'], ids(profile.imports));
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      theme.dispose();
      await tester.runAsync(desk.shutdown);
      folder.deleteSync(recursive: true);
    }
  });

  testWidgets('评分多选与降序使用同一缓存，右侧影片详情显示所选电影的评分', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1320, 850);
    addTearDown(tester.view.reset);
    final folder = Directory.systemTemp.createTempSync('togata-score-sheet-');
    final paths = _StudioPaths(folder.path);
    final profile = _StudioProfile(paths)..warmup = false;
    final desk = _DelayedDirectoryDesk(paths, profile);
    final key = GlobalKey<StudioState>();
    final theme = ValueNotifier(false);
    Future<void> tap(Finder target) async {
      await tester.tap(target.hitTestable().first);
      await tester.pumpAndSettle();
    }
    try {
      await tester.runAsync(() async {
        await File(p.join(folder.path, 'imdb-ratings.json')).writeAsString('{"tt0816692":8.6,"tt1375666":9.1}');
        await desk.load();
        profile.selectedSites = desk.catalog.recommended;
        profile.online = true;
        await desk.loadDirectory();
      });
      await tester.pumpWidget(MaterialApp(
        theme: magazineTheme(false),
        home: Studio(key: key, desk: desk, desktop: _Window(), appearance: theme),
      ));
      await tester.pumpAndSettle();
      await tap(find.byTooltip('片库 · Ctrl+B'));
      final state = key.currentState!;
      await tap(find.byTooltip('IMDb 评分'));
      await tap(find.text('8–9 分'));
      expect(state.movies.map((film) => film.title), ['星际穿越']);
      await tap(find.text('9 分及以上'));
      await tap(find.byTooltip('排序'));
      await tap(find.text('IMDb 评分从高到低'));
      expect(state.movies.map((film) => film.title), ['盗梦空间','星际穿越']);
      final poster = find.byWidgetPredicate((widget) => widget is Poster && widget.movie.title == '盗梦空间');
      await tester.tap(poster, kind: PointerDeviceKind.mouse, buttons: kSecondaryMouseButton);
      await tester.pumpAndSettle();
      final panel = find.byType(Panel);
      expect(tester.getRect(panel), Rect.fromLTWH(1320 - sheetWidth, 0, sheetWidth, 850));
      expect(find.descendant(of: panel, matching: find.text('IMDb 9.1 / 10')), findsOneWidget);
      final ratings = desk.catalog.ratings;
      final scored = state.movies.toList();
      final score = ratings.doubanScore(scored.first);
      final label = score == null ? '豆瓣 · 暂无评分' : '豆瓣 ${score.toStringAsFixed(1)} / 10';
      expect(find.descendant(of: panel, matching: find.text(label)), findsOneWidget);
      await tap(find.byTooltip('关闭 · Esc'));
      await tap(find.byTooltip('豆瓣评分'));
      await tap(find.byKey(const ValueKey('filter-豆瓣评分-9 分及以上')));
      await tap(find.byKey(const ValueKey('filter-豆瓣评分-8–9 分')));
      expect(
        state.movies.map((film) => film.id),
        scored.where((film) => (ratings.doubanScore(film) ?? 0) >= 8).map((film) => film.id),
      );
      await tap(find.byKey(const ValueKey('filter-豆瓣评分-不限评分')));
      expect(state.movies.map((film) => film.id), scored.map((film) => film.id));
      await tap(find.byTooltip('排序'));
      await tap(find.text('豆瓣评分从高到低'));
      expect(state.normal.sort, CatalogSort.douban);
      await tap(find.byTooltip('排序'));
      await tap(find.text('IMDb 评分从高到低'));
      await tap(find.byTooltip('IMDb 评分'));
      await tap(find.byKey(const ValueKey('filter-IMDb 评分-9 分及以上')));
      expect(state.movies.map((film) => film.title), ['星际穿越']);
      await tap(find.byKey(const ValueKey('filter-IMDb 评分-不限评分')));
      expect(state.movies.length, greaterThan(2));
      expect(state.movies.first.title, '盗梦空间');
      expect(state.movies[1].title, '星际穿越');
      expect(tester.takeException(), isNull);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      theme.dispose();
      await tester.runAsync(desk.shutdown);
      folder.deleteSync(recursive: true);
    }
  });

  testWidgets('BT 目录仍在加载时，已就绪的在线目录可按片源和筛选浏览', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1318, 826);
    addTearDown(tester.view.reset);
    final folder = Directory.systemTemp.createTempSync('togata-counts-');
    final data = Paths(p.normalize(p.absolute('.')), p.join(folder.path, 'desktop'), offlineCovers: true);
    final profile = _StudioProfile(data)..warmup = false;
    final desk = _DelayedDirectoryDesk(data, profile);
    final key = GlobalKey<StudioState>();
    final theme = ValueNotifier(false);
    late MobileLibrary mobile;
    await tester.runAsync(() async {
      await desk.load();
      mobile = await MobileLibrary.open(data.content, p.join(folder.path, 'android'));
    });
    Future<void> tap(Finder finder) async {
      await tester.tap(finder.hitTestable().first);
      await tester.pumpAndSettle();
    }

    void expectMatches(List<Film> expected) {
      expect(
        key.currentState!.movies.map((film) => film.identity),
        orderedEquals(expected.map((film) => film.identity)),
      );
      expect(find.text('${expected.length} 部电影'), findsOneWidget);
    }

    try {
      await tester.pumpWidget(
        MaterialApp(
          theme: magazineTheme(false),
          home: Studio(key: key, desk: desk, desktop: _Window(), appearance: theme),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('不启用在线片源'), findsOneWidget);
      await tap(find.text('全选'));
      expect(find.textContaining('${desk.catalog.rules.length} 个来源'), findsOneWidget);
      await tap(find.text('清空'));
      await tap(find.text('不启用在线片源'));
      expect(find.text('还没有可浏览的影片'), findsOneWidget);
      await tap(find.byTooltip('片库 · Ctrl+B'));
      expect(key.currentState!.normal.scope, '全部');
      expectMatches(mobile.browse());
      final before = key.currentState!.movies.length;
      expect(before, 0);
      await tester.runAsync(() async {
        profile.selectedSites = desk.catalog.recommended;
        profile.online = true;
        await mobile.catalog.prepareDirectory(profile.selectedSites);
        await mobile.setSources(profile.selectedSites!);
        await desk.loadDirectory();
      });
      await tester.pumpAndSettle();
      final all = mobile.browse();
      expect(all.length, greaterThan(before));
      expectMatches(all);

      await tap(find.byTooltip('类型'));
      await tap(find.text('喜剧'));
      final comedy = mobile.browse(genre: '喜剧');
      expect(comedy.length, lessThan(all.length));
      expectMatches(comedy);

      await tap(find.byTooltip('画质'));
      await tap(find.text('1080p'));
      expect(profile.filterTier, 1080);
      final hdComedy = mobile.browse(genre: '喜剧', tier: 1080);
      expect(hdComedy.length, inExclusiveRange(0, comedy.length));
      expectMatches(hdComedy);
      await tap(find.byKey(const ValueKey('filter-画质-720p')));
      expectMatches(mobile.browse(genre: '喜剧', tiers: {1080, 720}));
      await tap(find.byKey(const ValueKey('filter-画质-720p')));
      expectMatches(hdComedy);

      expect(find.byTooltip('时长'), findsNothing);
      await tap(find.byKey(const ValueKey('kind-电视剧')));
      final studio = key.currentState!;
      expect(studio.normal.scope, '电视剧');
      expect(studio.normal.genre, '喜剧');
      expect(studio.movies, isNotEmpty);
      expect(studio.movies.every((film) => film.isSeries), isTrue);
      expect(find.byTooltip('范围'), findsNothing);
      expect(find.byTooltip('画质'), findsNothing);
      await tap(find.byTooltip('排序'));
      expect(find.text('较新开播'), findsOneWidget);
      expect(find.text('片长由短到长'), findsNothing);
      await tap(find.text('较新开播'));
      await tap(find.byTooltip('类型'));
      expect(find.text('国产剧'), findsNothing);
      await tap(find.text('古装'));
      expect(studio.normal.genres, {'喜剧', '古装'});
      await tap(find.byKey(const ValueKey('filter-类型-喜剧')));
      expect(studio.normal.genres, {'古装'});
      await tap(find.byTooltip('地区'));
      await tap(find.text('国产剧'));
      expect(studio.movies, isNotEmpty);
      expect(studio.movies.map((film) => film.genres.first), everyElement('国产剧'));
      expect(studio.movies.map((film) => film.genres.skip(1).join(' / ')), everyElement(contains('古装')));
      await tester.enterText(find.byType(TextField), '琅琊榜');
      await tester.pump(const Duration(milliseconds: 160));
      await tester.pumpAndSettle();
      expect(studio.mode, PageMode.library);
      expect(studio.movies.map((film) => film.title), contains('琅琊榜'));
      final clear = find.widgetWithText(TextButton, '清空筛选');
      await tap(clear);
      expect(studio.normal.scope, '电视剧');
      expect(studio.normal.genre, '全部类型');
      expect(studio.normal.area, '不限地区');
      expect(studio.normal.sort, CatalogSort.recommended);
      expect(studio.search.text, '琅琊榜');
      expect(studio.movies.map((film) => film.title), contains('琅琊榜'));
      await tap(find.byKey(const ValueKey('kind-电影')));
      expect(studio.normal.scope, '全部');
      expect(studio.normal.genre, '全部类型');
      expect(studio.normal.area, '不限地区');
      expect(studio.normal.page, 1);
      expect(profile.filterTier, 1080);
      expect(studio.movies.every((film) => !film.isSeries), isTrue);
      expect(find.byTooltip('画质'), findsOneWidget);
      expect(find.byTooltip('时长'), findsNothing);
      expect(tester.widget<TextButton>(clear).onPressed, isNull);
      await tap(find.byTooltip('范围'));
      await tap(find.text('典藏'));
      expect(studio.normal.scope, '典藏');
      await tap(clear);
      expect(studio.normal.scope, '全部');
      expect(profile.filterTier, 1080);
      expectMatches(mobile.browse(tier: 1080));
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      theme.dispose();
      await tester.runAsync(() async {
        await mobile.shutdown();
        await desk.shutdown();
      });
      folder.deleteSync(recursive: true);
    }
  });

  testWidgets('首页分类只在当次片库浏览有效，独立片库筛选与位置保留', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1318, 826);
    addTearDown(tester.view.reset);
    final folder = Directory.systemTemp.createTempSync('togata-home-filters-');
    final data = _StudioPaths(folder.path);
    final profile = _StudioProfile(data)..warmup = false;
    final desk = _OfflineStudioDesk(data, profile);
    final key = GlobalKey<StudioState>();
    final theme = ValueNotifier(false);
    final libraryLink = find.byTooltip('片库 · Ctrl+B');
    Future<void> tap(Finder finder) async {
      await tester.tap(finder.hitTestable().first);
      await tester.pumpAndSettle();
    }

    Future<void> openAnimationShelf() async {
      await tap(find.byTooltip('发现'));
      final shelf = find.text('动画长片');
      final vertical = find.byWidgetPredicate(
        (widget) => widget is Scrollable && widget.axisDirection == AxisDirection.down,
      );
      await tester.scrollUntilVisible(shelf, 560, scrollable: vertical);
      await tester.pumpAndSettle();
      await tap(shelf);
    }

    try {
      await tester.runAsync(() async {
        await desk.load();
        profile.selectedSites = desk.catalog.recommended;
        await desk.indexSites();
        await desk.torrents();
      });
      await tester.pumpWidget(
        MaterialApp(
          theme: magazineTheme(false),
          home: Studio(key: key, desk: desk, desktop: _Window(), appearance: theme),
        ),
      );
      await tester.pumpAndSettle();
      final studio = key.currentState!;
      await openAnimationShelf();
      expect(studio.normal.scope, '精选');
      expect(studio.normal.genre, '动画');
      expect(studio.movies, isNotEmpty);
      expect(studio.movies.every((film) => film.genres.contains('动画')), isTrue);
      await tester.enterText(find.byType(TextField), '千与千寻');
      await tester.pump(const Duration(milliseconds: 145));
      await tester.pumpAndSettle();
      expect(studio.mode, PageMode.search);
      await tap(find.byTooltip('清空搜索'));
      expect(studio.normal.genre, '动画');

      await tap(find.byTooltip('地区'));
      await tap(find.text('英国'));
      expect(studio.normal.area, '英国');
      expect(studio.normal.genre, '动画');
      await tap(find.byTooltip('想看'));
      await tap(libraryLink);
      expect(studio.normal.scope, '全部');
      expect(studio.normal.genre, '全部类型');

      await tap(find.byTooltip('类型'));
      await tap(find.text('喜剧'));
      studio.scroll.jumpTo(240);
      await tester.pumpAndSettle();
      await openAnimationShelf();
      expect(studio.normal.genre, '动画');
      await tap(find.byTooltip('类型'));
      await tap(find.text('剧情'));
      expect(studio.normal.genres, {'动画', '剧情'});
      expect(studio.movies.any((film) => !film.genres.contains('动画')), isTrue);
      await tap(find.byTooltip('想看'));
      await tap(libraryLink);
      expect(studio.normal.scope, '全部');
      expect(studio.normal.genre, '喜剧');
      expect(studio.scroll.offset, closeTo(240, 1));
      final clear = find.widgetWithText(TextButton, '清空筛选');
      await openAnimationShelf();
      await tap(clear);
      expect(studio.normal.scope, '全部');
      expect(studio.normal.genre, '全部类型');
      await tap(find.byTooltip('类型'));
      await tap(find.text('科幻'));
      await tap(find.byTooltip('想看'));
      await tap(libraryLink);
      expect(studio.normal.genre, '科幻');
      expect(studio.scroll.offset, 0);
      expect(studio.normal.area, '不限地区');
      await tap(find.byTooltip('范围'));
      await tap(find.text('BT 目录'));
      expect(studio.normal.genre, '科幻');
      await tap(find.byTooltip('画质'));
      await tap(find.text('4K'));
      expect(studio.normal.grades, {'4K'});
      expect(profile.filterTier, 0);
      await tap(clear);
      expect(studio.mode, PageMode.library);
      expect(studio.normal.scope, '全部');
      expect(studio.normal.grades, isEmpty);
      expect(studio.movies, isNotEmpty);
      expect(studio.scroll.offset, 0);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      theme.dispose();
      await tester.runAsync(desk.shutdown);
      folder.deleteSync(recursive: true);
    }
  });

  testWidgets('侧栏与片库动效可中断，搜索、位置和返回在最小窗口可用', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1318, 826);
    addTearDown(tester.view.reset);
    final sandbox = Directory(p.absolute('.', '_work', 'win3'))..createSync(recursive: true);
    final testRoot = sandbox.createTempSync('studio-');
    final data = Paths(p.normalize(p.absolute('.')), testRoot.path, offlineCovers: true);
    final profile = _StudioProfile(data)
      ..selectedSites = {}
      ..online = false
      ..warmup = false;
    final desk = _OfflineStudioDesk(data, profile);
    final key = GlobalKey<StudioState>();
    final theme = ValueNotifier(false);
    Future<void> step() => tester.pump(const Duration(milliseconds: 320));
    try {
      await tester.runAsync(() async {
        await desk.load();
        await desk.indexSites();
        await desk.torrents();
      });
      await tester.pumpWidget(
        ValueListenableBuilder<bool>(
          valueListenable: theme,
          builder: (context, light, child) => MaterialApp(
            theme: magazineTheme(light),
            themeAnimationDuration: const Duration(milliseconds: 160),
            home: child,
          ),
          child: Studio(key: key, desk: desk, desktop: _Window(), appearance: theme, homeSeed: 1),
        ),
      );
      await step();
      final studio = key.currentState!;
      expect(studio.mode, PageMode.home);
      expect(studio.focus, isEmpty);
      expect(find.text('还没有可浏览的影片'), findsOneWidget);
      final appearance = find.byTooltip('切换外观 · Ctrl+1 / Ctrl+2');
      expect(theme.value, isFalse);
      expect(profile.light, isFalse);
      await tester.tap(appearance);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));
      final middle = Theme.of(tester.element(find.byType(Studio))).scaffoldBackgroundColor;
      expect(middle, isNot(magazineTheme(false).scaffoldBackgroundColor));
      expect(middle, isNot(magazineTheme(true).scaffoldBackgroundColor));
      await step();
      expect(theme.value, isTrue);
      expect(profile.light, isTrue);
      expect(Theme.of(tester.element(find.byType(Studio))).brightness, Brightness.light);
      expect(find.byType(Panel), findsNothing);
      await tester.tap(appearance);
      await tester.pump();
      await step();
      expect(theme.value, isFalse);
      expect(profile.light, isFalse);
      expect(Theme.of(tester.element(find.byType(Studio))).brightness, Brightness.dark);
      expect(find.byType(Panel), findsNothing);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.digit2);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await step();
      expect(theme.value, isTrue);
      expect(profile.light, isTrue);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.digit1);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await step();
      expect(theme.value, isFalse);
      expect(profile.light, isFalse);
      expect(find.byType(Panel), findsNothing);
      expect(profile.savedThemes, [true, false, true, false]);
      await tester.tap(find.byTooltip('随机放映 · Ctrl+R'));
      await tester.pump();
      await step();
      expect(find.text('随机放映'), findsOneWidget);
      final randomPanel = tester.getRect(find.byType(Panel));
      expect(randomPanel.center, const Offset(659, 413));
      expect(randomPanel.width, sheetWidth);
      expect(randomPanel.height, lessThan(440));
      await tester.tap(find.byTooltip('关闭 · Esc'));
      await tester.pump();
      await step();
      profile.online = true;
      profile.selectedSites = desk.catalog.recommended;
      await tester.runAsync(() => desk.catalog.prepareDirectory(profile.selectedSites));
      await tester.tap(find.byTooltip('发现'));
      await step();
      expect(studio.focus, isNotEmpty);
      expect(studio.shelves.first.name, '本期片单');
      final first = studio.focus[studio.heroIndex];
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await step();
      expect(studio.focus[studio.heroIndex].id, isNot(first.id));
      final selected = studio.focus[studio.heroIndex];
      final backdrop = find.byWidgetPredicate((w) => w is Artwork && w.film == selected && w.wide);
      final click = await tester.startGesture(
        tester.getCenter(backdrop.first),
        kind: PointerDeviceKind.mouse,
      );
      await click.up();
      await click.removePointer();
      await tester.pumpAndSettle();
      expect(find.text('影片详情'), findsOneWidget);
      expect(
        find.descendant(of: find.byType(Panel), matching: find.widgetWithText(Section, selected.title)),
        findsOneWidget,
      );
      expect(studio.watching, isNull);
      await tester.tap(find.byTooltip('关闭 · Esc'));
      await tester.pumpAndSettle();
      expect(studio.focus[studio.heroIndex], selected);
      final field = find.byType(TextField);
      Future<void> libraryShortcut() async {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyB);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await step();
      }

      Future<void> expectChoice() async {
        await tester.pumpAndSettle();
        final panel = find.byType(Panel);
        expect(tester.getRect(panel).right, tester.view.physicalSize.width);
        expect(find.widgetWithText(TextButton, '下载').hitTestable(), findsOneWidget);
        await _showBtRow(tester);
        expect(studio.watching, isNull);
        await tester.tap(find.byTooltip('关闭 · Esc'));
        await tester.pumpAndSettle();
      }

      await tester.tap(find.widgetWithText(FilledButton, '选择片源'));
      await expectChoice();
      await _leftClick(tester, find.byType(Poster).hitTestable().first);
      await expectChoice();
      final sherlock = desk.bt!.browse(const BtFilter(query: '福尔摩斯'));
      expect(sherlock, isNotEmpty);
      await tester.enterText(field, '福尔摩斯');
      await step();
      expect(studio.mode, PageMode.search);
      expect(find.text('BT 大片'), findsNothing);
      expect(studio.search.text, '福尔摩斯');
      expect(studio.movies.any((f) => !f.id.startsWith('bt-')), isTrue);
      expect([for (var i = 0; i < studio.movies.length; i++) studio.movies.titleAt(i)], containsAll(sherlock));
      await _leftClick(tester, find.byType(Poster).first);
      await expectChoice();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await step();
      expect(studio.mode, PageMode.home);

      await _switchTabs(tester);
      expect(studio.normal.scope, '全部');
      await _hoverPoster(tester);
      await _checkPages(tester, studio);
      final libraryLink = find.byTooltip('片库 · Ctrl+B');
      await tester.tap(find.byTooltip('想看'));
      await tester.pumpAndSettle();
      final savedMarker = _marker(tester);
      await tester.tap(field);
      await tester.pumpAndSettle();
      expect(studio.mode, PageMode.saved);
      expect(_marker(tester), savedMarker);
      await tester.enterText(field, '福尔摩斯');
      await tester.pump(const Duration(milliseconds: 145));
      await tester.pump(const Duration(milliseconds: 40));
      expect(studio.mode, PageMode.search);
      expect(
        _marker(tester).center.dy,
        inExclusiveRange(tester.getCenter(libraryLink).dy, savedMarker.center.dy),
      );
      await step();
      final libraryMarker = _marker(tester);
      expect(libraryMarker.center.dy, tester.getCenter(libraryLink).dy);
      await tester.tap(find.byTooltip('清空搜索'));
      await step();
      expect(studio.mode, PageMode.library);
      expect(studio.search.text, isEmpty);
      expect(_marker(tester), libraryMarker);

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
      expect(studio.movies.every((film) => !film.isSeries), isTrue);
      expect([for (var i = 0; i < studio.movies.length; i++) studio.movies.titleAt(i)], containsAll(sherlock));
      await tester.tap(
        find.byType(Poster).first,
        kind: PointerDeviceKind.mouse,
        buttons: kSecondaryMouseButton,
      );
      await step();
      await step();
      expect(find.text('影片详情'), findsOneWidget);
      expect(find.byTooltip('加入想看'), findsOneWidget);
      expect(find.widgetWithText(ActionRow, '查找 BT 版本'), findsOneWidget);
      expect(studio.watching, isNull);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
      await step();
      await step();
      expect(find.text('影片详情'), findsNothing);
      await tester.enterText(field, '沙丘');
      await step();
      expect(studio.movies.map((m) => m.title), contains('沙丘'));
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      expect(studio.searchIndex, 0);
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await expectChoice();
      await tester.enterText(field, '流浪地球');
      await step();
      expect(studio.mode, PageMode.search);
      expect(studio.search.text, '流浪地球');
      expect(studio.movies.map((film) => film.title), contains('流浪地球'));
      // The BT catalogue lists the first film under its romanized title.
      void checkEarth() {
        final first = studio.movies.indexWhere((f) => f.title == '流浪地球' && f.year == 2019);
        final sequel = studio.movies.indexWhere((f) => f.title == '流浪地球2' && f.year == 2023);
        expect(first, greaterThanOrEqualTo(0));
        expect(sequel, greaterThanOrEqualTo(0));
        expect(studio.movies[first].id.startsWith('bt-'), isFalse);
        expect(studio.movies.titleAt(first)?.imdb, 'tt7605074');
        expect(studio.movies[sequel].id.startsWith('bt-'), isFalse);
        expect(studio.movies.titleAt(sequel)?.imdb, 'tt13539646');
        expect(studio.movies.where((film) => film.title == '流浪地球2' && film.year == 2023), hasLength(1));
      }
      checkEarth();
      await tester.tap(find.text('搜索片源'));
      await tester.pumpAndSettle();
      checkEarth();
      expect(find.textContaining('BT 目录 2 部'), findsOneWidget);
      profile.online = false;
      profile.selectedSites = {};
      await tester.tap(find.byTooltip('清空搜索'));
      await step();
      expect(studio.mode, PageMode.library);
      expect(studio.movies.length, desk.bt!.titles.length);
      tester.view.physicalSize = const Size(800, 530);
      await step();
      expect(studio.search.text, isEmpty);
      await tester.enterText(field, '沙丘');
      await step();
      expect(studio.movies.length, 3);
      expect(studio.movies.every((f) => f.id.startsWith('bt-film:')), isTrue);
      await _leftClick(tester, find.byType(Poster).first);
      await tester.pumpAndSettle();
      await _showBtRow(tester);
      await tester.tap(find.widgetWithText(ActionRow, '查找 BT 版本'));
      await tester.pumpAndSettle();
      expect(find.text('查找版本'), findsOneWidget);
      expect(studio.watching, isNull);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(studio.search.text, '沙丘');
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await step();
      expect(studio.movies.length, desk.bt!.titles.length);
      expect(studio.search.text, isEmpty);
      await tester.tap(field);
      await step();
      expect(find.text('最近搜索'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await step();
      expect(find.text('最近搜索'), findsNothing);
      expect(studio.searchFocus.hasFocus, isTrue);
      for (int i = 0; i < 12; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pump();
      }
      expect(studio.scroll.offset, greaterThan(0));
      final position = studio.scroll.offset;
      await tester.tap(find.byTooltip('想看'));
      await step();
      await libraryShortcut();
      expect(studio.mode, PageMode.library);
      expect(studio.scroll.offset, closeTo(position, 1));
      studio.scroll.jumpTo(0);
      await step();
      await tester.tap(find.byTooltip('跳转页码').hitTestable().first);
      await step();
      await step();
      final number = find.descendant(of: find.byType(Panel), matching: field);
      await tester.enterText(number, '577');
      await tester.tap(find.text('跳转'));
      await step();
      await step();
      expect(studio.normal.page, 577);
      expect(tester.widget<Poster>(find.byType(Poster).first).movie.id, desk.bt!.titles[576 * 36].id);
      await tester.tap(find.byTooltip('年份'));
      await step();
      await tester.tap(find.text('2021 年起'));
      await step();
      expect(studio.normal.period, '2021 年起');
      await tester.tap(find.byKey(const ValueKey('kind-电视剧')));
      await step();
      expect(studio.normal.series, isTrue);
      expect(find.text('不限年代'), findsOneWidget);
      expect(studio.movies.every((film) => film.isSeries), isTrue);
      expect(studio.movies.any((film) => !desk.bt!.hasSeriesRef(film)), isTrue);
      expect(find.byTooltip('范围'), findsNothing);
      expect(find.byTooltip('画质'), findsNothing);
      expect(studio.scroll.offset, 0);
      await tester.enterText(field, '琅琊榜');
      await step();
      expect(studio.movies.map((film) => film.title), contains('琅琊榜'));
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      expect(studio.searchIndex, 0);
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await step();
      await step();
      expect(tester.getRect(find.byType(Panel)), Rect.fromLTWH(800 - sheetWidth, 0, sheetWidth, 530));
      expect(find.text('加入想看').hitTestable(), findsOneWidget);
      await tester.tap(find.byTooltip('关闭 · Esc'));
      await step();
      await tester.tap(find.byKey(const ValueKey('kind-电影')));
      await step();
      expect(studio.normal.scope, '全部');
      expect(find.byTooltip('范围'), findsOneWidget);
      expect(find.byTooltip('画质'), findsOneWidget);
      expect(studio.search.text, isEmpty);
      for (final film in desk.catalog.featured.take(12)) {
        profile.record(film, 35, 5400);
      }
      final bookmarked = Film(
        id: 'personal:frame',
        title: '本机留影样片',
        personal: true,
        sources: [MovieSource(url: p.join(testRoot.path, 'frame.mp4'))],
      );
      profile.record(bookmarked, 35, 5400);
      profile.mark(Frame.capture(bookmarked, 35, 5400));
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
      expect(profile.last(bookmarked)?.position, 35);
      tester.platformDispatcher.accessibilityFeaturesTestValue = const FakeAccessibilityFeatures(
        reduceMotion: true,
      );
      addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
      await tester.pump();
      await tester.enterText(field, bookmarked.title);
      await tester.pump(const Duration(milliseconds: 145));
      expect(studio.mode, PageMode.search);
      expect(_marker(tester).center.dy, tester.getCenter(libraryLink).dy);
      expect(tester.widgetList<Poster>(find.byType(Poster)).map((p) => p.movie.id), contains(bookmarked.id));
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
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
