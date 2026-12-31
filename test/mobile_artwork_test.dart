import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:togata/catalog/catalog.dart';
import 'package:togata/catalog/protection.dart';
import 'package:togata/mobile/library.dart';
import 'package:togata/mobile/widgets.dart';
import 'package:togata/environment.dart';
import 'package:togata/profile.dart';
import 'package:togata/ui/imdb.dart';
import 'package:togata/ui/theme.dart';

class _DetailLibrary extends ChangeNotifier implements MobileLibrary {
  _DetailLibrary(this.real, {CatalogWeb? net}) : net = net ?? real.net {
    real.addListener(notifyListeners);
  }
  final MobileLibrary real;
  String? openedTitle;
  String? openedPlayer;

  @override
  late final downloads = real.downloads;
  @override
  Profile get profile => real.profile;
  @override
  Catalog get catalog => real.catalog;
  @override
  Paths get paths => real.paths;
  @override
  final CatalogWeb net;
  @override
  bool get coversEnabled => real.coversEnabled;
  @override
  int get coverRouteRevision => real.coverRouteRevision;
  @override
  List<String> coverCandidates(Film film) => real.coverCandidates(film);
  @override
  String? playableUrl(Film film, MovieSource source) => real.playableUrl(film, source);
  @override
  String? internalUrl(Film film, MovieSource source) => real.internalUrl(film, source);
  @override
  Future<void> toggle(Film film, {bool btSeries = false}) async {
    profile.toggle(film, btSeries: btSeries);
    notifyListeners();
  }

  @override
  Future<bool> openVideo(Film film, MovieSource source, {String? player}) async {
    openedTitle = film.title;
    openedPlayer = player;
    return true;
  }

