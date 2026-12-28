import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../catalog/models.dart' show stableId;
import '../portable/codec.dart';
import '../profile.dart';
import 'merge.dart';
import 'transport.dart';

typedef EnvelopeOperation = Future<String> Function(String data, String passphrase);

enum _SyncMode { manual, startup, playback, pairing }

/// Construction never starts a request. Automatic sync starts after manual
/// sync and explicit activation, or resumes with previously saved consent.
final class SyncSession extends ChangeNotifier {
  SyncSession(
    this.profile,
    SyncTarget target,
    String passphrase, {
    SyncFile Function()? transport,
    EnvelopeOperation seal = PortableCodec.seal,
    EnvelopeOperation open = PortableCodec.open,
    required bool Function() active,
    this.onChanged,
    bool resumeAutomatic = false,
  }) : _automatic = resumeAutomatic,
       _confirmed = resumeAutomatic,
       _transport = transport ?? (() => HttpsSyncFile(target)),
       _seal = seal,
       _open = open,
       _passphrase = passphrase,
       _active = active,
       _checkpoint = File(
         p.join(
           profile.paths.profile,
           'sync-' + stableId(target.endpoint.toString() + '\n' + target.user) + '.dat',
         ),
       ),
       host = target.endpoint.host {
    if (!PortableCodec.validPassphrase(passphrase)) {
      throw const SyncFailure('请设置至少 8 个字符的独立同步口令。');
    }
    if (passphrase == target.password) throw const SyncFailure('同步口令必须与服务器密码不同。');
  }

  final Profile profile;
  final String host;
  final File _checkpoint;
  final bool Function() _active;
  final VoidCallback? onChanged;
  final EnvelopeOperation _seal, _open;
  SyncFile Function()? _transport;
  String _passphrase;
  SyncFile? _client;
  int _generation = 0;
  bool _busy = false, _automatic, _confirmed;
  SyncMerge? _merge;
  String? _etag, _previous;
  SyncPlan? _plan;
  (SyncSnapshot, SyncSnapshot)? _undo;
  String _status = '尚未同步';

  String get status => _status;
  bool get automatic => _automatic;
  bool get confirmed => _confirmed;
  bool get busy => _busy;
  bool get closed => _transport == null;
  bool get canUndo => _undo?.$2.matches(profile) ?? false;
  SyncPlan? get plan => _plan;

  void _check(int generation) {
    if (_generation != generation || closed || !_active()) throw cancelledSync;
    if (!profile.remember) throw const SyncFailure('记住观看进度已关闭，同步已暂停。');
  }

  Future<void> _run(Future<void> Function(int) action) async {
    if (busy) throw const SyncFailure('已有同步正在进行。');
    final generation = _generation;
    _check(generation);
    _busy = true;
    notifyListeners();
    try {
      await action(generation);
    } catch (e) {
      final failure = e is SyncFailure ? e : const SyncFailure('同步未完成，请检查网络与本机存储后重试。');
      if (generation == _generation) _status = failure.message;
      throw failure;
    } finally {
      _client = null;
      _busy = false;
      if (!closed) notifyListeners();
    }
  }

  Future<String> _decode(String envelope) async {
    if (envelope.isEmpty || envelope.length > maxEnvelopeBytes) throw oversizedSync;
    try {
      return await _open(envelope, _passphrase).timeout(const Duration(seconds: 30));
    } catch (_) {
      throw const SyncFailure('无法解密，请核对同步口令、文件和应用组件。');
    }
  }

  Future<String> _encrypt(String data) async {
    try {
      final envelope = await _seal(data, _passphrase).timeout(const Duration(seconds: 30));
      if (envelope.isEmpty || utf8.encode(envelope).length > maxEnvelopeBytes) throw oversizedSync;
      return envelope;
    } catch (_) {
      throw const SyncFailure('无法加密同步记录，未上传。请检查应用组件和文件大小。');
    }
  }

  Future<void> syncNow() => _run((generation) => _sync(generation, _SyncMode.manual));

  // Acknowledging the phone requires a successful pull even if day-to-day
  // automatic sync is disabled. Propagate any failure to the pairing UI.
  Future<void> pullAfterPairing() => _run((generation) => _sync(generation, _SyncMode.pairing));

  Future<void> pullOnStartup() => _syncAutomatically(_SyncMode.startup);

  Future<void> syncPlayback() => _syncAutomatically(_SyncMode.playback);

