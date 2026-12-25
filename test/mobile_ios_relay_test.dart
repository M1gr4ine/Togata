import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:togata/mobile/ios_relay.dart';

// The player and origin both use real loopback HTTP; only the relay's upstream dial is replaced.
final class _FixtureClient implements HttpClient {
  _FixtureClient(this.client, this.origin);

  final HttpClient client;
  final Uri origin;

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async {
    expect(url.scheme, 'https');
    final request = await client.openUrl(
      method,
      origin.replace(path: url.path, query: url.hasQuery ? url.query : null),
    );
    request.headers.set('x-fixture-host', url.host);
    return request;
  }

  @override
  void close({bool force = false}) => client.close(force: force);

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

void main() {
  late HttpClient player;

  setUp(() => player = HttpClient()..findProxy = ((_) => 'DIRECT'));
  tearDown(() => player.close(force: true));

  Future<IosMediaRelay> open(String address, {required bool hls, required void Function(HttpRequest) serve}) async {
    final origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => origin.close(force: true));
    origin.listen(serve);
    final transport = HttpClient()..findProxy = ((_) => 'DIRECT');
    final fixture = _FixtureClient(transport, Uri.http('127.0.0.1:${origin.port}'));
    final relay = await HttpOverrides.runZoned(
      () => IosMediaRelay.open(address, hls: hls),
      createHttpClient: (_) => fixture,
    );
    addTearDown(relay.close);
    return relay;
  }

  Future<({int status, String body, HttpHeaders headers})> request(
    Uri url, {
    String method = 'GET',
    Map<String, String> headers = const {},
  }) async {
    final call = await player.openUrl(method, url);
    headers.forEach(call.headers.set);
    final response = await call.close();
    return (status: response.statusCode, body: await utf8.decoder.bind(response).join(), headers: response.headers);
  }

  test('rewrites master, rendition, key, map and media links against the final HTTPS origin', () async {
    final seen = <String>[];
    final relay = await open(
      'https://entry.example/start',
      hls: true,
      serve: (request) {
        seen.add('${request.headers.value('x-fixture-host')}${request.uri}');
        final response = request.response;
        switch (request.uri.path) {
          case '/start':
            unawaited(response.redirect(Uri.parse('https://cdn.example/hls/master?ticket=secret')));
            return;
          case '/hls/master':
            response.write('''#EXTM3U
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="sound",NAME="audio, original",URI="tracks/audio"
#EXT-X-STREAM-INF:BANDWIDTH=10000,AUDIO="sound"
tracks/video?ticket=secret
''');
          case '/hls/tracks/video':
            response.write('''#EXTM3U
#EXT-X-TARGETDURATION:4
#EXT-X-MAP:URI="../init.mp4?ticket=secret"
#EXT-X-KEY:METHOD=AES-128,URI="https://key.example/movie.key"
#EXTINF:4,
seg.ts?ticket=secret
#EXT-X-ENDLIST
''');
          case '/movie.key':
            response.headers.contentType = ContentType.binary;
            response.write('0123456789abcdef');
          default:
            response.headers.contentType = ContentType('video', 'mp4');
            response.write('segment payload');
        }
        unawaited(response.close());
      },
    );

    final master = await request(relay.uri);
    expect(master.status, HttpStatus.ok);
    expect(master.body, isNot(contains('secret')));
    expect(master.body, contains('NAME="audio, original"'));
    final masterUrls = RegExp(r'http://[^"\n]+').allMatches(master.body).map((match) => Uri.parse(match[0]!)).toList();
    expect(masterUrls, hasLength(2));
    expect(masterUrls.every((url) => url.authority == relay.uri.authority && url.path.endsWith('.m3u8')), isTrue);

    final media = await request(masterUrls.last);
    expect(media.status, HttpStatus.ok);
    expect(media.body, isNot(contains('secret')));
    final mediaUrls = RegExp(r'http://[^"\n]+').allMatches(media.body).map((match) => Uri.parse(match[0]!)).toList();
    expect(mediaUrls, hasLength(3));
    expect(mediaUrls.every((url) => url.authority == relay.uri.authority), isTrue);
    expect((await request(mediaUrls[0])).body, 'segment payload');
    expect((await request(mediaUrls[1])).body, '0123456789abcdef');
    expect((await request(mediaUrls[2])).body, 'segment payload');
    expect(seen, [
      'entry.example/start',
      'cdn.example/hls/master?ticket=secret',
      'cdn.example/hls/tracks/video?ticket=secret',
      'cdn.example/hls/init.mp4?ticket=secret',
      'key.example/movie.key',
      'cdn.example/hls/tracks/seg.ts?ticket=secret',
    ]);

    final head = await request(relay.uri, method: 'HEAD');
    expect(head.headers.contentLength, utf8.encode(master.body).length);
    expect(head.body, isEmpty);
    final range = await request(relay.uri, headers: {'range': 'bytes=0-6'});
    expect(range.status, HttpStatus.partialContent);
    expect(range.body, '#EXTM3U');
  });

