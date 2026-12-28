import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:togata/catalog/catalog.dart';
import 'package:togata/environment.dart';
import 'package:togata/mobile/library.dart';
import 'package:togata/mobile/player.dart';
import 'package:togata/mobile/sources.dart';
import 'package:togata/mobile/widgets.dart';
import 'package:togata/profile.dart';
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
        if (failure?.call(uri) case final error?) throw error;
        if (uri.host == 'yts.pw') return metadata;
        return Uint8List.fromList(
          utf8.encode(
            jsonEncode({
              'data': {
                'movies': [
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
    const custom = SourceRule(name: '测试站', url: 'https://film.example.org/vod');
    library.profile.custom.add(custom);
    await tester.pumpWidget(
      MaterialApp(
        theme: magazineTheme(false),
        home: Scaffold(
          body: Builder(
            builder: (context) =>
                TextButton(onPressed: () => chooseMobileSources(context, fixture), child: const Text('打开')),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
    expect(fetches, 0);
    expect(find.byType(CheckboxListTile), findsWidgets);
    expect(
      tester.widgetList<CheckboxListTile>(find.byType(CheckboxListTile)).every((item) => item.value == false),
      isTrue,
    );
    await tester.tap(find.text('全选'));
    await tester.pump();
    expect(tester.widget<CheckboxListTile>(find.widgetWithText(CheckboxListTile, custom.name)).value, isTrue);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(library.profile.selectedSites, isNull);
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('全选'));
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(library.profile.selectedSites, {custom.id, ...fixture.catalog.rules.map((rule) => rule.id)});
    expect(fetches, 0);
    expect(mediaCalls, isEmpty);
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
  });

  testWidgets('无已选片源时查找只提示勾选，不发出请求', (tester) async {
    final film = Film(id: 'fixture', title: '无线路影片', year: 2024, indexed: true);
    await tester.pumpWidget(MaterialApp(theme: magazineTheme(false), home: MobileDetail(fixture, film)));
    await tester.pumpAndSettle();
    await tester.tap(find.text('查找播放线路'));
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
    final film = fixture.catalog.films.firstWhere(
      (film) => film.title == '星际穿越' && film.year == 2014,
    );
    await tester.runAsync(() => fixture.torrents());
    await tester.pumpWidget(MaterialApp(theme: magazineTheme(false), home: MobileDetail(fixture, film)));
    await tester.pumpAndSettle();
    await tester.tap(find.text('查找播放线路'));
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
    await tester.tap(find.text('查找播放线路'));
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

    await switchTo('版本二');
    expect(transfers.first.closed, isTrue);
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

  testWidgets('BT 版本仅主动查找，确认前取消不启动播放器', (tester) async {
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
    await tester.tap(find.text('俄站'));
    await tester.pumpAndSettle();
    expect(find.text('该来源没有可用版本。'), findsOneWidget);
    await tester.tap(find.text('YTS'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.textContaining('Fixture Film (2024)'));
    await tester.tap(find.textContaining('Fixture Film (2024)'));
    await tester.pumpAndSettle();
    expect(find.text('确认 BT 播放'), findsOneWidget);
    expect(find.textContaining('其他节点可看到你的 IP'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(mediaCalls, isEmpty);
  });
}
