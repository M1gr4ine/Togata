part of 'decoder.dart';

/// libavformat can follow redirects and open resources from nested manifests.
/// Expose only this clip's verified Rust resource and the numbered children
/// of its rewritten playlist. Neither a redirect nor a secondary reference
/// can switch to a public address, a local file, or the BT player's route.
class _ClipInput {
  _ClipInput(this._root);
  final Uri _root;
  late final _prefix = _root.resolve('.').toString();
  late final _names = <String>{_root.pathSegments.last};
  final _client = HttpClient()..findProxy = (_) => 'DIRECT';
  HttpServer? _server;
  bool _closed = false;
  int _requests = 0;
  int _remaining = 160 * 1024 * 1024;
  static const _invalid = FormatException('听译媒体超出当前会话。');

  Future<String> open() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    if (_closed) {
      await server.close(force: true);
      throw _invalid;
    }
    _server = server;
    server.listen(_serve, onError: (Object _) => close());
    return _root.replace(port: server.port).toString();
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _client.close(force: true);
    unawaited(_server?.close(force: true));
  }

  Future<void> _serve(HttpRequest request) async {
    final out = request.response;
    try {
      final head = request.method == 'HEAD';
      final path = request.uri;
      if (_closed ||
          ++_requests > 96 ||
          _remaining <= 0 ||
          (!head && request.method != 'GET') ||
          request.headers.value('host') != '127.0.0.1:${_server!.port}' ||
          path.hasScheme ||
          path.hasAuthority ||
          path.hasQuery ||
          path.hasFragment ||
          path.pathSegments.length != 2 ||
          path.pathSegments.first != _root.pathSegments.first ||
          !_names.contains(path.pathSegments.last))
        throw _invalid;
      final name = path.pathSegments.last;
      final playlist = name.endsWith('.m3u8');
      final range = request.headers.value('range');
      if (range != null && !RegExp(r'^bytes=\d+-\d*$').hasMatch(range)) throw _invalid;
      final upstream = await _client.openUrl(head ? 'HEAD' : 'GET', _root.resolve(name));
      upstream.followRedirects = false;
      upstream.headers.set('accept-encoding', 'identity');
      if (!playlist && range != null) upstream.headers.set('range', range);
      final response = await upstream.close();
      if (_closed || response.statusCode != 200 && response.statusCode != 206) throw _invalid;
      out.headers.set('cache-control', 'no-store');
      out.persistentConnection = false;
      if (playlist) {
        out.headers.contentType = ContentType('application', 'vnd.apple.mpegurl');
        if (!head) {
          final bytes = BytesBuilder(copy: false);
          await for (final chunk in response) {
            if (bytes.length + chunk.length > 4 * 1024 * 1024) throw _invalid;
            bytes.add(chunk);
          }
          final body = utf8.encode(_playlist(utf8.decode(bytes.takeBytes())));
          out.contentLength = body.length;
          out.add(body);
        }
      } else {
        out.statusCode = response.statusCode;
        for (final key in ['content-type', 'content-range', 'accept-ranges']) {
          final value = response.headers.value(key);
          if (value != null) out.headers.set(key, value);
        }
        if (response.contentLength >= 0) out.contentLength = response.contentLength;
        if (!head) {
          await out.addStream(
            response.map((chunk) {
              _remaining -= chunk.length;
              if (_closed || _remaining < 0) throw _invalid;
              return chunk;
            }),
          );
        }
      }
    } catch (_) {
      try {
        out.statusCode = 503;
      } catch (_) {
        /* stream already started */
      }
    } finally {
      try {
        await out.close();
      } catch (_) {
        /* decoder stopped reading */
      }
    }
  }

  static final _numbered = RegExp(
    r'^\d{1,5}(?:\.(?:m3u8|ts|m4s|mp4|aac|mp3|vtt|cmfv|cmfa|key|mkv|m4v|webm|mov|avi|ogv))?$',
  );
  static final _uri = RegExp(r'URI="([^"]+)"');
  String _local(String link) {
    final name = link.startsWith(_prefix) ? link.substring(_prefix.length) : link;
    if (!_numbered.hasMatch(name) || _names.length >= 24000) throw _invalid;
    _names.add(name);
    return name;
  }

  String _playlist(String text) {
    final lines = const LineSplitter().convert(text);
    if (lines.isEmpty || lines.first != '#EXTM3U') throw _invalid;
    final output = StringBuffer();
    for (final line in lines) {
      if (line.isEmpty) continue;
      if (!line.startsWith('#')) {
        output.writeln(_local(line));
      } else if (line.startsWith('#EXT')) {
        if (line.contains(RegExp(r'[\x00-\x1F\\]'))) throw _invalid;
        final local = line.replaceAllMapped(_uri, (m) => 'URI="${_local(m[1]!)}"');
        // Only the numbered relative paths above may be interpreted by lavf.
        if (local.contains('://') ||
            local.contains('//') ||
            _uri.allMatches(local).length != 'URI='.allMatches(local.toUpperCase()).length) {
          throw _invalid;
        }
        output.writeln(local);
      }
    }
    return output.toString();
  }
}
