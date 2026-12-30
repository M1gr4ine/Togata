import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:togata/catalog/catalog.dart';
import 'package:togata/desk.dart';
import 'package:togata/environment.dart';
import 'package:togata/player/ticket.dart';
import 'package:togata/profile.dart';
import 'package:togata/transport.dart';
import 'package:togata/ui/episode_bt.dart';
import 'package:togata/ui/episodes.dart';
import 'package:togata/ui/theme.dart';
import 'package:togata/ui/versions.dart';
import 'package:togata/worker.dart';

void main() {
  late Catalog catalog;
  late BtCatalog bt;
  final requests = <Uri>[];
  const firstFile = 'Fixture.S02E01.1080p.mkv';
  const hash = '0123456789abcdef0123456789abcdef01234567';
  JsonMap row(String name) => {
    'infoHash': hash,
    'name': 'Torrentio\n1080p',
    'title': 'Fixture\n👤 18 💾 2.4 GB',
    'behaviorHints': {'filename': name},
  };
  setUpAll(() async {
    catalog = await Catalog.open(
      p.absolute('content'),
      fetch: (address, _) async {
        requests.add(address);
        final streams = [
          row(firstFile),
          row(firstFile),
          row('Fixture.S02E02.mkv'),
          row('Fixture.S01E01.mp4'),
          row('Fixture.S02E01-E02.mkv'),
          row('Fixture.S02E01-02.mkv'),
          row('Fixture.S02E01E02.mkv'),
          row('../Fixture.S02E01.mkv'),
          row('Fixture.S02E01.mkv.exe'),
          row('Fixture.S02.mkv'),
          {...row('Wrong.S02E01.mp4'), 'infoHash': 'junk'},
        ];
        return Uint8List.fromList(utf8.encode(jsonEncode({'streams': streams})));
      },
    );
    bt = await catalog.loadBt();
  });

  setUp(requests.clear);

  test('BT 目录不依赖在线片源，六类均有站内剧集与季号对应', () {
    final mapped = catalog.browseBtSeries(bt);
    expect(mapped.every(bt.hasSeriesRef), isTrue);
    expect(catalog.browseBtSeries(bt, matchedOnly: false).length, greaterThan(mapped.length));
    expect(mapped.map((film) => film.genres.first).toSet(), {'国产剧', '欧美剧', '港剧', '台剧', '日剧', '韩剧'});
    final friends = mapped.firstWhere((f) => f.title == '老友记第二季');
    expect(catalog.episodesOf(friends, enabled: {}), isEmpty);
    final episodes = catalog.btEpisodesOf(friends);
    expect(bt.episodeRef(episodes[0]), (imdb: 'tt0108778', season: 2, episode: 1));
    expect(bt.episodeRef(episodes[1]), (imdb: 'tt0108778', season: 2, episode: 2));
    expect(bt.episodeRef(episodes[0].copyWith(title: '老友记第二季 · 第01-02集')), isNull);
    expect(bt.match(episodes.first), isNull);
    expect(requests, isEmpty);
  });

  test('过滤错季、跨集和不安全文件，按指定文件播放，同包不同集指纹分开', () async {
    final show = catalog.browseBtSeries(bt, filter: const CatalogFilter(query: '老友记第二季')).first;
    final eps = catalog.btEpisodesOf(show);
    final a = (await bt.episodeVersions(eps.first)).single;
    expect(requests.single.toString(), 'https://torrentio.strem.fun/stream/series/tt0108778:2:1.json');
    expect(a.episodeFile, firstFile);
    expect(a.seeds, 18);
    expect(a.tier, 1080);
    expect(a.fromDirectory, isTrue);
    final b = (await bt.episodeVersions(eps[1])).single;
    expect(a.magnet, b.magnet);
    expect(a.fingerprint, isNot(b.fingerprint));
    expect(BtOption.playback(a.magnet, a, webSeed: false)['episodeFile'], firstFile);
    expect(
      () => BtOption.playback('magnet:?xt=urn:btih:${'a' * 40}', a, webSeed: false),
      throwsFormatException,
    );
    final resume = HistorySource.capture(
      MovieSource(provider: 'BT', url: a.magnet),
      option: a,
    )!;
    expect(HistorySource.fromJson(resume.toJson())!.fingerprint, a.fingerprint);
    expect(HistorySource.fromJson(resume.toJson())!.episodeRef, a.episodeRef);
    expect(jsonEncode(resume.toJson()), isNot(contains('magnet:')));
    expect(await bt.episodeVersions(eps.first.copyWith(title: '老友记第二季 · 番外')), isEmpty);
    expect(requests, hasLength(2));
  });

  test('手动选季集后从本机历史找回该版本，不向历史写入文件名或磁力', () async {
    final show = catalog.browseBtSeries(bt, filter: const CatalogFilter(query: '老友记第二季')).first;
    final film = catalog.btEpisodesOf(show).first.copyWith(title: '老友记第二季 · 番外');
    expect(bt.episodeRef(film), isNull);
    const manual = (imdb: 'tt0108778', season: 2, episode: 1);
    final option = (await bt.episodeVersions(film, reference: manual)).single;
    final encoded = jsonEncode(
      HistorySource.capture(
        MovieSource(provider: 'BT', url: option.magnet),
        option: option,
      )!.toJson(),
    );
    expect(encoded, isNot(contains(firstFile)));
    expect(encoded, isNot(contains(hash)));
    final saved = HistorySource.fromJson(jsonDecode(encoded))!;
    final paths = Paths('_work/series-bt', '_work/series-bt');
    final desk = FilmDesk(paths, Profile(paths))..bt = bt;
    addTearDown(desk.shutdown);
    desk.profile.record(film, 180, 2400, source: saved);
    final restored = (await desk.historyTicket(Ticket(film)))!.ticket!;
    expect(requests.first, requests.last);
    expect(restored.bt!.fingerprint, saved.fingerprint);
    expect(restored.position, isNull);
    expect((await desk.torrentRequest(restored.bt!))['episodeFile'], firstFile);
  });

  test('BT 剧按剧名、类型、地区和开播年代组合筛选', () {
    final shows = catalog.browseBtSeries(
      bt,
      filter: const CatalogFilter(
        query: '神探夏洛克',
        genre: '悬疑',
        region: '欧美剧',
        period: '2010 年代',
        sort: CatalogSort.newest,
      ),
    );
    expect(shows, isNotEmpty);
    expect(
      shows.every(
        (f) =>
            f.isSeries &&
            f.title.contains('神探夏洛克') &&
            f.year >= 2010 &&
            f.year < 2020 &&
            f.genres.contains('悬疑') &&
            f.genres.first == '欧美剧',
      ),
      isTrue,
    );
    expect(
      shows.map((f) => f.year),
      orderedEquals(shows.map((f) => f.year).toList()..sort((a, b) => b.compareTo(a))),
    );
    expect(
      catalog
          .browseBtSeries(
            bt,
            filter: const CatalogFilter(query: '神探夏洛克', region: '日剧'),
          )
          .map((film) => film.title),
      ['女神探夏洛克'],
    );
  });

  test('BT 核心返回其他分集时关闭会话', () async {
    final stream = 'a' * 48;
    final ops = <String>[];
    final media = RustBt.forTesting((op, body) {
      ops.add(op);
      return switch (op) {
        'btOpen' => {'stream': stream},
        'btStats' => {
          'stream': stream,
          'url': 'http://127.0.0.1:45678/$stream/video.mp4',
          'headerReady': true,
          'name': 'Fixture.S02E02.mkv',
        },
        'btClose' => {},
        _ => throw StateError(op),
      };
    });
    addTearDown(media.dispose);
    await expectLater(media.call('btOpen', {'episodeFile': firstFile}), throwsA(isA<WorkerProblem>()));
    expect(ops, ['btOpen', 'btStats', 'btClose']);
  });

  testWidgets('桌面单集从右侧 BT 片源改集重查，点击即返回所选文件', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1320, 848));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final paths = Paths('_work/series-bt', '_work/series-bt');
    final desk = FilmDesk(paths, Profile(paths))..bt = bt;
    addTearDown(desk.shutdown);
    final show = catalog.browseBtSeries(bt, filter: const CatalogFilter(query: '老友记第二季')).first;
    final film = catalog.btEpisodesOf(show).first;
    await tester.pumpWidget(MaterialApp(theme: magazineTheme(false), home: const Scaffold()));
    final selection = chooseEpisodeTorrent(tester.element(find.byType(Scaffold)), desk, film);
    await tester.pumpAndSettle();
    expect(tester.getRect(find.byType(Panel)), Rect.fromLTWH(1320 - sheetWidth, 0, sheetWidth, 848));
    expect(find.text('BT 片源'), findsOneWidget);
    expect(find.text(film.title), findsOneWidget);
    expect(find.text('tt0108778'), findsOneWidget);
    expect(find.text(firstFile), findsOneWidget);
    expect(find.textContaining('标称 1080p'), findsOneWidget);
    expect(find.textContaining('站报做种 18'), findsOneWidget);

    await tester.enterText(find.widgetWithText(TextField, '集'), '2');
    await tester.pump();
    expect(find.text(firstFile), findsNothing);
    expect(requests, hasLength(1));
    await tester.tap(find.text('查找版本'));
    await tester.pumpAndSettle();
    expect(requests.last.path, endsWith('/tt0108778:2:2.json'));
    expect(find.textContaining('可能公开 IP'), findsOneWidget);
    await tester.tap(find.text('Fixture.S02E02.mkv'));
    await tester.pumpAndSettle();
    expect(find.text('确认 BT 播放'), findsNothing);
    expect((await selection)!.bt!.episodeFile, 'Fixture.S02E02.mkv');
  });

  testWidgets('窄屏 BT 片库从中文剧名选到指定季集再查版本，选择前仅查目录', (tester) async {
    await tester.binding.setSurfaceSize(const Size(340, 600));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final profile = Profile(Paths('_work/series-bt', '_work/series-bt'))..selectedSites = {};
    final show = catalog.browseBtSeries(bt, filter: const CatalogFilter(query: '老友记第二季')).first;
    BtOption? result;
    final sources = <bool>[];
    await tester.pumpWidget(
      MaterialApp(
        theme: magazineTheme(false),
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () async {
                final film = await chooseEpisode(
                  context,
                  show,
                  const [],
                  profile,
                  btEpisodes: catalog.btEpisodesOf(show),
                  preferBt: true,
                  onSourceChanged: sources.add,
                );
                if (film != null && context.mounted)
                  result = await chooseEpisodeBt(context, film, () async => bt);
              },
              child: const Text('打开 BT 电视剧'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开 BT 电视剧'));
    await tester.pumpAndSettle();
    expect(requests, isEmpty);
    await tester.tap(find.text('在线播放'));
    await tester.pumpAndSettle();
    expect(find.text('没有有效分集，可切换片源后再试。'), findsOneWidget);
    await tester.tap(find.text('BT 片源'));
    await tester.pumpAndSettle();
    expect(sources, [false, true]);
    await tester.tap(find.widgetWithText(ActionRow, '第1集'));
    await tester.pumpAndSettle();
    expect(requests, hasLength(1));
    expect(find.text('tt0108778'), findsOneWidget);
    await tester.tap(find.widgetWithText(ActionRow, firstFile));
    await tester.pumpAndSettle();
    expect(result!.episodeFile, firstFile);
    expect(tester.takeException(), isNull);
  });
}
