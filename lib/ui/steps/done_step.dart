import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../brand/ro_logo.dart';
import '../controls/morph_button.dart';
import '../motion_policy.dart';
import '../tokens.dart';

/// The finish screen: the Ro-ASD logo spins in once (one turn, a blurred glow
/// copy following it), then "Hazırsın.", what to do next, and the restart
/// button growing out of a dot. The finale is the one approved exception to
/// the 600 ms rule: it blocks nothing (the button is the only control and it
/// appears last). Reduced motion (or a slow renderer): a 150 ms fade, no spin,
/// still ambient lights.
///
/// Pure view: the install step passes what to show and what the buttons do.
class DoneView extends StatefulWidget {
  const DoneView({
    super.key,
    required this.title,
    required this.body,
    required this.restartLabel,
    required this.onRestart,
    this.restarting = false,
    this.note,
    this.status,
    this.exportLabel,
    this.onExport,
    this.exportResult,
    this.logsLabel,
    this.onLogs,
  });

  final String title;
  final String body;
  final String restartLabel;
  final VoidCallback? onRestart;
  final bool restarting;

  /// A success note that still matters (leftover clean-up failed, the
  /// chkdsk note): shown under the body, in the warning colour.
  final String? note;

  /// A line about the restart attempt (it started, it could not start).
  final String? status;
  final String? exportLabel;
  final VoidCallback? onExport;

  /// What the last export said, under the secondary buttons.
  final String? exportResult;
  final String? logsLabel;
  final VoidCallback? onLogs;

  static const Duration spinDuration = Duration(milliseconds: 2600);
  static const Curve spinCurve = Cubic(0.16, 1, 0.3, 1);

  /// The logo's ring and the wordmark colours of the finale.
  static const Color ringColor = RoColors.accentSoft;
  static const Color wordmarkColor = Color(0xFFC9C9CE);

  /// Where, in 0..1 of the (eased) spin, the wordmark starts to come in.
  static const double wordmarkAt = 0.62;

  @override
  State<DoneView> createState() => _DoneViewState();
}

