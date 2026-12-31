import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:togata/catalog/catalog.dart';
import 'package:togata/catalog/domain_rules.dart';
import 'package:togata/catalog/protection.dart';

const _header = 'tconst\taverageRating\tnumVotes\n';
const _series = 'CCEADE9413D9547F7FE929F0-101175';
Uint8List _gzip(String tsv) => Uint8List.fromList(gzip.encode(utf8.encode(tsv)));

Uint8List _snapshot({String first = '8.2'}) => _gzip(
  '$_header'
  'tt1000001\t$first\t5678\n'
  'tt1000003\t7.5\t120\n'
  'tt1000004\t6.4\t234\n'
  'tt9999999\t9.8\t200\n',
);

void main() {
  late Directory scratch, profile;
  late String content;
  late File cache;
  late ImdbRatings ratings;
  final film = Film(title: '远帆', year: 2020);

  setUp(() async {
    scratch = await Directory.systemTemp.createTemp('togata-imdb-');
    profile = await Directory(p.join(scratch.path, 'first')).create();
    content = p.join(scratch.path, 'catalog');
    final stations = await Directory(p.join(content, 'stations')).create(recursive: true);
    Future<File> write(String name, Object rows) =>
        File(p.join(stations.path, '$name.json')).writeAsString(jsonEncode(rows));
    await write('bt-features', [
      ['tt1000001', 'Sails', '远帆', 2020, 100, 1, 0],
      ['tt1000002', 'Twin', '同名', 2020, 90, 1, 0],
    ]);
    await write('bt-russia', [
      {'title': '同名', 'year': 2020, 'imdb': 'tt1000001', 'originalTitle': 'Sails'},
    ]);
    await write('movie-ids', [
      ['远帆', 2020, 'tt1000001'],
      ['Sails', 2020, 'tt1000001'],
      ['同名', 2020, 'tt1000001'],
      ['同名', 2020, 'tt1000002'],
      ['风吹过', 2020, 'tt1000004'],
    ]);
    await write('bt-series', [
      [_series, 'tt1000003', 2],
    ]);
    cache = File(p.join(profile.path, 'imdb-ratings.json'));
    ratings = ImdbRatings();
  });

  tearDown(() async {
    await scratch.delete(recursive: true);
  });

  test('后台和手动更新评分使用当前网络规则，禁止域名不查询代理、严格模式无代理不下载', () async {
    final blocked = <ProtectionEvent>[];
    final proxies = <String>[];
    final sent = <String>[];
    var policy = NetworkPolicy(NetworkProtection.strict, {'datasets.imdbws.com': DomainAction.block});
    final network = CatalogWeb(
      {},
      profile.path,
      policy: () => policy,
      onBlocked: blocked.add,
      systemProxy: (origin) async {
        proxies.add(origin);
        return 'DIRECT';
      },
      transport: (uri, direct, maxBytes) async {
        sent.add(uri.host);
        return (status: 200, bytes: _snapshot(), headers: <String, String>{});
      },
    );
    addTearDown(network.dispose);
    await ratings.open(content, profile.path, network: network);
    await ratings.onArrivals([Film(id: 'offline', title: '远帆', imdb: 'tt1000001')]);
    expect(blocked, contains(ProtectionEvent.blockedDomain));
    expect(proxies, isNot(contains('https://datasets.imdbws.com')));
    policy = NetworkPolicy.strict;
    await expectLater(ratings.refresh(), throwsA(isA<HttpException>()));
    expect(proxies, contains('https://datasets.imdbws.com'));
    expect(blocked, contains(ProtectionEvent.proxyRequired));
    expect(sent, isEmpty);
    expect(ratings.available, isFalse);
  });

  test('没有缓存或缓存损坏时，打开和查分均不联网，也不会自动创建评分文件', () async {
    var connections = 0;
    await HttpOverrides.runZoned(
      () async {
        expect(ratings.canUpdate, isFalse);
        await ratings.open(content, profile.path);
        expect(ratings.canUpdate, isTrue);
        expect(ratings.available, isFalse);
        expect(ratings.updated, isNull);
        expect(ratings.score(film), isNull);
        expect(await cache.exists(), isFalse);
        await cache.writeAsString('{"tt1000001":11.0}');
        await ratings.open(content, profile.path);
        expect(ratings.available, isFalse);
        expect(ratings.score(film), isNull);
      },
      createHttpClient: (_) {
        connections++;
        throw StateError('打开本地评分不应联网');
      },
    );
    expect(connections, 0);
  });

  test('导入后只保留片库编号，通知监听器，重载时恢复评分和更新时间', () async {
    await ratings.open(content, profile.path);
    var updates = 0;
    void listener() => updates++;
    ratings.addListener(listener);
    await ratings.importGzip(_snapshot());
    expect(updates, 1);
    expect(ratings.available, isTrue);
    expect(ratings.updated, isNotNull);
    expect(ratings.score(film), 8.2);
    expect(jsonDecode(await cache.readAsString()), {'tt1000001': 8.2, 'tt1000003': 7.5, 'tt1000004': 6.4});
    ratings.removeListener(listener);
    await ratings.importGzip(_snapshot(first: '9.0'));
    expect(updates, 1);
    expect(await profile.list().map((file) => file.path).toList(), [cache.path]);

    final reopened = ImdbRatings();
    await reopened.open(content, profile.path);
    expect(reopened.available, isTrue);
    expect(reopened.updated, await cache.lastModified());
    expect(reopened.score(film), 9.0);
    expect(reopened.score(Film(id: 'episode:$_series.episode1')), 7.5);
  });

  test('压缩损坏、评分越界或不完整时不覆盖旧缓存和内存，也不发变更通知', () async {
    await ratings.open(content, profile.path);
    await ratings.importGzip(_snapshot());
    final original = await cache.readAsBytes();
    final stamp = ratings.updated;
    var updates = 0;
    ratings.addListener(() => updates++);
    for (final data in [
      Uint8List.fromList([0, 1, 2, 3]),
      _gzip('wrong header\n'),
      _snapshot(first: 'NaN'),
      _snapshot(first: '10.1'),
      _snapshot(first: '0.9'),
      _gzip(
        '$_header'
        'tt1000001\t8.2\t450\n',
      ),
      _gzip(
        '$_header'
        'tt1000001\t8.2\t450\ntt1000001\t7.5\t350\n',
      ),
    ]) {
      await expectLater(ratings.importGzip(data), throwsA(isA<Exception>()));
      expect(ratings.score(film), 8.2);
      expect(ratings.updated, stamp);
      expect(await cache.readAsBytes(), orderedEquals(original));
    }
    expect(updates, 0);
  });

  test('显式编号优先，缺失编号只按明确的片名和年份匹配，私人片和重名不猜分', () async {
    await ratings.open(content, profile.path);
    await ratings.importGzip(_snapshot());
    expect(ratings.score(film.copyWith(imdb: 'tt1000004')), 6.4);
    expect(ratings.score(film.copyWith(imdb: 'tt1000002')), isNull);
    expect(ratings.score(film.copyWith(title: '新译名', originalTitle: 'Sails')), 8.2);
    expect(ratings.score(film.copyWith(year: 2021)), isNull);
    expect(ratings.score(film.copyWith(personal: true)), isNull);
    expect(ratings.score(film.copyWith(id: 'bt-film:no-id')), isNull);
    expect(ratings.score(film.copyWith(title: '同名')), isNull);
    expect(ratings.score(film.copyWith(originalTitle: '风吹过')), isNull);
    expect(ratings.score(film.copyWith(title: '风吹过')), 6.4);
    expect(ratings.score(Film(id: 'series:$_series')), 7.5);
    expect(ratings.score(Film(id: 'episode:$_series.episode1')), 7.5);
    expect(ratings.score(film.copyWith(id: 'episode:unknown.episode2')), isNull);
  });

  test('不同资料目录独立保存，切换到没有缓存的目录不继续显示上一份评分', () async {
    final second = await Directory(p.join(scratch.path, 'second')).create();
    await ratings.open(content, profile.path);
    await ratings.importGzip(_snapshot());
    final other = ImdbRatings();
    await other.open(content, second.path);
    expect(other.available, isFalse);
    await ratings.open(content, second.path);
    expect(ratings.score(film), isNull);
    expect(ratings.updated, isNull);
    await other.importGzip(_snapshot(first: '7.0'));
    await ratings.open(content, profile.path);
    expect(ratings.score(film), 8.2);
    expect(other.score(film), 7.0);
    await ratings.open(content, second.path);
    expect(ratings.score(film), 7.0);
  });

  test('自动更新只下载公共表，合并并发请求，同日新编号从压缩缓存补入，次日重试未出分影片', () async {
    final requests = <Uri>[];
    var nextDay = false;
    final data = utf8.encode(
      jsonEncode({
        'results': {
          'bindings': [
            for (final name in ['新片别名', 'A New Film'])
              {
                'name': {'value': name},
                'year': {'value': '2026'},
                'imdb': {'value': 'tt1000004'},
                'douban': {'value': '33114455'},
              },
            for (final id in ['tt1000001', 'tt1000004'])
              {
                'name': {'value': '多重同名'},
                'year': {'value': '2026'},
                'imdb': {'value': id},
              },
          ],
        },
      }),
    );
    ratings = ImdbRatings(
      fetch: (uri, limit) async {
        requests.add(uri);
        if (uri.host == 'query.wikidata.org') {
          if (nextDay) throw const SocketException('offline');
          return data;
        }
        if (!nextDay) return _snapshot();
        return _gzip(
          '$_header'
          'tt1000001\t8.4\t6000\n'
          'tt1000002\t7.3\t15\n'
          'tt1000003\t7.5\t120\n'
          'tt1000004\t6.4\t234\n',
        );
      },
    );
    await ratings.open(content, profile.path);
    final newFilm = Film(title: '片库内的名字', originalTitle: '测试片名 / A New Film', year: 2026);
    final delayed = Film(title: '暂缺分', imdb: 'tt1000002');
    final states = <bool>[];
    ratings.addListener(() => states.add(ratings.updating));
    await Future.wait([
      ratings.onArrivals([newFilm, delayed]),
      ratings.refresh(),
    ]);
    expect(states, [true, false]);
    expect(requests.map((u) => u.host).toSet(), {'datasets.imdbws.com', 'query.wikidata.org'});
    expect(requests.every((u) => !Uri.decodeFull(u.toString()).contains(newFilm.title)), isTrue);
    expect(ratings.score(newFilm), 6.4);
    expect(ratings.score(delayed), isNull);
    expect(ratings.score(Film(title: '新片别名', year: 2025)), isNull);
    expect(ratings.score(Film(title: '多重同名', year: 2026)), isNull);
    expect(ratings.score(Film(title: '不同名字', year: 2026, doubanId: '33114455')), 6.4);
    final direct = Film(title: '日内新增', imdb: 'tt9999999');
    expect(ratings.score(direct), isNull);
    await ratings.onArrivals([newFilm, direct]);
    expect(ratings.score(direct), 9.8);
    expect(requests, hasLength(2));
    await cache.setLastModified(DateTime.now().subtract(const Duration(days: 2)));
    await ratings.open(content, profile.path);
    expect(ratings.score(newFilm), 6.4);
    nextDay = true;
    await ratings.onArrivals([newFilm, delayed]);
    expect(requests, hasLength(4));
    expect(ratings.score(delayed), 7.3);
    expect(ratings.score(newFilm), 6.4);
    expect(ratings.score(film), 8.4);
  });

  test('停止上新后忽略迟到的下载，网络故障限频且保留旧分', () async {
    final pending = Completer<Uint8List>();
    var count = 0;
    ratings = ImdbRatings(
      fetch: (uri, limit) async {
        if (uri.host == 'query.wikidata.org') return utf8.encode('{}');
        if (++count == 1) return pending.future;
        throw const SocketException('offline');
      },
    );
    await ratings.open(content, profile.path);
    final task = ratings.onArrivals([film]);
    ratings.stopAutomatic();
    pending.complete(_snapshot());
    await task;
    expect(await cache.exists(), isFalse);
    await ratings.importGzip(_snapshot());
    await cache.setLastModified(DateTime.now().subtract(const Duration(days: 2)));
    await ratings.open(content, profile.path);
    await ratings.onArrivals([film]);
    await ratings.onArrivals([film]);
    expect(count, 2);
    expect(ratings.score(film), 8.2);
    expect(ratings.updating, isFalse);
  });

  test('豆瓣快照无须等待 IMDb 下载，拒绝同名混淆和异常值，两种评分分别多选、联合筛选与排序', () async {
    await File(p.join(content, 'stations', 'douban-scores.json')).writeAsString(
      jsonEncode([
        ['1234567', '远帆', 2020, 'tt1000001', 7.4],
        ['1234568', '风吹过', 2020, 'tt1000004', 9.0],
        ['1234569', '同名', 2020, '', 6.4],
        ['1234570', '同名', 2020, '', 8.8],
        ['1234571', '无效', 2020, '', 11],
      ]),
    );
    await ratings.open(content, profile.path);
    expect(ratings.doubanScore(film), 7.4);
    expect(ratings.doubanScore(film.copyWith(personal: true)), isNull);
    expect(ratings.doubanScore(film.copyWith(title: '同名')), isNull);
    expect(ratings.doubanScore(film.copyWith(title: '无效')), isNull);
    expect(ratings.doubanScore(film.copyWith(year: 2025)), isNull);
    expect(ratings.doubanScore(film.copyWith(doubanId: '1234568', doubanScore: 7.5)), isNull);
    final other = film.copyWith(title: '风吹过');
    final unknown = Film(title: '未评分');
    expect(CatalogSort.douban.order([unknown, film, other], qualityOf: (_) => 0, ratings: ratings), [
      other,
      film,
      unknown,
    ]);
    await ratings.importGzip(_snapshot());
    final matches = const CatalogFilter(
      doubanRatings: {'7–8 分', '9 分及以上'},
      ratings: {'8–9 分'},
    ).metadataPredicate(ratings);
    expect([unknown, film, other].where(matches), [film]);
    final onlyDouban = const BtFilter(doubanRatings: {'9 分及以上'}).metadataPredicate(ratings);
    expect([unknown, film, other].where(onlyDouban), [other]);
  });

  test('豆瓣补充表按季独立匹配，IMDb 离线仍可用，拒绝重名、无票及截断数据', () async {
    await File(p.join(content, 'stations', 'douban-ids.json')).writeAsString(
      jsonEncode([
        ['1292052', 'tt1000001'],
      ]),
    );
    await File(p.join(content, 'series.json')).writeAsString(
      jsonEncode([
        for (final title in ['远航 第一季', '远航 第二季', '无法区分', '缺少票数']) {'title': title, 'year': 2020},
      ]),
    );
    var damaged = false;
    ratings = ImdbRatings(
      fetch: (uri, limit) async {
        if (uri.host != 'raw.githubusercontent.com') throw const SocketException('offline');
        final json = jsonEncode([
          for (final (id, title, value, count) in [
            (1292052, '另一译名', 8.7, 123),
            (1292053, '远航 第一季', 9.1, 76),
            (1292054, '远航 第二季', 8.4, 120),
            (1292055, '无法区分', 7.0, 99),
            (1292056, '无法区分', 6.3, 40),
            (1292057, '缺少票数', 9.9, 0),
          ])
            {
              'title': title,
              'year': 2020,
              'score': value,
              'votes': count,
              'aliases': ['Season } " { 1'],
              'doubanUrl': 'https://movie.douban.com/subject/$id/',
            },
        ]);
        return utf8.encode(damaged ? json.substring(0, json.length - 1) : json);
      },
    );
    await ratings.open(content, profile.path);
    await ratings.onArrivals([film]);
    expect(ratings.available, isFalse);
    expect(ratings.doubanScore(film), 8.7);
    Film show(String title) => Film(id: 'series:$_series', title: title, year: 2020);
    expect(ratings.doubanScore(show('远航第一季')), 9.1);
    expect(ratings.doubanScore(show('远航 第二季')), 8.4);
    expect(ratings.doubanScore(show('远航 第二季 · 第2集').copyWith(id: 'episode:$_series.abc')), 8.4);
    expect(ratings.doubanScore(show('无法区分')), isNull);
    expect(ratings.doubanScore(show('缺少票数')), isNull);
    expect(ratings.doubanScore(Film(title: '远航 第一季', year: 2020)), isNull);
    final file = File(p.join(profile.path, 'douban-catalog.json'));
    final stamp = await file.lastModified();
    damaged = true;
    await expectLater(ratings.refresh(), throwsA(isA<HttpException>()));
    expect(await file.lastModified(), stamp);
    await ratings.open(content, profile.path);
    expect(ratings.doubanScore(show('远航 第二季')), 8.4);
  });
}
