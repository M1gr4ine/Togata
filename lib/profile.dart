import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'catalog/catalog.dart';
import 'catalog/protection.dart';
import 'catalog/source_blocklist.dart';
import 'environment.dart';
import 'grade_index.dart';
import 'protection_log.dart';

const qualityModes = [0, 1080, 720, 1440, 2160];

final class ProfileInUse extends StateError {
  ProfileInUse() : super('这个资料目录已在使用。请先关闭另一个 Togata 窗口。');
}

bool sameFilm(Film a, Film b) {
  if (a.id == b.id || a.identity == b.identity) return true;
  if (!a.linkedIdentities.contains(b.identity) && !b.linkedIdentities.contains(a.identity)) return false;
  if (a.imdb.isNotEmpty && b.imdb.isNotEmpty && a.imdb != b.imdb) return false;
  return a.durationSeconds <= 0 || b.durationSeconds <= 0 || (a.durationSeconds - b.durationSeconds).abs() <= 90;
}

// Separate catalogue views can have different translations and no combined
// card. Only a verified movie identifier can bridge those names in history.
(String, int)? _movieKey(Film film) =>
    film.personal || film.isSeries || film.isEpisode || film.year <= 0 || imdbIdentifier(film.imdb).isEmpty
    ? null
    : (film.imdb, film.year);

bool sameProgressFilm(Film a, Film b) {
  if (sameFilm(a, b)) return true;
  final key = _movieKey(a);
  return key != null &&
      key == _movieKey(b) &&
      (a.durationSeconds <= 0 ||
          b.durationSeconds <= 0 ||
          samePlaybackTimeline(a.durationSeconds, b.durationSeconds));
}

// Mobile playback converts saved times in seconds to integer milliseconds.
bool _hasFiniteMilliseconds(double seconds) => (seconds * 1000).isFinite;

/// A local lookup key, never a playable address. Only resolve it against the
/// current catalogue and enabled sources, including normal BT consent checks.
final class HistorySource {
  const HistorySource._(
    this.bt,
    this.fingerprint,
    this.tier, [
    this.cut = const PlaybackCut(),
    this._hls = false,
  ]);

  final bool bt;
  final String fingerprint;
  final int tier;
  final PlaybackCut cut;
  EpisodeRef? get episodeRef => cut.episode;
  // Only used when recording the active stream. Stored history already has the final decision.
  final bool _hls;

  static HistorySource? capture(MovieSource route, {BtOption? option}) {
    if (option != null || route.provider == 'BT') {
      final cut = PlaybackCut.of(route, option: option);
      final key = cut.btFile;
      if (key == null) return null;
      return HistorySource._(true, key, route.tier > 0 ? route.tier : option?.tier ?? 0, cut);
    }
    if (route.url.isEmpty) return null;
    return HistorySource._(false, _routeKey(route), route.tier, PlaybackCut.of(route), route.hls);
  }

  static String _routeKey(MovieSource route) => stableId(jsonEncode([route.provider, route.url]));

  bool matchesRoute(MovieSource route) {
    if (route.url.isEmpty || (route.provider == 'BT') != bt) return false;
    return fingerprint == (bt ? btFingerprint(route.url) : _routeKey(route));
  }

  bool matchesPlayback(MovieSource route, {BtOption? option}) =>
      option == null ? matchesRoute(route) : bt && fingerprint == option.fingerprint;

  bool matchesEdition(BtEdition edition) => _matchesMeasurement(edition.measurement);

  bool _matchesMeasurement(BtMeasurement row) =>
      bt && fingerprint == row.fingerprint && (tier == 0 || tier == row.tier);

  static HistorySource? fromJson(Object? data) {
    if (data case {'bt': bool bt, 'fingerprint': String key, 'tier': int tier}) {
      if (tier < 0 || tier > 8640) return null;
      if (bt ? RegExp(r'^[a-f0-9]{64}$').hasMatch(key) : RegExp(r'^[A-F0-9]{24}$').hasMatch(key)) {
        final ref = switch (data) {
          {'bt': true, 'episode': [String imdb, int season, int episode]} => (
            imdb: imdb,
            season: season,
            episode: episode,
          ),
          _ => null,
        };
        final edition = CutEdition.values.where((e) => e.name == data['cut']).firstOrNull;
        final cut = PlaybackCut(edition: edition, episode: ref, btFile: bt ? key : null);
        return HistorySource._(bt, key, tier, cut);
      }
    }
    return null;
  }

  JsonMap toJson() => {
    'bt': bt,
    'fingerprint': fingerprint,
    'tier': tier,
    if (cut.edition case final edition?) 'cut': edition.name,
    if (episodeRef case final ref?) 'episode': [ref.imdb, ref.season, ref.episode],
  };
}

typedef CutProgress = ({double position, double duration});

class Viewed {
  Viewed(
    this.film,
    this.position,
    this.duration,
    this.updated,
    this.finished, {
    this.source,
    this.otherCuts = const {},
  });

  final Film film;
  final double position, duration;
  final DateTime updated;
  final bool finished;
  final HistorySource? source;
  final Map<CutEdition, CutProgress> otherCuts;

  double get resume => finished || position < 3 ? 0 : position;

