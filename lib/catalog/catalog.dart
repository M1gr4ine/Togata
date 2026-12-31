import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:path/path.dart' as p;

import 'bt.dart';
import 'imdb_ratings.dart';
import 'imports.dart';
import 'models.dart';
import 'online.dart';
import 'quality.dart';

export 'bt.dart';
export 'imdb_ratings.dart';
export 'imports.dart';
export 'models.dart';
export 'online.dart' show CatalogArrivals, CatalogFetch, MediaProbe, OnlineUpdate, FeedPage;
export 'quality.dart';
export 'web.dart';

/// 按固定的洗牌顺序整批轮换，到末尾后从头补齐。
Iterable<Film> rotateRecommendations(List<Film> films, int batch, int size) {
  if (films.length <= size) return films;
  final start = batch * size % films.length;
  return films.skip(start).followedBy(films.take(start));
}

enum CatalogSort {
  recommended,
  newest,
  oldest,
  title,
  quality,
  shortest,
  longest,
  imdb,
  douban;

  List<T> order<T extends CatalogItem>(
    List<T> items, {
    required int Function(T) qualityOf,
    ImdbRatings? ratings,
  }) {
    // Compute each key once. Equal keys keep the catalogue's recommendation order.
    List<T> by<K extends Comparable<K>>(K Function(T) key) {
      final ranked = items.indexed.map((row) => (row.$1, key(row.$2))).toList()
        ..sort((a, b) {
          final order = a.$2.compareTo(b.$2);
          return order != 0 ? order : a.$1.compareTo(b.$1);
        });
      return [for (final (index, _) in ranked) items[index]];
    }

    return switch (this) {
      recommended => items,
      newest => by((item) => -item.year),
      oldest => by((item) => item.year),
      title => by((item) => item.title),
      quality => by((item) => -qualityOf(item)),
      shortest => by<num>((item) => item.durationSeconds > 0 ? item.durationSeconds : double.infinity),
      longest => by((item) => -item.durationSeconds),
      imdb => by((item) => -(ratings?.score(item) ?? -1.0)),
      douban => by((item) => -(ratings?.doubanScore(item) ?? -1.0)),
    };
  }
}

const imdbRatingBands = ['不限评分', '9 分及以上', '8–9 分', '7–8 分', '6–7 分', '低于 6 分', '暂无评分'];

String _ratingBand(double? rating) => switch (rating) {
  null => imdbRatingBands.last,
  >= 9 => imdbRatingBands[1],
  >= 8 => imdbRatingBands[2],
  >= 7 => imdbRatingBands[3],
  >= 6 => imdbRatingBands[4],
  _ => imdbRatingBands[5],
};

/// Movie, series and BT catalogues share the same facets. A single selection
/// from an existing caller and a set of selections form one group.
abstract base class BrowseFilter {
  const BrowseFilter({
    this.query = '',
    this.genre = '',
    this.region = '',
    this.year = 0,
    this.tier = 0,
    this.sort = CatalogSort.recommended,
    this.period = '',
    this.genres = const {},
    this.regions = const {},
    this.periods = const {},
    this.ratings = const {},
    this.doubanRatings = const {},
    this.tiers = const {},
  });

  final String query, genre, region, period;
  final Set<String> genres, regions, periods, ratings, doubanRatings;
  final Set<int> tiers;
  final int year, tier;
  final CatalogSort sort;

  bool get hasTier => (tier != 0 || tiers.isNotEmpty) && !tiers.contains(0);

  bool acceptsTier(int candidate) => !hasTier || tier != 0 && tier == candidate || tiers.contains(candidate);

  bool Function(CatalogItem) metadataPredicate(ImdbRatings scores, {bool requireKnownRegion = false}) {
    Set<String> choices(String single, Set<String> many) {
      if (many.any(_allLabels.contains)) return const {};
      return _allLabels.contains(single) ? many : {...many, single};
    }

    final types = choices(genre, genres);
    final areas = choices(region, regions);
    final shows = areas.where(seriesCategories.containsValue).toSet();
    final countries = areas.difference(shows);
    final dates = choices(period, periods);
    final currentYear = dates.contains('近两年') ? DateTime.now().year : null;
    final anyScore = ratings.isEmpty || ratings.contains(imdbRatingBands.first);
    final anyDouban = doubanRatings.isEmpty || doubanRatings.contains(imdbRatingBands.first);
    return (item) =>
        (year == 0 || item.year == year) &&
        (dates.isEmpty || dates.any((value) => periodMatches(item.year, value, currentYear: currentYear))) &&
        (types.isEmpty || types.any((value) => genreMatches(item.genres, value))) &&
        (areas.isEmpty ||
            item is Film && item.isSeries && shows.contains(item.genres.firstOrNull) ||
            (!requireKnownRegion || item.region.isNotEmpty) &&
                countries.any((value) => regionMatches(item.region, value))) &&
        (anyScore || ratings.contains(_ratingBand(scores.score(item)))) &&
        (anyDouban || doubanRatings.contains(_ratingBand(scores.doubanScore(item))));
  }
}

