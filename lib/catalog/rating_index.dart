part of 'imdb_ratings.dart';

Future<_Titles> _loadTitles(String root, String profile) => Isolate.run(() => _Titles.read(root, profile));

typedef _MovieKey = (String, int);

/// Ambiguous keys remain blocked even when only one of the records has votes.
void _index<K>(Map<K, String> map, K key, String value) {
  map.update(key, (prior) => prior == value ? value : '', ifAbsent: () => value);
}

final class _Titles {
  final movies = <_MovieKey, String>{};
  final series = <String, String>{};
  final recent = <_MovieKey, String>{};
  final byDouban = <_MovieKey, String>{};
  final doubanSeries = <_MovieKey, String>{};
  final doubanTitles = <_MovieKey, String>{};
  final doubanIds = <String, String>{};
  final doubanScores = <String, double>{};
  final ids = <String>{};
  int requiredCount = 0;

  _Titles();

  _Titles.read(String root, String profile, {List<dynamic>? newReleases}) {
    List<dynamic> rows(String name, {bool local = false}) {
      final file = File(p.join(local ? profile : p.join(root, 'stations'), '$name.json'));
      try {
        if (FileSystemEntity.typeSync(file.path, followLinks: false) != FileSystemEntityType.file ||
            file.lengthSync() > 8388608)
          return const [];
        final value = jsonDecode(file.readAsStringSync());
        return value is List ? value : const [];
      } on Exception {
        return const [];
      }
    }

    void addId(String id) {
      if (imdbIdentifier(id).isNotEmpty) ids.add(id);
    }

    for (final row in rows('bt-features')) {
      if (row case [String id, ...]) addId(id);
    }
    for (final name in ['bt-international', 'bt-upgrades', 'bt-russia', 'bt-qhd']) {
      for (final row in rows(name)) {
        if (row case {'imdb': String id}) addId(id);
      }
    }
    for (final row in [...rows('movie-ids'), ...rows('bt-series'), ...rows('imdb-aliases', local: true)]) {
      switch (row) {
        case [String title, int year, String id] when imdbIdentifier(id).isNotEmpty && year >= 1880:
          final key = displayKey(title);
          if (key.isNotEmpty) _index(movies, (key, year), id);
          ids.add(id);
        case [String key, String id, ...] when imdbIdentifier(id).isNotEmpty:
          _index(series, key, id);
          ids.add(id);
      }
    }
    requiredCount = ids.length;
    final bySubject = <String, String>{};
    for (final row in rows('douban-ids')) {
      switch (row) {
        case [String douban, String id]
            when doubanIdentifier(douban).isNotEmpty && imdbIdentifier(id).isNotEmpty:
          _index(doubanIds, id, douban);
          _index(bySubject, douban, id);
        case [String douban, String title, int year] when doubanIdentifier(douban).isNotEmpty:
          _index(doubanTitles, (displayKey(title), year), douban);
      }
    }
    for (final row in [
      ...rows('douban-scores'),
      ...rows('douban-catalog', local: true),
      ...rows('douban-scores', local: true),
    ]) {
      if (row case [String douban, String title, int year, num value]) {
        final score = readDoubanScore(douban, value);
        if (score == null || year < 1880 || title.isEmpty) continue;
        _index(doubanSeries, (displayKey(title), year), douban);
        doubanScores.putIfAbsent(douban, () => score);
      }
      if (row case [String douban, String title, int year, String ref, num value]) {
        final id = bySubject[douban] ?? ref;
        final score = readDoubanScore(douban, value);
        if (score == null || year < 1880 || title.isEmpty) continue;
        doubanScores.putIfAbsent(douban, () => score);
        _index(doubanTitles, (displayKey(title), year), douban);
        if (imdbIdentifier(id).isNotEmpty) {
          _index(doubanIds, id, douban);
          _index(byDouban, (douban, year), id);
          ids.add(id);
        }
      }
    }
    for (final row in newReleases ?? rows('imdb-recent', local: true)) {
      if (row case [String title, int year, String id, String douban]
          when year >= 1880 && imdbIdentifier(id).isNotEmpty) {
        final key = displayKey(title);
        if (key.length >= 3) _index(recent, (key, year), id);
        if (doubanIdentifier(douban).isNotEmpty) {
          _index(byDouban, (douban, year), id);
          _index(doubanIds, id, douban);
        }
        ids.add(id);
      }
    }
  }

