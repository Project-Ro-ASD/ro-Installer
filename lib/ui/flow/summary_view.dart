import '../../models/detected_systems.dart';
import '../../models/manual_installation_plan.dart';
import '../../state/installer_state.dart';
import '../../widgets/manual_plan_editor.dart';
import '../../widgets/replace_partition_picker.dart';
import '../../widgets/shrink_partition_picker.dart';
import 'approval.dart';
import 'disk_flow_controller.dart';
import 'manual_v2_lines.dart';

/// The one tick the Summary asks for before its destructive button works.
enum SummaryTick { backup, replace, erase }

/// How a Summary line is drawn: what goes, what is made, what stays.
enum SummaryTone { erase, ro, keep, info }

final class SummaryLine {
  const SummaryLine(this.tone, this.text);
  final SummaryTone tone;
  final String text;
}

/// One partition of a manual plan as the approval dialog described it.
String manualRoleLine(
  InstallerState state,
  ManualInstallationPlan plan,
  ManualPartitionBinding part,
) {
  final sector = plan.snapshot.logicalSectorBytes;
  final bytes = (part.endSector - part.startSector + 1) * sector;
  final start = part.startSector * sector / 1048576;
  final end = (part.endSector + 1) * sector / 1048576;
  return '${part.target} · ${(bytes / 1048576).toStringAsFixed(0)} MiB (${start.round()}–${end.round()} MiB) · '
      // Nothing is erased where a new partition is made.
      '${part.isNew ? state.t('manual_new') : '${state.t('manual_existing')} · ${state.t(part.formatOnInstall ? 'manual_erase' : 'manual_reuse')}'}';
}

/// What the Summary shows for the plan that is selected, and which approval
/// request still means the same thing (see [matches]).
///
/// Pure: built from the installer state and the disk flow, no widgets.
final class SummaryView {
  const SummaryView._({
    required this.method,
    required this.intro,
    required this.lines,
    required this.erased,
    required this.tick,
    required this.actionKey,
    required this.liveBlocked,
    required this.planRef,
    required this.systemsFingerprint,
    required this.diskBytes,
    required String? diskPath,
  }) : _diskPath = diskPath;

  final String method;

  /// The facts the old approval dialog opened with (shrink and replace:
  /// disk, partition, size; shrink also what is kept and what Ro-ASD gets),
  /// shown before [lines]. Null for the other methods.
  final String? intro;

  /// What the plan does. A full-disk install's erased systems are in
  /// [erased] (the view lists them above the tick), not repeated here.
  final List<SummaryLine> lines;
  final List<DetectedSystem> erased;
  final SummaryTick? tick;

  /// i18n key of the destructive button's label.
  final String actionKey;

  /// Whether the button erases something (full disk, replace, shrink, a
  /// manual plan that formats a kept partition); only then it is red.
  bool get destructive =>
      method == 'full' ||
      method == 'replace' ||
      method == 'shrink' ||
      tick != null;

  /// The selected disk runs this live session; nothing can be installed.
  final bool liveBlocked;

  /// The plan object the Summary was built for (null for a full disk).
  final Object? planRef;

  /// The systems scan the user saw.
  final String? systemsFingerprint;

  /// The selected disk's size (full disk only).
  final int? diskBytes;
  final String? _diskPath;

  static String _erasedKey(DetectedSystem s) =>
      '${s.disk}|${s.partitionNumber}|${s.partitionGuid}|${s.kind}';

  static List<String> _erasedKeys(List<DetectedSystem> systems) =>
      [for (final s in systems) _erasedKey(s)]..sort();

  /// True while [request] is exactly what this Summary showed: the same
  /// plan object, or, for a full disk, the same disk size, path and list of
  /// erased systems.
  bool matches(ApprovalRequest request) => switch (request) {
    LiveTargetNotice() => false,
    FullDiskApproval(:final identity, :final erasedSystems) =>
      method == 'full' &&
          diskBytes != null &&
          identity.size == diskBytes &&
          identity.path == _diskPath &&
          _sameKeys(_erasedKeys(erasedSystems), _erasedKeys(erased)),
    FreeSpaceApproval(:final plan) =>
      method == 'free_space' && planRef != null && identical(plan, planRef),
    ManualApproval(:final plan) =>
      method == 'manual' && planRef != null && identical(plan, planRef),
    ManualV2Approval(:final selection) =>
      method == 'manual' && planRef != null && identical(selection, planRef),
    ReplaceApproval(:final plan) =>
      method == 'replace' && planRef != null && identical(plan, planRef),
    ShrinkApproval(:final plan) =>
      method == 'shrink' && planRef != null && identical(plan, planRef),
  };