  String get episodeLabel {
    final title = film.title;
    if (!film.isEpisode) return '';
    // A separator can also be part of a show name or a chapter title.
    const separator = ' · ';
    var start = title.lastIndexOf(separator);
    if (start < 0) return title;
    final fallback = title.substring(start + separator.length);
    while (start >= 0) {
      final label = title.substring(start + separator.length);
      if (film.id.endsWith('.${stableId(label)}')) return label;
      if (start == 0) break;
      start = title.lastIndexOf(separator, start - 1);
    }
    return fallback;
  }

  // Synced and older bookmarks can lack a source. A catalogue title can still
  // change routes, whereas a personal file is identified by its own path.
  bool changesSource(MovieSource route, {BtOption? option}) {
    final previous = source;
    return previous == null ? !film.personal : !previous.matchesPlayback(route, option: option);
  }

  CutProgress? resumeFor(PlaybackCut next) {
    final previous = source?.cut;
    if (previous?.differentEpisode(next) == true) return null;
    final current = (position: resume, duration: duration);
    if (next.btFile != null && next.btFile == previous?.btFile) return current;
    if (otherCuts[next.edition] case final saved?) return saved;
    if (previous?.conflicts(next) == true) return null;
    return current;
  }

  double get fraction => finished
      ? 1
      : duration > 0
      ? (position / duration).clamp(0, 1).toDouble()
      : 0;

  JsonMap toJson() => {
    'movie': film,
    'position': position,
    'duration': duration,
    'updated': updated.toUtc().toIso8601String(),
    'finished': finished,
    if (source != null) 'source': source!.toJson(),
    if (otherCuts.isNotEmpty)
      'otherCuts': {
        for (final e in otherCuts.entries) e.key.name: [e.value.position, e.value.duration],
      },
  };
}

class WatchlistDraw {
  WatchlistDraw([Random? random]) : _random = random ?? Random();
  final Random _random;
  final _seen = <String>{};
  String? _previous;

  ({Film? film, int count}) next(Profile profile, int minutes, bool Function(Film) eligible) {
    final unique = <String>{};
    final candidates = <Film>[];
    for (final movie in profile.watchlist) {
      if (!unique.add(movie.identity)) continue;
      if (minutes > 0) {
        final left = profile.remaining(movie);
        if (left <= 0 || left > minutes * 60) continue;
      }
      if (eligible(movie)) candidates.add(movie);
    }
    final count = candidates.length;
    if (count == 0) return (film: null, count: 0);
    if (candidates.every((m) => _seen.contains(m.identity))) {
      _seen.clear();
      if (count > 1) candidates.removeWhere((m) => m.identity == _previous);
    } else {
      candidates.removeWhere((m) => _seen.contains(m.identity));
    }
    final movie = candidates[_random.nextInt(candidates.length)];
    _seen.add(movie.identity);
    _previous = movie.identity;
    return (film: movie, count: count);
  }
}

class Frame {
  Frame(
    this.name,
    this.movieId,
    this.identity,
    this.title,
    this.year,
    this.position,
    this.duration,
    this.taken,
  );

  factory Frame.capture(Film film, double position, double duration) {
    final now = DateTime.now();
    final stamp = now
        .toIso8601String()
        .substring(0, 23)
        .replaceAll('-', '')
        .replaceAll(':', '')
        .replaceFirst('T', '-')
        .replaceFirst('.', '-');
    return Frame('Togata-$stamp.png', film.id, film.identity, film.title, film.year, position, duration, now);
  }

  factory Frame.fromJson(JsonMap row) => Frame(
    row['name'] as String,
    row['movieId'] as String,
    row['identity'] as String,
    row['title'] as String,
    jsonInt(row['year']),
    (row['position'] as num).toDouble(),
    (row['duration'] as num).toDouble(),
    DateTime.parse(row['taken'] as String),
  );

  final String name, movieId, identity, title;
  final int year;
  final double position, duration;
  final DateTime taken;

  bool get valid =>
      RegExp(r'^Togata-\d{8}-\d{6}-\d{3}\.png$').hasMatch(name) &&
      movieId.isNotEmpty &&
      title.isNotEmpty &&
      identity.isNotEmpty &&
      _hasFiniteMilliseconds(position) &&
      _hasFiniteMilliseconds(duration) &&
      position >= 0 &&
      duration >= 0;

  File file(Paths paths) {
    if (!valid) throw const FormatException('无效的留影记录。');
    return File(p.join(paths.frames, name));
  }

  Film? find(Iterable<Film> films) => films
      .where(
        (movie) =>
            (movie.id == movieId || movie.identity == identity) &&
            (year == 0 || movie.year == year) &&
            sameCut(duration.round(), movie.durationSeconds),
      )
      .firstOrNull;

  JsonMap toJson() => {
    'name': name,
    'movieId': movieId,
    'identity': identity,
    'title': title,
    'year': year,
    'position': position,
    'duration': duration,
    'taken': taken.toUtc().toIso8601String(),
  };
}

int _fileVersion = 0;

Future<void> atomicWrite(String path, List<int> contents) async {
  final pending = File('$path.$pid.${++_fileVersion}.tmp');
  await pending.writeAsBytes(contents, flush: true);
  await pending.rename(path);
}

