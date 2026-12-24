import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:togata/catalog/catalog.dart';
import 'package:togata/mobile/discovery.dart';
import 'package:togata/mobile/library.dart';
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
  bool get coversEnabled => false;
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
    expect(find.text('1 / 5'), findsOneWidget);
    await tester.drag(find.byType(PageView), const Offset(-310, 0));
    await tester.pumpAndSettle();
    expect(find.text('2 / 5'), findsOneWidget);
    expect(controller.offset, 0);
    await tester.tap(find.byTooltip('加入想看').hitTestable().first);
    await tester.pump();
    expect(library.profile.saved(library.catalog.spotlight[1]), isTrue);
    await tester.tap(find.widgetWithText(TextButton, '详情').hitTestable().first);
    expect(chosen?.id, library.catalog.spotlight[1].id);
    await tester.tap(find.text('浏览片库'));
    expect(openedLibrary, 1);
    expect(tester.takeException(), isNull);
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
    await tester.drag(find.byType(PageView), const Offset(-310, 0));
    await tester.pumpAndSettle();
    expect(find.text('2 / 5'), findsOneWidget);
    redraw(() => visible = false);
    await tester.pumpAndSettle();
    redraw(() => visible = true);
    await tester.pumpAndSettle();
    expect(find.text('2 / 5'), findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, '详情').hitTestable().first);
    expect(chosen?.id, library.catalog.spotlight[1].id);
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
