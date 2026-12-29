import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:togata/catalog/catalog.dart';

void main() {
  test('年代筛选边界与近两年使用同一参考年', () {
    expect(periodMatches(0, ''), isTrue);
    expect(periodMatches(2026, '近两年', currentYear: 2026), isTrue);
    expect(periodMatches(2025, '近两年', currentYear: 2026), isTrue);
    expect(periodMatches(2024, '近两年', currentYear: 2026), isFalse);
    expect(periodMatches(2027, '近两年', currentYear: 2026), isFalse);
    for (final (filter, first, last) in [
      ('2020 年代', 2020, 2029),
      ('2010 年代', 2010, 2019),
      ('2000 年代', 2000, 2009),
      ('90 年代', 1990, 1999),
    ]) {
      expect(periodMatches(first, filter), isTrue);
      expect(periodMatches(last, filter), isTrue);
      expect(periodMatches(first - 1, filter), isFalse);
      expect(periodMatches(last + 1, filter), isFalse);
    }
    expect(periodMatches(1, '更早'), isTrue);
    expect(periodMatches(1989, '更早'), isTrue);
    expect(periodMatches(0, '更早'), isFalse);
    expect(periodMatches(1990, '更早'), isFalse);
    expect(periodMatches(2021, '2021 年起'), isTrue);
    expect(periodMatches(2020, '2021 年起'), isFalse);
    expect(periodMatches(2020, '未知年代'), isFalse);
  });

  test('真实 BT 筛选保持结果与排序，近两年覆盖动态年份', () async {
    final catalog = await Catalog.open(p.absolute('content'), rememberOnline: false);
    final bt = await catalog.loadBt();
    expect(bt.titles.length, greaterThan(30000));
    expect(identical(bt.browse(), bt.titles), isTrue);
    final actual = bt.browse(const BtFilter(genre: '剧情', period: '2010 年代', sort: CatalogSort.newest));
    final expected =
        bt.titles.indexed.where((row) {
          final title = row.$2;
          return title.year >= 2010 && title.year < 2020 && title.genres.any((genre) => genre.contains('剧情'));
        }).toList()..sort((a, b) {
          final years = b.$2.year - a.$2.year;
          return years == 0 ? a.$1 - b.$1 : years;
        });
    expect(actual, expected.map((row) => row.$2).toList());

    final now = DateTime.now().year;
    final nearby = bt.titles.where((title) => title.year >= now - 1 && title.year <= now).toList();
    expect(bt.browse(const BtFilter(period: '近两年')), nearby);

    final combined = bt.browse(
      const BtFilter(genres: {'剧情', '动作'}, periods: {'2010 年代', '2021 年起'}, tiers: {720, 1080}),
    );
    expect(
      combined,
      bt.titles.where(
        (title) =>
            (title.year >= 2010 && title.year < 2020 || title.year >= 2021) &&
            (genreMatches(title.genres, '剧情') || genreMatches(title.genres, '动作')) &&
            (title.includes(720) || title.includes(1080)),
      ),
    );
    expect(combined.any((title) => title.year < 2020), isTrue);
    expect(combined.any((title) => title.year >= 2021), isTrue);
  }, timeout: const Timeout(Duration(minutes: 1)));
}
