// Same inputs and release-to-restart boundary as tests/Togata.Seek.Bench.
// No Internet access: the Rust fixture resolves only the two synthetic URLs.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:togata_next/player/engine.dart';
import 'package:togata_next/worker.dart';

Future<void> main(List<String> args) async {
  if (args.length < 5) {
    throw ArgumentError(
      'seek <dll> <rust-fixture> <work-dir> <result.json> <rounds> [--stall] [--network | --local] [--trace]',
    );
  }
  final root = p.absolute(args[2], 'artifacts');
  final clips = p.join(root, 'seek', 'samples');
  final rounds = int.parse(args[4]);
  final engine = await Engine.create(p.absolute(args[0]), 0, headlessGpu: true);
  int generation = 0;
  final rows = <Json>[];
  final failures = <String>[];
  final limit = const Duration(seconds: 15);
  final sub = engine.events.listen((e) {
    if (e.generation != generation) return;
    if (e.name == 'error') failures.add(e.message);
    if (e.name == 'ended') failures.add('unexpected end');
  });
  Future<PlaybackEvent> wait(String stage) => engine.events
      .firstWhere((e) {
        if (e.generation != generation) return false;
        if (e.name == 'error' || e.name == 'ended') throw StateError('$stage: ${e.name} ${e.message}');
        return e.name == stage;
      })
      .timeout(limit, onTimeout: () => throw TimeoutException(stage));

  Future<void> load(String file, {Worker? relay, String? stream, bool hls = false}) async {
    ++generation;
    final ready = wait('started');
    await engine.load(
      file,
      generation: generation,
      pause: true,
      muted: true,
      hls: hls,
      transport: relay,
      stream: stream,
    );
    final s = (await ready).state;
    if (!s.paused || !s.muted || s.width < 1920) throw StateError('Unexpected playback mode');
  }

  Future<void> measure(
    String key,
    double target, {
    List<double> earlier = const [],
    int delay = 0,
    bool paused = true,
  }) async {
    for (final prior in earlier) {
      unawaited(engine.seek(prior).catchError((Object e) => failures.add(e.toString())));
      await Future<void>.delayed(Duration(milliseconds: delay));
    }
    final done = wait('seeked');
    final timer = Stopwatch()..start();
    await engine.seek(target);
    final hit = await done;
    final elapsed = timer.elapsedMicroseconds / 1000;
    final s = hit.state;
    final offset = (s.position - target).abs() * 1000;
    final row = <String, dynamic>{
      'Name': key,
      'Target': target,
      'Actual': s.position,
      'ErrorMs': offset,
      'EngineMs': hit.elapsedMs,
      'ReleaseMs': elapsed,
      'Paused': s.paused,
      'Codec': s.codec,
      'Width': s.width,
      'Height': s.height,
      'Hardware': s.decoder,
      'Format': s.color,
    };
    rows.add(row);
    if (offset > 75 || s.paused != paused || failures.isNotEmpty) {
      throw StateError('$row $failures');
    }
    stdout.writeln('$key $target → ${s.position}  ${elapsed.toStringAsFixed(2)} ms');
  }

  Future<void> network(bool hls, int iterations) async {
    final worker = Worker(p.absolute(args[1]), [
      '--fixture',
      clips,
      if (args.contains('--stall')) '--fixture-stall-old',
      if (args.contains('--trace')) '--fixture-trace',
    ]);
    final events = worker.events.listen((event) {
      if (event['event'] == 'fault') failures.add(event['error']);
    });
    final input = {
      'url': 'https://fixture.example/${hls ? "stream.m3u8" : "range.mp4"}',
      'kind': hls ? 'hls' : 'file',
      'mode': 'direct',
      'target': 0,
    };
    try {
      await worker.call('warm', input).timeout(limit);
      for (int i = 0; i < iterations; i++) {
        final source = await worker.call('open', input).timeout(limit);
        try {
          await load(source['url'], relay: worker, stream: source['stream'], hls: hls);
          if (hls) {
            await measure('hls-jump', 36.375);
            await measure('hls-burst', 14.25, earlier: [44.625, 7.625, 31.375], delay: 38);
            await measure('hls-warm', 14.5);
          } else {
            await measure('mp4-jump', 25.375);
            await measure('mp4-burst', 11.25, earlier: [31.375, 4.625, 22.375], delay: 38);
            await measure('mp4-warm', 11.125);
          }
        } finally {
          await engine.stop();
          await worker.call('close', {'stream': source['stream']});
        }
      }
    } finally {
      await events.cancel();
      await worker.dispose();
    }
  }

  try {
    if (!args.contains('--network')) {
      final inputs = {
        '4k': p.join(root, 'engine', '2160p-hevc10.mp4'),
        'long-gop': p.join(clips, 'long.mp4'),
      };
      for (final item in inputs.entries) {
        final key = item.key;
        await load(item.value);
        for (var i = 0; i < rounds; i++) {
          await measure('$key-paused', i.isEven ? 6.625 : 2.75);
          await measure('$key-burst', i.isEven ? 1.375 : 6.125, earlier: [4.25, 1.875, 5.25], delay: 18);
          await engine.set('pause', false);
          await Future<void>.delayed(const Duration(milliseconds: 130));
          await measure('$key-playing', i.isEven ? 4.125 : 1.75, paused: false);
          final paused = engine.events.firstWhere((e) => e.generation == generation && e.state.paused);
          await engine.set('pause', true);
          await paused.timeout(limit);
        }
        await engine.stop();
      }
    }
    if (!args.contains('--local')) {
      await network(false, rounds);
      for (int i = 0; i < rounds; i++) {
        await network(true, 1);
      }
    }
    if (failures.isNotEmpty) throw StateError(failures.join(', '));
  } catch (e) {
    failures.add(e.toString());
    rethrow;
  } finally {
    await sub.cancel();
    await engine.dispose();
    final result = {
      'createdUtc': DateTime.now().toUtc().toIso8601String(),
      'rounds': rounds,
      'stallOld': args.contains('--stall'),
      'rows': rows,
      'errors': failures,
    };
    await File(args[3]).writeAsString(const JsonEncoder.withIndent('  ').convert(result));
  }
}
