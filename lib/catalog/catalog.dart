import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:path/path.dart' as p;

import 'bt.dart';
import 'imports.dart';
import 'models.dart';
import 'online.dart';
import 'quality.dart';

export 'bt.dart';
export 'imports.dart';
export 'models.dart';
export 'online.dart'
    show archiveProviderId, CatalogArrivals, CatalogFetch, MediaProbe, OnlineUpdate, FeedPage;
export 'quality.dart';
export 'web.dart';

enum CatalogSort {
  recommended, newest, oldest, title, quality, shortest, longest;

  List<T> order<T extends CatalogItem>(List<T> items, {required int Function(T) qualityOf}) {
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
    };
  }
}

final class CatalogFilter {
  const CatalogFilter({
    this.query = '',
    this.scope = '',
    this.genre = '',
    this.region = '',
    this.year = 0,
    this.tier = 0,
    this.sort = CatalogSort.recommended,
    this.period = '',
    this.maxMinutes = 0,
    this.externalHost = '',
    this.externalKind = '',
    this.subtitle = '',
  });

  final String query, scope, genre, region, period, externalHost, externalKind, subtitle;
  final int year, tier, maxMinutes;
  final CatalogSort sort;
}

const _allLabels = {'', '全部', '全部类型', '不限地区', '不限年代', '不限字幕', '全部片目', '全部外网站点'};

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
      spotlight = data.spotlight,
      _bundled = data.bundled,
      _stationFilms = data.stationFilms,
      _classicUrls = data.classicUrls,
      _samples = data.samples,
      _filmPostings = data.filmPostings,
      _featuredPostings = data.featuredPostings,
      _fetch = fetch,
      _probe = probe,
      _rememberOnline = rememberOnline {
    films = data.films;
    _online = _onlineClient();
  }

  final String contentRoot;
  final List<SourceRule> rules;
  final List<Film> featured, spotlight;
  final List<Film> _bundled, _stationFilms;
  final Set<String> _classicUrls;
  final _sites = <String, SiteRows>{};
  final List<JsonMap> _samples;
  final CatalogFetch? _fetch;
  final MediaProbe? _probe;
  late final arrivals = CatalogArrivals(_fetch, enabledRules, featured);
  late OnlineCatalog _online;
  bool _rememberOnline;
  int _rememberEpoch = 0;
  final TitlePostings<Film> _filmPostings, _featuredPostings;
  late final List<Film> films;
  final _recent = <String, (Film, DateTime)>{};
  final _directories = <String, TitlePostings<Film>>{};
  final _sampled = <String, Map<String, Set<int>>>{};
  Future<BtCatalog>? _bt;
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

  OnlineCatalog _onlineClient() => OnlineCatalog(_fetch, _probe, _sites, () => _hydrateSites(null), arrivals);

  void setRememberOnline(bool enabled) {
    if (enabled == _rememberOnline) return;
    _rememberOnline = enabled;
    if (!enabled) clearOnlineObservations();
  }

  void clearOnlineObservations() {
    _rememberEpoch++;
    _recent.clear();
    _online = _onlineClient();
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
          _directories[data.key] = data.directory;
          _sitesIndexed = true;
        })
        .whenComplete(() {
          _siteRead = null;
        });
  }

  Future<BtCatalog> loadBt() async {
    final library = [...films, ..._stationFilms];
    return _bt ??= BtCatalog.load(contentRoot, library: library, fetch: _fetch).onError((
      Object error,
      StackTrace stack,
    ) {
      _bt = null;
      Error.throwWithStackTrace(error, stack);
    });
  }

  Set<String> get recommended => rules.where((rule) => rule.recommended).map((rule) => rule.id).toSet();

  Iterable<Film> get installedFilms => films.followedBy(_stationFilms);

  Iterable<Film> publicFilms(Set<String> enabled) => _bundled
      .followedBy(_stationFilms.where((film) => enabled.contains(film.sources.first.provider)))
      .where((film) => film.browseable);

  Iterable<Caption> suppliedCaptions(Film movie) sync* {
    if (movie.personal || movie.subtitles.isEmpty) return;
    final sources = movie.sources.map((s) => s.url).toSet();
    for (final original in _bundled.followedBy(_stationFilms)) {
      if (original.subtitles.isEmpty ||
          original.identity != movie.identity ||
          !original.sources.any((source) => sources.contains(source.url)) ||
          !sameCut(original.durationSeconds, movie.durationSeconds))
        continue;
      for (final caption in original.subtitles) {
        if (movie.subtitles.any((s) => s.url == caption.url)) yield caption;
      }
    }
  }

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

  TitlePostings<Film> _directoryPostings(Set<String>? enabled) {
    final rules = enabledRules(enabled).where((rule) => _sites.containsKey(rule.url)).toList();
    final key = rules.map((rule) => rule.id).join('|');
    return _directories.putIfAbsent(key, () => _catalogPostings(_directoryCards(rules, _sites, featured)));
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
    final archive = _allowsArchive(enabled);
    return film.sources.where(
      (route) => switch (route.provider) {
        '' || 'Studio' || 'BT' => true,
        archiveProviderId => archive,
        'Classics' => _classicUrls.contains(route.url) || archive,
        _ => wanted.contains(route.provider),
      },
    );
  }

  bool _allowsArchive(Set<String>? enabled) => enabled == null || enabled.contains(archiveProviderId);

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
        !film.sources.any(
          (route) =>
              route.verified &&
              route.knownSize &&
              (film.origin == 'Community' || route.provider == archiveProviderId),
        ))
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
    return _select(
      filter.query,
      filter,
      additions,
      enabled,
      search: false,
      observedGrades: observedGrades,
    );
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
    final key = displayKey(term.title);
    final stationIds = enabledRules(enabled).where((rule) => rule.isStation).map((rule) => rule.id).toSet();
    final stations = _stationFilms.where((film) => stationIds.contains(film.sources.first.provider));
    final recent = _recent.values
        .where(
          (entry) => entry.$2.isAfter(DateTime.now()) && activeSources(entry.$1, enabled: enabled).isNotEmpty,
        )
        .map((entry) => entry.$1);
    final Iterable<Film> base = switch (filter.scope) {
      '全部' => [
        ...arrivals.forSelection(enabled),
        ..._filmPostings.candidates(key),
        ...stations,
        ..._directoryPostings(enabled).candidates(key),
      ],
      '最近上新' => arrivals.forSelection(enabled),
      '随附' || '随附片库' => _bundled,
      '精选' => _featuredPostings.candidates(key).followedBy(additions),
      '片源目录' => _directoryPostings(enabled).candidates(key),
      '已核实' => [...recent, ...additions.where(liveGrade)],
      '个人' || '个人片库' => additions.where((film) => film.personal),
      '外网' => _external(stations, filter),
      '在线' => additions,
      '典藏' => [
        ..._bundled,
        ...stations,
        ...recent,
        ...additions.where((film) => !film.personal && availableGrades(film).isNotEmpty),
        if (filter.tier != 0) ...featured,
      ],
      _ =>
        search
            ? [
                ...arrivals.forSelection(enabled),
                ..._filmPostings.candidates(key),
                ...stations,
                ..._directoryPostings(enabled).candidates(key),
                ...recent,
                ...additions,
              ]
            : [...arrivals.forSelection(enabled), ...films, ...stations, ...recent, ...additions],
    };
    final currentYear = filter.period == '近两年' ? DateTime.now().year : null;
    final selected = base.where(
      (film) =>
          (search && query.isNotEmpty || film.browseable || filter.scope == '随附') &&
          (query.isEmpty ||
              key.isNotEmpty &&
                  (term.year == 0 || film.year == term.year) &&
                  (film.searchKey.contains(key) ||
                      '${film.titleKey}${film.year}'.contains(key) ||
                      film.imdb == key)) &&
          genreMatches(film.genres, filter.genre) &&
          regionMatches(film.region, filter.region) &&
          (filter.year == 0 || film.year == filter.year) &&
          periodMatches(film.year, filter.period, currentYear: currentYear) &&
          (filter.maxMinutes == 0 ||
              film.durationSeconds > 0 && film.durationSeconds <= filter.maxMinutes * 60) &&
          (filter.tier == 0 || availableGrades(film).contains(filter.tier)),
    );
    final available = selected.map((film) {
      if (film.sources.isEmpty) return film;
      final sources = activeSources(film, enabled: enabled).toList();
      return sources.length == film.sources.length ? film : film.copyWith(sources: sources);
    });
    return filter.sort.order(
      mergeFilms(available, query: query),
      qualityOf: (film) => availableGrades(film).firstOrNull ?? 0,
    );
  }

  List<Film> _external(Iterable<Film> stations, CatalogFilter filter) {
    final items =
        [...stations, ..._bundled.where((film) => film.origin == 'Classics')].where((film) {
          final hosts = film.sources
              .where((s) => sameCut(film.durationSeconds, s.durationSeconds))
              .map(externalSite)
              .where((host) => host.isNotEmpty);
          if (hosts.isEmpty ||
              !_allLabels.contains(filter.externalHost) && !hosts.contains(filter.externalHost))
            return false;
          if (filter.subtitle == '有字幕' && film.subtitles.isEmpty ||
              filter.subtitle == '中文字幕' &&
                  !film.subtitles.any((caption) => caption.language.toLowerCase().startsWith('zh')))
            return false;
          return switch (filter.externalKind) {
            '近年长片' => _recentFeature(film),
            '近年纪录片' => film.id.startsWith('recent:') && film.genres.any((tag) => tag.contains('纪录')),
            '舞台实录' => film.genres.any((tag) => tag.contains('舞台')),
            '重制版' => film.genres.any((tag) => tag.contains('重制')),
            _ => true,
          };
        }).toList()..sort((a, b) {
          int relevance(Film film) =>
              (_recentFeature(film) ? 8 : 0) +
              (film.id.startsWith('recent:') ? 4 : 0) +
              (film.subtitles.any((caption) => caption.language.startsWith('en')) ? 2 : 0) +
              (film.sources.any((s) => s.audioCodec.isNotEmpty) ? 1 : 0);
          final difference = relevance(b) - relevance(a);
          return difference == 0 ? b.year - a.year : difference;
        });
    return items;
  }

  Stream<OnlineUpdate> searchOnline(
    String query, {
    Set<String>? enabled,
    List<SourceRule> custom = const [],
    bool useArchive = true,
    int targetHeight = 0,
    Film? exact,
  }) => _trackOnline(
    _online.search(
      query,
      enabledRules(enabled, custom: custom),
      useArchive: useArchive && _allowsArchive(enabled),
      targetHeight: targetHeight,
      exact: exact,
    ),
  );

  Stream<OnlineUpdate> resolve(
    Film film, {
    Set<String>? enabled,
    List<SourceRule> custom = const [],
    bool useArchive = true,
    int targetHeight = 0,
  }) => _trackOnline(
    _online.resolve(
      film,
      enabledRules(enabled, custom: custom),
      useArchive: useArchive && _allowsArchive(enabled),
      targetHeight: targetHeight,
    ),
  );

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
}

