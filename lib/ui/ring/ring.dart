import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../motion_policy.dart';
import '../tokens.dart';

/// One slice of the ring, sized by [value] relative to the other slices.
final class RingSegment {
  const RingSegment(
    this.value,
    this.color, {
    this.emphasized = false,
    this.hatched = false,
  });
  final double value;
  final Color color;
  final bool emphasized;

  /// Drawn as red diagonal stripes: this part will be erased.
  final bool hatched;
}

/// Makes the ring a control: a knob at [fraction] (0..1, clockwise from 12
/// o'clock) that drag, tap, wheel and keyboard move.
final class RingDial {
  const RingDial({
    required this.fraction,
    required this.onFraction,
    required this.semanticLabel,
    required this.semanticValue,
    this.step = 1 / 100,
    this.bigStep = 1 / 10,
    this.semanticIncreasedValue,
    this.semanticDecreasedValue,
    this.onDragStart,
    this.onDragEnd,
    this.onStep,
  });
  final double fraction;
  final ValueChanged<double> onFraction;
  final String semanticLabel;
  final String semanticValue;
  final double step;
  final double bigStep;

  /// What the value becomes after one step up/down (screen readers need
  /// both); defaults to [semanticValue].
  final String? semanticIncreasedValue;
  final String? semanticDecreasedValue;

  /// Bracket a drag of the knob: [onFraction] calls in between are a
  /// preview the owner may commit only at [onDragEnd]. Taps, the wheel and
  /// the keyboard call [onFraction] alone.
  final VoidCallback? onDragStart;
  final VoidCallback? onDragEnd;

  /// For an owner whose values do not sit at even fractions: when set, the
  /// arrow keys, PageUp/PageDown, the wheel and the screen reader's
  /// increase/decrease call this ([direction] is 1 or -1, [big] for the page
  /// keys) instead of moving [fraction] by [step]/[bigStep]. Drags and taps
  /// still call [onFraction].
  final void Function(int direction, {bool big})? onStep;
}

// Geometry in units of a 420 px ring (from the approved prototype).
const double _unit = 420;
const double _radius = 165;
const double _stroke = 50;
const double _strokeEmphasized = 62;
const double _bandInner = 110;
const double _bandOuter = 215;
const double _gap = 5;
const double _knob = 12;
const double _knobStroke = 4;
const double _corner = 9;

/// A slice of the ring as one path: radii [inner]..[outer], from angle
/// [from] to [to] (radians, clockwise from 12 o'clock), every corner rounded
/// with radius [corner] (reduced for slices too thin to fit it).
@visibleForTesting
Path roundedSlice(
  Offset centre,
  double inner,
  double outer,
  double from,
  double to,
  double corner,
) {
  Offset pt(double r, double a) =>
      centre + Offset(math.sin(a), -math.cos(a)) * r;
  final outerRect = Rect.fromCircle(center: centre, radius: outer);
  final innerRect = Rect.fromCircle(center: centre, radius: inner);
  var c = math.min(corner, (outer - inner) / 2 - .01);
  double phiOuter(double c) => math.asin(c / (outer - c));
  double phiInner(double c) => math.asin(c / (inner + c));
  while (c > .5 && to - from <= 2 * math.max(phiOuter(c), phiInner(c)) + 1e-6) {
    c *= .8;
  }
  if (c <= .5) {
    return Path()
      ..arcTo(outerRect, from - math.pi / 2, to - from, true)
      ..arcTo(innerRect, to - math.pi / 2, from - to, false)
      ..close();
  }
  final po = phiOuter(c);
  final pi = phiInner(c);
  final r = Radius.circular(c);
  final edgeOuter = math.sqrt((outer - c) * (outer - c) - c * c);
  final edgeInner = math.sqrt((inner + c) * (inner + c) - c * c);
  return Path()
    ..moveTo(pt(outer, from + po).dx, pt(outer, from + po).dy)
    ..arcTo(outerRect, from + po - math.pi / 2, (to - po) - (from + po), false)
    ..arcToPoint(pt(edgeOuter, to), radius: r)
    ..lineTo(pt(edgeInner, to).dx, pt(edgeInner, to).dy)
    ..arcToPoint(pt(inner, to - pi), radius: r)
    ..arcTo(innerRect, to - pi - math.pi / 2, (from + pi) - (to - pi), false)
    ..arcToPoint(pt(edgeInner, from), radius: r)
    ..lineTo(pt(edgeOuter, from).dx, pt(edgeOuter, from).dy)
    ..arcToPoint(pt(outer, from + po), radius: r)
    ..close();
}

