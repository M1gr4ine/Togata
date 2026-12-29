import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:togata/catalog/catalog.dart';
import 'package:togata/desk.dart';
import 'package:togata/desktop.dart';
import 'package:togata/environment.dart';
import 'package:togata/profile.dart';
import 'package:togata/ui/settings.dart';
import 'package:togata/ui/theme.dart';

class _Desktop extends Fake implements Desktop {}

class _Profile extends Profile {
  _Profile() : super(Paths('.', '.', offlineCovers: true));

  @override
  Future<void> save() async {}
}

void main() {
  testWidgets('网络加速快捷设置开启 BT 并保留固定直连，关闭不生效，恢复系统清除覆盖', (tester) async {
    tester.view.physicalSize = const Size(800, 530);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final profile = _Profile();
    profile.networkRules.addAll({'image.tmdb.org': 0, 'group:BT 目录': 2, CatalogWeb.hlsRule: 2});
    final desk = FilmDesk(profile.paths, profile);
    addTearDown(desk.shutdown);
    await tester.pumpWidget(
      MaterialApp(
        theme: magazineTheme(false),
        home: Scaffold(body: Settings(desk, _Desktop(), quit: () async {})),
      ),
    );
    Future<void> tap(String text) async {
      await tester.tap(find.text(text));
      await tester.pumpAndSettle();
    }

    expect(find.text('首选画质'), findsOneWidget);
    expect(find.text('按画质找片'), findsNothing);
    expect(find.textContaining('停在海报上时'), findsOneWidget);
    final api = find.widgetWithText(ActionRow, '字幕翻译 API');
    expect(find.descendant(of: api, matching: find.byIcon(Icons.translate)), findsOneWidget);
    expect(find.descendant(of: api, matching: find.textContaining('服务商、模型和密钥')), findsOneWidget);
    await tap('片源');
    await tap('网络加速');
    expect(find.textContaining('直连出口 IP'), findsOneWidget);
    expect(find.textContaining('单站设置'), findsOneWidget);
    await tap('全部自动择优');
    expect(desk.net.mode('suoniapi.com'), 'system');
    expect(profile.btNetwork.autoPlayback, isFalse);
    await tester.tap(find.byTooltip('关闭 · Esc').last);
    await tester.pumpAndSettle();
    expect(desk.net.mode('suoniapi.com'), 'system');
    await tap('网络加速');
    await tap('全部自动择优');
    await tap('保存线路规则');
    expect(desk.net.mode('suoniapi.com'), 'auto');
    expect(desk.net.mode('image.tmdb.org'), 'system');
    expect(desk.net.mode('images.metahub.space'), 'auto');
    expect(desk.net.mode('rutor.info'), 'direct');
    expect(profile.networkRules[CatalogWeb.hlsRule], 2);
    expect(profile.btNetwork.autoPlayback, isTrue);
    await tap('网络加速');
    await tap('恢复系统线路');
    await tap('保存线路规则');
    expect(profile.networkRules, isEmpty);
    expect(profile.btNetwork.autoPlayback, isFalse);
    await tap('网络加速');
    final hls = find.text('自动择优').first;
    await tester.ensureVisible(hls);
    await tester.tap(hls);
    final bt = find.text('BT 播放择优');
    await tester.ensureVisible(bt);
    await tester.tap(bt);
    await tap('保存线路规则');
    expect(profile.networkRules, {CatalogWeb.hlsRule: 1});
    expect(profile.btNetwork.autoPlayback, isTrue);
    expect(tester.takeException(), isNull);
  });
}
