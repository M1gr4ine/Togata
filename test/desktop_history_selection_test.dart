import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:flutter_test/flutter_test.dart';
import 'package:togata/catalog/catalog.dart';
import 'package:togata/desk.dart';
import 'package:togata/environment.dart';
import 'package:togata/player/ticket.dart';
import 'package:togata/profile.dart';

class _Profile extends Profile {
  _Profile(super.paths);
  BtEdition? legacy;

  @override
  BtEdition? resolveBtHistory(Film movie, BtCatalog catalog) => legacy;
}

class _Desk extends FilmDesk {
  _Desk(super.paths, super.profile, this.directory);
  final BtCatalog directory;
  int loads = 0;
  final ordinary = <MovieSource>[];

  @override
  Film current(Film film) => film;

  @override
  List<MovieSource> routes(Film film, {int? tier, bool all = false}) => ordinary;

  @override
  Future<BtCatalog> torrents() async {
    loads++;
    return directory;
  }
}

Future<BtCatalog> _emptyCatalog({CatalogFetch? fetch}) async {
  final parent = await Directory('_work').create(recursive: true);
  final root = await parent.createTemp('desktop-history-empty-');
  final stations = await Directory(p.join(root.path, 'stations')).create();
  addTearDown(() => root.delete(recursive: true));
  for (final name in [
    'bt-russia',
    'bt-series',
    'bt-international',
    'bt-qhd',
    'bt-upgrades',
    'bt-features',
    'bt-tags',
    'bt-verified',
  ]) {
    await File(p.join(stations.path, '$name.json')).writeAsString('[]');
  }
  return BtCatalog.load(root.path, fetch: fetch);
}

class _ActualDesk extends FilmDesk {
  _ActualDesk(super.paths, super.profile, this.directory);
  final BtCatalog directory;

  @override
  Future<BtCatalog> torrents() async => directory;
}

