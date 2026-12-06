import 'install_stages/leftover_cleanup.dart';
import 'install_stages/selinux_relabel.dart';
import 'session_report.dart';

typedef ObservationSink = Future<void> Function(Map<String, dynamic> request);

/// Verified boot menu state recorded once stage 8 has passed, and the label
/// path stage 9 took (null when it did not get that far).
class BootReport {
  const BootReport({
    required this.hidden,
    required this.otherSystems,
    this.selinuxRelabel,
    this.leftoverCleanup,
  });
  final bool hidden;
  final int otherSystems;
  final SelinuxRelabel? selinuxRelabel;

  /// Null unless a replace install had proven leftovers to remove.
  final LeftoverCleanup? leftoverCleanup;
  String get menu => hidden ? 'hidden' : 'visible';
}

/// Timings belong to this engine only. No wall-clock arithmetic or raw text.
/// Every observer call is isolated from installation control flow.
class InstallObservation {
  InstallObservation({
    ObservationSink? sink,
    int Function()? microseconds,
    this.callerWait = const Duration(milliseconds: 500),
    this.hardTimeout = const Duration(seconds: 30),
    this.drainWait = const Duration(seconds: 5),
  }) : _sink = sink,
       _read = microseconds ?? _clock() {
    _started = _now();
  }
  static int Function() _clock() {
    final watch = Stopwatch()..start();
    return () => watch.elapsedMicroseconds;
  }

  final ObservationSink? _sink;
  final int Function() _read;
  late final int _started;
  int _lastTime = 0;
  int _now() {
    try {
      _lastTime = _read();
    } catch (_) {
      available = false;
    }
    return _lastTime;
  }

  bool available = true;
  int lastSuccessfulStage = 0;
  int? failedStage;
  final _stages = <int, int>{};
  final _spans = <String, int>{};
  int _ms(int start) => (_now() - start).clamp(0, 86400000000) ~/ 1000;

  /// How long one call may hold up the installation, never more.
  final Duration callerWait;

  /// A request unanswered this long is abandoned for good: it could still land
  /// later, so nothing after it may be sent without breaking the order.
  final Duration hardTimeout;

  /// How long finish() waits for earlier events and the outcome to be taken.
  final Duration drainWait;
  static const _maxQueued = 256;
  Future<void> _tail = Future<void>.value();
  int _queued = 0;

  /// Requests go out strictly one at a time and in order, so the session's
  /// sequence and span checks stay valid. A slow answer (the session fsyncs
  /// its summary on stage ends) only delays the callers by [callerWait]; the
  /// request stays queued and later ones follow once it is answered. Only an
  /// abandoned request or an overflow loses events: [available] then turns
  /// false for good, no outcome is sent, and the session records the gap as
  /// LOG_OBSERVATION_LOST instead of a complete-looking record.
  Future<void> _send(Map<String, dynamic> value, {bool last = false}) async {
    if (!available || _sink == null) return;
    if (_queued >= _maxQueued) {
      available = false;
      return;
    }
    _queued++;
    final done = _tail.then((_) async {
      try {
        if (!available) return;
        await _sink(value).timeout(hardTimeout);
      } catch (_) {
        available = false;
      } finally {
        _queued--;
      }
    });
    _tail = done;
    try {
      await done.timeout(last ? drainWait : callerWait);
    } catch (_) {
      /* still queued; never blocks the installation */
    }
  }

  Future<void> event(
    String type, {
    int? stage,
    String operation = 'stage.command',
    String status = 'running',
    int? duration,
    int? exitCode,
    String? error,
  }) async {
    final payload = <String, dynamic>{
      'eventType': type,
      'stageId': stage,
      'operationId': operation,
      'status': status,
      'durationMs': duration,
      'exitCode': exitCode,
      'errorCode': error,
    };
    if (!validSchema(payload, ['object', 'payload'])) {
      available = false;
      return;
    }
    await _send({'op': 'observe', 'event': payload});
  }

  Future<void> beginStage(int stage) async {
    _stages[stage] = _now();
    await event('stage.start', stage: stage, duration: 0);
  }

  Future<void> endStage(int stage, bool success, {String? error}) async {
    final start = _stages.remove(stage);
    if (start == null) return;
    if (success) {
      lastSuccessfulStage = stage;
    } else {
      failedStage = stage;
    }
    await event(
      'stage.end',
      stage: stage,
      status: success ? 'success' : 'failed',
      duration: _ms(start),
      error: error,
    );
  }

  Future<T> span<T>(
    String operation,
    Future<T> Function() action, {
    bool Function(T)? success,
  }) async {
    final start = _now();
    _spans[operation] = start;
    await event('span.start', operation: operation, duration: 0);
    var ok = false;
    try {
      final result = await action();
      ok = success?.call(result) ?? true;
      return result;
    } finally {
      _spans.remove(operation);
      await event(
        'span.end',
        operation: operation,
        status: ok ? 'success' : 'failed',
        duration: _ms(start),
      );
    }
  }

  Future<void> finish({
    required bool success,
    required String? primary,
    required bool cleanup,
    int? remaining,
    BootReport? boot,
  }) async {
    for (final stage in _stages.keys.toList()) {
      await endStage(stage, false, error: primary);
    }
    final duration = _ms(_started);
    await event(
      'span.end',
      operation: 'engine',
      status: success ? 'success' : 'failed',
      duration: duration,
    );
    final failed =
        failedStage ??
        (primary != null && RegExp(r'^STAGE_[1-9]_FAILED$').hasMatch(primary)
            ? int.parse(primary.split('_')[1])
            : null);
    final outcome = <String, dynamic>{
      'terminalStatus': success ? 'success' : 'failed',
      'failedStage': failed,
      'lastSuccessfulStage': lastSuccessfulStage,
      'primaryError': primary,
      'cleanupStatus': cleanup ? 'success' : 'failed',
      'remainingResources': remaining,
      'engineDurationMs': duration,
      'boot': boot == null
          ? null
          : {
              'menu': boot.menu,
              'otherSystems': boot.otherSystems,
              'selinuxRelabel': boot.selinuxRelabel?.name,
              'leftoverCleanup': boot.leftoverCleanup?.name,
            },
    };
    if (validSchema(outcome, ['object', 'outcome'])) {
      await _send({'op': 'outcome', 'outcome': outcome}, last: true);
    }
  }
}
