import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'catalog.dart' show BrowseFilter, CatalogSort;
import 'imdb_ratings.dart';
import 'imports.dart';
import 'models.dart';
import 'online.dart' show CatalogFetch, decodeHtml, plainText, readLimited;
import 'quality.dart';

part 'episode_bt.dart';

const _yts = 'https://movies-api.accel.li/api/v2/list_movies.json';
const _manifestBase = 'https://yts.pw/torrent/download/';
const _magnetIdPrefix = 'bt-magnet:';
const _tiers = [2160, 1440, 1080, 720];
const _bits = {2160: 8, 1440: 4, 1080: 2, 720: 1};

final _imdb = RegExp(r'^tt[0-9]{7,10}$');
final _btih = RegExp(r'^urn:btih:([0-9a-f]{40}|[a-z2-7]{32})$', caseSensitive: false);
final _btmh = RegExp(r'^urn:btmh:(1220[0-9a-f]{64})$', caseSensitive: false);
final _magnetKey = RegExp(r'^[a-z0-9._-]+$');
// Keep in sync with TRACKERS in stream/core. Mirror permissions are independent.
const _trackers = {
  'udp://tracker.opentrackr.org:1337/announce',
  'udp://open.stealth.si:80/announce',
  'udp://tracker.torrent.eu.org:451/announce',
};
final _hexFingerprint = RegExp(r'^[a-f0-9]{64}$');
final _control = RegExp(r'[\x00-\x1f\x7f-\x9f]');
final _rutorPath = RegExp(r'^/torrent/[0-9]{1,10}(?:/[^/]*)?$');
final _nnmQuery = RegExp(r'^t=[0-9]{1,10}$');
final _ytsQuery = RegExp(r'^query_term=tt[0-9]{7,10}(?:&limit=[0-9]{1,2})?$');
final _nnmSearch = RegExp(r'^https://nnmclub\.to/\?q=[a-zA-Z0-9%+._~-]{1,450}&w=title$');

int btTier(String quality) => switch (quality.toLowerCase()) {
  '4k' || '2160p' => 2160,
  '2k' || '1440p' => 1440,
  '1080p' => 1080,
  '720p' => 720,
  _ => 0,
};

String btDirectoryHost(String url) {
  final uri = publicWeb(url);
  if (uri == null || uri.scheme != 'https' || uri.port != 443 || uri.hasFragment) return '';
  return switch (uri.host) {
    'rutor.info' when !uri.hasQuery && _rutorPath.hasMatch(uri.path) => 'Rutor',
    'nnmclub.to' when uri.path == '/forum/viewtopic.php' && _nnmQuery.hasMatch(uri.query) => 'NNM-Club',
    'movies-api.accel.li' when uri.path == '/api/v2/list_movies.json' && _ytsQuery.hasMatch(uri.query) =>
      'YTS',
    _ => '',
  };
}

bool looksLikeBtInput(String value) =>
    value.toLowerCase().startsWith('magnet:') ||
    value.toLowerCase().endsWith('.torrent') && webUri(value) == null ||
    btDirectoryHost(value).isNotEmpty;

const maxBtMirrors = 8;
const _maxAddressBytes = 8192;
final _invalidSeed = RegExp(r'\s|%(?![0-9a-f]{2})|%(?:0[0-9a-f]|1[0-9a-f]|7f|5c)', caseSensitive: false);
final _seedHost = RegExp(r'^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z][a-z0-9-]{0,62}$');
const _reservedSeedSuffixes = {'test', 'invalid', 'example', 'localdomain', 'corp'};

// Rust resolves and rechecks the destination. Keep signed query strings intact.
bool _safeMirror(String url, {required bool file}) {
  if (url.length > _maxAddressBytes || _invalidSeed.hasMatch(url)) return false;
  final uri = publicWeb(url);
  if (uri == null ||
      uri.host.length > 253 ||
      !_seedHost.hasMatch(uri.host) ||
      uri.host.endsWith('-') ||
      _reservedSeedSuffixes.contains(uri.host.split('.').last))
    return false;
  final authority = url.substring(url.indexOf('://') + 3).split(RegExp(r'[/#?]')).first;
  if (authority.contains('@') || authority.contains('%') || authority.endsWith(':')) return false;
  if (file && (uri.path.isEmpty || uri.path.endsWith('/'))) return false;
  return utf8.encode(url).length <= _maxAddressBytes && uri.toString().length <= _maxAddressBytes;
}

/// Manual mirrors target the selected file. Only magnet / manifest seeds may
/// name a base directory. Never include the submitted URL in an error message.
List<String> btFileMirrors(String text) {
  final urls = <String>{};
  for (final line in LineSplitter.split(text)) {
    final url = line.trim();
    if (url.isEmpty) continue;
    if (!_safeMirror(url, file: true)) {
      throw const FormatException('请填写公网 HTTP 或 HTTPS 文件直链，使用标准端口，不含账号或片段。');
    }
    urls.add(url);
    if (urls.length > maxBtMirrors) throw const FormatException('最多填写 $maxBtMirrors 条不同的文件直链。');
  }
  return List.unmodifiable(urls);
}

final class _Magnet {
  const _Magnet(this.v1, this.v2, this.trackers, [this.mirrors]);

  final String? v1, v2;
  final Set<String> trackers;
  // Non-null even if all supplied mirrors were rejected.
  final Set<(String, String)>? mirrors;

  String get link =>
      'magnet:?' +
      [
        if (v1 != null) 'xt=urn:btih:$v1',
        if (v2 != null) 'xt=urn:btmh:$v2',
        for (final tracker in trackers) 'tr=${Uri.encodeQueryComponent(tracker)}',
      ].join('&');

  String get playbackLink {
    var result = link;
    if (mirrors case final seeds?) {
      for (final (key, url) in seeds) {
        final field = '&$key=${Uri.encodeQueryComponent(url)}';
        // Optional mirrors must never push the identity over Rust's byte limit.
        if (result.length + field.length <= _maxAddressBytes) result += field;
      }
    }
    return result;
  }

  // Read every exact topic before returning. A broken or conflicting second
  // topic must never downgrade a hybrid to its first, apparently valid hash.
  static _Magnet? parse(String value) {
    if (value.length > 16384 ||
        !value.toLowerCase().startsWith('magnet:?') ||
        _control.hasMatch(value) ||
        value.contains('#'))
      return null;
    String? v1, v2;
    final trackers = <String>{};
    Set<(String, String)>? mirrors;
    try {
      for (final field in value.substring(8).split('&')) {
        if (field.isEmpty) continue;
        final separator = field.indexOf('=');
        if (separator <= 0) return null;
        final key = Uri.decodeQueryComponent(field.substring(0, separator)).toLowerCase();
        if (!_magnetKey.hasMatch(key) || key.startsWith('xt') && key != 'xt') return null;
        final token = Uri.decodeQueryComponent(field.substring(separator + 1));
        if (_control.hasMatch(token)) return null;
        if (key == 'ws' || key == 'as') {
          mirrors ??= {};
          if (mirrors.length < maxBtMirrors && _safeMirror(token, file: false)) {
            mirrors.add((key, token));
          }
        }
        if (key == 'tr') {
          final tracker = token.toLowerCase();
          if (_trackers.contains(tracker)) trackers.add(tracker);
        }
        if (key != 'xt') continue;
        final first = _btih.firstMatch(token)?[1]?.toUpperCase();
        if (first != null) {
          if (v1 != null && _v1Hex(v1) != _v1Hex(first)) return null;
          v1 ??= first;
          continue;
        }
        final second = _btmh.firstMatch(token)?[1]?.toUpperCase();
        if (second == null || v2 != null && v2 != second) return null;
        v2 = second;
      }
    } on FormatException {
      return null;
    } on ArgumentError {
      return null;
    }
    return v1 == null && v2 == null ? null : _Magnet(v1, v2, trackers, mirrors);
  }
}

String? cleanMagnet(String value, {bool webSeed = false}) {
  final parsed = _Magnet.parse(value);
  return webSeed ? parsed?.playbackLink : parsed?.link;
}

String _v1Hex(String hash) {
  if (hash.length == 32) {
    final bytes = <int>[];
    var remaining = 0, bits = 0;
    for (final value in hash.codeUnits) {
      final rank = value >= 65 ? value - 65 : value - 50 + 26;
      remaining = (remaining << 5) | rank;
      bits += 5;
      if (bits >= 8) {
        bits -= 8;
        bytes.add((remaining >> bits) & 0xff);
        remaining &= (1 << bits) - 1;
      }
    }
    hash = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join().toUpperCase();
  }
  return hash;
}

