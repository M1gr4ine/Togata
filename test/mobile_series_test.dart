import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:togata/catalog/catalog.dart';
import 'package:togata/mobile/app.dart';
import 'package:togata/mobile/library.dart';
import 'package:togata/mobile/widgets.dart';
import 'package:togata/ui/theme.dart';

void main() {
  late Directory folder;
  late MobileLibrary library;
  setUp(() async {
    folder = await Directory.systemTemp.createTemp('togata-mobile-series-');
    library = await MobileLibrary.open(p.absolute('content'), folder.path);
  });
  tearDown(() async {
    await library.shutdown();
    await folder.delete(recursive: true);
  });

  test('手机启动和同步收到剧集记录后，无需先打开片库就能继续下一集', () async {
    await library.catalog.prepareDirectory({});
    final show = library.catalog.seriesCards(library.catalog.recommended).firstWhere((s) => s.title == '琅琊榜');
    final episode = library.catalog.btEpisodesOf(show)[2];
    for (final coldStart in [true, false]) {
      library.profile.selectedSites = {};
      library.profile.clearRecords();
      if (coldStart) library.profile.record(episode, 2400, 2400, finished: true);
      await library.profile.save();
      await library.shutdown();
      library = await MobileLibrary.open(p.absolute('content'), folder.path);
      final ready = Completer<void>();
      library.addListener(() {
        if (!ready.isCompleted && library.catalog.sitesIndexed) ready.complete();
      });
      library.startArrivals();
      if (!coldStart) {
        expect(library.catalog.sitesIndexed, isFalse);
        library.profile.record(episode, 2400, 2400, finished: true);
        library.refreshAfterSync();
      }
      await ready.future.timeout(const Duration(seconds: 10));
      expect(library.profile.continueWatching(library.catalog).single.id, show.id);
      expect(library.profile.lastEpisode(show)?.episodeLabel, '第3集');
    }
  });

  test('手机单集 BT 线路必须携带同一磁力的文件选择', () {
    final episode = Film(id: 'episode:test.first', title: '测试剧 · 第1集');
    const magnet = 'magnet:?xt=urn:btih:2456385f64b0f2d9ee22ad8fd4e0bbd361c971ec';
    const option = BtOption(
      name: '第1集',
      provider: '测试',
      quality: '1080p',
      magnet: magnet,
      episodeFile: 'Episode.S01E01.mkv',
    );
    final route = MovieSource(provider: 'BT', url: magnet);
    expect(library.internalUrl(episode, route), isNull);
    expect(library.playbackUrl(episode, route), isNull);
    expect(library.playbackUrl(episode, route, option: option), cleanMagnet(magnet));
    final wrong = route.copyWith(url: 'magnet:?xt=urn:btih:2456385f64b0f2d9ee22ad8fd4e0bbd361c971ed');
    expect(library.playbackUrl(episode, wrong, option: option), isNull);
  });

  testWidgets('手机片库按电视剧类型筛选，选择一集后进入该集详情', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    Future<void> tap(Finder target) async {
      await tester.tap(target.hitTestable().first);
      await tester.pumpAndSettle();
    }

    await tester.runAsync(() async {
      await library.catalog.prepareDirectory(library.catalog.recommended);
      await library.torrents();
    });
    library.profile.selectedSites = {};
    await tester.pumpWidget(MobileApp(library: library));
    await tester.pumpAndSettle();
    // Set the selection before entering the library, after the empty arrivals job was configured.
    library.profile.selectedSites = library.catalog.recommended;
    await tap(find.widgetWithText(InkWell, '片库'));
    expect(find.byKey(const ValueKey('filter-时长')), findsNothing);
    await tap(find.byKey(const ValueKey('filter-范围')));
    await tap(find.widgetWithText(ChoiceChip, '个人片库'));
    await tap(find.byKey(const ValueKey('kind-电视剧')));
    expect(find.text('全部剧集'), findsOneWidget);
    expect(find.byKey(const ValueKey('filter-画质')), findsNothing);
    await tap(find.byKey(const ValueKey('filter-类型')));
    expect(find.widgetWithText(FilterChip, '欧美剧'), findsNothing);
    await tap(find.widgetWithText(FilterChip, '悬疑'));
    await tap(find.widgetWithText(FilterChip, '古装'));
    await tap(find.text('完成'));
    expect(find.text('悬疑、古装'), findsOneWidget);
    await tap(find.byKey(const ValueKey('filter-地区')));
    await tap(find.widgetWithText(FilterChip, '欧美剧'));
    await tap(find.text('完成'));

    final posters = find.byType(MobilePoster).hitTestable();
    expect(posters, findsWidgets);
    expect(
      tester.widgetList<MobilePoster>(posters).map((poster) => poster.film.genres),
      everyElement(allOf(contains('欧美剧'), anyOf(contains('悬疑'), contains('古装')))),
    );
    final series = tester.widget<MobilePoster>(posters.first).film;
    expect(series.credit, isNotEmpty);
    expect(find.descendant(of: posters.first, matching: find.text(series.credit)), findsOneWidget);
    final episode = library.catalog.episodesOf(series, enabled: library.enabled).first;
    await tap(posters.first);
    expect(find.byType(MobileDetail), findsNothing);
    final label = episode.title.replaceFirst('${series.title} · ', '');
    await tap(find.widgetWithText(ActionRow, label));
    final detail = tester.widget<MobileDetail>(find.byType(MobileDetail));
    expect(detail.film.id, episode.id);
    expect(detail.film.isEpisode, isTrue);
    expect(detail.preferBtEpisode, isFalse);
    expect(find.text('查找 BT 版本'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await tap(find.byKey(const ValueKey('kind-电影')));
    expect(find.byKey(const ValueKey('filter-范围')), findsOneWidget);
    expect(find.text('欧美剧'), findsNothing);
    expect(find.text('悬疑'), findsOneWidget);
    expect(posters, findsWidgets);
    expect(tester.widgetList<MobilePoster>(posters).every((poster) => !poster.film.isSeries), isTrue);
    await tap(find.byKey(const ValueKey('kind-电视剧')));
    await tester.runAsync(() => library.setSources({}));
    await tester.pumpAndSettle();
    expect(posters, findsWidgets);
    await tap(posters.first);
    expect(tester.widget<TextButton>(find.widgetWithText(TextButton, 'BT 片源')).onPressed, isNull);
    expect(find.byType(ActionRow), findsWidgets);
    await tester.pumpWidget(const SizedBox());
  });
}
