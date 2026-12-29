import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

import '../catalog/catalog.dart';
import '../player/bt_stats.dart';
import '../profile.dart';
import '../transport.dart';
import '../worker.dart';
import 'android_probe.dart';

const mobileMedia = MethodChannel('app.togata/media');

typedef MobileBtDecoder = Future<MpvProbeInfo> Function(Uri uri, String stream, Future<void> stop);

/// This job owns a silent decoder, never the player's Surface or its audio focus.
Future<MpvProbeInfo> decodeMobileBt(Uri uri, String stream, Future<void> stop) async {
  var finished = false;
  if (Platform.isAndroid) {
    final job = AndroidMpvProbe(uri, hls: false, btStream: stream);
    unawaited(
      stop.then((_) {
        if (!finished) job.cancel();
      }),
    );
    try {
      return await job.result;
    } finally {
      finished = true;
    }
  }
  mobileBtProbeUri(uri.toString(), stream);
  Future<void> cancel() async {
    if (finished) return;
    try {
      await mobileMedia.invokeMethod<void>('cancelProbe', {'btStream': stream});
    } catch (_) {
      // Closing the transport also terminates reads when the channel is gone.
    }
  }

  unawaited(stop.then((_) => cancel()));
  try {
    final map = await mobileMedia
        .invokeMapMethod<String, dynamic>('probe', {'url': uri.toString(), 'btStream': stream, 'hls': false})
        .timeout(const Duration(seconds: 62));
    if (map == null || map['decoded'] != true) throw const FormatException('未能静音解码音视频。');
    return (
      width: map['width'] as int,
      height: map['height'] as int,
      duration: map['duration'] as int,
      codec: map['codec'] as String,
    );
  } on TimeoutException {
    unawaited(cancel());
    rethrow;
  } finally {
    finished = true;
  }
}

/// One foreground batch, one transport at a time. Directory fetches are shared
/// with the catalog. A late response after cancellation must never open a peer.
final class MobileBtBatch {
  MobileBtBatch({
    required this.catalog,
    required this.profile,
    required this.folder,
    required this.createTransfer,
    required this.onProgress,
    this.decode = decodeMobileBt,
    this.interval = const Duration(milliseconds: 1100),
  });

  final BtCatalog catalog;
  final Profile profile;
  final String folder;
  final MediaTransport Function() createTransfer;
  final void Function(String) onProgress;
  final MobileBtDecoder decode;
  final Duration interval;
  final done = <String>{};
  final _stop = Completer<void>();
  bool _started = false;
  bool get stopped => _stop.isCompleted;
  int passed = 0;
  int total = 0;

  void cancel() {
    if (!stopped) _stop.complete();
  }

  Future<T> _wait<T>(Future<T> task) =>
      Future.any([task, _stop.future.then<T>((_) => throw const WorkerProblem('已停止核验。'))]);

  Future<void> run(Iterable<BtTarget> targets) async {
    if (_started) throw StateError('该批次已经启动。');
    _started = true;
    final keys = <String>{};
    final queue = targets.where((target) => keys.add(target.key)).take(32).toList();
    total = queue.length;
    var misses = 0;
    var last = '';
    for (final target in queue) {
      if (stopped || misses >= 6) break;
      void report(String phase) {
        if (!stopped)
          onProgress(
            '${done.length + 1} / $total · 通过 $passed 项\n'
            '${target.title.title} · 标称 ${qualityName(target.tier)} · $phase',
          );
      }

      report('查找版本');
      try {
        final row = await _sample(target, report);
        if (stopped) break;
        final previous = profile.measurements.toList();
        final blocked = profile.blocked.remove(row.fingerprint);
        profile.measure(row);
        try {
          await profile.save();
        } catch (_) {
          profile.measurements
            ..clear()
            ..addAll(previous);
          if (blocked) profile.blocked.add(row.fingerprint);
          onProgress('实测结果保存失败，已暂停。');
          return;
        }
        passed++;
        misses = 0;
      } catch (error) {
        if (stopped) break;
        misses++;
        // Never include exception text, URLs or peer identifiers in status.
        last = switch (error) {
          TimeoutException() => '核验超时',
          IOException() => '目录连接失败',
          FormatException() => '实测画质、片长或媒体格式不符',
          _ => '未能核验这一版本',
        };
      }
      done.add(target.key);
      if (done.length < total && misses < 6 && !stopped && interval > Duration.zero) {
        final ready = Completer<void>();
        final pause = Timer(interval, ready.complete);
        await Future.any([_stop.future, ready.future]);
        pause.cancel();
      }
    }
    final reason = stopped
        ? '已停止'
        : misses >= 6
        ? '连续 6 项未通过，已暂停'
        : '本轮完成';
    onProgress(
      '$reason · 检查 ${done.length} 项，通过 $passed 项'
      '${last.isEmpty ? '' : '\n最近一次未通过 · $last'}',
    );
  }

