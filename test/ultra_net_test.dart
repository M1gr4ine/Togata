import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:togata/catalog/web.dart';
import 'package:togata/environment.dart';
import 'package:togata/mobile/library.dart';
import 'package:togata/mobile/network_settings.dart';
import 'package:togata/profile.dart';

class _Library extends ChangeNotifier implements MobileLibrary {
  _Library(this.profile);

  @override
  final Profile profile;
  @override
  late final net = CatalogWeb(profile.networkRules, profile.paths.cache);
  int resets = 0;

  @override
  void resetNetwork() {
    resets++;
    net.resetConnections();
    notifyListeners();
  }

  @override
  void dispose() {
    net.dispose();
    super.dispose();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Profile extends Profile {
  _Profile() : super(Paths('offline', 'offline'));
  bool refuse = false;
  int saves = 0;

  @override
  Future<void> save() async {
    if (refuse) throw const FileSystemException('offline');
    saves++;
  }
}

// Stop at the injected socket factory. No external DNS or actual TCP.
class _OfflineClient implements HttpClient {
  @override
  Future<ConnectionTask<Socket>> Function(Uri, String?, int?)? connectionFactory;
  @override
  String Function(Uri)? findProxy;

  @override
  Future<HttpClientRequest> getUrl(Uri url) async {
    final value = findProxy!(url);
    final proxy = value == 'DIRECT' ? null : Uri.parse('http://${value.substring(6)}');
    final task = await connectionFactory!(url, proxy?.host, proxy?.port);
    (await task.socket).destroy();
    throw StateError('No socket should succeed');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

Future<void> _offline(List<String> sockets, Future<void> Function() run) => HttpOverrides.runZoned(
  () => IOOverrides.runZoned(
    run,
    socketStartConnect: (host, port, {sourceAddress, sourcePort = 0}) async {
      sockets.add(host is InternetAddress ? host.address : host as String);
      throw const SocketException('offline');
    },
  ),
  createHttpClient: (_) => _OfflineClient(),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('保留的 IPv6、过渡网段与映射私网地址不能进入可用公网候选', () {
    for (final address in ['2001:2::7', '2001:2:1::7', '2002:7f00:1::', '3fff::1', '::ffff:127.0.0.1']) {
      expect(publicAddress(InternetAddress(address)), isFalse);
    }
    expect(publicAddress(InternetAddress('2606:4700::1')), isTrue);
  });

  test('手机分组、单站、媒体和 HLS 规则通过同一份 profile 保存', () async {
    final root = Directory(p.absolute('_work', 'ultra-net'))..createSync(recursive: true);
    final temp = await root.createTemp('profile-');
    final paths = Paths(temp.path, temp.path);
    final profile = await Profile.open(paths);
    final library = _Library(profile);
    addTearDown(() async {
      library.dispose();
      await profile.close();
      if (p.isWithin(root.path, temp.path)) await temp.delete(recursive: true);
    });
    profile.networkRules.addAll({'future': 2, 'image.tmdb.org': 0, 'group:普通片源': 2});
    final draft = MobileNetworkRules(library.net)..automatic();
    expect(draft.mode('image.tmdb.org', group: '海报'), 0);
    expect(draft.mode('api.ffzyapi.com', group: '普通片源'), 1);
    expect(library.net.mode('api.ffzyapi.com'), 'direct');
    draft.select('group:海报', 1);
    expect(draft.values.containsKey('image.tmdb.org'), isFalse);
    draft.select('video.blender.org', 2);
    draft.select(CatalogWeb.hlsRule, 2);
    expect(draft.changed, isTrue);
    await draft.save(library);
    expect(library.resets, 1);
    expect(draft.changed, isFalse);
    expect(Profile.read(paths).networkRules, draft.values);
    final route = library.net.mediaRoute;
    expect(route('https://video.blender.org/file', false), 'direct');
    expect(route('https://cdn.example/list', true), 'direct');
    expect(route('https://archive.org/list', true), 'auto');
    expect(route('https://cdn.example/file', false), 'system');
    expect(route('http://cdn.example/list', true), 'system');
    expect(library.net.canTestDirect('video.blender.org'), isFalse);
    expect(library.net.reading('image.tmdb.org'), contains('待测'));
    draft.restore();
    await draft.save(library);
    await draft.save(library);
    expect(Profile.read(paths).networkRules, {'future': 2});
    expect(library.resets, 2);
    expect(route('https://cdn.example/list', true), 'system');
  });

  test('存储失败还原已生效规则，保留未保存草稿供重试', () async {
    final profile = _Profile()..refuse = true;
    final library = _Library(profile);
    addTearDown(library.dispose);
    final draft = MobileNetworkRules(library.net)..select('group:海报', 2);
    await expectLater(draft.save(library), throwsA(isA<FileSystemException>()));
    expect(library.net.rules, isEmpty);
    expect(draft.changed, isTrue);
    profile.refuse = false;
    await draft.save(library);
    expect(profile.saves, 1);
    expect(library.net.mode('image.tmdb.org'), 'direct');
    expect(() => draft.select('group:海报', 3), throwsRangeError);
  });

  test('虚拟地址仅交给指定回环代理，拒绝混合解析和非内置域名', () async {
    final sockets = <String>[], origins = <String>[];
    var answers = [InternetAddress('198.18.2.1')];
    var choice = 'PROXY 127.0.0.1:8080';
    final web = CatalogWeb(
      {},
      'offline',
      lookup: (_) async => answers,
      systemProxy: (origin) async {
        origins.add(origin);
        return choice;
      },
    );
    addTearDown(web.dispose);
    final url = Uri.https('image.tmdb.org', 'hidden', {'q': 'sample'});
    await _offline(sockets, () async {
      await expectLater(web.fetch(url, 8), throwsA(isA<SocketException>()));
      expect(origins.single, 'https://image.tmdb.org');
      expect(sockets, ['127.0.0.1']);
      await expectLater(web.fetch(Uri.https('other.example', 'hidden'), 8), throwsA(isA<HttpException>()));
      choice = 'PROXY 127.0.0.2:8080';
      await expectLater(web.fetch(url, 8), throwsA(isA<HttpException>()));
      choice = 'PROXY 127.0.0.1:8080';
      for (final mixed in [
        ['198.18.2.1', '10.0.0.1'],
        ['198.18.2.1', '8.8.8.8'],
        ['8.8.8.8', '10.0.0.1'],
      ]) {
        answers = mixed.map(InternetAddress.new).toList();
        await expectLater(web.fetch(url, 8), throwsA(isA<HttpException>()));
      }
      for (final value in ['PROXY 127.0.0.1:0', 'PROXY 127.0.0.1:8080; DIRECT', 'PROXY user@host:80', '']) {
        choice = value;
        await expectLater(web.fetch(url, 8), throwsA(isA<HttpException>()));
      }
      expect(sockets, ['127.0.0.1']);
    });
  });

  test('明确直连和测试直连都不借用 VPN 与代理', () async {
    final sockets = <String>[];
    final rules = {'group:海报': 1};
    var proxies = 0, checks = 0;
    final web = CatalogWeb(
      rules,
      'offline',
      lookup: (_) async => [InternetAddress('198.18.0.7')],
      systemProxy: (_) async {
        proxies++;
        return 'DIRECT';
      },
      vpnRoutes: (_) async {
        checks++;
        return true;
      },
    );
    addTearDown(web.dispose);
    const host = 'image.tmdb.org';
    final url = Uri.https(host, 'cover');
    await _offline(sockets, () async {
      await expectLater(web.testDirect(host), throwsA(isA<UnsentConnectionException>()));
      expect((proxies, checks), (0, 0));
      rules.clear();
      await expectLater(web.fetch(url, 8), throwsA(isA<SocketException>()));
      expect((proxies, checks), (1, 1));
      rules['group:海报'] = 2;
      web.resetConnections();
      await expectLater(web.fetch(url, 8), throwsA(isA<HttpException>()));
      expect((proxies, checks), (1, 1));
      expect(sockets, ['198.18.0.7']);
    });
  });

  test('切网使未完成的系统代理查询失效，同批同源只查询一次', () async {
    final pending = Completer<String>();
    final sockets = <String>[];
    var count = 0;
    final web = CatalogWeb(
      {},
      'offline',
      lookup: (_) async => [InternetAddress('198.18.2.1')],
      systemProxy: (_) {
        count++;
        return pending.future;
      },
    );
    addTearDown(web.dispose);
    await _offline(sockets, () async {
      final futures = [
        for (final name in ['a', 'b'])
          expectLater(web.fetch(Uri.https('image.tmdb.org', name), 8), throwsA(isA<HttpException>())),
      ];
      expect(count, 1);
      web.resetConnections();
      pending.complete('PROXY 127.0.0.1:8080');
      await Future.wait(futures);
      expect(sockets, isEmpty);
      await expectLater(web.fetch(Uri.https('image.tmdb.org', 'c'), 8), throwsA(isA<SocketException>()));
      expect(sockets, ['127.0.0.1']);
      expect(count, 2);
    });
  });

  testWidgets('窄屏设置页，展开域名、查看读数、改单站并保存', (tester) async {
    final profile = _Profile();
    final library = _Library(profile);
    addTearDown(library.dispose);
    await tester.binding.setSurfaceSize(const Size(340, 740));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => showMobileNetworkSettings(context, library),
              child: const Text('打开'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('内置分组自动择优'));
    await tester.pumpAndSettle();
    expect(profile.networkRules, isEmpty);
    final expand = find.text('逐个域名设置 · 12');
    await tester.ensureVisible(expand);
    await tester.tap(expand);
    await tester.pumpAndSettle();
    expect(find.text('api.ffzyapi.com'), findsOneWidget);
    expect(find.textContaining('已生效 · 跟随系统'), findsWidgets);
    final host = find.byKey(const ValueKey('api.ffzyapi.com/2'));
    await tester.ensureVisible(host);
    await tester.pumpAndSettle();
    await tester.tap(host);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('刷新读数'));
    await tester.pumpAndSettle();
    expect(find.text('用分组'), findsOneWidget);
    await tester.tap(find.text('保存线路规则'));
    await tester.pumpAndSettle();
    expect(find.text('打开'), findsOneWidget);
    expect(profile.saves, 1);
    expect(library.net.mode('api.ffzyapi.com'), 'direct');
    expect(library.net.mode('www.mdzyapi.com'), 'auto');
    expect(tester.takeException(), isNull);
  });
}
