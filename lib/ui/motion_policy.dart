import 'dart:ui' show FrameTiming;

import 'package:flutter/widgets.dart';

import 'tokens.dart';

/// Decides whether the UI animates fully or in reduced form.
///
/// Reduced when the user asks for it, when `RO_INSTALLER_REDUCED_MOTION=1`,
/// or when the first frames show slow rasterisation (software rendering).
class MotionPolicy extends ChangeNotifier {
  MotionPolicy({Map<String, String>? environment})
    : _envReduced =
          (environment ?? const {})['RO_INSTALLER_REDUCED_MOTION'] == '1';

  static const int _warmupFrames = 10;
  static const int _sampleFrames = 30;
  static const Duration _slowRaster = Duration(milliseconds: 12);

  final bool _envReduced;
  bool _userReduced = false;
  bool _lowPower = false;
  bool _decided = false;
  final List<Duration> _samples = [];
  int _seen = 0;

  bool get userReduced => _userReduced;
  set userReduced(bool value) {
    if (value == _userReduced) return;
    _userReduced = value;
    notifyListeners();
  }

  /// True once the first frames rasterised slowly; never flips back.
  bool get lowPower => _lowPower;

  /// Reduced for a reason the user cannot switch off here (environment flag
  /// or slow rendering), as opposed to [userReduced].
  bool get systemReduced => _envReduced || _lowPower;

  bool get reduced => _envReduced || _userReduced || _lowPower;

  void observeFrameTimings(List<FrameTiming> timings) {
    if (_decided) return;
    for (final timing in timings) {
      // Start-up frames (shader compilation, first layout) are not typical.
      if (_seen++ < _warmupFrames) continue;
      _samples.add(timing.rasterDuration);
      if (_samples.length == _sampleFrames) {
        _decided = true;
        _samples.sort();
        final median = _samples[_sampleFrames ~/ 2];
        _samples.clear();
        if (median > _slowRaster) {
          _lowPower = true;
          notifyListeners();
        }
        return;
      }
    }
  }

  Duration scale(Duration normal) => reduced ? RoMotion.reduced : normal;
}

class MotionScope extends InheritedNotifier<MotionPolicy> {
  const MotionScope({
    super.key,
    required MotionPolicy policy,
    required super.child,
  }) : super(notifier: policy);

  static MotionPolicy? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<MotionScope>()?.notifier;

  static MotionPolicy of(BuildContext context) => maybeOf(context)!;

  /// Policy plus the platform's "disable animations" accessibility flag.
  static bool reducedOf(BuildContext context) =>
      (maybeOf(context)?.reduced ?? false) ||
      MediaQuery.maybeDisableAnimationsOf(context) == true;

  static Duration durationOf(BuildContext context, Duration normal) =>
      reducedOf(context) ? RoMotion.reduced : normal;
}

/// For an `AnimatedSwitcher` transition: the child that is leaving still
/// shows while it fades out, but takes no pointer events.
class IgnoreWhileLeaving extends StatelessWidget {
  const IgnoreWhileLeaving({
    super.key,
    required this.animation,
    required this.child,
  });

  final Animation<double> animation;
  final Widget child;

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: animation,
    child: child,
    builder: (context, child) => IgnorePointer(
      ignoring:
          animation.status == AnimationStatus.reverse ||
          animation.status == AnimationStatus.dismissed,
      child: child,
    ),
  );
}
