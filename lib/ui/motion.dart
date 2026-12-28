part of 'studio.dart';

const _travelTime = Duration(milliseconds: 295);
const _travel = Cubic(.20, .74, .22, 1);
const _railStep = 54.0;
const _dotSize = 6.0;
const _tabGap = 6.0;

class _TabMotion {
  _TabMotion(TickerProvider vsync, this.axis)
    : clock = AnimationController(vsync: vsync, duration: _travelTime, value: 1);

  final Axis axis;
  final AnimationController clock;
  int index = 0;
  double _from = 0, _startStretch = 0, _peak = 0, _direction = 0;

  double get _remaining => 1 - _travel.transform(clock.value);
  double get center => index + (_from - index) * _remaining;
  double get shift => -_direction * _remaining;

  double get stretch {
    const crest = 78 / 295;
    final t = clock.value;
    if (t < crest) {
      return _startStretch + (_peak - _startStretch) * const Cubic(.24, .58, .35, 1).transform(t / crest);
    }
    return _peak * (1 - const Cubic(.28, 0, .25, 1).transform((t - crest) / (1 - crest)));
  }

  void select(int next, {required double step, required bool animate}) {
    if (!animate) {
      index = next;
      clock.value = 1;
      return;
    }
    if (next == index) return;
    // Reverse from what is on screen, even on a first → fourth → third jump.
    _from = center;
    _startStretch = stretch;
    final delta = (next - _from) * step;
    _direction = delta.abs() < .5 ? (next - index).sign.toDouble() : delta.sign;
    final limit = axis == Axis.vertical ? _dotSize * 1.4 : 24.0;
    _peak = math.max(_startStretch, math.min(limit, delta.abs() * .235));
    index = next;
    clock.forward(from: 0);
  }

  Rect tabRect(Size size) {
    final width = (size.width - _tabGap) / 2;
    return Rect.fromCenter(
      center: Offset(width / 2 + center * (width + _tabGap), size.height / 2),
      width: width + stretch,
      height: size.height,
    );
  }

  // Reveal the inverse lettering exactly where the moving pill crosses a
  // glyph. Animating the two label colors independently loses contrast midway.
  Widget _labels(BuildContext context, Widget buttons) {
    final normal = context.muted, selected = context.ground;
    return AnimatedBuilder(
      animation: clock,
      child: buttons,
      builder: (context, child) => ShaderMask(
        blendMode: BlendMode.srcIn,
        shaderCallback: (bounds) {
          final tab = tabRect(bounds.size);
          final left = (tab.left / bounds.width).clamp(0.0, 1.0);
          final right = (tab.right / bounds.width).clamp(0.0, 1.0);
          return LinearGradient(
            colors: [normal, selected, selected, normal],
            stops: [left, left, right, right],
          ).createShader(bounds);
        },
        child: child,
      ),
    );
  }

  Widget track(BuildContext context, Widget buttons) => Stack(
    children: [
      Positioned.fill(
        child: RepaintBoundary(
          child: CustomPaint(key: ValueKey(axis), painter: _TabMarker(this, context.ink, context.accent)),
        ),
      ),
      axis == Axis.vertical ? buttons : _labels(context, buttons),
    ],
  );
}

class _TabMarker extends CustomPainter {
  _TabMarker(this.motion, this.ink, this.accent) : super(repaint: motion.clock);
  final _TabMotion motion;
  final Color ink, accent;

  @override
  void paint(Canvas canvas, Size size) {
    final vertical = motion.axis == Axis.vertical;
    final rect = vertical
        ? Rect.fromCenter(
            center: Offset(15, (motion.center + .5) * _railStep),
            width: _dotSize,
            height: _dotSize + motion.stretch,
          )
        : motion.tabRect(size);
    final marker = RRect.fromRectAndRadius(rect, Radius.circular(vertical ? 3 : 6));
    canvas.drawRRect(marker, Paint()..color = vertical ? accent : ink);
    if (!vertical && motion.clock.value == 1) {
      canvas.drawRRect(
        marker.deflate(.5),
        Paint()
          ..color = accent
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1,
      );
    }
  }

  @override
  bool shouldRepaint(_TabMarker old) => old.ink != ink || old.accent != accent || old.motion != motion;
}

extension _BrowseMotion on StudioState {
  bool get _showLibraryTabs => browsing || searching && previous.lastOrNull == PageMode.library;
  double get _tabWidth => 34 + 4 * MediaQuery.textScalerOf(context).scale(17);

  void _animateSwitch(bool hadTabs) {
    final slot = switch (mode) {
      PageMode.home => 0,
      PageMode.library || PageMode.bt || PageMode.search => 1,
      PageMode.saved => 2,
      PageMode.history || PageMode.frames => 3,
    };
    final animate = !MediaQuery.disableAnimationsOf(context) && !MediaQuery.reduceMotionOf(context);
    _railMotion.select(slot, step: _railStep, animate: animate);
    _libraryMotion.select(
      inBt ? 1 : 0,
      step: _tabWidth + _tabGap,
      animate: animate && hadTabs && _showLibraryTabs,
    );
  }

  // Only the transform ticks. The poster grid, filters and hero keep their
  // own paint layers; no second copy of a live scrollable during a switch.
  Widget _follow(
    Widget child, {
    double vertical = 0,
    double horizontal = 0,
    bool hero = false,
    bool page = false,
  }) {
    final x = hero ? _heroClock : _libraryMotion.clock;
    return AnimatedBuilder(
      animation: Listenable.merge([
        if (vertical != 0) _railMotion.clock,
        if (horizontal != 0) x,
        if (page) _pageClock,
      ]),
      child: RepaintBoundary(child: child),
      builder: (context, child) {
        final shift = hero ? _heroDirection * (_travel.transform(x.value) - 1) : _libraryMotion.shift;
        final turn = page ? _pageDirection * (_travel.transform(_pageClock.value) - 1) : 0;
        return Transform.translate(
          offset: Offset(horizontal * (shift + turn), vertical * _railMotion.shift),
          child: child,
        );
      },
    );
  }
}
