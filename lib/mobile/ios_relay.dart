import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import '../catalog/imports.dart' show publicWeb;
import '../catalog/web.dart' show publicAddress;

enum _MediaKind { file, playlist, segment, key }

typedef _Resource = ({Uri target, _MediaKind kind});

/// Exposes one remote playback session without passing upstream addresses to the player.
final class IosMediaRelay {
  IosMediaRelay._(this._server, _Resource root)
    : _base = Uri(
        scheme: 'http',
        host: InternetAddress.loopbackIPv4.address,
        port: _server.port,
        path: '/${_sessionToken()}/',
      ) {
    uri = _base.resolve(_resourceName(root, 0));
    _resources[uri.path] = root;
    _paths[root] = uri;
    _urlChars = root.target.toString().length;
    _client
      ..findProxy = ((_) => 'DIRECT')
      ..connectionFactory = _connect
      ..connectionTimeout = const Duration(seconds: 8)
      ..autoUncompress = false
      ..userAgent = 'Togata/3.0';
    _server.listen(_serve);
  }

  static Future<IosMediaRelay> open(String url, {required bool hls}) async {
    final target = _https(url);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    return IosMediaRelay._(server, (target: target, kind: hls ? _MediaKind.playlist : _MediaKind.file));
  }

  late final Uri uri;
  final Uri _base;
  final HttpServer _server;
  final HttpClient _client = HttpClient();
  final Map<String, _Resource> _resources = {};
  final Map<_Resource, Uri> _paths = {};
  late int _urlChars;
  var _closed = false;
  var _active = 0;

  void close() {
    if (_closed) return;
    _closed = true;
    _client.close(force: true);
    unawaited(_server.close(force: true));
  }

  Future<ConnectionTask<Socket>> _connect(Uri target, String? proxyHost, int? proxyPort) async {
    final literal = InternetAddress.tryParse(target.host);
    final addresses = literal == null
        ? await InternetAddress.lookup(target.host).timeout(const Duration(seconds: 4))
        : [literal];
    if (_closed || addresses.isEmpty || addresses.any((address) => !publicAddress(address))) {
      throw const SocketException('没有可用的公网媒体地址。');
    }

    ConnectionTask<Socket>? tcp;
    Socket? socket;
    var cancelled = false;

    void cancel() {
      cancelled = true;
      tcp?.cancel();
      socket?.destroy();
    }

    Future<Socket> connect() async {
      for (final address in addresses.toSet()) {
        if (cancelled) break;
        final Socket connected;
        try {
          final attempt = await Socket.startConnect(address, target.port);
          tcp = attempt;
          if (cancelled) attempt.cancel();
          connected = await attempt.socket.timeout(
            const Duration(seconds: 2),
            onTimeout: () {
              attempt.cancel();
              throw const SocketException('无法连接公网媒体地址。');
            },
          );
        } on SocketException {
          continue;
        }
        socket = connected;
        if (cancelled) {
          connected.destroy();
          break;
        }
        // Dial the validated IP, then use the original hostname for SNI and certificate validation.
        final secure = await SecureSocket.secure(connected, host: target.host);
        if (!cancelled) return secure;
        secure.destroy();
        break;
      }
      throw const SocketException('无法连接公网媒体地址。');
    }

    final connected = connect();
    // An immediate dial failure can arrive before HttpClient subscribes to the task.
    connected.ignore();
    return ConnectionTask.fromSocket(connected, cancel);
  }

  Future<({Uri target, HttpClientResponse response})> _fetch(Uri target, String method, String? range) async {
    final clock = Stopwatch()..start();
    for (var hop = 0; hop <= 5; hop++) {
      if (_closed) throw const HttpException('媒体中继已关闭。');
      if (clock.elapsed >= _idle) throw TimeoutException('媒体来源未响应。');
      final request = await _client.openUrl(method, target);
      request.followRedirects = false;
      request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
      if (range != null) request.headers.set(HttpHeaders.rangeHeader, range);
      final response = await request.close().timeout(
        _idle - clock.elapsed,
        onTimeout: () {
          request.abort();
          throw TimeoutException('媒体来源未响应。');
        },
      );
      if (!_redirects.contains(response.statusCode)) return (target: target, response: response);
      await response.listen(null).cancel();
      final location = response.headers.value(HttpHeaders.locationHeader);
      if (location == null || hop == 5) break;
      target = _reference(target, location);
    }
    throw const FormatException('不支持该媒体重定向。');
  }

