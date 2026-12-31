import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import 'package:togata/catalog/catalog.dart';
import 'package:togata/catalog/protection.dart';
import 'package:togata/environment.dart';
import 'package:togata/mobile/library.dart';
import 'package:togata/mobile/media.dart';
import 'package:togata/mobile/player.dart';
import 'package:togata/mobile/translation.dart';
import 'package:togata/mobile/widgets.dart';
import 'package:togata/player/translation.dart';
import 'package:togata/profile.dart';
import 'package:togata/transport.dart';
import 'package:togata/ui/theme.dart';
import 'package:togata/worker.dart';

import 'support/mobile_bt.dart';

class _TestLibrary extends ChangeNotifier implements MobileLibrary {
  _TestLibrary(this.real);
  final MobileLibrary real;
  @override
  late final downloads = real.downloads;
  @override
  Paths get paths => real.paths;
  @override
  Profile get profile => real.profile;
  @override
  MethodChannel get channel => real.channel;
  @override
  String get btCache => real.btCache;
  bool networkChanged = false;
  int btOpens = 0;
  @override
  MediaTransport createBtTransfer() => MockMobileBt(
    (op, body) => switch (op) {
      'btOpen' => {'stream': 'media-${++btOpens}', 'url': 'http://127.0.0.1:40123/${'a' * 48}/video.mp4'},
      'btStats' when networkChanged => {'failureCode': 'bt-network-changed', 'failure': '网络已变化'},
      'btStats' => {'peers': 1, 'rate': 1048576},
      _ => throw ArgumentError.value(op),
    },
  );
  @override
  String? internalUrl(Film film, MovieSource route) => real.internalUrl(film, route);
  @override
  Future<void> remember(
    Film film,
    int positionMs,
    int durationMs, {
    bool finished = false,
    HistorySource? source,
  }) async {
    real.profile.record(film, positionMs / 1000, durationMs / 1000, finished: finished, source: source);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temp;
  late MobileLibrary library;
  final short = Film(
    id: 'movie-fixture',
    title: '测试影片',
    durationSeconds: 60,
    sources: [
      MovieSource(
        url: 'https://example.org/fixture.mp4',
        label: '测试线路',
        verified: true,
        measured: true,
        width: 1920,
        height: 1080,
        durationSeconds: 60,
      ),
    ],
  );
  const bridge = MethodChannel('app.togata/player');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  setUp(() async {
    temp = await Directory.systemTemp.createTemp('togata-player-test-');
    library = await MobileLibrary.open(p.absolute('content'), temp.path);
    messenger.setMockMethodCallHandler(library.channel, (call) async => null);
  });
  tearDown(() async {
    messenger.setMockMethodCallHandler(bridge, null);
    messenger.setMockMethodCallHandler(library.channel, null);
    messenger.setMockMethodCallHandler(mobileMedia, null);
    await library.shutdown();
    await temp.delete(recursive: true);
  });

  test('内置播放器限制未核验线路，允许已核验直链和合法 BT 版本', () {
    expect(library.internalUrl(short, short.sources.first), short.sources.first.url);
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
    final selected = {library.catalog.rules.first.id};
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

  testWidgets('预读为空时直接开播，横屏内封短对白合为居中的双语两行', (tester) async {
    tester.view.devicePixelRatio = 4;
    tester.view.physicalSize = const Size(2816, 1280);
    tester.view.padding = const FakeViewPadding(left: 128);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetPadding);
    final fake = _TestLibrary(library);
    addTearDown(fake.dispose);
    final store = MobileTranslationStore(library.paths);
    messenger.setMockMethodCallHandler(store.channel, (call) async => call.arguments);
    addTearDown(() => messenger.setMockMethodCallHandler(store.channel, null));
    final previous = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = previous);
    final server = (await tester.runAsync(() async {
      final api = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      api.listen((request) async {
        await request.drain<void>();
        request.response.headers.contentType = ContentType.json;
        request.response.write(
          r'{"choices":[{"message":{"content":"{\"translations\":[{\"id\":0,\"text\":\"即使当你\\n行于阴影之中。\"}]}"}}]}',
        );
        await request.response.close();
      });
      return api;
    }))!;
    addTearDown(() => server.close(force: true));
    final profile = ApiProfile(
      name: 'Fixture',
      endpoint: 'http://127.0.0.1:${server.port}/v1',
      model: 'test',
      key: 'fixture-key',
      enabled: true,
      id: 'fixture',
    );
    await tester.runAsync(() => store.save([profile], profile.id));
    final events = <String>[];
    var playing = false;
    messenger.setMockMethodCallHandler(bridge, (call) async {
      if (call.method != 'state') events.add(call.method);
      switch (call.method) {
        case 'open':
          expect(call.arguments['paused'], isTrue);
          return 601;
        case 'state':
          return {
            'positionMs': 0,
            'durationMs': 60000,
            'playing': playing,
            'buffering': false,
            if (playing) 'subtitle': 'Even when\nyou walked in shadows.',
            if (playing) 'subtitleEndMs': 3000,
            'textTracks': [
              {'id': '9', 'label': 'English', 'lang': 'en', 'selected': events.contains('subtitle')},
            ],
          };
        case 'subtitle':
          expect(call.arguments['id'], '9');
        case 'subtitleCues':
          expect(call.arguments['positionMs'], 0);
          expect(call.arguments['smart'], isFalse);
          return [];
        case 'play':
          playing = true;
      }
      return null;
    });
    await tester.pumpWidget(
      MaterialApp(
        theme: magazineTheme(false),
        home: MobilePlayerPage(library: fake, film: short, routes: [short.sources.first]),
      ),
    );
    for (var i = 0; i < 60 && !playing; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump(const Duration(milliseconds: 10));
    }
    expect(events, containsAllInOrder(['open', 'subtitle', 'subtitleCues', 'play']));
    await tester.pump(const Duration(milliseconds: 260));
    final top = find.text('即使当你行于阴影之中');
    final bottom = find.text('Even when you walked in shadows.');
    for (var i = 0; i < 60 && top.evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump(const Duration(milliseconds: 10));
    }
    final center = tester.getCenter(find.byType(Texture)).dx;
    expect(tester.getCenter(top).dx, closeTo(center, .5));
    expect(tester.getCenter(bottom).dx, closeTo(center, .5));
    expect(tester.getBottomLeft(top).dy, lessThan(tester.getTopLeft(bottom).dy));
    expect(tester.getSize(find.byType(TranslatedCaption)).height, lessThan(40));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final size in [const Size(320, 640), const Size(800, 360)]) {
    testWidgets('双语字幕长句换行，原文在下方且字号更小 $size', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      final main = '我们明天在车站见。' * 6;
      final source = 'Meet me at the station tomorrow. ' * 4;
      await tester.pumpWidget(
        MaterialApp(
          home: Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 80),
            child: Align(
              alignment: Alignment.bottomCenter,
              child: TranslatedCaption(text: main, original: source, landscape: size.width > size.height),
            ),
          ),
        ),
      );
      final top = find.text(main), bottom = find.text(source);
      expect(tester.getBottomLeft(top).dy, lessThan(tester.getTopLeft(bottom).dy));
      expect(tester.getBottomLeft(bottom).dy, lessThanOrEqualTo(size.height - 80));
      expect(
        tester.widget<Text>(bottom).style!.fontSize,
        lessThan(tester.widget<Text>(top).style!.fontSize!),
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('内置播放暂停、拖动、变速、切轨、关闭与续播 $size', (tester) async {
      library.profile.showChineseSubtitles = false;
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
      expect(find.byTooltip('留影').hitTestable(), findsOneWidget);
      await tap(find.byTooltip('暂停'));
      expect(playing, isFalse);
      await tester.dragFrom(Offset(50, size.height * .32), Offset(size.width * .3, 0));
      await tester.pump(const Duration(milliseconds: 260));
      expect(position, greaterThan(5200));
      if (size.width < 360) await tap(find.byTooltip('更多操作'));
      await tap(find.text('1×'));
      await tap(find.byTooltip('加速'));
      expect(events.last.arguments['speed'], 1.25);
      await tap(find.byTooltip('关闭'));
      await tap(find.byTooltip('字幕'));
      expect(find.text('视频自带'), findsOneWidget);
      final translationSwitch = find.byType(Switch);
      await tester.ensureVisible(translationSwitch);
      await tester.pump();
      expect(tester.widget<Switch>(translationSwitch).value, isFalse);
      await tap(translationSwitch);
      expect(tester.widget<Switch>(translationSwitch).value, isTrue);
      expect(find.text('快速翻译'), findsOneWidget);
      expect(find.text('精译整片'), findsOneWidget);
      await tester.ensureVisible(find.text('智能翻译'));
      await tester.pump();
      await tap(find.text('智能翻译'));
      await tap(find.byTooltip('关闭'));
      await tap(find.byTooltip('字幕'));
      expect(tester.widget<Switch>(translationSwitch).value, isTrue);
      await tester.ensureVisible(translationSwitch);
      await tester.pump();
      await tap(translationSwitch);
      expect(tester.widget<Switch>(translationSwitch).value, isFalse);
      final selected = find.ancestor(of: find.text('智能翻译'), matching: find.byType(Semantics));
      expect(tester.widgetList<Semantics>(selected).any((s) => s.properties.selected == true), isTrue);
      await tester.ensureVisible(find.text('中文'));
      await tester.pump();
      await tap(find.text('中文'));
      expect(events.last.arguments['id'], 't:1');
      expect(find.text('内封内容'), findsOneWidget);
      if (size.width < size.height) await tap(find.byTooltip('更多操作'));
      await tap(find.byTooltip('音轨'));
      await tap(find.text('原声'));
      expect(events.last.arguments['id'], 'a:0');
      await tester.pumpWidget(const SizedBox.shrink());
      expect(events.last.method, 'close');
      expect(library.profile.last(short)?.resume, position / 1000);
      expect(library.profile.last(short)?.source?.matchesRoute(short.sources.first), isTrue);
      await page();
      expect(events.lastWhere((call) => call.method == 'open').arguments['positionMs'], position - 5000);
      await tester.pumpWidget(const SizedBox.shrink());
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('BT 标记窄屏在菜单、横屏紧跟片名，裁切与全屏独立，手动横屏返回先解锁方向', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 640);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final fake = _TestLibrary(library);
    addTearDown(fake.dispose);
    final routes = [
      MovieSource(provider: 'BT', url: 'magnet:?xt=urn:btih:0123456789ABCDEF0123456789ABCDEF01234567'),
    ];
    final film = Film(id: 'test-bt', title: '测试很长的电影片名在窄屏下也不会把紧跟着标题的字样挤走');
    final calls = <Object?>[];
    final orientations = <Object?>[];
    messenger.setMockMethodCallHandler(library.channel, (call) async {
      expect(call.method, 'playerFullscreen');
      calls.add(call.arguments);
      return null;
    });
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'SystemChrome.setPreferredOrientations') orientations.add(call.arguments);
      return null;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(SystemChannels.platform, null);
    });
    var loading = true;
    messenger.setMockMethodCallHandler(bridge, (call) async {
      return switch (call.method) {
        'open' => 71,
        'state' => {'durationMs': loading ? 0 : 60000, 'buffering': loading, 'playing': !loading},
        _ => null,
      };
    });
    final navigator = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(theme: magazineTheme(false), navigatorKey: navigator, home: const SizedBox()),
    );
    navigator.currentState!.push(
      MaterialPageRoute<void>(
        builder: (_) => MobilePlayerPage(library: fake, film: film, routes: routes),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.text(film.title), findsOneWidget);
    expect(find.text('BT'), findsNothing);
    expect(find.text('1 个节点 · 1.00 MiB/s'), findsOneWidget);
    expect(find.byType(Slider), findsNothing);
    expect(find.byTooltip('播放'), findsNothing);
    loading = false;
    await tester.pump(const Duration(milliseconds: 240));

    final frame = find.ancestor(of: find.byType(Texture), matching: find.byType(FittedBox)).first;
    expect(tester.widget<FittedBox>(frame).fit, BoxFit.contain);
    await tester.tap(find.byTooltip('更多操作'));
    await tester.pumpAndSettle();
    expect(find.text('播放设置 · BT'), findsOneWidget);
    expect(find.text('原比例'), findsOneWidget);
    await tester.tap(find.text('铺满裁切'));
    await tester.pumpAndSettle();
    expect(tester.widget<FittedBox>(frame).fit, BoxFit.cover);
    expect(calls, isEmpty);
    await tester.tap(find.byTooltip('全屏'));
    await tester.pump();
    expect(orientations.single, ['DeviceOrientation.landscapeLeft', 'DeviceOrientation.landscapeRight']);
    tester.view.physicalSize = const Size(890, 400);
    await tester.pump();
    final title = tester.getRect(find.text(film.title));
    final bt = tester.getRect(find.text('BT'));
    expect(bt.left - title.right, closeTo(13, 1));
    expect(bt.right, lessThan(tester.view.physicalSize.width));
    expect(calls, [true]);
    expect(find.byIcon(Icons.fullscreen_rounded), findsNothing);
    expect(find.byTooltip('退出全屏').hitTestable(), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pump();
    expect(orientations.last, isEmpty);
    expect(calls, [true]);
    expect(find.byType(MobilePlayerPage), findsOneWidget);
    tester.view.physicalSize = const Size(320, 640);
    await tester.pump();
    expect(calls, [true, false]);

    await tester.tap(find.byTooltip('全屏'));
    await tester.pump();
    tester.view.physicalSize = const Size(890, 400);
    await tester.pump();
    await tester.tap(find.byTooltip('返回'));
    await tester.pump();
    expect(orientations, hasLength(4));
    expect(orientations.last, isEmpty);
    expect(find.byType(MobilePlayerPage), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(calls, [true, false, true, false]);
    expect(find.byType(MobilePlayerPage), findsNothing);
    expect(tester.takeException(), isNull);
  });

  for (final action in ['播放', '手选首条', '备线停用']) {
    testWidgets('从详情页$action，提前结束只自动接续已核验且仍启用的同档同剪辑线路', (tester) async {
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      final site = library.catalog.rules.first.id;
      library.profile
        ..remember = false
        ..online = true
        ..selectedSites = {site};
      final first = short.sources.first.copyWith(
        url: 'https://example.org/start.Theatrical.m3u8',
        label: '主线路',
      );
      final backup = first.copyWith(url: 'https://example.org/backup.m3u8', label: '备用线路', provider: site);
      final movie = short.copyWith(
        sources: [
          first,
          first.copyWith(url: 'https://example.org/director.m3u8', label: '导演剪辑版'),
          first.copyWith(url: 'https://example.org/cut.m3u8', label: '另一剪辑', durationSeconds: 70),
          first.copyWith(url: 'https://example.org/unknown.m3u8', label: '时长未知', durationSeconds: 0),
          first.copyWith(url: 'https://example.org/low.m3u8', label: '标称画质', measured: false),
          first.copyWith(url: 'https://example.org/720.m3u8', label: '另一档位', width: 1280, height: 720),
          backup,
        ],
      );
      var ended = false;
      final opens = <Map>[];
      messenger.setMockMethodCallHandler(bridge, (call) async {
        if (call.method == 'open') {
          opens.add(call.arguments as Map);
          ended = false;
          return opens.length;
        }
        if (call.method == 'state') {
          return {
            'durationMs': 60000,
            'positionMs': 23000,
            'playing': !ended,
            'frameReady': true,
            'ended': ended,
            'width': 1920,
            'height': 1080,
          };
        }
        return null;
      });
      await tester.pumpWidget(MaterialApp(theme: magazineTheme(false), home: MobileDetail(library, movie)));
      await tester.pumpAndSettle();
      final button = find.text(action == '手选首条' ? '主线路' : '播放');
      await tester.ensureVisible(button);
      await tester.tap(button);
      await tester.pumpAndSettle();
      expect(opens.single['url'], first.url);
      if (action == '备线停用') library.profile.selectedSites = {};
      ended = true;
      await tester.pump(const Duration(milliseconds: 240));
      await tester.pump(const Duration(milliseconds: 240));
      if (action == '播放') {
        expect(opens.map((open) => open['url']), [first.url, backup.url]);
        expect(opens.last['positionMs'], 23000);
      } else {
        expect(opens, hasLength(1));
        expect(find.textContaining('提前结束'), findsOneWidget);
      }
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets('HLS 首轮缺时钟不能用续播目标确认完播，短版按自己的片长结束', (tester) async {
    final fake = _TestLibrary(library);
    addTearDown(fake.dispose);
    final film = Film(id: 'hls-clock', title: '分段样本');
    final route = MovieSource(url: 'https://example.org/movie.m3u8', verified: true, durationSeconds: 7200);
    var length = 0, ended = true;
    messenger.setMockMethodCallHandler(bridge, (call) async => switch (call.method) {
      'open' => 1,
      'state' => {
        'durationMs': length,
        'positionMs': ended ? length : length - 1000,
        'actualPositionMs': ended ? null : length - 1000,
        'playing': !ended,
        'frameReady': !ended,
        'ended': ended,
      },
      _ => null,
    });
    Future<void> start(MovieSource source, int position) async {
      await tester.pumpWidget(MaterialApp(
        theme: magazineTheme(false),
        home: MobilePlayerPage(
          key: ValueKey(source.url),
          library: fake,
          film: film,
          routes: [source],
          positionMs: position,
          previousDurationMs: 7200000,
        ),
      ));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 240));
    }

    await start(route, 7199000);
    expect(find.textContaining('提前结束'), findsOneWidget);
    expect(library.profile.last(film), isNull);

    length = 1200000;
    ended = false;
    await start(route.copyWith(url: 'https://example.org/short.m3u8', durationSeconds: 1200), 0);
    ended = true;
    await tester.pump(const Duration(milliseconds: 240));
    await tester.pump();
    expect(library.profile.last(film)?.finished, isTrue);
    expect(library.profile.last(film)?.duration, 1200);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('HLS 提前 EOF 保留真实进度，可重试续播，正常片尾才记完', (tester) async {
    final fake = _TestLibrary(library);
    addTearDown(fake.dispose);
    final route = MovieSource(url: 'https://example.org/video.m3u8', verified: true, durationSeconds: 7200);
    final film = Film(id: 'hls-test', title: '回环样本', sources: [route]);
    final starts = <int>[];
    var actual = 1800000, ended = false, length = 7200000;
    messenger.setMockMethodCallHandler(bridge, (call) async {
      switch (call.method) {
        case 'open':
          starts.add(call.arguments['positionMs'] as int);
          return starts.length;
        case 'state':
          return {
            'durationMs': length,
            'positionMs': ended ? length : actual,
            'actualPositionMs': ended ? null : actual,
            'playing': !ended,
            'frameReady': true,
            'ended': ended,
          };
      }
      return null;
    });
    await tester.pumpWidget(MaterialApp(
      theme: magazineTheme(false),
      home: MobilePlayerPage(library: fake, film: film, routes: [route]),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 240));
    length = 1800000;
    await tester.pump(const Duration(milliseconds: 240));
    ended = true;
    await tester.pump(const Duration(milliseconds: 240));
    await tester.pump();
    expect(find.textContaining('提前结束'), findsOneWidget);
    expect(find.textContaining('30:00'), findsOneWidget);
    expect(library.profile.last(film)?.finished, isFalse);
    expect(library.profile.last(film)?.position, 1800);
    expect(library.profile.last(film)?.duration, 7200);
    length = 7200000;
    ended = false;
    await tester.tap(find.text('重试'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 240));
    expect(starts, [0, 1800000]);
    actual = 7199000;
    await tester.pump(const Duration(milliseconds: 240));
    ended = true;
    await tester.pump(const Duration(milliseconds: 240));
    await tester.pump();
    expect(find.text('放映结束'), findsOneWidget);
    expect(library.profile.last(film)?.finished, isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('BT 续播查找期间切网，确认前不连接节点，自动恢复也保留上次确认时的网络', (tester) async {
    final fake = _TestLibrary(library);
    addTearDown(fake.dispose);
    final beforeLookup = RustBt.networkRevision;
    RustBt.networkChanged();
    var broken = false;
    messenger.setMockMethodCallHandler(bridge, (call) async => switch (call.method) {
      'open' => fake.btOpens,
      'state' => {
        'durationMs': 7200000,
        'positionMs': 60000,
        'playing': true,
        if (broken) 'error': '连接中断',
      },
      _ => null,
    });
    await tester.pumpWidget(
      MaterialApp(
        theme: magazineTheme(false),
        home: MobilePlayerPage(
          library: fake,
          film: Film(id: 'bt-pending', title: '续播样本'),
          routes: [
            MovieSource(provider: 'BT', url: 'magnet:?xt=urn:btih:0123456789ABCDEF0123456789ABCDEF01234567'),
          ],
          networkRevision: beforeLookup,
        ),
      ),
    );
    await tester.pump();
    expect(fake.btOpens, 0);
    await tester.tap(find.text('确认网络并重连'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 240));
    expect(fake.btOpens, 1);
    RustBt.networkChanged();
    broken = true;
    await tester.pump(const Duration(milliseconds: 240));
    await tester.pump();
    expect(find.text('确认网络并重连'), findsOneWidget);
    expect(fake.btOpens, 1);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(library.profile.protectionLog.settle);
    expect(library.profile.protectionLog.entries.single.event, ProtectionEvent.networkChanged);
    expect(library.profile.protectionLog.entries.single.count, 2);
  });

  testWidgets('BT 切网时即使解码器报片尾也需手动重连', (tester) async {
    final fake = _TestLibrary(library);
    addTearDown(fake.dispose);
    final film = Film(id: 'test-bt-network', title: '回环样本');
    final routes = [
      MovieSource(provider: 'BT', url: 'magnet:?xt=urn:btih:0123456789ABCDEF0123456789ABCDEF01234567'),
    ];
    var opens = 0;
    messenger.setMockMethodCallHandler(bridge, (call) async => switch (call.method) {
      'open' => ++opens,
      'state' => {
        'durationMs': 7200000,
        'positionMs': fake.networkChanged ? 7200000 : 7199000,
        'playing': !fake.networkChanged,
        'ended': fake.networkChanged,
      },
      _ => null,
    });
    await tester.pumpWidget(MaterialApp(
      theme: magazineTheme(false),
      home: MobilePlayerPage(library: fake, film: film, routes: routes),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 240));
    fake.networkChanged = true;
    await tester.pump(const Duration(milliseconds: 240));
    await tester.pump();
    expect(opens, 1);
    expect(find.text('确认网络并重连'), findsOneWidget);
    expect(library.profile.last(film)?.position, 7199);
    expect(library.profile.last(film)?.finished, isFalse);
    fake.networkChanged = false;
    await tester.tap(find.text('确认网络并重连'));
    await tester.pump();
    expect(opens, 2);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(library.profile.protectionLog.settle);
    expect(library.profile.protectionLog.entries.single.event, ProtectionEvent.networkChanged);
  });

  testWidgets('BT 播放中断自动续播一次，再次失败显示中断并可手动重试', (tester) async {
    final fake = _TestLibrary(library);
    addTearDown(fake.dispose);
    final film = Film(id: 'test-bt-resume', title: '回环样本');
    final routes = [
      MovieSource(provider: 'BT', url: 'magnet:?xt=urn:btih:0123456789ABCDEF0123456789ABCDEF01234567'),
    ];
    final opens = <Map>[];
    final seeks = <int>[];
    var fail = false;
    var ended = false;
    var position = 1781000;
    messenger.setMockMethodCallHandler(bridge, (call) async {
      switch (call.method) {
        case 'open':
          opens.add(call.arguments as Map);
          return opens.length;
        case 'state':
          return {
            if (fail) 'error': '连接中断',
            'durationMs': 9325000,
            'positionMs': ended ? 9325000 : position,
            if (ended) 'actualPositionMs': position < 9320000 ? position : null,
            'playing': true,
            'buffering': false,
            'ended': ended,
          };
        case 'seek':
          seeks.add(call.arguments['positionMs'] as int);
          return null;
      }
      return null;
    });
    await tester.pumpWidget(
      MaterialApp(
        theme: magazineTheme(false),
        home: MobilePlayerPage(library: fake, film: film, routes: routes),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 240));
    expect(opens, hasLength(1));
    ended = true;
    await tester.pump(const Duration(milliseconds: 240));
    ended = false;
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 60));
    }
    expect(opens, hasLength(2));
    // Unknown torrent duration opens at zero, then seeks after reading its
    // duration so the previous cut is checked before resuming.
    expect(opens.last['positionMs'], 0);
    expect(seeks, contains(1781000));
    fail = true;
    await tester.pump(const Duration(milliseconds: 240));
    await tester.pump();
    expect(opens, hasLength(2));
    expect(find.text('播放中断'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);
    fail = false;
    await tester.tap(find.text('重试'));
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 60));
    }
    expect(opens, hasLength(3));
    position = 9324000;
    await tester.pump(const Duration(milliseconds: 240));
    ended = true;
    await tester.pump(const Duration(milliseconds: 240));
    await tester.pump();
    expect(find.text('放映结束'), findsOneWidget);
    expect(opens, hasLength(3));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('BT 结束时位置不可用不会自动从头重播', (tester) async {
    final fake = _TestLibrary(library);
    addTearDown(fake.dispose);
    final film = Film(id: 'test-bt-unknown-end', title: '回环样本');
    final routes = [
      MovieSource(provider: 'BT', url: 'magnet:?xt=urn:btih:0123456789ABCDEF0123456789ABCDEF01234567'),
    ];
    var ended = false;
    var opens = 0;
    messenger.setMockMethodCallHandler(bridge, (call) async {
      switch (call.method) {
        case 'open':
          return ++opens;
        case 'state':
          return {
            'durationMs': 9325000,
            'positionMs': ended ? 9325000 : 0,
            'actualPositionMs': null,
            'playing': !ended,
            'buffering': false,
            'ended': ended,
          };
      }
      return null;
    });
    await tester.pumpWidget(
      MaterialApp(
        theme: magazineTheme(false),
        home: MobilePlayerPage(library: fake, film: film, routes: routes),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 240));
    ended = true;
    await tester.pump(const Duration(milliseconds: 240));
    await tester.pump();
    expect(opens, 1);
    expect(find.text('无法确认结束时的播放位置，请重试。'), findsOneWidget);
    expect(find.text('放映结束'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('横屏打开和自然转屏自动沉浸，不锁方向，收起菜单、回前台和退出时同步系统栏', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(558, 300);
    tester.view.padding = const FakeViewPadding(left: 36, right: 16);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetPadding);
    final fake = _TestLibrary(library);
    addTearDown(fake.dispose);
    final bars = <Object?>[];
    final directions = <Object?>[];
    messenger.setMockMethodCallHandler(library.channel, (call) async {
      expect(call.method, 'playerFullscreen');
      bars.add(call.arguments);
      return null;
    });
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'SystemChrome.setPreferredOrientations') directions.add(call.arguments);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(SystemChannels.platform, null));
    messenger.setMockMethodCallHandler(
      bridge,
      (call) async => switch (call.method) {
        'open' => 7,
        'state' => {'playing': true, 'durationMs': 7200000},
        _ => null,
      },
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: magazineTheme(false),
        home: MobilePlayerPage(library: fake, film: short, routes: [short.sources.first]),
      ),
    );
    await tester.pump();
    expect(bars, [true]);
    expect(tester.getTopLeft(find.byTooltip('返回')).dx, greaterThanOrEqualTo(36));
    expect(find.byTooltip('全屏'), findsNothing);
    await tester.tap(find.byTooltip('更多操作'));
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(find.text('原比例')).dx, greaterThan(200));
    expect(find.byTooltip('暂停'), findsNothing);
    await tester.tap(find.byTooltip('关闭'));
    await tester.pumpAndSettle();
    expect(bars, [true, true]);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(bars, [true, true, true]);
    tester.view.physicalSize = const Size(660, 930);
    await tester.pump();
    expect(bars.last, isFalse);
    expect(find.byTooltip('全屏'), findsOneWidget);
    tester.view.physicalSize = const Size(930, 660);
    await tester.pump();
    expect(bars.last, isTrue);
    await tester.pumpWidget(const SizedBox());
    expect(bars.last, isFalse);
    expect(directions, isEmpty);
  });

  testWidgets('长按切速不额外轮询，横屏提示避开顶部，竖屏优先利用画面上方黑边', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(844, 390);
    tester.view.padding = const FakeViewPadding(left: 44, top: 12);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetPadding);
    final fake = _TestLibrary(library);
    addTearDown(fake.dispose);
    final speeds = <double>[];
    var reads = 0;
    messenger.setMockMethodCallHandler(bridge, (call) async {
      switch (call.method) {
        case 'open':
          return 710;
        case 'state':
          reads++;
          return {'playing': true, 'durationMs': 60000, 'aspect': 16 / 9};
        case 'speed':
          speeds.add(call.arguments['speed']);
      }
      return null;
    });
    await tester.pumpWidget(
      MaterialApp(
        theme: magazineTheme(false),
        home: MobilePlayerPage(library: fake, film: short, routes: [short.sources.first]),
      ),
    );
    await tester.pump();
    final hint = find.text('2×  快进中');
    final surface = find.byKey(const ValueKey('player-surface'));
    final press = await tester.startGesture(tester.getCenter(surface));
    await tester.pump(const Duration(milliseconds: 480));
    final before = reads;
    await tester.pump(const Duration(milliseconds: 40));
    expect(speeds, [2.0]);
    expect(tester.getCenter(hint).dx, 422);
    expect(find.byType(Slider), findsOneWidget);
    expect(tester.getTopLeft(hint).dy, greaterThan(tester.getBottomLeft(find.byTooltip('返回')).dy));
    await press.up();
    await tester.pump();
    expect(reads, before);
    expect(speeds, [2.0, 1.0]);
    expect(hint, findsNothing);

    tester.view.physicalSize = const Size(390, 844);
    tester.view.padding = const FakeViewPadding(top: 47);
    await tester.pump();
    final portrait = await tester.startGesture(tester.getCenter(surface));
    await tester.pump(const Duration(milliseconds: 600));
    expect(tester.getCenter(hint).dx, 195);
    final pictureTop = tester.getTopLeft(find.byType(Texture)).dy;
    expect(tester.getBottomLeft(hint).dy, inInclusiveRange(pictureTop - 36, pictureTop - 6));
    await portrait.up();
    await tester.pump();
    await tester.tap(find.byTooltip('更多操作'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('铺满裁切'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('1×'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('2×'));
    await tester.pump();
    await tester.tap(find.byTooltip('关闭'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
    expect(find.byType(Slider), findsNothing);
    speeds.clear();
    final filled = await tester.startGesture(tester.getCenter(surface));
    await tester.pump(const Duration(milliseconds: 600));
    expect(tester.getCenter(hint).dx, 195);
    expect(tester.getTopLeft(hint).dy, inInclusiveRange(47, 83));
    await filled.up();
    await tester.pump();
    expect(speeds, isEmpty);

    tester.view.physicalSize = const Size(844, 390);
    tester.view.padding = const FakeViewPadding(left: 44, top: 12);
    await tester.pump();
    final wide = await tester.startGesture(tester.getCenter(surface));
    await tester.pump(const Duration(milliseconds: 600));
    expect(tester.getCenter(hint).dx, 422);
    expect(tester.getTopLeft(hint).dy, inInclusiveRange(12, 48));
    await wide.up();
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('画面手势：轻点显隐、双击暂停，横滑松手定位，左右竖滑调节，长按或取消恢复原速', (tester) async {
    final fake = _TestLibrary(library);
    addTearDown(fake.dispose);
    var playing = true;
    var position = 10000;
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(bridge, (call) async {
      if (call.method != 'state') calls.add(call);
      switch (call.method) {
        case 'open':
          return 701;
        case 'state':
          return {'playing': playing, 'durationMs': 120000, 'positionMs': position};
        case 'pause':
          playing = false;
        case 'play':
          playing = true;
        case 'seek':
          position = call.arguments['positionMs'];
        case 'brightness':
          expect(call.arguments['delta'], greaterThan(0));
          return .6;
        case 'volume':
          expect(call.arguments['delta'], lessThan(0));
          return .4;
      }
      return null;
    });
    await tester.pumpWidget(
      MaterialApp(
        theme: magazineTheme(false),
        home: MobilePlayerPage(library: fake, film: short, routes: [short.sources.first]),
      ),
    );
    await tester.pump();
    const left = Offset(120, 300), right = Offset(690, 300);
    await tester.tapAt(left);
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();
    expect(find.byType(Slider), findsNothing);
    await tester.tapAt(right);
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.byType(Slider), findsOneWidget);
    for (final point in [left, right]) {
      await tester.tapAt(point);
      await tester.pump(const Duration(milliseconds: 80));
      await tester.tapAt(point);
      await tester.pump();
      expect(playing, point == right);
      expect(position, 10000);
    }
    final drag = await tester.startGesture(left);
    await drag.moveBy(const Offset(200, 0));
    await tester.pump();
    expect(position, 10000);
    expect(find.text('00:40  /  02:00'), findsOneWidget);
    await drag.up();
    await tester.pump();
    expect(position, 40000);
    final cancel = await tester.startGesture(left);
    await cancel.moveBy(const Offset(150, 0));
    await cancel.cancel();
    await tester.pump();
    expect(calls.where((c) => c.method == 'seek'), hasLength(1));
    await tester.dragFrom(left, const Offset(0, -80));
    await tester.pump();
    expect(find.textContaining('亮度  60%'), findsOneWidget);
    await tester.dragFrom(right, const Offset(0, 80));
    await tester.pump();
    expect(find.textContaining('音量  40%'), findsOneWidget);
    expect(calls.last.arguments['textureId'], 701);
    await tester.tap(find.text('1×'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('加速'));
    await tester.pump();
    expect(calls.lastWhere((c) => c.method == 'speed').arguments['hold'], isNot(true));
    await tester.tap(find.byTooltip('关闭'));
    await tester.pumpAndSettle();
    for (final cancel in [false, true]) {
      final press = await tester.startGesture(left);
      await tester.pump(const Duration(milliseconds: 600));
      expect(calls.last.arguments['speed'], 2.0);
      expect(calls.last.arguments['hold'], isTrue);
      expect(find.text('2×  快进中'), findsOneWidget);
      if (cancel) {
        await press.cancel();
      } else {
        await press.up();
      }
      await tester.pump();
      expect(calls.last.arguments['speed'], 1.25);
      expect(calls.last.arguments['hold'], isTrue);
      expect(find.text('2×  快进中'), findsNothing);
    }
    final interrupted = await tester.startGesture(right);
    await tester.pump(const Duration(milliseconds: 600));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    expect(calls.where((call) => call.method == 'speed').last.arguments['speed'], 1.25);
    expect(playing, isFalse);
    await interrupted.cancel();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('窄屏大字切换线路后可原地重试，续播并保留本次音量', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(300, 560);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final fake = _TestLibrary(library);
    addTearDown(fake.dispose);
    final opens = <Map>[];
    messenger.setMockMethodCallHandler(bridge, (call) async {
      switch (call.method) {
        case 'open':
          opens.add(call.arguments as Map);
          if (opens.length == 2) throw PlatformException(code: 'play', message: '播放中断');
          return opens.length;
        case 'volume':
          return .35;
        case 'state':
          return {
            'playing': true,
            'durationMs': 7200000,
            'positionMs': 3654000,
            'audioTracks': [
              {'label': '原声', 'id': 'a:0', 'selected': true},
            ],
          };
      }
      return null;
    });
    await tester.pumpWidget(
      MaterialApp(
        theme: magazineTheme(false),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(textScaler: const TextScaler.linear(1.7)),
          child: child!,
        ),
        home: MobilePlayerPage(
          library: fake,
          film: short,
          routes: [
            short.sources.first,
            MovieSource(
              url: 'https://example.org/second.mp4',
              verified: true,
              label: '备选线路',
              durationSeconds: 7200,
            ),
          ],
        ),
      ),
    );
    await tester.pump();
    await tester.dragFrom(const Offset(220, 250), const Offset(0, 80));
    await tester.pump();
    final label = short.sources.first.quality;
    await tester.tap(find.text(label.isEmpty ? '画质' : label));
    await tester.pumpAndSettle();
    await tester.tap(find.text('备选线路'));
    await tester.pumpAndSettle();
    expect(find.text('播放中断'), findsOneWidget);
    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();
    expect(opens, hasLength(3));
    expect(opens.last['positionMs'], 3654000);
    expect(opens.last['volume'], .35);
    expect(find.byTooltip('暂停'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });
}
