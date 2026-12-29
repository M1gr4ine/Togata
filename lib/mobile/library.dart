import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import '../catalog/catalog.dart';
import '../catalog/network_rules.dart';
import '../downloads.dart';
import '../environment.dart';
import '../profile.dart';
import '../transport.dart';
import '../worker.dart';
import 'media.dart';

class MobileLibrary extends ChangeNotifier {
  MobileLibrary._(
    this.paths,
    this.profile,
    this.catalog,
    this.net,
    this.btCache,
    this.channel,
    this._opened,
    this._coversEnabled,
  );
  static Future<MobileLibrary> open(
    String content,
    String profilePath, {
    MethodChannel channel = const MethodChannel('app.togata/mobile'),
    String? btCache,
  }) async {
    final root = p.normalize(content);
    final cache = btCache ?? p.join(profilePath, 'bt');
    if (!p.isAbsolute(root) || p.basename(root) != 'content' || !p.isAbsolute(profilePath)) {
      throw const FormatException('片库和资料目录必须是绝对路径，片库目录名需要是 content。');
    }
    if (!p.isAbsolute(cache)) throw const FormatException('BT 缓存目录必须是绝对路径。');
    final paths = Paths(p.dirname(root), p.normalize(profilePath));
    final profile = await Profile.open(paths);
    final net = CatalogWeb(
      profile.networkRules,
      paths.cache,
      vpnRoutes: Platform.isIOS
          ? RustRelay.vpnRoutes
          : (address) async => await channel.invokeMethod<bool>('vpnRoutes', address.rawAddress) == true,
    );
    try {
      final catalog = await Catalog.open(
        paths.content,
        fetch: net.fetch,
        probe: probeMobileSource,
        rememberOnline: false,
      );
      await catalog.ratings.open(paths.content, paths.profile);
      net.approveCovers(catalog.bundledCoverUrls);
      profile.bind(catalog);
      await importPrevious(profile, catalog);
      _restoreImportedVideos(profile);
      final history = File(p.join(paths.profile, 'mobile-opened.json'));
      final opened = <Film>[];
      if (await history.exists()) {
        try {
          final data = jsonDecode(await history.readAsString());
          if (data is List) {
            for (final row in data.take(100)) {
              if (row is Map<String, dynamic>) {
                final film = Film.fromJson(row);
                if (film.id.isNotEmpty && film.title.isNotEmpty) opened.add(profile.restore(film));
              }
            }
          }
        } on FormatException {
          // A corrupt optional journal does not prevent opening the library.
        } on TypeError {
          // Ignore invalid journal entries.
        }
      }
      final preferences = File(p.join(paths.profile, 'mobile-preferences.json'));
      var coversEnabled = false;
      if (await preferences.exists()) {
        try {
          final data = jsonDecode(await preferences.readAsString());
          coversEnabled = data is Map && data['coversEnabled'] == true;
        } on FormatException {
          // Invalid optional settings fall back to offline covers.
        }
      }
      return MobileLibrary._(paths, profile, catalog, net, cache, channel, opened, coversEnabled);
    } catch (_) {
      net.dispose();
      await profile.close();
      rethrow;
    }
  }

  // Shared history drops device-only relative references. Reattach only
  // matching local entries in memory, leaving the portable snapshot unchanged.
  static void _restoreImportedVideos(Profile profile) {
    final local = {
      for (final film in profile.imports)
        if (film.personal && film.sources.length == 1 && _videoRef.hasMatch(film.sources.single.url))
          film.id: film,
    };
    if (local.isEmpty) return;
    Film restore(Film saved) => saved.personal && saved.sources.isEmpty ? local[saved.id] ?? saved : saved;
    profile.replaceSyncedLists(profile.watchlist.map(restore).toList(), [
      for (final entry in profile.history)
        Viewed(
          restore(entry.film),
          entry.position,
          entry.duration,
          entry.updated,
          entry.finished,
          source: entry.source,
        ),
    ]);
  }

  final Paths paths;
  final Profile profile;
  final Catalog catalog;
  final CatalogWeb net;
  final String btCache;
  final MethodChannel channel;
  MediaTransport createBtTransfer() => RustBt();
  late final downloads = MovieDownloads(
    paths.profile,
    mobile: true,
    add: (film) async {
      await addMobileImports([film]);
    },
  );
  final List<Film> _opened;
  BtCatalog? _bt;
  Future<BtCatalog>? _loadingBt;
  Future<void> _historyWriter = Future.value();
  List<Film> get opened => List.unmodifiable(_opened);
  bool _coversEnabled;
  bool get coversEnabled => _coversEnabled;
  int _coverRouteRevision = 0;
  int get coverRouteRevision => _coverRouteRevision;
  int get coverRoute => profile.networkRules['group:海报'] ?? 0;
  Future<void> _preferencesWriter = Future.value();

