import 'package:material_ui/material_ui.dart';

import '../profile.dart';
import 'merge.dart';
import 'session.dart';
import 'transport.dart';

final _sessions = Expando<_Foreground>();
final _updates = Expando<ValueNotifier<int>>();

/// Applications can refresh library caches and appearance after a pull.
ValueNotifier<int> profileSyncChanges(Profile profile) => _updates[profile] ??= ValueNotifier(0);

void scheduleProfileSync(Profile profile) {
  if (!profile.remember) {
    stopProfileSync(profile);
    return;
  }
  _sessions[profile]?.sync.schedule();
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
  _Foreground(this.sync);
  final SyncSession sync;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.detached) {
      stopProfileSync(sync.profile);
    } else if (state == AppLifecycleState.resumed) {
      sync.schedule();
    } else if (sync.busy) {
      sync.interrupt();
    }
  }
}

Future<void> showSyncSettings(BuildContext context, Profile profile) =>
    showDialog<void>(context: context, barrierDismissible: false, builder: (_) => _SyncDialog(profile));

class _SyncDialog extends StatefulWidget {
  const _SyncDialog(this.profile);
  final Profile profile;
  @override
  State<_SyncDialog> createState() => _SyncDialogState();
}

class _SyncDialogState extends State<_SyncDialog> {
  final address = TextEditingController();
  final user = TextEditingController();
  final password = TextEditingController();
  final passphrase = TextEditingController();
  final choices = <String, bool>{};
  String error = '';
  SyncSession? get sync => _sessions[widget.profile]?.sync;

  @override
  void initState() {
    super.initState();
    sync?.addListener(_refresh);
  }

