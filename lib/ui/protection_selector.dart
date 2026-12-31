import 'package:material_ui/material_ui.dart';

import '../catalog/protection.dart';
import 'theme.dart';

class ProtectionSelector extends StatelessWidget {
  const ProtectionSelector({
    required this.value,
    required this.onChanged,
    this.fixedProxy = false,
    super.key,
  });

  final NetworkProtection value;
  final bool fixedProxy;
  final ValueChanged<NetworkProtection>? onChanged;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final textScaler = MediaQuery.textScalerOf(context);
    final textDirection = Directionality.of(context);
    final labelStyle = DefaultTextStyle.of(context).style.merge(textTheme.labelLarge);
    const options = NetworkProtection.values;
    final summary = switch (value) {
      NetworkProtection.basic => '跟随系统，不额外尝试直连。暂停候选预读、BT 择优和进阶连接。检测到切网后停止 BT 传输。',
      NetworkProtection.strict =>
        '片源、海报、播放和下载须经系统 HTTP 代理。系统选择直连时会拒绝连接。'
            '暂停 BT（含本机种子）、候选预读、手机自动换线和外部播放。本机视频仍可播放。',
      NetworkProtection.custom when fixedProxy => '目录、海报、普通播放、下载和规则检查只走指定的本机代理。原有线路设置已保留。',
      NetworkProtection.custom => '按下方规则连接。切换防护模式时会保留自定义设置。',
    };
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Section('网络隐私模式'),
        LayoutBuilder(
          builder: (context, constraints) {
            const padding = EdgeInsets.symmetric(horizontal: 4);
            final availableTextWidth = constraints.maxWidth / options.length - padding.horizontal;
            final horizontal = options.every((option) {
              final painter = TextPainter(
                text: TextSpan(text: option.label, style: labelStyle),
                textDirection: textDirection,
                textScaler: textScaler,
                maxLines: 1,
              )..layout();
              final fits = painter.width <= availableTextWidth;
              painter.dispose();
              return fits;
            });
            return SegmentedButton<NetworkProtection>(
              direction: horizontal ? Axis.horizontal : Axis.vertical,
              style: SegmentedButton.styleFrom(
                minimumSize: const Size(0, 48),
                padding: padding,
                textStyle: labelStyle,
                selectedBackgroundColor: context.ink,
                selectedForegroundColor: context.ground,
                side: BorderSide(color: context.line),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
              ),
              showSelectedIcon: false,
              segments: [for (final mode in options) ButtonSegment(value: mode, label: Text(mode.label))],
              selected: {value},
              onSelectionChanged: onChanged == null ? null : (selected) => onChanged!(selected.single),
            );
          },
        ),
        const SizedBox(height: 10),
        Semantics(
          container: true,
          liveRegion: true,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(summary, style: textTheme.bodyMedium?.copyWith(height: 1.4)),
              if (value == NetworkProtection.strict || fixedProxy)
                const Hint('系统 DNS 可能看到域名。应用更新、翻译和同步另行联网。', warning: true)
              else
                const Hint('跟随系统仍可能直连。BT 节点能看到出口 IP。切网保护不能替代 VPN。'),
            ],
          ),
        ),
      ],
    );
  }
}