  Future<void> _sync(int generation, _SyncMode mode) async {
    discard();
    String? checkpoint;
    if (await _checkpoint.exists()) {
      final bytes = await _checkpoint
          .openRead(0, maxEnvelopeBytes + 1)
          .fold(<int>[], (list, chunk) => list..addAll(chunk));
      if (bytes.length > maxEnvelopeBytes) throw oversizedSync;
      checkpoint = await _decode(utf8.decode(bytes));
    }
    _check(generation);
    final remote = await (_client = _transport!()).read();
    _check(generation);
    if (mode == _SyncMode.pairing && remote == null) throw staleRemote;
    if (mode != _SyncMode.manual && remote == null) {
      _automatic = false;
      if (checkpoint == null) {
        _status = '远端文件不存在，自动同步已暂停。请手动同步。';
        return;
      }
    }
    final contents = remote == null ? null : await _decode(remote.envelope);
    _check(generation);
    final merge = SyncMerge(profile, remote: contents, checkpoint: checkpoint);
    final next = merge.preview();
    final tag = remote?.etag;
    if (mode == _SyncMode.pairing && next.uploads && !next.needsReview) throw staleLocal;
    if (next.needsReview) {
      _status = automatic ? '发现冲突或删除，自动同步已暂停。' : '请确认冲突或删除。';
      _automatic = false;
      _merge = merge;
      _plan = next;
      _etag = tag;
      _previous = checkpoint;
      return;
    }
    await _commit(
      generation,
      next,
      tag: tag,
      previous: checkpoint,
      manual: mode == _SyncMode.manual,
      pullCheckpoint: mode == _SyncMode.startup || mode == _SyncMode.pairing
          ? merge.checkpointForPull(next)
          : null,
    );
  }

  void choose(Map<String, bool> preferLocal) {
    if (!busy && _merge != null) {
      _plan = _merge!.preview(preferLocal: preferLocal);
      notifyListeners();
    }
  }

  void discard() {
    _merge = null;
    _plan = null;
    _etag = null;
    _previous = null;
  }

  Future<void> apply() => _run((generation) async {
    final next = _plan;
    if (next == null) throw const SyncFailure('没有待确认的同步变更。');
    final tag = _etag, previous = _previous;
    discard();
    await _commit(generation, next, tag: tag, previous: previous, manual: true);
  });

  Future<void> _commit(
    int generation,
    SyncPlan next, {
    required String? tag,
    required String? previous,
    required bool manual,
    String? pullCheckpoint,
  }) async {
    void guard() {
      _check(generation);
      if (!next.before.matches(profile)) throw staleLocal;
    }

    guard();
    final checkpoint = pullCheckpoint ?? next.checkpoint;
    final local = checkpoint != previous ? await _encrypt(checkpoint) : null;
    guard();
    if (pullCheckpoint == null && next.uploads) {
      final encrypted = await _encrypt(next.remoteData);
      guard();
      await (_client = _transport!()).write(encrypted, matching: tag);
    } else if (pullCheckpoint == null && (manual || next.downloads)) {
      // Revalidate interactive merges. Startup only caches the snapshot it
      // received, and the next upload will read the current version again.
      final current = await (_client = _transport!()).read();
      if (current?.etag != tag) throw staleRemote;
    }
    guard();
    if (next.downloads) {
      await _install(next.before, next.after);
      if (!closed) _undo = (next.before, next.after);
    }
    if (local != null) {
      try {
        await atomicWrite(_checkpoint.path, utf8.encode(local));
      } catch (_) {
        throw const SyncFailure('合并已完成，但本机同步基准未能保存。请检查存储后重新同步。');
      }
    }
    _check(generation);
    if (manual) _confirmed = true;
    final now = DateTime.now().toString().substring(0, 16);
    _status = pullCheckpoint == null ? '已同步 · $now' : '已拉取 · $now';
  }

  Future<void> _install(SyncSnapshot from, SyncSnapshot to) async {
    if (!from.matches(profile)) throw staleLocal;
    try {
      to.restore(profile);
      await profile.save();
    } catch (_) {
      if (to.matches(profile)) from.restore(profile);
      throw const SyncFailure('本机保存失败。远端可能已更新，请检查存储后重新同步。');
    }
    if (!closed) onChanged?.call();
  }

  Future<void> undo() async {
    if (busy || !canUndo) throw staleLocal;
    pause();
    await _run((_) async {
      final pair = _undo!;
      await _install(pair.$2, pair.$1);
      _undo = null;
      _confirmed = false;
      _status = '已撤销本机合并，远端未改动。';
    });
  }

  void enableAutomatic() {
    if (!confirmed || busy || closed || !profile.remember || _plan != null) {
      throw const SyncFailure('请先完成一次手动同步。');
    }
    _automatic = true;
    notifyListeners();
  }

  Future<void> _syncAutomatically(_SyncMode mode) async {
    if (!automatic || busy || closed || _plan != null || !_active()) return;
    if (!profile.remember) {
      lock();
      return;
    }
    try {
      await _run((generation) => _sync(generation, mode));
    } on SyncFailure {
      // The failure is reported in session status. A later event reads a fresh
      // ETag and merges again.
      discard();
    }
  }

  /// Invalidate in-flight continuations, even during the KDF.
  void pause() {
    _automatic = false;
    interrupt();
  }

  void interrupt() {
    _generation++;
    _client?.cancel();
    discard();
    if (busy) _status = '同步已中止，请重新同步以核对服务器状态。';
    if (!closed) notifyListeners();
  }

  void lock() {
    if (closed) return;
    _transport = null;
    _passphrase = '';
    _undo = null;
    _confirmed = false;
    pause();
    notifyListeners();
  }
}