/// Local, opt-in capabilities. Never include a mirror address in a profile.
final class BtNetwork {
  const BtNetwork({
    this.listen = false,
    bool upnp = false,
    this.holepunch = false,
    this.webSeed = false,
    this.autoPlayback = false,
    this.allowNetworkChange = false,
  }) : upnp = listen && upnp;

  final bool listen, upnp, holepunch, webSeed, autoPlayback, allowNetworkChange;

  factory BtNetwork.fromJson(Object? value) {
    if (value is! JsonMap) return const BtNetwork();
    return BtNetwork(
      listen: value['listen'] == true,
      upnp: value['upnp'] == true,
      holepunch: value['holepunch'] == true,
      webSeed: value['webSeed'] == true,
      autoPlayback: value['autoPlayback'] == true,
      allowNetworkChange: value['allowNetworkChange'] == true,
    );
  }

  BtNetwork copyWith({
    bool? listen,
    bool? upnp,
    bool? holepunch,
    bool? webSeed,
    bool? autoPlayback,
    bool? allowNetworkChange,
  }) => BtNetwork(
    listen: listen ?? this.listen,
    upnp: upnp ?? this.upnp,
    holepunch: holepunch ?? this.holepunch,
    webSeed: webSeed ?? this.webSeed,
    autoPlayback: autoPlayback ?? this.autoPlayback,
    allowNetworkChange: allowNetworkChange ?? this.allowNetworkChange,
  );

  JsonMap _peerOptions() => {
    'listen': listen,
    'upnp': upnp,
    'holepunch': holepunch,
    'webSeed': webSeed,
    if (allowNetworkChange) 'allowNetworkChange': true,
  };

  JsonMap toJson() => {..._peerOptions(), 'autoPlayback': autoPlayback};

  // Peer metadata omits the outer torrent's WebSeed list.
  bool canRaceManifest(BtOption option, String input) =>
      autoPlayback && !webSeed && option.fromDirectory && option.canFetchManifest && option.magnet == input;

  JsonMap playback(String input, BtOption? option) => {
    ..._peerOptions(),
    ...BtOption.playback(input, option, webSeed: webSeed),
  };

  @override
  bool operator ==(Object other) =>
      other is BtNetwork &&
      listen == other.listen &&
      upnp == other.upnp &&
      holepunch == other.holepunch &&
      webSeed == other.webSeed &&
      autoPlayback == other.autoPlayback &&
      allowNetworkChange == other.allowNetworkChange;

  @override
  int get hashCode => Object.hash(listen, upnp, holepunch, webSeed, autoPlayback, allowNetworkChange);
}

enum WindowCloseAction { ask, tray, quit }

class Profile {
  Profile(this.paths);
  final Paths paths;
  final networkRules = <String, int>{};
  BtNetwork btNetwork = const BtNetwork();
  NetworkPolicy networkPolicy = NetworkPolicy.basic;
  late final protectionLog = ProtectionLog(paths.profile);
  void recordProtection(ProtectionEvent event, {int count = 1}) => protectionLog.record(event, count: count);
  bool get savingNetwork => _networkWrite != null;
  bool get changingNetwork => _networkWrite?.changesRoutes ?? false;
  int activePlayers = 0;
  bool get basicProtection => networkPolicy.protected;
  bool get strictProtection => networkPolicy.isStrict;
  BtNetwork get effectiveBtNetwork => networkPolicy.fixedRouting ? const BtNetwork() : btNetwork;
  bool get effectiveWarmup => !basicProtection && warmup;
  bool qualityPicked = false, directVerifiedBt = false;
  bool translateCaptions = true, warmup = false, showChineseSubtitles = true, online = true, remember = true;
  bool light = false, muted = false;
  bool betaUpdates = false;
  WindowCloseAction closeAction = WindowCloseAction.ask;
  bool autoPip = false;
  bool _autoSwitchMobile = true;
  bool get autoSwitchMobile => !strictProtection && _autoSwitchMobile;
  bool railRight = false;
  String? downloadDirectory;
  // Beta 渠道也会收到正式版，按实际版本分别记住本机跳过的两个版本。
  final _skippedUpdates = <bool, String>{};
  double volume = 50;
  int tier = 1080;
  bool get locked => qualityPicked && tier != 0;
  int get filterTier => locked ? tier : 0;
  Set<String>? selectedSites;
  Set<String> get enabled => online ? selectedSites ?? const {} : const {};
  final custom = <SourceRule>[];
  final _disabledCustom = <SourceRule>[];
  final imports = <Film>[], _watchlist = <Film>[];
  final _history = <Viewed>[];
  late final watchlist = UnmodifiableListView(_watchlist);
  late final history = UnmodifiableListView(_history);
  final _savedIds = <String>{};
  final _savedIdentities = <String, Film>{};
  // 普通片库和 BT 片库共用剧目 ID，只在本机记住从哪个片库加入想看。
  final _btSeries = <String>{};
  final _viewedIds = <String, int>{}, _viewedIdentities = <String, int>{};
  final _viewedMovies = <(String, int), int>{};
  final _lastEpisodes = <String, Viewed>{};
  final frames = <Frame>[];
  final queries = <String>[];
  final measurements = <BtMeasurement>[];
  final blocked = <String>{};
  final _catalog = <String, Film>{};
  RandomAccessFile? _lock;
  void Function(bool)? _onLockChanged;