String? btFingerprint(String magnet) {
  final parsed = _Magnet.parse(magnet);
  if (parsed == null) return null;
  // Existing V1 measurements use the uppercase hex hash by itself. Bind a
  // hybrid measurement to BOTH topics, independent of order and trackers.
  final identity = [
    if (parsed.v1 != null) _v1Hex(parsed.v1!),
    if (parsed.v2 != null) 'btmh:${parsed.v2}',
  ].join('+');
  return sha256.convert(ascii.encode(identity)).toString();
}

/// Preserve existing V1 history IDs. Only the validated hashes are persisted.
String? btMagnetId(String magnet) {
  final parsed = _Magnet.parse(magnet);
  if (parsed == null) return null;
  final v1 = parsed.v1;
  final primary = v1 != null && parsed.v2 != null ? _v1Hex(v1) : v1;
  return _magnetIdPrefix + [?primary, ?parsed.v2].join('+');
}

String? btMagnetFromId(String id) {
  if (!id.startsWith(_magnetIdPrefix) || id.length > _magnetIdPrefix.length + 40 + 1 + 68) return null;
  final parts = id.substring(_magnetIdPrefix.length).split('+');
  if (parts.length > 2) return null;
  final v1 = _btih.firstMatch('urn:btih:${parts.first}')?[1]?.toUpperCase();
  final v2 = _btmh.firstMatch('urn:btmh:${parts.last}')?[1]?.toUpperCase();
  if (v1 == null && v2 == null || parts.length == 2 && (v1 == null || v2 == null)) return null;
  return _Magnet(v1, v2, const {}).link;
}

final class BtListing {
  const BtListing({
    required this.title,
    required this.originalTitle,
    required this.year,
    required this.imdb,
    required this.url,
    required this.quality,
    required this.provider,
    this.seedersAtCheck,
    this.sizeGB,
    this.searchUrl,
    this.durationSeconds = 0,
    this.gradeMask = 0,
    this.upgradeFrom = 0,
  });

  final String title, originalTitle, imdb, url, quality, provider;
  final int year, durationSeconds, gradeMask, upgradeFrom;
  final int? seedersAtCheck;
  final double? sizeGB;
  final String? searchUrl;

  int get tier => btTier(quality);
  int get grades => gradeMask != 0 ? gradeMask : _bits[tier] ?? 0;
  bool has(int tier) => tier == 0 || grades & (_bits[tier] ?? 0) != 0;

  factory BtListing.fromJson(JsonMap row) => BtListing(
    title: jsonText(row['title']),
    originalTitle: jsonText(row['originalTitle']),
    year: jsonInt(row['year']),
    imdb: jsonText(row['imdb']),
    url: jsonText(row['url']),
    quality: jsonText(row['quality']),
    provider: jsonText(row['provider']),
    seedersAtCheck: row['seedersAtCheck'] as int?,
    sizeGB: (row['sizeGB'] as num?)?.toDouble(),
    searchUrl: row['searchUrl'] as String?,
    durationSeconds: jsonInt(row['durationSeconds']),
    gradeMask: jsonInt(row['gradeMask']),
    upgradeFrom: jsonInt(row['upgradeFrom']),
  );
}

extension FilmPoster on Film {
  String get fallbackPoster {
    if (personal || !_imdb.hasMatch(imdb)) return '';
    // A search result can retain the directory ID and inherit the IMDb ID
    // from a BT entry in history. Keep the directory's own artwork first.
    if (!id.startsWith('bt-film:') && (origin != 'Community' || poster.isNotEmpty || backdrop.isNotEmpty)) {
      return '';
    }
    return 'https://images.metahub.space/poster/medium/$imdb/img';
  }
}

final class BtTitle implements CatalogItem {
  BtTitle({
    required this.title,
    required this.originalTitle,
    required this.year,
    required List<BtListing> listings,
    Set<String>? normalizedNames,
    this.directoryNames = const [],
    this.region = '',
    List<String> genres = const [],
    this.poster = '',
    this.backdrop = '',
  }) : searchKey = [
         searchTitleKeys(
           normalizedNames != null
               ? const []
               : [
                   title,
                   originalTitle,
                   ...listings.expand((row) => [row.title, row.originalTitle]),
                 ],
           normalized: [...?normalizedNames, ...directoryNames],
         ),
         ...listings.map((row) => row.imdb).toSet(),
       ].join('|'),
       listings = List.unmodifiable(listings),
       genres = List.unmodifiable(genres),
       grades = listings.fold(0, (mask, row) => mask | row.grades),
       russianGrades = listings
           .where((row) => row.provider != 'YTS')
           .fold(0, (mask, row) => mask | row.grades),
       durationSeconds = listings.fold(0, (value, row) => math.max(value, row.durationSeconds)),
       upgradeFrom = listings.fold(0, (value, row) => math.max(value, row.upgradeFrom));

  final String title, originalTitle, region, poster, backdrop;
  final int year, grades, russianGrades, durationSeconds, upgradeFrom;
  final List<BtListing> listings;
  final List<String> genres;

  final String searchKey;
  final List<String> directoryNames;
  late final String identity = '${displayKey(title)}:$year';
  late final Set<String> directoryIdentities = {for (final name in directoryNames) '$name:$year'};
  late final String imdb = _uniqueImdb();

  bool linkedById(Film film) =>
      imdb.isNotEmpty && (film.imdb == imdb || directoryNames.contains(film.titleKey));

  int get minutes => durationSeconds ~/ 60;
  String get id => 'bt-film:${stableId(listings.first.url)}';
  Film get film => Film(
    id: id,
    title: title,
    originalTitle: originalTitle,
    year: year,
    indexed: true,
    imdb: imdb,
    linkedIdentities: directoryIdentities,
    durationSeconds: durationSeconds,
    origin: 'Community',
    region: region,
    genres: genres,
    poster: poster,
    backdrop: backdrop,
  );
  Set<String> get providers => listings.map((row) => row.provider).toSet();
  List<int> get tiers => _tiers.where(includes).toList();

  String _uniqueImdb() {
    final values = listings.map((row) => row.imdb).where(_imdb.hasMatch).toSet();
    return values.length == 1 ? values.single : '';
  }

  bool includes(int tier, {bool russian = false}) {
    final mask = russian ? russianGrades : grades;
    return tier == 0 ? !russian || mask != 0 : mask & (_bits[tier] ?? 0) != 0;
  }

  bool upgrade(int tier, {bool russian = false}) {
    if (upgradeFrom == 0 || !includes(tier, russian: russian)) return false;
    final mask = tier == 0 ? (russian ? russianGrades : grades) : _bits[tier] ?? 0;
    return mask & (upgradeFrom == 720 ? 14 : 12) != 0;
  }
}

final class BtFilter extends BrowseFilter {
  const BtFilter({
    super.query,
    super.tier,
    super.genre,
    super.region,
    super.year,
    super.period,
    super.sort,
    super.genres,
    super.regions,
    super.periods,
    super.ratings,
    super.doubanRatings,
    super.tiers,
    this.russian = false,
    this.upgrades = false,
    this.recent = false,
  });

  final bool russian, upgrades, recent;

  bool _advertised(BtTitle title, int grade) =>
      upgrades ? title.upgrade(grade, russian: russian) : title.includes(grade, russian: russian);

  bool allows(BtTitle title, int candidate) =>
      acceptsTier(candidate) && (!upgrades || title.upgrade(candidate, russian: russian));

  bool includes(BtTitle title, BtListing listing) =>
      (!russian || listing.provider != 'YTS') &&
      (!hasTier && !upgrades || _tiers.any((grade) => listing.has(grade) && allows(title, grade)));
}

enum BtVersionSource {
  yts('YTS'),
  russian('俄站');

  const BtVersionSource(this.label);
  final String label;

  bool includes(String provider) => switch (this) {
    yts => provider == 'YTS',
    russian => provider == 'Rutor' || provider == 'NNM-Club',
  };
}

final class BtOption {
  const BtOption({
    required this.name,
    required this.provider,
    required this.quality,
    required String magnet,
    this.seeds,
    this.size,
    this.hasManifest = false,
    this.webSeedUrls = const [],
    this.episodeFile = '',
    this.episodeRef,
  }) : _input = magnet;

  final String name, provider, quality, _input;
  final int? seeds;
  final String? size;
  final bool hasManifest;
  String? get _directoryManifest => hasManifest && provider == 'YTS' ? _manifestAddress(magnet) : null;
  bool get canFetchManifest => _directoryManifest != null;
  final List<String> webSeedUrls;
  final String episodeFile;
  final EpisodeRef? episodeRef;

