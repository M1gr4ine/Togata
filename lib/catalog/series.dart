part of 'online.dart';

const seriesCategories = {'国产剧': '国产剧', '欧美剧': '欧美剧', '日本剧': '日剧', '韩国剧': '韩剧', '香港剧': '港剧', '台湾剧': '台剧'};

bool _restrictedSeries(String value) => _paid.hasMatch(value) || _early.hasMatch(value);

final _seriesPreview = RegExp(
  r'预告|預告|片花|花絮|解说|解說|片段|幕后|幕後|\b(?:trailers?|teaser|promo|sample|excerpt|clips?|preview|making of)\b',
  caseSensitive: false,
);

bool _blockedSeriesText(String value) => _restrictedSeries(value) || _seriesPreview.hasMatch(value);

final _episodeNumber = RegExp(r'^第0*(\d+)集$');
// Some 魔都 listings join a numeric episode label directly to the HTTPS address.
final _episodePrefix = RegExp(r'^(?:([^$]{1,80})\$|(第\d+(?:-\d+)?集))(?=https://)');

// Preserve multipart episodes and named chapters. A missing number is never filled in.
String episodeLabel(String raw) {
  final text = plainText(raw, limit: 80);
  final match = _episodeNumber.firstMatch(text);
  return match == null ? text : '第${match[1]}集';
}

String? numberedLabel(String raw, Map<String, int> seen) {
  final text = episodeLabel(raw);
  if (!isSearchTerm(text) || _blockedSeriesText(text)) return null;
  final occurrence = seen.update(text, (v) => v + 1, ifAbsent: () => 1);
  return occurrence == 1 ? text : '$text（$occurrence）';
}

int seriesYear(JsonMap row) => _yearOf(_str(row, 'vod_year'));

bool seriesEligible(SourceRule rule, JsonMap row) => _MovieParser(rule)._eligible(row, series: true);

typedef _Listing = ({String provider, int id, String poster});

final class _Show {
  _Show(this.card, this.listings, this.labels);

  final Film card;
  final List<_Listing> listings;
  // Consecutive seasons store just their count, not hundreds of thousands of strings.
  final Object labels;

  Iterable<String> get episodes sync* {
    if (labels case int count) {
      for (var n = 1; n <= count; n++) {
        yield '第${n}集';
      }
    } else {
      yield* labels as List<String>;
    }
  }

  Film episode(String label, String poster) => card.copyWith(
    id: 'episode:${card.id.substring(7)}.${stableId(label)}',
    title: '${card.title} · $label',
    poster: poster,
    credit: '',
  );
}

final class SeriesDirectory {
  SeriesDirectory(List<JsonMap> rows, List<SourceRule> rules) {
    final providers = {for (final rule in rules) Uri.parse(rule.url).host: rule};
    for (final row in rows) {
      final listings = <_Listing>[];
      for (final item in (row['sites'] as List).cast<JsonMap>()) {
        final host = item['host'] as String;
        final poster = jsonText(item['poster']);
        final provider = providers[host]!.id;
        _providers.add(provider);
        listings.add((
          provider: provider,
          id: item['id'] as int,
          poster: isSiteCover(poster, expectedHost: siteCoverHosts[host]) ? poster : '',
        ));
      }
      final first = listings.first;
      final labels = row['episodes'];
      final count = labels is int ? labels : (labels as List).length;
      final names = (row['sites'] as List).cast<JsonMap>().map((item) => providers[item['host']]!.name);
      final card = Film(
        id: 'series:${first.provider}-${first.id}',
        title: row['title'] as String,
        year: row['year'] as int,
        region: row['region'] as String,
        genres: jsonStrings(row['genres']),
        poster: first.poster,
        credit: [count == 0 ? '待更新' : '可选 $count 集', names.join(' / ')].join(' · '),
        origin: 'Community',
        indexed: true,
      );
      _shows[card.id] = _Show(card, listings, labels is int ? labels : jsonStrings(labels));
    }
    _index = TitlePostings(_shows.values.toList(), (show) => show.card.searchKey);
  }

  final _shows = <String, _Show>{};
  final _providers = <String>{};
  late final TitlePostings<_Show> _index;

  bool available(Set<String> enabled) => _providers.any(enabled.contains);

  Iterable<Film> btCards(TitleQuery key) => _index.candidates(key).map((show) => show.card);

  // Check the local directory without materializing every episode of a long show.
  Film? continuingSeries(Film episode, {required bool finished}) {
    final show = _shows[episode.parentSeriesId];
    if (show == null || episode.year != show.card.year) return null;
    final prefix = '${show.card.title} · ';
    if (!episode.title.startsWith(prefix)) return null;
    final label = episode.title.substring(prefix.length);
    if (show.episode(label, '').id != episode.id) return null;
    final labels = show.labels;
    if (labels is int) {
      final number = int.tryParse(_episodeNumber.firstMatch(label)?[1] ?? '');
      if (number == null || number < 1 || label != '第${number}集' || number > labels) return null;
      if (finished && number == labels) return null;
    } else {
      final list = labels as List<String>;
      final index = list.indexOf(label);
      if (index < 0 || finished && index == list.length - 1) return null;
    }
    return show.card;
  }

  List<Film> btEpisodes(Film card) {
    final show = _shows[card.id];
    if (show == null) return const [];
    return [for (final label in show.episodes) show.episode(label, '')];
  }

  Iterable<String> get covers => _shows.values.expand((s) => s.listings.map((l) => l.poster));