  test('rejects unsafe redirect and malformed, huge or unsupported playlists without exposing a body', () async {
    var scenario = 0;
    var calls = 0;
    final relay = await open(
      'https://source.example/hls',
      hls: true,
      serve: (request) {
        calls++;
        final response = request.response;
        switch (scenario) {
          case 0:
            unawaited(response.redirect(Uri.parse('https://127.0.0.1/private')));
            return;
          case 1:
            response.write('#EXTM3U\n#EXT-X-CONTENT-STEERING:SERVER-URI="https://secret.example/route"\n');
          case 2:
            response.write('#EXTM3U\n#EXTINF:5,\nhttp://source.example/seg.ts\n');
          case 3:
            response.write('#EXTM3U\n${'x' * (2 * 1024 * 1024)}');
          case 4:
            response.write('#EXTM3U\n#EXT-X-MAP:URI="init.mp4",OTHER="../unverified"\n');
        }
        unawaited(response.close());
      },
    );
    for (; scenario <= 4; scenario++) {
      final reply = await request(relay.uri);
      expect(reply.status, HttpStatus.badGateway, reason: 'scenario $scenario');
      expect(reply.body, isEmpty);
    }
    expect(calls, 5, reason: 'a private redirect never becomes a second request');
    for (final url in ['http://source.example/movie.mp4', 'https://10.0.0.1/movie.mp4', 'https://198.18.0.1/a']) {
      await expectLater(IosMediaRelay.open(url, hls: false), throwsFormatException);
    }
  });

  test('relays one upstream range or HEAD without forwarding local credentials', () async {
    final seen = <String>[];
    final relay = await open(
      'https://source.example/movie.mp4',
      hls: false,
      serve: (request) {
        final response = request.response;
        final range = request.headers.value(HttpHeaders.rangeHeader);
        seen.add('${request.method} $range');
        expect(request.headers.value(HttpHeaders.authorizationHeader), isNull);
        expect(request.headers.value(HttpHeaders.cookieHeader), isNull);
        expect(request.headers.value('x-private'), isNull);
        response.headers.contentType = ContentType('video', 'mp4');
        response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
        response.headers.set(HttpHeaders.setCookieHeader, 'bad=1');
        if (range == 'bytes=5-9') {
          response.statusCode = HttpStatus.partialContent;
          response.headers.set(HttpHeaders.contentRangeHeader, 'bytes 5-9/16');
          response.write('56789');
        } else if (request.method == 'HEAD') {
          response.contentLength = 16;
        } else {
          response.write('#EXTM3U\n#EXTINF:5,\nhttps://hidden.example/payload\n');
        }
        unawaited(response.close());
      },
    );
    final range = await request(
      relay.uri,
      headers: {'range': 'bytes=5-9', 'authorization': 'private', 'cookie': 'private=1', 'x-private': 'secret'},
    );
    expect(range.status, HttpStatus.partialContent);
    expect(range.body, '56789');
    expect(range.headers.value(HttpHeaders.contentRangeHeader), 'bytes 5-9/16');
    expect(range.headers.value(HttpHeaders.setCookieHeader), isNull);
    final head = await request(relay.uri, method: 'HEAD');
    expect(head.headers.contentLength, 16);
    expect(head.body, isEmpty);
    expect(
      (await request(relay.uri, headers: {'range': 'bytes=0-1,5-9'})).status,
      HttpStatus.requestedRangeNotSatisfiable,
    );
    expect((await request(relay.uri.replace(path: '/wrong-token/0.mp4'))).status, HttpStatus.notFound);
    expect((await request(relay.uri, headers: {'host': 'foreign.example'})).status, HttpStatus.notFound);
    expect((await request(relay.uri, method: 'POST')).status, HttpStatus.methodNotAllowed);
    expect((await request(relay.uri)).status, HttpStatus.badGateway, reason: 'masquerading manifests are not streamed');
    expect(seen, ['GET bytes=5-9', 'HEAD null', 'GET null']);
  });

  test('closing the relay cancels an active upstream and rejects new connections', () async {
    final upstreamReached = Completer<void>();
    final relay = await open(
      'https://source.example/stall.mp4',
      hls: false,
      serve: (request) {
        upstreamReached.complete();
      },
    );
    final reading = expectLater(request(relay.uri), throwsA(isA<HttpException>()));
    await upstreamReached.future;
    relay.close();
    await reading;
    await expectLater(request(relay.uri), throwsA(isA<SocketException>()));
  });

  test('the production requester dials the checked IP object on the HTTPS port', () async {
    final dials = <(Object, int)>[];
    final relay = await IOOverrides.runZoned(
      () => IosMediaRelay.open('https://8.8.4.4/movie.mp4', hls: false),
      socketStartConnect: (address, port, {sourceAddress, sourcePort = 0}) async {
        dials.add((address, port));
        throw const SocketException('offline test');
      },
    );
    addTearDown(relay.close);
    expect((await request(relay.uri)).status, HttpStatus.badGateway);
    expect(dials, [(InternetAddress('8.8.4.4'), 443)]);
  });
}