  // The route, cache key and probe only see the redacted identity. The
  // original magnet belongs to this in-memory choice, never to MovieSource.
  String get magnet {
    if (!_input.contains('&')) return _input;
    final parsed = _Magnet.parse(_input);
    return parsed != null && parsed.mirrors != null ? parsed.link : _input;
  }

  BtOption withMirrors(List<String> urls) => urls.isEmpty
      ? this
      : BtOption(
          name: name,
          provider: provider,
          quality: quality,
          magnet: _input,
          seeds: seeds,
          size: size,
          hasManifest: hasManifest,
          webSeedUrls: urls,
          episodeFile: episodeFile,
          episodeRef: episodeRef,
        );

  static JsonMap playback(String input, BtOption? option, {required bool webSeed}) {
    final selected = _Magnet.parse(input);
    final original = option == null || option._input == input ? selected : _Magnet.parse(option._input);
    // A mirror must never replace a different route's identity or read a
    // different file. Mobile local files have been resolved to absolute paths.
    final matches = selected == null
        ? original == null && option?.provider == '本机' && input.toLowerCase().endsWith('.torrent')
        : selected.link == original?.link;
    final useMirrors = webSeed && matches;
    final file = option?.episodeFile ?? '';
    if (file.isNotEmpty && !matches) throw const FormatException('BT 版本和分集文件不匹配，请重新选集。');
    final urls = useMirrors
        ? {...?option?.webSeedUrls}.where((url) => _safeMirror(url, file: true)).take(maxBtMirrors).toList()
        : const <String>[];
    final safeInput = selected?.mirrors == null ? input : selected!.link;
    return {
      'input': useMirrors && original?.mirrors != null ? original!.playbackLink : safeInput,
      if (urls.isNotEmpty) 'webSeedUrls': urls,
      if (file.isNotEmpty) 'episodeFile': file,
    };
  }

  bool get fromDirectory =>
      episodeFile.isNotEmpty || BtVersionSource.values.any((source) => source.includes(provider));
  int get tier => btTier(quality);
  String? get fingerprint {
    final hash = btFingerprint(_input);
    if (hash == null || episodeFile.isEmpty) return hash;
    return sha256.convert(utf8.encode(jsonEncode([hash, episodeFile]))).toString();
  }
}

int compareBtOptions(BtOption a, BtOption b) =>
    a.tier == b.tier ? (b.seeds ?? 0) - (a.seeds ?? 0) : b.tier - a.tier;

final class BtMeasurement {
  const BtMeasurement({
    required this.title,
    required this.originalTitle,
    required this.year,
    required this.imdb,
    required this.provider,
    required this.url,
    required this.quality,
    required this.width,
    required this.height,
    required this.seconds,
    required this.checkedAt,
    required this.fingerprint,
  });

  final String title, originalTitle, imdb, provider, url, quality, fingerprint;
  final int year, width, height, seconds;
  final DateTime checkedAt;

  int get tier => btTier(quality);

  factory BtMeasurement.fromJson(JsonMap row) => BtMeasurement(
    title: jsonText(row['title']),
    originalTitle: jsonText(row['originalTitle']),
    year: jsonInt(row['year']),
    imdb: jsonText(row['imdb']),
    provider: jsonText(row['provider']),
    url: jsonText(row['url']),
    quality: jsonText(row['quality']),
    width: jsonInt(row['width']),
    height: jsonInt(row['height']),
    seconds: jsonInt(row['seconds']),
    checkedAt: DateTime.parse(jsonText(row['checkedAt'])),
    fingerprint: jsonText(row['fingerprint']),
  );

  JsonMap toJson() => {
    'title': title,
    'originalTitle': originalTitle,
    'year': year,
    'imdb': imdb,
    'provider': provider,
    'url': url,
    'quality': quality,
    'width': width,
    'height': height,
    'seconds': seconds,
    'checkedAt': checkedAt.toUtc().toIso8601String(),
    'fingerprint': fingerprint,
  };

  static BtMeasurement? observe(
    BtListing listing,
    BtOption option, {
    required int width,
    required int height,
    required int seconds,
    DateTime? now,
  }) {
    final fingerprint = option.fingerprint;
    if (listing.provider != option.provider || fingerprint == null) return null;
    final time = now ?? DateTime.now();
    final row = BtMeasurement(
      title: listing.title,
      originalTitle: listing.originalTitle,
      year: listing.year,
      imdb: listing.imdb,
      provider: listing.provider,
      url: listing.url,
      quality: option.quality,
      width: width,
      height: height,
      seconds: seconds,
      checkedAt: time,
      fingerprint: fingerprint,
    );
    return row.valid(listing, time) ? row : null;
  }

  bool fresh(DateTime now) =>
      !checkedAt.isAfter(now) && checkedAt.isAfter(now.subtract(const Duration(days: 30)));

  bool valid(BtListing listing, DateTime now) => fresh(now) && _matchesListing(listing);

  bool _matchesListing(BtListing listing) =>
      width >= 320 &&
      width <= 16384 &&
      height >= 240 &&
      height <= 8640 &&
      seconds >= 3600 &&
      seconds <= 36000 &&
      tier != 0 &&
      quality == '${videoTier(width, height)}p' &&
      listing.has(tier) &&
      title == listing.title &&
      originalTitle == listing.originalTitle &&
      year == listing.year &&
      imdb == listing.imdb &&
      url == listing.url &&
      provider == listing.provider &&
      btDirectoryHost(url) == provider &&
      sameCut(seconds, listing.durationSeconds) &&
      _hexFingerprint.hasMatch(fingerprint);

  bool matches(BtOption option) =>
      option.provider == provider && option.quality == quality && option.fingerprint == fingerprint;
}

final class BtEdition {
  const BtEdition(this.listing, this.measurement);

  final BtListing listing;
  final BtMeasurement measurement;

  MovieSource get route => MovieSource(
    url: 'bt-verified:${measurement.fingerprint}',
    label: 'BT · ${listing.provider}',
    provider: 'BT',
    width: measurement.width,
    height: measurement.height,
    durationSeconds: measurement.seconds,
    measured: true,
    verified: true,
  );

  bool matches(BtOption option) => measurement.matches(option);
}

final class BtTarget {
  const BtTarget(this.title, this.tier, this.upgrade);

  final BtTitle title;
  final int tier;
  final bool upgrade;
  String get quality => '${tier}p';
  String get key => '${title.listings.first.url}|$quality';
  List<BtListing> get listings =>
      title.listings.where((row) => row.has(tier)).toList()
        ..sort((a, b) => (b.seedersAtCheck ?? 0) - (a.seedersAtCheck ?? 0));
}

final class _VerifiedRoute {
  const _VerifiedRoute(this.card, this.edition, this.names);

  final Film card;
  final BtEdition edition;
  final Set<String> names;
}

/// A view of the current public library and its accepted BT measurements.
/// The playable magnet is never stored here; callers still re-resolve its listing.
final class BtVerifiedIndex {
  factory BtVerifiedIndex({
    required Iterable<BtTitle> titles,
    required Iterable<BtMeasurement> measurements,
    Iterable<Film> library = const [],
    Iterable<String> blocked = const [],
    DateTime? now,
  }) {
    final directory = List<BtTitle>.unmodifiable(titles);
    final byUrl = <String, BtTitle>{};
    for (final title in directory) {
      for (final listing in title.listings) {
        byUrl.putIfAbsent(listing.url, () => title);
      }
    }
    return BtVerifiedIndex._build(
      directory,
      byUrl,
      {for (final (i, title) in directory.indexed) title: i},
      measurements,
      List.unmodifiable(library),
      blocked.toSet(),
      now ?? DateTime.now(),
    );
  }

