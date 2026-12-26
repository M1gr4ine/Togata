import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' show Rect;

import 'package:flutter_test/flutter_test.dart';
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
import 'package:togata/worker.dart';

final _stream = 'a' * 48;
final _video = 'http://127.0.0.1:45678/$_stream/video.mp4';
final _audio = 'http://127.0.0.1:45678/${'b' * 48}/speech.mp4';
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
  double duration = 7200, lastStart = 0, lastSpeed = 1;
  bool lastPaused = false, probe = false;
  void Function()? onLoad;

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
    onLoad?.call();
    emit('started', start);
    if (probe) emit('state', .5);
  }

  @override
  Future<void> seek(double seconds, {Future<void>? prepare}) async {
    await prepare;
    seeks.add(seconds);
    if (prepare == null) emit('seeked', seconds);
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

class _Desk extends FilmDesk {
  _Desk(Paths paths) : super(paths, Profile(paths));
  final calls = <String>[], requests = <Message>[];
  String? audioUrl = _audio;
  bool limited = false, stale = false, failRelay = false;
  int polls = 0;
  late final _rust = RustBt.forTesting((op, body) {
    calls.add(op);
    if (op == 'btOpen') {
      requests.add(body);
      return {'stream': _stream};
    }
    if (op == 'btStats') {
      polls++;
      return {
        'stream': stale && polls > 1 ? 'stale' : _stream,
        'url': _video,
        'audioUrl': audioUrl,
        'name': 'Fixture.mp4',
        'bytes': 1 << 24,
        'payload': 4096,
        'peers': 1,
        'headerReady': true,
        'probeLimit': limited && polls > 1,
      };
    }
    if (op != 'btKeep' && op != 'btClose') throw StateError(op);
    return {};
  });

  @override
  MediaTransport btTransport(BtOption option, {bool probe = false}) => _rust;

  @override
  WorkerCall request(String op, MovieSource source, int tier) => WorkerCall(
    1,
    failRelay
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

  @override
  Future<void> shutdown() async {
    await _rust.dispose();
    await super.shutdown();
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
  for (final name in ['russia', 'international', 'qhd', 'upgrades', 'features', 'tags', 'verified']) {
    await File(p.join(root.path, 'bt-$name.json')).writeAsString('[]');
  }
  return BtCatalog.load(desk.paths.profile, fetch: fetch);
}

Screening _session(_Desk desk, _Decoder decoder, Ticket ticket) {
  final session = Screening(desk, _Window(), ticket, (_) {}, createEngine: () async => decoder);
  addTearDown(() async {
    await session.finish();
    session.dispose();
  });
  return session;
}

void main() {
  for (final macOS in [false, true]) {
    test('${macOS ? 'macOS' : 'Windows'} 续播回退五秒，连续快进沿用待定位目标，同剪辑换线保留速度和暂停', () async {
      final desk = await _desk(macOS: macOS);
      final decoder = _Decoder();
      desk.profile.record(_film, 130, 7200);
      final session = _session(desk, decoder, Ticket(_film, bt: _option(_hybrid)));
      decoder.onLoad = () {
        expect(session.resolvedMedia, isNull);
        expect(session.speechBtUrl, isNull);
      };
      await session.start();
      expect(session.ready, isTrue, reason: session.error);
      expect(decoder.seeks, [125]);
      expect(session.speechRelay, isFalse);
      expect(session.speechBtUrl, _audio);
      expect(session.resolvedMedia, isNull);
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
      expect(desk.calls.where((op) => op == 'btKeep'), hasLength(1));
      expect(desk.profile.measurements.single.fingerprint, _edition.measurement.fingerprint);
      expect(desk.requests.every((request) => request['probe'] == false), isTrue);
      expect(desk.requests.every((request) => request['input'] == _hybrid), isTrue);
      decoder.emit('ended', 7200);
      expect(session.speechBtUrl, isNull);
      expect(jsonEncode(desk.profile.toJson()), isNot(contains('127.0.0.1')));
    });
  }

  test('已核验版与传入磁力不符时在开流前拒绝，不继承旧缓存或听译地址', () async {
    final desk = await _desk();
    final session = _session(desk, _Decoder(), Ticket(_film, bt: _option(_hybrid)));
    await session.start();
    expect(session.speechBtUrl, _audio);
    await session.play(Ticket(_film, bt: _option('magnet:?xt=$_v2'), edition: _edition));
    expect(session.error, contains('标识'));
    expect(session.ready, isFalse);
    expect(session.speechBtUrl, isNull);
    expect(desk.calls, ['btOpen', 'btStats', 'btClose']);
    expect(desk.profile.measurements, isEmpty);
  });

  test('其他剪辑不套用保存的进度，未提供独立音频缓存时不复用 BT 播放地址', () async {
    final desk = await _desk()
      ..audioUrl = _video;
    final decoder = _Decoder()..duration = 7400;
    desk.profile.record(_film, 1500, 7200);
    final session = _session(desk, decoder, Ticket(_film, bt: _option(_hybrid)));
    await session.start();
    expect(session.ready, isTrue, reason: session.error);
    expect(decoder.seeks, isEmpty);
    expect(session.at, 0);
    expect(session.resolvedMedia, isNull);
    expect(session.speechBtUrl, isNull);
  });

  test('只允许已成功打开的本地文件和普通 Rust 中继用于听译，直链、换线、清单失败时清空', () async {
    final desk = await _desk();
    final decoder = _Decoder();
    final file = p.join(desk.paths.profile, 'fixture.mp4');
    final session = _session(desk, decoder, Ticket(_film, route: MovieSource(url: file)));
    decoder.onLoad = () => expect(session.resolvedMedia, isNull);
    await session.start();
    expect(session.ready, isTrue, reason: session.error);
    expect(session.resolvedMedia, file);
    expect(session.speechRelay, isFalse);
    final hls = Ticket(_film, route: MovieSource(url: 'https://fixture.invalid/master.m3u8'));
    final switching = session.play(hls);
    expect(session.resolvedMedia, isNull);
    await switching;
    expect(session.ready, isTrue, reason: session.error);
    expect(session.resolvedMedia, _relay);
    expect(session.speechRelay, isTrue);
    await session.play(Ticket(_film, route: MovieSource(url: _video)));
    expect(session.resolvedMedia, isNull);
    expect(session.speechRelay, isFalse);
    desk.failRelay = true;
    final generation = decoder.generation;
    await session.play(hls);
    expect(session.error, contains('核验失败'));
    expect(decoder.generation, generation);
    expect(session.resolvedMedia, isNull);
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
    expect(desk.calls, isEmpty);
  });

  for (final (limit, stale, detail) in [
    (false, false, '通过 1 项'),
    (true, false, '64 MiB'),
    (false, true, '会话已改变'),
  ]) {
    test('批量静音核验 · $detail · 仅通过后才允许短时缓存，最后关闭同一会话', () async {
      final success = !limit && !stale;
      final desk = await _desk()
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
      await batch.run([BtTarget(title, 1080, false)]).timeout(const Duration(seconds: 5));
      expect(desk.calls, ['btOpen', 'btStats', 'btStats', if (success) 'btKeep', 'btClose']);
      expect(desk.requests.single['probe'], isTrue);
      expect(desk.requests.single['directory'], isTrue);
      expect(desk.requests.single['input'], _hybrid);
      expect(desk.profile.measurements, hasLength(success ? 1 : 0));
      expect(progress.last, contains(detail));
      if (success) expect((await desk.option(_edition)).magnet, _hybrid);
    });
  }
}
