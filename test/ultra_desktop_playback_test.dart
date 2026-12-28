import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:togata/catalog/catalog.dart';
import 'package:togata/desk.dart';
import 'package:togata/desktop.dart';
import 'package:togata/environment.dart';
import 'package:togata/player/bt_probe.dart';
import 'package:togata/player/engine.dart';
import 'package:togata/player/screening.dart';
import 'package:togata/player/ticket.dart';
import 'package:togata/profile.dart';
import 'package:togata/transport.dart';
import 'package:togata/ui/player.dart';
import 'package:togata/ui/theme.dart';
import 'package:togata/worker.dart';

final _stream = 'a' * 48;
final _video = 'http://127.0.0.1:45678/$_stream/video.mp4';
final _oldAudioUrl = 'http://127.0.0.1:45678/${'b' * 48}/speech.mp4';
final _relay = 'http://127.0.0.1:45679/${'c' * 48}/index.m3u8';
final _v2 = 'urn:btmh:1220${'D' * 64}';
final _hybrid = 'magnet:?xt=urn:btih:${'A' * 40}&xt=$_v2';
const _listing = BtListing(
  title: 'Fixture',
  originalTitle: 'Fixture',
  year: 2025,
  imdb: 'tt1234567',
  url: 'https://rutor.info/torrent/123/fixture',
  quality: '1080p',
  provider: 'Rutor',
  durationSeconds: 7200,
);
BtOption _option(String magnet) =>
    BtOption(name: _listing.title, provider: _listing.provider, quality: _listing.quality, magnet: magnet);
final _film = Film(id: btMagnetId(_hybrid)!, title: 'Fixture', personal: true, indexed: true);
final _edition = BtEdition(
  _listing,
  BtMeasurement.observe(_listing, _option(_hybrid), width: 1920, height: 1080, seconds: 7200)!,
);

class _Window extends Fake implements Desktop {
  @override
  void Function(Object)? onVideoFailure;
  @override
  Uint8List protect(Uint8List value, {required bool decrypt}) => throw StateError('unexpected vault access');
  @override
  int get budget => 128;
  @override
  void showVideo(Rect pixels, {int top = 0, int bottom = 0, int right = 0}) {}
  @override
  void keepAwake(bool on) {}
}

class _Decoder extends Fake implements Engine {
  final _events = StreamController<PlaybackEvent>.broadcast(sync: true);
  final seeks = <double>[];
  int generation = 0;
  int loads = 0;
  double duration = 7200, lastStart = 0, lastSpeed = 1;
  double? startOverride, seekOverride;
  bool lastPaused = false, probe = false, failNextLoad = false;

  @override
  Stream<PlaybackEvent> get events => _events.stream;

  void emit(String name, double position) => _events.add(
    PlaybackEvent(
      generation,
      name,
      PlaybackSnapshot(
        width: 1920,
        height: 1080,
        codec: 'h264',
        audio: 'aac',
        position: position,
        duration: duration,
        paused: lastPaused,
        speed: lastSpeed,
      ),
    ),
  );

  @override
  Future<void> load(
    String url, {
    required int generation,
    double start = 0,
    bool pause = false,
    double volume = 50,
    bool muted = false,
    double speed = 1,
    bool hls = false,
    int torrentBytes = 0,
    int budgetMiB = 256,
    MediaTransport? transport,
    String? stream,
  }) async {
    this.generation = generation;
    loads++;
    lastStart = start;
    lastSpeed = speed;
    lastPaused = pause;
    if (torrentBytes > 0) {
      expect(transport, isA<RustBt>());
      expect(stream, _stream);
    }
    if (probe) {
      expect(muted, isTrue);
      expect(budgetMiB, 64);
    }
    if (failNextLoad) {
      failNextLoad = false;
      emit('error', 0);
      return;
    }
    emit('started', startOverride ?? start);
    if (probe) emit('state', .5);
  }

  @override
  Future<void> seek(double seconds, {Future<void>? prepare}) async {
    await prepare;
    seeks.add(seconds);
    if (prepare == null) emit('seeked', seekOverride ?? seconds);
  }

