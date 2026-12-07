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

SystemsSummary summarizeSystems(DetectedSystems scan, InstallerState state) {
  final target = state.partitionMethod == 'full' ? state.selectedDisk : '';
  final erased = erasedSystems(scan, state);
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
