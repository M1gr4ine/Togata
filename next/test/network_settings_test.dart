import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:togata_next/catalog/catalog.dart';
import 'package:togata_next/desk.dart';
import 'package:togata_next/desktop.dart';
import 'package:togata_next/environment.dart';
import 'package:togata_next/profile.dart';
import 'package:togata_next/ui/settings.dart';
import 'package:togata_next/ui/theme.dart';

class _Desktop extends Fake implements Desktop {}

class _Profile extends Profile {
  _Profile() : super(Paths('.', '.', offlineCovers: true));

  @override
  Future<void> save() async {}
}

void main() {
  testWidgets('网络加速快捷设置保留单站与 HLS 选择，关闭不生效，恢复系统清除覆盖', (tester) async {
    tester.view.physicalSize = const Size(800, 530);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final profile = _Profile();
    profile.networkRules.addAll({'image.tmdb.org': 0, CatalogWeb.hlsRule: 2});
    final desk = FilmDesk(profile.paths, profile);
    addTearDown(desk.shutdown);
    await tester.pumpWidget(
      MaterialApp(
        theme: magazineTheme(false),
        home: Scaffold(
          body: Settings(desk, _Desktop(), onAppearance: (_) {}, quit: () async {}),
        ),
      ),
    );
    Future<void> tap(String text) async {
      await tester.tap(find.text(text));
      await tester.pumpAndSettle();
    }

    await tap('片源');
    await tap('网络加速');
    await tap('内置分组自动择优');
    expect(desk.net.mode('archive.org'), 'system');
    await tester.tap(find.byTooltip('关闭 · Esc').last);
    await tester.pumpAndSettle();
    expect(desk.net.mode('archive.org'), 'system');
    await tap('网络加速');
    await tap('内置分组自动择优');
    await tap('保存线路规则');
    expect(desk.net.mode('archive.org'), 'auto');
    expect(desk.net.mode('image.tmdb.org'), 'system');
    expect(desk.net.mode('images.metahub.space'), 'auto');
    expect(profile.networkRules[CatalogWeb.hlsRule], 2);
    await tap('网络加速');
    await tap('恢复系统线路');
    await tap('保存线路规则');
    expect(profile.networkRules, isEmpty);
    expect(tester.takeException(), isNull);
  });
}
