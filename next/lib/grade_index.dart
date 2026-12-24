import 'catalog/catalog.dart';

typedef GradeProgress = ({int checked, int matched, String note});

typedef _CheckKey = (String provider, String url, int target, String revision, int width, int height);

final class _Check {
  const _Check(this.source, this.until);

  final MovieSource source;
  final DateTime until;
}

final class _SampleCard {
  _SampleCard(this.film);

  final Film film;
  final tiers = <String, Set<int>>{};
}

/// Live checks can serve the current player without becoming viewing history.
/// Recent rows and sampled catalogue badges belong to the current site selection.
final class GradeIndex {
  GradeIndex({
    required Iterable<MovieSource> Function(Film) activeSources,
    required bool Function() rememberEnabled,
    DateTime Function()? clock,
  }) : _activeSources = activeSources,
       _rememberEnabled = rememberEnabled,
       _clock = clock ?? DateTime.now;

  static const _lifetime = Duration(seconds: 55);
  static const _maximum = 256;

  final Iterable<MovieSource> Function(Film) _activeSources;
  final bool Function() _rememberEnabled;
  final DateTime Function() _clock;
  final _catalog = <String, Film>{};
  final _checks = <_CheckKey, _Check>{};
  final _invalid = <String, DateTime>{};
  final _session = <String, Film>{};
  final _recent = <String, Film>{};
  final _samples = <String, _SampleCard>{};
  int _epoch = 0;
  int _offset = 0;
  int _revision = 0;

  int get epoch => _epoch;
  int get revision => _revision;

  DateTime? get nextExpiry {
    final now = _clock();
    DateTime? next;
    for (final expiry in [..._checks.values.map((check) => check.until), ..._invalid.values]) {
      if (expiry.isAfter(now) && (next == null || expiry.isBefore(next))) next = expiry;
    }
    return next;
  }

  void reset(Iterable<Film> bundled) {
    _offset = 0;
    _catalog.clear();
    for (final film in bundled) {
      if (!film.indexed && !film.personal && film.year >= 1880) {
        _catalog.putIfAbsent(film.identity, () => film);
      }
    }
    clear();
  }

  void clear() {
    _epoch++;
    _revision++;
    _checks.clear();
    _invalid.clear();
    _session.clear();
    _recent.clear();
    _samples.clear();
  }

  void forget(String url) {
    _revision++;
    _checks.removeWhere((key, _) => key.$2 == url);
    _invalid.remove(url);
    if (_invalid.length >= _maximum) _invalid.remove(_invalid.keys.first);
    _invalid[url] = _clock().add(_lifetime);
  }

  MovieSource observe(MovieSource source, {int? targetHeight, int? epoch}) {
    final target = source.hls ? targetHeight ?? source.targetHeight : 0;
    final observed = source.targetHeight == target ? source : source.copyWith(targetHeight: target);
    if (epoch != null && epoch != _epoch || source.url.isEmpty || (!source.verified && !source.measured))
      return observed;
    final key = _key(observed);
    _checks.removeWhere(
      (previous, _) =>
          previous.$1 == key.$1 && previous.$2 == key.$2 && (previous.$4 != key.$4 || previous.$3 == key.$3),
    );
    if (_checks.length >= _maximum) _checks.remove(_checks.keys.first);
    _checks[key] = _Check(observed, _clock().add(_lifetime));
    _invalid.remove(source.url);
    _revision++;
    return observed;
  }

  static _CheckKey _key(MovieSource source) => (
    source.provider,
    source.url,
    source.hls ? source.targetHeight : 0,
    source.masterRevision,
    source.width,
    source.height,
  );

  _Check? _fresh(MovieSource route, DateTime now) {
    final check = _checks[_key(route)];
    return check != null && check.until.isAfter(now) ? check : null;
  }

