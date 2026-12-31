import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:togata/catalog/catalog.dart';
import 'package:togata/desk.dart';
import 'package:togata/environment.dart';
import 'package:togata/player/engine.dart';
import 'package:togata/player/screening.dart';
import 'package:togata/player/ticket.dart';
import 'package:togata/profile.dart';
import 'package:togata/ui/player.dart';
import 'package:togata/ui/theme.dart';
import 'package:togata/ui/versions.dart';
import 'package:togata/worker.dart';

const _imdb = 'tt1234567';
final _ytsHash = 'A' * 40;
final _yts1080Hash = 'B' * 40;
final _rutorHash = 'C' * 40;
final _nnmHash = 'D' * 40;

BtTitle _title() => BtTitle(
  title: '样片',
  originalTitle: 'Sample',
  year: 2024,
  listings: [
    BtListing(
      title: '样片',
      originalTitle: 'Sample',
      year: 2024,
      imdb: _imdb,
      url: 'https://movies-api.accel.li/api/v2/list_movies.json?query_term=$_imdb&limit=5',
      quality: '2160p',
      provider: 'YTS',
      durationSeconds: 7200,
      gradeMask: 10,
    ),
    BtListing(
      title: '样片',
      originalTitle: 'Sample',
      year: 2024,
      imdb: _imdb,
      url: 'https://rutor.info/torrent/123/sample',
      quality: '2160p',
      provider: 'Rutor',
    ),
    BtListing(
      title: '样片',
      originalTitle: 'Sample',
      year: 2024,
      imdb: _imdb,
      url: 'https://nnmclub.to/forum/viewtopic.php?t=456',
      quality: '2160p',
      provider: 'NNM-Club',
    ),
  ],
);

Uint8List _yts() => Uint8List.fromList(
  utf8.encode(
    jsonEncode({
      'data': {
        'movies': [
          {
            'title': 'Sample',
            'year': 2024,
            'imdb_code': _imdb,
            'runtime': 120,
            'torrents': [
              {'quality': '2160p', 'hash': _ytsHash, 'video_codec': 'YTS4K', 'seeds': 10},
              {'quality': '1080p', 'hash': _yts1080Hash, 'video_codec': 'YTS1080', 'seeds': 8},
            ],
          },
        ],
      },
    }),
  ),
);

Uint8List _page(String provider, String hash) => Uint8List.fromList(
  utf8.encode(
    '<title>Sample (2024) 2160p $provider</title>'
    '<div id="download"><a href="magnet:?xt=urn:btih:$hash">download</a></div>',
  ),
);

class _Desk extends Fake implements FilmDesk {
  _Desk(this.directory);
  final BtCatalog directory;
  @override
  final Profile profile = Profile(Paths('.', '.'));
  @override
  BtCatalog? get bt => directory;
  @override
  Future<BtCatalog> torrents() async => directory;
}

class _Fixture {
  _Fixture({this.delayYts = false});
  final bool delayYts;
  final pendingYts = Completer<Uint8List>();
  final calls = <String, int>{};
  Future<Uint8List> fetch(Uri uri, int maxBytes) async {
    final host = uri.host;
    calls[host] = (calls[host] ?? 0) + 1;
    if (host == 'movies-api.accel.li') return delayYts ? pendingYts.future : _yts();
    if (host == 'rutor.info') return _page('Rutor', _rutorHash);
    if (host == 'nnmclub.to') return _page('NNM', _nnmHash);
    throw StateError('Unexpected request: $uri');
  }

  Future<_Desk> desk() async => _Desk(await BtCatalog.load(p.absolute('content'), fetch: fetch));
}