bool _recentFeature(Film film) =>
    film.id.startsWith('recent:') &&
    film.durationSeconds >= 3600 &&
    film.id != 'recent:ia-sky-in-2165' &&
    !film.genres.any({'纪录', '纪录片', '舞台', '舞台实录', '重制'}.contains);

String externalSite(MovieSource route) {
  final uri = webUri(route.url);
  if (!route.knownSize ||
      route.tier < 720 ||
      uri == null ||
      uri.scheme != 'https' ||
      uri.port != 443 ||
      uri.hasFragment)
    return '';
  return switch (uri.host) {
    'archive.org' => '互联网档案馆',
    'upload.wikimedia.org' => '维基共享资源',
    'assets.science.nasa.gov' || 'svs.gsfc.nasa.gov' || 'images-assets.nasa.gov' => 'NASA',
    'www.dropbox.com' when _officialDropbox.hasMatch(route.url) => 'Dropbox',
    'player.vimeo.com' when _officialVimeo.hasMatch(route.url) => 'Vimeo',
    _ => '',
  };
}

final _officialDropbox = RegExp(
  r'^https://www\.dropbox\.com/scl/fi/arwfs8qf1z4gw3m1e51k2/DOMINION-20mbps-25fps-4K-original\.mp4\?rlkey=[\w-]{10,60}&raw=1$',
);
final _officialVimeo = RegExp(
  r'^https://player\.vimeo\.com/progressive_redirect/download/770644720/rendition/(2160|1440)p/umbilical_cord_%282022%29_-_independent_documentary_film_-_english_subtitles%20%28\1p%29\.mp4\?loc=external&signature=[0-9a-f]{32,128}$',
);

