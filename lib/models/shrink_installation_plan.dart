import '../services/helper_protocol.dart';
import 'approved_full_disk_plan.dart';
import 'gpt_disk_snapshot.dart';
import 'manual_installation_plan.dart';
import 'standard_storage_layout.dart';

/// The NTFS, ext4 or Btrfs partition a shrink install shortens: same start,
/// earlier end. Its tail holds the new layout; its file system is resized by
/// the backend.
final class ShrunkPartition {
  const ShrunkPartition._(
    this.number,
    this.partitionGuid,
    this.startSector,
    this.oldEndSector,
    this.newEndSector,
    this.targetBytes,
    this.resume,
    this.roBytes,
    this.inspectionFingerprint,
    this.fileSystem,
  );
  final int number, startSector, oldEndSector, newEndSector;

  /// The partition's new size in bytes (a whole number of MiB).
  final int targetBytes;

  /// The volume was already shrunk by an earlier attempt of ours: only the
  /// partition entry still has to follow.
  final bool resume;

  /// The Ro-ASD share the user asked for.
  final int roBytes;
  final String partitionGuid, inspectionFingerprint;

  /// 'ntfs', 'ext4' or 'btrfs': which engine resizes it.
  final String fileSystem;
  bool get isNtfs => fileSystem == 'ntfs';

  /// GPT types each file system may be shrunk from (the helper's rule).
  static const sourceTypes = {
    'ntfs': {ManualInstallationPlan.basicDataTypeGuid},
    'ext4': {
      ManualInstallationPlan.rootTypeGuid,
      ManualInstallationPlan.basicDataTypeGuid,
    },
    'btrfs': {
      ManualInstallationPlan.rootTypeGuid,
      ManualInstallationPlan.basicDataTypeGuid,
    },
  };

  static const fields = {
    'number',
    'partitionGuid',
    'startSector',
    'oldEndSector',
    'newEndSector',
    'targetBytes',
    'resume',
    'roBytes',
    'inspectionFingerprint',
    'fileSystem',
  };
  static final _fingerprint = RegExp(r'^[0-9a-f]{64}$');

  factory ShrunkPartition.fromJson(Object? value) {
    if (value is! Map<String, dynamic> ||
        !exactFields(value, fields) ||
        value['resume'] is! bool ||
        !sourceTypes.containsKey(value['fileSystem'])) {
      throw const FormatException('Invalid shrunk partition');
    }
    final start = snapshotInteger(
      value['startSector'],
      0,
      maximumSnapshotBytes,
    );
    final newEnd = snapshotInteger(
      value['newEndSector'],
      start,
      maximumSnapshotBytes,
    );
    final fingerprint = value['inspectionFingerprint'];
    if (fingerprint is! String || !_fingerprint.hasMatch(fingerprint)) {
      throw const FormatException('Invalid shrunk partition fingerprint');
    }
    return ShrunkPartition._(
      snapshotInteger(value['number'], 1, 4096),
      snapshotGuid(value['partitionGuid']),
      start,
      snapshotInteger(value['oldEndSector'], newEnd + 1, maximumSnapshotBytes),
      newEnd,
      snapshotInteger(value['targetBytes'], 1024 * 1024, maximumSnapshotBytes),
      value['resume'] as bool,
      snapshotInteger(value['roBytes'], 1, maximumSnapshotBytes),
      fingerprint,
      value['fileSystem'] as String,
    );
  }

  Map<String, dynamic> get json => {
    'number': number,
    'partitionGuid': partitionGuid,
    'startSector': startSector,
    'oldEndSector': oldEndSector,
    'newEndSector': newEndSector,
    'targetBytes': targetBytes,
    'resume': resume,
    'roBytes': roBytes,
    'inspectionFingerprint': inspectionFingerprint,
    'fileSystem': fileSystem,
  };
}

/// A plan the helper validated: partition N loses its tail and the freed
/// range holds [ESP] -> boot -> root. Nothing here is built from caller input;
/// it is the helper's answer, re-derived and compared before it is believed.
final class ShrinkInstallationPlan {
  ShrinkInstallationPlan._(this.manual, this.shrunk);

  /// The layout, in the manual plan's terms. N is not part of it.
  final ManualInstallationPlan manual;
  final ShrunkPartition shrunk;

