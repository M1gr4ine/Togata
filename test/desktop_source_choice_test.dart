import 'dart:io';
import 'dart:ui' show PointerDeviceKind;

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:togata/catalog/catalog.dart';
import 'package:togata/desk.dart';
import 'package:togata/desktop.dart';
import 'package:togata/environment.dart';
import 'package:togata/profile.dart';
import 'package:togata/ui/artwork.dart';
import 'package:togata/ui/studio.dart';
import 'package:togata/ui/theme.dart';

class _Window extends Fake implements Desktop {
  @override
  bool get maximized => false;
}

class _Studio extends Studio {
  const _Studio({required super.desk, required super.desktop, required super.appearance});

  @override
  StudioState createState() => _ChoiceState();
}

// Stop at the ticket handed to the player, before loading the native engine.
class _ChoiceState extends StudioState {
  @override
  Widget build(BuildContext context) => watching == null ? super.build(context) : const SizedBox.shrink();
}

void main() {
  testWidgets('桌面首页同剧只显示一张继续观看卡片，回看时显示实际集数并可继续', (tester) async {
    final folder = Directory.systemTemp.createTempSync('togata-continue-show-');
    final paths = Paths(Directory.current.path, folder.path, offlineCovers: true);
    final profile = Profile(paths)
      ..selectedSites = {}
      ..qualityPicked = true
      ..warmup = false;
    final desk = FilmDesk(paths, profile);
    final theme = ValueNotifier(false);
    try {
      await tester.runAsync(() async {
        await desk.load();
        await desk.indexSites();
        await desk.torrents();
      });
      final catalog = desk.catalog;
      final show = catalog.seriesCards(catalog.recommended).firstWhere((s) => s.title == '琅琊榜');
      final episodes = catalog.btEpisodesOf(show);
      profile
        ..record(episodes[8], 65, 2400)
        ..record(episodes[2], 125, 2400);
      await tester.pumpWidget(
        MaterialApp(
          theme: magazineTheme(false),
          home: _Studio(desk: desk, desktop: _Window(), appearance: theme),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byWidgetPredicate((w) => w is Poster && w.movie.id == show.id), findsOneWidget);
      expect(find.byWidgetPredicate((w) => w is Poster && w.movie.isEpisode), findsNothing);
      final label = find.text('看到第3集 · 02:05');
      await tester.tap(label);
      await tester.pumpAndSettle();
      expect(find.text('继续观看 · 第3集'), findsOneWidget);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      theme.dispose();
      await tester.runAsync(desk.shutdown);
      folder.deleteSync(recursive: true);
    }
  });

  testWidgets('固定画质时，只有目录标称画质的 BT 记录仍可从首页继续观看', (tester) async {
    final folder = Directory.systemTemp.createTempSync('togata-bt-grade-');
    final paths = Paths(Directory.current.path, folder.path, offlineCovers: true);
    final profile = Profile(paths)
      ..selectedSites = {}
      ..qualityPicked = true
      ..tier = 1080
      ..warmup = false;
    final desk = FilmDesk(paths, profile);
    final theme = ValueNotifier(false);
    try {
      await tester.runAsync(() async {
        await desk.load();
        await desk.indexSites();
        await desk.torrents();
      });
      final title = desk.bt!.titles.firstWhere((t) => t.includes(1080));
      profile.record(title.film, 300, 7200);
      expect(profile.measurements, isEmpty);
      await tester.pumpWidget(
        MaterialApp(
          theme: magazineTheme(false),
          home: _Studio(desk: desk, desktop: _Window(), appearance: theme),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byWidgetPredicate((w) => w is Poster && w.movie.id == title.id), findsOneWidget);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      theme.dispose();
      await tester.runAsync(desk.shutdown);
      folder.deleteSync(recursive: true);
    }
  });

  testWidgets('首页继续观看先选源，显式在线播放不被上次 BT 记录接管', (tester) async {
    final folder = Directory.systemTemp.createTempSync('togata-source-choice-');
    final paths = Paths(Directory.current.path, folder.path, offlineCovers: true);
    final profile = Profile(paths)
      ..selectedSites = {}
      ..warmup = false;
    final desk = FilmDesk(paths, profile);
    final theme = ValueNotifier(false);
    try {
      await tester.runAsync(() async {
        await desk.load();
        await desk.indexSites();
        await desk.torrents();
      });
      final online = MovieSource(label: '在线样片', url: 'https://fixture.invalid/movie.mp4');
      final film = Film(id: 'feature:choice', title: '选源样片', year: 2025, sources: [online]);
      final bt = MovieSource(provider: 'BT', url: 'magnet:?xt=urn:btih:${'A' * 40}');
      profile.record(film, 300, 7200, source: HistorySource.capture(bt));
      expect(profile.resumeSource(film)?.bt, isTrue);
      await tester.pumpWidget(
        MaterialApp(
          theme: magazineTheme(false),
          home: _Studio(desk: desk, desktop: _Window(), appearance: theme),
        ),
      );
      await tester.pumpAndSettle();
      final state = tester.state<StudioState>(find.byType(_Studio));
      await tester.tap(find.byType(Poster), kind: PointerDeviceKind.mouse);
      await tester.pumpAndSettle();
      expect(state.watching, isNull);
      expect(find.textContaining('继续上次版本'), findsOneWidget);
      final route = find.textContaining('在线样片');
      await tester.ensureVisible(route);
      await tester.tap(route);
      await tester.pumpAndSettle();
      final ticket = state.watching!;
      expect(ticket.route, same(online));
      expect(ticket.torrent, isFalse);
      expect(ticket.fromHistory, isFalse);
      expect(profile.last(film)?.resume, 300);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      theme.dispose();
      await tester.runAsync(desk.shutdown);
      folder.deleteSync(recursive: true);
    }
  });
}