  BtVerifiedIndex._build(
    this._titles,
    Map<String, BtTitle> byUrl,
    Map<BtTitle, int> order,
    Iterable<BtMeasurement> measurements,
    this._library,
    Set<String> blocked,
    DateTime now,
  ) : _builtAt = now {
    final checks = <BtTitle, Map<String, List<BtMeasurement>>>{};
    for (final row in measurements) {
      if (blocked.contains(row.fingerprint)) continue;
      final title = byUrl[row.url];
      if (title == null) continue;
      if (row.checkedAt.isAfter(now)) {
        final pending = _nextObservation;
        if (pending == null || row.checkedAt.isBefore(pending)) _nextObservation = row.checkedAt;
        continue;
      }
      if (row.fresh(now)) checks.putIfAbsent(title, () => {}).putIfAbsent(row.url, () => []).add(row);
    }
    if (checks.isEmpty) {
      records = const [];
      return;
    }
    final aliases = _libraryAliases(_library);
    final accepted = <BtMeasurement>[];
    final seen = <String>{};
    for (final title in checks.keys.toList()..sort((a, b) => order[a]!.compareTo(order[b]!))) {
      final names = _listingNames(title);
      final candidates = {for (final name in names) ...?aliases[(name, title.year)]};
      final checkedListings = checks[title]!;
      for (final listing in title.listings) {
        final rows = checkedListings[listing.url];
        if (rows == null) continue;
        final newest = rows.indexed.toList()
          ..sort((a, b) {
            final age = b.$2.checkedAt.compareTo(a.$2.checkedAt);
            return age != 0 ? age : a.$1.compareTo(b.$1);
          });
        for (final (_, row) in newest) {
          if (!row._matchesListing(listing) ||
              !sameCut(title.minutes * 60, row.seconds) ||
              !seen.add(row.fingerprint))
            continue;
          final uniqueCuts = <(String, int), Film>{};
          for (final film in candidates.where((film) => _fitsVerified(film, row.seconds))) {
            uniqueCuts.putIfAbsent((film.id, film.durationSeconds), () => film);
          }
          final possible = uniqueCuts.values;
          final identities = possible.map((film) => film.identity).toSet();
          if (identities.length > 1) continue;
          final durations = possible.map((film) => film.durationSeconds);
          final conflicting =
              possible.length > 1 && durations.reduce(math.max) - durations.reduce(math.min) > 60;
          final card = conflicting || possible.isEmpty
              ? _standalone(title, listing, row, differentCut: candidates.isNotEmpty)
              : possible.first;
          final route = _VerifiedRoute(card, BtEdition(listing, row), {...names, ..._filmNames(card)});
          _routes.putIfAbsent((card.year, card.identity), () => []).add(route);
          _byTitle.putIfAbsent(title, () => []).add(route.edition);
          _bookmarks.putIfAbsent(card.id, () => title);
          accepted.add(row);
        }
      }
    }
    records = List.unmodifiable(accepted);
  }

  final List<BtTitle> _titles;
  final List<Film> _library;
  final DateTime _builtAt;
  DateTime? _nextObservation;
  final _routes = <(int, String), List<_VerifiedRoute>>{};
  // Built in recommendation order, even when the newest checks arrived first.
  final _byTitle = <BtTitle, List<BtEdition>>{};
  final _bookmarks = <String, BtTitle>{};

  /// Accepted at construction. Use [forFilm] or [activeFilms] for live visibility.
  late final List<BtMeasurement> records;

  late final _expiry = nextExpiryAt(now: _builtAt);

  bool currentAt(DateTime now) =>
      !now.isBefore(_builtAt) && _nextObservation?.isAfter(now) != false && _expiry?.isAfter(now) != false;

  DateTime? nextExpiryAt({DateTime? now}) {
    final time = now ?? DateTime.now();
    DateTime? earliest;
    for (final row in records) {
      final expiry = row.checkedAt.add(const Duration(days: 30));
      if (expiry.isAfter(time) && (earliest == null || expiry.isBefore(earliest))) earliest = expiry;
    }
    return earliest;
  }

  BtTitle? titleFor(Film card) {
    final title = _bookmarks[card.id];
    return title != null && title.year == card.year ? title : null;
  }

  Iterable<BtEdition> forTitle(BtTitle title, {DateTime? now}) {
    final time = now ?? DateTime.now();
    return (_byTitle[title] ?? const <BtEdition>[]).where((e) => e.measurement.fresh(time));
  }

  List<BtEdition> forFilm(Film film, {DateTime? now}) {
    if (film.personal || film.durationSeconds < 3600) return [];
    final candidates = _routes[(film.year, film.identity)];
    if (candidates == null) return [];
    final time = now ?? DateTime.now();
    return [
      for (final route in candidates)
        if ((route.names.contains(film.titleKey) || route.names.contains(film.originalKey)) &&
            _fitsVerified(film, route.edition.measurement.seconds) &&
            route.edition.measurement.fresh(time))
          route.edition,
    ];
  }

  List<Film> activeFilms({bool withRoutes = false, DateTime? now}) {
    final time = now ?? DateTime.now();
    final result = <Film>[];
    for (final group in _routes.values) {
      final chosen = group.where((row) => row.edition.measurement.fresh(time)).firstOrNull;
      if (chosen == null) continue;
      final card = chosen.card;
      if (!withRoutes) {
        result.add(card);
        continue;
      }
      final urls = <String>{};
      final sources = [
        ...card.sources.where((route) => route.provider != 'BT'),
        ...forFilm(card, now: time).map((edition) => edition.route),
      ];
      result.add(card.copyWith(sources: sources.where((route) => urls.add(route.url)).toList()));
    }
    return result;
  }

  List<BtTarget> plan({Iterable<(Film, int)>? grades, DateTime? now}) {
    final time = now ?? DateTime.now();
    final measured = <String, Set<int>>{};
    for (final row in records.where((row) => row.fresh(time))) {
      measured.putIfAbsent(row.url, () => {}).add(row.tier);
    }
    final known = <(String, int), List<(int seconds, int tier)>>{};
    final baseline = grades ?? _library.expand((film) => verifiedGrades(film).map((tier) => (film, tier)));
    for (final (film, tier) in baseline) {
      if (film.personal || film.durationSeconds < 3600 || tier <= 0) continue;
      for (final key in _filmNames(film)) {
        known.putIfAbsent((key, film.year), () => []).add((film.durationSeconds, tier));
      }
    }
    final queue = <(BtTarget, int priority, int seeds)>[];
    for (final title in _titles) {
      if (title.minutes > 0 && title.minutes < 60) continue;
      final seconds = title.minutes * 60;
      final tiers = {
        if (title.upgradeFrom > 0) title.upgradeFrom,
        for (final listing in title.listings) ...?measured[listing.url],
        for (final name in _listingNames(title))
          for (final sample in known[(name, title.year)] ?? const <(int, int)>[])
            if (sameCut(sample.$1, seconds)) sample.$2,
      };
      final highest = tiers.fold(0, math.max);
      final seeds = title.listings.fold(0, (most, listing) => math.max(most, listing.seedersAtCheck ?? 0));
      for (final tier in _tiers) {
        if (!title.includes(tier) || tiers.contains(tier) || tier <= 1080 && highest >= tier) continue;
        final upgrade = highest > 0 && highest <= 1080 && tier >= 1440;
        final priority =
            (upgrade ? 8 : 0) +
            (tier >= 1440 ? 4 : 0) +
            (title.year >= 2021 ? 2 : 0) +
            (tier == 1440 ? 1 : 0);
        queue.add((BtTarget(title, tier, upgrade), priority, seeds));
      }
    }
    final sorted = queue.indexed.toList()
      ..sort((a, b) {
        final urgency = b.$2.$2.compareTo(a.$2.$2);
        if (urgency != 0) return urgency;
        final speed = b.$2.$3.compareTo(a.$2.$3);
        return speed == 0 ? a.$1.compareTo(b.$1) : speed;
      });
    return sorted.map((row) => row.$2.$1).toList();
  }
}

Set<String> _filmNames(Film film) => {film.titleKey, film.originalKey}..remove('');

Set<String> _listingNames(BtTitle title) => {
  for (final listing in title.listings) ...[displayKey(listing.title), displayKey(listing.originalTitle)],
}..remove('');

Map<(String, int), List<Film>> _libraryAliases(List<Film> library) {
  final names = <(String, int), List<Film>>{};
  for (final film in library) {
    if (film.personal || film.durationSeconds < 3600) continue;
    for (final name in _filmNames(film)) {
      names.putIfAbsent((name, film.year), () => []).add(film);
    }
  }
  return names;
}

bool _fitsVerified(Film film, int seconds) => (film.durationSeconds - seconds).abs() <= 90;

const _differentBtCut = ' · BT 不同片长';

Film _standalone(BtTitle title, BtListing listing, BtMeasurement row, {required bool differentCut}) => Film(
  id: 'bt-film:${stableId(listing.url)}',
  title: differentCut ? '${title.title}$_differentBtCut' : title.title,
  originalTitle: title.originalTitle,
  year: row.year,
  imdb: title.imdb,
  durationSeconds: row.seconds,
  indexed: true,
  origin: 'Community',
  region: title.region,
  genres: title.genres,
  poster: differentCut ? '' : title.poster,
  backdrop: differentCut ? '' : title.backdrop,
);

