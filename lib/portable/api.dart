import 'dart:convert';

import '../mobile/translation.dart' show MobileTranslationStore;
import '../player/translation.dart';
import 'codec.dart';

typedef _Convert = Future<String> Function(String, String);
typedef _Local = ({List<ApiProfile> profiles, String current});
typedef _Item = ({ApiProfile profile, bool renamed, bool keyOnly});
typedef ApiSummary = ({String name, String endpoint, String model, bool hasKey, bool renamed, bool keyOnly});

/// The settings view only needs summaries and a one-step operation. IDs, keys,
/// enabled states and the active profile never belong to a preview widget.
final class ApiSelection {
  ApiSelection._(this._items, this.skipped, this.capacity)
    : rows = List.unmodifiable(
        _items.map(
          (item) => (
            name: item.profile.name,
            endpoint: item.profile.endpoint,
            model: item.profile.model,
            hasKey: item.profile.key.isNotEmpty,
            renamed: item.renamed,
            keyOnly: item.keyOnly,
          ),
        ),
      );

  final List<_Item> _items;
  final List<ApiSummary> rows;
  final int skipped, capacity;

  List<ApiProfile> _select(Set<int> selected) {
    if (selected.isEmpty || selected.length > capacity || selected.any((i) => i < 0 || i >= rows.length)) {
      throw const FormatException('请检查选择的配置数量。');
    }
    return [
      for (final (i, item) in _items.indexed)
        if (selected.contains(i)) item.profile,
    ];
  }
}

/// One instance per settings route. A preview is required for every write.
final class PortableApi {
  PortableApi.desktop(Vault vault, {this.seal = PortableCodec.seal, this.open = PortableCodec.open})
    : _read = (() async {
        vault.load();
        return (profiles: vault.profiles, current: vault.currentId);
      }),
      _save = vault.save;

  PortableApi.mobile(
    MobileTranslationStore store, {
    this.seal = PortableCodec.seal,
    this.open = PortableCodec.open,
  }) : _read = (() async {
         await store.load();
         return (profiles: store.profiles, current: store.currentId);
       }),
       _save = store.save;

  final Future<_Local> Function() _read;
  final Future<void> Function(List<ApiProfile>, String) _save;
  final _Convert seal, open;
  static const _kind = 'togata.translation-api';
  static const _max = MobileTranslationStore.maxProfiles;
  static const _invalid = FormatException('无法读取翻译 API 迁移文件，请检查内容和口令。');
  static const _changed = FormatException('本机配置已变动，请重新选择。');

  ApiSelection? _preview;
  _Local? _baseline;

  Future<_Local> _load() async {
    try {
      return await _read();
    } catch (_) {
      throw const FormatException('无法读取本机加密配置，请检查本机保险库。');
    }
  }

  // The transfer format only allows plain labels, model IDs and service
  // addresses. In particular, never treat a URL parameter as a credential.
  static final _unsafe = RegExp(
    r'[\x00-\x1f\x7f-\x9f\u061c\u200b-\u200f\u2028-\u202e\u2066-\u2069\ufeff\ud800-\udfff]'
    r'|(?:^|[^a-z0-9])(?:bearer\s|sk-[a-z0-9_-]{8,}|(?:api[_-]?key|token|secret|password|authorization)\s*[:=/])',
    caseSensitive: false,
    unicode: true,
  );
  static final _model = RegExp(r'^[A-Za-z0-9/:._+@-]{1,200}$');
  static final _endpoint = RegExp(
    r'^https?://(?:[A-Za-z0-9.-]+|\[[0-9a-f:]+\])(?::[0-9]{1,5})?(?:/[a-z0-9._~-]*)*$',
    caseSensitive: false,
  );

  static bool _safe(ApiProfile row, Iterable<ApiProfile> all) {
    if (row.name.trim() != row.name ||
        row.name.contains('://') ||
        !_model.hasMatch(row.model) ||
        row.model.contains('://') ||
        !_endpoint.hasMatch(row.endpoint) ||
        row.address.port < 1 ||
        row.address.port > 65535) {
      return false;
    }
    final labels = [row.name, row.endpoint, row.model];
    if (labels.any(_unsafe.hasMatch)) return false;
    for (final other in all) {
      final key = other.key.toLowerCase();
      if (key.isEmpty) continue;
      for (final label in labels) {
        final value = label.toLowerCase();
        if (value == key || key.length >= 8 && value.contains(key)) return false;
      }
    }
    return true;
  }

  Future<ApiSelection> forExport() async {
    cancel();
    final local = await _load();
    final items = [
      for (final profile in local.profiles)
        if (_safe(profile, local.profiles)) (profile: profile, renamed: false, keyOnly: false),
    ];
    _baseline = local;
    return ApiSelection._(items, local.profiles.length - items.length, _max);
  }

  Future<_Local> _unchanged() async {
    final before = _baseline?.profiles;
    final current = await _load();
    if (before == null || current.profiles.length != before.length) throw _changed;
    // A legacy single-profile Vault assigns a fresh ID each time it loads.
    for (final (index, row) in before.indexed) {
      final now = current.profiles[index];
      if (row.name != now.name ||
          row.endpoint != now.endpoint ||
          row.model != now.model ||
          row.key != now.key)
        throw _changed;
    }
    return current;
  }

