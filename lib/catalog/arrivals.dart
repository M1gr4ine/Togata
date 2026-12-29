part of 'online.dart';

// Cache only directory metadata. Resolve the provider ID again at playback.
const _perSite = 120;
final _movieCategory = RegExp(r'电影|電影|剧情|喜剧|科幻|动作|爱情|悬疑|犯罪|恐怖|惊悚|纪录|记录片|战争|动画|冒险|奇幻|灾难|家庭片|历史|西部片|武侠片');

final class _Arrival {
  const _Arrival(this.id, this.updated, this.film);
  final int id, updated;
  final Film film;

  JsonMap toJson() => {
    'id': id,
    'updated': updated,
    'title': film.title,
    'year': film.year,
    'originalTitle': film.originalTitle,
    'director': film.director,
    'region': film.region,
    'genres': film.genres,
    'description': film.description,
    'poster': film.poster,
    'durationSeconds': film.durationSeconds,
    if (film.imdb.isNotEmpty) 'imdb': film.imdb,
    if (film.doubanId.isNotEmpty) 'doubanId': film.doubanId,
    if (film.doubanScore != null) 'doubanScore': film.doubanScore,
  };

  static _Arrival? read(JsonMap data, SourceRule rule) {
    final id = jsonInt(data['id']), updated = jsonInt(data['updated']);
    final title = jsonText(data['title']), year = jsonInt(data['year']);
    final seconds = jsonInt(data['durationSeconds']);
    if (id <= 0 ||
        id > 999999999999999999 ||
        updated <= 0 ||
        !isSearchTerm(title) ||
        year < 1880 ||
        year > DateTime.now().year + 1 ||
        seconds != 0 && seconds < rule.minimumSeconds ||
        seconds > 86400)
      return null;
    final douban = doubanIdentifier(jsonText(data['doubanId']));
    final image = jsonText(data['poster']);
    final poster = publicWeb(image);
    final safePoster =
        poster != null &&
        poster.scheme == 'https' &&
        !poster.hasQuery &&
        !poster.hasFragment &&
        image.length <= 1024 &&
        !isProviderMedia(image) &&
        coversAllowed(image, [rule]);
    String text(String value, int max) => value.contains('://') ? '' : trimLength(value, max);
    return _Arrival(
      id,
      updated,
      Film(
        id: 'online:${stableId('${displayKey(title)}$year')}',
        title: title,
        year: year,
        imdb: imdbIdentifier(jsonText(data['imdb'])),
        doubanId: douban,
        doubanScore: readDoubanScore(douban, data['doubanScore']),
        originalTitle: text(jsonText(data['originalTitle']), 180),
        director: text(jsonText(data['director']), 180),
        region: text(jsonText(data['region']), 60),
        genres: jsonStrings(data['genres'])
            .take(5)
            .map((v) => text(v, 32))
            .where((v) => v.isNotEmpty)
            .toList(),
        durationSeconds: seconds,
        description: text(jsonText(data['description']), 600),
        poster: safePoster ? image : '',
        indexed: true,
        origin: 'Community',
      ),
    );
  }
}

int _updatedAt(String raw, int now, int? previous) {
  final number = int.tryParse(raw);
  final stamp = number == null
      ? DateTime.tryParse(raw)?.millisecondsSinceEpoch
      : number < 10000000000
      ? number * 1000
      : number;
  return stamp != null && stamp > 0 && stamp <= now + const Duration(days: 1).inMilliseconds
      ? stamp
      : previous ?? now;
}

