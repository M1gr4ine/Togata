import 'dart:math' as math;

import 'cut.dart';
import 'models.dart';

export 'cut.dart';

bool sameCut(int a, int b) => a <= 0 || b <= 0 || (a - b).abs() <= math.max(90, math.max(a, b) * .065);

bool matchingTimeline(int a, int b) => a > 0 && b > 0 && (a - b).abs() <= 3;

bool sameRendition(int previous, int candidate) =>
    previous <= 0 || candidate > 0 && (previous - candidate).abs() <= (previous ~/ 1000).clamp(3, 12);

// Different releases of the same film may trim logos or credits. Keep the
// stricter rendition check for automatic recovery and source verification.
bool samePlaybackTimeline(int previous, int candidate) =>
    previous <= 0 ||
    candidate > 0 && (previous - candidate).abs() <= (math.min(previous, candidate) ~/ 20).clamp(3, 90);

bool sameTitle(Film a, Film b) =>
    (b.year == 0 || a.year == b.year) &&
    [a.titleKey, a.originalKey].where((s) => s.isNotEmpty).any([b.titleKey, b.originalKey].contains);

bool sourceHasGrade(MovieSource route, int tier) =>
    route.knownSize &&
    (route.tier == tier || route.verified && route.hls && route.measuredTiers.contains(tier));

List<int> verifiedGrades(Film film, [Iterable<MovieSource>? active]) => {
  for (final route in active ?? film.sources)
    if (gradeEligible(film, route)) ...[route.tier, if (route.verified && route.hls) ...route.measuredTiers],
}.where((tier) => tier > 0).toList()..sort((a, b) => b.compareTo(a));

bool gradeEligible(Film film, MovieSource route) =>
    route.url.isNotEmpty &&
    route.knownSize &&
    (!film.indexed || route.provider == 'BT') &&
    (film.origin != 'Community' || route.verified) &&
    sameCut(film.durationSeconds, route.durationSeconds);

List<MovieSource> rankSources(
  Iterable<MovieSource> sources, {
  int preferredTier = 1080,
  int Function(String)? warmPriority,
}) {
  final ordered = sources.indexed.toList()
    ..sort((a, b) {
      final x = a.$2, y = b.$2;
      final groups = [
        (y.knownSize && y.tier == preferredTier ? 1 : 0) - (x.knownSize && x.tier == preferredTier ? 1 : 0),
        (y.local ? 1 : 0) - (x.local ? 1 : 0),
        (y.knownSize ? 1 : 0) - (x.knownSize ? 1 : 0),
        y.tier - x.tier,
        (x.frequentResets ? 1 : 0) - (y.frequentResets ? 1 : 0),
        y.width * y.height - x.width * x.height,
        (y.verified ? 1 : 0) - (x.verified ? 1 : 0),
        (warmPriority?.call(y.url) ?? 0) - (warmPriority?.call(x.url) ?? 0),
        (x.startupMs > 0 ? x.startupMs : 2147483647) - (y.startupMs > 0 ? y.startupMs : 2147483647),
      ];
      return groups.firstWhere((order) => order != 0, orElse: () => a.$1 - b.$1);
    });
  final result = ordered.map((row) => row.$2).toList();
  final peers = <(int, int, String, int, bool, bool, bool, int), List<int>>{};
  for (final (i, route) in result.indexed) {
    if (route.local || route.codec.isEmpty || route.megabits == 0) continue;
    final key = (
      route.width,
      route.height,
      route.codec,
      route.bitDepth,
      route.verified,
      route.knownSize,
      route.frequentResets,
      math.min(0, warmPriority?.call(route.url) ?? 0),
    );
    peers.putIfAbsent(key, () => []).add(i);
  }
  for (final group in peers.values) {
    final sorted = group.map((i) => result[i]).toList()..sort((a, b) => b.megabits.compareTo(a.megabits));
    for (final (i, slot) in group.indexed) {
      result[slot] = sorted[i];
    }
  }
  return result;
}

double resumeAt(
  double position,
  double previousDuration,
  int nextDuration, {
  bool saved = false,
  bool crossSource = false,
}) {
  if (!position.isFinite || position <= 0) return 0;
  final compatible = crossSource ? samePlaybackTimeline : sameRendition;
  if (nextDuration > 0 && (position >= nextDuration || !compatible(previousDuration.round(), nextDuration)))
    return 0;
  return saved ? math.max(0, position - 5) : position;
}

Film mergeDuringPlayback(Film current, Film incoming) {
  if (incoming.indexed || current.identity != incoming.identity || conflictingImdb(current, incoming))
    return current;
  final urls = current.sources.map((s) => s.url).toSet();
  return current.copyWith(
    imdb: current.imdb.isNotEmpty ? current.imdb : incoming.imdb,
    sources: [...current.sources, ...incoming.sources.where((s) => urls.add(s.url))],
  );
}

