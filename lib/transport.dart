import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;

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
        if (data['error'] case final String error) throw WorkerProblem(error);
        return data;
      } finally {
        _free(reply);
      }
    } finally {
      malloc.free(input);
    }
  }
}

final class RustRelay {
  RustRelay._(this.uri);

  factory RustRelay.open(String url, {required bool hls, bool vodOnly = false}) {
    final reply = _Core.command('relayOpen', {'url': url, 'hls': hls, 'vodOnly': vodOnly});
    return RustRelay._(Uri.parse(reply['url']));
  }

  final Uri uri;

  void close() => _Core.command('relayClose', {'url': uri.toString()});
}

final class RustBt implements MediaTransport {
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

  Future<Message> _request(int id, String op, Message body) async {
    if (_progress.isClosed) throw const WorkerProblem('BT 服务已经关闭。');
    if (op == 'btClose') {
      _close(body['stream'] as String);
      return {};
    }
    if (op != 'btOpen') return _Core.command(op, body);
    final stream = _Core.command(op, body)['stream'] as String;
    _streams.add(stream);
    _opening[id] = stream;
    try {
      while (_opening.containsKey(id)) {
        final state = _Core.command('btStats', {'stream': stream});
        if (state['failure'] case final String error) throw WorkerProblem(error);
        if (state['url'] != null) return state;
        _progress.add({...state, 'event': 'btProgress', 'request': id});
        await Future<void>.delayed(const Duration(milliseconds: 240));
      }
      throw const WorkerProblem('BT 播放已取消。', 'cancelled');
    } catch (_) {
      _close(stream);
      rethrow;
    } finally {
      _opening.remove(id);
    }
  }

  void _close(String stream) {
    if (_streams.remove(stream)) _Core.command('btClose', {'stream': stream});
  }

  @override
  Future<void> dispose() async {
    _opening.clear();
    for (final stream in _streams.toList()) {
      _close(stream);
    }
    await _progress.close();
  }
}