  void _refresh() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    final session = sync;
    session?.removeListener(_refresh);
    if (session != null && !session.busy) session.discard();
    for (final field in [address, user, password, passphrase]) {
      field.dispose();
    }
    super.dispose();
  }

  Future<void> _run(Future<void> Function() task) async {
    setState(() => error = '');
    try {
      await task();
    } on SyncFailure catch (e) {
      if (mounted) setState(() => error = e.message);
    } catch (_) {
      if (mounted) setState(() => error = '同步未完成，请重新预览。');
    }
  }

  Future<void> _preview() async {
    final profile = widget.profile;
    if (sync == null) {
      final target = SyncTarget(address.text.trim(), user: user.text, password: password.text);
      final session = SyncSession(
        profile,
        target,
        passphrase.text,
        active: () => WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed,
        onChanged: () => profileSyncChanges(profile).value++,
      );
      final link = _Foreground(session);
      _sessions[profile] = link;
      WidgetsBinding.instance.addObserver(link);
      session.addListener(_refresh);
      for (final field in [address, user, password, passphrase]) {
        field.clear();
      }
    }
    choices.clear();
    await sync!.preview();
  }

  void _lock() {
    sync?.removeListener(_refresh);
    stopProfileSync(widget.profile);
    setState(() => error = '');
  }

  Widget _field(TextEditingController controller, String label, {bool secret = false}) => Padding(
    padding: const EdgeInsets.only(top: 12),
    child: TextField(
      controller: controller,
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

  List<Widget> _setup() => [
    _description('默认关闭。使用自己的 HTTPS WebDAV 文件，需支持强 ETag 和条件写入。各设备使用相同的文件地址和同步口令。'),
    _field(address, 'HTTPS 文件地址（含文件名）'),
    _field(user, '用户名（可选）'),
    _field(password, '服务器应用密码（可选）', secret: true),
    _field(passphrase, '独立同步口令（至少 8 个字符）', secret: true),
    _description('点预览只读取文件。确认后，先在本机加密，再写入服务器。地址、账号和口令只在本次解锁期间保留，丢失口令无法恢复文件。'),
    if (!widget.profile.remember) _description('记住观看进度已关闭，启用后才能同步。'),
  ];

  List<Widget> _connected(SyncSession session) => [
    Text(session.host, style: const TextStyle(fontWeight: FontWeight.bold)),
    _description(session.status),
    if (session.busy) const LinearProgressIndicator(),
    if (session.confirmed) ...[
      SwitchListTile(
        contentPadding: EdgeInsets.zero,
        title: const Text('本次解锁期间自动同步'),
        value: session.automatic,
        onChanged: session.automatic
            ? (_) => session.pause()
            : session.busy || session.plan != null
            ? null
            : (_) => _run(() async => session.enableAutomatic()),
      ),
      _description('仅在前台运行。资料保存后约 12 秒同步，每 3 分钟检查一次。遇到冲突或删除会暂停，离线时保留本机修改。'),
    ],
    if (session.plan case final plan?) ..._details(session, plan),
    if (session.canUndo && session.plan == null) ...[
      _description('可撤销上一次对本机的合并。撤销将关闭自动同步，远端文件保持原样。'),
      Align(
        alignment: Alignment.centerLeft,
        child: TextButton(
          onPressed: session.busy ? null : () => _run(session.undo),
          child: const Text('撤销上次本机合并'),
        ),
      ),
    ],
    Align(
      alignment: Alignment.centerLeft,
      child: TextButton(onPressed: _lock, child: const Text('停止并清除本次解锁信息')),
    ),
  ];

  List<Widget> _details(SyncSession session, SyncPlan plan) {
    final rows = [...plan.changes.where((c) => c.conflict), ...plan.changes.where((c) => !c.conflict)];
    final up = rows.where((c) => c.upload).length;
    final down = rows.where((c) => c.download).length;
    final deleted = rows.where((c) => c.deletion).length;
    final conflicts = rows.where((c) => c.conflict).length;
    return [
      const Divider(),
      Text(plan.creating ? '将新建加密文件' : '合并预览', style: Theme.of(context).textTheme.titleMedium),
      _description('本机改动 $down 项，远端改动 $up 项。含删除 $deleted 项、冲突 $conflicts 项。跳过本机专属记录 ${plan.skipped} 项。'),
      if (plan.hidden > 0) _description('本机优先保留专属记录，另有 ${plan.hidden} 条进度仅保留在远端。'),
      if (deleted > 0) _description('删除会同步到其他设备。进度最多保留最近 300 条，超过时移除较早的共享记录。'),
      if (conflicts > 0) _description('请逐项选择保留哪一端。两端都播放过时，默认选择最近一次播放。'),
      if (rows.isNotEmpty)
        SizedBox(
          height: 220,
          child: ListView.separated(
            primary: false,
            itemCount: rows.length,
            separatorBuilder: (_, _) => const Divider(),
            itemBuilder: (_, i) {
              final row = rows[i];
              return Column(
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
                                : (_) => _run(() async {
                                    choices[row.key] = local;
                                    session.choose(choices);
                                  }),
                          ),
                      ],
                    )
                  else
                    _description(
                      row.deletion
                          ? row.upload && row.download
                                ? '移除两端的较早记录'
                                : row.upload
                                ? '从远端移除'
                                : '从本机移除'
                          : row.upload
                          ? '写入远端'
                          : '写入本机',
                    ),
                ],
              );
            },
          ),
        ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final session = sync;
    final busy = session?.busy ?? false;
    return PopScope(
      canPop: !busy,
      child: Dialog(
        insetPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 16),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 540, maxHeight: 720),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(22, 18, 22, 12),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text('跨设备同步', style: Theme.of(context).textTheme.titleLarge),
                const SizedBox(height: 8),
                Flexible(
                  child: SingleChildScrollView(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        _description('共享想看、观看进度、外观、首选画质和自动选择字幕。个人影片、播放链接、片源、搜索、API 和密钥留在本机。'),
                        if (session == null) ..._setup() else ..._connected(session),
                        if (error.isNotEmpty && error != session?.status)
                          Text(error, style: TextStyle(color: Theme.of(context).colorScheme.error)),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 10),
                Wrap(
                  alignment: WrapAlignment.end,
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    if (busy)
                      TextButton(onPressed: session!.pause, child: const Text('停止同步'))
                    else ...[
                      TextButton(onPressed: () => Navigator.pop(context), child: const Text('关闭')),
                      if (session?.plan != null)
                        TextButton(onPressed: () => _run(_preview), child: const Text('刷新预览')),
                      FilledButton(
                        onPressed: !widget.profile.remember
                            ? null
                            : session?.plan != null
                            ? () => _run(session!.apply)
                            : () => _run(_preview),
                        child: Text(session?.plan != null ? '确认同步' : '预览同步'),
                      ),
                    ],
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