// Keep JSON decoding and movie filtering off the frame loop.
Future<({List<_Arrival> rows, bool more, String head})> _readUpdates(
  Uint8List bytes,
  SourceRule rule,
  int page,
  Map<int, int> previous,
  int now,
) => Isolate.run(() {
  final body = _document(bytes);
  final raw = body['list'];
  if (raw is! List || !const {'1', '200', ''}.contains(_str(body, 'code'))) {
    throw const FormatException('片源未返回更新目录。');
  }
  final parser = _MovieParser(rule);
  final rows = <_Arrival>[];
  var overlap = false;
  for (final row in raw.take(100).whereType<JsonMap>()) {
    if (!parser._eligible(row)) continue;
    final type = row['type'];
    final category = _str(row, 'type_name').isNotEmpty
        ? _str(row, 'type_name')
        : type is JsonMap
        ? _str(type, 'type_name')
        : '';
    if (category.isNotEmpty && !_movieCategory.hasMatch(category)) continue;
    final film = parser._film(row);
    if (film == null || !film.sources.any((s) => s.url.startsWith('https://'))) continue;
    final id = int.parse(_str(row, 'vod_id'));
    final updated = _updatedAt(_str(row, 'vod_time'), now, previous[id]);
    final entry = _Arrival.read(_Arrival(id, updated, film).toJson(), rule);
    if (entry == null) continue;
    rows.add(entry);
    if (previous[id] == updated) overlap = true;
  }
  final pages = int.tryParse(_str(body, 'pagecount')) ?? 1;
  // A site's front page may be entirely TV episodes. We can still recognize
  // that page next time without storing any of those titles or playback URLs.
  final head = page != 1
      ? ''
      : stableId(
          jsonEncode([
            for (final row in raw.take(100).whereType<JsonMap>())
              [_str(row, 'vod_id'), _str(row, 'vod_time')],
          ]),
        );
  return (rows: rows, more: raw.isNotEmpty && page < pages && !overlap, head: head);
});

final class CatalogArrivals {
  CatalogArrivals(this._fetch, this._select, this._featured, {this.onRefresh, this.onStop});
  final Future<void> Function(List<Film>)? onRefresh;
  final void Function()? onStop;
  final CatalogFetch? _fetch;
  final List<SourceRule> Function(Set<String>?, {List<SourceRule> custom}) _select;
  final List<Film> _featured;
  final _entries = <String, List<_Arrival>>{};
  final _heads = <String, String>{};
  final _indices = <String, SiteRows>{};
  final _slots = _Slots(3);
  List<SourceRule> _rules = const [];
  List<Film> _films = const [];
  List<Film> get films => _films;
  int _generation = 0, _revision = 0;
  String _directory = '';
  void Function()? _onChanged;
  Timer? _timer;
  Future<void>? _running;
  bool _disposed = false;

  Future<void> configure({
    required Set<String> enabled,
    required List<SourceRule> custom,
    required String cacheDirectory,
    required void Function() onChanged,
  }) async {
    if (_disposed) return;
    _onChanged = onChanged;
    final rules = _select(enabled, custom: custom);
    if (_directory == cacheDirectory &&
        _rules.length == rules.length &&
        rules.indexed.every(
          (row) =>
              row.$2.id == _rules[row.$1].id &&
              row.$2.featureOnly == _rules[row.$1].featureOnly &&
              row.$2.directoryOnly == _rules[row.$1].directoryOnly,
        )) {
      await _running;
      return;
    }
    _generation++;
    onStop?.call();
    _timer?.cancel();
    _running = null;
    final retained = rules.map((rule) => rule.id).toSet();
    _entries.removeWhere((id, _) => _directory != cacheDirectory || !retained.contains(id));
    _heads.removeWhere((id, _) => !_entries.containsKey(id));
    _directory = cacheDirectory;
    _rules = rules;
    if (_films.isNotEmpty) _publish();
    if (rules.isEmpty) return;
    _timer = Timer.periodic(const Duration(minutes: 30), (_) => unawaited(refresh()));
    await refresh();
  }

  Future<void> refresh() {
    if (_disposed || _rules.isEmpty) return Future.value();
    final generation = _generation;
    return _running ??= _refresh(generation).whenComplete(() {
      if (generation == _generation) _running = null;
    });
  }

  Future<void> _refresh(int generation) async {
    final rules = _rules;
    final restored = await Future.wait([
      for (final rule in rules.where((r) => !_entries.containsKey(r.id))) _restore(rule, _directory),
    ]);
    if (generation != _generation) return;
    for (final (id, rows) in restored) {
      _entries[id] = rows;
    }
    if (restored.any((pair) => pair.$2.isNotEmpty)) _publish();
    final fetch = _fetch;
    if (fetch == null) return;
    await Future.wait([
      for (final rule in rules)
        _slots.run(() async {
          if (generation != _generation) return;
          final before = _entries[rule.id] ?? const <_Arrival>[];
          final previous = {for (final row in before) row.id: row.updated};
          final next = <int, _Arrival>{};
          final mac = _MacCms(fetch, rule);
          final now = DateTime.now().millisecondsSinceEpoch;
          String? head;
          for (var page = 1; page <= 4 && generation == _generation; page++) {
            try {
              final bytes = await readLimited(fetch, mac._address({'ac': 'detail', 'pg': '$page'}));
              if (generation != _generation) return;
              final batch = await _readUpdates(bytes, rule, page, previous, now);
              if (page == 1) head = batch.head;
              for (final row in batch.rows) {
                next.putIfAbsent(row.id, () => row);
              }
              if (!batch.more || next.length >= _perSite || head == _heads[rule.id]) break;
            } catch (_) {
              // Later pages and other sites can fail independently.
              head = null;
              break;
            }
          }
          if (generation != _generation) return;
          if (head != null) _heads[rule.id] = head;
          if (next.isEmpty) return;
          for (final row in before) {
            next.putIfAbsent(row.id, () => row);
          }
          final rows = _ordered(next.values).take(_perSite).toList();
          final data = jsonEncode(rows);
          if (data == jsonEncode(before)) return;
          _entries[rule.id] = rows;
          _publish();
          await _save(rule, data, generation);
        }),
    ]);
    // One check per completed round, including a day when the same titles are
    // still on the front page but have since received their first votes.
    if (generation == _generation && _films.isNotEmpty) {
      unawaited(onRefresh?.call(_films));
    }
  }