  // Probe each site in isolation: a reply from a faster site must not verify
  // the site being sampled. No watchlist, history or search text goes here.
  Stream<GradeProgress> survey(
    Catalog catalog,
    Set<String> enabled,
    List<SourceRule> custom, {
    required bool automatic,
  }) async* {
    final epoch = _epoch;
    final customIds = custom.map((rule) => rule.id).toSet();
    final sites = catalog.enabledRules(enabled, custom: custom).where((r) => !r.isStation);
    final selected = [
      ...sites.where((site) => customIds.contains(site.id)),
      if (!automatic) ...sites.where((site) => !customIds.contains(site.id)),
    ].take(12).toList();
    if (selected.isEmpty) return;
    final upgrades = catalog.upgradeQueue(enabled: enabled);
    final offset = automatic ? 0 : _offset;
    if (!automatic) _offset = (offset + 2) % (upgrades.length < 50 ? 50 : upgrades.length);
    final elapsed = Stopwatch()..start();
    int checked = 0;
    final matched = <String>{};
    final failures = <String>[];
    for (final site in selected) {
      if (epoch != _epoch || checked >= 12 || elapsed.elapsed.inSeconds >= 65) break;
      final only = {site.id};
      Iterable<Film> candidates;
      if (site.directoryOnly) {
        candidates = catalog.directoryCards(enabled: only).skip(offset);
      } else if (customIds.contains(site.id)) {
        final page = await catalog.feed('剧情', 1 + (offset % 50) ~/ 20, enabled: only, custom: custom).first;
        if (page.issue != null) {
          failures.add('${site.name}：${page.issue}');
          continue;
        }
        candidates = page.films.skip(offset % 20).followedBy(catalog.featured.skip(offset));
      } else if (upgrades.isNotEmpty) {
        final start = (offset + checked * 2) % upgrades.length;
        candidates = upgrades.skip(start).followedBy(upgrades.take(start));
      } else {
        candidates = catalog.featured.skip(20 + offset + checked * 2);
      }
      for (final card in candidates.where((f) => f.browseable).take(selected.length > 6 ? 1 : 2)) {
        if (epoch != _epoch || checked >= 12 || elapsed.elapsed.inSeconds >= 65) break;
        checked++;
        yield (checked: checked, matched: matched.length, note: '${site.name} · ${card.title}');
        await for (final update in catalog.resolve(
          card.copyWith(indexed: true),
          enabled: only,
          custom: custom,
          useArchive: false,
          targetHeight: 2160,
        )) {
          if (epoch != _epoch) return;
          if (update.issue != null) failures.add('${site.name}：${update.issue}');
          final film = update.film;
          if (film == null ||
              film.durationSeconds < 3600 ||
              !film.sources.any(
                (route) => route.verified && route.durationSeconds >= 3600 && gradeEligible(film, route),
              ))
            continue;
          remember(film, epoch: epoch);
          matched.add(film.identity);
        }
      }
    }
    final issue = failures.isEmpty ? '' : ' · ${failures.first}';
    yield (checked: checked, matched: matched.length, note: issue);
  }

  void remember(Film movie, {int? epoch}) {
    if (epoch != null && epoch != _epoch || movie.indexed || movie.identity.isEmpty) return;
    final now = _clock();
    final observed = _activeSources(movie)
        .where(
          (route) =>
              (route.verified || movie.personal) &&
              sameCut(movie.durationSeconds, route.durationSeconds) &&
              _fresh(route, now) != null,
        )
        .toList();
    if (observed.isEmpty) return;
    _saveSnapshot(_session, movie, observed, now);
    if (_rememberEnabled() && !movie.personal) {
      final graded = observed.where((route) => route.verified && route.knownSize).toList();
      if (graded.isNotEmpty) {
        _saveSnapshot(_recent, movie, graded, now);
        if (movie.durationSeconds <= 0 || movie.durationSeconds >= 900) _sample(movie, graded, now);
      }
    }
    _revision++;
  }

