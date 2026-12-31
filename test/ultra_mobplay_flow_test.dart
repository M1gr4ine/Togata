import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:togata/catalog/catalog.dart';
import 'package:togata/catalog/domain_rules.dart';
import 'package:togata/catalog/protection.dart';
import 'package:togata/download_hls.dart' show HlsDownloadVariant;
import 'package:togata/downloads.dart';
import 'package:togata/environment.dart';
import 'package:togata/mobile/library.dart';
import 'package:togata/mobile/player.dart';
import 'package:togata/profile.dart';
import 'package:togata/transport.dart';
import 'package:togata/ui/playback_info.dart';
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
    Future<int?> Function(List<HlsDownloadVariant>)? chooseHls,
  }) async {
    requests.add(source);
    return '已收到下载请求。';
  }
}

class _Profile extends Profile {
  _Profile(super.paths);

  @override
  Future<void> save() async {}
}

class _Library extends ChangeNotifier implements MobileLibrary {
  _Library(Directory temp) : paths = Paths(temp.path, temp.path);

  @override
  final Paths paths;
  @override
  late final _DownloadProbe downloads = _DownloadProbe(paths.profile);
  @override
  late final profile = _Profile(paths)..showChineseSubtitles = false;
  @override
  late final net = CatalogWeb(profile.networkRules, paths.cache, policy: () => profile.networkPolicy);
  @override
  String get btCache => p.join(paths.profile, 'bt');
  @override
  final channel = const MethodChannel('app.togata/mobile');
  @override
  Future<void> setAutoPip(bool enabled) => profile.setAutoPip(enabled);

  final btCalls = <String>[];
  bool failed = false, networkChanged = false, headerReady = true;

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
          if (networkChanged) ...{'failureCode': 'bt-network-changed', 'failure': '网络已变化'},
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
  final gestures = <String>[];
  final relayUrls = <String>[];
  bool segmentFailed = false, policyBlocked = false;
  int diagnostics = 0;
  bool sampled = false;

  Message relay(String op, Message body) {
    switch (op) {
      case 'relayOpen':
        relayUrls.add(body['url']);
        segmentFailed = policyBlocked = false;
        return {'url': 'http://127.0.0.1:41022/session/${relayUrls.length}.m3u8'};
      case 'relayPlaybackIssue':
        return {'failed': segmentFailed, 'policyBlocked': policyBlocked};
      case 'relayClose':
      case 'relaySeek':
      case 'relayPrefetch':
        return {};
      default:
        fail('意外的中继命令 $op');
    }
  }

  final opens = <Map>[];
  final closes = <int>[];
  final seeks = <int>[];
  final audio = <String>[];
  final subtitles = <String>[];
  final delays = <double>[];
  bool frame = true, paused = false, buffering = false, ended = false;
  bool includeActualClock = false;
  int? actualClock;
  String selected = '';
  String? selectedAudio;
  int position = 0, length = 600000;
  int? reportedPosition;
  Completer<void>? seekAck, stateAck;
  final Map<int, int> openPositions = {};
  final Map<int, int> lengths = {};
  final Map<int, (int, int)> dimensions = {};

