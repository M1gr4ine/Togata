import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:togata/catalog/catalog.dart';

Uint8List _json(Object value) => Uint8List.fromList(utf8.encode(jsonEncode(value)));

Map<String, Object> _movie(
  int id,
  String title, {
  String director = '',
  String poster = '',
  String provider = 'one',
}) => {
  'vod_id': id,
  'vod_name': title,
  'vod_year': '2025',
  'vod_time': '2025-12-01 10:00:00',
  'type_name': '剧情片',
  'vod_class': '剧情',
  'vod_duration': '120分钟',
  'vod_director': director,
  'vod_pic': poster,
  'vod_play_from': '线路',
  'vod_play_url': '正片\$https://media.example.org/$provider/$id.mp4?secret=private-playback-token',
};

class _MockSites {
  final requests = <Uri>[];
  final pages = <String, List<Map<String, Object>>>{};
  final following = <int, List<Map<String, Object>>>{};
  final failing = <String>{};
  Completer<void>? hold;
  Completer<void>? started;

  Future<Uint8List> fetch(Uri uri, int maxBytes) async {
    requests.add(uri);
    final entered = started;
    if (entered != null && !entered.isCompleted) entered.complete();
    final gate = hold;
    if (gate != null) await gate.future;
    if (failing.contains(uri.host)) throw const SocketException('mock offline');
    final page = int.parse(uri.queryParameters['pg'] ?? '1');
    final rows = (page == 1 ? pages[uri.host] : following[page]) ?? [];
    final ids = uri.queryParameters['ids'];
    final selected = ids == null ? rows : rows.where((row) => ids.split(',').contains('${row['vod_id']}'));
    return _json({
      'code': 1,
      'page': page,
      'pagecount': following.length + 1,
      'total': rows.length,
      'class': [
        {'type_id': 1, 'type_name': '剧情片'},
      ],
      'list': selected.toList(),
    });
  }
}

