import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import 'models.dart';

part 'rating_index.dart';
part 'douban.dart';

const _downloadLimit = 24 * 1024 * 1024;
const _cacheLimit = 4 * 1024 * 1024;

typedef _Fetch = Future<Uint8List> Function(Uri uri, int limit);

/// One local snapshot per profile. IMDb votes are never packaged or synced.
final class ImdbRatings {
  ImdbRatings({this.fetch});
  ImdbRatings.fromScores(Map<String, double> scores, {Map<String, double> douban = const {}})
    : fetch = null,
      _scores = Map.unmodifiable(scores),
      _douban = Map.unmodifiable(douban);

  final _Fetch? fetch;
  Map<String, double> _scores = const {}, _douban = const {};
  _Titles _titles = _Titles();
  final _listeners = <void Function()>{};
  String? _content;
  File? _cache;
  Future<void>? _updating;
  DateTime? updated, _lastAttempt;
  int _generation = 0;
  Set<String> _arrivals = const {};
  HttpClient? _automaticClient;

  bool get available => _scores.isNotEmpty;
  bool get canUpdate => _cache != null;
  bool get updating => _updating != null;

  void addListener(void Function() listener) => _listeners.add(listener);
  void removeListener(void Function() listener) => _listeners.remove(listener);
  void _notify() {
    for (final listener in _listeners.toList()) {
      listener();
    }
  }

  double? score(CatalogItem item) => available ? _scores[_titles.identify(item)] : null;

  double? doubanScore(CatalogItem item) {
    final id = _titles.identify(item);
    return _douban[id] ?? _titles.doubanScore(item, id);
  }

  Future<void> open(String content, String profile) async {
    stopAutomatic();
    _updating = null;
    _scores = const {};
    _douban = const {};
    _titles = _Titles();
    updated = _lastAttempt = null;
    _content = content;
    final cache = _cache = File(p.join(profile, 'imdb-ratings.json'));
    final (titles, scores, stamp) = await Isolate.run(() => _restore(content, cache.path));
    if (!identical(cache, _cache)) return;
    _titles = titles;
    _scores = scores;
    updated = stamp;
  }

  void stopAutomatic() {
    _generation++;
    _arrivals = const {};
    _automaticClient?.close(force: true);
    _automaticClient = null;
  }

  Future<void> onArrivals(List<Film> films) async {
    if (!canUpdate || films.isEmpty) return;
    _arrivals = {
      for (final film in films)
        if (imdbIdentifier(film.imdb).isNotEmpty) film.imdb,
    };
    final now = DateTime.now();
    bool within(DateTime? stamp, Duration duration) =>
        stamp != null && !stamp.isAfter(now) && now.difference(stamp) < duration;
    if (updating) return;
    if (within(updated, const Duration(days: 1))) {
      await _matchNewIds();
      return;
    }
    if (within(_lastAttempt, const Duration(hours: 1))) return;
    _lastAttempt = now;
    try {
      await _refresh(_generation);
    } on Exception {
      // A subsequent catalogue refresh can retry. Keep the last good snapshot.
    }
  }

  // A second batch on the same day may carry IDs absent from both the bundled
  // catalogue and the recent release index. Reuse today's compressed download.
  Future<void> _matchNewIds() async {
    final missing = _arrivals.where((id) => !_titles.ids.contains(id) && !_scores.containsKey(id)).toSet();
    if (missing.isEmpty) return;
    final generation = _generation;
    final cache = _cache!;
    final titles = _titles;
    final stamp = updated!;
    try {
      final archive = File(p.join(cache.parent.path, 'imdb-ratings.tsv.gz'));
      if (!await archive.exists() ||
          await archive.length() > _downloadLimit ||
          (await archive.lastModified()).difference(stamp).abs() > const Duration(minutes: 5))
        return;
      final extra = await _extract(await archive.readAsBytes(), missing);
      if (generation != _generation || !identical(titles, _titles) || !identical(cache, _cache)) return;
      titles.ids.addAll(missing);
      if (extra.isNotEmpty) {
        _scores = {..._scores, ...extra};
        _notify();
      }
    } on Exception {
      // A missing archive just defers these IDs to the next daily refresh.
    }
  }

