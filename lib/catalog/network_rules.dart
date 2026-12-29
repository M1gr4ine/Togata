import 'package:flutter/foundation.dart' show mapEquals;

import 'web.dart';

const networkModeLabels = ['跟随系统', '自动择优', '直连'];

/// Edit a copy until Save. Preserve keys from newer profiles.
final class NetworkRuleDraft {
  NetworkRuleDraft(this._web) : values = {..._web.rules};

  final CatalogWeb _web;
  final Map<String, int> values;

  bool get changed => !mapEquals(values, _web.rules);

  int mode(String key, {String? group}) => values[key] ?? (group == null ? 0 : values['group:$group'] ?? 0);

  void select(String key, int value) {
    if (value < 0 || value > 2) throw RangeError.range(value, 0, 2);
    values[key] = value;
    if (key.startsWith('group:')) {
      for (final host in _web.groups[key.substring(6)] ?? const <String>[]) {
        values.remove(host);
      }
    }
  }

  void automatic() {
    for (final key in [for (final group in _web.groups.keys) 'group:$group', CatalogWeb.hlsRule]) {
      if (values[key] != 2) values[key] = 1;
    }
  }

  void restore() {
    for (final group in _web.groups.entries) {
      values.remove('group:${group.key}');
      for (final host in group.value) {
        values.remove(host);
      }
    }
    values.remove(CatalogWeb.hlsRule);
  }
}
