part of 'theme.dart';

// The video is an independent Win32 child above Flutter. Report only painted
// panel bounds so libmpv can keep presenting around a menu, even with submenus.
class VideoOverlayHost extends InheritedWidget {
  const VideoOverlayHost({required this.report, required super.child, super.key});
  final void Function(Object, Rect?, double) report;

  @override
  bool updateShouldNotify(VideoOverlayHost oldWidget) => report != oldWidget.report;
}

class _VideoCover extends StatefulWidget {
  const _VideoCover({required this.child, this.radius = 6, this.visible = true});
  final Widget child;
  final double radius;
  final bool visible;

  @override
  State<_VideoCover> createState() => _VideoCoverState();
}

class _VideoCoverState extends State<_VideoCover> {
  VideoOverlayHost? host;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final next = context.dependOnInheritedWidgetOfExactType<VideoOverlayHost>();
    if (host?.report != next?.report) {
      host?.report(this, null, 0);
      if (host == null && next != null) WidgetsBinding.instance.addPostFrameCallback(_measure);
    }
    host = next;
  }

  void _measure(Duration _) {
    if (!mounted || host == null) return;
    if (!widget.visible) {
      host!.report(this, null, 0);
      WidgetsBinding.instance.addPostFrameCallback(_measure);
      return;
    }
    final box = context.findRenderObject() as RenderBox?;
    if (box != null && box.attached && box.hasSize) {
      final scale = View.of(context).devicePixelRatio;
      final rect = MatrixUtils.transformRect(box.getTransformTo(null), Offset.zero & box.size);
      if (rect.isFinite) {
        host!.report(
          this,
          Rect.fromPoints(rect.topLeft * scale, rect.bottomRight * scale),
          widget.radius * scale,
        );
      }
    }
    // This callback does not request frames. Re-measure when an ancestor
    // moves (window resize, DPI change or route animation), even at fixed size.
    WidgetsBinding.instance.addPostFrameCallback(_measure);
  }

  @override
  void dispose() {
    host?.report(this, null, 0);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

const playerBarHeight = 110.0;

enum _PanelType { center, above, below, side }

Widget _panelMotion(Animation<double> animation, _PanelType type, Widget child, {Animation<double>? next}) =>
    AnimatedBuilder(
      animation: next == null ? animation : Listenable.merge([animation, next]),
      child: child,
      builder: (context, panel) {
        // Derive opening and closing from the same value, including a dismissal
        // halfway through opening. A submenu takes the place of its parent.
        const curve = Cubic(.2, .74, .22, 1);
        final t = curve.transform(animation.value) * (1 - curve.transform(next?.value ?? 0));
        final side = type == _PanelType.side;
        final center = type == _PanelType.center;
        final sign = type == _PanelType.below ? -1.0 : 1.0;
        final visible = t > 0;
        return Offstage(
          offstage: !visible,
          child: Transform.translate(
            offset: side ? Offset(46 * (1 - t), 0) : Offset(0, sign * (center ? 8 : 7) * (1 - t)),
            child: Transform.scale(
              scale: side ? 1.0 : 1 - (center ? .045 : .024) * (1 - t),
              alignment: center ? Alignment.center : Alignment(0, sign),
              child: Opacity(
                opacity: t,
                child: _VideoCover(visible: visible, radius: side ? 0 : 6, child: panel!),
              ),
            ),
          ),
        );
      },
    );

class _PopupScope extends InheritedWidget {
  const _PopupScope(this.anchor, this.controlBar, {required super.child});
  final GlobalKey? anchor;
  final bool controlBar;

  static _PopupScope? of(BuildContext context) => context.dependOnInheritedWidgetOfExactType<_PopupScope>();

  @override
  bool updateShouldNotify(_PopupScope oldWidget) =>
      anchor != oldWidget.anchor || controlBar != oldWidget.controlBar;
}

Future<T?> centeredPanel<T>(
  BuildContext context,
  WidgetBuilder builder, {
  double width = sheetWidth,
  double maxHeight = double.infinity,
  bool hideOnPush = false,
}) => _popup<T>(context, builder, width: width, maxHeight: maxHeight, hideOnPush: hideOnPush);

Future<T?> anchoredPanel<T>(
  BuildContext context,
  WidgetBuilder builder, {
  required GlobalKey anchor,
  double width = 430,
  double maxHeight = 460,
  bool controlBar = false,
  ({GlobalKey key, VoidCallback press})? backButton,
}) => _popup<T>(
  context,
  builder,
  anchor: anchor,
  width: width,
  maxHeight: maxHeight,
  controlBar: controlBar,
  backButton: backButton,
);

Future<T?> _popup<T>(
  BuildContext context,
  WidgetBuilder builder, {
  required double width,
  required double maxHeight,
  GlobalKey? anchor,
  bool controlBar = false,
  bool hideOnPush = false,
  ({GlobalKey key, VoidCallback press})? backButton,
}) {
  FocusManager.instance.primaryFocus?.unfocus();
  return showGeneralDialog<T>(
    context: context,
    barrierDismissible: true,
    barrierLabel: '关闭弹窗',
    barrierColor: anchor == null ? Colors.black.withValues(alpha: .56) : Colors.transparent,
    transitionDuration: Duration(milliseconds: anchor == null ? 220 : 175),
    transitionBuilder: (ctx, animation, secondary, child) => child,
    pageBuilder: (ctx, animation, secondary) {
      final child = _panelMotion(
        animation,
        anchor == null
            ? _PanelType.center
            : controlBar
            ? _PanelType.above
            : _PanelType.below,
        Material(
          color: ctx.panel,
          clipBehavior: Clip.antiAlias,
          elevation: 8,
          shadowColor: Colors.black45,
          shape: RoundedRectangleBorder(
            side: BorderSide(color: ctx.line),
            borderRadius: BorderRadius.circular(6),
          ),
          child: _PopupScope(anchor, controlBar, child: Builder(builder: builder)),
        ),
        next: anchor != null || hideOnPush ? secondary : null,
      );
      if (anchor == null) {
        return Padding(
          padding: const EdgeInsets.all(16),
          child: Center(
            child: ConstrainedBox(
              constraints: BoxConstraints.tightFor(width: width).copyWith(maxHeight: maxHeight),
              child: child,
            ),
          ),
        );
      }
      final menu = _AnchoredLayout(anchor, width, maxHeight, controlBar, child);
      // The transparent dialog barrier normally consumes the first click on
      // the visible player back arrow. Keep only that button active behind
      // this menu, leaving outside taps and Escape as ordinary dismissals.
      final button = backButton?.key.currentContext?.findRenderObject();
      if (backButton == null || button is! RenderBox || !button.attached || !button.hasSize) return menu;
      return Stack(
        fit: StackFit.expand,
        children: [
          Positioned.fromRect(
            rect: button.localToGlobal(Offset.zero) & button.size,
            child: MouseRegion(
              cursor: SystemMouseCursors.click,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () {
                  if (ModalRoute.isCurrentOf(ctx) != true || backButton.key.currentContext == null) return;
                  Navigator.pop(ctx);
                  backButton.press();
                },
              ),
            ),
          ),
          menu,
        ],
      );
    },
  );
}

