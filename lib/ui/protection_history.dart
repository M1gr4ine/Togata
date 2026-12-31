import 'package:material_ui/material_ui.dart';

import '../catalog/protection.dart';
import '../protection_log.dart';
import 'settings_ui.dart';
import 'theme.dart';

Future<void> showProtectionHistory(BuildContext context, ProtectionLog log, {required bool desktop}) async {
  await log.open();
  if (!context.mounted) return;
  const title = '本地防护记录';
  Widget page(BuildContext context) {
    final body = StreamBuilder<void>(
      stream: log.changes,
      builder: (context, _) => _LocalGuardLogBody(log, desktop),
    );
    if (desktop) return Panel(title, body: body);
    return Scaffold(
      appBar: AppBar(
        title: Text(title, style: headline(22)),
        backgroundColor: context.ground,
      ),
      body: SafeArea(
        top: false,
        child: Center(
          child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 680), child: body),
        ),
      ),
    );
  }

  if (desktop) {
    await sideSheet<void>(context, page);
  } else {
    await Navigator.of(context).push<void>(MaterialPageRoute(builder: page));
  }
}

class _LocalGuardLogBody extends StatelessWidget {
  const _LocalGuardLogBody(this.log, this.desktop);

  final ProtectionLog log;
  final bool desktop;

  static String _time(DateTime time) {
    final t = time.toLocal();
    String p(int n) => n.toString().padLeft(2, '0');
    return '${t.year}-${p(t.month)}-${p(t.day)} ${p(t.hour)}:${p(t.minute)}:${p(t.second)}';
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final entries = log.entries;
    return ListView(
      padding: desktop ? const EdgeInsets.fromLTRB(30, 0, 30, 24) : const EdgeInsets.all(16),
      children: [
        SettingsGroup(
          children: [
            SettingsSwitch(
              '记录防护事件',
              value: log.enabled,
              onChanged: log.readFailed ? null : log.setEnabled,
              detail: log.enabled ? '关闭后保留已有记录，不影响防护。' : '已停止新增记录，防护仍然生效。',
            ),
          ],
        ),
        const Hint('仅在本机保存分类、时间和次数，不参与同步。保留近 7 天的记录，最多 100 条。1 分钟内的同类事件合并显示。'),
        if (log.error case final error?)
          Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(color: cs.errorContainer, borderRadius: BorderRadius.circular(10)),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(Icons.error_outline, size: 18, color: cs.onErrorContainer),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(error, style: tt.bodySmall?.copyWith(color: cs.onErrorContainer)),
                ),
              ],
            ),
          ),
        const SizedBox(height: 10),
        Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 8,
          runSpacing: 4,
          children: [
            Text('最近记录（${entries.length}/100）', style: tt.titleSmall),
            TextButton.icon(
              onPressed: entries.isNotEmpty || log.error != null ? log.clear : null,
              icon: const Icon(Icons.delete_outline, size: 18),
              label: const Text('清空记录'),
            ),
          ],
        ),
        if (entries.isEmpty && log.error == null)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 32),
            child: Column(
              children: [
                Icon(Icons.shield_outlined, size: 28, color: cs.onSurfaceVariant),
                const SizedBox(height: 8),
                Text(log.enabled ? '近 7 天暂无防护记录' : '记录已关闭', style: tt.bodyMedium),
              ],
            ),
          )
        else
          for (final entry in entries) ...[const Divider(height: 1), _row(cs, tt, entry)],
      ],
    );
  }

  Widget _row(ColorScheme cs, TextTheme tt, ProtectionEntry entry) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 10),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(switch (entry.event) {
          ProtectionEvent.unsafeAddress => '已拦截不安全的地址',
          ProtectionEvent.insecureRedirect => '已拦截不安全的连接或跳转',
          ProtectionEvent.blockedDomain => '已按规则拦截域名',
          ProtectionEvent.proxyRequired => '缺少可用代理，已停止请求',
          ProtectionEvent.btRestricted => '已限制 BT 传输',
          ProtectionEvent.networkChanged => '网络变化，已停止 BT 传输',
          ProtectionEvent.externalRestricted => '已限制外部媒体访问',
          ProtectionEvent.mediaBlocked => '已拦截媒体请求',
          ProtectionEvent.unsafeSource => '已拦截不安全的片源',
        }, style: tt.bodyMedium?.copyWith(fontWeight: FontWeight.w500)),
        const SizedBox(height: 4),
        Wrap(
          spacing: 8,
          runSpacing: 4,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text(_time(entry.time), style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant)),
            if (entry.count > 1)
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: cs.secondaryContainer,
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Text(
                  '合并 ${entry.count} 次',
                  style: tt.labelSmall?.copyWith(color: cs.onSecondaryContainer),
                ),
              )
            else
              Text('1 次', style: tt.labelSmall?.copyWith(color: cs.onSurfaceVariant)),
          ],
        ),
      ],
    ),
  );
}
