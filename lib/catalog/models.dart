import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

part 'search.dart';
part 'search_folding.dart';

final _nonAlphanumeric = RegExp(r'[^\p{L}\p{N}]+', unicode: true);
final _fullWidth = RegExp(r'[\uff01-\uff5e]');
final _controls = RegExp(r'[\x00-\x1f\x7f-\x9f]');
final _edgeQuotes = RegExp(r'^["“”]+|["“”]+$');
final _yearAtEnd = RegExp(r'^(.*?)[\s(（\[【]+([0-9]{4})[\s)）\]】年]*$');

String displayKey(String value) {
  final folded = value.replaceAllMapped(
    _fullWidth,
    (match) => String.fromCharCode(match[0]!.codeUnitAt(0) - 0xfee0),
  );
  return folded.toLowerCase().replaceAll(_nonAlphanumeric, '');
}

String stableId(String value) => sha256.convert(utf8.encode(value)).toString().substring(0, 24).toUpperCase();

({String title, int year}) splitTitle(String input) {
  final value = input.trim();
  final match = _yearAtEnd.firstMatch(value);
  if (match != null) {
    final title = match[1]!.trim();
    final year = int.parse(match[2]!);
    if (title.isNotEmpty && year >= 1880 && year <= DateTime.now().toUtc().year + 1) {
      return (title: title, year: year);
    }
  }
  return (title: value, year: 0);
}

bool isSearchTerm(String input) {
  final value = input.trim();
  final address = value.replaceAll(_edgeQuotes, '');
  final lower = address.toLowerCase();
  return value.isNotEmpty &&
      value.length <= 120 &&
      !_controls.hasMatch(value) &&
      !p.windows.isAbsolute(address) &&
      !address.contains('\\') &&
      !address.contains('://') &&
      !const ['/', './', '../', '~/', 'www.', 'magnet:', 'file:', 'http:', 'https:'].any(lower.startsWith) &&
      !(lower.contains('?') && lower.contains('=')) &&
      displayKey(value).isNotEmpty;
}

Uri? webUri(String value) {
  if (value.isEmpty || value.length > 8192 || value.contains('\\') || _controls.hasMatch(value)) return null;
  final uri = Uri.tryParse(value);
  if (uri == null ||
      (uri.scheme != 'http' && uri.scheme != 'https') ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty)
    return null;
  return uri;
}

bool isLocalPath(String value) => p.windows.isAbsolute(value) || p.posix.isAbsolute(value);

int videoTier(int width, int height) {
  if (width >= 7680 || height >= 4320) return 4320;
  if (width >= 3840 || height >= 2160) return 2160;
  if (height >= 1440) return 1440;
  if (width >= 1920 || height >= 1072) return 1080;
  if (width >= 1280 || height >= 720) return 720;
  return height > 0
      ? height
      : width > 0
      ? 480
      : 0;
}

String qualityName(int tier) => switch (tier) {
  4320 => '8K',
  2160 => '4K',
  1440 => '2K',
  > 0 => '${tier}p',
  _ => '',
};

String jsonText(Object? value) => value is String ? value : '';
int jsonInt(Object? value) => value is num ? value.toInt() : 0;
List<String> jsonStrings(Object? value) => value is List ? value.whereType<String>().toList() : const [];
List<int> jsonInts(Object? value) => value is List ? value.whereType<int>().toList() : const [];

typedef JsonMap = Map<String, Object?>;

/// Ordered postings for in-title searches; callers still confirm the full key.
final class TitlePostings<T> {
  TitlePostings(this.entries, String Function(T) keys) {
    final postings = <int, List<int>>{};
    for (var i = 0; i < entries.length; i++) {
      final text = keys(entries[i]);
      for (var j = 1; j < text.length; j++) {
        final before = text.codeUnitAt(j - 1), after = text.codeUnitAt(j);
        if (before == 124 || after == 124) continue;
        final pair = before << 16 | after;
        final positions = postings.putIfAbsent(pair, () => []);
        if (positions.isEmpty || positions.last != i) positions.add(i);
      }
    }
    _postings = postings.map((pair, values) => MapEntry(pair, Uint32List.fromList(values)));
  }

  final List<T> entries;
  late final Map<int, Uint32List> _postings;

  Uint32List? _rarest(String key) {
    Uint32List? smallest;
    for (var i = 1; i < key.length; i++) {
      final rows = _postings[key.codeUnitAt(i - 1) << 16 | key.codeUnitAt(i)];
      if (rows == null) return null;
      if (smallest == null || rows.length < smallest.length) smallest = rows;
    }
    return smallest;
  }

