import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import '../catalog/browse_options.dart' as options;
import '../catalog/catalog.dart';
import '../catalog/network_rules.dart';
import '../catalog/protection.dart';
import '../downloads.dart';
import '../environment.dart';
import '../player/bt_protection.dart';
import '../profile.dart';
import '../source_updates.dart';
import '../transport.dart';
import '../ui/library_movies.dart';
import '../worker.dart';
import 'media.dart';
import 'quality.dart' show mobileQuality;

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
      policy: () => profile.networkPolicy,
      onBlocked: profile.recordProtection,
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
      await catalog.ratings.open(paths.content, paths.profile, network: net);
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
          otherCuts: entry.otherCuts,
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
    policy: () => profile.mediaPolicy,
    onBlocked: net.onBlocked,
    add: (film) async {
      await addMobileImports([film]);
    },
  );
  late final sourceUpdates = SourceUpdates(
    profile,
    net,
    busy: () => downloads.active,
    beforeChange: _stopMobileProbes,
    invalidate: () => _refreshNetworkRules(this),
  );
  final List<Film> _opened;
  BtCatalog? _bt;
  BtCatalog? get bt => _bt;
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
    catalog.ratings.stopAutomatic();
    catalog.clearOnlineObservations();
    mobileQuality(this).resetNetwork();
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
    unawaited(_prepareSeriesHistory());
  }

  // The discovery tab can open before the user ever visits the library.
  Future<void> _prepareSeriesHistory() async {
    if (catalog.sitesIndexed || !profile.history.any((entry) => entry.film.isEpisode)) return;
    try {
      await catalog.prepareDirectory(enabled);
    } on Exception {
      // A missing local directory still leaves individual episodes playable.
      return;
    }
    if (_arrivalsStarted) notifyListeners();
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
    final removed = profile.history.toList();
    profile.clearProgress();
    notifyListeners();
    try {
      await profile.save();
    } catch (_) {
      _restoreRemovedHistory(removed);
      notifyListeners();
      rethrow;
    }
  }

  Future<void> removeHistory(Film film) async {
    final removed = profile.history.where((entry) => sameProgressFilm(entry.film, film)).toList();
    profile.removeRecord(film);
    notifyListeners();
    try {
      await profile.save();
    } catch (_) {
      _restoreRemovedHistory(removed);
      notifyListeners();
      rethrow;
    }
  }

  void _restoreRemovedHistory(List<Viewed> removed) {
    final history = [...profile.history];
    for (final entry in removed) {
      if (!history.any((current) => sameProgressFilm(current.film, entry.film))) history.add(entry);
    }
    history.sort((a, b) => b.updated.compareTo(a.updated));
    profile.replaceSyncedLists(profile.watchlist, history.take(300).toList());
  }

  Future<bool> restoreHistory(Viewed entry) async {
    if (profile.history.length >= 300 ||
        profile.history.any((row) => sameProgressFilm(row.film, entry.film))) {
      return false;
    }
    final history = [...profile.history, entry]..sort((a, b) => b.updated.compareTo(a.updated));
    profile.replaceSyncedLists(profile.watchlist, history);
    notifyListeners();
    try {
      await profile.save();
    } catch (_) {
      if (identical(profile.last(entry.film), entry)) profile.removeRecord(entry.film);
      notifyListeners();
      rethrow;
    }
    return true;
  }

  Future<void> removeFrame(Frame frame) => removeFrames([frame]);

  Future<void> removeFrames(Iterable<Frame> frames) async {
    final selected = frames.toSet();
    final removed = [for (final (index, frame) in profile.frames.indexed) if (selected.contains(frame)) (index, frame)];
    profile.frames.removeWhere(selected.contains);
    notifyListeners();
    try {
      await profile.save();
    } catch (_) {
      for (final (index, frame) in removed) {
        if (!profile.frames.any((current) => current.name == frame.name)) {
          profile.frames.insert(index.clamp(0, profile.frames.length), frame);
        }
      }
      notifyListeners();
      rethrow;
    }
  }

  Future<void> clearFrames() => removeFrames(profile.frames.toList());

  Future<void> clearCoverCache() async {
    try {
      await net.clearCovers();
    } finally {
      // Clearing cancels pending cover requests even when disk cleanup fails.
      _coverRouteRevision++;
      notifyListeners();
    }
  }

  Future<int> coverCacheBytes() async {
    final directory = Directory(paths.cache);
    final type = await FileSystemEntity.type(directory.path, followLinks: false);
    if (type == FileSystemEntityType.notFound) return 0;
    if (type == FileSystemEntityType.link) throw const FileSystemException('封面目录不能是链接。');
    var bytes = 0;
    await for (final file in directory.list(followLinks: false)) {
      if (file is File && isCoverCacheFileName(p.basename(file.path))) bytes += (await file.stat()).size;
    }
    return bytes;
  }

  String? internalUrl(Film film, MovieSource source) {
    if (source.provider == 'BT') {
      if (source.hls || film.isEpisode) return null;
      final magnet = cleanMagnet(source.url);
      if (magnet != null) return film.personal ? source.url : magnet;
      return film.personal ? importedMediaPath(source.url, torrent: true) : null;
    }
    if (source.provider.isEmpty) {
      if (film.personal && source.url.startsWith('imports/')) {
        return source.hls ? null : importedMediaPath(source.url);
      }
      if (!film.personal && (film.isEpisode || !source.verified)) return null;
      return mobileVideoLink(source.url) ? source.url : null;
    }
    if (source.verified) {
      return enabled.contains(source.provider) && isProviderMedia(source.url) ? source.url : null;
    }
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
    unawaited(_prepareSeriesHistory());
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

  Future<void> toggle(Film film, {bool btSeries = false}) async {
    profile.toggle(film, btSeries: btSeries);
    notifyListeners();
    await profile.save();
  }

  Future<void> setLight(bool light) async {
    profile.light = light;
    notifyListeners();
    await profile.save();
  }

  Future<void> setAutoPip(bool enabled) async {
    await profile.setAutoPip(enabled);
    notifyListeners();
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
    if (film.origin == 'Community' || source.hls) return null;
    if (source.provider.isNotEmpty && !enabled.contains(source.provider)) return null;
    final url = source.url;
    final uri = publicWeb(url);
    if (uri == null || uri.scheme != 'https') return null;
    if (!RegExp(r'\.(mp4|m4v|mkv|webm|mov)$', caseSensitive: false).hasMatch(uri.path)) return null;
    return url;
  }

  Future<bool> openVideo(Film film, MovieSource source, {String? player}) async {
    final url = playableUrl(film, source);
    if (url == null) return false;
    final policy = profile.mediaPolicy;
    if (policy.fixedProxy != null || policy.action(Uri.parse(url).host) != null) {
      profile.recordProtection(ProtectionEvent.externalRestricted);
      throw WorkerProblem(
        policy.fixedProxy != null
            ? '外部播放器无法保证使用固定代理，已暂停外部播放和分享。'
            : profile.strictProtection
            ? '严格防护已暂停外部播放和分享，请使用内置播放器。'
            : '外部播放器无法执行此域名的网络规则，已停止交接链接。',
      );
    }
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
    _arrivalsStarted = false;
    sourceUpdates.dispose();
    await downloads.cancel();
    catalog.arrivals.dispose();
    await _historyWriter;
    await _preferencesWriter;
    await profile.close();
    net.dispose();
  }
}

