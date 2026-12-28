import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:togata/catalog/catalog.dart';
import 'package:togata/downloads.dart';
import 'package:togata/environment.dart';
import 'package:togata/mobile/library.dart';
import 'package:togata/mobile/player.dart';
import 'package:togata/profile.dart';
import 'package:togata/ui/theme.dart';
import 'package:togata/worker.dart';

import 'support/mobile_bt.dart';

class _DownloadProbe extends MovieDownloads {
  _DownloadProbe(String profile)
    : super(profile, mobile: true, add: (_) async => throw StateError('本测试不应写入影片'));

  final requests = <MovieSource>[];

  @override
  Future<String> start(
    Film film,
    MovieSource source, {
    required String mode,
    Future<Message> Function()? torrentRequest,
    MediaTransport? streams,
  }) async {
    requests.add(source);
    return '已收到下载请求。';
  }
}

class _Library extends ChangeNotifier implements MobileLibrary {
  _Library(Directory temp) : paths = Paths(temp.path, temp.path);

  @override
  final Paths paths;
  @override
  late final _DownloadProbe downloads = _DownloadProbe(paths.profile);
  @override
  late final profile = Profile(paths)..showChineseSubtitles = false;
  @override
  late final net = CatalogWeb(profile.networkRules, paths.cache);
  @override
  String get btCache => p.join(paths.profile, 'bt');
  @override
  final channel = const MethodChannel('app.togata/mobile');
  final btCalls = <String>[];
  bool failed = false, headerReady = true;

  @override
  String internalUrl(Film film, MovieSource source) => source.url;

  @override
  MediaTransport createBtTransfer() => MockMobileBt((name, body) {
    btCalls.add(name);
    switch (name) {
      case 'btOpen':
        return {'stream': 'current', 'url': 'http://127.0.0.1:41022/${'c' * 48}/video.mp4', 'bytes': 4194304};
      case 'btStats':
        return {
          'stream': 'current',
          'stage': 'decode',
          'headerReady': headerReady,
          'verifiedPieces': 2,
          'peers': 2,
          'connecting': 1,
          'handshakes': 9,
          if (failed) 'failure': '连接意外终止',
        };
      case 'btKeep':
        expect(body, {'stream': 'current'});
        return {};
      default:
        fail('意外的 BT 命令');
    }
  }, onDispose: () => btCalls.add('dispose'));