  Future<void> _serve(HttpRequest request) async {
    final response = request.response;
    final resource = _resources[request.uri.path];
    final hosts = request.headers[HttpHeaders.hostHeader];
    if (resource == null || request.uri.hasQuery || hosts?.length != 1 || hosts!.single != _base.authority) {
      return _reject(response, HttpStatus.notFound);
    }
    final head = request.method == 'HEAD';
    if (!head && request.method != 'GET') return _reject(response, HttpStatus.methodNotAllowed);
    final ranges = request.headers[HttpHeaders.rangeHeader];
    final range = ranges?.length == 1 ? _parseRange(ranges!.single) : null;
    if (ranges != null && range == null) return _reject(response, HttpStatus.requestedRangeNotSatisfiable);
    if (_active >= 16) return _reject(response, HttpStatus.serviceUnavailable);

    _active++;
    var streaming = false;
    try {
      final playlist = resource.kind == _MediaKind.playlist;
      final fetched = await _fetch(
        resource.target,
        playlist ? 'GET' : request.method,
        playlist ? null : ranges?.single,
      );
      final upstream = fetched.response;
      final status = upstream.statusCode;
      final encoding = upstream.headers[HttpHeaders.contentEncodingHeader];
      if (encoding != null && (encoding.length != 1 || encoding.single.toLowerCase() != 'identity')) {
        await upstream.listen(null).cancel();
        return await _reject(response, HttpStatus.badGateway);
      }
      if (status != HttpStatus.ok && (playlist || status != HttpStatus.partialContent)) {
        await upstream.listen(null).cancel();
        return await _reject(response, status >= 400 && status <= 599 ? status : HttpStatus.badGateway);
      }
      response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
      if (playlist) {
        final source = await _readBounded(upstream, _playlistLimit);
        final bytes = _rewritePlaylist(source, fetched.target);
        return await _servePlaylist(response, bytes, head, range);
      }

      final contentType = upstream.headers.contentType?.mimeType.toLowerCase();
      final contentRange = upstream.headers[HttpHeaders.contentRangeHeader];
      final safeType =
          contentType == null ||
          contentType.startsWith('video/') ||
          contentType.startsWith('audio/') && !contentType.endsWith('mpegurl') ||
          const {
            'application/octet-stream',
            'application/mp4',
            'binary/octet-stream',
            'text/vtt',
          }.contains(contentType);
      if (!safeType ||
          _playlistExtension.hasMatch(fetched.target.path.toLowerCase()) ||
          status == HttpStatus.partialContent &&
              (range == null || contentRange?.length != 1 || !_contentRange.hasMatch(contentRange!.single))) {
        await upstream.listen(null).cancel();
        return await _reject(response, HttpStatus.badGateway);
      }

      response.statusCode = status;
      if (upstream.contentLength >= 0) response.contentLength = upstream.contentLength;
      if (contentType != null) response.headers.set(HttpHeaders.contentTypeHeader, contentType);
      if (upstream.headers[HttpHeaders.acceptRangesHeader]?.contains('bytes') == true) {
        response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      }
      if (status == HttpStatus.partialContent)
        response.headers.set(HttpHeaders.contentRangeHeader, contentRange!.single);
      if (head) {
        await upstream.listen(null).cancel();
      } else if (resource.kind == _MediaKind.key) {
        final key = await _readBounded(upstream, 16);
        if (key.length != 16) throw const FormatException('HLS 密钥格式无效。');
        response.contentLength = key.length;
        streaming = true;
        response.add(key);
      } else {
        final iterator = StreamIterator(upstream.timeout(_idle));
        try {
          final prefix = <List<int>>[];
          if (status == HttpStatus.ok || contentRange!.single.startsWith('bytes 0-')) {
            final signature = <int>[];
            while (signature.length < 12 && await iterator.moveNext()) {
              final chunk = iterator.current;
              prefix.add(chunk);
              signature.addAll(chunk.take(12 - signature.length));
            }
            final text = utf8.decode(signature, allowMalformed: true).trimLeft().toLowerCase();
            if (_manifestSignature.hasMatch(text)) {
              throw _invalidPlaylist;
            }
          }
          Stream<List<int>> body() async* {
            for (final chunk in prefix) {
              yield chunk;
            }
            while (await iterator.moveNext()) {
              yield iterator.current;
            }
          }

          streaming = true;
          await response.addStream(body());
        } finally {
          await iterator.cancel();
        }
      }
      await response.close();
    } on Exception {
      // Once a body has started, break the connection instead of completing a truncated stream.
      if (streaming || _closed) {
        response.deadline = Duration.zero;
      } else {
        await _reject(response, HttpStatus.badGateway);
      }
    } finally {
      _active--;
    }
  }