  static Future<Profile> open(
    Paths paths, {
    bool upgrading = false,
    void Function(bool held)? onLockChanged,
  }) async {
    final RandomAccessFile lock;
    try {
      if (!paths.linkedProfile) Directory(paths.profile).createSync(recursive: true);
      lock = File(p.join(paths.profile, 'library.lock')).openSync(mode: FileMode.append);
    } on FileSystemException catch (e) {
      throw FileSystemException(
        '无法写入本机数据目录。请检查访问权限，或把程序解压到可写目录，也可用 --profile 指定可写的绝对路径。',
        paths.profile,
        e.osError,
      );
    }
    try {
      if (upgrading) {
        await lock.lock(FileLock.blockingExclusive);
      } else {
        lock.lockSync(FileLock.exclusive);
      }
    } on FileSystemException catch (e) {
      lock.closeSync();
      if (e.osError?.errorCode == 33) throw ProfileInUse();
      rethrow;
    }
    try {
      onLockChanged?.call(true);
      return read(paths)
        .._lock = lock
        .._onLockChanged = onLockChanged;
    } catch (_) {
      try {
        onLockChanged?.call(false);
      } finally {
        lock.closeSync();
      }
      rethrow;
    }
  }

  static Profile read(Paths paths) {
    final profile = Profile(paths);
    final library = File(paths.library);
    if (!library.existsSync()) return profile;
    final data = jsonDecode(library.readAsStringSync()) as JsonMap;
    profile._read(data);
    final checked = File(p.join(paths.profile, 'bt-verified.json'));
    final rows =
        data['btChecks'] as List? ??
        (checked.existsSync() ? jsonDecode(checked.readAsStringSync()) as List : const []);
    profile.blocked.addAll(jsonStrings(data['btRevoked']));
    profile.measurements.addAll(
      rows.cast<JsonMap>().map(BtMeasurement.fromJson).where((m) => !profile.blocked.contains(m.fingerprint)),
    );
    return profile;
  }

  static Paths? previousNext(Paths current, String? localAppData) {
    if (localAppData == null) return null;
    final previous = Paths(current.installation, p.join(localAppData, 'Togata-Next'));
    if (!File(previous.library).existsSync() && !File(previous.secrets).existsSync()) return null;
    return previous.sameProfile(current) ? null : previous;
  }

  // 旧版桌面默认预读，手机只有额外的本机标记能证明用户主动开启过。
  String get mobileWarmupPath => p.join(paths.profile, 'mobile-warmup');
  bool get mobileWarmupOptIn {
    try {
      final file = File(mobileWarmupPath);
      return file.existsSync() && file.lengthSync() == 1 && file.readAsBytesSync().single == 1;
    } on IOException {
      return false;
    }
  }

  void _read(JsonMap data) {
    bool flag(String name, bool initial) => data[name] as bool? ?? initial;
    final quality = data['quality'] as int? ?? 1;
    if (quality < 0 || quality >= qualityModes.length) throw const FormatException('无效的画质档位。');
    tier = qualityModes[quality];
    qualityPicked = flag('qualityPicked', false);
    if (!qualityPicked && tier == 0) tier = 1080;
    if (tier == 720) qualityPicked = true;
    volume = (data['volume'] as num? ?? 50).clamp(0, 100).toDouble();
    muted = flag('muted', false);
    light = data['appearance'] == 'editorial-light';
    betaUpdates = flag('betaUpdates', false);
    closeAction = WindowCloseAction.values.byName(data['closeAction'] as String? ?? 'ask');
    autoPip = flag('autoPip', false);
    _autoSwitchMobile = flag('autoSwitchMobile', true);
    railRight = flag('railRight', false);
    downloadDirectory = data['downloadDirectory'] as String?;
    for (final version in jsonStrings(data['skippedUpdates'])) {
      _skippedUpdates[version.contains('-beta.')] = version;
    }
    remember = flag('remember', true);
    directVerifiedBt = flag('directVerifiedBt', false);
    btNetwork = BtNetwork.fromJson(data['btNetwork']);
    translateCaptions = flag('translateCaptions', true);
    warmup = flag('warmup', true);
    showChineseSubtitles = flag('showChineseSubtitles', true);
    online = flag('online', true);
    if (data['selectedSites'] != null) selectedSites = jsonStrings(data['selectedSites']).toSet();
    for (final entry in (data['networkRules'] as JsonMap? ?? {}).entries) {
      final mode = entry.value as int;
      if (mode < 0 || mode > 2) throw const FormatException('未知线路模式。');
      networkRules[entry.key] = mode;
    }
    final basicProtection =
        data['basicProtection'] as bool? ??
        (networkRules.values.every((mode) => mode == 0) &&
            btNetwork == const BtNetwork() &&
            !(warmup && mobileWarmupOptIn));
    networkPolicy = NetworkPolicy.read(data, basicProtection: basicProtection);
    Iterable<JsonMap> rows(String name) => (data[name] as List? ?? []).cast<JsonMap>();
    final configured = data['custom'] as List? ?? const [];
    custom.addAll(readSourceRules(configured));
    // A routine progress save must not erase a previously saved source that now fails validation.
    final known = custom.map((rule) => rule.id).toSet();
    final disabled = data['disabledCustom'] as List? ?? const [];
    for (final row in disabled.followedBy(configured).take(200).whereType<JsonMap>()) {
      if (row['url'] is! String) continue;
      final rule = SourceRule.fromJson(row);
      if (rule.name.isEmpty || !rule.url.startsWith('https://') || !known.add(rule.id)) continue;
      selectedSites?.remove(rule.id);
      selectedSites?.remove(rule.url);
      _disabledCustom.add(rule);
      if (_disabledCustom.length == siteLimit) break;
    }
    Film decode(JsonMap row) {
      final film = Film.fromJson(row);
      if (film.id.isEmpty ||
          film.title.isEmpty ||
          !film.indexed && film.sources.isEmpty ||
          film.sources.any((s) => s.url.isEmpty)) {
        throw const FormatException('本机片库有无效的影片记录。');
      }
      return _portable(film);
    }

    imports.addAll(rows('imports').map(decode));
    _watchlist.addAll(rows('watchlist').map(decode));
    _btSeries.addAll(jsonStrings(data['btSeries']));
    _indexSaved();
    for (final row in rows('history').take(300)) {
      final position = (row['position'] as num).toDouble();
      final duration = (row['duration'] as num).toDouble();
      if (!_hasFiniteMilliseconds(position) || !_hasFiniteMilliseconds(duration)) continue;
      final other = <CutEdition, CutProgress>{};
      if (row['otherCuts'] case final JsonMap saved) {
        for (final edition in CutEdition.values) {
          if (saved[edition.name] case [num at, num length]) {
            final mark = (position: at.toDouble(), duration: length.toDouble());
            if (at >= 3 &&
                length >= 0 &&
                _hasFiniteMilliseconds(mark.position) &&
                _hasFiniteMilliseconds(mark.duration)) {
              other[edition] = mark;
            }
          }
        }
      }
      _history.add(
        Viewed(
          decode(row['movie'] as JsonMap),
          position,
          duration,
          DateTime.parse(row['updated'] as String),
          row['finished'] == true,
          source: HistorySource.fromJson(row['source']),
          otherCuts: other,
        ),
      );
    }
    frames.addAll(rows('frames').map(Frame.fromJson).where((f) => f.valid).take(500));
    queries.addAll(jsonStrings(data['queries']).where(isSearchTerm).take(12));
  }