void main() {
  final paths = Paths('_work/desktop-history', '_work/desktop-history');
  const listing = BtListing(
    title: 'Fixture',
    originalTitle: 'Fixture',
    year: 2025,
    imdb: 'tt1234567',
    url: 'https://rutor.info/torrent/123/fixture',
    quality: '2160p',
    provider: 'Rutor',
    durationSeconds: 9325,
  );
  final option = BtOption(
    name: 'Fixture',
    provider: 'Rutor',
    quality: '2160p',
    magnet: 'magnet:?xt=urn:btih:${'A' * 40}',
  );
  final edition = BtEdition(
    listing,
    BtMeasurement.observe(listing, option, width: 3840, height: 2160, seconds: 9325)!,
  );
  final film = Film(id: 'bt-film:fixture', title: 'Fixture', year: 2025, durationSeconds: 9325);

  test('旧 BT 历史即使合并到普通片库也恢复原 4K 版本', () async {
    final profile = _Profile(paths)..tier = 1080;
    final desk = _Desk(paths, profile, await _emptyCatalog());
    addTearDown(desk.shutdown);
    profile.record(film, 300, 9325.035);
    profile.legacy = edition;
    final merged = film.copyWith(id: 'normal-fixture', identity: film.identity);

    final result = await desk.historyTicket(Ticket(merged));
    expect(desk.loads, 1);
    expect(result?.bt, isTrue);
    expect(result?.ticket?.edition, same(edition));
    expect(result?.ticket?.film.id, film.id);
    expect(result?.ticket?.position, isNull);
  });

  test('旧 BT 历史从真实目录关联同片测量，即使片库合并', () async {
    final parent = await Directory('_work').create(recursive: true);
    final root = await parent.createTemp('desktop-history-');
    final stations = await Directory(p.join(root.path, 'stations')).create();
    addTearDown(() => root.delete(recursive: true));
    for (final name in [
      'bt-russia',
      'bt-series',
      'bt-international',
      'bt-qhd',
      'bt-upgrades',
      'bt-features',
      'bt-tags',
      'bt-verified',
    ]) {
      final data = name == 'bt-russia'
          ? [
              {
                'title': listing.title,
                'originalTitle': listing.originalTitle,
                'year': listing.year,
                'imdb': listing.imdb,
                'url': listing.url,
                'quality': listing.quality,
                'provider': listing.provider,
                'durationSeconds': listing.durationSeconds,
              },
            ]
          : [];
      await File(p.join(stations.path, '$name.json')).writeAsString(jsonEncode(data));
    }
    final legacy = Film(
      id: 'bt-film:${stableId(listing.url)}',
      title: listing.title,
      originalTitle: listing.originalTitle,
      year: listing.year,
      imdb: listing.imdb,
      durationSeconds: listing.durationSeconds,
    );
    final normal = legacy.copyWith(id: 'normal-fixture', identity: legacy.identity);
    var requests = 0;
    final directory = await BtCatalog.load(
      root.path,
      library: [normal],
      fetch: (uri, maxBytes) async {
        requests++;
        expect(uri.toString(), listing.url);
        return Uint8List.fromList(
          utf8.encode(
            '<title>Fixture (2025) 2160p Rutor</title>'
            '<div id="download"><a href="${option.magnet}">download</a></div>',
          ),
        );
      },
    );
    final profile = Profile(paths)..measure(edition.measurement);
    profile.record(legacy, 300, 9325.035);
    final desk = _ActualDesk(paths, profile, directory);
    addTearDown(desk.shutdown);

    final result = await desk.historyTicket(Ticket(normal));
    expect(result?.ticket?.edition?.measurement.fingerprint, edition.measurement.fingerprint);
    expect(result?.ticket?.edition?.measurement.tier, 2160);
    expect(result?.ticket?.film.id, legacy.id);
    expect(requests, 0);

    profile.measurements.clear();
    profile.record(legacy, 320, 9325, source: HistorySource.capture(edition.route, option: option));
    final current = await desk.historyTicket(Ticket(normal));
    expect(current?.ticket?.bt?.fingerprint, option.fingerprint);
    expect(current?.ticket?.edition, isNull);
    expect(current?.ticket?.fromHistory, isTrue);
    expect(requests, 1);
  });

  test('未收录的片目通过片名和年份找回原 BT 指纹，不受失效站点、普通片源和首选画质干扰', () async {
    final profile = _Profile(paths)..tier = 1080;
    final directory = await _emptyCatalog(
      fetch: (uri, maxBytes) async {
        if (uri.host != 'movies-api.accel.li') throw const FormatException('站点不可用');
        expect(uri.queryParameters['query_term'], 'Fixture');
        return Uint8List.fromList(
          utf8.encode(
            jsonEncode({
              'data': {
                'movies': [
                  {
                    'title': listing.title,
                    'year': listing.year,
                    'runtime': 155,
                    'torrents': [
                      {'quality': '1080p', 'hash': 'B' * 40},
                      {'quality': '2160p', 'hash': 'A' * 40},
                    ],
                  },
                ],
              },
            }),
          ),
        );
      },
    );
    final desk = _Desk(paths, profile, directory);
    addTearDown(desk.shutdown);
    final ordinary = MovieSource(url: 'https://fixture.invalid/video.mp4', provider: 'Fixture');
    desk.ordinary.add(ordinary);
    final normal = film.copyWith(id: 'normal-fixture', identity: film.identity);
    profile.record(normal, 300, 9325, source: HistorySource.capture(edition.route, option: option));

    final result = await desk.historyTicket(Ticket(normal));
    expect(result?.ticket?.bt?.fingerprint, option.fingerprint);
    expect(result?.ticket?.route, isNull);
    expect(result?.ticket?.position, isNull);
    expect(desk.loads, 1);
  });

  test('普通历史只匹配原线路，找不到时不自动切换', () async {
    final profile = _Profile(paths);
    final desk = _Desk(paths, profile, await _emptyCatalog());
    addTearDown(desk.shutdown);
    final normal = film.copyWith(id: 'normal-fixture', identity: film.identity);
    final saved = MovieSource(url: 'https://fixture.invalid/a.mp4', provider: 'Fixture');
    final other = MovieSource(url: 'https://fixture.invalid/b.mp4', provider: 'Fixture');
    profile.record(normal, 300, 9325, source: HistorySource.capture(saved));
    desk.ordinary.addAll([other, saved]);

    final result = await desk.historyTicket(Ticket(normal));
    expect(result?.ticket?.route, same(saved));
    expect(result?.ticket?.fromHistory, isTrue);
    desk.ordinary.remove(saved);
    final missing = await desk.historyTicket(Ticket(normal));
    expect(missing?.bt, isFalse);
    expect(missing?.ticket, isNull);
    expect(desk.loads, 0);
  });

  test('同一普通播放地址有多个档位时优先上次档位', () async {
    final profile = _Profile(paths);
    final desk = _Desk(paths, profile, await _emptyCatalog());
    addTearDown(desk.shutdown);
    final normal = film.copyWith(id: 'normal-fixture', identity: film.identity);
    final hd = MovieSource(
      url: 'https://fixture.invalid/master.m3u8',
      provider: 'Fixture',
      width: 1920,
      height: 1080,
    );
    final uhd = MovieSource(
      url: 'https://fixture.invalid/master.m3u8',
      provider: 'Fixture',
      width: 3840,
      height: 2160,
    );
    profile.record(normal, 300, 9325, source: HistorySource.capture(uhd));
    desk.ordinary.addAll([hd, uhd]);
    expect((await desk.historyTicket(Ticket(normal)))?.ticket?.route, same(uhd));
  });

  test('旧 BT 原版本失效时只允许手动选 BT，显式从头不改变', () async {
    final profile = _Profile(paths);
    final desk = _Desk(paths, profile, await _emptyCatalog());
    addTearDown(desk.shutdown);
    profile.record(film, 300, 9325.035);

    final missing = await desk.historyTicket(Ticket(film));
    expect(missing?.bt, isTrue);
    expect(missing?.ticket, isNull);
    expect(missing?.film.id, film.id);
    expect(await desk.historyTicket(Ticket(film, position: 0)), isNull);
    expect(desk.loads, 1);
  });
}