  List<int> _rewritePlaylist(Uint8List bytes, Uri target) {
    final source = utf8.decode(bytes);
    final lines = const LineSplitter().convert(source);
    if (lines.isEmpty || lines.first != '#EXTM3U' || lines.length > 20000) throw _invalidPlaylist;
    final output = StringBuffer('#EXTM3U\n');
    final newPaths = <_Resource, Uri>{};
    var urlChars = _urlChars;
    var variant = false;

    String local(String reference, _MediaKind kind) {
      final entry = (target: _reference(target, reference), kind: kind);
      final previous = _paths[entry] ?? newPaths[entry];
      if (previous != null) return previous.toString();
      final index = _paths.length + newPaths.length;
      urlChars += entry.target.toString().length;
      if (index >= 24000 || urlChars > 8 * 1024 * 1024) throw _invalidPlaylist;
      final uri = _base.resolve(_resourceName(entry, index));
      newPaths[entry] = uri;
      return uri.toString();
    }

    for (final raw in lines.skip(1)) {
      final line = raw.trim();
      if (line.isEmpty || line.startsWith('#') && !line.startsWith('#EXT')) continue;
      if (line.length > 8192 || _controls.hasMatch(line) || line.contains(r'{$')) throw _invalidPlaylist;
      if (!line.startsWith('#')) {
        output.writeln(local(line, variant ? _MediaKind.playlist : _MediaKind.segment));
        variant = false;
        continue;
      }
      if (variant) throw _invalidPlaylist;
      final colon = line.indexOf(':');
      final tag = colon < 0 ? line : line.substring(0, colon);
      final value = colon < 0 ? '' : line.substring(colon + 1);
      if (_flags.contains(tag) && colon < 0 || _scalarTags.contains(tag) && _scalar.hasMatch(value)) {
        output.writeln(line);
      } else if (tag == '#EXTINF' && _duration.hasMatch(value)) {
        output.writeln('#EXTINF:${value.substring(0, value.indexOf(','))},');
      } else if (_attributeTags[tag] case final allowed?) {
        final attrs = <String, String>{};
        for (var offset = 0; offset < value.length;) {
          final match = _attribute.matchAsPrefix(value, offset);
          if (match == null || !allowed.contains(match[1]) || attrs.containsKey(match[1])) throw _invalidPlaylist;
          final name = match[1]!;
          final attr = match[2]!;
          if (name != 'URI' && (attr.contains('://') || attr.startsWith('"//'))) throw _invalidPlaylist;
          attrs[name] = attr;
          offset = match.end;
        }
        if (attrs.isEmpty || value.endsWith(',')) throw _invalidPlaylist;

        final reference = attrs['URI'];
        final key = tag == '#EXT-X-KEY' || tag == '#EXT-X-SESSION-KEY';
        if (key) {
          if (attrs['METHOD'] == 'NONE' && tag == '#EXT-X-KEY' && attrs.length == 1) {
            output.writeln('#EXT-X-KEY:METHOD=NONE');
            continue;
          }
          if (attrs['METHOD'] != 'AES-128' || attrs.containsKey('KEYFORMAT') && attrs['KEYFORMAT'] != '"identity"') {
            throw _invalidPlaylist;
          }
        }
        if (reference == null) {
          if (key || tag == '#EXT-X-MAP' || tag == '#EXT-X-I-FRAME-STREAM-INF') throw _invalidPlaylist;
        } else {
          if (!reference.startsWith('"') || !reference.endsWith('"')) throw _invalidPlaylist;
          final kind = key
              ? _MediaKind.key
              : tag == '#EXT-X-MAP'
              ? _MediaKind.segment
              : _MediaKind.playlist;
          attrs['URI'] = '"${local(reference.substring(1, reference.length - 1), kind)}"';
        }
        variant = tag == '#EXT-X-STREAM-INF';
        output.writeln('$tag:${attrs.entries.map((item) => '${item.key}=${item.value}').join(',')}');
      } else {
        throw _invalidPlaylist;
      }
    }
    final rewritten = utf8.encode(output.toString());
    if (variant || rewritten.length > _playlistLimit) throw _invalidPlaylist;
    _paths.addAll(newPaths);
    _urlChars = urlChars;
    for (final entry in newPaths.entries) {
      _resources[entry.value.path] = entry.key;
    }
    return rewritten;
  }
}