  @override
  Future<Object?> call(String name, [Object? argument]) async => const [];
  @override
  Future<void> set(String key, Object value) async {}
  @override
  Future<void> command(List<String> args) async {}
  @override
  Future<void> stop() async {}
  @override
  Future<void> dispose() => _events.close();
}

const _unavailable = {
  'failureCode': 'bt-scan-unavailable',
  'failure': '无法初始化系统防护扫描（HRESULT 0x80070005）。请检查 Windows 安全中心。',
  'stage': 'safety',
  'scanHresult': '0x80070005',
};

class _BtFixture {
  final calls = <String>[], requests = <Message>[];
  bool limited = false, stale = false;
  int polls = 0;
  Message? scanIssue;
  String? lateScan;
  Message checkResult = {'ready': true};
  late final transport = RustBt.forTesting((op, body) {
    calls.add(op);
    if (op == 'btOpen') {
      requests.add(body);
      return {'stream': _stream};
    }
    if (op == 'btCheckSafety') {
      expect(body, isEmpty);
      return checkResult;
    }
    if (op == 'btStats') {
      polls++;
      if (scanIssue != null) return scanIssue!;
      return {
        'stream': stale && polls > 1 ? 'stale' : _stream,
        'url': _video,
        'audioUrl': _oldAudioUrl,
        'name': 'Fixture.mp4',
        'bytes': 1 << 24,
        'payload': 4096,
        'peers': 1,
        'headerReady': true,
        'probeLimit': limited && polls > 1,
      };
    }
    if (op == lateScan) {
      if (op == 'btKeep') throw WorkerProblem(_unavailable['failure']!, _unavailable['failureCode']);
      return _unavailable;
    }
    if (op != 'btKeep' && op != 'btClose') throw StateError(op);
    return {};
  });
}

class _Desk extends FilmDesk {
  factory _Desk(Paths paths) => _Desk._(paths, _BtFixture());
  _Desk._(Paths paths, this.btFixture) : super(paths, Profile(paths), media: btFixture.transport);
  final _BtFixture btFixture;
  final relayAttempts = <String>[];
  List<MovieSource>? playbackRoutes;
  String? failRelayFor;

  @override
  Film current(Film film) => playbackRoutes == null ? super.current(film) : film;

  @override
  List<MovieSource> routes(Film film, {int? tier, bool all = false}) =>
      playbackRoutes ?? super.routes(film, tier: tier, all: all);

  @override
  WorkerCall request(String op, MovieSource source, int tier) {
    relayAttempts.add(source.url);
    return WorkerCall(
      1,
      source.url == failRelayFor
          ? Future.error(const WorkerProblem('清单核验失败'))
          : Future.value({
              'stream': 'r',
              'url': _relay,
              'seconds': 7200,
              'subtitles': [],
              'width': 1920,
              'height': 1080,
              'measured': true,
              'tiers': [],
              'measuredTiers': [],
            }),
      () async {},
    );
  }
}

Future<_Desk> _desk({bool macOS = false}) async {
  final root = await Directory(p.absolute('_work', 'ultra-desktop')).create(recursive: true);
  final temp = await root.createTemp('playback-');
  addTearDown(() => temp.delete(recursive: true));
  final desk = _Desk(Paths(temp.path, temp.path, macOS: macOS));
  addTearDown(desk.shutdown);
  return desk;
}

Future<BtCatalog> _catalog(_Desk desk, CatalogFetch fetch) async {
  final root = await Directory(p.join(desk.paths.profile, 'stations')).create();
  for (final name in [
    'russia',
    'international',
    'qhd',
    'upgrades',
    'features',
    'tags',
    'verified',
    'series',
  ]) {
    await File(p.join(root.path, 'bt-$name.json')).writeAsString('[]');
  }
  return BtCatalog.load(desk.paths.profile, fetch: fetch);
}

Screening _session(_Desk desk, _Decoder decoder, Ticket ticket, {Future<void> Function(Profile)? sync}) {
  final session = Screening(
    desk,
    _Window(),
    ticket,
    (_) {},
    createEngine: () async => decoder,
    onPlaybackSaved: sync,
  );
  addTearDown(() async {
    await session.finish();
    session.dispose();
  });
  return session;
}

