import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:togata/catalog/catalog.dart';
import 'package:togata/environment.dart';
import 'package:togata/mobile/app.dart';
import 'package:togata/mobile/browser.dart';
import 'package:togata/mobile/library.dart';
import 'package:togata/mobile/widgets.dart';
import 'package:togata/profile.dart';
import 'package:togata/ui/theme.dart';

class _SearchLibrary extends ChangeNotifier implements MobileLibrary {
  _SearchLibrary(this.profile, this.catalog, this.bt);

  @override
  final Profile profile;
  @override
  final Catalog catalog;
  @override
  final BtCatalog bt;
  @override
  Paths get paths => profile.paths;
  @override
  Set<String> get enabled => profile.enabled;
  @override
  List<Film> get opened => const [];
  @override
  void startArrivals() {}
  @override
  int get importRevision => 0;
  @override
  bool get coversEnabled => false;
  @override
  int get coverRouteRevision => 0;
  @override
  List<String> coverCandidates(Film film) => const [];
  @override
  late final net = CatalogWeb(profile.networkRules, paths.cache);
  @override
  Future<BtCatalog> torrents() async => bt;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Uint8List _response(String title, {int year = 2024, String original = ''}) => Uint8List.fromList(
  utf8.encode(
    jsonEncode({
      'code': 1,
      'list': [
        {
          'vod_id': 123,
          'vod_name': title,
          'vod_original_title': original,
          'vod_year': '$year',
          'vod_class': '剧情',
          'vod_play_url': 'https://media.example.org/fixture.mp4',
        },
      ],
    }),
  ),
);

Uint8List _responses(List<(String, int)> films) => Uint8List.fromList(
  utf8.encode(
    jsonEncode({
      'code': 1,
      'list': [
        for (final (index, (title, year)) in films.indexed)
          {
            'vod_id': index + 1,
            'vod_name': title,
            'vod_year': '$year',
            'vod_class': '剧情',
            'vod_play_url': 'https://media.example.org/fixture$index.mp4',
          },
      ],
    }),
  ),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory folder;
  late _SearchLibrary library;
  late TextEditingController input;
  final key = GlobalKey<MobileBrowserState>();
  final requests = <Uri>[];
  final pending = <String, Completer<Uint8List>>{};
  const site = SourceRule(name: '测试站', url: 'https://search-fixture.invalid/api.php');
  const broken = SourceRule(name: '失败站', url: 'https://broken-fixture.invalid/api.php');

  setUp(() async {
    requests.clear();
    pending.clear();
    folder = await Directory.systemTemp.createTemp('togata-mobile-search-');
    final profile = Profile(Paths(p.absolute('.'), folder.path))..selectedSites = {site.id, broken.id};
    profile.custom.addAll([site, broken]);
    final catalog = await Catalog.open(
      p.absolute('content'),
      rememberOnline: false,
      fetch: (uri, _) {
        requests.add(uri);
        if (uri.host == 'broken-fixture.invalid') throw const HttpException('测试站不可用');
        return (pending[uri.queryParameters['wd']!] = Completer<Uint8List>()).future;
      },
      probe: (source, _) async =>
          source.copyWith(width: 1920, height: 1080, durationSeconds: 6000, verified: true),
    );
    await catalog.prepareDirectory(profile.enabled);
    final bt = await catalog.loadBt();
    library = _SearchLibrary(profile, catalog, bt);
    input = TextEditingController();
  });

  tearDown(() async {
    input.dispose();
    library.dispose();
    await folder.delete(recursive: true);
  });

  Future<void> launch(WidgetTester tester, OpenMovie onFilm) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: magazineTheme(false),
        home: Scaffold(
          body: MobileBrowser(key: key, library: library, searchController: input, onFilm: onFilm),
        ),
      ),
    );
    await tester.pump();
  }

  testWidgets('从发现页提交本机未收录的片名，切换至片库并显示在线结果', (tester) async {
    library.profile.remember = false;
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 720);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MobileApp(library: library));
    await tester.pumpAndSettle();
    const title = 'Remote Only';
    await tester.enterText(find.byType(TextField), title);
    await tester.pump(const Duration(milliseconds: 300));
    expect(requests, isEmpty);
    await tester.testTextInput.receiveAction(TextInputAction.search);
    for (var i = 0; i < 10 && !pending.containsKey(title); i++) {
      await tester.pump(const Duration(milliseconds: 80));
    }
    expect(pending, contains(title));
    pending[title]!.complete(_response(title));
    await tester.pumpAndSettle();
    expect(find.text('在线线路'), findsOneWidget);
    expect(
      find.byWidgetPredicate((w) => w is MobilePoster && w.film.title == title).hitTestable(),
      findsOneWidget,
    );
    expect(library.profile.queries, isEmpty);
  });

  testWidgets('键入仅查本地，提交精确词，重复提交去重，旧响应不能覆盖新搜索', (tester) async {
    Film? opened;
    await launch(tester, (film, {torrent}) => opened = film);
    input.text = 'Old Query';
    key.currentState!.search();
    await tester.pump();
    expect(requests, isEmpty);
    key.currentState!.submitOnline();
    key.currentState!.submitOnline();
    await tester.pump();
    expect(requests.where((uri) => uri.host == 'search-fixture.invalid'), hasLength(1));
    expect(pending, contains('Old Query'));
    expect(find.text('正在搜索片源…'), findsOneWidget);

    input.text = 'Remote Only';
    key.currentState!.search();
    key.currentState!.submitOnline();
    await tester.pump();
    expect(pending, contains('Remote Only'));
    pending['Old Query']!.complete(_response('Old Query'));
    pending['Remote Only']!.complete(_response('Remote Only'));
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(find.text('Old Query'), findsNothing);
    expect(find.byWidgetPredicate((w) => w is MobilePoster && w.film.title == 'Remote Only'), findsOneWidget);
    expect(find.text('在线线路'), findsOneWidget);
    expect(find.text('部分片源未完成 · 重试'), findsOneWidget);
    await tester.tap(find.byType(MobilePoster).first);
    expect(opened!.sources.single.verified, isTrue);
    expect(opened!.sources.single.url, 'https://media.example.org/fixture.mp4');
    input.clear();
    await tester.pump();
    expect(find.text('Remote Only'), findsNothing);
    expect(find.text('在线线路'), findsNothing);
  });

  testWidgets('输入电锯人即显示 BT，提交原词后普通线路和 BT 共用一张可打开的海报', (tester) async {
    Film? opened;
    BtTitle? bt;
    await launch(tester, (film, {torrent}) {
      opened = film;
      bt = torrent;
    });
    input.text = '电锯人';
    key.currentState!.search();
    await tester.pump();
    expect(requests, isEmpty);
    expect(tester.widget<MobilePoster>(find.byType(MobilePoster)).film.imdb, 'tt30472557');
    key.currentState!.submitOnline();
    await tester.pump();
    expect(pending.keys, ['电锯人']);
    const name = '链锯人剧场版：蕾塞篇';
    pending['电锯人']!.complete(_response(name, year: 2025, original: '剧场版链锯人蕾洁篇,ChainsawMan-TheMovie:RezeArc'));
    await tester.pumpAndSettle();
    expect(find.byType(MobilePoster), findsOneWidget);
    await tester.tap(find.byType(MobilePoster));
    expect(opened!.title, name);
    expect(opened!.sources.single.verified, isTrue);
    expect(bt!.imdb, 'tt30472557');
    expect(bt!.tiers, [2160]);
  });

  testWidgets('在线线路与本地同片合并，局部范围和离开片库清除联网结果', (tester) async {
    await launch(tester, (_, {torrent}) {});
    input.text = 'Interstellar';
    key.currentState!.search();
    key.currentState!.submitOnline();
    await tester.pump();
    pending['Interstellar']!.complete(_response('星际穿越', year: 2014, original: 'Interstellar'));
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 20));
    }
    final matching = find.byWidgetPredicate((w) => w is MobilePoster && w.film.title == '星际穿越');
    expect(matching, findsOneWidget);
    expect(tester.widget<MobilePoster>(matching).film.sources.any((s) => s.verified), isTrue);
    key.currentState!.leaveLibrary();
    await tester.pump();
    expect(find.text('在线线路'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('filter-范围')).hitTestable().first);
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ChoiceChip, '个人片库'));
    await tester.pumpAndSettle();
    final count = requests.length;
    key.currentState!.submitOnline();
    await tester.pump();
    expect(requests.length, count);
    expect(find.text('当前仅搜索个人片库'), findsOneWidget);
    await tester.tap(find.text('切至全部电影'));
    await tester.pumpAndSettle();
    expect(requests.length, count);
    expect(find.text('当前显示本地结果 · 提交后搜索片源'), findsOneWidget);
  });

  for (final ordinary in [false, true]) {
    testWidgets('联网结果遵守较早上映排序，普通目录 $ordinary', (tester) async {
      await launch(tester, (_, {torrent}) {});
      if (ordinary) {
        await tester.tap(find.byKey(const ValueKey('filter-范围')).hitTestable().first);
        await tester.pumpAndSettle();
        await tester.tap(find.widgetWithText(ChoiceChip, '普通目录'));
        await tester.pumpAndSettle();
      }
      input.text = 'Remote';
      key.currentState!.search();
      key.currentState!.submitOnline();
      await tester.pump();
      pending['Remote']!.complete(_responses([('Remote New', 2025), ('Remote Old', 2020)]));
      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(milliseconds: 20));
      }
      final sort = find.byKey(const ValueKey('filter-排序'));
      await tester.ensureVisible(sort);
      await tester.tap(sort);
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(ChoiceChip, '较早上映'));
      await tester.pumpAndSettle();
      final posters = tester.widgetList<MobilePoster>(find.byType(MobilePoster)).toList();
      expect(
        posters
            .map((poster) => poster.film.title)
            .where((title) => title == 'Remote Old' || title == 'Remote New'),
        ['Remote Old', 'Remote New'],
      );
    });
  }

  testWidgets('没有可搜索站点时提供选择片源，目录专用站点也不联网搜索', (tester) async {
    const directory = SourceRule(
      name: '目录站',
      url: 'https://directory-fixture.invalid/api.php',
      directoryOnly: true,
    );
    library.profile
      ..custom.add(directory)
      ..selectedSites = {directory.id};
    await launch(tester, (_, {torrent}) {});
    input.text = 'Remote';
    key.currentState!.search();
    key.currentState!.submitOnline();
    await tester.pumpAndSettle();
    expect(requests, isEmpty);
    expect(find.text('未启用可搜索片源，仅显示本地结果'), findsOneWidget);
    expect(find.widgetWithText(TextButton, '选择片源'), findsOneWidget);
  });
}
