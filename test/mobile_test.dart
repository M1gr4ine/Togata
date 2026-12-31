import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:togata/catalog/catalog.dart';
import 'package:togata/catalog/protection.dart';
import 'package:togata/catalog/network_rules.dart';
import 'package:togata/mobile/app.dart';
import 'package:togata/mobile/library.dart';
import 'package:togata/mobile/widgets.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('app.togata/mobile');
  late Directory directory;
  late MobileLibrary library;
  final calls = <MethodCall>[];

  setUp(() async {
    calls.clear();
    directory = await Directory.systemTemp.createTemp('togata-mobile-test-');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      calls.add(call);
      return call.method == 'openVideo';
    });
    library = await MobileLibrary.open(p.absolute('content'), directory.path, channel: channel);
  });

  tearDown(() async {
    await library.shutdown();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
    await directory.delete(recursive: true);
  });

  test('真实片库筛选、BT 目录与资料保存', () async {
    expect(library.enabled, isEmpty);
    expect(library.browse(scope: '普通目录'), isEmpty);
    final film = library.browse(scope: '精选', query: 'Interstellar 2014').single;
    final bt = await library.torrents();
    expect(bt.browse(const BtFilter(query: 'Dune Part Two 2024')), isNotEmpty);
    await library.toggle(film);
    expect(library.profile.saved(film), isTrue);
    expect(File(p.join(directory.path, 'library.json')).existsSync(), isTrue);
  });

  test('系统播放只接收允许的地址，成功后记录打开而不伪造进度', () async {
    final film = Film(id: 'test', title: '测试', personal: true);
    final direct = MovieSource(url: 'https://example.org/movie.mp4');
    expect(library.playableUrl(film, direct), direct.url);
    expect(library.playableUrl(film, MovieSource(url: library.paths.library)), isNull);
    expect(library.playableUrl(film, MovieSource(url: 'imports/movie.mp4')), isNull);
    expect(library.playableUrl(film, MovieSource(url: library.paths.content)), isNull);
    expect(library.playableUrl(film, MovieSource(url: 'https://example.org/movie.m3u8')), isNull);
    expect(library.playableUrl(film, MovieSource(url: 'http://example.org/movie.mp4')), isNull);
    expect(library.playableUrl(film, MovieSource(url: 'https://example.org/movie.mp4', hls: true)), isNull);
    expect(library.playableUrl(film, MovieSource(url: 'https://127.0.0.1/movie.mp4')), isNull);
    expect(await library.openVideo(film, direct), isTrue);
    expect(calls.single.method, 'openVideo');
    expect((calls.single.arguments as Map)['title'], '测试');
    expect(library.opened.single.title, '测试');
    expect(library.profile.history, isEmpty);
    expect(File(p.join(directory.path, 'mobile-opened.json')).existsSync(), isTrue);
  });

  test('升级后想看、进度和最近打开使用当前片库线路', () async {
    final current = library.catalog.featured.first;
    final old = current.copyWith(
      sources: [MovieSource(url: 'https://example.org/old.mp4', provider: 'old-fixture')],
    );
    final personal = Film(
      id: current.id,
      title: '个人影片',
      origin: 'Personal',
      personal: true,
      sources: [MovieSource(url: 'https://media.example.org/personal.mp4')],
    );
    await library.shutdown();
    await File(p.join(directory.path, 'library.json')).writeAsString(
      jsonEncode({
        'watchlist': [old.toJson()],
        'history': [
          {'movie': old.toJson(), 'position': 45, 'duration': 120, 'updated': '2026-01-01T00:00:00Z'},
        ],
      }),
    );
    await File(p.join(directory.path, 'mobile-opened.json'))
        .writeAsString(jsonEncode([old.toJson(), personal.toJson()]));

    library = await MobileLibrary.open(p.absolute('content'), directory.path, channel: channel);
    for (final restored in [
      library.profile.watchlist.single,
      library.profile.history.single.film,
      library.opened.first,
    ]) {
      expect(restored.sources.map((s) => s.url), current.sources.map((s) => s.url));
    }
    expect(library.profile.last(current)?.resume, 45);
    expect(library.opened.last.sources.single.url, personal.sources.single.url);
  });

  test('海报偏好独立保存，封面回退保持站点选择不变', () async {
    library.profile.selectedSites = {'site-retained'};
    library.profile.online = true;
    final original = library.enabled.toSet();
    final film = Film(
      id: 'bt-film:test',
      title: '测试',
      imdb: 'tt1234567',
      poster: 'https://image.tmdb.org/t/p/w342/example.jpg',
      backdrop: 'https://image.tmdb.org/t/p/w1280/example.jpg',
    );
    expect(library.coverCandidates(film), isEmpty);
    await library.setCovers(true);
    expect(library.enabled, original);
    expect(library.profile.selectedSites, {'site-retained'});
    expect(library.coverCandidates(film), [
      film.poster,
      film.backdrop,
      'https://images.metahub.space/poster/medium/tt1234567/img',
    ]);
    expect(library.coverCandidates(film.copyWith(imdb: 'tt12/bad')), [film.poster, film.backdrop]);
    await library.shutdown();
    library = await MobileLibrary.open(p.absolute('content'), directory.path, channel: channel);
    expect(library.coversEnabled, isTrue);
    await library.setCovers(false);
    expect(library.coverCandidates(film), isEmpty);
  });

  test('普通片库仅在缺少两种图片且已有合法 IMDb 编号时补海报', () async {
    final movie = Film(id: 'online:one', origin: 'Community', imdb: 'tt1234567');
    expect(library.coverCandidates(movie), isEmpty);
    await library.setCovers(true);
    for (final (imdb, valid) in [
      ('', false),
      ('tt123/567', false),
      ('tt123456a', false),
      for (var n = 6; n <= 11; n++) ('tt${'1' * n}', n >= 7 && n <= 10),
    ]) {
      for (final personal in [true, false]) {
        for (final poster in ['', 'images/discover/cover.png']) {
          for (final backdrop in ['', 'images/discover/still.png']) {
            final film = movie.copyWith(imdb: imdb, personal: personal, poster: poster, backdrop: backdrop);
            final images = [poster, backdrop].where((s) => s.isNotEmpty).toList();
            if (!personal && images.isEmpty && valid) {
              images.add('https://images.metahub.space/poster/medium/$imdb/img');
            }
            expect(library.coverCandidates(film), images, reason: '$imdb, $personal, $poster, $backdrop');
          }
        }
      }
    }
  });

  test('修改海报偏好不解除基础防护，只有切换模式后才启用已存直连', () async {
    final net = library.net;
    const host = 'image.tmdb.org';
    const media = 'https://cdn.example.org/a.m3u8';
    library.profile.networkRules[CatalogWeb.hlsRule] = 2;
    await library.setCoverRoute(2);
    expect(library.profile.basicProtection, isTrue);
    expect(net.mode(host), 'system');
    expect(net.mediaRoute(media, true), 'system');
    await expectLater(net.testDirect(host), throwsStateError);
    final draft = NetworkRuleDraft(net);
    expect(await draft.save(library, policy: NetworkPolicy.custom), isTrue);
    expect(net.mode(host), 'direct');
    expect(net.mediaRoute(media, true), 'direct');
    expect(net.canTestDirect(host), isTrue);
    expect(await draft.save(library, policy: NetworkPolicy.basic), isTrue);
    expect(net.mode(host), 'system');
    expect(net.mediaRoute(media, true), 'system');
    expect(library.profile.networkRules['group:海报'], 2);
    expect(library.profile.networkRules[CatalogWeb.hlsRule], 2);
    expect(calls, isEmpty);
  });

  test('海报线路持久化，保留其他分组并清除海报域名覆盖', () async {
    library.profile.networkPolicy = NetworkPolicy.custom;
    expect(library.coversEnabled, isFalse);
    expect(library.coverRoute, 0);
    expect(library.profile.networkRules, isEmpty);
    library.profile.networkRules['group:普通片源'] = 2;
    library.profile.networkRules['api.ffzyapi.com'] = 1;
    library.profile.networkRules['image.tmdb.org'] = 2;
    library.profile.networkRules['snzypic.vip'] = 0;

    await library.setCoverRoute(1);
    expect(library.coverRoute, 1);
    expect(library.net.mode('image.tmdb.org'), 'auto');
    expect(library.profile.networkRules, {'group:普通片源': 2, 'api.ffzyapi.com': 1, 'group:海报': 1});
    expect(library.coverRouteRevision, 1);
    expect(calls, isEmpty);

    await library.shutdown();
    library = await MobileLibrary.open(p.absolute('content'), directory.path, channel: channel);
    expect(library.coversEnabled, isFalse);
    expect(library.coverRoute, 1);
    expect(library.profile.networkRules['group:普通片源'], 2);
    expect(library.profile.networkRules['api.ffzyapi.com'], 1);
    await library.setCoverRoute(2);
    expect(library.net.mode('image.tmdb.org'), 'direct');
    await library.setCoverRoute(0);
    expect(library.net.mode('image.tmdb.org'), 'system');
    await expectLater(library.setCoverRoute(3), throwsRangeError);
    expect(library.coverRoute, 0);
    expect(calls, isEmpty);
  });

  test('海报线路保存失败时还原原分组和单站覆盖，重试后才应用新线路', () async {
    library.profile.networkPolicy = NetworkPolicy.custom;
    const saved = {'group:海报': 1, 'image.tmdb.org': 0, 'group:普通片源': 2};
    library.profile.networkRules.addAll(saved);
    final obstruction = await Directory(library.paths.library).create();

    await expectLater(library.setCoverRoute(2), throwsA(isA<FileSystemException>()));
    expect(library.profile.networkRules, saved);
    expect(library.coverRoute, 1);
    expect(library.net.mode('image.tmdb.org'), 'system');

    await obstruction.delete();
    await library.setCoverRoute(2);
    expect(library.net.mode('image.tmdb.org'), 'direct');
    expect(library.profile.networkRules, {'group:海报': 2, 'group:普通片源': 2});
  });

  testWidgets('首次从首页搜索能等到 BT 目录，无需先打开片库', (tester) async {
    final bt = await tester.runAsync(() async {
      await library.catalog.prepareDirectory(library.enabled);
      return library.catalog.loadBt();
    });
    final title = bt!.titles.first;
    expect(library.bt, isNull);
    expect(library.enabled, isEmpty);
    addTearDown(library.catalog.arrivals.dispose);
    await tester.pumpWidget(MobileApp(library: library));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), title.title);
    await tester.runAsync(() async {
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await library.profile.settle();
    });
    await tester.pumpAndSettle();
    expect(library.bt, same(bt));
    expect(find.byKey(const PageStorageKey('mobile-library')), findsOneWidget);
    expect(tester.widget<MobilePoster>(find.byType(MobilePoster).first).bt, same(title));
  });

  testWidgets('手机页面可进入片库并显示真实目录', (tester) async {
    library.profile.selectedSites = {library.catalog.rules.first.id};
    await tester.runAsync(() async {
      await library.catalog.prepareDirectory(library.enabled);
      await library.torrents();
    });
    addTearDown(library.catalog.arrivals.dispose);
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(MobileApp(library: library));
    await tester.pumpAndSettle();
    expect(tester.widget<MaterialApp>(find.byType(MaterialApp)).title, 'Togata');
    expect(find.byTooltip('搜索片库'), findsOneWidget);
    expect(find.byTooltip('个人设置'), findsOneWidget);
    await tester.tap(find.text('片库').last);
    await tester.pumpAndSettle();
    expect(find.byKey(const PageStorageKey('mobile-library')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('filter-范围')).hitTestable().first);
    await tester.pumpAndSettle();
    expect(find.widgetWithText(ChoiceChip, '全部'), findsOneWidget);
    expect(find.widgetWithText(ChoiceChip, 'BT 目录'), findsOneWidget);
    await tester.tap(find.widgetWithText(ChoiceChip, '全部'));
    await tester.pumpAndSettle();
    expect(find.byType(TextField), findsOneWidget);
    final topPage = find.textContaining(' / ').first;
    await tester.tap(topPage);
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('page-input')), '2');
    await tester.tap(find.text('跳转').last);
    await tester.pumpAndSettle();
    expect(find.textContaining('2 / '), findsWidgets);
    expect(tester.takeException(), isNull);
  });
}
