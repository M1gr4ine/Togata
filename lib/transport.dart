import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;

import 'catalog/domain_rules.dart';
import 'catalog/protection.dart';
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

// Use the same three-second end tolerance as viewing history, including short HLS clips.
bool earlyHlsEnd(double position, double duration) => duration > 0 && position < duration - 3;

const hlsEarlyEnd = '视频流提前结束，影片尚未播完。';
const hlsSegmentFailure = '分片加载失败，已停止播放以免跳过内容。';

interface class RustRelay {
  RustRelay._(this.uri, this._command, this._prefetchSupported, this._onBlocked);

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
  static NetworkPolicy Function()? mediaPolicy;
  static void Function(ProtectionEvent)? mediaBlocked;

  static Future<String> systemProxy(String origin) =>
      Isolate.run(() => _Core.command('systemProxy', {'origin': origin})['proxy'] as String);

  static void networkChanged({bool routesOnly = false}) {
    if (!routesOnly) RustBt.networkChanged();
    _Core.command('networkChanged', {if (routesOnly) 'routesOnly': true});
  }

  static String? probeIssue(Uri uri) =>
      _Core.command('relayProbeIssue', {'url': uri.toString()})['issue'] as String?;

  factory RustRelay.open(
    String url, {
    required bool hls,
    bool vodOnly = false,
    String? mode,
    NetworkPolicy? policy,
    void Function(ProtectionEvent)? onBlocked,
    Message Function(String, Message) command = _Core.command,
  }) {
    final active = policy ?? mediaPolicy?.call();
    final report = onBlocked ?? mediaBlocked;
    final restriction = active?.action(Uri.parse(url).host);
    if (restriction == DomainAction.block) {
      report?.call(ProtectionEvent.blockedDomain);
      throw const WorkerProblem('网络防护已禁止访问该媒体域名。', 'policy-blocked');
    }
    final selected = active?.fixedRouting == true || restriction != null
        ? 'system'
        : mode ?? mediaMode?.call(url, hls) ?? 'system';
    final reply = command('relayOpen', {
      'url': url,
      'hls': hls,
      'vodOnly': vodOnly,
      'mode': selected,
      ...?active?.mediaOptions,
    });
    return RustRelay._(Uri.parse(reply['url']), command, hls && !vodOnly && selected == 'auto', report);
  }

  final Uri uri;
  final Message Function(String, Message) _command;
  final bool _prefetchSupported;
  final void Function(ProtectionEvent)? _onBlocked;

  static void prefetch(RustRelay relay, {required bool enabled}) {
    if (relay._prefetchSupported) {
      relay._command('relayPrefetch', {'url': relay.uri.toString(), 'enabled': enabled});
    }
  }

  static bool playbackFailed(RustRelay relay, {Message? state, double speed = 1, bool active = false}) {
    final body = <String, dynamic>{'url': relay.uri.toString()};
    if (relay._prefetchSupported && state != null) {
      final position = state['positionMs'] as int?;
      final buffered = state['bufferedMs'] as int?;
      if (!active || state['ended'] == true || state['playing'] != true && state['buffering'] != true) {
        body.addAll({'seconds': 0, 'speed': 0});
      } else if (position != null && buffered != null) {
        body['seconds'] = buffered > position ? (buffered - position) / 1000 : 0;
        body['speed'] = speed;
      }
    }
    return relay._command('relayPlaybackIssue', body)['failed'] as bool;
  }

  static bool policyBlocked(RustRelay relay) =>
      relay._command('relayPlaybackIssue', {'url': relay.uri.toString()})['policyBlocked'] == true;

  static void seek(RustRelay relay) => relay._command('relaySeek', {'url': relay.uri.toString()});

  void close() {
    final result = _command('relayClose', {'url': uri.toString()});
    if (result['policyBlocked'] == true) _onBlocked?.call(ProtectionEvent.mediaBlocked);
  }
}

final class RustBt implements MediaTransport {
  RustBt() : _command = _Core.command;
  RustBt.forTesting(this._command);

  // A directory lookup can outlive the network on which the user started it.
  static int _networkRevision = 0;
  static int get networkRevision => _networkRevision;
  static void networkChanged() => _networkRevision++;

  static void checkNetwork(int revision, {required bool allowNetworkChange}) {
    if (revision != _networkRevision && !allowNetworkChange) {
      throw const WorkerProblem('网络已变化，请确认网络后重新连接 BT。', BtStats.networkChangedCode);
    }
  }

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
  WorkerCall begin(String op, [Message body = const {}]) => _begin(op, body);

  /// Begin peer discovery first. Only this opening may receive the directory
  /// response, even when another version is selected while it is in flight.
  WorkerCall beginWithMetadata(Message body, Future<List<int>?> Function() read) =>
      _begin('btOpen', {...body, 'pendingMetadata': true}, read);

  WorkerCall _begin(String op, Message body, [Future<List<int>?> Function()? read]) {
    final id = ++_serial;
    return WorkerCall(id, _request(id, op, body, read), () async {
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

  WorkerProblem? activeFailure(String stream) => failure(_command('btStats', {'stream': stream}));

  Future<void> _supplyMetadata(int id, String stream, Future<List<int>?> Function() read) async {
    final reply = <String, dynamic>{'stream': stream};
    try {
      final bytes = await read();
      if (_opening[id] != stream) return;
      if (bytes != null) reply['metadata'] = base64Encode(bytes);
    } on FormatException {
      reply['invalid'] = true;
    }
    if (_opening[id] == stream) _command('btMetadata', reply);
  }

  Future<Message> _request(int id, String op, Message body, Future<List<int>?> Function()? read) async {
    if (_progress.isClosed) throw const WorkerProblem('BT 服务已经关闭。');
    if (op == 'btClose') {
      _close(body['stream'] as String);
      return {};
    }
    if (op != 'btOpen') return _command(op, body);
    final stream = _command(op, body)['stream'] as String;
    _streams.add(stream);
    _opening[id] = stream;
    final opening = Stopwatch()..start();
    var nextProgress = 0;
    Object? lastStage;
    WorkerProblem? metadataFailure;
    try {
      if (read != null) {
        unawaited(
          _supplyMetadata(id, stream, read).catchError((Object _) {
            metadataFailure = const WorkerProblem('BT 清单传送失败。');
          }),
        );
      }
      while (_opening.containsKey(id)) {
        if (metadataFailure case final error?) throw error;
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
      if (_opening[id] == stream) _close(stream);
      rethrow;
    } finally {
      _opening.remove(id);
    }
  }

  void _close(String stream) {
    if (!_streams.remove(stream)) return;
    _opening.removeWhere((_, active) => active == stream);
    _command('btClose', {'stream': stream});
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