  Future<void> setCoverRoute(int mode) async {
    final draft = NetworkRuleDraft(net)..select('group:海报', mode);
    await draft.save(this);
  }

  void resetNetwork() {
    net.cancelCovers();
    net.resetConnections();
    _coverRouteRevision++;
    notifyListeners();
  }

  List<String> coverCandidates(Film film) {
    return [film.poster, film.backdrop, film.fallbackPoster]
        .where((path) {
          if (path.isEmpty) return false;
          final web = publicWeb(path);
          if (web != null) return coversEnabled && catalog.allowsCover(path, enabled: enabled);
          if (path.contains('://')) return false;
          try {
            final local = p.isAbsolute(path) ? p.normalize(path) : paths.asset(path);
            // FileImage handles missing files asynchronously and tries the next cover.
            return p.isWithin(paths.content, local);
          } on FormatException {
            return false;
          }
        })
        .toSet()
        .toList();
  }

  Set<String> get enabled => profile.enabled;
  bool _arrivalsStarted = false;

  void startArrivals() {
    _arrivalsStarted = true;
    _configureArrivals();
  }

  void _configureArrivals() {
    if (!_arrivalsStarted) return;
    unawaited(
      catalog.arrivals.configure(
        enabled: enabled,
        custom: profile.custom.toList(),
        cacheDirectory: paths.cache,
        onChanged: () {
          net.approveCovers(catalog.arrivals.films.map((film) => film.poster));
          notifyListeners();
        },
      ),
    );
  }

  Future<void> setSources(Set<String> values) => saveMobileSources(values, profile.custom.toList());

  Future<void> saveMobileSources(Set<String> values, List<SourceRule> custom) async {
    if (values.length > siteLimit || custom.length > siteLimit) {
      throw const FormatException('最多启用 40 个站点，最多保存 40 个自定义片源。');
    }
    final previous = (profile.online, profile.selectedSites, profile.custom.toList());
    profile.online = true;
    profile.selectedSites = values.toSet();
    profile.custom
      ..clear()
      ..addAll(custom);
    try {
      await profile.save();
    } catch (_) {
      profile.online = previous.$1;
      profile.selectedSites = previous.$2;
      profile.custom
        ..clear()
        ..addAll(previous.$3);
      rethrow;
    }
    catalog.clearOnlineObservations();
    _configureArrivals();
    notifyListeners();
  }

  Future<void> remember(
    Film film,
    int positionMs,
    int durationMs, {
    bool finished = false,
    HistorySource? source,
  }) async {
    if (!profile.record(film, positionMs / 1000, durationMs / 1000, finished: finished, source: source))
      return;
    await profile.save();
    notifyListeners();
  }

  Future<void> clearProgress() async {
    profile.clearProgress();
    notifyListeners();
    await profile.save();
  }

  String? internalUrl(Film film, MovieSource source) {
    if (source.provider == 'BT') {
      if (source.hls || film.isEpisode) return null;
      final magnet = cleanMagnet(source.url);
      if (magnet != null) return film.personal ? source.url : magnet;
      return film.personal ? importedMediaPath(source.url, torrent: true) : null;
    }
    if (film.personal && source.provider.isEmpty) {
      if (source.url.startsWith('imports/')) {
        return source.hls ? null : importedMediaPath(source.url);
      }
      if (mobileVideoLink(source.url)) return source.url;
    }
    if (film.isEpisode && !enabled.contains(source.provider)) return null;
    if (source.verified && publicWeb(source.url)?.scheme == 'https' && isProviderMedia(source.url))
      return source.url;
    if (!enabled.contains(source.provider)) return null;
    return playableUrl(film, source);
  }

  Future<BtCatalog> torrents() => _bt != null
      ? Future.value(_bt)
      : _loadingBt ??= catalog
            .loadBt()
            .then((value) {
              _bt = value;
              return value;
            })
            .whenComplete(() => _loadingBt = null);