  String? identify(CatalogItem item) {
    if (item.imdb.isNotEmpty) return item.imdb;
    if (item is! Film || item.personal || item.id.startsWith('bt-')) return null;
    if (item.isSeries || item.isEpisode) {
      return series[item.id.split(':').last.split('.').first];
    }
    final year = item.year;
    final name = (item.titleKey, year);
    final original = (item.originalKey, year);
    final known = movies[name];
    final other = item.originalKey.isEmpty ? null : movies[original];
    if (known != null && other != null && known != other) return null;
    final confirmed = known ?? other;
    final douban = item.doubanId.isNotEmpty ? item.doubanId : doubanTitles[name];
    final linked = douban == null ? null : byDouban[(douban, year)];
    if (confirmed != null) return linked != null && linked != confirmed ? null : confirmed;
    if (linked != null) return linked;
    var match = recent[name];
    if (item.originalKey.isNotEmpty) {
      for (final alias in item.originalTitle.split(_aliasBreak).take(8)) {
        final key = displayKey(alias);
        final id = movies[(key, year)] ?? recent[(key, year)];
        if (id == null) continue;
        if (match != null && match != id) return null;
        match = id;
      }
    }
    return match;
  }

  double? doubanScore(CatalogItem item, String? imdb) {
    if (item is Film && item.personal) return null;
    if (item is Film && (item.isSeries || item.isEpisode)) {
      final sep = item.isEpisode ? item.title.lastIndexOf(' · ') : -1;
      final key = sep < 0 ? item.titleKey : displayKey(item.title.substring(0, sep));
      return doubanScores[doubanSeries[(key, item.year)]];
    }
    final linked = doubanIds[imdb];
    if (item is Film && item.doubanId.isNotEmpty) {
      final expected = doubanTitles[(item.titleKey, item.year)];
      if ((linked != null && linked != item.doubanId) || (expected != null && expected != item.doubanId))
        return null;
      return readDoubanScore(item.doubanId, item.doubanScore) ?? doubanScores[item.doubanId];
    }
    if (linked != null) return doubanScores[linked];
    if (item is! Film || item.isSeries || item.isEpisode || item.id.startsWith('bt-')) return null;
    final id = doubanTitles[(item.titleKey, item.year)];
    if (id == null || id.isEmpty) return null;
    final expected = byDouban[(id, item.year)];
    if (expected != null && imdb != null && expected != imdb) return null;
    return doubanScores[id];
  }
}

final _aliasBreak = RegExp(r'[,，/、|]');

/// This is a fixed public release index. No catalogue terms go in the request.
Uri _releaseUri() {
  final from = DateTime.now().toUtc().year - 3;
  const host = 'query.wikidata.org';
  return Uri.https(host, '/sparql', {
    'format': 'json',
    'query':
        '''SELECT DISTINCT ?imdb (YEAR(?date) AS ?year) ?name ?douban WHERE {
  ?item wdt:P31 wd:Q11424; wdt:P345 ?imdb; wdt:P577 ?date .
  FILTER(?date >= "$from-01-01T00:00:00Z"^^xsd:dateTime && STRSTARTS(?imdb,"tt"))
  ?item rdfs:label ?name .
  FILTER(LANG(?name) IN ("zh-cn","zh-hans","zh","en"))
  OPTIONAL { ?item wdt:P4529 ?douban }
}''',
  });
}

List<List<Object>> _releaseRows(Uint8List data) {
  final response = jsonDecode(utf8.decode(data));
  if (response case {'results': {'bindings': List bindings}}) {
    final rows = <List<Object>>[];
    for (final row in bindings) {
      if (row case {
        'imdb': {'value': String id},
        'year': {'value': String date},
        'name': {'value': String title},
      }) {
        final year = int.tryParse(date);
        if (year == null ||
            year < 1880 ||
            year > 2200 ||
            imdbIdentifier(id).isEmpty ||
            title.isEmpty ||
            title.length > 180 ||
            title.contains('://'))
          continue;
        final douban = switch (row) {
          {'douban': {'value': String value}} => doubanIdentifier(value),
          _ => '',
        };
        rows.add([title, year, id, douban]);
      }
    }
    if (rows.isNotEmpty && rows.length <= 80000) return rows;
  }
  throw const FormatException('新片编号表无效');
}
