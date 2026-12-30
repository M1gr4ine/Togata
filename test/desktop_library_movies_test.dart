import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:togata/catalog/catalog.dart';
import 'package:togata/environment.dart';
import 'package:togata/profile.dart';
import 'package:togata/ui/library_movies.dart';

void main() {
  late Catalog catalog;
  late BtCatalog bt;
  late Film interstellar, dunePartTwo;
  late BtTitle interstellarBt, dune1984, dune2024;

  setUpAll(() async {
    catalog = await Catalog.load(p.absolute('content'));
    bt = await catalog.loadBt();
    interstellar = catalog.search('Interstellar 2014').first;
    dunePartTwo = catalog.search('Dune Part Two 2024').first;
    interstellarBt = bt.browse(const BtFilter(query: 'tt0816692')).single;
    dune1984 = bt.browse(const BtFilter(query: 'tt0087182')).single;
    dune2024 = bt.browse(const BtFilter(query: 'tt15239678')).single;
  });

  LibraryMovies combine(
    List<Film> films,
    List<BtTitle> titles, {
    String query = '',
    CatalogSort sort = CatalogSort.recommended,
  }) => LibraryMovies.combine(films, bt, titles, query: query, sort: sort, grades: verifiedGrades);

  test('随包普通目录与 BT 互通中外文片名，不依赖评分下载', () {
    const name = '链锯人剧场版：蕾塞篇';
    final ordinary = catalog.directoryCards().singleWhere((film) => film.title == name);
    final torrent = bt.browse(const BtFilter(query: 'tt30472557')).single;
    expect(bt.directoryMatch(ordinary), same(torrent));
    for (final term in [
      '电锯人',
      '鏈鋸人',
      '蕾塞',
      '蕾潔篇',
      '蕾塞 电锯人',
      '电锯人蕾塞篇',
      'reze 2025',
      'Chenso Man',
      'Chainsaw Man',
      'tt30472557',
    ]) {
      final movies = combine(catalog.search(term), bt.browse(BtFilter(query: term)), query: term);
      final index = movies.indexWhere((film) => film.title == name);
      expect(index, isNonNegative, reason: term);
      expect(movies.titleAt(index), same(torrent), reason: term);
      expect(movies.where((film) => film.id == torrent.id), isEmpty, reason: term);
    }
    expect(catalog.search('电锯人 2024'), isEmpty);
    expect(bt.browse(const BtFilter(query: '电锯人 2024')), isEmpty);
    expect(bt.browse(const BtFilter(query: '电锯人', russian: true)), isEmpty);
  });

  test('已有 BT 想看和观看进度跟随异名合卡，仍用原版指纹', () {
    final profile = Profile(Paths('_work/test', '_work/test'));
    final torrent = bt.browse(const BtFilter(query: 'tt30472557')).single;
    final saved = torrent.film;
    final route = MovieSource(provider: 'BT', url: 'magnet:?xt=urn:btih:${'A' * 40}');
    final source = HistorySource.capture(route)!;
    profile.toggle(saved);
    profile.record(saved, 325, 6000, source: source);
    final ordinary = catalog.search('电锯人').single;
    final movies = combine([saved, ordinary], [torrent], query: 'reze');
    final card = movies.single;
    expect(card.id, ordinary.id);
    expect(card.identity, ordinary.identity);
    expect(movies.titleAt(0), same(torrent));
    expect(profile.saved(card), isTrue);
    expect(profile.last(card)!.position, 325);
    expect(profile.resumeSource(card)!.fingerprint, source.fingerprint);
    profile.record(card, 330, 6000, source: source);
    expect(profile.history, hasLength(1));
    expect(profile.last(torrent.film)!.position, 330);
    expect(profile.resumeSource(torrent.film)!.fingerprint, source.fingerprint);
    expect(profile.toggle(card), isFalse);
    expect(profile.watchlist, isEmpty);
    expect(profile.toggle(card), isTrue);
    expect(profile.saved(torrent.film), isTrue);
    expect(profile.toggle(torrent.film), isFalse);
    final conflict = saved.copyWith(imdb: 'tt0000001');
    profile.toggle(conflict);
    profile.clearProgress();
    profile.record(conflict, 20, 6000, source: source);
    expect(profile.saved(card), isFalse);
    expect(profile.last(card), isNull);
    expect(combine([saved, ordinary.copyWith(durationSeconds: 6300)], [torrent]), hasLength(2));
  });

  test('只给长片名容错，完整命中优先，不改编号、年份和片源核验', () {
    expect(catalog.search('星際穿躍 2014').first.title, '星际穿越');
    expect(bt.browse(const BtFilter(query: 'interstelar 2014')).first, same(interstellarBt));
    expect(bt.browse(const BtFilter(query: 'tt0816699')).contains(interstellarBt), isFalse);
    final similar = Film(title: '星际穿跃', year: 2025, indexed: true);
    final ranked = catalog.search('星际穿越', additions: [similar]);
    expect(ranked.first.title, '星际穿越');
    expect(ranked, contains(similar));
    expect(bt.directoryMatch(similar.copyWith(year: 2014)), isNull);
    expect(sameTitle(interstellar, similar.copyWith(year: 2014)), isFalse);
  });

  test('同片合并后保留在线线路和 BT 目录原条目，BT 独有影片仍可选', () {
    final route = MovieSource(url: 'https://fixture.invalid/movie.m3u8', provider: 'Fixture');
    final online = interstellar.copyWith(indexed: false, sources: [route]);
    final movies = combine([online], [interstellarBt, dune1984]);

    expect(movies, hasLength(2));
    expect(movies.first, same(online));
    expect(movies.first.sources.single, same(route));
    expect(movies.titleAt(0), same(interstellarBt));
    expect(movies.indexOfSelection(interstellarBt.film, interstellarBt), 0);
    expect(movies.btCount, 2);
    expect(movies.last.id, dune1984.id);
    expect(movies.titleAt(1), same(dune1984));
    expect(bt.directoryMatch(movies.last), same(dune1984));
  });

  test('同名同年但缺少片长的目录卡可以合并展示，不视作已核对剪辑', () {
    final card = interstellar.copyWith(durationSeconds: 0, originalTitle: '');
    expect(bt.directoryMatch(card), same(interstellarBt));
    expect(bt.match(card), isNull);
    expect(combine([card], [interstellarBt]).single, same(card));
  });

  test('年份、片长或 IMDb 编号冲突时分开显示，个人影片不与目录合并', () {
    for (final film in [
      interstellar.copyWith(year: 2015),
      interstellar.copyWith(durationSeconds: interstellarBt.durationSeconds + 91),
      interstellar.copyWith(imdb: dune2024.imdb),
      interstellar.copyWith(personal: true),
    ]) {
      expect(bt.directoryMatch(film), isNull);
      final movies = combine([film], [interstellarBt]);
      expect(movies, hasLength(2));
      expect(movies.first, same(film));
      expect(movies.titleAt(0), isNull);
      expect(movies.titleAt(1), same(interstellarBt));
    }
  });

  test('BT 原名精确命中排在在线部分命中之前，排序后仍关联对应目录条目', () {
    final movies = combine([dunePartTwo], [dune2024, dune1984], query: 'Dune');
    expect(movies.first.id, dune1984.id);
    expect(movies.titleAt(0), same(dune1984));
    expect(movies.last, same(dunePartTwo));
    expect(movies.titleAt(1), same(dune2024));
  });

  test('筛选排除的 BT 条目不参与配对和排序', () {
    final movies = combine([interstellar], [dune1984]);
    expect(movies.titleAt(0), isNull);
    expect(movies.titleAt(1), same(dune1984));
    final filtered = combine([interstellar, dunePartTwo], [], sort: CatalogSort.newest);
    expect(filtered.first, same(dunePartTwo));
  });

  test('跨来源按年份统一排序，在线影片和 BT 独有影片不分组', () {
    final movies = combine(
      [interstellar, dunePartTwo],
      [dune1984, interstellarBt, dune2024],
      sort: CatalogSort.newest,
    );
    expect(movies.map((film) => film.year), [2024, 2014, 1984]);
    expect(movies.titleAt(0), same(dune2024));
    expect(movies.titleAt(1), same(interstellarBt));
    expect(movies.titleAt(2), same(dune1984));
  });
}
