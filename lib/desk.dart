import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'catalog/catalog.dart';
import 'catalog/protection.dart';
import 'downloads.dart';
import 'environment.dart';
import 'grade_index.dart';
import 'player/bt_protection.dart';
import 'player/engine.dart' show isDesktopFile;
import 'player/ticket.dart';
import 'profile.dart';
import 'source_updates.dart';
import 'transport.dart';
import 'worker.dart';

class FilmDesk {
  FilmDesk(this.paths, this.profile, {MediaTransport? media})
    : media = media ?? RustBt(),
      net = CatalogWeb(
        profile.networkRules,
        paths.cache,
        policy: () => profile.networkPolicy,
        onBlocked: profile.recordProtection,
        vpnRoutes: RustRelay.vpnRoutes,
      ),
      streams = Worker(paths.exe(paths.macOS ? 'togata-stream' : 'togata-stream.exe')) {
    streams.onPolicyBlocked = () => profile.recordProtection(ProtectionEvent.mediaBlocked);
    profile.remember = true;
  }

  final Paths paths;
  final Profile profile;
  final CatalogWeb net;
  final Worker streams;
  final MediaTransport media;
  late final downloads = MovieDownloads(
    paths.profile,
    mobile: false,
    policy: () => profile.mediaPolicy,
    onBlocked: net.onBlocked,
    add: _addDownload,
    desktopDirectory: () => profile.downloadDirectory,
  );
  late final sourceUpdates = SourceUpdates(
    profile,
    net,
    busy: () => downloads.active || media.active,
    beforeChange: _stopNetworkProbes,
    invalidate: _refreshNetworkRules,
  );
  bool _closing = false;
  Timer? _streamRefresh;
  void Function()? _arrivalsChanged;

  void configureArrivals(void Function() onChanged) {
    _arrivalsChanged = onChanged;
    _configureArrivals();
  }

  void _configureArrivals() {
    final onChanged = _arrivalsChanged;
    if (!loaded || _closing || onChanged == null) return;
    unawaited(
      catalog.arrivals.configure(
        enabled: profile.selectedSites == null ? const {} : enabled,
        custom: profile.custom.toList(),
        cacheDirectory: paths.cache,
        onChanged: onChanged,
      ),
    );
  }

  void networkChanged() {
    if (_closing) return;
    RustRelay.networkChanged();
    _warm.clear();
    net.resetConnections();
    _surveyWeb?.resetConnections();
    // A single VPN transition can produce many route notifications. Only the
    // desktop HTTP worker refresh can wait for the burst to settle.
    if (streams.active) {
      _streamRefresh ??= Timer(const Duration(milliseconds: 100), () {
        _streamRefresh = null;
        if (streams.active) unawaited(_resetStreamNetwork());
      });
    }
  }

  Future<void> _resetStreamNetwork() async {
    try {
      await streams.call('networkChanged');
    } on WorkerProblem {
      // A stopped relay builds its own fresh pools on the next request.
    }
  }

  late final Catalog catalog;
  BtCatalog? bt;
  Future<void>? _loading;
  bool loaded = false;
  final _releases = <String, BtOption>{};
  final _warm = <String, (DateTime, int)>{};
  late final index = GradeIndex(
    activeSources: (film) => catalog.activeSources(film, enabled: enabled),
    rememberEnabled: () => profile.remember,
  );
  WorkerCall? _warming;
  (String, String, int)? _warmKey;
  int _intent = 0;
  StreamSubscription<OnlineUpdate>? _preparing;
  Set<String> get enabled => profile.enabled;

  // The macOS runner links libmpv for its Flutter texture renderer.
  String? get dll => paths.macOS ? null : paths.exe('libmpv-2.dll');

  Future<void> load() => _loading ??= _load().whenComplete(() => _loading = null);

  Future<void> _load() async {
    if (loaded) return;
    catalog = await Catalog.open(paths.content, fetch: net.fetch, probe: probe, rememberOnline: false);
    await catalog.ratings.open(paths.content, paths.profile, network: net);
    index.reset();
    net.approveCovers(catalog.bundledCoverUrls);
    profile.bind(catalog);
    loaded = true;
    _configureArrivals();
    paths.log('catalog ready featured ${catalog.featured.length}');
  }