class _DoneViewState extends State<DoneView> with TickerProviderStateMixin {
  late final AnimationController _enter = AnimationController(
    vsync: this,
    duration: DoneView.spinDuration,
  );
  late final AnimationController _ambient = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 24),
  );
  bool _started = false;
  bool _reduced = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _reduced = MotionScope.reducedOf(context);
    if (!_started) {
      _started = true;
      _enter.duration = _reduced ? RoMotion.reduced : DoneView.spinDuration;
      _enter.forward();
    }
    if (_reduced) {
      _ambient.stop();
    } else if (!_ambient.isAnimating) {
      _ambient.repeat();
    }
  }

  @override
  void dispose() {
    _enter.dispose();
    _ambient.dispose();
    super.dispose();
  }

  static double _span(double t, double from, double to) =>
      Curves.easeOutCubic.transform(((t - from) / (to - from)).clamp(0.0, 1.0));

  @override
  Widget build(BuildContext context) {
    return Stack(
      fit: StackFit.expand,
      children: [
        IgnorePointer(
          child: RepaintBoundary(
            child: AnimatedBuilder(
              animation: _ambient,
              builder: (context, _) =>
                  CustomPaint(painter: _AmbientPainter(_ambient.value)),
            ),
          ),
        ),
        LayoutBuilder(
          builder: (context, box) {
            final logo = (box.maxHeight - 340).clamp(140.0, 340.0);
            return SingleChildScrollView(
              child: ConstrainedBox(
                constraints: BoxConstraints(minHeight: box.maxHeight),
                child: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 520),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 24,
                        vertical: 12,
                      ),
                      child: AnimatedBuilder(
                        animation: _enter,
                        builder: (context, _) => _content(logo),
                      ),
                    ),
                  ),
                ),
              ),
            );
          },
        ),
      ],
    );
  }

  Widget _content(double logoSize) {
    final t = _enter.value;
    final reduced = _reduced;
    // Eased progress of the spin (reduced: plain fade progress).
    final e = reduced ? t : DoneView.spinCurve.transform(t);
    final lag = reduced
        ? t
        : DoneView.spinCurve.transform((t - 0.05).clamp(0.0, 1.0));
    final wordmark = reduced ? t : _span(e, DoneView.wordmarkAt, 0.95);
    final heading = reduced ? t : _span(t, 0.35, 0.6);
    final text = reduced ? t : _span(t, 0.45, 0.7);
    final extras = reduced ? t : _span(t, 0.55, 0.8);
    final dot = !reduced && t < 0.78;

    Widget fade(double v, Widget child, {double rise = 10}) => Opacity(
      opacity: v,
      child: Transform.translate(
        offset: Offset(0, (1 - v) * rise),
        child: child,
      ),
    );

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        SizedBox.square(
          dimension: logoSize,
          child: Stack(
            fit: StackFit.expand,
            clipBehavior: Clip.none,
            children: [
              if (!reduced && e < 0.999)
                RoLogo(
                  size: logoSize,
                  showWordmark: false,
                  ringTurns: lag - 1,
                  ringScale: (0.55 + 0.45 * lag) * 1.04,
                  ringOpacity: (0.85 * (1 - e)).clamp(0.0, 1.0),
                  ringBlur: logoSize * 0.045,
                  ringTint: DoneView.ringColor,
                ),
              RoLogo(
                size: logoSize,
                ringTurns: reduced ? 0 : e - 1,
                ringScale: reduced ? 1 : 0.55 + 0.45 * e,
                ringOpacity: reduced ? t : math.min(1.0, e / 0.25),
                ringTint: DoneView.ringColor,
                wordmarkOpacity: wordmark,
                wordmarkBlur: (1 - wordmark) * 6,
                wordmarkTint: DoneView.wordmarkColor,
              ),
            ],
          ),
        ),
        const SizedBox(height: 18),
        fade(
          heading,
          Text(
            widget.title,
            key: const ValueKey('done-title'),
            textAlign: TextAlign.center,
            style: const TextStyle(
              fontSize: 36,
              height: 1.15,
              fontWeight: FontWeight.w700,
              color: RoColors.text,
            ),
          ),
        ),
        const SizedBox(height: 12),
        fade(
          text,
          Text(
            widget.body,
            key: const ValueKey('done-body'),
            textAlign: TextAlign.center,
            style: const TextStyle(
              fontSize: 16,
              height: 1.5,
              color: RoColors.muted,
            ),
          ),
        ),
        if (widget.note != null)
          Padding(
            padding: const EdgeInsets.only(top: 12),
            child: fade(
              text,
              Text(
                widget.note!,
                key: const ValueKey('install-note'),
                textAlign: TextAlign.center,
                style: const TextStyle(
                  fontSize: 13.5,
                  height: 1.35,
                  color: RoColors.warn,
                ),
              ),
            ),
          ),
        const SizedBox(height: 22),
        RoMorphButton(
          key: const ValueKey('install-action'),
          label: widget.restartLabel,
          icon: Icons.restart_alt_rounded,
          collapsed: dot,
          busy: widget.restarting,
          onPressed: widget.onRestart,
        ),
        if (widget.status != null)
          Padding(
            padding: const EdgeInsets.only(top: 10),
            child: Text(
              widget.status!,
              key: const ValueKey('install-job'),
              textAlign: TextAlign.center,
              style: const TextStyle(
                fontSize: 13.5,
                height: 1.35,
                color: RoColors.muted,
              ),
            ),
          ),
        const SizedBox(height: 10),
        fade(
          extras,
          Wrap(
            alignment: WrapAlignment.center,
            spacing: 8,
            children: [
              if (widget.exportLabel != null)
                TextButton.icon(
                  key: const ValueKey('install-export'),
                  onPressed: widget.onExport,
                  icon: const Icon(Icons.save_alt_rounded, size: 16),
                  label: Text(widget.exportLabel ?? ''),
                ),
              if (widget.logsLabel != null)
                TextButton.icon(
                  key: const ValueKey('install-inspect'),
                  onPressed: widget.onLogs,
                  icon: const Icon(Icons.terminal_rounded, size: 16),
                  label: Text(widget.logsLabel ?? ''),
                ),
            ],
          ),
          rise: 6,
        ),
        if (widget.exportResult != null)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(
              widget.exportResult!,
              key: const ValueKey('install-export-result'),
              textAlign: TextAlign.center,
              style: const TextStyle(
                fontSize: 12.5,
                height: 1.3,
                color: RoColors.muted,
              ),
            ),
          ),
      ],
    );
  }
}

/// Two soft purple and blue lights drifting behind the logo. [phase] 0..1
/// is one slow loop; a still phase draws them at rest.
class _AmbientPainter extends CustomPainter {
  const _AmbientPainter(this.phase);
  final double phase;

  @override
  void paint(Canvas canvas, Size size) {
    void light(Color color, Offset centre, double radius) {
      final paint = Paint()
        ..shader = RadialGradient(
          colors: [color.withValues(alpha: .20), color.withValues(alpha: 0)],
        ).createShader(Rect.fromCircle(center: centre, radius: radius));
      canvas.drawCircle(centre, radius, paint);
    }

    final a = phase * 2 * math.pi;
    final r = math.max(size.width, size.height) * .45;
    light(
      RoColors.accent,
      Offset(
        size.width * (.32 + .06 * math.sin(a)),
        size.height * (.38 + .05 * math.cos(a)),
      ),
      r,
    );
    light(
      RoColors.accent2,
      Offset(
        size.width * (.70 + .05 * math.cos(a)),
        size.height * (.62 + .06 * math.sin(a)),
      ),
      r * .8,
    );
  }

  @override
  bool shouldRepaint(_AmbientPainter old) => old.phase != phase;
}