class _AnchoredLayout extends StatefulWidget {
  const _AnchoredLayout(this.anchor, this.width, this.maxHeight, this.controlBar, this.child);
  final GlobalKey anchor;
  final double width, maxHeight;
  final bool controlBar;
  final Widget child;

  @override
  State<_AnchoredLayout> createState() => _AnchoredLayoutState();
}

class _AnchoredLayoutState extends State<_AnchoredLayout> {
  Rect? target;

  @override
  void initState() {
    super.initState();
    target = _measure();
    WidgetsBinding.instance.addPostFrameCallback(_track);
  }

  Rect? _measure() {
    final box = widget.anchor.currentContext?.findRenderObject() as RenderBox?;
    if (box == null || !box.attached || !box.hasSize) return null;
    return box.localToGlobal(Offset.zero) & box.size;
  }

  void _track(Duration _) {
    if (!mounted) return;
    final next = _measure();
    if (next != null && next != target) setState(() => target = next);
    WidgetsBinding.instance.addPostFrameCallback(_track);
  }

  @override
  Widget build(BuildContext context) => CustomSingleChildLayout(
    delegate: _MenuPosition(target, widget.width, widget.maxHeight, widget.controlBar),
    child: widget.child,
  );
}

class _MenuPosition extends SingleChildLayoutDelegate {
  _MenuPosition(this.anchor, this.width, this.maxHeight, this.controlBar);
  final Rect? anchor;
  final double width, maxHeight;
  final bool controlBar;

  static const inset = 12.0, gap = 8.0;

  Rect _target(Size size) => anchor ?? Rect.fromLTWH(size.width / 2, size.height - playerBarHeight, 0, 0);

  (double, double) _room(Size size) {
    final target = _target(size);
    final top = controlBar ? math.min(target.top, size.height - playerBarHeight) : target.top;
    return (top - gap - inset, size.height - inset - target.bottom - gap);
  }

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) {
    final size = constraints.biggest;
    final (above, below) = _room(size);
    final w = math.min(width, math.max(0.0, size.width - 2 * inset));
    final available = controlBar ? above : math.max(above, below);
    return BoxConstraints(minWidth: w, maxWidth: w, maxHeight: math.max(0.0, math.min(maxHeight, available)));
  }

  @override
  Offset getPositionForChild(Size size, Size childSize) {
    final target = _target(size);
    final (above, below) = _room(size);
    final under = !controlBar && (below >= childSize.height || below >= above);
    final x = (target.center.dx - childSize.width / 2).clamp(
      inset,
      math.max(inset, size.width - inset - childSize.width),
    );
    final y = under ? target.bottom + gap : above + inset - childSize.height;
    return Offset(x.toDouble(), math.max(inset, y));
  }

  @override
  bool shouldRelayout(_MenuPosition oldDelegate) =>
      oldDelegate.anchor != anchor ||
      oldDelegate.width != width ||
      oldDelegate.maxHeight != maxHeight ||
      oldDelegate.controlBar != controlBar;
}
