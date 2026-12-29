part of 'studio.dart';

const _travelTime = Duration(milliseconds: 295);
const _travel = Cubic(.20, .74, .22, 1);
const _railStep = 54.0;
const _dotSize = 6.0;

class _RailMotion {
  _RailMotion(TickerProvider vsync)
    : clock = AnimationController(vsync: vsync, duration: _travelTime, value: 1);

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
    const limit = _dotSize * 1.4;
    _peak = math.max(_startStretch, math.min(limit, delta.abs() * .235));
    index = next;
    clock.forward(from: 0);
  }

  Widget track(BuildContext context, Widget buttons) => Stack(
    children: [
      Positioned.fill(
        child: RepaintBoundary(
          child: CustomPaint(key: const ValueKey(Axis.vertical), painter: _RailMarker(this, context.accent)),
        ),
      ),
      buttons,
    ],
  );
}

class _RailMarker extends CustomPainter {
  _RailMarker(this.motion, this.accent) : super(repaint: motion.clock);
  final _RailMotion motion;
  final Color accent;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Rect.fromCenter(
      center: Offset(15, (motion.center + .5) * _railStep),
      width: _dotSize,
      height: _dotSize + motion.stretch,
    );
    canvas.drawRRect(RRect.fromRectAndRadius(rect, const Radius.circular(3)), Paint()..color = accent);
  }

  @override
  bool shouldRepaint(_RailMarker old) => old.accent != accent || old.motion != motion;
}

extension _BrowseMotion on StudioState {
  void _animateSwitch() {
    final slot = switch (mode) {
      PageMode.home => 0,
      PageMode.library || PageMode.search => 1,
      PageMode.saved => 2,
      PageMode.history || PageMode.frames => 3,
    };
    final animate = !MediaQuery.disableAnimationsOf(context) && !MediaQuery.reduceMotionOf(context);
    _railMotion.select(slot, step: _railStep, animate: animate);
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
    return AnimatedBuilder(
      animation: Listenable.merge([
        if (vertical != 0) _railMotion.clock,
        if (hero) _heroClock,
        if (page) _pageClock,
      ]),
      child: RepaintBoundary(child: child),
      builder: (context, child) {
        final shift = hero ? _heroDirection * (_travel.transform(_heroClock.value) - 1) : 0;
        final turn = page ? _pageDirection * (_travel.transform(_pageClock.value) - 1) : 0;
        return Transform.translate(
          offset: Offset(horizontal * (shift + turn), vertical * _railMotion.shift),
          child: child,
        );
      },
    );
  }
}
