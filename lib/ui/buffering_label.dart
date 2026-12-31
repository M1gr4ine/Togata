import 'package:flutter/widgets.dart';

class BufferingLabel extends StatefulWidget {
  const BufferingLabel({
    required this.seconds,
    required this.style,
    this.textAlign = TextAlign.start,
    super.key,
  });

  final double seconds;
  final TextStyle style;
  final TextAlign textAlign;

  @override
  State<BufferingLabel> createState() => _BufferingLabelState();
}

class _BufferingLabelState extends State<BufferingLabel> {
  late int _shown = widget.seconds.floor();

  @override
  void didUpdateWidget(BufferingLabel oldWidget) {
    super.didUpdateWidget(oldWidget);
    // Require headroom before increasing the number, never overstate a falling buffer.
    if (widget.seconds < _shown || widget.seconds >= _shown + 1.35) {
      _shown = widget.seconds.floor();
    }
  }

  @override
  Widget build(BuildContext context) {
    final centered = widget.textAlign == TextAlign.center;
    return Text(
      _shown < 1 ? '正在缓冲' : '正在缓冲 · 可播 $_shown 秒',
      style: widget.style.copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
      textAlign: widget.textAlign,
      maxLines: centered ? 2 : 1,
      overflow: TextOverflow.ellipsis,
    );
  }
}
