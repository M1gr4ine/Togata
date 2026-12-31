import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:togata/catalog/catalog.dart';
import 'package:togata/catalog/protection.dart';
import 'package:togata/environment.dart';
import 'package:togata/mobile/library.dart';
import 'package:togata/mobile/quality.dart';
import 'package:togata/mobile/sources.dart';
import 'package:togata/profile.dart';

void main() {
  final root = p.absolute('content');
  const api = 'https://sources.example.org/new/api.php/provide/vod?lang=zh';
  const imported = {
    'api': api,
    'name': '非凡资源',
    'type': 1,
    'kind': 'vod',
    'recommended': true,
    'bundled': true,
    'featureOnly': true,
    'mode': 'direct',
    'basicProtection': false,
    'headers': {'Authorization': 'ignored'},
  };
  test('导入只记录安全拒绝，跳过重复项和不支持的类型时不记拦截', () {
    final data = jsonEncode([
      imported,
      imported,
      {'name': '非普通来源', 'type': 3, 'api': 'https://other.example.org/api'},
      {'name': '私网', 'api': 'https://127.0.0.1/list'},
      {'name': '含密钥参数', 'api': 'https://media.example.org/list?token=sample'},
      {'name': '脚本', 'api': 'https://media.example.org/a.js'},
    ]);
    for (final mobile in [false, true]) {
      var refused = 0;
      final valid = mobile
          ? mobileSourceRules(data, onUnsafe: () => refused++)
          : importRules(data, onUnsafe: () => refused++);
      expect(valid.single.url, api);
      expect(refused, 3);
    }
  });

  final rows = [
    null,
    {'name': '脚本', 'url': 'https://example.org/loader%2eJs/'},
    {'name': '插件', 'url': 'https://example.org/x.jar?foo=1'},
    {'name': '类型', 'url': api, 'kind': 'script'},
    {'name': '插件类型', 'url': api, 'type': 3},
    {'name': '密钥', 'api': 'https://sources.example.org/api?access%5FToken=example'},
    {'name': '旧版', 'api': 'https://localhost/api'},
    {'name': '内网', 'api': 'https://10.0.0.1/api'},
    {'name': '端口', 'api': 'https://sources.example.org:8080/api'},
    {'name': '歧义', 'api': 'https://@sources.example.org/api'},
    {'name': '异常编码', 'api': 'https://sources.example.org/api?lang=%FF'},
    {'name': '电影\u202e站', 'api': api},
    imported,
    {'name': '重复', 'url': api},
  ];

  test('导入混合配置逐站检查，名称和可选字段不授予内置身份或改写网络设置', () {
    final input = jsonEncode({'sites': rows});
    for (final parse in [importRules, mobileSourceRules]) {
      final rule = parse(input).single;
      expect(rule.name, imported['name']);
      expect(rule.url, api);
      expect(rule.recommended, isFalse);
      expect(rule.featureOnly, isTrue);
      expect(
        rule.toJson().keys,
        unorderedEquals(['url', 'name', 'recommended', 'featureOnly', 'directoryOnly']),
      );
    }
  });

  test('升级后受限的旧片源仅留在原设备，反复保存、迁移都不会重新启用', () async {
    final folder = await Directory.systemTemp.createTemp('togata-inactive-sources-');
    addTearDown(() => folder.delete(recursive: true));
    final paths = Paths(Directory.current.path, folder.path);
    const restricted = 'https://sources.example.org/api?key=example';
    final file = File(paths.library);
    await file.writeAsString(jsonEncode({
      'custom': [
        {'name': '旧配置', 'url': restricted, 'featureOnly': true, 'headers': {'extra': 'unused'}},
        {'name': '新配置', 'url': api},
      ],
      'selectedSites': [stableId(restricted), restricted, stableId(api)],
    }));
    for (var i = 0; i < 2; i++) {
      final current = Profile.read(paths);
      expect(current.custom.single.url, api);
      expect(current.enabled, {stableId(api)});
      expect(jsonEncode(current.toJson()), isNot(contains(restricted)));
      await current.save();
      final dormant = (jsonDecode(await file.readAsString())['disabledCustom'] as List).single;
      expect(dormant['url'], restricted);
      expect(dormant['featureOnly'], isTrue);
      expect(dormant, isNot(contains('headers')));
    }
    final next = await Directory(p.join(folder.path, 'next')).create();
    final migrated = Profile(Paths(Directory.current.path, next.path));
    await migrated.importSettings(Profile.read(paths));
    expect(await File(migrated.paths.library).readAsString(), isNot(contains(restricted)));
  });

  test('本机资料恢复和迁移只启用安全站点，保留桌面只查目录的限制', () async {
    final folder = await Directory.systemTemp.createTemp('togata-custom-sources-');
    addTearDown(() => folder.delete(recursive: true));
    final paths = Paths(Directory.current.path, folder.path);
    const directory = 'https://index.example.org/api';
    await File(paths.library).writeAsString(
      jsonEncode({
        'custom': [
          ...rows,
          {'name': '目录', 'url': directory, 'directoryOnly': true},
        ],
        'selectedSites': [api, directory, 'https://10.0.0.1/api'],
      }),
    );
    final catalog = await Catalog.open(root);
    final old = Profile.read(paths)..bind(catalog);
    final next = await Directory(p.join(folder.path, 'next')).create();
    final current = Profile(Paths(Directory.current.path, next.path));
    await current.importSettings(old);
    final mobile = await MobileLibrary.open(root, next.path);
    addTearDown(mobile.shutdown);
    final restored = mobile.profile;
    expect(restored.custom.map((rule) => rule.url), [api, directory]);
    expect(restored.custom.last.directoryOnly, isTrue);
    expect(restored.enabled, {stableId(api), stableId(directory)});
    expect(restored.basicProtection, isTrue);
    expect(restored.networkRules, isEmpty);

    final movie = Film(id: 'movie', title: '样片', origin: 'Community');
    final source = MovieSource(
      url: 'https://video.example.org/movie.mp4',
      provider: restored.custom.first.id,
      verified: true,
      measured: true,
      width: 1920,
      height: 1080,
    );
    expect(allowsWarmup(mobile, movie, source), isFalse);
    restored.networkPolicy = NetworkPolicy.custom;
    expect(allowsWarmup(mobile, movie, source), isTrue);
    expect(allowsWarmup(mobile, movie, source.copyWith(url: 'https://10.0.0.1/movie.mp4')), isFalse);
    expect(allowsWarmup(mobile, movie, source.copyWith(url: 'https://video.example.org/plugin.js')), isFalse);
  });

  test('同名自定义源按实际地址走系统，海报与播放候选在发出请求前过滤', () async {
    final rule = importRules(jsonEncode([imported])).single;
    final requests = <Uri>[];
    final probes = <String>[];
    final web = CatalogWeb(
      {'group:普通片源': 2, 'group:海报': 2, 'sources.example.org': 2},
      '',
      diskBytes: 0,
      transport: (uri, direct, _) async {
        requests.add(uri);
        expect(direct, isFalse);
        if (uri.path.endsWith('.jpg')) {
          return (status: 302, headers: {'location': 'https://127.0.0.1/poster.jpg'}, bytes: Uint8List(0));
        }
        return (
          status: 200,
          headers: <String, String>{},
          bytes: Uint8List.fromList(
            utf8.encode(
              jsonEncode({
                'code': 1,
                'list': [
                  for (final (id, poster) in [
                    '/new/p.jpg',
                    '//@images.example.org/p.jpg',
                    'http://images.example.org/p.jpg',
                  ].indexed)
                    {
                      'vod_id': id + 1,
                      'vod_name': '晴空海岸',
                      'vod_year': 2024,
                      'vod_duration': '100分钟',
                      'vod_pic': poster,
                      'vod_play_url': [
                        'https://127.0.0.1/bad.mp4',
                        'https://example.org/plugin.js',
                        'https://video.example.org:9090/bad.m3u8',
                        'https://video.example.org/$id.m3u8?sign=example',
                      ].join(r'$$$'),
                    },
                ],
              }),
            ),
          ),
        );
      },
    );
    addTearDown(web.dispose);
    expect(CatalogWeb.canTunnelFakeIp(Uri.parse(api), '127.0.0.1', [InternetAddress('198.18.0.1')]), isFalse);
    final catalog = await Catalog.open(
      root,
      fetch: web.fetch,
      probe: (source, _) async {
        probes.add(source.url);
        expect(web.mediaMode(source), 'system');
        return source.copyWith(width: 1920, height: 1080, measured: true, durationSeconds: 6000);
      },
    );
    final events = await catalog.searchOnline('晴空海岸', enabled: {rule.id}, custom: [rule]).toList();
    expect(requests.single.host, 'sources.example.org');
    expect(requests.single.queryParameters['lang'], 'zh');
    expect(
      probes,
      unorderedEquals([for (var i = 0; i < 3; i++) 'https://video.example.org/$i.m3u8?sign=example']),
    );
    final posters = events.map((event) => event.film).nonNulls.map((film) => film.poster);
    const expected = 'https://sources.example.org/new/p.jpg';
    expect(posters, unorderedEquals([expected, '', '']));
    await expectLater(web.cover(expected), throwsA(isA<HttpException>()));
    expect(requests.map((uri) => uri.host), ['sources.example.org', 'sources.example.org']);

    final movie = events.map((event) => event.film).nonNulls.first;
    final valid = movie.sources.single;
    final cached = movie.copyWith(
      indexed: true,
      sources: [
        valid.copyWith(url: 'https://video.example.org/plugin.js'),
        valid,
      ],
    );
    final results = await catalog.resolve(cached, enabled: {rule.id}, custom: [rule]).toList();
    expect(results.map((event) => event.film).nonNulls.single.sources.single.url, valid.url);
    expect(probes, hasLength(3));
  });
}
