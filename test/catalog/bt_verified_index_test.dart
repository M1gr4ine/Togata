import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:togata/catalog/catalog.dart';

final _now = DateTime.utc(2026, 12, 24, 9);

BtListing _listing({
  String title = '测试长片',
  String original = 'Feature Fixture',
  int year = 2024,
  int seconds = 7200,
  int mask = 12,
  int upgrade = 0,
  int index = 1,
  int seeds = 10,
}) => BtListing(
  title: title,
  originalTitle: original,
  year: year,
  imdb: 'tt1234567',
  provider: 'Rutor',
  quality: '2160p',
  url: 'https://rutor.info/torrent/$index/example',
  durationSeconds: seconds,
  gradeMask: mask,
  upgradeFrom: upgrade,
  seedersAtCheck: seeds,
  sizeGB: 8,
);

BtTitle _title(List<BtListing> listings) => BtTitle(
  title: listings.first.title,
  originalTitle: listings.first.originalTitle,
  year: listings.first.year,
  listings: listings,
);

Film _film({
  String id = 'test:movie',
  String title = '测试长片',
  String original = 'Feature Fixture',
  int year = 2024,
  int duration = 7200,
  bool personal = false,
  bool indexed = false,
  List<MovieSource> sources = const [],
}) => Film(
  id: id,
  title: title,
  originalTitle: original,
  year: year,
  durationSeconds: duration,
  origin: 'Classics',
  personal: personal,
  indexed: indexed,
  sources: sources,
);

BtMeasurement _measured(
  BtListing listing, {
  String hash = 'a',
  int tier = 2160,
  int seconds = 7200,
  DateTime? checkedAt,
}) {
  final option = BtOption(
    name: '核验样片',
    provider: listing.provider,
    quality: '${tier}p',
    magnet: 'magnet:?xt=urn:btih:${hash * 40}',
  );
  final (width, height) = switch (tier) {
    2160 => (3840, 1608),
    1440 => (2560, 1440),
    _ => (1920, 1080),
  };
  return BtMeasurement.observe(
    listing,
    option,
    width: width,
    height: height,
    seconds: seconds,
    now: checkedAt ?? _now,
  )!;
}