/// The fraction (0..1, clockwise from 12 o'clock) under [local], or null when
/// [local] is not on the ring's band.
@visibleForTesting
double? ringFractionAt(Offset local, Size size) {
  final scale = size.shortestSide / _unit;
  final delta = local - size.center(Offset.zero);
  final distance = delta.distance;
  if (distance < _bandInner * scale || distance > _bandOuter * scale) {
    return null;
  }
  return _angleFraction(delta);
}

double _angleFraction(Offset delta) {
  var angle = math.atan2(delta.dx, -delta.dy);
  if (angle < 0) angle += 2 * math.pi;
  return angle / (2 * math.pi);
}

class RoRing extends StatefulWidget {
  const RoRing({
    super.key,
    required this.segments,
    this.center,
    this.dial,
    this.diameter = 420,
    this.onSegmentTap,
  });

  final List<RingSegment> segments;
  final Widget? center;
  final RingDial? dial;
  final double diameter;

  /// Called with the index of the (target) segment under a tap on the band.
  /// Ignored while a [dial] is set.
  final ValueChanged<int>? onSegmentTap;

  @override
  State<RoRing> createState() => _RoRingState();
}

class _Arc {
  const _Arc(this.length, this.color, this.emphasized, this.hatched);
  final double length; // fraction of the full circle
  final Color color;
  final bool emphasized;
  final bool hatched;

  static _Arc lerp(_Arc a, _Arc b, double t) => _Arc(
    ui.lerpDouble(a.length, b.length, t)!,
    Color.lerp(a.color, b.color, t)!,
    t < .5 ? a.emphasized : b.emphasized,
    t < .5 ? a.hatched : b.hatched,
  );
}

List<_Arc> _normalise(List<RingSegment> segments) {
  final total = segments.fold<double>(0, (s, x) => s + math.max(0, x.value));
  if (total <= 0) return const [];
  return [
    for (final s in segments)
      _Arc(math.max(0, s.value) / total, s.color, s.emphasized, s.hatched),
  ];
}

bool _sameArcs(List<_Arc> a, List<_Arc> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if ((a[i].length - b[i].length).abs() > 1e-9 ||
        a[i].color != b[i].color ||
        a[i].emphasized != b[i].emphasized ||
        a[i].hatched != b[i].hatched) {
      return false;
    }
  }
  return true;
}

