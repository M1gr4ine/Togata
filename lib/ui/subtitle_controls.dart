import 'package:material_ui/material_ui.dart';

import '../player/caption_project.dart';
import 'theme.dart';

typedef SubtitleChoice = ({String label, String source, bool selected, VoidCallback select});

class SubtitleControls extends StatefulWidget {
  const SubtitleControls({
    super.key,
    required this.tracks,
    required this.turnOff,
    required this.importFile,
    required this.delay,
    required this.adjustDelay,
    required this.mode,
    required this.chooseMode,
    required this.api,
    required this.chooseApi,
    this.manageApi,
    required this.translationEnabled,
    required this.setTranslationEnabled,
    required this.status,
    required this.image,
    this.export,
    this.issue = '',
  });

  final List<SubtitleChoice> tracks;
  final VoidCallback turnOff, importFile, adjustDelay, chooseApi;
  final ValueChanged<bool> setTranslationEnabled;
  final VoidCallback? manageApi, export;
  final double delay;
  final TranslationMode mode;
  final ValueChanged<TranslationMode> chooseMode;
  final String api, status, issue;
  final bool translationEnabled, image;

  @override
  State<SubtitleControls> createState() => _SubtitleControlsState();
}

class _SubtitleControlsState extends State<SubtitleControls> {
  bool expanded = false;