  // Only opaque relative names are saved. Resolve again at every open because
  // the iOS application container may change after an upgrade or restore.
  String? importedMediaPath(String ref, {bool torrent = false}) {
    if (!(torrent ? _torrentRef : _videoRef).hasMatch(ref)) return null;
    try {
      if (FileSystemEntity.typeSync(paths.profile, followLinks: false) != FileSystemEntityType.directory) {
        return null;
      }
      final root = Directory(paths.profile).resolveSymbolicLinksSync();
      final directory = p.join(root, 'imports');
      final path = p.join(directory, ref.substring('imports/'.length));
      if (FileSystemEntity.typeSync(directory, followLinks: false) != FileSystemEntityType.directory ||
          FileSystemEntity.typeSync(path, followLinks: false) != FileSystemEntityType.file)
        return null;
      final file = File(path);
      if (!p.equals(path, file.resolveSymbolicLinksSync())) return null;
      final size = file.lengthSync();
      return size > 0 && size <= (torrent ? 8 << 20 : 16 << 30) ? path : null;
    } on FileSystemException {
      return null;
    }
  }

  int _importRevision = 0;
  int get importRevision => _importRevision;
  bool _savingImports = false;

  void refreshAfterSync() {
    _configureArrivals();
    _importRevision++;
    notifyListeners();
  }

  Future<int> addMobileImports(Iterable<Film> movies) async {
    final seen = profile.imports.map((item) => item.id).toSet();
    final additions = <Film>[];
    for (final film in movies) {
      if (!film.personal ||
          film.sources.length != 1 ||
          film.sources.single.provider.isNotEmpty ||
          film.id.isEmpty ||
          film.title.isEmpty ||
          internalUrl(film, film.sources.single) == null) {
        throw const FormatException('影片来源无效。');
      }
      if (seen.add(film.id)) additions.add(film);
    }
    if (additions.isNotEmpty) await _replaceImports([...additions, ...profile.imports]);
    return additions.length;
  }

  Future<void> removeMobileImport(Film movie) async {
    if (!profile.imports.contains(movie)) return;
    final remaining = profile.imports.where((f) => f != movie).toList();
    await _replaceImports(remaining);
    for (final route in movie.sources) {
      if (remaining.any((f) => f.sources.any((r) => r.url == route.url))) continue;
      final path = importedMediaPath(route.url);
      if (path != null) await File(path).delete();
    }
  }

  Future<void> _replaceImports(List<Film> updated) async {
    if (_savingImports) throw StateError('正在保存个人片库。');
    _savingImports = true;
    final previous = profile.imports.toList();
    profile.imports
      ..clear()
      ..addAll(updated);
    try {
      await profile.save();
    } catch (_) {
      profile.imports
        ..clear()
        ..addAll(previous);
      rethrow;
    } finally {
      _savingImports = false;
    }
    _importRevision++;
    notifyListeners();
  }

  Future<void> toggle(Film film) async {
    profile.toggle(film);
    notifyListeners();
    await profile.save();
  }

  Future<void> setLight(bool light) async {
    profile.light = light;
    notifyListeners();
    await profile.save();
  }

  Future<void> setCovers(bool enabled) async {
    if (!enabled) net.cancelCovers();
    _coversEnabled = enabled;
    notifyListeners();
    final snapshot = jsonEncode({'coversEnabled': enabled});
    _preferencesWriter = _preferencesWriter
        .catchError((_) {})
        .then((_) => atomicWrite(p.join(paths.profile, 'mobile-preferences.json'), utf8.encode(snapshot)));
    await _preferencesWriter;
  }

  String? playableUrl(Film film, MovieSource source) {
    if (film.origin == 'Community' || source.hls || source.url.isEmpty) return null;
    final url = source.url;
    final uri = publicWeb(url);
    if (uri == null || uri.scheme != 'https') return null;
    if (!RegExp(r'\.(mp4|m4v|mkv|webm|mov)$', caseSensitive: false).hasMatch(uri.path)) return null;
    return url;
  }

  Future<bool> openVideo(Film film, MovieSource source, {String? player}) async {
    final url = playableUrl(film, source);
    if (url == null) return false;
    final accepted =
        await channel.invokeMethod<bool>('openVideo', {'url': url, 'title': film.title, 'player': ?player}) ??
        false;
    if (accepted && player != 'share') {
      _opened.removeWhere((old) => sameFilm(old, film));
      _opened.insert(0, film);
      if (_opened.length > 100) _opened.length = 100;
      notifyListeners();
      await _writeOpened();
    }
    return accepted;
  }

