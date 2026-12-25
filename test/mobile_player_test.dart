import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import 'package:togata/catalog/catalog.dart';
import 'package:togata/environment.dart';
import 'package:togata/mobile/library.dart';
import 'package:togata/mobile/media.dart';
import 'package:togata/mobile/player.dart';
import 'package:togata/profile.dart';
import 'package:togata/ui/theme.dart';

class _TestLibrary extends ChangeNotifier implements MobileLibrary {
  _TestLibrary(this.real);
  final MobileLibrary real;
  @override
  Paths get paths => real.paths;
  @override
  Profile get profile => real.profile;
  @override
  String? internalUrl(Film film, MovieSource route) => real.internalUrl(film, route);
  @override
  Future<void> remember(Film film, int positionMs, int durationMs, {bool finished = false}) async {
    real.profile.record(film, positionMs / 1000, durationMs / 1000, finished: finished);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temp;
  late MobileLibrary library;
  late Film short;
  const bridge = MethodChannel('app.togata/player');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  setUp(() async {
    temp = await Directory.systemTemp.createTemp('togata-player-test-');
    library = await MobileLibrary.open(p.absolute('content'), temp.path);
    short = library.catalog.spotlight.firstWhere(
      (f) => f.sources.any((s) => s.url == 'videos/dailydweebs.mp4'),
    );
  });
  tearDown(() async {
    messenger.setMockMethodCallHandler(bridge, null);
    messenger.setMockMethodCallHandler(mobileMedia, null);
    await library.shutdown();
    await temp.delete(recursive: true);
  });

  test('内置播放器限制未核验线路，允许随附电影和合法 BT 版本', () {
    expect(library.internalUrl(short, short.sources.first), endsWith('dailydweebs.mp4'));
    final studio = library.catalog.spotlight.first;
    expect(library.internalUrl(studio, studio.sources.first), startsWith('https://'));
    final source = MovieSource(url: 'https://example.org/film.m3u8', hls: true);
    expect(library.internalUrl(short, source), isNull);
    expect(library.internalUrl(short, source.copyWith(verified: true)), source.url);
    expect(
      library.internalUrl(short, source.copyWith(verified: true, url: 'https://127.0.0.1/film.m3u8')),
      isNull,
    );
    expect(library.internalUrl(short, MovieSource(provider: 'BT', url: 'magnet:?xt=bad')), isNull);
    const link = 'magnet:?xt=urn:btih:0123456789ABCDEF0123456789ABCDEF01234567';
    expect(library.internalUrl(short, MovieSource(provider: 'BT', url: '$link&tr=other')), link);
  });

  test('HLS 核验从媒体引擎读取画面和时长，未通过不标记成功', () async {
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(mobileMedia, (call) async {
      calls.add(call);
      if (calls.length == 1) return {'width': 1920, 'height': 1080, 'duration': 5280, 'codec': 'video/avc'};
      return {'width': 0, 'height': 0};
    });
    final input = MovieSource(url: 'https://example.org/origin.m3u8');
    final measured = await probeMobileSource(input, 0);
    expect(calls.single.method, 'probe');
    expect(calls.single.arguments['hls'], isTrue);
    expect(measured.durationSeconds, 5280);
    expect(measured.measured, isTrue);
    expect(measured.tier, 1080);
    await expectLater(probeMobileSource(input, 0), throwsFormatException);
    await expectLater(
      probeMobileSource(MovieSource(url: 'http://localhost/index.m3u8'), 0),
      throwsFormatException,
    );
    expect(calls.length, 2);
  });

  test('保留播放器核验失败的网络提示', () async {
    const message = '连不上视频服务器，请检查网络或 VPN 线路。';
    messenger.setMockMethodCallHandler(mobileMedia, (call) async {
      throw PlatformException(code: 'probe', message: message);
    });
    await expectLater(
      probeMobileSource(MovieSource(url: 'https://example.org/origin.m3u8'), 0),
      throwsA(isA<FormatException>().having((error) => error.message, 'message', message)),
    );
  });

  test('重开资料保留已选片源、想看和真实进度，结束后下次从头播放', () async {
    final selected = {archiveProviderId, library.catalog.rules.first.id};
    await library.setSources(selected);
    await library.toggle(short);
    await library.remember(short, 20540, 60000);
    await library.shutdown();
    library = await MobileLibrary.open(p.absolute('content'), temp.path);
    expect(library.enabled, selected);
    expect(library.profile.saved(short), isTrue);
    expect(library.profile.last(short)?.resume, 20.54);
    await library.remember(short, 60000, 60000, finished: true);
    expect(library.profile.last(short)?.resume, 0);
  });

  for (final size in [const Size(320, 640), const Size(800, 360)]) {
    testWidgets('内置播放暂停、拖动、变速、切轨、关闭与续播 $size', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      final fake = _TestLibrary(library);
      addTearDown(fake.dispose);
      final events = <MethodCall>[];
      var playing = true, position = 5200;
      messenger.setMockMethodCallHandler(bridge, (call) async {
        if (call.method != 'state') events.add(call);
        switch (call.method) {
          case 'open':
            return 707;
          case 'pause':
            playing = false;
          case 'play':
            playing = true;
          case 'seek':
            position = call.arguments['positionMs'];
          case 'state':
            return {
              'positionMs': position,
              'durationMs': 60000,
              'bufferedMs': 40000,
              'playing': playing,
              'buffering': false,
              'ended': false,
              'error': '',
              'aspect': 16 / 9,
              'textTracks': [
                {'label': '中文', 'id': 't:1', 'selected': true},
              ],
              'subtitle': '内封内容',
              'audioTracks': [
                {'label': '原声', 'id': 'a:0', 'selected': true},
              ],
            };
        }
        return null;
      });
      Future<void> page() async {
        await tester.pumpWidget(
          MaterialApp(
            theme: magazineTheme(false),
            home: MobilePlayerPage(library: fake, film: short, routes: [short.sources.first]),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 260));
      }

      Future<void> tap(Finder finder) async {
        await tester.tap(finder.hitTestable().first);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
      }

      await page();
      expect(events.first.arguments['positionMs'], 0);
      expect(find.text('内封内容'), findsNothing);
      expect(tester.widget<Texture>(find.byType(Texture)).textureId, 707);
      await tap(find.byTooltip('暂停'));
      expect(playing, isFalse);
      await tap(find.byTooltip('前进 10 秒'));
      expect(position, 15200);
      await tester.dragFrom(Offset(50, size.height * .32), Offset(size.width * .3, 0));
      await tester.pump(const Duration(milliseconds: 260));
      expect(position, greaterThan(15200));
      await tap(find.text('1×'));
      await tap(find.byTooltip('加速'));
      expect(events.last.arguments['speed'], 1.25);
      await tap(find.byTooltip('关闭'));
      await tap(find.byTooltip('字幕'));
      await tap(find.text('中文'));
      expect(events.last.arguments['id'], 't:1');
      expect(find.text('内封内容'), findsOneWidget);
      await tap(find.byTooltip('音轨'));
      await tap(find.text('原声'));
      expect(events.last.arguments['id'], 'a:0');
      await tester.pumpWidget(const SizedBox.shrink());
      expect(events.last.method, 'close');
      expect(library.profile.last(short)?.resume, position / 1000);
      await page();
      expect(events.last.arguments['positionMs'], position);
      await tester.pumpWidget(const SizedBox.shrink());
      expect(tester.takeException(), isNull);
    });
  }
}
