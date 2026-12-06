import 'dart:ui' show PathMetric;

import 'package:flutter/material.dart';

import '../motion_policy.dart';
import '../tokens.dart';

/// A checkbox whose square morphs into a circle when ticked; the tick draws
/// itself and a ring pings once. The whole row is the hit target.
class RoMorphCheckbox extends StatelessWidget {
  const RoMorphCheckbox({
    super.key,
    required this.value,
    required this.onChanged,
    required this.label,
  });

  final bool value;
  final ValueChanged<bool> onChanged;
  final String label;

  @override
  Widget build(BuildContext context) {
    final reduced = MotionScope.reducedOf(context);
    final morph = reduced ? RoMotion.reduced : RoMotion.morph;
    void toggle() => onChanged(!value);
    return Semantics(
      container: true,
      checked: value,
      enabled: true,
      label: label,
      onTap: toggle,
      child: FocusableActionDetector(
        mouseCursor: SystemMouseCursors.click,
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
          onTap: toggle,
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
                    if (value && !reduced) const _Ping(),
                    AnimatedScale(
                      duration: morph,
                      curve: Curves.easeOutBack,
                      scale: value ? 1.12 : 1,
                      child: AnimatedContainer(
                        duration: morph,
                        curve: RoMotion.morphCurve,
                        width: 20,
                        height: 20,
                        decoration: BoxDecoration(
                          color: value ? RoColors.accent : Colors.transparent,
                          borderRadius: BorderRadius.circular(value ? 10 : 6),
                          border: Border.all(
                            color: value ? RoColors.accent : RoColors.faint,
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
                              : const Interval(.33, 1, curve: Curves.easeOut),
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
                    label,
                    style: TextStyle(
                      fontSize: 14,
                      height: 1.45,
                      color: value ? RoColors.text : RoColors.muted,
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
      curve: Curves.easeOut,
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
