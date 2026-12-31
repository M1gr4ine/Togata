import 'package:material_ui/material_ui.dart';

import 'theme.dart';

class SourceProtectionHint extends StatelessWidget {
  const SourceProtectionHint({this.pending = 0, super.key});

  final int pending;

  @override
  Widget build(BuildContext context) {
    final style = Theme.of(context).textTheme.bodySmall?.copyWith(color: context.muted, height: 1.4);
    final message = pending > 0
        ? '待导入 $pending 个片源，仅在本机检查了格式。勾选保存后，联网时会检查接口、海报和播放地址。'
        : '请填写不带密钥的公网 HTTPS 接口。默认跟随系统，联网时会检查接口、海报和播放地址。';
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Text(message, style: style, softWrap: true),
    );
  }
}
