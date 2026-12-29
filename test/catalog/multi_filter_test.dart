import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:togata/catalog/browse_options.dart' as options;
import 'package:togata/catalog/catalog.dart';

void main() {
  final root = p.absolute('content');
  late Catalog catalog;
  late BtCatalog bt;

  setUpAll(() async {
    catalog = await Catalog.load(root);
    bt = await catalog.loadBt();
  });

  test('可追加、取消和清空同组条件，原有选择保持独立', () {
    Set<String> toggle(Set<String> values, String pick) => options.toggleSelection(values, pick, '全部类型');
    final one = toggle({}, '喜剧');
    final two = toggle(one, '动画');
    final three = toggle(two, '悬疑');
    expect(options.selectionLabel(one, '全部类型'), '喜剧');
    expect(options.selectionLabel(two, '全部类型'), '喜剧、动画');
    expect(options.selectionLabel(three, '全部类型'), '喜剧 +2');
    expect(toggle(three, '动画'), {'喜剧', '悬疑'});
    expect(toggle(three, '全部类型'), isEmpty);
    expect(options.selectionLabel(toggle(one, '喜剧'), '全部类型'), '全部类型');
  });

  test('电影类型、地区、年代、画质组内取并集，组间取交集，不重复列出重叠条目', () {
    final films = [
      Film(indexed: true, title: '甲', year: 2015, genres: ['喜剧', '科幻'], region: '美国'),
      Film(indexed: true, title: '乙', year: 2024, genres: ['科幻'], region: '日本'),
      Film(indexed: true, title: '丙', year: 2024, genres: ['科幻'], region: '法国'),
      Film(indexed: true, title: '丁', year: 2008, genres: ['喜剧'], region: '美国'),
      Film(indexed: true, title: '戊', year: 2021, genres: ['剧情'], region: '日本'),
      Film(indexed: true, title: '己', year: 2022, genres: ['科幻'], region: '美国'),
    ];
    final found = catalog.browse(
      filter: const CatalogFilter(
        scope: '在线',
        genres: {'喜剧', '科幻'},
        regions: {'美国', '日本'},
        periods: {'2010 年代', '2020 年代'},
        tiers: {720, 2160},
      ),
      additions: films,
      observedGrades: (film) => switch (film.title) {
        '乙' => [2160],
        '己' => [1080],
        _ => [720],
      },
    );
    expect(found.map((film) => film.title), ['甲', '乙']);
  });

  test('普通和 BT 电视剧允许地区分类与国家混选，继续按类型和剧名筛选', () {
    const filter = CatalogFilter(scope: '电视剧', genres: {'悬疑', '古装'}, regions: {'国产剧', '英国'});
    for (final films in [
      catalog.browse(filter: filter),
      catalog.browseBtSeries(bt, filter: filter, matchedOnly: false),
    ]) {
      expect(films.map((film) => film.title), contains('琅琊榜'));
      expect(films.any((film) => film.title.contains('神探夏洛克')), isTrue);
      expect(
        films.every(
          (film) =>
              (film.genres.first == '国产剧' || film.region.contains('英国')) &&
              (genreMatches(film.genres, '悬疑') || genreMatches(film.genres, '古装')),
        ),
        isTrue,
      );
    }
    expect(catalog.search('神探夏洛克', filter: filter), isNotEmpty);
  });

  test('评分分段包含下限，未知评分单列，降序时同分及无分保持原顺序', () {
    expect(bt.ratings, same(catalog.ratings));
    final scores = ImdbRatings.fromScores({
      'tt1000001': 8.0,
      'tt1000002': 9.0,
      'tt1000003': 8.0,
      'tt1000004': 7.0,
      'tt1000005': 6.0,
      'tt1000006': 5.9,
    });
    final films = [for (var i = 0; i <= 7; i++) Film(title: '电影$i', year: 2024, imdb: 'tt100000$i')];
    final bands = [6, 2, 1, 2, 3, 4, 5, 6];
    for (var i = 1; i < options.ratings.length; i++) {
      final matches = CatalogFilter(ratings: {options.ratings[i]}).metadataPredicate(scores);
      expect(films.where(matches), [
        for (final (j, film) in films.indexed)
          if (bands[j] == i) film,
      ]);
    }
    final matches = const BtFilter(ratings: {'8–9 分', '暂无评分'}).metadataPredicate(scores);
    expect(films.where(matches), [films[0], films[1], films[3], films[7]]);
    final sorted = CatalogSort.imdb.order(films, ratings: scores, qualityOf: (_) => 0);
    expect(sorted, [
      for (final i in [2, 1, 3, 4, 5, 6, 0, 7]) films[i],
    ]);
  });

  test('BT 目录和线路列表都按所选画质过滤，2021 年起可与较早年代并选', () {
    const filter = BtFilter(
      tiers: {1440, 2160},
      periods: {'2010 年代', '2021 年起'},
      genres: {'科幻', '剧情'},
      russian: true,
    );
    final expected = bt.titles.where(
      (title) =>
          (title.includes(1440, russian: true) || title.includes(2160, russian: true)) &&
          (title.year >= 2021 || title.year >= 2010 && title.year < 2020) &&
          (genreMatches(title.genres, '科幻') || genreMatches(title.genres, '剧情')),
    );
    final actual = bt.browse(filter);
    expect(actual, isNotEmpty);
    expect(actual, orderedEquals(expected));
    final title = actual.first;
    expect(filter.allows(title, 1080), isFalse);
    expect(filter.allows(title, 1440), isTrue);
    expect(filter.allows(title, 2160), isTrue);
    expect(title.listings.where((listing) => filter.includes(title, listing)), isNotEmpty);
    for (final row in title.listings) {
      expect(filter.includes(title, row), row.provider != 'YTS' && (row.has(1440) || row.has(2160)));
    }
  });

  test('实测和标称取并集，过期与撤销只影响实测，同档保持目录顺序', () {
    final time = DateTime.utc(2026, 12, 24);
    final index = bt.verifiedIndex(now: time);
    final checks = index.records;
    expect(checks.length, greaterThan(1));
    final firstExpiry = checks
        .map((row) => row.checkedAt)
        .reduce((a, b) => a.isBefore(b) ? a : b)
        .add(const Duration(days: 30));
    final blocked = {checks.last.fingerprint};
    for (final at in [time, firstExpiry, time.add(const Duration(days: 30))]) {
      for (final measured in [
        <int>{},
        {checks.first.tier},
        {720, 1080},
      ]) {
        final eligible = {
          for (final row in checks)
            if (!blocked.contains(row.fingerprint) &&
                at.difference(row.checkedAt) < const Duration(days: 30) &&
                (measured.isEmpty || measured.contains(row.tier)))
              row.url: row.tier,
        };
        for (final advertised in [
          <int>{},
          {1440, 2160},
        ]) {
          final ranks = <int, List<BtTitle>>{};
          for (final title in bt.titles) {
            final grades = [
              for (final listing in title.listings) ...[
                if (eligible[listing.url] case final tier?) tier,
                ...advertised.where(listing.has),
              ],
            ];
            if (grades.isEmpty) continue;
            final highest = grades.reduce((a, b) => a > b ? a : b);
            ranks.putIfAbsent(highest, () => []).add(title);
          }
          final expected = (ranks.keys.toList()..sort((a, b) => b - a)).expand((grade) => ranks[grade]!);
          final found = bt.browseMeasured(
            BtFilter(tiers: advertised, sort: CatalogSort.quality),
            index,
            measuredTiers: measured,
            blocked: blocked,
            now: at,
          );
          expect(found, orderedEquals(expected), reason: '$at, measured=$measured, advertised=$advertised');
        }
      }
    }
  });

  test('在线类型切换复用进行中的同页请求，取消过期类型，单站失败不影响其他类型', () async {
    const rule = SourceRule(name: '示例', url: 'https://catalog.example.org/api');
    final started = Completer<void>();
    final release = Completer<void>();
    final requested = <String>[];
    Uint8List json(Object value) => Uint8List.fromList(utf8.encode(jsonEncode(value)));
    final online = await Catalog.open(
      root,
      fetch: (uri, limit) async {
        final type = uri.queryParameters['t'];
        if (type == null) {
          return json({
            'class': [
              {'type_id': 1, 'type_name': '动作片'},
              {'type_id': 2, 'type_name': '剧情片'},
              {'type_id': 3, 'type_name': '喜剧片'},
            ],
          });
        }
        requested.add('$type/${uri.queryParameters['pg']}');
        if (type == '1') {
          if (!started.isCompleted) started.complete();
          await release.future;
        }
        if (type == '3') throw const FormatException('模拟该类型不可用');
        return json({
          'code': 1,
          'pagecount': type == '1' ? 4 : 8,
          'list': [
            {
              'vod_id': type,
              'vod_name': '风起山谷',
              'vod_year': '2024',
              'vod_duration': '90分钟',
              'vod_play_url': 'https://media.example.org/$type.mp4',
            },
          ],
        });
      },
    );
    Stream<FeedPage> feed(Set<String> values) =>
        online.feedGenres(values, 2, enabled: {rule.id}, custom: [rule]);
    final first = feed({'动作', '喜剧'}).listen((_) => fail('已取消的订阅不应返回结果'));
    await started.future;
    await first.cancel();
    final next = feed({'动作', '剧情'}).toList();
    release.complete();
    final pages = await next;
    expect(requested, ['1/2', '2/2']);
    expect(pages.map((page) => page.genre), ['动作', '剧情']);
    expect(pages.map((page) => page.pages), [4, 8]);
    expect(pages.map((page) => page.films.single.genres.first), ['动作', '剧情']);
    expect(mergeFilms(pages.expand((page) => page.films)), hasLength(1));
    final partial = await feed({'喜剧', '动作'}).toList();
    expect(partial.first.issue, isNotNull);
    expect(partial.last.films, isNotEmpty);
    expect(requested, ['1/2', '2/2', '3/2']);
  });
}
