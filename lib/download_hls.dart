import 'dart:convert';

import 'catalog/models.dart';

const _invalid = FormatException('HLS 下载清单无效。');
const _encrypted = FormatException('加密的 HLS 线路不能下载。');
const _fragmented = FormatException('分片不连续或有字节范围，请换一条线路下载。');
const _unavailable = FormatException('这条 HLS 线路没有可下载的对应画质。');

final _resourceName = RegExp(r'^[0-9]+(?:\.[a-z0-9]{1,8})?$');
final _attribute = RegExp(r'([A-Z0-9-]+)=("[^"]*"|[^,"=\s]+)(?=,|$)');
final _resolution = RegExp(r'^([0-9]{1,5})x([0-9]{1,5})$');

typedef HlsDownloadVariant = ({int width, int height, int bandwidth});

/// Plan a single local media file from a validated Rust relay session.
Future<({String extension, List<Uri> parts})> planHlsDownload(
  Uri root,
  MovieSource source,
  Future<String> Function(Uri) readPlaylist, {
  Future<int> Function(List<HlsDownloadVariant>)? chooseVariant,
}) async {
  final directory = root.path.substring(0, root.path.lastIndexOf('/') + 1);
  final absolute = '${root.origin}$directory';
  Uri resource(String value) {
    // The desktop relay emits relative filenames; the mobile relay emits
    // absolute URLs. Check the raw reference before URI normalization.
    final name = value.startsWith(absolute) ? value.substring(absolute.length) : value;
    if (!_resourceName.hasMatch(name)) throw _invalid;
    return root.replace(path: '$directory$name');
  }

  var lines = _playlistLines(await readPlaylist(root));
  if (lines.any((line) => line.startsWith('#EXT-X-STREAM-INF:'))) {
    final playlist = await _variant(lines, source, resource, chooseVariant);
    lines = _playlistLines(await readPlaylist(playlist));
  }
  return _mediaPlan(lines, resource);
}

List<String> _playlistLines(String body) {
  final text = body.startsWith('\ufeff') ? body.substring(1) : body;
  final lines = const LineSplitter().convert(text);
  if (lines.isEmpty || lines.first != '#EXTM3U') throw _invalid;
  return [
    for (final line in lines.skip(1).map((line) => line.trim()))
      if (line.isNotEmpty && (!line.startsWith('#') || line.startsWith('#EXT'))) line,
  ];
}

Map<String, String> _attributes(String text) {
  final values = <String, String>{};
  var offset = 0;
  while (offset < text.length) {
    final match = _attribute.matchAsPrefix(text, offset);
    if (match == null || values.containsKey(match[1])) throw _invalid;
    values[match[1]!] = match[2]!;
    if (match.end == text.length) return values;
    offset = match.end + 1;
  }
  throw _invalid;
}

Uri _attributeUri(Map<String, String> fields, Uri Function(String) resource) {
  final value = fields['URI'];
  if (value == null || value.length < 3 || !value.startsWith('"') || !value.endsWith('"')) {
    throw _invalid;
  }
  return resource(value.substring(1, value.length - 1));
}

typedef _Variant = ({Uri playlist, int bandwidth, int width, int height, String? audio, String? video});

