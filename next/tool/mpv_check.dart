import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:togata_next/player/engine.dart';

Future<void> main(List<String> args) async {
  if (args.length < 2) {
    stderr.writeln('mpv_check libmpv-2.dll movie [rounds] [gpu]');
    exitCode = 2;
    return;
  }
  final engine = await Engine.create(File(args[0]).absolute.path, 0, headlessGpu: args.contains('gpu'));
  final samples = <Map<String, Object>>[];
  int gen = 0;
  Future<PlaybackEvent> expect(String kind) => engine.events
      .firstWhere((evt) {
        if (evt.generation != gen) return false;
        if (evt.name == 'error') throw StateError(evt.message);
        return evt.name == kind;
      })
      .timeout(const Duration(seconds: 30));
  try {
    for (var round = 0; round < (args.length > 2 ? int.parse(args[2]) : 1); round++) {
      final started = expect('started');
      await engine.load(File(args[1]).absolute.path, generation: ++gen, pause: true);
      final open = await started;
      final s = open.state;
      if (s.width == 0 || s.height == 0 || s.duration <= 0 || !s.paused || s.selected('audio') == null) {
        throw StateError('没有取得预期的暂停、画面、时长或音轨信息。');
      }
      final target = (s.duration * 0.48 * 1000).floor() / 1000;
      final seeked = expect('seeked');
      await engine.seek(target);
      final seek = await seeked;
      final error = (seek.state.position - target).abs();
      if (!seek.state.paused || error > 0.075) {
        throw StateError('定位误差 $error / 暂停状态异常');
      }
      samples.add({
        'loadMs': open.elapsedMs,
        'seekMs': seek.elapsedMs,
        'target': target,
        'position': seek.state.position,
        'error': error,
        'width': s.width,
        'height': s.height,
        'codec': s.codec,
        'hw': s.decoder,
        'audio': s.audio,
        'duration': s.duration,
      });
    }
    stdout.writeln(jsonEncode(samples));
  } finally {
    await engine.dispose();
  }
}
