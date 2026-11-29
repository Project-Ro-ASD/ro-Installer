/// Bounds shared by the full-disk and free-space layout readiness waits.
///
/// A loaded VM or slow disk can take far longer than a second to answer one
/// probe. The window leaves room for a retry after a timed-out probe and for
/// the identity checks around a slow one; the wait is still finite, and an
/// expired window never grants readiness.
const layoutProbeTimeout = Duration(seconds: 30);
const layoutReadinessWindow = Duration(seconds: 75);
const layoutRetryDelay = Duration(milliseconds: 100);
