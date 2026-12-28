part of 'settings.dart';

extension _CloudExchange on _SyncDialogState {
  void _dropInvite() {
    invite?.close();
    invite = null;
    pairingStatus = '';
    resumeScan?.complete();
    resumeScan = null;
    if (review?.isCompleted == false) review!.complete();
    review = null;
  }

  void _cancelExchange() {
    if (sync?.busy == true) sync!.interrupt();
    _dropInvite();
    _refresh();
  }

  void _offer() {
    _dropInvite();
    if (!widget.profile.remember) return;
    final link = invite = CloudInvite.create(pair!, canJoin: newComputer);
    unawaited(_waitForPhone(link));
  }

  Future<void> _waitForPhone(CloudInvite link) async {
    final CloudPair? original;
    try {
      original = await link.waitForPhone();
      if (invite != link) return;
    } on SyncFailure catch (failure) {
      if (invite == link) {
        _dropInvite();
        error = failure.message;
        _refresh();
      }
      return;
    }
    await _run(() => _exchange(link, transferred: original));
  }

  Future<void> _manualSync() async {
    final link = invite;
    if (widget.mobile != null && link != null) return _exchange(link);
    _dropInvite();
    await _syncNow();
    if (mounted && widget.mobile == null && pair != null && sync?.plan == null) _offer();
  }

  Future<void> _exchange(CloudInvite link, {bool adding = false, CloudPair? transferred}) async {
    final desktop = widget.mobile == null;
    bool merging = false;
    void status(String message) {
      if (invite != link) throw cancelledSync;
      pairingStatus = message;
      _refresh();
    }

    Future<void> merge({bool pullOnly = false}) async {
      merging = true;
      // Android may deliver the scan before onResume, and a desktop
      // showing the QR may lose focus while the phone is working.
      if (WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
        status('请回到 Togata 窗口继续配对。');
        resumeScan = Completer<void>();
        await resumeScan!.future.timeout(
          const Duration(seconds: 60),
          onTimeout: () => throw const SyncFailure('等待窗口恢复超时，请重新扫码。'),
        );
      }
      status(pullOnly ? '正在取回手机合并后的记录…' : '正在合并观看记录…');
      if (pullOnly) {
        await sync!.pullAfterPairing();
      } else {
        await _syncNow(transferred: transferred);
      }
      if (invite != link) throw cancelledSync;
      if (sync!.plan != null) {
        final decision = review = Completer<void>();
        status('请确认变更，另一台设备正在等待。');
        await decision.future.timeout(
          const Duration(seconds: 60),
          onTimeout: () => throw const SyncFailure('等待确认超时，请重新扫码。'),
        );
        review = null;
        status('正在应用变更…');
        if (pullOnly && sync!.plan!.uploads) {
          throw const SyncFailure('电脑记录已变化，请重新扫码以同步两端。');
        }
        await _confirmPlan(pairing: true);
      }
      merging = false;
    }

    try {
      if (desktop) {
        await merge();
        status('等待手机合并记录…');
        await link.send(PairStep.ready);
        await merge(pullOnly: true);
        await link.send(PairStep.ack);
      } else {
        status('等待电脑同步记录…');
        if (adding) {
          await link.addComputer(pair!);
        } else {
          await link.send(PairStep.join);
        }
        await merge();
        status('等待电脑取回合并结果…');
        await link.send(PairStep.done);
      }
      status('电脑和手机已同步');
      link.close();
      invite = null;
    } on SyncFailure catch (failure) {
      _dropInvite();
      sync?.discard();
      if (merging || failure == cancelledSync) {
        try {
          await HttpsSyncFile(link.space.target).pair(link.id, PairStep.cancel);
        } on SyncFailure {
          throw SyncFailure('${failure.message} 未能通知另一台设备，请在两端核对同步状态。');
        }
      }
      rethrow;
    }
  }
}
