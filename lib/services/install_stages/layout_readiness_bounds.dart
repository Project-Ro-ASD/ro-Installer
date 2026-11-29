/// Bounds shared by the full-disk and free-space layout readiness waits.
///
/// A loaded VM or slow disk can take far longer than a second to answer one
/// probe, so a single probe may use [layoutProbeTimeout] and a timed-out one
/// can still be retried. No probe is started after [layoutReadinessWindow] and
/// none is given more time than the window has left. The identity checks
/// around a probe are not timed here: a check that starts inside the window may
/// finish after it. An expired window never grants readiness.
const layoutProbeTimeout = Duration(seconds: 30);
const layoutReadinessWindow = Duration(seconds: 75);
const layoutRetryDelay = Duration(milliseconds: 100);

/// Time one probe may take when [elapsed] of the window has been used, or null
/// when the window is over. The root session only accepts whole milliseconds.
Duration? boundedProbeTimeout(Duration elapsed) {
  final left = layoutReadinessWindow - elapsed;
  if (left < const Duration(milliseconds: 1)) return null;
  return left < layoutProbeTimeout ? left : layoutProbeTimeout;
}
