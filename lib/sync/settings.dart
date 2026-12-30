import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:qr/qr.dart';

import '../desktop.dart';
import '../profile.dart';
import '../ui/settings_ui.dart';
import '../ui/theme.dart' show Hint, Palette, Section, confirm, headline;
import 'merge.dart';
import 'pairing.dart';
import 'session.dart';
import 'transport.dart';

part 'cloud_panel.dart';
part 'cloud_exchange.dart';

final _sessions = Expando<_Foreground>();
final _updates = Expando<ValueNotifier<int>>();

/// Applications can refresh library caches and appearance after a pull.
ValueNotifier<int> profileSyncChanges(Profile profile) => _updates[profile] ??= ValueNotifier(0);

Future<void> syncPlayback(Profile profile) async {
  if (!profile.remember) {
    stopProfileSync(profile);
    return;
  }
  final link = _sessions[profile];
  if (link == null) return;
  await link.initialPull;
  await link.sync.syncPlayback();
}

Future<void> startProfileSync(
  Profile profile, {
  Desktop? desktop,
  required bool Function() alive,
  required void Function(String) report,
}) async {
  if (!profile.remember) return;
  try {
    final saved = await CloudPairStore(profile.paths, desktop: desktop).read();
    if (!alive() || saved == null || saved.automatic != true || _sessions[profile] != null) return;
    final pair = saved.pair;
    final link = _Foreground(profile, _Provider.cloudflare, pair.target, pair.passphrase, startup: true);
    if (WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) {
      await link.pullOnce();
    }
  } on SyncFailure catch (failure) {
    if (alive()) report(failure.message);
  }
}

/// Call before closing the profile. Does not require Flutter initialization
/// for profiles that never opened the settings panel.
void stopProfileSync(Profile profile) {
  final link = _sessions[profile];
  if (link == null) return;
  _sessions[profile] = null;
  WidgetsBinding.instance.removeObserver(link);
  link.sync.lock();
}

final class _Foreground with WidgetsBindingObserver {
  _Foreground(Profile profile, this.provider, SyncTarget target, String passphrase, {this.startup = false})
    : sync = SyncSession(
        profile,
        target,
        passphrase,
        resumeAutomatic: startup,
        active: () => WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed,
        onChanged: () => profileSyncChanges(profile).value++,
      ) {
    _sessions[profile] = this;
    WidgetsBinding.instance.addObserver(this);
  }
  final SyncSession sync;
  final _Provider provider;
  bool startup;
  Future<void>? initialPull;

  Future<void> pullOnce() {
    startup = false;
    return initialPull = sync.pullOnStartup();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.detached) {
      stopProfileSync(sync.profile);
    } else if (state == AppLifecycleState.resumed) {
      if (startup) unawaited(pullOnce());
    } else if (sync.busy) {
      sync.interrupt();
    }
  }
}

Future<void> showSyncSettings(
  BuildContext context,
  Profile profile, {
  MethodChannel? mobile,
  Desktop? desktop,
  String cloudOrigin = const String.fromEnvironment('TOGATA_SYNC_ORIGIN'),
}) {
  final screen = _SyncDialog(profile, mobile, desktop, cloudOrigin);
  if (mobile != null) {
    return Navigator.of(context).push<void>(MaterialPageRoute(builder: (_) => screen));
  }
  return showDialog<void>(context: context, barrierDismissible: false, builder: (_) => screen);
}

enum _Provider { webdav, cloudflare }

class _SyncDialog extends StatefulWidget {
  const _SyncDialog(this.profile, this.mobile, this.desktop, this.cloudOrigin);
  final Profile profile;
  final MethodChannel? mobile;
  final Desktop? desktop;
  final String cloudOrigin;
  @override
  State<_SyncDialog> createState() => _SyncDialogState();
}

