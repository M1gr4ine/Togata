import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import '../catalog/catalog.dart';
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
      net.approveCovers(catalog.bundledCoverUrls);
      profile.bind(catalog);
      await importPrevious(profile, catalog);
      final history = File(p.join(paths.profile, 'mobile-opened.json'));
      final opened = <Film>[];
      if (await history.exists()) {
        try {
          final data = jsonDecode(await history.readAsString());
          if (data is List) {
            for (final row in data.take(100)) {
              if (row is Map<String, dynamic>) {
                final film = Film.fromJson(row);
                if (film.id.isNotEmpty && film.title.isNotEmpty) opened.add(film);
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

  final Paths paths;
  final Profile profile;
  final Catalog catalog;
  final CatalogWeb net;
  final String btCache;
  final MethodChannel channel;
  MediaTransport createBtTransfer() => RustBt();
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
    if (mode < 0 || mode > 2) throw RangeError.range(mode, 0, 2, 'mode');
    final rules = profile.networkRules;
    rules['group:海报'] = mode;
    for (final host in net.groups['海报'] ?? const <String>[]) {
      rules.remove(host);
    }
    resetNetwork();
    await profile.save();
  }

  void resetNetwork() {
    net.cancelCovers();
    net.resetConnections();
    _coverRouteRevision++;
    notifyListeners();
  }

  List<String> coverCandidates(Film film) {
    final fallback = film.id.startsWith('bt-film:') && RegExp(r'^tt[0-9]{7,10}$').hasMatch(film.imdb)
        ? 'https://images.metahub.space/poster/medium/${film.imdb}/img'
        : '';
    return [film.poster, film.backdrop, fallback]
        .where((path) {
          if (path.isEmpty) return false;
          final web = publicWeb(path);
          if (web != null) return coversEnabled;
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

  Set<String> get enabled => {...profile.enabled, if (profile.online && profile.archive) archiveProviderId};
  Future<void> setSources(Set<String> values) async {
    profile.online = true;
    profile.selectedSites = values.difference({archiveProviderId});
    profile.useArchive = values.contains(archiveProviderId);
    notifyListeners();
    await profile.save();
  }

  Future<void> remember(Film film, int positionMs, int durationMs, {bool finished = false}) async {
    if (!profile.record(film, positionMs / 1000, durationMs / 1000, finished: finished)) return;
    await profile.save();
    notifyListeners();
  }

  Future<void> clearProgress() async {
    profile.clearProgress();
    notifyListeners();
    await profile.save();
  }

  String? internalUrl(Film film, MovieSource source) {
    if (source.provider == 'BT') return cleanMagnet(source.url);
    if (source.verified && publicWeb(source.url)?.scheme == 'https' && isProviderMedia(source.url))
      return source.url;
    if (!source.local &&
        !const {'Classics', 'Studio'}.contains(source.provider) &&
        !enabled.contains(source.provider))
      return null;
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
  List<Film> browse({
    String scope = '全部',
    String query = '',
    String genre = '',
    String region = '',
    String period = '',
    int maxMinutes = 0,
    int tier = 0,
    CatalogSort sort = CatalogSort.recommended,
  }) {
    final filter = CatalogFilter(
      scope: scope,
      genre: genre,
      region: region,
      period: period,
      maxMinutes: maxMinutes,
      tier: tier,
      sort: sort,
    );
    if (query.trim().isEmpty) return catalog.browse(filter: filter, enabled: enabled);
    return catalog.search(query.trim(), filter: filter, enabled: enabled, limit: 1000);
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
    if (url.startsWith('videos/') || p.isAbsolute(url)) {
      try {
        final videos = Directory(p.join(paths.content, 'videos')).resolveSymbolicLinksSync();
        final local = p.isAbsolute(url) ? p.normalize(url) : paths.asset(url);
        if (!RegExp(r'\.(mp4|m4v|mkv|webm|mov)$', caseSensitive: false).hasMatch(local)) return null;
        final file = File(local);
        if (!file.existsSync()) return null;
        final resolved = file.resolveSymbolicLinksSync();
        return p.isWithin(videos, resolved) ? resolved : null;
      } on FileSystemException {
        return null;
      } on FormatException {
        return null;
      }
    }
    final uri = publicWeb(url);
    if (uri == null || uri.scheme != 'https') return null;
    if (!RegExp(r'\.(mp4|m4v|mkv|webm|mov)$', caseSensitive: false).hasMatch(uri.path)) return null;
    return url;
  }

  Future<bool> openVideo(Film film, MovieSource source, {String? player}) async {
    final url = playableUrl(film, source);
    if (url == null) return false;
    final accepted =
        await channel.invokeMethod<bool>('openVideo', {'url': url, 'title': film.title, 'player': ?player}) ?? false;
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
    await _historyWriter;
    await _preferencesWriter;
    await profile.close();
    net.dispose();
  }
}
