import '../services/helper_protocol.dart';
import 'approved_full_disk_plan.dart';
import 'gpt_disk_snapshot.dart';
import 'shrink_installation_plan.dart';
import 'standard_storage_layout.dart';

enum ManualPartitionSource { existing, create }

/// A selection, not a device path, filesystem claim or executable operation.
final class ManualPartitionChoice {
  const ManualPartitionChoice.existing({
    required int number,
    required bool formatOnInstall,
  }) : this._(
         ManualPartitionSource.existing,
         number,
         null,
         null,
         formatOnInstall,
       );

  const ManualPartitionChoice.create({
    required int startSector,
    required int endSector,
  }) : this._(ManualPartitionSource.create, null, startSector, endSector, true);

  const ManualPartitionChoice._(
    this.source,
    this.number,
    this.startSector,
    this.endSector,
    this.formatOnInstall,
  );

  final ManualPartitionSource source;
  final int? number, startSector, endSector;
  final bool formatOnInstall;

  factory ManualPartitionChoice.fromJson(Object? value) {
    if (value is! Map<String, dynamic>) {
      throw const FormatException('Invalid manual selection');
    }
    if (value['source'] == 'existing' &&
        exactFields(value, {'source', 'number', 'formatOnInstall'}) &&
        value['formatOnInstall'] is bool) {
      return ManualPartitionChoice.existing(
        number: snapshotInteger(value['number'], 1, 4096),
        formatOnInstall: value['formatOnInstall'] as bool,
      );
    }
    if (value['source'] == 'create' &&
        exactFields(value, {'source', 'startSector', 'endSector'})) {
      final start = snapshotInteger(
        value['startSector'],
        0,
        maximumSnapshotBytes,
      );
      return ManualPartitionChoice.create(
        startSector: start,
        endSector: snapshotInteger(
          value['endSector'],
          start,
          maximumSnapshotBytes,
        ),
      );
    }
    throw const FormatException('Unsupported manual selection');
  }

  /// The selection an approved intent binding was derived from.
  factory ManualPartitionChoice.fromBinding(Object? binding) {
    if (binding is! Map<String, dynamic>) {
      throw const FormatException('Missing manual role');
    }
    return ManualPartitionChoice.fromJson(
      binding['source'] == 'existing'
          ? {
              'source': 'existing',
              'number': binding['number'],
              'formatOnInstall': binding['formatOnInstall'],
            }
          : {
              'source': binding['source'],
              'startSector': binding['startSector'],
              'endSector': binding['endSector'],
            },
    );
  }

  Map<String, dynamic> get json => source == ManualPartitionSource.existing
      ? {
          'source': 'existing',
          'number': number,
          'formatOnInstall': formatOnInstall,
        }
      : {
          'source': 'create',
          'startSector': startSector,
          'endSector': endSector,
        };
}

/// Slots are always allocated in this order.
enum ManualPartitionRole { esp, boot, root }

/// Resolved from the snapshot; callers cannot supply paths, GUIDs or flags.
final class ManualPartitionBinding {
  const ManualPartitionBinding._(
    this.role,
    this.choice,
    this.number,
    this.startSector,
    this.endSector,
    this.existingPartition,
    this.disk,
  );
  final ManualPartitionRole role;
  final ManualPartitionChoice choice;
  final int number, startSector, endSector;
  final GptPartitionSnapshot? existingPartition;
  final String disk;
  bool get isNew => choice.source == ManualPartitionSource.create;
  bool get formatOnInstall => choice.formatOnInstall;
  String get fileSystem => switch (role) {
    ManualPartitionRole.esp => 'fat32',
    ManualPartitionRole.boot => 'ext4',
    ManualPartitionRole.root => 'btrfs',
  };
  String get mountPoint => switch (role) {
    ManualPartitionRole.esp => '/boot/efi',
    ManualPartitionRole.boot => '/boot',
    ManualPartitionRole.root => '/',
  };
  String get typeGuid => ManualInstallationPlan.typeGuidOf(role);
  String get target =>
      '$disk${RegExp(r'[0-9]$').hasMatch(disk) ? 'p' : ''}$number';
  Map<String, dynamic> get json => {
    'source': isNew ? 'create' : 'existing',
    'number': number,
    'startSector': startSector,
    'endSector': endSector,
    'typeGuid': typeGuid,
    if (existingPartition != null)
      'partitionGuid': existingPartition!.partitionGuid,
    if (existingPartition != null)
      'attributesHex': existingPartition!.attributesHex,
    'fileSystem': fileSystem,
    'mountPoint': mountPoint,
    'formatOnInstall': formatOnInstall,
  };
}