  Future<String> export(
    ApiSelection selection,
    Set<int> indexes,
    String passphrase, {
    bool includeKeys = false,
  }) async {
    final profiles = selection._select(indexes);
    if (!PortableCodec.validPassphrase(passphrase)) throw const FormatException('请检查迁移口令。');
    final live = await _unchanged();
    if (!profiles.every(
      (profile) => _baseline!.profiles.contains(profile) && _safe(profile, live.profiles),
    )) {
      throw _changed;
    }
    try {
      final result = await seal(
        jsonEncode({
          'kind': _kind,
          'version': 1,
          'profiles': [
            for (final p in profiles)
              {
                'name': p.name,
                'endpoint': p.endpoint,
                'model': p.model,
                if (includeKeys && p.key.isNotEmpty) 'key': p.key,
              },
          ],
        }),
        passphrase,
      );
      if (PortableCodec.isEnvelope(result)) return result;
    } catch (_) {
      // Never expose a native error, a serializer failure or unsealed data.
    }
    throw const FormatException('无法加密配置，未导出。');
  }

  static List<ApiProfile> _decode(String plain) {
    if (plain.length > 256 * 1024) throw _invalid;
    final data = jsonDecode(plain);
    if (data is! Map<String, dynamic> ||
        data.length != 3 ||
        data['kind'] != _kind ||
        data['version'] is! int ||
        data['version'] != 1)
      throw _invalid;
    final list = data['profiles'];
    if (list is! List || list.isEmpty || list.length > _max) throw _invalid;
    final names = <String>{};
    final items = <ApiProfile>[];
    for (final row in list) {
      if (row is! Map<String, dynamic> ||
          row.keys.any((k) => !const {'name', 'endpoint', 'model', 'key'}.contains(k)) ||
          (row.containsKey('key') && (row['key'] is! String || row['key'] == '')))
        throw _invalid;
      final profile = ApiProfile(
        name: row['name'] as String,
        endpoint: row['endpoint'] as String,
        model: row['model'] as String,
        key: row['key'] as String? ?? '',
      );
      if (!names.add(profile.name.toLowerCase())) throw _invalid;
      items.add(profile);
    }
    if (!items.every((p) => _safe(p, items))) throw _invalid;
    return items;
  }

  Future<ApiSelection> preview(String envelope, String passphrase) async {
    cancel();
    if (envelope.length > 512 * 1024 ||
        !PortableCodec.isEnvelope(envelope) ||
        !PortableCodec.validPassphrase(passphrase))
      throw _invalid;
    final List<ApiProfile> incoming;
    try {
      incoming = _decode(await open(envelope, passphrase));
    } catch (_) {
      throw _invalid;
    }
    final local = await _load();
    final names = {for (final p in local.profiles) p.name.toLowerCase(): p};
    final items = <_Item>[];
    for (final p in incoming) {
      if (!_safe(p, local.profiles)) throw _invalid;
      var name = p.name;
      var index = 1;
      var keyOnly = false;
      while (true) {
        final existing = names[name.toLowerCase()];
        if (existing == null) break;
        if (existing.address == p.address && existing.model == p.model) {
          if (p.key.isEmpty || p.key == existing.key) break;
          keyOnly = true;
        }
        final suffix = ' (${++index})';
        name = String.fromCharCodes(p.name.runes.take(120 - suffix.length));
        while (name.length + suffix.length > 120) {
          name = String.fromCharCodes(name.runes.take(name.runes.length - 1));
        }
        name = '${name.trimRight()}$suffix';
      }
      if (names.containsKey(name.toLowerCase())) continue;
      final profile = name == p.name
          ? p
          : ApiProfile(name: name, endpoint: p.endpoint, model: p.model, key: p.key);
      names[name.toLowerCase()] = profile;
      items.add((profile: profile, renamed: name != p.name, keyOnly: keyOnly));
    }
    _baseline = local;
    return _preview = ApiSelection._(items, incoming.length - items.length, _max - local.profiles.length);
  }

  Future<void> confirm(ApiSelection preview, Set<int> indexes, {bool includeKeys = false}) async {
    if (!identical(_preview, preview)) throw _changed;
    final selected = preview._select(indexes);
    if (!includeKeys && indexes.any((i) => preview.rows[i].keyOnly)) {
      throw const FormatException('不带密钥时该配置与本机相同，请取消勾选。');
    }
    _preview = null;
    final current = await _unchanged();
    try {
      await _save([
        ...current.profiles,
        for (final p in selected)
          ApiProfile(name: p.name, endpoint: p.endpoint, model: p.model, key: includeKeys ? p.key : ''),
      ], current.current);
    } catch (_) {
      throw const FormatException('无法将配置加密保存到本机，请检查保险库和剩余空间。');
    } finally {
      cancel();
    }
  }

  void cancel() {
    _preview = null;
    _baseline = null;
  }
}
