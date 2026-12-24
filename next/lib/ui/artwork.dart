import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';

import '../catalog/catalog.dart';
import '../desk.dart';
import '../profile.dart';
import 'theme.dart';

class Wordmark extends CustomPainter {
  const Wordmark(this.ink);
  final Color ink;
  @override
  void paint(Canvas canvas, Size size) {
    canvas.scale(size.width / 120, size.height / 39);
    canvas.skew(-.1, 0);
    final pen = Paint()
      ..color = ink
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeWidth = 4.9;
    for (final x in [27.0, 48.0, 69.0, 106.0]) {
      canvas.drawCircle(Offset(x, 17), 8, pen);
    }
    for (final x in [9.0, 87.0]) {
      canvas.drawPath(
        Path()
          ..moveTo(x, 3.5)
          ..lineTo(x, 21)
          ..quadraticBezierTo(x, 26, x + 6, 25)
          ..moveTo(x - 5, 10)
          ..lineTo(x + 6, 10),
        pen,
      );
    }
    for (final x in [77.0, 114.0]) {
      canvas.drawLine(Offset(x, 9), Offset(x, 25), pen);
    }
    canvas.drawPath(
      Path()
        ..moveTo(56, 9.5)
        ..lineTo(56, 26)
        ..cubicTo(56, 35, 45, 37, 41, 31.5),
      pen,
    );
  }

  @override
  bool shouldRepaint(Wordmark oldDelegate) => oldDelegate.ink != ink;
}

String meta(Film film, {bool short = false}) => sentence([
  if (film.year > 0) film.year.toString(),
  if (film.durationSeconds > 0) '${(film.durationSeconds / 60).round()} 分钟',
  if (!short && film.id.startsWith('commons:') && !film.sources.any((s) => s.audioCodec.isNotEmpty)) '无声轨',
  if (!short) film.region,
  film.genres.take(short ? 1 : 3).join(' / '),
]);

String actionLabel(Viewed? view) => (view?.resume ?? 0) > 0
    ? '继续播放'
    : view?.finished == true
    ? '再看一次'
    : '立即播放';

class Artwork extends StatefulWidget {
  const Artwork(
    this.desk,
    this.film, {
    this.wide = false,
    this.size = 360,
    this.fallback = '',
    this.dissolve = false,
    super.key,
  });
  final FilmDesk desk;
  final Film film;
  final bool wide, dissolve;
  final int size;
  final String fallback;
  @override
  State<Artwork> createState() => _ArtworkState();
}

