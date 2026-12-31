import 'package:material_ui/material_ui.dart';

import '../catalog/network_exit.dart';
import 'settings_ui.dart';
import 'theme.dart';

class NetworkExitEditor extends StatelessWidget {
  const NetworkExitEditor({required this.proxy, required this.onChanged, super.key});
  final String? proxy;
  final ValueChanged<String?>? onChanged;

  Future<void> _edit(BuildContext context) async {
    final next = await showDialog<String>(context: context, builder: (_) => _ProxyDialog(proxy));
    if (context.mounted && next != null) onChanged!(next);
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      const Section('网络出口'),
      SettingsGroup(
        children: [
          SettingsRow(
            '固定本机 HTTP 代理',
            value: proxy ?? '按原有线路连接',
            detail: proxy == null ? '只在这台设备上使用，不修改系统设置。' : '代理不可用时停止请求，不会改用直连。',
            onTap: onChanged == null ? null : () => _edit(context),
          ),
          if (proxy != null)
            TextButton(
              onPressed: onChanged == null ? null : () => onChanged!(null),
              child: const Text('停用并恢复原有线路'),
            ),
        ],
      ),
      if (proxy != null) const Hint('固定代理期间暂停 BT 传输和外部播放。点「保存线路规则」后生效。'),
    ],
  );
}

class _ProxyDialog extends StatefulWidget {
  const _ProxyDialog(this.proxy);
  final String? proxy;

  @override
  State<_ProxyDialog> createState() => _ProxyDialogState();
}

class _ProxyDialogState extends State<_ProxyDialog> {
  late final _controller = TextEditingController(text: widget.proxy);
  String? _errorText;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _apply() {
    try {
      Navigator.pop(context, normalizeNetworkProxy(_controller.text));
    } on FormatException catch (error) {
      setState(() => _errorText = error.message);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return AlertDialog(
      scrollable: true,
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
      title: const Text('固定本机 HTTP 代理'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TextField(
            controller: _controller,
            autofocus: true,
            keyboardType: TextInputType.url,
            textInputAction: TextInputAction.done,
            autocorrect: false,
            enableSuggestions: false,
            enableIMEPersonalizedLearning: false,
            // Preserve pasted line breaks for validation.
            minLines: 1,
            maxLines: 2,
            style: theme.textTheme.bodyLarge?.copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
            decoration: InputDecoration(
              labelText: '地址和端口',
              hintText: '127.0.0.1:7890',
              errorText: _errorText,
              errorMaxLines: 10,
              border: const OutlineInputBorder(),
            ),
            onChanged: (_) {
              if (_errorText != null) setState(() => _errorText = null);
            },
            onSubmitted: (_) => _apply(),
          ),
          const SizedBox(height: 12),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(Icons.tune, size: 18, color: context.muted),
              const SizedBox(width: 8),
              Expanded(child: Text('当前草稿 · ${widget.proxy ?? '按原有线路连接'}', style: theme.textTheme.bodySmall)),
            ],
          ),
          const Hint('仅支持 127 开头的 IPv4 回环地址。请确认本机代理支持 HTTP CONNECT，无需账号或密码。'),
          const Text('保存后，目录、海报、在线播放和下载只走该代理。连接失败就停止。暂停 BT 传输和外部播放。'),
          const Hint('禁止访问的域名仍会拦截。指定系统线路的域名，系统首选代理也须与此一致。'),
        ],
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
        FilledButton(onPressed: _apply, child: const Text('应用到草稿')),
      ],
    );
  }
}