final class CatalogFilter extends BrowseFilter {
  const CatalogFilter({
    this.scope = '',
    super.query,
    super.genre,
    super.region,
    super.year,
    super.tier,
    super.sort,
    super.period,
    super.genres,
    super.regions,
    super.periods,
    super.ratings,
    super.doubanRatings,
    super.tiers,
  });

  final String scope;
}

const _allLabels = {'', '全部', '全部类型', '不限地区', '不限年代'};

bool regionMatches(String value, String filter) {
  if (_allLabels.contains(filter)) return true;
  const regions = {
    '华语': ['中国', '大陆', '内地', '香港', '台湾', '澳门', '华语'],
    '欧美': [
      '美国',
      '加拿大',
      '英国',
      '法国',
      '意大利',
      '西班牙',
      '德国',
      '欧洲',
      '欧美',
      '瑞典',
      '荷兰',
      '爱尔兰',
      '俄罗斯',
      '丹麦',
      '挪威',
      '比利时',
      '波兰',
      '保加利亚',
      '澳大利亚',
      '新西兰',
    ],
    '日韩': ['日本', '韩国', '日韩'],
  };
  if (filter == '其他') return !regions.values.expand((value) => value).any(value.contains);
  return (regions[filter] ?? [filter]).any(value.contains);
}

bool periodMatches(int year, String filter, {int? currentYear}) {
  final now = filter == '近两年' ? currentYear ?? DateTime.now().year : 0;
  return switch (filter) {
    '' || '全部' || '不限年代' => true,
    '近两年' => year >= now - 1 && year <= now,
    '2020 年代' => year >= 2020 && year < 2030,
    '2010 年代' => year >= 2010 && year < 2020,
    '2000 年代' => year >= 2000 && year < 2010,
    '90 年代' => year >= 1990 && year < 2000,
    '2021 年起' => year >= 2021,
    '更早' => year > 0 && year < 1990,
    _ => false,
  };
}

bool genreMatches(List<String> genres, String filter) =>
    _allLabels.contains(filter) || genres.any((genre) => genre.contains(filter));

final class Catalog {
  Catalog._(this.contentRoot, _Ordinary data, CatalogFetch? fetch, MediaProbe? probe, bool rememberOnline)
    : rules = data.rules,
      featured = data.featured,
      _samples = data.samples,
      _featuredPostings = data.featuredPostings,
      _fetch = fetch,
      _probe = probe,
      _rememberOnline = rememberOnline {
    _online = newOnlineClient();
  }

  final String contentRoot;
  final ratings = ImdbRatings();
  final List<SourceRule> rules;
  late final _directoryOnly = {
    for (final rule in rules.where((rule) => rule.directoryOnly)) ...[rule.id, rule.url],
  };
  final List<Film> featured;
  List<Film> get films => featured;
  final _sites = <String, SiteRows>{};
  SeriesDirectory _series = SeriesDirectory([], []);
  final List<JsonMap> _samples;
  final CatalogFetch? _fetch;
  final MediaProbe? _probe;
  late final arrivals = CatalogArrivals(
    _fetch,
    enabledRules,
    featured,
    onRefresh: ratings.onArrivals,
    onStop: ratings.stopAutomatic,
  );
  late OnlineCatalog _online;
  bool _rememberOnline;
  int _rememberEpoch = 0;
  final _FilmIndex _featuredPostings;
  final _recent = <String, (Film, DateTime)>{};
  final _directories = <String, _FilmIndex>{};
  final _sampled = <String, Map<String, Set<int>>>{};
  Future<BtCatalog>? _bt;
  BtCatalog? _btDirectory;
  Future<void>? _siteRead;
  bool _sitesIndexed = false;

