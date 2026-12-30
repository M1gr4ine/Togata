import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:togata/catalog/catalog.dart';
import 'package:togata/ui/library_movies.dart';

Uint8List _json(Object value) => Uint8List.fromList(utf8.encode(jsonEncode(value)));

void main() {
  final root = p.absolute(p.join('.', 'content'));
  test('异名搜索发站内编号，合卡后两个站点仍各自核验对应正片', () async {
    final requests = <String>[];
    var selected = '';
    final catalog = await Catalog.load(
      root,
      fetch: (uri, _) async {
        final id = uri.queryParameters['ids']!;
        requests.add(id);
        final (title, year) = switch (id) {
          '126450' => ('链锯人剧场版：蕾塞篇', 2025),
          '121763' => ('逆岭', 2024),
          '86655' => ('叛军岭', 2024),
          _ => throw StateError(id),
        };
        return _json({
          'code': 1,
          'list': [
            {
              'vod_id': id,
              'vod_name': title,
              'vod_year': year,
              if (selected.isNotEmpty && title != selected) ...{
                'vod_original_title': selected,
                'vod_imdb_id': 'tt0000001',
              },
              'vod_play_url': 'https://example.org/$id.mp4',
            },
          ],
        });
      },
      probe: (source, _) async => source.copyWith(width: 1920, height: 1080, measured: true),
    );
    final bt = await catalog.loadBt();
    final enabled = catalog.rules
        .where((rule) => ['索尼资源', '闪电资源'].contains(rule.name))
        .map((rule) => rule.id)
        .toSet();
    final found = await catalog.searchOnline('Chenso Man 2025', enabled: enabled).toList();
    expect(found.map((event) => event.film).nonNulls.single.title, '链锯人剧场版：蕾塞篇');
    expect(requests, ['126450']);
    requests.clear();
    const query = 'tt11301886';
    final cards = LibraryMovies.combine(
      catalog.search(query, enabled: enabled),
      bt,
      bt.browse(const BtFilter(query: query)),
      query: query,
      grades: verifiedGrades,
    );
    expect(cards.titleAt(0)!.imdb, query);
    final updates = await catalog.resolve(cards.single, enabled: enabled).toList();
    expect(requests, unorderedEquals(['121763', '86655']));
    expect(
      updates.map((event) => event.film).nonNulls.expand((f) => f.sources).map((route) => route.provider),
      unorderedEquals(enabled),
    );
    selected = cards.single.title;
    catalog.clearOnlineObservations();
    final checked = await catalog.resolve(cards.single, enabled: enabled).toList();
    final route = checked.map((event) => event.film).nonNulls.single.sources.single;
    expect(route.url, endsWith(selected == '逆岭' ? '/121763.mp4' : '/86655.mp4'));
  });

  test('站点先回八部近似片名时，精确片名仍优先核验', () async {
    const rule = SourceRule(name: '测试站', url: 'https://vod.example.org/api');
    final catalog = await Catalog.open(
      root,
      fetch: (uri, _) async => _json({
        'code': 1,
        'list': [
          for (final (id, suffix) in '甲乙丙丁戊己庚辛越'.split('').indexed)
            {
              'vod_id': id + 1,
              'vod_name': '星际穿$suffix',
              'vod_year': 2014,
              'vod_play_url': 'https://example.org/$id.mp4',
            },
        ],
      }),
      probe: (route, _) async => route.copyWith(width: 1920, height: 1080, measured: true),
    );
    final result = await catalog.searchOnline('星际穿越', enabled: {rule.id}, custom: [rule]).toList();
    final hits = result.map((e) => e.film).nonNulls;
    expect(hits, hasLength(8));
    expect(hits.map((film) => film.title), contains('星际穿越'));
  });

  test('MacCMS search and detail requests pass the real public URL guard', () async {
    final requests = <Uri>[];
    final web = CatalogWeb(
      {},
      '',
      diskBytes: 0,
      transport: (uri, direct, limit) async {
        requests.add(uri);
        expect(uri.hasFragment, isFalse);
        expect(uri.queryParameters['token'], 'example');
        final detail = uri.queryParameters['ac'] == 'detail';
        return (
          status: 200,
          headers: <String, String>{},
          bytes: _json({
            'code': 1,
            'list': [
              {
                'vod_id': 1,
                'vod_name': '小城之春',
                'vod_year': 1948,
                'vod_duration': '93分钟',
                if (detail) 'vod_play_url': 'https://media.example.org/film.mp4',
              },
            ],
          }),
        );
      },
    );
    addTearDown(web.dispose);
    const source = SourceRule(name: '测试片源', url: 'https://vod.example.org/api?token=example&ac=list#old');
    final catalog = await Catalog.open(
      root,
      fetch: web.fetch,
      probe: (source, _) async => source.copyWith(width: 1920, height: 1080, measured: true),
    );
    final updates = await catalog.searchOnline('小城之春 1948', enabled: {source.id}, custom: [source]).toList();
    expect(requests.map((uri) => uri.queryParameters['ac']), ['list', 'detail']);
    expect(updates.where((event) => event.film != null), hasLength(1));
    expect(updates.last.issue, isNull);
    expect(updates.last.valid, 1);
  });

  test(
    'catalog opens built-in titles before directory, then directory-only search uses indexed IDs',
    () async {
      final requests = <Uri>[];
      late final Catalog catalog;
      catalog = await Catalog.open(
        root,
        fetch: (uri, _) async {
          requests.add(uri);
          expect(catalog.sitesIndexed, isTrue);
          expect(uri.host, 'suoniapi.com');
          expect(uri.queryParameters['ids'], '136031');
          expect(uri.queryParameters.containsKey('wd'), isFalse);
          return _json({
            'code': 1,
            'list': [
              {
                'vod_id': 136031,
                'vod_name': '100升沙赫啤酒',
                'vod_year': 2024,
                'vod_duration': '120分钟',
                'vod_play_url': 'https://example.org/catalogue.webm',
              },
              {
                'vod_id': 136032,
                'vod_name': '100升沙赫啤酒',
                'vod_year': 2024,
                'vod_duration': '120分钟',
                'vod_play_url': 'https://example.org/recycled.webm',
              },
            ],
          });
        },
        probe: (source, _) async => source.copyWith(width: 1920, height: 1080, measured: true),
      );
      final sony = catalog.rules.singleWhere((rule) => rule.name == '索尼资源');
      final enabled = {sony.id};
      expect(catalog.sitesIndexed, isFalse);
      expect(catalog.featured, hasLength(1562));
      expect(catalog.search('星际穿越 2014').first.title, '星际穿越');
      expect(catalog.search('100升沙赫啤酒', enabled: enabled), isEmpty);
      expect(catalog.directoryCards(enabled: enabled), isEmpty);
      expect(requests, isEmpty);

      final ready = catalog.indexSites(enabled: enabled);
      final matches = await catalog.searchOnline('100升沙赫啤酒 2024', enabled: enabled).toList();
      await ready;
      expect(
        matches.where((event) => event.film != null).single.film!.sources.single.url,
        'https://example.org/catalogue.webm',
      );
      expect(catalog.directoryCards(enabled: enabled), hasLength(4752));
      expect(catalog.search('100升沙赫啤酒 2024', enabled: enabled).first.title, '100升沙赫啤酒');
      expect(requests, hasLength(1));
      await catalog.prepareDirectory(null);
      expect(catalog.directoryCards(), hasLength(10180));
      expect(catalog.directoryCards(enabled: enabled), hasLength(4752));
    },
  );

  test('MacCMS signed direct movie is verified as a file and carries no cache-relay URL', () async {
    const source = SourceRule(name: '测试片源', url: 'https://vod.example.org/feed');
    const direct = 'https://media.example.org/movie.mp4?sign=a%2f123&auth=1\$2';
    final probes = <String>[];
    final catalog = await Catalog.open(
      root,
      fetch: (uri, _) async {
        expect(uri.queryParameters['wd'], '小城之春');
        return _json({
          'code': 1,
          'list': [
            {
              'vod_id': 1,
              'vod_name': '小城之春',
              'vod_year': 1948,
              'vod_duration': '93分钟',
              'vod_play_url': direct,
            },
          ],
        });
      },
      probe: (route, target) async {
        expect(route.hls, isFalse);
        probes.add(route.url);
        expect(target, 1080);
        return route.copyWith(width: 1920, height: 804, measured: true, durationSeconds: 5578);
      },
    );
    final enabled = {source.id};
    final updates = await catalog
        .searchOnline('小城之春 1948', enabled: enabled, custom: [source], targetHeight: 1080)
        .toList();
    final movie = updates.where((event) => event.film != null).single.film!;
    final route = catalog.routes(movie, enabled: enabled, preferredTier: 1080, locked: true).single;
    expect(probes, [direct]);
    expect(route.url, direct);
    expect(route.hls, isFalse);
    expect(route.targetHeight, 0);
    expect(route.verified, isTrue);
    expect(updates.last.valid, 1);
    expect(catalog.sitesIndexed, isFalse);
  });
}