void main() {
  for (final complete in [false, true]) {
    test('桌面${complete ? '看完后退出' : '中途退出'}，只在本机历史落盘后通知同步一次', () async {
      final desk = await _desk();
      final decoder = _Decoder();
      final snapshots = <Viewed>[];
      final session = _session(
        desk,
        decoder,
        Ticket(_film, bt: _option(_hybrid)),
        sync: (profile) async {
          snapshots.add(Profile.read(profile.paths).last(_film)!);
        },
      );
      await session.start();
      expect(session.ready, isTrue, reason: session.error);
      decoder.emit('state', 125);
      expect(snapshots, isEmpty);
      if (complete) decoder.emit('ended', 7200);
      await session.finish();
      expect(snapshots.single.finished, complete);
      if (!complete) expect(snapshots.single.position, 125);
    });
  }

  for (final macOS in [false, true]) {
    test('${macOS ? 'macOS' : 'Windows'} 续播回退五秒，连续快进沿用待定位目标，同剪辑换线保留速度和暂停', () async {
      final desk = await _desk(macOS: macOS);
      final decoder = _Decoder();
      desk.profile.record(_film, 130, 7200);
      final session = _session(desk, decoder, Ticket(_film, bt: _option(_hybrid)));
      await session.start();
      expect(session.ready, isTrue, reason: session.error);
      expect(decoder.seeks, [125]);
      expect(session.stats.containsKey('audioUrl'), isFalse);
      await session.rate(1.5);
      await Future.wait([session.seekBy(10), session.seekBy(10)]);
      expect(session.at, 145);
      await session.seekBy(-10);
      expect(session.at, 135);
      decoder.emit('seeked', 135);
      await session.play(
        Ticket(
          _film,
          bt: _option(_hybrid),
          edition: _edition,
          position: session.at,
          previousDuration: session.state.duration,
          paused: true,
        ),
      );
      expect(session.ready, isTrue, reason: session.error);
      expect(decoder.lastStart, 135);
      expect(decoder.lastPaused, isTrue);
      expect(decoder.lastSpeed, 1.5);
      expect(desk.btFixture.calls.where((op) => op == 'btKeep'), hasLength(1));
      expect(desk.profile.measurements.single.fingerprint, _edition.measurement.fingerprint);
      expect(desk.btFixture.requests.every((request) => request['probe'] == false), isTrue);
      expect(desk.btFixture.requests.every((request) => request['input'] == _hybrid), isTrue);
      decoder.emit('ended', 7200);
      expect(session.finished, isTrue);
      expect(jsonEncode(desk.profile.toJson()), isNot(contains('127.0.0.1')));
    });
  }

  test('解码器忽略启动位置时，历史与显式目标分别补定位', () async {
    final desk = await _desk();
    final decoder = _Decoder()..startOverride = 0;
    desk.profile.record(_film, 130, 7200);
    final session = _session(desk, decoder, Ticket(_film, bt: _option(_hybrid), edition: _edition));

    await session.start();
    expect(session.ready, isTrue, reason: session.error);
    expect(decoder.lastStart, 125);
    expect(decoder.seeks, [125]);
    expect(session.at, 125);
    expect(desk.profile.last(_film)?.position, 130);

    await session.play(
      Ticket(_film, bt: _option(_hybrid), edition: _edition, position: 130, previousDuration: 7200),
    );
    expect(session.ready, isTrue, reason: session.error);
    expect(decoder.lastStart, 130);
    expect(decoder.seeks, [125, 130]);
    expect(session.at, 130);
  });

  test('启动后定位未到目标时保留原历史记录', () async {
    final desk = await _desk();
    final decoder = _Decoder()
      ..startOverride = 0
      ..seekOverride = 0;
    desk.profile.record(_film, 130, 7200);
    final session = _session(desk, decoder, Ticket(_film, bt: _option(_hybrid), edition: _edition));

    await session.start();
    expect(decoder.seeks, [125]);
    expect(session.ready, isFalse);
    expect(session.error, contains('无法定位'));
    expect(desk.profile.last(_film)?.position, 130);
    await session.finish();
    expect(desk.profile.last(_film)?.position, 130);
  });

  test('系统防护不可用保留实测和原直连，自检单次执行且不自动重播，过期结果不覆盖新线路', () async {
    final desk = await _desk();
    final decoder = _Decoder();
    final option = _option(_hybrid);
    final direct = MovieSource(url: 'https://fixture.invalid/video.mp4');
    final session = _session(desk, decoder, Ticket(_film, route: direct));
    await session.start();
    decoder.emit('state', 125);
    desk.note(_edition.measurement, option);
    desk.btFixture.scanIssue = _unavailable;
    await session.play(Ticket(_film, bt: option, edition: _edition));
    expect(session.ready, isFalse);
    expect(session.error, _unavailable['failure']);
    expect(session.scanFailure, BtScanFailure.unavailable);
    expect(session.showBtStats, isFalse);
    expect(session.original?.position, 125);
    expect(desk.profile.measurements.single, _edition.measurement);
    expect(desk.profile.blocked, isEmpty);
    final check = session.checkSafety();
    expect(session.checkingSafety, isTrue);
    await Future.wait([check, session.checkSafety()]);
    expect(session.safetyStatus, contains('自检通过'));
    expect(desk.btFixture.calls, ['btOpen', 'btStats', 'btClose', 'btCheckSafety']);
    expect(session.error, _unavailable['failure']);
    expect(decoder.loads, 1);
    desk.btFixture.checkResult = {..._unavailable, 'failure': '自检失败（HRESULT 0x80004005）'};
    await session.checkSafety();
    expect(session.safetyStatus, contains('0x80004005'));
    expect(session.error, contains('0x80070005'));
    final lateCheck = session.checkSafety();
    await session.play(session.original!);
    await lateCheck;
    expect(session.ready, isTrue, reason: session.error);
    expect(session.safetyStatus, isEmpty);
    expect(session.scanFailure, isNull);
    expect(session.at, 125);
  });

  for (final (code, kind) in [
    ('bt-scan-threat', BtScanFailure.threat),
    ('bt-scan-blocked', BtScanFailure.blocked),
    ('bt-scan-unavailable', BtScanFailure.unavailable),
  ]) {
    test('BT 分片防护失败优先于解码断流且不重开 · $code', () async {
      final desk = await _desk();
      final decoder = _Decoder();
      final session = _session(desk, decoder, Ticket(_film, bt: _option(_hybrid), edition: _edition));
      await session.start();
      expect(session.ready, isTrue, reason: session.error);
      desk.btFixture.scanIssue = {'failureCode': code, 'failure': '原始诊断 0x00008000'};
      decoder.emit('error', 100);
      expect(session.ready, isFalse);
      expect(session.error, '原始诊断 0x00008000');
      expect(session.scanFailure, kind);
      expect(session.showBtStats, isFalse);
      expect(
        desk.profile.blocked.contains(_edition.measurement.fingerprint),
        kind != BtScanFailure.unavailable,
      );
      expect(desk.btFixture.requests, hasLength(1));
      expect(decoder.loads, 1);
    });
  }

  testWidgets('防护失败页显示可复制的原始码，自检不重放，普通片源不自动选线', (tester) async {
    final film = Film(id: 'fixture:safety', title: 'Fixture', indexed: true);
    final ticket = Ticket(film, bt: _option(_hybrid));
    late final _Desk desk;
    late final _Decoder decoder;
    late final Screening session;
    await tester.runAsync(() async {
      desk = await _desk()
        ..playbackRoutes = [];
      desk.btFixture.scanIssue = _unavailable;
      decoder = _Decoder();
      session = _session(desk, decoder, ticket);
      await session.start();
    });
    var open = false;
    await tester.binding.setSurfaceSize(const Size(390, 485));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        theme: magazineTheme(false),
        home: Scaffold(
          body: AnimatedBuilder(
            animation: session,
            builder: (context, child) => session.scanFailure == null
                ? const SizedBox()
                : BtScanNotice(session, openRoutes: () => open = true, leave: () {}),
          ),
        ),
      ),
    );
    expect(find.text('系统防护扫描暂不可用'), findsOneWidget);
    expect(find.textContaining('0x80070005'), findsOneWidget);
    expect(find.text('返回原直连'), findsNothing);
    await tester.tap(find.text('检查系统防护'));
    await tester.pumpAndSettle();
    expect(find.textContaining('自检通过'), findsOneWidget);
    expect(find.textContaining('0x80070005'), findsOneWidget);
    await tester.ensureVisible(find.text('选择普通片源'));
    await tester.tap(find.text('选择普通片源'));
    expect(open, isTrue);
    expect(decoder.loads, 0);
    expect(desk.btFixture.requests, hasLength(1));
    for (final (code, label) in [('bt-scan-threat', '系统防护检测到威胁'), ('bt-scan-blocked', '系统防护未放行此内容')]) {
      desk.btFixture.scanIssue = {'failureCode': code, 'failure': '内容未放行'};
      await tester.runAsync(() => session.play(ticket));
      await tester.pump();
      expect(find.text(label), findsOneWidget);
      expect(find.text('重试 BT'), findsNothing);
      expect(find.text('检查系统防护'), findsNothing);
      expect(find.text('选择普通片源'), findsOneWidget);
    }
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: PlaybackRoutes(session, () async {}))));
    await tester.pump();
    expect(find.textContaining('启用普通片源'), findsOneWidget);
    expect(decoder.loads, 0);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  test('BT 播放中断时同线路自动重开一次并保留进度，连续中断保留错误', () async {
    final desk = await _desk();
    final decoder = _Decoder();
    final session = _session(desk, decoder, Ticket(_film, bt: _option(_hybrid)));
    await session.start();
    expect(session.ready, isTrue, reason: session.error);
    decoder.emit('state', 1781);
    decoder.emit('error', 1781);
    for (var i = 0; i < 100 && (!session.ready || desk.btFixture.requests.length < 2); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(session.ready, isTrue, reason: session.error);
    expect(desk.btFixture.requests, hasLength(2));
    expect(desk.btFixture.requests.last['input'], _hybrid);
    expect(decoder.seeks, contains(1781));
    expect(session.hadFrame, isTrue);
    decoder.emit('state', 1782);
    decoder.emit('error', 1782);
    expect(session.ready, isFalse);
    expect(session.error, isNotEmpty);
    expect(session.hadFrame, isTrue);
    expect(session.retryTicket.position, 1782);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(desk.btFixture.requests, hasLength(2));
  });

  test('BT 提前结束会原地重连，片尾结束正常停止', () async {
    final desk = await _desk();
    final decoder = _Decoder();
    final session = _session(desk, decoder, Ticket(_film, bt: _option(_hybrid)));
    await session.start();
    decoder.emit('state', 1781);
    decoder._events.add(PlaybackEvent(decoder.generation, 'ended', const PlaybackSnapshot()));
    for (var i = 0; i < 100 && (!session.ready || desk.btFixture.requests.length < 2); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(session.ready, isTrue, reason: session.error);
    expect(decoder.seeks, contains(1781));
    expect(desk.btFixture.requests, hasLength(2));
    decoder.emit('ended', 7199);
    expect(session.finished, isTrue);
    expect(desk.btFixture.requests, hasLength(2));
  });

  test('BT 结束时没有可靠的位置不会自动跳回片头', () async {
    final desk = await _desk();
    final decoder = _Decoder();
    final session = _session(desk, decoder, Ticket(_film, bt: _option(_hybrid)));
    await session.start();
    decoder._events.add(PlaybackEvent(decoder.generation, 'ended', const PlaybackSnapshot()));
    expect(session.finished, isFalse);
    expect(session.error, contains('无法确认'));
    expect(desk.btFixture.requests, hasLength(1));
  });

  test('观看记录保存成功播放的版本，切换失败不覆盖', () async {
    final desk = await _desk();
    final decoder = _Decoder();
    final option = _option(_hybrid);
    final session = _session(desk, decoder, Ticket(_film, bt: option, edition: _edition));
    await session.start();
    expect(session.ready, isTrue, reason: session.error);
    decoder.emit('state', 100);

    final invalid = Ticket(_film, bt: _option('magnet:?xt=$_v2'), edition: _edition);
    await session.play(invalid);
    expect(session.ready, isFalse);
    expect(desk.profile.last(_film)?.source?.bt, isTrue);
    expect(desk.profile.last(_film)?.source?.fingerprint, option.fingerprint);
    expect(desk.profile.last(_film)?.source?.tier, 1080);
    expect(desk.profile.last(_film)?.position, 100);

    final route = MovieSource(url: 'https://fixture.invalid/video.mp4');
    await session.play(Ticket(_film, route: route));
    expect(session.ready, isTrue, reason: session.error);
    final ordinary = HistorySource.capture(session.source!);
    expect(ordinary, isNotNull);
    decoder.emit('state', 200);
    await session.play(invalid);
    expect(session.ready, isFalse);
    expect(desk.profile.last(_film)?.source?.bt, isFalse);
    expect(desk.profile.last(_film)?.source?.fingerprint, ordinary?.fingerprint);
    expect(desk.profile.last(_film)?.source?.tier, 1080);
    expect(desk.profile.last(_film)?.position, 200);
  });

  for (final failure in ['open', 'decode']) {
    test('历史普通线路首次 $failure 失败不换版，普通播放及开播后恢复不受影响', () async {
      final first = MovieSource(
        url: 'https://fixture.invalid/first.mp4',
        width: 1920,
        height: 1080,
        durationSeconds: 7200,
        measured: true,
      );
      final second = first.copyWith(url: 'https://fixture.invalid/second.mp4');
      final film = Film(id: 'fixture:history', title: 'Fixture', indexed: true, sources: [first, second]);
      final desk = await _desk()
        ..playbackRoutes = [first, second]
        ..failRelayFor = failure == 'open' ? first.url : null;
      final decoder = _Decoder()..failNextLoad = failure == 'decode';
      final session = _session(desk, decoder, Ticket(film, route: first, fromHistory: true));

      await session.start();
      expect(session.ready, isFalse);
      expect(session.error, isNotEmpty);
      expect(desk.relayAttempts, [first.url]);

      desk.relayAttempts.clear();
      decoder.failNextLoad = failure == 'decode';
      await session.play(Ticket(film, route: first));
      expect(session.ready, isTrue, reason: session.error);
      // A failed relay decode retries the same source directly before trying
      // another route; an open failure instead proceeds to the second route.
      expect(desk.relayAttempts, failure == 'open' ? [first.url, second.url] : [first.url]);
      expect(session.source?.url, failure == 'open' ? second.url : first.url);

      await session.play(Ticket(film, route: second, fromHistory: true));
      expect(session.ready, isTrue, reason: session.error);
      decoder.emit('state', 100);
      final previousLoads = decoder.loads;
      decoder.emit('error', 100);
      for (var i = 0; i < 100 && (!session.ready || decoder.loads == previousLoads); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(session.ready, isTrue, reason: session.error);
      expect(decoder.loads, previousLoads + 1);
      expect(session.at, 100);
    });
  }

  test('已核验版与传入磁力不符时关闭旧流，在开流前拒绝新版本', () async {
    final desk = await _desk();
    final session = _session(desk, _Decoder(), Ticket(_film, bt: _option(_hybrid)));
    await session.start();
    expect(session.ready, isTrue, reason: session.error);
    await session.play(Ticket(_film, bt: _option('magnet:?xt=$_v2'), edition: _edition));
    expect(session.error, contains('标识'));
    expect(session.ready, isFalse);
    expect(desk.btFixture.calls, ['btOpen', 'btStats', 'btClose']);
    expect(desk.profile.measurements, isEmpty);
  });

  test('其他剪辑不套用保存的进度', () async {
    final desk = await _desk();
    final decoder = _Decoder()..duration = 7400;
    desk.profile.record(_film, 1500, 7200);
    final session = _session(desk, decoder, Ticket(_film, bt: _option(_hybrid)));
    await session.start();
    expect(session.ready, isTrue, reason: session.error);
    expect(decoder.seeks, isEmpty);
    expect(session.at, 0);
  });

  test('HLS 清单核验失败时停在打开阶段', () async {
    final desk = await _desk();
    final decoder = _Decoder();
    final route = MovieSource(url: 'https://fixture.invalid/master.m3u8');
    final hls = Ticket(_film, route: route);
    final session = _session(desk, decoder, hls);
    await session.start();
    expect(session.ready, isTrue, reason: session.error);
    desk.failRelayFor = route.url;
    final loads = decoder.loads;
    await session.play(hls);
    expect(session.ready, isFalse);
    expect(session.error, contains('核验失败'));
    expect(decoder.loads, loads);
  });

  test('仅匹配的 V1 目录请求可附带预取清单，错误格式直接拒绝，网络失败允许核心取清单', () async {
    final desk = await _desk();
    var calls = 0;
    desk.bt = await _catalog(desk, (uri, maxBytes) async {
      calls++;
      if (calls == 2) return Uint8List.fromList([0]);
      if (calls == 3) throw const SocketException('fixture');
      return Uint8List.fromList(ascii.encode('de'));
    });
    BtOption input(String magnet) =>
        BtOption(name: 'Fixture', provider: 'YTS', quality: '1080p', magnet: magnet, hasManifest: true);
    final v1 = input(_hybrid.split('&').first);
    final valid = await desk.torrentRequest(v1, probe: true);
    expect(valid['metadata'], base64Encode(ascii.encode('de')));
    expect(valid['probe'], isTrue);
    await expectLater(desk.torrentRequest(v1), throwsFormatException);
    expect((await desk.torrentRequest(v1)).containsKey('metadata'), isFalse);
    expect((await desk.torrentRequest(input(_hybrid))).containsKey('metadata'), isFalse);
    expect((await desk.torrentRequest(input('magnet:?xt=$_v2'))).containsKey('metadata'), isFalse);
    expect(calls, 3);
    expect(desk.btFixture.calls, isEmpty);
  });

  for (final (limit, stale, scanAt, detail) in [
    (false, false, null, '通过 1 项'),
    (true, false, null, '64 MiB'),
    (false, true, null, '会话已改变'),
    for (final stage in ['btOpen', 'btKeep', 'btClose']) (false, false, stage, '0x80070005'),
  ]) {
    test('批量静音核验 · ${scanAt ?? detail} · 仅通过后才允许短时缓存，最后关闭同一会话', () async {
      final unavailable = scanAt != null;
      final success = !limit && !stale && !unavailable;
      final desk = await _desk();
      desk.btFixture
        ..scanIssue = scanAt == 'btOpen' ? _unavailable : null
        ..lateScan = scanAt == 'btOpen' ? null : scanAt
        ..limited = limit
        ..stale = stale;
      desk.bt = await _catalog(desk, (uri, maxBytes) async {
        expect(uri.toString(), _listing.url);
        final html =
            '<title>Fixture (2025) 1080p</title><div id="download">'
            '<a href="${_hybrid.replaceAll('&', '&amp;')}">m</a></div>';
        return Uint8List.fromList(utf8.encode(html));
      });
      final title = BtTitle(title: 'Fixture', originalTitle: 'Fixture', year: 2025, listings: [_listing]);
      final progress = <String>[];
      final batch = ProbeBatch(desk, progress.add, createEngine: () async => _Decoder()..probe = true);
      final target = BtTarget(title, 1080, false);
      await batch.run([target, if (unavailable) target]).timeout(const Duration(seconds: 5));
      if (unavailable) {
        expect(batch.done, isEmpty);
        expect(progress.last, contains('已暂停核验'));
      }
      expect(desk.btFixture.calls, [
        'btOpen',
        'btStats',
        if (scanAt != 'btOpen') 'btStats',
        if (success || scanAt == 'btKeep' || scanAt == 'btClose') 'btKeep',
        'btClose',
      ]);
      expect(desk.btFixture.requests.single['probe'], isTrue);
      expect(desk.btFixture.requests.single['directory'], isTrue);
      expect(desk.btFixture.requests.single['input'], _hybrid);
      expect(desk.profile.measurements, hasLength(success ? 1 : 0));
      expect(progress.last, contains(detail));
      if (success) expect((await desk.option(_edition)).magnet, _hybrid);
    });
  }
}
