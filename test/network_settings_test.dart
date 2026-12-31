import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:togata/catalog/catalog.dart';
import 'package:togata/catalog/protection.dart';
import 'package:togata/desk.dart';
import 'package:togata/desktop.dart';
import 'package:togata/environment.dart';
import 'package:togata/profile.dart';
import 'package:togata/ui/network_settings.dart';
import 'package:togata/ui/settings.dart';
import 'package:togata/ui/settings_ui.dart';
import 'package:togata/ui/theme.dart';

class _Desktop extends Fake implements Desktop {}

class _Profile extends Profile {
  _Profile() : super(Paths('.', '.', offlineCovers: true));

  @override
  Future<void> save() async {}
}

void main() {
  test('统一线路摘要标出自定义，单独开启 BT 进阶或切网选项不误报跟随系统', () {
    final net = CatalogWeb({}, 'offline');
    addTearDown(net.dispose);
    expect(networkSummary(net, const BtNetwork()), '自定义 · 跟随系统');
    expect(networkSummary(net, const BtNetwork(allowNetworkChange: true)), '自定义');
    expect(networkSummary(net, const BtNetwork(listen: true)), '自定义');
  });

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
        theme: magazineTheme(false).copyWith(platform: TargetPlatform.windows),
        home: Scaffold(body: Settings(desk, _Desktop(), quit: () async {})),
      ),
    );
    Future<void> tap(String text) async {
      await tester.ensureVisible(find.text(text));
      await tester.pumpAndSettle();
      await tester.tap(find.text(text));
      await tester.pumpAndSettle();
    }

    expect(find.widgetWithText(SettingsSwitch, '提前准备片头'), findsOneWidget);
    expect(find.textContaining('基础防护已暂停预读'), findsOneWidget);
    expect(tester.widget<SettingsSwitch>(find.widgetWithText(SettingsSwitch, '提前准备片头')).onChanged, isNull);
    final api = find.widgetWithText(SettingsRow, '字幕翻译 API');
    expect(find.descendant(of: api, matching: find.byIcon(Icons.translate)), findsOneWidget);
    expect(find.descendant(of: api, matching: find.textContaining('服务商、模型和密钥')), findsOneWidget);
    await tap('片源');
    await tap('网络加速');
    expect(
      tester
          .widget<SegmentedButton<NetworkProtection>>(find.byType(SegmentedButton<NetworkProtection>))
          .selected,
      {NetworkProtection.basic},
    );
    expect(find.text('普通 HLS 播放'), findsNothing);
    expect(desk.net.mode('rutor.info'), 'system');
    await tap('自定义');
    expect(find.textContaining('直连出口 IP'), findsOneWidget);
    await tester.scrollUntilVisible(find.text('海报'), 160, scrollable: find.byType(Scrollable).last);
    await tester.pumpAndSettle();
    expect(find.text('1 项单站设置'), findsOneWidget);
    await tester.drag(find.text('海报'), const Offset(0, 700));
    await tester.pumpAndSettle();
    await tap('全部自动择优');
    expect(desk.net.mode('suoniapi.com'), 'system');
    expect(profile.btNetwork.autoPlayback, isFalse);
    await tester.tap(find.byTooltip('关闭 · Esc').last);
    await tester.pumpAndSettle();
    expect(desk.net.mode('suoniapi.com'), 'system');
    expect(profile.basicProtection, isTrue);
    await tap('网络加速');
    await tap('自定义');
    await tap('全部自动择优');
    await tap('保存线路规则');
    expect(profile.basicProtection, isFalse);
    expect(desk.net.mode('suoniapi.com'), 'auto');
    expect(desk.net.mode('image.tmdb.org'), 'system');
    expect(desk.net.mode('images.metahub.space'), 'auto');
    expect(desk.net.mode('rutor.info'), 'direct');
    expect(profile.networkRules[CatalogWeb.hlsRule], 2);
    expect(profile.btNetwork.autoPlayback, isTrue);
    await tap('网络加速');
    await tap('恢复系统线路');
    await tap('恢复');
    await tap('保存线路规则');
    expect(profile.networkRules, isEmpty);
    expect(profile.btNetwork.autoPlayback, isFalse);
    await tap('网络加速');
    await tester.scrollUntilVisible(find.text('普通 HLS 播放'), 100, scrollable: find.byType(Scrollable).last);
    await tap('普通 HLS 播放');
    await tester.tap(find.byKey(const ValueKey('${CatalogWeb.hlsRule}/1')));
    await tester.pumpAndSettle();
    final bt = find.text('BT 播放择优');
    await tester.ensureVisible(bt);
    await tester.pumpAndSettle();
    await tester.tap(bt);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    expect(profile.networkRules, {CatalogWeb.hlsRule: 1});
    expect(profile.btNetwork.autoPlayback, isTrue);
    expect(tester.takeException(), isNull);
  });
}
