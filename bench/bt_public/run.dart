// Explicit, single-run, foreground benchmark. See README.md for limits.
import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:math' as math;

import 'package:crypto/crypto.dart';
import 'package:ffi/ffi.dart';
import 'package:togata/player/engine.dart';
import 'package:togata/transport.dart';
import 'package:togata/worker.dart';

const samples = {
  'big-buck-bunny': (
    sha: '13b4241c2fc4c2be3806287895566c0f596b9716643f2e679fd1482bcc7ed449',
    info: 'dd8255ecdc7ca55fb0bbf81323d87062db1f6d1c',
  ),
  'sintel': (
    sha: '4c8fdad0414b4767546a0f92fe3d660a66edc32471874e7a1cfa97120317b84a',
    info: '08ada5a7a6183aae1e09d831df6748d566095a10',
  ),
};
const limit = Duration(seconds: 45);
// Sampled soft stop, allowing headroom for in-flight data in playback mode.
const budgets = {'play': 24 << 20, 'range': 36 << 20, 'seek': 40 << 20, 'sequential': 40 << 20};
const work = String.fromEnvironment('TOGATA_BT_BENCH_DIR', defaultValue: '_work/bt-boost/real');

// Production RustBt only loads the DLL beside the installed app. Select the
// frozen DLL here without replacing anything in an installation.
class Library {
  Library(String file) : dll = DynamicLibrary.open(File(file).absolute.path);
  final DynamicLibrary dll;
  late final send = dll
      .lookupFunction<Pointer<Utf8> Function(Pointer<Utf8>), Pointer<Utf8> Function(Pointer<Utf8>)>(
        'togata_core_command',
      );
  late final free = dll.lookupFunction<Void Function(Pointer<Utf8>), void Function(Pointer<Utf8>)>(
    'togata_core_free',
  );

  Message call(String operation, Message body) => using((arena) {
    final request = jsonEncode({...body, 'op': operation}).toNativeUtf8(allocator: arena);
    final reply = send(request);
    try {
      final result = jsonDecode(reply.toDartString()) as Message;
      if (result.containsKey('error')) throw const WorkerProblem('command');
      return result;
    } finally {
      free(reply);
    }
  });
}

// Store sampled threshold crossings separately from verified video reads.
// One stats refresh may cross several thresholds. Never interpolate a crossing
// or divide by zero when both endpoints appear at the same instant.
class PayloadTiming {
  final _points = <String, Json>{};
  int _previousBytes = 0;
  int _previousMs = 0;
  bool _reset = false;

  void observe(int now, int bytes) {
    if (bytes < _previousBytes) _reset = true;
    for (final mib in const [8, 16, 24, 32, 40]) {
      if (bytes < mib << 20) break;
      _points.putIfAbsent(
        '$mib',
        () => {'previousMs': _previousMs, 'previousBytes': _previousBytes, 'ms': now, 'bytes': bytes},
      );
    }
    _previousBytes = bytes;
    _previousMs = now;
  }

  Json result() {
    final start = _points['8'];
    final end = _points['32'];
    final timing = <String, dynamic>{'payloadMilestones': Map.of(_points)};
    if (_reset) {
      timing['payloadReset'] = true;
    } else if (start != null && end != null) {
      final elapsed = (end['ms'] as int) - (start['ms'] as int);
      final added = (end['bytes'] as int) - (start['bytes'] as int);
      if (elapsed > 0 && added > 0) {
        timing['payload8To32Bps'] = (added * 1000 / elapsed).round();
      }
    }
    return timing;
  }
}

class Measurements {
  final _payload = PayloadTiming();
  final clock = Stopwatch();
  final Json data = {
    'firstPeerMs': null,
    'firstHandshakeMs': null,
    'firstPayloadMs': null,
    'firstWebSeedMs': null,
    'firstVerifiedPieceMs': null,
    'headerMs': null,
    'firstFrameMs': null,
    'avProgressMs': null,
    'seekMs': null,
  };
  int nextSample = 5;
  final List<Json> samples = [];
  int get ms => clock.elapsedMilliseconds;

