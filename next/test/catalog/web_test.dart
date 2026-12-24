import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:togata_next/catalog/catalog.dart';

const _approved = 'https://image.tmdb.org/t/p/w342/approved.jpg';
const _unapproved = 'https://image.tmdb.org/t/p/w342/other.jpg';
const _metahub = 'https://images.metahub.space/poster/medium/tt1234567/img';
final _png = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aPFsAAAAASUVORK5CYII=',
);

WebResponse _image({String? policy}) =>
    (status: 200, headers: {if (policy != null) 'cache-control': policy}, bytes: _png);

void main() {
  late Directory temporary;
  late String cache;
  late DateTime now;
  final clients = <CatalogWeb>[];

  CatalogWeb build(WebTransport transport, {Map<String, int>? rules, int disk = 96 * 1024 * 1024}) {
    final client = CatalogWeb(rules ?? {}, cache, transport: transport, clock: () => now, diskBytes: disk);
    clients.add(client);
    return client;
  }

  setUp(() async {
    temporary = await Directory.systemTemp.createTemp('togata-web-test-');
    cache = p.join(temporary.path, 'posters');
    now = DateTime.utc(2026, 12, 24);
  });

  tearDown(() async {
    for (final client in clients) {
      client.dispose();
    }
    clients.clear();
    await temporary.delete(recursive: true);
  });

  test('native address checks and redirect guard reject private destinations before requesting', () async {
    final seen = <Uri>[];
    final client = build((uri, direct, _) async {
      seen.add(uri);
      return (status: 302, headers: {'Location': 'https://127.0.0.1/local'}, bytes: Uint8List(0));
    });
    for (final url in [
      'http://171.1.2.3:8181/x',
      'https://169.254.169.254/x',
      'https://10.0.0.1/x',
      'https://[::1]/x',
      'https://[::ffff:192.168.1.1]/x',
      'https://site.local/x',
      'https://api.example.org/x#mine',
    ]) {
      expect(publicOrigin(Uri.parse(url)), isFalse, reason: url);
      await expectLater(client.fetch(Uri.parse(url), 16), throwsA(isA<HttpException>()));
    }
    expect(seen, isEmpty);
    await expectLater(
      client.fetch(Uri.parse('https://api.example.org/redirect'), 16),
      throwsA(isA<HttpException>()),
    );
    expect(seen.single.host, 'api.example.org');
    expect(publicOrigin(Uri.parse('https://example.org/file')), isTrue);
  });

  test('direct HTTPS negotiates TLS with the original poster host before sending a request', () async {
    final listener = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final socket = await Socket.startConnect(listener.address, listener.port);
    final peer = await listener.first;
    final client = CatalogWeb(
      {'image.tmdb.org': 2},
      cache,
      lookup: (host) async => [InternetAddress('203.0.113.10')],
    );
    clients.add(client);
    final request = IOOverrides.runZoned(
      () => client.cover(_approved),
      socketStartConnect: (host, port, {sourceAddress, sourcePort = 0}) async => socket,
    );
    final failed = expectLater(request, throwsA(isA<Exception>()));
    final first = await peer.first;
    peer.destroy();
    await listener.close();
    await failed;
    expect(first.first, 0x16, reason: 'HTTPS must begin with a TLS handshake, not a plaintext GET');
    expect(ascii.decode(first, allowInvalid: true), contains('image.tmdb.org'));
  });

  test('manual routes override groups, auto samples without duplicating a request', () async {
    final routes = <bool>[];
    final rules = {'group:普通片源': 1};
    final client = build((uri, direct, _) async {
      routes.add(direct);
      if (!direct) await Future<void>.delayed(const Duration(milliseconds: 40));
      return _image();
    }, rules: rules);
    final uri = Uri.parse('https://archive.org/test');
    expect(client.groups['普通片源'], contains('archive.org'));
    expect(client.mode(uri.host), 'auto');
    await client.fetch(uri, 256);
    await client.fetch(uri, 256);
    await client.fetch(uri, 256);
    expect(routes, [false, true, true]);
    expect(client.reading(uri.host), contains('当前优先直连'));
    rules[uri.host] = 0;
    await client.fetch(uri, 256);
    expect(routes.last, isFalse);
    expect(client.reading(uri.host), '跟随系统');
    expect(client.mode('untrusted.example.org'), 'system');
    rules[uri.host] = 2;
    await client.fetch(uri, 256);
    expect(routes.last, isTrue);
    expect(client.mode(uri.host), 'direct');
  });

  test('secure download limits reject redirects to HTTP and oversized responses', () async {
    var calls = 0;
    final client = build((uri, direct, limit) async {
      calls++;
      if (uri.host == 'yts.pw')
        return (status: 301, headers: {'location': 'https://ok.example.org/x'}, bytes: Uint8List(0));
      if (uri.path == '/redirect')
        return (status: 301, headers: {'location': 'http://ok.example.org/x'}, bytes: Uint8List(0));
      expect(limit, 32);
      return _image();
    });
    await expectLater(
      client.fetch(Uri.parse('https://ok.example.org/redirect'), 32),
      throwsA(isA<HttpException>()),
    );
    await expectLater(
      client.fetch(Uri.parse('https://yts.pw/torrent/download/A'), 32),
      throwsA(isA<HttpException>()),
    );
    await expectLater(client.fetch(Uri.parse('https://ok.example.org/large'), 32), throwsFormatException);
    expect(calls, 3);
  });

  test('concurrent cover requests share bytes but returned buffers are independent', () async {
    final read = Completer<WebResponse>();
    var calls = 0;
    final client = build((_, _, _) {
      calls++;
      return read.future;
    });
    final small = client.cover(_unapproved), large = client.cover(_unapproved, width: 1280);
    read.complete(_image());
    final a = await small, b = await large;
    a[0] = 0;
    expect(b[0], 137);
    expect((await client.cover(_unapproved))[0], 137);
    final view = client.coverView(_unapproved) as Uint8List;
    expect(() => view[0] = 0, throwsUnsupportedError);
    expect(client.coverView(_unapproved), same(view));
    expect(calls, 1);
  });

  test('only approved covers are persisted, no-store is never reused, known cache entries clear', () async {
    var calls = 0;
    final first = build((uri, _, _) async {
      calls++;
      return _image(policy: uri.toString() == _metahub ? 'no-store' : 'max-age=120');
    });
    first.approveCovers([_approved]);
    await first.cover(_approved);
    await first.cover(_unapproved);
    await first.cover(_metahub);
    await first.cover(_metahub);
    expect(calls, 4);
    expect(await Directory(cache).list().length, 1);
    final second = build((uri, _, _) async {
      calls++;
      return _image();
    });
    second.approveCovers([_approved]);
    await second.cover(_approved);
    expect(calls, 4);
    await second.cover(_unapproved);
    expect(calls, 5);
    await File(p.join(cache, 'keep-progress.json')).writeAsString('[]');
    await second.clearCovers();
    expect((await Directory(cache).list().toList()).map((file) => p.basename(file.path)), [
      'keep-progress.json',
    ]);
    await second.cover(_approved);
    expect(calls, 6);
  });

  test('disk corruption and short expiry are handled without showing stale cover bytes', () async {
    var calls = 0;
    final first = build((_, _, _) async {
      calls++;
      return _image(policy: 'max-age=120');
    });
    await first.cover(_metahub);
    final files = await Directory(cache).list().where((file) => file is File).toList();
    final file = files.single as File;
    final corrupted = await file.readAsBytes();
    corrupted[40] = 0;
    await file.writeAsBytes(corrupted);
    final second = build((_, _, _) async {
      calls++;
      return _image(policy: 'max-age=120');
    });
    await second.cover(_metahub);
    expect(calls, 2);
    now = now.add(const Duration(seconds: 121));
    await second.cover(_metahub);
    expect(calls, 3);
  });

  test('clearing cache during a download cannot write the old result back', () async {
    final pending = Completer<WebResponse>();
    final started = Completer<void>();
    final client = build((_, _, _) {
      started.complete();
      return pending.future;
    });
    final awaiting = expectLater(client.cover(_metahub), throwsA(isA<HttpException>()));
    await started.future;
    await client.clearCovers();
    pending.complete(_image());
    await awaiting;
    await Future<void>.delayed(Duration.zero);
    expect(await Directory(cache).list().length, 0);
  });
}