const _idle = Duration(seconds: 25);
const _playlistLimit = 2 * 1024 * 1024;
const _redirects = {301, 302, 303, 307, 308};
const _invalidPlaylist = FormatException('不支持或无效的 HLS 播放清单。');
final _controls = RegExp(r'[\x00-\x1f\x7f-\x9f]');
final _badReference = RegExp(r'[\\\x00-\x20\x7f-\x9f]');
final _range = RegExp(r'^bytes=(\d*)-(\d*)$');
final _contentRange = RegExp(r'^bytes \d+-\d+/(?:\d+|\*)$');
final _playlistExtension = RegExp(r'\.(?:m3u8?|mpd|pls|asx|xspf|smil)$');
final _manifestSignature = RegExp(
  r'^(?:#extm3u|<\?xml|<(?:mpd|asx|playlist|smil|html)\b|<!doctype|\[playlist\]|(?:https?|file)://)',
);
final _extension = RegExp(r'\.(?:mkv|mp4|m4v|webm|mov|avi|ogv|ts|m4s|aac|mp3|vtt|cmfv|cmfa)$');
final _attribute = RegExp(r'([A-Z0-9-]+)=("[^"]*"|[^",\s]+)(?:,|$)');
final _duration = RegExp(r'^\d+(?:\.\d+)?,');
final _scalar = RegExp(r'^[A-Z0-9TtZz:.+@-]+$');
const _flags = {
  '#EXT-X-ENDLIST',
  '#EXT-X-DISCONTINUITY',
  '#EXT-X-INDEPENDENT-SEGMENTS',
  '#EXT-X-I-FRAMES-ONLY',
  '#EXT-X-GAP',
};
const _scalarTags = {
  '#EXT-X-VERSION',
  '#EXT-X-TARGETDURATION',
  '#EXT-X-MEDIA-SEQUENCE',
  '#EXT-X-DISCONTINUITY-SEQUENCE',
  '#EXT-X-PLAYLIST-TYPE',
  '#EXT-X-ALLOW-CACHE',
  '#EXT-X-BYTERANGE',
  '#EXT-X-PROGRAM-DATE-TIME',
  '#EXT-X-BITRATE',
};
const _variantAttributes = {
  'BANDWIDTH',
  'AVERAGE-BANDWIDTH',
  'CODECS',
  'RESOLUTION',
  'FRAME-RATE',
  'HDCP-LEVEL',
  'VIDEO-RANGE',
  'AUDIO',
  'VIDEO',
  'SUBTITLES',
  'CLOSED-CAPTIONS',
  'SCORE',
};
const _keyAttributes = {'METHOD', 'URI', 'IV', 'KEYFORMAT', 'KEYFORMATVERSIONS'};
const _attributeTags = {
  '#EXT-X-STREAM-INF': _variantAttributes,
  '#EXT-X-I-FRAME-STREAM-INF': {..._variantAttributes, 'URI'},
  '#EXT-X-MEDIA': {
    'TYPE',
    'URI',
    'GROUP-ID',
    'LANGUAGE',
    'ASSOC-LANGUAGE',
    'NAME',
    'DEFAULT',
    'AUTOSELECT',
    'FORCED',
    'INSTREAM-ID',
    'CHARACTERISTICS',
    'CHANNELS',
  },
  '#EXT-X-MAP': {'URI', 'BYTERANGE'},
  '#EXT-X-KEY': _keyAttributes,
  '#EXT-X-SESSION-KEY': _keyAttributes,
  '#EXT-X-START': {'TIME-OFFSET', 'PRECISE'},
};

