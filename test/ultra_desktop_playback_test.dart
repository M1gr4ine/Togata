import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' show Rect;

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:togata/catalog/catalog.dart';
import 'package:togata/catalog/protection.dart';
import 'package:togata/desk.dart';
import 'package:togata/desktop.dart';
import 'package:togata/environment.dart';
import 'package:togata/player/engine.dart';
import 'package:togata/player/screening.dart';
import 'package:togata/player/ticket.dart';
import 'package:togata/profile.dart';
import 'package:togata/transport.dart';
import 'package:togata/worker.dart';

final _stream = 'a' * 48;
final _video = 'http://127.0.0.1:45678/$_stream/video.mp4';
final _oldAudioUrl = 'http://127.0.0.1:45678/${'b' * 48}/speech.mp4';
final _relay = 'http://127.0.0.1:45679/${'c' * 48}/index.m3u8';
final _file = 'http://127.0.0.1:45680/${'d' * 48}/0.mp4';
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
BtOption _yts(String magnet) =>
    BtOption(name: 'Fixture', provider: 'YTS', quality: '1080p', magnet: magnet, hasManifest: true);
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
  final loadPauses = <bool>[], pauseCommands = <bool>[];
  Future<void> Function()? beforeSeeked;
  int generation = 0;
  int loads = 0;
  final loadedUrls = <String>[];
  double duration = 7200, lastStart = 0, lastSpeed = 1;
  double? startOverride, seekOverride;
  bool lastPaused = false, lastMuted = false, failNextLoad = false;
  String audio = 'aac';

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
        audio: audio,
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
    loadedUrls.add(url);
    loadPauses.add(pause);
    lastStart = start;
    lastSpeed = speed;
    lastPaused = pause;
    lastMuted = muted;
    if (torrentBytes > 0) {
      expect(transport, isA<RustBt>());
      expect(stream, _stream);
    }
    if (failNextLoad) {
      failNextLoad = false;
      emit('error', 0);
      return;
    }
    emit('started', startOverride ?? start);
  }

  @override
  Future<void> seek(double seconds, {Future<void>? prepare}) async {
    await prepare;
    seeks.add(seconds);
    if (prepare == null) {
      if (beforeSeeked case final wait?) await wait();
      emit('seeked', seekOverride ?? seconds);
    }
  }

  @override
  Future<Object?> call(String name, [Object? argument]) async => const [];
  @override
  Future<void> set(String key, Object value) async {
    if (key == 'pause') {
      lastPaused = value as bool;
      pauseCommands.add(lastPaused);
    }
  }
  @override
  Future<void> command(List<String> args) async {}
  @override
  Future<void> stop() async {}
  @override
  Future<void> dispose() => _events.close();
}

