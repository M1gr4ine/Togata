import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:togata_next/catalog/catalog.dart';

Uint8List _json(Object value) => Uint8List.fromList(utf8.encode(jsonEncode(value)));

void main() {
  final root = p.absolute(p.join('..', 'content'));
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
    final updates = await catalog
        .searchOnline('小城之春 1948', enabled: {source.id}, custom: [source], useArchive: false)
        .toList();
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
      expect(catalog.spotlight, hasLength(18));
      expect(catalog.featured, hasLength(1562));
      expect(catalog.search('星际穿越 2014').first.title, '星际穿越');
      expect(catalog.search('100升沙赫啤酒', enabled: enabled), isEmpty);
      expect(catalog.directoryCards(enabled: enabled), isEmpty);
      expect(requests, isEmpty);

      final ready = catalog.indexSites(enabled: enabled);
      final matches = await catalog
          .searchOnline('100升沙赫啤酒 2024', enabled: enabled, useArchive: false)
          .toList();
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

  test(
    'Archive-only selection resolves public MP4 and disabling Archive removes saved lines and evidence',
    () async {
      final requests = <Uri>[];
      final probed = <MovieSource>[];
      const title = 'Sherlock Jr';
      const id = 'fixture-public-film';
      const license = 'https://creativecommons.org/publicdomain/mark/1.0/';
      final catalog = await Catalog.open(
        root,
        fetch: (uri, _) async {
          requests.add(uri);
          expect(uri.host, 'archive.org');
          if (uri.path == '/advancedsearch.php') {
            expect(uri.queryParameters['q'], contains('sherlock jr'));
            return _json({
              'response': {
                'docs': [
                  {'identifier': id, 'title': title, 'year': 1924, 'licenseurl': license},
                  {
                    'identifier': 'unlicensed',
                    'title': title,
                    'year': 1924,
                    'licenseurl': 'https://example.org/copyright',
                  },
                ],
              },
            });
          }
          expect(uri.path, '/metadata/$id');
          return _json({
            'metadata': {
              'identifier': id,
              'title': title,
              'year': 1924,
              'mediatype': 'movies',
              'collection': ['feature_films'],
              'licenseurl': license,
            },
            'files': [
              {'name': 'Film HD.mp4', 'size': 10000000, 'length': 2680, 'height': 1080, 'format': 'h.264'},
              {'name': 'sample.mp4', 'size': 1000000, 'length': 2680, 'height': 1080, 'format': 'h.264'},
            ],
          });
        },
        probe: (source, target) async {
          probed.add(source);
          expect(source.hls, isFalse);
          expect(source.provider, archiveProviderId);
          expect(target, 1080);
          return source.copyWith(width: 1440, height: 1080, measured: true);
        },
      );
      final seed = Film(
        id: 'feature:archive-test',
        title: '福尔摩斯二世',
        originalTitle: title,
        year: 1924,
        durationSeconds: 2674,
        indexed: true,
        origin: 'Community',
      );
      final unavailable = await catalog.resolve(seed, enabled: {}, targetHeight: 1080).toList();
      expect(unavailable, isEmpty);
      expect(
        await catalog
            .resolve(seed, enabled: {archiveProviderId}, useArchive: false, targetHeight: 1080)
            .toList(),
        isEmpty,
      );
      expect(requests, isEmpty);

      const enabled = {archiveProviderId};
      final result = await catalog.resolve(seed, enabled: enabled, targetHeight: 1080).toList();
      final resolved = result.where((event) => event.film != null).single.film!;
      final verified = resolved.sources.single;
      expect(verified.url, 'https://archive.org/download/$id/Film%20HD.mp4');
      expect(verified.verified, isTrue);
      expect(result.last.valid, 1);
      expect(probed, hasLength(1));
      expect(requests, hasLength(2));
      expect(catalog.sitesIndexed, isFalse);
      expect(catalog.routes(resolved, enabled: enabled, preferredTier: 1080, locked: true), [verified]);
      expect(catalog.routes(resolved), [verified]);
      expect(catalog.grades(resolved, enabled: enabled), [1080]);
      expect(catalog.routes(resolved, enabled: {}), isEmpty);
      expect(catalog.grades(resolved, enabled: {}), isEmpty);
      expect(
        catalog.browse(
          filter: const CatalogFilter(scope: '已核实'),
          enabled: enabled,
        ),
        hasLength(1),
      );
      expect(
        catalog.browse(
          filter: const CatalogFilter(scope: '已核实'),
          enabled: {},
        ),
        isEmpty,
      );
      expect(
        catalog.browse(
          filter: const CatalogFilter(scope: '在线'),
          additions: [resolved],
          enabled: {},
        ),
        isEmpty,
      );
      final legacy = resolved.copyWith(sources: [verified.copyWith(provider: 'Classics')]);
      expect(catalog.routes(legacy, enabled: {}), isEmpty);
      final bundled = catalog.search('北方的纳努克', enabled: {}).firstWhere((film) => film.sources.isNotEmpty);
      expect(catalog.routes(bundled, enabled: {}), isNotEmpty);

      final alias = await catalog.searchOnline('小福尔摩斯 1924', enabled: enabled, targetHeight: 1080).toList();
      expect(alias.where((event) => event.film != null).single.film!.title, '福尔摩斯二世');
      expect(probed, hasLength(1));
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
