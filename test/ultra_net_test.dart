import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:togata/catalog/network_rules.dart';
import 'package:togata/catalog/web.dart';
import 'package:togata/environment.dart';
import 'package:togata/mobile/library.dart';
import 'package:togata/mobile/network_settings.dart';
import 'package:togata/profile.dart';
import 'package:togata/ui/theme.dart';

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

  test('对各组和全部档位组合，保留单站覆盖，手动选组仅清该组，恢复系统保留未知键', () {
    final applied = <String, int>{};
    final web = CatalogWeb(applied, 'offline');
    addTearDown(web.dispose);
    const modes = [null, 0, 1, 2];
    for (final group in web.groups.entries) {
      final key = 'group:${group.key}';
      final host = group.value.first;
      final other = web.groups.entries.firstWhere((entry) => entry.key != group.key).value.first;
      for (final inherited in modes) {
        for (final hostMode in modes) {
          final saved = {
            if (inherited != null) key: inherited,
            if (hostMode != null) host: hostMode,
            other: 0,
            CatalogWeb.hlsRule: 2,
            'group:future': 2,
          };
          applied
            ..clear()
            ..addAll(saved);
          final draft = NetworkRuleDraft(web);
          final reason = '$key 分组=$inherited 单站=$hostMode';
          expect(draft.mode(host, group: group.key), hostMode ?? inherited ?? 0, reason: reason);
          draft.automatic();
          expect(draft.mode(host, group: group.key), hostMode ?? (inherited == 2 ? 2 : 1), reason: reason);
          expect(draft.values[other], 0, reason: reason);
          expect(draft.values[CatalogWeb.hlsRule], 2, reason: reason);
          for (final mode in modes.whereType<int>()) {
            final selected = NetworkRuleDraft(web)..select(key, mode);
            for (final member in group.value) {
              expect(selected.values, isNot(contains(member)), reason: '$reason 选组=$mode');
              expect(selected.mode(member, group: group.key), mode, reason: '$reason 选组=$mode');
            }
            expect(selected.values[other], 0, reason: reason);
            expect(selected.values[CatalogWeb.hlsRule], 2, reason: reason);
            selected.restore();
            expect(selected.values, {'group:future': 2}, reason: reason);
          }
          expect(applied, saved, reason: reason);
        }
      }
    }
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
    profile.networkRules.addAll({'future': 2, 'image.tmdb.org': 0, 'group:普通片源': 0});
    final draft = NetworkRuleDraft(library.net)..automatic();
    expect(draft.mode('image.tmdb.org', group: '海报'), 0);
    expect(draft.mode('api.ffzyapi.com', group: '普通片源'), 1);
    expect(library.net.mode('api.ffzyapi.com'), 'system');
    expect(draft.mode(CatalogWeb.hlsRule), 1);
    draft.select('group:海报', 1);
    expect(draft.values.containsKey('image.tmdb.org'), isFalse);
    draft.select('suoniapi.com', 2);
    draft.select(CatalogWeb.hlsRule, 2);
    expect(draft.changed, isTrue);
    await draft.save(library);
    expect(library.resets, 1);
    expect(draft.changed, isFalse);
    expect(Profile.read(paths).networkRules, draft.values);
    final route = library.net.mediaRoute;
    expect(route('https://suoniapi.com/file', false), 'direct');
    expect(route('https://cdn.example/list', true), 'direct');
    expect(route('https://api.ffzyapi.com/list', true), 'auto');
    expect(route('https://cdn.example/file', false), 'system');
    expect(route('http://cdn.example/list', true), 'system');
    expect(library.net.canTestDirect('suoniapi.com'), isTrue);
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
    final draft = NetworkRuleDraft(library.net)..select('group:海报', 2);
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
      await expectLater(web.fetch(url, 8), throwsA(isA<SocketException>()));
      choice = 'PROXY 192.168.0.2:8080';
      await expectLater(web.fetch(url, 8), throwsA(isA<HttpException>()));
      choice = 'PROXY 127.0.0.2:8080';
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
      expect(sockets, ['127.0.0.1', '127.0.0.2']);
    });
  });

  test('BT 目录自动择优遇到映射的 Fake-IP，系统 DIRECT 仍核实 VPN', () async {
    const host = 'movies-api.accel.li';
    final sockets = <String>[], verified = <String>[];
    final choice = Completer<String>();
    var lookups = 0;
    final web = CatalogWeb(
      {'group:BT 目录': 1},
      'offline',
      lookup: (_) async {
        lookups++;
        return [InternetAddress('::ffff:198.18.0.5')];
      },
      systemProxy: (origin) {
        expect(origin, 'https://$host');
        return choice.future;
      },
      vpnRoutes: (address) async {
        verified.add(address.address);
        return true;
      },
    );
    addTearDown(web.dispose);
    await _offline(sockets, () async {
      // Hold the first system selection open so the second request samples direct.
      final first = expectLater(web.fetch(Uri.https(host, 'first'), 8), throwsA(isA<SocketException>()));
      final second = expectLater(web.fetch(Uri.https(host, 'second'), 8), throwsA(isA<SocketException>()));
      await Future<void>.delayed(Duration.zero);
      expect(lookups, 1);
      expect(sockets, isEmpty);
      choice.complete('DIRECT');
      await Future.wait([first, second]);
      expect(verified, ['198.18.0.5', '198.18.0.5']);
      expect(sockets, verified);
      expect(web.reading(host), contains('系统 VPN'));
    });
  });

  test('系统 DIRECT 不给普通 TCP 建连失败重复发起相同连接', () async {
    final sockets = <String>[];
    final choice = Completer<String>();
    final web = CatalogWeb(
      {'group:BT 目录': 1},
      'offline',
      lookup: (_) async => [InternetAddress('8.8.8.8')],
      systemProxy: (_) => choice.future,
      vpnRoutes: (_) async => fail('公网地址不应请求虚拟地址权限'),
    );
    addTearDown(web.dispose);
    await _offline(sockets, () async {
      Future<void> attempt(String path) =>
          expectLater(web.fetch(Uri.https('nnmclub.to', path), 8), throwsA(isA<SocketException>()));
      final first = attempt('system'), second = attempt('direct');
      await Future<void>.delayed(Duration.zero);
      expect(sockets, ['8.8.8.8']);
      choice.complete('DIRECT');
      await Future.wait([first, second]);
      expect(sockets, ['8.8.8.8', '8.8.8.8']);
    });
  });

  test('BT 目录混合虚拟双栈只允许复核一致且由 VPN 接管的 IPv4', () async {
    final sockets = <String>[], verified = <String>[];
    final v4 = InternetAddress('198.18.0.50'), ula = InternetAddress('fdfe:dcba:9876::9');
    final mixed = [ula, v4];
    var answers = mixed, a = [v4], active = true, confirms = 0;
    var proxy = 'DIRECT';
    final rules = <String, int>{};
    final web = CatalogWeb(
      rules,
      'offline',
      lookup: (_) async => answers,
      lookupIPv4: (host) async {
        expect(host, 'movies-api.accel.li');
        confirms++;
        return a;
      },
      systemProxy: (_) async => proxy,
      vpnRoutes: (address) async {
        verified.add(address.address);
        return active;
      },
    );
    addTearDown(web.dispose);
    final uri = Uri.https('movies-api.accel.li', 'api/v2/list_movies.json');
    Future<void> refused([Uri? target]) =>
        expectLater(web.fetch(target ?? uri, 8), throwsA(isA<HttpException>()));
    await _offline(sockets, () async {
      await expectLater(web.fetch(uri, 8), throwsA(isA<SocketException>()));
      expect(sockets, [v4.address]);
      active = false;
      await expectLater(
        web.fetch(uri, 8),
        throwsA(isA<HttpException>().having((e) => e.message, 'reason', contains('VPN'))),
      );
      active = true;
      for (final bad in [
        <InternetAddress>[],
        [InternetAddress('198.18.0.51')],
        [v4, ula],
        [InternetAddress('10.0.1.2')],
      ]) {
        a = bad;
        await refused();
      }
      a = [v4];
      final before = confirms;
      await refused(Uri.https('unlisted.example', 'directory'));
      await refused(Uri.https('image.tmdb.org', 'poster'));
      await refused(Uri.http(uri.host, 'directory'));
      rules['group:BT 目录'] = 2;
      await refused();
      rules.clear();
      proxy = 'PROXY 127.0.0.1:8080';
      await refused();
      proxy = 'DIRECT';
      for (final extra in ['10.0.0.4', '::ffff:127.0.0.1', 'fdfe:dcba:9876:1::1', 'fd00::1', '::1']) {
        for (var i = 0; i <= mixed.length; i++) {
          answers = [...mixed]..insert(i, InternetAddress(extra));
          await refused();
        }
      }
      expect(confirms, before);
      expect(verified, [v4.address, v4.address]);
      expect(sockets, [v4.address]);
    });
  });

  test('切换网络时放弃尚未确认的 BT 虚拟地址', () async {
    final sockets = <String>[];
    final v4 = InternetAddress('198.19.0.8');
    final checking = Completer<void>(), resume = Completer<List<InternetAddress>>();
    final web = CatalogWeb(
      {},
      'offline',
      lookup: (_) async => [v4, InternetAddress('fdfe:dcba:9876::123')],
      lookupIPv4: (_) {
        checking.complete();
        return resume.future;
      },
      systemProxy: (_) async => 'DIRECT',
      vpnRoutes: (_) async => fail('stale route'),
    );
    addTearDown(web.dispose);
    await _offline(sockets, () async {
      final result = expectLater(
        web.fetch(Uri.https('nnmclub.to', 'test'), 8),
        throwsA(isA<HttpException>()),
      );
      await checking.future;
      web.resetConnections();
      resume.complete([v4]);
      await result;
      expect(sockets, isEmpty);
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

  Future<_Library> openSettings(WidgetTester tester, _Profile profile, {double scale = 1}) async {
    final library = _Library(profile);
    addTearDown(library.dispose);
    await tester.binding.setSurfaceSize(const Size(340, 740));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        theme: magazineTheme(false),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(scale)),
          child: child!,
        ),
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
    return library;
  }

  Future<void> back(WidgetTester tester) async {
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
  }

  testWidgets('窄屏网络总览进入分组，改单站后保留草稿，统一保存', (tester) async {
    final profile = _Profile();
    final library = await openSettings(tester, profile);
    expect(find.text('跟随系统'), findsNWidgets(4));
    expect(find.byType(Switch), findsOneWidget);
    await tester.tap(find.text('全部自动择优'));
    await tester.pumpAndSettle();
    expect(find.textContaining('尚未保存'), findsOneWidget);
    expect(profile.networkRules, isEmpty);
    expect(profile.btNetwork.autoPlayback, isFalse);
    await tester.tap(find.text('普通片源'));
    await tester.pumpAndSettle();
    expect(find.textContaining('TLS 握手'), findsOneWidget);
    expect(find.text('api.ffzyapi.com'), findsOneWidget);
    expect(find.textContaining('已生效 · 跟随系统'), findsWidgets);
    await tester.tap(find.text('跟随分组').first);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('api.ffzyapi.com/2')));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('刷新读数'));
    await tester.pumpAndSettle();
    expect(find.text('清除 1 项单站设置'), findsOneWidget);
    await tester.tap(find.text('跟随系统'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    await back(tester);
    expect(find.text('1 项单站设置'), findsOneWidget);
    expect(profile.networkRules, isEmpty);
    await tester.tap(find.text('保存线路规则'));
    await tester.pumpAndSettle();
    expect(find.text('打开'), findsOneWidget);
    expect(profile.saves, 1);
    expect(library.net.mode('api.ffzyapi.com'), 'direct');
    expect(library.net.mode('www.mdzyapi.com'), 'auto');
    expect(library.net.mediaRoute('https://cdn.example/movie.m3u8', true), 'auto');
    expect(profile.btNetwork.autoPlayback, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('海报分组覆盖需确认，恢复线路后保留 BT 进阶开关，返回总览可弃稿', (tester) async {
    final profile = _Profile()
      ..networkRules.addAll({'image.tmdb.org': 2, 'group:海报': 1})
      ..btNetwork = const BtNetwork(autoPlayback: true);
    final library = await openSettings(tester, profile);
    Future<void> tap(String label) async {
      final item = find.text(label);
      await tester.ensureVisible(item);
      await tester.tap(item);
      await tester.pumpAndSettle();
    }

    await tap('海报');
    await tap('跟随系统');
    await tap('统一线路');
    await back(tester);
    await back(tester);
    expect(profile.saves, 0);
    expect(library.net.mode('image.tmdb.org'), 'direct');
    await tap('打开');
    await tap('BT 进阶设置');
    await tap('入站监听');
    await back(tester);
    expect(find.text('已开启 1 项'), findsOneWidget);
    await tap('恢复系统线路');
    await tap('恢复');
    await tap('保存线路规则');
    expect(profile.saves, 1);
    expect(profile.networkRules, isEmpty);
    expect(profile.btNetwork, const BtNetwork(listen: true));
  });

  testWidgets('大字模式能修改 HLS 与海报线路，单站可重新跟随分组', (tester) async {
    final profile = _Profile()..networkRules['image.tmdb.org'] = 2;
    final library = await openSettings(tester, profile, scale: 1.65);
    await tester.tap(find.text('普通 HLS 播放'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('${CatalogWeb.hlsRule}/1')));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.text('海报'), 160);
    await tester.pumpAndSettle();
    await tester.tap(find.text('海报'));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.text('image.tmdb.org'), 160);
    await tester.pumpAndSettle();
    await tester.tap(find.text('image.tmdb.org'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ListTile, '跟随分组'));
    await tester.pumpAndSettle();
    await tester.drag(find.byType(ListView), const Offset(0, 700));
    await tester.pumpAndSettle();
    await tester.tap(find.text('自动择优'));
    await tester.pumpAndSettle();
    await back(tester);
    await tester.tap(find.text('保存线路规则'));
    await tester.pumpAndSettle();
    expect(profile.networkRules, {CatalogWeb.hlsRule: 1, 'group:海报': 1});
    expect(library.net.mode('image.tmdb.org'), 'auto');
  });
}
