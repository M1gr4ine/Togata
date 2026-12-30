import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:togata/catalog/catalog.dart';
import 'package:togata/download_hls.dart';
import 'package:togata/downloads.dart';
import 'package:togata/environment.dart';
import 'package:togata/mobile/browser.dart';
import 'package:togata/mobile/library.dart';
import 'package:togata/mobile/player.dart';
import 'package:togata/mobile/quality.dart';
import 'package:togata/mobile/widgets.dart';
import 'package:togata/profile.dart';
import 'package:togata/ui/theme.dart';
import 'package:togata/worker.dart';

import 'support/mobile_bt.dart';

class _DownloadProbe extends MovieDownloads {
  _DownloadProbe(String profile)
    : super(profile, mobile: true, add: (_) async => throw StateError('本测试不应写入影片'));

  final requests = <MovieSource>[];
  int? selected;

  @override
  Future<String> start(
    Film film,
    MovieSource source, {
    required String mode,
    Future<Message> Function()? torrentRequest,
    MediaTransport? streams,
    Future<int?> Function(List<HlsDownloadVariant>)? chooseHls,
  }) async {
    requests.add(source);
    if (source.hls) {
      selected = await chooseHls!([
        (width: 1920, height: 1080, bandwidth: 4000000),
        (width: 1280, height: 720, bandwidth: 1500000),
      ]);
    }
    return '已收到下载请求。';
  }
}

class _Library extends ChangeNotifier implements MobileLibrary {
  _Library(this.profile, this.bt);
  @override
  final channel = const MethodChannel('app.togata/mobile');
  final requests = <Message>[];
  late final playback = MockMobileBt((name, body) {
    expect(name, 'btOpen');
    requests.add(body);
    return Completer<Message>().future;
  });
  @override
  late final _DownloadProbe downloads = _DownloadProbe(paths.profile);
  @override
  late final net = CatalogWeb(profile.networkRules, paths.cache);
  @override
  MediaTransport createBtTransfer() => playback;
  @override
  Paths get paths => profile.paths;
  @override
  String get btCache => paths.profile;
  @override
  int get importRevision => 0;
  @override
  final Profile profile;
  @override
  late final Catalog catalog;
  final BtCatalog bt;
  @override
  Set<String> get enabled => profile.enabled;
  @override
  Future<BtCatalog> torrents() async => bt;
  @override
  String? internalUrl(Film film, MovieSource source) => source.url;
  @override
  String? playableUrl(Film film, MovieSource source) => null;
  @override
  bool get coversEnabled => false;
  @override
  int get coverRouteRevision => 0;
  @override
  List<String> coverCandidates(Film film) => const [];
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temp;
  late _Library library;
  late BtCatalog catalog;
  late Profile profile;
  late MobileQuality quality;
  final hash = 'A' * 40;
  late int fetches;
  late Catalog ordinary;

  setUpAll(() async {
    final root = await Directory(p.absolute('_work/ultra-mobquality')).create(recursive: true);
    final folder = await root.createTemp('ordinary-');
    addTearDown(() => folder.delete(recursive: true));
    await Directory(p.join(folder.path, 'stations')).create();
    for (final name in ['series', 'discover', 'sources', 'site-index', 'stations/quality']) {
      await File(p.join(folder.path, '$name.json')).writeAsString('[]');
    }
    ordinary = await Catalog.open(folder.path, rememberOnline: false);
  });