  void bind(Catalog catalog) {
    if (selectedSites case final sites?) {
      selectedSites = {
        for (final rule in [...catalog.rules, ...custom])
          if (sites.contains(rule.id) || sites.contains(rule.url)) rule.id,
      };
    }
    _catalog.addEntries(catalog.featured.map((f) => MapEntry(f.id, f)));
    for (var i = 0; i < watchlist.length; i++) {
      _watchlist[i] = restore(watchlist[i]);
    }
    for (var i = 0; i < history.length; i++) {
      final at = history[i];
      _history[i] = Viewed(
        restore(at.film),
        at.position,
        at.duration,
        at.updated,
        at.finished,
        source: at.source,
        otherCuts: at.otherCuts,
      );
    }
    _indexSaved();
    _invalidateProgress();
  }

  Film restore(Film saved) {
    return saved.personal ? saved : _catalog[saved.id] ?? saved;
  }

  // A session relay, a signed third-party URL or a magnet is not a library entry.
  static Film _portable(Film f) {
    if (f.origin == 'Community' || f.id.startsWith('bt-film:')) {
      return f.copyWith(indexed: true, sources: [], website: '', subtitles: [], linkedIdentities: const {});
    }
    return f.copyWith(sources: f.sources.where((s) => s.provider != 'BT').toList(), linkedIdentities: const {});
  }

  /// Merge an already validated snapshot without changing timestamps or replaying
  /// progress events. The caller persists both lists as a single transaction.
  void replaceSyncedLists(List<Film> saved, List<Viewed> viewed) {
    if (viewed.length > 300) throw ArgumentError('观看记录超过上限。');
    final nextSaved = List<Film>.of(saved);
    final nextViewed = List<Viewed>.of(viewed);
    _watchlist
      ..clear()
      ..addAll(nextSaved);
    _history
      ..clear()
      ..addAll(nextViewed);
    _indexSaved();
    _invalidateProgress();
  }

  void _indexSaved() {
    _savedIds
      ..clear()
      ..addAll(_watchlist.map((m) => m.id));
    _btSeries.retainAll(_savedIds);
    _savedIdentities
      ..clear()
      ..addEntries(_watchlist.map((m) => MapEntry(m.identity, m)));
  }

  void _invalidateProgress() {
    _viewedIds.clear();
    _viewedIdentities.clear();
    _viewedMovies.clear();
    _lastEpisodes.clear();
  }

  void _indexProgress() {
    if (_viewedIds.isNotEmpty) return;
    for (final (i, item) in _history.indexed) {
      _viewedIds.putIfAbsent(item.film.id, () => i);
      _viewedIdentities.putIfAbsent(item.film.identity, () => i);
      if (_movieKey(item.film) case final key?) _viewedMovies.putIfAbsent(key, () => i);
      if (item.film.parentSeriesId case final seriesId?) {
        final previous = _lastEpisodes[seriesId];
        if (previous == null || item.updated.isAfter(previous.updated)) _lastEpisodes[seriesId] = item;
      }
    }
  }

