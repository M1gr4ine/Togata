import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/widgets.dart';

import '../player/mpv_api.dart';
import '../transport.dart';
import 'android_mpv.dart';

typedef MpvProbeInfo = ({int width, int height, int duration, String codec});

const _probeTimeout = Duration(seconds: 12);
const _cancelled = FormatException('已取消视频核验。');
const _unmeasured = FormatException('无法核验视频尺寸和时长。');

final class AndroidProbeService with WidgetsBindingObserver {
  AndroidProbeService._() {
    final binding = WidgetsBinding.instance;
    binding.addObserver(this);
    didChangeAppLifecycleState(
      binding.lifecycleState ?? AppLifecycleState.detached,
    );
  }

  static final instance = AndroidProbeService._();

  final _waiting = Queue<_QueuedProbe>();
  final _active = <AndroidMpvProbe>{};
  bool _foreground = false;

  Future<MpvProbeInfo> probe(RustRelay relay, {required bool hls}) {
    if (!_foreground) throw _cancelled;
    if (_waiting.length + _active.length >= 8)
      throw const FormatException('视频核验队列已满。');
    final job = _QueuedProbe(relay.uri, hls);
    _waiting.addLast(job);
    _startAvailable();
    return job.result.future.onError<FormatException>((error, stack) {
      if (hls && error.message == _unmeasured.message) {
        final issue = RustRelay.probeIssue(job.uri);
        if (issue != null) throw FormatException(issue);
      }
      Error.throwWithStackTrace(error, stack);
    });
  }

  void _startAvailable() {
    while (_foreground && _active.length < 2 && _waiting.isNotEmpty) {
      unawaited(_run(_waiting.removeFirst()));
    }
  }

  Future<void> _run(_QueuedProbe job) async {
    final probe = AndroidMpvProbe(job.uri, hls: job.hls);
    _active.add(probe);
    try {
      job.result.complete(await probe.result);
    } on FormatException catch (error, stack) {
      job.result.completeError(error, stack);
    } finally {
      // The caller can close its relay on cancel, but this slot still owns
      // the libmpv handle until the worker finishes destroying it.
      await probe.stopped;
      _active.remove(probe);
      _startAvailable();
    }
  }

  void cancelAll() {
    while (_waiting.isNotEmpty) {
      _waiting.removeFirst().result.completeError(_cancelled);
    }
    for (final probe in _active) {
      probe.cancel();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground =
        state == AppLifecycleState.resumed ||
        state == AppLifecycleState.inactive;
    if (!_foreground) cancelAll();
  }
}

final class _QueuedProbe {
  _QueuedProbe(this.uri, this.hls);

  final Uri uri;
  final bool hls;
  final result = Completer<MpvProbeInfo>();
}

/// One silent decoder in its own isolate. Cancelling does not kill an isolate
/// inside a native call; it tells the worker to release the libmpv handle.
final class AndroidMpvProbe {
  AndroidMpvProbe(Uri uri, {required bool hls, String library = 'libmpv.so'}) {
    final deadline = Timer(_probeTimeout, () {
      _cancel(const FormatException('视频核验超时，请检查连接或更换线路。'));
    });
    stopped = _run(uri, hls, library)
        .then<void>(
          (value) {
            if (!_result.isCompleted) _result.complete(value);
          },
          onError: (Object error, StackTrace stack) {
            if (!_result.isCompleted) {
              _result.completeError(
                error is FormatException ? error : _unmeasured,
                stack,
              );
            }
          },
        )
        .whenComplete(deadline.cancel);
  }

  static final _path = RegExp(
    r'^/[a-f0-9]{48}/[A-Za-z0-9]+(?:\.[A-Za-z0-9]+)?$',
  );

  final _result = Completer<MpvProbeInfo>();
  SendPort? _cancelPort;
  late final Future<void> stopped;
  Future<MpvProbeInfo> get result => _result.future;

  Future<MpvProbeInfo> _run(Uri uri, bool hls, String library) async {
    if (uri.scheme != 'http' ||
        uri.host != InternetAddress.loopbackIPv4.address ||
        !uri.hasPort ||
        uri.port < 1024 ||
        uri.port > 65535 ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment ||
        !_path.hasMatch(uri.path)) {
      throw const FormatException('视频未经过应用内的本机中继。');
    }
    final control = ReceivePort();
    control.listen((message) {
      final port = _cancelPort = message as SendPort;
      if (_result.isCompleted) port.send(null);
    });
    try {
      return await _spawn((uri, hls, library, control.sendPort));
    } finally {
      control.close();
    }
  }

  void cancel() => _cancel(_cancelled);

  void _cancel(FormatException reason) {
    if (_result.isCompleted) return;
    _result.completeError(reason);
    _cancelPort?.send(null);
  }
}

typedef _ProbeInput = (Uri, bool, String, SendPort);

Future<MpvProbeInfo> _spawn(_ProbeInput input) =>
    Isolate.run(() => _readVideo(input));

Future<MpvProbeInfo> _readVideo(_ProbeInput input) async {
  final (uri, hls, library, control) = input;
  final api = MpvApi(library);
  final result = Completer<MpvProbeInfo>();
  final cancel = ReceivePort();
  cancel.listen((_) {
    if (!result.isCompleted) result.completeError(_cancelled);
  });
  control.send(cancel.sendPort);

  void poll() {
    if (result.isCompleted) return;
    try {
      var ended = false;
      for (
        var event = api.nextEvent();
        event.id != 0;
        event = api.nextEvent()
      ) {
        if (event.id == 1 || event.id == 7) ended = true; // shutdown / end-file
      }
      final width = api.number('video-params/w'),
          height = api.number('video-params/h');
      final duration = api.number('duration');
      final codec = api.property('video-format');
      if (width > 0 &&
          height > 0 &&
          duration >= 1 &&
          duration < 0x7fffffff &&
          codec is String &&
          codec.isNotEmpty) {
        result.complete((
          width: width.toInt(),
          height: height.toInt(),
          duration: duration.toInt(),
          codec: codec,
        ));
      } else if (ended) {
        result.completeError(_unmeasured);
      }
    } catch (error, stack) {
      result.completeError(error, stack);
    }
  }

  try {
    api.start(
      {
        ...mobileMpvOptions(remote: true, hls: hls, bt: false),
        'vo': 'null',
        'ao': 'null',
        'aid': 'no',
        'mute': 'yes',
        'hwdec': 'no',
        'pause': 'yes',
      },
      poll,
      disableOptional: const ['load-scripts', 'osc', 'ytdl', 'curl-enabled'],
      poll: true,
    );
    api.command(['loadfile', uri.toString(), 'replace']);
    return await result.future;
  } finally {
    cancel.close();
    api.dispose();
  }
}
