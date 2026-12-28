import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../profile.dart';
import '../update.dart';
import 'theme.dart';

/// One check per app launch. Manual checks take priority and never apply the skip list.
class StartupUpdate {
  StartupUpdate({this.request});

  final UpdateRequest? request;
  PackageUpdate? _checking;
  bool _started = false, _cancelled = false;

  void cancel() {
    _cancelled = true;
    _checking?.cancel();
  }

  Future<void> run(
    BuildContext context,
    Profile profile, {
    required FutureOr<PackageUpdate> Function() create,
    required Future<void> Function(PackageUpdate update) onUpdate,
    bool Function()? canShow,
  }) async {
    if (_started || _cancelled || !context.mounted) return;
    _started = true;
    final beta = profile.betaUpdates;
    final PackageUpdate update;
    try {
      update = await create();
      if (_cancelled || !context.mounted) return;
      _checking = update;
      final version = await update.check(includeBeta: beta, isSkipped: profile.isUpdateSkipped);
      if (version == null) return;
    } on Exception {
      // Offline launches and failed release checks must not interrupt the library.
      return;
    } finally {
      _checking = null;
    }
    if (!context.mounted ||
        _cancelled ||
        profile.betaUpdates != beta ||
        ModalRoute.of(context)?.isCurrent != true ||
        canShow?.call() == false) {
      return;
    }
    final state = WidgetsBinding.instance.lifecycleState;
    if (state != null && state != AppLifecycleState.resumed) return;

    final install = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: Text('发现新版本', style: headline(23)),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('${update.currentVersion} → ${update.version}  ·  ${readableBytes(update.downloadSize)}'),
            if (update.notes.trim().isNotEmpty) ...[
              const Divider(),
              Text(update.notes.trim(), style: const TextStyle(height: 1.6)),
            ],
            if (update is AppleUpdate) const Hint('点「更新」将打开发行页。'),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('跳过此版本')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('更新')),
        ],
      ),
    );
    if (!context.mounted || _cancelled || install == null) return;
    if (install) {
      if (profile.betaUpdates == beta && canShow?.call() != false) await onUpdate(update);
      return;
    }
    try {
      await profile.skipUpdate(update.version);
    } catch (_) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('未能保存跳过设置，下次启动可能再次提醒。')));
      }
    }
  }
}