  // Derive the series position from the same timestamped per-episode history
  // on every device, including after a sync, undo or deletion.
  Viewed? lastEpisode(Film series) {
    if (!series.isSeries) return null;
    _indexProgress();
    return _lastEpisodes[series.id];
  }

  Iterable<Film> continueWatching(Catalog catalog) sync* {
    _indexProgress();
    for (final entry in _history) {
      final film = entry.film;
      if (film.parentSeriesId case final seriesId?) {
        if (!identical(_lastEpisodes[seriesId], entry)) continue;
        final series = catalog.continuingSeries(film, finished: entry.finished);
        if (series != null) {
          yield series;
          continue;
        }
      }
      if (entry.resume > 0) yield film;
    }
  }

  Viewed? last(Film film) {
    if (_history.isEmpty) return null;
    _indexProgress();
    var i = min(_viewedIds[film.id] ?? _history.length, _viewedIdentities[film.identity] ?? _history.length);
    void consider(int? index) {
      if (index != null && index < i && sameProgressFilm(film, _history[index].film)) i = index;
    }

    if (i > 0 && _viewedMovies.isNotEmpty) consider(_viewedMovies[_movieKey(film)]);
    for (final identity in film.linkedIdentities) {
      consider(_viewedIdentities[identity]);
    }
    if (i == _history.length) return null;
    if (conflictingFilmIds(film, _history[i].film)) return null;
    return _history[i];
  }

  HistorySource? resumeSource(Film film) {
    if (!remember) return null;
    final entry = last(film);
    if (entry == null) return null;
    if (entry.source != null) return entry.source;

    // Older BT bookmarks stored the title, not the release. A regular library
    // entry or an ambiguous set of local checks cannot identify a BT release.
    final movie = entry.film;
    if (!movie.id.startsWith('bt-film:') || entry.duration <= 0) return null;
    final names = {movie.titleKey, movie.originalKey}..remove('');
    final now = DateTime.now();
    BtMeasurement? match;
    for (final row in measurements) {
      if (row.year != movie.year ||
          row.checkedAt.isAfter(entry.updated) ||
          !row.fresh(now) ||
          blocked.contains(row.fingerprint) ||
          (row.seconds - entry.duration).abs() > 1 ||
          (movie.imdb.isNotEmpty && row.imdb.isNotEmpty && movie.imdb != row.imdb))
        continue;
      if (movie.id != 'bt-film:${stableId(row.url)}' &&
          !names.contains(displayKey(row.title)) &&
          !names.contains(displayKey(row.originalTitle))) {
        continue;
      }
      if (match != null && match.fingerprint != row.fingerprint) return null;
      match = row;
    }
    return match == null ? null : HistorySource._(true, match.fingerprint, match.tier);
  }

  /// A catalogue merge can attach the verified release to a different card.
  /// Revalidate the local result against the original listing in that case.
  BtEdition? resolveBtHistory(Film film, BtCatalog catalog) {
    final source = resumeSource(film);
    if (source == null || !source.bt || blocked.contains(source.fingerprint)) return null;
    final entry = last(film)!;
    final title = entry.film.id.startsWith('bt-film:')
        ? catalog.titleForBookmark(entry.film)
        : catalog.match(entry.film);
    if (title == null) return null;
    final now = DateTime.now();
    for (final row in measurements) {
      if (!source._matchesMeasurement(row) ||
          !sameRendition(entry.duration.round(), row.seconds) ||
          !sameCut(title.durationSeconds, row.seconds))
        continue;
      for (final listing in title.listings) {
        if (row.valid(listing, now)) return BtEdition(listing, row);
      }
    }
    return null;
  }

  int remaining(Film film) {
    final progress = last(film);
    final duration = progress != null && progress.duration > 0 ? progress.duration : film.durationSeconds;
    return duration <= 0 ? 0 : (duration - (progress?.resume ?? 0)).ceil().clamp(1, 86400);
  }

  void clearProgress() {
    _history.clear();
    _invalidateProgress();
  }

  void clearRecords() {
    clearProgress();
    queries.clear();
    frames.clear();
  }

  void removeRecord(Film film) {
    _history.removeWhere((v) => sameProgressFilm(v.film, film));
    _invalidateProgress();
  }

  bool saved(Film film) {
    if (_savedIds.contains(film.id) || _savedIdentities.containsKey(film.identity)) return true;
    for (final identity in film.linkedIdentities) {
      final linked = _savedIdentities[identity];
      if (linked != null && sameFilm(film, linked)) return true;
    }
    return false;
  }

  bool savedFromBt(Film film) => film.isSeries && _btSeries.contains(film.id);

  bool toggle(Film film, {bool btSeries = false}) {
    final had = saved(film);
    if (had) {
      _watchlist.removeWhere((v) => sameFilm(v, film));
      _indexSaved();
    } else {
      _watchlist.insert(0, _portable(film));
      _savedIds.add(film.id);
      _savedIdentities[film.identity] = _watchlist.first;
      if (btSeries && film.isSeries) _btSeries.add(film.id);
    }
    return !had;
  }

