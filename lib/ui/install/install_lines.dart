import '../../services/copy_progress.dart';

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