  @override
  Widget build(BuildContext context) {
    final selected = widget.tracks.where((track) => track.selected).firstOrNull;
    final hasTracks = widget.tracks.isNotEmpty;
    final collapse = widget.tracks.length > 3;
    final visible = collapse && !expanded
        ? [
            if (selected != null) selected,
            ...widget.tracks.where((track) => !track.selected).take(selected == null ? 2 : 1),
          ]
        : widget.tracks;
    final trackColor = context.ink.withValues(alpha: .065);
    const title = TextStyle(fontSize: 15, fontWeight: FontWeight.w600);
    final detail = TextStyle(fontSize: 12, height: 1.55, color: context.muted);
    final enabled = widget.translationEnabled;
    final description = switch (widget.mode) {
      TranslationMode.quick => '只翻译播放位置附近的对白。',
      TranslationMode.smart => '结合前后对白和影片资料，按中文语序分行，统一人名与称呼。',
      TranslationMode.full => '发送整轨字幕和影片资料，通读分句、翻译、校对后生成 SRT，费用较高。',
    };
    return Padding(
      padding: const EdgeInsets.fromLTRB(6, 0, 6, 5),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (!hasTracks)
            Material(
              color: trackColor,
              borderRadius: BorderRadius.circular(14),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                onTap: widget.importFile,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
                  child: Row(
                    children: [
                      Icon(Icons.folder_open_rounded, size: 26, color: context.accent),
                      const SizedBox(width: 13),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Text('导入字幕', style: title),
                            const SizedBox(height: 2),
                            Text('SRT  ·  VTT  ·  ASS  ·  SSA', style: detail),
                          ],
                        ),
                      ),
                      Icon(Icons.add_rounded, color: context.muted),
                    ],
                  ),
                ),
              ),
            )
          else ...[
            Row(
              children: [
                Expanded(child: Text('字幕轨  ${widget.tracks.length}', style: detail)),
                TextButton.icon(
                  onPressed: widget.importFile,
                  icon: const Icon(Icons.add_rounded, size: 18),
                  label: const Text('导入字幕'),
                  style: TextButton.styleFrom(
                    foregroundColor: context.accent,
                    padding: const EdgeInsets.symmetric(horizontal: 6),
                  ),
                ),
              ],
            ),
            for (final track in [
              ...visible,
              (label: '关闭字幕', source: '', selected: selected == null, select: widget.turnOff),
            ])
              Semantics(
                selected: track.selected,
                button: true,
                child: InkWell(
                  onTap: track.select,
                  borderRadius: BorderRadius.circular(10),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(minHeight: 46),
                    child: Row(
                      children: [
                        Icon(
                          track.source.isEmpty ? Icons.subtitles_off_outlined : Icons.subtitles_outlined,
                          size: 19,
                          color: track.selected ? context.accent : context.muted,
                        ),
                        const SizedBox(width: 11),
                        Expanded(
                          child: Text(
                            track.label,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 14,
                              fontWeight: track.selected ? FontWeight.w600 : FontWeight.w400,
                              color: track.selected ? context.accent : context.ink,
                            ),
                          ),
                        ),
                        if (track.source.isNotEmpty) ...[
                          const SizedBox(width: 8),
                          Text(track.source, style: detail),
                        ],
                        SizedBox(
                          width: 30,
                          child: track.selected
                              ? Align(
                                  alignment: Alignment.centerRight,
                                  child: Icon(Icons.check_rounded, color: context.accent, size: 19),
                                )
                              : null,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            if (collapse)
              TextButton(
                onPressed: () => setState(() => expanded = !expanded),
                child: Text(expanded ? '收起字幕轨' : '查看全部 ${widget.tracks.length} 条'),
              ),
            const Divider(height: 12),
            InkWell(
              onTap: widget.adjustDelay,
              borderRadius: BorderRadius.circular(10),
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 48),
                child: Row(
                  children: [
                    Icon(Icons.schedule_rounded, color: context.muted, size: 19),
                    const SizedBox(width: 11),
                    const Expanded(child: Text('字幕延迟', style: TextStyle(fontSize: 14))),
                    Text('${widget.delay > 0 ? '+' : ''}${widget.delay.toStringAsFixed(1)} 秒', style: detail),
                    const SizedBox(width: 8),
                    Icon(Icons.chevron_right_rounded, color: context.muted, size: 18),
                  ],
                ),
              ),
            ),
            const Divider(height: 12),
          ],
          SizedBox(height: hasTracks ? 2 : 10),
          Row(
            children: [
              InkWell(
                onTap: () => widget.setTranslationEnabled(!enabled),
                child: const Padding(
                  padding: EdgeInsets.symmetric(vertical: 12),
                  child: Text('AI 翻译', style: title),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: TextButton(
                  onPressed: widget.chooseApi,
                  style: TextButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                    foregroundColor: context.muted,
                  ),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: [
                      Flexible(
                        child: Text(
                          widget.api.isEmpty ? '选择 API' : widget.api,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      const SizedBox(width: 3),
                      const Icon(Icons.keyboard_arrow_down_rounded, size: 17),
                    ],
                  ),
                ),
              ),
              if (widget.manageApi != null)
                IconButton(
                  onPressed: widget.manageApi,
                  tooltip: '管理翻译 API',
                  icon: const Icon(Icons.settings_outlined, size: 18),
                ),
              Semantics(
                label: 'AI 翻译',
                child: Switch(
                  value: enabled,
                  activeTrackColor: context.accent,
                  activeThumbColor: context.ground,
                  onChanged: widget.setTranslationEnabled,
                ),
              ),
            ],
          ),
          Material(
            color: trackColor,
            borderRadius: BorderRadius.circular(12),
            child: Padding(
              padding: const EdgeInsets.all(4),
              child: Row(
                children: [
                  for (final option in TranslationMode.values)
                    Expanded(
                      child: Semantics(
                        selected: option == widget.mode,
                        button: true,
                        inMutuallyExclusiveGroup: true,
                        hint: option.detail,
                        child: InkWell(
                          onTap: () => widget.chooseMode(option),
                          borderRadius: BorderRadius.circular(9),
                          child: AnimatedContainer(
                            duration: const Duration(milliseconds: 150),
                            constraints: const BoxConstraints(minHeight: 40),
                            alignment: Alignment.center,
                            decoration: BoxDecoration(
                              color: option == widget.mode ? context.accent : Colors.transparent,
                              borderRadius: BorderRadius.circular(9),
                            ),
                            child: Text(
                              option.label,
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w600,
                                color: option == widget.mode ? context.ground : context.muted,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(2, 10, 2, 5),
            child: Text(widget.image ? '图片字幕无法翻译，请切换到文字轨。' : description, style: detail),
          ),
          if (enabled && selected == null && widget.status.isEmpty) Text('选好文字字幕后自动翻译。', style: detail),
          if (enabled && widget.mode != TranslationMode.full) Text('切换到精译会发送整轨字幕，费用较高。', style: detail),
          if (widget.status.isNotEmpty) Hint(widget.status),
          if (widget.issue.isNotEmpty) Hint(widget.issue, warning: true),
          if (widget.export != null)
            TextButton.icon(
              onPressed: widget.export,
              icon: Icon(
                widget.manageApi == null ? Icons.file_download_outlined : Icons.copy_outlined,
                size: 18,
              ),
              label: Text(widget.manageApi == null ? '导出精译 SRT' : '复制精译字幕路径'),
            ),
        ],
      ),
    );
  }
}
