import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:togata/catalog/catalog.dart';
import 'package:togata/catalog/protection.dart';
import 'package:togata/environment.dart';
import 'package:togata/mobile/library.dart';
import 'package:togata/mobile/player.dart';
import 'package:togata/mobile/sources.dart';
import 'package:togata/mobile/widgets.dart';
import 'package:togata/profile.dart';
import 'package:togata/transport.dart';
import 'package:togata/ui/theme.dart';
import 'package:togata/worker.dart';

import 'support/mobile_bt.dart';

class _FixtureLibrary extends ChangeNotifier implements MobileLibrary {
  _FixtureLibrary(this.real, this.catalog);
  final MobileLibrary real;
  @override
  late final downloads = real.downloads;
  @override
  final Catalog catalog;
  @override
  Profile get profile => real.profile;
  @override
  Paths get paths => real.paths;
  @override
  MethodChannel get channel => real.channel;
  @override
  String get btCache => real.btCache;
  late MediaTransport Function() transfer;
  @override
  MediaTransport createBtTransfer() => transfer();
  @override
  CatalogWeb get net => real.net;
  @override
  Set<String> get enabled => real.enabled;
  @override
  bool get coversEnabled => false;
  @override
  int get coverRouteRevision => 0;
  @override
  List<String> coverCandidates(Film film) => [];
  @override
  String? playableUrl(Film film, MovieSource source) => real.playableUrl(film, source);
  @override
  String? internalUrl(Film film, MovieSource source) => real.internalUrl(film, source);
  @override
  Future<BtCatalog> torrents() => catalog.loadBt();
  @override
  Future<void> remember(
    Film film,
    int positionMs,
    int durationMs, {
    bool finished = false,
    HistorySource? source,
  }) async {
    profile.record(film, positionMs / 1000, durationMs / 1000, finished: finished, source: source);
  }