  Future<BtMeasurement> _sample(BtTarget target, void Function(String) report) async {
    final elapsed = Stopwatch()..start();
    final listings = target.listings;
    for (final listing in listings) {
      if (stopped) break;
      final remaining = const Duration(seconds: 40) - elapsed.elapsed;
      if (remaining <= Duration.zero) throw TimeoutException('查找超时');
      final List<BtOption> releases;
      try {
        releases = await _wait(catalog.directory(listing.url, expected: listing).timeout(remaining));
      } on IOException {
        if (listing == listings.last) rethrow;
        continue;
      }
      if (stopped) break;
      final choices =
          releases
              .where((o) => o.provider == listing.provider && o.tier == target.tier && o.fingerprint != null)
              .toList()
            ..sort(compareBtOptions);
      if (choices.isEmpty) continue;
      final option = choices.first;
      final request = <String, dynamic>{
        'input': option.magnet,
        'folder': folder,
        'directory': true,
        'probe': true,
      };
      if (option.hasManifest) {
        try {
          final data = await _wait(catalog.manifest(option).timeout(const Duration(seconds: 4)));
          if (data != null) request['metadata'] = base64Encode(data);
        } on IOException {
          // Network failures only. An invalid manifest must fail the check.
        } on TimeoutException {}
      }
      if (stopped) break;
      report('等待片头');
      if (stopped) break;
      final transfer = createTransfer();
      WorkerCall? pending;
      Message? key;
      String? previousStatus;
      final progress = transfer.events.listen((event) {
        if (pending == null || event['event'] != 'btProgress' || event['request'] != pending.id) return;
        final text = BtStats.mobileStartup(event);
        if (previousStatus != text) report(text);
        previousStatus = text;
      });
      try {
        final opening = pending = transfer.begin('btOpen', request);
        final opened = await _wait(opening.result.timeout(const Duration(seconds: 65)));
        pending = null;
        final stream = opened['stream'] as String;
        key = {'stream': stream};
        if (stopped) break;
        final uri = mobileBtProbeUri(opened['url'] as String, stream);
        report('静音解码');
        if (stopped) break;
        final info = await _wait(decode(uri, stream, _stop.future));
        if (stopped) break;
        final stats = await _wait(transfer.call('btStats', key));
        if (stats['failure'] != null ||
            stats['probeLimit'] != false ||
            stats['headerReady'] != true ||
            (stats['verifiedPieces'] as int? ?? 0) < 1 ||
            stats['stream'] != stream ||
            stats['url'] != opened['url']) {
          throw const WorkerProblem('未通过传输核验。');
        }
        final row = BtMeasurement.observe(
          listing,
          option,
          width: info.width,
          height: info.height,
          seconds: info.duration,
        );
        if (row == null || info.codec.isEmpty || !sameCut(target.title.durationSeconds, row.seconds)) {
          throw const FormatException('版本与实测结果不一致。');
        }
        if (stopped) break;
        await _wait(transfer.call('btKeep', key));
        return row;
      } finally {
        try {
          await progress.cancel();
          await pending?.cancel();
          if (key != null) await transfer.call('btClose', key);
        } finally {
          await transfer.dispose();
        }
      }
    }
    throw const WorkerProblem('没有可核验的版本。');
  }
}

