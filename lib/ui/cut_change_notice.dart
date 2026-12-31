import 'package:material_ui/material_ui.dart';

import '../catalog/cut.dart';
import 'theme.dart';

class CutChangeNotice extends StatelessWidget {
  const CutChangeNotice({
    required this.current,
    required this.next,
    required this.currentSeconds,
    required this.nextSeconds,
    super.key,
  });

  final PlaybackCut current, next;
  final int currentSeconds, nextSeconds;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final accent = scheme.primary;
    final iconSize = MediaQuery.textScalerOf(context).scale(15).clamp(15.0, 22.0);
    final reason = current.differentEpisode(next)
        ? '两个版本标注的剧目或集数不同。'
        : current.conflicts(next)
        ? '两个版本标注的剪辑不同。'
        : '两个版本的片长或时间轴不一致。';

    Widget version(String label, PlaybackCut cut, int seconds, {bool emphasized = false}) {
      final details = [
        if (cut.episode case final ref?) '第 ${ref.season} 季第 ${ref.episode} 集',
        if (cut.edition case final edition?) edition.label,
        if (seconds > 0) clockText(seconds),
      ];
      return MergeSemantics(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                label,
                style: theme.textTheme.labelSmall?.copyWith(
                  color: emphasized ? accent : scheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                details.isEmpty ? '片长待核验' : details.join(' · '),
                style: theme.textTheme.bodyMedium?.copyWith(
                  fontWeight: emphasized ? FontWeight.w600 : FontWeight.w400,
                ),
              ),
            ],
          ),
        ),
      );
    }

    Widget impact(IconData icon, String text) => Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(icon, size: iconSize, color: accent),
        const SizedBox(width: 8),
        Expanded(child: Text(text, style: theme.textTheme.bodySmall?.copyWith(height: 1.4))),
      ],
    );

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        impact(Icons.info_outline_rounded, reason),
        const SizedBox(height: 8),
        Container(
          decoration: BoxDecoration(
            color: Color.alphaBlend(scheme.onSurface.withAlpha(12), scheme.surface),
            borderRadius: BorderRadius.circular(6),
            border: Border.all(color: scheme.outlineVariant),
          ),
          child: Column(
            children: [
              version('当前版本', current, currentSeconds),
              Divider(height: 1, color: scheme.outlineVariant),
              version('新版本', next, nextSeconds, emphasized: true),
            ],
          ),
        ),
        const SizedBox(height: 8),
        impact(Icons.replay_rounded, '切换后从头播放。'),
        const SizedBox(height: 6),
        impact(Icons.subtitles_off_outlined, '不沿用当前手选字幕，字幕延迟归零。'),
        const SizedBox(height: 10),
      ],
    );
  }
}