  @override
  Future<void> setSources(Set<String> values) async {
    profile.selectedSites = values.toSet();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory work;
  late MobileLibrary library;
  late _FixtureLibrary fixture;
  Completer<Uint8List>? directoryReply;
  Completer<void>? directoryGate;
  int fetches = 0;
  final metadata = Uint8List.fromList(utf8.encode('d4:infodee'));
  Exception? Function(Uri)? failure;
  final mediaCalls = <MethodCall>[];
  const media = MethodChannel('app.togata/media');

  setUp(() async {
    work = await Directory.systemTemp.createTemp('togata-mobile-sources-');
    library = await MobileLibrary.open(p.absolute('content'), work.path);
    library.profile.selectedSites = null;
    library.profile.online = true;
    fetches = 0;
    failure = null;
    directoryReply = null;
    directoryGate = null;
    mediaCalls.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(media, (
      call,
    ) async {
      mediaCalls.add(call);
      return null;
    });
    final catalog = await Catalog.open(
      p.absolute('content'),
      fetch: (uri, maxBytes) async {
        fetches++;
        if (directoryGate != null) await directoryGate!.future;
        if (failure?.call(uri) case final error?) throw error;
        if (uri.host == 'yts.pw') return directoryReply == null ? metadata : await directoryReply!.future;
        if (uri.host == 'rutor.info') {
          return Uint8List.fromList(
            utf8.encode(
              '<title>Dune (2021) 2160p</title>'
              '<div id="download"><a href="magnet:?xt=urn:btih:${'E' * 40}">Dune</a></div>',
            ),
          );
        }
        return Uint8List.fromList(
          utf8.encode(
            jsonEncode({
              'data': {
                'movies': [
                  {
                    'title': 'Dune: Part One',
                    'year': 2021,
                    'imdb_code': 'tt1160419',
                    'runtime': 155,
                    'torrents': [
                      {'quality': '2160p', 'hash': 'C' * 40, 'seeds': 100},
                      {'quality': '1080p', 'hash': 'D' * 40, 'seeds': 7},
                    ],
                  },
                  {
                    'title': 'Fixture Film',
                    'year': 2024,
                    'imdb_code': 'tt1234567',
                    'runtime': 100,
                    'torrents': [
                      {'quality': '1080p', 'hash': 'A' * 40, 'seeds': 7, 'size': '1 GB'},
                    ],
                  },
                ],
              },
            }),
          ),
        );
      },
      probe: (source, _) async => source.copyWith(width: 1920, height: 1080, measured: true),
      rememberOnline: false,
    );
    fixture = _FixtureLibrary(library, catalog);
  });

  tearDown(() async {
    fixture.dispose();
    await library.shutdown();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(media, null);
    await work.delete(recursive: true);
  });

  testWidgets('全选内置和自定义片源，取消不保存，确认前不联网', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 640);
    addTearDown(tester.view.reset);
    const custom = SourceRule(name: '测试站', url: 'https://film.example.org/vod');
    library.profile.custom.add(custom);
    await tester.pumpWidget(
      MaterialApp(
        theme: magazineTheme(false),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: const TextScaler.linear(1.5)),
          child: child!,
        ),
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => chooseMobileSources(context, fixture),
              child: const Text('打开'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
    expect(fetches, 0);
    final total = fixture.catalog.rules.length + 1;
    expect(find.text('已选 0 / $total'), findsOneWidget);
    expect(find.byType(CheckboxListTile), findsWidgets);
    expect(
      tester
          .widgetList<CheckboxListTile>(find.byType(CheckboxListTile))
          .every((item) => item.value == false),
      isTrue,
    );
    await tester.tap(find.text('全选'));
    await tester.pump();
    expect(find.text('已选 $total / $total'), findsOneWidget);
    expect(
      tester
          .widget<CheckboxListTile>(
            find.widgetWithText(CheckboxListTile, custom.name),
          )
          .value,
      isTrue,
    );
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(library.profile.selectedSites, isNull);
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('全选'));
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(library.profile.selectedSites, {
      custom.id,
      ...fixture.catalog.rules.map((rule) => rule.id),
    });
    expect(fetches, 0);
    expect(mediaCalls, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('全选超过启用上限时不保存，清空后可重新选择', (tester) async {
    library.profile.custom.addAll([
      for (var i = 0; i < siteLimit; i++) SourceRule(name: '站点$i', url: 'https://site$i.example.org/vod'),
    ]);
    await tester.pumpWidget(const MaterialApp(home: Scaffold()));
    chooseMobileSources(tester.element(find.byType(Scaffold)), library);
    await tester.pumpAndSettle();
    await tester.tap(find.text('全选'));
    await tester.pump();
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.textContaining('最多启用'), findsOneWidget);
    expect(library.profile.selectedSites, isNull);
    await tester.tap(find.text('清空'));
    await tester.pumpAndSettle();
    expect(find.textContaining('最多启用'), findsNothing);
    expect(tester.widget<CheckboxListTile>(find.byType(CheckboxListTile).first).value, isFalse);
    await tester.tap(find.text('站点0'));
    await tester.pump();
    expect(tester.widget<CheckboxListTile>(find.byType(CheckboxListTile).first).value, isTrue);
    final position = tester.getCenter(find.text('保存'));
    await tester.drag(find.byType(ListView), const Offset(0, -260));
    await tester.pumpAndSettle();
    expect(tester.getCenter(find.text('保存')), position);
  });

  testWidgets('详情保存已勾选片源后直接查询，取消不请求', (tester) async {
    const rule = SourceRule(name: '示例站', url: 'https://fixture.example.org/vod');
    library.profile.custom.add(rule);
    await fixture.setSources({rule.id});
    failure = (_) => const HttpException('测试片源未连接。');
    final film = Film(id: 'fixture:choice', title: '选源影片', year: 2024, indexed: true);
    await tester.pumpWidget(MaterialApp(theme: magazineTheme(false), home: MobileDetail(fixture, film)));
    await tester.pumpAndSettle();
    await tester.tap(find.text('选择片源'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(fetches, 0);
    await tester.tap(find.text('选择片源'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(fetches, 1);
    expect(find.text('示例站：测试片源未连接。'), findsOneWidget);
    expect(mediaCalls, isEmpty);
  });

  testWidgets('详情查到线路后清空片源，旧结果不能再播放、续播或下载', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(420, 1050);
    addTearDown(tester.view.reset);
    const rule = SourceRule(name: '测试站', url: 'https://fixture.example.org/vod');
    library.profile.custom.add(rule);
    await fixture.setSources({rule.id});
    final source = MovieSource(
      provider: rule.id,
      url: 'https://media.example.org/movie.mp4',
      label: '旧站线路',
      verified: true,
      durationSeconds: 5400,
    );
    final film = Film(
      id: 'fixture:old',
      title: '片源切换',
      origin: 'Community',
      durationSeconds: 5400,
      indexed: true,
      sources: [source],
    );
    library.profile.record(film, 90, 5400, source: HistorySource.capture(source));
    await tester.pumpWidget(MaterialApp(theme: magazineTheme(false), home: MobileDetail(fixture, film)));
    await tester.pumpAndSettle();
    Future<void> tap(String label) async {
      await tester.tap(find.text(label));
      await tester.pumpAndSettle();
    }

    await tap('查找线路');
    expect(find.text('已找到 1 条可播放线路'), findsOneWidget);
    expect(find.text('旧站线路'), findsOneWidget);
    await tap('选择片源');
    await tap('清空');
    await tap('保存');
    expect(library.enabled, isEmpty);
    expect(find.text('旧站线路'), findsNothing);
    expect(find.text('请先勾选片源，再查找线路。'), findsOneWidget);
    await tap('继续播放');
    expect(find.byType(MobilePlayerPage), findsNothing);
    expect(find.text('上次的线路不可用，请重新选择播放线路。'), findsOneWidget);
    await tap('下载');
    expect(find.text('选择在线片源'), findsOneWidget);
    expect(find.textContaining('旧站线路'), findsNothing);
    expect(fetches, 0);
    expect(mediaCalls, isEmpty);
  });

  test('删除自定义站后撤销其核验线路，保留已选内置站和无来源直链', () async {
    const custom = SourceRule(name: '自定义', url: 'https://custom.example.org/api');
    final bundled = library.catalog.rules.first;
    final film = Film(id: 'fixture', title: '测试影片');
    final source = MovieSource(provider: custom.id, url: 'https://media.example.org/one.mp4', verified: true);
    await library.saveMobileSources({custom.id, bundled.id}, [custom]);
    expect(library.playbackUrl(film, source), source.url);
    expect(library.playableUrl(film, source), source.url);
    await library.saveMobileSources({bundled.id}, []);
    expect(library.playbackUrl(film, source), isNull);
    expect(library.playableUrl(film, source), isNull);
    expect(library.playbackUrl(film, source.copyWith(provider: bundled.id)), source.url);
    expect(library.playbackUrl(film, source.copyWith(provider: '')), source.url);
  });

  testWidgets('无已选片源时查找只提示勾选，不发出请求', (tester) async {
    final film = Film(id: 'fixture', title: '无线路影片', year: 2024, indexed: true);
    await tester.pumpWidget(MaterialApp(theme: magazineTheme(false), home: MobileDetail(fixture, film)));
    await tester.pumpAndSettle();
    await tester.tap(find.text('查找线路'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('请先勾选片源，再查找线路。'));
    expect(find.text('请先勾选片源，再查找线路。'), findsOneWidget);
    expect(fetches, 0);
    expect(mediaCalls, isEmpty);
  });

  testWidgets('个人直链保留内置播放和系统播放器入口', (tester) async {
    final film = Film(
      id: 'test-direct',
      title: '直链测试',
      personal: true,
      sources: [MovieSource(url: 'https://example.org/fixture.mp4')],
    );
    expect(
      film.sources.any((source) => !source.verified && fixture.internalUrl(film, source) != null),
      isTrue,
    );
    await tester.pumpWidget(MaterialApp(theme: magazineTheme(false), home: MobileDetail(fixture, film)));
    await tester.pumpAndSettle();
    expect(find.text('播放'), findsOneWidget);
    expect(find.text('系统播放器'), findsOneWidget);
    expect(fetches, 0);
    expect(mediaCalls, isEmpty);
  });

  testWidgets('继续播放优先上次的普通线路，缺失时提示重新选择', (tester) async {
    final first = MovieSource(url: 'https://example.com/first.mp4', label: '第一条');
    final last = MovieSource(url: 'https://example.com/last.mp4', label: '上次线路');
    final film = Film(id: 'history-direct', title: '历史线路', personal: true, sources: [first, last]);
    library.profile.record(film, 32, 600, source: HistorySource.capture(last));
    const player = MethodChannel('app.togata/player');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(player, (call) async => call.method == 'open' ? 12 : null);
    addTearDown(() => messenger.setMockMethodCallHandler(player, null));
    await tester.pumpWidget(MaterialApp(theme: magazineTheme(false), home: MobileDetail(fixture, film)));
    await tester.pumpAndSettle();
    await tester.tap(find.text('继续播放'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    final page = tester.widget<MobilePlayerPage>(find.byType(MobilePlayerPage));
    expect(page.routes.single.url, last.url);
    await tester.pumpWidget(const SizedBox());

    final missing = film.copyWith(sources: [first]);
    await tester.pumpWidget(MaterialApp(theme: magazineTheme(false), home: MobileDetail(fixture, missing)));
    await tester.pumpAndSettle();
    await tester.tap(find.text('继续播放'));
    await tester.pump();
    expect(find.byType(MobilePlayerPage), findsNothing);
    await tester.ensureVisible(find.text('上次的线路不可用，请重新选择播放线路。'));
    expect(find.text('上次的线路不可用，请重新选择播放线路。'), findsOneWidget);
  });

  Future<void> openBtHistory(WidgetTester tester, {String? hash, int tier = 1080}) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    final catalog = await tester.runAsync(() => fixture.torrents());
    final film = catalog!.titles.firstWhere((title) => title.imdb == 'tt1160419').film;
    final source = hash == null
        ? null
        : HistorySource.capture(MovieSource(provider: 'BT', url: 'magnet:?xt=urn:btih:$hash', tier: tier));
    library.profile.record(film, 32, 9325, source: source);
    await tester.pumpWidget(
      MaterialApp(
        theme: magazineTheme(false),
        home: MobileDetail(fixture, library.profile.history.first.film),
      ),
    );
    await tester.pumpAndSettle();
    expect(fetches, 0);
  }

  testWidgets('窄屏详情在三项和四项操作时都突出续播，其余操作平分同一行', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 800);
    addTearDown(tester.view.reset);
    void checkActions(List<String> labels) {
      final play = tester.getRect(find.widgetWithText(FilledButton, '继续播放'));
      final tools = [for (final label in labels) tester.getRect(find.widgetWithText(TextButton, label))];
      expect(play.width, 320);
      expect(tools.first.top, greaterThan(play.bottom));
      expect(tools.first.left, closeTo(play.left, 1));
      expect(tools.last.right, closeTo(play.right, 1));
      for (final tool in tools) {
        expect(tool.top, tools.first.top);
        expect(tool.width, closeTo(tools.first.width, 1));
        expect(tool.height, greaterThanOrEqualTo(48));
      }
    }

    await openBtHistory(tester);
    checkActions(['下载', '加入想看']);
    await tester.pumpWidget(const SizedBox.shrink());
    final direct = MovieSource(url: 'https://example.org/last.mp4');
    final film = Film(id: 'fixture:history', title: '有历史的影片', personal: true, sources: [direct]);
    library.profile.record(film, 32, 600, source: HistorySource.capture(direct));
    await tester.pumpWidget(MaterialApp(theme: magazineTheme(false), home: MobileDetail(fixture, film)));
    await tester.pumpAndSettle();
    checkActions(['系统播放器', '下载', '加入想看']);
  });

  List<Message> pendingBtRequests() {
    final requests = <Message>[];
    fixture.transfer = () => MockMobileBt((op, body) {
      expect(op, 'btOpen');
      requests.add(body);
      return Completer<Message>().future;
    });
    return requests;
  }

  testWidgets('续播查询在后台返回时不连接 BT 节点', (tester) async {
    final requests = pendingBtRequests();
    await openBtHistory(tester, hash: 'D' * 40);
    directoryGate = Completer<void>();
    await tester.tap(find.text('继续播放'));
    await tester.pump();
    expect(fetches, greaterThan(0));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    try {
      directoryGate!.complete();
      await tester.idle();
    } finally {
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    }
    await tester.pumpAndSettle();
    expect(requests, isEmpty);
    expect(find.byType(MobilePlayerPage), findsNothing);
  });

  testWidgets('有历史实测记录时按原版本指纹直接续播，无额外确认', (tester) async {
    final requests = pendingBtRequests();
    final catalog = await tester.runAsync(() => fixture.torrents());
    final title = catalog!.titles.firstWhere((title) => title.imdb == 'tt1160419');
    final listing = title.listings.firstWhere((row) => row.provider == 'YTS');
    final hash = 'D' * 40;
    final option = BtOption(
      name: title.title,
      provider: listing.provider,
      quality: '1080p',
      magnet: 'magnet:?xt=urn:btih:$hash',
    );
    library.profile.measure(
      BtMeasurement.observe(listing, option, width: 1920, height: 1080, seconds: 9325)!,
    );
    await openBtHistory(tester, hash: hash);
    await tester.tap(find.text('继续播放'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(MobilePlayerPage), findsOneWidget);
    expect(requests.single['input'], option.magnet);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('从看过按原版本指纹续播，忽略列表筛选，回退五秒', (tester) async {
    final requests = <Message>[];
    fixture.transfer = () => MockMobileBt((op, body) {
      if (op == 'btOpen') {
        requests.add(body);
        return {'stream': 'media', 'url': 'http://127.0.0.1:40123/${'a' * 48}/video.mp4'};
      }
      return {};
    });
    const player = MethodChannel('app.togata/player');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final seeks = <int>[];
    messenger.setMockMethodCallHandler(player, (call) async {
      if (call.method == 'open') return 12;
      if (call.method == 'state') return {'durationMs': 9325000, 'buffering': false};
      if (call.method == 'seek') seeks.add(call.arguments['positionMs'] as int);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(player, null));
    final hash = 'D' * 40;
    await openBtHistory(tester, hash: hash);
    await tester.ensureVisible(find.text('查看 BT 版本'));
    await tester.tap(find.text('查看 BT 版本'));
    await tester.pumpAndSettle();
    expect(requests, isEmpty);
    final lookups = fetches;
    await tester.ensureVisible(find.text('俄站'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('俄站'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('继续播放'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('继续播放'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(fetches, lookups);
    expect(requests.single['input'], 'magnet:?xt=urn:btih:$hash');
    expect(requests.single['directory'], isTrue);
    expect(seeks, [27000]);
    await tester.pumpWidget(const SizedBox());
    expect(library.profile.history.single.source?.fingerprint, btFingerprint(requests.single['input']));
  });

  testWidgets('BT 续播显示查找失败原因，只有其他版本时不串版，原站恢复后可重试', (tester) async {
    await openBtHistory(tester, hash: 'E' * 40, tier: 2160);
    failure = (_) => const HttpException('目录连接失败。');
    await tester.tap(find.text('继续播放'));
    await tester.pumpAndSettle();
    expect(find.text('BT 版本查找失败：目录连接失败。'), findsOneWidget);
    failure = (uri) => uri.host == 'rutor.info' ? const SocketException('offline') : null;
    await tester.tap(find.text('继续播放'));
    await tester.pumpAndSettle();
    expect(find.text('上次的 BT 版本不可用，请重新选择版本。'), findsOneWidget);
    expect(find.textContaining('Dune: Part One (2021)'), findsNWidgets(2));
    expect(find.byType(MobilePlayerPage), findsNothing);
    expect(library.profile.history.single.resume, 32);
    failure = null;
    final requests = pendingBtRequests();
    await tester.tap(find.text('继续播放'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(MobilePlayerPage), findsOneWidget);
    expect(requests.single['input'], 'magnet:?xt=urn:btih:${'E' * 40}');
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('BT 电影只有进度没有版本指纹时，继续播放直接展开版本供选择', (tester) async {
    await openBtHistory(tester);
    await tester.tap(find.text('继续播放'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Dune: Part One (2021)'), findsNWidgets(2));
    expect(find.byType(MobilePlayerPage), findsNothing);
  });

  testWidgets('上次 BT 版本缺失时不自动打开普通线路', (tester) async {
    final direct = MovieSource(url: 'https://example.com/first.mp4', label: '普通线路');
    final bt = MovieSource(provider: 'BT', url: 'magnet:?xt=urn:btih:${'B' * 40}');
    final film = Film(id: 'history-bt', title: '历史 BT', personal: true, sources: [direct]);
    library.profile.record(film, 32, 600, source: HistorySource.capture(bt));
    await tester.runAsync(() => fixture.torrents());
    await tester.pumpWidget(MaterialApp(theme: magazineTheme(false), home: MobileDetail(fixture, film)));
    await tester.pumpAndSettle();
    await tester.tap(find.text('继续播放'));
    await tester.pumpAndSettle();
    expect(find.byType(MobilePlayerPage), findsNothing);
    await tester.ensureVisible(find.text('上次的 BT 版本不可用，请重新选择版本。'));
    expect(find.text('上次的 BT 版本不可用，请重新选择版本。'), findsOneWidget);
    expect(fetches, 0);
  });

  testWidgets('本次仍可用的上次 BT 磁力必须确认后按原版本播放', (tester) async {
    final direct = MovieSource(url: 'https://example.com/first.mp4', label: '普通线路');
    final bt = MovieSource(provider: 'BT', url: 'magnet:?xt=urn:btih:${'B' * 40}', label: '上次 BT');
    final film = Film(id: 'history-bt-available', title: '历史 BT', personal: true, sources: [direct, bt]);
    library.profile.record(film, 32, 600, source: HistorySource.capture(bt));
    var calls = 0;
    fixture.transfer = () => MockMobileBt((op, body) {
      if (op == 'btOpen') {
        calls++;
        return {'stream': 'media', 'url': 'http://127.0.0.1:40123/${'a' * 48}/video.mp4'};
      }
      if (op == 'btStats') return {'peers': 0, 'rate': 0};
      return {};
    });
    const player = MethodChannel('app.togata/player');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(player, (call) async {
      if (call.method == 'open') return 12;
      if (call.method == 'state') return {'buffering': true};
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(player, null));
    await tester.pumpWidget(MaterialApp(theme: magazineTheme(false), home: MobileDetail(fixture, film)));
    await tester.pumpAndSettle();
    await tester.tap(find.text('继续播放'));
    await tester.pumpAndSettle();
    expect(find.text('确认 BT 播放'), findsOneWidget);
    expect(calls, 0);
    await tester.tap(find.text('开始播放'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(tester.widget<MobilePlayerPage>(find.byType(MobilePlayerPage)).routes.single.url, bt.url);
    expect(calls, 1);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('旧 BT 历史合并到普通卡片后仍要求选择版本', (tester) async {
    final direct = MovieSource(url: 'https://example.com/first.mp4', label: '普通线路');
    final old = Film(id: 'bt-film:legacy', identity: 'merged-history', title: '旧 BT');
    final merged = Film(
      id: 'ordinary',
      identity: 'merged-history',
      title: '普通卡片',
      personal: true,
      sources: [direct],
    );
    library.profile.record(old, 32, 600);
    await tester.runAsync(() => fixture.torrents());
    await tester.pumpWidget(MaterialApp(theme: magazineTheme(false), home: MobileDetail(fixture, merged)));
    await tester.pumpAndSettle();
    await tester.tap(find.text('继续播放'));
    await tester.pumpAndSettle();
    expect(find.byType(MobilePlayerPage), findsNothing);
    await tester.ensureVisible(find.text('上次的 BT 版本不可用，请重新选择版本。'));
    expect(find.text('上次的 BT 版本不可用，请重新选择版本。'), findsOneWidget);
    expect(fetches, 0);
  });

  testWidgets('普通片源和 BT 目录都连接失败时保留原因，不提示换片源', (tester) async {
    failure = (_) => const HttpException('请检查代理的 Fake-IP 设置。');
    final rule = fixture.catalog.rules.firstWhere((rule) => !rule.directoryOnly);
    await fixture.setSources({rule.id});
    final film = fixture.catalog.films.firstWhere((film) => film.title == '星际穿越' && film.year == 2014);
    await tester.runAsync(() => fixture.torrents());
    await tester.pumpWidget(MaterialApp(theme: magazineTheme(false), home: MobileDetail(fixture, film)));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('查找线路'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('查找线路'));
    await tester.pumpAndSettle();
    expect(find.text('${rule.name}：请检查代理的 Fake-IP 设置。'), findsOneWidget);
    expect(find.textContaining('请更换片源'), findsNothing);
    await tester.ensureVisible(find.text('查看 BT 版本'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('查看 BT 版本'));
    await tester.pumpAndSettle();
    expect(find.text('BT 版本查找失败：请检查代理的 Fake-IP 设置。'), findsOneWidget);
    expect(mediaCalls, isEmpty);
  });

  testWidgets('查找普通线路时合并同类站点错误，分别显示不同原因', (tester) async {
    const rules = [
      SourceRule(name: '甲站', url: 'https://a.example.org/vod'),
      SourceRule(name: '乙站', url: 'https://b.example.org/vod'),
      SourceRule(name: '丙站', url: 'https://c.example.org/vod'),
    ];
    failure = (uri) => switch (uri.host) {
      'a.example.org' || 'b.example.org' => const SocketException('offline'),
      'c.example.org' => const HttpException('请检查代理的 Fake-IP 设置。'),
      _ => null,
    };
    library.profile.custom.addAll(rules);
    await fixture.setSources({for (final rule in rules) rule.id});
    final film = Film(id: 'fixture', title: '无线路影片', year: 2024, indexed: true);
    await tester.pumpWidget(MaterialApp(theme: magazineTheme(false), home: MobileDetail(fixture, film)));
    await tester.pumpAndSettle();
    await tester.tap(find.text('查找线路'));
    await tester.pumpAndSettle();

    final status = find.textContaining('网络连接失败');
    final rows = tester.widget<Text>(status).data!.split('\n');
    expect(rows, hasLength(2));
    expect(rows, contains(anyOf('甲站、乙站：网络连接失败', '乙站、甲站：网络连接失败')));
    expect(rows, contains('丙站：请检查代理的 Fake-IP 设置。'));
    expect(find.textContaining('请更换片源'), findsNothing);
    final retry = find.widgetWithText(TextButton, '查找线路');
    expect(tester.widget<TextButton>(retry).onPressed, isNotNull);
    expect(tester.getBottomLeft(retry).dy, lessThanOrEqualTo(tester.getTopLeft(status).dy));
    expect(fetches, 3);
  });

  testWidgets('YTS 择优并行查找，清单失败时继续用节点，启用镜像时保留外层清单', (tester) async {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(fixture.channel, (call) async => null);
    addTearDown(() => messenger.setMockMethodCallHandler(fixture.channel, null));
    await tester.runAsync(() => fixture.torrents());
    final link = 'magnet:?xt=urn:btih:${'B' * 40}';
    final option = BtOption(name: '测试', provider: 'YTS', quality: '1080p', magnet: link, hasManifest: true);
    final opens = <Message>[], replies = <Message>[];
    fixture.transfer = () => RustBt.forTesting((op, body) {
      if (op == 'btOpen') {
        opens.add(body);
        return {'stream': 'session'};
      }
      if (op == 'btMetadata') replies.add(body);
      return {};
    });
    fixture.profile.networkPolicy = NetworkPolicy.custom;
    for (final mode in ['ok', 'timeout', 'io', 'invalid', 'webSeed', 'cancel']) {
      opens.clear();
      replies.clear();
      final response = Completer<Uint8List>();
      directoryReply = response;
      fixture.profile.btNetwork = BtNetwork(autoPlayback: true, webSeed: mode == 'webSeed');
      await tester.pumpWidget(
        MaterialApp(
          theme: magazineTheme(false),
          home: MobilePlayerPage(
            library: fixture,
            film: Film(id: 'test', title: '测试', year: 2024),
            routes: [MovieSource(provider: 'BT', url: link, label: option.name)],
            versions: [option],
          ),
        ),
      );
      await tester.pump();
      if (mode == 'webSeed') {
        expect(opens, isEmpty);
        response.complete(metadata);
        await tester.pump();
        expect(opens.single['metadata'], base64Encode(metadata));
        expect(opens.single.containsKey('pendingMetadata'), isFalse);
        expect(replies, isEmpty);
      } else {
        expect(opens.single['pendingMetadata'], isTrue);
        expect(replies, isEmpty);
        if (mode == 'io') {
          response.completeError(const HttpException('offline'));
        } else if (mode == 'invalid') {
          response.complete(Uint8List.fromList([0]));
        } else {
          if (mode == 'timeout') {
            await tester.pump(const Duration(milliseconds: 3999));
            expect(replies, isEmpty);
            await tester.pump(const Duration(milliseconds: 1));
          }
          if (mode == 'cancel') await tester.pumpWidget(const SizedBox());
          response.complete(metadata);
        }
        await tester.pump();
        if (mode == 'cancel') {
          expect(replies, isEmpty);
        } else {
          expect(replies.single, {
            'stream': 'session',
            if (mode == 'ok') 'metadata': base64Encode(metadata),
            if (mode == 'invalid') 'invalid': true,
          });
        }
      }
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(milliseconds: 300));
    }
  });

  test('节点先就绪或取消后不再向原会话追加目录清单', () async {
    final token = 'a' * 48;
    for (final cancel in [false, true]) {
      final lateReply = Completer<List<int>?>();
      final calls = <String>[];
      final bt = RustBt.forTesting((op, body) {
        calls.add(op);
        if (op == 'btOpen') return {'stream': token};
        if (op == 'btStats' && !cancel) {
          return {'stream': token, 'headerReady': true, 'url': 'http://127.0.0.1:42619/$token/video.mp4'};
        }
        return {};
      });
      final opening = bt.beginWithMetadata({'autoPlayback': true, 'directory': true}, () => lateReply.future);
      if (cancel) {
        await opening.cancel();
        await expectLater(
          opening.result,
          throwsA(isA<WorkerProblem>().having((error) => error.code, 'code', 'cancelled')),
        );
      } else {
        expect((await opening.result)['stream'], token);
      }
      lateReply.completeError(const FormatException('stale'));
      await Future<void>.delayed(Duration.zero);
      expect(bt.active, !cancel);
      await bt.dispose();
      expect(calls, ['btOpen', 'btStats', 'btClose']);
    }
  });

  testWidgets('同一磁力链接按所选站点传清单，等待节点时可直接切换', (tester) async {
    const player = MethodChannel('app.togata/player');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final opens = <Map>[];
    final requests = <Message>[];
    final transfers = <MockMobileBt>[];
    final waiting = Completer<Message>();
    final loopback = 'http://127.0.0.1:40123/${'a' * 48}/video.mp4';
    fixture.transfer = () {
      final pending = transfers.length == 1;
      final transfer = MockMobileBt(
        (op, body) {
          if (op == 'btOpen') {
            requests.add(body);
            if (pending) return waiting.future;
            return {'stream': 'media', 'url': loopback};
          }
          expect(op, 'btStats');
          return {'peers': 0, 'rate': 0};
        },
        events: pending
            ? Stream.value({'stage': 'metadata', 'peers': 0, 'discovery': 'https'})
            : const Stream.empty(),
        onDispose: pending
            ? () => waiting.completeError(const WorkerProblem('BT 播放已取消。', 'cancelled'))
            : null,
      );
      transfers.add(transfer);
      return transfer;
    };
    messenger.setMockMethodCallHandler(fixture.channel, (call) async => null);
    addTearDown(() => messenger.setMockMethodCallHandler(fixture.channel, null));
    messenger.setMockMethodCallHandler(player, (call) async {
      if (call.method == 'open') {
        opens.add(call.arguments as Map);
        return opens.length;
      }
      if (call.method == 'state') return {'buffering': true};
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(player, null));
    await tester.runAsync(() => fixture.torrents());
    final link = 'magnet:?xt=urn:btih:${'A' * 40}';
    final versions = [
      BtOption(name: '版本一', provider: 'YTS', quality: '1080p', magnet: link, hasManifest: true),
      BtOption(name: '版本二', provider: 'Rutor', quality: '1080p', magnet: link),
    ];
    await tester.pumpWidget(
      MaterialApp(
        theme: magazineTheme(false),
        home: MobilePlayerPage(
          library: fixture,
          film: Film(id: 'test', title: '测试', year: 2024),
          routes: [for (final row in versions) MovieSource(provider: 'BT', url: row.magnet, label: row.name)],
          versions: versions,
        ),
      ),
    );
    await tester.pump();
    expect(requests.single, {
      'listen': false,
      'upnp': false,
      'holepunch': false,
      'webSeed': false,
      'autoPlayback': false,
      'input': link,
      'folder': library.btCache,
      'directory': true,
      'metadata': base64Encode(metadata),
    });
    expect(opens.single['url'], loopback);
    expect(opens.single['bt'], isTrue);
    expect(opens.single.containsKey('metadata'), isFalse);
    Future<void> switchTo(String name) async {
      await tester.tap(find.text('版本'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(find.text(name));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
    }

    fixture.profile.networkPolicy = NetworkPolicy.custom;
    fixture.profile.btNetwork = fixture.profile.btNetwork.copyWith(autoPlayback: true);
    await switchTo('版本二');
    expect(transfers.first.closed, isTrue);
    expect(requests.last['autoPlayback'], isTrue);
    expect(requests.last['input'], link);
    expect(requests.last.containsKey('metadata'), isFalse);
    expect(opens, hasLength(1));
    expect(find.text('正在通过 HTTPS 补充查找节点'), findsOneWidget);
    expect(fetches, 1);
    failure = (_) => const HttpException('offline');
    await switchTo('版本一');
    expect(fetches, 2);
    expect(transfers[1].closed, isTrue);
    expect(opens, hasLength(2));
    expect(requests, hasLength(3));
    expect(requests.last.containsKey('metadata'), isFalse);
    expect(opens.last.containsKey('metadata'), isFalse);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('BT 版本仅主动查找，切换来源不连接节点，点击版本直接播放', (tester) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    final requests = pendingBtRequests();
    final listing = BtListing(
      title: 'Fixture Film',
      originalTitle: 'Fixture Film',
      year: 2024,
      imdb: 'tt1234567',
      url: 'https://movies-api.accel.li/api/v2/list_movies.json?query_term=tt1234567',
      quality: '1080p',
      provider: 'YTS',
      durationSeconds: 6000,
    );
    final title = BtTitle(
      title: 'Fixture Film',
      originalTitle: 'Fixture Film',
      year: 2024,
      listings: [listing],
    );
    await tester.runAsync(() => fixture.torrents());
    await tester.pumpWidget(
      MaterialApp(
        theme: magazineTheme(false),
        home: MobileDetail(fixture, title.film, torrent: title),
      ),
    );
    await tester.pumpAndSettle();
    expect(fetches, 0);
    await tester.ensureVisible(find.text('查看 BT 版本'));
    await tester.tap(find.text('查看 BT 版本'));
    await tester.pumpAndSettle();
    expect(fetches, 1);
    expect(find.text('YTS'), findsOneWidget);
    await tester.ensureVisible(find.text('俄站'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('俄站'));
    await tester.pumpAndSettle();
    expect(find.text('该来源没有可用版本。'), findsOneWidget);
    await tester.tap(find.text('YTS'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.textContaining('Fixture Film (2024)'));
    await tester.pumpAndSettle();
    expect(find.textContaining('可能公开 IP'), findsOneWidget);
    expect(requests, isEmpty);
    await tester.tap(find.textContaining('Fixture Film (2024)'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(MobilePlayerPage), findsOneWidget);
    expect(requests.single['input'], 'magnet:?xt=urn:btih:${'A' * 40}');
    await tester.pumpWidget(const SizedBox());
    expect(mediaCalls, isEmpty);
  });
}