void main() {
  final root = p.absolute(p.join('.', 'content'));
  const one = SourceRule(name: '测试站一', url: 'https://one.example.org/api?token=private-api-token');
  const two = SourceRule(name: '测试站二', url: 'https://two.example.org/api');
  late Directory directory;
  late _MockSites sites;
  final opened = <Catalog>[];

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('togata-arrivals-test-');
    sites = _MockSites();
  });

  tearDown(() async {
    for (final catalog in opened) {
      catalog.arrivals.dispose();
    }
    opened.clear();
    if (await directory.exists()) await directory.delete(recursive: true);
  });

  Future<Catalog> open() async {
    final catalog = await Catalog.open(
      root,
      fetch: sites.fetch,
      probe: (route, _) async => route.copyWith(width: 1920, height: 1080, measured: true),
    );
    opened.add(catalog);
    return catalog;
  }

  Future<void> configure(Catalog catalog, Set<String> enabled, {void Function()? changed}) =>
      catalog.arrivals.configure(
        enabled: enabled,
        custom: [one, two],
        cacheDirectory: directory.path,
        onChanged: changed ?? () {},
      );

  test('启用的站点上新会合并并进入片库和搜索，画质保持未核验', () async {
    sites.pages['one.example.org'] = [_movie(101, '星海迁徙计划', director: '海平', provider: 'one')];
    sites.pages['two.example.org'] = [
      _movie(201, '星海迁徙计划', poster: 'https://images.example.org/film.jpg', provider: 'two'),
      _movie(202, '晴空岸线来信', provider: 'two'),
    ];
    final catalog = await open();
    var notifications = 0;
    await configure(catalog, {one.id, two.id}, changed: () => notifications++);

    expect(sites.requests.map((uri) => uri.host).toSet(), {'one.example.org', 'two.example.org'});
    expect(
      sites.requests
          .where((uri) => uri.host == 'one.example.org')
          .every((uri) => uri.queryParameters['token'] == 'private-api-token'),
      isTrue,
    );
    expect(notifications, greaterThan(0));
    final arrivals = catalog.arrivals.films;
    expect(arrivals.where((film) => film.title == '星海迁徙计划'), hasLength(1));
    expect(arrivals.where((film) => film.title == '晴空岸线来信'), hasLength(1));
    final merged = arrivals.singleWhere((film) => film.title == '星海迁徙计划');
    expect(merged.director, '海平');
    expect(merged.poster, 'https://images.example.org/film.jpg');
    expect(merged.indexed, isTrue);
    expect(merged.sources, isEmpty);
    expect(catalog.grades(merged, enabled: {one.id, two.id}), isEmpty);
    expect(catalog.routes(merged, enabled: {one.id, two.id}), isEmpty);
    expect(
      catalog
          .browse(
            filter: const CatalogFilter(scope: '全部'),
            enabled: {one.id, two.id},
          )
          .where((film) => film.title == '星海迁徙计划'),
      hasLength(1),
    );
    expect(
      catalog
          .browse(
            filter: const CatalogFilter(scope: '最近上新'),
            enabled: {one.id, two.id},
          )
          .map((film) => film.title),
      contains('晴空岸线来信'),
    );
    expect(
      catalog.search('星海迁徙计划', enabled: {one.id, two.id}).where((film) => film.title == '星海迁徙计划'),
      hasLength(1),
    );
  });

  test('上新海报只接受已启用片源对应的图片站，切换片源后重新校验', () async {
    const path = '/upload/vod/20261227-1/0123456789abcdef0123456789abcdef';
    const poster = 'https://www.mdzypic.com$path.webp';
    final catalog = await open();
    final source = catalog.rules.singleWhere((rule) => Uri.parse(rule.url).host == 'www.mdzyapi.com');
    sites.pages['www.mdzyapi.com'] = [
      _movie(301, '冬日公路', poster: poster),
      _movie(302, '春日公路', poster: 'https://web.feifeiacc.vip$path.jpg'),
    ];
    await configure(catalog, {source.id});
    final films = catalog.arrivals.films;
    expect(films.singleWhere((f) => f.title == '冬日公路').poster, poster);
    expect(films.singleWhere((f) => f.title == '春日公路').poster, isEmpty);
    expect(catalog.allowsCover(poster, enabled: {source.id}), isTrue);
    expect(catalog.allowsCover(poster, enabled: {}), isFalse);
  });

  test('缓存保留影片元数据，不保存媒体地址或片源鉴权参数，离线仍可浏览', () async {
    sites.pages['one.example.org'] = [_movie(301, '雾港最后一班船', director: '林港')];
    final first = await open();
    await configure(first, {one.id});
    expect(first.arrivals.films.map((film) => film.title), contains('雾港最后一班船'));
    first.arrivals.dispose();

    final files = await directory.list(recursive: true).where((entity) => entity is File).toList();
    expect(files, isNotEmpty);
    for (final file in files.cast<File>()) {
      final text = utf8.decode(await file.readAsBytes(), allowMalformed: true);
      expect(text, isNot(contains('private-api-token')));
      expect(text, isNot(contains('private-playback-token')));
      expect(text, isNot(contains('https://media.example.org')));
    }

    sites.failing.add('one.example.org');
    final restored = await open();
    await configure(restored, {one.id});
    expect(restored.arrivals.films.map((film) => film.title), contains('雾港最后一班船'));
    final restoredFilm = restored.arrivals.films.singleWhere((film) => film.title == '雾港最后一班船');
    expect(restoredFilm.director, '林港');
    expect(restoredFilm.indexed, isTrue);
    expect(restored.routes(restoredFilm, enabled: {one.id}), isEmpty);
  });

  test('增量刷新保留旧条目，站点失败不清空，禁用后移除其条目', () async {
    sites.pages['one.example.org'] = [_movie(401, '山谷里的夏夜')];
    sites.pages['two.example.org'] = [_movie(501, '潮汐信使', provider: 'two')];
    final catalog = await open();
    await configure(catalog, {one.id, two.id});
    sites.pages['one.example.org'] = [_movie(402, '雨后的河岸')];
    sites.failing.add('two.example.org');
    await catalog.arrivals.refresh();
    expect(catalog.arrivals.films.map((film) => film.title), containsAll(['山谷里的夏夜', '雨后的河岸', '潮汐信使']));

    await configure(catalog, {one.id});
    expect(catalog.arrivals.films.map((film) => film.title), containsAll(['山谷里的夏夜', '雨后的河岸']));
    expect(catalog.arrivals.films.map((film) => film.title), isNot(contains('潮汐信使')));
    await configure(catalog, {});
    expect(catalog.arrivals.films, isEmpty);
  });

  test('关闭片源后旧请求返回不会重新加入片库', () async {
    final catalog = await open();
    await configure(catalog, {});
    sites.pages['one.example.org'] = [_movie(601, '归航的候鸟')];
    sites.started = Completer<void>();
    sites.hold = Completer<void>();
    final pending = configure(catalog, {one.id});
    await sites.started!.future.timeout(const Duration(seconds: 3));
    final disabled = configure(catalog, {});
    sites.hold!.complete();
    await Future.wait([pending, disabled]);
    expect(catalog.arrivals.films, isEmpty);
    expect(catalog.search('归航的候鸟', enabled: {}), isEmpty);
  });

  test('跨页取新片，按站点时间排序，跳过剧集与付费内容，重复检查只看第一页', () async {
    final catalog = await open();
    sites.pages['one.example.org'] = [
      {..._movie(700, '连载节目'), 'type_name': '电视剧'},
      {..._movie(701, '需要购买'), 'vod_points_play': 10},
      {..._movie(702, '短短一幕'), 'vod_duration': '9分钟'},
    ];
    sites.following[2] = [_movie(703, '银砂落在窗台')];
    sites.following[3] = [
      {..._movie(704, '浪潮归途'), 'vod_time': '2025-12-03 12:00:00'},
      {..._movie(705, '浪潮归途'), 'vod_year': 2001, 'vod_time': '2025-12-02 12:00:00'},
    ];
    await configure(catalog, {one.id});
    expect(catalog.arrivals.films.map((f) => (f.title, f.year)), [
      ('浪潮归途', 2025),
      ('浪潮归途', 2001),
      ('银砂落在窗台', 2025),
    ]);
    expect(sites.requests.map((r) => r.queryParameters['pg']), ['1', '2', '3']);
    expect(sites.requests.every((r) => !r.queryParameters.containsKey('wd')), isTrue);
    sites.requests.clear();
    await catalog.arrivals.refresh();
    expect(sites.requests.single.queryParameters['pg'], '1');
    expect(catalog.arrivals.films, hasLength(3));
  });

  test('无普通站点时不请求，重复配置和并发刷新不会重复发请求', () async {
    final catalog = await open();
    await configure(catalog, {});
    expect(sites.requests, isEmpty);
    sites.pages['one.example.org'] = [_movie(810, '远山之约')];
    await configure(catalog, {one.id});
    await configure(catalog, {one.id});
    expect(sites.requests, hasLength(1));
    await Future.wait([catalog.arrivals.refresh(), catalog.arrivals.refresh()]);
    expect(sites.requests, hasLength(2));
    expect(
      catalog.browse(
        filter: const CatalogFilter(scope: '最近上新'),
        enabled: {two.id},
      ),
      isEmpty,
    );
    expect(catalog.search('远山之约', enabled: {}), isEmpty);
  });

  test('编目站的新条目可按资源站编号查找线路', () async {
    final catalog = await open();
    final sony = catalog.rules.singleWhere((source) => source.name == '索尼资源');
    expect(sony.directoryOnly, isTrue);
    sites.pages['suoniapi.com'] = [_movie(991301, '一只蓝鲸逃离海面', provider: 'sony')];
    await configure(catalog, {sony.id});
    final film = catalog.arrivals.films.singleWhere((film) => film.title == '一只蓝鲸逃离海面');
    expect(film.indexed, isTrue);
    sites.requests.clear();
    final results = await catalog.resolve(film, enabled: {sony.id}).toList();
    final found = results.where((event) => event.film != null).toList();
    expect(found, hasLength(1));
    expect(found.single.film!.sources.single.verified, isTrue);
    expect(sites.requests, isNotEmpty);
    expect(
      sites.requests.any((uri) => uri.queryParameters['ids']?.split(',').contains('991301') == true),
      isTrue,
    );
    expect(sites.requests.every((uri) => !uri.queryParameters.containsKey('wd')), isTrue);
  });

  test('上新识别 IMDb 编号和豆瓣专用分，拒绝站内分或缺失编号，重启后保留', () async {
    sites.pages['one.example.org'] = [
      {
        ..._movie(301, '片源明确给分'),
        'vod_imdb_id': 'tt1234567',
        'vod_douban_id': 1292052,
        'vod_douban_score': '8.9',
        'vod_score': 9.9,
      },
      {
        ..._movie(302, '只有站内给分'),
        'vod_douban_id': '1234567',
        'vod_score': '9.5',
        'vod_imdb': 'https://bad.example.org/',
      },
      {..._movie(303, '缺失豆瓣编号'), 'vod_douban_score': 7.6},
      {..._movie(304, '无效豆瓣分值'), 'vod_douban_id': 1234590, 'vod_douban_score': '0.0'},
    ];
    for (var round = 0; round < 2; round++) {
      final catalog = await open();
      await configure(catalog, {one.id});
      final films = catalog.arrivals.films;
      expect(films, hasLength(4));
      expect(films.first.imdb, 'tt1234567');
      expect(films.first.doubanId, '1292052');
      expect(catalog.ratings.doubanScore(films.first), 8.9);
      expect(films.skip(1).every((f) => f.doubanScore == null && f.imdb.isEmpty), isTrue);
      catalog.arrivals.dispose();
      sites.failing.add('one.example.org');
    }
  });
}