  int counter(String key) => data[key] as int? ?? 0;
  void observe(Json state) {
    final now = ms;
    for (final key in const [
      'discovered',
      'peers',
      'handshakes',
      'tcpConnections',
      'negotiatedHandshakes',
      'handshakeEof',
      'handshakeTimeout',
      'handshakePartial',
      'handshakeRejected',
      'received',
      'uploaded',
      'payload',
      'verifiedPieces',
      'pieceBytes',
      'bytes',
      'probeLimit',
      'headerReady',
      'webSeedBytes',
      'webSeedVerifiedBytes',
      'webSeedCount',
      'webSeedAttempts',
      'videoServedBytes',
    ]) {
      final value = state[key];
      if (value is num || value is bool) data[key] = value;
    }
    if (state['payload'] case final int bytes when bytes >= 0) {
      _payload.observe(now, bytes);
    }
    const routes = {'direct', 'tunnel', 'systemProxy'};
    if (counter('webSeedBytes') > 0 && routes.contains(state['webSeedRoute'])) {
      data['webSeedRoute'] = state['webSeedRoute'];
    }
    const errors = {'dnsBlocked', 'connection', 'timeout', 'http', 'range', 'hash'};
    if (errors.contains(state['webSeedLastError'])) {
      data['webSeedLastError'] = state['webSeedLastError'];
    }
    data['peakPeers'] = math.max(counter('peakPeers'), counter('peers'));
    if (counter('discovered') > 0) data['firstPeerMs'] ??= now;
    if (counter('handshakes') > 0) data['firstHandshakeMs'] ??= now;
    if (counter('payload') > 0) data['firstPayloadMs'] ??= now;
    if (counter('webSeedBytes') > 0) data['firstWebSeedMs'] ??= now;
    if (counter('webSeedVerifiedBytes') > 0) data['firstWebSeedVerifiedMs'] ??= now;
    if (counter('verifiedPieces') > 0) data['firstVerifiedPieceMs'] ??= now;
    if (state['headerReady'] == true) data['headerMs'] ??= now;
    if (now >= nextSample * 1000) {
      samples.add({
        'ms': now,
        'payload': data['payload'],
        'verifiedPieces': data['verifiedPieces'],
        if (data.containsKey('webSeedBytes')) 'webSeedBytes': data['webSeedBytes'],
        if (data.containsKey('webSeedVerifiedBytes')) 'webSeedVerifiedBytes': data['webSeedVerifiedBytes'],
        if (data.containsKey('videoServedBytes')) 'videoServedBytes': data['videoServedBytes'],
      });
      nextSample += 5;
    }
  }

  Json finish(String reason) {
    clock.stop();
    if (data.containsKey('sequentialRangeStartMs')) {
      final elapsed = ms - counter('sequentialRangeStartMs');
      for (final seconds in const [1, 3, 5]) {
        final key = 'read${seconds}sBytes';
        if (elapsed >= seconds * 1000 || data.containsKey('sequentialRangeMs')) {
          data[key] ??= 0;
        } else {
          data.remove(key);
        }
      }
    }
    return {
      ...data,
      ..._payload.result(),
      if (data.containsKey('sequentialRangeBytes') && ms > 0)
        'sequentialDeliveredBps': (counter('sequentialRangeBytes') * 1000 / ms).round(),
      'stop': reason,
      'elapsedMs': ms,
      'series': List.of(samples),
      for (final key in ['payload', 'webSeedBytes', 'webSeedVerifiedBytes', 'videoServedBytes'])
        if (ms > 0 && data.containsKey(key)) '${key}Bps': (counter(key) * 1000 / ms).round(),
    };
  }
}