  Future<void> indexSites() async {
    await catalog.indexSites(enabled: enabled);
    net.approveCovers(catalog.bundledCoverUrls);
    paths.log('site index ready');
  }

  Future<BtCatalog> torrents() async {
    if (bt != null) return bt!;
    if (!loaded) await load();
    final titles = await catalog.loadBt();
    if (bt == null) {
      bt = titles;
      paths.log('bt ready ${titles.titles.length}');
    }
    return titles;
  }

  Future<BtOption?> _previousBt(BtCatalog directory, Film film, BtTitle? title, String fingerprint) async {
    final cached = _releases[fingerprint];
    if (cached != null) return cached;
    if (title != null) {
      final options = await directory.versions(title);
      return options.where((o) => o.fingerprint == fingerprint).firstOrNull;
    }
    // The picker can also find a film by name when it has no bundled BT card.
    // A failed provider must not hide an exact match from another directory.
    final name = film.originalTitle.isEmpty ? film.title : film.originalTitle;
    final results = await Future.wait([
      for (final russian in [false, true])
        directory
            .findVersions(name, film.year, russian: russian)
            .onError<Exception>((_, _) => const <BtOption>[]),
    ]);
    return results.expand((rows) => rows).where((o) => o.fingerprint == fingerprint).firstOrNull;
  }

  /// Resolve an implicit resume before applying normal source preferences.
  /// A null ticket in a non-null result means the saved source is unavailable.
  Future<({Ticket? ticket, bool bt, Film film})?> historyTicket(Ticket request) async {
    final movie = request.film;
    if (!profile.remember ||
        request.route != null ||
        request.tier != null ||
        request.torrent ||
        request.position != null ||
        movie.personal ||
        movie.id.startsWith('bt-magnet:') ||
        movie.id.startsWith('bt-file:')) {
      return null;
    }
    final view = profile.last(movie);
    if (view == null || view.resume <= 0) return null;
    final saved = profile.resumeSource(movie);
    final oldBt = view.film.id.startsWith('bt-film:') || movie.id.startsWith('bt-film:');
    if (saved == null && !oldBt) return null;
    final original = view.film.id.startsWith('bt-film:') ? view.film : movie;
    if (saved?.bt ?? true) {
      profile.requireBtAllowed();
      final directory = await torrents();
      if (movie.isEpisode) {
        final versions = await directory.episodeVersions(movie, reference: saved!.episodeRef);
        final version = versions.where((v) => v.fingerprint == saved.fingerprint).firstOrNull;
        return (
          ticket: version == null ? null : Ticket(movie, bt: version, fromHistory: true),
          bt: true,
          film: movie,
        );
      }
      // Current history identifies the exact torrent without needing a previous
      // measurement. Ignore the active quality and provider filters on resume.
      if (view.source != null && saved != null) {
        final title = directory.directoryMatch(original);
        final option = await _previousBt(directory, original, title, saved.fingerprint);
        return (
          ticket: option == null
              ? null
              : Ticket(
                  original,
                  bt: option,
                  listing: title == null ? null : directory.listingFor(title, option),
                  fromHistory: true,
                ),
          bt: true,
          film: original,
        );
      }
      // Old records did not store a fingerprint. Only resume a unique local match.
      final edition = profile.resolveBtHistory(original, directory);
      return (ticket: edition == null ? null : Ticket(original, edition: edition), bt: true, film: original);
    }
    final source = saved!;
    final matches = routes(current(movie), all: true).where(source.matchesRoute).toList();
    if (movie.isEpisode && matches.isEmpty) {
      await for (final event in resolve(movie, 0)) {
        final found = event.film;
        if (found == null) continue;
        matches.addAll(routes(found, all: true).where(source.matchesRoute));
        if (matches.isNotEmpty) break;
      }
    }
    final route =
        matches.where((row) => source.tier > 0 && row.tier == source.tier).firstOrNull ?? matches.firstOrNull;
    return (
      ticket: route == null ? null : Ticket(movie, route: route, fromHistory: true),
      bt: false,
      film: movie,
    );
  }