  Future<void> refresh() => _refresh(null);

  Future<void> _refresh(int? generation) {
    final running = _updating;
    if (running != null) return running;
    late final Future<void> update;
    update = _download(generation).whenComplete(() {
      if (!identical(_updating, update)) return;
      _updating = null;
      _notify();
    });
    _updating = update;
    _notify();
    return update;
  }

  Future<void> _download(int? generation) async {
    final cache = _cache;
    if (cache == null) throw StateError('评分缓存没有初始化');
    final client = HttpClient()
      ..userAgent = 'TogataFilmIndex/3.2 (https://github.com/M1gr4ine/Togata)'
      ..connectionTimeout = const Duration(seconds: 15);
    if (generation != null) _automaticClient = client;
    final download = fetch ?? (Uri uri, int limit) => _get(client, uri, limit);
    final content = _content!;
    bool current() => identical(cache, _cache) && (generation == null || generation == _generation);
    final previous = _titles;
    final douban = _refreshDouban(download, content, cache.parent.path, current, manual: generation == null);
    try {
      final (bytes, releases) = await (
        download(Uri.https('datasets.imdbws.com', '/title.ratings.tsv.gz'), _downloadLimit),
        _recent(download),
      ).wait;
      await douban;
      if (current()) await _import(bytes, releases, generation, keepArchive: true);
    } on ParallelWaitError {
      throw const HttpException('IMDb 评分表暂时无法下载');
    } finally {
      if (await douban && current() && identical(_titles, previous)) {
        final titles = await _loadTitles(content, cache.parent.path);
        if (current()) _titles = titles;
      }
      if (identical(_automaticClient, client)) _automaticClient = null;
      client.close(force: true);
    }
  }

  Future<void> importGzip(Uint8List bytes) => _import(bytes, null, null);

  Future<void> _import(
    Uint8List bytes,
    List<List<Object>>? releases,
    int? generation, {
    bool keepArchive = false,
  }) async {
    final cache = _cache;
    final content = _content;
    if (cache == null || content == null) throw StateError('评分缓存没有初始化');
    bool current() => identical(cache, _cache) && (generation == null || generation == _generation);
    if (!current()) return;
    if (bytes.length > _downloadLimit) throw const FormatException('评分表过大');
    final ids = _arrivals;
    final path = cache.parent.path;
    final (titles, scores, json) = await _parseSnapshot(content, path, bytes, releases, ids);
    if (!current()) return;
    if (keepArchive) {
      await _replace(File(p.join(path, 'imdb-ratings.tsv.gz')), bytes, current);
    }
    if (!current()) return;
    if (releases != null) {
      final index = File(p.join(path, 'imdb-recent.json'));
      await _replace(index, utf8.encode(jsonEncode(releases)), current);
    }
    if (!current()) return;
    await _replace(cache, json, current);
    if (!current()) return;
    _titles = titles;
    _scores = scores;
    updated = DateTime.now();
    if (!updating) _notify();
  }
}

Future<void> _replace(File file, Uint8List bytes, bool Function() current) async {
  final pending = File('${file.path}.$pid.${DateTime.now().microsecondsSinceEpoch}.tmp');
  await pending.create(exclusive: true);
  try {
    await pending.writeAsBytes(bytes, flush: true);
    if (current()) await pending.rename(file.path);
  } finally {
    if (await pending.exists()) await pending.delete();
  }
}

Future<Uint8List> _get(HttpClient client, Uri url, int limit) async {
  final request = await client.getUrl(url);
  request.followRedirects = false;
  final response = await request.close().timeout(const Duration(seconds: 35));
  if (response.statusCode != HttpStatus.ok || response.contentLength > limit) {
    throw const HttpException('评分数据暂时无法下载');
  }
  final bytes = BytesBuilder(copy: false);
  await for (final chunk in response.timeout(const Duration(seconds: 30))) {
    if (bytes.length + chunk.length > limit) throw const FormatException('评分表过大');
    bytes.add(chunk);
  }
  return bytes.takeBytes();
}