  bool get sitesIndexed => _sitesIndexed;

  static Future<Catalog> open(
    String contentRoot, {
    CatalogFetch? fetch,
    MediaProbe? probe,
    bool rememberOnline = true,
  }) async {
    final data = await _openCatalog(contentRoot);
    return Catalog._(contentRoot, data, fetch, probe, rememberOnline);
  }

  static Future<Catalog> load(
    String contentRoot, {
    CatalogFetch? fetch,
    MediaProbe? probe,
    bool rememberOnline = true,
  }) async {
    final catalog = await open(contentRoot, fetch: fetch, probe: probe, rememberOnline: rememberOnline);
    await catalog.indexSites();
    return catalog;
  }

  OnlineCatalog newOnlineClient({CatalogFetch? fetch, MediaProbe? probe}) => OnlineCatalog(
    fetch ?? _fetch,
    probe ?? _probe,
    _sites,
    () => _hydrateSites(null),
    arrivals,
    () => _series,
    _onlineNames,
  );

  Map<(String, int), String> _onlineNames(String query, Film? exact) {
    final directory = _btDirectory;
    if (directory == null) return const {};
    if (exact == null) {
      return directory
          .linkedNames(TitleQuery(splitTitle(query).title))
          .map((key, title) => MapEntry(key, title.imdb));
    }
    // Only explicit, same-year catalogue links may supply a second site ID
    // for a selected card. Never use a typo match to resolve a movie.
    if (exact.linkedIdentities.isEmpty) return const {};
    final title = directory.directoryMatch(exact);
    if (title == null) return const {};
    return {
      for (final name in title.directoryNames)
        if (exact.linkedIdentities.contains('$name:${exact.year}')) (name, exact.year): title.imdb,
    };
  }

  void setRememberOnline(bool enabled) {
    if (enabled == _rememberOnline) return;
    _rememberOnline = enabled;
    if (!enabled) clearOnlineObservations();
  }

  void clearOnlineObservations() {
    _rememberEpoch++;
    _recent.clear();
    _online = newOnlineClient();
  }

  Future<void> indexSites({Set<String>? enabled}) async {
    await _hydrateSites(enabled);
    await _prepareSelection(enabled);
  }

  Future<void> _hydrateSites(Set<String>? enabled) {
    if (_sitesIndexed) return Future.value();
    return _siteRead ??= _indexCatalogSites(contentRoot, rules, enabledRules(enabled))
        .then((data) {
          _sites.addAll(data.sites);
          _series = data.series;
          _directories[data.key] = data.directory;
          _sitesIndexed = true;
        })
        .whenComplete(() {
          _siteRead = null;
        });
  }

  Future<BtCatalog> loadBt() async {
    await _hydrateSites(null);
    return _bt ??= BtCatalog.load(contentRoot, library: featured, fetch: _fetch, ratings: ratings)
        .then((directory) => _btDirectory = directory)
        .onError((Object error, StackTrace stack) {
          _bt = null;
          Error.throwWithStackTrace(error, stack);
        });
  }

  Set<String> get recommended => rules.where((rule) => rule.recommended).map((rule) => rule.id).toSet();

  List<SourceRule> enabledRules(Set<String>? enabled, {List<SourceRule> custom = const []}) {
    final wanted = enabled ?? recommended;
    final seen = <String>{};
    return [...rules, ...custom]
        .where((rule) => (wanted.contains(rule.id) || wanted.contains(rule.url)) && seen.add(rule.id))
        .take(siteLimit)
        .toList();
  }

  int directoryCount(SourceRule rule) => _sites[rule.url]?.rows.length ?? 0;

  Iterable<String> get bundledCoverUrls sync* {
    yield* _series.covers;
    for (final film in featured) {
      yield film.poster;
      yield film.backdrop;
    }
    for (final site in _sites.values) {
      for (final row in site.rows) {
        if (row.poster.isNotEmpty) yield row.poster;
      }
    }
  }

  bool allowsCover(String url, {Set<String>? enabled}) => coversAllowed(url, enabledRules(enabled));

  List<Film> directoryCards({Set<String>? enabled}) => _directoryPostings(enabled).entries;

  bool hasSeries(Set<String> enabled) => _series.available(enabled);

  Iterable<Film> seriesCards(Set<String> enabled) => _series.cards(TitleQuery(''), enabled);

  Film? continuingSeries(Film episode, {required bool finished}) =>
      _series.continuingSeries(episode, finished: finished);

