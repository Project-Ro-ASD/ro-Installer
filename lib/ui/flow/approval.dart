import '../../models/detected_systems.dart';
import '../../models/free_space_installation_plan.dart';
import '../../models/manual_installation_plan.dart';
import '../../models/manual_v2_selection.dart';
import '../../models/replace_installation_plan.dart';
import '../../models/shrink_installation_plan.dart';
import '../../services/helper_client.dart';
import '../../services/helper_protocol.dart';
import '../../widgets/replace_partition_picker.dart';
import '../../widgets/shrink_partition_picker.dart';

/// What the user is asked to approve before a plan is confirmed.
sealed class ApprovalRequest {
  const ApprovalRequest();
}

/// The selected disk runs this live session; installing there is refused.
final class LiveTargetNotice extends ApprovalRequest {
  const LiveTargetNotice();
}

final class FullDiskApproval extends ApprovalRequest {
  const FullDiskApproval({
    required this.identity,
    required this.isSafe,
    required this.erasedSystems,
  });
  final DeviceIdentity identity;
  final bool isSafe;
  final List<DetectedSystem> erasedSystems;
}

final class FreeSpaceApproval extends ApprovalRequest {
  const FreeSpaceApproval(this.plan);
  final FreeSpaceInstallationPlan plan;
}

final class ManualApproval extends ApprovalRequest {
  const ManualApproval(this.plan);
  final ManualInstallationPlan plan;
}

final class ManualV2Approval extends ApprovalRequest {
  const ManualV2Approval(this.selection);
  final ManualV2Selection selection;
}

final class ReplaceApproval extends ApprovalRequest {
  const ReplaceApproval(this.selection, this.plan);
  final ReplaceSelection selection;
  final ReplaceInstallationPlan plan;
}

final class ShrinkApproval extends ApprovalRequest {
  const ShrinkApproval(this.selection, this.plan);
  final ShrinkSelection selection;
  final ShrinkInstallationPlan plan;
}

/// Resolves true only when the user approved the request.
typedef ApprovalPrompt = Future<bool> Function(ApprovalRequest request);

enum ConfirmOutcome { confirmed, declined, notReady, stale, blocked, failed }

final class ConfirmResult {
  const ConfirmResult(this.outcome, [this.error]);
  final ConfirmOutcome outcome;
  final HelperException? error;
}