Future<List<List<Object>>?> _recent(_Fetch download) async {
  try {
    final bytes = await download(_releaseUri(), 16 * 1024 * 1024);
    return await Isolate.run(() => _releaseRows(bytes));
  } on Exception {
    // Wikidata is optional. A failed lookup still allows an IMDb refresh.
    return null;
  }
}

(_Titles, Map<String, double>, DateTime?) _restore(String root, String path) {
  final titles = _Titles.read(root, p.dirname(path));
  try {
    final file = File(path);
    if (FileSystemEntity.typeSync(path, followLinks: false) == FileSystemEntityType.file &&
        file.lengthSync() <= _cacheLimit) {
      final data = jsonDecode(file.readAsStringSync());
      if (data is! Map<String, dynamic>) throw const FormatException();
      final scores = <String, double>{};
      for (final MapEntry(key: id, value: score) in data.entries) {
        if (imdbIdentifier(id).isEmpty || score is! num || score < 1 || score > 10) {
          throw const FormatException();
        }
        scores[id] = score.toDouble();
      }
      if (scores.isNotEmpty) return (titles, scores, file.lastModifiedSync());
    }
  } on Exception {
    // A corrupt IMDb cache must not block the separate Douban index.
  }
  return (titles, const <String, double>{}, null);
}

// Keep live listeners, HTTP clients and pending futures out of the isolate closure.
Future<(_Titles, Map<String, double>, Uint8List)> _parseSnapshot(
  String root,
  String profile,
  Uint8List bytes,
  List<List<Object>>? releases,
  Set<String> arrivals,
) => Isolate.run(() => _readSnapshot(root, profile, bytes, releases, arrivals));

Future<(_Titles, Map<String, double>, Uint8List)> _readSnapshot(
  String root,
  String profile,
  Uint8List bytes,
  List<List<Object>>? releases,
  Set<String> arrivals,
) async {
  final titles = _Titles.read(root, profile, newReleases: releases);
  titles.ids.addAll(arrivals);
  final scores = await _extractScores(bytes, titles.ids);
  final json = utf8.encode(jsonEncode(scores));
  if (scores.isEmpty || scores.length * 2 < titles.requiredCount || json.length > _cacheLimit) {
    throw const FormatException('IMDb 评分表不完整');
  }
  return (titles, scores, json);
}

Future<Map<String, double>> _extract(Uint8List bytes, Set<String> ids) =>
    Isolate.run(() => _extractScores(bytes, ids));

Future<Map<String, double>> _extractScores(Uint8List bytes, Set<String> ids) async {
  final scores = <String, double>{};
  int total = 0;
  final decoded = Stream<List<int>>.value(bytes).transform(gzip.decoder).map((chunk) {
    total += chunk.length;
    if (total > 96 * 1024 * 1024) throw const FormatException('评分表解压后过大');
    return chunk;
  });
  final lines = decoded.transform(utf8.decoder).transform(const LineSplitter());
  bool header = true;
  await for (final line in lines) {
    if (header) {
      if (line != 'tconst\taverageRating\tnumVotes') throw const FormatException('IMDb 评分表头不匹配');
      header = false;
      continue;
    }
    final tab = line.indexOf('\t');
    if (tab < 0 || line.length > 80) throw const FormatException('IMDb 评分行不完整');
    final id = line.substring(0, tab);
    if (!ids.contains(id)) continue;
    final fields = line.split('\t');
    if (fields.length != 3) throw const FormatException();
    final score = double.tryParse(fields[1]);
    final votes = int.tryParse(fields[2]);
    if (score == null ||
        !score.isFinite ||
        score < 1 ||
        score > 10 ||
        votes == null ||
        votes < 1 ||
        scores.containsKey(id))
      throw const FormatException('IMDb 评分数据无效');
    scores[id] = score;
  }
  return scores;
}
