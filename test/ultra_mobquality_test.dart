import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:togata/catalog/catalog.dart';
import 'package:togata/downloads.dart';
import 'package:togata/environment.dart';
import 'package:togata/mobile/browser.dart';
import 'package:togata/mobile/library.dart';
import 'package:togata/mobile/media.dart';
import 'package:togata/mobile/player.dart';
import 'package:togata/mobile/quality.dart';
import 'package:togata/mobile/widgets.dart';
import 'package:togata/profile.dart';
import 'package:togata/ui/theme.dart';
import 'package:togata/worker.dart';

final _token = 'b' * 48;
final _endpoint = 'http://127.0.0.1:41917/$_token/video.mp4';
const _info = (width: 1920, height: 1080, duration: 6000, codec: 'h264');

class _Transfer implements MediaTransport {
  final commands = <String>[];
  final progress = StreamController<Message>.broadcast();
  final opened = Completer<void>();
  final pending = Completer<Message>();
  bool suspend = false, over = false, invalid = false;
  Message? request;

  @override
  WorkerCall begin(String op, [Message body = const {}]) {
    commands.add(op);
    request = body;
    opened.complete();
    if (!suspend) pending.complete({'stream': _token, 'url': invalid ? '$_endpoint?secret' : _endpoint});
    return WorkerCall(1, pending.future, () async {
      commands.add('cancel');
      if (!pending.isCompleted) pending.completeError(const WorkerProblem('cancelled'));
    });
  }

  @override
  Future<Message> call(String op, [Message body = const {}]) async {
    if (op == 'btOpen') return begin(op, body).result;
    commands.add(op);
    if (body['stream'] != _token) throw StateError('wrong session');
    return {
      'headerReady': true,
      'stream': _token,
      'url': _endpoint,
      'probeLimit': over,
      'verifiedPieces': 2,
      'payload': 4096,
    };
  }

  @override
  bool get active => !commands.contains('dispose');
  @override
  Stream<Message> get events => progress.stream;
  @override
  Future<void> dispose() async {
    commands.add('dispose');
    await progress.close();
  }
}

