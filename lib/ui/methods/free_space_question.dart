import 'package:flutter/material.dart';

import '../../models/free_space_installation_plan.dart';
import '../../state/installer_state.dart';
import '../disk/disk_layout.dart';
import '../disk/layout_marks.dart';
import '../flow/disk_flow_controller.dart';
import '../format.dart';
import '../rehber/rehber_option.dart';
import '../rehber/rehber_scaffold.dart';
import '../ring/ring.dart';
import '../tokens.dart';
import 'layout_ring.dart';

/// "Hangi boş alana kurulsun?": one answer per free gap.
class FreeSpaceQuestionView extends StatelessWidget {
  const FreeSpaceQuestionView({
    super.key,
    required this.flow,
    required this.state,
    required this.answers,
    required this.onContinue,
    required this.onBack,
    required this.busy,
  });

  final DiskFlowController flow;
  final InstallerState state;
  final List<RehberAnswer> answers;
  final VoidCallback? onContinue, onBack;
  final bool busy;

  int _bytes(FreeSpaceInstallationPlan plan) {
    final e = plan.selectedExtent;
    return (e.endSector - e.startSector + 1) * plan.snapshot.logicalSectorBytes;
  }

  String _range(FreeSpaceInstallationPlan plan) {
    final sector = plan.snapshot.logicalSectorBytes;
    final e = plan.selectedExtent;
    String gb(int sectors) =>
        (sectors * sector / (1024 * 1024 * 1024)).toStringAsFixed(1);
    return '${gb(e.startSector)}–${gb(e.endSector + 1)} GB';
  }

  @override
  Widget build(BuildContext context) {
    final plans = flow.freePlans;
    final chosen = state.selectedFreeSpacePlan;
    final enabled = !flow.isConfirming && !busy;
    final disk = state.selectedDisk;
    final entry = disk.isEmpty ? null : flow.layoutOf(disk);
    final layout = entry?.status == LayoutStatus.ready ? entry!.layout : null;
    final marks = [
      if (chosen != null)
        LayoutMark(
          startSector: chosen.selectedExtent.startSector,
          endSector: chosen.selectedExtent.endSector,
          color: RoColors.accent,
          emphasized: true,
        ),
    ];
    final painted = layout == null ? null : paintLayout(layout, marks);

    void tap(int segment) {
      if (painted == null || layout == null || !enabled) return;
      if (segment < 0 || segment >= painted.sliceOf.length) return;
      final index = painted.sliceOf[segment];
      if (index == null) return;
      final slice = layout.slices[index];
      if (slice.kind != LayoutKind.free) return;
      for (final plan in plans) {
        if (plan.selectedExtent.startSector == slice.startSector) {
          flow.selectFreePlan(plan);
          return;
        }
      }
    }

    final ring = RoRing(
      diameter: 420,
      segments: painted?.segments ?? const [RingSegment(1, RoColors.surface)],
      onSegmentTap: painted == null ? null : tap,
      center: chosen == null
          ? null
          : ringCenter(formatGb(_bytes(chosen)), state.t('legend_ro')),
    );

    return RehberScaffold(
      answers: answers,
      title: state.t('free_q_title'),
      subtitle: state.t('disk_free_space_pick_desc'),
      body: RehberStagger(
        children: [
          for (final plan in plans)
            RehberOption(
              key: ValueKey('free-${plan.selectedExtent.startSector}'),
              leading: const Icon(
                Icons.add_to_photos_rounded,
                size: 24,
                color: RoColors.accentSoft,
              ),
              title: formatGb(_bytes(plan)),
              subtitle: _range(plan),
              selected: identical(chosen, plan),
              onTap: enabled ? () => flow.selectFreePlan(plan) : null,
            ),
        ],
      ),
      ring: ring,
      underRing: layout == null
          ? null
          : LayoutLegend(
              entries: [
                ...layoutLegend(state, layout),
                if (chosen != null)
                  (
                    color: RoColors.accent,
                    name: state.t('legend_ro'),
                    bytes: _bytes(chosen),
                  ),
              ],
            ),
      backLabel: state.t('rehber_back'),
      onBack: onBack,
      primaryLabel: state.t('rehber_continue'),
      onPrimary: chosen == null ? null : onContinue,
      primaryBusy: busy,
    );
  }
}