enum ManualOperationKind { createPartition, formatPartition, reuseEsp }

final class ManualPlanOperation {
  const ManualPlanOperation._(this.kind, this.partition);
  final ManualOperationKind kind;
  final ManualPartitionBinding partition;
  // Reuse preserves the filesystem, but later boot-file writes still need
  // authoritative admission. It does not mean this partition is untouched.
  bool get destructive => kind != ManualOperationKind.reuseEsp;
  Map<String, dynamic> get json => {
    'type': switch (kind) {
      ManualOperationKind.createPartition => 'create_partition',
      ManualOperationKind.formatPartition => 'format_partition',
      ManualOperationKind.reuseEsp => 'reuse_esp',
    },
    'target': partition.target,
    'destructive': destructive,
    'partition': partition.json,
  };
}

/// Pure planning input. No helper admission, disk access or legacy-state adapter.
/// Filesystem type, ESP capacity and safe reuse require fresh privileged probes.
final class ManualInstallationPlan {
  ManualInstallationPlan._(
    this.snapshot,
    this.esp,
    this.boot,
    this.root, [
    this.replaced,
    this.shrunk,
  ]);
  static const espTypeGuid = 'c12a7328-f81f-11d2-ba4b-00a0c93ec93b';
  static const msrTypeGuid = 'e3c9e316-0b5c-4db8-817d-f92df00215ae';
  static const recoveryTypeGuid = 'de94bba4-06d1-4d40-a16a-bfd50179d6ac';

  /// Never the partition a replace install deletes.
  static const notReplaceableTypes = {
    espTypeGuid,
    msrTypeGuid,
    recoveryTypeGuid,
  };
  static const basicDataTypeGuid = 'ebd0a0a2-b9e5-4433-87c0-68b6b72699c7';
  static const rootTypeGuid = '0fc63daf-8483-4772-8e79-3d69d8477de4';

  /// Plain Linux filesystem, deliberately not XBOOTLDR: systemd would claim it.
  static const bootTypeGuid = rootTypeGuid;
  static String typeGuidOf(ManualPartitionRole role) => switch (role) {
    ManualPartitionRole.esp => espTypeGuid,
    ManualPartitionRole.boot => bootTypeGuid,
    ManualPartitionRole.root => rootTypeGuid,
  };
  static int minimumBytesOf(ManualPartitionRole role) => switch (role) {
    ManualPartitionRole.esp => StandardStorageLayout.espBytes,
    ManualPartitionRole.boot => StandardStorageLayout.bootBytes,
    ManualPartitionRole.root => StandardStorageLayout.temporaryMinimumRootBytes,
  };
  static const maximumOccupiedPartitions = 32;
  final GptDiskSnapshot snapshot;
  final ManualPartitionBinding esp, boot, root;

  /// Set only by a replace plan: the partition whose range holds the new
  /// layout and whose slot becomes the root. It is not part of the layout.
  final GptPartitionSnapshot? replaced;

  /// Set only by a shrink plan: the NTFS partition that keeps its start and
  /// loses its tail. The layout lives in that freed tail; N stays in place.
  final ShrunkPartition? shrunk;
  List<ManualPartitionBinding> get parts => [esp, boot, root];