  List<Film> browseBtSeries(
    BtCatalog bt, {
    CatalogFilter filter = const CatalogFilter(),
    bool matchedOnly = true,
  }) => _select(
    filter.query,
    filter,
    const [],
    null,
    search: false,
    btSeries: (key) => matchedOnly ? _series.btCards(key).where(bt.hasSeriesRef) : _series.btCards(key),
  );

  List<Film> btEpisodesOf(Film series) => _series.btEpisodes(series);

  List<Film> episodesOf(Film series, {Set<String>? enabled}) =>
      _series.episodesOf(series, enabled ?? recommended);

  Future<List<Film>> refreshEpisodes(Film series, {Set<String>? enabled}) =>
      _online.refreshEpisodes(series, enabledRules(enabled));

  _FilmIndex _directoryPostings(Set<String>? enabled) {
    final rules = enabledRules(enabled).where((rule) => _sites.containsKey(rule.url)).toList();
    final key = rules.map((rule) => rule.id).join('|');
    return _directories.putIfAbsent(key, () => _FilmIndex(_directoryCards(rules, _sites, featured)));
  }

  Future<void> prepareDirectory(Set<String>? enabled) => indexSites(enabled: enabled);

  Future<void> _prepareSelection(Set<String>? enabled) async {
    final rules = enabledRules(enabled).where((rule) => _sites.containsKey(rule.url)).toList();
    final key = rules.map((rule) => rule.id).join('|');
    if (_directories.containsKey(key)) return;
    final sites = {for (final rule in rules) rule.url: _sites[rule.url]!};
    final curated = featured;
    final cards = await _prepareDirectory(rules, sites, curated);
    _directories.putIfAbsent(key, () => cards);
  }

  Iterable<MovieSource> activeSources(Film film, {Set<String>? enabled}) {
    final wanted = enabled ?? recommended;
    return film.sources.where(
      (route) => switch (route.provider) {
        '' || 'BT' => true,
        _ => wanted.contains(route.provider),
      },
    );
  }

  List<MovieSource> routes(
    Film film, {
    int preferredTier = 1080,
    bool locked = false,
    Set<String>? enabled,
    int Function(String)? warmPriority,
  }) {
    final active = activeSources(
      film,
      enabled: enabled,
    ).where((route) => !film.indexed || route.provider == 'BT');
    return rankSources(active, preferredTier: preferredTier, warmPriority: warmPriority)
        .where(
          (route) =>
              !locked ||
              preferredTier == 0 ||
              film.personal ||
              gradeEligible(film, route) && sourceHasGrade(route, preferredTier),
        )
        .map(
          (route) =>
              locked &&
                  route.hls &&
                  route.tier != preferredTier &&
                  route.measuredTiers.contains(preferredTier)
              ? route.copyWith(targetHeight: preferredTier)
              : route,
        )
        .toList();
  }

  List<int> grades(Film film, {Set<String>? enabled}) {
    if (film.isSeries) return const [];
    final measured = verifiedGrades(film, activeSources(film, enabled: enabled));
    if (!film.indexed) return measured;
    final sampled = _stationGrades(enabled)[film.identity];
    return {...measured, ...?sampled}.toList()..sort((a, b) => b.compareTo(a));
  }

  Map<String, Set<int>> _stationGrades(Set<String>? enabled) {
    final active = enabledRules(enabled);
    final key = active.map((rule) => rule.id).join('|');
    return _sampled.putIfAbsent(key, () {
      final names = active.map((rule) => rule.name).toSet();
      final known = {for (final film in featured) (film.title, film.year): film};
      final result = <String, Set<int>>{};
      for (final sample in _samples) {
        if (!names.contains(sample['site'])) continue;
        final film = known[(sample['title'], sample['year'])];
        final seconds = jsonInt(sample['seconds']);
        final width = jsonInt(sample['width']), height = jsonInt(sample['height']);
        final tier = videoTier(width, height);
        if (film == null ||
            film.durationSeconds <= 0 ||
            seconds < 900 ||
            width < 1 ||
            height < 1 ||
            width > 16384 ||
            height > 16384 ||
            !const {720, 1080, 1440, 2160}.contains(tier) ||
            (film.durationSeconds - seconds).abs() >
                math.max(60, math.min(film.durationSeconds, seconds) ~/ 20))
          continue;
        result.putIfAbsent(film.identity, () => {}).add(tier);
      }
      return result;
    });
  }

