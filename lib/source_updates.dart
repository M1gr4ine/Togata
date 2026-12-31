import 'dart:io';

import 'package:flutter/foundation.dart';

import 'catalog/protection.dart';
import 'catalog/source_blocklist.dart';
import 'catalog/web.dart';
import 'profile.dart';

/// One coordinator per library. A network settings draft may remain open while a check finishes.
final class SourceUpdates extends ChangeNotifier {
  SourceUpdates(this.profile, this.net, {required this.busy, this.beforeChange, required this.invalidate});

  final Profile profile;
  final CatalogWeb net;
  final bool Function() busy;
  final Future<void> Function()? beforeChange;
  final VoidCallback invalidate;
  Future<void>? _checking;
  bool _closed = false;

  SourceBlocklist get value => profile.networkPolicy.blocklist;
  bool get _inUse => profile.activePlayers > 0 || busy();

  Future<void> onStartup() async {
    if (!value.due(DateTime.now()) || _inUse || profile.savingNetwork) return;
    try {
      await check();
    } on FileSystemException catch (error) {
      profile.paths.log('source rules save failed: ${error.runtimeType}');
    }
  }

  Future<void> check() => _checking ??= _check().whenComplete(() => _checking = null);

  Future<void> _check() async {
    if (_inUse || profile.savingNetwork) throw const NetworkInUse();
    final original = value;
    final next = original.pending ?? await original.check(net.fetchBlocklist);
    if (_closed || original != value) return;
    final changed = next.version != original.version;
    if (changed && !_inUse && beforeChange != null) await beforeChange!();
    if (profile.savingNetwork) await profile.settle();
    if (_closed || original != value) return;
    await _store(changed && _inUse ? original.stage(next) : next);
  }

  Future<void> setAutomatic(bool enabled) => _store(value.withAutoUpdate(enabled));

  Future<void> _store(SourceBlocklist next) async {
    final changed = next.version != value.version;
    await profile.saveNetworkSettings(
      profile.networkRules,
      profile.btNetwork,
      profile.networkPolicy,
      mediaActive: _inUse,
      blocklist: next,
    );
    if (_closed) return;
    if (changed) invalidate();
    notifyListeners();
  }

  @override
  void dispose() {
    _closed = true;
    super.dispose();
  }
}