  factory ManualInstallationPlan.build({
    required GptDiskSnapshot snapshot,
    required ManualPartitionChoice esp,
    required ManualPartitionChoice boot,
    required ManualPartitionChoice root,
    int? replacedNumber,
    ShrunkPartition? shrunk,
  }) {
    if (replacedNumber != null && shrunk != null) {
      throw const FormatException('A plan is either replace or shrink');
    }
    GptPartitionSnapshot? replaced;
    if (shrunk != null) {
      final rows = snapshot.partitions.where((p) => p.number == shrunk.number);
      if (rows.length != 1) {
        throw const FormatException('Shrunk partition is not in the snapshot');
      }
      final source = rows.single;
      if (!ShrunkPartition.sourceTypes[shrunk.fileSystem]!.contains(
            source.typeGuid,
          ) ||
          int.parse(source.attributesHex[15], radix: 16) & 1 != 0 ||
          source.partitionGuid != shrunk.partitionGuid ||
          source.startSector != shrunk.startSector ||
          source.endSector != shrunk.oldEndSector) {
        throw const FormatException('Shrunk partition does not match');
      }
    }
    if (replacedNumber != null) {
      final rows = snapshot.partitions.where((p) => p.number == replacedNumber);
      if (rows.length != 1) {
        throw const FormatException(
          'Replaced partition is not in the snapshot',
        );
      }
      replaced = rows.single;
      // Attribute bit 0 (platform required) is the last hex digit's low bit.
      if (notReplaceableTypes.contains(replaced.typeGuid) ||
          int.parse(replaced.attributesHex[15], radix: 16) & 1 != 0) {
        throw const FormatException('Partition type cannot be replaced');
      }
    }
    if (replaced != null || shrunk != null) {
      final esps = snapshot.partitions
          .where((p) => p.typeGuid == espTypeGuid)
          .map((p) => p.number)
          .toList();
      final expectedEsps = esp.source == ManualPartitionSource.existing
          ? [esp.number]
          : const <int>[];
      if (root.source != ManualPartitionSource.create ||
          boot.source != ManualPartitionSource.create ||
          esps.length != expectedEsps.length ||
          (esps.isNotEmpty && esps.single != expectedEsps.single)) {
        throw const FormatException('Replace needs one ESP and new boot/root');
      }
    }
    if (!root.formatOnInstall || !boot.formatOnInstall) {
      throw const FormatException(
        'Manual boot and root require explicit formatting',
      );
    }
    final additions = [
      esp,
      boot,
      root,
    ].where((c) => c.source == ManualPartitionSource.create).length;
    if (snapshot.partitions.length - (replaced == null ? 0 : 1) + additions >
        maximumOccupiedPartitions) {
      throw const FormatException('Manual plan exceeds probe inventory limit');
    }
    final used = snapshot.partitions.map((p) => p.number).toSet();
    ManualPartitionBinding resolve(
      ManualPartitionRole role,
      ManualPartitionChoice choice,
    ) {
      late final int number, start, end;
      GptPartitionSnapshot? existing;
      if (choice.source == ManualPartitionSource.existing) {
        final selected = snapshot.partitions.where(
          (p) => p.number == choice.number,
        );
        if (selected.length != 1) {
          throw const FormatException(
            'Selected partition is not in this snapshot',
          );
        }
        existing = selected.single;
        // A reused ESP keeps whatever attributes it has: it is never modified.
        final anyAttributes =
            (replaced != null || shrunk != null) &&
            role == ManualPartitionRole.esp;
        if (existing.typeGuid != typeGuidOf(role) ||
            (!anyAttributes && existing.attributesHex != '0000000000000000')) {
          throw const FormatException(
            'Unsupported writable partition type or attributes',
          );
        }
        number = existing.number;
        start = existing.startSector;
        end = existing.endSector;
      } else {
        start = snapshotInteger(
          choice.startSector,
          snapshot.firstUsableSector,
          snapshot.lastUsableSector,
        );
        end = snapshotInteger(
          choice.endSector,
          start,
          snapshot.lastUsableSector,
        );
        final alignment = 1024 * 1024 ~/ snapshot.logicalSectorBytes;
        final inside = replaced != null
            ? start >= replaced.startSector && end <= replaced.endSector
            : shrunk != null
            ? start > shrunk.newEndSector && end <= shrunk.oldEndSector
            : snapshot.freeExtents.any(
                (gap) => start >= gap.startSector && end <= gap.endSector,
              );
        if (start % alignment != 0 || (end + 1) % alignment != 0 || !inside) {
          throw const FormatException(
            'New partition must be aligned inside a current free extent',
          );
        }
        if (replaced != null && role == ManualPartitionRole.root) {
          number = replaced.number;
        } else {
          var slot = 1;
          while (used.contains(slot)) {
            slot++;
          }
          if (slot > snapshot.entryCount) {
            throw const FormatException('No unused GPT slot');
          }
          number = slot;
          used.add(slot);
        }
      }
      final reusedEsp =
          (replaced != null || shrunk != null) &&
          role == ManualPartitionRole.esp &&
          existing != null;
      if (!reusedEsp &&
          (end - start + 1) * snapshot.logicalSectorBytes <
              minimumBytesOf(role)) {
        throw const FormatException(
          'Selected partition is below the safety floor',
        );
      }
      return ManualPartitionBinding._(
        role,
        choice,
        number,
        start,
        end,
        existing,
        snapshot.device.path,
      );
    }

    // Slot allocation is stable regardless of JSON map order or physical order.
    final resolvedEsp = resolve(ManualPartitionRole.esp, esp);
    final resolvedBoot = resolve(ManualPartitionRole.boot, boot);
    final resolvedRoot = resolve(ManualPartitionRole.root, root);
    final ordered = [resolvedEsp, resolvedBoot, resolvedRoot]
      ..sort((a, b) => a.startSector.compareTo(b.startSector));
    if (ordered.map((part) => part.number).toSet().length != ordered.length) {
      throw const FormatException('One partition cannot serve two roles');
    }
    for (var i = 1; i < ordered.length; i++) {
      if (ordered[i].startSector <= ordered[i - 1].endSector) {
        throw const FormatException('Manual roles overlap');
      }
    }
    return ManualInstallationPlan._(
      snapshot,
      resolvedEsp,
      resolvedBoot,
      resolvedRoot,
      replaced,
      shrunk,
    );
  }