  static bool _sameKeys(List<String> a, List<String> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}

int? _diskSize(Object? value) =>
    value is int ? value : int.tryParse('${value ?? ''}');

/// The Summary for the selected plan, or null while the flow is not ready.
///
/// Ready means the plan for the method is selected and the disk step could
/// continue if the replace/shrink tick were given: those ticks belong to the
/// Summary. Everything else [DiskFlowController.canContinue] checks applies.
SummaryView? summaryFor(InstallerState s, DiskFlowController f) {
  if (!f.summaryReady) return null;
  final details = s.selectedDiskDetails;
  if (details == null || s.selectedDisk.isEmpty) return null;
  final scan = f.systems;
  if (scan == null) return null;
  final isLive = details['isLive'] == true;
  final method = s.partitionMethod;
  String t(String key, [Map<String, String> params = const {}]) =>
      s.t(key, params);
  SummaryLine line(SummaryTone tone, String text) => SummaryLine(tone, text);

  final lines = <SummaryLine>[];
  String? intro;
  var erased = const <DetectedSystem>[];
  SummaryTick? tick;
  String actionKey;
  Object? planRef;
  int? diskBytes;
  String? diskPath;

  switch (method) {
    case 'full':
      diskBytes = _diskSize(details['size']);
      diskPath = s.selectedDisk;
      erased = f.erasedSystems(scan);
      final size = diskBytes == null
          ? ''
          : ' (${(diskBytes / (1024 * 1024 * 1024)).toStringAsFixed(1)} GiB)';
      final disk = '${s.selectedDisk}$size';
      final safe = details['isSafe'] == true;
      lines.add(
        line(
          SummaryTone.erase,
          safe
              ? t('summary_full_intro_safe', {'disk': disk})
              : t('summary_full_intro', {'disk': disk}),
        ),
      );
      lines.add(line(SummaryTone.ro, t('disk_full_plan_summary')));
      tick = SummaryTick.erase;
      actionKey = 'summary_action_erase';
    case 'free_space':
      final plan = s.selectedFreeSpacePlan!;
      planRef = plan;
      final gib =
          ((plan.selectedExtent.endSector -
                      plan.selectedExtent.startSector +
                      1) *
                  plan.snapshot.logicalSectorBytes /
                  (1024 * 1024 * 1024))
              .toStringAsFixed(1);
      lines.add(
        line(
          SummaryTone.ro,
          t('disk_free_space_confirm_body', {
            'disk': plan.snapshot.device.path,
            'size': '$gib GiB',
            'efi': '512 MiB FAT32',
          }),
        ),
      );
      actionKey = 'summary_action_install';
    case 'manual' when s.selectedManualV2 != null:
      final selection = s.selectedManualV2!;
      planRef = selection;
      lines.addAll(manualV2Lines(s, selection));
      final risky = manualV2Risky(selection);
      if (risky) tick = SummaryTick.erase;
      actionKey = risky ? 'm2_install' : 'summary_action_install';
    case 'manual':
      final plan = s.selectedManualPlan!;
      planRef = plan;
      lines.add(line(SummaryTone.info, plan.snapshot.device.path));
      for (final (label, part) in [
        ('EFI', plan.esp),
        ('/boot', plan.boot),
        ('Root', plan.root),
      ]) {
        lines.add(
          line(
            part.isNew
                ? SummaryTone.ro
                : part.formatOnInstall
                ? SummaryTone.erase
                : SummaryTone.keep,
            '$label: ${manualRoleLine(s, plan, part)}',
          ),
        );
      }
      for (final key in manualPlanWarnings(plan)) {
        lines.add(
          line(
            key == 'manual_root_warning' || key == 'manual_esp_warning'
                ? SummaryTone.erase
                : SummaryTone.info,
            t(key),
          ),
        );
      }
      final formatsKept = plan.parts.any((p) => !p.isNew && p.formatOnInstall);
      if (formatsKept) tick = SummaryTick.erase;
      actionKey = formatsKept ? 'manual_install' : 'summary_action_install';
    case 'replace':
      final selection = f.replace!;
      planRef = selection.plan;
      intro = t('replace_confirm_body', {
        'disk': selection.plan.snapshot.device.path,
        'label': replaceLabel(selection.candidate),
        'size': replaceSize(selection.candidate.sizeBytes),
      });
      lines
        ..addAll([
          for (final text in replaceLayoutLines(s, selection.plan))
            line(SummaryTone.ro, text),
          for (final text in replaceSystemWarnings(s, selection.candidate))
            line(SummaryTone.erase, text),
          for (final text in replaceNoteLines(s, selection))
            line(SummaryTone.info, text),
          for (final text in replaceLeftoverLines(s, selection.plan))
            line(SummaryTone.info, text),
        ])
        ..removeWhere((l) => l.text.isEmpty);
      tick = SummaryTick.replace;
      actionKey = 'replace_install';
    case 'shrink':
      final selection = f.shrink!;
      planRef = selection.plan;
      intro = t('shrink_confirm_body', {
        'disk': selection.plan.snapshot.device.path,
        'label': shrinkLabel(selection.candidate),
        'size': replaceSize(selection.candidate.sizeBytes),
        'keep': replaceSize(selection.plan.shrunk.targetBytes),
        'ro': replaceSize(selection.roBytes),
      });
      lines
        ..addAll([
          for (final text in shrinkLayoutLines(s, selection.plan))
            line(SummaryTone.ro, text),
          for (final text in shrinkNoteLines(s, selection))
            line(SummaryTone.info, text),
        ])
        ..removeWhere((l) => l.text.isEmpty);
      tick = SummaryTick.backup;
      actionKey = 'shrink_install';
    default:
      return null;
  }

  return SummaryView._(
    method: method,
    intro: intro,
    lines: List.unmodifiable(lines),
    erased: List.unmodifiable(erased),
    tick: tick,
    actionKey: actionKey,
    liveBlocked: isLive,
    planRef: planRef,
    systemsFingerprint: f.systemsFingerprint,
    diskBytes: diskBytes,
    diskPath: diskPath,
  );
}