class _BtFixture {
  final calls = <String>[], requests = <Message>[], metadata = <Message>[];
  bool headerTimeout = false;
  bool networkChanged = false;
  bool waitingForMetadata = false;
  late final transport = RustBt.forTesting((op, body) {
    calls.add(op);
    if (op == 'btOpen') {
      requests.add(body);
      waitingForMetadata = body['pendingMetadata'] == true;
      return {'stream': _stream};
    }
    expect(body['stream'], _stream);
    if (op == 'btMetadata') {
      metadata.add(body);
      waitingForMetadata = false;
      return {};
    }
    if (op == 'btStats') {
      if (networkChanged) return {'failureCode': 'bt-network-changed', 'failure': '网络已变化'};
      if (waitingForMetadata) return {'stage': 'metadata', 'headerReady': false};
      if (headerTimeout) {
        return {
          'stage': 'video',
          'headerReady': false,
          'verifiedPieces': 1,
          'failureCode': 'bt-head-timeout',
          'failure': '等待 BT 片头超时',
        };
      }
      return {
        'stream': _stream,
        'url': _video,
        'audioUrl': _oldAudioUrl,
        'name': 'Fixture.mp4',
        'bytes': 1 << 24,
        'payload': 4096,
        'peers': 1,
        'headerReady': true,
      };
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
  final closedFiles = <String>[];
  List<MovieSource>? playbackRoutes;
  String? failRelayFor;
  int hlsSeconds = 7200;

  @override
  Film current(Film film) => playbackRoutes == null ? super.current(film) : film;

  @override
  List<MovieSource> routes(Film film, {int? tier, bool all = false}) =>
      playbackRoutes ?? super.routes(film, tier: tier, all: all);

  @override
  RustRelay openFileRelay(MovieSource source) {
    relayAttempts.add(source.url);
    if (source.url == failRelayFor) throw const WorkerProblem('视频地址核验失败');
    return RustRelay.open(source.url, hls: false, command: (op, body) {
      if (op == 'relayOpen') return {'url': _file};
      if (op != 'relayClose' || body['url'] != _file) throw StateError(op);
      closedFiles.add(source.url);
      return {};
    });
  }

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
              'seconds': hlsSeconds,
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
  test('播放中收至托盘会暂停，主动恢复沿用原线路和位置', () async {
    final desk = await _desk();
    final decoder = _Decoder();
    final session = _session(desk, decoder, Ticket(_film, bt: _option(_hybrid)));
    await session.start();
    decoder.emit('state', 125);
    expect(session.audible, isTrue, reason: session.error);

    await session.pauseForTray();
    expect(decoder.pauseCommands, [true]);
    decoder.emit('state', 125);
    expect(session.audible, isFalse);
    expect(session.ready, isTrue);

    await session.toggle();
    expect(decoder.pauseCommands, [true, false]);
    decoder.emit('state', 125);
    expect(session.audible, isTrue);
    expect(session.at, 125);
    expect(decoder.loadPauses, [false]);
    expect(desk.btFixture.requests, hasLength(1));
  });

  test('解码器启动前收至托盘会让首次加载保持暂停，主动恢复不用重开', () async {
    final desk = await _desk();
    final decoder = _Decoder();
    final session = _session(desk, decoder, Ticket(_film, bt: _option(_hybrid)));
    final opening = session.start();
    expect(decoder.loads, 0);
    await session.pauseForTray();
    await opening;

    expect(decoder.loadPauses, [true]);
    expect(decoder.pauseCommands, isEmpty);
    expect(session.ready, isTrue, reason: session.error);
    expect(session.audible, isFalse);

    await session.toggle();
    expect(decoder.pauseCommands, [false]);
    decoder.emit('state', 0);
    expect(session.audible, isTrue);
    expect(decoder.loads, 1);
    expect(desk.btFixture.requests, hasLength(1));
  });

  test('启动补定位时收至托盘，定位完成仍暂停', () async {
    final desk = await _desk();
    final seekStarted = Completer<void>(), seekCompleted = Completer<void>();
    final decoder = _Decoder()..beforeSeeked = () {
      seekStarted.complete();
      return seekCompleted.future;
    };
    final session = _session(
      desk,
      decoder,
      Ticket(
        _film,
        route: MovieSource(url: 'https://fixture.invalid/video.mp4'),
        position: 125,
        previousDuration: 7200,
      ),
    );
    final opening = session.start();
    await Future.any([seekStarted.future, opening]);
    try {
      expect(session.ready, isFalse, reason: session.error);
      expect(decoder.loadPauses, [true]);
      expect(decoder.seeks, [125]);
      await session.pauseForTray();
    } finally {
      seekCompleted.complete();
    }
    await opening;
    expect(decoder.pauseCommands, [true]);
    expect(session.ready, isTrue, reason: session.error);
    expect(session.audible, isFalse);
    expect(session.at, 125);

    await session.toggle();
    expect(decoder.pauseCommands, [true, false]);
    decoder.emit('state', 125);
    expect(session.audible, isTrue);
    expect(decoder.loads, 1);
  });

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
      desk.profile.networkPolicy = NetworkPolicy.custom;
      desk.profile.btNetwork = const BtNetwork(autoPlayback: true);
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
      desk.profile.btNetwork = const BtNetwork();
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
      expect(desk.btFixture.requests.map((request) => request['autoPlayback']), [true, false]);
      decoder.emit('ended', 7200);
      expect(session.finished, isTrue);
      expect(jsonEncode(desk.profile.toJson()), isNot(contains('127.0.0.1')));
    });
  }

