import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:togata/catalog/catalog.dart';
import 'package:togata/mobile/library.dart';
import 'package:togata/mobile/player.dart';
import 'package:togata/mobile/widgets.dart';
import 'package:togata/profile.dart';
import 'package:togata/ui/theme.dart';

void main() {
  late Directory folder;
  late MobileLibrary library;
  setUp(() async {
    folder = await Directory.systemTemp.createTemp('togata-merged-detail-');
    library = await MobileLibrary.open(p.absolute('content'), folder.path);
    library.profile.online = true;
    library.profile.selectedSites = {'fixture'};
  });
  tearDown(() async {
    await library.shutdown();
    await folder.delete(recursive: true);
  });

  testWidgets('合并电影保留在线和 BT 播放及下载入口', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 800);
    addTearDown(tester.view.reset);
    final film = Film(
      id: 'fixture:film',
      title: '合并电影',
      sources: [MovieSource(provider: 'fixture', label: '在线线路', url: 'https://example.org/movie.mp4')],
    );
    final title = BtTitle(
      title: '合并电影',
      originalTitle: '',
      year: 2024,
      listings: [
        const BtListing(
          title: '合并电影',
          originalTitle: '',
          year: 2024,
          imdb: '',
          url: 'https://example.org/catalog',
          quality: '1080p',
          provider: 'YTS',
        ),
      ],
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: magazineTheme(false),
        home: MobileDetail(library, film, torrent: title),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('播放'), findsOneWidget);
    expect(find.text('系统播放器'), findsOneWidget);
    await tester.ensureVisible(find.text('播放线路'));
    expect(find.text('在线线路'), findsOneWidget);
    await tester.ensureVisible(find.text('目录标称 1080p'));
    expect(find.text('查看 BT 版本'), findsOneWidget);
    await tester.ensureVisible(find.text('下载'));
    await tester.tap(find.text('下载'));
    await tester.pumpAndSettle();
    expect(
      find.descendant(of: find.byType(BottomSheet), matching: find.textContaining('在线线路')),
      findsOneWidget,
    );
    expect(find.text('选择 BT 下载版本'), findsOneWidget);
  });

  testWidgets('选择剧集 BT 后主按钮打开选版本，仍可查看在线线路', (tester) async {
    final episode = Film(
      id: 'episode:fixture',
      title: '测试剧第一集',
      sources: [MovieSource(provider: 'fixture', label: '在线线路', url: 'https://example.org/episode.mp4')],
    );
    await tester.runAsync(() => library.torrents());
    await tester.pumpWidget(
      MaterialApp(theme: magazineTheme(false), home: MobileDetail(library, episode, preferBtEpisode: true)),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('播放'));
    await tester.pump();
    expect(find.byType(Dialog), findsOneWidget);
    expect(find.text('IMDb 编号'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('明确选择在线时忽略 BT 历史，未指定偏好时仍续播 BT', (tester) async {
    final route = MovieSource(provider: 'fixture', label: '在线线路', url: 'https://example.org/episode.mp4');
    final episode = Film(id: 'episode:history-bt', title: '测试剧第一集', sources: [route]);
    final bt = MovieSource(provider: 'BT', url: 'magnet:?xt=urn:btih:${'A' * 40}');
    library.profile.record(episode, 32, 600, source: HistorySource.capture(bt));
    await tester.pumpWidget(
      MaterialApp(theme: magazineTheme(false), home: MobileDetail(library, episode, preferBtEpisode: false)),
    );
    await tester.pumpAndSettle();
    expect(find.text('播放'), findsOneWidget);
    expect(find.text('继续播放'), findsNothing);
    expect(find.textContaining('继续播放将连接 BT 节点'), findsNothing);
    expect(find.byType(MobilePlayerPage), findsNothing);
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(MaterialApp(theme: magazineTheme(false), home: MobileDetail(library, episode)));
    await tester.pumpAndSettle();
    expect(find.text('继续播放'), findsOneWidget);
    expect(find.textContaining('继续播放将连接 BT 节点'), findsOneWidget);
    expect(find.byType(MobilePlayerPage), findsNothing);
  });

  testWidgets('明确选择 BT 时不采用在线历史', (tester) async {
    final route = MovieSource(provider: 'fixture', label: '在线线路', url: 'https://example.org/episode.mp4');
    final episode = Film(id: 'episode:history-online', title: '测试剧第一集', sources: [route]);
    library.profile.record(episode, 32, 600, source: HistorySource.capture(route));
    await tester.runAsync(() => library.torrents());
    await tester.pumpWidget(
      MaterialApp(theme: magazineTheme(false), home: MobileDetail(library, episode, preferBtEpisode: true)),
    );
    await tester.pumpAndSettle();
    expect(find.text('播放'), findsOneWidget);
    expect(find.text('继续播放'), findsNothing);
    await tester.tap(find.text('播放'));
    await tester.pumpAndSettle();
    expect(find.byType(Dialog), findsOneWidget);
    expect(find.byType(MobilePlayerPage), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('纯 BT 电影可以主动查找在线线路', (tester) async {
    library.profile.selectedSites = {};
    final film = Film(id: 'bt-film:fixture', title: '测试电影');
    await tester.pumpWidget(MaterialApp(theme: magazineTheme(false), home: MobileDetail(library, film)));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('查找线路'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('查找线路'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('请先勾选片源，再查找线路。'));
    expect(find.text('请先勾选片源，再查找线路。'), findsOneWidget);
    expect(find.byType(MobilePlayerPage), findsNothing);
  });
}
