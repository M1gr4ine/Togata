import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:togata/catalog/catalog.dart';
import 'package:togata/grade_index.dart';

void main() {
  late DateTime time;
  late bool remembering;
  late Set<String> enabled;
  late GradeIndex index;
  final now = DateTime.utc(2026, 12, 24);
  final seed = Film(
    id: 'feature:fixture',
    title: '一部电影',
    year: 2021,
    durationSeconds: 6000,
    origin: 'Community',
    indexed: true,
  );

  MovieSource route({
    String provider = 'one',
    String url = 'https://media.example.org/movie.mp4?signature=fixture',
    int width = 1920,
    int height = 1080,
    int seconds = 6000,
    String revision = '',
    bool measured = true,
    List<int> measuredTiers = const [],
  }) => MovieSource(
    url: url,
    provider: provider,
    width: width,
    height: height,
    durationSeconds: seconds,
    verified: true,
    measured: measured,
    masterRevision: revision,
    availableTiers: const [2160, 1440, 1080, 720],
    measuredTiers: measuredTiers,
  );

  Film live(List<MovieSource> sources) => seed.copyWith(indexed: false, sources: sources);

  setUp(() {
    time = now;
    remembering = true;
    enabled = {'one', 'two', 'third', 'BT', ''};
    index = GradeIndex(
      activeSources: (film) => film.sources.where((route) => enabled.contains(route.provider)),
      rememberEnabled: () => remembering,
      clock: () => time,
    );
  });

  test('recent and current evidence expire independently and replaying cached rows does not extend them', () {
    final first = index.observe(route());
    index.remember(live([first]));
    expect(index.nextExpiry, now.add(const Duration(seconds: 55)));
    expect(verifiedGrades(index.resolve(seed)), [1080]);
    time = now.add(const Duration(seconds: 15));
    final second = index.observe(
      route(provider: 'two', url: 'https://media.example.org/movie-720.mp4', width: 1280, height: 720),
    );
    index.remember(live([second]));
    final copy = index.resolve(seed);
    expect(verifiedGrades(copy), [1080, 720]);
    expect(index.recent(), hasLength(1));
    time = now.add(const Duration(seconds: 54));
    index.remember(copy);
    time = now.add(const Duration(seconds: 55));
    expect(index.resolve(seed).sources.single.url, second.url);
    expect(index.current(copy).sources.single.url, second.url);
    expect(index.nextExpiry, now.add(const Duration(seconds: 70)));
    expect(index.sampledGrades(seed), [1080, 720]);
    time = now.add(const Duration(seconds: 70));
    expect(index.resolve(seed).indexed, isTrue);
    expect(index.recent(), isEmpty);
    expect(index.nextExpiry, isNull);
    expect(index.sampledCards().single.sources, isEmpty);
    index.clear();
    expect(index.sampledCards(), isEmpty);
  });

  test('实测在线线路仍保留合并卡片的 BT 别名，以便找回另一目录的进度', () {
    final card = seed.copyWith(linkedIdentities: {'Fixture:2021'});
    index.remember(live([index.observe(route())]));
    final resolved = index.resolve(card, includeSession: true);
    expect(resolved.sources, hasLength(1));
    expect(resolved.linkedIdentities, card.linkedIdentities);
  });

  test('同名同年同片长的不同 IMDb 不共用会话、最近线路和画质证据', () {
    final a = seed.copyWith(imdb: 'tt1111111');
    final b = seed.copyWith(imdb: 'tt2222222');
    final first = index.observe(route());
    final second = index.observe(route(provider: 'two', url: 'https://media.example.org/second.mp4'));
    final third = index.observe(route(provider: 'third', url: 'https://media.example.org/third.mp4'));
    index.remember(live([first]).copyWith(imdb: a.imdb));
    index.remember(live([second]));
    for (final session in [true, false]) {
      expect(index.resolve(a, includeSession: session).sources, hasLength(2));
      expect(index.resolve(b, includeSession: session).sources, isEmpty);
    }
    expect(index.sampledGrades(b), isEmpty);
    index.remember(live([third]).copyWith(imdb: b.imdb));
    expect(index.resolve(b).sources.single.url, third.url);
    expect(index.resolve(a, includeSession: true).sources, isEmpty);
    index.clear();
    index.remember(live([index.observe(first)]));
    expect(index.resolve(a).imdb, a.imdb);
  });

  test('同名同年同片长精确取片在探测前排除不同 IMDb，缺编号仍按原规则匹配', () async {
    const rule = SourceRule(name: '测试站', url: 'https://search.example.org/catalog');
    final probes = <String>[];
    final catalog = await Catalog.open(
      p.absolute('content'),
      rememberOnline: false,
      fetch: (_, _) async => Uint8List.fromList(
        utf8.encode(
          jsonEncode({
            'code': 1,
            'list': [
              for (final (index, id) in ['tt1111111', 'tt2222222', ''].indexed)
                {
                  'vod_id': index + 1,
                  'vod_name': seed.title,
                  'vod_year': seed.year,
                  'vod_imdb_id': id,
                  'vod_duration': '100分钟',
                  'vod_play_url': 'https://media.example.org/$index.mp4',
                },
            ],
          }),
        ),
      ),
      probe: (source, _) async {
        probes.add(source.url);
        return source.copyWith(width: 1920, height: 1080, measured: true);
      },
    );
    final film = seed.copyWith(imdb: 'tt1111111');
    final results = await catalog.resolve(film, enabled: {rule.id}, custom: [rule]).toList();
    expect(probes, unorderedEquals(['https://media.example.org/0.mp4', 'https://media.example.org/2.mp4']));
    expect(results.map((update) => update.film?.imdb).nonNulls, [film.imdb, film.imdb]);
  });

  test('remember off still plays newly resolved movies, but no recent or sampled cards are populated', () {
    index.remember(live([index.observe(route())]));
    expect(index.recent(), hasLength(1));
    final epoch = index.epoch;
    remembering = false;
    index.clear();
    final late = index.observe(route(), epoch: epoch);
    index.remember(live([late]), epoch: epoch);
    expect(index.resolve(seed, includeSession: true).indexed, isTrue);

    final fresh = index.observe(route(measured: false), epoch: index.epoch);
    index.remember(live([fresh]), epoch: index.epoch);
    expect(index.resolve(seed, includeSession: true).sources.single.url, fresh.url);
    expect(index.resolve(seed).indexed, isTrue);
    expect(index.recent(), isEmpty);
    expect(index.sampledCards(), isEmpty);
    remembering = true;
    expect(index.recent(), isEmpty);
    expect(index.sampledCards(), isEmpty);
    expect(index.resolve(seed, includeSession: true).sources.single.url, fresh.url);
  });

  test('disabled sources, unobserved routes, cuts and remakes do not lend badges', () {
    final hd = index.observe(route());
    final uhd = index.observe(
      route(provider: 'third', url: 'https://media.example.org/full.mp4', width: 3840, height: 2160),
    );
    final unobserved = route(
      provider: 'two',
      url: 'https://media.example.org/unmeasured.mp4',
      width: 2560,
      height: 1440,
    );
    index.remember(live([hd, uhd, unobserved]));
    expect(verifiedGrades(index.resolve(seed)), [2160, 1080]);
    expect(index.sampledGrades(seed), [2160, 1080]);
    enabled.remove('third');
    expect(verifiedGrades(index.resolve(seed)), [1080]);
    expect(index.sampledGrades(seed), [1080]);
    expect(index.recent().single.sources.single.url, hd.url);
    expect(index.resolve(seed.copyWith(year: 2022)).indexed, isTrue);
    expect(index.resolve(seed.copyWith(durationSeconds: 3000)).indexed, isTrue);
    expect(index.resolve(seed.copyWith(id: 'unrelated', durationSeconds: 0)).indexed, isTrue);
    index.forget(hd.url);
    expect(index.current(live([hd, uhd])).indexed, isTrue);
    expect(index.recent(), isEmpty);
  });

  test('HLS tiers share only observed same-version rendition evidence with independent deadlines', () {
    const url = 'https://media.example.org/master.m3u8';
    final high = index.observe(
      route(url: url, width: 3840, height: 1608, revision: 'r1', measuredTiers: [2160]),
      targetHeight: 2160,
    );
    index.remember(live([high]));
    time = now.add(const Duration(seconds: 20));
    final mid = index.observe(
      route(url: url, width: 2560, height: 1440, revision: 'r1', measuredTiers: [1440]),
      targetHeight: 1440,
    );
    index.remember(live([mid]));
    expect(verifiedGrades(index.current(live([mid]))), [2160, 1440]);
    expect(verifiedGrades(index.resolve(seed)), [2160, 1440]);
    expect(verifiedGrades(index.current(live([mid.copyWith(durationSeconds: 6050)]))), [1440]);
    expect(verifiedGrades(index.current(live([mid.copyWith(provider: 'two')]))), isEmpty);
    expect(verifiedGrades(index.current(live([mid]).copyWith(year: 2022))), [1440]);
    final snapshot = index.resolve(seed);
    index.remember(snapshot);
    time = now.add(const Duration(seconds: 56));
    expect(verifiedGrades(index.current(snapshot)), [1440]);
    final next = index.observe(
      route(url: url, width: 1920, height: 1080, revision: 'r2', measuredTiers: [1080]),
      targetHeight: 1080,
    );
    index.remember(live([next]));
    expect(verifiedGrades(index.resolve(seed)), [1080]);
    index.forget(url);
    expect(verifiedGrades(index.current(live([next]))), isEmpty);
    expect(index.recent(), isEmpty);
  });

  test('saved snapshots do not serialize third-party signatures, relays, observations or torrent paths', () {
    final original = live([route(), route(provider: 'BT', url: 'http://127.0.0.1:8888/session')]).copyWith(
      poster: 'https://media.example.org/art.jpg?sign=do-not-save',
      subtitles: [const Caption(url: 'https://media.example.org/sub.vtt?token=private')],
      website: 'https://media.example.org/detail?token=private',
    );
    final snapshot = librarySnapshot(original);
    expect(snapshot.indexed, isTrue);
    expect(snapshot.sources, isEmpty);
    expect(snapshot.subtitles, isEmpty);
    final encoded = jsonEncode(snapshot);
    for (final secret in ['signature', 'do-not-save', 'private', '127.0.0.1', 'masterRevision']) {
      expect(encoded.contains(secret), isFalse);
    }
    final own = Film(
      id: 'personal:fixture',
      title: '本地视频',
      origin: 'Personal',
      personal: true,
      sources: [MovieSource(url: r'E:\films\a.mkv')],
    );
    expect(librarySnapshot(own).sources.single.url, r'E:\films\a.mkv');
    const privateAddress = 'http://192.168.0.15/movies/my.mp4?access=private';
    final private = own.copyWith(sources: [MovieSource(url: privateAddress)]);
    expect(librarySnapshot(private).sources.single.url, privateAddress);
    final torrent = own.copyWith(
      id: 'bt-file:fixture',
      sources: [MovieSource(url: r'E:\films\private.torrent', provider: 'BT')],
    );
    expect(librarySnapshot(torrent).sources, isEmpty);
  });

  test('catalog receives external live and sampled grades without showing unverified additions', () async {
    final catalog = await Catalog.open(p.absolute(p.join('.', 'content')), rememberOnline: false);
    final checked = live([index.observe(route())]);
    index.remember(checked);
    final unresolved = seed.copyWith(id: 'feature:unresolved', title: '未核实测试片');
    const liveScope = CatalogFilter(scope: '已核实');
    const shelf = CatalogFilter(scope: '典藏', tier: 1080);
    final additions = [checked, unresolved];
    expect(
      catalog.browse(filter: liveScope, additions: additions, enabled: enabled).single.identity,
      checked.identity,
    );
    expect(catalog.browse(filter: liveScope, additions: additions, enabled: {}), isEmpty);
    expect(
      catalog
          .browse(filter: shelf, additions: additions, enabled: enabled)
          .any((film) => film.identity == checked.identity),
      isTrue,
    );

    time = now.add(const Duration(minutes: 1));
    final samples = [...index.sampledCards(), unresolved];
    final known = catalog.browse(
      filter: shelf,
      additions: samples,
      enabled: enabled,
      observedGrades: index.sampledGrades,
    );
    expect(known.singleWhere((film) => film.identity == checked.identity).sources, isEmpty);
    expect(known.any((film) => film.identity == unresolved.identity), isFalse);
    expect(catalog.browse(filter: liveScope, additions: samples, enabled: enabled), isEmpty);
    enabled.remove('one');
    expect(
      catalog
          .browse(filter: shelf, additions: samples, enabled: enabled, observedGrades: index.sampledGrades)
          .any((film) => film.identity == checked.identity),
      isFalse,
    );
  });

  test('personal metadata never crosses addresses with history disabled', () {
    remembering = false;
    final personal = Film(
      id: 'personal:fixture',
      title: '个人电影',
      personal: true,
      origin: 'Personal',
      sources: [MovieSource(url: 'https://example.org/private.mp4')],
    );
    final measured = index.observe(
      personal.sources.single.copyWith(width: 1920, height: 1080, measured: true),
    );
    index.remember(personal.copyWith(sources: [measured]));
    expect(index.resolve(personal, includeSession: true).sources.single.knownSize, isTrue);
    expect(
      index
          .resolve(
            personal.copyWith(sources: [MovieSource(url: 'https://example.org/other.mp4')]),
            includeSession: true,
          )
          .sources
          .single
          .knownSize,
      isFalse,
    );
  });

  test('Catalog auto-memory can be disabled, cleared and blocked for an already running search', () async {
    final root = p.absolute(p.join('.', 'content'));
    const rule = SourceRule(name: '测试站', url: 'https://search.example.org/catalog');
    final ready = Completer<void>(), arrived = Completer<void>();
    var probes = 0;
    final catalog = await Catalog.open(
      root,
      rememberOnline: false,
      fetch: (_, _) async => Uint8List.fromList(
        utf8.encode(
          jsonEncode({
            'code': 1,
            'list': [
              {
                'vod_id': 1,
                'vod_name': '测试电影',
                'vod_year': 2021,
                'vod_duration': '100分钟',
                'vod_play_url': 'https://media.example.org/test.mp4',
              },
            ],
          }),
        ),
      ),
      probe: (source, _) async {
        probes++;
        if (probes == 2) {
          arrived.complete();
          await ready.future;
        }
        return source.copyWith(width: 1920, height: 1080, measured: true);
      },
    );
    final selected = {rule.id};
    Future<List<OnlineUpdate>> search() =>
        catalog.searchOnline('测试电影 2021', enabled: selected, custom: [rule]).toList();
    List<Film> recent() => catalog.browse(
      filter: const CatalogFilter(scope: '已核实'),
      enabled: selected,
    );
    expect((await search()).last.valid, 1);
    expect(recent(), isEmpty);
    catalog.setRememberOnline(true);
    catalog.clearOnlineObservations();
    final running = search();
    await arrived.future;
    catalog.clearOnlineObservations();
    ready.complete();
    expect((await running).last.valid, 1);
    expect(recent(), isEmpty);
    expect((await search()).last.valid, 1);
    expect(recent(), hasLength(1));
    expect(probes, 3);
    catalog.setRememberOnline(false);
    expect(recent(), isEmpty);
  });
}