  @override
  void dispose() {
    real.removeListener(notifyListeners);
    super.dispose();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('app.togata/mobile-artwork-test');
  late Directory directory;
  late MobileLibrary library;
  final calls = <MethodCall>[];

  Film film(String id, {String poster = 'images/poster.png', String backdrop = 'images/backdrop.png'}) =>
      Film(
        id: id,
        title: '很长的电影名称用于检查手机海报和详情',
        originalTitle: 'A Long Film Title',
        year: 2022,
        durationSeconds: 263,
        genres: const ['科幻'],
        description: '这是影片的简介。' * 20,
        personal: true,
        poster: poster,
        backdrop: backdrop,
        sources: [
          MovieSource(
            url: 'https://example.org/fixture.mp4',
            label: '直接播放',
            width: 1920,
            height: 1080,
            measured: true,
          ),
        ],
      );

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('togata-mobile-art-');
    calls.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      calls.add(call);
      return call.method == 'openVideo';
    });
    final content = p.join(directory.path, 'content');
    for (final path in ['images', 'stations']) {
      await Directory(p.join(content, path)).create(recursive: true);
    }
    for (final name in ['discover', 'sources', 'series', 'stations/quality']) {
      await File(p.join(content, '$name.json')).writeAsString('[]');
    }
    final asset = File(p.absolute('resources', 'Eri.png'));
    await asset.copy(p.join(content, 'images', 'poster.png'));
    await asset.copy(p.join(content, 'images', 'backdrop.png'));
    library = await MobileLibrary.open(content, p.join(directory.path, 'profile'), channel: channel);
  });

  tearDown(() async {
    await library.shutdown();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
    await directory.delete(recursive: true);
  });

  ImageProvider source(WidgetTester tester) => tester.widget<Image>(find.byType(Image).last).image;

  testWidgets('离线本地图按宽度解码，横图优先背景且换片不串图', (tester) async {
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetDevicePixelRatio);
    var current = film('one', poster: 'https://example.org/private.jpg');
    late StateSetter update;
    await tester.pumpWidget(
      MaterialApp(
        theme: magazineTheme(false),
        home: Scaffold(
          body: Center(
            child: StatefulBuilder(
              builder: (context, setState) {
                update = setState;
                return SizedBox(width: 150, height: 95, child: MobileCover(library, current, wide: true));
              },
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(library.coversEnabled, isFalse);
    final first = source(tester) as ResizeImage;
    expect(first.width, 192);
    expect((first.imageProvider as FileImage).file.path, endsWith(p.join('images', 'backdrop.png')));
    update(() => current = film('two', backdrop: ''));
    await tester.pump();
    await tester.pump();
    final second = source(tester) as ResizeImage;
    expect(
      (second.imageProvider as FileImage).file.path,
      endsWith(p.join('images', 'poster.png')),
    );
    expect(tester.takeException(), isNull);
    expect(calls, isEmpty);
  });

  testWidgets('竖幅和横幅海报固定文案区域，显示实测与 BT 标称画质', (tester) async {
    final movie = film('normal');
    library.profile.record(movie, 8, 263);
    final listing = BtListing(
      title: 'BT 测试',
      originalTitle: 'Test',
      year: 2022,
      imdb: 'tt1234567',
      url: 'https://rutor.info/torrent/123/test',
      quality: '2160p',
      provider: 'Rutor',
    );
    final bt = BtTitle(title: 'BT 测试', originalTitle: 'Test', year: 2022, listings: [listing]);
    await tester.pumpWidget(
      MaterialApp(
        theme: magazineTheme(false),
        home: Scaffold(
          body: Center(
            child: MediaQuery(
              data: const MediaQueryData(size: Size(390, 844), textScaler: TextScaler.linear(2)),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  SizedBox(width: 105, height: 210, child: MobilePoster(library, movie, () {})),
                  const SizedBox(width: 10),
                  SizedBox(
                    width: 200,
                    height: 155,
                    child: MobilePoster(library, bt.film, () {}, wide: true, bt: bt),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.text('1080p'), findsOneWidget);
    expect(find.text('标称 4K'), findsOneWidget);
    expect(find.textContaining('4 分钟'), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('内存中的在线海报在首次构建时立即提供图片', (tester) async {
    const url = 'https://images.metahub.space/poster/medium/tt1234567/img';
    var requests = 0;
    final net = (await tester.runAsync(() async {
      final bytes = await File(library.paths.asset('images/poster.png')).readAsBytes();
      final client = CatalogWeb(
        library.profile.networkRules,
        p.join(directory.path, 'artwork-cache'),
        transport: (uri, direct, _) async {
          requests++;
          return (status: 200, headers: {'cache-control': 'max-age=60'}, bytes: bytes);
        },
      );
      await library.setCovers(true);
      await client.cover(url);
      return client;
    }))!;
    addTearDown(net.dispose);
    final artworkLibrary = _DetailLibrary(library, net: net);
    addTearDown(artworkLibrary.dispose);
    final movie = film('cached', poster: url, backdrop: '');

    await tester.pumpWidget(
      MaterialApp(
        theme: magazineTheme(false),
        home: Scaffold(body: SizedBox(width: 150, height: 210, child: MobileCover(artworkLibrary, movie))),
      ),
    );

    expect(find.byType(Image), findsOneWidget);
    expect((source(tester) as ResizeImage).imageProvider, isA<MemoryImage>());
    expect(requests, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('已打开的 BT 海报跟随在线开关和线路，无需重新进入片库', (tester) async {
    final title = BtTitle(
      title: 'BT 海报',
      originalTitle: 'Test',
      year: 2022,
      listings: [
        BtListing(
          title: 'BT 海报',
          originalTitle: 'Test',
          year: 2022,
          imdb: 'tt1234567',
          url: 'https://rutor.info/torrent/123/test',
          quality: '2160p',
          provider: 'Rutor',
        ),
      ],
    );
    final requests = <(Uri, bool)>[];
    late Completer<void> requested;
    final net = (await tester.runAsync(() async {
      final bytes = await File(library.paths.asset('images/poster.png')).readAsBytes();
      return CatalogWeb(
        library.profile.networkRules,
        library.paths.cache,
        transport: (uri, direct, _) async {
          requests.add((uri, direct));
          requested.complete();
          if (requests.length == 1) throw const SocketException('offline');
          return (status: 200, headers: {'cache-control': 'no-store'}, bytes: bytes);
        },
      );
    }))!;
    addTearDown(net.dispose);
    final artworkLibrary = _DetailLibrary(library, net: net);
    addTearDown(artworkLibrary.dispose);

    Future<void> changeAndLoad(Future<void> Function() change) async {
      await tester.runAsync(() async {
        requested = Completer<void>();
        await change();
        await tester.pump();
        await requested.future.timeout(const Duration(seconds: 3));
      });
      await tester.pumpAndSettle();
    }

    Widget cover({required bool visible}) => MaterialApp(
      theme: magazineTheme(false),
      home: Scaffold(
        body: TickerMode(
          enabled: visible,
          child: Center(child: SizedBox(width: 150, height: 210, child: MobileCover(artworkLibrary, title.film))),
        ),
      ),
    );
    await tester.pumpWidget(cover(visible: true));
    expect(find.byType(Image), findsNothing);
    expect(requests, isEmpty);

    final url = Uri.parse('https://images.metahub.space/poster/medium/tt1234567/img');
    await changeAndLoad(() => library.setCovers(true));
    expect(requests, [(url, false)]);
    expect(find.byType(Image), findsNothing);

    await changeAndLoad(() async => library.resetNetwork());
    expect(requests, [(url, false), (url, false)]);
    expect((source(tester) as ResizeImage).imageProvider, isA<MemoryImage>());

    library.profile.networkPolicy = NetworkPolicy.custom;
    await changeAndLoad(() => library.setCoverRoute(2));
    expect(requests, [(url, false), (url, false), (url, true)]);

    await tester.pumpWidget(cover(visible: false));
    await tester.runAsync(library.clearCoverCache);
    await tester.pumpAndSettle();
    expect(requests, hasLength(3));
    await changeAndLoad(() => tester.pumpWidget(cover(visible: true)));
    expect(requests, hasLength(4));

    await tester.runAsync(() => library.setCovers(false));
    await tester.pumpAndSettle();
    expect(find.byType(Image), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('详情长简介默认四行，可展开全文再收起', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.reset);
    final movie = film('synopsis').copyWith(description: '这是影片的简介。' * 120);
    await tester.pumpWidget(MaterialApp(theme: magazineTheme(false), home: MobileDetail(library, movie)));
    await tester.pumpAndSettle();

    final body = find.text(movie.description);
    final expand = find.text('展开全文');
    RenderParagraph paragraph() =>
        tester.renderObject<RenderParagraph>(find.descendant(of: body, matching: find.byType(RichText)));
    expect(paragraph().maxLines, 4);
    expect(paragraph().didExceedMaxLines, isTrue);
    final previewHeight = tester.getSize(body).height;
    expect(tester.getTopLeft(expand).dx, tester.getTopLeft(body).dx);
    expect(tester.getTopLeft(expand).dy, greaterThanOrEqualTo(tester.getBottomLeft(body).dy));
    await Scrollable.ensureVisible(tester.element(expand), alignment: .5);
    await tester.pumpAndSettle();
    final top = tester.getTopLeft(body).dy;
    await tester.tap(expand);
    await tester.pumpAndSettle();
    expect(paragraph().didExceedMaxLines, isFalse);
    expect(tester.getSize(body).height, greaterThan(previewHeight));
    expect(tester.getTopLeft(body).dy, top);

    final collapse = find.text('收起');
    await Scrollable.ensureVisible(tester.element(collapse), alignment: .5);
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(body).dy, lessThan(0));
    await tester.tap(collapse);
    await tester.pumpAndSettle();
    expect(tester.getSize(body).height, previewHeight);
    expect(find.text('简介').hitTestable(), findsOneWidget);
    expect(expand.hitTestable(), findsOneWidget);
  });

  testWidgets('简介五行直接显示，窄屏换到六行后可点正文展开', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(844, 390);
    addTearDown(tester.view.reset);
    final movie = film('short').copyWith(description: '冬日的海边刮起了大风，最后一班渡轮也停航了。\n入夜。\n风停。\n船来。\n天亮了。');
    await tester.pumpWidget(MaterialApp(theme: magazineTheme(false), home: MobileDetail(library, movie)));
    await tester.pumpAndSettle();
    final body = find.text(movie.description);
    expect(tester.renderObject<RenderParagraph>(body).didExceedMaxLines, isFalse);
    expect(find.text('展开全文'), findsNothing);

    tester.view.physicalSize = const Size(320, 640);
    await tester.pumpAndSettle();
    expect(tester.renderObject<RenderParagraph>(body).didExceedMaxLines, isTrue);
    expect(find.text('展开全文'), findsOneWidget);
    await Scrollable.ensureVisible(tester.element(body), alignment: .5);
    await tester.pumpAndSettle();
    await tester.tap(body);
    await tester.pumpAndSettle();
    expect(find.text('收起'), findsOneWidget);
  });

  testWidgets('影片详情按明确编号显示 IMDb，缺少匹配时不显示零分', (tester) async {
    final detail = _DetailLibrary(library);
    addTearDown(detail.dispose);
    await tester.runAsync(() async {
      await File(p.join(library.paths.profile, 'imdb-ratings.json')).writeAsString('{"tt1000001":8.6}');
      await library.catalog.ratings.open(library.paths.content, library.paths.profile);
    });
    for (final (id, label) in [('tt1000001', 'IMDb 8.6 / 10'), ('tt1000002', 'IMDb · 暂无评分')]) {
      final movie = film(id).copyWith(imdb: id, personal: false, doubanId: '1292052', doubanScore: 9.7);
      await tester.pumpWidget(
        MaterialApp(theme: magazineTheme(false), home: MobileDetail(detail, movie, key: ValueKey(id))),
      );
      await tester.pumpAndSettle();
      expect(find.text(label), findsOneWidget);
      expect(find.text('豆瓣 9.7 / 10'), findsOneWidget);
    }
  });

  testWidgets('窄屏评分并列展示，后台刷新与切换资料后各自取值', (tester) async {
    final ratings = library.catalog.ratings;
    final movie = Film(title: '远帆', imdb: 'tt1000001', year: 2020);
    Future<void> show(ImdbRatings source) => tester.pumpWidget(
      MaterialApp(
        theme: magazineTheme(false),
        home: Scaffold(body: SizedBox(width: 150, child: ImdbScore(source, movie, compact: true))),
      ),
    );
    await tester.runAsync(() async {
      await File(p.join(library.paths.content, 'stations', 'movie-ids.json'))
          .writeAsString('[["远帆",2020,"tt1000001"]]');
      await ratings.open(library.paths.content, library.paths.profile);
    });
    await show(ratings);
    expect(find.text('IMDb · 暂无评分'), findsOneWidget);
    expect(find.text('豆瓣 · 暂无评分'), findsOneWidget);
    Future<void> update(String score) async {
      final tsv = 'tconst\taverageRating\tnumVotes\ntt1000001\t$score\t500\n';
      await tester.runAsync(() => ratings.importGzip(Uint8List.fromList(gzip.encode(utf8.encode(tsv)))));
      await tester.pumpAndSettle();
    }

    await update('7.4');
    expect(find.text('IMDb 7.4 / 10'), findsOneWidget);
    await show(ImdbRatings.fromScores({'tt1000001': 8.2}, douban: {'tt1000001': 9.1}));
    expect(find.text('IMDb 8.2 / 10'), findsOneWidget);
    expect(find.text('豆瓣 9.1 / 10'), findsOneWidget);
    await update('7.6');
    expect(find.text('IMDb 8.2 / 10'), findsOneWidget);
    expect(find.text('豆瓣 9.1 / 10'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('iOS 详情提供外部播放器快捷打开和系统分享', (tester) async {
    final movie = film('external').copyWith(sources: [
      MovieSource(url: 'https://example.org/sample.mp4', label: '高清'),
    ]);
    final detail = _DetailLibrary(library);
    addTearDown(detail.dispose);
    await tester.pumpWidget(MaterialApp(theme: magazineTheme(false), home: MobileDetail(detail, movie)));
    for (final option in {'Infuse': 'Infuse', 'VLC': 'VLC', '系统分享': 'share'}.entries) {
      await tester.ensureVisible(find.text('外部播放'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('外部播放'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(option.key));
      await tester.pumpAndSettle();
      expect(detail.openedPlayer, option.value);
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  for (final size in [const Size(320, 640), const Size(390, 844), const Size(844, 390)]) {
    testWidgets('详情在 $size 大字体可滚动，收藏和播放保留', (tester) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final movie = film('detail');
      final detailLibrary = _DetailLibrary(library);
      addTearDown(detailLibrary.dispose);
      await tester.pumpWidget(
        MaterialApp(
          theme: magazineTheme(false),
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(textScaler: const TextScaler.linear(1.8)),
            child: child!,
          ),
          home: MobileDetail(detailLibrary, movie),
        ),
      );
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('加入想看'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('加入想看'));
      await tester.pumpAndSettle();
      expect(library.profile.saved(movie), isTrue);
      await tester.ensureVisible(find.text('系统播放器'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('系统播放器'));
      await tester.pumpAndSettle();
      expect(detailLibrary.openedTitle, movie.title);
      expect(tester.takeException(), isNull);
    });
  }
}
