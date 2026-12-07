import '../../models/detected_systems.dart';
import '../../state/installer_state.dart';

/// Systems on the target disk that a full-disk install erases. Mirrors the
/// helper: only full mode erases, and only systems on the target disk.
List<DetectedSystem> erasedSystems(
  DetectedSystems scan,
  InstallerState state,
) => state.partitionMethod == 'full'
    ? [
        for (final system in scan.systems)
          if (system.disk == state.selectedDisk) system,
      ]
    : const [];

/// What the detected-systems text says for a scan, as data.
final class SystemsSummary {
  const SystemsSummary({
    required this.erased,
    required this.kept,
    required this.anyUnreadable,
    required this.showNone,
    required this.showMenuVisible,
    required this.showBitLocker,
  });

  final List<DetectedSystem> erased, kept;
  final bool anyUnreadable, showNone, showMenuVisible, showBitLocker;
}

/// [erasesTarget] overrides whether the selected disk is erased (the
/// method question before a method is picked shows nothing as erased).
SystemsSummary summarizeSystems(
  DetectedSystems scan,
  InstallerState state, {
  bool? erasesTarget,
}) {
  final full = erasesTarget ?? state.partitionMethod == 'full';
  final target = full ? state.selectedDisk : '';
  final erased = erasesTarget == null
      ? erasedSystems(scan, state)
      : [
          for (final system in scan.systems)
            if (full && system.disk == state.selectedDisk) system,
        ];
  final kept = [
    for (final system in scan.systems)
      if (!erased.contains(system)) system,
  ];
  // In full mode the target disk is wiped, so its unreadable ESPs are moot.
  final unreadable = [
    for (final entry in scan.unreadable)
      if (target.isEmpty || entry.disk != target) entry,
  ];
  final none = kept.isEmpty && unreadable.isEmpty;
  return SystemsSummary(
    erased: erased,
    kept: kept,
    anyUnreadable: unreadable.isNotEmpty,
    showNone: none,
    showMenuVisible: !none,
    showBitLocker: kept.any((system) => system.kind == 'windows'),
  );
}
