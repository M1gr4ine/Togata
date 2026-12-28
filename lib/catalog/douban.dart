part of 'imdb_ratings.dart';

// The public snapshot is a separate, optional personal download. Keep the
// installed catalogue usable when it is missing, offline or changes format.
Future<bool> _refreshDouban(
  _Fetch fetch,
  String root,
  String profile,
  bool Function() current, {
  required bool manual,
}) async {
  final cache = File(p.join(profile, 'douban-catalog.json'));
  try {
    if (!await File(p.join(root, 'stations', 'douban-ids.json')).exists()) return false;
    if (!manual && await cache.exists()) {
      final age = DateTime.now().difference(await cache.lastModified());
      if (!age.isNegative && age < const Duration(days: 30) && await cache.length() > 2) return false;
    }
    final data = await fetch(
      Uri.https(
        'raw.githubusercontent.com',
        '/punk2898/netflix-douban-ratings-extension/main/data/douban-ratings.json',
      ),
      36 * 1024 * 1024,
    );
    if (!current()) return false;
    final selected = await _filterDouban(root, data);
    if (!current()) return false;
    if (await cache.exists() && selected.length * 2 < await cache.length()) return false;
    await _replace(cache, selected, current);
    return current();
  } on Exception {
    return false;
  }
}

Future<Uint8List> _filterDouban(String root, Uint8List data) => Isolate.run(() => _reduceDouban(root, data));

/// Work with one JSON object at a time. Decoding every alternate title into
/// objects at once would cause a large temporary allocation on phones.
Iterable<dynamic> _subjects(Uint8List bytes) sync* {
  var end = bytes.length;
  while (end > 0 && bytes[end - 1] <= 32) {
    end--;
  }
  if (end < 2 || bytes.first != 91 || bytes[end - 1] != 93) throw const FormatException();
  var start = -1, depth = 0;
  var quoted = false;
  for (var i = 0; i < bytes.length; i++) {
    final c = bytes[i];
    if (quoted && c == 92) {
      i++;
    } else if (c == 34) {
      quoted = !quoted;
    } else if (!quoted && c == 123) {
      if (depth++ == 0) start = i;
    } else if (!quoted && c == 125 && --depth == 0) {
      if (i - start > 65536) throw const FormatException();
      yield jsonDecode(utf8.decode(Uint8List.sublistView(bytes, start, i + 1)));
    }
  }
  if (quoted || depth != 0) throw const FormatException();
}

Uint8List _reduceDouban(String root, Uint8List bytes) {
  List<dynamic> rows(String file) {
    final source = File(p.join(root, '$file.json'));
    if (!source.existsSync()) return const [];
    return jsonDecode(source.readAsStringSync()) as List;
  }

  final ids = <String>{};
  final movies = <_MovieKey>{}, shows = <_MovieKey>{};
  void collect(List values, Set<_MovieKey> keys) {
    for (final row in values) {
      if (row case {'title': String title, 'year': int year}) keys.add((displayKey(title), year));
    }
  }

  collect(rows('discover'), movies);
  collect(rows('series'), shows);
  for (final site in rows('site-index')) {
    if (site case {'films': List films}) collect(films, movies);
  }
  for (final row in rows('stations/douban-ids')) {
    if (row case [String id, ...]) ids.add(id);
  }

  final selected = <List<Object>>[];
  final subject = RegExp(r'^https://movie\.douban\.com/subject/([1-9]\d{4,9})/?$');
  final seen = <String>{};
  for (final row in _subjects(bytes)) {
    if (row case {
      'title': String title,
      'year': int year,
      'votes': int votes,
      'doubanUrl': String url,
      'score': num value,
    }) {
      final id = subject.firstMatch(url)?[1];
      if (id == null ||
          title.isEmpty ||
          title.length > 160 ||
          title.contains('://') ||
          votes <= 0 ||
          year < 1880 ||
          year > 2200 ||
          readDoubanScore(id, value) == null)
        continue;
      final name = displayKey(title);
      final key = (name, year);
      final movie = movies.contains(key), show = shows.contains(key);
      if (!ids.contains(id) && (movie == show || name.length < 2)) continue;
      // A Douban season is its own subject. Never carry its score to a sibling
      // season through the one shared IMDb show ID.
      if (!seen.add(id)) continue;
      if (show && !movie && !ids.contains(id)) {
        selected.add([id, title, year, value]);
      } else {
        selected.add([id, title, year, '', value]);
      }
    }
  }
  final result = utf8.encode(jsonEncode(selected));
  if (selected.isEmpty || result.length > 8388608) throw const FormatException();
  return result;
}
