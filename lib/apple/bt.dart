import 'dart:async';
import 'dart:convert';
import 'dart:ffi';

import 'package:ffi/ffi.dart';

import '../worker.dart';

/// Both Apple hosts link the foreground transport into the app. Only control
/// messages cross FFI; the decoder reads verified ranges from the loopback URL.
final class AppleBt implements MediaTransport {
  static final _library = DynamicLibrary.process();
  static final _send = _library
      .lookupFunction<Pointer<Utf8> Function(Pointer<Utf8>), Pointer<Utf8> Function(Pointer<Utf8>)>(
        'apple_bt_command',
      );
  static final _free = _library.lookupFunction<Void Function(Pointer<Utf8>), void Function(Pointer<Utf8>)>(
    'apple_bt_free',
  );

  final _progress = StreamController<Message>.broadcast();
  final _opening = <int, String>{};
  final _streams = <String>{};
  int _serial = 0;

  @override
  Stream<Message> get events => _progress.stream;
  @override
  bool get active => _streams.isNotEmpty;

  static Message _command(String op, Message body) {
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
    if (op != 'btOpen') return _command(op, body);
    final stream = _command(op, body)['stream'] as String;
    _streams.add(stream);
    _opening[id] = stream;
    try {
      while (_opening.containsKey(id)) {
        final state = _command('btStats', {'stream': stream});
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
    if (_streams.remove(stream)) _command('btClose', {'stream': stream});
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