Film mergeFilmGroup(List<Film> group) {
  if (group.length == 1) return group.single;
  final ranked = group.indexed.toList()
    ..sort((a, b) {
      final x = a.$2, y = b.$2;
      int weight(Film film) =>
          (film.poster.startsWith('images/') || film.backdrop.startsWith('images/') ? 4 : 0) +
          (film.id.startsWith('feature:') ? 2 : 0) +
          (film.poster.isNotEmpty ? 1 : 0);
      final order = weight(y) - weight(x);
      if (order != 0) return order;
      final length = y.description.length - x.description.length;
      return length != 0 ? length : a.$1 - b.$1;
    });
  final rows = ranked.map((value) => value.$2).toList();
  final identified = rows.where((film) => film.imdb.isNotEmpty).firstOrNull;
  if (identified != null) rows.removeWhere((film) => conflictingImdb(identified, film));
  final best = rows.first;
  final indexed = rows.every((film) => film.indexed);
  final sources = <String, MovieSource>{};
  for (final route in rows.where((film) => indexed || !film.indexed).expand((film) => film.sources)) {
    final old = sources[route.url];
    int evidence(MovieSource value) =>
        (value.knownSize ? 100000 : 0) + (value.verified ? 50000 : 0) + value.width;
    if (old == null || evidence(route) > evidence(old)) sources[route.url] = route;
  }
  final runtimes = sources.values.map((s) => s.durationSeconds).where((s) => s > 0).toList();
  final curated = rows
      .where((film) => film.durationSeconds > 0 && film.id.startsWith('feature:'))
      .firstOrNull;
  final duration =
      curated?.durationSeconds ??
      (runtimes.isEmpty
          ? rows.where((film) => film.durationSeconds > 0).firstOrNull?.durationSeconds ?? 0
          : ([
              for (final value in runtimes) (value, runtimes.where((other) => sameCut(value, other)).length),
            ]..sort((a, b) => a.$2 == b.$2 ? a.$1 - b.$1 : b.$2 - a.$2)).first.$1);
  final seen = <String>{};
  String fill(String Function(Film) field) => rows.map(field).where((s) => s.isNotEmpty).firstOrNull ?? '';
  final douban = rows.map((f) => f.doubanId).where((v) => v.isNotEmpty).toSet();
  final scores = rows.map((f) => f.doubanScore).nonNulls.toSet();
  return best.copyWith(
    indexed: indexed,
    sources: sources.values.toList(),
    durationSeconds: duration,
    subtitles: rows
        .where(
          (film) =>
              identical(film, best) ||
              film.subtitles.isNotEmpty &&
                  matchingTimeline(duration, film.durationSeconds) &&
                  !conflictingFilmIds(best, film) &&
                  !PlaybackCut.of(best.sources.singleOrNull)
                      .conflicts(PlaybackCut.of(film.sources.singleOrNull)),
        )
        .expand((film) => film.subtitles)
        .where((s) => seen.add(s.url))
        .toList(),
    originalTitle: fill((film) => film.originalTitle),
    poster: fill((film) => film.poster),
    backdrop: fill((film) => film.backdrop),
    region: fill((film) => film.region),
    director: fill((film) => film.director),
    description: fill((film) => film.description),
    imdb: identified?.imdb,
    doubanId: douban.length == 1 ? douban.single : '',
    doubanScore: douban.length == 1 && scores.length == 1 ? scores.single : null,
    genres: rows.expand((film) => film.genres).toSet().take(6).toList(),
  );
}

List<Film> mergeFilms(Iterable<Film> films, {String query = ''}) {
  final groups = <String, List<Film>>{};
  for (final film in films) {
    if (film.indexed || film.sources.isNotEmpty) groups.putIfAbsent(film.identity, () => []).add(film);
  }
  final merged = <Film>[];
  for (final group in groups.values) {
    if (group.length == 1) {
      merged.add(group.single);
      continue;
    }
    final byId = <String, List<Film>>{};
    for (final film in group) {
      byId.putIfAbsent(film.imdb, () => []).add(film);
    }
    if (byId.keys.where((id) => id.isNotEmpty).length > 1) {
      merged.addAll(byId.values.map(mergeFilmGroup));
    } else {
      merged.add(mergeFilmGroup(group));
    }
  }
  if (query.isEmpty) return merged;
  final lookup = TitleQuery(splitTitle(query).title);
  final ranked =
      merged.indexed.map((entry) => (entry.$1, entry.$2, lookup.rank(entry.$2.searchNames))).toList()
        ..sort((a, b) {
          final x = a.$2, y = b.$2;
          final order = a.$3 - b.$3;
          if (order != 0) return order;
          final routes = y.sources.length - x.sources.length;
          if (routes != 0) return routes;
          final year = y.year - x.year;
          return year != 0 ? year : a.$1 - b.$1;
        });
  return [for (final entry in ranked) entry.$2];
}
