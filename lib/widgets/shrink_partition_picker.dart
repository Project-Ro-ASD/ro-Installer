import '../models/gpt_disk_snapshot.dart';
import '../models/shrink_candidate.dart';
import '../models/shrink_installation_plan.dart';
import '../state/installer_state.dart';
import 'replace_partition_picker.dart' show replaceSize;

/// A candidate, the Ro-ASD size the user picked, the plan the helper made for
/// exactly that, and whether the backup box is ticked for that plan.
final class ShrinkSelection {
  const ShrinkSelection(
    this.candidate,
    this.plan, {
    required this.roBytes,
    this.acknowledged = false,
  });
  final ShrinkCandidate candidate;
  final ShrinkInstallationPlan plan;
  final int roBytes;
  final bool acknowledged;

  ShrinkSelection withAcknowledged(bool value) =>
      ShrinkSelection(candidate, plan, roBytes: roBytes, acknowledged: value);
}

/// How the user names the partition: what it holds, and its slot number.
String shrinkLabel(ShrinkCandidate candidate) {
  final name = candidate.system?.name ?? candidate.label;
  return name == null ? '#${candidate.number}' : '$name #${candidate.number}';
}

/// The text key for a refusal. A dirty or hibernated Linux has its own wording;
/// the Windows ones (chkdsk, Fast Startup) are shown for NTFS rows only.
String shrinkReasonKey(ShrinkCandidate candidate) {
  final reason = candidate.reason!;
  final linux =
      !candidate.isNtfs &&
      (reason == ShrinkReason.dirty || reason == ShrinkReason.hibernated);
  return 'shrink_reason_${reason.wire}${linux ? '_linux' : ''}';
}

/// The file system as shown on a row, e.g. `NTFS`; null when none was read.
String? shrinkFileSystemLabel(ShrinkCandidate candidate) {
  final fs = candidate.fileSystem;
  return fs == null || fs.isEmpty ? null : fs.toUpperCase();
}

/// The Windows recovery partition type; it must stay where it is.
const shrinkRecoveryTypeGuid = 'de94bba4-06d1-4d40-a16a-bfd50179d6ac';

/// A recovery partition is the next one on the disk after partition [number].
bool shrinkRecoveryFollows(GptDiskSnapshot snapshot, int number) {
  final index = snapshot.partitions.indexWhere((p) => p.number == number);
  if (index < 0) return false;
  final start = snapshot.partitions[index].startSector;
  final later = snapshot.partitions.where((p) => p.startSector > start).toList()
    ..sort((a, b) => a.startSector.compareTo(b.startSector));
  return later.isNotEmpty && later.first.typeGuid == shrinkRecoveryTypeGuid;
}

/// Sizes of what the freed range will hold.
List<String> shrinkLayoutLines(
  InstallerState state,
  ShrinkInstallationPlan plan,
) {
  final sector = plan.snapshot.logicalSectorBytes;
  String size(int start, int end) => replaceSize((end - start + 1) * sector);
  final esp = plan.manual.esp;
  return [
    esp.isNew
        ? state.t('replace_layout_esp_new', {
            'size': size(esp.startSector, esp.endSector),
          })
        : state.t('replace_layout_esp_kept', {
            'number': '${esp.number}',
            'size': size(esp.startSector, esp.endSector),
          }),
    state.t('replace_layout_boot', {
      'size': size(plan.manual.boot.startSector, plan.manual.boot.endSector),
    }),
    state.t('replace_layout_root', {
      'size': size(plan.manual.root.startSector, plan.manual.root.endSector),
    }),
  ];
}

/// Notes that go with the plan, in the summary and the confirmation.
List<String> shrinkNoteLines(InstallerState state, ShrinkSelection s) => [
  if (s.candidate.resumable) state.t('shrink_resume_note'),
  if (s.candidate.isNtfs &&
      shrinkRecoveryFollows(s.plan.snapshot, s.candidate.number))
    state.t('shrink_recovery_note'),
  if (s.candidate.isNtfs) state.t('shrink_chkdsk_note'),
  // Hibernation the probe cannot see (encrypted swap, a swap file it cannot
  // read): the user confirms no Linux system is hibernated.
  if (!s.candidate.isNtfs) state.t('shrink_linux_hibernation_check'),
];

