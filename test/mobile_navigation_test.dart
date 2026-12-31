import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:togata/catalog/catalog.dart';
import 'package:togata/catalog/protection.dart';
import 'package:togata/mobile/app.dart';
import 'package:togata/mobile/browser.dart';
import 'package:togata/mobile/discovery.dart';
import 'package:togata/mobile/library.dart';
import 'package:togata/mobile/quality.dart';
import 'package:togata/mobile/widgets.dart';
import 'package:togata/sync/pairing.dart';
import 'package:togata/ui/theme.dart' show ActionRow;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory folder;
  late MobileLibrary library;
  late BtCatalog bt;
  setUpAll(() async {
    folder = await Directory.systemTemp.createTemp('togata-navigation-');
    library = await MobileLibrary.open(p.absolute('content'), folder.path);
    bt = await library.torrents();
  });
  tearDownAll(() async {
    await library.shutdown();
    await folder.delete(recursive: true);
  });

  Future<void> launch(WidgetTester tester, {Size size = const Size(390, 844), Set<String>? sources}) async {
    addTearDown(library.profile.queries.clear);
    library.profile.selectedSites = sources ?? {library.catalog.rules.first.id};
    await tester.runAsync(() => library.catalog.prepareDirectory(library.enabled));
    addTearDown(
      () => library.catalog.arrivals.configure(
        enabled: const {},
        custom: const [],
        cacheDirectory: library.paths.cache,
        onChanged: () {},
      ),
    );
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(MobileApp(library: library));
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, Finder finder) async {
    if (finder.hitTestable().evaluate().isEmpty) {
      await tester.ensureVisible(finder.first);
      await tester.pumpAndSettle();
    }
    await tester.tap(finder.hitTestable().first);
    await tester.pumpAndSettle();
  }

  Future<void> waitForDiskUpdate(WidgetTester tester, [String? label]) async {
    var saved = false;
    unawaited(library.profile.settle().then((_) => saved = true));
    for (var i = 0; i < 150 && (!saved || label != null && find.text(label).evaluate().isEmpty); i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }
    expect(saved, isTrue);
    if (label != null) expect(find.text(label), findsOneWidget);
    await tester.pumpAndSettle();
  }

  Future<void> submit(WidgetTester tester) async {
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await waitForDiskUpdate(tester);
  }

  final list = find.byKey(const PageStorageKey('mobile-library'));
  double offset(WidgetTester tester) => tester.widget<CustomScrollView>(list).controller!.offset;
  final field = find.byType(TextField);
  final clearFilters = find.widgetWithText(TextButton, '清空筛选');
  Finder historyRow(String title) => find.byWidgetPredicate(
    (widget) => widget is ListTile && widget.title is Text && (widget.title! as Text).data == title,
  );
  final movies = find.byType(MobilePoster);
  final discovery = find.byKey(const PageStorageKey('mobile.discovery'));
  final hero = find.byKey(const PageStorageKey('mobile.discovery.heroes'));
  Film currentHero(WidgetTester tester) =>
      tester.widget<MobileCover>(find.descendant(of: hero, matching: find.byType(MobileCover))).film;

  testWidgets('我的 → 基础防护显示生效摘要并禁用候选预读', (tester) async {
    await launch(tester, size: const Size(360, 720), sources: {});
    await tap(tester, find.widgetWithText(InkWell, '我的'));
    expect(find.text('基础防护'), findsOneWidget);
    final tile = tester.widget<SwitchListTile>(find.widgetWithText(SwitchListTile, '候选预读'));
    expect(tile.value, isFalse);
    expect(tile.onChanged, isNull);
    expect(find.textContaining('切换到自定义'), findsOneWidget);
  });

  testWidgets('我的 → 自动换线可保存，严格防护期间暂停', (tester) async {
    final profile = library.profile;
    final previous = profile.networkPolicy;
    addTearDown(() => profile.networkPolicy = previous);
    await launch(tester, sources: {});
    await tap(tester, find.widgetWithText(InkWell, '我的'));
    final tile = find.widgetWithText(SwitchListTile, '自动换线');
    for (final enabled in [false, true]) {
      await tap(tester, tile);
      await waitForDiskUpdate(tester);
      expect(tester.widget<SwitchListTile>(tile).value, enabled);
      expect(profile.autoSwitchMobile, enabled);
    }
    await tap(tester, find.text('网络加速'));
    await tap(tester, find.text('严格防护'));
    await tester.runAsync(() async {
      await tester.tap(find.text('保存线路规则'));
      await profile.settle();
    });
    await tester.pumpAndSettle();
    expect(profile.strictProtection, isTrue);
    expect(tester.widget<SwitchListTile>(tile).value, isFalse);
    expect(tester.widget<SwitchListTile>(tile).onChanged, isNull);
  });

  testWidgets('我的 → 自定义时可直接开关候选预读，不改变片库画质', (tester) async {
    library.profile.networkPolicy = NetworkPolicy.custom;
    addTearDown(() => library.profile.networkPolicy = NetworkPolicy.basic);
    await launch(tester, sources: {});
    await tap(tester, find.widgetWithText(InkWell, '我的'));
    final quality = mobileQuality(library);
    final before = (library.profile.tier, library.profile.qualityPicked);
    final tile = find.widgetWithText(SwitchListTile, '候选预读');
    expect(tester.widget<SwitchListTile>(tile).value, isFalse);
    for (final enabled in [true, false]) {
      await tester.runAsync(() async {
        final saved = Completer<void>();
        quality.addListener(saved.complete);
        await tester.tap(tile);
        await saved.future;
        quality.removeListener(saved.complete);
      });
      await tester.pumpAndSettle();
      expect(tester.widget<SwitchListTile>(tile).value, enabled);
      expect(MobileQuality(library).warmup, enabled);
      expect((library.profile.tier, library.profile.qualityPicked), before);
    }
  });

  testWidgets('我的 → 网络加速，切换到自定义、只改 BT 播放择优都会刷新线路摘要', (tester) async {
    await launch(tester, size: const Size(360, 720), sources: {});
    final profile = library.profile;
    final previous = (profile.networkPolicy, profile.btNetwork);
    addTearDown(() {
      profile.networkPolicy = previous.$1;
      profile.btNetwork = previous.$2;
    });
    Future<void> save() async {
      await tester.runAsync(() async {
        await tester.tap(find.text('保存线路规则'));
        await profile.settle();
      });
      await tester.pumpAndSettle();
    }

    await tap(tester, find.widgetWithText(InkWell, '我的'));
    expect(find.text('基础防护'), findsOneWidget);
    await tap(tester, find.text('网络加速'));
    await tap(tester, find.text('自定义'));
    await save();
    expect(find.text('自定义 · 跟随系统'), findsOneWidget);
    expect(profile.basicProtection, isFalse);
    await tap(tester, find.text('网络加速'));
    await tap(tester, find.text('BT 播放择优'));
    await save();
    expect(profile.btNetwork.autoPlayback, isTrue);
    expect(profile.networkRules, isEmpty);
    expect(find.text('自定义'), findsOneWidget);
  });

  testWidgets('我的 → 跨设备同步，仅 Cloudflare 唤起扫码，支持手填、取消、拒绝授权和核对配置', (tester) async {
    await launch(tester, size: const Size(360, 720));
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const endpoint = 'https://togata-sync-trial.test-account.workers.dev/sync.dat';
    final pairing = CloudPair.create('https://togata-sync.test-account.workers.dev');
    final scans = <Object?>[
      null,
      {'mode': 'manual'},
      PlatformException(code: 'camera_denied'),
      'https://test.workers.dev.example.com/sync.dat',
      '$endpoint?secret=private',
      pairing.qr,
      endpoint,
    ];
    var count = 0;
    messenger.setMockMethodCallHandler(library.channel, (call) async {
      expect(call.method, 'scanSyncQr');
      expect(call.arguments, isNull);
      final result = scans[count++];
      if (result is PlatformException) throw result;
      return result;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(library.channel, null));
    await tap(tester, find.widgetWithText(InkWell, '我的'));
    await tester.scrollUntilVisible(
      find.text('跨设备同步'),
      260,
      scrollable: find.descendant(of: find.byType(ListView), matching: find.byType(Scrollable)).last,
    );
    await tap(tester, find.text('跨设备同步'));
    await tap(tester, find.text('WebDAV'));
    expect(find.text('HTTPS WebDAV 文件地址'), findsOneWidget);
    final fields = find.descendant(of: find.byKey(const ValueKey('mobile-sync-settings')), matching: field);
    await tester.enterText(fields.at(2), '仅供测试');
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(count, 0);
    Future<void> openScanner() async {
      final before = count;
      await tester.tap(find.text('Cloudflare'));
      for (var i = 0; i < 50 && count == before; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump();
      }
      await tester.pumpAndSettle();
      expect(count, before + 1);
    }

    await openScanner();
    expect(find.text('WebDAV'), findsOneWidget);
    await openScanner();
    expect(find.text('手动输入'), findsOneWidget);
    expect(tester.widgetList<TextField>(fields).map((f) => f.obscureText), [false, true]);
    expect(tester.widget<TextField>(fields.last).controller!.text, isEmpty);
    await tester.enterText(fields.first, pairing.origin);
    await tap(tester, find.text('立即同步'));
    expect(find.textContaining('配对码无效'), findsOneWidget);
    await tap(tester, find.text('扫码'));
    expect(find.textContaining('允许 Togata 使用相机'), findsOneWidget);
    for (var i = 0; i < 2; i++) {
      await tap(tester, find.text('扫码'));
      expect(find.textContaining(i == 0 ? '有效的 HTTPS' : '请扫描 Togata'), findsOneWidget);
      expect(find.textContaining('private'), findsNothing);
    }
    await tap(tester, find.text('扫码'));
    expect(find.text('已扫描同步空间'), findsOneWidget);
    expect(find.text(pairing.origin), findsOneWidget);
    expect(fields, findsNothing);
    await tap(tester, find.text('手动输入'));
    expect(tester.widget<TextField>(fields.last).controller!.text, pairing.code);
    expect(await tester.runAsync(CloudPairStore(library.paths).read), isNull);
    await tap(tester, find.text('返回'));
    await openScanner();
    expect(count, scans.length);
    expect(find.text('WebDAV 同步'), findsOneWidget);
    expect(tester.widget<TextField>(fields.first).controller!.text, endpoint);
    expect(tester.widgetList<TextField>(fields).skip(1).every((f) => f.controller!.text.isEmpty), isTrue);
    await tap(tester, find.text('返回'));
    expect(find.text('WebDAV'), findsOneWidget);
    await tap(tester, find.text('关闭'));
  });

  testWidgets('横滑主栏目跟手翻页，片库直接切相邻栏目', (tester) async {
    await launch(tester);
    final search = tester.getRect(field);
    final avatar = find.byTooltip('个人设置');
    final settings = tester.getRect(avatar);
    Future<void> swipe(double dx) async {
      await tester.dragFrom(const Offset(195, 400), Offset(dx, 4));
      await tester.pumpAndSettle();
      expect(tester.getRect(field), search);
      expect(tester.getRect(avatar), settings);
    }

    final drag = await tester.startGesture(const Offset(300, 400));
    await drag.moveBy(const Offset(-24, 0));
    await drag.moveBy(const Offset(-100, 0));
    await tester.pump();
    expect(tester.getTopLeft(discovery).dx, inInclusiveRange(-125, -95));
    expect(tester.getRect(field), search);
    expect(tester.getRect(avatar), settings);
    await drag.moveBy(const Offset(-175, 0));
    await drag.up();
    await tester.pumpAndSettle();
    expect(list, findsOneWidget);
    await swipe(300);
    expect(discovery, findsOneWidget);
    await swipe(-300);
    expect(list, findsOneWidget);
    await swipe(-300);
    expect(find.text('把想看的影片收在这里'), findsOneWidget);
    await swipe(-300);
    expect(find.text('暂无观看记录'), findsOneWidget);
    await swipe(-300);
    expect(find.text('在线片源'), findsOneWidget);
    await swipe(300);
    await swipe(300);
    await swipe(300);
    expect(list, findsOneWidget);
    await swipe(300);
    expect(discovery, findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('看过直接展示共享观看历史，支持详情和取消清空', (tester) async {
    final film = Film(id: 'watched-test', title: '看过的影片');
    final finished = Film(id: 'finished-test', title: '已完成的影片');
    library.profile.record(film, 45, 120);
    library.profile.record(finished, 120, 120, finished: true);
    addTearDown(library.profile.clearProgress);
    await launch(tester);
    await tap(tester, find.widgetWithText(InkWell, '看过'));
    expect(historyRow('看过的影片'), findsOneWidget);
    expect(find.text('上次看到 00:45'), findsOneWidget);
    expect(historyRow('已完成的影片'), findsOneWidget);
    expect(find.text('已看完'), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsNWidgets(2));
    expect(find.byType(MobileCover), findsWidgets);
    await tester.tapAt(tester.getRect(historyRow('看过的影片')).centerRight - const Offset(24, 0));
    await tester.pumpAndSettle();
    expect(find.byType(MobileDetail), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await tap(tester, find.text('清空'));
    expect(find.text('清空观看历史？'), findsOneWidget);
    await tap(tester, find.text('取消'));
    expect(library.profile.history, hasLength(2));
    await tap(tester, find.widgetWithText(InkWell, '我的'));
    await tester.scrollUntilVisible(
      find.text('观看历史'),
      350,
      scrollable: find.descendant(of: find.byType(ListView), matching: find.byType(Scrollable)).last,
    );
    await tap(tester, find.text('观看历史'));
    expect(historyRow('看过的影片'), findsOneWidget);
    expect(library.profile.history, hasLength(2));
    expect(tester.takeException(), isNull);
  });

  testWidgets('看过轻划回弹，拉开的移除按钮可右滑或点别处收起', (tester) async {
    final film = Film(id: 'history-swipe', title: '滑动的影片');
    final other = Film(id: 'history-other', title: '另一部影片');
    library.profile.record(other, 31, 120);
    library.profile.record(film, 45, 120);
    addTearDown(library.profile.clearProgress);
    await launch(tester, size: const Size(320, 640), sources: {});
    await tap(tester, find.widgetWithText(InkWell, '看过'));
    final row = historyRow(film.title);
    final remove = find.widgetWithText(FilledButton, '移除');
    await tester.drag(row, const Offset(-36, 0));
    await tester.pumpAndSettle();
    expect(remove, findsNothing);
    await tester.drag(row, const Offset(-100, 0));
    await tester.pumpAndSettle();
    expect(remove.hitTestable(), findsOneWidget);
    await tester.dragFrom(tester.getCenter(row), const Offset(100, 0));
    await tester.pumpAndSettle();
    expect(remove, findsNothing);
    await tester.drag(row, const Offset(-100, 0));
    await tester.pumpAndSettle();
    await tester.drag(historyRow(other.title), const Offset(-100, 0));
    await tester.pumpAndSettle();
    expect(remove, findsOneWidget);
    expect(tester.getCenter(remove).dy, tester.getCenter(historyRow(other.title)).dy);
    await tester.tapAt(tester.getCenter(historyRow(other.title)));
    await tester.pumpAndSettle();
    expect(remove, findsNothing);
    expect(find.byType(MobileDetail), findsNothing);
    expect(library.profile.last(film)?.position, 45);
    expect(library.profile.last(other)?.position, 31);
  });

  testWidgets('看过快速左滑后要点移除才删除单条进度，撤销可恢复进度', (tester) async {
    final film = Film(id: 'history-remove', title: '待移除的影片');
    final other = Film(id: 'history-retained', title: '保留的影片');
    library.profile.record(other, 31, 120);
    library.profile.record(film, 45, 120);
    addTearDown(library.profile.clearProgress);
    await launch(tester, size: const Size(320, 640), sources: {});
    await tap(tester, find.widgetWithText(InkWell, '看过'));
    final remove = find.widgetWithText(FilledButton, '移除');
    await tester.fling(historyRow(film.title), const Offset(-270, 0), 1800);
    await tester.pumpAndSettle();
    expect(library.profile.last(film)?.position, 45);
    expect(historyRow(film.title), findsOneWidget);
    expect(find.text('已移出历史'), findsNothing);
    await tap(tester, remove);
    await waitForDiskUpdate(tester, '已移出历史');
    expect(historyRow(film.title), findsNothing);
    expect(historyRow(other.title), findsOneWidget);
    await tester.runAsync(() async {
      await tester.tap(find.text('撤销'));
      await library.profile.settle();
    });
    await tester.pumpAndSettle();
    expect(library.profile.last(film)?.position, 45);
    await tester.drag(historyRow(film.title), const Offset(-100, 0));
    await tester.pumpAndSettle();
    await tap(tester, remove);
    await waitForDiskUpdate(tester, '已移出历史');
    expect(library.profile.history.single.film.id, other.id);
    await tap(tester, find.text('清空'));
    await tap(tester, find.widgetWithText(TextButton, '清空').last);
    await waitForDiskUpdate(tester, '暂无观看记录');
    expect(find.text('撤销'), findsNothing);
    expect(library.profile.history, isEmpty);
  });

  testWidgets('我的中确认清理封面后刷新占用大小', (tester) async {
    final cover = File(p.join(library.paths.cache, '${'b' * 64}.poster'));
    await tester.runAsync(() async {
      await cover.parent.create(recursive: true);
      await cover.writeAsBytes(List.filled(128, 1));
    });
    await launch(tester, size: const Size(320, 640), sources: {});
    await tap(tester, find.widgetWithText(InkWell, '我的'));
    await tester.scrollUntilVisible(
      find.text('封面缓存'),
      280,
      scrollable: find.descendant(of: find.byType(ListView), matching: find.byType(Scrollable)).last,
    );
    await waitForDiskUpdate(tester, '已占用 128 B');
    final clear = find.widgetWithText(OutlinedButton, '清理');
    await tap(tester, clear);
    await tap(tester, find.text('取消'));
    expect(await tester.runAsync(cover.exists), isTrue);
    await tap(tester, clear);
    await tester.tap(find.widgetWithText(FilledButton, '清理'));
    await waitForDiskUpdate(tester, '已占用 0 B');
    expect(tester.widget<OutlinedButton>(clear).onPressed, isNull);
    expect(await tester.runAsync(cover.exists), isFalse);
  });

  test('清空观看历史会持久化并保留想看', () async {
    final film = Film(id: 'clear-history', title: '测试影片');
    library.profile.record(film, 45, 120);
    library.profile.toggle(film);
    addTearDown(() => library.profile.toggle(film));
    await library.clearProgress();
    expect(library.profile.history, isEmpty);
    expect(library.profile.saved(film), isTrue);
    final saved = jsonDecode(await File(p.join(folder.path, 'library.json')).readAsString()) as Map;
    expect(saved['history'], isEmpty);
  });

  testWidgets('横幅和指示区左右循环换图，网格切主栏目，点击大图进详情', (tester) async {
    await launch(tester, size: const Size(360, 640));
    final first = currentHero(tester);
    await tap(tester, find.bySemanticsLabel(RegExp('推荐 2，')));
    final second = currentHero(tester);
    expect(second, isNot(first));
    await tap(tester, hero);
    expect(find.byType(MobileDetail), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    for (final size in [const Size(360, 640), const Size(640, 360)]) {
      tester.view.physicalSize = size;
      await tester.pumpAndSettle();
      expect(currentHero(tester), second);
      final dx = Offset(tester.getSize(hero).width * .7, 0);
      await tester.drag(hero, dx);
      await tester.pumpAndSettle();
      expect(currentHero(tester), first);
      await tester.drag(hero, dx);
      await tester.pumpAndSettle();
      final last = currentHero(tester);
      expect(last, isNot(anyOf(first, second)));
      await tester.dragFrom(tester.getBottomRight(hero) - const Offset(42, 20), -dx);
      await tester.pumpAndSettle();
      expect(currentHero(tester), first);
      await tester.dragFrom(tester.getTopRight(hero) + const Offset(-8, 30), -dx);
      await tester.pumpAndSettle();
      expect(currentHero(tester), second);
    }
    tester.view.physicalSize = const Size(360, 640);
    await tester.pumpAndSettle();
    await tester.drag(movies.hitTestable().first, const Offset(-260, 0));
    await tester.pumpAndSettle();
    expect(list, findsOneWidget);
    await tap(tester, find.text('发现'));
    expect(currentHero(tester), second);
    expect(tester.takeException(), isNull);
  });

  testWidgets('发现页竖刷保留顶栏，回顶后再点或下拉才换批', (tester) async {
    final saved = library.catalog.featured.last;
    library.profile.toggle(saved);
    library.profile.record(saved, 30, 120);
    addTearDown(() {
      library.profile.toggle(saved);
      library.profile.clearProgress();
    });
    await launch(tester);
    final search = find.byTooltip('搜索片库').hitTestable();
    final scroll = tester.widget<CustomScrollView>(discovery).controller!;
    await tap(tester, find.bySemanticsLabel(RegExp('推荐 2，')));
    final selected = currentHero(tester);
    expect(scroll.offset, 0);
    await tester.dragFrom(const Offset(315, 525), const Offset(-290, 2));
    await tester.pumpAndSettle();
    expect(list, findsOneWidget);
    await tap(tester, find.text('发现'));
    await tester.drag(hero, const Offset(4, -335));
    await tester.pumpAndSettle();
    expect(scroll.offset, greaterThan(250));
    expect(search, findsOneWidget);
    expect(find.text('继续观看').hitTestable(), findsOneWidget);
    await tester.drag(discovery, const Offset(0, 85));
    await tester.pumpAndSettle();
    expect(scroll.offset, greaterThan(100));
    expect(search, findsOneWidget);
    final y = scroll.offset;
    await tap(tester, find.text('片库'));
    await tap(tester, find.text('发现'));
    expect(scroll.offset, closeTo(y, 1));
    await tap(tester, find.text('发现'));
    expect(scroll.offset, 0);
    expect(currentHero(tester), selected);
    final first = tester.widget<MobilePoster>(movies.hitTestable().first).film;
    await tap(tester, find.text('发现'));
    final refreshed = currentHero(tester);
    expect(refreshed, isNot(selected));
    expect(tester.widget<MobilePoster>(movies.hitTestable().first).film.id, isNot(first.id));
    await tester.drag(hero, const Offset(5, 270));
    await tester.pumpAndSettle();
    expect(currentHero(tester), isNot(refreshed));
    expect(search, findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('发现页滑到后面的推荐再转屏，当前影片仍在视野里', (tester) async {
    await launch(tester);
    for (var i = 0; i < 4; i++) {
      await tester.drag(discovery, const Offset(0, -480));
      await tester.pumpAndSettle();
    }
    final first = tester.widget<MobilePoster>(movies.hitTestable().first).film;
    tester.view.physicalSize = const Size(844, 390);
    await tester.pumpAndSettle();
    final matching = find.byWidgetPredicate((w) => w is MobilePoster && w.film.id == first.id);
    expect(matching.hitTestable(), findsWidgets);
    expect(tester.takeException(), isNull);
  });

  testWidgets('横屏刷到末组后转回竖屏，前面多出的网格行不会挤走当前影片', (tester) async {
    await launch(tester, size: const Size(798, 402));
    final scroll = tester.widget<CustomScrollView>(discovery).controller!;
    scroll.jumpTo(scroll.position.maxScrollExtent);
    await tester.pumpAndSettle();
    final grids = find.descendant(of: discovery, matching: find.byType(MobileFilmGrid));
    final grid = tester.widget<MobileFilmGrid>(grids.last);
    final first = find.byWidgetPredicate((w) => w is MobilePoster && w.film.id == grid.films.first.id);
    scroll.jumpTo(scroll.offset + tester.getTopLeft(first).dy + 20);
    await tester.pumpAndSettle();
    expect(first.hitTestable(), findsOneWidget);
    tester.view.physicalSize = const Size(402, 798);
    await tester.pumpAndSettle();
    expect(first.hitTestable(), findsOneWidget);
  });

  testWidgets('统一片库按范围切换普通与 BT，搜索独有片目', (tester) async {
    await launch(tester);
    await tap(tester, find.text('片库'));
    final ordinary = library.browse(scope: '普通目录');
    final combined = library.browse();
    expect(combined.length, greaterThan(ordinary.length));
    final paired = library.browse(query: 'Interstellar 2014');
    expect(paired.single.title, '星际穿越');
    expect(paired.single.id, isNot(startsWith('bt-film:')));
    expect(paired.titleAt(0)?.imdb, 'tt0816692');
    expect(find.text('${combined.length} 部影片'), findsOneWidget);
    Future<void> scope(String value) async {
      await tap(tester, find.byKey(const ValueKey('filter-范围')));
      await tap(tester, find.widgetWithText(ChoiceChip, value));
    }

    await scope('普通目录');
    expect(find.text('${ordinary.length} 部影片'), findsOneWidget);
    await scope('BT 目录');
    expect(find.text('${bt.titles.length} 部影片'), findsOneWidget);
    await scope('全部');
    final ordinaryIds = ordinary.map((film) => film.identity).toSet();
    final onlyBt = combined.firstWhere((film) => !ordinaryIds.contains(film.identity));
    await tester.enterText(field, onlyBt.title);
    await tester.pump(const Duration(milliseconds: 250));
    await tester.pumpAndSettle();
    expect(
      find.byWidgetPredicate((w) => w is MobilePoster && w.film.identity == onlyBt.identity).hitTestable(),
      findsWidgets,
    );
    await tap(tester, find.byTooltip('清除搜索'));
    expect(find.text('${combined.length} 部影片'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('分页与范围切换保留主栏目位置，BT 目录连续滚动', (tester) async {
    await launch(tester);
    await tap(tester, find.text('片库'));
    await tap(tester, find.byKey(const ValueKey('filter-类型')));
    await tap(tester, find.widgetWithText(FilterChip, '喜剧'));
    await tap(tester, find.text('完成'));
    final comedy = library.browse(genre: '喜剧');
    expect(find.text('${comedy.length} 部影片'), findsOneWidget);
    await tap(tester, find.byTooltip('下一页'));
    expect(find.text('2 / ${(comedy.length / 36).ceil()}'), findsWidgets);
    await tester.drag(list, const Offset(-4, -330));
    await tester.pumpAndSettle();
    final y = offset(tester);
    expect(y, greaterThan(200));
    await tester.drag(list, const Offset(-320, -6));
    await tester.pumpAndSettle();
    expect(find.text('想看'), findsWidgets);
    await tap(tester, find.text('片库'));
    expect(offset(tester), closeTo(y, 1));
    tester.widget<CustomScrollView>(list).controller!.jumpTo(0);
    await tester.pumpAndSettle();
    await tap(tester, find.byKey(const ValueKey('filter-范围')));
    await tap(tester, find.widgetWithText(ChoiceChip, 'BT 目录'));
    await tap(tester, clearFilters);
    await tap(tester, find.byKey(const ValueKey('filter-范围')));
    await tap(tester, find.widgetWithText(ChoiceChip, 'BT 目录'));
    expect(find.byTooltip('下一页'), findsNothing);
    for (var i = 0; i < 4; i++) {
      await tester.drag(list, const Offset(0, -560));
      await tester.pumpAndSettle();
    }
    final btY = offset(tester);
    expect(btY, greaterThan(1500));
    await tap(tester, find.text('想看'));
    await tap(tester, find.text('片库'));
    expect(offset(tester), closeTo(btY, 1));
    tester.widget<CustomScrollView>(list).controller!.jumpTo(0);
    await tester.pumpAndSettle();
    await tap(tester, clearFilters);
    expect(offset(tester), 0);
    expect(tester.widget<TextButton>(clearFilters).onPressed, isNull);
    expect(find.text('${library.browse().length} 部影片'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('同组多选、跨组收窄，收起不保存，点不限只清空当前组', (tester) async {
    await launch(tester, size: const Size(900, 820));
    await tap(tester, find.text('片库'));
    Future<void> pick(String filter, List<String> values) async {
      await tap(tester, find.byKey(ValueKey('filter-$filter')));
      for (final value in values) {
        await tap(tester, find.widgetWithText(FilterChip, value));
      }
      await tap(tester, find.text('完成'));
    }

    await pick('类型', ['喜剧', '动作']);
    expect(find.text('喜剧、动作'), findsOneWidget);
    final all = library.browse();
    final genres = all.where((film) => genreMatches(film.genres, '喜剧') || genreMatches(film.genres, '动作'));
    expect(find.text('${genres.length} 部影片'), findsOneWidget);
    await pick('年份', ['2010 年代', '2020 年代']);
    final recent = genres.where((film) => film.year >= 2010 && film.year < 2030);
    expect(recent.length, inExclusiveRange(0, genres.length));
    expect(find.text('${recent.length} 部影片'), findsOneWidget);
    await tap(tester, find.byKey(const ValueKey('filter-类型')));
    await tap(tester, find.widgetWithText(FilterChip, '喜剧'));
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('喜剧、动作'), findsOneWidget);
    expect(find.text('${recent.length} 部影片'), findsOneWidget);

    await pick('年份', ['不限年代']);
    expect(find.text('${genres.length} 部影片'), findsOneWidget);
    await pick('类型', ['喜剧']);
    expect(find.text('动作'), findsOneWidget);
    await pick('类型', ['动作']);
    expect(tester.widget<TextButton>(clearFilters).onPressed, isNull);
    await pick('IMDb 评分', ['9 分及以上', '8–9 分']);
    await pick('豆瓣评分', ['9 分及以上', '8–9 分']);
    expect(find.text('IMDb 9 分及以上、8–9 分'), findsOneWidget);
    expect(find.text('豆瓣 9 分及以上、8–9 分'), findsOneWidget);
    await pick('IMDb 评分', ['不限评分']);
    expect(find.text('豆瓣 9 分及以上、8–9 分'), findsOneWidget);
    await tester.drag(find.byKey(const ValueKey('filter-豆瓣评分')), const Offset(-400, 0));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const ValueKey('filter-排序')));
    await tester.pumpAndSettle();
    await tap(tester, find.byKey(const ValueKey('filter-排序')));
    await tap(tester, find.widgetWithText(ChoiceChip, '豆瓣评分从高到低'));
    final expected = library.browse(doubanRatings: const {'9 分及以上', '8–9 分'}, sort: CatalogSort.douban);
    if (expected.isNotEmpty) {
      expect(find.text('${expected.length} 部影片'), findsOneWidget);
      expect(tester.widget<MobilePoster>(movies.first).film.id, expected.first.id);
    } else {
      expect(find.text('没有找到符合条件的电影'), findsOneWidget);
    }
    await tap(tester, clearFilters);
    expect(find.text('${all.length} 部影片'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('从发现进入的最近上新只在本次片库生效，手选范围保留到清空', (tester) async {
    await launch(tester, sources: {});
    tester.widget<MobileDiscovery>(find.byType(MobileDiscovery)).onArrivals!();
    await tester.pumpAndSettle();
    expect(find.text('最近上新'), findsOneWidget);
    await tap(tester, find.text('想看'));
    await tap(tester, find.text('片库'));
    expect(find.text('全部'), findsOneWidget);
    expect(tester.widget<TextButton>(clearFilters).onPressed, isNull);

    await tap(tester, find.text('全部'));
    await tap(tester, find.widgetWithText(ChoiceChip, '最近上新'));
    await tap(tester, find.text('发现'));
    await tap(tester, find.text('片库'));
    expect(find.text('最近上新'), findsOneWidget);
    await tester.enterText(field, 'Interstellar 2014');
    await submit(tester);
    await tester.pumpAndSettle();
    await tap(tester, clearFilters);
    expect(tester.widget<TextField>(field).controller!.text, 'Interstellar 2014');
    expect(tester.widget<MobilePoster>(movies).film.title, '星际穿越');
  });

  testWidgets('长目录转屏后保留画面中原先的电影，滑动时不重建仍可见的海报', (tester) async {
    await launch(tester);
    await tap(tester, find.text('片库'));
    await tap(tester, find.byKey(const ValueKey('filter-范围')));
    await tap(tester, find.widgetWithText(ChoiceChip, 'BT 目录'));
    final scroll = tester.widget<CustomScrollView>(list).controller!;
    scroll.jumpTo(210320);
    await tester.pumpAndSettle();
    final first = tester.widget<MobilePoster>(movies.hitTestable().first);
    final sameFilm = find.byWidgetPredicate((w) => w is MobilePoster && w.film.id == first.film.id);
    scroll.jumpTo(scroll.offset + 4);
    await tester.pumpAndSettle();
    expect(tester.widget<MobilePoster>(sameFilm), same(first));
    tester.view.physicalSize = const Size(840, 390);
    await tester.pumpAndSettle();
    expect(tester.getRect(sameFilm).overlaps(tester.getRect(list)), isTrue);
    expect(movies.evaluate().length, lessThan(45));
    expect(tester.takeException(), isNull);
  });

  testWidgets('窄屏电视剧默认全部剧集，可按编号筛选并从 BT 选集', (tester) async {
    await launch(tester, size: const Size(320, 640), sources: {});
    await tap(tester, find.text('片库'));
    await tap(tester, find.byKey(const ValueKey('kind-电视剧')));
    await tap(tester, find.byKey(const ValueKey('filter-范围')));
    expect(tester.widget<ChoiceChip>(find.widgetWithText(ChoiceChip, '全部剧集')).selected, isTrue);
    await tap(tester, find.widgetWithText(ChoiceChip, '已匹配编号'));
    final matched = library.catalog.browseBtSeries(bt);
    expect(matched, isNotEmpty);
    expect(find.byKey(const ValueKey('filter-画质')), findsNothing);
    expect(find.byKey(const ValueKey('filter-时长')), findsNothing);
    await tap(tester, find.byKey(const ValueKey('filter-范围')));
    await tap(tester, find.widgetWithText(ChoiceChip, '全部剧集'));
    final show = matched.first;
    await tester.enterText(field, show.title);
    await tester.pump(const Duration(milliseconds: 250));
    await tester.pumpAndSettle();
    final poster = find
        .byWidgetPredicate((w) => w is MobilePoster && w.film.title == show.title)
        .hitTestable()
        .first;
    await tap(tester, poster);
    expect(find.text('在线播放'), findsOneWidget);
    await tap(tester, find.text('BT 片源'));
    final episode = library.catalog.btEpisodesOf(show).first;
    await tap(tester, find.text(episode.title.replaceFirst('${show.title} · ', '')));
    expect(tester.widget<MobileDetail>(find.byType(MobileDetail)).film.id, episode.id);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await tap(tester, find.byKey(const ValueKey('kind-电影')));
    await tester.drag(find.byKey(const PageStorageKey('filters')), const Offset(-480, 0));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('filter-画质')).hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('普通剧进入共用选集，默认在线并可切换 BT', (tester) async {
    await launch(tester, size: const Size(360, 720));
    final online = library.catalog.browse(
      filter: const CatalogFilter(scope: '电视剧'),
      enabled: library.enabled,
    );
    final all = library.browse(scope: '全部剧集');
    final show = online.firstWhere(
      (film) => library.catalog.episodesOf(film, enabled: library.enabled).isNotEmpty,
    );
    expect(all.map((film) => film.id), contains(show.id));
    await tap(tester, find.text('片库'));
    await tap(tester, find.byKey(const ValueKey('kind-电视剧')));
    await tester.enterText(field, show.title);
    await tester.pump(const Duration(milliseconds: 250));
    await tester.pumpAndSettle();
    final poster = find.byWidgetPredicate((w) => w is MobilePoster && w.film.id == show.id).hitTestable();
    await tap(tester, poster);
    expect(tester.widget<TextButton>(find.widgetWithText(TextButton, '在线播放')).onPressed, isNull);
    expect(find.byType(ActionRow), findsWidgets);
    await tap(tester, find.text('BT 片源'));
    expect(tester.widget<TextButton>(find.widgetWithText(TextButton, 'BT 片源')).onPressed, isNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets('整剧从 BT 选集加入想看，再打开时保留 BT 来源', (tester) async {
    await launch(tester, size: const Size(320, 640), sources: {});
    await tap(tester, find.text('片库'));
    await tap(tester, find.byKey(const ValueKey('kind-电视剧')));
    final show = library.catalog.browseBtSeries(bt).firstWhere((f) => f.title == '老友记第二季');
    addTearDown(() => library.profile.toggle(show));
    await tester.enterText(field, show.title);
    await tester.pump(const Duration(milliseconds: 250));
    await tester.pumpAndSettle();
    final poster = find.byWidgetPredicate((w) => w is MobilePoster && w.film.id == show.id).hitTestable();
    await tap(tester, poster);
    expect(find.text('BT 片源'), findsOneWidget);
    expect(tester.widget<TextButton>(find.widgetWithText(TextButton, 'BT 片源')).onPressed, isNull);
    await tester.runAsync(() async {
      await tester.tap(find.byTooltip('加入想看'));
      await library.profile.settle();
    });
    await tester.pumpAndSettle();
    expect(library.profile.saved(show), isTrue);
    expect(library.profile.savedFromBt(show), isTrue);
    await tap(tester, find.byTooltip('关闭选集'));
    await tap(tester, find.text('想看'));
    final saved = find.byWidgetPredicate((w) => w is MobilePoster && w.film.id == show.id).hitTestable();
    await tap(tester, saved);
    expect(tester.widget<TextButton>(find.widgetWithText(TextButton, 'BT 片源')).onPressed, isNull);
    await tap(tester, find.text('在线播放'));
    expect(tester.widget<TextButton>(find.widgetWithText(TextButton, '在线播放')).onPressed, isNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets('顶栏原地输入，选词后命中才切片库，清空后留在片库', (tester) async {
    await launch(tester);
    await tap(tester, find.widgetWithText(InkWell, '想看'));
    await tap(tester, field);
    expect(find.text('把想看的影片收在这里'), findsOneWidget);
    tester.testTextInput.updateEditingValue(
      const TextEditingValue(text: '星际', composing: TextRange(start: 0, end: 2)),
    );
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('把想看的影片收在这里'), findsOneWidget);
    tester.testTextInput.updateEditingValue(const TextEditingValue(text: '星际'));
    await tester.pump(const Duration(milliseconds: 240));
    await tester.pumpAndSettle();
    expect(list, findsOneWidget);
    expect(tester.widget<TextField>(field).focusNode!.hasFocus, isTrue);
    expect(tester.widget<TextField>(field).controller!.text, '星际');
    await tester.enterText(field, 'Interstellar 2014');
    await tester.pump(const Duration(milliseconds: 250));
    await tester.pumpAndSettle();
    expect(tester.widget<MobilePoster>(movies).film.title, '星际穿越');
    await tap(tester, find.byTooltip('清除搜索'));
    expect(list, findsOneWidget);
    expect(tester.widget<TextField>(field).controller!.text, isEmpty);
    expect(find.textContaining('1 / '), findsWidgets);
  });

  testWidgets('手机点搜索框展开最近搜索，支持单删、清空、撤销和直接选词', (tester) async {
    final profile = library.profile;
    profile.queries.addAll(['老友记第二季', '星际穿越', '移除这条']);
    await launch(tester, size: const Size(320, 600), sources: {});
    addTearDown(tester.view.resetViewInsets);
    await tester.enterText(field, 'https://example.invalid/watch?id=1');
    await submit(tester);
    expect(profile.queries, ['老友记第二季', '星际穿越', '移除这条']);
    await tester.enterText(field, '');
    tester.view.viewInsets = const FakeViewPadding(bottom: 340);
    await tap(tester, field);
    final title = find.text('最近搜索');
    expect(tester.getTopLeft(title).dy, greaterThan(tester.getBottomLeft(field).dy));
    expect(find.text('取消'), findsOneWidget);
    expect(find.byTooltip('个人设置'), findsNothing);
    final menu = find.ancestor(of: title, matching: find.byType(SingleChildScrollView)).first;
    expect(tester.getBottomLeft(menu).dy, lessThanOrEqualTo(260));
    tester.view.resetViewInsets();
    await tester.pumpAndSettle();
    Future<void> edit(Finder control) async {
      await tester.tap(control);
      await waitForDiskUpdate(tester);
    }

    await edit(find.byTooltip('移除「移除这条」'));
    expect(profile.queries, ['老友记第二季', '星际穿越']);
    await edit(find.widgetWithText(TextButton, '清空'));
    expect(title, findsNothing);
    expect(profile.queries, isEmpty);
    await edit(find.text('撤销'));
    expect(profile.queries, ['老友记第二季', '星际穿越']);
    await tap(tester, field);
    await edit(find.text('老友记第二季'));
    expect(title, findsNothing);
    expect(tester.widget<TextField>(field).controller!.text, '老友记第二季');
    expect(tester.widget<MobilePoster>(movies.first).film.title, '老友记第二季');
    expect(profile.queries, ['老友记第二季', '星际穿越']);
  });

  testWidgets('首页只搜到剧名时，直接进入电视剧结果', (tester) async {
    await launch(tester, sources: {});
    await tester.enterText(field, '老友记第二季');
    await submit(tester);
    await tester.pumpAndSettle();
    expect(find.text('全部剧集'), findsOneWidget);
    expect(tester.widget<MobilePoster>(movies.first).film.title, '老友记第二季');
  });

  testWidgets('首页搜索同时显示 BT 独有片目，范围切换共用搜索词', (tester) async {
    await launch(tester, sources: {});
    final ordinaryIds = library.browse(scope: '普通目录').map((film) => film.identity).toSet();
    final onlyBt = library.browse().firstWhere((film) => !ordinaryIds.contains(film.identity));
    await tester.enterText(field, onlyBt.title);
    await submit(tester);
    await tester.pumpAndSettle();
    expect(
      find.byWidgetPredicate((w) => w is MobilePoster && w.film.identity == onlyBt.identity).hitTestable(),
      findsWidgets,
    );
    await tap(tester, find.byKey(const ValueKey('filter-范围')));
    await tap(tester, find.widgetWithText(ChoiceChip, 'BT 目录'));
    expect(tester.widget<TextField>(field).controller!.text, onlyBt.title);
    expect(
      find.byWidgetPredicate((w) => w is MobilePoster && w.film.identity == onlyBt.identity).hitTestable(),
      findsWidgets,
    );
    await tap(tester, find.byTooltip('清除搜索'));
    expect(tester.widget<TextField>(field).controller!.text, isEmpty);
    expect(find.text('${bt.titles.length} 部影片'), findsOneWidget);
  });

  testWidgets('未启用站点时输入无匹配保留发现，提交可选片源，系统返回清空搜索', (tester) async {
    await launch(tester, sources: {});
    await tap(tester, find.byTooltip('搜索片库'));
    expect(tester.widget<TextField>(field).focusNode!.hasFocus, isTrue);
    await tester.enterText(field, '找不到的电影XYZ');
    await tester.pump(const Duration(milliseconds: 70));
    await tap(tester, find.byTooltip('清除搜索'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(discovery.hitTestable(), findsOneWidget);
    await tester.enterText(field, '无结果ABCDEFG');
    await submit(tester);
    await tester.pumpAndSettle();
    expect(find.text('选择片源').hitTestable(), findsOneWidget);
    expect(find.text('没有找到符合条件的电影'), findsOneWidget);
    await tester.enterText(field, 'Dune Part Two 2024');
    await submit(tester);
    await tester.pumpAndSettle();
    expect(movies.hitTestable(), findsWidgets);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(field).controller!.text, isEmpty);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(discovery.hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('筛选横滑不切库，详情返回后仍在原处，宽屏侧栏与窄屏底栏保留页码', (tester) async {
    await launch(tester, size: const Size(320, 640));
    await tap(tester, find.text('片库'));
    await tester.drag(find.text('类型'), const Offset(-450, 0));
    await tester.pumpAndSettle();
    expect(list, findsOneWidget);
    await tap(tester, find.text('排序'));
    await tap(tester, find.text('较新上映'));
    final first = library.browse(scope: '全部', sort: CatalogSort.newest).first;
    expect(tester.widget<MobilePoster>(movies.first).film.id, first.id);
    await tap(tester, find.byTooltip('下一页'));
    await tester.drag(list, const Offset(0, -290));
    await tester.pumpAndSettle();
    final before = offset(tester);
    await tap(tester, movies);
    expect(find.byType(MobileDetail), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(offset(tester), closeTo(before, 1));
    tester.view.physicalSize = const Size(800, 360);
    await tester.pumpAndSettle();
    expect(tester.getCenter(find.text('片库')).dx, lessThan(75));
    await tap(tester, find.text('片库'));
    expect(find.textContaining('2 / '), findsWidgets);
    tester.view.physicalSize = const Size(320, 640);
    await tester.pumpAndSettle();
    expect(tester.getCenter(find.text('片库')).dy, greaterThan(580));
    await tap(tester, find.textContaining('2 / '));
    final pageInput = find.byKey(const ValueKey('page-input'));
    await tester.enterText(pageInput, '999');
    await tap(tester, find.text('跳转'));
    expect(find.text('页码超出范围'), findsOneWidget);
    await tap(tester, find.text('最后一页'));
    final next = find.widgetWithIcon(IconButton, Icons.chevron_right);
    expect(tester.widget<IconButton>(next.first).onPressed, isNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets('窄屏放大字号、横屏键盘和系统安全区域不挡搜索与筛选', (tester) async {
    tester.platformDispatcher.textScaleFactorTestValue = 1.8;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    addTearDown(tester.view.resetViewInsets);
    addTearDown(tester.view.resetPadding);
    tester.view.padding = const FakeViewPadding(top: 32, bottom: 24);
    await launch(tester, size: const Size(320, 600), sources: {});
    await tap(tester, find.text('片库'));
    await tester.drag(find.byKey(const PageStorageKey('filters')), const Offset(-155, 0));
    await tester.pumpAndSettle();
    await tester.drag(find.byKey(const PageStorageKey('filters')), const Offset(300, 0));
    await tester.pumpAndSettle();
    await tap(tester, find.byKey(const ValueKey('filter-类型')));
    await tap(tester, find.widgetWithText(FilterChip, '剧情'));
    await tap(tester, find.text('完成'));
    expect(tester.widget<TextButton>(clearFilters).onPressed, isNotNull);
    await tap(tester, find.byKey(const ValueKey('filter-范围')));
    await tap(tester, find.widgetWithText(ChoiceChip, 'BT 目录'));
    expect(tester.widget<TextButton>(clearFilters).onPressed, isNotNull);
    await tap(tester, clearFilters);
    await tap(tester, find.byTooltip('搜索片库'));
    tester.view.physicalSize = const Size(720, 320);
    tester.view.padding = const FakeViewPadding(left: 30, top: 24);
    tester.view.viewInsets = const FakeViewPadding(bottom: 186);
    await tester.pumpAndSettle();
    final normalInput = field.hitTestable();
    expect(tester.widget<TextField>(normalInput).focusNode!.hasFocus, isTrue);
    await tester.enterText(normalInput, '喜剧');
    await submit(tester);
    tester.view.resetViewInsets();
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(normalInput).controller!.text, '喜剧');
    await tap(tester, find.text('我的'));
    await tester.drag(find.byType(ListView).first, const Offset(0, -220));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });
}