// The top search bar can query the same shelf before the grid is mounted.
extension MobileBrowse on MobileLibrary {
  LibraryMovies browse({
    String scope = '全部',
    String query = '',
    Iterable<Film> online = const [],
    Iterable<Film> verified = const [],
    List<int> Function(Film)? grades,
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
    final term = query.trim();
    final directory = bt;
    final combined = scope == '全部' && directory != null;
    CatalogFilter filter(String scope) => CatalogFilter(
      scope: scope,
      query: term,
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
      sort: combined ? CatalogSort.recommended : sort,
    );
    if (scope == '电视剧' || options.btSeriesScopes.contains(scope)) {
      final series = filter('电视剧');
      final matchedOnly = scope == '已匹配编号';
      if (directory == null) {
        return LibraryMovies(matchedOnly ? const [] : catalog.browse(filter: series, enabled: enabled));
      }
      return LibraryMovies(catalog.browseBtSeries(directory, filter: series, matchedOnly: matchedOnly));
    }
    List<BtTitle> titles(BtCatalog data) => data.browse(
      BtFilter(
        query: term,
        genre: genre,
        region: region,
        period: period,
        genres: genres,
        regions: regions,
        periods: periods,
        ratings: ratings,
        doubanRatings: doubanRatings,
        tier: tier,
        tiers: tiers,
        sort: combined ? CatalogSort.recommended : sort,
        russian: scope == '只看俄站' || scope == '俄站升级',
        upgrades: scope == '原片升级' || scope == '俄站升级',
      ),
    );
    if (options.btScopes.contains(scope)) {
      return LibraryMovies(directory == null ? const [] : titles(directory));
    }

    List<Film> select(String scope, [Iterable<Film> additions = const []]) {
      return term.isEmpty
          ? catalog.browse(filter: filter(scope), additions: additions, enabled: enabled)
          : catalog.search(term, filter: filter(scope), additions: additions, enabled: enabled, limit: 1000);
    }

    final ordinary = scope == '普通目录' ? '全部' : scope;
    final personal = ordinary == '个人片库' || ordinary == '个人';
    var films = select(ordinary, personal ? profile.imports : const []);
    if (ordinary == '全部' && profile.imports.isNotEmpty) {
      final local = select('个人片库', profile.imports);
      if (local.isNotEmpty) {
        final withImports = [...local, ...films];
        films = sort != CatalogSort.recommended
            ? select('在线', withImports)
            : term.isEmpty
            ? withImports
            : mergeFilms(withImports, query: term).take(1000).toList();
      }
    }
    if ((tier > 0 || tiers.isNotEmpty) && (ordinary == '全部' || ordinary == '典藏')) {
      final extra = verified.toList();
      if (extra.isNotEmpty) films = select('在线', films.followedBy(extra));
    }
    if (online.isNotEmpty && (scope == '全部' || scope == '普通目录')) {
      films = select('在线', [...online, ...films]);
    }
    if (!combined) return LibraryMovies(films);
    return LibraryMovies.combine(
      films,
      directory,
      titles(directory),
      query: sort == CatalogSort.recommended ? term : '',
      sort: sort,
      grades: grades ?? (film) => catalog.grades(film, enabled: enabled),
    );
  }
}

Future<void> _stopMobileProbes() async {
  if (Platform.isAndroid || Platform.isIOS) await cancelMobileProbes();
}

void _refreshNetworkRules(MobileLibrary library) {
  library.resetNetwork();
  if (Platform.isAndroid || Platform.isIOS) RustRelay.networkChanged(routesOnly: true);
}

extension MobileNetworkSave on NetworkRuleDraft {
  Future<bool> save(MobileLibrary library, {BtNetwork? bt, NetworkPolicy? policy}) async {
    final profile = library.profile;
    final protect = policy ?? profile.networkPolicy;
    final routesChanged = changed || !protect.samePreferences(profile.networkPolicy);
    final beforeBt = profile.btNetwork;
    if (!routesChanged && (bt == null || bt == beforeBt)) return false;
    if (routesChanged) await _stopMobileProbes();
    await profile.saveNetworkSettings(
      values,
      bt ?? beforeBt,
      protect,
      mediaActive: library.downloads.active || profile.activePlayers > 0,
    );
    if (routesChanged) _refreshNetworkRules(library);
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

bool mobileVideoLink(String value) => isProviderMedia(value);