  List<Film> upgradeQueue({Set<String>? enabled}) {
    final known = _stationGrades(enabled);
    return featured
        .where(
          (film) =>
              film.durationSeconds >= 3600 && known[film.identity]?.every((tier) => tier <= 1080) == true,
        )
        .toList()
      ..sort((a, b) => b.year - a.year);
  }

  void remember(Film film) {
    if (!_rememberOnline ||
        film.indexed ||
        film.origin != 'Community' ||
        !film.sources.any((route) => route.verified && route.knownSize))
      return;
    final now = DateTime.now();
    _recent.removeWhere((_, entry) => !entry.$2.isAfter(now));
    _recent.remove(film.identity);
    if (_recent.length >= 256) _recent.remove(_recent.keys.first);
    _recent[film.identity] = (film, now.add(const Duration(seconds: 55)));
  }

  void forget(String url) {
    _online.forget(url);
    _recent.removeWhere((_, entry) => entry.$1.sources.any((route) => route.url == url));
  }

  List<Film> browse({
    CatalogFilter filter = const CatalogFilter(),
    Iterable<Film> additions = const [],
    Set<String>? enabled,
    List<int> Function(Film)? observedGrades,
  }) {
    return _select(filter.query, filter, additions, enabled, search: false, observedGrades: observedGrades);
  }

  List<Film> search(
    String query, {
    CatalogFilter filter = const CatalogFilter(),
    Iterable<Film> additions = const [],
    Set<String>? enabled,
    int limit = 120,
  }) {
    if (!isSearchTerm(query)) return [];
    return _select(query, filter, additions, enabled, search: true).take(limit).toList();
  }

  List<Film> _select(
    String query,
    CatalogFilter filter,
    Iterable<Film> additions,
    Set<String>? enabled, {
    required bool search,
    List<int> Function(Film)? observedGrades,
    Iterable<Film> Function(TitleQuery key)? btSeries,
  }) {
    List<int> availableGrades(Film film) {
      final ordinary = grades(film, enabled: enabled);
      final observed = observedGrades?.call(film) ?? const <int>[];
      if (observed.isEmpty) return ordinary;
      return {...ordinary, ...observed}.toList()..sort((a, b) => b.compareTo(a));
    }

    bool liveGrade(Film film) =>
        !film.personal &&
        activeSources(film, enabled: enabled).any((route) => route.verified && gradeEligible(film, route));
    final term = splitTitle(query);
    final lookup = TitleQuery(term.title);
    final key = lookup.key;
    final linked = key.isEmpty || btSeries != null || filter.scope == '电视剧'
        ? const <(String, int), BtTitle>{}
        : _btDirectory?.linkedNames(lookup) ?? const <(String, int), BtTitle>{};
    Iterable<Film> candidates(_FilmIndex index) {
      final found = index.postings.candidates(lookup);
      if (linked.isEmpty) return found;
      return {...found, for (final name in linked.keys) ?index.named[name]};
    }

    bool matchesName(Film film) {
      if (film.searchKey.contains(key) || film.imdb == key || lookup.matches(film.searchNames)) return true;
      final title = linked[(film.titleKey, film.year)];
      return title != null && _btDirectory!.directoryMatch(film) == title;
    }

    final recent = _recent.values
        .where(
          (entry) => entry.$2.isAfter(DateTime.now()) && activeSources(entry.$1, enabled: enabled).isNotEmpty,
        )
        .map((entry) => entry.$1);
    final selection = enabled ?? recommended;
    final hasSearch = selection.any((id) => !_directoryOnly.contains(id));
    final Iterable<Film> base =
        btSeries?.call(lookup) ??
        switch (filter.scope) {
          '全部' => [
            ...arrivals.forSelection(enabled),
            if (hasSearch) ...candidates(_featuredPostings),
            ...candidates(_directoryPostings(enabled)),
          ],
          '最近上新' => arrivals.forSelection(enabled),
          '精选' => candidates(_featuredPostings).followedBy(additions),
          '片源目录' => candidates(_directoryPostings(enabled)),
          '电视剧' => _series.cards(lookup, selection),
          '已核实' => [...recent, ...additions.where(liveGrade)],
          '个人' || '个人片库' => additions.where((film) => film.personal),
          '在线' => additions,
          '典藏' => [
            ...recent,
            ...additions.where((film) => !film.personal && availableGrades(film).isNotEmpty),
            if (filter.hasTier) ...featured,
          ],
          _ =>
            search
                ? [
                    ...arrivals.forSelection(enabled),
                    if (hasSearch) ...candidates(_featuredPostings),
                    ...candidates(_directoryPostings(enabled)),
                    ..._series.cards(lookup, selection),
                    ...recent,
                    ...additions,
                  ]
                : [...arrivals.forSelection(enabled), ...featured, ...recent, ...additions],
        };
    final matches = filter.metadataPredicate(ratings);
    final selected = base.where(
      (film) =>
          (search && query.isNotEmpty || film.browseable) &&
          (query.isEmpty ||
              key.isNotEmpty && (term.year == 0 || film.year == term.year) && matchesName(film)) &&
          matches(film) &&
          (!filter.hasTier || film.isSeries || availableGrades(film).any(filter.acceptsTier)),
    );
    final available = selected.map((film) {
      if (film.sources.isEmpty) return film;
      final sources = activeSources(film, enabled: enabled).toList();
      return sources.length == film.sources.length ? film : film.copyWith(sources: sources);
    });
    return filter.sort.order(
      (btSeries != null || filter.scope == '电视剧') && query.isEmpty
          ? available.toList()
          : mergeFilms(available, query: query),
      qualityOf: (film) => availableGrades(film).firstOrNull ?? 0,
      ratings: ratings,
    );
  }