extension MobileBtDetails on BtOption {
  String get details => [
    provider,
    if (quality.isNotEmpty) '标称 $quality',
    if (size != null) size!,
    if (seeds != null) '站点报告 $seeds 个做种',
  ].join(' · ');
}

Future<MovieSource> probeMobileSource(MovieSource source, int target) async {
  if (publicWeb(source.url)?.scheme != 'https') throw const FormatException('需要公网 HTTPS 视频。');
  final MpvProbeInfo info;
  RustRelay? relay;
  try {
    if (Platform.isAndroid) {
      final transport = relay = RustRelay.open(source.url, hls: source.hls, vodOnly: source.hls);
      info = await AndroidProbeService.instance.probe(transport, hls: source.hls);
    } else {
      if (Platform.isIOS) relay = RustRelay.open(source.url, hls: source.hls, vodOnly: source.hls);
      final map = await mobileMedia
          .invokeMapMethod<String, dynamic>('probe', {
            'url': relay?.uri.toString() ?? source.url,
            'hls': source.hls,
          })
          .timeout(const Duration(seconds: 48));
      info = (
        width: map?['width'] as int? ?? 0,
        height: map?['height'] as int? ?? 0,
        duration: map?['duration'] as int? ?? 0,
        codec: map?['codec'] as String? ?? '',
      );
    }
  } on WorkerProblem catch (error) {
    throw FormatException(error.message);
  } on PlatformException catch (error) {
    if (error.code == 'probe') {
      if (error.details == 'unmeasured' && source.hls && relay != null) {
        final issue = RustRelay.probeIssue(relay.uri);
        if (issue != null) throw FormatException(issue);
      }
      throw FormatException(error.message!);
    }
    throw const FormatException('线路暂时无法核验。');
  } finally {
    relay?.close();
  }
  if (info.width < 1 || info.height < 1 || info.duration < 1) throw const FormatException('视频信息不完整。');
  return source.copyWith(
    width: info.width,
    height: info.height,
    measured: true,
    durationSeconds: info.duration,
    codec: info.codec,
  );
}

Future<void> cancelMobileProbes() async {
  if (Platform.isAndroid) {
    AndroidProbeService.instance.cancelAll();
  } else {
    await mobileMedia.invokeMethod<void>('cancelProbe');
  }
}

/// Android keeps the old app's SharedPreferences on a signed package upgrade.
/// Import once, on device, using only metadata. Source links must be resolved again.
Future<void> importPrevious(Profile profile, Catalog catalog) async {
  if (!Platform.isAndroid || File(profile.paths.library).existsSync()) return;
  final previous = await mobileMedia.invokeMethod<String>('previous');
  if (previous == null || previous.isEmpty) return;
  final data = jsonDecode(previous) as Map<String, dynamic>;
  for (final key in ['saved', 'recent']) {
    for (final row in (data[key] as List? ?? const []).whereType<Map<String, dynamic>>()) {
      final stub = Film.fromJson(row).copyWith(indexed: true);
      if (stub.id.isEmpty || stub.title.isEmpty) continue;
      final known = catalog.films.where((f) => f.id == stub.id).firstOrNull;
      final movie = known ?? stub;
      if (key == 'saved') {
        if (!profile.saved(movie)) profile.toggle(movie);
      } else {
        final position = (row['positionMs'] as num? ?? 0) / 1000;
        profile.record(movie, position, movie.durationSeconds.toDouble(), finished: position < 1);
      }
    }
  }
  await profile.save();
}