  BtTitle? bookmark(Film movie) => bt?.titleForBookmark(movie);

  Future<void> setDownloadDirectory(String? path) async {
    if (path != null) {
      if (!isDesktopFile(p.join(path, 'video.mp4'), macOS: paths.macOS)) {
        throw const FormatException('请选择本机可播放的文件夹。');
      }
      if (await FileSystemEntity.type(path, followLinks: false) != FileSystemEntityType.directory) {
        throw const FormatException('下载目录不可用，请选择已有的非链接文件夹。');
      }
    }
    final previous = profile.downloadDirectory;
    profile.downloadDirectory = path;
    try {
      await profile.save();
    } catch (_) {
      profile.downloadDirectory = previous;
      rethrow;
    }
  }

  Future<String> download(Ticket ticket) {
    if (profile.changingNetwork) return Future.value(savingNetworkNotice);
    if (ticket.torrent) {
      if (ticket.film.isEpisode) throw const WorkerProblem('剧集 BT 版本仅支持播放。');
      if (profile.btRestriction() case final reason?) return Future.value(reason);
      return downloads.start(
        ticket.film,
        ticket.route ?? ticket.edition?.route ?? MovieSource(provider: 'BT'),
        torrentRequest: () async => torrentRequest(ticket.bt ?? await option(ticket.edition!)),
        mode: 'system',
      );
    }
    final route = ticket.route!;
    final source = route.hls && route.targetHeight == 0 && route.knownSize
        ? route.copyWith(targetHeight: route.tier)
        : route;
    return downloads.start(ticket.film, source, streams: streams, mode: net.mediaMode(source));
  }

  Future<void> _addDownload(Film film) async {
    profile.imports.insert(0, film);
    try {
      await profile.save();
    } catch (_) {
      profile.imports.remove(film);
      rethrow;
    }
  }

  DateTime? get nextExpiry => index.nextExpiry;

  void revoke(BtMeasurement measurement) {
    profile.blocked.add(measurement.fingerprint);
    _releases.remove(measurement.fingerprint);
    profile.measurements.removeWhere((m) => m.fingerprint == measurement.fingerprint);
  }

  Future<BtOption> option(BtEdition edition) async {
    final fingerprint = edition.measurement.fingerprint;
    final cached = _releases[fingerprint];
    if (cached != null && edition.matches(cached)) return cached;
    final listing = edition.listing;
    final rows = await bt!.directory(listing.url, expected: listing);
    final found = rows.where(edition.matches).firstOrNull;
    if (found == null) {
      revoke(edition.measurement);
      await profile.save();
      throw const WorkerProblem('目录里的版本已经改变，请重新选择。');
    }
    return found;
  }

  void note(BtMeasurement row, BtOption option) {
    // A manual mirror belongs to a single play, never to a saved release.
    if (option.webSeedUrls.isEmpty) _releases[row.fingerprint] = option;
    profile.blocked.remove(row.fingerprint);
    profile.measure(row);
  }

  Message _torrentInput(BtOption option) {
    profile.requireBtAllowed();
    final local = option.provider == '本机';
    final input = local ? option.magnet : cleanMagnet(option.magnet);
    if (input == null) throw const WorkerProblem('磁力链接里的 BT 标识无效或有冲突。');
    if (local && (!isDesktopFile(input, macOS: paths.macOS) || !input.toLowerCase().endsWith('.torrent'))) {
      throw const WorkerProblem('请选择本机 .torrent 文件。');
    }
    return {
      ...profile.effectiveBtNetwork.playback(input, option),
      'folder': p.join(paths.profile, 'bt'),
      'probe': false,
      'directory': option.fromDirectory,
    };
  }