  Iterable<Film> cards(TitleQuery key, Set<String> enabled) sync* {
    if (!available(enabled)) return;
    for (final show in _index.candidates(key)) {
      final site = show.listings.where((s) => enabled.contains(s.provider)).firstOrNull;
      if (site != null)
        yield site.poster == show.card.poster ? show.card : show.card.copyWith(poster: site.poster);
    }
  }

  List<Film> episodesOf(Film card, Set<String> enabled) {
    final show = _shows[card.id];
    if (show == null) return const [];
    final site = show.listings.where((s) => enabled.contains(s.provider)).firstOrNull;
    return site == null ? [] : [for (final label in show.episodes) show.episode(label, site.poster)];
  }
}

// Within one group repeated labels distinguish chapters. Across groups they are alternative routes.
Map<String, List<MovieSource>> seriesRoutes(SourceRule rule, JsonMap row) {
  final routes = <String, List<MovieSource>>{};
  final names = _str(row, 'vod_play_from').split(r'$$$');
  for (final (i, group) in _str(row, 'vod_play_url').split(r'$$$').indexed) {
    if (i < names.length && _blockedSeriesText(names[i])) continue;
    final seen = <String, int>{};
    for (final entry in group.split('#')) {
      final prefix = _episodePrefix.firstMatch(entry);
      if (prefix == null) continue;
      final url = entry.substring(prefix.end).trim();
      if (!isProviderMedia(url)) continue;
      final uri = Uri.parse(url);
      if (!uri.path.toLowerCase().endsWith('.m3u8') || _blockedSeriesText(uri.pathSegments.join('/')))
        continue;
      final label = numberedLabel(prefix[1] ?? prefix[2]!, seen);
      if (label == null) continue;
      final options = routes.putIfAbsent(label, () => []);
      if (!options.any((route) => route.url == url)) {
        options.add(MovieSource(label: '${rule.name} · $label', url: url, provider: rule.id));
      }
    }
  }
  return routes;
}

extension _SeriesLookup on _MacCms {
  Future<Map<String, List<MovieSource>>> _episodeRoutes(_Show show, int id) async {
    final rows = await _rows({'ids': '$id'}, details: true);
    final row = rows.where((r) => _str(r, 'vod_id') == '$id').firstOrNull;
    if (row == null ||
        !_eligible(row, series: true) ||
        seriesCategories[_str(row, 'type_name')] != show.card.genres.first ||
        displayKey(plainText(_str(row, 'vod_name'))) != show.card.titleKey ||
        seriesYear(row) != show.card.year) {
      throw const FormatException('站点剧目已变更或不可用。');
    }
    return seriesRoutes(rule, row);
  }
}

extension SeriesLookup on OnlineCatalog {
  Future<List<Film>> refreshEpisodes(Film card, List<SourceRule> rules) async {
    final show = _series()._shows[card.id];
    if (show == null) return const [];
    final fetch = _fetch;
    if (fetch == null) throw const HttpException('未配置在线连接');
    final issues = <String>[];
    final labels = <String>{};
    for (final rule in rules) {
      for (final site in show.listings.where((s) => s.provider == rule.id)) {
        try {
          final routes = await _lookupSlots.run(() => _MacCms(fetch, rule)._episodeRoutes(show, site.id));
          labels.addAll(routes.keys);
        } on Exception catch (error) {
          issues.add('${rule.name} ${_reason(error)}');
        }
      }
    }
    if (labels.isEmpty && issues.isNotEmpty) throw FormatException(issues.join('，'));
    return [for (final label in labels) show.episode(label, card.poster)];
  }

  Stream<OnlineUpdate> _resolveEpisode(Film film, List<SourceRule> rules, int target) async* {
    if (film.isSeries) return;
    await _ensureSites();
    final key = film.id.substring('episode:'.length).split('.').first;
    final show = _series()._shows['series:$key'];
    final label = film.title.replaceFirst('${show?.card.title} · ', '');
    if (show == null ||
        !film.title.startsWith('${show.card.title} · ') ||
        show.episode(label, '').id != film.id ||
        film.year != show.card.year) {
      yield const OnlineUpdate('电视剧', done: true, issue: '剧集不在当前目录中，请重新选集。');
      return;
    }
    final sites = [
      for (final rule in rules)
        for (final site in show.listings.where((s) => s.provider == rule.id)) (rule, site),
    ];
    if (sites.isEmpty) {
      yield const OnlineUpdate('电视剧', done: true, issue: '请启用收录本剧的片源。');
      return;
    }
    yield* _combine<OnlineUpdate>([
      for (final (rule, site) in sites)
        (emit, live) async {
          try {
            final fetch = _fetch;
            if (fetch == null) throw const HttpException('未配置在线连接');
            final routes = await _lookupSlots.run(() => _MacCms(fetch, rule)._episodeRoutes(show, site.id));
            if (!live()) return;
            final options = routes[label];
            if (options == null) throw const FormatException('站点没有这一集的可用线路。');
            String? issue;
            var valid = 0;
            for (final route in options) {
              if (!live()) return;
              try {
                final checked = await _measure(film, route, target, 1);
                if (checked == null || !sameCut(film.durationSeconds, checked.durationSeconds)) {
                  issue ??= '该集未通过播放检查。';
                  continue;
                }
                emit(OnlineUpdate(rule.name, film: checked, valid: ++valid, matched: 1));
              } on Exception catch (error) {
                issue ??= _reason(error);
              }
            }
            emit(
              OnlineUpdate(rule.name, done: true, valid: valid, matched: 1, issue: valid == 0 ? issue : null),
            );
          } on Exception catch (error) {
            emit(OnlineUpdate(rule.name, done: true, issue: _reason(error)));
          }
        },
    ]);
  }
}