  Iterable<T> candidates(TitleQuery query) {
    if (query.key.length < 2) return entries;
    final anchors = query.anchors;
    if (anchors.length == 1) {
      return _rarest(anchors.first)?.map((i) => entries[i]) ?? const [];
    }
    final positions = {for (final anchor in anchors) ...?_rarest(anchor)};
    return (positions.toList()..sort()).map((i) => entries[i]);
  }
}

final class Caption {
  const Caption({this.label = '', this.url = '', this.language = ''});

  final String label;
  final String url;
  final String language;

  factory Caption.fromJson(JsonMap json) => Caption(
    label: jsonText(json['label']),
    url: jsonText(json['url']),
    language: jsonText(json['language']),
  );

  JsonMap toJson() => {'label': label, 'url': url, 'language': language};

  Caption copyWith({String? label, String? url, String? language}) =>
      Caption(label: label ?? this.label, url: url ?? this.url, language: language ?? this.language);
}

final class MovieSource {
  MovieSource({
    this.label = '',
    this.url = '',
    this.width = 0,
    this.height = 0,
    this.codec = '',
    this.audioCodec = '',
    this.bytes = 0,
    this.durationSeconds = 0,
    this.measured = false,
    this.provider = '',
    this.targetHeight = 0,
    int? tier,
    bool? hls,
    this.verified = false,
    this.hdr = '',
    this.bitDepth = 0,
    this.fps = 0,
    this.startupMs = 0,
    this.discontinuities = 0,
    this.openingKbps = 0,
    this.masterRevision = '',
    List<int> measuredTiers = const [],
    List<int> availableTiers = const [],
  }) : tier = tier ?? videoTier(width, height),
       hls = hls ?? (webUri(url)?.path.toLowerCase().endsWith('.m3u8') ?? false),
       measuredTiers = List.unmodifiable(measuredTiers),
       availableTiers = List.unmodifiable(availableTiers);

  final String label, url, codec, audioCodec, provider, hdr, masterRevision;
  final int width, height, bytes, durationSeconds, targetHeight, tier, bitDepth;
  final int startupMs, discontinuities, openingKbps;
  final double fps;
  final bool measured, hls, verified;
  final List<int> measuredTiers, availableTiers;

  bool get local => isLocalPath(url);
  bool get knownSize => width > 0 && height > 0 && (measured || local);
  bool get frequentResets =>
      discontinuities >= 20 && durationSeconds > 0 && discontinuities * 60 >= durationSeconds;
  double get megabits => durationSeconds > 0 && bytes > 0 ? bytes / 125000 / durationSeconds : 0;
  String get quality => knownSize ? qualityName(tier) : '';

  factory MovieSource.fromJson(JsonMap json) => MovieSource(
    label: jsonText(json['label']),
    url: jsonText(json['url']),
    width: jsonInt(json['width']),
    height: jsonInt(json['height']),
    codec: jsonText(json['codec']),
    audioCodec: jsonText(json['audioCodec']),
    bytes: jsonInt(json['bytes']),
    durationSeconds: jsonInt(json['durationSeconds']),
    measured: json['measured'] == true,
    provider: jsonText(json['provider']),
    targetHeight: jsonInt(json['targetHeight']),
    tier: json['tier'] as int?,
    hls: json['hls'] as bool?,
    verified: json['verified'] == true,
    hdr: jsonText(json['hdr']),
    bitDepth: jsonInt(json['bitDepth']),
    fps: (json['fps'] as num?)?.toDouble() ?? 0,
    startupMs: jsonInt(json['startupMs']),
    discontinuities: jsonInt(json['discontinuities']),
    openingKbps: jsonInt(json['openingKbps']),
    masterRevision: jsonText(json['masterRevision']),
    measuredTiers: jsonInts(json['measuredTiers']),
    availableTiers: jsonInts(json['availableTiers']),
  );

  JsonMap toJson() => {
    'label': label,
    'url': url,
    'width': width,
    'height': height,
    'codec': codec,
    'audioCodec': audioCodec,
    'bytes': bytes,
    'durationSeconds': durationSeconds,
    'measured': measured,
    'provider': provider,
    'targetHeight': targetHeight,
    'tier': tier,
    'hls': hls,
    'verified': verified,
    'hdr': hdr,
    'bitDepth': bitDepth,
    'fps': fps,
    'startupMs': startupMs,
    'discontinuities': discontinuities,
    'openingKbps': openingKbps,
    'masterRevision': masterRevision,
    'measuredTiers': measuredTiers,
    'availableTiers': availableTiers,
  };