Future<Uri> _variant(
  List<String> lines,
  MovieSource source,
  Uri Function(String) resource,
  Future<int> Function(List<HlsDownloadVariant>)? chooseVariant,
) async {
  final external = <(String type, String group), bool>{};
  final variants = <_Variant>[];
  for (var index = 0; index < lines.length; index++) {
    final line = lines[index];
    final colon = line.indexOf(':');
    final tag = colon < 0 ? line : line.substring(0, colon);
    final value = colon < 0 ? '' : line.substring(colon + 1);
    switch (tag) {
      case '#EXT-X-STREAM-INF':
        final fields = _attributes(value);
        final bandwidth = int.tryParse(fields['BANDWIDTH'] ?? '');
        if (bandwidth == null || bandwidth <= 0 || index + 1 == lines.length) throw _invalid;
        final playlist = resource(lines[++index]);
        if (!playlist.path.endsWith('.m3u8')) throw _invalid;
        final dimensions = _resolution.firstMatch(fields['RESOLUTION'] ?? '');
        variants.add((
          playlist: playlist,
          bandwidth: bandwidth,
          width: dimensions == null ? 0 : int.parse(dimensions[1]!),
          height: dimensions == null ? 0 : int.parse(dimensions[2]!),
          audio: fields['AUDIO'],
          video: fields['VIDEO'],
        ));
      case '#EXT-X-MEDIA':
        final fields = _attributes(value);
        if (fields.containsKey('URI')) _attributeUri(fields, resource);
        final type = fields['TYPE'];
        if (type == 'AUDIO' || type == 'VIDEO') {
          final group = fields['GROUP-ID'];
          if (group == null) throw _invalid;
          final key = (type!, group);
          external[key] = fields.containsKey('URI') || external[key] == true;
        }
      case '#EXT-X-I-FRAME-STREAM-INF':
        _attributeUri(_attributes(value), resource);
      case '#EXT-X-SESSION-KEY':
        throw _encrypted;
      case '#EXT-X-VERSION':
      case '#EXT-X-START':
      case '#EXT-X-INDEPENDENT-SEGMENTS':
        break;
      default:
        throw _invalid;
    }
  }

  final candidates = chooseVariant != null
      ? variants
      : variants.where((variant) {
          if (source.knownSize) return variant.width == source.width && variant.height == source.height;
          return source.targetHeight == 0 || source.targetHeight == videoTier(variant.width, variant.height);
        }).toList();
  if (candidates.isEmpty) throw _unavailable;
  // A referenced group is safe only when its tracks are in-band.
  candidates.removeWhere(
    (variant) =>
        variant.audio != null && external[('AUDIO', variant.audio!)] != false ||
        variant.video != null && external[('VIDEO', variant.video!)] != false,
  );
  if (candidates.isEmpty) throw const FormatException('这条 HLS 线路的音视频分开，不能直接保存。');
  candidates.sort((a, b) {
    final size = (b.width * b.height).compareTo(a.width * a.height);
    return size == 0 ? b.bandwidth.compareTo(a.bandwidth) : size;
  });
  if (chooseVariant == null) return candidates.first.playlist;
  final selected = await chooseVariant([
    for (final variant in candidates)
      (width: variant.width, height: variant.height, bandwidth: variant.bandwidth),
  ]);
  return candidates[selected].playlist;
}

({String extension, List<Uri> parts}) _mediaPlan(List<String> lines, Uri Function(String) resource) {
  final segments = <Uri>[];
  Uri? init;
  var pending = false, ended = false;
  for (final line in lines) {
    if (ended) throw _invalid;
    if (!line.startsWith('#')) {
      if (!pending) throw _invalid;
      final segment = resource(line);
      if (segment == init || segment.path.endsWith('.m3u8') || segment.path.endsWith('.key')) throw _invalid;
      segments.add(segment);
      pending = false;
      continue;
    }
    final colon = line.indexOf(':');
    final tag = colon < 0 ? line : line.substring(0, colon);
    final value = colon < 0 ? '' : line.substring(colon + 1);
    switch (tag) {
      case '#EXTINF':
        final comma = value.indexOf(',');
        final seconds = comma < 0 ? null : double.tryParse(value.substring(0, comma));
        if (pending || seconds == null || !seconds.isFinite || seconds <= 0) throw _invalid;
        pending = true;
      case '#EXT-X-ENDLIST':
        if (pending || segments.isEmpty) throw _invalid;
        ended = true;
      case '#EXT-X-KEY':
        if (value != 'METHOD=NONE') throw _encrypted;
      case '#EXT-X-MAP':
        final fields = _attributes(value);
        if (fields.containsKey('BYTERANGE')) throw _fragmented;
        final next = _attributeUri(fields, resource);
        if (fields.length != 1 || next.path.endsWith('.m3u8') || next.path.endsWith('.key')) throw _invalid;
        if (init == null ? segments.isNotEmpty : init != next) throw _fragmented;
        init = next;
      case '#EXT-X-DISCONTINUITY':
      case '#EXT-X-BYTERANGE':
      case '#EXT-X-GAP':
        throw _fragmented;
      case '#EXT-X-VERSION':
      case '#EXT-X-TARGETDURATION':
      case '#EXT-X-MEDIA-SEQUENCE':
      case '#EXT-X-DISCONTINUITY-SEQUENCE':
      case '#EXT-X-ALLOW-CACHE':
      case '#EXT-X-PLAYLIST-TYPE':
      case '#EXT-X-PROGRAM-DATE-TIME':
      case '#EXT-X-BITRATE':
      case '#EXT-X-INDEPENDENT-SEGMENTS':
      case '#EXT-X-START':
        break;
      default:
        throw _invalid;
    }
  }
  if (!ended) throw const FormatException('仅支持下载完整的 HLS 点播，不能下载直播。');
  return (extension: init == null ? '.ts' : '.mp4', parts: [if (init != null) init, ...segments]);
}