  Future<List<int>?> _manifest(BtOption option, {bool parallel = false}) async {
    try {
      final catalog = bt ?? await torrents();
      profile.requireBtAllowed();
      final fetch = catalog.manifest(option);
      return await (parallel ? fetch.timeout(const Duration(seconds: 4)) : fetch);
    } on IOException catch (e) {
      // Only network failures allow peer metadata. A mismatched manifest is fatal.
      paths.log('bt manifest ${e.runtimeType}; using peer metadata');
    } on TimeoutException {
      paths.log('bt manifest timeout; using peer metadata');
    }
    return null;
  }

  Future<Message> torrentRequest(BtOption option) async {
    final request = _torrentInput(option);
    await _attachManifest(option, request);
    return request;
  }

  Future<void> _attachManifest(BtOption option, Message request) async {
    if (option.fromDirectory && option.canFetchManifest) {
      final bytes = await _manifest(option);
      if (bytes != null) request['metadata'] = base64Encode(bytes);
    }
  }

  // Start only after Screening has rechecked the selection and subscribed to progress.
  Future<WorkerCall Function()> prepareBtPlayback(BtOption option, {required int networkRevision}) async {
    final transport = media;
    final network = profile.effectiveBtNetwork;
    final request = _torrentInput(option)..['autoPlayback'] = network.autoPlayback;
    final parallel = transport is RustBt && network.canRaceManifest(option, request['input']);
    if (!parallel) await _attachManifest(option, request);
    return () {
      profile.requireBtAllowed();
      RustBt.checkNetwork(networkRevision, allowNetworkChange: network.allowNetworkChange);
      if (parallel) return transport.beginWithMetadata(request, () => _manifest(option, parallel: true));
      return transport.begin('btOpen', request);
    };
  }

  List<int> grades(Film film) {
    if (film.personal) return verifiedGrades(film);
    final normal = catalog.grades(index.current(_directOnly(film)), enabled: enabled);
    final sampled = index.sampledGrades(film);
    if (sampled.isEmpty) return normal;
    return {...normal, ...sampled}.toList()..sort((a, b) => b - a);
  }

  List<MovieSource> routes(Film film, {int? tier, bool all = false}) {
    if (film.personal) return film.sources;
    final selected = tier ?? profile.tier;
    return catalog.routes(
      _directOnly(film),
      preferredTier: selected,
      locked: !all && (tier != null || profile.locked),
      enabled: enabled,
      warmPriority: (url) {
        final value = _warm[url];
        return value != null && value.$1.isAfter(DateTime.now()) ? value.$2 : 0;
      },
    );
  }

  Film _directOnly(Film film) => film.sources.any((s) => s.provider == 'BT')
      ? film.copyWith(sources: film.sources.where((s) => s.provider != 'BT').toList())
      : film;

  Iterable<Film> get onlineFilms => mergeFilms([...index.recent(), ...index.sampledCards()]);

  Map<int, List<Film>> gradeShelves() {
    final candidates = mergeFilms([...catalog.featured, ...onlineFilms]);
    final shelves = <int, List<Film>>{};
    for (final film in candidates) {
      for (final tier in grades(film)) {
        (shelves[tier] ??= []).add(film);
      }
    }
    return shelves;
  }

  Future<void> saveSources(Set<String> selected, List<SourceRule> custom) async {
    if (custom.length > siteLimit) throw const FormatException('最多保留 $siteLimit 个自定义片源，请先移除不使用的片源。');
    if (selected.length > siteLimit) throw const FormatException('同时最多选择 $siteLimit 个片源。');
    final changed = selected.length != profile.enabled.length || !profile.enabled.containsAll(selected);
    if (changed) {
      await cancelWarmup();
      net.cancelCovers();
      await catalog.prepareDirectory(selected);
    }
    final previous = (sites: profile.selectedSites, online: profile.online, custom: profile.custom.toList());
    profile.selectedSites = selected;
    profile.online = selected.isNotEmpty;
    profile.custom
      ..clear()
      ..addAll(custom);
    try {
      await profile.save();
    } catch (_) {
      profile.selectedSites = previous.sites;
      profile.online = previous.online;
      profile.custom
        ..clear()
        ..addAll(previous.custom);
      rethrow;
    }
    if (changed) {
      refreshSources();
    } else {
      _configureArrivals();
    }
  }

