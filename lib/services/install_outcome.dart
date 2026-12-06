import 'install_stages/leftover_cleanup.dart';
import 'install_stages/selinux_relabel.dart';
import 'mount_session.dart';

/// Internal terminal state; raw errors never cross the helper boundary.
class InstallOutcome {
  InstallOutcome({
    this.primaryFailure,
    required this.cleanup,
    this.selinuxRelabel,
    this.leftoverCleanup,
  });
  final String? primaryFailure;
  final CleanupReport cleanup;

  /// [SelinuxRelabel.firstBoot] means one extra restart during the first start.
  final SelinuxRelabel? selinuxRelabel;

  /// Replace installs: [LeftoverCleanup.failed] means a folder or firmware
  /// entry of the replaced system is still there (a warning, not a failure).
  final LeftoverCleanup? leftoverCleanup;
  bool get success => primaryFailure == null && cleanup.success;
}