  Future<void> clearOpened() async {
    _opened.clear();
    notifyListeners();
    await _writeOpened();
  }

  Future<void> _writeOpened() {
    final snapshot = jsonEncode([for (final film in _opened) film.toJson()]);
    _historyWriter = _historyWriter
        .catchError((_) {})
        .then((_) => atomicWrite(p.join(paths.profile, 'mobile-opened.json'), utf8.encode(snapshot)));
    return _historyWriter;
  }

  Future<void> shutdown() async {
    await downloads.cancel();
    _arrivalsStarted = false;
    catalog.arrivals.dispose();
    await _historyWriter;
    await _preferencesWriter;
    await profile.close();
    net.dispose();
  }
}

// The top search bar can query the same shelf before the grid is mounted.
extension MobileBrowse on MobileLibrary {
  List<Film> browse({
    String scope = '全部',
    String query = '',
    Iterable<Film> verified = const [],
    String genre = '',
    String region = '',
    String period = '',
    Set<String> genres = const {},
    Set<String> regions = const {},
    Set<String> periods = const {},
    Set<String> ratings = const {},
    Set<String> doubanRatings = const {},
    Set<int> tiers = const {},
    int tier = 0,
    CatalogSort sort = CatalogSort.recommended,
  }) {
    CatalogFilter filter(String scope) => CatalogFilter(
      scope: scope,
      genre: genre,
      region: region,
      period: period,
      genres: genres,
      regions: regions,
      periods: periods,
      ratings: ratings,
      doubanRatings: doubanRatings,
      tiers: tiers,
      tier: tier,
      sort: sort,
    );
    final term = query.trim();
    List<Film> select(String scope, [Iterable<Film> additions = const []]) {
      return term.isEmpty
          ? catalog.browse(filter: filter(scope), additions: additions, enabled: enabled)
          : catalog.search(term, filter: filter(scope), additions: additions, enabled: enabled, limit: 1000);
    }

    if (scope == '已核验 BT') return select('在线', verified);
    final personal = scope == '个人片库' || scope == '个人';
    var films = select(scope, personal ? profile.imports : const []);
    if (scope == '全部' && profile.imports.isNotEmpty) {
      final local = select('个人片库', profile.imports);
      if (local.isNotEmpty) {
        final combined = [...local, ...films];
        films = sort != CatalogSort.recommended
            ? select('在线', combined)
            : term.isEmpty
            ? combined
            : mergeFilms(combined, query: term).take(1000).toList();
      }
    }
    if ((tier == 0 && tiers.isEmpty) || (scope != '全部' && scope != '典藏')) return films;
    final extra = verified.toList();
    return extra.isEmpty ? films : select('在线', films.followedBy(extra));
  }
}

extension MobileNetworkSave on NetworkRuleDraft {
  Future<bool> save(MobileLibrary library, {BtNetwork? bt}) async {
    final profile = library.profile;
    final routesChanged = changed;
    final beforeBt = profile.btNetwork;
    if (!routesChanged && (bt == null || bt == beforeBt)) return false;
    final before = {...profile.networkRules};
    profile.btNetwork = bt ?? beforeBt;
    profile.networkRules
      ..clear()
      ..addAll(values);
    try {
      await profile.save();
    } catch (_) {
      profile.btNetwork = beforeBt;
      profile.networkRules
        ..clear()
        ..addAll(before);
      if (routesChanged) library.resetNetwork();
      rethrow;
    }
    if (routesChanged) library.resetNetwork();
    return routesChanged;
  }
}

extension MobileVersionPlayback on MobileLibrary {
  String? playbackUrl(Film film, MovieSource source, {BtOption? option}) {
    if (!film.isEpisode || source.provider != 'BT') return internalUrl(film, source);
    if (source.hls || option == null || option.episodeFile.isEmpty || option.magnet != source.url) {
      return null;
    }
    return cleanMagnet(source.url);
  }
}

final _videoRef = RegExp(
  r'^imports/[a-f0-9]{32}\.(mp4|m4v|mkv|webm|mov|avi|flv|mpeg|mpg|m2ts|ts|wmv|ogv|vob)$',
);
final _torrentRef = RegExp(r'^imports/[a-f0-9]{32}\.torrent$');

bool mobileVideoLink(String value) {
  final url = publicWeb(value);
  return url != null &&
      url.scheme == 'https' &&
      isProviderMedia(value) &&
      !url.path.toLowerCase().endsWith('.mpd');
}