Future<void> play(Engine engine, RustBt bt, Json opened, Measurements m) async {
  final events = StreamIterator(engine.events);
  try {
    // Subscribe before load, including on very fast loopback sessions.
    var next = events.moveNext();
    await engine.load(
      opened['url'],
      generation: 1,
      muted: true,
      transport: bt,
      stream: opened['stream'],
      torrentBytes: opened['bytes'],
      budgetMiB: 64,
    );
    double? started;
    int? seekAt;
    while (await next) {
      final event = events.current;
      final s = event.state;
      next = events.moveNext();
      if (event.name == 'error' || event.name == 'ended') {
        throw StateError('playback');
      }
      if (event.name == 'started') started = s.position;
      if (started == null ||
          s.width <= 0 ||
          s.height <= 0 ||
          s.duration <= 0 ||
          s.audio.isEmpty ||
          s.codec.isEmpty) {
        continue;
      }
      if (m.data['firstFrameMs'] == null && await engine.call('get', 'video-frame-info/interlaced') is bool) {
        m.data['firstFrameMs'] = m.ms;
        m.data['width'] = s.width;
        m.data['height'] = s.height;
      }
      final target = (s.duration / 2).floorToDouble();
      if (seekAt == null &&
          m.data['firstFrameMs'] != null &&
          s.position >= .35 &&
          s.position - started >= .25) {
        m.data['avProgressMs'] = m.ms;
        m.data['seekTargetSeconds'] = target;
        seekAt = m.ms;
        m.data['seekIssuedMs'] = seekAt;
        await engine.seek(target);
      } else if (seekAt != null &&
          event.name == 'seeked' &&
          (s.position - target).abs() < .5 &&
          await engine.call('get', 'video-frame-info/interlaced') is bool) {
        m.data['seekMs'] = m.ms - seekAt;
        m.data['seekPositionSeconds'] = s.position;
        return;
      }
    }
  } finally {
    await events.cancel();
  }
}

// The production transport checks the listener, token and stream before
// returning this URL. Only one reader may own the endpoint at a time.
Future<void> readRanges(HttpClient client, Json opened, Measurements m, {bool sequential = false}) async {
  final url = Uri.parse(opened['url']);
  if (url.scheme != 'http' || url.host != '127.0.0.1') throw StateError('loopback');
  final length = sequential ? 16 << 20 : 1 << 20;
  final total = opened['bytes'] as int;
  final requests = sequential ? [('sequential', 0)] : [('head', 0), ('middle', total ~/ 2)];
  for (final (key, start) in requests) {
    final end = start + length - 1;
    final begin = m.ms;
    m.data['${key}RangeStartMs'] = begin;
    m.data['${key}RangeBytes'] = 0;
    final request = await client.getUrl(url);
    request.followRedirects = false;
    request.headers.set(HttpHeaders.rangeHeader, 'bytes=$start-$end');
    request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
    final response = await request.close();
    if (response.statusCode != 206 ||
        response.contentLength != length ||
        response.headers.value(HttpHeaders.contentRangeHeader) != 'bytes $start-$end/$total') {
      throw StateError('range');
    }
    var count = 0;
    final digest = await sha256
        .bind(
          response.map((chunk) {
            count += chunk.length;
            m.data['${key}RangeBytes'] = count;
            if (sequential) {
              final elapsed = m.ms - begin;
              for (final mib in const [1, 4, 8, 16]) {
                if (count >= mib << 20) m.data['read${mib}MiBMs'] ??= elapsed;
              }
              for (final seconds in const [1, 3, 5]) {
                if (elapsed <= seconds * 1000) m.data['read${seconds}sBytes'] = count;
              }
            }
            return chunk;
          }),
        )
        .first;
    if (count != length) throw StateError('short read');
    m.data['${key}RangeMs'] = m.ms - begin;
    m.data['${key}RangeSha256'] = digest.toString();
  }
}

