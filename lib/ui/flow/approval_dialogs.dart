import 'package:flutter/material.dart';

import '../../state/installer_state.dart';
import '../../models/detected_systems.dart';
import '../../models/manual_installation_plan.dart';
import '../../theme/app_theme.dart';
import '../../widgets/helper_error_text.dart';
import '../../widgets/manual_plan_editor.dart';
import '../../widgets/nebula_ui.dart';
import '../../widgets/replace_partition_picker.dart';
import '../../widgets/shrink_partition_picker.dart';
import 'approval.dart';
import 'manual_v2_lines.dart';

/// The decision dialog for each approval request (texts unchanged).
Future<bool> showApprovalDialog(
  BuildContext context,
  InstallerState state,
  ApprovalRequest request,
) async {
  // The page left while the helper answered: nobody can approve.
  if (!context.mounted) return false;
  switch (request) {
    case LiveTargetNotice():
      await _showDecisionDialog(
        context,
        accent: Colors.redAccent,
        icon: Icons.warning_amber_rounded,
        title: state.t('disk_live_target_title'),
        message: state.t('disk_live_target_body'),
        confirmLabel: state.t('ok'),
        cancelLabel: state.t('cancel'),
        showCancel: false,
      );
      return false;
    case FullDiskApproval(:final identity, :final isSafe, :final erasedSystems):
      final selectedPath = state.selectedDisk;
      final disk =
          '$selectedPath (${(identity.size / (1024 * 1024 * 1024)).toStringAsFixed(1)} GiB)';
      return await _showDecisionDialog(
            context,
            accent: isSafe ? const Color(0xFF6BE7B1) : Colors.redAccent,
            icon: isSafe ? Icons.science_rounded : Icons.delete_forever_rounded,
            title: isSafe
                ? state.t('disk_safe_confirm_title')
                : state.t('disk_danger_confirm_title'),
            message:
                '${isSafe ? state.t('disk_safe_confirm_body', {'disk': disk}) : state.t('disk_danger_confirm_body', {'disk': disk})}\n\n${state.t('disk_full_plan_summary')}',
            confirmLabel: isSafe
                ? state.t('disk_safe_confirm_action')
                : state.t('disk_danger_confirm_action'),
            cancelLabel: state.t('cancel'),
            extra: ErasedSystemsList(state: state, systems: erasedSystems),
          ) ==
          true;
    case FreeSpaceApproval(:final plan):
      final size =
          ((plan.selectedExtent.endSector -
                      plan.selectedExtent.startSector +
                      1) *
                  plan.snapshot.logicalSectorBytes /
                  (1024 * 1024 * 1024))
              .toStringAsFixed(1);
      return await _showDecisionDialog(
            context,
            accent: const Color(0xFF6BE7B1),
            icon: Icons.add_to_photos_rounded,
            title: state.t('disk_free_space_confirm_title'),
            message: state.t('disk_free_space_confirm_body', {
              'disk': plan.snapshot.device.path,
              'size': '$size GiB',
              'efi': '512 MiB FAT32',
            }),
            confirmLabel: state.t('disk_free_space_confirm_action'),
            cancelLabel: state.t('cancel'),
          ) ==
          true;
    case ManualApproval(:final plan):
      String describe(ManualPartitionBinding part) {
        final bytes =
            (part.endSector - part.startSector + 1) *
            plan.snapshot.logicalSectorBytes;
        final start =
            part.startSector * plan.snapshot.logicalSectorBytes / 1048576;
        final end =
            (part.endSector + 1) * plan.snapshot.logicalSectorBytes / 1048576;
        return '${part.target} · ${(bytes / 1048576).toStringAsFixed(0)} MiB (${start.round()}–${end.round()} MiB) · '
            // Nothing is erased where a new partition is made.
            '${part.isNew ? state.t('manual_new') : '${state.t('manual_existing')} · ${state.t(part.formatOnInstall ? 'manual_erase' : 'manual_reuse')}'}';
      }

      return await _showDecisionDialog(
            context,
            accent: Colors.orangeAccent,
            icon: Icons.tune_rounded,
            title: state.t('manual_confirm'),
            message:
                '${plan.snapshot.device.path}\nEFI: ${describe(plan.esp)}\n'
                '/boot: ${describe(plan.boot)}\nRoot: ${describe(plan.root)}\n\n'
                '${manualPlanWarnings(plan).map(state.t).join('\n')}',
            confirmLabel: state.t(
              plan.parts.any((p) => !p.isNew && p.formatOnInstall)
                  ? 'manual_install'
                  : 'manual_install_new',
            ),
            cancelLabel: state.t('cancel'),
          ) ==
          true;
    case ManualV2Approval(:final selection):
      final risky = manualV2Risky(selection);
      return await _showDecisionDialog(
            context,
            accent: risky ? Colors.redAccent : Colors.orangeAccent,
            icon: Icons.tune_rounded,
            title: state.t('manual_confirm'),
            message: [
              for (final line in manualV2Lines(state, selection)) line.text,
            ].join('\n'),
            confirmLabel: state.t(risky ? 'm2_install' : 'manual_install_new'),
            cancelLabel: state.t('cancel'),
          ) ==
          true;
    case ReplaceApproval(:final selection, :final plan):
      final candidate = selection.candidate;
      final message = [
        state.t('replace_confirm_body', {
          'disk': plan.snapshot.device.path,
          'label': replaceLabel(candidate),
          'size': replaceSize(candidate.sizeBytes),
        }),
        replaceLayoutLines(state, plan).join('\n'),
        ...replaceSystemWarnings(state, candidate),
        ...replaceNoteLines(state, selection),
        replaceLeftoverLines(state, plan).join('\n'),
      ].where((part) => part.isNotEmpty).join('\n\n');
      return await _showDecisionDialog(
            context,
            accent: Colors.redAccent,
            icon: Icons.swap_horiz_rounded,
            title: state.t('replace_confirm_title'),
            message: message,
            confirmLabel: state.t('replace_install'),
            cancelLabel: state.t('cancel'),
          ) ==
          true;
    case ShrinkApproval(:final selection, :final plan):
      final candidate = selection.candidate;
      final message = [
        state.t('shrink_confirm_body', {
          'disk': plan.snapshot.device.path,
          'label': shrinkLabel(candidate),
          'size': replaceSize(candidate.sizeBytes),
          'keep': replaceSize(plan.shrunk.targetBytes),
          'ro': replaceSize(selection.roBytes),
        }),
        shrinkLayoutLines(state, plan).join('\n'),
        ...shrinkNoteLines(state, selection),
      ].where((part) => part.isNotEmpty).join('\n\n');
      return await _showDecisionDialog(
            context,
            accent: Colors.redAccent,
            icon: Icons.compress_rounded,
            title: state.t('shrink_confirm_title'),
            message: message,
            confirmLabel: state.t('shrink_install'),
            cancelLabel: state.t('cancel'),
          ) ==
          true;
  }
}

