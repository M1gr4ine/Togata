import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:togata/catalog/catalog.dart';
import 'package:togata/desk.dart';
import 'package:togata/desktop.dart';
import 'package:togata/environment.dart';
import 'package:togata/player/engine.dart';
import 'package:togata/profile.dart';
import 'package:togata/transport.dart';
import 'package:togata/ui/settings.dart';
import 'package:togata/ui/theme.dart';

class _Window extends Fake implements Desktop {}

void main() {
  test('Windows 播放、按流量核验、本地种子与 V2 都复用共享 Rust 核心', () {
    final paths = Paths(p.absolute('_work', 'windows-port'), p.absolute('_work', 'windows-port', 'profile'));
    final desk = FilmDesk(paths, Profile(paths));
    addTearDown(desk.shutdown);
    BtOption input(String address) =>
        BtOption(name: '影片', provider: '磁力', quality: '1080p', magnet: address);
    final v1 = input('magnet:?xt=urn:btih:0123456789ABCDEF0123456789ABCDEF01234567');
    expect(desk.btTransport(v1), isA<RustBt>());
    final probe = desk.btTransport(v1, probe: true);
    expect(probe, same(desk.media));
    expect(desk.btTransport(input(r'D:\电影\影片.torrent')), same(probe));
    final v2 = 'urn:btmh:1220' + 'a' * 64;
    expect(desk.btTransport(input('magnet:?xt=$v2')), same(probe));
    expect(desk.btTransport(input('${v1.magnet}&xt=${Uri.encodeComponent(v2)}')), same(probe));
    expect(desk.btTransport(v1), same(desk.media));
  });

  test('Mac 应用包只提供片库和中继，资料跨版本保留并支持 --profile', () async {
    final root = Directory(p.absolute('_work', 'macos-port'))..createSync(recursive: true);
    final home = await root.createTemp('用户 ');
    addTearDown(() => home.delete(recursive: true));
    final contents = p.join(home.path, '程序', 'Togata.app', 'Contents');
    final binary = p.join(contents, 'MacOS', 'Togata');
    Paths launch(List<String> args) => Paths.fromArgs(args, executable: binary, macOSHome: home.path);
    final paths = launch([]);
    expect(paths.profile, p.join(home.path, 'Library', 'Application Support', 'Togata'));
    expect(paths.content, p.join(contents, 'Resources', 'content'));
    final desk = FilmDesk(paths, await Profile.open(paths));
    try {
      expect(desk.streams.executable, p.join(contents, 'MacOS', 'togata-stream'));
      expect(desk.streams.arguments, ['--catalog', paths.content]);
      expect(desk.media, isA<RustBt>());
      desk.profile.light = true;
      await desk.profile.save();
    } finally {
      await desk.shutdown();
    }
    expect(Directory(contents).existsSync(), isFalse);
    final moved = Paths.fromArgs([], executable: p.join(home.path, '新版', 'Togata'), macOSHome: home.path);
    expect(Profile.read(moved).light, isTrue);
    final custom = p.join(home.path, '新资料');
    expect(launch(['--profile', custom]).profile, custom);
    expect(() => launch(['--profile', '相对路径']), throwsFormatException);
  });

  test('播放器区分 macOS 绝对路径和网络地址', () {
    expect(isDesktopFile('/Volumes/影片/电影 1.mp4', macOS: true), isTrue);
    for (final path in ['relative.mp4', '//host/film.mp4', 'file:///film.mp4', 'https://site/movie.m3u8']) {
      expect(isDesktopFile(path, macOS: true), isFalse);
    }
    expect(isDesktopFile('/Volumes/影片/电影.mp4', macOS: false), isFalse);
    expect(isDesktopFile(r'D:\影片\电影.mp4', macOS: false), isTrue);
  });

  testWidgets('Mac 设置展示本机资料目录和 Mac 正式版更新入口', (tester) async {
    final paths = Paths('Togata.app/Contents/MacOS', '/Users/demo/测试资料', macOS: true);
    final desk = FilmDesk(paths, Profile(paths));
    addTearDown(desk.shutdown);
    await tester.pumpWidget(
      MaterialApp(
        theme: magazineTheme(false),
        home: Scaffold(
          body: Settings(desk, _Window(), onAppearance: (_) {}, quit: () async {}),
        ),
      ),
    );
    await tester.tap(find.text('存储与隐私'));
    await tester.pumpAndSettle();
    expect(find.text('跨设备同步'), findsOneWidget);
    expect(find.text('迁移翻译 API'), findsOneWidget);
    await tester.drag(find.text('跨设备同步'), const Offset(0, -480));
    await tester.pumpAndSettle();
    expect(find.text(paths.profile), findsOneWidget);
    await tester.drag(find.text(paths.profile), const Offset(0, 650));
    await tester.pumpAndSettle();
    await tester.tap(find.text('关于'));
    await tester.pumpAndSettle();
    expect(find.textContaining('macOS 正式版'), findsOneWidget);
    expect(find.text('检查更新'), findsOneWidget);
  });
}