class _RoRingState extends State<RoRing> with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(vsync: this)
    ..addListener(() => setState(() {}));
  List<_Arc> _from = const [];
  List<_Arc> _to = const [];
  final FocusNode _focus = FocusNode(debugLabel: 'RoRing');
  bool _dragging = false;
  double _dragLast = 0;

  @override
  void initState() {
    super.initState();
    _to = _normalise(widget.segments);
    _from = [for (final a in _to) _Arc(0, a.color, a.emphasized, a.hatched)];
    _focus.addListener(() => setState(() {}));
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_controller.value == 0 && !_controller.isAnimating) _animate();
  }

  @override
  void didUpdateWidget(RoRing old) {
    super.didUpdateWidget(old);
    final next = _normalise(widget.segments);
    if (_sameArcs(next, _to)) return;
    _from = _current();
    _to = next;
    _animate();
  }

  void _animate() {
    final reduced = MotionScope.reducedOf(context);
    if (_dragging) {
      _controller.value = 1;
      return;
    }
    _controller.duration = reduced ? RoMotion.reduced : RoMotion.ring;
    _controller.forward(from: 0);
  }

  List<_Arc> _current() {
    final t = RoMotion.enter.transform(_controller.value);
    final n = math.max(_from.length, _to.length);
    _Arc at(List<_Arc> list, int i, _Arc other) =>
        i < list.length ? list[i] : _Arc(0, other.color, false, false);
    const blank = _Arc(0, Colors.transparent, false, false);
    return [
      for (var i = 0; i < n; i++)
        _Arc.lerp(
          at(_from, i, i < _to.length ? _to[i] : blank),
          at(_to, i, i < _from.length ? _from[i] : blank),
          t,
        ),
    ];
  }

  @override
  void dispose() {
    _controller.dispose();
    _focus.dispose();
    super.dispose();
  }

  int? _segmentAt(double fraction) {
    var end = 0.0;
    for (var i = 0; i < _to.length; i++) {
      end += _to[i].length;
      if (fraction < end && _to[i].length > 0) return i;
    }
    // Rounding at the very end of the circle: last non-empty segment.
    for (var i = _to.length - 1; i >= 0; i--) {
      if (_to[i].length > 0) return i;
    }
    return null;
  }

  void _emit(double fraction) =>
      widget.dial?.onFraction(fraction.clamp(0.0, 1.0));

  void _endDrag() {
    if (!_dragging) return;
    _dragging = false;
    widget.dial?.onDragEnd?.call();
  }

  void _nudge(int direction, {bool big = false}) {
    final dial = widget.dial;
    if (dial == null) return;
    final onStep = dial.onStep;
    if (onStep != null) {
      onStep(direction, big: big);
    } else {
      _emit(dial.fraction + direction * (big ? dial.bigStep : dial.step));
    }
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    final dial = widget.dial;
    if (dial == null || event is KeyUpEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.arrowRight ||
        key == LogicalKeyboardKey.arrowUp) {
      _nudge(1);
    } else if (key == LogicalKeyboardKey.arrowLeft ||
        key == LogicalKeyboardKey.arrowDown) {
      _nudge(-1);
    } else if (key == LogicalKeyboardKey.pageUp) {
      _nudge(1, big: true);
    } else if (key == LogicalKeyboardKey.pageDown) {
      _nudge(-1, big: true);
    } else {
      return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    final size = Size.square(widget.diameter);
    Widget ring = CustomPaint(
      size: size,
      painter: _RingPainter(
        arcs: _current(),
        knob: widget.dial?.fraction,
        focused: _focus.hasFocus,
      ),
      child: SizedBox.fromSize(
        size: size,
        child: Center(child: widget.center),
      ),
    );
    final dial = widget.dial;
    if (dial == null) {
      final onTap = widget.onSegmentTap;
      if (onTap == null) return ring;
      return MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          excludeFromSemantics: true,
          onTapUp: (details) {
            final f = ringFractionAt(details.localPosition, size);
            if (f == null) return;
            final i = _segmentAt(f);
            if (i != null) onTap(i);
          },
          child: ring,
        ),
      );
    }

    ring = GestureDetector(
      behavior: HitTestBehavior.opaque,
      // The slider semantics below carry increase/decrease instead.
      excludeFromSemantics: true,
      onTapUp: (details) {
        final f = ringFractionAt(details.localPosition, size);
        if (f != null) _emit(f);
      },
      onPanStart: (details) {
        final f = ringFractionAt(details.localPosition, size);
        if (f == null) return;
        _dragging = true;
        _dragLast = f;
        _focus.requestFocus();
        widget.dial?.onDragStart?.call();
        _emit(f);
      },
      onPanUpdate: (details) {
        if (!_dragging) return;
        final delta = details.localPosition - size.center(Offset.zero);
        if (delta.distance < 8) return;
        var f = _angleFraction(delta);
        // A jump of more than half a turn means the drag crossed 12 o'clock:
        // stay at that end instead of wrapping to the other one.
        if ((f - _dragLast).abs() > .5) f = _dragLast < .5 ? 0 : 1;
        _dragLast = f;
        _emit(f);
      },
      onPanEnd: (_) => _endDrag(),
      onPanCancel: _endDrag,
      child: ring,
    );
    ring = Listener(
      onPointerSignal: (event) {
        if (event is! PointerScrollEvent || event.scrollDelta.dy == 0) return;
        // Claim the wheel so a scrollable behind the ring does not move too.
        GestureBinding.instance.pointerSignalResolver.register(
          event,
          (event) =>
              _nudge((event as PointerScrollEvent).scrollDelta.dy > 0 ? -1 : 1),
        );
      },
      child: ring,
    );
    return Semantics(
      key: const ValueKey('ro-ring-dial'),
      slider: true,
      label: dial.semanticLabel,
      value: dial.semanticValue,
      increasedValue: dial.semanticIncreasedValue ?? dial.semanticValue,
      decreasedValue: dial.semanticDecreasedValue ?? dial.semanticValue,
      onIncrease: () => _nudge(1),
      onDecrease: () => _nudge(-1),
      child: Focus(
        focusNode: _focus,
        onKeyEvent: _onKey,
        child: MouseRegion(cursor: SystemMouseCursors.grab, child: ring),
      ),
    );
  }
}