Future<void> _open(
  WidgetTester tester,
  _Desk desk, {
  BtFilter filter = const BtFilter(),
  String? exclude,
  ValueChanged<Ticket?>? onChosen,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: magazineTheme(false),
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () async {
              final ticket = await chooseTorrent(
                context,
                desk,
                _title().film,
                title: _title(),
                filter: filter,
                exclude: exclude,
              );
              onChosen?.call(ticket);
            },
            child: const Text('打开'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('打开'));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
}

Set<String> _providers(WidgetTester tester) => tester
    .widgetList<ActionRow>(find.byType(ActionRow))
    .map((row) => row.detail.split('   ·   ').first)
    .where((s) => {'YTS', 'Rutor', 'NNM-Club'}.contains(s))
    .toSet();

Pill _pill(WidgetTester tester, String label) =>
    tester.widget<Pill>(find.byWidgetPredicate((widget) => widget is Pill && widget.label == label));

Future<void> _select(WidgetTester tester, String label) async {
  await tester.tap(find.byWidgetPredicate((widget) => widget is Pill && widget.label == label));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
}

class _RoutesDesk extends _Desk {
  _RoutesDesk(super.directory, this.ordinary);

  final List<MovieSource> ordinary;
  final probes = <(MovieSource, int)>[];
  final pending = Completer<Message>();
  Stream<OnlineUpdate> Function()? search;
  int searches = 0;
  bool cancelled = false;
  @override
  Set<String> enabled = {};
  @override
  Stream<OnlineUpdate> resolve(Film film, int tier) {
    searches++;
    return search?.call() ?? Stream.value(const OnlineUpdate('普通测试站', issue: '暂无直连', done: true));
  }

  @override
  BtTitle? bookmark(Film movie) => _title();
  @override
  List<MovieSource> routes(Film film, {int? tier, bool all = false}) => ordinary;
  @override
  WorkerCall request(String op, MovieSource source, int tier) {
    expect(op, 'check');
    probes.add((source, tier));
    return WorkerCall(1, pending.future, () async {
      cancelled = true;
    });
  }

  @override
  MovieSource measured(MovieSource initial, Message data) =>
      initial.copyWith(width: data['width'], height: data['height'], measured: true, verified: true);
}

class _RoutesScreening extends Fake implements Screening {
  _RoutesScreening(this.desk, {required this.film, required this.source, required this.bt, this.torrent});

  @override
  final FilmDesk desk;
  @override
  final Film film;
  @override
  final MovieSource source;
  @override
  final bool bt;
  @override
  final BtOption? torrent;
  @override
  PlaybackCut get cut => PlaybackCut.of(source, option: torrent);
  @override
  Ticket? get original => null;
  @override
  bool get ready => true;
  @override
  bool get finished => false;
  @override
  int get tier => source.tier;
  @override
  PlaybackSnapshot get state =>
      PlaybackSnapshot(width: source.width, height: source.height, duration: 7200, decoder: 'test');
}

List<MovieSource> _ordinaryRoutes() => [
  MovieSource(
    label: '直连1080',
    provider: 'fixture',
    url: 'https://fixture.invalid/1080.mp4',
    width: 1920,
    height: 1080,
    durationSeconds: 7200,
    measured: true,
    verified: true,
  ),
  MovieSource(
    label: '直连4K',
    provider: 'fixture',
    url: 'https://fixture.invalid/2160.mp4',
    width: 3840,
    height: 2160,
    durationSeconds: 7200,
    measured: true,
    verified: true,
  ),
];

class _RouteObserver extends NavigatorObserver {
  int pushes = 0, pops = 0;

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    super.didPush(route, previousRoute);
    pushes++;
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    super.didPop(route, previousRoute);
    pops++;
  }
}

Future<void> _openPlaybackRoutes(
  WidgetTester tester,
  _RoutesScreening session,
  void Function(Ticket?) onResult, {
  NavigatorObserver? observer,
  Future<void> Function(BuildContext)? open,
  VoidCallback? leave,
}) async {
  final anchor = GlobalKey();
  final back = GlobalKey();
  await tester.pumpWidget(
    MaterialApp(
      theme: magazineTheme(false),
      navigatorObservers: observer == null ? [] : [observer],
      home: Scaffold(
        body: Stack(
          children: [
            IconButton(key: back, icon: const Icon(Icons.arrow_back_rounded), onPressed: leave),
            Align(
              alignment: Alignment.bottomRight,
              child: Builder(
                builder: (context) => TextButton(
                  key: anchor,
                  onPressed: () async => onResult(
                    await anchoredPanel<Ticket>(
                      context,
                      (ctx) => PlaybackRoutes(session, () async {
                        await open?.call(ctx);
                      }),
                      anchor: anchor,
                      controlBar: true,
                      backButton: leave == null ? null : (key: back, press: leave),
                    ),
                  ),
                  child: const Text('打开画质'),
                ),
              ),
            ),
          ],
        ),
      ),
    ),
  );
  await tester.tap(find.text('打开画质'));
  await tester.pumpAndSettle();
}