final class _OverlayCache {
  _OverlayCache(this.index, this.additional, this.blocked);

  final BtVerifiedIndex index;
  final List<BtMeasurement> additional;
  final Set<String> blocked;

  bool reusable(List<BtMeasurement> rows, Set<String> revoked, DateTime now) =>
      index.currentAt(now) &&
      rows.length == additional.length &&
      rows.indexed.every((entry) => identical(additional[entry.$1], entry.$2)) &&
      revoked.length == blocked.length &&
      revoked.every(blocked.contains);
}

final class BtCatalog {
  BtCatalog._(
    this.titles,
    this.measurements,
    this._series,
    this._byYear,
    this._movieIds,
    this._byImdb,
    this._byUrl,
    this._postings,
    this._library,
    this._fetch,
    this.ratings,
  );

  final List<BtTitle> titles;
  final List<BtMeasurement> measurements;
  final Map<String, (String, int)> _series;
  final Map<int, Map<String, List<BtTitle>>> _byYear;
  final Map<(String, int), String> _movieIds;
  final Map<(String, int), BtTitle> _byImdb;
  final Map<String, BtTitle> _byUrl;
  final TitlePostings<BtTitle> _postings;
  final List<Film> _library;
  final ImdbRatings ratings;
  final CatalogFetch? _fetch;
  final _searches = <(String, int, String), (DateTime, Future<List<BtOption>>)>{};
  final _pages = <String, Future<Uint8List>>{};
  late final _titleOrder = {for (final (i, title) in titles.indexed) title: i};
  _OverlayCache? _overlay;

  static Future<BtCatalog> load(
    String contentRoot, {
    List<Film> library = const [],
    CatalogFetch? fetch,
    ImdbRatings? ratings,
  }) async {
    final data = await Isolate.run(() => _loadBt(contentRoot, library));
    return BtCatalog._(
      data.titles,
      data.measurements,
      data.series,
      data.index,
      data.movieIds,
      data.byImdb,
      data.urls,
      data.postings,
      library,
      fetch,
      ratings ?? ImdbRatings(),
    );
  }

  List<BtTitle> browse([BtFilter filter = const BtFilter()]) => _browse(filter, null);

  // Find the ordinary cards for a BT-only spelling, without adding any
  // providers or bypassing the ordinary catalogue's visibility filters.
  Map<(String, int), BtTitle> linkedNames(TitleQuery query) => {
    for (final title in _postings.candidates(query))
      if (title.directoryNames.isNotEmpty && query.matches(title.searchKey))
        for (final name in title.directoryNames) (name, title.year): title,
  };

  /// Pair catalogue cards for display only. A name match with unknown runtime
  /// does not verify a cut, a playback route, or a resume position.
  BtTitle? directoryMatch(Film film) {
    if (film.personal || film.isSeries || film.isEpisode) return null;
    if (film.id.startsWith('bt-')) return titleForBookmark(film);
    final year = _byYear[film.year];
    if (year == null) return null;
    final mapped = _movieIds[(film.titleKey, film.year)];
    if (mapped != null && (mapped.isEmpty || film.imdb.isNotEmpty && film.imdb != mapped)) return null;
    final id = mapped ?? film.imdb;
    final identified = _byImdb[(id, film.year)];
    final primary = year[film.titleKey];
    final original = film.originalKey.isEmpty ? null : year[film.originalKey];
    if (identified == null && primary == null && original == null) return null;
    BtTitle? match;
    for (final candidate in {if (identified != null) identified, ...?primary, ...?original}) {
      if (candidate.imdb.isEmpty && candidate.listings.any((row) => _imdb.hasMatch(row.imdb))) continue;
      if (id.isNotEmpty && candidate.imdb.isNotEmpty && id != candidate.imdb) continue;
      if (film.durationSeconds > 0 &&
          candidate.listings.any(
            (row) => row.durationSeconds > 0 && (row.durationSeconds - film.durationSeconds).abs() > 90,
          ))
        continue;
      if (match != null) return null;
      match = candidate;
    }
    return match;
  }

  /// Empty measured tiers mean any verified grade. Advertised grades in
  /// [filter] are alternatives, and must not influence a measured-only tie.
  List<BtTitle> browseMeasured(
    BtFilter filter,
    BtVerifiedIndex verified, {
    required Set<int> measuredTiers,
    required Set<String> blocked,
    DateTime? now,
  }) {
    final time = now ?? DateTime.now();
    final best = <BtTitle, int>{};
    for (final title in verified._byTitle.keys) {
      for (final edition in verified.forTitle(title, now: time)) {
        final row = edition.measurement;
        if (blocked.contains(row.fingerprint) ||
            filter.russian && row.provider == 'YTS' ||
            filter.upgrades && !title.upgrade(row.tier, russian: filter.russian) ||
            measuredTiers.isNotEmpty && !measuredTiers.contains(row.tier))
          continue;
        best[title] = math.max(best[title] ?? 0, row.tier);
      }
    }
    return _browse(filter, best);
  }

  List<BtTitle> _browse(BtFilter filter, Map<BtTitle, int>? measured) {
    if (measured == null &&
        filter.query.isEmpty &&
        !filter.hasTier &&
        filter.genres.isEmpty &&
        filter.regions.isEmpty &&
        filter.periods.isEmpty &&
        filter.ratings.isEmpty &&
        filter.doubanRatings.isEmpty &&
        filter.genre.isEmpty &&
        filter.region.isEmpty &&
        filter.year == 0 &&
        filter.period.isEmpty &&
        filter.sort == CatalogSort.recommended &&
        !filter.russian &&
        !filter.upgrades &&
        !filter.recent)
      return titles;
    final query = splitTitle(filter.query);
    final search = TitleQuery(query.title);
    final key = search.key;
    final yearOnly = RegExp(r'^[1-9][0-9]{3}$').hasMatch(key) ? int.parse(key) : null;
    final advertised = filter.hasTier ? _tiers.where(filter.acceptsTier).toList() : null;
    final candidates = measured != null && advertised == null
        ? measured.keys
        : yearOnly != null || key == '阿凡达2' || key == '阿凡达3'
        ? titles
        : _postings.candidates(search);
    final matches = filter.metadataPredicate(ratings, requireKnownRegion: true);
    bool matchesGrade(BtTitle title) {
      if (advertised == null) return measured != null || filter._advertised(title, 0);
      for (final grade in advertised) {
        if (filter._advertised(title, grade)) {
          if (measured != null && filter.sort == CatalogSort.quality) {
            measured[title] = math.max(measured[title] ?? 0, grade);
          }
          return true;
        }
      }
      return measured?.containsKey(title) == true;
    }

    final filtered = candidates
        .where(
          (title) =>
              (query.year == 0 || query.year == title.year) &&
              (filter.query.trim().isEmpty ||
                  key.isNotEmpty &&
                      (search.matches(title.searchKey) ||
                          yearOnly == title.year ||
                          (key == '阿凡达2' && title.year == 2022 || key == '阿凡达3' && title.year == 2025) &&
                              title.title.startsWith('阿凡达'))) &&
              (!filter.recent || title.year >= 2021) &&
              matches(title) &&
              matchesGrade(title),
        )
        .toList();
    if (key.isNotEmpty && filter.sort == CatalogSort.recommended && yearOnly == null) {
      return search.ranked(filtered, (title) => search.rank(title.searchKey));
    }
    return filter.sort.order(
      filtered,
      qualityOf: (title) => measured?[title] ?? title.grades,
      ratings: ratings,
    );
  }

  BtTitle? match(Film film, {bool upgrade = false}) {
    if (film.personal ||
        film.isEpisode ||
        film.isSeries ||
        film.year < 1880 ||
        film.year > 2200 ||
        !upgrade && film.durationSeconds > 0 && film.durationSeconds < 3600)
      return null;
    final year = _byYear[film.year];
    if (year == null) return null;
    final films = {...?year[film.titleKey], ...?year[film.originalKey]}
        .where((title) {
          if (upgrade)
            return (title.includes(2160) || title.includes(1440)) &&
                sameCut(title.durationSeconds, film.durationSeconds);
          final durations = title.listings.map((row) => row.durationSeconds).where((seconds) => seconds > 0);
          if (durations.any(
            (seconds) =>
                seconds < 3600 || film.durationSeconds > 0 && (seconds - film.durationSeconds).abs() > 90,
          ))
            return false;
          return durations.isNotEmpty && film.durationSeconds > 0 ||
              film.originalKey.isNotEmpty &&
                  title.listings.any((row) => displayKey(row.originalTitle) == film.originalKey);
        })
        .take(2)
        .toList();
    return films.length == 1 ? films.single : null;
  }