  Stream<OnlineUpdate> searchOnline(
    String query, {
    Set<String>? enabled,
    List<SourceRule> custom = const [],
    int targetHeight = 0,
    Film? exact,
  }) => _trackOnline(
    _online.search(
      query,
      enabledRules(enabled, custom: custom),
      targetHeight: targetHeight,
      exact: exact,
    ),
  );

  Stream<OnlineUpdate> resolve(
    Film film, {
    Set<String>? enabled,
    List<SourceRule> custom = const [],
    int targetHeight = 0,
  }) =>
      _trackOnline(_online.resolve(film, enabledRules(enabled, custom: custom), targetHeight: targetHeight));

  Stream<OnlineUpdate> _trackOnline(Stream<OnlineUpdate> updates) {
    if (!_rememberOnline) return updates;
    final epoch = _rememberEpoch;
    return updates.map((update) {
      final film = update.film;
      if (film != null && epoch == _rememberEpoch) remember(film);
      return update;
    });
  }

  Stream<FeedPage> feed(String genre, int page, {Set<String>? enabled, List<SourceRule> custom = const []}) =>
      _online.feed(genre, page, enabledRules(enabled, custom: custom));

  Stream<FeedPage> feedGenres(
    Set<String> genres,
    int page, {
    Set<String>? enabled,
    List<SourceRule> custom = const [],
  }) => _online.feedGenres(genres, page, enabledRules(enabled, custom: custom));
}

typedef _Ordinary = ({
  List<SourceRule> rules,
  List<Film> featured,
  List<JsonMap> samples,
  _FilmIndex featuredPostings,
});

typedef _SiteSnapshot = ({
  Map<String, SiteRows> sites,
  String key,
  _FilmIndex directory,
  SeriesDirectory series,
});

Future<_Ordinary> _openCatalog(String root) => Isolate.run(() => _readOrdinary(root));

Future<_SiteSnapshot> _indexCatalogSites(String root, List<SourceRule> rules, List<SourceRule> enabled) =>
    Isolate.run(() {
      final sites = readSiteRows(_catalogRows(root, 'site-index.json', max: 2097152), rules);
      final selected = enabled.where((rule) => sites.containsKey(rule.url)).toList();
      final featured = selected.isEmpty ? const <Film>[] : _readFeatured(root);
      final directory = _FilmIndex(_directoryCards(selected, sites, featured));
      final series = SeriesDirectory(_catalogRows(root, 'series.json'), rules);
      return (
        sites: sites,
        key: selected.map((rule) => rule.id).join('|'),
        directory: directory,
        series: series,
      );
    });

final class _FilmIndex {
  _FilmIndex(this.entries)
    : postings = TitlePostings(entries, (film) => '${film.searchKey}|${film.imdb}'),
      named = {for (final film in entries) (film.titleKey, film.year): film};

  final List<Film> entries;
  final TitlePostings<Film> postings;
  final Map<(String, int), Film> named;
}

