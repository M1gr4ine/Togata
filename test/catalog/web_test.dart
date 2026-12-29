import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:togata/catalog/catalog.dart';

const _approved = 'https://image.tmdb.org/t/p/w342/approved.jpg';
const _unapproved = 'https://image.tmdb.org/t/p/w342/other.jpg';
const _metahub = 'https://images.metahub.space/poster/medium/tt1234567/img';
final _png = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aPFsAAAAASUVORK5CYII=',
);

WebResponse _image({String? policy}) =>
    (status: 200, headers: {if (policy != null) 'cache-control': policy}, bytes: _png);

// A TUN VPN has no HTTP proxy, even on a test host configured with one.
class _TunClient implements HttpClient {
  @override
  Future<ConnectionTask<Socket>> Function(Uri, String?, int?)? connectionFactory;

  @override
  Future<HttpClientRequest> getUrl(Uri url) async {
    final connection = await connectionFactory!(url, null, null);
    (await connection.socket).destroy();
    throw StateError('The fixture must stop at TCP connect.');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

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

  test('only a configured loopback proxy may resolve synthetic answers for bundled HTTPS hosts', () {
    final fake = [
      InternetAddress('198.18.0.7'),
      InternetAddress('198.19.255.254'),
      InternetAddress('2001:2::33'),
    ];
    final origin = Uri.parse('https://image.tmdb.org/t/p/w342/cover.jpg');
    const proxy = '127.0.0.1';
    expect(fake.any(publicAddress), isFalse);
    expect(CatalogWeb.canTunnelFakeIp(origin, proxy, fake), isTrue);
    expect(CatalogWeb.canTunnelFakeIp(Uri.parse('https://api.ffzyapi.com/api'), '::1', fake), isTrue);
    for (final android in [true, false]) {
      for (final (host, allowed) in [
        (proxy, true),
        ('::1', true),
        ('127.0.0.2', android),
        ('127.42.9.255', android),
        ('127.1', false),
        ('proxy.example.org', false),
        ('192.168.0.1', false),
        (null, false),
      ]) {
        for (var mask = 0; mask < 1 << fake.length; mask++) {
          final answers = [
            for (final (i, ip) in fake.indexed)
              if (mask & (1 << i) != 0) ip,
          ];
          expect(
            CatalogWeb.canTunnelFakeIp(origin, host, answers, android: android),
            allowed && answers.isNotEmpty,
            reason: 'android=$android host=$host mask=$mask',
          );
        }
      }
    }
    for (final other in [
      'https://unknown.example.org/a',
      'https://image.tmdb.org.evil.example/a',
      'https://198.18.0.7/a',
      'http://image.tmdb.org/a',
      'https://image.tmdb.org:444/a',
    ]) {
      expect(CatalogWeb.canTunnelFakeIp(Uri.parse(other), proxy, fake), isFalse);
    }
    for (final other in ['127.0.0.1', '10.0.1.2', '169.254.169.254', '::1', '2001:2:1::1', '8.8.8.8']) {
      for (var i = 0; i <= fake.length; i++) {
        final mixed = [...fake]..insert(i, InternetAddress(other));
        expect(CatalogWeb.canTunnelFakeIp(origin, proxy, mixed), isFalse, reason: '$other at $i');
      }
    }
  });

  test('上新海报按已知域名和图片路径选线，拒绝跨域、私网、参数和非图片地址', () async {
    const path = '/upload/vod/20261227-1/0123456789abcdef0123456789abcdef';
    const images = [
      'https://www.mdzypic.com$path.webp',
      'https://web.feifeiacc.vip$path.jpg',
      'https://img.ukuapi88.com$path.webp',
      'https://img.dytt-tupian.com$path.jpg',
      'https://pic3.yzzyimg.online/upload/vod/2026-12-27/0123456789abcdefgh.jpg',
    ];
    final fake = [InternetAddress('198.18.0.7'), InternetAddress('2001:2::2')];
    final rules = {'group:海报': 1};
    final client = build((_, _, _) async => _image(), rules: rules);
    client.approveCovers(images);
    for (final url in images) {
      final uri = Uri.parse(url);
      expect(client.mode(uri.host), 'auto');
      expect(CatalogWeb.canTunnelFakeIp(uri, '127.0.0.1', fake), isTrue);
      expect(CatalogWeb.canTunnelFakeIp(uri, '127.0.0.1', [...fake, InternetAddress('10.0.0.1')]), isFalse);
      expect(client.mediaRoute('https://${uri.host}/play.m3u8', true), 'system');
      for (final invalid in [
        uri.replace(scheme: 'http'),
        uri.replace(host: '${uri.host}.example.org'),
        uri.replace(query: 'param=fixture'),
        uri.replace(path: '${uri.path}.m3u8'),
      ]) {
        expect(CatalogWeb.canTunnelFakeIp(invalid, '127.0.0.1', fake), isFalse, reason: '$invalid');
      }
      await client.cover(url);
    }
    rules['www.mdzypic.com'] = 0;
    expect(client.mode('www.mdzypic.com'), 'system');
    expect(client.mode('www.mdzypic.com.example.org'), 'system');
    for (final url in [
      'https://www.mdzypic.com.example.org$path.webp',
      'https://www.mdzypic.com$path.webp?token=test',
      'https://www.mdzypic.com$path.m3u8',
      'https://www.mdzypic.com/other.jpg',
      'http://img.ukuapi88.com$path.jpg',
    ]) {
      expect(CatalogWeb.canTunnelFakeIp(Uri.parse(url), '127.0.0.1', fake), isFalse);
      client.approveCovers([url]);
      await client.cover(url);
    }
    expect(await Directory(cache).list().length, images.length);
  });

  test('VPN routes only synthetic DNS answers for bundled HTTPS sources, BT and covers', () async {
    final fake = InternetAddress('198.18.0.7');
    final v6 = InternetAddress('2001:2::33');
    var answers = [v6, fake];
    var connected = true;
    final checked = <InternetAddress>[], sockets = <InternetAddress>[];
    final rules = <String, int>{};
    final client = CatalogWeb(
      rules,
      cache,
      lookup: (_) async => answers,
      vpnRoutes: (address) async {
        checked.add(address);
        return connected && address == fake;
      },
    );
    clients.add(client);
    Future<void> request(String url, Matcher error) async {
      await expectLater(client.fetch(Uri.parse(url), 256), throwsA(error));
    }

    await HttpOverrides.runZoned(
      () => IOOverrides.runZoned(
        () async {
          const api = 'https://api.ffzyapi.com/api.php/provide/vod';
          const bt = 'https://movies-api.accel.li/api/v2/list_movies.json';
          await request(api, isA<SocketException>());
          await request(bt, isA<SocketException>());
          expect(sockets, [fake, fake]);
          expect(checked, [v6, fake, v6, fake]);

          connected = false;
          await request(bt, isA<HttpException>());
          expect(checked.length, 6, reason: 'VPN permissions cannot survive a network change');
          connected = true;
          await request('https://api.ffzyapi.com.example/resource', isA<HttpException>());
          await request('http://api.ffzyapi.com/resource', isA<HttpException>());
          rules['group:普通片源'] = 2;
          await request(api, isA<HttpException>());
          answers = [fake, InternetAddress('10.0.0.1')];
          await request(bt, isA<HttpException>());
          expect(checked.length, 6);
          expect(sockets, [fake, fake]);

          answers = [fake];
          await expectLater(client.cover(_approved), throwsA(isA<SocketException>()));
          await expectLater(client.cover(_metahub), throwsA(isA<SocketException>()));
          expect(checked.length, 8);
          expect(sockets, [fake, fake, fake, fake]);
          rules['group:海报'] = 2;
          client.resetConnections();
          await expectLater(client.cover(_metahub), throwsA(isA<HttpException>()));
          expect(checked.length, 8);
          expect(sockets, [fake, fake, fake, fake]);
        },
        socketStartConnect: (host, port, {sourceAddress, sourcePort = 0}) async {
          sockets.add(host as InternetAddress);
          throw const SocketException('offline');
        },
      ),
      createHttpClient: (_) => _TunClient(),
    );
  });

  test('普通片源直连失败按站点区分 DNS、非公网地址、TCP 和 TLS', () async {
    final client = CatalogWeb(
      {},
      cache,
      systemProxy: (_) async => 'DIRECT',
      lookup: (host) async => switch (host) {
        'www.mdzyapi.com' => throw const SocketException('local DNS details'),
        'api.yyzy-tv.vip' => [InternetAddress('10.0.0.1')],
        'api.ffzyapi.com' => [InternetAddress('8.8.8.8')],
        _ => fail('unexpected DNS lookup'),
      },
    );
    clients.add(client);
    final catalog = await Catalog.open(
      p.absolute('content'),
      fetch: (uri, limit) {
        if (uri.host == '360zyzz.com') throw const HandshakeException('local TLS details');
        return client.fetch(uri, limit);
      },
    );
    final selected = {'魔都资源', '优质资源', '非凡资源', '360资源'};
    final enabled = {
      for (final rule in catalog.rules)
        if (selected.contains(rule.name)) rule.id,
    };
    final events = await IOOverrides.runZoned(
      () => catalog.searchOnline('复仇者联盟', enabled: enabled).toList(),
      socketStartConnect: (address, port, {sourceAddress, sourcePort = 0}) async {
        expect((address as InternetAddress).address, '8.8.8.8');
        throw const SocketException('local TCP details');
      },
    );
    expect(
      {for (final event in events) event.name: event.issue},
      {'魔都资源': '域名解析失败', '优质资源': '没有可连接的公网地址。', '非凡资源': '无法建立 TCP 连接', '360资源': 'TLS 安全连接失败'},
    );
  });

  for (final (group, uri) in [
    ('普通片源', Uri.https('api.yyzy-tv.vip', 'search', {'q': 'fixture'})),
    ('BT 目录', Uri.https('movies-api.accel.li', '/api/v2/list_movies.json', {'query_term': 'tt1234567'})),
  ]) {
    test('Android $group 经 Clash Meta 随机回环地址向原域名发起 CONNECT', () async {
      const proxy = '127.42.17.8';
      final listener = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(listener.close);
      final socket = await Socket.startConnect(listener.address, listener.port);
      final peer = await listener.first;
      addTearDown(peer.destroy);
      final client = CatalogWeb(
        {},
        cache,
        android: true,
        lookup: (_) async => [InternetAddress('198.18.2.1')],
        systemProxy: (origin) async {
          expect(origin, uri.origin);
          return 'PROXY $proxy:43123';
        },
      );
      clients.add(client);
      final request = IOOverrides.runZoned(
        () => client.fetch(uri, 256),
        socketStartConnect: (address, port, {sourceAddress, sourcePort = 0}) async {
          expect((address, port), (proxy, 43123));
          return socket;
        },
      );
      final failed = expectLater(request, throwsA(isA<HttpException>()));
      final header = await peer.cast<List<int>>().transform(utf8.decoder).transform(const LineSplitter()).first;
      expect(header, 'CONNECT ${uri.host}:443 HTTP/1.1');
      peer.write('HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\n\r\n');
      await peer.flush();
      await failed;
    });
  }

  test('Android 随机回环代理仅接受已收录的 HTTPS 与纯虚拟解析', () {
    final fake = [InternetAddress('198.18.2.1')];
    final api = Uri.https('www.mdzyapi.com', 'api');
    final bt = Uri.https('movies-api.accel.li', '/api/v2/list_movies.json');
    const proxy = '127.42.17.8';
    expect(CatalogWeb.canTunnelFakeIp(api, proxy, fake, android: true), isTrue);
    expect(CatalogWeb.canTunnelFakeIp(api, proxy, fake), isFalse);
    expect(CatalogWeb.canTunnelFakeIp(bt, proxy, fake, android: true), isTrue);
    expect(CatalogWeb.canTunnelFakeIp(bt, proxy, fake), isFalse);
    for (final invalid in [
      '127.42.17.8.example',
      '127.42.8',
      'localhost',
      '192.168.1.1',
      '::ffff:127.42.17.8',
    ]) {
      expect(CatalogWeb.canTunnelFakeIp(api, invalid, fake, android: true), isFalse);
    }
    for (final url in [
      _approved,
      _metahub,
      'https://image.tmdb.org/t/p/w1280/backdrop.jpg',
      'https://www.mdzypic.com/upload/vod/20261227-1/0123456789abcdef0123456789abcdef.webp',
      'https://torrentio.strem.fun/stream/series/tt1234567:1:1.json',
    ]) {
      expect(CatalogWeb.canTunnelFakeIp(Uri.parse(url), proxy, fake, android: true), isTrue);
    }
    for (final url in [
      'http://www.mdzyapi.com',
      'https://www.mdzyapi.com.example',
      'https://www.mdzypic.com/api',
      'http://movies-api.accel.li',
      'https://movies-api.accel.li:8443',
      'https://movies-api.accel.li.example',
    ]) {
      expect(CatalogWeb.canTunnelFakeIp(Uri.parse(url), proxy, fake, android: true), isFalse);
    }
    for (final other in ['10.0.0.1', '8.8.8.8']) {
      expect(
        CatalogWeb.canTunnelFakeIp(api, proxy, [...fake, InternetAddress(other)], android: true),
        isFalse,
      );
    }
    expect(
      CatalogWeb.canTunnelFakeIp(bt, proxy, [...fake, InternetAddress('fdfe:dcba:9876::9')], android: true),
      isFalse,
    );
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

  test('unlisted HLS is opt-in, separate from catalog traffic and exact host overrides', () {
    final rules = {'group:普通片源': 1, 'api.ffzyapi.com': 2, 'suoniapi.com': 0};
    final client = build((_, _, _) async => throw StateError('offline'), rules: rules);
    final manifest = MovieSource(url: 'https://cdn.example.org/list.m3u8');
    expect(client.mediaMode(manifest), 'system');
    rules[CatalogWeb.hlsRule] = 1;
    expect(client.mediaMode(manifest), 'auto');
    expect(client.mode('cdn.example.org'), 'system');
    expect(client.mediaMode(MovieSource(url: 'https://cdn.example.org/video.mp4')), 'system');
    expect(client.mediaMode(MovieSource(url: 'https://suoniapi.com/list.m3u8')), 'system');
    expect(client.mediaMode(MovieSource(url: 'https://api.ffzyapi.com/list.m3u8')), 'direct');
    expect(client.mediaMode(MovieSource(url: 'http://cdn.example.org/list.m3u8')), 'system');
    rules[CatalogWeb.hlsRule] = 2;
    expect(client.mediaMode(manifest), 'direct');
    expect(
      CatalogWeb.canTunnelFakeIp(Uri.parse(manifest.url), '127.0.0.1', [InternetAddress('198.18.1.2')]),
      isFalse,
    );
  });

  test('concurrent auto samples start both routes, then reuse the first success without replay', () async {
    final slow = Completer<WebResponse>();
    final sent = <(String, bool)>[];
    final client = build((uri, direct, _) async {
      sent.add((uri.path, direct));
      return direct ? _image() : slow.future;
    }, rules: {'group:海报': 1});
    Future<Uint8List> get(String name) => client.fetch(Uri.https('image.tmdb.org', name), 256);
    final first = get('first');
    final second = get('second');
    expect(sent, [('/first', false), ('/second', true)]);
    await second;
    await get('third');
    slow.complete(_image());
    await first;
    expect(sent, [('/first', false), ('/second', true), ('/third', true)]);
    client.resetConnections();
    expect(client.reading('image.tmdb.org'), contains('系统 待测'));
    await get('fourth');
    expect(sent.last, ('/fourth', false));
  });

  test('direct test needs an opted-in exact catalog host and rejects synthetic answers', () async {
    var lookups = 0;
    final client = CatalogWeb(
      {'image.tmdb.org': 2, 'cdn.example.org': 2},
      cache,
      lookup: (host) async {
        lookups++;
        return [InternetAddress('198.18.0.1')];
      },
    );
    clients.add(client);
    for (final host in ['suoniapi.com', 'image.tmdb.org.example', 'cdn.example.org', '127.0.0.1']) {
      await expectLater(client.testDirect(host), throwsStateError);
    }
    expect(lookups, 0);
    await expectLater(client.testDirect('image.tmdb.org'), throwsA(isA<UnsentConnectionException>()));
    await expectLater(client.fetch(Uri.parse(_approved), 256), throwsA(isA<HttpException>()));
    expect(lookups, 2, reason: 'never cache a rejected DNS answer');
  });

  test('cold direct race starts both families and cancels the unused socket before TLS', () async {
    final listener = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final socket = await Socket.startConnect(listener.address, listener.port);
    final peer = await listener.first;
    final pending = Completer<Socket>();
    final started = <String>[];
    final client = CatalogWeb(
      {'image.tmdb.org': 2},
      cache,
      lookup: (_) async => [
        InternetAddress('8.8.8.8'),
        InternetAddress('8.8.4.4'),
        InternetAddress('2606:4700:4700::1111'),
      ],
    );
    clients.add(client);
    final result = IOOverrides.runZoned(
      () => client.testDirect('image.tmdb.org'),
      socketStartConnect: (host, port, {sourceAddress, sourcePort = 0}) async {
        started.add((host as InternetAddress).address);
        if (started.length == 1) {
          return ConnectionTask.fromSocket(pending.future, () {
            if (!pending.isCompleted) pending.completeError(const SocketException('cancelled'));
          });
        }
        return socket;
      },
    );
    final failed = expectLater(result, throwsA(isA<Exception>()));
    try {
      final first = await peer.first.timeout(const Duration(seconds: 3));
      expect(first.first, 0x16);
      expect(ascii.decode(first, allowInvalid: true), contains('image.tmdb.org'));
      expect(pending.isCompleted, isTrue);
      expect(started, ['8.8.8.8', '2606:4700:4700::1111']);
    } finally {
      peer.destroy();
      await listener.close();
    }
    await failed;
    expect(client.reading('image.tmdb.org'), isNot(contains('TCP')), reason: 'failed TLS must not pin an IP');
  });

  test('manual routes override groups, auto samples without duplicating a request', () async {
    final routes = <bool>[];
    final rules = {'group:普通片源': 1};
    final client = build((uri, direct, _) async {
      routes.add(direct);
      if (!direct) await Future<void>.delayed(const Duration(milliseconds: 40));
      return _image();
    }, rules: rules);
    final uri = Uri.parse('https://suoniapi.com/test');
    expect(client.groups['普通片源'], contains('suoniapi.com'));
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

  test('auto falls back once only for an unsent direct connection and cools it down', () async {
    final routes = <bool>[];
    final client = build((uri, direct, _) async {
      routes.add(direct);
      if (direct) throw const UnsentConnectionException(SocketException('no public connection'));
      return _image();
    }, rules: {'suoniapi.com': 1});
    final uri = Uri.parse('https://suoniapi.com/test');
    await client.fetch(uri, 256); // Initial system sample.
    await client.fetch(uri, 256); // Direct connection fails before a request, then uses system.
    await client.fetch(uri, 256);
    await client.fetch(uri, 256);
    expect(routes, [false, true, false, false, false]);
    expect(client.reading(uri.host), contains('直连 连接失败'));
    expect(client.reading(uri.host), contains('当前优先系统'));
    now = now.add(const Duration(seconds: 61));
    await client.fetch(uri, 256);
    expect(routes.sublist(5), [true, false]);
  });

  test('explicit direct and ambiguous failures never retry on system', () async {
    final routes = <bool>[];
    final rules = {'suoniapi.com': 2};
    var definite = true;
    final client = build((uri, direct, _) async {
      routes.add(direct);
      if (!direct) return _image();
      if (definite) throw const UnsentConnectionException(SocketException('preflight'));
      throw const SocketException('the request may already have been sent');
    }, rules: rules);
    final uri = Uri.parse('https://suoniapi.com/test');
    await expectLater(client.fetch(uri, 256), throwsA(isA<SocketException>()));
    expect(routes, [true]);
    rules['suoniapi.com'] = 1;
    await client.fetch(uri, 256); // system sample
    definite = false;
    await expectLater(client.fetch(uri, 256), throwsA(isA<SocketException>()));
    expect(routes, [true, false, true]);
  });

  test('TLS failures do not trigger automatic replay', () async {
    final routes = <bool>[];
    final client = build((uri, direct, _) async {
      routes.add(direct);
      if (direct) throw HandshakeException('certificate rejected');
      return _image();
    }, rules: {'suoniapi.com': 1});
    final uri = Uri.parse('https://suoniapi.com/test');
    await client.fetch(uri, 256);
    await expectLater(client.fetch(uri, 256), throwsA(isA<HandshakeException>()));
    expect(routes, [false, true]);
  });
  test('an HTTP error from the direct route is never replayed on system', () async {
    final routes = <bool>[];
    final client = build((uri, direct, _) async {
      routes.add(direct);
      if (direct) return (status: 503, headers: <String, String>{}, bytes: Uint8List(0));
      return _image();
    }, rules: {'suoniapi.com': 1});
    final uri = Uri.parse('https://suoniapi.com/test');
    await client.fetch(uri, 256);
    await expectLater(client.fetch(uri, 256), throwsA(isA<CatalogHttpException>()));
    expect(routes, [false, true]);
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

  test('poster rows load in order, leaving a separate slot for a large backdrop', () async {
    final seen = <String>[];
    final gate = Completer<WebResponse>();
    final client = build((uri, _, _) {
      seen.add(uri.path);
      return gate.future;
    });
    final posters = [for (var i = 0; i < 18; i++) client.cover('https://example.org/poster$i')];
    final hero = client.cover('https://example.org/hero', width: 1280);
    expect(seen, [for (var i = 0; i < 6; i++) '/poster$i', '/hero']);
    gate.complete(_image());
    await Future.wait([...posters, hero]);
    expect(seen.where((path) => path != '/hero'), [for (var i = 0; i < 18; i++) '/poster$i']);
  });

  test('a queued cover is skipped only after its last card leaves', () async {
    final gate = Completer<WebResponse>();
    final seen = <String>[];
    final client = build((uri, _, _) {
      seen.add(uri.path);
      return gate.future;
    });
    final busy = [for (var i = 0; i < 6; i++) client.cover('https://example.org/busy$i')];
    var oldPage = true;
    final gone = expectLater(
      client.coverView('https://example.org/gone', stillNeeded: () => oldPage),
      throwsA(isA<HttpException>()),
    );
    const shared = 'https://example.org/shared';
    final first = client.coverView(shared, stillNeeded: () => oldPage);
    final second = client.coverView(shared, stillNeeded: () => true);
    oldPage = false;
    gate.complete(_image());
    await Future.wait(busy);
    await gone;
    expect(await first, same(await second));
    expect(seen, isNot(contains('/gone')));
    expect(seen.where((path) => path == '/shared'), hasLength(1));
  });

  test('queue pressure preserves the first row and reclaims obsolete cards first', () async {
    final gate = Completer<WebResponse>();
    final seen = <String>[];
    final client = build((uri, _, _) {
      seen.add(uri.path);
      return gate.future;
    });
    final rows = [for (var i = 0; i < 69; i++) client.cover('https://example.org/poster$i')];
    var mounted = true;
    final old = expectLater(
      client.coverView('https://example.org/old', stillNeeded: () => mounted),
      throwsA(isA<HttpException>()),
    );
    await expectLater(client.cover('https://example.org/overflow'), throwsA(isA<HttpException>()));
    mounted = false;
    final replacement = client.cover('https://example.org/new');
    gate.complete(_image());
    await Future.wait([...rows, replacement]);
    await old;
    expect(seen, [for (var i = 0; i < 69; i++) '/poster$i', '/new']);
  });

  test('a cached poster bypasses a full download queue after reopening', () async {
    final warm = build((_, _, _) async => _image());
    warm.approveCovers([_approved]);
    await warm.cover(_approved);
    warm.dispose();
    final pending = Completer<WebResponse>();
    final seen = <String>[];
    final client = build((uri, _, _) {
      seen.add(uri.toString());
      return pending.future;
    });
    client.approveCovers([_approved]);
    final busy = [for (var i = 0; i < 12; i++) client.cover('https://example.org/busy$i')];
    try {
      final cached = await Future.sync(() => client.coverView(_approved)).timeout(const Duration(seconds: 3));
      expect(cached, _png);
      expect(seen, isNot(contains(_approved)));
    } finally {
      pending.complete(_image());
      await Future.wait(busy);
    }
  });

  test('clearing immediately after display also drains pending cache writes', () async {
    final client = build((_, _, _) async => _image());
    client.approveCovers([_approved]);
    expect(await client.coverView(_approved), _png);
    await client.clearCovers();
    expect(await Directory(cache).list().length, 0);
  });

  test('cache startup checks the last partial batch and leaves unrelated files alone', () async {
    final folder = await Directory(cache).create();
    await Future.wait([
      for (var i = 0; i < 35; i++)
        File(p.join(cache, '${i.toString().padLeft(64, '0')}.poster.part')).writeAsBytes(_png),
    ]);
    final keep = await File(p.join(cache, 'notes.txt')).writeAsString('untouched');
    final client = build((_, _, _) async => _image());
    await client.cover(_metahub);
    expect(await folder.list().length, 2);
    expect(await keep.readAsString(), 'untouched');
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