const _recentRule = SourceRule(
  name: '近年高清长片',
  url: 'https://archive.org/details/opensource_movies',
  kind: 'station',
);
const _nasaRule = SourceRule(name: 'NASA 影像馆', url: 'https://science.nasa.gov/svs/', kind: 'station');
const _docsRule = SourceRule(name: 'NASA 科学纪录片', url: 'https://images.nasa.gov/', kind: 'station');
const _worldRule = SourceRule(
  name: '互联网档案馆 · 字幕电影',
  url: 'https://archive.org/details/feature_films',
  kind: 'station',
);

typedef _Ordinary = ({
  List<SourceRule> rules,
  List<Film> bundled,
  List<Film> featured,
  List<Film> spotlight,
  List<Film> stationFilms,
  Set<String> classicUrls,
  List<JsonMap> samples,
  List<Film> films,
  TitlePostings<Film> filmPostings,
  TitlePostings<Film> featuredPostings,
});

typedef _SiteSnapshot = ({Map<String, SiteRows> sites, String key, TitlePostings<Film> directory});

Future<_Ordinary> _openCatalog(String root) => Isolate.run(() => _readOrdinary(root));

Future<_SiteSnapshot> _indexCatalogSites(String root, List<SourceRule> rules, List<SourceRule> enabled) =>
    Isolate.run(() {
      final sites = readSiteRows(_catalogRows(root, 'site-index.json', max: 2097152), rules);
      final selected = enabled.where((rule) => sites.containsKey(rule.url)).toList();
      final featured = selected.isEmpty ? const <Film>[] : _readFeatured(root);
      final directory = _catalogPostings(_directoryCards(selected, sites, featured));
      return (sites: sites, key: selected.map((rule) => rule.id).join('|'), directory: directory);
    });