  group('桌面同片跨源续播', () {
    final film = Film(id: 'film:test', title: _listing.title, year: _listing.year, indexed: true);
    final btFilm = film.copyWith(id: 'bt-film:${stableId(_listing.url)}');
    final option = _option(_hybrid);
    final route = MovieSource(url: 'https://fixture.invalid/movie.m3u8', durationSeconds: 7240);

    for (final toBt in [false, true]) {
      test('${toBt ? '普通 HLS → BT' : 'BT → 普通 HLS'} 片长相差 40 秒，历史只回退五秒且保留原断点', () async {
        final desk = await _desk();
        desk.hlsSeconds = 7240;
        final decoder = _Decoder()..duration = toBt ? 7200 : 7240;
        final source = toBt
            ? HistorySource.capture(route)
            : HistorySource.capture(_edition.route, option: option);
        desk.profile.record(toBt ? film : btFilm, 130.25, toBt ? 7240 : 7200, source: source);
        final ticket = toBt ? Ticket(btFilm, bt: option) : Ticket(film, route: route);
        final session = _session(desk, decoder, ticket);
        await session.start();
        expect(session.ready, isTrue, reason: session.error);
        expect(session.at, 125.25);
        if (toBt) {
          expect(decoder.lastStart, 0);
          expect(decoder.seeks, [125.25]);
        } else {
          expect(decoder.lastStart, 125.25);
        }
        await session.finish();
        expect(Profile.read(desk.paths).history.single.position, 130.25);
      });
    }

    test('普通 HLS 切未实测 BT 再返回原直连，两次都接着当前播放位置', () async {
      final desk = await _desk();
      desk.playbackRoutes = [route];
      desk.hlsSeconds = 7240;
      final decoder = _Decoder()..duration = 7240;
      final session = _session(desk, decoder, Ticket(film, route: route));
      await session.start();
      expect(session.ready, isTrue, reason: session.error);
      decoder.emit('state', 140.5);
      decoder.duration = 7200;
      await session.play(session.switchTicket(Ticket(film, bt: option)));
      expect(session.ready, isTrue, reason: session.error);
      expect(session.at, 140.5);
      decoder.emit('state', 267.75);
      decoder.duration = 7240;
      await session.play(session.switchTicket(session.original!));
      expect(session.ready, isTrue, reason: session.error);
      expect(session.at, 267.75);
      expect(decoder.loadedUrls, [_relay, _video, _relay]);
      decoder.emit('state', 271);
      await session.finish();
      final saved = Profile.read(desk.paths).history.single;
      expect(saved.position, 271);
      expect(saved.source?.matchesRoute(route), isTrue);
    });
  });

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

  test('BT 片头超时显示分片诊断，保留实测并可返回原单文件进度', () async {
    final desk = await _desk();
    final decoder = _Decoder();
    final option = _option(_hybrid);
    final direct = MovieSource(url: 'https://fixture.invalid/video.mp4');
    final session = _session(desk, decoder, Ticket(_film, route: direct));
    await session.start();
    decoder.emit('state', 125);
    desk.note(_edition.measurement, option);
    desk.btFixture.headerTimeout = true;
    await session.play(Ticket(_film, bt: option, edition: _edition));
    expect(desk.closedFiles, [direct.url]);
    expect(session.ready, isFalse);
    expect(session.error, contains('已有 1 片通过校验，尚未读到完整正片片头'));
    expect(session.original?.position, 125);
    expect(desk.profile.measurements.single, _edition.measurement);
    expect(desk.profile.blocked, isEmpty);
    expect(desk.btFixture.calls, ['btOpen', 'btStats', 'btClose']);
    expect(decoder.loads, 1);
    await session.play(session.original!);
    expect(session.ready, isTrue, reason: session.error);
    expect(session.at, 125);
    expect(decoder.loadedUrls, [_file, _file]);
    await session.finish();
    expect(desk.closedFiles, [direct.url, direct.url]);
  });

