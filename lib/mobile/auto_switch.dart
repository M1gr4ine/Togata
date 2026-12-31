import 'package:material_ui/material_ui.dart';

import '../ui/settings_ui.dart';
import '../ui/theme.dart';

class MobileAutoSwitchSetting extends StatelessWidget {
  const MobileAutoSwitchSetting({
    required this.value,
    required this.onChanged,
    this.strict = false,
    super.key,
  });

  final bool value, strict;
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) => SettingsSwitch(
    '自动换线',
    value: !strict && value,
    onChanged: strict ? null : onChanged,
    detail: strict ? '严格防护下请手动选择线路。' : '在线 HLS 中断时，尝试一条同剪辑、同画质的已核验线路。手选线路后本次不再自动换线。',
  );
}

class AutoSwitchNotice extends StatelessWidget {
  const AutoSwitchNotice({required this.time, super.key});

  final String time;

  @override
  Widget build(BuildContext context) => Semantics(
    liveRegion: true,
    container: true,
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Wrap(
          alignment: WrapAlignment.center,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 6,
          runSpacing: 4,
          children: [
            const Icon(Icons.swap_horiz_rounded, size: 20, color: flame),
            Text(
              '正在自动换线',
              textAlign: TextAlign.center,
              style: headline(19, color: paper),
            ),
          ],
        ),
        const SizedBox(height: 7),
        Text.rich(
          TextSpan(
            text: '已保留进度 ',
            children: [
              TextSpan(
                text: time,
                style: const TextStyle(color: flame, fontWeight: FontWeight.w600),
              ),
              const TextSpan(text: '，正在核对片长和画质。'),
            ],
          ),
          textAlign: TextAlign.center,
          style: const TextStyle(color: paper, fontSize: 13, height: 1.5),
        ),
      ],
    ),
  );
}
