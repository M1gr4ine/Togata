import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'domain_rules.dart';

enum _Failure implements Exception {
  network('无法获取规则，请检查网络和代理设置。'),
  timeout('检查超时，请稍后重试。'),
  invalid('规则清单格式无效或超出限制。'),
  older('收到的规则版本过旧。'),
  conflict('相同版本的规则内容不一致。'),
  cache('本机规则缓存损坏，已恢复内置规则。');

  const _Failure(this.message);
  final String message;
}

final class SourceBlocklist {
  const SourceBlocklist._(
    this.version,
    this._rules, {
    this.autoUpdate = true,
    this.checkedAt,
    this.attemptedAt,
    this.pending,
    _Failure? failure,
  }) : _failure = failure;

  static const builtin = SourceBlocklist._(1, {
    'localtest.me': DomainAction.block,
    '*.localtest.me': DomainAction.block,
    'localhost.direct': DomainAction.block,
    '*.localhost.direct': DomainAction.block,
  });
  static final endpoint = Uri.https('togata-sync.togata.workers.dev', '/v1/source-blocklist');
  static const _maxResponse = 16 * 1024;

  final int version;
  final Map<String, DomainAction> _rules;
  final bool autoUpdate;
  final DateTime? checkedAt, attemptedAt;
  final SourceBlocklist? pending;
  final _Failure? _failure;
  String? get error => _failure?.message;
  List<String> get blocked => List.unmodifiable(_rules.keys);

  bool blocks(String host) => domainRuleFor(_rules, host) == DomainAction.block;

  bool due(DateTime now) {
    final last = attemptedAt;
    return autoUpdate &&
        (last == null || now.isBefore(last) || now.difference(last) >= const Duration(days: 1));
  }

  SourceBlocklist withAutoUpdate(bool enabled) => SourceBlocklist._(
    version,
    _rules,
    autoUpdate: enabled,
    checkedAt: checkedAt,
    attemptedAt: attemptedAt,
    failure: _failure,
    pending: pending?.withAutoUpdate(enabled),
  );

  // An existing stream owns its routing snapshot. Keep it in memory while saving
  // the verified replacement for the next launch or an explicit idle apply.
  SourceBlocklist stage(SourceBlocklist verified) => SourceBlocklist._(
    version,
    _rules,
    autoUpdate: autoUpdate,
    checkedAt: verified.checkedAt,
    attemptedAt: verified.attemptedAt,
    pending: verified,
  );

  // A replacement can correct false positives, but cannot lift the bundled bans
  // or lock this client out of future checks.
  SourceBlocklist _verify(Object? data, DateTime? checked) {
    if (data is! Map<String, dynamic> || data.length != 2) throw _Failure.invalid;
    final revision = data['version'], entries = data['blocked'];
    if (revision is! int ||
        revision < 1 ||
        revision > 0x7fffffff ||
        entries is! List ||
        entries.length > 128) {
      throw _Failure.invalid;
    }
    if (revision < version) throw _Failure.older;
    final rules = <String, DomainAction>{};
    var size = 0;
    for (final entry in entries) {
      if (entry is! String || normalizeDomainPattern(entry) != entry || rules.containsKey(entry)) {
        throw _Failure.invalid;
      }
      size += entry.length;
      if (size > 12 * 1024) throw _Failure.invalid;
      rules[entry] = DomainAction.block;
    }
    if (!builtin._rules.keys.every(rules.containsKey) || domainRuleFor(rules, endpoint.host) != null) {
      throw _Failure.invalid;
    }
    if (revision == version && _rules.keys.join('\n') != rules.keys.join('\n')) throw _Failure.conflict;
    return SourceBlocklist._(
      revision,
      Map.unmodifiable(rules),
      autoUpdate: autoUpdate,
      checkedAt: checked,
      attemptedAt: checked,
    );
  }

  Future<SourceBlocklist> check(Future<Uint8List> Function(Uri, int) fetch, {DateTime? now}) async {
    try {
      final bytes = await fetch(endpoint, _maxResponse);
      if (bytes.length > _maxResponse) throw _Failure.invalid;
      return _verify(jsonDecode(utf8.decode(bytes)), (now ?? DateTime.now()).toUtc());
    } on Exception catch (e) {
      // Never store transport messages, response text or URLs in the profile.
      return SourceBlocklist._(
        version,
        _rules,
        autoUpdate: autoUpdate,
        checkedAt: checkedAt,
        attemptedAt: (now ?? DateTime.now()).toUtc(),
        failure: switch (e) {
          _Failure() => e,
          FormatException() => _Failure.invalid,
          TimeoutException() => _Failure.timeout,
          _ => _Failure.network,
        },
      );
    }
  }

  Map<String, dynamic> toJson() =>
      pending?.toJson() ??
      {
        'autoUpdate': autoUpdate,
        'snapshot': {'version': version, 'blocked': blocked},
        'checkedAt': checkedAt?.toIso8601String(),
        'attemptedAt': attemptedAt?.toIso8601String(),
        if (_failure != null) 'failure': _failure.name,
      };

  factory SourceBlocklist.read(Object? data) {
    if (data == null) return builtin;
    final enabled = data is Map && data['autoUpdate'] == true;
    DateTime? time(Object? raw) {
      if (raw == null) return null;
      if (raw is! String) throw _Failure.cache;
      final value = DateTime.parse(raw);
      if (!value.isUtc || value.toIso8601String() != raw) throw _Failure.cache;
      return value;
    }

    try {
      if (data is! Map<String, dynamic> || data['autoUpdate'] is! bool) throw _Failure.cache;
      final checked = time(data['checkedAt']), attempted = time(data['attemptedAt']);
      final verified = builtin._verify(data['snapshot'], checked);
      final reason = data['failure'];
      final failure = _Failure.values.where((f) => f.name == reason).firstOrNull;
      if (failure == null && (reason != null || attempted != checked) ||
          failure != null && failure != _Failure.cache && attempted == null ||
          checked == null && verified.version != builtin.version) {
        throw _Failure.cache;
      }
      return SourceBlocklist._(
        verified.version,
        verified._rules,
        autoUpdate: enabled,
        checkedAt: checked,
        attemptedAt: attempted,
        failure: failure,
      );
    } on Exception catch (e) {
      if (e is! FormatException && e is! _Failure) rethrow;
      return SourceBlocklist._(builtin.version, builtin._rules, autoUpdate: enabled, failure: _Failure.cache);
    }
  }
}
