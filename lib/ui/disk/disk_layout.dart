import 'dart:ui' show Color;

import '../../models/gpt_disk_snapshot.dart';
import '../tokens.dart';

enum LayoutKind { efi, windows, windowsSystem, linux, other, free }

const _linuxGuids = {
  '0fc63daf-8483-4772-8e79-3d69d8477de4',
  '4f68bce3-e8cd-4db1-96e7-fbcaf984b709',
  '933ac7e1-2eb4-4f13-b844-0e14e2aef915',
  'bc13c2ff-59e6-4262-a352-b275fd6f7172',
  '0657fd6d-a4ab-43c4-84e5-0933c84b4f4f',
};

LayoutKind layoutKindFor(String typeGuid) {
  final guid = typeGuid.toLowerCase();
  if (guid == 'c12a7328-f81f-11d2-ba4b-00a0c93ec93b') return LayoutKind.efi;
  if (guid == 'ebd0a0a2-b9e5-4433-87c0-68b6b72699c7') return LayoutKind.windows;
  if (guid == 'e3c9e316-0b5c-4db8-817d-f92df00215ae' ||
      guid == 'de94bba4-06d1-4d40-a16a-bfd50179d6ac') {
    return LayoutKind.windowsSystem;
  }
  if (_linuxGuids.contains(guid)) return LayoutKind.linux;
  return LayoutKind.other;
}

Color layoutColor(LayoutKind kind) => switch (kind) {
  LayoutKind.efi => RoColors.efi,
  LayoutKind.windows => RoColors.windows,
  LayoutKind.windowsSystem => const Color(0xFF2A4F8A),
  LayoutKind.linux => const Color(0xFF4FB39A),
  LayoutKind.other => RoColors.data,
  LayoutKind.free => RoColors.free,
};

final class LayoutSlice {
  const LayoutSlice(
    this.kind,
    this.bytes, {
    this.partitionNumber,
    required this.startSector,
    required this.endSector,
  });
  final LayoutKind kind;
  final int bytes;
  final int? partitionNumber;

  /// First and last (inclusive) logical sector of the slice.
  final int startSector;
  final int endSector;
}

/// Free gaps smaller than this are alignment padding, not usable space.
const _minFreeBytes = 16 * 1024 * 1024;

final class DiskLayout {
  DiskLayout.fromSnapshot(GptDiskSnapshot s)
    : sizeBytes = s.device.size,
      sectorBytes = s.logicalSectorBytes,
      slices = _slices(s);

  const DiskLayout({
    required this.sizeBytes,
    required this.sectorBytes,
    required this.slices,
  });

  final int sizeBytes;
  final int sectorBytes;
  final List<LayoutSlice> slices;

  bool get hasPartitions => slices.any((s) => s.kind != LayoutKind.free);

  Map<LayoutKind, int> get totals {
    final sums = <LayoutKind, int>{};
    for (final kind in LayoutKind.values) {
      final sum = slices
          .where((s) => s.kind == kind)
          .fold<int>(0, (a, s) => a + s.bytes);
      if (sum > 0) sums[kind] = sum;
    }
    return sums;
  }

  static List<LayoutSlice> _slices(GptDiskSnapshot s) {
    final sector = s.logicalSectorBytes;
    final items = <({int start, LayoutSlice slice})>[
      for (final p in s.partitions)
        (
          start: p.startSector,
          slice: LayoutSlice(
            layoutKindFor(p.typeGuid),
            (p.endSector - p.startSector + 1) * sector,
            partitionNumber: p.number,
            startSector: p.startSector,
            endSector: p.endSector,
          ),
        ),
      for (final f in s.freeExtents)
        if ((f.endSector - f.startSector + 1) * sector >= _minFreeBytes)
          (
            start: f.startSector,
            slice: LayoutSlice(
              LayoutKind.free,
              (f.endSector - f.startSector + 1) * sector,
              startSector: f.startSector,
              endSector: f.endSector,
            ),
          ),
    ]..sort((a, b) => a.start.compareTo(b.start));
    return List.unmodifiable(items.map((e) => e.slice));
  }
}

enum LayoutStatus { loading, ready, unavailable }

final class DiskLayoutEntry {
  const DiskLayoutEntry(this.status, [this.layout]);
  final LayoutStatus status;
  final DiskLayout? layout;
}