  setUp(() async {
    final root = await Directory(p.absolute('_work/ultra-mobquality')).create(recursive: true);
    temp = await root.createTemp('checks-');
    profile = Profile(Paths(temp.path, temp.path));
    final stations = await Directory(p.join(temp.path, 'content', 'stations')).create(recursive: true);
    for (final name in [
      'bt-russia',
      'bt-series',
      'bt-international',
      'bt-qhd',
      'bt-upgrades',
      'bt-tags',
      'bt-verified',
    ]) {
      await File(p.join(stations.path, '$name.json')).writeAsString('[]');
    }
    await File(p.join(stations.path, 'bt-features.json')).writeAsString(
      jsonEncode([
        for (var i = 0; i < 9; i++) ['tt123456$i', 'Fixture $i', '', 2025, 100, i == 8 ? 14 : 10, 0],
      ]),
    );
    fetches = 0;
    catalog = await BtCatalog.load(
      p.join(temp.path, 'content'),
      fetch: (uri, limit) async {
        fetches++;
        final id = uri.queryParameters['query_term']!;
        return Uint8List.fromList(
          utf8.encode(
            jsonEncode({
              'data': {
                'movies': [
                  {
                    'title': 'Fixture ${id.substring(8)}',
                    'imdb_code': id,
                    'year': 2025,
                    'runtime': 100,
                    'torrents': [
                      {'hash': 'C' * 40, 'quality': '1080p', 'seeds': 2},
                      {'hash': hash, 'quality': '1080p', 'seeds': 9},
                    ],
                  },
                ],
              },
            }),
          ),
        );
      },
    );
    library = _Library(profile, catalog)..catalog = ordinary;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      library.channel,
      (_) async => null,
    );
    quality = mobileQuality(library);
  });
  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      library.channel,
      null,
    );
    library.dispose();
    await profile.close();
    await temp.delete(recursive: true);
  });

  test('默认 1080p、固定、自动和恢复默认均按实测选择，预读需明确同意', () async {
    final film = Film(id: 'demo', title: 'Fixture', durationSeconds: 6000);
    MovieSource route(String id, int width, int height, {bool measured = true}) => MovieSource(
      url: 'https://example.org/$id.mp4',
      provider: 'studio-test',
      width: width,
      height: height,
      measured: measured,
      durationSeconds: 6000,
    );
    final hd = route('hd', 1920, 1080);
    final ultra = route('uhd', 3840, 2160);
    final declared = route('label', 3840, 2160, measured: false);
    final bt = ultra.copyWith(provider: 'BT');
    final rows = [ultra, hd, declared, bt];
    expect(mobileRoutes(library, film, rows).first, hd);
    expect(quality.warmup, isFalse);
    await quality.choose(2160);
    expect(Profile.read(profile.paths).filterTier, 2160);
    expect(mobileRoutes(library, film, rows), [ultra]);
    await quality.setWarmup(true);
    expect(quality.warmup, isTrue);
    expect(allowsWarmup(library, film, ultra), isFalse);
    profile.selectedSites = {'studio-test'};
    expect(allowsWarmup(library, film, ultra), isTrue);
    expect(allowsWarmup(library, film, hd), isFalse);
    expect(allowsWarmup(library, film, declared), isFalse);
    expect(allowsWarmup(library, film, bt), isFalse);
    expect(allowsWarmup(library, film.copyWith(personal: true), ultra), isFalse);
    await quality.setWarmup(false);
    expect(allowsWarmup(library, film, ultra), isFalse);
    expect(MobileQuality(library).warmup, isFalse);
    await quality.choose(0);
    expect(mobileRoutes(library, film, rows).first, ultra);
    await quality.choose(null);
    expect(profile.locked, isFalse);
    expect(profile.qualityPicked, isFalse);
    expect(profile.tier, 1080);
    expect(fetches, 0);
  });

  testWidgets('大字窄屏可即时选画质并恢复默认', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 640);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: magazineTheme(false),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(textScaler: const TextScaler.linear(1.5)),
          child: child!,
        ),
        home: Scaffold(
          body: Builder(
            builder: (context) =>
                TextButton(onPressed: () => showMobileQuality(context, library), child: const Text('设置')),
          ),
        ),
      ),
    );
    await tester.tap(find.text('设置'));
    await tester.pumpAndSettle();
    expect(find.text('首选画质'), findsOneWidget);
    expect(find.textContaining('核验'), findsNothing);
    expect(find.byIcon(Icons.check_rounded), findsNothing);
    Future<void> select(String label) async {
      await tester.ensureVisible(find.text(label));
      await tester.runAsync(() async {
        await tester.tap(find.text(label));
        await profile.settle();
      });
      await tester.pumpAndSettle();
    }

    await select('4K');
    expect(profile.filterTier, 2160);
    expect(
      find.descendant(of: find.widgetWithText(ListTile, '4K'), matching: find.byIcon(Icons.check_rounded)),
      findsOneWidget,
    );
    await select('恢复默认匹配');
    expect(profile.filterTier, 0);
    expect(find.byIcon(Icons.check_rounded), findsNothing);
    expect(fetches, 0);
    expect(library.requests, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('已固定画质的普通片库会显示刚实测的同剪辑线路，未核实的标称不能加入', (tester) async {
    profile.qualityPicked = true;
    profile.selectedSites = {'fixture-site'};
    await tester.pumpWidget(
      MaterialApp(
        theme: magazineTheme(false),
        home: Scaffold(
          body: MobileBrowser(library: library, onFilm: (film, {torrent}) {}),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('filter-范围')).hitTestable().first);
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ChoiceChip, '普通目录'));
    await tester.pumpAndSettle();
    final route = MovieSource(
      url: 'https://example.org/fixture.mp4',
      provider: 'fixture-site',
      width: 1920,
      height: 1080,
      durationSeconds: 6100,
      verified: true,
    );
    final film = Film(
      id: 'check',
      year: 2025,
      origin: 'Community',
      title: 'Fixture',
      durationSeconds: 6100,
      sources: [route],
    );
    quality.observe(film);
    await tester.pumpAndSettle();
    expect(find.text('Fixture'), findsNothing);
    quality.observe(film.copyWith(sources: [route.copyWith(measured: true)]));
    await tester.pumpAndSettle();
    expect(find.byType(MobilePoster), findsOneWidget);
    expect(tester.widget<MobilePoster>(find.byType(MobilePoster)).film.title, 'Fixture');
    expect(find.text('实测 1080p'), findsOneWidget);
    expect(fetches, 0);
  });

  for (final previous in [false, true]) {
    testWidgets('目录版本一次点播，无二次请求和核验提示，旧实测记录 $previous', (tester) async {
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      final title = catalog.titles.first;
      final magnet = 'magnet:?xt=urn:btih:$hash';
      if (previous) {
        final listing = title.listings.firstWhere((row) => row.has(1080));
        final version = BtOption(
          name: title.title,
          provider: listing.provider,
          quality: '1080p',
          magnet: magnet,
        );
        profile.measure(BtMeasurement.observe(listing, version, width: 1920, height: 1080, seconds: 6000)!);
      }
      await tester.pumpWidget(
        MaterialApp(
          theme: magazineTheme(false),
          home: MobileDetail(library, title.film, torrent: title),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('核验'), findsNothing);
      expect(find.textContaining('实测'), findsNothing);
      expect(fetches, 0);
      await tester.tap(find.text('播放'));
      await tester.pumpAndSettle();
      expect(fetches, 1);
      expect(library.requests, isEmpty);
      expect(find.textContaining('可能公开 IP'), findsOneWidget);
      final choice = find.textContaining('站点报告 9 个做种');
      await tester.ensureVisible(choice);
      await tester.pumpAndSettle();
      await tester.tap(choice);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 450));
      expect(fetches, 1);
      expect(find.text('确认 BT 播放'), findsNothing);
      expect(find.textContaining('已核验'), findsNothing);
      final page = tester.widget<MobilePlayerPage>(find.byType(MobilePlayerPage));
      expect(page.routes[page.index].url, magnet);
      expect(page.versions[page.index].magnet, magnet);
      expect(library.requests.single['input'], magnet);
      expect(library.requests.single['probe'], isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      expect(library.playback.active, isFalse);
    });
  }

  testWidgets('详情页单条线路也等用户选择，固定播放画质不限制下载，可改选 HLS 档位', (tester) async {
    tester.view.physicalSize = const Size(375, 760);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    profile
      ..qualityPicked = true
      ..tier = 2160;
    final source = MovieSource(
      url: 'https://media.example.org/film.m3u8',
      label: '测试线路',
      width: 1920,
      height: 1080,
      measured: true,
      verified: true,
    );
    final film = Film(id: 'movie', title: 'Fixture', sources: [source]);
    await tester.pumpWidget(MaterialApp(theme: magazineTheme(false), home: MobileDetail(library, film)));
    await tester.pumpAndSettle();
    await tester.tap(find.text('下载'));
    await tester.pumpAndSettle();
    expect(find.text('选择下载版本'), findsOneWidget);
    expect(find.text('选择 BT 下载版本'), findsOneWidget);
    expect(library.downloads.requests, isEmpty);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(library.downloads.requests, isEmpty);
    await tester.tap(find.text('下载'));
    await tester.pumpAndSettle();
    await tester.tap(find.textContaining('测试线路'));
    await tester.pumpAndSettle();
    expect(find.text('选择下载画质'), findsOneWidget);
    expect(find.textContaining('4.00 Mbps'), findsOneWidget);
    await tester.tap(find.text('标称 720p'));
    await tester.pumpAndSettle();
    expect(library.downloads.requests.single.url, source.url);
    expect(library.downloads.selected, 1);
    expect(profile.filterTier, 2160);
    expect(fetches, 0);
  }, variant: TargetPlatformVariant(<TargetPlatform>{TargetPlatform.android, TargetPlatform.iOS}));

  testWidgets('下载弹框自动查找未锁定的线路，查找更多失败后保留已有版本', (tester) async {
    const site = SourceRule(name: '样片站', url: 'https://vod.example.org/api');
    const url = 'https://media.example.org/movie.m3u8';
    profile
      ..online = true
      ..custom.add(site)
      ..selectedSites = {site.id}
      ..qualityPicked = true
      ..tier = 2160;
    var offline = false;
    var offlineRequests = 0;
    final targets = <int>[];
    final online = await tester.runAsync(
      () => Catalog.open(
        ordinary.contentRoot,
        rememberOnline: false,
        fetch: (_, _) async {
          if (offline) {
            offlineRequests++;
            throw const SocketException('offline');
          }
          final response = jsonEncode({
            'list': [
              {
                'vod_id': 1,
                'vod_name': '小城之春',
                'vod_year': 1948,
                'vod_duration': '93分钟',
                'vod_play_url': url,
              },
            ],
          });
          return Uint8List.fromList(utf8.encode(response));
        },
        probe: (source, target) async {
          targets.add(target);
          return source.copyWith(width: 1920, height: 1080, measured: true, durationSeconds: 5580);
        },
      ),
    );
    final detail = _Library(profile, catalog)..catalog = online!;
    addTearDown(detail.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: magazineTheme(false),
        home: MobileDetail(detail, Film(id: 'movie', title: '小城之春', year: 1948)),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('下载'));
    await tester.pumpAndSettle();
    expect(targets, [0]);
    expect(find.textContaining('样片站'), findsOneWidget);
    offline = true;
    online.forget(url);
    await tester.ensureVisible(find.text('查找更多线路'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('查找更多线路'));
    await tester.pumpAndSettle();
    expect(offlineRequests, greaterThan(0));
    expect(
      find.descendant(of: find.byType(BottomSheet), matching: find.textContaining('网络连接失败')),
      findsOneWidget,
    );
    expect(find.textContaining('实测 1080p'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(detail.downloads.requests, isEmpty);
    expect(profile.filterTier, 2160);
  });

  testWidgets('详情页点击第二条直链仅下载选中版本', (tester) async {
    final routes = [
      for (final id in ['甲', '乙'])
        MovieSource(url: 'https://media.example.org/$id.mp4', label: '线路$id', verified: true),
    ];
    await tester.pumpWidget(
      MaterialApp(
        theme: magazineTheme(false),
        home: MobileDetail(library, Film(id: 'direct', title: 'Fixture', sources: routes)),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('下载'));
    await tester.pumpAndSettle();
    expect(library.downloads.requests, isEmpty);
    await tester.tap(find.descendant(of: find.byType(BottomSheet), matching: find.textContaining('线路乙')));
    await tester.pumpAndSettle();
    expect(library.downloads.requests.single.url, routes.last.url);
    expect(fetches, 0);
  });

  testWidgets('详情页选定 BT 版下载仍需单独确认', (tester) async {
    final title = catalog.titles.first;
    await tester.pumpWidget(
      MaterialApp(
        theme: magazineTheme(false),
        home: MobileDetail(library, title.film, torrent: title),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('下载'));
    await tester.pumpAndSettle();
    expect(find.text('选择下载版本'), findsOneWidget);
    final version = find.textContaining('站点报告 9 个做种').last;
    await tester.ensureVisible(version);
    await tester.tap(version);
    await tester.pumpAndSettle();
    expect(find.text('确认 BT 下载'), findsOneWidget);
    expect(find.text('开始下载'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(library.downloads.active, isFalse);
    expect(library.downloads.requests, isEmpty);
    expect(library.requests, isEmpty);
  });

  testWidgets('BT 片库统一按标称画质筛选，不显示核验入口', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: magazineTheme(false),
        home: Scaffold(
          body: MobileBrowser(library: library, onFilm: (film, {torrent}) {}),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('filter-范围')).hitTestable().first);
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ChoiceChip, 'BT 目录'));
    await tester.pumpAndSettle();
    await tester.pumpAndSettle();
    expect(find.text('9 部影片'), findsOneWidget);
    expect(find.byTooltip('核验 BT 片源'), findsNothing);
    Future<void> select(List<String> grades) async {
      await tester.tap(find.byKey(const ValueKey('filter-画质')).hitTestable().first);
      await tester.pumpAndSettle();
      expect(find.textContaining('实测'), findsNothing);
      for (final value in ['不限画质', ...grades]) {
        await tester.tap(find.widgetWithText(FilterChip, value));
        await tester.pumpAndSettle();
      }
      await tester.tap(find.text('完成'));
      await tester.pumpAndSettle();
    }

    await select(['标称 4K']);
    expect(find.text('9 部影片'), findsOneWidget);
    await select(['标称 2K']);
    expect(find.text('1 部影片'), findsOneWidget);
    await select(['标称 2K', '标称 1080p']);
    expect(find.text('9 部影片'), findsOneWidget);
    await select(['标称 720p']);
    expect(find.text('没有找到符合条件的电影'), findsOneWidget);
    expect(fetches, 0);
    expect(library.requests, isEmpty);
  });
}
