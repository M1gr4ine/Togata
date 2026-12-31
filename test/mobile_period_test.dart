import 'dart:convert';
import 'dart:io';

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

  test('BT 近两年随当前年份变化，多选年代和画质按最新上映排序', () async {
    final root = await Directory.systemTemp.createTemp('togata-period-');
    addTearDown(() => root.delete(recursive: true));
    final stations = await Directory(p.join(root.path, 'stations')).create();
    for (final name in ['russia', 'series', 'international', 'qhd', 'upgrades', 'tags', 'verified']) {
      await File(p.join(stations.path, 'bt-$name.json')).writeAsString('[]');
    }
    final year = DateTime.now().year;
    await File(p.join(stations.path, 'bt-features.json')).writeAsString(
      jsonEncode([
        ['tt1234561', '旧片', '', 2016, 90, 1, 0],
        ['tt1234562', '去年上映', '', year - 1, 90, 2, 0],
        ['tt1234563', '今年上映', '', year, 90, 8, 0],
        ['tt1234564', '前年上映', '', year - 2, 90, 2, 0],
      ]),
    );
    final bt = await BtCatalog.load(root.path);
    final recent = bt.browse(const BtFilter(period: '近两年', sort: CatalogSort.newest));
    expect(recent.map((film) => film.title), ['今年上映', '去年上映']);

    final combined = bt.browse(
      const BtFilter(periods: {'2010 年代', '近两年'}, tiers: {720, 1080}, sort: CatalogSort.newest),
    );
    expect(combined.map((film) => film.title), ['去年上映', '旧片']);
  });
}
