import 'dart:io';
import 'dart:math' show atan2, pi;
import 'dart:ui' show Tristate;

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:togata/catalog/catalog.dart';
import 'package:togata/mobile/discovery.dart';
import 'package:togata/mobile/library.dart';
import 'package:togata/mobile/widgets.dart';
import 'package:togata/ui/theme.dart';

class _TestLibrary extends ChangeNotifier implements MobileLibrary {
  _TestLibrary(this.real);
  final MobileLibrary real;

  @override
  Catalog get catalog => real.catalog;
  @override
  get profile => real.profile;
  @override
  Set<String> get enabled => real.enabled;
  @override
  List<Film> get opened => real.opened;
  @override
  bool coversEnabled = false;
  @override
  int get coverRouteRevision => 0;
  @override
  List<String> coverCandidates(Film film) => [];
  @override
  Future<void> toggle(Film film, {bool btSeries = false}) async {
    real.profile.toggle(film, btSeries: btSeries);
    notifyListeners();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temp;
  late MobileLibrary library;
  late _TestLibrary subject;
  late ScrollController controller;
  Film? chosen;
  var openedLibrary = 0;
  var openedImports = 0;
  final banner = find.byKey(const PageStorageKey('mobile.discovery.heroes'));
  Finder indicator(int page) => find.bySemanticsLabel(RegExp('推荐 $page，'));
  Film current(WidgetTester tester) => tester
      .widget<MobileCover>(find.descendant(of: banner, matching: find.byType(MobileCover)))
      .film;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('togata-discovery-test-');
    library = await MobileLibrary.open(p.absolute('content'), temp.path);
    library.profile.selectedSites = library.catalog.recommended;
    subject = _TestLibrary(library);
    controller = ScrollController();
    chosen = null;
    openedLibrary = 0;
    openedImports = 0;
  });

  tearDown(() async {
    controller.dispose();
    subject.dispose();
    await library.shutdown();
    await temp.delete(recursive: true);
  });

  Widget page({bool light = false}) => MaterialApp(
    theme: magazineTheme(light),
    home: Scaffold(
      body: MobileDiscovery(
        library: subject,
        controller: controller,
        onFilm: (film) => chosen = film,
        onLibrary: () => openedLibrary++,
        onImport: () => openedImports++,
      ),
    ),
  );

  testWidgets('未开启片源时发现页可打开导入并显示个人片库', (tester) async {
    library.profile.selectedSites = {};
    library.profile.imports.add(
      Film(id: 'personal:fixture', title: '我的影片', personal: true),
    );
    await tester.pumpWidget(page());
    await tester.pumpAndSettle();
    expect(banner, findsNothing);
    expect(find.text('个人片库'), findsOneWidget);
    expect(find.text('我的影片'), findsWidgets);
    await tester.tap(find.text('打开与导入'));
    expect(openedImports, 1);
  });

  testWidgets('推荐可左右滑动，详情、想看和片库入口可用', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(page());
    await tester.pumpAndSettle();
    expect(find.text('浏览片库'), findsOneWidget);
    final first = current(tester);
    await tester.drag(banner, const Offset(-310, 0));
    await tester.pumpAndSettle();
    final second = current(tester);
    expect(second.id, isNot(first.id));
    expect(controller.offset, 0);
    await tester.tap(find.byTooltip('加入想看').hitTestable().first);
    await tester.pump();
    expect(library.profile.saved(second), isTrue);
    expect(current(tester), second);
    expect(chosen, isNull);
    await tester.tap(banner);
    expect(chosen, second);
    await tester.tap(find.text('浏览片库'));
    expect(openedLibrary, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('推荐页码固定不随剧照滑动，从页码横拖也能换片', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(page());
    await tester.pumpAndSettle();
    final marks = [for (var i = 1; i <= 5; i++) tester.getRect(indicator(i))];
    final frame = tester.getRect(banner);
    expect(marks.first.left, greaterThan(frame.center.dx));
    expect(marks.last.bottom, frame.bottom);
    expect(marks.last.right, closeTo(frame.right, 12));
    final first = current(tester);
    final slide = await tester.startGesture(tester.getCenter(banner));
    await slide.moveBy(const Offset(-30, 0));
    await slide.moveBy(const Offset(-100, 0));
    await tester.pump();
    expect(find.descendant(of: banner, matching: find.byType(MobileCover)), findsNWidgets(2));
    for (var i = 1; i <= 5; i++) {
      expect(tester.getRect(indicator(i)), marks[i - 1]);
    }
    final track = find.ancestor(of: indicator(1), matching: find.byType(CustomPaint)).first;
    final origin = tester.getTopLeft(track).dx;
    expect(
      track,
      paints..something((method, args) {
        if (method != #drawLine) return false;
        final center = origin + ((args[0] as Offset).dx + (args[1] as Offset).dx) / 2;
        return center > marks[0].center.dx && center < marks[1].center.dx;
      }),
    );
    await slide.moveBy(const Offset(-160, 0));
    await slide.up();
    await tester.pumpAndSettle();
    expect(tester.getSemantics(indicator(2)).flagsCollection.isSelected, Tristate.isTrue);
    await tester.drag(indicator(3), const Offset(280, 0));
    await tester.pumpAndSettle();
    expect(current(tester), first);
    expect(chosen, isNull);
  });

  testWidgets('发现页深拉松手后刷新箭头继续顺时针转动', (tester) async {
    await tester.pumpWidget(page());
    await tester.pumpAndSettle();
    final before = current(tester);
    final spinner = find.byType(RefreshProgressIndicator);
    double tipAngle() {
      final arc = find.descendant(of: spinner, matching: find.byType(CustomPaint)).last;
      final transform = tester.renderObject(arc).getTransformTo(null);
      late double end;
      expect(
        arc,
        paints..something((method, args) {
          if (method != #drawArc) return false;
          end = (args[1] as double) + (args[2] as double);
          return true;
        }),
      );
      return atan2(transform.entry(1, 0), transform.entry(0, 0)) + end;
    }

    final pull = await tester.startGesture(tester.getCenter(banner));
    await pull.moveBy(const Offset(0, 30));
    await pull.moveBy(const Offset(0, 220));
    await tester.pump();
    var angle = tipAngle();
    await pull.up();
    await tester.pump();
    for (var frame = 0; frame < 5; frame++) {
      await tester.pump(const Duration(milliseconds: 50));
      final next = tipAngle();
      final delta = (next - angle + pi) % (2 * pi) - pi;
      expect(delta, greaterThan(0), reason: '松手后第 ${frame + 1} 帧');
      angle = next;
    }
    await tester.pumpAndSettle();
    expect(spinner, findsNothing);
    expect(current(tester), isNot(before));
  });

  testWidgets('发现页下拉未到刷新门槛时收回图标并保留推荐', (tester) async {
    await tester.pumpWidget(page());
    await tester.pumpAndSettle();
    final before = current(tester);
    final pull = await tester.startGesture(tester.getCenter(banner));
    await pull.moveBy(const Offset(0, 30));
    await pull.moveBy(const Offset(0, 65));
    await tester.pump();
    expect(find.byType(RefreshProgressIndicator), findsOneWidget);
    await pull.up();
    await tester.pumpAndSettle();
    expect(find.byType(RefreshProgressIndicator), findsNothing);
    expect(current(tester), before);
  });

  testWidgets('开启在线片源和海报后连续换批不重复横幅及首屏精选', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    subject.coversEnabled = true;
    await tester.pumpWidget(page());
    await tester.pumpAndSettle();

    Future<Set<String>> readBatch() async {
      final films = <Film>[current(tester)];
      for (var i = 1; i < 5; i++) {
        await tester.drag(banner, const Offset(-290, 0));
        await tester.pumpAndSettle();
        films.add(current(tester));
      }
      expect(films.every((film) => film.backdrop.startsWith('https://')), isTrue);
      final cards = find.byType(MobilePoster).hitTestable();
      final covers = find.descendant(of: cards, matching: find.byType(MobileCover));
      expect(covers, findsNWidgets(6));
      for (var i = 0; i < 6; i++) {
        final cover = tester.widget<MobileCover>(covers.at(i));
        expect(cover.wide, isFalse);
        expect(cover.film.poster, startsWith('https://'));
        expect(tester.getSize(covers.at(i)).aspectRatio, closeTo(2 / 3, .001));
        films.add(cover.film);
      }
      expect(tester.getTopLeft(covers.at(2)).dy, tester.getTopLeft(covers.first).dy);
      expect(tester.getTopLeft(covers.at(3)).dy, greaterThan(tester.getBottomLeft(covers.first).dy));
      final identities = films.map((film) => film.identity).toSet();
      expect(identities, hasLength(11));
      return identities;
    }

    final initial = await readBatch();
    await tester.drag(banner, const Offset(0, 290));
    await tester.pumpAndSettle();
    final next = await readBatch();
    expect(next.intersection(initial), isEmpty);
  });

  testWidgets('返回发现页保留推荐位置与指示', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final bucket = PageStorageBucket();
    var visible = true;
    late StateSetter redraw;
    await tester.pumpWidget(
      MaterialApp(
        theme: magazineTheme(false),
        home: PageStorage(
          bucket: bucket,
          child: StatefulBuilder(
            builder: (context, set) {
              redraw = set;
              return Scaffold(
                body: visible
                    ? MobileDiscovery(
                        library: subject,
                        controller: controller,
                        onFilm: (film) => chosen = film,
                        onLibrary: () => openedLibrary++,
                        onImport: () {},
                      )
                    : const SizedBox.shrink(),
              );
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.drag(banner, const Offset(-310, 0));
    await tester.pumpAndSettle();
    final second = current(tester);
    redraw(() => visible = false);
    await tester.pumpAndSettle();
    redraw(() => visible = true);
    await tester.pumpAndSettle();
    expect(current(tester), second);
    expect(tester.getSemantics(indicator(2)).flagsCollection.isSelected, Tristate.isTrue);
    await tester.tap(banner);
    expect(chosen, second);
  });
  testWidgets('片架横向滚动不改变纵向位置', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(page());
    await tester.pumpAndSettle();
    await tester.drag(find.byType(CustomScrollView), const Offset(0, -340));
    await tester.pumpAndSettle();
    final shelf = find.byKey(const PageStorageKey('mobile.discovery.shelf.本期片单'));
    expect(shelf, findsOneWidget);
    final vertical = controller.offset;
    final scroller = find.descendant(of: shelf, matching: find.byType(Scrollable)).first;
    final state = tester.state<ScrollableState>(scroller);
    await tester.drag(shelf, const Offset(-250, 0));
    await tester.pumpAndSettle();
    expect(state.position.pixels, greaterThan(0));
    expect(controller.offset, closeTo(vertical, .1));
    expect(tester.takeException(), isNull);
  });

  testWidgets('窄屏和横屏的深浅主题均可布局', (tester) async {
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    for (final size in [const Size(320, 640), const Size(800, 360)]) {
      tester.view.physicalSize = size;
      for (final light in [false, true]) {
        await tester.pumpWidget(page(light: light));
        await tester.pumpAndSettle();
        expect(find.text('浏览片库'), findsOneWidget);
        expect(tester.takeException(), isNull);
      }
    }
  });
  testWidgets('大字号下推荐卡在竖屏与横屏可布局', (tester) async {
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    for (final size in [const Size(320, 640), const Size(800, 360)]) {
      tester.view.physicalSize = size;
      await tester.pumpWidget(
        MaterialApp(
          theme: magazineTheme(false),
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(textScaler: const TextScaler.linear(2)),
            child: child!,
          ),
          home: Scaffold(
            body: MobileDiscovery(
              library: subject,
              controller: controller,
              onFilm: (film) => chosen = film,
              onLibrary: () => openedLibrary++,
              onImport: () {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      for (var i = 0; i < 4; i++) {
        await tester.drag(find.byType(PageView), Offset(-size.width * .7, 0));
        await tester.pumpAndSettle();
        final text = find.descendant(of: banner, matching: find.byType(Text));
        expect(tester.getTopLeft(text.first).dy, greaterThanOrEqualTo(tester.getTopLeft(banner).dy));
      }
      expect(tester.takeException(), isNull);
    }
  });
}