  Future<Uint8List> _read(String address) {
    final fetch = _fetch;
    if (fetch == null) throw const HttpException('未配置 BT 目录连接');
    return readLimited(fetch, Uri.parse(address), timeout: const Duration(seconds: 14));
  }

  Future<List<BtOption>> versions(
    BtTitle title, {
    BtFilter filter = const BtFilter(),
    BtVersionSource? source,
  }) async {
    final bids = title.listings.where(
      (row) => (source == null || source.includes(row.provider)) && filter.includes(title, row),
    );
    final outcomes = await Future.wait(
      bids.map((listing) async {
        try {
          final options = await _directory(listing.url, listing, shared: true);
          return (options.where((option) => filter.allows(title, option.tier)).toList(), null as Exception?);
        } on Exception catch (error) {
          return (const <BtOption>[], error);
        }
      }),
    );
    if (outcomes.isNotEmpty && outcomes.every((result) => result.$2 != null)) throw outcomes.first.$2!;
    final seen = <(String?, String)>{};
    final ranked = outcomes
        .expand((outcome) => outcome.$1)
        .where((option) => seen.add((option.fingerprint, option.provider)))
        .toList();
    return ranked..sort(compareBtOptions);
  }

  Future<List<BtOption>> directory(String address, {BtListing? expected}) =>
      _directory(address, expected, shared: false);

  Future<List<BtOption>> _directory(String address, BtListing? expected, {required bool shared}) async {
    final provider = btDirectoryHost(address);
    final searchUrl = expected?.searchUrl;
    if (provider.isEmpty ||
        expected != null && (address != expected.url || expected.provider != provider) ||
        searchUrl != null && (provider != 'NNM-Club' || !_nnmSearch.hasMatch(searchUrl)))
      throw const FormatException('不支持该目录地址。');
    final url = searchUrl ?? address;
    final work = shared
        ? _pages.putIfAbsent(
            url,
            () => _read(url).whenComplete(() {
              _pages.remove(url);
            }),
          )
        : _read(url);
    final data = await work;
    if (provider == 'YTS')
      return parseYts(
        data,
        imdb: Uri.parse(address).queryParameters['query_term']!,
        year: expected?.year ?? 0,
        seconds: expected?.durationSeconds ?? 0,
      );
    final html = provider == 'NNM-Club' ? _decode1251(data) : utf8.decode(data, allowMalformed: true);
    if (searchUrl != null)
      return parseNnm(
        html,
        expected!.originalTitle,
        expected.year,
        topic: Uri.parse(address).queryParameters['t']!,
        quality: expected.quality,
      );
    final title = plainText(_capture(html, r'<title[^>]*>(.*?)</title>'), limit: 400);
    if (title.isEmpty ||
        expected != null &&
            (!title.contains('${expected.year}') ||
                _grade(title) != expected.quality ||
                !displayKey(title).contains(displayKey(expected.originalTitle))))
      return [];
    final segment = provider == 'Rutor'
        ? _capture(html, r'''<div\s+id=["']download["'][^>]*>(.*?)</div>''')
        : html;
    final magnet = _uniqueMagnet(segment);
    return magnet == null
        ? []
        : [
            BtOption(
              name: trimLength(title, 215),
              provider: provider,
              quality: _grade(title),
              magnet: magnet,
              seeds: expected?.seedersAtCheck,
              size: expected?.sizeGB == null ? null : '${expected!.sizeGB} GB',
            ),
          ];
  }

  Future<List<BtOption>> findVersions(String title, int year, {bool russian = false}) async {
    if (!isSearchTerm(title)) return [];
    if (!russian) return _find(title, year, 'YTS');
    final list = await Future.wait(
      ['Rutor', 'NNM-Club'].map((site) async {
        try {
          return (await _find(title, year, site), null as Exception?);
        } on Exception catch (error) {
          return (const <BtOption>[], error);
        }
      }),
    );
    if (list.every((row) => row.$2 != null)) throw list.first.$2!;
    return list.expand((row) => row.$1).toList();
  }

  Future<List<BtOption>> _find(String title, int year, String site) {
    final key = (title, year, site);
    final now = DateTime.now();
    _searches.removeWhere((_, row) => !row.$1.isAfter(now));
    return _searches
        .putIfAbsent(
          key,
          () => (
            now.add(const Duration(seconds: 20)),
            Future(() async {
              try {
                final term = title.trim();
                final result = switch (site) {
                  'YTS' => parseYts(
                    await _read('$_yts?query_term=${Uri.encodeQueryComponent(term)}&limit=20'),
                    year: year,
                  ),
                  'Rutor' => parseRutor(
                    utf8.decode(
                      await _read(
                        'https://rutor.info/search/0/1/0/0/${Uri.encodeComponent(term.split(RegExp(r'[^\p{L}\p{N}]+', unicode: true)).where((s) => s.isNotEmpty).take(3).join(' '))}',
                      ),
                      allowMalformed: true,
                    ),
                    term,
                    year,
                  ),
                  _ => parseNnm(
                    _decode1251(
                      await _read(
                        'https://nnmclub.to/?q=${Uri.encodeQueryComponent(year > 0 ? '$term $year' : term)}&w=title',
                      ),
                    ),
                    term,
                    year,
                  ),
                };
                if (result.isEmpty) _searches.remove(key);
                return result;
              } on Exception {
                _searches.remove(key);
                rethrow;
              }
            }),
          ),
        )
        .$2;
  }

  Future<Uint8List?> manifest(BtOption option) async {
    final address = option._directoryManifest;
    if (address == null) return null;
    final data = await _read(address);
    if (data.isEmpty || data.first != 0x64) throw const FormatException('返回的种子清单格式异常。');
    return data;
  }

  BtVerifiedIndex verifiedIndex({
    Iterable<BtMeasurement> additional = const [],
    Iterable<String> blocked = const [],
    Iterable<Film>? library,
    DateTime? now,
  }) {
    final timestamp = now ?? DateTime.now();
    final rows = additional is List<BtMeasurement> ? additional : additional.toList();
    final revoked = blocked is Set<String> ? blocked : blocked.toSet();
    final cached = _overlay;
    if (library == null && cached != null && cached.reusable(rows, revoked, timestamp)) return cached.index;
    final index = BtVerifiedIndex._build(
      titles,
      _byUrl,
      _titleOrder,
      [...measurements, ...rows],
      library == null ? _library : List.unmodifiable(library),
      revoked,
      timestamp,
    );
    if (library == null) _overlay = _OverlayCache(index, List.unmodifiable(rows), Set.unmodifiable(revoked));
    return index;
  }

  /// The saved ID belongs to the exact verified listing, which need not be the title's first listing.
  BtTitle? titleForBookmark(Film film) {
    if (!film.id.startsWith('bt-film:')) return null;
    final titles = _byYear[film.year];
    if (titles == null) return null;
    final name = film.title.endsWith(_differentBtCut)
        ? displayKey(film.title.substring(0, film.title.length - _differentBtCut.length))
        : film.titleKey;
    final matches = {...?titles[name], ...?titles[film.originalKey]};
    return matches
        .where((title) => title.listings.any((listing) => film.id == 'bt-film:${stableId(listing.url)}'))
        .firstOrNull;
  }

  BtListing? listingFor(BtTitle title, BtOption option) =>
      title.listings.where((row) => row.provider == option.provider && row.has(option.tier)).firstOrNull;
}

typedef _BtData = ({
  List<BtTitle> titles,
  List<BtMeasurement> measurements,
  Map<String, (String, int)> series,
  Map<int, Map<String, List<BtTitle>>> index,
  Map<(String, int), String> movieIds,
  Map<(String, int), BtTitle> byImdb,
  Map<String, BtTitle> urls,
  TitlePostings<BtTitle> postings,
});

