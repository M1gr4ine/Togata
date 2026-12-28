import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:togata/catalog/catalog.dart';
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
                          onPressed: () => showSyncSettings(
                            ctx,
                            profile,
                            mobile: const MethodChannel('app.togata/mobile'),
                          ),
                          child: const Text('跨设备同步'),
                        ),
                        TextButton(
                          onPressed: () => showPortableSettings(ctx, paths),
                          child: const Text('迁移翻译 API'),
                        ),
                      ],
                    ),
                  )
                : Settings(desk, _Window(), quit: () async {}),
          ),
        ),
      );
      Future<void> tap(String label) async {
        await tester.tap(find.text(label).hitTestable().last);
        await tester.pumpAndSettle();
      }

      if (!mobile) await tap('存储与隐私');
      await tap('跨设备同步');
      expect(find.text('Cloudflare'), findsOneWidget);
      expect(find.byType(TextField), findsNothing);
      await tap('WebDAV');
      expect(find.text('立即同步'), findsOneWidget);
      expect(find.text('确认同步'), findsNothing);
      expect(find.byType(SwitchListTile), findsNothing);
      for (final field in tester.widgetList<TextField>(find.byType(TextField))) {
        expect(field.controller?.text ?? '', isEmpty);
      }
      await tap('返回');
      await tap('关闭');
      await tap('迁移翻译 API');
      expect(find.text('导出本机配置'), findsOneWidget);
      expect(find.text(mobile ? '选择迁移文件' : '从剪贴板导入'), findsOneWidget);
      expect(find.byType(TextField), findsNothing);
      expect(temp.listSync(), isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  for (final (records, covers) in [(true, false), (false, true), (true, true)]) {
    testWidgets('桌面仅清理勾选项（记录 $records，封面 $covers），保留想看和截图', (tester) async {
      final data = Paths(Directory.current.path, temp.path, offlineCovers: true);
      final profile = Profile(data)..remember = false;
      final desk = FilmDesk(data, profile);
      addTearDown(desk.shutdown);
      await tester.runAsync(desk.load);
      final film = Film(id: 'film:local', title: '测试影片');
      final frame = Frame.capture(film, 45, 3600);
      profile
        ..record(film, 45, 3600)
        ..query(film.title)
        ..mark(frame)
        ..toggle(film);
      await tester.runAsync(profile.save);
      expect(Profile.read(data).last(film)?.resume, 45);
      final poster = File(p.join(data.cache, '${'a' * 64}.poster'));
      poster.createSync(recursive: true);
      poster.writeAsBytesSync(List.filled(64, 1));
      frame.file(data).createSync(recursive: true);
      await tester.pumpWidget(
        MaterialApp(
          theme: magazineTheme(false),
          home: Scaffold(body: Settings(desk, _Window(), quit: () async {})),
        ),
      );
      Future<void> tap(String label) async {
        await tester.tap(find.text(label));
        await tester.pumpAndSettle();
      }

      await tap('存储与隐私');
      await tap('清理记录与缓存');
      await tap('观看与搜索记录');
      await tap('取消');
      expect(profile.last(film)?.resume, 45);
      await tap('清理记录与缓存');
      expect(tester.widget<FilledButton>(find.widgetWithText(FilledButton, '清理所选')).onPressed, isNull);
      if (records) await tap('观看与搜索记录');
      if (covers) await tap('封面缓存');
      await tap('清理所选');
      final done = find.text('已清理所选内容。');
      for (var i = 0; i < 100 && done.evaluate().isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump();
      }
      expect(done, findsOneWidget);
      final saved = Profile.read(data);
      expect(saved.history.isEmpty, records);
      expect(saved.queries.isEmpty, records);
      expect(saved.frames.isEmpty, records);
      expect(poster.existsSync(), !covers);
      expect(frame.file(data).existsSync(), isTrue);
      expect(saved.saved(film), isTrue);
    });
  }
}