  Future<Object?> call(MethodCall call) async {
    final args = call.arguments as Map;
    switch (call.method) {
      case 'speed':
      case 'brightness':
      case 'volume':
        gestures.add(call.method);
        return .5;
      case 'open':
        opens.add(args);
        selected = '';
        selectedAudio = null;
        ended = false;
        position = openPositions[opens.length] ?? args['positionMs'] as int;
        paused = args['paused'] == true;
        return opens.length;
      case 'close':
        closes.add(args['textureId']);
      case 'seek':
        position = args['positionMs'];
        seeks.add(position);
        final ack = seekAck;
        seekAck = null;
        await ack?.future;
      case 'pause':
        paused = true;
      case 'play':
        paused = false;
      case 'audio':
        final id = args['id'] as String;
        selectedAudio = id;
        audio.add(id);
      case 'subtitle':
        selected = args['id'];
        subtitles.add(selected);
      case 'subtitleDelay':
        delays.add(args['seconds']);
      case 'state':
        sampled = args['diagnostics'] == true;
        if (sampled) diagnostics++;
        final ack = stateAck;
        stateAck = null;
        await ack?.future;
        final sid = opens.length == 1 ? '2' : '8';
        final primaryAudio = opens.length == 1 ? '1' : '10';
        final alternateAudio = opens.length == 1 ? '3' : '30';
        final (width, height) = dimensions[opens.length] ?? (1920, 1080);
        return {
          'durationMs': lengths[opens.length] ?? length,
          'positionMs': reportedPosition ?? position,
          if (includeActualClock) 'actualPositionMs': actualClock,
          'playing': !paused && !buffering && !ended,
          'ended': ended,
          'frameReady': frame,
          'width': width,
          'height': height,
          if (args['diagnostics'] == true) ...{
            'codec': 'hevc',
            'decoder': 'videotoolbox',
            'buffer': 8.5,
            'dropped': 0,
          },
          'buffering': buffering,
          'audioTracks': [
            {'id': primaryAudio, 'label': '#$primaryAudio · 原声', 'selected': selectedAudio == null},
            {'id': alternateAudio, 'label': '#$alternateAudio · 评论音轨', 'selected': selectedAudio == alternateAudio},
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
  const pip = MethodChannel('app.togata/pip');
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
  late List<MethodCall> pipCalls;

  setUp(() async {
    final root = await Directory(p.absolute('_work', 'ultra-mobplay')).create(recursive: true);
    temp = await root.createTemp('flow-');
    library = _Library(temp);
    native = _Native();
    pipCalls = [];
    messenger.setMockMethodCallHandler(pip, (call) async {
      pipCalls.add(call);
      return switch (call.method) {
        'prepare' || 'enter' => true,
        'update' => null,
        _ => fail('意外的小窗命令 ${call.method}'),
      };
    });
    messenger.setMockMethodCallHandler(bridge, native.call);
    messenger.setMockMethodCallHandler(library.channel, (_) async => null);
  });

  tearDown(() async {
    messenger.setMockMethodCallHandler(bridge, null);
    messenger.setMockMethodCallHandler(pip, null);
    messenger.setMockMethodCallHandler(library.channel, null);
    library.dispose();
    await temp.delete(recursive: true);
  });

  Future<void> start(
    WidgetTester tester,
    List<MovieSource> routes, {
    int? positionMs,
    Film? movie,
    List<BtOption> versions = const [],
    bool withPip = false,
    bool withRelay = false,
  }) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 860);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    await tester.pumpWidget(
      MaterialApp(
        theme: magazineTheme(false),
        home: MobilePlayerPage(
          library: library,
          film: movie ?? film,
          routes: routes,
          versions: versions,
          positionMs: positionMs,
          relayCommand: withRelay ? native.relay : null,
          pip: withPip ? pip : null,
        ),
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

  Future<void> pipEvent(WidgetTester tester, String event, {bool? background}) async {
    final args = {'textureId': 1, if (background != null) 'background': background};
    final data = pip.codec.encodeMethodCall(MethodCall(event, args));
    final result = await messenger.handlePlatformMessage(pip.name, data, null);
    pip.codec.decodeEnvelope(result!);
    await tester.pump();
  }

  testWidgets('锁定时隐藏其他控件，滑动、长按、双击和返回均不能解锁或影响播放', (tester) async {
    await start(tester, [direct], withPip: true);
    final lock = find.byTooltip('锁定'), unlock = find.byTooltip('解锁');
    final origin = tester.getCenter(lock);
    expect(tester.getSize(lock), const Size.square(40));
    expect(origin.dx, lessThan(60));
    native.gestures.clear();
    await tap(tester, lock);
    expect(tester.getCenter(unlock), origin);
    expect(find.byTooltip('暂停'), findsNothing);
    expect(find.byTooltip('留影'), findsNothing);
    expect(find.byTooltip('更多操作'), findsNothing);
    expect(find.byType(Slider), findsNothing);
    const center = Offset(180, 400);
    await tester.dragFrom(center, const Offset(120, 0));
    await tester.dragFrom(center, const Offset(0, 100));
    await tester.dragFrom(const Offset(300, 400), const Offset(0, -100));
    await tester.longPressAt(center);
    await tester.tapAt(center);
    await tester.pump(const Duration(milliseconds: 100));
    await tester.tapAt(center);
    await tester.pump(const Duration(seconds: 4));
    expect(unlock, findsNothing);
    expect(native.seeks, isEmpty);
    expect(native.gestures, isEmpty);
    expect(native.paused, isFalse);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(tester.getCenter(unlock), origin);
    expect(native.closes, isEmpty);
    expect(pipCalls.where((c) => c.method == 'enter'), isEmpty);
    await tap(tester, unlock);
    expect(find.byTooltip('暂停'), findsOneWidget);
    await tester.dragFrom(center, const Offset(120, 0));
    await tester.pumpAndSettle();
    expect(native.seeks.single, greaterThan(0));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('播放设置可以把相机和锁一起移到右侧并开启自动小窗，转屏后位置保留', (tester) async {
    await start(tester, [direct], withPip: true);
    await tap(tester, find.byTooltip('更多操作'));
    await tap(tester, find.text('右侧'));
    await tap(tester, find.text('自动小窗播放'));
    await tap(tester, find.byTooltip('关闭'));
    expect(library.profile.railRight, isTrue);
    expect(library.profile.autoPip, isTrue);
    expect(pipCalls.last.arguments['auto'], isTrue);
    for (final size in [const Size(390, 860), const Size(860, 390)]) {
      tester.view.physicalSize = size;
      await tester.pumpAndSettle();
      final lock = tester.getCenter(find.byTooltip('锁定'));
      final photo = tester.getCenter(find.byTooltip('留影'));
      expect(lock.dx, greaterThan(size.width - 60));
      expect(lock - photo, const Offset(0, 52));
    }
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('播放器下载用换线后的 HLS 地址和实测分辨率，不重开播放', (tester) async {
    final first = MovieSource(url: 'https://example.com/first.m3u8', label: '主清单甲');
    final second = MovieSource(url: 'https://example.com/second.m3u8', label: '主清单乙');
    native.dimensions[2] = (1280, 720);
    await start(tester, [first, second], movie: film.copyWith(personal: true));
    await tap(tester, find.text('画质'));
    await tap(tester, find.text('主清单乙'));
    expect(native.opens.last['url'], second.url);
    await tap(tester, find.byTooltip('更多操作'));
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

  testWidgets('片长相同但版别冲突，取消保留原片与字幕，确认后重置字幕且保留原断点', (tester) async {
    final first = direct.copyWith(label: '院线版');
    final second = next.copyWith(label: 'Directors.Cut', durationSeconds: 600);
    await start(tester, [first, second], positionMs: 23456);
    await tap(tester, find.byTooltip('字幕'));
    await tap(tester, find.text('#2 · 英语'));
    await tap(tester, find.byTooltip('字幕'));
    await tap(tester, find.text('字幕延迟'));
    await tap(tester, find.text('+0.5 秒'));
    await tap(tester, find.byTooltip('关闭'));
    for (final action in ['取消', '切换版本']) {
      await tap(tester, find.text('画质'));
      await tap(tester, find.text('Directors.Cut'));
      expect(find.text('导演剪辑版 · 10:00'), findsOneWidget);
      expect(native.opens, hasLength(1));
      await tap(tester, find.text(action));
      if (action == '取消') {
        expect(find.text('内封原文'), findsOneWidget);
        expect(native.delays.last, .5);
      }
    }
    await tester.pump(const Duration(milliseconds: 300));
    expect(native.opens.last['positionMs'], 0);
    expect(native.subtitles, ['2']);
    expect(find.text('内封原文'), findsNothing);
    native.position = 18000;
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpWidget(const SizedBox());
    final entry = library.profile.last(film)!;
    expect(entry.resumeFor(PlaybackCut.of(first))?.position, 23.456);
    expect(entry.resumeFor(PlaybackCut.of(second))?.position, 18);
  });

  testWidgets('手机片长相同但标注不同，不能把历史位置带入新版本', (tester) async {
    final first = direct.copyWith(label: '院线版');
    final second = next.copyWith(label: '导演剪辑版', durationSeconds: 600);
    library.profile.record(film, 120, 600, source: HistorySource.capture(first));
    await start(tester, [second]);
    expect(native.opens.single['positionMs'], 0);
    await tester.pumpWidget(const SizedBox());
    expect(library.profile.last(film)?.resume, 120);
  });

  testWidgets('跨分类和档位不打断放映，点选同剪辑 BT 直接续播', (tester) async {
    await start(tester, [direct, bt], positionMs: 23456);
    await tap(tester, find.text('画质'));
    await tap(tester, find.text('BT 片源'));
    await tap(tester, find.text('1080p'));
    expect(native.opens, hasLength(1));
    expect(library.btCalls, isEmpty);
    await tap(tester, find.text('实测乙'));
    expect(native.opens.last['positionMs'], 23456);
    expect(native.opens.last['torrentBytes'], 4194304);
    await tap(tester, find.byTooltip('更多操作'));
    await tap(tester, find.text('播放信息'));
    expect(find.textContaining('有效握手 9'), findsOneWidget);
    await tap(tester, find.byTooltip('关闭'));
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

  testWidgets('同集从普通线路改选未测 BT 再换回普通线路，按各次最新进度续播', (tester) async {
    final episode = Film(id: 'episode:fixture.1', title: '样片 · 第1集');
    final option = BtOption(
      name: 'Fixture.S01E01.mkv',
      episodeFile: 'Fixture.S01E01.mkv',
      episodeRef: (imdb: 'tt1234567', season: 1, episode: 1),
      provider: 'Torrentio',
      quality: '1080p',
      magnet: bt.url,
    );
    final torrent = MovieSource(provider: 'BT', url: option.magnet, label: option.name);
    library.profile.record(episode, 32.123, 600, source: HistorySource.capture(direct));
    native.length = 618000;
    await start(tester, [torrent], movie: episode, versions: [option]);
    expect(native.opens.single['paused'], isTrue);
    expect(native.seeks, [27123]);
    native.position = 45123;
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpWidget(const SizedBox());
    expect(library.profile.history.single.source?.episodeRef, option.episodeRef);
    native.length = 600000;
    await start(tester, [direct], movie: episode);
    expect(native.opens.last['positionMs'], 40123);
    expect(native.seeks, [27123]);
    await tester.pumpWidget(const SizedBox());
    expect(library.profile.history.single.resume, 45.123);
  });

  testWidgets('播放中 BT 换普通线路允许片长小幅差异，保留当前位置', (tester) async {
    final online = direct.copyWith(durationSeconds: 615);
    native.lengths[2] = 615000;
    await start(tester, [bt, online], positionMs: 27123);
    await tap(tester, find.text('版本'));
    await tap(tester, find.text('普通片源'));
    await tap(tester, find.text('普通甲'));
    expect(find.text('从头播放新版本？'), findsNothing);
    expect(native.opens.last['url'], online.url);
    expect(native.opens.last['positionMs'], 27123);
    expect(native.seeks, isEmpty);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('连续横滑基于最近一次目标，忽略原生旧进度', (tester) async {
    await start(tester, [direct], positionMs: 28345);
    native.reportedPosition = 28345;
    for (var i = 0; i < 2; i++) {
      await tester.dragFrom(const Offset(110, 400), const Offset(130, 0));
      await tester.pump(const Duration(milliseconds: 300));
    }
    expect(native.seeks, [68345, 108345]);
    native.reportedPosition = null;
    await tester.pump(const Duration(milliseconds: 300));
    expect(tester.widget<Slider>(find.byType(Slider)).value, 108345);
    await tester.pumpWidget(const SizedBox());
  });

  const beforeAdSeek = 320145;
  const hlsTarget = 280145;
  final hls = MovieSource(url: 'https://example.com/vod.m3u8', label: '在线点播');

  Future<void> sampleSeek(WidgetTester tester, int count, {int advance = 0}) async {
    for (var i = 0; i < count; i++) {
      native.position += advance;
      await tester.pump(const Duration(milliseconds: 240));
    }
  }

  final primary = hls.copyWith(
    verified: true,
    measured: true,
    width: 1920,
    height: 1080,
    durationSeconds: 600,
  );
  final backup = primary.copyWith(url: 'https://example.com/backup.m3u8', label: '备用线路');

  testWidgets('手机播放信息按需采集解码数据并在 HLS 防护拦截后更新', (tester) async {
    await start(tester, [primary], positionMs: beforeAdSeek, withRelay: true);
    await sampleSeek(tester, 3);
    expect(native.diagnostics, 0);
    await tap(tester, find.byTooltip('更多操作'));
    await tap(tester, find.text('播放信息'));
    await sampleSeek(tester, 5);
    expect(find.text('硬件解码 · videotoolbox'), findsOneWidget);
    expect(find.text('约可播 8.5 秒'), findsOneWidget);
    expect(find.text('0 帧'), findsOneWidget);
    expect(find.textContaining('example.com'), findsNothing);
    await tap(tester, find.byTooltip('关闭'));
    final count = native.diagnostics;
    await sampleSeek(tester, 4);
    expect(native.diagnostics, count);
    await tap(tester, find.byTooltip('更多操作'));
    await tap(tester, find.text('播放信息'));
    native.segmentFailed = native.policyBlocked = true;
    await sampleSeek(tester, 5);
    expect(find.text('网络防护已拦截'), findsOneWidget);
    expect(native.relayUrls, [primary.url]);
    await tester.pumpWidget(const SizedBox());
    library.net.dispose();
  });

  for (final (rule, target, mode, allowed) in [
    (DomainAction.proxy, null, 0, false),
    (DomainAction.proxy, DomainAction.proxy, 0, true),
    (DomainAction.system, null, 1, false),
    (DomainAction.system, null, 2, false),
    (DomainAction.system, DomainAction.block, 0, false),
  ]) {
    testWidgets('自动换线遵守域名和媒体路由限制 $rule → $target / $mode', (tester) async {
      library.profile.networkPolicy = NetworkPolicy(NetworkProtection.custom, {
        'example.com': rule,
        if (target != null) 'backup.example.org': target,
      });
      library.profile.networkRules[CatalogWeb.hlsRule] = mode;
      final candidate = backup.copyWith(url: 'https://backup.example.org/film.m3u8');
      await start(tester, [primary, candidate], positionMs: beforeAdSeek, withRelay: true);
      native.segmentFailed = true;
      await sampleSeek(tester, 3);
      expect(native.relayUrls, [primary.url, if (allowed) candidate.url]);
      expect(find.text('重试'), allowed ? findsNothing : findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      library.net.dispose();
    });
  }

  testWidgets('分片故障优先于跳过缺片后的片尾，保留原断点、倍速和同名字幕，单场不循环换线', (tester) async {
    await library.remember(film, 28234, 600000);
    final file = MovieSource(
      url: 'https://example.com/earlier.mp4',
      verified: true,
      measured: true,
      width: 1920,
      height: 1080,
      durationSeconds: 600,
    );
    await start(tester, [primary, file, backup], withRelay: true);
    await tap(tester, find.text('1×'));
    await tap(tester, find.byTooltip('加速'));
    await tap(tester, find.byTooltip('关闭'));
    await tap(tester, find.byTooltip('字幕'));
    await tap(tester, find.text('#2 · 英语'));
    native.segmentFailed = native.ended = true;
    native.position = 600000;
    native.frame = false;
    await sampleSeek(tester, 2);
    expect(native.relayUrls, [primary.url, backup.url]);
    expect(native.opens.last['positionMs'], 23234);
    expect(native.opens.last['speed'], 1.25);
    expect(native.paused, isTrue);
    expect(find.text('正在自动换线'), findsOneWidget);
    expect(library.profile.last(film)?.resume, 28.234);
    native.frame = true;
    await sampleSeek(tester, 3);
    expect(native.paused, isFalse);
    expect(native.subtitles, ['2', '8']);
    expect(find.textContaining('已自动换线'), findsOneWidget);
    native.position = 42912;
    await sampleSeek(tester, 1);
    native.segmentFailed = true;
    await sampleSeek(tester, 2);
    expect(native.relayUrls, hasLength(2));
    expect(find.text('重试'), findsOneWidget);
    expect(library.profile.last(film)?.resume, 42.912);
    expect(library.profile.last(film)?.source?.matchesRoute(backup), isTrue);
    await tester.pumpWidget(const SizedBox());
  });

  for (final reason in ['网络防护', '严格防护', '暂停', '后台暂停', '手选', '拖动', '换网', '关闭设置', '个人片库']) {
    testWidgets('HLS 分片失败时尊重$reason，不自动换线', (tester) async {
      if (reason == '关闭设置') await library.profile.setAutoSwitchMobile(false);
      if (reason == '严格防护') library.profile.networkPolicy = NetworkPolicy.strict;
      await start(
        tester,
        [primary, backup],
        withRelay: true,
        movie: film.copyWith(personal: reason == '个人片库'),
        positionMs: beforeAdSeek,
      );
      switch (reason) {
        case '网络防护':
          native.policyBlocked = true;
        case '暂停':
          await tap(tester, find.byTooltip('暂停'));
        case '后台暂停':
          tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
          await tester.pump();
          expect(native.paused, isTrue);
          native.segmentFailed = true;
          tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        case '手选':
          await tap(tester, find.text('1080p'));
          await tap(tester, find.text('备用线路'));
        case '拖动':
          await tester.dragFrom(const Offset(260, 400), const Offset(-130, 0));
        case '换网':
          RustBt.networkChanged();
      }
      native.segmentFailed = true;
      await sampleSeek(tester, 2);
      expect(find.text('重试'), findsOneWidget);
      if (reason == '网络防护') expect(find.textContaining('防护拦截'), findsOneWidget);
      expect(native.relayUrls, [primary.url, if (reason == '手选') backup.url]);
      expect(library.profile.last(film)?.resume, beforeAdSeek / 1000);
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets('自动换线等待首帧时手选第三条线路，取消等待且不再切回', (tester) async {
    final chosen = primary.copyWith(url: 'https://example.com/chosen.m3u8', label: '手选线路');
    await start(tester, [primary, backup, chosen], positionMs: beforeAdSeek);
    native.ended = true;
    native.frame = false;
    await sampleSeek(tester, 2);
    expect(find.text('正在自动换线'), findsOneWidget);
    await tester.tap(find.text('1080p'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    native.frame = true;
    await tester.tap(find.text('手选线路'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 21));
    expect(native.opens.map((open) => open['url']), [primary.url, backup.url, chosen.url]);
    expect(native.opens.last['positionMs'], beforeAdSeek);
    expect(native.paused, isFalse);
    expect(find.text('重试'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('换线等待期间打开线路页，超时后手选原线路可以继续播放', (tester) async {
    await start(tester, [primary, backup], positionMs: beforeAdSeek);
    native.frame = false;
    native.ended = true;
    await sampleSeek(tester, 2);
    expect(find.text('正在自动换线'), findsOneWidget);
    await tester.tap(find.text('1080p'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 21));
    expect(find.textContaining('自动换线失败'), findsOneWidget);
    native.frame = true;
    await tap(tester, find.text(primary.label));
    expect(native.opens.map((open) => open['url']), [primary.url, backup.url, primary.url]);
    expect(native.opens.last['positionMs'], beforeAdSeek);
    expect(find.text('重试'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  for (final outcome in ['片长变化', '画质变化', '错误落点', '超时', '切到后台', '启用严格防护']) {
    testWidgets('HLS 提前结束后备用线路$outcome，保留原断点，手动重试仍在原线路', (tester) async {
      await start(tester, [primary, backup], positionMs: beforeAdSeek);
      switch (outcome) {
        case '片长变化':
          native.lengths[2] = 745000;
        case '画质变化':
          native.dimensions[2] = (1280, 720);
        case '错误落点':
          native.openPositions[2] = 0;
        default:
          native.frame = false;
      }
      native.ended = true;
      await sampleSeek(tester, 2);
      if (outcome == '超时') await tester.pump(const Duration(seconds: 21));
      if (outcome == '启用严格防护') {
        library.profile.networkPolicy = NetworkPolicy.strict;
        native.frame = true;
        await sampleSeek(tester, 2);
      }
      if (outcome == '切到后台') {
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        await tester.pump();
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        await tester.pump();
      }
      expect(native.opens.map((open) => open['url']), [primary.url, backup.url]);
      expect(native.paused, isTrue);
      expect(find.textContaining('提前结束'), findsOneWidget);
      expect(find.textContaining('自动换线失败'), findsOneWidget);
      expect(library.profile.last(film)?.resume, beforeAdSeek / 1000);
      expect(library.profile.last(film)?.source?.matchesRoute(primary), isTrue);
      if (outcome == '画质变化') {
        await tap(tester, find.byTooltip('更多操作'));
        expect(find.text('画面比例'), findsNothing);
        await tap(tester, find.text('播放信息'));
        expect(find.text('原线路提前结束'), findsOneWidget);
        expect(
          find.descendant(of: find.byType(PlaybackInfo), matching: find.textContaining('备用线路的实测片长或画质不符')),
          findsOneWidget,
        );
        await tap(tester, find.byTooltip('关闭'));
      }
      native.frame = true;
      await tap(tester, find.text('重试'));
      expect(native.opens.last['url'], primary.url);
      expect(native.opens.last['positionMs'], beforeAdSeek);
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets('HLS 续播回看期间提前结束，重试按中断位置，追上原进度后才更新记录', (tester) async {
    await library.remember(film, 6000, 12000);
    native.length = 12000;
    await start(tester, [hls.copyWith(durationSeconds: 12)]);
    expect(native.opens.single['positionMs'], 1000);
    native.position = 1830;
    native.ended = true;
    await sampleSeek(tester, 1);
    expect(library.profile.last(film)?.resume, 6);
    await tap(tester, find.text('重试'));
    expect(native.opens.last['positionMs'], 1830);
    await tap(tester, find.byTooltip('暂停'));
    expect(library.profile.last(film)?.resume, 6);
    native.position = 7350;
    await sampleSeek(tester, 1);
    await tester.pumpWidget(const SizedBox());
    expect(library.profile.last(film)?.resume, 7.35);
  });

  testWidgets('BT 回看期间自动重试再切网，保留上次进度，确认后从实际中断位置重连', (tester) async {
    await library.remember(film, 6000, 600000);
    await start(tester, [bt]);
    native.position = 1830;
    native.ended = true;
    await sampleSeek(tester, 2);
    expect(native.opens.map((open) => open['positionMs']), [1000, 1830]);
    expect(library.profile.last(film)?.resume, 6);
    library.networkChanged = true;
    await sampleSeek(tester, 1);
    expect(library.profile.last(film)?.resume, 6);
    library.networkChanged = false;
    await tap(tester, find.text('确认网络并重连'));
    expect(native.opens.map((open) => open['positionMs']), [1000, 1830, 1830]);
    await tester.pumpWidget(const SizedBox());
    expect(library.profile.last(film)?.resume, 6);
    await tester.runAsync(library.profile.protectionLog.settle);
    expect(library.profile.protectionLog.entries.single.event, ProtectionEvent.networkChanged);
  });

  testWidgets('续播时主动回拖，以确认后的实际位置更新记录', (tester) async {
    await library.remember(film, beforeAdSeek + 5000, 600000);
    await start(tester, [hls]);
    await tap(tester, find.byTooltip('暂停'));
    await tester.dragFrom(const Offset(260, 400), const Offset(-130, 0));
    await sampleSeek(tester, 8);
    expect(native.seeks, [beforeAdSeek, hlsTarget]);
    await tester.pumpWidget(const SizedBox());
    expect(library.profile.last(film)?.resume, hlsTarget / 1000);
  });

  testWidgets('续播实测为另一剪辑，从头重播后保存新片进度', (tester) async {
    await library.remember(film, 6000, 600000);
    native.length = 900000;
    await start(tester, [hls]);
    expect(native.position, 0);
    native.position = 4100;
    await sampleSeek(tester, 1);
    await tester.pumpWidget(const SizedBox());
    expect(library.profile.last(film)?.resume, 4.1);
    expect(library.profile.last(film)?.duration, 900);
  });

  for (final (action, startMs) in [('自动续播', null), ('从头重播', 0), ('跳到留影', 1700)]) {
    testWidgets('旧进度不足五秒，$action按对应位置保存', (tester) async {
      await library.remember(film, 4100, 600000);
      await start(tester, [hls], positionMs: startMs);
      expect(native.opens.single['positionMs'], startMs ?? 0);
      native.position = 2010;
      await sampleSeek(tester, 1);
      await tester.pumpWidget(const SizedBox());
      expect(library.profile.last(film)?.position, startMs == null ? 4.1 : 2.01);
    });
  }

  testWidgets('在线 HLS 缓冲时短暂报告目标，出画后跳回则按同一路线目标重开', (tester) async {
    await start(tester, [hls], positionMs: beforeAdSeek);
    await tap(tester, find.byTooltip('暂停'));
    await tap(tester, find.text('1×'));
    await tap(tester, find.byTooltip('加速'));
    await tap(tester, find.byTooltip('关闭'));
    await tap(tester, find.byTooltip('更多操作'));
    await tap(tester, find.byTooltip('音轨'));
    await tap(tester, find.text('#3 · 评论音轨'));
    native.buffering = true;
    await tester.dragFrom(const Offset(260, 400), const Offset(-130, 0));
    await sampleSeek(tester, 9);
    expect(native.seeks, [hlsTarget]);
    expect(native.opens, hasLength(1));
    expect(library.profile.last(film)?.resume, beforeAdSeek / 1000);

    native.buffering = false;
    native.frame = false;
    await sampleSeek(tester, 8);
    expect(native.opens, hasLength(1));
    native.frame = true;
    await sampleSeek(tester, 2);
    native.position = beforeAdSeek;
    await sampleSeek(tester, 3);
    expect(native.opens, hasLength(1));
    expect(tester.widget<Slider>(find.byType(Slider)).value, hlsTarget);
    expect(library.profile.last(film)?.resume, beforeAdSeek / 1000);

    await sampleSeek(tester, 5);
    expect(native.opens, hasLength(2));
    expect(native.opens.last, containsPair('url', hls.url));
    expect(native.opens.last, containsPair('positionMs', hlsTarget));
    expect(native.opens.last, containsPair('paused', true));
    expect(native.opens.last, containsPair('speed', 1.25));
    expect(library.profile.last(film)?.resume, beforeAdSeek / 1000);
    await sampleSeek(tester, 6);
    expect(native.audio, ['3', '30']);
    expect(tester.widget<Slider>(find.byType(Slider)).value, hlsTarget);
    expect(library.profile.last(film)?.resume, hlsTarget / 1000);
    await tester.pumpWidget(const SizedBox());
  });

  for (final changedLength in [false, true]) {
    testWidgets('在线 HLS 重开${changedLength ? '片长变化' : '仍跳错'}时显示失败并保留进度', (tester) async {
      await start(tester, [hls], positionMs: beforeAdSeek);
      await tap(tester, find.byTooltip('暂停'));
      if (changedLength) {
        native.lengths[2] = 650000;
      } else {
        native.openPositions[2] = beforeAdSeek;
      }
      await tester.dragFrom(const Offset(260, 400), const Offset(-130, 0));
      native.position = beforeAdSeek;
      await sampleSeek(tester, 20);
      expect(native.opens.map((open) => open['positionMs']), [beforeAdSeek, hlsTarget]);
      expect(find.textContaining('无法跳转到 ${mobileTime(hlsTarget)}'), findsOneWidget);
      expect(library.profile.last(film)?.resume, beforeAdSeek / 1000);
      await tap(tester, find.text('重试'));
      expect(native.opens.last['positionMs'], hlsTarget);
      await sampleSeek(tester, 6);
      expect(native.opens, hasLength(3));
      expect(library.profile.last(film)?.resume, hlsTarget / 1000);
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets('在线 HLS 连续横滑只校验最新目标，忽略还没返回的旧跳转', (tester) async {
    await start(tester, [hls], positionMs: beforeAdSeek);
    await tap(tester, find.byTooltip('暂停'));
    final firstAck = native.seekAck = Completer<void>();
    await tester.dragFrom(const Offset(260, 400), const Offset(-130, 0));
    native.position = beforeAdSeek;
    await sampleSeek(tester, 8);
    expect(native.opens, hasLength(1));
    await tester.dragFrom(const Offset(260, 400), const Offset(-130, 0));
    const latest = hlsTarget - 40000;
    expect(native.seeks, [hlsTarget, latest]);
    native.position = hlsTarget;
    firstAck.complete();
    await sampleSeek(tester, 10);
    expect(native.opens.map((open) => open['positionMs']), [beforeAdSeek, latest]);
    await sampleSeek(tester, 6);
    expect(tester.widget<Slider>(find.byType(Slider)).value, latest);
    expect(library.profile.last(film)?.resume, latest / 1000);
    await tester.pumpWidget(const SizedBox());
  });

  for (final isPoll in [false, true]) {
    testWidgets('在线 HLS 忽略旧${isPoll ? '轮询' : '跳转指令'}延迟报错', (tester) async {
      await start(tester, [hls], positionMs: beforeAdSeek);
      await tap(tester, find.byTooltip('暂停'));
      final lateError = Completer<void>();
      if (isPoll) {
        native.stateAck = lateError;
      } else {
        native.seekAck = lateError;
      }
      await tester.dragFrom(const Offset(260, 400), const Offset(-130, 0));
      await sampleSeek(tester, 1);
      await tester.dragFrom(const Offset(260, 400), const Offset(-130, 0));
      lateError.completeError(PlatformException(code: 'mpv', message: '旧请求失败'));
      await sampleSeek(tester, 9);
      expect(native.seeks, [hlsTarget, hlsTarget - 40000]);
      expect(native.opens, hasLength(1));
      expect(native.closes, isEmpty);
      expect(find.text('旧请求失败'), findsNothing);
      expect(library.profile.last(film)?.resume, (hlsTarget - 40000) / 1000);
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets('在线 HLS 当前跳转指令被拒绝时可以在原目标重试', (tester) async {
    await start(tester, [hls], positionMs: beforeAdSeek);
    await tap(tester, find.byTooltip('暂停'));
    final ack = native.seekAck = Completer<void>();
    await tester.dragFrom(const Offset(260, 400), const Offset(-130, 0));
    ack.completeError(PlatformException(code: 'mpv', message: '无法设置播放时间'));
    await tester.pumpAndSettle();
    expect(find.text('无法设置播放时间'), findsOneWidget);
    await tap(tester, find.text('重试'));
    await sampleSeek(tester, 6);
    expect(native.opens.last['positionMs'], hlsTarget);
    expect(library.profile.last(film)?.resume, hlsTarget / 1000);
    await tester.pumpWidget(const SizedBox());
  });

  for (final doubleSpeed in [false, true]) {
    testWidgets('在线 HLS ${doubleSpeed ? '两倍速打开菜单' : '慢进度'}时按实际进度记录', (tester) async {
      await start(tester, [hls], positionMs: beforeAdSeek);
      if (doubleSpeed) {
        await tap(tester, find.text('1×'));
        await tap(tester, find.text('2×'));
        await tap(tester, find.byTooltip('关闭'));
      }
      await tester.dragFrom(const Offset(260, 400), const Offset(-130, 0));
      if (doubleSpeed) await tap(tester, find.text('画质'));
      final advance = doubleSpeed ? 480 : 30;
      await sampleSeek(tester, 7, advance: advance);
      if (doubleSpeed) await tap(tester, find.byTooltip('关闭'));
      expect(native.opens, hasLength(1));
      expect(tester.widget<Slider>(find.byType(Slider)).value, hlsTarget + 7 * advance);
      expect(library.profile.last(film)!.resume, greaterThan(hlsTarget / 1000));
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets('在线 HLS 拖到片尾后无时钟和画面时仍确认完播', (tester) async {
    await start(tester, [hls], positionMs: 580000);
    await tester.dragFrom(const Offset(110, 400), const Offset(130, 0));
    native.frame = false;
    native.ended = native.includeActualClock = true;
    native.position = native.length = 0;
    await sampleSeek(tester, 12);
    expect(native.seeks, [600000]);
    expect(native.opens, hasLength(1));
    expect(find.text('放映结束'), findsOneWidget);
    expect(tester.widget<Slider>(find.byType(Slider)).value, 600000);
    expect(library.profile.last(film)?.finished, isTrue);
    expect(library.profile.last(film)?.position, 600);
    await tester.pumpWidget(const SizedBox());
  });

  for (final actualClock in [hlsTarget, null]) {
    testWidgets('在线 HLS 中段跳转${actualClock == null ? '时钟缺失' : '时钟尚在中段'}的提前 EOF 会重开', (tester) async {
      await start(tester, [hls], positionMs: beforeAdSeek);
      await tester.dragFrom(const Offset(260, 400), const Offset(-130, 0));
      native.frame = false;
      native.ended = native.includeActualClock = true;
      native.actualClock = actualClock;
      native.reportedPosition = 600000;
      await sampleSeek(tester, 9);
      expect(native.opens.map((open) => open['positionMs']), [beforeAdSeek, hlsTarget]);
      expect(library.profile.last(film)?.resume, beforeAdSeek / 1000);
      expect(library.profile.last(film)?.finished, isFalse);
      native.frame = true;
      native.includeActualClock = false;
      native.reportedPosition = null;
      await sampleSeek(tester, 6, advance: 240);
      expect(library.profile.last(film)?.resume, greaterThan(hlsTarget / 1000));
      expect(native.opens, hasLength(2));
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets('在线 HLS 等待确认落点时切换线路，旧线路不再重开', (tester) async {
    await start(tester, [hls, direct], positionMs: beforeAdSeek);
    await tap(tester, find.byTooltip('暂停'));
    await tester.dragFrom(const Offset(260, 400), const Offset(-130, 0));
    native.position = beforeAdSeek;
    await sampleSeek(tester, 3);
    await tap(tester, find.text('画质'));
    await sampleSeek(tester, 8);
    expect(native.opens, hasLength(1));
    await tap(tester, find.text('普通甲'));
    await sampleSeek(tester, 8);
    expect(native.opens.map((open) => open['url']), [hls.url, direct.url]);
    expect(native.opens.last['positionMs'], hlsTarget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('在线 HLS 等待确认落点时退出，只记录最后确认的进度', (tester) async {
    const lastConfirmed = beforeAdSeek + 4100;
    await start(tester, [hls], positionMs: beforeAdSeek);
    native.position = lastConfirmed;
    await sampleSeek(tester, 1);
    expect(library.profile.last(film), isNull);
    await tester.dragFrom(const Offset(260, 400), const Offset(-130, 0));
    native.position = beforeAdSeek + 40000;
    await sampleSeek(tester, 3);
    await tester.pumpWidget(const SizedBox());
    await sampleSeek(tester, 8);
    expect(native.opens, hasLength(1));
    expect(library.profile.last(film)?.resume, lastConfirmed / 1000);
  });

  for (final candidate in [next.copyWith(durationSeconds: 0), hls]) {
    testWidgets('未标片长的${candidate.label}解码后不符，取消可回到原线路同一位置', (tester) async {
      native.lengths[2] = 900000;
      await start(tester, [direct, candidate], positionMs: 27123);
      await tap(tester, find.text('画质'));
      await tap(tester, find.text(candidate.label));
      expect(native.opens.last['paused'], isTrue);
      expect(find.text('从头播放新版本？'), findsOneWidget);
      await tap(tester, find.text('取消'));
      expect(native.opens, hasLength(3));
      expect(native.opens.last['url'], direct.url);
      expect(native.opens.last['positionMs'], 27123);
      expect(native.paused, isFalse);
      await tester.pumpWidget(const SizedBox());
    });
  }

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

  for (final source in [direct, bt]) {
    testWidgets('${source.label} 短时切屏暂停，回前台沿用原画面和会话', (tester) async {
      await start(tester, [source], positionMs: 27123);
      final original = tester.widget<Texture>(find.byType(Texture)).textureId;
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump(const Duration(seconds: 90));
      expect(native.paused, isTrue);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      expect(native.paused, isTrue);
      expect(tester.widget<Texture>(find.byType(Texture)).textureId, original);
      await tap(tester, find.byTooltip('播放'));
      expect(native.paused, isFalse);
      expect(native.position, 27123);
      expect(native.opens, hasLength(1));
      expect(native.closes, isEmpty);
      if (source == bt) {
        expect(library.btCalls.where((op) => op == 'btOpen'), hasLength(1));
        expect(library.btCalls, isNot(contains('dispose')));
      }
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets('BT 在两次解码采样之间播完，播放信息也切到结束状态', (tester) async {
    await start(tester, [bt], positionMs: 27123);
    await tap(tester, find.byTooltip('更多操作'));
    await tap(tester, find.text('播放信息'));
    await sampleSeek(tester, 5);
    if (!native.sampled) await sampleSeek(tester, 1);
    expect(native.sampled, isTrue);
    expect(find.textContaining('有效握手 9'), findsOneWidget);
    native.position = native.length;
    native.ended = true;
    await sampleSeek(tester, 4);
    expect(native.sampled, isFalse);
    expect(library.btCalls.last, 'dispose');
    expect(find.descendant(of: find.byType(PlaybackInfo), matching: find.text('放映结束')), findsOneWidget);
    expect(find.textContaining('有效握手 9'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('BT 后台超过两分钟释放，返回点继续播放从原进度重开', (tester) async {
    await start(tester, [bt], positionMs: 27123);
    native.position = 83456;
    await tester.pump(const Duration(milliseconds: 300));
    await tap(tester, find.byTooltip('更多操作'));
    await tap(tester, find.text('播放信息'));
    expect(find.textContaining('有效握手 9'), findsOneWidget);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump(const Duration(seconds: 121));
    expect(native.closes, [1]);
    expect(library.btCalls.last, 'dispose');
    expect(library.btCalls, isNot(contains('btKeep')));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.text('BT 连接已释放'), findsOneWidget);
    expect(find.textContaining('有效握手 9'), findsNothing);
    await tap(tester, find.byTooltip('关闭'));
    expect(find.byType(Texture), findsNothing);
    expect(native.opens, hasLength(1));
    await tap(tester, find.text('从 01:23 继续播放'));
    expect(native.opens, hasLength(2));
    expect(native.opens.last['positionMs'], 83456);
    expect(native.paused, isFalse);
    expect(library.btCalls.where((op) => op == 'btOpen'), hasLength(2));
    expect(library.btCalls, isNot(contains('btKeep')));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('关闭自动小窗仍可手动进入，先失焦再进入和恢复全屏都不中断播放', (tester) async {
    await start(tester, [direct], withPip: true);
    expect(pipCalls.single.method, 'prepare');
    expect(pipCalls.single.arguments, {'textureId': 1, 'auto': false, 'aspect': 16 / 9});
    await tap(tester, find.byTooltip('小窗播放'));
    expect(pipCalls.last.method, 'enter');
    expect(pipCalls.last.arguments, {'textureId': 1, 'aspect': 16 / 9});
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    expect(native.paused, isFalse);
    await pipEvent(tester, 'started');
    expect(find.byTooltip('返回'), findsNothing);
    expect(tester.widget<Texture>(find.byType(Texture)).textureId, 1);
    await pipEvent(tester, 'stopped', background: false);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(find.byTooltip('暂停'), findsOneWidget);
    expect(native.paused, isFalse);
    expect(native.opens, hasLength(1));
    expect(native.closes, isEmpty);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('暂停后手动点小窗，系统确认进入才开始播放', (tester) async {
    await start(tester, [direct], withPip: true);
    await tap(tester, find.byTooltip('暂停'));
    await tap(tester, find.byTooltip('小窗播放'));
    expect(native.paused, isTrue);
    await pipEvent(tester, 'started');
    expect(native.paused, isFalse);
    expect(native.opens, hasLength(1));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('自动小窗在菜单期间禁用，点返回进入小窗继续播放', (tester) async {
    library.profile.autoPip = true;
    await start(tester, [direct], withPip: true);
    expect(pipCalls.single.arguments['auto'], isTrue);
    await tap(tester, find.byTooltip('更多操作'));
    expect(pipCalls.last.method, 'update');
    expect(pipCalls.last.arguments['auto'], isFalse);
    await tap(tester, find.byTooltip('关闭'));
    expect(pipCalls.last.arguments['auto'], isTrue);
    await tap(tester, find.byTooltip('返回'));
    expect(pipCalls.last.method, 'enter');
    await pipEvent(tester, 'started');
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    expect(native.paused, isFalse);
    expect(find.byType(MobilePlayerPage), findsOneWidget);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await pipEvent(tester, 'stopped', background: false);
    expect(native.closes, isEmpty);
    expect(find.byTooltip('暂停'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('切屏自动小窗持续播放 BT，关闭小窗才暂停并开始后台计时', (tester) async {
    library.profile.autoPip = true;
    await start(tester, [bt], withPip: true);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    expect(native.paused, isFalse);
    await pipEvent(tester, 'started');
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump(const Duration(seconds: 121));
    expect(native.paused, isFalse);
    expect(native.closes, isEmpty);
    expect(library.btCalls, isNot(contains('dispose')));
    await pipEvent(tester, 'stopped', background: true);
    expect(native.paused, isTrue);
    expect(native.closes, isEmpty);
    await tester.pump(const Duration(seconds: 121));
    expect(native.closes, [1]);
    expect(library.btCalls.last, 'dispose');
    expect(library.btCalls, isNot(contains('btKeep')));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpWidget(const SizedBox());
  });

  for (final outcome in ['未出画', '未校验', '播放中断', '正常退出']) {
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
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      expect(library.btCalls.where((op) => op == 'btKeep'), hasLength(outcome == '正常退出' ? 1 : 0));
      expect(library.btCalls.last, 'dispose');
    });
  }
}
