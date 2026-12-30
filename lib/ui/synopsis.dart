import 'package:material_ui/material_ui.dart';

import 'theme.dart';

class FilmSynopsis extends StatefulWidget {
  const FilmSynopsis(this.text, {required this.style, this.heading, super.key});
  final String text;
  final TextStyle style;
  final Widget? heading;

  @override
  State<FilmSynopsis> createState() => _FilmSynopsisState();
}

class _FilmSynopsisState extends State<FilmSynopsis> with AutomaticKeepAliveClientMixin {
  static const previewLines = 4;
  bool expanded = false;

  @override
  bool get wantKeepAlive => expanded;

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final text = widget.text.trim().replaceAll(RegExp(r'\n(?:[ \t\r]*\n)+'), '\n');
    if (text.isEmpty) return const SizedBox.shrink();
    final style = DefaultTextStyle.of(context).style
        .merge(widget.style)
        .copyWith(
          height: MediaQuery.maybeLineHeightScaleFactorOverrideOf(context),
          fontWeight: MediaQuery.boldTextOf(context) ? FontWeight.bold : null,
          letterSpacing: MediaQuery.maybeLetterSpacingOverrideOf(context),
          wordSpacing: MediaQuery.maybeWordSpacingOverrideOf(context),
        );
    return LayoutBuilder(
      builder: (context, bounds) {
        final layout = TextPainter(
          text: TextSpan(text: text, style: style),
          textDirection: Directionality.of(context),
          textScaler: MediaQuery.textScalerOf(context),
          locale: Localizations.localeOf(context),
        )..layout(maxWidth: bounds.maxWidth);
        final lines = layout.computeLineMetrics();
        final fullHeight = layout.height;
        layout.dispose();

        final canExpand = lines.length > previewLines + 1;
        final duration = MediaQuery.disableAnimationsOf(context)
            ? Duration.zero
            : Duration(milliseconds: expanded ? 240 : 200);

        void toggle() {
          if (expanded) {
            Scrollable.ensureVisible(
              context,
              alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtStart,
              duration: duration,
              curve: Curves.easeOut,
            );
          }
          setState(() => expanded = !expanded);
          updateKeepAlive();
        }

        Widget body = Text(text, style: style);
        if (canExpand) {
          final previewHeight = lines.take(previewLines).fold(0.0, (sum, line) => sum + line.height);
          body = TweenAnimationBuilder<double>(
            tween: Tween(end: expanded ? 1.0 : 0.0),
            duration: duration,
            curve: Curves.easeOut,
            builder: (context, progress, child) {
              if (progress == 1) return SelectionArea(child: child!);
              return InkWell(
                canRequestFocus: false,
                excludeFromSemantics: true,
                onTap: expanded ? null : toggle,
                child: ShaderMask(
                  blendMode: BlendMode.dstIn,
                  shaderCallback: (rect) => LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    stops: const [.75, 1],
                    colors: [
                      Colors.white,
                      Colors.white.withValues(alpha: .25 + .75 * progress),
                    ],
                  ).createShader(rect),
                  child: SizedBox(
                    height: previewHeight + (fullHeight - previewHeight) * progress,
                    width: double.infinity,
                    child: Text(
                      text,
                      style: style,
                      maxLines: progress == 0 ? previewLines : null,
                      overflow: TextOverflow.clip,
                    ),
                  ),
                ),
              );
            },
            child: body,
          );
        }

        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ?widget.heading,
            body,
            if (canExpand)
              Semantics(
                expanded: expanded,
                child: TextButton.icon(
                  onPressed: toggle,
                  style: TextButton.styleFrom(
                    foregroundColor: context.accent,
                    padding: const EdgeInsetsDirectional.only(end: 12),
                    minimumSize: const Size(0, 48),
                  ),
                  iconAlignment: IconAlignment.end,
                  icon: AnimatedRotation(
                    turns: expanded ? .5 : 0,
                    duration: duration,
                    curve: Curves.easeOut,
                    child: const Icon(Icons.expand_more_rounded, size: 18),
                  ),
                  label: Text(expanded ? '收起' : '展开全文', style: const TextStyle(fontWeight: FontWeight.w500)),
                ),
              ),
          ],
        );
      },
    );
  }
}