  Future<void> _stopNetworkProbes() async {
    await cancelSurvey();
    await cancelWarmup();
    _warm.clear();
  }

  void _refreshNetworkRules() {
    if (loaded) {
      catalog.ratings.stopAutomatic();
      clearOnline();
    }
    net.cancelCovers();
    net.resetConnections();
  }

  Future<void> saveNetworkRules(Map<String, int> rules, {BtNetwork? bt, NetworkPolicy? policy}) async {
    final previous = profile.networkRules;
    final before = profile.btNetwork;
    final protect = policy ?? profile.networkPolicy;
    final changed =
        !protect.samePreferences(profile.networkPolicy) ||
        previous.length != rules.length ||
        rules.entries.any((e) => previous[e.key] != e.value);
    if (changed) {
      await _stopNetworkProbes();
    } else if (bt == null || bt == before) {
      return;
    }
    await profile.saveNetworkSettings(
      rules,
      bt ?? before,
      protect,
      mediaActive: downloads.active || media.active || profile.activePlayers > 0,
    );
    if (changed) _refreshNetworkRules();
  }

  void refreshSources() {
    _configureArrivals();
    index.reset();
    catalog.clearOnlineObservations();
    _warm.clear();
    net.approveCovers(catalog.bundledCoverUrls);
  }

  void clearOnline() {
    index.clear();
    catalog.clearOnlineObservations();
    _warm.clear();
  }

  Film current(Film film) {
    if (film.personal) return film;
    film = _directOnly(film);
    final playable = index.resolve(film, includeSession: true);
    if (film.indexed || playable.indexed) return playable;
    final extra = index.resolve(film.copyWith(indexed: true, sources: []), includeSession: true);
    return mergeDuringPlayback(playable, extra);
  }

  void forget(String url) {
    if (!loaded) return;
    index.forget(url);
    catalog.forget(url);
    _warm.remove(url);
  }

  Stream<OnlineUpdate> resolve(Film film, int tier) {
    final epoch = index.epoch;
    return catalog
        .resolve(film.copyWith(indexed: true), enabled: enabled, custom: profile.custom, targetHeight: tier)
        .map((update) {
          if (update.film != null) index.remember(update.film!, epoch: epoch);
          return update;
        });
  }

  RustRelay openFileRelay(MovieSource source) => RustRelay.open(
    source.url,
    hls: false,
    mode: net.mediaMode(source),
    policy: profile.mediaPolicy,
    onBlocked: net.onBlocked,
  );

  WorkerCall request(String op, MovieSource source, int tier) {
    return streams.begin(op, {
      'url': source.url,
      'kind': source.hls ? 'hls' : 'file',
      'target': source.hls ? tier : 0,
      'mode': net.mediaMode(source),
      ...profile.mediaPolicy.mediaOptions,
    });
  }

  MovieSource measured(MovieSource initial, Message data) {
    final hasVideo = data['measured'] == true && data['width'] > 0 && data['height'] > 0;
    final duration = (data['seconds'] as num).round();
    return initial.copyWith(
      width: hasVideo ? data['width'] : null,
      height: hasVideo ? data['height'] : null,
      measured: hasVideo || initial.measured,
      verified: true,
      durationSeconds: duration > 0 ? duration : null,
      codec: data['codec'] == '' ? null : data['codec'],
      startupMs: data['latencyMs'],
      discontinuities: data['resets'],
      openingKbps: data['kbps'],
      availableTiers: jsonInts(data['tiers']),
      measuredTiers: jsonInts(data['measuredTiers']),
      masterRevision: data['masterRevision'],
    );
  }

  Future<MovieSource> probe(MovieSource source, int tier) async {
    final epoch = index.epoch;
    final data = await request('check', source, tier).result;
    return index.observe(measured(source, data), targetHeight: tier, epoch: epoch);
  }

  CatalogWeb? _surveyWeb;
  final _surveyChecks = <WorkerCall>{};

  Future<void> cancelSurvey() async {
    _surveyWeb?.dispose();
    _surveyWeb = null;
    final pending = _surveyChecks.toList();
    _surveyChecks.clear();
    await Future.wait(pending.map((call) => call.cancel()));
  }

