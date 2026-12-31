import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:togata/catalog/models.dart';
import 'package:togata/environment.dart';
import 'package:togata/profile.dart';
import 'package:togata/ui/episodes.dart';
import 'package:togata/ui/theme.dart';

void main() {
  final series = Film(id: 'series', title: '示例剧', year: 2025, genres: ['国产剧']);

  final show = series.copyWith(id: 'series:demo');
  Film part(String label) => Film(
    id: 'episode:demo.${stableId(label)}',
    title: '${show.title} · $label',
    year: show.year,
    indexed: true,
  );

  testWidgets('窄屏显示上次进度，切换来源只选择当前清单的同一集', (tester) async {
    await tester.binding.setSurfaceSize(const Size(320, 400));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final previous = part('第28集');
    final local = previous.copyWith(poster: 'current');
    final profile = Profile(Paths('_work/episodes-test', '_work/episodes-test'))..record(previous, 121, 600);
    await tester.pumpWidget(MaterialApp(theme: magazineTheme(false), home: const Scaffold()));
    final selected = chooseEpisode(
      tester.element(find.byType(Scaffold)),
      show,
      [part('第1集')],
      profile,
      btEpisodes: [part('第1集'), local],
    );
    await tester.pumpAndSettle();
    expect(find.text('上次看到 第28集 · 02:01'), findsOneWidget);
    expect(find.text('当前片源暂无这一集。'), findsOneWidget);
    expect(find.text('继续观看 · 第28集'), findsNothing);
    await tester.tap(find.text('BT 片源'));
    await tester.pumpAndSettle();
    expect(find.text('上次看到 02:01'), findsOneWidget);
    await tester.tap(find.text('继续观看 · 第28集'));
    await tester.pumpAndSettle();
    expect(await selected, same(local));
  });

  testWidgets('桌面按刷新后的实际目录接着看，末集可重看，搜索时不干扰选集', (tester) async {
    final current = part('第3-4集');
    final next = part('重逢篇');
    final profile = Profile(Paths('_work/episodes-test', '_work/episodes-test'))
      ..record(current, 600, 600, finished: true);
    await tester.pumpWidget(MaterialApp(theme: magazineTheme(true), home: const Scaffold()));
    final selected = Navigator.of(tester.element(find.byType(Scaffold))).push<Film>(
      MaterialPageRoute(
        builder: (_) => Scaffold(
          body: EpisodePicker.desktop(
            show,
            [current],
            profile,
            poster: const SizedBox(),
            toggle: () {},
            refresh: () async => [current, next],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('第3-4集 已看完'), findsOneWidget);
    expect(find.text('重新观看 · 第3-4集'), findsOneWidget);
    await tester.tap(find.byTooltip('刷新选集'));
    await tester.pumpAndSettle();
    expect(find.text('下一集 · 重逢篇'), findsOneWidget);
    await tester.enterText(find.byType(TextField), '3');
    await tester.pumpAndSettle();
    expect(find.text('下一集 · 重逢篇'), findsNothing);
    expect(find.text('第3-4集'), findsOneWidget);
    await tester.enterText(find.byType(TextField), '');
    await tester.pumpAndSettle();
    await tester.tap(find.text('下一集 · 重逢篇'));
    await tester.pumpAndSettle();
    expect(await selected, same(next));
  });

  testWidgets('选集显示每集独立的观看进度并返回实际集号', (tester) async {
    await tester.binding.setSurfaceSize(const Size(320, 400));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final episodes = [
      for (var number = 2; number <= 40; number += 2)
        Film(id: 'episode-$number', title: '${series.title} · 第$number集', year: series.year),
    ];
    final profile = Profile(Paths('_work/episodes-test', '_work/episodes-test'))
      ..record(episodes[0], 30, 600)
      ..record(episodes[1], 600, 600);
    Film? selected;
    await tester.pumpWidget(
      MaterialApp(
        theme: magazineTheme(false),
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () async => selected = await chooseEpisode(context, series, episodes, profile),
              child: const Text('打开选集'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开选集'));
    await tester.pumpAndSettle();
    expect(find.text('第1集'), findsNothing);
    expect(find.text('第2集'), findsOneWidget);
    expect(find.text('第4集'), findsOneWidget);
    expect(find.text('看到 00:30'), findsOneWidget);
    expect(find.text('已看完'), findsOneWidget);
    await tester.scrollUntilVisible(
      find.text('第40集'),
      170,
      scrollable: find.byWidgetPredicate((w) => w is Scrollable && w.axisDirection == AxisDirection.down),
    );
    await tester.tap(find.text('第40集'));
    await tester.pumpAndSettle();
    expect(selected, same(episodes.last));
  });

  testWidgets('没有剧集时提示片源设置且关闭不会选择影片', (tester) async {
    final profile = Profile(Paths('_work/episodes-test', '_work/episodes-test'));
    var closed = false;
    await tester.pumpWidget(
      MaterialApp(
        theme: magazineTheme(true),
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () async => closed = await chooseEpisode(context, series, const [], profile) == null,
              child: const Text('打开选集'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开选集'));
    await tester.pumpAndSettle();
    expect(find.text('没有有效分集，可切换片源后再试。'), findsOneWidget);
    await tester.tap(find.byTooltip('关闭选集'));
    await tester.pumpAndSettle();
    expect(closed, isTrue);
  });

  testWidgets('按集号定位长剧的合并集，也可按篇名搜索并用键盘选中', (tester) async {
    await tester.binding.setSurfaceSize(const Size(320, 400));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final episodes = [
      for (var n = 1; n <= 2868; n++)
        if (n != 2002)
          Film(id: 'episode-$n', title: '${series.title} · ${n == 2001 ? '第2001-2002集' : '第$n集'}'),
      Film(id: 'episode-final', title: '${series.title} · 重逢篇'),
    ];
    final profile = Profile(Paths('_work/episodes-test', '_work/episodes-test'));
    Film? selected;
    await tester.pumpWidget(
      MaterialApp(
        theme: magazineTheme(false),
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () async => selected = await chooseEpisode(context, series, episodes, profile),
              child: const Text('打开选集'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开选集'));
    await tester.pumpAndSettle();
    final input = find.byType(TextField);
    addTearDown(tester.view.resetViewInsets);
    await tester.tap(input);
    tester.view.viewInsets = const FakeViewPadding(bottom: 220);
    await tester.pumpAndSettle();
    expect(tester.testTextInput.isVisible, isTrue);
    expect(find.byType(ActionRow).evaluate().length, lessThan(40));
    await tester.enterText(input, '２００２');
    await tester.pump();
    expect(find.text('第2001-2002集'), findsOneWidget);
    expect(find.text('第1集'), findsNothing);
    await tester.enterText(input, '第002集');
    await tester.pump();
    expect(find.text('第2集'), findsOneWidget);
    expect(find.text('第20集'), findsNothing);
    await tester.enterText(input, '重逢');
    await tester.pump();
    expect(find.text('重逢篇'), findsOneWidget);
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();
    expect(selected, same(episodes.last));
  });

  testWidgets('刷新出错保留原剧集，重试成功后更新列表，未知年份留空', (tester) async {
    final undated = series.copyWith(year: 0);
    final first = Film(id: 'episode-1', title: '${series.title} · 第1集');
    final second = Film(id: 'episode-2', title: '${series.title} · 第2集');
    final profile = Profile(Paths('_work/episodes-test', '_work/episodes-test'));
    final pending = Completer<List<Film>>();
    var attempts = 0;
    await tester.pumpWidget(
      MaterialApp(
        theme: magazineTheme(true),
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => chooseEpisode(
                context,
                undated,
                [first],
                profile,
                refresh: () => ++attempts == 1 ? pending.future : Future.value([first, second]),
              ),
              child: const Text('打开选集'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开选集'));
    await tester.pumpAndSettle();
    expect(find.text('国产剧   ·   可选 1 集'), findsOneWidget);
    final refresh = find.byWidgetPredicate((widget) => widget is IconButton && widget.tooltip == '刷新选集');
    await tester.tap(refresh);
    await tester.pump();
    expect(find.text('正在刷新选集…'), findsOneWidget);
    expect(tester.widget<IconButton>(refresh).onPressed, isNull);
    pending.completeError(const FormatException('外部错误详情'));
    await tester.pumpAndSettle();
    expect(find.text('刷新失败，请稍后再试。'), findsOneWidget);
    expect(find.text('外部错误详情'), findsNothing);
    expect(find.text('第1集'), findsOneWidget);
    await tester.tap(refresh);
    await tester.pumpAndSettle();
    expect(find.text('第2集'), findsOneWidget);
    expect(find.text('刷新失败，请稍后再试。'), findsNothing);
  });
}