Iterable<ActionRow> _routeRows(WidgetTester tester) => tester.widgetList<ActionRow>(find.byType(ActionRow));

Future<void> _routePill(WidgetTester tester, String label) async {
  final target = find.byWidgetPredicate((widget) => widget is Pill && widget.label == label);
  await tester.ensureVisible(target);
  await tester.tap(target);
  await tester.pumpAndSettle();
}

void _routeView(WidgetTester tester, {Size size = const Size(1200, 900)}) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('多次重新查找只保留一个弹层，一次返回即回到上一页', (tester) async {
    _routeView(tester);
    final base = await tester.runAsync(_Fixture().desk);
    final desk = _RoutesDesk(base!.directory, [])..enabled = {'fake'};
    final session = _RoutesScreening(
      desk,
      film: _title().film,
      source: MovieSource(label: 'BT 当前', provider: 'BT'),
      bt: true,
    );
    final observer = _RouteObserver();
    var opens = 0, results = 0;
    await _openPlaybackRoutes(
      tester,
      session,
      (_) => results++,
      observer: observer,
      open: (context) async {
        opens++;
        await Navigator.of(context)
            .push<void>(MaterialPageRoute<void>(builder: (_) => const Scaffold(body: Text('其他影片'))));
      },
    );
    await _routePill(tester, '普通片源');
    expect(desk.searches, 1);
    expect(observer.pushes, 2);

    for (var i = 0; i < 4; i++) {
      await tester.tap(find.text('重新查找普通片源'));
      await tester.pumpAndSettle();
      expect(find.byType(PlaybackRoutes), findsOneWidget);
      expect(observer.pushes, 2, reason: '重新查找不应创建导航层');
      expect(opens, 0);
    }
    expect(desk.searches, 5);
    expect(await tester.binding.handlePopRoute(), isTrue);
    await tester.pumpAndSettle();
    expect(find.byType(PlaybackRoutes), findsNothing);
    expect(find.text('打开画质'), findsOneWidget);
    expect(observer.pops, 1);
    expect(results, 1);
  });

  testWidgets('画质面板查找期间连点原位置不误触影片，单击左上返回只退出一次', (tester) async {
    _routeView(tester);
    final base = await tester.runAsync(_Fixture().desk);
    final pending = StreamController<OnlineUpdate>();
    addTearDown(() {
      unawaited(pending.close());
    });
    var searches = 0;
    final desk = _RoutesDesk(base!.directory, [])
      ..enabled = {'fake'}
      ..search = () => ++searches == 1
          ? Stream.value(const OnlineUpdate('普通测试站', issue: '暂无直连', done: true))
          : pending.stream;
    final session = _RoutesScreening(
      desk,
      film: _title().film,
      source: MovieSource(label: 'BT 当前', provider: 'BT'),
      bt: true,
    );
    final observer = _RouteObserver();
    var opens = 0, leaves = 0;
    await _openPlaybackRoutes(
      tester,
      session,
      (_) {},
      observer: observer,
      leave: () => leaves++,
      open: (context) async {
        opens++;
        await Navigator.of(context)
            .push<void>(MaterialPageRoute<void>(builder: (_) => const Scaffold(body: Text('其他影片'))));
      },
    );
    await _routePill(tester, '普通片源');
    final retryPosition = tester.getCenter(find.text('重新查找普通片源'));
    await tester.tapAt(retryPosition);
    await tester.pump();
    expect(searches, 2);
    expect(find.byType(LinearProgressIndicator), findsWidgets);
    expect(tester.getCenter(find.text('正在查找普通片源…')).dy, retryPosition.dy);

    await tester.tapAt(retryPosition);
    await tester.pump();
    expect(opens, 0, reason: '加载时不应将相同位置的点击转给打开其他影片');
    expect(searches, 2);
    expect(observer.pushes, 2);
    expect(find.byType(PlaybackRoutes), findsOneWidget);

    unawaited(pending.close());
    await tester.pumpAndSettle();
    expect(leaves, 0);
    await tester.tapAt(tester.getCenter(find.byIcon(Icons.arrow_back_rounded)));
    await tester.pumpAndSettle();
    expect(leaves, 1);
    expect(observer.pops, 1);
    expect(find.byType(PlaybackRoutes), findsNothing);
    expect(find.text('打开画质'), findsOneWidget);
  });

  testWidgets('播放画质可在普通和 BT 分类间筛选，不因筛选切换播放', (tester) async {
    _routeView(tester);
    final fixture = _Fixture();
    final base = await tester.runAsync(fixture.desk);
    final ordinary = _ordinaryRoutes();
    final desk = _RoutesDesk(base!.directory, ordinary);
    final session = _RoutesScreening(desk, film: _title().film, source: ordinary.first, bt: false);
    Ticket? selected;
    await _openPlaybackRoutes(tester, session, (ticket) => selected = ticket);

    expect(_pill(tester, '普通片源').selected, isTrue);
    expect(_pill(tester, '全部').selected, isTrue);
    expect(_routeRows(tester).any((row) => row.title.contains('直连1080')), isTrue);
    expect(_routeRows(tester).any((row) => row.title.contains('直连4K')), isTrue);
    expect(fixture.calls, isEmpty);

    await _routePill(tester, 'BT 片源');
    expect(_pill(tester, 'BT 片源').selected, isTrue);
    expect(_routeRows(tester).any((row) => row.title.contains('YTS1080')), isTrue);
    expect(_routeRows(tester).any((row) => row.title.contains('YTS4K')), isTrue);
    final calls = Map<String, int>.of(fixture.calls);
    expect(calls, isNotEmpty);

    await _routePill(tester, '1080p');
    expect(find.byType(PlaybackRoutes), findsOneWidget);
    expect(selected, isNull);
    expect(_routeRows(tester).any((row) => row.title.contains('YTS1080')), isTrue);
    expect(_routeRows(tester).any((row) => row.title.contains('YTS4K')), isFalse);

    await _routePill(tester, '4K');
    expect(find.byType(PlaybackRoutes), findsOneWidget);
    expect(selected, isNull);
    expect(_routeRows(tester).any((row) => row.title.contains('YTS1080')), isFalse);
    expect(_routeRows(tester).any((row) => row.title.contains('YTS4K')), isTrue);

    await _routePill(tester, '普通片源');
    expect(_pill(tester, '全部').selected, isTrue);
    expect(_routeRows(tester).any((row) => row.title.contains('直连1080')), isTrue);
    await _routePill(tester, 'BT 片源');
    expect(fixture.calls, calls, reason: '切回 BT 分类应复用已经取得的目录结果');
    expect(_pill(tester, '全部').selected, isTrue);
  });

  testWidgets('自动选择最高画质只在相容剪辑之间比较档位', (tester) async {
    _routeView(tester);
    final base = await tester.runAsync(_Fixture().desk);
    final ordinary = _ordinaryRoutes();
    final upgrade = ordinary.first.copyWith(label: '院线版');
    final first = upgrade.copyWith(url: 'https://fixture.invalid/720.mp4', width: 1280, height: 720);
    final incompatible = ordinary.last.copyWith(label: '导演剪辑版');
    final desk = _RoutesDesk(base!.directory, [first, incompatible, upgrade]);
    final session = _RoutesScreening(desk, film: _title().film, source: first, bt: false);
    Ticket? selected;
    await _openPlaybackRoutes(tester, session, (ticket) => selected = ticket);
    await tester.tap(find.text('自动选择最高画质'));
    await tester.pumpAndSettle();
    expect(find.byType(PlaybackRoutes), findsNothing);
    expect(selected?.route?.url, upgrade.url, reason: '应升到同版 1080p，跳过不同剪辑的 4K。');
  });

  testWidgets('BT 播放按实测画质去重，普通筛选后可选择具体线路', (tester) async {
    _routeView(tester);
    final fixture = _Fixture();
    final base = await tester.runAsync(fixture.desk);
    final ordinary = _ordinaryRoutes();
    final listing = _title().listings.first;
    final magnet = 'magnet:?xt=urn:btih:$_yts1080Hash';
    final current = BtOption(name: '当前 BT', provider: 'YTS', quality: '1080p', magnet: magnet);
    final edition = BtEdition(
      listing,
      BtMeasurement(
        title: listing.title,
        originalTitle: listing.originalTitle,
        year: listing.year,
        imdb: listing.imdb,
        provider: listing.provider,
        url: listing.url,
        quality: '2160p',
        width: 3840,
        height: 2160,
        seconds: 7200,
        checkedAt: DateTime.now(),
        fingerprint: current.fingerprint!,
      ),
    );
    final desk = _RoutesDesk(base!.directory, ordinary);
    final session = _RoutesScreening(
      desk,
      film: _title().film,
      source: edition.route,
      bt: true,
      torrent: current,
    );
    Ticket? selected;
    await _openPlaybackRoutes(tester, session, (ticket) => selected = ticket);

    expect(_pill(tester, 'BT 片源').selected, isTrue);
    expect(find.text('1080p'), findsNothing, reason: '已测为 4K 的当前版本不能再按站点标称画质参加筛选');
    await _routePill(tester, '4K');
    final chosen = _routeRows(tester).where((row) => row.chosen).toList();
    expect(chosen, hasLength(1));
    expect(chosen.single.detail, contains('3840 × 2160'));
    expect(_routeRows(tester).where((row) => row.title.contains('YTS1080')), isEmpty);
    expect(selected, isNull);

    await _routePill(tester, '普通片源');
    expect(_pill(tester, '全部').selected, isTrue);
    await _routePill(tester, '4K');
    expect(_routeRows(tester).any((row) => row.title.contains('直连1080')), isFalse);
    final target = find.byWidgetPredicate((widget) => widget is ActionRow && widget.title.contains('直连4K'));
    expect(target, findsOneWidget);
    await tester.ensureVisible(target);
    await tester.tap(target);
    await tester.pumpAndSettle();
    expect(selected?.route?.url, ordinary.last.url);
    expect(selected?.tier, 2160);
    expect(selected?.torrent, isFalse);
  });

  testWidgets('普通片源查找失败仅在该分类提示，返回 BT 仍能选版本', (tester) async {
    _routeView(tester);
    final base = await tester.runAsync(_Fixture().desk);
    final desk = _RoutesDesk(base!.directory, [])..enabled = {'fake'};
    final session = _RoutesScreening(
      desk,
      film: _title().film,
      source: MovieSource(label: 'BT 当前', provider: 'BT'),
      bt: true,
    );
    Ticket? selected;
    await _openPlaybackRoutes(tester, session, (ticket) => selected = ticket);
    await _routePill(tester, '普通片源');
    expect(find.textContaining('暂无直连'), findsOneWidget);
    await _routePill(tester, 'BT 片源');
    expect(find.textContaining('暂无直连'), findsNothing);
    await _routePill(tester, '1080p');
    expect(find.textContaining('YTS1080'), findsOneWidget);
    await tester.tap(find.textContaining('YTS1080'));
    await tester.pumpAndSettle();
    expect(selected, isNull);
    expect(find.textContaining('从头播放'), findsOneWidget);
    await tester.tap(find.widgetWithText(FilledButton, '确认切换'));
    await tester.pumpAndSettle();
    expect(selected?.bt?.tier, 1080);
    expect(selected?.listing?.provider, 'YTS');
    expect(selected?.edition, isNull);
  });

  testWidgets('HLS 筛选不启动探测，点击后只核对指定线路，改选档位会取消', (tester) async {
    _routeView(tester, size: const Size(800, 450));
    final fixture = _Fixture();
    final base = await tester.runAsync(fixture.desk);
    final master = _ordinaryRoutes().first.copyWith(
      url: 'https://fixture.invalid/playlist.m3u8',
      availableTiers: [2160, 1080, 720],
      measuredTiers: [720],
    );
    final desk = _RoutesDesk(base!.directory, [master]);
    final session = _RoutesScreening(
      desk,
      film: _title().film.copyWith(personal: true),
      source: master,
      bt: false,
    );
    Ticket? selected;
    await _openPlaybackRoutes(tester, session, (ticket) => selected = ticket);
    await _routePill(tester, '4K');
    expect(desk.probes, isEmpty);
    expect(find.textContaining('播放列表标称'), findsOneWidget);
    await tester.tap(find.textContaining('直连1080'));
    await tester.pump();
    expect(desk.probes, [(master, 2160)]);
    await _routePill(tester, '720p');
    expect(desk.cancelled, isTrue);
    desk.pending.complete({'width': 3840, 'height': 2160});
    await tester.pumpAndSettle();
    expect(selected, isNull);
    expect(find.textContaining('已实测'), findsOneWidget);
    await tester.tap(find.textContaining('直连1080'));
    await tester.pumpAndSettle();
    expect(selected, isNull, reason: '实测 4K 不符合所选的 720p，不能自动改档');
    expect(find.textContaining('暂时没有核实到 720p'), findsOneWidget);
    expect(fixture.calls, isEmpty);
  });

  testWidgets('BT 版本列表提示节点隐私风险，选中后直接交给播放器', (tester) async {
    _routeView(tester, size: const Size(1200, 800));
    final fixture = _Fixture();
    final desk = await tester.runAsync(fixture.desk);
    Ticket? selected;
    await _open(tester, desk!, onChosen: (value) => selected = value);
    await tester.pumpAndSettle();
    expect(find.textContaining('可能公开 IP'), findsOneWidget);
    expect(tester.widgetList<ActionRow>(find.byType(ActionRow)).any((row) => row.chosen), isFalse);
    final item = find.textContaining('YTS1080');
    await tester.ensureVisible(item);
    await tester.tap(item);
    await tester.pumpAndSettle();
    expect(selected?.bt?.fingerprint, btFingerprint('magnet:?xt=urn:btih:$_yts1080Hash'));
    expect(selected?.edition, isNull);
    expect(selected?.listing?.provider, 'YTS');
  });

  testWidgets('默认全部来源，切换过滤并复用已取结果', (tester) async {
    _routeView(tester, size: const Size(1200, 800));
    final fixture = _Fixture();
    final desk = await tester.runAsync(fixture.desk);
    await _open(tester, desk!);
    await tester.pumpAndSettle();
    expect(_pill(tester, '全部').selected, isTrue);
    expect(_providers(tester), {'YTS', 'Rutor', 'NNM-Club'});
    await _select(tester, 'YTS');
    expect(_pill(tester, 'YTS').selected, isTrue);
    expect(_providers(tester), {'YTS'});
    await _select(tester, '俄站');
    expect(_providers(tester), {'Rutor', 'NNM-Club'});
    await _select(tester, '全部');
    expect(_providers(tester), {'YTS', 'Rutor', 'NNM-Club'});
    expect(fixture.calls.values.every((count) => count == 1), isTrue);
    expect(fixture.calls.length, 3);
  });

  testWidgets('仅俄站范围初始不请求 YTS', (tester) async {
    _routeView(tester, size: const Size(1200, 800));
    final fixture = _Fixture();
    final desk = await tester.runAsync(fixture.desk);
    await _open(tester, desk!, filter: const BtFilter(russian: true));
    await tester.pumpAndSettle();
    expect(_pill(tester, '俄站').selected, isTrue);
    expect(_providers(tester), {'Rutor', 'NNM-Club'});
    expect(fixture.calls['movies-api.accel.li'], isNull);
  });

  testWidgets('画质与排除项在切换来源时保持', (tester) async {
    _routeView(tester, size: const Size(1200, 800));
    final fixture = _Fixture();
    final desk = await tester.runAsync(fixture.desk);
    await _open(
      tester,
      desk!,
      filter: const BtFilter(tier: 2160),
      exclude: btFingerprint('magnet:?xt=urn:btih:$_ytsHash'),
    );
    await tester.pumpAndSettle();
    expect(_providers(tester), {'Rutor', 'NNM-Club'});
    expect(find.textContaining('YTS1080'), findsNothing);
    expect(find.textContaining('YTS4K'), findsNothing);
    await _select(tester, 'YTS');
    expect(_providers(tester), isEmpty);
    await _select(tester, '全部');
    expect(_providers(tester), {'Rutor', 'NNM-Club'});
  });

  testWidgets('切到俄站后迟到的 YTS 响应不串入当前结果', (tester) async {
    _routeView(tester, size: const Size(1200, 800));
    final fixture = _Fixture(delayYts: true);
    final desk = await tester.runAsync(fixture.desk);
    await _open(tester, desk!);
    await _select(tester, '俄站');
    fixture.pendingYts.complete(_yts());
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(_pill(tester, '俄站').selected, isTrue);
    expect(_providers(tester), {'Rutor', 'NNM-Club'});
    await _select(tester, '全部');
    expect(_providers(tester), {'YTS', 'Rutor', 'NNM-Club'});
    expect(fixture.calls['movies-api.accel.li'], 1);
  });
}