  void _saveSnapshot(Map<String, Film> index, Film movie, List<MovieSource> routes, DateTime now) {
    final entry = index.remove(movie.identity);
    final seen = <_CheckKey>{};
    final previous = entry != null && _matches(movie, entry) ? entry.sources : const <MovieSource>[];
    final sources = [
      ...routes,
      ...previous.where((route) => _fresh(route, now) != null),
    ].where((route) => seen.add(_key(route))).toList();
    if (index.length >= _maximum) index.remove(index.keys.first);
    index[movie.identity] = movie.copyWith(sources: sources);
  }

  void _sample(Film movie, List<MovieSource> routes, DateTime now) {
    if (!_online(movie)) return;
    final existing = _samples[movie.identity];
    if (existing == null && _samples.length >= 4096 || existing != null && !_matches(movie, existing.film))
      return;
    final entry = existing ?? _newSample(movie);
    for (final route in routes) {
      final check = _fresh(route, now)!;
      final measured = check.source;
      entry.tiers
          .putIfAbsent(route.provider, () => {})
          .addAll({measured.tier, if (measured.hls) ...measured.measuredTiers}.where((tier) => tier > 0));
    }
  }

  _SampleCard _newSample(Film movie) {
    final card = _SampleCard(librarySnapshot(movie).copyWith(indexed: true, sources: [], subtitles: []));
    _samples[movie.identity] = card;
    return card;
  }

  static bool _online(Film film) =>
      film.origin == 'Community' || film.sources.any((route) => route.provider == archiveProviderId);

  List<int> sampledGrades(Film film) {
    if (!_rememberEnabled() || film.personal) return [];
    final entry = _samples[film.identity];
    if (entry == null || !_matches(film, entry.film)) return [];
    final allowed = _activeSources(
      entry.film.copyWith(
        sources: [for (final provider in entry.tiers.keys) MovieSource(provider: provider)],
      ),
    );
    return {for (final route in allowed) ...entry.tiers[route.provider]!}.toList()
      ..sort((a, b) => b.compareTo(a));
  }

  Iterable<Film> sampledCards() => _rememberEnabled()
      ? _samples.values.map((card) => card.film).where((film) => sampledGrades(film).isNotEmpty)
      : const [];

  Iterable<Film> recent() sync* {
    if (!_rememberEnabled()) return;
    for (final film in _recent.values.toList().reversed) {
      if (!_online(film)) continue;
      final view = _live(film);
      if (view.sources.isNotEmpty) yield view;
    }
  }

  Film current(Film film) {
    if (film.sources.isEmpty) return film;
    final next = _live(film);
    return next.sources.isEmpty && !film.personal && _online(film) ? librarySnapshot(film) : next;
  }

  Film _live(Film film) {
    final now = _clock();
    final bundled = _catalog[film.identity];
    final known = bundled != null && _matches(film, bundled) ? bundled.sources : const <MovieSource>[];
    final related = _session[film.identity];
    final siblings = related != null && _matches(film, related) ? related.sources : const <MovieSource>[];
    final sources = <MovieSource>[];
    final seen = <(String, String)>{};
    for (final route in _activeSources(film)) {
      if (_invalid[route.url]?.isAfter(now) == true) continue;
      final checked = _fresh(route, now);
      final stable =
          film.personal || route.provider == 'BT' || known.any((source) => source.url == route.url);
      if (route.verified && !stable && checked == null) continue;
      if (!seen.add((route.provider, route.url))) continue;
      if (checked != null && route.hls && route.masterRevision.isNotEmpty && route.durationSeconds > 0) {
        final tiers = checked.source.measuredTiers.toSet();
        for (final other in siblings) {
          if (other.provider != route.provider ||
              other.url != route.url ||
              other.targetHeight == route.targetHeight ||
              other.masterRevision != route.masterRevision ||
              !sameRendition(route.durationSeconds, other.durationSeconds))
            continue;
          final sample = _fresh(other, now);
          if (sample == null || !sample.source.knownSize || !sample.source.verified) continue;
          tiers.add(sample.source.tier);
          tiers.addAll(sample.source.measuredTiers);
        }
        tiers.remove(route.tier);
        sources.add(route.copyWith(measuredTiers: tiers.toList()..sort((a, b) => b.compareTo(a))));
      } else {
        sources.add(route);
      }
    }
    if (sources.length == film.sources.length &&
        sources.indexed.every((row) => identical(row.$2, film.sources[row.$1])))
      return film;
    return film.copyWith(sources: sources);
  }

