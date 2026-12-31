import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'catalog/protection.dart';

typedef ProtectionEntry = ({ProtectionEvent event, DateTime time, int count});

final class ProtectionLog {
  ProtectionLog(String profileDirectory, {DateTime Function()? now})
    : _file = File(p.join(profileDirectory, 'protection-log.json')),
      _now = now ?? DateTime.now;

  final File _file;
  late final _disabled = File('${_file.path}.disabled');
  late final _pending = File('${_file.path}.tmp');
  final DateTime Function() _now;
  final _changes = StreamController<void>.broadcast();
  List<ProtectionEntry> _entries = [];
  bool _enabled = true;
  bool _savedEnabled = true;
  bool _readFailed = false;
  bool _loaded = false;
  bool _dirty = false;
  Timer? _batch;
  Future<void>? _writer;
  String? _error;

  Stream<void> get changes => _changes.stream;
  List<ProtectionEntry> get entries => List.unmodifiable(_entries);
  bool get enabled => _enabled;
  bool get readFailed => _readFailed;
  String? get error => _error;

  void record(ProtectionEvent event, {int count = 1}) {
    if (!_enabled || _readFailed) return;
    final now = _now();
    _expire(now);
    _add((event: event, time: now, count: count));
    _dirty = true;
    if (_writer == null) _batch ??= Timer(const Duration(milliseconds: 500), settle);
  }

  void _add(ProtectionEntry entry) {
    final index = _entries.indexWhere((row) => row.event == entry.event);
    var count = entry.count;
    if (index >= 0 && entry.time.difference(_entries[index].time).inSeconds < 60) {
      count += _entries.removeAt(index).count;
    }
    _entries.insert(0, (event: entry.event, time: entry.time, count: count));
    if (_entries.length > 100) _entries.removeLast();
  }

  void _expire(DateTime now) {
    final cutoff = now.subtract(const Duration(days: 7));
    final before = _entries.length;
    _entries.removeWhere((row) => !row.time.isAfter(cutoff) || row.time.isAfter(now));
    if (before != _entries.length) _dirty = true;
  }

  Future<void> open() async {
    if (_loaded) {
      _expire(_now());
    } else {
      _writer ??= _flush();
    }
    await settle();
  }

  Future<void> setEnabled(bool enabled) async {
    if (!_loaded) await open();
    _enabled = enabled;
    _dirty = true;
    await settle();
  }

  Future<void> clear() async {
    if (!_loaded) await open();
    _entries.clear();
    _readFailed = false;
    _dirty = true;
    await settle();
  }

  Future<void> settle() async {
    _batch?.cancel();
    _batch = null;
    if (_dirty) _writer ??= _flush();
    await _writer;
  }

  Future<void> _restore() async {
    _enabled = _savedEnabled = !await _disabled.exists();
    if (!_enabled) {
      _entries.clear();
      _dirty = false;
    }
    if (await _pending.exists()) await _pending.delete();
    if (!await _file.exists()) return;
    final rows = jsonDecode(await _file.readAsString());
    if (rows is! List || rows.length > 100) throw const FormatException();
    final events = ProtectionEvent.values.asNameMap();
    final saved = <ProtectionEntry>[];
    final now = _now();
    for (final row in rows) {
      if (row case {'event': String name, 'time': int ms, 'count': int count}
          when events.containsKey(name) && ms >= 0 && count > 0) {
        if (ms > now.millisecondsSinceEpoch) {
          _dirty = true;
          continue;
        }
        saved.add((event: events[name]!, time: DateTime.fromMillisecondsSinceEpoch(ms), count: count));
      } else {
        throw const FormatException();
      }
    }
    final pending = _entries;
    _entries = saved;
    _expire(now);
    for (final entry in pending.reversed) {
      _add(entry);
    }
  }

  Future<void> _flush() async {
    try {
      if (!_loaded) {
        try {
          await _restore();
        } on FormatException {
          _error = '本地记录格式有误，已暂停记录。清空后可恢复。';
        } on FileSystemException {
          _error = '无法读取本地记录，已暂停记录。请检查资料目录的权限。';
        }
        _loaded = true;
        if (_error != null) {
          _entries.clear();
          _readFailed = true;
          _dirty = false;
        }
      }
      while (_dirty) {
        _dirty = false;
        if (_enabled != _savedEnabled) {
          final enabled = _enabled;
          if (enabled) {
            await _disabled.delete();
          } else {
            await _disabled.create();
          }
          _savedEnabled = enabled;
        }
        if (_entries.isEmpty) {
          if (await _pending.exists()) await _pending.delete();
          if (await _file.exists()) await _file.delete();
        } else {
          final snapshot = jsonEncode([
            for (final row in _entries)
              {'event': row.event.name, 'time': row.time.millisecondsSinceEpoch, 'count': row.count},
          ]);
          await _pending.writeAsString(snapshot, flush: true);
          await _pending.rename(_file.path);
        }
        _error = null;
      }
    } on FileSystemException {
      _error = '本地防护记录或开关未能保存。请检查资料目录的权限和可用空间，防护仍然生效。';
    } finally {
      _writer = null;
      _changes.add(null);
    }
  }
}
