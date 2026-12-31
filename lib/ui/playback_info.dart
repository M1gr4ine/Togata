import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../catalog/catalog.dart';
import '../player/playback_diagnostics.dart';
import 'theme.dart';

class PlaybackInfo extends StatefulWidget {
  const PlaybackInfo({required this.changes, required this.read, super.key});

  final Listenable changes;
  final PlaybackDiagnostics Function() read;

  @override
  State<PlaybackInfo> createState() => _PlaybackInfoState();
}

class _PlaybackInfoState extends State<PlaybackInfo> {
  late PlaybackDiagnostics data;
  Timer? _pending;
  int _newDrops = 0;

  @override
  void initState() {
    super.initState();
    data = widget.read();
    widget.changes.addListener(_changed);
  }

  void _changed() {
    // Coalesce the engine's 100 ms ticks, including the final event on failure.
    _pending ??= Timer(const Duration(milliseconds: 500), () {
      _pending = null;
      final next = widget.read();
      final comparable =
          data.source == next.source &&
          data.advancing &&
          next.advancing &&
          data.state.droppedKnown &&
          next.state.droppedKnown &&
          next.state.position > data.state.position;
      setState(() {
        _newDrops = comparable ? next.state.dropped - data.state.dropped : 0;
        data = next;
      });
    });
  }

  @override
  void dispose() {
    widget.changes.removeListener(_changed);
    _pending?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final s = data.state;
    final source = data.source;
    final measured = s.width > 0 && s.height > 0;
    final unknown = !data.ready && data.error.isEmpty && !data.ended && !data.suspended ? '等待读数' : '未知';
    final speed = '${s.speed.toStringAsFixed(2).replaceFirst(RegExp(r'\.?0+$'), '')}×';
    final label = source == null || data.local
        ? ''
        : playbackLabel(source.label.isEmpty ? source.provider : source.label);
    final codec = playbackLabel(s.codec);
    final decoder = switch (playbackLabel(s.decoder)) {
      '' => unknown,
      'no' => '软件解码',
      final name => '硬件解码 · $name',
    };
    final (headline, summary) = data.advice(newDrops: _newDrops);
    final groups = <String, Map<String, String>>{
      '播放与缓冲': {
        if (data.seekTo != null) '定位目标': clockText(data.seekTo!),
        '进度': data.ready || s.duration > 0
            ? '${clockText(s.position)} / ${s.duration > 0 ? clockText(s.duration) : '未知'}'
            : unknown,
        '播放倍速': speed,
        '已缓冲': s.bufferKnown && data.seekTo == null ? '${s.buffer.toStringAsFixed(1)} 秒' : unknown,
        if (s.bufferKnown && data.seekTo == null && !data.ended && data.error.isEmpty)
          '按当前倍速': '约可播 ${(s.buffer / s.speed).toStringAsFixed(1)} 秒',
        if (s.recovery > 0) '恢复目标': '${s.recovery.toStringAsFixed(1)} 秒',
      },
      '画面与解码': {
        '实测画质': measured
            ? '${s.width} × ${s.height} · ${qualityName(videoTier(s.width, s.height))}'
            : unknown,
        if (data.declaredTier > 0) '片源标称': qualityName(data.declaredTier),
        if (data.edition != null) '剪辑标注': data.edition!,
        '视频编码': codec.isEmpty ? unknown : codec,
        '解码方式': decoder,
        '封装帧率': s.fps > 0 ? '${s.fps.toStringAsFixed(2)} fps' : unknown,
        '累计丢帧': s.droppedKnown ? '${s.dropped} 帧' : unknown,
        if (playbackLabel(s.color).isNotEmpty) '色彩': s.color,
      },
      if (data.bt && !data.suspended && !data.ended)
        'BT 节点': {data.error.isEmpty ? '连接与传输' : '停止前读数': data.btDetails.isEmpty ? unknown : data.btDetails},
      if (!data.local && (source != null || data.bt))
        '网络': {
          '防护模式': data.policy.mode.label,
          data.bt ? '连接设置' : '主线路设置': data.routeSetting,
          data.bt ? '节点出口' : '实际出口': '未测量',
        },
      '片源与音轨': {
        if (data.film.isNotEmpty) '影片': data.film,
        if (data.meta.isNotEmpty) '资料': data.meta,
        if (label.isNotEmpty) '线路': label,
        if (data.sourceDetails.isNotEmpty) '片源信息': data.sourceDetails,
        if (data.audio.isNotEmpty || s.audio.isNotEmpty)
          '音轨': sentence([playbackLabel(data.audio), playbackLabel(s.audio)]),
        if (data.subtitle.isNotEmpty) '字幕': playbackLabel(data.subtitle),
        if (data.captions.isNotEmpty) '字幕状态': playbackCaptionStatus(data.captions),
      },
    };
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        final stack = width < 300 || MediaQuery.textScalerOf(context).scale(14) >= 18;
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _DiagnosticBanner(headline, summary, data.kind, data.error.isNotEmpty),
            for (final group in groups.entries.where((entry) => entry.value.isNotEmpty)) ...[
              const SizedBox(height: 16),
              Text(group.key, style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
              const Divider(height: 14),
              for (final row in group.value.entries)
                Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: _InfoRowTile(
                    row.key,
                    row.value.isEmpty ? '未知' : row.value,
                    stack || row.value.contains('\n'),
                    width,
                  ),
                ),
            ],
          ],
        );
      },
    );
  }
}

class _DiagnosticBanner extends StatelessWidget {
  const _DiagnosticBanner(this.headline, this.summary, this.source, this.error);

  final String headline, summary, source;
  final bool error;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final foreground = error ? colors.onErrorContainer : colors.onSurface;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: error ? colors.errorContainer : colors.surfaceContainerLow,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: colors.outlineVariant),
      ),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Wrap(
              spacing: 8,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Icon(
                  error ? Icons.error_outline_rounded : Icons.info_outline_rounded,
                  size: 20,
                  color: foreground,
                ),
                Text(
                  headline,
                  style: theme.textTheme.titleSmall?.copyWith(color: foreground, fontWeight: FontWeight.w600),
                ),
                _MetaBadge(label: source, foreground: foreground, borderColor: colors.outlineVariant),
              ],
            ),
            if (summary.isNotEmpty) ...[
              const SizedBox(height: 8),
              Text(
                summary,
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: error ? foreground : colors.onSurfaceVariant,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _InfoRowTile extends StatelessWidget {
  const _InfoRowTile(this.label, this.value, this.stack, this.columnWidth);

  final String label, value;
  final bool stack;
  final double columnWidth;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final heading = Text(
      label,
      style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
    );
    final content = Text(
      value,
      style: theme.textTheme.bodyMedium?.copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
    );
    if (stack) {
      return MergeSemantics(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [heading, const SizedBox(height: 3), content],
        ),
      );
    }
    final labelWidth = (columnWidth * 0.25).clamp(80.0, 110.0);
    return MergeSemantics(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(width: labelWidth, child: heading),
          const SizedBox(width: 12),
          Expanded(child: content),
        ],
      ),
    );
  }
}

class _MetaBadge extends StatelessWidget {
  const _MetaBadge({required this.label, required this.foreground, required this.borderColor});

  final String label;
  final Color foreground;
  final Color borderColor;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: borderColor),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        child: Text(label, style: theme.textTheme.labelSmall?.copyWith(color: foreground, height: 1.2)),
      ),
    );
  }
}
