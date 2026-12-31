import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

typedef Message = Map<String, dynamic>;

class WorkerProblem implements Exception {
  const WorkerProblem(this.message, [this.code]);
  final String message;
  final String? code;
  @override
  String toString() => message;
}

class WorkerCall {
  WorkerCall(this.id, this.result, this.cancel);
  final int id;
  final Future<Message> result;
  final Future<void> Function() cancel;
}

abstract interface class MediaTransport {
  Stream<Message> get events;
  bool get active;
  WorkerCall begin(String op, [Message body = const {}]);
  Future<Message> call(String op, [Message body = const {}]);
  Future<void> dispose();
}

/// A worker is started on its first real request. One bad request doesn't
/// discard unrelated responses; a closed pipe settles every pending operation.
class Worker implements MediaTransport {
  Worker(this.executable, [this.arguments = const []]);
  void Function()? onPolicyBlocked;

  final String executable;
  final List<String> arguments;
  int _nextId = 0;
  final _pending = <int, Completer<Message>>{};
  final _notifications = StreamController<Message>.broadcast();
  Stream<Message> get events => _notifications.stream;
  Future<Process>? _starting;
  Process? _live;
  bool _disposed = false;
  bool get active => _live != null;

  Future<Process> _start() async {
    final process = await Process.start(executable, arguments, workingDirectory: p.dirname(executable));
    _live = process;
    process.stderr.transform(utf8.decoder).listen(stderr.write);
    process.stdin.done.catchError((Object error) {
      _disconnect(process, error);
    });
    process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(
          (line) {
            if (_live != process) return;
            try {
              final reply = jsonDecode(line) as Message;
              if (reply['code'] == 'policy-blocked') onPolicyBlocked?.call();
              if (reply.containsKey('event')) {
                _notifications.add(reply);
              } else {
                final pending = _pending.remove(reply['id']);
                if (pending == null) return;
                if (reply['error'] != null) {
                  pending.completeError(WorkerProblem(reply['error'], reply['code']));
                } else if (reply['result'] is Message) {
                  pending.complete(reply['result']);
                } else {
                  pending.completeError(const WorkerProblem('本机服务的返回格式不正确。'));
                }
              }
            } on Object catch (e) {
              _disconnect(process, WorkerProblem('本机服务通信出错：$e'));
              process.kill();
            }
          },
          onError: (Object e) => _disconnect(process, e),
          onDone: () => _disconnect(process, WorkerProblem(p.basename(executable) + ' 已退出。')),
        );
    return process;
  }

  void _disconnect(Process process, Object reason) {
    if (process != _live) return;
    _live = null;
    _starting = null;
    for (final pending in _pending.values) {
      pending.completeError(reason);
    }
    _pending.clear();
    if (!_disposed) _notifications.add({'event': 'disconnected', 'error': '$reason'});
  }

  WorkerCall begin(String op, [Message body = const {}]) {
    final id = ++_nextId;
    final result = _send(id, op, body);
    return WorkerCall(id, result, () async {
      if (_starting != null) await _starting;
      if (_pending.containsKey(id)) await call('cancel', {'request': id});
    });
  }

  Future<Message> call(String op, [Message body = const {}]) => begin(op, body).result;

  Future<Message> _send(int id, String op, Message body) async {
    if (_disposed) throw StateError('本机服务已经关闭。');
    late Process process;
    try {
      process = await (_starting ??= _start());
    } on ProcessException {
      _starting = null;
      rethrow;
    }
    if (process != _live) throw const WorkerProblem('本机服务启动后意外退出。');
    final line = jsonEncode({...body, 'op': op, 'id': id});
    final reply = _pending[id] = Completer<Message>();
    try {
      process.stdin.writeln(line);
    } catch (e) {
      _pending.remove(id);
      rethrow;
    }
    return reply.future;
  }

  Future<void> dispose() async {
    if (_disposed) return;
    final process = await _starting;
    _disposed = true;
    if (process != null && process == _live) {
      try {
        process.stdin.writeln(jsonEncode({'op': 'shutdown', 'id': ++_nextId}));
        await process.stdin.close();
        await process.exitCode.timeout(const Duration(seconds: 6));
      } on TimeoutException {
        process.kill();
        await process.exitCode;
      } on IOException catch (e) {
        _disconnect(process, e);
      }
    }
    await _notifications.close();
  }
}