class _RingPainter extends CustomPainter {
  _RingPainter({required this.arcs, required this.knob, required this.focused});

  final List<_Arc> arcs;
  final double? knob;
  final bool focused;

  @override
  void paint(Canvas canvas, Size size) {
    final scale = size.shortestSide / _unit;
    final centre = size.center(Offset.zero);
    final radius = _radius * scale;
    // The track and the slices are drawn as paths, not with drawCircle /
    // drawArc / drawDRRect: Impeller's GLES backend renders those fast paths
    // with right-triangle wedges in the corners of the ring's bounding box
    // (see ring_test.dart, "ring paints no circle or arc primitives").
    final half = _stroke * scale / 2;
    canvas.drawPath(
      Path()
        ..fillType = PathFillType.evenOdd
        ..addOval(Rect.fromCircle(center: centre, radius: radius + half))
        ..addOval(Rect.fromCircle(center: centre, radius: radius - half)),
      Paint()..color = RoColors.surface,
    );
    final gap = _gap / (2 * math.pi * _radius);
    var start = 0.0;
    for (final arc in arcs) {
      final length = arc.length > gap ? arc.length - gap : arc.length * .5;
      if (length > 0.0005) {
        final paint = Paint()..color = arc.color;
        if (arc.hatched) {
          paint.shader = ui.Gradient.linear(
            Offset.zero,
            Offset(7 * scale, 7 * scale),
            const [
              Color(0x8CFF7A6B),
              Color(0x8CFF7A6B),
              Color(0xFF3A1F24),
              Color(0xFF3A1F24),
            ],
            const [0, .4, .4, 1],
            TileMode.repeated,
          );
        }
        final bandHalf =
            (arc.emphasized ? _strokeEmphasized : _stroke) * scale / 2;
        final from = start * 2 * math.pi;
        canvas.drawPath(
          roundedSlice(
            centre,
            radius - bandHalf,
            radius + bandHalf,
            from,
            from + length * 2 * math.pi,
            _corner * scale,
          ),
          paint,
        );
      }
      start += arc.length;
    }
    final k = knob;
    if (k != null) {
      final angle = k * 2 * math.pi;
      final at = centre + Offset(math.sin(angle), -math.cos(angle)) * radius;
      // Paths here too, like the track (no drawCircle fast path).
      Path disc(Offset c, double r) =>
          Path()..addOval(Rect.fromCircle(center: c, radius: r));
      Path band(Offset c, double r, double width) => Path()
        ..fillType = PathFillType.evenOdd
        ..addOval(Rect.fromCircle(center: c, radius: r + width / 2))
        ..addOval(Rect.fromCircle(center: c, radius: r - width / 2));
      if (focused) {
        canvas.drawPath(
          band(at, (_knob + 6) * scale, 3 * scale),
          Paint()..color = RoColors.accent2,
        );
      }
      canvas.drawPath(
        disc(at + Offset(0, 1.5 * scale), _knob * scale),
        Paint()
          ..color = Colors.black54
          ..maskFilter = MaskFilter.blur(BlurStyle.normal, 3 * scale),
      );
      canvas.drawPath(disc(at, _knob * scale), Paint()..color = Colors.white);
      canvas.drawPath(
        band(at, _knob * scale, _knobStroke * scale),
        Paint()..color = RoColors.accent,
      );
    }
  }

  @override
  bool shouldRepaint(_RingPainter old) => true;
}
