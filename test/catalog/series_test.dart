import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:togata/catalog/catalog.dart';
import 'package:togata/environment.dart';
import 'package:togata/profile.dart';

void main() {
  late Catalog catalog;
  late Film show;
  late SourceRule ff;
  final requests = <Uri>[];
  final probes = <String>[];
  late JsonMap details;

  setUpAll(() async {
    catalog = await Catalog.load(
      p.absolute('content'),
      fetch: (uri, _) async {
        requests.add(uri);
        return Uint8List.fromList(
          utf8.encode(
            jsonEncode({
              'code': 1,
              'list': [details],
            }),
          ),
        );
      },
      probe: (route, target) async {
        probes.add(route.url);
        return route.copyWith(width: 1920, height: 1080, durationSeconds: 1090, measured: true);
      },
    );
    ff = catalog.rules.singleWhere((rule) => rule.name == '非凡资源');
    show = catalog.search('琅琊榜 2015').singleWhere((film) => film.isSeries && film.title == '琅琊榜');
  });

  setUp(() {
    requests.clear();
    probes.clear();
    details = {
      'vod_id': 6315,
      'vod_name': '琅琊榜',
      'vod_year': '2015',
      'type_name': '国产剧',
      'vod_total': 54,
      'vod_play_from': r'web$$$ffm3u8',
      'vod_play_url':
          r'第01集$https://example.org/1.html$$$第01集$https://example.org/1.m3u8#'
          r'第02集$https://example.org/2.m3u8#第04-05集$https://example.org/4.m3u8#'
          r'第06集$https://127.0.0.1/6.m3u8#预告$https://example.org/trailer.m3u8',
    };
  });

  test('两站目录覆盖六类，禁用站点不提供剧目，跨站保留不同剪辑', () async {
    const filter = CatalogFilter(scope: '电视剧');
    final all = catalog.browse(filter: filter);
    expect(all.map((f) => f.genres.first).toSet(), {'国产剧', '欧美剧', '日剧', '韩剧', '港剧', '台剧'});
    expect(all.every((f) => f.isSeries && f.indexed && f.sources.isEmpty), isTrue);
    expect(catalog.browse(filter: const CatalogFilter(scope: '全部')).any((f) => f.isSeries), isFalse);
    expect(catalog.search('琅琊榜').any((f) => f.isSeries), isTrue);
    expect(catalog.browse(filter: const CatalogFilter(scope: '电视剧', tier: 1080)), hasLength(all.length));
    expect(catalog.search('幕后之王', filter: filter), isNotEmpty);
    expect(catalog.browse(filter: filter, enabled: {}), isEmpty);
    expect(catalog.episodesOf(show, enabled: {}), isEmpty);
    expect(catalog.episodesOf(show), hasLength(54));
    expect(
      catalog.search(
        '神探夏洛克',
        filter: const CatalogFilter(scope: '电视剧', genre: '悬疑', region: '英国'),
      ),
      isNotEmpty,
    );
    for (final region in ['国产剧', '欧美剧', '港剧', '台剧', '日剧', '韩剧']) {
      final matches = catalog.browse(filter: CatalogFilter(scope: '电视剧', region: region));
      expect(matches, orderedEquals(all.where((film) => film.genres.first == region)));
    }
    final cuts = catalog.search('想见你 2019', filter: filter).where((s) => s.title == '想见你');
    expect(cuts.map((s) => catalog.episodesOf(s).length).toSet(), containsAll([26, 14]));
    expect(cuts.map((s) => catalog.episodesOf(s).first.identity).toSet(), hasLength(cuts.length));
    expect(await catalog.resolve(show).toList(), isEmpty);
    expect(requests, isEmpty);
  });

  test('普通和 BT 片库共用整剧想看，重开保留来源，移除整剧不影响单集收藏和进度', () async {
    final bt = await catalog.loadBt();
    final btShow = catalog
        .browseBtSeries(bt, filter: const CatalogFilter(query: '琅琊榜 2015'), matchedOnly: false)
        .singleWhere((film) => film.title == show.title);
    expect(btShow.id, show.id);
    final episode = catalog.episodesOf(show).first;
    final folder = await Directory.systemTemp.createTemp('togata-series-');
    addTearDown(() => folder.delete(recursive: true));
    final paths = Paths(p.absolute('.'), folder.path);
    final profile = Profile(paths)
      ..toggle(episode)
      ..record(episode, 115, 1090);
    expect(profile.saved(show), isFalse);
    expect(profile.toggle(btShow, btSeries: true), isTrue);
    expect(profile.saved(show), isTrue);
    expect(profile.savedFromBt(show), isTrue);
    await profile.save();
    await profile.close();

    final restored = await Profile.open(paths);
    addTearDown(restored.close);
    restored.bind(catalog);
    final saved = restored.watchlist.singleWhere((film) => film.isSeries);
    expect(saved.id, show.id);
    expect(saved.title, show.title);
    expect(saved.poster, btShow.poster);
    expect(restored.savedFromBt(saved), isTrue);
    expect(restored.last(saved), isNull);
    expect(restored.toggle(show), isFalse);
    expect(restored.saved(btShow), isFalse);
    expect(restored.savedFromBt(btShow), isFalse);
    expect(restored.watchlist.single.id, episode.id);
    expect(restored.last(catalog.btEpisodesOf(btShow).first)?.resume, 115);
    expect(restored.toggle(show), isTrue);
    expect(restored.saved(btShow), isTrue);
    expect(restored.savedFromBt(btShow), isFalse);
    expect(requests, isEmpty);
    expect(probes, isEmpty);
  });

  test('继续观看按最近实际观看的一集归并，删除后回退，看完末集不再显示', () async {
    final folder = await Directory.systemTemp.createTemp('togata-continue-');
    addTearDown(() => folder.delete(recursive: true));
    final profile = Profile(Paths(p.absolute('.'), folder.path));
    addTearDown(profile.close);
    final online = catalog.episodesOf(show);
    final bt = catalog.btEpisodesOf(show);
    profile
      ..record(online[2], 125, 2400)
      ..record(bt[10], 87, 2400);
    expect(profile.continueWatching(catalog).single.id, show.id);
    expect(profile.last(show), isNull);
    expect(profile.lastEpisode(show)?.episodeLabel, '第11集');
    expect(profile.lastEpisode(Film(id: 'series:other', title: show.title)), isNull);
    profile.record(bt[2], 202, 2400);
    expect(profile.lastEpisode(show)?.episodeLabel, '第3集');
    expect(profile.last(online[2])?.resume, 202);
    expect(profile.history, hasLength(2));
    profile.removeRecord(online[2]);
    expect(profile.lastEpisode(show)?.resume, 87);
    profile.record(online[10], 2400, 2400, finished: true);
    expect(profile.continueWatching(catalog).single.id, show.id);
    profile.record(bt.last, 2400, 2400, finished: true);
    expect(profile.lastEpisode(show)?.finished, isTrue);
    expect(profile.continueWatching(catalog), isEmpty);
    profile.clearRecords();
    expect(profile.lastEpisode(show), isNull);
    expect(requests, isEmpty);
    expect(probes, isEmpty);
  });

  test('想看中的剧目已不在目录时，普通和 BT 选集及刷新均返回空列表且不联网', () async {
    final missing = show.copyWith(id: 'series:removed-1');
    expect(catalog.episodesOf(missing), isEmpty);
    expect(catalog.btEpisodesOf(missing), isEmpty);
    expect(await catalog.refreshEpisodes(missing, enabled: {ff.id}), isEmpty);
    expect(requests, isEmpty);
    expect(probes, isEmpty);
  });

  test('只通过已选站内编号核验当前集，刷新保留缺号与合并集', () async {
    final active = {ff.id};
    final refreshed = await catalog.refreshEpisodes(show, enabled: active);
    expect(refreshed.map((f) => f.title), ['琅琊榜 · 第1集', '琅琊榜 · 第2集', '琅琊榜 · 第04-05集']);
    final part = catalog.episodesOf(show)[1];
    expect(refreshed[1].id, part.id);
    final plays = await catalog.resolve(part, enabled: active).toList();
    final checked = plays.first.film!;
    expect(checked.sources.single.verified, isTrue);
    expect(checked.durationSeconds, 1090);
    expect(checked.identity, part.identity);
    expect(probes, ['https://example.org/2.m3u8']);
    expect(
      requests.every(
        (u) =>
            u.host == Uri.parse(ff.url).host &&
            u.queryParameters['ids'] == '6315' &&
            !u.queryParameters.containsKey('wd'),
      ),
      isTrue,
    );
    expect(await catalog.resolve(part, enabled: {}).where((e) => e.film != null).toList(), isEmpty);
    expect(requests, hasLength(2));
    final folder = await Directory.systemTemp.createTemp('togata-series-');
    addTearDown(() => folder.delete(recursive: true));
    final paths = Paths(p.absolute('.'), folder.path);
    final profile = Profile(paths)
      ..record(checked, 115, 1090, source: HistorySource.capture(checked.sources.single));
    await profile.save();
    await profile.close();
    final restored = await Profile.open(paths);
    addTearDown(restored.close);
    expect(restored.last(refreshed.first), isNull);
    expect(restored.last(part)?.resume, 115);
    expect(restored.last(part)?.film.sources, isEmpty);
    expect(restored.resumeSource(part)!.matchesRoute(checked.sources.single), isTrue);
  });

  test('多组共用集号，站点失效不影响另一站刷新，番外独立选集', () async {
    details = {
      ...details,
      'vod_id': 15824,
      'vod_remarks': '已完结+番外',
      'vod_play_from': r'line1$$$line2',
      'vod_play_url':
          r'第01集$https://example.org/a.m3u8#番外1$https://example.org/extra.m3u8'
          r'$$$第1集https://example.org/b.m3u8#第03-04集https://example.org/c.m3u8',
    };
    final episodes = await catalog.refreshEpisodes(show);
    expect(requests, hasLength(2));
    expect(episodes.map((f) => f.title), ['琅琊榜 · 第1集', '琅琊榜 · 番外1', '琅琊榜 · 第03-04集']);
    final routes = await catalog.resolve(episodes.first).where((e) => e.film != null).toList();
    expect(routes, hasLength(2));
    expect(probes, ['https://example.org/a.m3u8', 'https://example.org/b.m3u8']);
    await expectLater(catalog.refreshEpisodes(show, enabled: {ff.id}), throwsFormatException);
  });

  test('编号复用、改季、付费、无效地址和缺集都不回落到别集或电影', () async {
    final part = catalog.episodesOf(show).first;
    final initial = details;
    for (final change in [
      {'vod_id': 6316},
      {'type_name': '剧情片'},
      {'vod_year': '2016'},
      {'vod_name': '琅琊榜第二季'},
      {'vod_points_play': 10},
      {'vod_remarks': 'VIP试看'},
      {'vod_play_url': r'第01集$http://example.org/a.m3u8'},
      {'vod_play_url': r'第02集$https://example.org/b.m3u8'},
    ]) {
      details = {...initial, ...change};
      final updates = await catalog.searchOnline(part.title, exact: part, enabled: {ff.id}).toList();
      expect(updates.single.issue, isNotEmpty);
      expect(updates.single.film, isNull);
    }
    expect(probes, isEmpty);
  });
}
