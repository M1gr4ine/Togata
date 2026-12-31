import 'package:material_ui/material_ui.dart';

import '../catalog/protection.dart';
import '../catalog/source_blocklist.dart';
import 'settings_ui.dart';

class SourceBlocklistSection extends StatefulWidget {
  const SourceBlocklistSection({
    super.key,
    required this.value,
    required this.onCheck,
    required this.onAutoUpdate,
    this.pendingChanges = false,
  });

  final SourceBlocklist value;
  final Future<void> Function() onCheck;
  final Future<void> Function(bool enabled) onAutoUpdate;
  final bool pendingChanges;

  @override
  State<SourceBlocklistSection> createState() => _SourceBlocklistSectionState();
}

class _SourceBlocklistSectionState extends State<SourceBlocklistSection> {
  bool _isChecking = false;
  bool _isUpdatingAuto = false;
  String? _localError;

  bool get _isBusy => _isChecking || _isUpdatingAuto;

  @override
  void didUpdateWidget(covariant SourceBlocklistSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.value != widget.value) _localError = null;
  }

  Future<void> _run({bool? autoUpdate}) async {
    if (_isBusy) return;
    setState(() {
      _isChecking = autoUpdate == null;
      _isUpdatingAuto = autoUpdate != null;
      _localError = null;
    });
    try {
      if (autoUpdate == null) {
        await widget.onCheck();
      } else {
        await widget.onAutoUpdate(autoUpdate);
      }
    } catch (e) {
      _localError = switch (e) {
        NetworkInUse() => '请先停止网络播放和下载，再检查规则。',
        StateError() => '网络设置正在变更，请稍后重试。',
        _ => '无法保存规则设置，请检查可用空间后重试。',
      };
    } finally {
      if (mounted) {
        setState(() {
          _isChecking = false;
          _isUpdatingAuto = false;
        });
      }
    }
  }

  String _formatLocalTime(DateTime time) {
    final local = time.toLocal();
    String twoDigits(int n) => n.toString().padLeft(2, '0');
    return '${local.year}-${twoDigits(local.month)}-${twoDigits(local.day)} '
        '${twoDigits(local.hour)}:${twoDigits(local.minute)}';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final textTheme = theme.textTheme;
    final value = widget.value;
    final checked = value.checkedAt;
    final activeError = _localError ?? value.error;

    return SettingsGroup(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Wrap(
                spacing: 12,
                runSpacing: 6,
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text('来源拦截规则', style: textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600)),
                  Text('v${value.version} · ${value.blocked.length} 条', style: textTheme.bodyMedium),
                ],
              ),
              const SizedBox(height: 6),
              Text(
                '所有模式都在本机拦截风险域名。仅下载官方清单，不上传域名和观看记录。',
                style: textTheme.bodySmall?.copyWith(color: colorScheme.onSurfaceVariant),
              ),
              if (value.pending case final next?) Text('已获取 v${next.version}。重启后生效，也可停止播放和下载后立即应用。'),
              if (activeError != null && !_isChecking)
                Semantics(
                  liveRegion: true,
                  child: Container(
                    margin: const EdgeInsets.symmetric(vertical: 8),
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: colorScheme.errorContainer,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Icon(Icons.error_outline, size: 18, color: colorScheme.onErrorContainer),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            '$activeError 当前规则继续生效。',
                            style: textTheme.bodySmall?.copyWith(color: colorScheme.onErrorContainer),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              Wrap(
                spacing: 12,
                runSpacing: 6,
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(
                    checked == null ? '使用内置规则，尚未检查成功' : '上次检查成功 ${_formatLocalTime(checked)}',
                    style: textTheme.bodySmall?.copyWith(color: colorScheme.onSurfaceVariant),
                  ),
                  TextButton.icon(
                    onPressed: _isBusy || widget.pendingChanges ? null : _run,
                    icon: _isChecking
                        ? const SizedBox.square(
                            dimension: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : Icon(activeError != null ? Icons.refresh : Icons.sync, size: 18),
                    label: Text(
                      _isChecking
                          ? '正在检查…'
                          : value.pending != null
                          ? '立即应用'
                          : activeError != null
                          ? '重试检查'
                          : '立即检查',
                    ),
                  ),
                ],
              ),
              if (widget.pendingChanges)
                Text(
                  '请先保存线路规则，再使用新出口检查。',
                  style: textTheme.bodySmall?.copyWith(color: colorScheme.onSurfaceVariant),
                ),
            ],
          ),
        ),
        SettingsSwitch(
          '自动检查规则更新',
          value: value.autoUpdate,
          onChanged: _isBusy ? null : (enabled) => _run(autoUpdate: enabled),
          detail: _isUpdatingAuto ? '正在保存设置…' : '启动时检查，间隔至少 24 小时。关闭后保留现有规则。',
        ),
      ],
    );
  }
}