  GptDiskSnapshot get snapshot => manual.snapshot;
  int get shrunkNumber => shrunk.number;

  static const _keys = {
    'schemaVersion',
    'layoutVersion',
    'mode',
    'device',
    'tableFingerprint',
    'fileSystem',
    'diskSwap',
    'subvolumes',
    'esp',
    'boot',
    'root',
    'shrunk',
  };

  factory ShrinkInstallationPlan.fromHelper(
    Object? value,
    GptDiskSnapshot snapshot,
  ) {
    if (value is! Map<String, dynamic> ||
        !exactFields(value, _keys) ||
        value['mode'] != 'shrink') {
      throw const FormatException('Invalid shrink plan');
    }
    final shrunk = ShrunkPartition.fromJson(value['shrunk']);
    final sector = snapshot.logicalSectorBytes;
    final old = snapshot.partitions
        .where((p) => p.number == shrunk.number)
        .firstOrNull;
    if (old == null ||
        old.startSector != shrunk.startSector ||
        old.endSector != shrunk.oldEndSector ||
        old.partitionGuid != shrunk.partitionGuid ||
        shrunk.targetBytes % (1024 * 1024) != 0 ||
        shrunk.targetBytes !=
            (shrunk.newEndSector - shrunk.startSector + 1) * sector ||
        shrunk.newEndSector >= old.endSector ||
        // A fresh shrink keeps exactly what the Ro-ASD share leaves.
        (!shrunk.resume &&
            shrunk.targetBytes !=
                ((old.endSector - old.startSector + 1) * sector -
                        shrunk.roBytes) ~/
                    (1024 * 1024) *
                    (1024 * 1024))) {
      throw const FormatException('Shrunk partition does not match its entry');
    }
    final manual = ManualInstallationPlan.build(
      snapshot: snapshot,
      esp: ManualPartitionChoice.fromBinding(value['esp']),
      boot: ManualPartitionChoice.fromBinding(value['boot']),
      root: ManualPartitionChoice.fromBinding(value['root']),
      shrunk: shrunk,
    );
    // Every binding, the shrunk entry, device and fingerprint, byte for byte.
    if (!samePlanValue(manual.intentJson, value)) {
      throw const FormatException('Shrink layout mismatch');
    }
    final expected = _derivedChoices(snapshot, shrunk);
    if (!samePlanValue(manual.esp.choice.json, expected[0].json) ||
        !samePlanValue(manual.boot.choice.json, expected[1].json) ||
        !samePlanValue(manual.root.choice.json, expected[2].json)) {
      throw const FormatException('Shrink layout is not the canonical one');
    }
    return ShrinkInstallationPlan._(manual, shrunk);
  }

  /// [ESP] -> boot -> root, 1 MiB aligned inward, in the freed tail only.
  static List<ManualPartitionChoice> _derivedChoices(
    GptDiskSnapshot snapshot,
    ShrunkPartition shrunk,
  ) {
    final sector = snapshot.logicalSectorBytes;
    final align = 1024 * 1024 ~/ sector;
    final start = (shrunk.newEndSector + 1 + align - 1) ~/ align * align;
    final end = (shrunk.oldEndSector + 1) ~/ align * align - 1;
    final esps = snapshot.partitions
        .where((p) => p.typeGuid == ManualInstallationPlan.espTypeGuid)
        .toList();
    var cursor = start;
    final ManualPartitionChoice esp;
    if (esps.length == 1) {
      esp = ManualPartitionChoice.existing(
        number: esps.single.number,
        formatOnInstall: false,
      );
    } else if (esps.isEmpty) {
      final last = cursor + StandardStorageLayout.espBytes ~/ sector - 1;
      esp = ManualPartitionChoice.create(startSector: cursor, endSector: last);
      cursor = last + 1;
    } else {
      throw const FormatException('Ambiguous ESP');
    }
    final bootEnd = cursor + StandardStorageLayout.bootBytes ~/ sector - 1;
    return [
      esp,
      ManualPartitionChoice.create(startSector: cursor, endSector: bootEnd),
      ManualPartitionChoice.create(startSector: bootEnd + 1, endSector: end),
    ];
  }

  /// Exactly what the helper sends and expects back as the confirmed plan.
  Map<String, dynamic> get json => manual.intentJson;
}
