import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;

import 'player/bt_stats.dart';
import 'worker.dart';

/// FFI only carries control messages. Video bytes stay in Rust and reach the
/// system player through the session's loopback endpoint.
abstract final class _Core {
  static final _library = _load();

  static DynamicLibrary _load() {
    if (Platform.isAndroid) return DynamicLibrary.open('libtogata_core.so');
    if (Platform.isWindows) {
      return DynamicLibrary.open(p.join(p.dirname(Platform.resolvedExecutable), 'media', 'togata_core.dll'));
    }
    return DynamicLibrary.process();
  }

  static final _send = _library
      .lookupFunction<Pointer<Utf8> Function(Pointer<Utf8>), Pointer<Utf8> Function(Pointer<Utf8>)>(
        'togata_core_command',
      );
  static final _free = _library.lookupFunction<Void Function(Pointer<Utf8>), void Function(Pointer<Utf8>)>(
    'togata_core_free',
  );

  static Message command(String op, Message body) {
    final input = jsonEncode({...body, 'op': op}).toNativeUtf8();
    try {
      final reply = _send(input);
      try {
        final data = jsonDecode(reply.toDartString()) as Message;
        if (data['error'] case final String error) throw WorkerProblem(error, data['code'] as String?);
        return data;
      } finally {
        _free(reply);
      }
    } finally {
      malloc.free(input);
    }
  }
}

abstract final class PortableBridge {
  static String call(String op, Map<String, dynamic> args) => _Core.command(op, args)['value'] as String;
}

interface class RustRelay {
  RustRelay._(this.uri);

  static Future<bool> vpnRoutes(InternetAddress address) async {
    try {
      return _Core.command('vpnRoutes', {'address': address.address})['routed'] == true;
    } on WorkerProblem {
      return false;
    } on ArgumentError {
      // A missing native library cannot establish a trusted route.
      return false;
    }
  }

  static String Function(String url, bool hls)? mediaMode;

  static Future<String> systemProxy(String origin) =>
      Isolate.run(() => _Core.command('systemProxy', {'origin': origin})['proxy'] as String);

  static void networkChanged() => _Core.command('networkChanged', const {});

  static String? probeIssue(Uri uri) =>
      _Core.command('relayProbeIssue', {'url': uri.toString()})['issue'] as String?;

  factory RustRelay.open(String url, {required bool hls, bool vodOnly = false, String? mode}) {
    final reply = _Core.command('relayOpen', {
      'url': url,
      'hls': hls,
      'vodOnly': vodOnly,
      'mode': mode ?? mediaMode?.call(url, hls) ?? 'system',
    });
    return RustRelay._(Uri.parse(reply['url']));
  }

  final Uri uri;

  void close() => _Core.command('relayClose', {'url': uri.toString()});
}

enum BtScanFailure {
  unavailable,
  threat,
  blocked;

  static BtScanFailure? from(Object? problem) => switch (problem) {
    WorkerProblem(code: 'bt-scan-unavailable') => unavailable,
    WorkerProblem(code: 'bt-scan-threat') => threat,
    WorkerProblem(code: 'bt-scan-blocked') => blocked,
    _ => null,
  };
}

final class RustBt implements MediaTransport {
  RustBt() : _command = _Core.command, _native = true;
  RustBt.forTesting(this._command) : _native = false;

  final bool _native;

  static Message _checkSafety() => _Core.command('btCheckSafety', const {});

  static final _endpoint = RegExp(
    r'^http://127\.0\.0\.1:([1-9]\d{3,4})/([a-f0-9]{48})/video\.[A-Za-z0-9]{1,8}$',
  );

  static RegExpMatch? _matchEndpoint(Object? address) {
    if (address is! String) return null;
    final match = _endpoint.firstMatch(address);
    if (match == null) return null;
    final port = int.parse(match[1]!);
    return port >= 1024 && port <= 65535 ? match : null;
  }

  final Message Function(String, Message) _command;
  final _progress = StreamController<Message>.broadcast();
  final _opening = <int, String>{};
  final _streams = <String>{};
  int _serial = 0;

  @override
  Stream<Message> get events => _progress.stream;
  @override
  bool get active => _streams.isNotEmpty;

  @override
  WorkerCall begin(String op, [Message body = const {}]) {
    final id = ++_serial;
    return WorkerCall(id, _request(id, op, body), () async {
      final stream = _opening.remove(id);
      if (stream != null) _close(stream);
    });
  }

  @override
  Future<Message> call(String op, [Message body = const {}]) => begin(op, body).result;

  static WorkerProblem? failure(Message state) {
    final code = state['failureCode'] as String?;
    if (state['failure'] case final String error) {
      return WorkerProblem(code == 'bt-head-timeout' ? BtStats.headerTimeout(state) : error, code);
    }
    if (state['probeLimit'] == true) return WorkerProblem('本项已达到 64 MiB 限额。', code ?? 'bt-probe-limit');
    return null;
  }

  // The loopback stream can close before the next status poll. Check the
  // original cause before the decoder retries or reports a generic I/O error.
  static WorkerProblem? scanProblem(MediaTransport transport, String? stream) {
    if (transport is! RustBt || stream == null || !transport._streams.contains(stream)) return null;
    try {
      final problem = failure(transport._command('btStats', {'stream': stream}));
      return BtScanFailure.from(problem) == null ? null : problem;
    } catch (_) {
      return null;
    }
  }

  Future<Message> _request(int id, String op, Message body) async {
    if (_progress.isClosed) throw const WorkerProblem('BT 服务已经关闭。');
    if (op == 'btCheckSafety' && _native) return Isolate.run(_checkSafety);
    if (op == 'btClose') return _close(body['stream'] as String);
    if (op != 'btOpen') return _command(op, body);
    final stream = _command(op, body)['stream'] as String;
    _streams.add(stream);
    _opening[id] = stream;
    final opening = Stopwatch()..start();
    var nextProgress = 0;
    Object? lastStage;
    try {
      while (_opening.containsKey(id)) {
        final state = _command('btStats', {'stream': stream});
        final problem = failure(state);
        if (problem == null && state['url'] != null) {
          if (body['episodeFile'] != null && state['name'] != body['episodeFile']) {
            throw const WorkerProblem('BT 核心返回的文件与所选剧集不符，已停止打开。');
          }
          final match = _matchEndpoint(state['url']);
          if (match == null ||
              match[2] != stream ||
              state['stream'] != stream ||
              state['headerReady'] != true) {
            throw const WorkerProblem('BT 片头或本机播放地址核验失败。', 'bt-invalid-stream');
          }
          return state;
        }
        final elapsed = opening.elapsedMilliseconds;
        if (elapsed >= nextProgress || state['stage'] != lastStage || problem != null) {
          _progress.add({...state, 'event': 'btProgress', 'request': id});
          nextProgress = elapsed + 240;
          lastStage = state['stage'];
        }
        if (problem != null) throw problem;
        // Hand the verified URL to the decoder promptly without rebuilding
        // the progress view on every poll. Keep the probe cadence unchanged.
        final fast = body['probe'] != true && elapsed < 8000;
        await Future<void>.delayed(Duration(milliseconds: fast ? 60 : 240));
      }
      throw const WorkerProblem('BT 播放已取消。', 'cancelled');
    } catch (_) {
      _close(stream);
      rethrow;
    } finally {
      _opening.remove(id);
    }
  }

  Message _close(String stream) => _streams.remove(stream) ? _command('btClose', {'stream': stream}) : {};

  @override
  Future<void> dispose() async {
    _opening.clear();
    for (final stream in _streams.toList()) {
      _close(stream);
    }
    await _progress.close();
  }
}