class _ArtworkState extends State<Artwork> {
  String path = '';
  FutureOr<ImageProvider>? source;
  int size = 0;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _select();
  }

  @override
  void didUpdateWidget(Artwork oldWidget) {
    super.didUpdateWidget(oldWidget);
    _select();
  }

  void _select() {
    final movie = widget.film;
    final primary = widget.wide ? movie.backdrop : movie.poster;
    final other = widget.wide ? movie.poster : movie.backdrop;
    final choice = [primary, other, widget.fallback].where((s) => s.isNotEmpty).firstOrNull ?? '';
    final width = (widget.size * MediaQuery.devicePixelRatioOf(context)).round().clamp(96, 2560);
    final desktop = widget.desk;
    final online = webUri(choice) != null;
    String next = choice;
    if (online) {
      final allowed =
          choice == widget.fallback || desktop.catalog.allowsCover(choice, enabled: desktop.enabled);
      if (!allowed || desktop.profile.selectedSites == null || desktop.paths.offlineCovers) next = '';
    }
    if (next == path && size == width) return;
    path = next;
    size = width;
    source = null;
    if (path.isEmpty) return;
    if (online) {
      ImageProvider decode(Uint8List bytes) => ResizeImage.resizeIfNeeded(width, null, MemoryImage(bytes));
      final cover = desktop.net.coverView(path, width: width);
      source = cover is Uint8List ? decode(cover) : cover.then(decode);
    } else {
      final file = File(isLocalPath(path) ? path : desktop.paths.asset(path));
      source = ResizeImage.resizeIfNeeded(width, null, FileImage(file));
    }
    if (widget.dissolve) source = _firstFrame(source!, path);
  }

  Future<ImageProvider> _firstFrame(FutureOr<ImageProvider> source, String requested) async {
    final image = await source;
    if (!mounted || requested != path) return image;
    Object? failure;
    await precacheImage(image, context, onError: (error, _) => failure = error);
    if (failure != null) throw failure!;
    return image;
  }

  Widget empty(BuildContext context) => ColoredBox(
    color: context.ink.withValues(alpha: .065),
    child: Center(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.local_movies_outlined, size: 26, color: context.muted.withValues(alpha: .44)),
            const SizedBox(height: 12),
            Flexible(
              child: Text(
                widget.film.title,
                style: headline(20, color: context.muted),
                textAlign: TextAlign.center,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
        ),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final current = source;
    if (current == null) return empty(context);
    Widget art(ImageProvider image) => Image(
      key: ValueKey(image),
      image: image,
      fit: BoxFit.cover,
      filterQuality: FilterQuality.medium,
      width: double.infinity,
      height: double.infinity,
      excludeFromSemantics: true,
      errorBuilder: (ctx, error, trace) => empty(ctx),
    );
    if (current is ImageProvider) return art(current);
    return FutureBuilder<ImageProvider>(
      key: widget.dissolve ? null : ValueKey(path),
      future: current,
      builder: (ctx, result) {
        if (!result.hasData) return empty(ctx);
        final image = art(result.requireData);
        if (!widget.dissolve || MediaQuery.disableAnimationsOf(ctx)) return image;
        return AnimatedSwitcher(
          duration: const Duration(milliseconds: 320),
          switchInCurve: Curves.easeOutCubic,
          switchOutCurve: const Threshold(0),
          child: image,
        );
      },
    );
  }
}

class Grades extends StatelessWidget {
  const Grades(this.tiers, this.selected, {this.bt = false, super.key});
  final List<int> tiers;
  final int selected;
  final bool bt;

  @override
  Widget build(BuildContext context) => Wrap(
    spacing: 3,
    runSpacing: 3,
    children: [
      for (final tier in tiers.take(5))
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
          decoration: BoxDecoration(
            color: tier == selected ? flame : const Color(0xb8171717),
            borderRadius: BorderRadius.circular(4),
          ),
          child: Text(
            qualityName(tier),
            style: TextStyle(
              fontFamily: 'Segoe UI',
              fontSize: 12,
              height: 1.25,
              fontWeight: FontWeight.w600,
              color: tier == selected ? background : Colors.white,
            ),
          ),
        ),
      if (bt)
        const DecoratedBox(
          decoration: BoxDecoration(
            color: Color(0xb8171717),
            borderRadius: BorderRadius.all(Radius.circular(4)),
          ),
          child: Padding(
            padding: EdgeInsets.symmetric(horizontal: 4, vertical: 3),
            child: Text('标称', style: TextStyle(fontSize: 11, color: Colors.white)),
          ),
        ),
    ],
  );
}

class Poster extends StatefulWidget {
  const Poster(
    this.desk,
    this.movie, {
    required this.play,
    required this.details,
    this.bt,
    this.canWarm = true,
    this.selected = 0,
    this.wide = false,
    this.remove,
    this.label = '',
    super.key,
  });
  final FilmDesk desk;
  final Film movie;
  final VoidCallback play, details;
  final VoidCallback? remove;
  final BtTitle? bt;
  final bool canWarm;
  final bool wide;
  final int selected;
  final String label;
  @override
  State<Poster> createState() => _PosterState();
}

