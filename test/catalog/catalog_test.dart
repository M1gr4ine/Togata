import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:togata/catalog/catalog.dart';
import 'package:togata/grade_index.dart';

void main() {
  final root = p.absolute(p.join('.', 'content'));
  late Catalog catalog;
  late BtCatalog bt;

  setUpAll(() async {
    catalog = await Catalog.load(root);
    bt = await catalog.loadBt();
  });

  test('精选和目录随普通站点选择展示', () async {
    expect(catalog.featured, hasLength(1562));
    expect(
      catalog.featured.every((film) => film.indexed && film.sources.isEmpty && film.poster.isNotEmpty),
      isTrue,
    );
    final vod = catalog.rules;
    expect(vod, hasLength(11));
    expect(vod.where((rule) => rule.recommended).map((rule) => rule.name), [
      '非凡资源',
      '魔都资源',
      '索尼资源',
      '闪电资源',
      '鸭鸭资源',
      '芒果资源',
    ]);
    expect(vod.where((rule) => rule.directoryOnly).map(catalog.directoryCount), [4752, 3067, 2713]);
    final cards = catalog.directoryCards();
    expect(cards, hasLength(10180));
    expect(cards.where((film) => film.poster.isNotEmpty), hasLength(10098));
    expect(cards.every((film) => film.indexed && film.sources.isEmpty), isTrue);
    expect(catalog.directoryCards(enabled: {}), isEmpty);
    final sony = vod.singleWhere((rule) => rule.name == '索尼资源');
    await catalog.prepareDirectory({sony.id});
    expect(catalog.directoryCards(enabled: {sony.id}), hasLength(4752));
    const all = CatalogFilter(scope: '全部');
    expect(catalog.browse(filter: all, enabled: {}), isEmpty);
    final directory = catalog.browse(filter: all, enabled: {sony.id});
    final shown = directory.map((film) => film.identity).toSet();
    expect(
      shown.containsAll(
        catalog
            .directoryCards(enabled: {sony.id})
            .where((film) => film.browseable)
            .map((film) => film.identity),
      ),
      isTrue,
    );
    expect(catalog.browse(filter: all).any((film) => film.title == '星际穿越'), isTrue);
  });

  test('同档保留推荐顺序，未知片长排在已知片长之后', () {
    final films = [
      Film(title: 'C', year: 2022, indexed: true),
      Film(title: 'B', year: 2021, durationSeconds: 7200, indexed: true),
      Film(title: 'D', year: 2020, durationSeconds: 4800, indexed: true),
      Film(title: 'A', year: 2021, durationSeconds: 5400, indexed: true),
    ];
    Iterable<String> titles(CatalogSort sort) => catalog
        .browse(
          filter: CatalogFilter(scope: '在线', sort: sort),
          additions: films,
          observedGrades: (film) => switch (film.title) {
            'C' => [720],
            'A' => [1080],
            _ => [2160, 1080],
          },
        )
        .map((film) => film.title);

    expect(titles(CatalogSort.recommended), ['C', 'B', 'D', 'A']);
    expect(titles(CatalogSort.quality), ['B', 'D', 'A', 'C']);
    expect(titles(CatalogSort.oldest), ['D', 'B', 'A', 'C']);
    expect(titles(CatalogSort.newest), ['C', 'B', 'A', 'D']);
    expect(titles(CatalogSort.title), ['A', 'B', 'C', 'D']);
    expect(titles(CatalogSort.shortest), ['D', 'A', 'B', 'C']);
    expect(titles(CatalogSort.longest), ['B', 'A', 'D', 'C']);
  });

  test('title, year and tested resolution drive results and routes', () {
    final offered = catalog.search('Interstellar 2014');
    expect(offered.first.title, '星际穿越');
    expect(catalog.search('Interstellar 2015'), isEmpty);
    expect(catalog.search('诺兰').any((film) => film.title == '星际穿越'), isTrue);
    expect(
      catalog.browse(
        filter: const CatalogFilter(scope: '精选', tier: 1080),
        enabled: {},
      ),
      isEmpty,
    );
    expect(catalog.browse(filter: const CatalogFilter(scope: '精选', tier: 1080)), isNotEmpty);
    expect(isSearchTerm(r'D:\private\a.mkv'), isFalse);
    expect(displayKey('Ｆｉｌｍ：𠮷'), 'film𠮷');
  });

  test('playback remembers a same-version timeline but not a different cut', () {
    expect(sameRendition(7200, 7207), isTrue);
    expect(sameRendition(7200, 7208), isFalse);
    expect(matchingTimeline(7200, 7204), isFalse);
    expect(resumeAt(170, 7200, 7207, saved: true), 165);
    expect(resumeAt(170, 7200, 7208, saved: true), 0);
    final current = Film(
      id: 'feature:test',
      title: '电影',
      year: 2024,
      durationSeconds: 7200,
      sources: [
        MovieSource(url: 'https://example.org/master.m3u8', width: 1280, height: 720, measured: true),
      ],
    );
    final incoming = current.copyWith(
      sources: [
        current.sources.single.copyWith(width: 3840, height: 2160),
        MovieSource(url: 'https://example.org/movie.mp4', width: 1920, height: 1080, measured: true),
      ],
    );
    expect(mergeDuringPlayback(current, incoming).sources.map((route) => route.tier), [720, 1080]);
    expect(Film.fromJson(current.toJson()).identity, current.identity);
    expect(Film.fromJson(current.toJson()).sources.first.tier, 720);
    expect(
      [
        for (var i = 0; i < 4; i++) Film.fromJson({'origin': i}).origin,
      ],
      ['Studio', 'Classics', 'Community', 'Personal'],
    );
  });

  test('BT counts, metadata, rating, providers and edition matching', () {
    expect(bt.titles, hasLength(32647));
    for (final (grade, total) in [(2160, 4847), (1440, 9), (1080, 31886), (720, 32316)]) {
      expect(bt.browse(BtFilter(tier: grade)), hasLength(total));
    }
    expect(bt.titles.where((title) => title.upgradeFrom > 0), hasLength(134));
    expect(bt.browse(const BtFilter(tier: 2160, russian: true)), hasLength(1248));
    expect(bt.browse(const BtFilter(tier: 720, upgrades: true)), isEmpty);
    final movies = bt.browse(
      const BtFilter(query: 'Dune Part Two 2024', tier: 2160, genre: '科幻', region: '美国'),
    );
    expect(movies.single.imdb, 'tt15239678');
    expect(bt.browse(const BtFilter(query: '02024')).any((title) => title.imdb == 'tt15239678'), isFalse);
    expect(bt.browse(const BtFilter(query: 'Dune Part Two 2021')), isEmpty);
    expect(bt.match(catalog.search('Dune Part Two 2024').first)?.imdb, 'tt15239678');
    final known = catalog.search('Oppenheimer 2023').first;
    final now = DateTime.utc(2026, 12, 24);
    final verified = bt.verifiedIndex(now: now);
    expect(verified.forFilm(known, now: now), isNotEmpty);
    expect(verified.forFilm(known, now: DateTime.utc(2027, 3)), isEmpty);
    expect(verified.plan(now: now).first.upgrade, isTrue);
  });

  test('BT parsing preserves labels without trusting unrelated hashes or comments', () async {
    final hash = 'A' * 40;
    final magnet = 'magnet:?xt=urn:btih:$hash';
    expect(cleanMagnet('$magnet&tr=http://192.168.1.2/&ws=file:///bad'), magnet);
    expect(
      btFingerprint('magnet:?xt=urn:btih:${'A' * 32}'),
      btFingerprint('magnet:?xt=urn:btih:${'0' * 40}'),
    );
    expect(btDirectoryHost('https://rutor.info.fake.org/torrent/5/title'), isEmpty);
    final root = {
      'data': {
        'movies': [
          {
            'title': 'Sample',
            'year': 2024,
            'imdb_code': 'tt1234567',
            'runtime': 125,
            'torrents': [
              {'quality': '2160p', 'hash': hash, 'url': 'https://yts.pw/torrent/download/$hash', 'seeds': 23},
              {
                'quality': '1440p',
                'hash': 'B' * 40,
                'url': 'https://yts.pw/torrent/download/$hash',
                'seeds': 45,
              },
            ],
          },
        ],
      },
    };
    final bytes = Uint8List.fromList(utf8.encode(jsonEncode(root)));
    final options = parseYts(bytes, imdb: 'tt1234567', year: 2024, seconds: 7500);
    expect(options.map((option) => option.hasManifest), [true, false]);
    expect(parseYts(bytes, imdb: 'tt1234567', year: 2024, seconds: 5000), isEmpty);
    final rutor =
        '<tr class="tum"><td><a href="$magnet&amp;tr=bad">m</a><a href="/torrent/123/test">Sample (2024) 1440p [4K]</a></td>'
        '<td>10.3&nbsp;GB</td><td><span class="green">&nbsp;23</span></td></tr>';
    expect(parseRutor(rutor, 'Sample', 2024).single.quality, '1440p');
    expect(parseRutor(rutor, 'Sample', 2023), isEmpty);
    final listing = BtListing(
      title: 'Sample',
      originalTitle: 'Sample',
      imdb: 'tt1234567',
      year: 2024,
      durationSeconds: 7500,
      provider: 'YTS',
      url: 'https://movies-api.accel.li/api/v2/list_movies.json?query_term=tt1234567',
      quality: '2160p',
    );
    final measurement = BtMeasurement.observe(
      listing,
      options.first,
      width: 3840,
      height: 1608,
      seconds: 7500,
    )!;
    expect(measurement.matches(options.first), isTrue);
    expect(measurement.matches(options.last), isFalse);
    expect(BtMeasurement.observe(listing, options.first, width: 1920, height: 1080, seconds: 7500), isNull);
  });

  test('playlist and provider import preserve safe metadata, never query a local path', () {
    final playlist = importPlaylist(
      '#EXTM3U\n#EXTINF:0,首片\nhttps://example.org/movie.mp4\nhttps://127.0.0.1/private.mkv',
    );
    expect(playlist.single.title, '首片');
    expect(playlist.single.personal, isTrue);
    expect(() => importPlaylist('#EXTM3U\n#EXT-X-VERSION:3\nmovie.ts'), throwsFormatException);
    expect(
      importRules(
        '{"sites":[{"name":"电影站","api":"https://example.org/api"},'
        '{"name":"同站","url":"https://example.org/api"},{"name":"私有站","url":"https://172.16.1.2/api"}]}',
      ).single.name,
      '电影站',
    );
  });

  test('local movie import checks the file and records its location', () {
    final directory = Directory.systemTemp.createTempSync('togata-import-test-');
    try {
      final local = File(p.join(directory.path, 'example.mp4'))..writeAsBytesSync([1]);
      final imported = importMovie(local.path);
      expect(imported.title, 'example');
      expect(imported.sources.single.url, local.path);
      expect(imported.sources.single.local, isTrue);
      expect(() => importMovie(p.join(directory.path, 'missing.mp4')), throwsFormatException);
    } finally {
      directory.deleteSync(recursive: true);
    }
  });

  test('远程视频和片单拒绝非公网 HTTPS、凭据和未核验的播放清单，保留签名网址', () {
    const video = 'https://media.example.org/play?id=1';
    const unsafe = [
      'http://media.example.org/video.mp4',
      'https://127.0.0.1/video.mp4',
      'https://10.1.2.3/video.m3u8',
      'https://[::1]/video.mp4',
      'https://home.lan/video.mp4',
      'https://user@media.example.org/video.mp4',
      'https://media.example.org:8000/video.mp4',
      'https://media.example.org/video.mpd',
      'https://media.example.org/other.m3u',
      'https://media.example.org/other.js',
    ];
    for (final url in unsafe) {
      expect(() => importMovie(url), throwsFormatException, reason: url);
      expect(isProviderMedia(url), isFalse, reason: url);
    }
    for (final data in [
      [...unsafe, video].join('\n'),
      jsonEncode([
        for (final url in [...unsafe, video]) {'url': url},
      ]),
    ]) {
      expect(importPlaylist(data).single.sources.single.url, video);
    }
    expect(isProviderMedia('https://media.example.org/video.m3u8?id=2'), isTrue);
  });

  test('打开本地片单只接受目录内相对视频路径，拒绝跨目录、符号链接和网络共享', () {
    final root = Directory.systemTemp.createTempSync('togata-playlist-');
    addTearDown(() => root.deleteSync(recursive: true));
    final folder = Directory(p.join(root.path, 'playlist'))..createSync();
    final inside = Directory(p.join(folder.path, 'video'))..createSync();
    final outside = Directory(p.join(root.path, 'outside'))..createSync();
    final local = File(p.join(inside.path, 'film.mkv'))..writeAsBytesSync([1]);
    final other = File(p.join(outside.path, 'other.mp4'))..writeAsBytesSync([1]);
    if (Platform.isWindows) {
      // An NTFS junction needs no developer mode or symlink privilege.
      final result = Process.runSync('powershell.exe', [
        '-NoProfile',
        '-NonInteractive',
        '-Command',
        "New-Item -ItemType Junction -Path linked -Target (Resolve-Path '../outside').Path -ErrorAction Stop",
      ], workingDirectory: folder.path);
      expect(result.exitCode, 0, reason: result.stderr);
    } else {
      Link(p.join(folder.path, 'linked')).createSync(outside.path);
    }
    File(p.join(folder.path, '.hidden.mp4')).writeAsBytesSync([1]);
    final list = [
      '#EXTM3U',
      '#EXTINF:0,影片',
      './video/film.mkv',
      '../outside/other.mp4',
      r'..\outside\other.mp4',
      other.path,
      other.uri.toString(),
      'linked/other.mp4',
      '.hidden.mp4',
      r'\\server\share\other.mp4',
      '//server/share/other.mp4',
    ].join('\n');
    expect(importPlaylist(list), isEmpty);
    final film = importPlaylist(list, basePath: folder.path).single;
    expect(film.title, '影片');
    expect(film.sources.single.url, local.path);
  });

  test('online results require exact year, measured resolution and full version', () async {
    final requests = <Uri>[];
    final probes = <String>[];
    const rule = SourceRule(name: '测试片源', url: 'https://sources.example.org/api', featureOnly: true);
    final online = await Catalog.load(
      root,
      fetch: (uri, _) async {
        requests.add(uri);
        return Uint8List.fromList(
          utf8.encode(
            jsonEncode({
              'code': 1,
              'list': [
                {
                  'vod_id': 1,
                  'vod_name': '小城之春（1080P）',
                  'vod_year': 1948,
                  'vod_duration': '93分钟',
                  'vod_play_from': '1080p',
                  'vod_play_url': '正片\$https://example.org/right.m3u8?auth=2\$3',
                },
                {
                  'vod_id': 2,
                  'vod_name': '小城之春',
                  'vod_year': 2002,
                  'vod_duration': '116分钟',
                  'vod_play_url': 'https://example.org/remake.mp4',
                },
                {
                  'vod_id': 3,
                  'vod_name': '小城之春',
                  'vod_year': 1948,
                  'vod_remarks': '抢先版',
                  'vod_play_url': 'https://example.org/early.mp4',
                },
                {
                  'vod_id': 4,
                  'vod_name': '小城之春',
                  'vod_year': 1948,
                  'vod_duration': '59分钟',
                  'vod_play_url': 'https://example.org/short.mp4',
                },
              ],
            }),
          ),
        );
      },
      probe: (route, target) async {
        probes.add(route.url);
        return route.copyWith(
          width: 1920,
          height: 804,
          measured: true,
          durationSeconds: 5578,
          targetHeight: target,
        );
      },
    );
    final opts = {rule.id};
    final events = await online
        .searchOnline('小城之春 1948', enabled: opts, custom: [rule], targetHeight: 1080)
        .toList();
    expect(events.where((event) => event.film != null).single.film!.sources.single.verified, isTrue);
    expect(events.last.valid, 1);
    expect(probes.single, 'https://example.org/right.m3u8?auth=2\$3');
    expect(requests.single.queryParameters['wd'], '小城之春');
    expect(
      await online.searchOnline(r'C:\Private\test.mkv', enabled: opts, custom: [rule]).toList(),
      isEmpty,
    );
    expect(requests, hasLength(1));
  });

  test('自定义片源从自己目录抽样，标称 4K 和短片不记成实测长片', () async {
    const rule = SourceRule(name: '自建', url: 'https://vod.example.org/api');
    final enabled = {rule.id};
    final index = GradeIndex(activeSources: (f) => f.sources, rememberEnabled: () => true);
    final targets = <int>[];
    final online = await Catalog.load(
      root,
      fetch: (uri, _) async {
        expect(uri.host, 'vod.example.org');
        return Uint8List.fromList(
          utf8.encode(
            jsonEncode({
              'class': [
                {'type_id': 1, 'type_name': '剧情片'},
              ],
              'list': [
                for (final minutes in [93, 48])
                  {
                    'vod_id': minutes,
                    'vod_name': '测试电影$minutes',
                    'vod_year': 2022,
                    'vod_duration': '$minutes分钟',
                    'vod_play_url': 'https://video.example.org/$minutes.m3u8',
                  },
              ],
            }),
          ),
        );
      },
      probe: (route, target) async {
        targets.add(target);
        final seconds = route.url.contains('/93.') ? 5580 : 2880;
        return index.observe(
          route.copyWith(
            width: 3840,
            height: 2160,
            measured: true,
            verified: true,
            durationSeconds: seconds,
            targetHeight: target,
          ),
          targetHeight: target,
        );
      },
    );
    final done = await index
        .survey(online, enabled, [rule], automatic: (client: online.newOnlineClient(), active: () => true))
        .last;
    expect(done.checked, 2);
    expect(done.matched, 1);
    expect(targets, [2160, 2160]);
    final sample = index.sampledCards().single;
    expect(sample.title, '测试电影93');
    expect(index.sampledGrades(sample), [2160]);
  });
}