_BtData _loadBt(String root, List<Film> library) {
  List rows(String name, int max) {
    final file = File(p.join(root, 'stations', '$name.json'));
    if (file.lengthSync() > max) throw FormatException('BT 目录文件过大：$name');
    final raw = jsonDecode(file.readAsStringSync());
    if (raw is! List) throw FormatException('BT 目录格式错误：$name');
    return raw;
  }

  final series = <String, (String, int)>{};
  for (final row in rows('bt-series', 2097152)) {
    if (row case [String key, String imdb, int season]
        when _imdb.hasMatch(imdb) && season > 0 && season <= 999 && !series.containsKey(key)) {
      series[key] = (imdb, season);
    } else {
      throw const FormatException('电视剧 BT 编号或季号无效。');
    }
  }
  final imported = <BtListing>[];
  for (final name in ['bt-russia', 'bt-international', 'bt-qhd', 'bt-upgrades']) {
    imported.addAll(
      rows(name, 3000000)
          .whereType<JsonMap>()
          .map(BtListing.fromJson)
          .where(
            (row) =>
                row.title.length <= 120 &&
                row.originalTitle.length <= 160 &&
                row.year >= 1888 &&
                row.year <= 2100 &&
                (row.tier == 2160 || row.tier == 1440) &&
                row.gradeMask == 0 &&
                btDirectoryHost(row.url) == row.provider &&
                row.provider.isNotEmpty &&
                isSearchTerm(row.title) &&
                isSearchTerm(row.originalTitle) &&
                (name != 'bt-upgrades' || row.durationSeconds >= 3600) &&
                (row.searchUrl == null ||
                    row.provider == 'NNM-Club' && _nnmSearch.hasMatch(row.searchUrl!)) &&
                (row.provider != 'YTS' ||
                    _imdb.hasMatch(row.imdb) && Uri.parse(row.url).queryParameters['query_term'] == row.imdb),
          ),
    );
  }
  final compact = <BtListing>[];
  for (final row in rows('bt-features', 8388608).whereType<List>()) {
    if (row.length != 7) continue;
    final imdb = jsonText(row[0]), original = jsonText(row[1]);
    final title = jsonText(row[2]).isEmpty ? original : jsonText(row[2]);
    final year = jsonInt(row[3]), minutes = jsonInt(row[4]), mask = jsonInt(row[5]), prior = jsonInt(row[6]);
    if (!_imdb.hasMatch(imdb) ||
        year < 1888 ||
        year > 2100 ||
        minutes < 60 ||
        minutes > 600 ||
        mask < 1 ||
        mask > 15 ||
        !const {0, 720, 1080}.contains(prior) ||
        !isSearchTerm(title) ||
        (original != title && !isSearchTerm(original)))
      continue;
    final grade = _tiers.firstWhere((tier) => mask & _bits[tier]! != 0);
    compact.add(
      BtListing(
        title: title,
        originalTitle: original,
        year: year,
        imdb: imdb,
        provider: 'YTS',
        url: '$_yts?query_term=$imdb&limit=5',
        quality: '${grade}p',
        durationSeconds: minutes * 60,
        gradeMask: mask,
        upgradeFrom: prior,
      ),
    );
  }
  final known = compact.map((row) => row.imdb).toSet();
  final combined = [
    ...imported.where((row) => row.provider != 'YTS' || !known.contains(row.imdb)),
    ...compact,
  ];
  final aliases = <(String, int), String>{};
  final normalized = <String, String>{};
  String nameKey(String name) => normalized.putIfAbsent(name, () => displayKey(name));
  final groups = <(String, int), List<BtListing>>{};
  final seen = <String>{};
  for (final row in combined) {
    final key = (nameKey(row.title), row.year);
    final alias = aliases.putIfAbsent(key, () => nameKey(row.originalTitle));
    if (seen.add(row.url)) groups.putIfAbsent((alias, row.year), () => []).add(row);
  }
  final tags = <String, (String, List<String>)>{};
  final duplicates = <String>{};
  for (final row in rows('bt-tags', 16777216).whereType<List>()) {
    if (row.length != 3 || !_imdb.hasMatch(jsonText(row[0])) || row[1] is! String || row[2] is! String)
      continue;
    final id = row[0] as String, region = row[1] as String, genre = row[2] as String;
    if (region.length > 200 || genre.length > 200) continue;
    if (tags.containsKey(id)) duplicates.add(id);
    tags[id] = (region.trim(), genre.split('/').map((g) => g.trim()).where((g) => g.isNotEmpty).toList());
  }
  for (final id in duplicates) {
    tags.remove(id);
  }
  final byName = <(int, String), List<Film>>{};
  for (final film in library.where((film) => !film.personal && film.durationSeconds >= 3600)) {
    for (final key in {film.titleKey, film.originalKey}..remove('')) {
      byName.putIfAbsent((film.year, key), () => []).add(film);
    }
  }
  final matches = <List<BtListing>, Film>{};
  final cardCount = <String, int>{};
  final imdbCount = <String, int>{};
  for (final listings in groups.values) {
    final ids = listings.map((row) => row.imdb).where(_imdb.hasMatch).toSet();
    if (ids.length == 1) imdbCount.update(ids.single, (value) => value + 1, ifAbsent: () => 1);
    final durations = listings.map((row) => row.durationSeconds).where((seconds) => seconds > 0).toList();
    if (durations.isEmpty || durations.any((seconds) => seconds < 3600)) continue;
    final names = listings.expand((row) => [nameKey(row.title), nameKey(row.originalTitle)]).toSet();
    final candidates = names
        .expand((name) => byName[(listings.first.year, name)] ?? const <Film>[])
        .toSet()
        .where((film) => durations.every((seconds) => (film.durationSeconds - seconds).abs() <= 90))
        .toList();
    if (candidates.isEmpty ||
        candidates.any((film) => film.identity != candidates.first.identity) ||
        candidates.map((film) => film.durationSeconds).reduce(math.max) -
                candidates.map((film) => film.durationSeconds).reduce(math.min) >
            60)
      continue;
    candidates.sort((a, b) => (a.indexed ? 1 : 0) - (b.indexed ? 1 : 0));
    final film = candidates.first;
    matches[listings] = film;
    cardCount.update(film.identity, (value) => value + 1, ifAbsent: () => 1);
  }
  // Four independent ranking flags. Appending within a bin preserves source
  // order on ties and avoids re-reading every listing in a sort comparator.
  final ranked = List.generate(16, (_) => <BtTitle>[]);
  final movieIds = <(String, int), String>{};
  if (File(p.join(root, 'stations', 'movie-ids.json')).existsSync()) {
    for (final row in rows('movie-ids', 8388608)) {
      if (row case [String title, int year, String id] when _imdb.hasMatch(id)) {
        movieIds.update((nameKey(title), year), (old) => old == id ? id : '', ifAbsent: () => id);
      }
    }
  }
  final namesById = <(String, int), List<String>>{};
  for (final MapEntry(key: (name, year), value: id) in movieIds.entries) {
    if (imdbCount[id] == 1) namesById.putIfAbsent((id, year), () => []).add(name);
  }
  final byImdb = <(String, int), BtTitle>{};
  final index = <int, Map<String, List<BtTitle>>>{};
  final urls = <String, BtTitle>{};
  for (final listings in groups.values) {
    final first = listings.first;
    final title = listings.where((row) => row.title != row.originalTitle).firstOrNull?.title ?? first.title;
    final ids = listings.map((row) => row.imdb).where(_imdb.hasMatch).toSet();
    final unique = ids.length == 1 && imdbCount[ids.single] == 1;
    final tag = unique ? tags[ids.single] : null;
    final matched = matches[listings];
    final film = matched != null && cardCount[matched.identity] == 1 ? matched : null;
    final names = {
      for (final row in listings) ...[nameKey(row.title), nameKey(row.originalTitle)],
    }..remove('');
    final entry = BtTitle(
      title: title,
      normalizedNames: names,
      directoryNames: unique ? namesById[(ids.single, first.year)] ?? const [] : const [],
      originalTitle: first.originalTitle,
      year: first.year,
      listings: listings,
      region: film != null && film.region.isNotEmpty ? film.region : tag?.$1 ?? '',
      genres: film != null && film.genres.isNotEmpty ? film.genres : tag?.$2 ?? const [],
      poster: film?.poster ?? '',
      backdrop: film?.backdrop ?? '',
    );
    if (unique) byImdb[(ids.single, first.year)] = entry;
    final year = index.putIfAbsent(entry.year, () => {});
    for (final alias in names) {
      year.putIfAbsent(alias, () => []).add(entry);
    }
    for (final listing in listings) {
      urls[listing.url] = entry;
    }
    final rank =
        (entry.upgradeFrom > 0 ? 8 : 0) +
        (entry.year >= 2021 ? 4 : 0) +
        (listings.any((row) => row.provider != 'YTS' && row.durationSeconds == 0) ? 2 : 0) +
        (entry.includes(2160) ? 1 : 0);
    ranked[rank].add(entry);
  }
  final measurements = rows(
    'bt-verified',
    16777216,
  ).whereType<JsonMap>().map(BtMeasurement.fromJson).toList();
  final sorted = List<BtTitle>.unmodifiable(ranked.reversed.expand((bucket) => bucket));
  return (
    titles: sorted,
    series: series,
    measurements: List.unmodifiable(measurements),
    index: index,
    movieIds: movieIds,
    byImdb: byImdb,
    urls: urls,
    postings: TitlePostings(sorted, (title) => title.searchKey),
  );
}

