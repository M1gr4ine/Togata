import 'dart:async';

import 'package:togata/worker.dart';

final class MockMobileBt implements MediaTransport {
  MockMobileBt(this.onCall, {this.events = const Stream.empty(), this.onDispose});

  final FutureOr<Message> Function(String, Message) onCall;
  final void Function()? onDispose;
  bool closed = false;

  @override
  final Stream<Message> events;

  @override
  bool get active => !closed;

  @override
  WorkerCall begin(String op, [Message body = const {}]) {
    throw UnsupportedError('The mobile player uses call() rather than begin()');
  }

  @override
  Future<Message> call(String op, [Message body = const {}]) async => onCall(op, body);

  @override
  Future<void> dispose() async {
    closed = true;
    onDispose?.call();
  }
}
