import 'install_stages/selinux_relabel.dart';
import 'mount_session.dart';

/// Internal terminal state; raw errors never cross the helper boundary.
class InstallOutcome {
  InstallOutcome({
    this.primaryFailure,
    required this.cleanup,
    this.selinuxRelabel,
  });
  final String? primaryFailure;
  final CleanupReport cleanup;

  /// [SelinuxRelabel.firstBoot] means one extra restart during the first start.
  final SelinuxRelabel? selinuxRelabel;
  bool get success => primaryFailure == null && cleanup.success;
}