  @override
  Future<void> remember(
    Film film,
    int positionMs,
    int durationMs, {
    bool finished = false,
    HistorySource? source,
  }) async {
    profile.record(film, positionMs / 1000, durationMs / 1000, finished: finished, source: source);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Native {
  final opens = <Map>[];
  final seeks = <int>[];
  final subtitles = <String>[];
  final delays = <double>[];
  bool frame = true, paused = false;
  String selected = '';
  int position = 0, length = 600000;
  int? reportedPosition;
  final Map<int, int> lengths = {};
  final Map<int, (int, int)> dimensions = {};

  Future<Object?> call(MethodCall call) async {
    final args = call.arguments as Map;
    switch (call.method) {
      case 'open':
        opens.add(args);
        selected = '';
        position = args['positionMs'];
        paused = args['paused'] == true;
        return opens.length;
      case 'seek':
        position = args['positionMs'];
        seeks.add(position);
      case 'pause':
        paused = true;
      case 'play':
        paused = false;
      case 'subtitle':
        selected = args['id'];
        subtitles.add(selected);
      case 'subtitleDelay':
        delays.add(args['seconds']);
      case 'state':
        final sid = opens.length == 1 ? '2' : '8';
        final (width, height) = dimensions[opens.length] ?? (1920, 1080);
        return {
          'durationMs': lengths[opens.length] ?? length,
          'positionMs': reportedPosition ?? position,
          'playing': !paused,
          'frameReady': frame,
          'width': width,
          'height': height,
          'buffering': false,
          'audioTracks': [
            {'id': '1', 'label': '原声', 'selected': true},
          ],
          'textTracks': [
            {'id': sid, 'label': '#$sid · 英语', 'selected': selected == sid, 'image': false},
            {'id': '9', 'label': '中文位图', 'selected': selected == '9', 'image': true},
          ],
          'subtitle': selected == sid ? '内封原文' : '不得叠加的位图文字',
          'subtitleStartMs': 20000,
          'subtitleEndMs': 30000,
        };
    }
    return null;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const bridge = MethodChannel('app.togata/player');
  final film = Film(id: 'test', title: '合成样片', durationSeconds: 600);
  final direct = MovieSource(url: 'videos/a.mp4', label: '普通甲', durationSeconds: 600);
  final next = MovieSource(url: 'videos/b.mp4', label: '普通乙', durationSeconds: 601);
  final other = MovieSource(url: 'videos/c.mp4', label: '长剪辑', durationSeconds: 900);
  final bt = MovieSource(
    provider: 'BT',
    url: 'magnet:?xt=urn:btih:${'b' * 40}',
    label: '实测乙',
    width: 1920,
    height: 1080,
    durationSeconds: 600,
    measured: true,
    verified: true,
  );
  late _Library library;
  late Directory temp;
  late _Native native;

  setUp(() async {
    final root = await Directory(p.absolute('_work', 'ultra-mobplay')).create(recursive: true);
    temp = await root.createTemp('flow-');
    library = _Library(temp);
    native = _Native();
    messenger.setMockMethodCallHandler(bridge, native.call);
    messenger.setMockMethodCallHandler(library.channel, (_) async => null);
  });

  tearDown(() async {
    messenger.setMockMethodCallHandler(bridge, null);
    messenger.setMockMethodCallHandler(library.channel, null);
    library.dispose();
    await temp.delete(recursive: true);
  });

  Future<void> start(WidgetTester tester, List<MovieSource> routes, {int? positionMs, Film? movie}) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 860);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    await tester.pumpWidget(
      MaterialApp(
        theme: magazineTheme(false),
        home: MobilePlayerPage(library: library, film: movie ?? film, routes: routes, positionMs: positionMs),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
  }

  Future<void> tap(WidgetTester tester, Finder button) async {
    await tester.ensureVisible(button.first);
    await tester.pumpAndSettle();
    await tester.tap(button.hitTestable().first);
    await tester.pumpAndSettle();
  }

  testWidgets('播放器下载用换线后的 HLS 地址和实测分辨率，不重开播放', (tester) async {
    final first = MovieSource(url: 'https://example.com/first.m3u8', label: '主清单甲');
    final second = MovieSource(url: 'https://example.com/second.m3u8', label: '主清单乙');
    native.dimensions[2] = (1280, 720);
    await start(tester, [first, second], movie: film.copyWith(personal: true));
    await tap(tester, find.text('画质'));
    await tap(tester, find.text('主清单乙'));
    expect(native.opens.last['url'], second.url);
    await tap(tester, find.byTooltip('下载'));
    final source = library.downloads.requests.single;
    expect(source.url, second.url);
    expect(source.hls, isTrue);
    expect(source.knownSize, isTrue);
    expect((source.width, source.height), (1280, 720));
    expect(native.opens, hasLength(2));
    await tester.pumpWidget(const SizedBox.shrink());
    library.net.dispose();
  });

  testWidgets('普通同剪辑换线保留暂停、原进度、倍速、延迟及重编号字幕，图片轨不叠字', (tester) async {
    await library.remember(film, 28234, 600000);
    await start(tester, [direct, next]);
    expect(native.opens.single['positionMs'], 23234);
    await tap(tester, find.byTooltip('暂停'));
    await tap(tester, find.text('1×'));
    await tap(tester, find.byTooltip('加速'));
    await tap(tester, find.byTooltip('关闭'));
    await tap(tester, find.byTooltip('字幕'));
    await tap(tester, find.text('#2 · 英语'));
    expect(find.text('内封原文'), findsOneWidget);
    await tap(tester, find.byTooltip('字幕'));
    await tap(tester, find.text('字幕延迟'));
    await tap(tester, find.text('+0.5 秒'));
    expect(native.delays.last, .5);
    await tap(tester, find.byTooltip('关闭'));
    await tap(tester, find.text('画质'));
    await tap(tester, find.text('普通乙'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(native.opens.last['paused'], isTrue);
    expect(native.opens.last['positionMs'], 23234);
    expect(native.opens.last['speed'], 1.25);
    expect(native.subtitles, ['2', '8']);
    expect(native.delays.last, .5);
    expect(find.text('内封原文'), findsOneWidget);
    await tap(tester, find.byTooltip('字幕'));
    await tap(tester, find.text('中文位图'));
    expect(find.text('内封原文'), findsNothing);
    expect(find.text('不得叠加的位图文字'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('普通不同剪辑保持旧线路至确认，取消不换，确认从头播放', (tester) async {
    await start(tester, [direct, other], positionMs: 43456);
    expect(native.opens.single['positionMs'], 43456);
    await tap(tester, find.text('画质'));
    await tap(tester, find.text('长剪辑'));
    expect(find.text('从头播放新版本？'), findsOneWidget);
    expect(native.opens, hasLength(1));
    await tap(tester, find.text('取消'));
    await tap(tester, find.text('画质'));
    await tap(tester, find.text('长剪辑'));
    native.length = 900000;
    await tap(tester, find.text('切换版本'));
    expect(native.opens.last['positionMs'], 0);
    expect(native.opens, hasLength(2));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('跨分类和档位不打断放映，同剪辑 BT 经确认续播；只读听译缺失时拒绝启动', (tester) async {
    await start(tester, [direct, bt], positionMs: 23456);
    await tap(tester, find.text('画质'));
    await tap(tester, find.text('BT 片源'));
    await tap(tester, find.text('1080p'));
    expect(native.opens, hasLength(1));
    expect(library.btCalls, isEmpty);
    await tap(tester, find.text('实测乙'));
    expect(find.text('确认 BT 播放'), findsOneWidget);
    expect(library.btCalls, isEmpty);
    await tap(tester, find.text('切换版本'));
    expect(native.opens.last['positionMs'], 23456);
    expect(native.opens.last['torrentBytes'], 4194304);
    await tap(tester, find.byTooltip('播放信息'));
    expect(find.textContaining('有效握手 9'), findsOneWidget);
    await tap(tester, find.byTooltip('关闭'));
    await tap(tester, find.byTooltip('字幕'));
    await tap(tester, find.text('语音听译'));
    expect(find.textContaining('没有独立的音频读取通道'), findsOneWidget);
    await tap(tester, find.text('版本'));
    await tap(tester, find.text('普通片源'));
    await tap(tester, find.text('普通甲'));
    expect(native.opens.last['positionMs'], 23456);
    expect(library.btCalls.sublist(library.btCalls.length - 2), ['btKeep', 'dispose']);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('历史遇未知片长，静默起播待实测一致才定位，只回退一次', (tester) async {
    await library.remember(film, 34123, 600000);
    await start(tester, [bt.copyWith(durationSeconds: 0, measured: false, verified: false)]);
    expect(native.opens.single['positionMs'], 0);
    expect(native.opens.single['paused'], isTrue);
    expect(native.seeks, [29123]);
    expect(native.paused, isFalse);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('连续快速定位基于最近一次目标，忽略原生旧进度', (tester) async {
    await start(tester, [direct], positionMs: 28345);
    native.reportedPosition = 28345;
    for (var i = 0; i < 2; i++) {
      await tap(tester, find.text('画面'));
      await tap(tester, find.byTooltip('前进 10 秒'));
    }
    expect(native.seeks, [38345, 48345]);
    native.reportedPosition = null;
    await tester.pump(const Duration(milliseconds: 300));
    expect(tester.widget<Slider>(find.byType(Slider)).value, 48345);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('未标片长线路解码后不符，取消可回到原线路同一位置', (tester) async {
    native.lengths[2] = 900000;
    await start(tester, [direct, next.copyWith(durationSeconds: 0)], positionMs: 27123);
    await tap(tester, find.text('画质'));
    await tap(tester, find.text('普通乙'));
    expect(native.opens.last['paused'], isTrue);
    expect(find.text('从头播放新版本？'), findsOneWidget);
    await tap(tester, find.text('取消'));
    expect(native.opens, hasLength(3));
    expect(native.opens.last['url'], direct.url);
    expect(native.opens.last['positionMs'], 27123);
    expect(native.paused, isFalse);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('BT 换 BT 同剪辑不回退，另一剪辑确认前不切换', (tester) async {
    final second = bt.copyWith(url: 'magnet:?xt=urn:btih:${'c' * 40}', label: '实测丙');
    final longer = bt.copyWith(url: 'magnet:?xt=urn:btih:${'d' * 40}', label: '加长版', durationSeconds: 900);
    await start(tester, [bt, second, longer], positionMs: 27123);
    await tap(tester, find.text('版本'));
    await tap(tester, find.text('实测丙'));
    expect(native.opens.last['positionMs'], 27123);
    expect(native.opens, hasLength(2));
    await tap(tester, find.text('版本'));
    await tap(tester, find.text('加长版'));
    expect(find.text('从头播放新版本？'), findsOneWidget);
    expect(native.opens, hasLength(2));
    native.lengths[3] = 900000;
    await tap(tester, find.text('切换版本'));
    expect(native.opens.last['positionMs'], 0);
    expect(native.opens, hasLength(3));
    await tester.pumpWidget(const SizedBox());
  });

  for (final outcome in ['未出画', '未校验', '播放中断', '后台', '正常退出']) {
    testWidgets('BT 只在正常退出且通过核验后保留 · $outcome', (tester) async {
      native.frame = outcome != '未出画';
      library.headerReady = outcome != '未校验';
      await start(tester, [bt]);
      expect(library.btCalls, isNot(contains('btKeep')));
      if (outcome == '播放中断') {
        library.failed = true;
        await tester.pump(const Duration(milliseconds: 250));
        expect(find.text('连接意外终止'), findsOneWidget);
      }
      if (outcome == '后台') {
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        await tester.pump();
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        await tester.pump();
        expect(find.textContaining('退到后台已停止'), findsOneWidget);
      }
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      expect(library.btCalls.where((op) => op == 'btKeep'), hasLength(outcome == '正常退出' ? 1 : 0));
      expect(library.btCalls.last, 'dispose');
    });
  }
}