class _Library extends ChangeNotifier implements MobileLibrary {
  _Library(this.profile, this.bt);
  final playback = _Transfer()..suspend = true;
  @override
  late final downloads = MovieDownloads(
    paths.profile,
    mobile: true,
    add: (_) async {
      throw StateError('本测试不应下载影片');
    },
  );
  @override
  MediaTransport createBtTransfer() => playback;
  @override
  Paths get paths => profile.paths;
  @override
  String get btCache => paths.profile;
  @override
  int get importRevision => 0;
  @override
  List<Film> browse({
    String scope = '全部',
    String query = '',
    String genre = '',
    String region = '',
    String period = '',
    Set<String> genres = const {},
    Set<String> regions = const {},
    Set<String> periods = const {},
    Set<String> ratings = const {},
    Set<String> doubanRatings = const {},
    Set<int> tiers = const {},
    int tier = 0,
    CatalogSort sort = CatalogSort.recommended,
  }) => const [];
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
  late List<BtTarget> targets;
  late List<String> reports;
  late List<_Transfer> sessions;
  late String hash;
  late int fetches;
  Completer<void>? gate;
  late Completer<void> reading;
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
        // The last film also advertises 1440p. This must not break a measured 4K tie.
        for (var i = 0; i < 9; i++) ['tt123456$i', 'Fixture $i', '', 2025, 100, i == 8 ? 14 : 10, 0],
      ]),
    );
    reports = [];
    sessions = [];
    hash = 'A' * 40;
    gate = null;
    fetches = 0;
    reading = Completer<void>();
    catalog = await BtCatalog.load(
      p.join(temp.path, 'content'),
      fetch: (uri, limit) async {
        fetches++;
        if (!reading.isCompleted) reading.complete();
        if (gate != null) await gate!.future;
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
                      if (gate != null) {'hash': 'D' * 40, 'quality': '2160p', 'seeds': 3},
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
    quality = mobileQuality(library);
    await quality.load();
    targets = quality.checked!.plan().where((target) => target.tier == 1080).toList();
  });
  tearDown(() async {
    if (gate != null && !gate!.isCompleted) gate!.complete();
    library.dispose();
    await profile.close();
    await temp.delete(recursive: true);
  });

  MobileBtBatch batch({_Transfer? transfer, MobileBtDecoder? decode}) => MobileBtBatch(
    catalog: catalog,
    profile: profile,
    folder: temp.path,
    interval: Duration.zero,
    onProgress: reports.add,
    createTransfer: () {
      final current = transfer ?? _Transfer();
      if (sessions.isNotEmpty && sessions.last.active) throw StateError('concurrent sessions');
      sessions.add(current);
      return current;
    },
    decode: decode ?? (uri, stream, stop) async => _info,
  );

  test('本机队列只列标称档位，逐项 btOpen 严格核验后才入库并复查指纹', () async {
    final target = targets.first;
    expect(quality.btGrades(target.title), isEmpty);
    expect(fetches, 0);
    final check = batch();
    await check.run([target, target]);
    expect(check.total, 1);
    expect(check.passed, 1);
    expect(sessions.single.commands, ['btOpen', 'btStats', 'btKeep', 'btClose', 'dispose']);
    expect(sessions.single.request, {
      'input': 'magnet:?xt=urn:btih:$hash',
      'folder': temp.path,
      'directory': true,
      'probe': true,
    });
    expect(reports.join(), contains('静音解码'));
    expect(reports.join(), isNot(contains('magnet')));
    expect(reports.join(), isNot(contains(_token)));
    expect(Profile.read(profile.paths).measurements.single.height, 1080);
    expect(await File(profile.paths.library).readAsString(), isNot(contains('magnet:')));
    quality.refresh();
    expect(quality.btGrades(target.title), [1080]);
    expect(quality.btGrades(target.title, russian: true), isEmpty);
    expect(quality.checked!.plan().map((e) => e.key), isNot(contains(target.key)));
    final edition = quality.editions(target.title.film, title: target.title).single;
    final option = await quality.resolve(edition);
    expect(option?.seeds, 9);
    hash = 'E' * 40;
    expect(await quality.resolve(edition), isNull);
    expect(profile.blocked, contains(edition.measurement.fingerprint));
    expect(quality.btGrades(target.title), isEmpty);
    expect(profile.measurements, isEmpty);
  });

  test('停止查找后迟到的目录结果不得建立 BT 会话', () async {
    gate = Completer<void>();
    final check = batch();
    final run = check.run(targets);
    await reading.future;
    check.cancel();
    await run;
    gate!.complete();
    await Future<void>.delayed(Duration.zero);
    expect(sessions, isEmpty);
    expect(check.done, isEmpty);
    expect(reports.last, contains('已停止'));
  });

  test('等待片头时取消只清理当前会话，后续项目不再启动', () async {
    final transfer = _Transfer()..suspend = true;
    final check = batch(transfer: transfer);
    final run = check.run(targets);
    await transfer.opened.future;
    transfer.progress.add({
      'event': 'btProgress',
      'request': 1,
      'stage': 'metadata',
      'peers': 3,
      'stream': _token,
    });
    await Future<void>.delayed(Duration.zero);
    expect(reports.last, contains('3 个节点'));
    expect(reports.last, isNot(contains(_token)));
    check.cancel();
    check.cancel();
    await run;
    expect(transfer.commands, ['btOpen', 'cancel', 'dispose']);
    expect(transfer.progress.hasListener, isFalse);
    expect(check.done, isEmpty);
    expect(fetches, 1);
  });

  test('静音解码期间取消会通知解码器且不保留缓存和核验结果', () async {
    final started = Completer<void>();
    final cancelled = Completer<void>();
    final check = batch(
      decode: (uri, stream, stop) async {
        started.complete();
        await stop;
        cancelled.complete();
        return _info;
      },
    );
    final run = check.run(targets);
    await started.future;
    check.cancel();
    await run;
    await cancelled.future;
    expect(sessions.single.commands, ['btOpen', 'btClose', 'dispose']);
    expect(profile.measurements, isEmpty);
  });

  test('实测档位与标称不符，连续六项失败后暂停且不写入', () async {
    final check = batch(
      decode: (uri, stream, stop) async => (width: 1280, height: 720, duration: 6000, codec: 'h264'),
    );
    await check.run(targets);
    expect(check.done, hasLength(6));
    expect(fetches, 6);
    expect(sessions, hasLength(6));
    expect(sessions.every((s) => !s.active && !s.commands.contains('btKeep')), isTrue);
    expect(profile.measurements, isEmpty);
    expect(reports.last, contains('连续 6 项'));
  });

  test('流量超限、片长不符、非法路径均关闭本次会话，不能冒充通过', () async {
    for (final transfer in [_Transfer()..over = true, _Transfer()..invalid = true, _Transfer()]) {
      final check = batch(
        transfer: transfer,
        decode: (uri, stream, stop) async =>
            transfer.over ? _info : (width: 1920, height: 1080, duration: 120, codec: 'h264'),
      );
      await check.run(targets.take(1));
      expect(check.passed, 0);
      expect(transfer.commands, isNot(contains('btKeep')));
      expect(transfer.commands, containsAllInOrder(['btClose', 'dispose']));
    }
    expect(sessions[1].commands, isNot(contains('btStats')));
    expect(profile.measurements, isEmpty);
  });

  test('iOS 通道要求确认实际解码，取消仅作用于本次 BT 核验', () async {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <MethodCall>[];
    final started = Completer<void>();
    final pending = Completer<Object?>();
    messenger.setMockMethodCallHandler(mobileMedia, (call) async {
      calls.add(call);
      if (call.method == 'cancelProbe') {
        pending.complete(null);
        return null;
      }
      if (calls.length == 1) return {'width': 1920, 'height': 1080, 'duration': 6000, 'codec': 'h264'};
      started.complete();
      return pending.future;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(mobileMedia, null));
    final check = batch(decode: decodeMobileBt);
    final run = check.run(targets.take(2));
    await started.future;
    check.cancel();
    await run;
    await pending.future;
    expect(check.passed, 0);
    expect(calls.map((call) => call.method), ['probe', 'probe', 'cancelProbe']);
    expect(calls.last.arguments, {'btStream': _token});
    expect((calls.first.arguments as Map)['hls'], isFalse);
    expect(sessions, hasLength(2));
    expect(sessions.every((s) => !s.active), isTrue);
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
    await quality.setDirect(true);
    expect(Profile.read(profile.paths).directVerifiedBt, isTrue);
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

  testWidgets('打开设置不启动联网核验，可查看默认关闭的预读与直接播放开关', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: magazineTheme(false),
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
    expect(find.text('核验 BT 片源'), findsOneWidget);
    expect(tester.widgetList<SwitchListTile>(find.byType(SwitchListTile)).map((s) => s.value), [
      false,
      false,
    ]);
    expect(fetches, 0);
    expect(sessions, isEmpty);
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

  testWidgets('打开核验面板只整理本机目录，点按后再查找，返回即停止并丢弃迟到的结果', (tester) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpWidget(
      MaterialApp(
        theme: magazineTheme(false),
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showMobileVerification(context, library),
              child: const Text('核验'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('核验'));
    await tester.pumpAndSettle();
    final start = find.widgetWithText(FilledButton, '联网核验 1 项');
    for (var i = 0; i < 50 && tester.widget<FilledButton>(start).onPressed == null; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump();
    }
    expect(tester.widget<FilledButton>(start).onPressed, isNotNull);
    expect(fetches, 0);
    gate = Completer<void>();
    await tester.tap(start);
    await tester.pump();
    expect(fetches, 1);
    expect(find.text('停止核验'), findsOneWidget);
    await tester.binding.handlePopRoute();
    gate!.complete();
    await tester.pumpAndSettle();
    expect(find.text('停止核验'), findsNothing);
    expect(library.playback.commands, isEmpty);
    expect(profile.measurements, isEmpty);
  });

  testWidgets('详情直接列出实测版本，首次点播先确认，取消不请求目录或节点', (tester) async {
    await tester.runAsync(() => batch().run(targets.take(1)));
    quality.refresh();
    final title = targets.first.title;
    await tester.pumpWidget(
      MaterialApp(
        theme: magazineTheme(false),
        home: MobileDetail(library, title.film, torrent: title),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('YTS · 实测 1080p'), findsOneWidget);
    expect(find.textContaining('目录标称 4K'), findsOneWidget);
    expect(fetches, 1);
    await tester.tap(find.text('播放 BT · 实测 1080p'));
    await tester.pumpAndSettle();
    expect(find.text('仅这一次'), findsOneWidget);
    expect(find.text('以后直接播放已核验版本'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(fetches, 1);
    expect(profile.directVerifiedBt, isFalse);
    expect(sessions, hasLength(1));
  });

  testWidgets('勾选直接播放后，单纯标称的版本仍需单独确认', (tester) async {
    profile.directVerifiedBt = true;
    final title = targets.first.title;
    await tester.pumpWidget(
      MaterialApp(
        theme: magazineTheme(false),
        home: MobileDetail(library, title.film, torrent: title),
      ),
    );
    await tester.pumpAndSettle();
    expect(fetches, 0);
    await tester.tap(find.text('播放'));
    await tester.pumpAndSettle();
    final choice = find.textContaining('站点报告 9 个做种');
    await tester.ensureVisible(choice);
    await tester.pumpAndSettle();
    await tester.tap(choice);
    await tester.pumpAndSettle();
    expect(find.text('确认 BT 播放'), findsOneWidget);
    expect(find.text('以后直接播放已核验版本'), findsNothing);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(library.playback.commands, isEmpty);
  });

  testWidgets('直接播放偏好不代替详情页选定 BT 版的下载确认', (tester) async {
    profile.directVerifiedBt = true;
    final title = targets.first.title;
    await tester.pumpWidget(
      MaterialApp(
        theme: magazineTheme(false),
        home: MobileDetail(library, title.film, torrent: title),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('下载'));
    await tester.pumpAndSettle();
    expect(find.text('选择下载线路'), findsOneWidget);
    final version = find.textContaining('站点报告 9 个做种').last;
    await tester.ensureVisible(version);
    await tester.tap(version);
    await tester.pumpAndSettle();
    expect(find.text('确认 BT 下载'), findsOneWidget);
    expect(find.text('开始下载'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(library.downloads.active, isFalse);
    expect(library.playback.commands, isEmpty);
  });

  testWidgets('记住选择后仍要主动点播，只把重新匹配到的实测版本交给播放器', (tester) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    await tester.runAsync(() async {
      await batch().run(targets.take(1));
      await quality.setDirect(true);
    });
    quality.refresh();
    final title = targets.first.title;
    await tester.pumpWidget(
      MaterialApp(
        theme: magazineTheme(false),
        home: MobileDetail(library, title.film, torrent: title),
      ),
    );
    await tester.pumpAndSettle();
    expect(library.playback.commands, isEmpty);
    expect(fetches, 1);
    await tester.tap(find.text('播放 BT · 实测 1080p'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 450));
    expect(fetches, 2);
    expect(find.text('暂时无法核对目录版本，请重试。'), findsNothing);
    expect(find.text('记录已过期或版本已改变，请重新选择。'), findsNothing);
    expect(find.text('仅这一次'), findsNothing);
    final page = tester.widget<MobilePlayerPage>(find.byType(MobilePlayerPage));
    expect(page.routes.single.verified, isTrue);
    expect(page.routes.single.measured, isTrue);
    expect(page.routes.single.tier, 1080);
    expect(page.routes.single.url, page.versions.single.magnet);
    expect(fetches, 2);
    expect(library.playback.commands, ['btOpen']);
    expect(library.playback.request!['probe'], isNot(true));
    await tester.pumpWidget(const SizedBox.shrink());
    expect(library.playback.active, isFalse);
  });

  testWidgets('同一 BT 目录按标称和按实测得到不同结果，筛选不触发核验', (tester) async {
    await tester.runAsync(() => batch().run(targets.take(1)));
    quality.refresh();
    await tester.pumpWidget(
      MaterialApp(
        theme: magazineTheme(false),
        home: Scaffold(
          body: MobileBrowser(library: library, onFilm: (film, {torrent}) {}),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('BT 片库'));
    await tester.pumpAndSettle();
    expect(find.text('9 部电影'), findsOneWidget);
    Future<void> select(List<String> grades) async {
      await tester.tap(find.byKey(const ValueKey('filter-画质')).hitTestable().first);
      await tester.pumpAndSettle();
      for (final value in ['不限画质', ...grades]) {
        await tester.tap(find.widgetWithText(FilterChip, value));
        await tester.pumpAndSettle();
      }
      await tester.tap(find.text('完成'));
      await tester.pumpAndSettle();
    }

    await select(['标称 4K']);
    expect(find.text('9 部电影'), findsOneWidget);
    await select(['实测 4K']);
    expect(find.text('没有找到符合条件的电影'), findsOneWidget);
    await select(['实测 1080p']);
    expect(find.text('1 部电影'), findsOneWidget);
    await select(['实测 1080p', '标称 2K']);
    expect(find.text('2 部电影'), findsOneWidget);
    await select(['实测 1080p', '标称 4K']);
    expect(find.text('9 部电影'), findsOneWidget);

    final first = catalog.titles[7], second = catalog.titles[8];
    for (final (title, digit) in [(first, 'B'), (second, 'C')]) {
      final listing = title.listings.firstWhere((row) => row.has(2160));
      final option = BtOption(
        name: title.title,
        provider: listing.provider,
        quality: '2160p',
        magnet: 'magnet:?xt=urn:btih:${digit * 40}',
      );
      profile.measure(BtMeasurement.observe(listing, option, width: 3840, height: 2160, seconds: 6000)!);
    }
    quality.refresh();
    await tester.pumpAndSettle();
    await select(['实测 1080p', '实测 4K']);
    expect(find.text('3 部电影'), findsOneWidget);
    await select(['只看实测']);
    Iterable<String> shown() =>
        tester.widgetList<MobilePoster>(find.byType(MobilePoster)).map((p) => p.film.title);
    expect(shown(), [targets.first.title.title, first.title, second.title]);
    await tester.tap(find.byKey(const ValueKey('filter-排序')).hitTestable().first);
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ChoiceChip, '画质优先'));
    await tester.pumpAndSettle();
    expect(shown(), [first.title, second.title, targets.first.title.title]);
    expect(fetches, 1);
    expect(library.playback.commands, isEmpty);
  });
}
