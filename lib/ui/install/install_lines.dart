import '../../services/copy_progress.dart';
import '../format.dart';

/// Something the installation did that the screen may report in its short
/// activity list. The run controller records them from the helper's
/// progress and copy callbacks.
sealed class InstallEvent {
  const InstallEvent();
}

/// The helper entered engine stage [stage] (an index of `helperStageKeys`).
final class StageStarted extends InstallEvent {
  const StageStarted(this.stage);
  final int stage;
}

/// The helper left engine stage [stage].
final class StageDone extends InstallEvent {
  const StageDone(this.stage);
  final int stage;
}

/// A measurement of the file copy.
final class Copy extends InstallEvent {
  const Copy(this.progress);
  final CopyProgress progress;
}

/// The seven stages the user sees, from the ten engine stages: the disk
/// check (already done when the install starts), disk preparation and
/// partitioning, the new partitions, the file copy (mounting included), the
/// system set-up, the boot menu, and the final check.
const int installUserStages = 7;

/// Which of the [installUserStages] engine stage [engine] belongs to.
int userStageOf(int engine) => switch (engine) {
  <= 0 => 0,
  1 || 2 => 1,
  3 => 2,
  4 || 5 => 3,
  6 => 4,
  7 => 5,
  _ => 6,
};

/// Message key of user stage [stage]; a shrink says the partition shrinks.
String userStageKey(int stage, {bool shrink = false}) => switch (stage) {
  0 => 'install_u_checked',
  1 => shrink ? 'install_u_shrink' : 'install_u_prepare',
  2 => 'install_u_partitions',
  3 => 'install_u_copy',
  4 => 'install_u_configure',
  5 => 'install_u_boot',
  _ => 'install_u_final',
};

/// The last [max] lines of what the installation did, oldest first. Engine
/// stages that share a user stage read as one (no "started" twice, no "done"
/// before the next one of the same user stage), and a run of copy
/// measurements reads as the latest one.
List<String> installLines(
  List<InstallEvent> events,
  String Function(String, [Map<String, String>]) t, {
  int max = 3,
  bool shrink = false,
}) {
  String name(int engine) =>
      t(userStageKey(userStageOf(engine), shrink: shrink));
  final lines = <String>[];
  var lastWasCopy = false;
  int? startedUser;
  for (var i = 0; i < events.length; i++) {
    final event = events[i];
    switch (event) {
      case StageStarted(:final stage):
        final user = userStageOf(stage);
        if (user == startedUser) continue;
        startedUser = user;
        lines.add(t('install_line_started', {'stage': name(stage)}));
        lastWasCopy = false;
      case StageDone(:final stage):
        final next = i + 1 < events.length ? events[i + 1] : null;
        if (next is StageStarted &&
            userStageOf(next.stage) == userStageOf(stage)) {
          continue;
        }
        lines.add(t('install_line_done', {'stage': name(stage)}));
        lastWasCopy = false;
      case Copy(:final progress):
        final line = t('install_line_copy', {
          'bytes': formatGb(progress.bytesProcessed),
        });
        if (lastWasCopy) {
          lines.last = line;
        } else {
          lines.add(line);
        }
        lastWasCopy = true;
    }
  }
  return lines.length <= max ? lines : lines.sublist(lines.length - max);
}
