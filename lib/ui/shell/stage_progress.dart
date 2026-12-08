import 'package:flutter/material.dart';

import '../../state/installer_state.dart';
import '../motion_policy.dart';
import '../tokens.dart';

/// Which of the five stages (Dil, Disk, Özet, Kurulum, Tamam) is current.
/// Stage 4 ("Tamam") belongs to the finish screen and is set there.
///
/// A step screen that shows a later stage inside its own step (the disk
/// step's Summary is stage 2, "Özet") sets [StageWithin.stageOverride]; a
/// running install is stage 3 whatever it says, except that the finish
/// screen's 4 is honoured (the install is over by then).
int stageFor(InstallerState state, [StageWithin? within]) {
  final override = within?.stageOverride;
  if (override != null && (!state.installationActive || override >= 3)) {
    return override;
  }
  switch (state.steps[state.currentStep]) {
    case 'Welcome':
      return 0;
    case 'Disk':
      return 1;
    default:
      return state.installationActive ? 3 : 2;
  }
}

/// How far the user is inside each stage (0..1), reported by the step
/// screens so the stage rail can advance between stage boundaries.
class StageWithin extends ChangeNotifier {
  final Map<String, double> _values = {};
  int? _stageOverride;
  bool _disposed = false;

  /// The stage the current step screen stands in, when it is not the one its
  /// step maps to; null otherwise.
  int? get stageOverride => _stageOverride;

  set stageOverride(int? value) {
    if (_disposed || value == _stageOverride) return;
    _stageOverride = value;
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }

  double of(String step) => _values[step] ?? 0.5;

  void report(String step, double within) {
    final value = within.clamp(0.0, 1.0).toDouble();
    if (_disposed || value == of(step)) return;
    _values[step] = value;
    notifyListeners();
  }
}

class StageWithinScope extends InheritedNotifier<StageWithin> {
  const StageWithinScope({
    super.key,
    required StageWithin within,
    required super.child,
  }) : super(notifier: within);

  /// Depends on the scope: rebuilds when a value changes.
  static StageWithin? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<StageWithinScope>()?.notifier;

  /// No dependency; for callbacks and post-frame reports.
  static StageWithin? read(BuildContext context) =>
      context.getInheritedWidgetOfExactType<StageWithinScope>()?.notifier;
}

/// The top bar's stage rail: five labels, a gradient fill with a glowing
/// head that also advances inside the current stage ([within] 0..1).
class RoStageProgress extends StatelessWidget {
  const RoStageProgress({
    super.key,
    required this.stage,
    required this.within,
    required this.labels,
  });

  final int stage;
  final double within;
  final List<String> labels;

  /// Horizontal room kept at both ends for the head dot.
  static const double inset = 6;

  @override
  Widget build(BuildContext context) {
    // Not in the (const) constructor: list properties are not const-evaluable.
    assert(labels.isNotEmpty, 'RoStageProgress needs at least one label');
    final target = ((stage + within) / (labels.length - 1)).clamp(0.0, 1.0);
    final duration = MotionScope.durationOf(context, RoMotion.step);
    final textStyle = Theme.of(context).textTheme.labelMedium;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: inset),
          child: Row(
            children: [
              for (var i = 0; i < labels.length; i++)
                Expanded(
                  child: Row(
                    children: [
                      _Mark(done: i < stage, current: i == stage),
                      const SizedBox(width: 7),
                      Flexible(
                        child: Text(
                          labels[i],
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: textStyle?.copyWith(
                            fontWeight: FontWeight.w600,
                            color: i == stage
                                ? RoColors.text
                                : i < stage
                                ? RoColors.muted
                                : RoColors.faint,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          ),
        ),
        const SizedBox(height: 10),
        Semantics(
          label: labels[stage.clamp(0, labels.length - 1)],
          value: '${(target * 100).round()}%',
          child: SizedBox(
            height: 12,
            child: LayoutBuilder(
              builder: (context, constraints) {
                final rail = constraints.maxWidth - 2 * inset;
                return TweenAnimationBuilder<double>(
                  tween: Tween(end: target),
                  duration: duration,
                  curve: RoMotion.enter,
                  builder: (context, value, _) => Stack(
                    clipBehavior: Clip.none,
                    children: [
                      Positioned(
                        left: inset,
                        right: inset,
                        top: 4,
                        height: 4,
                        child: const DecoratedBox(
                          decoration: BoxDecoration(
                            color: Color(0xFF1C1B25),
                            borderRadius: BorderRadius.all(Radius.circular(2)),
                          ),
                        ),
                      ),
                      PositionedDirectional(
                        start: inset,
                        top: 4,
                        height: 4,
                        width: rail * value,
                        child: const DecoratedBox(
                          key: ValueKey('stage-fill'),
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.all(Radius.circular(2)),
                            gradient: LinearGradient(
                              begin: AlignmentDirectional.centerStart,
                              end: AlignmentDirectional.centerEnd,
                              colors: [
                                Color(0xFF7C5CFF),
                                RoColors.accentSoft,
                                RoColors.accent2,
                              ],
                              stops: [0, 0.7, 1],
                            ),
                          ),
                        ),
                      ),
                      PositionedDirectional(
                        start: inset + rail * value - 6,
                        top: 0,
                        width: 12,
                        height: 12,
                        child: const DecoratedBox(
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: Colors.white,
                            boxShadow: [
                              BoxShadow(
                                color: Color(0x409B7BFF),
                                spreadRadius: 4,
                              ),
                              BoxShadow(
                                color: Color(0xE69B7BFF),
                                blurRadius: 16,
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                );
              },
            ),
          ),
        ),
      ],
    );
  }
}

class _Mark extends StatelessWidget {
  const _Mark({required this.done, required this.current});
  final bool done;
  final bool current;

  @override
  Widget build(BuildContext context) {
    if (done) {
      return const Icon(Icons.check_rounded, size: 14, color: RoColors.muted);
    }
    return Container(
      width: current ? 10 : 7,
      height: current ? 10 : 7,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: current ? RoColors.accentSoft : RoColors.faint,
        boxShadow: current
            ? const [BoxShadow(color: RoColors.accent, blurRadius: 10)]
            : null,
      ),
    );
  }
}