Future<Json> measure(Library core, String player, Json request, String test) async {
  final stopAt = budgets[test]!;
  HttpClient? local;
  final m = Measurements();
  final stop = Completer<String>();
  void finish(String reason) {
    if (!stop.isCompleted) stop.complete(reason);
  }

  final bt = RustBt.forTesting((op, body) {
    final state = core.call(op, body);
    if (op == 'btStats') {
      m.observe(state);
      if (state['probeLimit'] == true) finish('probe_limit');
      if (state['failure'] != null) finish('core_failure');
      if (math.max(m.counter('received'), m.counter('payload')) + m.counter('webSeedBytes') >= stopAt) {
        finish('sample_bytes');
      }
    }
    return state;
  });
  Engine? engine;
  Timer? ticker;
  final timer = Timer(limit, () => finish('sample_time'));
  m.clock.start();
  final opening = bt.begin('btOpen', request);
  Future<void> decode() async {
    try {
      final opened = await opening.result;
      if (stop.isCompleted) return;
      ticker = Timer.periodic(const Duration(milliseconds: 80), (_) async {
        try {
          await bt.call('btStats', {'stream': opened['stream']});
        } catch (_) {
          finish('stats_error');
        }
      });
      if (test == 'range' || test == 'sequential') {
        // Keep the session token on loopback, even if HTTP_PROXY is set.
        final client = HttpClient()..findProxy = (_) => 'DIRECT';
        local = client;
        await readRanges(client, opened, m, sequential: test == 'sequential');
        // A 1 MiB cached response can finish between two polling ticks.
        await bt.call('btStats', {'stream': opened['stream']});
        finish('ranges_done');
        return;
      }
      final playerInstance = await Engine.create(player, 0, headlessGpu: true);
      if (stop.isCompleted) return await playerInstance.dispose();
      engine = playerInstance;
      await play(playerInstance, bt, opened, m);
    } catch (_) {
      finish(
        local != null
            ? 'range_error'
            : engine == null
            ? 'open_error'
            : 'player_error',
      );
    }
  }

  final run = decode();
  try {
    final reason = await stop.future;
    return m.finish(reason);
  } finally {
    ticker?.cancel();
    timer.cancel();
    local?.close(force: true);
    await opening.cancel();
    await bt.dispose();
    await engine?.dispose();
    await run;
  }
}

Future<void> main(List<String> args) async {
  if ((args.length != 5 && args.length != 6) ||
      (args.length == 6 && !budgets.containsKey(args[5])) ||
      args[0] != '--public' ||
      !samples.containsKey(args[3]) ||
      !const ['probe', 'bt', 'web'].contains(args[4])) {
    stderr.writeln(
      'run.dart --public <core.dll> <libmpv-2.dll> big-buck-bunny|sintel probe|bt|web [play|range|seek|sequential]',
    );
    exitCode = 2;
    return;
  }
  final key = args[3];
  final mode = args[4];
  final test = args.length == 6 ? args[5] : 'play';
  final sample = samples[key]!;
  try {
    final file = File('$work/$key.torrent');
    if (await file.length() > 1 << 20) throw FormatException();
    final bytes = await file.readAsBytes();
    if (sha256.convert(bytes).toString() != sample.sha) throw FormatException();
    final coreHash = await sha256.bind(File(args[1]).openRead()).first;
    final mpvHash = await sha256.bind(File(args[2]).openRead()).first;
    final core = Library(args[1]);
    final now = DateTime.now().toUtc();
    final result = await measure(core, File(args[2]).absolute.path, {
      'input': 'magnet:?xt=urn:btih:${sample.info}',
      'metadata': base64Encode(bytes),
      'directory': true,
      'probe': mode == 'probe',
      'webSeed': mode == 'web',
      'folder': Directory(work).absolute.path,
    }, test);
    stdout.writeln(
      jsonEncode({
        'sample': key,
        'mode': mode,
        'test': test,
        'softLimitBytes': budgets[test],
        'utc': now.toIso8601String(),
        'coreSha256': coreHash.toString(),
        'mpvSha256': mpvHash.toString(),
        'torrentSha256': sample.sha,
        ...result,
      }),
    );
  } catch (_) {
    stderr.writeln('Benchmark failed during setup or cleanup. No private diagnostics recorded.');
    exitCode = 1;
  }
}