  Stream<GradeProgress> surveyCustomSites() async* {
    if (_surveyWeb != null) await cancelSurvey();
    if (!profile.effectiveWarmup || _closing) return;
    final epoch = index.epoch;
    final web = _surveyWeb = net.isolated();
    bool active() => identical(web, _surveyWeb) && profile.effectiveWarmup && epoch == index.epoch;
    void checkActive() {
      if (!active()) throw const WorkerProblem('自动抽样已取消。', 'cancelled');
    }

    // The online client coalesces in-flight requests. Keep speculative probes
    // separate so a manual check never inherits their cancellation.
    final client = catalog.newOnlineClient(
      fetch: (uri, limit) {
        checkActive();
        return web.fetch(uri, limit);
      },
      probe: (source, tier) async {
        checkActive();
        final call = request('check', source, tier);
        _surveyChecks.add(call);
        try {
          final data = await call.result;
          checkActive();
          return index.observe(measured(source, data), targetHeight: tier, epoch: epoch);
        } finally {
          _surveyChecks.remove(call);
        }
      },
    );
    try {
      yield* index.survey(catalog, enabled, profile.custom, automatic: (client: client, active: active));
    } finally {
      if (identical(web, _surveyWeb)) await cancelSurvey();
    }
  }

  (String, String, int) _key(MovieSource route, int tier) =>
      (route.url, net.mediaMode(route), route.hls ? tier : 0);

  Future<void> cancelWarmup({MovieSource? keep, int tier = 0}) async {
    ++_intent;
    final preserve = keep != null && !keep.local && _warmKey == _key(keep, tier);
    final active = preserve ? null : _warming;
    final probe = _preparing;
    if (!preserve) {
      _warming = null;
      _warmKey = null;
    }
    _preparing = null;
    await Future.wait([if (probe != null) probe.cancel(), if (active != null) active.cancel()]);
  }

  Future<void> warm(Film film) async {
    final cancel = cancelWarmup();
    final intent = _intent;
    await cancel;
    if (intent != _intent) return;
    if (!profile.effectiveWarmup || profile.selectedSites == null || film.personal) return;
    final currentFilm = current(film);
    if (currentFilm.indexed) {
      if (enabled.isEmpty) return;
      _preparing = resolve(currentFilm, profile.filterTier)
          .where((update) => update.film != null)
          .take(1)
          .listen((event) {
            if (intent == _intent) unawaited(_warmRoute(event.film!));
          }, onError: (Object e) => paths.log('prepare ${e.runtimeType}'));
    } else {
      await _warmRoute(currentFilm);
    }
  }

  Future<void> _warmRoute(Film film) async {
    final route = routes(film).firstOrNull;
    if (route == null || route.local || route.provider == 'BT' || route.url.isEmpty) return;
    final value = _warm[route.url];
    if (value != null && value.$1.isAfter(DateTime.now())) return;
    if (profile.changingNetwork) return;
    final task = _warming = request('warm', route, route.targetHeight);
    _warmKey = _key(route, route.targetHeight);
    try {
      await task.result;
      _warm[route.url] = (DateTime.now().add(const Duration(seconds: 35)), 1);
    } on WorkerProblem catch (e) {
      if (e.code != 'cancelled' && e.code != 'not-applicable') {
        _warm[route.url] = (DateTime.now().add(const Duration(seconds: 20)), -1);
        paths.log('warm ${e.code}');
      }
    } finally {
      if (task == _warming) {
        _warming = null;
        _warmKey = null;
      }
    }
  }

  Future<void> shutdown() async {
    _closing = true;
    sourceUpdates.dispose();
    _streamRefresh?.cancel();
    if (loaded) catalog.arrivals.dispose();
    _arrivalsChanged = null;
    try {
      await Future.wait([cancelWarmup(), cancelSurvey(), downloads.cancel()]);
    } finally {
      net.dispose();
      await Future.wait([streams.dispose(), media.dispose(), profile.close()]);
    }
  }
}