TitlePostings<Film> _catalogPostings(List<Film> films) =>
    TitlePostings(films, (film) => '${film.searchKey}|${film.titleKey}${film.year}|${film.imdb}');

Future<TitlePostings<Film>> _prepareDirectory(
  List<SourceRule> rules,
  Map<String, SiteRows> sites,
  List<Film> curated,
) => Isolate.run(() => _catalogPostings(_directoryCards(rules, sites, curated)));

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
  String asset(String value, String folder) => _assetAt(root, value, folder);
  List<Film> loadFilms(String name, String origin, {SourceRule? station}) {
    final seen = <String>{};
    final result = <Film>[];
    for (final row in _catalogRows(root, name)) {
      final film = Film.fromJson(row);
      if (film.id.isEmpty || film.title.trim().isEmpty || !seen.add(film.id)) continue;
      final urls = <String>{};
      final sources = film.sources
          .map(
            (route) => route.copyWith(
              url: asset(route.url, 'videos'),
              provider: station?.id ?? origin,
              measured: route.width > 0 && route.height > 0,
              durationSeconds: route.durationSeconds > 0 ? route.durationSeconds : film.durationSeconds,
            ),
          )
          .where((route) => route.url.isNotEmpty && urls.add(route.url))
          .toList();
      if (sources.isEmpty) continue;
      final subtitles = film.subtitles
          .map((caption) => caption.copyWith(url: asset(caption.url, 'subtitles')))
          .where((caption) => caption.url.isNotEmpty)
          .toList();
      if (station == _recentRule &&
          (film.year < 2018 ||
              film.durationSeconds < 3600 ||
              !sources.any((s) => s.tier >= 1440) ||
              sources.any(
                (route) =>
                    externalSite(route).isEmpty ||
                    route.audioCodec.isEmpty ||
                    route.bytes <= 0 ||
                    route.durationSeconds < 3600 ||
                    !sameCut(film.durationSeconds, route.durationSeconds),
              )))
        continue;
      if (station == _nasaRule &&
          (film.durationSeconds < 900 ||
              sources.any(
                (route) =>
                    publicWeb(route.url)?.host != 'assets.science.nasa.gov' ||
                    !Uri.parse(route.url).path.startsWith('/content/dam/science/cds/svs/'),
              )))
        continue;
      if ((station == _docsRule || station == _worldRule) &&
          (film.durationSeconds < 900 ||
              subtitles.isEmpty ||
              sources.any(
                (route) =>
                    !route.knownSize ||
                    route.durationSeconds < 900 ||
                    Uri.tryParse(route.url)?.host !=
                        (station == _docsRule ? 'images-assets.nasa.gov' : 'archive.org'),
              )))
        continue;
      result.add(
        film.copyWith(
          origin: origin,
          poster: asset(film.poster, 'images'),
          backdrop: asset(film.backdrop, 'images'),
          website: publicWeb(film.website) == null ? '' : film.website,
          sources: sources,
          subtitles: subtitles,
        ),
      );
    }
    return result;
  }

  final spotlight = loadFilms('films.json', 'Studio');
  final bundled = [
    ...spotlight,
    ...loadFilms('classics.json', 'Classics'),
    ...loadFilms('commons.json', 'Classics'),
    ...loadFilms('modern.json', 'Classics'),
  ];
  final stationFilms = [
    for (final name in ['recent-archive', 'recent-world', 'recent-docs'])
      ...loadFilms('stations/$name.json', 'Classics', station: _recentRule),
    ...loadFilms('stations/nasa.json', 'Classics', station: _nasaRule),
    ...loadFilms('stations/documentaries.json', 'Classics', station: _docsRule),
    ...loadFilms('stations/world.json', 'Classics', station: _worldRule),
  ];
  final featured = _readFeatured(root);
  final rules = [
    ...importRules(_readCatalogFile(root, 'sources.json')),
    _recentRule,
    _nasaRule,
    _docsRule,
    _worldRule,
  ];
  final samples = _catalogRows(root, 'stations/quality.json', max: 1048576);
  final films = mergeFilms([...bundled, ...featured]);
  _primeKeys([...bundled, ...stationFilms, ...featured, ...films]);
  return (
    rules: List.unmodifiable(rules),
    bundled: List.unmodifiable(bundled),
    featured: List.unmodifiable(featured),
    spotlight: List.unmodifiable(spotlight),
    stationFilms: List.unmodifiable(stationFilms),
    classicUrls: bundled
        .expand((film) => film.sources)
        .where((route) => route.provider == 'Classics')
        .map((route) => route.url)
        .toSet(),
    samples: samples,
    films: List.unmodifiable(films),
    filmPostings: _catalogPostings(films),
    featuredPostings: _catalogPostings(featured),
  );
}

void _primeKeys(Iterable<Film> films) {
  for (final film in films) {
    film.titleKey;
    film.originalKey;
    film.searchKey;
  }
}