class _SyncDialogState extends State<_SyncDialog> with WidgetsBindingObserver {
  final address = TextEditingController();
  final user = TextEditingController();
  final password = TextEditingController();
  final passphrase = TextEditingController();
  final pairingCode = TextEditingController();
  late final store = CloudPairStore(widget.profile.paths, desktop: widget.desktop);
  CloudPair? pair;
  bool manual = false;
  bool automatic = true;
  bool unreadable = false;
  CloudInvite? invite;
  bool newComputer = false;
  String pairingStatus = '';
  Completer<void>? resumeScan, review;
  final choices = <String, bool>{};
  _Provider? provider;
  bool pending = false;
  String error = '';
  SyncSession? get sync => _sessions[widget.profile]?.sync;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    sync?.addListener(_refresh);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      resumeScan?.complete();
      resumeScan = null;
    }
  }

  void _refresh() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _dropInvite();
    final session = sync;
    session?.removeListener(_refresh);
    if (session != null && !session.busy) session.discard();
    for (final field in [address, user, password, passphrase, pairingCode]) {
      field.dispose();
    }
    super.dispose();
  }

  Future<void> _run(Future<void> Function() task) async {
    setState(() {
      pending = true;
      error = '';
    });
    try {
      await task();
    } on SyncFailure catch (e) {
      error = e.message;
    } catch (_) {
      error = '同步未完成，请重试。';
    } finally {
      if (mounted) setState(() => pending = false);
    }
  }

  Future<void> _syncNow({CloudPair? transferred}) async {
    final profile = widget.profile;
    choices.clear();
    final current = sync;
    if (current != null) {
      if (transferred != null) throw const SyncFailure('这台电脑已在同步，请先核对当前空间。');
      final first = !current.confirmed;
      await current.syncNow();
      if (first && current.confirmed && pair != null) await _automatic(automatic);
      return;
    }
    final joining = provider == _Provider.cloudflare && (pair == null || manual);
    final space = transferred ?? (joining ? CloudPair.manual(address.text, pairingCode.text) : pair);
    if (joining && pair != null) {
      final replace = await confirm(context, '切换同步空间？', '本机将改用新配对码并与该空间合并。原空间的云端记录不变，请先保存原配对码。', '切换并同步');
      if (!replace || !mounted) return;
    }
    final session = _Foreground(
      profile,
      provider!,
      space?.target ?? SyncTarget(address.text.trim(), user: user.text, password: password.text),
      space?.passphrase ?? passphrase.text,
    ).sync;
    session.addListener(_refresh);
    if (space == null) {
      _clearFields();
      return session.syncNow();
    }
    // Keep the previous pairing and the editable draft if the new space fails.
    try {
      await session.syncNow();
      await store.save(space, automatic: automatic && session.confirmed);
      if (session.confirmed && automatic) session.enableAutomatic();
    } on SyncFailure {
      session.removeListener(_refresh);
      stopProfileSync(profile);
      rethrow;
    }
    if (mounted) {
      pair = space;
      newComputer = false;
      manual = false;
      _clearFields();
    }
  }

  Future<void> _confirmPlan({bool pairing = false}) async {
    choices.clear();
    final session = sync!;
    final first = !session.confirmed;
    await session.apply();
    if (pair != null && (first || pairing)) await _automatic(automatic);
  }

  Future<void> _automatic(bool value) async {
    final session = sync!;
    if (pair != null) await store.save(pair!, automatic: value);
    automatic = value;
    if (value) {
      session.enableAutomatic();
    } else {
      session.pause();
    }
  }

  void _clearFields() {
    for (final field in [address, user, password, passphrase, pairingCode]) {
      field.clear();
    }
  }

  void _back() {
    _dropInvite();
    FocusScope.of(context).unfocus();
    setState(() {
      _clearFields();
      pair = null;
      newComputer = false;
      manual = false;
      automatic = true;
      unreadable = false;
      provider = null;
      error = '';
    });
  }

  void _lock() {
    sync?.removeListener(_refresh);
    stopProfileSync(widget.profile);
    _back();
  }

  Future<void> _select(_Provider next) async {
    final active = _sessions[widget.profile]?.provider;
    if (active != null && active != next) {
      throw const SyncFailure('请先在当前同步方式中停止同步，再切换。');
    }
    if (next == _Provider.cloudflare) {
      try {
        final stored = await store.read();
        pair = stored?.pair;
        newComputer = stored?.automatic == null && sync == null;
        automatic = stored?.automatic ?? true;
      } on SyncFailure {
        provider = next;
        unreadable = true;
        rethrow;
      }
      if (!mounted) return;
      if (pair == null) {
        address.text = widget.cloudOrigin;
        if (widget.mobile != null) return _scan();
        if (widget.cloudOrigin.isNotEmpty) await _createSpace();
      } else if (widget.mobile == null && sync?.plan == null) {
        _offer();
      }
    }
    provider = next;
  }

  Widget _field(TextEditingController controller, String label, {bool secret = false}) => Padding(
    padding: const EdgeInsets.only(top: 12),
    child: TextField(
      controller: controller,
      enabled: !pending,
      autocorrect: false,
      enableSuggestions: false,
      enableIMEPersonalizedLearning: false,
      obscureText: secret,
      keyboardType: controller == address ? TextInputType.url : TextInputType.text,
      decoration: InputDecoration(labelText: label),
    ),
  );

  Widget _description(String value) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 5),
    child: Text(value, style: TextStyle(color: Theme.of(context).colorScheme.onSurfaceVariant, height: 1.5)),
  );

  List<Widget> _providers() {
    final mobile = widget.mobile != null;
    final active = _sessions[widget.profile]?.provider;
    Widget option(_Provider next, String label, IconData icon, String detail) {
      final onTap = pending ? null : () => _run(() => _select(next));
      return SettingsRow(label, icon: icon, value: active == next ? '使用中' : '', detail: detail, onTap: onTap);
    }

    final rows = [
      option(_Provider.webdav, 'WebDAV', Icons.dns_outlined, '手动填写网盘文件地址'),
      option(
        _Provider.cloudflare,
        'Cloudflare',
        Icons.qr_code_scanner_rounded,
        mobile ? '扫码配对或手动输入配置' : '显示配对二维码和手填配置',
      ),
    ];
    return [
      const Hint('同步想看、观看进度、外观、首选画质和字幕偏好。'),
      const Section('同步方式'),
      SettingsGroup(children: mobile ? rows.reversed.toList() : rows),
    ];
  }

  List<Widget> _webdav() => [
    const Section('连接配置'),
    _field(address, 'HTTPS WebDAV 文件地址'),
    _field(user, '用户名（可选）'),
    _field(password, '应用密码（可选）', secret: true),
    _field(passphrase, '同步口令（至少 8 个字符）', secret: true),
  ];

  List<Widget> _connected(SyncSession session) => [
    if (pair == null) Text(session.host, style: const TextStyle(fontWeight: FontWeight.bold)),
    if (session.confirmed)
      SettingsGroup(
        children: [
          SettingsSwitch(
            pair == null ? '本次解锁期间自动同步' : '自动同步',
            detail: pair == null ? '看完或退出播放时同步' : '启动时拉取，看完或退出播放时同步',
            value: session.automatic,
            onChanged: pending || session.busy || session.plan != null
                ? null
                : (value) => _run(() => _automatic(value)),
          ),
        ],
      ),
    if (session.plan case final plan?) ..._details(session, plan),
    if (session.canUndo && session.plan == null)
      Align(
        alignment: Alignment.centerLeft,
        child: TextButton(
          onPressed: pending || session.busy
              ? null
              : () => _run(() async {
                  _dropInvite();
                  if (pair != null) await store.save(pair!, automatic: false);
                  await session.undo();
                }),
          child: const Text('撤销上次本机合并'),
        ),
      ),
    Align(
      alignment: Alignment.centerLeft,
      child: TextButton(
        onPressed: pending || session.busy
            ? null
            : () => _run(() async {
                if (pair != null) await store.save(pair!, automatic: false);
                if (mounted) _lock();
              }),
        child: Text(pair == null ? '停止并清除本次解锁信息' : '停止同步并保留配对'),
      ),
    ),
  ];

  List<Widget> _details(SyncSession session, SyncPlan plan) {
    final rows = plan.changes.where((c) => c.conflict || c.deletion).toList();
    final deleted = rows.where((c) => c.deletion).length;
    final conflicts = rows.where((c) => c.conflict).length;
    final summary = [if (deleted > 0) '删除 $deleted 项', if (conflicts > 0) '冲突 $conflicts 项'].join(' · ');
    Widget changes(SyncChange row) => Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(row.name, style: const TextStyle(fontWeight: FontWeight.w600)),
        Text('本机 · ${row.local}\n远端 · ${row.remote}'),
        if (row.conflict)
          Wrap(
            spacing: 8,
            children: [
              for (final local in [true, false])
                ChoiceChip(
                  label: Text(local ? '保留本机' : '保留远端'),
                  selected: row.upload == local,
                  onSelected: session.busy
                      ? null
                      : (_) {
                          choices[row.key] = local;
                          session.choose(choices);
                        },
                ),
            ],
          )
        else
          _description(
            row.upload && row.download
                ? '移除两端的较早记录'
                : row.upload
                ? '从远端移除'
                : '从本机移除',
          ),
      ],
    );

    return [
      const Section('待确认变更'),
      Hint(summary),
      SizedBox(
        height: 220,
        child: Material(
          color: context.night ? context.ink.withValues(alpha: .06) : context.panel,
          borderRadius: BorderRadius.circular(14),
          clipBehavior: Clip.antiAlias,
          child: ListView.separated(
            primary: false,
            itemCount: rows.length,
            separatorBuilder: (_, _) => const Divider(height: 1, thickness: .5, indent: 16, endIndent: 16),
            itemBuilder: (_, i) => Padding(padding: const EdgeInsets.all(16), child: changes(rows[i])),
          ),
        ),
      ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final mobile = widget.mobile != null;
    final choosing = provider == null;
    final session = choosing ? null : sync;
    final busy = session?.busy ?? false;
    final creating = provider == _Provider.cloudflare && pair == null && !mobile && !manual;
    final title = switch (provider) {
      _Provider.webdav => 'WebDAV 同步',
      _Provider.cloudflare => 'Cloudflare 同步',
      null => '跨设备同步',
    };
    final status = [
      if (session != null) _description(session.status),
      if (pairingStatus.isNotEmpty) _description(pairingStatus),
      if (busy || mobile && pending && pairingStatus.isNotEmpty && review == null)
        const LinearProgressIndicator(),
      if (error.isNotEmpty && error != session?.status)
        Text(error, style: TextStyle(color: Theme.of(context).colorScheme.error)),
    ];
    final content = [
      if (choosing) ..._providers(),
      if (provider == _Provider.cloudflare && session?.plan == null) ...[
        const Section('同步空间'),
        ..._cloudPanel(),
      ],
      if (provider == _Provider.cloudflare && session == null && !creating && !unreadable)
        Padding(
          padding: const EdgeInsets.only(top: 12),
          child: SettingsGroup(
            children: [
              SettingsSwitch(
                '自动同步',
                detail: '启动时拉取，看完或退出播放时同步',
                value: automatic,
                onChanged: pending ? null : (value) => setState(() => automatic = value),
              ),
            ],
          ),
        ),
      if (provider == _Provider.webdav && session == null) ..._webdav(),
      if (session != null) ..._connected(session),
      if (!choosing && !widget.profile.remember) _description('需先开启「记住观看进度」才能同步。'),
    ];
    final close = TextButton(
      onPressed: pending || busy ? null : () => Navigator.pop(context),
      child: const Text('关闭'),
    );
    final back = TextButton(onPressed: pending || busy ? null : _back, child: const Text('返回'));
    final actions = [
      if (pending && invite != null && pairingStatus.isNotEmpty)
        TextButton(onPressed: _cancelExchange, child: const Text('取消配对同步'))
      else if (busy)
        TextButton(onPressed: session!.interrupt, child: const Text('取消本次同步'))
      else ...[
        if (!mobile) ...[if (!choosing) back, if (choosing || session != null) close],
        if (creating && !unreadable)
          SettingsButton('创建空间', onPressed: pending ? null : () => _run(_createSpace))
        else if (!choosing && !unreadable)
          SettingsButton(
            session?.plan != null ? '确认同步' : '立即同步',
            onPressed: pending || !widget.profile.remember
                ? null
                : session?.plan != null
                ? () => _run(_confirmPlan)
                : () => _run(_manualSync),
          ),
      ],
      if (review != null)
        SettingsButton(
          '确认同步',
          onPressed: () {
            if (review?.isCompleted == false) review!.complete();
          },
        ),
    ];

    return PopScope(
      canPop: !busy && !pending && choosing,
      onPopInvokedWithResult: (popped, _) {
        if (!popped && !busy && !pending) _back();
      },
      child: mobile
          ? Scaffold(
              key: const ValueKey('mobile-sync-settings'),
              appBar: AppBar(
                title: Text(title, style: headline(22), overflow: TextOverflow.ellipsis),
                backgroundColor: context.ground,
                surfaceTintColor: Colors.transparent,
                leadingWidth: 68,
                leading: choosing ? null : back,
                automaticallyImplyLeading: false,
                actions: [if (choosing || session != null) close],
              ),
              body: SafeArea(
                top: false,
                child: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 680),
                    child: LayoutBuilder(
                      builder: (context, constraints) {
                        final pinActions = constraints.maxHeight >= 220;
                        final controls = [
                          if (status.isNotEmpty)
                            Semantics(
                              liveRegion: true,
                              child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: status),
                            ),
                          if (status.isNotEmpty && actions.isNotEmpty) const SizedBox(height: 8),
                          ...actions,
                        ];
                        return Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Expanded(
                              child: ListView(
                                key: ValueKey(provider),
                                padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
                                children: [...content, if (!pinActions) ...controls],
                              ),
                            ),
                            if (pinActions && controls.isNotEmpty)
                              ConstrainedBox(
                                constraints: BoxConstraints(maxHeight: constraints.maxHeight * .48),
                                child: SingleChildScrollView(
                                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.stretch,
                                    children: controls,
                                  ),
                                ),
                              ),
                          ],
                        );
                      },
                    ),
                  ),
                ),
              ),
            )
          : Dialog(
              insetPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 16),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 540, maxHeight: 720),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(22, 18, 22, 12),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Text(title, style: headline(22)),
                      ...status,
                      const SizedBox(height: 8),
                      Flexible(
                        child: SingleChildScrollView(
                          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: content),
                        ),
                      ),
                      const SizedBox(height: 10),
                      Wrap(alignment: WrapAlignment.end, spacing: 8, runSpacing: 6, children: actions),
                    ],
                  ),
                ),
              ),
            ),
    );
  }
}
