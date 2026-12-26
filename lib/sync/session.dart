import 'dart:async';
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

/// No request at construction or application startup. A successful, explicitly
/// confirmed first merge is required before automatic transfers are allowed.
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
    this.delay = const Duration(seconds: 12),
    this.interval = const Duration(minutes: 3),
  }) : _transport = transport ?? (() => HttpsSyncFile(target)),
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
  final Duration delay, interval;
  final File _checkpoint;
  final bool Function() _active;
  final VoidCallback? onChanged;
  final EnvelopeOperation _seal, _open;
  SyncFile Function()? _transport;
  String _passphrase;
  SyncFile? _client;
  int _generation = 0;
  bool _busy = false, _saving = false, _confirmed = false;
  Timer? _periodic, _scheduled;
  SyncMerge? _merge;
  String? _etag, _previous;
  SyncPlan? _plan;
  (SyncSnapshot, SyncSnapshot)? _undo;
  String _status = '尚未同步';

  String get status => _status;
  bool get automatic => _periodic != null;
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
      final failure = e is SyncFailure ? e : const SyncFailure('未完成同步，请检查网络与本机存储后重新预览。');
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

  Future<void> preview() => _run(_read);

  Future<void> _read(int generation) async {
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
    final contents = remote == null ? null : await _decode(remote.envelope);
    _check(generation);
    _merge = SyncMerge(profile, remote: contents, checkpoint: checkpoint);
    _etag = remote?.etag;
    _previous = checkpoint;
    _plan = _merge!.preview();
    _status = '预览就绪，尚未写入。';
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

  Future<void> apply() => _run((generation) => _commit(generation, manual: true));

  Future<void> _commit(int generation, {required bool manual}) async {
    final next = _plan;
    if (next == null) throw const SyncFailure('请先预览本机与远端的差异。');
    final tag = _etag, previous = _previous;
    discard();
    void guard() {
      _check(generation);
      if (!next.before.matches(profile)) throw staleLocal;
    }

    guard();
    final checkpoint = next.checkpoint;
    final local = checkpoint != previous ? await _encrypt(checkpoint) : null;
    guard();
    if (next.uploads) {
      final encrypted = await _encrypt(next.remoteData);
      guard();
      await (_client = _transport!()).write(encrypted, matching: tag);
    } else if (manual || next.downloads) {
      // A pull can also go stale while waiting in the dialog or encrypting
      // the checkpoint. Recheck before installing any incoming change.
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
        throw const SyncFailure('合并已完成，但本机同步基准未能保存。请检查存储并重新预览。');
      }
    }
    _check(generation);
    if (manual) _confirmed = true;
    final now = DateTime.now().toString().substring(0, 16);
    _status = '已同步 · $now';
  }

  Future<void> _install(SyncSnapshot from, SyncSnapshot to) async {
    if (!from.matches(profile)) throw staleLocal;
    _saving = true;
    try {
      to.restore(profile);
      await profile.save();
    } catch (_) {
      if (to.matches(profile)) from.restore(profile);
      throw const SyncFailure('本机保存失败。远端可能已更新，请检查存储后重新预览。');
    } finally {
      _saving = false;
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
      _status = '已撤销本机合并，远端未改动。下次同步前请核对预览。';
    });
  }

  void enableAutomatic() {
    if (!confirmed || busy || closed || !profile.remember || _plan != null) {
      throw const SyncFailure('请先手动确认一次合并。');
    }
    _periodic ??= Timer.periodic(interval, (_) => _tick());
    notifyListeners();
  }

  /// Throttle frequent playback saves instead of indefinitely debouncing them.
  void schedule() {
    if (!profile.remember) {
      lock();
      return;
    }
    if (!_saving && !canUndo) _undo = null;
    if (!automatic || _saving || closed) return;
    _scheduled ??= Timer(delay, () {
      _scheduled = null;
      _tick();
    });
  }

  Future<void> _tick() async {
    if (!automatic || busy || closed || _plan != null || !_active()) return;
    if (!profile.remember) {
      lock();
      return;
    }
    try {
      await _run((generation) async {
        await _read(generation);
        if (_plan!.needsReview) {
          pause();
          _status = '检测到冲突或删除，自动同步已暂停。请手动预览。';
          return;
        }
        await _commit(generation, manual: false);
      });
    } on SyncFailure {
      // Keep local changes. A later foreground tick reads a fresh ETag and
      // performs a new three-way merge rather than retrying a stale PUT.
      discard();
    }
  }

  /// Invalidate both timers and in-flight continuations, even during the KDF.
  void pause() {
    _periodic?.cancel();
    _periodic = null;
    _scheduled?.cancel();
    _scheduled = null;
    interrupt();
  }

  void interrupt() {
    _generation++;
    _client?.cancel();
    discard();
    if (busy) _status = '同步已中止，请重新预览以确认服务器状态。';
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