  Iterable<_Arrival> _ordered(Iterable<_Arrival> rows) {
    final ordered = rows.indexed.toList()
      ..sort((a, b) {
        final order = b.$2.updated.compareTo(a.$2.updated);
        return order == 0 ? a.$1 - b.$1 : order;
      });
    return ordered.map((row) => row.$2);
  }

  void _publish() {
    _revision++;
    _indices.clear();
    for (final rule in _rules) {
      _indices[rule.id] = SiteRows([
        for (final row in _entries[rule.id] ?? const <_Arrival>[])
          SiteRow(row.film.title, row.film.year, [row.id], row.film.poster, row.film.region, row.film.genres),
      ]);
    }
    _films = _merge(_rules);
    _onChanged?.call();
  }

  List<Film> forSelection(Set<String>? enabled) {
    if (enabled == null || _rules.every((rule) => enabled.contains(rule.id))) return films;
    return _merge(_rules.where((rule) => enabled.contains(rule.id) || enabled.contains(rule.url)));
  }

  List<Film> _merge(Iterable<SourceRule> rules) {
    final rows = _ordered(rules.expand((rule) => _entries[rule.id] ?? const <_Arrival>[]));
    final cards = rows.map((row) => row.film).toList();
    if (cards.isEmpty) return const [];
    final ids = cards.map((film) => film.identity).toSet();
    return List.unmodifiable(
      mergeFilms([...cards, ..._featured.where((film) => ids.contains(film.identity))]),
    );
  }

  void dispose() {
    _disposed = true;
    _generation++;
    onStop?.call();
    _timer?.cancel();
    _onChanged = null;
  }

  File _cache(String path, SourceRule rule) => File(p.join(path, 'arrivals-v1-${rule.id}.json'));

  Future<(String, List<_Arrival>)> _restore(SourceRule rule, String path) async {
    final empty = (rule.id, const <_Arrival>[]);
    if (!p.isAbsolute(path)) return empty;
    try {
      final file = _cache(path, rule);
      if (await FileSystemEntity.type(path, followLinks: false) != FileSystemEntityType.directory ||
          await FileSystemEntity.type(file.path, followLinks: false) != FileSystemEntityType.file ||
          await file.length() > 1 << 20)
        return empty;
      final data = jsonDecode(await file.readAsString());
      if (data is! List || data.length > _perSite) return empty;
      return (
        rule.id,
        data.whereType<JsonMap>().map((row) => _Arrival.read(row, rule)).whereType<_Arrival>().toList(),
      );
    } on Exception {
      return empty;
    }
  }

  Future<void> _save(SourceRule rule, String data, int generation) async {
    final path = _directory;
    if (!p.isAbsolute(path) || generation != _generation) return;
    final file = _cache(path, rule);
    final part = File('${file.path}.${DateTime.now().microsecondsSinceEpoch}.part');
    var created = false;
    try {
      await Directory(path).create(recursive: true);
      if (await FileSystemEntity.type(path, followLinks: false) != FileSystemEntityType.directory) return;
      await part.create(exclusive: true);
      created = true;
      await part.writeAsString(data, flush: true);
      if (generation == _generation) {
        await part.rename(file.path);
        created = false;
      }
    } on FileSystemException {
      // A read-only cache must not prevent browsing fresh entries.
    } finally {
      if (created) {
        try {
          await part.delete();
        } on FileSystemException {
          // The cache may have been cleared.
        }
      }
    }
  }
}