String? _manifestAddress(String magnet) {
  final parsed = _Magnet.parse(magnet);
  final hash = parsed?.v1;
  if (hash == null || hash.length != 40 || magnet != 'magnet:?xt=urn:btih:$hash') return null;
  return '$_manifestBase$hash';
}

final _magnetLink = RegExp(
  r'''<a\b[^>]{0,500}?\shref\s*=\s*(["'])(magnet:\?[^"']{1,16384})\1''',
  caseSensitive: false,
  dotAll: true,
);
final _magnetCount = RegExp(r'''href\s*=\s*["']magnet:\?''', caseSensitive: false);
final _encodedGrade = RegExp(r'(?<!\d)(2160p|1440p|1080p|720p)\b', caseSensitive: false);
final _sizePattern = RegExp(
  r'(\d+(?:[.,]\d+)?\s*(?:GB|MB|TB|ГБ))(?![\p{L}])',
  caseSensitive: false,
  unicode: true,
);

String _capture(String text, String pattern) =>
    RegExp(pattern, caseSensitive: false, dotAll: true).firstMatch(text)?[1] ?? '';

String? _uniqueMagnet(String html) {
  if (_magnetCount.allMatches(html).take(2).length != 1) return null;
  return cleanMagnet(decodeHtml(_magnetLink.firstMatch(html)?[2] ?? ''), webSeed: true);
}

String _grade(String value) =>
    _encodedGrade.firstMatch(value)?[1]?.toLowerCase() ??
    (RegExp(r'(?<!\d)(?:3840\s*[x×]\s*\d{4}|4K\b)', caseSensitive: false).hasMatch(value)
        ? '2160p'
        : RegExp(r'(?<!\d)2560\s*[x×]\s*1440', caseSensitive: false).hasMatch(value)
        ? '1440p'
        : '');

List<BtOption> parseYts(Uint8List bytes, {String imdb = '', int year = 0, int seconds = 0}) {
  final root = jsonDecode(utf8.decode(bytes));
  if (root is! JsonMap) throw const FormatException('YTS 目录格式错误。');
  final data = root['data'];
  final movies = data is JsonMap ? data['movies'] : null;
  if (movies is! List) return [];
  final options = <BtOption>[];
  final seen = <String>{};
  for (final movie in movies.whereType<JsonMap>()) {
    final english = jsonText(movie['title_english']);
    final title = english.isNotEmpty ? english : jsonText(movie['title']);
    final published = int.tryParse('${movie['year']}');
    final minutes = int.tryParse('${movie['runtime']}');
    final torrents = movie['torrents'];
    if (title.isEmpty ||
        imdb.isNotEmpty && movie['imdb_code'] != imdb ||
        published == null ||
        year != 0 && published != year ||
        torrents is! List ||
        minutes == null && (seconds > 0 || imdb.isEmpty) ||
        minutes != null && (minutes < 60 || minutes > 600) ||
        seconds > 0 && (minutes! * 60 - seconds).abs() > math.max(180, seconds ~/ 20))
      continue;
    for (final row in torrents.whereType<JsonMap>()) {
      final quality = jsonText(row['quality']);
      final hash = _btih.firstMatch('urn:btih:${jsonText(row['hash'])}')?[1]?.toUpperCase();
      if (btTier(quality) == 0 || hash == null || !seen.add(_v1Hex(hash))) continue;
      final magnet = 'magnet:?xt=urn:btih:$hash';
      final titleLine = [
        '${trimLength(title, 110)} ($published)',
        jsonText(row['type']),
        jsonText(row['video_codec']),
        if (row['bit_depth'] != null && '${row['bit_depth']}'.isNotEmpty) '${row['bit_depth']} bit',
      ].where((value) => value.isNotEmpty).join('  ·  ');
      final address = _manifestAddress(magnet);
      options.add(
        BtOption(
          name: trimLength(titleLine, 215),
          provider: 'YTS',
          quality: quality,
          magnet: magnet,
          seeds: int.tryParse('${row['seeds']}'),
          size: trimLength(jsonText(row['size']), 28),
          hasManifest: address != null && address.toLowerCase() == jsonText(row['url']).toLowerCase(),
        ),
      );
    }
  }
  options.sort((a, b) => a.tier != b.tier ? b.tier - a.tier : (b.seeds ?? 0) - (a.seeds ?? 0));
  return options.take(60).toList();
}

List<BtOption> parseNnm(String html, String title, int year, {String topic = '', String quality = ''}) {
  final key = displayKey(title);
  if (key.isEmpty) return [];
  final options = <BtOption>[];
  final blocks = html.split(
    RegExp(r'''<td\b[^>]{0,512}\bclass=["']pcatHead["'][^>]*>''', caseSensitive: false),
  );
  for (final body in blocks.skip(1)) {
    final header = _capture(body, r'<h2\b[^>]*>(.*?)</h2>');
    final id = _capture(header, r'''href=["'](?:/forum/)?viewtopic\.php\?t=(\d{1,10})["']''');
    if (id.isEmpty ||
        topic.isNotEmpty && topic != id ||
        topic.isEmpty && !body.toLowerCase().contains('hd, uhd и 3d кино'))
      continue;
    final name = plainText(header, limit: 400);
    final grade = _grade(name);
    if (!displayKey(name).contains(key) ||
        year != 0 && !name.contains('($year)') ||
        grade.isEmpty ||
        quality.isNotEmpty && grade != quality ||
        name.toLowerCase().contains('upscale'))
      continue;
    final magnet = _uniqueMagnet(body);
    if (magnet == null) continue;
    final seeds = int.tryParse(
      plainText(_capture(body, r'''class=["']seed\s+[^"']+["'][^>]*>(.*?)</span>''')),
    );
    options.add(
      BtOption(
        name: trimLength(name, 215),
        provider: 'NNM-Club',
        quality: grade,
        magnet: magnet,
        seeds: seeds,
        size: _sizePattern.firstMatch(plainText(body, limit: 14000))?[1],
      ),
    );
  }
  return _uniqueOptions(options);
}

List<BtOption> parseRutor(String html, String title, int year) {
  final key = displayKey(title);
  if (key.isEmpty) return [];
  final options = <BtOption>[];
  final rows = RegExp(
    r'''<tr\s+class=["'](?:tum|gai)["'][^>]*>(.*?)</tr>''',
    caseSensitive: false,
    dotAll: true,
  ).allMatches(html);
  for (final row in rows) {
    final body = row[1]!;
    final name = plainText(
      _capture(body, r'''href=["']/torrent/[0-9]+/[^"']*["'][^>]*>(.*?)</a>'''),
      limit: 400,
    );
    if (name.isEmpty || !displayKey(name).contains(key) || year != 0 && !name.contains('($year)')) continue;
    final grade = _grade(name);
    final magnet = _uniqueMagnet(body);
    if (grade.isEmpty || magnet == null) continue;
    final seeds = int.tryParse(plainText(_capture(body, r'''<span\s+class=["']green["']>(.*?)</span>''')));
    options.add(
      BtOption(
        name: trimLength(name, 215),
        provider: 'Rutor',
        quality: grade,
        magnet: magnet,
        seeds: seeds,
        size: _sizePattern.firstMatch(plainText(body, limit: 14000))?[1],
      ),
    );
  }
  return _uniqueOptions(options);
}

List<BtOption> _uniqueOptions(List<BtOption> options) {
  final seen = <String>{};
  options.sort((a, b) => (b.seeds ?? 0) - (a.seeds ?? 0));
  return options.where((option) => seen.add(option.fingerprint!)).take(20).toList();
}

String _decode1251(Uint8List bytes) {
  const extended = 'ЂЃ‚ѓ„…†‡€‰Љ‹ЊЌЋЏђ‘’“”•–—�™љ›њќћџ ЎўЈ¤Ґ¦§Ё©Є«¬­®Ї°±Ііґµ¶·ё№є»јЅѕї';
  return String.fromCharCodes(
    bytes.map(
      (b) => b < 128
          ? b
          : b >= 192
          ? b - 192 + 1040
          : extended.codeUnitAt(b - 128),
    ),
  );
}
