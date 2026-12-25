import 'dart:async';
import 'dart:io';

import '../catalog/catalog.dart';
import '../desk.dart';
import '../worker.dart';
import 'engine.dart';

class ProbeBatch {
  ProbeBatch(this.desk, this.onProgress);

  final FilmDesk desk;
  final void Function(String) onProgress;
  final done = <String>{};
  final _stop = Completer<void>();
  WorkerCall? _opening;
  bool get stopped => _stop.isCompleted;

  Future<void> cancel() async {
    if (stopped) return;
    _stop.complete();
    await _opening?.cancel();
  }

  Future<void> run(Iterable<BtTarget> queue) async {
    int passed = 0, misses = 0;
    final batch = queue.toList();
    String last = '';
    for (final (index, target) in batch.indexed) {
      if (stopped || misses >= 6) break;
      onProgress(
        '${index + 1} / ${batch.length}    已通过 $passed\n${target.title.title} · ${qualityName(target.tier)}',
      );
      try {
        await _sample(target);
        if (stopped) break;
        passed++;
        misses = 0;
      } on Exception catch (e) {
        if (stopped) break;
        misses++;
        last = '$e';
      }
      done.add(target.key);
      if (done.length < batch.length && misses < 6) {
        await Future.any([_stop.future, Future<void>.delayed(const Duration(milliseconds: 1100))]);
      }
    }
    final reason = stopped
        ? '已停止'
        : misses >= 6
        ? '连续 6 项未通过，已暂停'
        : '本轮完成';
    onProgress('$reason · 检查 ${done.length} 项，通过 $passed 项${last.isEmpty ? '' : '\n最近一次未通过：$last'}');
  }

  Future<void> _sample(BtTarget target) async {
    Exception? problem;
    final lookup = Stopwatch()..start();
    for (final listing in target.listings) {
      if (stopped) return;
      final remaining = const Duration(seconds: 40) - lookup.elapsed;
      if (remaining <= Duration.zero) throw TimeoutException('查找版本超时');
      List<BtOption> releases;
      try {
        releases = await desk.bt!.directory(listing.url, expected: listing).timeout(remaining);
      } on IOException catch (e) {
        problem = e;
        continue;
      }
      final choices = releases.where((o) => o.tier == target.tier && o.fingerprint != null).toList()
        ..sort((a, b) => (b.seeds ?? 0) - (a.seeds ?? 0));
      if (choices.isEmpty) continue;
      final option = choices.first;
      if (stopped) return;
      final request = await desk.torrentRequest(option, probe: true);
      if (stopped) return;
      final transport = desk.btTransport(option, probe: true);
      final opening = _opening = transport.begin('btOpen', request);
      final Message stream;
      try {
        stream = await opening.result;
      } finally {
        _opening = null;
      }
      final key = {'stream': stream['stream']};
      Engine? player;
      try {
        if (stopped) return;
        player = await Engine.create(desk.dll, 0, headlessGpu: true);
        if (stopped) return;
        await player.load(
          stream['url'],
          generation: 1,
          muted: true,
          torrentBytes: stream['bytes'],
          budgetMiB: 64,
        );
        final sample = await Future.any<PlaybackSnapshot?>([_decode(player), _stop.future.then((_) => null)])
            .timeout(const Duration(seconds: 60));
        if (sample == null || stopped) return;
        final stats = await transport.call('btStats', key);
        if (stats['failure'] != null) throw WorkerProblem(stats['failure']);
        if (stats['probeLimit'] == true) throw const WorkerProblem('本项已达到 64 MiB 限额。');
        final measurement = BtMeasurement.observe(
          listing,
          option,
          width: sample.width,
          height: sample.height,
          seconds: sample.duration.toInt(),
        );
        if (measurement == null) throw const WorkerProblem('实测画质或片长不符。');
        if (stopped) return;
        await transport.call('btKeep', key);
        desk.note(measurement, option);
        await desk.profile.save();
      } finally {
        await player?.dispose();
        await transport.call('btClose', key);
      }
      return;
    }
    throw problem ?? const WorkerProblem('没有可用的匹配版本。');
  }

  Future<PlaybackSnapshot> _decode(Engine engine) async {
    double? start;
    await for (final event in engine.events) {
      if (event.name == 'error') throw WorkerProblem(event.message);
      final s = event.state;
      if (event.name == 'started') start = s.position;
      if (start != null &&
          s.position >= .35 &&
          s.position - start >= .25 &&
          s.width > 0 &&
          s.height > 0 &&
          s.audio.isNotEmpty &&
          s.codec.isNotEmpty &&
          s.duration > 0)
        return s;
    }
    throw const WorkerProblem('没有解码到完整音视频。');
  }
}