  MovieSource copyWith({
    String? label,
    String? url,
    int? width,
    int? height,
    String? codec,
    String? audioCodec,
    int? bytes,
    int? durationSeconds,
    bool? measured,
    String? provider,
    int? targetHeight,
    int? tier,
    bool? hls,
    bool? verified,
    String? hdr,
    int? bitDepth,
    double? fps,
    int? startupMs,
    int? discontinuities,
    int? openingKbps,
    String? masterRevision,
    List<int>? measuredTiers,
    List<int>? availableTiers,
  }) => MovieSource(
    label: label ?? this.label,
    url: url ?? this.url,
    width: width ?? this.width,
    height: height ?? this.height,
    codec: codec ?? this.codec,
    audioCodec: audioCodec ?? this.audioCodec,
    bytes: bytes ?? this.bytes,
    durationSeconds: durationSeconds ?? this.durationSeconds,
    measured: measured ?? this.measured,
    provider: provider ?? this.provider,
    targetHeight: targetHeight ?? this.targetHeight,
    tier: tier ?? (width == null && height == null ? this.tier : null),
    hls: hls ?? (url == null ? this.hls : null),
    verified: verified ?? this.verified,
    hdr: hdr ?? this.hdr,
    bitDepth: bitDepth ?? this.bitDepth,
    fps: fps ?? this.fps,
    startupMs: startupMs ?? this.startupMs,
    discontinuities: discontinuities ?? this.discontinuities,
    openingKbps: openingKbps ?? this.openingKbps,
    masterRevision: masterRevision ?? this.masterRevision,
    measuredTiers: measuredTiers ?? this.measuredTiers,
    availableTiers: availableTiers ?? this.availableTiers,
  );
}

abstract interface class CatalogItem {
  String get title;
  String get imdb;
  List<String> get genres;
  String get region;
  int get year;
  int get durationSeconds;
}

final _validDouban = RegExp(r'^[1-9]\d{4,9}$');
final _validImdb = RegExp(r'^tt[0-9]{7,10}$');

String doubanIdentifier(String value) => _validDouban.hasMatch(value) ? value : '';
String imdbIdentifier(String value) => _validImdb.hasMatch(value) ? value : '';

double? readDoubanScore(String id, Object? value) {
  if (doubanIdentifier(id).isEmpty) return null;
  final score = value is num ? value.toDouble() : double.tryParse(jsonText(value));
  return score != null && score >= 2 && score <= 10 ? score : null;
}

final class Film implements CatalogItem {
  Film({
    this.id = '',
    this.title = '',
    this.originalTitle = '',
    this.year = 0,
    this.region = '',
    List<String> genres = const [],
    this.director = '',
    this.description = '',
    this.durationSeconds = 0,
    this.poster = '',
    this.backdrop = '',
    this.website = '',
    this.credit = '',
    this.language = '',
    String? identity,
    this.linkedIdentities = const {},
    List<MovieSource> sources = const [],
    List<Caption> subtitles = const [],
    this.imdb = '',
    this.doubanId = '',
    this.doubanScore,
    this.indexed = false,
    this.personal = false,
    this.origin = '',
  }) : genres = List.unmodifiable(genres),
       sources = List.unmodifiable(sources),
       subtitles = List.unmodifiable(subtitles),
       identity = identity == null || identity.isEmpty
           ? (year >= 1880 &&
                     year <= 2200 &&
                     !personal &&
                     !id.startsWith('series:') &&
                     !id.startsWith('episode:')
                 ? '${displayKey(title)}:$year'
                 : id)
           : identity;

  final String id,
      title,
      originalTitle,
      region,
      director,
      description,
      poster,
      backdrop,
      website,
      credit,
      language,
      identity,
      imdb,
      doubanId,
      origin;
  final double? doubanScore;
  final int year, durationSeconds;
  final List<String> genres;
  final List<MovieSource> sources;
  final List<Caption> subtitles;
  final bool indexed, personal;
  // Display-only links on a combined card. Never write them to a profile.
  final Set<String> linkedIdentities;

