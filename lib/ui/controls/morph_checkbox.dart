import 'dart:ui' show PathMetric;

import 'package:flutter/material.dart';

import '../motion_policy.dart';
import '../tokens.dart';

/// A checkbox whose square morphs into a circle when ticked; the tick draws
/// itself and a ring pings once. The whole row is the hit target.
class RoMorphCheckbox extends StatefulWidget {
  const RoMorphCheckbox({
    super.key,
    required this.value,
    required this.onChanged,
    required this.label,
    this.enabled = true,
  });

  final bool value;
  final ValueChanged<bool> onChanged;
  final String label;

  /// When false the row ignores taps and keys and is drawn faint.
  final bool enabled;

  @override
  State<RoMorphCheckbox> createState() => _RoMorphCheckboxState();
}

class _RoMorphCheckboxState extends State<RoMorphCheckbox> {
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final value = widget.value;
    final enabled = widget.enabled;
    final reduced = MotionScope.reducedOf(context);
    final morph = reduced ? RoMotion.reduced : RoMotion.morph;
    void toggle() => widget.onChanged(!value);
    final accent = enabled ? RoColors.accent : RoColors.disabled;
    return Semantics(
      container: true,
      checked: value,
      enabled: enabled,
      label: widget.label,
      onTap: enabled ? toggle : null,
      child: FocusableActionDetector(
        enabled: enabled,
        mouseCursor: enabled
            ? SystemMouseCursors.click
            : SystemMouseCursors.basic,
        onShowFocusHighlight: (v) => setState(() => _focused = v),
        actions: {
          ActivateIntent: CallbackAction<ActivateIntent>(
            onInvoke: (_) {
              toggle();
              return null;
            },
          ),
        },
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          excludeFromSemantics: true,
          onTap: enabled ? toggle : null,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SizedBox.square(
                dimension: 24,
                child: Stack(
                  alignment: Alignment.center,
                  clipBehavior: Clip.none,
                  children: [
                    if (_focused && enabled)
                      OverflowBox(
                        minWidth: 26,
                        maxWidth: 26,
                        minHeight: 26,
                        maxHeight: 26,
                        child: Container(
                          key: const ValueKey('morph-checkbox-focus'),
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(value ? 13 : 9),
                            border: Border.all(
                              color: RoColors.accent2,
                              width: 2,
                            ),
                          ),
                        ),
                      ),
                    if (value && !reduced) const _Ping(),
                    AnimatedScale(
                      duration: morph,
                      curve: RoMotion.overshoot,
                      scale: value ? 1.12 : 1,
                      child: AnimatedContainer(
                        duration: morph,
                        curve: RoMotion.morphCurve,
                        width: 20,
                        height: 20,
                        decoration: BoxDecoration(
                          color: value ? accent : Colors.transparent,
                          borderRadius: BorderRadius.circular(value ? 10 : 6),
                          border: Border.all(
                            color: value ? accent : RoColors.disabled,
                            width: 2,
                          ),
                        ),
                        child: TweenAnimationBuilder<double>(
                          tween: Tween(end: value ? 1 : 0),
                          duration: reduced
                              ? RoMotion.reduced
                              : const Duration(milliseconds: 400),
                          curve: reduced
                              ? Curves.linear
                              : const Interval(.33, 1, curve: RoMotion.out),
                          builder: (context, t, _) =>
                              CustomPaint(painter: _TickPainter(t)),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 12),
              Flexible(
                child: ExcludeSemantics(
                  child: Text(
                    widget.label,
                    style: TextStyle(
                      fontSize: 14,
                      height: 1.45,
                      color: !enabled
                          ? RoColors.disabled
                          : value
                          ? RoColors.text
                          : RoColors.muted,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Ping extends StatelessWidget {
  const _Ping();

  @override
  Widget build(BuildContext context) {
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: 1),
      duration: const Duration(milliseconds: 600),
      curve: RoMotion.out,
      builder: (context, t, _) => IgnorePointer(
        child: Opacity(
          opacity: (1 - t) * .8,
          child: Transform.scale(
            scale: 1 + t * 1.2,
            child: Container(
              width: 22,
              height: 22,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                border: Border.all(color: RoColors.accent, width: 2),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _TickPainter extends CustomPainter {
  _TickPainter(this.progress);
  final double progress;

  @override
  void paint(Canvas canvas, Size size) {
    if (progress <= 0) return;
    final path = Path()
      ..moveTo(size.width * .26, size.height * .52)
      ..lineTo(size.width * .44, size.height * .70)
      ..lineTo(size.width * .76, size.height * .34);
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.4
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..color = RoColors.base;
    final metrics = path.computeMetrics().toList();
    final total = metrics.fold<double>(0, (s, m) => s + m.length);
    var remaining = total * progress;
    for (final PathMetric metric in metrics) {
      final take = remaining.clamp(0.0, metric.length);
      canvas.drawPath(metric.extractPath(0, take), paint);
      remaining -= take;
    }
  }

  @override
  bool shouldRepaint(_TickPainter old) => old.progress != progress;
}