  test('BT 在目录恢复或播放器准备时切网，确认重连后才能发起连接', () async {
    final desk = await _desk();
    final ticket = Ticket(_film, bt: _option(_hybrid));
    final session = _session(desk, _Decoder(), ticket);
    final initial = session.start();
    RustBt.networkChanged();
    await initial;
    expect(session.btNetworkChanged, isTrue);
    expect(desk.btFixture.requests, isEmpty);

    final beforeLookup = RustBt.networkRevision;
    RustBt.networkChanged();
    await session.play(ticket, networkRevision: beforeLookup);
    expect(session.btNetworkChanged, isTrue);
    expect(desk.btFixture.requests, isEmpty);
    await session.play(session.retryTicket);
    expect(session.ready, isTrue, reason: session.error);
    expect(desk.btFixture.requests, hasLength(1));
  });

  test('BT 自动恢复正在关闭旧会话时切网，不再发起连接，手动重试沿用断点', () async {
    final desk = await _desk();
    final decoder = _Decoder();
    final session = _session(desk, decoder, Ticket(_film, bt: _option(_hybrid)));
    await session.start();
    decoder.emit('state', 1781);
    final stopped = Completer<void>();
    session.addListener(() {
      if (session.btNetworkChanged && !stopped.isCompleted) stopped.complete();
    });
    decoder.emit('error', 1781);
    RustBt.networkChanged();
    await stopped.future.timeout(const Duration(seconds: 3));
    expect(session.finished, isFalse);
    expect(session.retryTicket.position, 1781);
    expect(desk.btFixture.requests, hasLength(1));
    await session.play(session.retryTicket);
    expect(session.ready, isTrue, reason: session.error);
    expect(desk.btFixture.requests, hasLength(2));
    expect(decoder.seeks, contains(1781));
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

  test('HLS 沿用当前清单片长，首轮缺时钟或片长突然缩短不能误记看完', () async {
    final desk = await _desk();
    final decoder = _Decoder()..duration = 0;
    final route = MovieSource(url: 'https://fixture.invalid/movie.m3u8');
    final session = _session(desk, decoder, Ticket(_film, route: route));
    await session.start();
    expect(session.ready, isTrue, reason: session.error);
    decoder.emit('ended', 0);
    expect(session.finished, isFalse);
    expect(session.error, contains('提前结束'));
    expect(desk.profile.last(_film), isNull);
    expect(session.retryTicket.previousDuration, 7200);

    decoder.duration = 7200;
    await session.play(session.retryTicket);
    decoder.emit('state', 1799);
    decoder.duration = 1800;
    decoder.emit('state', 1800);
    decoder.emit('ended', 1800);
    expect(session.finished, isFalse);
    expect(desk.profile.last(_film)?.position, 1800);
    expect(desk.profile.last(_film)?.duration, 7200);
    expect(session.retryTicket.previousDuration, 7200);

    desk.hlsSeconds = 1200;
    decoder.duration = 1200;
    final shorter = MovieSource(url: 'https://fixture.invalid/short.m3u8');
    await session.play(Ticket(_film, route: shorter, position: 0));
    decoder.emit('state', 1199);
    decoder.emit('ended', 1200);
    expect(session.finished, isTrue);
    expect(desk.profile.last(_film)?.duration, 1200);
  });

  test('HLS 续播回放时断流不覆盖旧断点，重试仍从中断处播放，主动回拖可以改写进度', () async {
    final desk = await _desk();
    final decoder = _Decoder();
    final route = MovieSource(url: 'https://fixture.invalid/resume.m3u8');
    desk.profile.record(_film, 6, 7200);
    final session = _session(desk, decoder, Ticket(_film, route: route));
    await session.start();
    expect(session.at, 1);
    decoder.emit('state', 1.8);
    decoder.emit('error', 1.8);
    expect(desk.profile.last(_film)?.resume, 6);
    await session.play(session.retryTicket);
    expect(session.at, 1.8);
    decoder.emit('state', 2.3);
    decoder.emit('ended', 2.3);
    expect(desk.profile.last(_film)?.resume, 6);
    await session.play(session.retryTicket);
    expect(session.at, 2.3);
    decoder.emit('state', 5);
    await session.seek(4);
    decoder.emit('seeked', 4);
    decoder.emit('error', 4);
    expect(desk.profile.last(_film)?.resume, 4);
  });

  test('BT 切网打断续播回放时保留原断点，确认后从中断处接着播', () async {
    final desk = await _desk();
    final decoder = _Decoder();
    desk.profile.record(_film, 130, 7200);
    final session = _session(desk, decoder, Ticket(_film, bt: _option(_hybrid)));
    await session.start();
    expect(session.at, 125);
    decoder.emit('state', 126);
    desk.btFixture.networkChanged = true;
    decoder.emit('error', 126);
    expect(desk.profile.last(_film)?.resume, 130);
    desk.btFixture.networkChanged = false;
    await session.play(session.retryTicket);
    expect(session.at, 126);
    decoder.emit('state', 134);
    await session.finish();
    expect(desk.profile.last(_film)?.resume, 134);
  });

  test('HLS 中途 EOF 留下真实进度，重试仍走中继，正常片尾才记完', () async {
    final desk = await _desk();
    final decoder = _Decoder();
    final route = MovieSource(url: 'https://fixture.invalid/film.m3u8');
    final session = _session(desk, decoder, Ticket(_film, route: route));
    await session.start();
    expect(session.ready, isTrue, reason: session.error);
    decoder.emit('state', 1800);
    decoder._events.add(PlaybackEvent(decoder.generation, 'ended', const PlaybackSnapshot()));
    expect(session.finished, isFalse);
    expect(session.error, contains('提前结束'));
    expect(desk.profile.last(_film)?.finished, isFalse);
    expect(desk.profile.last(_film)?.position, 1800);
    expect(session.retryTicket.position, 1800);
    await session.play(session.retryTicket);
    expect(session.ready, isTrue, reason: session.error);
    expect(decoder.lastStart, 1800);
    expect(decoder.loadedUrls, [_relay, _relay]);
    decoder.emit('state', 7199);
    decoder.emit('error', 7199);
    expect(desk.profile.last(_film)?.finished, isFalse);
    await session.play(session.retryTicket);
    decoder.emit('ended', 7199);
    expect(session.finished, isTrue);
    expect(desk.profile.last(_film)?.finished, isTrue);
  });

  for (final event in ['ended', 'error']) {
    test('BT 切网先于解码器 $event 生效，保留进度并等待手动重连', () async {
      final desk = await _desk();
      final decoder = _Decoder();
      final session = _session(desk, decoder, Ticket(_film, bt: _option(_hybrid)));
      await session.start();
      decoder.emit('state', 7199);
      desk.btFixture.networkChanged = true;
      decoder.emit(event, 7200);
      expect(session.finished, isFalse);
      expect(session.btNetworkChanged, isTrue);
      expect(desk.profile.last(_film)?.finished, isFalse);
      expect(session.retryTicket.position, 7199);
      expect(desk.btFixture.requests, hasLength(1));
    });
  }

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
      expect(desk.closedFiles, failure == 'open' ? isEmpty : [first.url]);

      desk.relayAttempts.clear();
      decoder.failNextLoad = failure == 'decode';
      await session.play(Ticket(film, route: first));
      expect(session.ready, isTrue, reason: session.error);
      expect(desk.relayAttempts, [first.url, second.url]);
      expect(session.source?.url, second.url);
      expect(decoder.loadedUrls, everyElement(_file));

      desk.failRelayFor = null;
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
      expect(session.source?.url, first.url);
      expect(decoder.loadedUrls, everyElement(_file));
    });
  }

  test('历史版本与传入磁力不符时关闭旧流，在开流前拒绝新版本', () async {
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

  test('桌面同片长异剪辑既不套用历史，也不自动切换到冲突版别', () async {
    final desk = await _desk();
    final decoder = _Decoder();
    final film = Film(id: 'film:test', title: '合成样片', indexed: true);
    final first = MovieSource(url: 'https://fixture.invalid/a.m3u8', label: '院线版', durationSeconds: 7200);
    final other = first.copyWith(url: 'https://fixture.invalid/b.m3u8', label: '导演剪辑版');
    final backup = first.copyWith(url: 'https://fixture.invalid/c.m3u8', label: 'Theatrical');
    desk.playbackRoutes = [first, other, backup];
    desk.profile.record(film, 123, 7200, source: HistorySource.capture(other));
    final session = _session(desk, decoder, Ticket(film, route: first));
    await session.start();
    expect(session.ready, isTrue, reason: session.error);
    expect(session.at, 0);
    final switched = Completer<void>();
    session.addListener(() {
      if (session.ready && session.source?.url != first.url && !switched.isCompleted) switched.complete();
    });
    decoder.emit('state', 62);
    decoder.emit('error', 62);
    await switched.future.timeout(const Duration(seconds: 3));
    expect(desk.relayAttempts, [first.url, backup.url]);
    expect(session.at, 62);
    expect(desk.profile.last(film)?.resumeFor(PlaybackCut.of(other))?.position, 123);
  });

  for (final restart in [false, true]) {
    test(restart ? '确认从头换版后，首选失败仍按新版回退' : '手选未标版别的线路失败，带进度回退只选与当前剪辑兼容的线路', () async {
      final desk = await _desk();
      final decoder = _Decoder();
      final film = Film(id: 'film:test', title: '合成样片', indexed: true);
      final first = MovieSource(url: 'https://fixture.invalid/a.m3u8', label: '院线版', durationSeconds: 7200);
      final selected = first.copyWith(url: 'https://fixture.invalid/b.m3u8', label: restart ? '导演剪辑版' : '备用');
      final director = first.copyWith(url: 'https://fixture.invalid/c.m3u8', label: '导演剪辑版');
      final theatrical = first.copyWith(url: 'https://fixture.invalid/d.m3u8');
      desk.playbackRoutes = restart ? [theatrical, director] : [director, theatrical];
      desk.failRelayFor = selected.url;
      final session = _session(desk, decoder, Ticket(film, route: first));
      await session.start();
      decoder.emit('state', 120);
      await session.play(Ticket(film, route: selected, position: restart ? 0 : 120, previousDuration: 7200));
      expect(session.ready, isTrue, reason: session.error);
      expect(desk.relayAttempts, [first.url, selected.url, restart ? director.url : theatrical.url]);
      expect(session.at, restart ? 0 : 120);
    });
  }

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

  test('桌面 YTS 择优先开流，换版本后只补当前会话的清单', () async {
    final desk = await _desk();
    desk.profile.networkPolicy = NetworkPolicy.custom;
    desk.profile.btNetwork = const BtNetwork(autoPlayback: true);
    final first = _yts(_hybrid.split('&').first);
    final next = _yts('magnet:?xt=urn:btih:${'B' * 40}');
    final started = [Completer<void>(), Completer<void>()];
    final replies = [Completer<Uint8List>(), Completer<Uint8List>()];
    var index = 0;
    desk.bt = await _catalog(desk, (uri, maxBytes) {
      started[index].complete();
      return replies[index++].future;
    });
    final bt = desk.btFixture;
    final decoder = _Decoder();
    final session = _session(desk, decoder, Ticket(_film, bt: first));
    final opening = session.start();
    await started.first.future.timeout(const Duration(seconds: 2));
    expect(bt.requests.single['input'], first.magnet);
    expect(bt.requests.single['autoPlayback'], isTrue);
    expect(bt.requests.single['directory'], isTrue);
    expect(bt.requests.single['pendingMetadata'], isTrue);
    expect(bt.requests.single.containsKey('metadata'), isFalse);
    expect(bt.metadata, isEmpty);

    final switching = session.play(Ticket(_film, bt: next));
    await started.last.future.timeout(const Duration(seconds: 2));
    await opening.timeout(const Duration(seconds: 2));
    expect(bt.calls.where((op) => op != 'btStats'), ['btOpen', 'btClose', 'btOpen']);
    expect(bt.requests.last['input'], next.magnet);
    expect(bt.requests.last['pendingMetadata'], isTrue);
    // The fixture reuses its stream token. Only the opening request ID distinguishes these calls.
    replies.first.complete(ascii.encode('de'));
    await Future<void>.delayed(Duration.zero);
    expect(bt.metadata, isEmpty);
    expect(decoder.loads, 0);
    final bytes = ascii.encode('d1:ai1ee');
    replies.last.complete(bytes);
    await switching.timeout(const Duration(seconds: 2));
    expect(bt.metadata.single, {'stream': _stream, 'metadata': base64Encode(bytes)});
    expect(session.ready, isTrue, reason: session.error);
    expect(decoder.loads, 1);
    await session.finish();
    expect(bt.calls.where((op) => op == 'btClose'), hasLength(2));
  });

  for (final (mode, network) in [
    ('关闭择优', const BtNetwork()),
    ('启用 WebSeed', const BtNetwork(autoPlayback: true, webSeed: true)),
  ]) {
    test('桌面 YTS ${mode}时先等目录清单再开流', () async {
      final desk = await _desk();
      desk.profile.networkPolicy = NetworkPolicy.custom;
      desk.profile.btNetwork = network;
      final started = Completer<void>();
      final reply = Completer<Uint8List>();
      desk.bt = await _catalog(desk, (uri, maxBytes) {
        started.complete();
        return reply.future;
      });
      final session = _session(desk, _Decoder(), Ticket(_film, bt: _yts(_hybrid.split('&').first)));
      final opening = session.start();
      await started.future.timeout(const Duration(seconds: 2));
      expect(desk.btFixture.requests, isEmpty);
      final bytes = ascii.encode('de');
      reply.complete(bytes);
      await opening.timeout(const Duration(seconds: 2));
      expect(session.ready, isTrue, reason: session.error);
      final request = desk.btFixture.requests.single;
      expect(request['autoPlayback'], network.autoPlayback);
      expect(request['webSeed'], network.webSeed);
      expect(request['metadata'], base64Encode(bytes));
      expect(request.containsKey('pendingMetadata'), isFalse);
      expect(desk.btFixture.metadata, isEmpty);
    });
  }

  test('下载只预取匹配的 V1 清单，错误格式直接拒绝，网络失败允许核心取清单', () async {
    final desk = await _desk();
    desk.profile.networkPolicy = NetworkPolicy.custom;
    desk.profile.btNetwork = const BtNetwork(autoPlayback: true);
    var calls = 0;
    desk.bt = await _catalog(desk, (uri, maxBytes) async {
      calls++;
      if (calls == 2) return Uint8List.fromList([0]);
      if (calls == 3) throw const SocketException('fixture');
      return Uint8List.fromList(ascii.encode('de'));
    });
    final v1 = _yts(_hybrid.split('&').first);
    final valid = await desk.torrentRequest(v1);
    expect(valid['metadata'], base64Encode(ascii.encode('de')));
    expect(valid['probe'], isFalse);
    expect(valid['autoPlayback'], isNot(true));
    expect(valid.containsKey('pendingMetadata'), isFalse);
    await expectLater(desk.torrentRequest(v1), throwsFormatException);
    expect((await desk.torrentRequest(v1)).containsKey('metadata'), isFalse);
    expect((await desk.torrentRequest(_yts(_hybrid))).containsKey('metadata'), isFalse);
    expect((await desk.torrentRequest(_yts('magnet:?xt=$_v2'))).containsKey('metadata'), isFalse);
    expect(calls, 3);
    expect(desk.btFixture.calls, isEmpty);
  });

  for (final saved in [false, true]) {
    test('${saved ? '历史' : '目录'} BT 版本直接开播，实播片长与目录不同时仍可观看', () async {
      final desk = await _desk();
      final option = _option(_hybrid);
      if (saved) desk.note(_edition.measurement, option);
      final decoder = _Decoder()..duration = 8400;
      final ticket = saved ? Ticket(_film, edition: _edition) : Ticket(_film, bt: option, listing: _listing);
      final session = _session(desk, decoder, ticket);
      await session.start();
      expect(session.ready, isTrue, reason: session.error);
      expect(session.state.duration, 8400);
      expect(decoder.loads, 1);
      expect(decoder.lastMuted, isFalse);
      final request = desk.btFixture.requests.single;
      expect(request['probe'], isFalse);
      expect(request['directory'], isTrue);
      expect(request['input'], _hybrid);
      expect(desk.profile.blocked, isEmpty);
    });
  }

  test('BT 视频有画面但没有音轨也能直接观看', () async {
    final desk = await _desk();
    final decoder = _Decoder()..audio = '';
    final session = _session(desk, decoder, Ticket(_film, bt: _option(_hybrid), listing: _listing));
    await session.start();
    expect(session.ready, isTrue, reason: session.error);
    expect(session.state.audio, isEmpty);
  });
}
