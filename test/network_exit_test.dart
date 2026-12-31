import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:togata/catalog/domain_rules.dart';
import 'package:togata/catalog/network_exit.dart';
import 'package:togata/catalog/protection.dart';
import 'package:togata/catalog/source_blocklist.dart';
import 'package:togata/catalog/web.dart';
import 'package:togata/ui/network_exit.dart';
import 'package:togata/ui/theme.dart';

void main() {
  test('仅接受规范的本机 IPv4 回环地址和端口', () {
    for (final input in ['127.0.0.1:1', '127.42.17.8:7890', '127.255.255.255:65535']) {
      expect(normalizeNetworkProxy(input), input);
    }
    for (final invalid in [
      '',
      '127.1:80',
      '127.00.0.1:80',
      '127.0.0.256:80',
      '127.0.0.1:080',
      '127.0.0.1:0',
      '127.0.0.1:65536',
      '127.0.0.1:80\n',
      'localhost:80',
      '192.168.1.1:80',
      '[::1]:80',
      'user:pass@127.0.0.1:80',
      'http://127.0.0.1:80',
      '127.0.0.1:80/a.pac',
      '127.0.0.1:80; DIRECT',
    ]) {
      expect(() => normalizeNetworkProxy(invalid), throwsFormatException, reason: invalid);
    }
  });

  test('本机代理只收到 CONNECT，目录直连偏好、海报自动择优和端口关闭都不能改走直连', () async {
    final original = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = original);
    final listener = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(listener.close);
    final port = listener.port;
    final proxy = '127.0.0.1:$port';
    final api = Uri.https('api.ffzyapi.com', '/lookup', {'ticket': 'private'});
    final image = Uri.https('image.tmdb.org', '/poster.jpg');
    final policy = NetworkPolicy.custom.withProxy(proxy);
    final web = CatalogWeb(
      {api.host: 2, image.host: 1, CatalogWeb.hlsRule: 2},
      'offline',
      policy: () => policy,
      systemProxy: (_) async => fail('固定代理不应查询其他线路'),
      lookup: (_) async => [InternetAddress('198.18.2.1')],
    );
    addTearDown(web.dispose);
    expect(web.canTestDirect(api.host), isFalse);
    expect(web.mediaRoute('https://stream.example/movie.m3u8', true), 'system');
    final headers = listener.take(3).asyncMap((socket) async {
      final lines = await socket
          .cast<List<int>>()
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .takeWhile((line) => line.isNotEmpty)
          .toList();
      socket.write('HTTP/1.1 407 Proxy Authentication Required\r\nContent-Length: 0\r\n\r\n');
      await socket.close();
      return lines;
    }).toList();
    final connections = <(Object, int)>[];
    final zone = Zone.current;
    await IOOverrides.runZoned(
      () async {
        await expectLater(web.fetch(api, 256), throwsA(isA<HttpException>()));
        await expectLater(web.cover(image.toString()), throwsA(isA<HttpException>()));
        final endpoint = SourceBlocklist.endpoint;
        await expectLater(web.fetchBlocklist(endpoint, 16384), throwsA(isA<HttpException>()));
        await expectLater(web.fetch(endpoint.replace(path: '/other'), 256), throwsA(isA<HttpException>()));
        final requests = await headers;
        expect(requests.map((lines) => lines.first), [
          'CONNECT ${api.host}:443 HTTP/1.1',
          'CONNECT ${image.host}:443 HTTP/1.1',
          'CONNECT ${endpoint.host}:443 HTTP/1.1',
        ]);
        expect(requests.join().toLowerCase(), isNot(contains('authorization')));
        expect(requests.join(), isNot(contains('private')));
        await listener.close();
        await expectLater(web.fetch(api, 256), throwsA(isA<SocketException>()));
      },
      socketStartConnect: (host, target, {sourceAddress, sourcePort = 0}) {
        connections.add((host, target));
        expect((host, target), ('127.0.0.1', port));
        return zone.run(() => Socket.startConnect(host, target));
      },
    );
    expect(connections, hasLength(4));
  });

  test('域名规则要求系统与固定代理一致，跳转和强制代理规则不得放宽', () async {
    const proxy = '127.0.0.1:7890';
    final entry = Uri.https('entry.example', '/');
    final cdn = Uri.https('cdn.example', '/');
    final requested = <Uri>[];
    final blocked = <ProtectionEvent>[];
    var policy = NetworkPolicy.custom.withProxy(proxy);
    var choice = 'DIRECT';
    final web = CatalogWeb(
      {},
      'offline',
      policy: () => policy,
      systemProxy: (origin) async => origin == entry.origin ? 'PROXY $proxy' : choice,
      onBlocked: blocked.add,
      transport: (uri, direct, limit) async {
        expect(direct, isFalse);
        requested.add(uri);
        return uri == entry
            ? (status: 302, headers: {'location': cdn.toString()}, bytes: Uint8List(0))
            : (status: 200, headers: <String, String>{}, bytes: Uint8List(1));
      },
    );
    addTearDown(web.dispose);
    for (final action in [DomainAction.system, DomainAction.proxy]) {
      policy = policy.withDomains({entry.host: action});
      for (final mismatch in ['DIRECT', 'PROXY 127.0.0.1:7891']) {
        choice = mismatch;
        requested.clear();
        await expectLater(web.fetch(entry, 1), throwsA(isA<HttpException>()));
        expect(requested, [entry]);
        expect(blocked.removeLast(), ProtectionEvent.proxyRequired);
      }
      choice = 'PROXY $proxy';
      requested.clear();
      await web.fetch(entry, 1);
      expect(requested, [entry, cdn]);
    }
    requested.clear();
    policy = policy.withDomains({entry.host: DomainAction.block});
    await expectLater(web.fetch(entry, 1), throwsA(isA<HttpException>()));
    expect(requested, isEmpty);
    expect(blocked.single, ProtectionEvent.blockedDomain);
  });

  testWidgets('窄屏放大文字时应用有效草稿，编辑中清空、输入错误或取消均保留原值', (tester) async {
    await tester.binding.setSurfaceSize(const Size(320, 568));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final changes = <String?>[];
    String? proxy;
    await tester.pumpWidget(
      MaterialApp(
        theme: magazineTheme(true),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(2)),
          child: child!,
        ),
        home: Scaffold(
          body: SingleChildScrollView(
            child: StatefulBuilder(
              builder: (context, update) => NetworkExitEditor(
                proxy: proxy,
                onChanged: (value) {
                  changes.add(value);
                  update(() => proxy = value);
                },
              ),
            ),
          ),
        ),
      ),
    );
    Future<void> tap(String label) async {
      final finder = find.text(label);
      await tester.ensureVisible(finder);
      await tester.pumpAndSettle();
      await tester.tap(finder);
      await tester.pumpAndSettle();
    }

    const address = '127.42.17.8:7890';
    await tap('固定本机 HTTP 代理');
    await tester.enterText(find.byType(TextField), address);
    expect(changes, isEmpty);
    await tap('应用到草稿');
    expect(changes, [address]);
    await tap(address);
    for (final input in ['', '127.0.0.1:7\n890', '127.0.0.1:0']) {
      await tester.enterText(find.byType(TextField), input);
      await tap('应用到草稿');
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(changes, [address]);
    }
    await tester.enterText(find.byType(TextField), '127.0.0.1:8888');
    await tap('取消');
    expect(changes, [address]);
    await tap('停用并恢复原有线路');
    expect(changes, [address, null]);
    expect(find.text('按原有线路连接'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
