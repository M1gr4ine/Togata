import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:togata/catalog/domain_rules.dart';
import 'package:togata/catalog/protection.dart';
import 'package:togata/catalog/web.dart';

void main() {
  final origin = Uri.https('catalog.example.org', '/entry');
  final cdn = Uri.https('cdn.example.org', '/next');
  const proxy = 'PROXY 127.0.0.1:8123';
  late NetworkPolicy policy;
  late CatalogWeb web;
  late List<ProtectionEvent> blocked;
  late List<(Uri, bool)> requests;
  late List<String> lookups;
  late String Function(String) route;

  setUp(() {
    policy = NetworkPolicy.strict;
    route = (_) => proxy;
    blocked = [];
    requests = [];
    lookups = [];
    web = CatalogWeb(
      {CatalogWeb.hlsRule: 2, 'group:普通片源': 2},
      'offline',
      policy: () => policy,
      onBlocked: blocked.add,
      systemProxy: (value) async {
        lookups.add(value);
        return route(value);
      },
      transport: (uri, direct, limit) async {
        requests.add((uri, direct));
        return uri == origin
            ? (status: 302, bytes: Uint8List(0), headers: {'location': cdn.toString()})
            : (status: 200, bytes: Uint8List.fromList([1]), headers: <String, String>{});
      },
    );
    addTearDown(web.dispose);
  });

  test('严格防护只向代理选择器提交源站，每个跳转都要有代理', () async {
    expect(await web.fetch(origin, 1), [1]);
    expect(lookups, [origin.origin, cdn.origin]);
    expect(requests, [(origin, false), (cdn, false)]);
    expect(blocked, isEmpty);
    expect(web.mediaRoute(cdn.toString(), true), 'system');
    expect(web.canTestDirect('suoniapi.com'), isFalse);
    route = (host) => host == origin.origin ? proxy : 'DIRECT';
    requests.clear();
    await expectLater(web.fetch(origin, 1), throwsA(isA<HttpException>()));
    expect(requests, [(origin, false)]);
    expect(blocked, [ProtectionEvent.proxyRequired]);
  });

  test('代理缺失或配置无效时不启动请求，抽样沿用同一保护策略', () async {
    final survey = web.isolated();
    addTearDown(survey.dispose);
    for (final choice in ['DIRECT', 'PROXY localhost:0', 'PROXY localhost:65536', 'invalid']) {
      route = (_) => choice;
      await expectLater(survey.fetch(origin, 1), throwsA(isA<HttpException>()));
    }
    expect(requests, isEmpty);
    expect(blocked, List.filled(4, ProtectionEvent.proxyRequired));
  });

  test('阻止优先于严格代理，首次请求及跳转均在代理选择前拒绝', () async {
    policy = NetworkPolicy(NetworkProtection.strict, {cdn.host: DomainAction.block});
    await expectLater(web.fetch(origin, 1), throwsA(isA<HttpException>()));
    expect(lookups, [origin.origin]);
    expect(requests, [(origin, false)]);
    policy = NetworkPolicy(NetworkProtection.basic, {'*.example.org': DomainAction.block});
    await expectLater(web.fetch(origin, 1), throwsA(isA<HttpException>()));
    expect(requests, hasLength(1));
    expect(blocked, List.filled(2, ProtectionEvent.blockedDomain));
  });

  test('自定义域名覆盖固定直连，跳转不会丢失源站的代理要求', () async {
    policy = NetworkPolicy(NetworkProtection.custom, {
      origin.host: DomainAction.proxy,
      'suoniapi.com': DomainAction.system,
    });
    expect(web.mediaRoute(origin.toString(), true), 'system');
    expect(web.mediaRoute(cdn.toString(), true), 'direct');
    expect(web.canTestDirect('suoniapi.com'), isFalse);
    expect(web.canTestDirect('api.ffzyapi.com'), isTrue);
    route = (host) => host == origin.origin ? proxy : 'DIRECT';
    await expectLater(web.fetch(origin, 1), throwsA(isA<HttpException>()));
    expect(requests, [(origin, false)]);
    expect(blocked, [ProtectionEvent.proxyRequired]);
  });

  test('明文入口和非公开地址在出站前拒绝', () async {
    for (final uri in [Uri.http(origin.host, '/'), Uri.https('127.0.0.1', '/')]) {
      await expectLater(web.fetch(uri, 1), throwsA(isA<HttpException>()));
    }
    expect(lookups, isEmpty);
    expect(requests, isEmpty);
    expect(blocked, [ProtectionEvent.insecureRedirect, ProtectionEvent.unsafeAddress]);
  });
}