class _PosterState extends State<Poster> {
  bool hover = false, pressed = false;
  Timer? _prepare;
  void _entered(bool value) {
    setState(() => hover = value);
    _prepare?.cancel();
    if (value && widget.bt == null && widget.canWarm) {
      _prepare = Timer(const Duration(milliseconds: 560), () {
        if (widget.canWarm) widget.desk.warm(widget.movie);
      });
    }
  }

  @override
  void dispose() {
    _prepare?.cancel();
    super.dispose();
  }

  Widget _picture(BuildContext context) {
    final reduced = MediaQuery.disableAnimationsOf(context);
    return TweenAnimationBuilder<double>(
      duration: reduced ? Duration.zero : Duration(milliseconds: hover ? 180 : 150),
      curve: Curves.easeOutCubic,
      tween: Tween(end: hover ? 1 : 0),
      child: Artwork(
        widget.desk,
        widget.movie,
        wide: widget.wide,
        size: widget.wide ? 480 : 280,
        fallback: widget.bt?.fallbackPoster ?? '',
      ),
      builder: (context, amount, child) => Stack(
        fit: StackFit.expand,
        children: [
          Transform.scale(scale: reduced ? 1 : 1 + .042 * amount, child: child),
          if (amount > 0) ...[
            ColoredBox(
              color: Colors.black.withValues(alpha: .27 * amount),
              child: Center(
                child: AnimatedScale(
                  scale: pressed && !reduced ? .91 : 1,
                  curve: Curves.easeOutCubic,
                  duration: Duration(milliseconds: pressed ? 85 : 160),
                  child: Transform.scale(
                    scale: .94 + .06 * amount,
                    child: Icon(
                      widget.bt == null ? Icons.play_circle_fill_rounded : Icons.video_library_rounded,
                      size: 43,
                      color: paper.withValues(alpha: amount),
                    ),
                  ),
                ),
              ),
            ),
            Positioned(
              right: 5,
              bottom: 7,
              child: IgnorePointer(
                ignoring: !hover,
                child: Opacity(
                  opacity: amount,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (widget.remove != null) _cornerButton('移除', Icons.close, widget.remove!),
                      _cornerButton('版本与详情', Icons.more_horiz_rounded, widget.details),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _cornerButton(String hint, IconData icon, VoidCallback onPressed) => IconButton.filled(
    onPressed: onPressed,
    tooltip: hint,
    icon: Icon(icon, size: 18),
    style: IconButton.styleFrom(backgroundColor: Colors.black54, foregroundColor: paper),
  );

  @override
  Widget build(BuildContext context) {
    final movie = widget.movie;
    final view = widget.desk.profile.last(movie);
    final grades = widget.bt?.tiers ?? widget.desk.grades(movie);
    return Semantics(
      label: movie.title,
      button: true,
      child: InkWell(
        onTap: widget.play,
        onSecondaryTap: widget.details,
        onLongPress: widget.details,
        onHover: _entered,
        onHighlightChanged: (value) => setState(() => pressed = value),
        borderRadius: BorderRadius.circular(6),
        hoverColor: Colors.transparent,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: ClipRRect(
                borderRadius: BorderRadius.circular(5),
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    _picture(context),
                    Positioned(
                      top: 8,
                      left: 8,
                      right: 8,
                      child: Grades(grades, widget.selected, bt: widget.bt != null),
                    ),
                    if (view != null && view.fraction > 0)
                      Align(
                        alignment: Alignment.bottomCenter,
                        child: LinearProgressIndicator(
                          value: view.fraction,
                          color: flame,
                          backgroundColor: Colors.white24,
                          minHeight: 3,
                        ),
                      ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 9),
            Text(
              movie.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: hover ? context.accent : context.ink,
                fontWeight: FontWeight.w600,
                fontSize: 14,
                height: 1.4,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              widget.label.isEmpty ? meta(movie, short: true) : widget.label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: context.muted, fontSize: 12, height: 1.45),
            ),
          ],
        ),
      ),
    );
  }
}