Uri _https(String value) {
  final uri = publicWeb(value);
  if (uri == null || uri.scheme != 'https') throw const FormatException('仅支持公网 HTTPS 媒体地址。');
  return uri;
}

Uri _reference(Uri base, String value) {
  if (value.isEmpty || value.length > 8192 || _badReference.hasMatch(value)) throw _invalidPlaylist;
  return _https(base.resolve(value).toString());
}

String _sessionToken() {
  final random = Random.secure();
  return base64Url.encode(List<int>.generate(24, (_) => random.nextInt(256)));
}

String _resourceName(_Resource resource, int index) => switch (resource.kind) {
  _MediaKind.playlist => '$index.m3u8',
  _MediaKind.key => '$index.key',
  _ => '$index${_extension.stringMatch(resource.target.path.toLowerCase()) ?? ''}',
};

Future<Uint8List> _readBounded(HttpClientResponse response, int limit) async {
  if (response.contentLength > limit) {
    await response.listen(null).cancel();
    throw const FormatException('媒体资源过大。');
  }
  final bytes = BytesBuilder(copy: false);
  await for (final chunk in response.timeout(_idle)) {
    if (bytes.length + chunk.length > limit) throw const FormatException('媒体资源过大。');
    bytes.add(chunk);
  }
  return bytes.takeBytes();
}

typedef _ByteRange = ({int? start, int? end});

_ByteRange? _parseRange(String header) {
  final match = _range.firstMatch(header);
  if (match == null) return null;
  final start = int.tryParse(match[1]!);
  final end = int.tryParse(match[2]!);
  if (match[1]!.isNotEmpty && start == null ||
      match[2]!.isNotEmpty && end == null ||
      start == null && (end == null || end == 0) ||
      start != null && end != null && end < start)
    return null;
  return (start: start, end: end);
}

Future<void> _servePlaylist(HttpResponse response, List<int> bytes, bool head, _ByteRange? range) async {
  final length = bytes.length;
  final start = range == null ? 0 : range.start ?? max(0, length - range.end!);
  final end = range?.start == null ? length - 1 : min(length - 1, range!.end ?? length - 1);
  response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
  if (start >= length) {
    response.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$length');
    return _reject(response, HttpStatus.requestedRangeNotSatisfiable);
  }
  response.headers.contentType = ContentType('application', 'vnd.apple.mpegurl');
  response.contentLength = end - start + 1;
  if (range != null) {
    response.statusCode = HttpStatus.partialContent;
    response.headers.set(HttpHeaders.contentRangeHeader, 'bytes $start-$end/$length');
  }
  if (!head) response.add(bytes.sublist(start, end + 1));
  await response.close();
}

Future<void> _reject(HttpResponse response, int status) async {
  response.statusCode = status;
  if (status != HttpStatus.requestedRangeNotSatisfiable) {
    response.headers.removeAll(HttpHeaders.contentRangeHeader);
  }
  response.contentLength = 0;
  await response.close();
}