Future<_FilmIndex> _prepareDirectory(
  List<SourceRule> rules,
  Map<String, SiteRows> sites,
  List<Film> curated,
) => Isolate.run(() => _FilmIndex(_directoryCards(rules, sites, curated)));

List<Film> _directoryCards(List<SourceRule> rules, Map<String, SiteRows> sites, List<Film> featured) {
  if (rules.isEmpty) return const [];
  final enriched = {for (final film in featured) film.identity: film};
  final groups = <String, List<SiteRow>>{};
  for (final rule in rules) {
    for (final row in sites[rule.url]!.rows) {
      groups.putIfAbsent(row.identity, () => []).add(row);
    }
  }
  final cards =
      groups.values.map((rows) {
        final row = rows.first;
        final known = enriched[row.identity];
        return Film(
          id: known?.id ?? 'online:${stableId('${row.key}${row.year}')}',
          title: row.title,
          year: row.year,
          identity: row.identity,
          indexed: true,
          origin: 'Community',
          originalTitle: known?.originalTitle ?? '',
          director: known?.director ?? '',
          description: known?.description ?? '',
          durationSeconds: known?.durationSeconds ?? 0,
          backdrop: known?.backdrop ?? '',
          poster: (known?.poster ?? '').isNotEmpty
              ? known!.poster
              : rows.map((entry) => entry.poster).where((url) => url.isNotEmpty).firstOrNull ?? '',
          region: (known?.region ?? '').isNotEmpty
              ? known!.region
              : rows.map((entry) => entry.region).where((place) => place.isNotEmpty).firstOrNull ?? '',
          genres: (known?.genres ?? const []).isNotEmpty
              ? known!.genres
              : rows.expand((row) => row.genres).toSet().take(4).toList(),
        );
      }).toList()..sort((a, b) {
        if (a.poster.isEmpty != b.poster.isEmpty) return a.poster.isEmpty ? 1 : -1;
        return a.year != b.year ? b.year - a.year : a.title.compareTo(b.title);
      });
  _primeKeys(cards);
  return List.unmodifiable(cards);
}

String _readCatalogFile(String root, String name, {int max = 16777216}) {
  final file = File(p.join(root, name));
  if (file.lengthSync() > max) throw FormatException('片库文件过大：$name');
  return file.readAsStringSync();
}

List<JsonMap> _catalogRows(String root, String name, {int max = 16777216}) =>
    (jsonDecode(_readCatalogFile(root, name, max: max)) as List).whereType<JsonMap>().toList();

String _assetAt(String root, String value, String folder) {
  if (publicWeb(value) != null) return value;
  if (!value.startsWith('$folder/') || value.contains('\\') || value.split('/').contains('..')) return '';
  return File(p.join(root, value)).existsSync() ? value : '';
}

List<Film> _readFeatured(String root) {
  final forbidden = RegExp(r'成人|色情|无码|写真|伦理片|解说|预告|花絮|抢先版|枪版|泄露版');
  final identities = <String>{};
  return _catalogRows(root, 'discover.json')
      .map(Film.fromJson)
      .where(
        (film) =>
            film.id.startsWith('feature:') &&
            film.year >= 1880 &&
            film.year <= 2100 &&
            isSearchTerm(film.title) &&
            (!forbidden.hasMatch(film.title) || const {'爱的成人式', '预告犯'}.contains(film.title)) &&
            !film.genres.any(forbidden.hasMatch) &&
            identities.add(film.identity),
      )
      .map(
        (film) => film.copyWith(
          origin: 'Community',
          indexed: true,
          poster: _assetAt(root, film.poster, 'images/discover'),
          backdrop: _assetAt(root, film.backdrop, 'images/discover'),
          website: '',
          sources: [],
          subtitles: [],
        ),
      )
      .toList();
}

_Ordinary _readOrdinary(String root) {
  final featured = _readFeatured(root);
  final rules = importRules(_readCatalogFile(root, 'sources.json'), bundled: true);
  final samples = _catalogRows(root, 'stations/quality.json', max: 1048576);
  _primeKeys(featured);
  return (
    rules: List.unmodifiable(rules),
    featured: List.unmodifiable(featured),
    samples: samples,
    featuredPostings: _FilmIndex(featured),
  );
}

void _primeKeys(Iterable<Film> films) {
  for (final film in films) {
    film.titleKey;
    film.originalKey;
    film.searchKey;
  }
}