  bool record(Film film, double position, double duration, {bool finished = false, HistorySource? source}) {
    if (!remember ||
        !finished && position < 1 ||
        position < 0 ||
        duration < 0 ||
        !_hasFiniteMilliseconds(duration) ||
        !_hasFiniteMilliseconds(position))
      return false;
    final nearEnd = duration > 60 && duration - position >= 0 && duration - position < 3;
    // Keep a single history row. Only explicitly identified cuts get local bookmarks.
    final previous = last(film);
    final other = <CutEdition, CutProgress>{};
    if (previous != null && (source == null || previous.source?.cut.differentEpisode(source.cut) != true)) {
      other.addAll(previous.otherCuts);
      final prior = previous.source?.cut;
      if (prior != null && prior.edition != null && source != null) {
        // A directory can rename the same file to the edition of another saved cut.
        if (prior.btFile != null && prior.btFile == source.cut.btFile) {
          source = HistorySource._(true, source.fingerprint, source.tier, prior);
        } else if (previous.resume > 0 && prior.conflicts(source.cut)) {
          other[prior.edition!] = (position: previous.resume, duration: previous.duration);
        }
      }
      other.remove(source?.cut.edition);
    }
    removeRecord(film);
    _history.insert(
      0,
      Viewed(
        _portable(film),
        position,
        duration,
        DateTime.now(),
        finished || nearEnd && source?.bt != true && source?._hls != true,
        source: source,
        otherCuts: other,
      ),
    );
    if (_history.length > 300) _history.length = 300;
    return true;
  }

  void query(String term) {
    if (!remember || !isSearchTerm(term)) return;
    queries.removeWhere((v) => v.toLowerCase() == term.toLowerCase());
    queries.insert(0, term);
    if (queries.length > 12) queries.length = 12;
  }

  void mark(Frame frame) {
    if (!remember || !frame.valid || frames.any((x) => x.name == frame.name)) return;
    frames.insert(0, frame);
    if (frames.length > 500) frames.length = 500;
  }

  void measure(BtMeasurement entry) {
    measurements.removeWhere((m) => m.fingerprint == entry.fingerprint);
    measurements.insert(0, entry);
    if (measurements.length > 1000) measurements.length = 1000;
  }

  Future<void> importSettings(Profile old) {
    // Protection mode, BT settings, update preferences and download paths stay on this device.
    tier = old.tier;
    qualityPicked = old.qualityPicked;
    directVerifiedBt = old.directVerifiedBt;
    translateCaptions = old.translateCaptions;
    showChineseSubtitles = old.showChineseSubtitles;
    remember = old.remember;
    warmup = old.warmup;
    light = old.light;
    volume = old.volume;
    muted = old.muted;
    online = old.online;
    selectedSites = old.selectedSites?.toSet();
    networkRules
      ..clear()
      ..addAll(old.networkRules);
    custom
      ..clear()
      ..addAll(old.custom);
    return save();
  }

  Future<int> mergeLibrary(Profile old) async {
    final names = frames.map((frame) => frame.name).toSet();
    final incoming = old.frames.where((frame) => names.add(frame.name));
    final copies = <Frame>[];
    var missing = 0;
    for (final frame in incoming) {
      final from = frame.file(old.paths);
      final to = frame.file(paths);
      if (await FileSystemEntity.type(from.path, followLinks: false) != FileSystemEntityType.file ||
          await from.length() > 128 * 1024 * 1024) {
        ++missing;
        continue;
      }
      if (await to.exists()) {
        // A previous attempt may have copied the PNG before writing the library.
        if (await FileSystemEntity.type(to.path, followLinks: false) != FileSystemEntityType.file ||
            await from.length() != await to.length() ||
            await sha256.bind(from.openRead()).single != await sha256.bind(to.openRead()).single) {
          ++missing;
          continue;
        }
      } else {
        await to.parent.create(recursive: true);
        await atomicWrite(to.path, await from.readAsBytes());
      }
      copies.add(frame);
    }
    frames.addAll(copies);
    frames.sort((a, b) => b.taken.compareTo(a.taken));
    if (frames.length > 500) frames.length = 500;
    for (final movie in old.watchlist) {
      if (saved(movie)) continue;
      _watchlist.add(movie);
      _savedIds.add(movie.id);
      _savedIdentities[movie.identity] = movie;
      if (old.savedFromBt(movie)) _btSeries.add(movie.id);
    }
    for (final movie in old.imports) {
      if (!imports.any((f) => sameFilm(f, movie))) imports.add(movie);
    }
    final entries = [...history, ...old.history]..sort((a, b) => b.updated.compareTo(a.updated));
    final ids = <String>{}, identities = <String>{};
    _history
      ..clear()
      ..addAll(
        entries.where((entry) => ids.add(entry.film.id) && identities.add(entry.film.identity)).take(300),
      );
    _invalidateProgress();
    final terms = queries.map((term) => term.toLowerCase()).toSet();
    queries.addAll(old.queries.where((term) => terms.add(term.toLowerCase())).take(12 - queries.length));
    for (final item in old.measurements.reversed) {
      if (blocked.contains(item.fingerprint)) continue;
      final newer = measurements.any(
        (v) => v.fingerprint == item.fingerprint && !v.checkedAt.isBefore(item.checkedAt),
      );
      if (!newer) measure(item);
    }
    await save();
    return missing;
  }