  Film resolve(Film row, {bool includeSession = false}) {
    row = current(row);
    if (!row.indexed && !row.personal) return row;
    final source = (includeSession
        ? _session
        : _rememberEnabled()
        ? _recent
        : const <String, Film>{})[row.identity];
    final matched = source != null && _matches(row, source) ? _live(source) : null;
    if (row.personal) {
      if (matched == null || !matched.personal || matched.id != row.id) return row;
      final exact = {for (final route in matched.sources) route.url: route};
      return row.copyWith(sources: row.sources.map((route) => exact[route.url] ?? route).toList());
    }
    final builtin = _catalog[row.identity];
    final known = builtin != null && _matches(row, builtin) ? _live(builtin) : null;
    final playable = [
      if (known != null && known.sources.isNotEmpty) known,
      if (matched != null && matched.sources.isNotEmpty && !matched.personal) matched,
    ];
    if (playable.isEmpty) return row;
    final merged = mergeFilms(playable).single;
    return merged.copyWith(
      poster: row.poster.isNotEmpty ? row.poster : merged.poster,
      backdrop: row.backdrop.isNotEmpty ? row.backdrop : merged.backdrop,
      durationSeconds: row.durationSeconds > 0 ? row.durationSeconds : merged.durationSeconds,
    );
  }

  static bool _matches(Film row, Film checked) =>
      row.year == checked.year &&
      row.identity == checked.identity &&
      (row.id.isNotEmpty && row.id == checked.id || row.durationSeconds > 0 && checked.durationSeconds > 0) &&
      sameCut(row.durationSeconds, checked.durationSeconds);
}

bool _portableAsset(String value, String subfolder) {
  if (value.startsWith('$subfolder/') && !value.contains('\\') && !value.split('/').contains('..'))
    return true;
  final url = publicWeb(value);
  return url != null && !url.hasQuery && !url.hasFragment;
}

/// Saved rows are metadata, not a copy of the receiving player's transient routes.
Film librarySnapshot(Film film, {Film? bundled}) {
  final known = bundled != null && bundled.id == film.id && !film.personal ? bundled : null;
  final btBookmark = const ['bt:', 'bt-film:', 'bt-magnet:', 'bt-file:'].any(film.id.startsWith);
  final source = btBookmark
      ? null
      : film.personal
      ? film
      : known;
  final routes = (source?.sources ?? const <MovieSource>[])
      .where(
        (route) =>
            route.provider != 'BT' &&
            (_portableAsset(route.url, 'videos') ||
                film.personal && (isLocalPath(route.url) || webUri(route.url) != null)),
      )
      .map(
        (route) => route.copyWith(
          verified: false,
          masterRevision: '',
          measuredTiers: [],
          availableTiers: [],
          startupMs: 0,
          openingKbps: 0,
          discontinuities: 0,
        ),
      )
      .toList();
  final subtitles = (source?.subtitles ?? const <Caption>[])
      .where((track) => _portableAsset(track.url, 'subtitles') || film.personal && isLocalPath(track.url))
      .toList();
  return film.copyWith(
    indexed: film.indexed || routes.isEmpty,
    sources: routes,
    subtitles: subtitles,
    poster: _portableAsset(film.poster, 'images') ? film.poster : '',
    backdrop: _portableAsset(film.backdrop, 'images') ? film.backdrop : '',
    website: _portableAsset(film.website, 'websites') ? film.website : '',
  );
}