void main() {
  final root = p.absolute(p.join('.', 'content'));

  test('bind to the ordinary film without hiding its direct track or stamping the wrong runtime/year', () {
    final listing = _listing();
    final direct = MovieSource(
      url: 'https://direct.example.org/source.mp4',
      label: '公开影片',
      provider: 'Classics',
      width: 1920,
      height: 1080,
      durationSeconds: 7200,
      measured: true,
    );
    final movie = _film(sources: [direct]);
    final first = _measured(listing), second = _measured(listing, hash: 'c', tier: 1440);
    final time = _now;
    final index = BtVerifiedIndex(
      titles: [
        _title([listing]),
      ],
      measurements: [second, first],
      library: [movie],
      now: time,
    );
    expect(index.records, hasLength(2));
    expect(index.activeFilms(now: time).single, same(movie));
    final mixed = index.activeFilms(now: time, withRoutes: true).single;
    expect(mixed.id, movie.id);
    expect(mixed.sources, hasLength(3));
    expect(mixed.sources.first, same(direct));
    expect(verifiedGrades(mixed), [2160, 1440, 1080]);
    expect(index.forFilm(movie, now: time), hasLength(2));
    expect(index.forFilm(movie.copyWith(durationSeconds: 7290), now: time), hasLength(2));
    expect(index.forFilm(movie.copyWith(durationSeconds: 7291), now: time), isEmpty);
    expect(index.forFilm(movie.copyWith(year: 2025, identity: movie.identity), now: time), isEmpty);
    expect(
      index.forFilm(
        movie.copyWith(title: '无关片名', originalTitle: 'Unrelated', identity: movie.identity),
        now: time,
      ),
      isEmpty,
    );
    expect(index.forFilm(movie.copyWith(personal: true, identity: movie.identity), now: time), isEmpty);
    expect(
      mixed.sources
          .skip(1)
          .every(
            (route) =>
                route.provider == 'BT' &&
                route.verified &&
                route.measured &&
                route.url.startsWith('bt-verified:'),
          ),
      isTrue,
    );
    expect(movie.sources, [direct]);
  });

  test(
    'alias collisions reject the ambiguous observation; incompatible cuts get an independently usable card',
    () {
      final listing = _listing();
      final directory = _title([listing]);
      final row = _measured(listing);
      final movie = _film();
      final sameYearAlias = _film(id: 'test:ambiguous', title: '另一部相同原名');
      final collision = BtVerifiedIndex(
        titles: [directory],
        measurements: [row],
        library: [movie, sameYearAlias],
        now: _now,
      );
      expect(collision.records, isEmpty);
      expect(collision.activeFilms(now: _now), isEmpty);

      final otherCut = _film(id: 'test:other-cut', duration: 7290);
      final differing = BtVerifiedIndex(
        titles: [directory],
        measurements: [row],
        library: [movie, otherCut],
        now: _now,
      );
      final cut = differing.activeFilms(now: _now, withRoutes: true).single;
      expect(cut.title, '测试长片 · BT 不同片长');
      expect(cut.id, 'bt-film:${stableId(listing.url)}');
      expect(cut.identity, isNot(movie.identity));
      expect(cut.indexed, isTrue);
      expect(cut.durationSeconds, 7200);
      expect(cut.sources.single.url, 'bt-verified:${row.fingerprint}');
      expect(differing.titleFor(cut), same(directory));
      expect(differing.forFilm(movie, now: _now), isEmpty);
      expect(differing.forFilm(otherCut, now: _now), isEmpty);

      final disagreeing = BtVerifiedIndex(
        titles: [directory],
        measurements: [row],
        library: [_film(duration: 6600)],
        now: _now,
      );
      expect(disagreeing.activeFilms(now: _now).single.title, '测试长片 · BT 不同片长');
      final absent = BtVerifiedIndex(titles: [directory], measurements: [row], now: _now);
      final standalone = absent.activeFilms(now: _now).single;
      expect(standalone.title, '测试长片');
      expect(standalone.sources, isEmpty);
      expect(absent.forFilm(standalone, now: _now).single.measurement, same(row));
      final enabled = _film(id: 'test:active-station', title: '站点译名');
      final rebound = BtVerifiedIndex(
        titles: [directory],
        measurements: absent.records,
        library: [enabled],
        now: _now,
      );
      expect(absent.forFilm(enabled, now: _now), isEmpty);
      expect(rebound.activeFilms(now: _now).single, same(enabled));
      expect(rebound.forFilm(enabled, now: _now).single.measurement, same(row));
    },
  );

  test('expiry is per edition, revoked fingerprints never re-enter cards or marking queue', () {
    final listing = _listing();
    final directory = _title([listing]);
    final movie = _film();
    final first = _measured(listing, checkedAt: _now.subtract(const Duration(days: 29)));
    final second = _measured(listing, hash: 'b', tier: 1440);
    final future = _measured(listing, hash: 'd', checkedAt: _now.add(const Duration(minutes: 2)));
    final index = BtVerifiedIndex(
      titles: [directory],
      measurements: [future, second, first],
      library: [movie],
      now: _now,
    );
    expect(index.records.map((row) => row.fingerprint), [second.fingerprint, first.fingerprint]);
    const tick = Duration(microseconds: 1);
    expect(index.currentAt(_now.subtract(tick)), isFalse);
    expect(index.currentAt(_now), isTrue);
    expect(index.currentAt(future.checkedAt.subtract(tick)), isTrue);
    expect(index.currentAt(future.checkedAt), isFalse);
    final expiry = _now.add(const Duration(days: 1));
    expect(index.nextExpiryAt(now: _now), expiry);
    expect(index.forFilm(movie, now: expiry).single.measurement, same(second));
    expect(index.activeFilms(now: expiry, withRoutes: true).single.sources.single.tier, 1440);
    expect(index.activeFilms(now: _now.add(const Duration(days: 30))), isEmpty);
    expect(index.plan(grades: [(movie, 1080)], now: _now), isEmpty);
    expect(index.plan(grades: [(movie, 1080)], now: expiry).single.tier, 2160);

    final revoked = BtVerifiedIndex(
      titles: [directory],
      measurements: [first, second, first],
      library: [movie],
      blocked: {first.fingerprint},
      now: _now,
    );
    expect(revoked.records.single, same(second));
    expect(revoked.currentAt(_now.add(const Duration(days: 30)).subtract(tick)), isTrue);
    expect(revoked.currentAt(_now.add(const Duration(days: 30))), isFalse);
    expect(revoked.forFilm(movie, now: _now).single.measurement, same(second));
    expect(revoked.plan(grades: [(movie, 1080)], now: _now).single.tier, 2160);
    final allRevoked = BtVerifiedIndex(
      titles: [directory],
      measurements: [first, second],
      library: [movie],
      blocked: {first.fingerprint, second.fingerprint},
      now: _now,
    );
    expect(allRevoked.activeFilms(now: _now), isEmpty);
    final queue = allRevoked.plan(grades: [(movie, 1080)], now: _now);
    expect(queue.map((target) => (target.tier, target.upgrade)), [(1440, true), (2160, true)]);
  });

  test(
    '精选影片对应的 BT 版本稳定，实测记录变更后刷新索引，书签定位到原版本',
    () async {
      final catalog = await Catalog.open(root);
      final bt = await catalog.loadBt();
      expect(catalog.featured, hasLength(1562));
      final matches = catalog.featured.map((film) => bt.match(film)?.listings.first.url ?? '-').toList();
      expect(matches.where((link) => link != '-'), hasLength(615));
      expect(
        sha256.convert(utf8.encode(matches.join('\n'))).toString().toUpperCase(),
        '5B2303B42FE867C764703738A863D094AAA4ECC9BE99E209F09A7A2072884242',
      );
      final title = bt.titles.firstWhere((title) => title.imdb == 'tt15398776');
      final movie = catalog.search('Oppenheimer 2023').first;
      final now = _now;
      final seeded = bt.verifiedIndex(now: now);
      expect(seeded.records, hasLength(12));
      final ordinary = seeded.activeFilms(withRoutes: true, now: now);
      expect(ordinary, hasLength(12));
      final different = ordinary.singleWhere((film) => film.title == '角斗士2 · BT 不同片长');
      final directCut = catalog.search('角斗士2 2024').first;
      expect(different.sources.single.durationSeconds, 9102);
      expect(different.identity, isNot(directCut.identity));
      expect(seeded.forFilm(directCut, now: now), isEmpty);
      expect(bt.titleForBookmark(different)?.imdb, 'tt9218128');
      final built = seeded.forFilm(movie, now: now);
      expect(built, isNotEmpty);
      final blocked = built.map((edition) => edition.measurement.fingerprint).toSet();
      expect(bt.verifiedIndex(blocked: blocked, now: now).forFilm(movie, now: now), isEmpty);
      final listing = title.listings.firstWhere(
        (listing) => listing.has(2160) && listing.durationSeconds > 0,
      );
      final temporary = _measured(listing, hash: 'e', seconds: movie.durationSeconds, checkedAt: now);
      final added = [temporary];
      BtVerifiedIndex current() => bt.verifiedIndex(additional: added, blocked: blocked, now: now);
      final index = current();
      expect(current(), same(index));
      expect(index.forFilm(movie, now: now).single.measurement, same(temporary));
      added.clear();
      expect(current().forFilm(movie, now: now), isEmpty);
      final multi = bt.titles.firstWhere((title) => title.listings.length > 1);
      final secondary = multi.listings.last;
      final bookmark = multi.film.copyWith(
        id: 'bt-film:${stableId(secondary.url)}',
        title: '${multi.title} · BT 不同片长',
      );
      expect(bookmark.id, isNot(multi.id));
      expect(bt.titleForBookmark(bookmark), same(multi));
      expect(bt.titleForBookmark(bookmark.copyWith(id: 'bt-film:invalid')), isNull);
    },
  );
}
