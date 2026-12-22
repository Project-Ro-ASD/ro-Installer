import '../models/replace_candidate.dart';
import '../models/replace_installation_plan.dart';
import '../state/installer_state.dart';

/// A candidate the helper validated into a plan, and whether the user has
/// ticked the second confirmation for exactly that plan.
final class ReplaceSelection {
  const ReplaceSelection(
    this.candidate,
    this.plan, {
    this.others = const [],
    this.acknowledged = false,
  });
  final ReplaceCandidate candidate;

  /// The disk's other partitions, to name what this system also uses.
  final List<ReplaceCandidate> others;
  final ReplaceInstallationPlan plan;
  final bool acknowledged;

  ReplaceSelection withAcknowledged(bool value) =>
      ReplaceSelection(candidate, plan, others: others, acknowledged: value);
}

/// "12.0 GiB" from one GiB up, whole MiB below (as the other confirmations).
String replaceSize(int bytes) => bytes >= 1073741824
    ? '${(bytes / 1073741824).toStringAsFixed(1)} GiB'
    : '${(bytes / 1048576).toStringAsFixed(0)} MiB';

/// How the user names the partition: what it holds, and its slot number.
String replaceLabel(ReplaceCandidate candidate) {
  final name = candidate.system?.name ?? candidate.label;
  return name == null ? '#${candidate.number}' : '$name #${candidate.number}';
}

/// The old Fedora/Ro-ASD folder cannot be proven to belong to the replaced
/// partition: the backend refuses, so the user is told before.
bool replaceFedoraTaken(ReplaceInstallationPlan plan) => plan.leftovers.any(
  (l) =>
      l.directory.toLowerCase() == 'fedora' &&
      l.action == ReplaceLeftoverAction.keep,
);

/// Sizes of what the freed range will hold.
List<String> replaceLayoutLines(
  InstallerState state,
  ReplaceInstallationPlan plan,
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

/// What happens to each boot-loader folder of the removed system.
List<String> replaceLeftoverLines(
  InstallerState state,
  ReplaceInstallationPlan plan,
) => [
  for (final leftover in plan.leftovers)
    state.t(
      switch (leftover.action) {
        ReplaceLeftoverAction.delete => 'replace_leftover_delete',
        // Proven to be the erased system's own: the install rewrites it.
        ReplaceLeftoverAction.hide
            when leftover.directory.toLowerCase() == 'fedora' =>
          'replace_leftover_reuse',
        ReplaceLeftoverAction.hide => 'replace_leftover_hide',
        ReplaceLeftoverAction.keep => 'replace_leftover_keep',
      },
      {'name': leftover.directory},
    ),
];

/// Extra warnings when the partition holds an operating system.
List<String> replaceSystemWarnings(
  InstallerState state,
  ReplaceCandidate candidate,
) {
  final system = candidate.system;
  if (system == null) return const [];
  return [
    state.t('replace_os_warning', {'system': system.name}),
    if (system.kind == 'windows') state.t('replace_windows_firmware_note'),
  ];
}

/// What else the removed system touches: the partition its /boot lives on
/// (kept), and old Ro-ASD partitions that stay.
List<String> replaceNoteLines(InstallerState state, ReplaceSelection s) {
  final linked = s.candidate.linkedBoot;
  final boot = linked == null
      ? null
      : s.others
            .where((o) => o.number != s.candidate.number && o.fsUuid == linked)
            .firstOrNull;
  final old = [
    for (final o in s.others)
      if (o.number != s.candidate.number &&
          o.number != boot?.number && // named by the line above it
          (o.label?.startsWith('RoASD_') ?? false))
        '#${o.number} ${o.label}',
  ];
  return [
    if (linked != null)
      boot == null
          ? state.t('replace_linked_boot_missing')
          : state.t('replace_linked_boot', {'n': '${boot.number}'}),
    if (old.isNotEmpty) state.t('replace_kept_roasd', {'list': old.join(', ')}),
  ];
}

