import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:togata/catalog/models.dart';
import 'package:togata/environment.dart';
import 'package:togata/profile.dart';
import 'package:togata/ui/episodes.dart';
import 'package:togata/ui/theme.dart';

void main() {
  final series = Film(id: 'series:demo', title: '示例剧');
  Film episode(int n) => Film(id: 'episode:demo.$n', title: '示例剧 · 第${n}集');

  testWidgets('切换到 BT 时保留集号，在线刷新完成后仅更新在线分集', (tester) async {
    final profile = Profile(Paths('_work/episodes-test', '_work/episodes-test'));
    final bt = ValueNotifier(false);
    addTearDown(bt.dispose);
    final pending = Completer<List<Film>>();
    await tester.pumpWidget(
      MaterialApp(
        theme: magazineTheme(false),
        home: Scaffold(
          body: ValueListenableBuilder(
            valueListenable: bt,
            builder: (context, selected, _) => EpisodePicker.desktop(
              series,
              [episode(1)],
              profile,
              btEpisodes: selected ? [episode(1), episode(3)] : null,
              poster: const SizedBox(),
              toggle: () {},
              refresh: selected ? null : () => pending.future,
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.byTooltip('刷新选集'));
    await tester.pump();
    expect(find.text('正在刷新选集…'), findsOneWidget);
    bt.value = true;
    await tester.pump();
    expect(find.byTooltip('刷新选集'), findsNothing);
    expect(find.text('正在刷新选集…'), findsNothing);
    expect(find.text('第3集'), findsOneWidget);
    await tester.enterText(find.byType(TextField), '2');
    pending.complete([episode(1), episode(2)]);
    await tester.pumpAndSettle();
    expect(find.text('没有匹配的剧集。'), findsOneWidget);
    bt.value = false;
    await tester.pumpAndSettle();
    expect(find.text('第2集'), findsOneWidget);
    expect(find.text('第1集'), findsNothing);
    expect(find.byTooltip('刷新选集'), findsOneWidget);
  });
}