  JsonMap toJson() => {
    'quality': qualityModes.indexOf(tier),
    'qualityPicked': qualityPicked,
    'volume': volume,
    'muted': muted,
    'appearance': light ? 'editorial-light' : 'editorial',
    'betaUpdates': betaUpdates,
    if (closeAction != WindowCloseAction.ask) 'closeAction': closeAction.name,
    if (autoPip) 'autoPip': true,
    if (!_autoSwitchMobile) 'autoSwitchMobile': false,
    if (railRight) 'railRight': true,
    if (downloadDirectory != null) 'downloadDirectory': downloadDirectory,
    if (_skippedUpdates.isNotEmpty) 'skippedUpdates': _skippedUpdates.values.toList(),
    'directVerifiedBt': directVerifiedBt,
    'remember': remember,
    'networkRules': networkRules,
    ...networkPolicy.toJson(),
    'btNetwork': btNetwork.toJson(),
    'translateCaptions': translateCaptions,
    'warmup': warmup,
    'showChineseSubtitles': showChineseSubtitles,
    'online': online,
    'selectedSites': selectedSites?.toList(),
    'custom': custom,
    'watchlist': [for (final movie in watchlist) librarySnapshot(movie)],
    if (_btSeries.isNotEmpty) 'btSeries': _btSeries.toList(),
    'history': [
      for (final entry in history) {...entry.toJson(), 'movie': librarySnapshot(entry.film)},
    ],
    'frames': frames,
    'queries': queries,
    'imports': imports,
    'btChecks': measurements,
    'btRevoked': blocked.toList(),
  };

  bool _dirty = false;
  Future<void>? _writer;
  ({JsonMap values, bool changesRoutes})? _networkWrite;

  Future<void> saveNetworkSettings(
    Map<String, int> rules,
    BtNetwork bt,
    NetworkPolicy policy, {
    required bool mediaActive,
    SourceBlocklist? blocklist,
  }) async {
    if (savingNetwork) throw StateError('网络设置正在保存，请稍后再试。');
    // A draft can outlive a background update. Keep the latest verified list on ordinary saves.
    policy = policy.withBlocklist(blocklist ?? networkPolicy.blocklist);
    if (mediaActive && !networkPolicy.sameAs(policy)) throw const NetworkInUse();
    final pending = {...rules};
    // Only the local writer sees the draft. Requests keep using the saved rules until the write succeeds.
    _networkWrite = (
      values: {'networkRules': pending, ...policy.toJson(), 'btNetwork': bt.toJson()},
      changesRoutes: blocklist == null || blocklist.version != networkPolicy.blocklist.version,
    );
    try {
      await save();
      networkRules
        ..clear()
        ..addAll(pending);
      btNetwork = bt;
      networkPolicy = policy;
    } finally {
      _networkWrite = null;
    }
  }

  Future<void> setRailRight(bool right) async {
    final previous = railRight;
    railRight = right;
    try {
      await save();
    } catch (_) {
      railRight = previous;
      rethrow;
    }
  }

  Future<void> setAutoPip(bool enabled) async {
    final previous = autoPip;
    autoPip = enabled;
    try {
      await save();
    } catch (_) {
      autoPip = previous;
      rethrow;
    }
  }

  Future<void> setAutoSwitchMobile(bool enabled) async {
    final previous = _autoSwitchMobile;
    _autoSwitchMobile = enabled;
    try {
      await save();
    } catch (_) {
      _autoSwitchMobile = previous;
      rethrow;
    }
  }

  Future<void> setCloseAction(WindowCloseAction action) async {
    final previous = closeAction;
    closeAction = action;
    try {
      await save();
    } catch (_) {
      closeAction = previous;
      rethrow;
    }
  }

  Future<void> setBetaUpdates(bool enabled) async {
    final previous = betaUpdates;
    betaUpdates = enabled;
    try {
      await save();
    } catch (_) {
      betaUpdates = previous;
      rethrow;
    }
  }

  bool isUpdateSkipped(String version) => _skippedUpdates.containsValue(version);

  Future<void> skipUpdate(String version) async {
    final beta = version.contains('-beta.');
    final previous = _skippedUpdates[beta];
    if (previous == version) return;
    _skippedUpdates[beta] = version;
    try {
      await save();
    } catch (_) {
      if (previous == null) {
        _skippedUpdates.remove(beta);
      } else {
        _skippedUpdates[beta] = previous;
      }
      rethrow;
    }
  }

  Future<void> save() {
    _dirty = true;
    return _writer ??= _flush();
  }

  Future<void> _flush() async {
    try {
      while (_dirty) {
        _dirty = false;
        final snapshot = toJson();
        if (_disabledCustom.isNotEmpty) snapshot['disabledCustom'] = _disabledCustom;
        if (_networkWrite case final draft?) snapshot.addAll(draft.values);
        final bytes = await Isolate.run(() => utf8.encode(jsonEncode(snapshot)));
        await atomicWrite(paths.library, bytes);
      }
    } finally {
      _writer = null;
    }
  }

  Future<void> settle() async => await _writer;

  Future<void> close() async {
    await settle();
    await protectionLog.settle();
    try {
      _onLockChanged?.call(false);
    } finally {
      _onLockChanged = null;
      await _lock?.close();
      _lock = null;
    }
  }
}
