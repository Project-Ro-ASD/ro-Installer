import 'package:flutter/material.dart';

import '../../state/installer_state.dart';
import '../flow/approval_dialogs.dart';
import '../flow/disk_flow_controller.dart';
import '../flow/systems_summary.dart';
import '../tokens.dart';

/// What is on the machine, in the Rehber style: muted lines without a panel
/// and a "Yeniden tara" button.
class SystemsBlock extends StatelessWidget {
  const SystemsBlock({super.key, required this.flow});
  final DiskFlowController flow;

  static const _muted = TextStyle(
    fontSize: 13,
    height: 1.45,
    color: RoColors.muted,
  );

  @override
  Widget build(BuildContext context) {
    final InstallerState state = flow.state;
    final scan = flow.systems;
    final children = <Widget>[];
    if (scan != null) {
      final summary = summarizeSystems(scan, state);
      if (summary.erased.isNotEmpty) {
        children
          ..add(ErasedSystemsList(state: state, systems: summary.erased))
          ..add(const SizedBox(height: 6));
      }
      if (summary.kept.isNotEmpty) {
        children.add(Text(state.t('systems_kept'), style: _muted));
        for (final system in summary.kept) {
          children.add(
            Text(
              system.label,
              style: const TextStyle(fontSize: 13, color: RoColors.text),
            ),
          );
        }
        children.add(const SizedBox(height: 6));
      }
      if (summary.showNone) {
        children.add(Text(state.t('systems_none'), style: _muted));
      } else {
        if (summary.anyUnreadable) {
          children.add(Text(state.t('systems_unreadable'), style: _muted));
        }
        if (summary.showMenuVisible) {
          children.add(Text(state.t('systems_menu_visible'), style: _muted));
        }
      }
      if (summary.showBitLocker) {
        children
          ..add(const SizedBox(height: 6))
          ..add(Text(state.t('systems_bitlocker_note'), style: _muted));
      }
    } else if (flow.systemsFailed) {
      children.add(Text(state.t('systems_probe_failed'), style: _muted));
    } else {
      children.add(
        const SizedBox(
          width: 16,
          height: 16,
          child: CircularProgressIndicator(strokeWidth: 2),
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                state.t('systems_title'),
                style: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w700,
                  color: RoColors.accentSoft,
                ),
              ),
            ),
            TextButton.icon(
              onPressed: flow.systemsLoading || flow.isConfirming
                  ? null
                  : flow.probeSystems,
              icon: const Icon(Icons.refresh_rounded, size: 16),
              label: Text(state.t('systems_rescan')),
              style: TextButton.styleFrom(foregroundColor: RoColors.accentSoft),
            ),
          ],
        ),
        ...children,
      ],
    );
  }
}