Future<bool?> _showDecisionDialog(
  BuildContext context, {
  required Color accent,
  required IconData icon,
  required String title,
  required String message,
  required String confirmLabel,
  required String cancelLabel,
  bool showCancel = true,
  Widget? extra,
}) {
  return showDialog<bool>(
    context: context,
    builder: (dialogContext) {
      return Dialog(
        backgroundColor: Colors.transparent,
        insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 520),
          child: NebulaPanel(
            padding: const EdgeInsets.all(28),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Container(
                    width: 58,
                    height: 58,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: accent.withValues(alpha: 0.14),
                    ),
                    child: Icon(icon, color: accent, size: 28),
                  ),
                  const SizedBox(height: 18),
                  Text(
                    title,
                    style: Theme.of(
                      context,
                    ).textTheme.headlineSmall?.copyWith(color: accent),
                  ),
                  const SizedBox(height: 14),
                  Text(
                    message,
                    style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                      color: context.installerVisuals.mutedForeground,
                      height: 1.45,
                    ),
                  ),
                  if (extra != null) ...[const SizedBox(height: 14), extra],
                  const SizedBox(height: 22),
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (showCancel)
                        NebulaSecondaryButton(
                          label: cancelLabel,
                          icon: Icons.close_rounded,
                          onPressed: () => Navigator.pop(dialogContext, false),
                        ),
                      if (showCancel) const SizedBox(height: 12),
                      NebulaPrimaryButton(
                        label: confirmLabel,
                        icon: Icons.arrow_forward_rounded,
                        onPressed: () => Navigator.pop(dialogContext, true),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    },
  );
}

/// The snackbar for a confirm result that needs one (texts unchanged).
void reportConfirmResult(
  BuildContext context,
  InstallerState state,
  ConfirmResult result,
) {
  switch (result.outcome) {
    case ConfirmOutcome.notReady
        when state.selectedDisk.isEmpty || state.selectedDiskDetails == null:
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(state.t('disk_missing_target')),
          backgroundColor: Colors.orange,
        ),
      );
    case ConfirmOutcome.failed when result.error != null:
      final error = result.error!;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            state.partitionMethod == 'manual'
                ? helperErrorText(state, error)
                : '${state.t('helper_error')} (${error.code})',
          ),
        ),
      );
    default:
      break;
  }
}

/// The red list of systems a full-disk install erases.
class ErasedSystemsList extends StatelessWidget {
  const ErasedSystemsList({
    super.key,
    required this.state,
    required this.systems,
  });
  final InstallerState state;
  final List<DetectedSystem> systems;

  @override
  Widget build(BuildContext context) {
    if (systems.isEmpty) return const SizedBox.shrink();
    final style = Theme.of(
      context,
    ).textTheme.bodyMedium?.copyWith(color: Colors.redAccent, height: 1.45);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(state.t('systems_erased'), style: style),
        for (final system in systems) Text(system.label, style: style),
      ],
    );
  }
}
