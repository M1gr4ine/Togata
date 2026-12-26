import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:togata/desk.dart';
import 'package:togata/desktop.dart';
import 'package:togata/environment.dart';
import 'package:togata/portable/settings.dart';
import 'package:togata/profile.dart';
import 'package:togata/sync/settings.dart';
import 'package:togata/ui/settings.dart';
import 'package:togata/ui/theme.dart';

class _Window extends Fake implements Desktop {}

void main() {
  late Directory temp;
  late Paths paths;
  setUp(() async {
    temp = await Directory.systemTemp.createTemp('togata-privacy-');
    paths = Paths(temp.path, temp.path);
  });
  tearDown(() async => temp.delete(recursive: true));

  for (final mobile in [true, false]) {
    testWidgets('打开${mobile ? "手机" : "桌面"}同步与迁移页不建立连接、不读密钥、不改资料', (tester) async {
      final profile = Profile(paths);
      final desk = FilmDesk(paths, profile);
      addTearDown(desk.shutdown);
      if (mobile) {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(360, 720);
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
      }
      await tester.pumpWidget(
        MaterialApp(
          theme: magazineTheme(false),
          home: Scaffold(
            body: mobile
                ? Builder(
                    builder: (ctx) => Column(
                      children: [
                        TextButton(
                          onPressed: () => showSyncSettings(ctx, profile),
                          child: const Text('跨设备同步'),
                        ),
                        TextButton(
                          onPressed: () => showPortableSettings(ctx, paths),
                          child: const Text('迁移翻译 API'),
                        ),
                      ],
                    ),
                  )
                : Settings(desk, _Window(), onAppearance: (_) {}, quit: () async {}),
          ),
        ),
      );
      Future<void> tap(String label) async {
        await tester.tap(find.text(label).hitTestable().last);
        await tester.pumpAndSettle();
      }

      if (!mobile) await tap('存储与隐私');
      await tap('跨设备同步');
      expect(find.textContaining('默认关闭。'), findsOneWidget);
      expect(find.text('预览同步'), findsOneWidget);
      expect(find.text('确认同步'), findsNothing);
      expect(find.byType(SwitchListTile), findsNothing);
      for (final field in tester.widgetList<EditableText>(find.byType(EditableText))) {
        expect(field.controller.text, isEmpty);
      }
      await tap('关闭');
      await tap('迁移翻译 API');
      expect(find.textContaining('密钥默认不迁移'), findsOneWidget);
      expect(find.text('导出本机配置'), findsOneWidget);
      expect(find.text(mobile ? '选择迁移文件' : '从剪贴板导入'), findsOneWidget);
      expect(find.byType(EditableText), findsNothing);
      expect(temp.listSync(), isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }
}