  factory ManualInstallationPlan.fromJson(Object? value) {
    if (value is! Map<String, dynamic> ||
        !exactFields(value, {
          'schemaVersion',
          'mode',
          'snapshot',
          'esp',
          'boot',
          'root',
        }) ||
        value['schemaVersion'] is! int ||
        value['schemaVersion'] != 1 ||
        value['mode'] != 'manual') {
      throw const FormatException('Invalid manual plan');
    }
    return ManualInstallationPlan.build(
      snapshot: GptDiskSnapshot.fromV1Json(value['snapshot']),
      esp: ManualPartitionChoice.fromJson(value['esp']),
      boot: ManualPartitionChoice.fromJson(value['boot']),
      root: ManualPartitionChoice.fromJson(value['root']),
    );
  }

  /// Only unselected partitions are untouched, including their filesystems.
  List<GptPartitionSnapshot> get untouchedPartitions => List.unmodifiable(
    snapshot.partitions.where(
      (p) =>
          p.number != replaced?.number &&
          p.number != shrunk?.number &&
          parts.every((part) => p.number != part.existingPartition?.number),
    ),
  );
  List<ManualPlanOperation> get operations => List.unmodifiable([
    for (final part in parts)
      if (part.isNew)
        ManualPlanOperation._(ManualOperationKind.createPartition, part),
    for (final part in parts)
      ManualPlanOperation._(
        part.formatOnInstall
            ? ManualOperationKind.formatPartition
            : ManualOperationKind.reuseEsp,
        part,
      ),
  ]);
  Map<String, dynamic> get intentJson => {
    'schemaVersion': 1,
    'layoutVersion': StandardStorageLayout.layoutVersion,
    'mode': replaced != null
        ? 'replace'
        : shrunk != null
        ? 'shrink'
        : 'manual',
    'device': snapshot.device.json,
    'tableFingerprint': snapshot.tableFingerprint,
    'fileSystem': 'btrfs',
    'diskSwap': false,
    'subvolumes': Map<String, String>.of(StandardStorageLayout.subvolumes),
    'esp': esp.json,
    'boot': boot.json,
    'root': root.json,
    if (replaced != null)
      'replaced': {
        'number': replaced!.number,
        'partitionGuid': replaced!.partitionGuid,
        'startSector': replaced!.startSector,
        'endSector': replaced!.endSector,
        'typeGuid': replaced!.typeGuid,
      },
    if (shrunk != null) 'shrunk': shrunk!.json,
  };
  Map<String, dynamic> get json {
    // The manual wire form cannot carry the replaced or shrunk partition.
    if (replaced != null || shrunk != null) {
      throw StateError('A replace or shrink plan has no manual form');
    }
    return _manualJson;
  }

  Map<String, dynamic> get _manualJson => {
    'schemaVersion': 1,
    'mode': 'manual',
    'snapshot': snapshot.json,
    'esp': esp.choice.json,
    'boot': boot.choice.json,
    'root': root.choice.json,
  };
  bool matchesSnapshot(GptDiskSnapshot current) =>
      samePlanValue(snapshot.json, current.json);
}
