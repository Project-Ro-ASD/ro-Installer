import 'package:ro_installer/models/gpt_disk_snapshot.dart';
import 'package:ro_installer/models/manual_candidate.dart';
import 'package:ro_installer/ui/flow/manual_v2_draft.dart';

const gibBytes = 1024 * 1024 * 1024;
const espType = 'c12a7328-f81f-11d2-ba4b-00a0c93ec93b';
const msrType = 'e3c9e316-0b5c-4db8-817d-f92df00215ae';
const dataType = 'ebd0a0a2-b9e5-4433-87c0-68b6b72699c7';
const linuxType = '0fc63daf-8483-4772-8e79-3d69d8477de4';
const swapType = '0657fd6d-a4ab-43c4-84e5-0933c84b4f4f';

/// A v2 GPT snapshot of a 256 GiB disk: [rows] are
/// (number, startMiB, sizeMiB, type, name).
Map<String, dynamic> snapshotV2(
  List<(int, int, int, String, String)> rows, {
  int sizeGiB = 256,
  String fingerprint =
      'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
  String path = '/dev/vda',
}) {
  final total = sizeGiB * 1024 * 2048; // sectors
  return {
    'schemaVersion': 2,
    'partitionTable': 'gpt',
    'device': {
      'path': path,
      'majorMinor': '252:0',
      'size': sizeGiB * gibBytes,
      'diskSequence': 11,
    },
    'logicalSectorBytes': 512,
    'firstUsableSector': 2048,
    'lastUsableSector': total - 2048,
    'entryCount': 128,
    'entryBytes': 128,
    'primaryEntriesLba': 2,
    'backupEntriesLba': total - 2047,
    'diskGuid': '11111111-1111-1111-1111-111111111111',
    'tableFingerprint': fingerprint,
    'partitions': [
      for (final (n, start, size, type, name) in rows)
        {
          'number': n,
          'startSector': start * 2048,
          'endSector': (start + size) * 2048 - 1,
          'typeGuid': type,
          'partitionGuid':
              '${n.toString().padLeft(8, '0')}-2222-2222-2222-222222222222',
          'attributesHex': '0000000000000000',
          'name': name,
        },
    ],
  };
}

/// Windows disk: ESP 100 MiB, MSR 16 MiB, C: 100 GiB (NTFS), the rest free.
GptDiskSnapshot windowsDisk() => GptDiskSnapshot.fromJson(
  snapshotV2([
    (1, 1, 100, espType, 'EFI system partition'),
    (2, 101, 16, msrType, 'Microsoft reserved'),
    (3, 117, 102400, dataType, 'Basic data partition'),
  ]),
);

/// Old Linux disk: ESP 600 MiB, root ext4 80 GiB, old home ext4, swap.
GptDiskSnapshot linuxDisk() => GptDiskSnapshot.fromJson(
  snapshotV2([
    (1, 1, 600, espType, 'EFI'),
    (2, 601, 81920, linuxType, 'old root'),
    (3, 82521, 150000, linuxType, 'Old Home'),
    (4, 232521, 8192, swapType, 'swap'),
  ], sizeGiB: 512),
);

Map<int, ManualCandidate> candidatesFor(
  GptDiskSnapshot snapshot,
  Map<int, String?> fileSystems, {
  Map<int, String?> labels = const {},
}) => ManualCandidate.listFromJson([
  for (final p
      in snapshot.partitions.where(ManualCandidate.possible).toList()
        ..sort((a, b) => a.number.compareTo(b.number)))
    {
      'number': p.number,
      'state': fileSystems[p.number] == null ? 'unrecognized' : 'known',
      'fileSystem': fileSystems[p.number],
      'label': labels[p.number],
      'usable': const {
        'vfat',
        'ext4',
        'btrfs',
        'xfs',
      }.contains(fileSystems[p.number]),
    },
], snapshot);

ManualV2Draft windowsDraft({Set<int> foreign = const {}}) {
  final s = windowsDisk();
  return ManualV2Draft(
    snapshot: s,
    candidates: candidatesFor(s, {1: 'vfat', 3: 'ntfs'}),
    foreignEsps: foreign,
  );
}

ManualV2Draft linuxDraft() {
  final s = linuxDisk();
  return ManualV2Draft(
    snapshot: s,
    candidates: candidatesFor(
      s,
      {1: 'vfat', 2: 'ext4', 3: 'ext4'},
      labels: {3: 'home'},
    ),
  );
}

/// A disk whose only partition fills it (nothing to fill).
GptDiskSnapshot fullDisk() => GptDiskSnapshot.fromJson(
  snapshotV2([(1, 1, 256 * 1024 - 2, dataType, 'data')]),
);
