import 'dart:io';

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
  Future<void> toggle(Film film) async {
    real.profile.toggle(film);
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
  final banner = find.byKey(const PageStorageKey('mobile.discovery.heroes'));
  Film current(WidgetTester tester) => tester
      .widget<MobileCover>(find.descendant(of: banner, matching: find.byType(MobileCover)))
      .film;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('togata-discovery-test-');
    library = await MobileLibrary.open(p.absolute('content'), temp.path);
    subject = _TestLibrary(library);
    controller = ScrollController();
    chosen = null;
    openedLibrary = 0;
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
      ),
    ),
  );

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

  testWidgets('开启在线片源和海报后首图仍在本地，连续换批不重复横幅及首屏精选', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    subject.coversEnabled = true;
    library.profile.selectedSites = library.catalog.recommended;
    await tester.pumpWidget(page());
    await tester.pumpAndSettle();

    Future<Set<String>> readBatch() async {
      expect(current(tester).backdrop, startsWith('images/'));
      final films = <Film>[current(tester)];
      for (var i = 1; i < 5; i++) {
        await tester.drag(banner, const Offset(-290, 0));
        await tester.pumpAndSettle();
        films.add(current(tester));
      }
      final posters = tester.widgetList<MobilePoster>(find.byType(MobilePoster).hitTestable());
      films.addAll(posters.take(4).map((w) => w.film));
      expect(films.skip(1).every((film) => film.backdrop.startsWith('https://')), isTrue);
      final identities = films.map((film) => film.identity).toSet();
      expect(identities, hasLength(9));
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
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      for (var i = 0; i < 4; i++) {
        await tester.drag(find.byType(PageView), Offset(-size.width * .7, 0));
        await tester.pumpAndSettle();
      }
      expect(tester.takeException(), isNull);
    }
  });
}
