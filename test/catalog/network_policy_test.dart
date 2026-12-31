import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:togata/catalog/imports.dart';
import 'package:togata/catalog/web.dart';

void main() {
  final samples = jsonDecode(File('test/fixtures/network_policy.json').readAsStringSync()) as Map;
  Iterable<String> cases(String key) => (samples[key] as List).cast<String>();

  test('目录、导入和中继共用公网边界及地址格式样例', () {
    for (final (group, allowed) in [('public', true), ('reserved', false)]) {
      for (final ip in cases(group)) {
        expect(publicAddress(InternetAddress(ip)), allowed, reason: ip);
        final host = ip.contains(':') ? '[$ip]' : ip;
        expect(publicWeb('https://$host/clip') != null, allowed, reason: ip);
      }
    }
    for (final (group, allowed) in [('allowed', true), ('blocked', false)]) {
      for (final raw in cases(group)) {
        expect(publicWeb(raw) != null, allowed, reason: raw);
      }
    }
  });

  test('目录和海报逐跳校验，拒绝空账号及私网并隐藏原始地址', () async {
    var destination = '';
    final seen = <String>[];
    final client = CatalogWeb(
      {},
      'offline',
      transport: (url, _, _) async {
        seen.add(url.host);
        final next = url.host == 'api.example' ? '//cdn.example/next' : destination;
        return (status: 302, headers: {'Location': next}, bytes: Uint8List(0));
      },
    );
    addTearDown(client.dispose);
    final blocked = throwsA(isA<HttpException>().having((e) => e.uri, 'uri', isNull));
    for (final raw in [...cases('blocked'), '//@cdn.example/item', '//[::ffff:10.0.0.1]/item']) {
      destination = raw;
      seen.clear();
      await expectLater(client.fetch(Uri.https('api.example', '/search'), 128), blocked, reason: raw);
      expect(seen, ['api.example', 'cdn.example'], reason: raw);
    }
    seen.clear();
    await expectLater(client.cover('https://@cdn.example/poster.jpg'), blocked);
    expect(seen, isEmpty);
  });

  test('直连和代理拒绝混合 DNS，未收录站点不继承内置站点的虚拟地址权限', () async {
    var proxy = 'DIRECT';
    var answers = <InternetAddress>[];
    var sockets = 0, lookups = 0;
    final client = CatalogWeb(
      {},
      'offline',
      lookup: (_) async {
        lookups++;
        return answers;
      },
      systemProxy: (_) async => proxy,
      vpnRoutes: (_) async => fail('不得尝试 VPN 例外'),
    );
    addTearDown(client.dispose);
    await IOOverrides.runZoned(
      () async {
        proxy = 'PROXY IMAGE.TMDB.ORG.:7890';
        await expectLater(
          client.fetch(Uri.https('image.tmdb.org', '/poster'), 128),
          throwsA(isA<HttpException>().having((e) => e.message, 'reason', contains('代理目标'))),
        );
        expect(lookups, 0);
        for (final route in ['DIRECT', 'PROXY 127.0.0.1:7890']) {
          proxy = route;
          for (final other in ['10.1.1.1', '::ffff:127.0.0.1', '198.18.1.1', '2001:db8::1']) {
            answers = [InternetAddress('8.8.8.8'), InternetAddress(other)];
            await expectLater(
              client.fetch(Uri.https('image.tmdb.org', '/poster'), 128),
              throwsA(isA<HttpException>().having((e) => e.message, 'reason', contains('非公网'))),
            );
          }
          answers = [InternetAddress('198.18.1.1')];
          await expectLater(
            client.fetch(Uri.https('unlisted.example', '/search'), 128),
            throwsA(isA<HttpException>().having((e) => e.message, 'reason', contains('Fake-IP'))),
          );
        }
      },
      socketStartConnect: (host, port, {sourceAddress, sourcePort = 0}) async {
        sockets++;
        throw const SocketException('offline');
      },
    );
    expect(lookups, 10);
    expect(sockets, 0);
  });
}