  bool get isSeries => id.startsWith('series:');
  bool get isEpisode => id.startsWith('episode:');
  // Both online and BT episode IDs append the label hash to the same show key.
  String? get parentSeriesId {
    if (!isEpisode) return null;
    final separator = id.lastIndexOf('.');
    if (separator <= 'episode:'.length || separator == id.length - 1) return null;
    return 'series:${id.substring('episode:'.length, separator)}';
  }

  bool get browseable => personal || isEpisode || durationSeconds <= 0 || durationSeconds >= 900;
  bool get hasAudio => sources.any((s) => s.audioCodec.isNotEmpty);

  late final String titleKey = displayKey(title);
  late final String originalKey = displayKey(originalTitle);
  late final String searchNames = searchTitleKeys([title, originalTitle]);
  late final String searchKey =
      '$searchNames|${foldSearchKey(titleKey)}$year|'
      '${foldSearchKey(displayKey([title, originalTitle, director, '$year', ...genres].join(' ')))}';

  factory Film.fromJson(JsonMap json) => Film(
    id: jsonText(json['id']),
    title: jsonText(json['title']),
    originalTitle: jsonText(json['originalTitle']),
    year: jsonInt(json['year']),
    region: jsonText(json['region']),
    genres: jsonStrings(json['genres']),
    director: jsonText(json['director']),
    description: jsonText(json['description']),
    durationSeconds: jsonInt(json['durationSeconds']),
    poster: jsonText(json['poster']),
    backdrop: jsonText(json['backdrop']),
    website: jsonText(json['website']),
    credit: jsonText(json['credit']),
    language: jsonText(json['language']),
    identity: jsonText(json['identity']),
    sources: (json['sources'] as List? ?? const []).whereType<JsonMap>().map(MovieSource.fromJson).toList(),
    subtitles: (json['subtitles'] as List? ?? const []).whereType<JsonMap>().map(Caption.fromJson).toList(),
    imdb: jsonText(json['imdb']),
    indexed: json['indexed'] == true,
    personal: json['personal'] == true || json['origin'] == 3 || json['origin'] == 'Personal',
    origin: switch (json['origin']) {
      0 => 'Studio',
      1 => 'Classics',
      2 => 'Community',
      3 => 'Personal',
      String origin => origin,
      _ => '',
    },
  );

  JsonMap toJson() => {
    'id': id,
    'title': title,
    'originalTitle': originalTitle,
    'year': year,
    'region': region,
    'genres': genres,
    'director': director,
    'description': description,
    'durationSeconds': durationSeconds,
    'poster': poster,
    'backdrop': backdrop,
    'website': website,
    'credit': credit,
    'language': language,
    'identity': identity,
    'sources': sources.map((value) => value.toJson()).toList(),
    'subtitles': subtitles.map((value) => value.toJson()).toList(),
    'imdb': imdb,
    'indexed': indexed,
    'personal': personal,
    'origin': origin,
  };

  Film copyWith({
    String? id,
    String? title,
    String? originalTitle,
    int? year,
    String? region,
    List<String>? genres,
    String? director,
    String? description,
    int? durationSeconds,
    String? poster,
    String? backdrop,
    String? website,
    String? credit,
    String? language,
    String? identity,
    Set<String>? linkedIdentities,
    List<MovieSource>? sources,
    List<Caption>? subtitles,
    String? imdb,
    String? doubanId,
    double? doubanScore,
    bool? indexed,
    bool? personal,
    String? origin,
  }) => Film(
    id: id ?? this.id,
    title: title ?? this.title,
    originalTitle: originalTitle ?? this.originalTitle,
    year: year ?? this.year,
    region: region ?? this.region,
    genres: genres ?? this.genres,
    director: director ?? this.director,
    description: description ?? this.description,
    durationSeconds: durationSeconds ?? this.durationSeconds,
    poster: poster ?? this.poster,
    backdrop: backdrop ?? this.backdrop,
    website: website ?? this.website,
    credit: credit ?? this.credit,
    language: language ?? this.language,
    identity:
        identity ?? (id == null && title == null && year == null && personal == null ? this.identity : null),
    linkedIdentities: linkedIdentities ?? this.linkedIdentities,
    sources: sources ?? this.sources,
    subtitles: subtitles ?? this.subtitles,
    imdb: imdb ?? this.imdb,
    doubanId: doubanId ?? this.doubanId,
    doubanScore: doubanId == null ? doubanScore ?? this.doubanScore : doubanScore,
    indexed: indexed ?? this.indexed,
    personal: personal ?? this.personal,
    origin: origin ?? this.origin,
  );
}
