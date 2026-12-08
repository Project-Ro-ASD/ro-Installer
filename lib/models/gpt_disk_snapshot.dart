import 'dart:convert';

import '../services/helper_protocol.dart';
import 'approved_full_disk_plan.dart';

const maximumSnapshotBytes = 9007199254740991;

/// Probe caps, the helper's (linux/ro_installer_gpt.py): a v1 snapshot holds at
/// most 32 entries in 7168 JSON bytes; a v2 snapshot (manual v2) 64 entries.
/// The v2 JSON cap (32768 bytes) is above the worst case of every bounded field,
/// so only Python measures it (test/scripts/gpt_proof_v2_test.py proves it).
const maximumSnapshotEntriesV1 = 32;
const maximumSnapshotJsonV1 = 7168;
const maximumSnapshotEntriesV2 = 64;
const maximumGptNameUnits = 36;

/// A v2 row's GPT name: the entry's 36 UTF-16 code units without trailing
/// U+0000, kept exactly (Dart strings are UTF-16, like the helper's count).
String snapshotGptName(Object? value) {
  if (value is! String ||
      value.length > maximumGptNameUnits ||
      value.endsWith('\u0000')) {
    throw const FormatException('Invalid GPT name');
  }
  return value;
}

int snapshotInteger(Object? value, int minimum, int maximum) {
  if (value is! int || value < minimum || value > maximum) {
    throw const FormatException('Invalid GPT integer');
  }
  return value;
}

String snapshotGuid(Object? value) {
  if (value is! String ||
      !RegExp(
        r'^[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$',
      ).hasMatch(value) ||
      value.replaceAll(RegExp(r'[-0]'), '').isEmpty) {
    throw const FormatException('Invalid GPT GUID');
  }
  return value.toLowerCase();
}

final class GptPartitionSnapshot {
  const GptPartitionSnapshot._(
    this.number,
    this.startSector,
    this.endSector,
    this.typeGuid,
    this.partitionGuid,
    this.attributesHex,
    this.name,
  );
  final int number, startSector, endSector;
  final String typeGuid, partitionGuid, attributesHex;

  /// The GPT name; v2 snapshots only (null in v1).
  final String? name;
  factory GptPartitionSnapshot.fromJson(
    Object? input, {
    required int entryCount,
    required int firstUsable,
    required int lastUsable,
    bool withName = false,
  }) {
    if (input is! Map<String, dynamic> ||
        !exactFields(input, {
          'number',
          'startSector',
          'endSector',
          'typeGuid',
          'partitionGuid',
          'attributesHex',
          if (withName) 'name',
        })) {
      throw const FormatException('Invalid GPT partition');
    }
    if (withName &&
        (!_lowerGuid(input['typeGuid']) ||
            !_lowerGuid(input['partitionGuid']))) {
      throw const FormatException('Invalid GPT GUID');
    }
    final start = snapshotInteger(
      input['startSector'],
      firstUsable,
      lastUsable,
    );
    final end = snapshotInteger(input['endSector'], start, lastUsable);
    final attrs = input['attributesHex'];
    if (attrs is! String || !RegExp(r'^[0-9a-f]{16}$').hasMatch(attrs)) {
      throw const FormatException('Invalid GPT attributes');
    }
    return GptPartitionSnapshot._(
      snapshotInteger(input['number'], 1, entryCount),
      start,
      end,
      snapshotGuid(input['typeGuid']),
      snapshotGuid(input['partitionGuid']),
      attrs,
      withName ? snapshotGptName(input['name']) : null,
    );
  }
  Map<String, dynamic> get json => {
    'number': number,
    'startSector': startSector,
    'endSector': endSector,
    'typeGuid': typeGuid,
    'partitionGuid': partitionGuid,
    'attributesHex': attributesHex,
    if (name != null) 'name': name,
  };
}

/// The helper accepts lower-case GUIDs only; v2 parsing matches it exactly.
bool _lowerGuid(Object? value) =>
    value is String && !value.contains(RegExp('[A-F]'));

final class FreeSectorExtent {
  const FreeSectorExtent(this.startSector, this.endSector);
  final int startSector, endSector;
  Map<String, dynamic> get json => {
    'startSector': startSector,
    'endSector': endSector,
  };
}

/// What a manual v2 plan is resolved against: a [GptDiskSnapshot] or, for a
/// disk without a usable GPT, an [OtherDiskSnapshot] (new table only).
sealed class DiskTableSnapshot {
  DeviceIdentity get device;
  int get logicalSectorBytes;
  String get tableFingerprint;
  List<GptPartitionSnapshot> get partitions;
  Map<String, dynamic> get json;

  /// Either form of a v2 snapshot, or a v1 GPT snapshot.
  static DiskTableSnapshot fromJson(Object? input) =>
      input is Map<String, dynamic> &&
          input['schemaVersion'] == 2 &&
          input['partitionTable'] == 'other'
      ? OtherDiskSnapshot.fromJson(input)
      : GptDiskSnapshot.fromJson(input);
}

/// A disk without a usable GPT (blank, MBR, hybrid, damaged or beyond the
/// probe's limits). [reason] says which; [kernelPartitions] are the kernel's
/// partitions (`[number, startBytes, sizeBytes]`) and [signature] what the
/// whole disk holds directly (blkid's name: a file system, LUKS, an LVM or
/// RAID member), or null. Its fingerprint covers all of that and the first
/// and last MiB; a new-table plan is bound to it. Only a 'blank' disk is
/// empty.
final class OtherDiskSnapshot implements DiskTableSnapshot {
  OtherDiskSnapshot._(
    this.device,
    this.logicalSectorBytes,
    this.tableFingerprint,
    this.reason,
    List<List<int>> kernelPartitions,
    this.signature,
  ) : kernelPartitions = List.unmodifiable(
        kernelPartitions.map((row) => List<int>.unmodifiable(row)),
      );
  static const reasons = [
    'blank',
    'mbr',
    'hybrid',
    'gpt_invalid',
    'gpt_too_large',
    'unknown',
  ];
  @override
  final DeviceIdentity device;
  @override
  final int logicalSectorBytes;
  @override
  final String tableFingerprint;
  final String reason;
  final List<List<int>> kernelPartitions;
  final String? signature;
  bool get blank => reason == 'blank';
  @override
  List<GptPartitionSnapshot> get partitions => const [];
  factory OtherDiskSnapshot.fromJson(Object? input) {
    if (input is! Map<String, dynamic> ||
        !exactFields(input, {
          'schemaVersion',
          'partitionTable',
          'device',
          'logicalSectorBytes',
          'tableFingerprint',
          'partitions',
          'reason',
          'kernelPartitions',
          'signature',
        }) ||
        input['schemaVersion'] is! int ||
        input['schemaVersion'] != 2 ||
        input['partitionTable'] != 'other' ||
        input['device'] is! Map<String, dynamic> ||
        input['partitions'] is! List ||
        (input['partitions'] as List).isNotEmpty) {
      throw const FormatException('Invalid disk snapshot');
    }
    final device = DeviceIdentity.fromJson(input['device']);
    snapshotInteger(device.size, 1, maximumSnapshotBytes);
    final sector = snapshotInteger(input['logicalSectorBytes'], 512, 4096);
    if (!const [512, 4096].contains(sector) || device.size % sector != 0) {
      throw const FormatException('Unsupported sector geometry');
    }
    final fingerprint = input['tableFingerprint'];
    if (fingerprint is! String ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(fingerprint)) {
      throw const FormatException('Invalid disk fingerprint');
    }
    final reason = input['reason'];
    final signature = input['signature'];
    final kernel = input['kernelPartitions'];
    if (reason is! String ||
        !reasons.contains(reason) ||
        signature != null &&
            (signature is! String ||
                !RegExp(r'^[A-Za-z0-9_+.-]{1,20}$').hasMatch(signature)) ||
        kernel is! List ||
        kernel.length > maximumSnapshotEntriesV2) {
      throw const FormatException('Invalid disk snapshot');
    }
    final rows = <List<int>>[];
    var last = 0;
    for (final row in kernel) {
      if (row is! List ||
          row.length != 3 ||
          row.any((v) => v is! int) ||
          row[0] as int <= last ||
          row[0] as int > 4096 ||
          row[1] as int < 0 ||
          row[1] as int > maximumSnapshotBytes ||
          row[2] as int < 1 ||
          row[2] as int > maximumSnapshotBytes ||
          (row[1] as int) + (row[2] as int) > device.size) {
        throw const FormatException('Invalid kernel partition');
      }
      last = row[0] as int;
      rows.add([row[0] as int, row[1] as int, row[2] as int]);
    }
    if (reason == 'blank' && (signature != null || rows.isNotEmpty)) {
      throw const FormatException('Invalid disk snapshot');
    }
    return OtherDiskSnapshot._(
      device,
      sector,
      fingerprint,
      reason,
      rows,
      signature as String?,
    );
  }
  @override
  Map<String, dynamic> get json => {
    'schemaVersion': 2,
    'partitionTable': 'other',
    'device': device.json,
    'logicalSectorBytes': logicalSectorBytes,
    'tableFingerprint': tableFingerprint,
    'partitions': const <Object>[],
    'reason': reason,
    'kernelPartitions': [for (final row in kernelPartitions) List<int>.of(row)],
    'signature': signature,
  };
}

/// Normalized planning input, not an authorization or an authoritative probe.
/// The future privileged probe must validate both GPT copies/CRCs, kernel
/// topology and device identity, and fingerprint all table metadata.
/// [schemaVersion] 2 (manual v2) adds `partitionTable: gpt` and GPT names.
final class GptDiskSnapshot implements DiskTableSnapshot {
  GptDiskSnapshot._(
    this.schemaVersion,
    this.device,
    this.logicalSectorBytes,
    this.firstUsableSector,
    this.lastUsableSector,
    this.entryCount,
    this.entryBytes,
    this.primaryEntriesLba,
    this.backupEntriesLba,
    this.diskGuid,
    this.tableFingerprint,
    List<GptPartitionSnapshot> partitions,
  ) : partitions = List.unmodifiable(partitions);
  final int schemaVersion;
  @override
  final DeviceIdentity device;
  @override
  final int logicalSectorBytes;
  final int firstUsableSector, lastUsableSector, entryCount, entryBytes;
  final int primaryEntriesLba, backupEntriesLba;
  final String diskGuid;
  @override
  final String tableFingerprint;
  @override
  final List<GptPartitionSnapshot> partitions;

  /// [GptDiskSnapshot.fromJson] for the v1 paths (free space, v1 manual,
  /// replace, shrink, full disk): a v2 snapshot is never one of theirs.
  factory GptDiskSnapshot.fromV1Json(Object? input) {
    final snapshot = GptDiskSnapshot.fromJson(input);
    if (snapshot.schemaVersion != 1) {
      throw const FormatException('A v1 GPT snapshot is required');
    }
    return snapshot;
  }
  factory GptDiskSnapshot.fromJson(Object? input) {
    final version = input is Map<String, dynamic>
        ? input['schemaVersion']
        : null;
    final v2 = version is int && version == 2;
    if (input is! Map<String, dynamic> ||
        !exactFields(input, {
          'schemaVersion',
          if (v2) 'partitionTable',
          'device',
          'logicalSectorBytes',
          'firstUsableSector',
          'lastUsableSector',
          'entryCount',
          'entryBytes',
          'primaryEntriesLba',
          'backupEntriesLba',
          'diskGuid',
          'tableFingerprint',
          'partitions',
        }) ||
        version is! int ||
        (version != 1 && !(v2 && input['partitionTable'] == 'gpt')) ||
        input['device'] is! Map<String, dynamic>) {
      throw const FormatException('Invalid GPT snapshot');
    }
    final device = DeviceIdentity.fromJson(input['device']);
    snapshotInteger(device.size, 1, maximumSnapshotBytes);
    final sector = snapshotInteger(input['logicalSectorBytes'], 512, 4096);
    if (!const [512, 4096].contains(sector) || device.size % sector != 0) {
      throw const FormatException('Unsupported sector geometry');
    }
    final count = snapshotInteger(input['entryCount'], 1, 4096);
    final entryBytes = snapshotInteger(input['entryBytes'], 128, 1024);
    if (!const [128, 256, 512, 1024].contains(entryBytes)) {
      throw const FormatException('Unsupported GPT entry size');
    }
    final arrayBytes = count * entryBytes;
    final reserved =
        ((arrayBytes < 16384 ? 16384 : arrayBytes) + sector - 1) ~/ sector;
    final total = device.size ~/ sector;
    final first = snapshotInteger(
      input['firstUsableSector'],
      2 + reserved,
      total - reserved - 2,
    );
    final last = snapshotInteger(
      input['lastUsableSector'],
      first,
      total - reserved - 2,
    );
    final primary = snapshotInteger(input['primaryEntriesLba'], 2, first);
    final backup = snapshotInteger(
      input['backupEntriesLba'],
      last + 1,
      total - 2,
    );
    if (primary + reserved > first || backup + reserved > total - 1) {
      throw const FormatException(
        'GPT metadata overlaps usable space or headers',
      );
    }
    if (v2 && !_lowerGuid(input['diskGuid'])) {
      throw const FormatException('Invalid GPT GUID');
    }
    final guid = snapshotGuid(input['diskGuid']);
    final fingerprint = input['tableFingerprint'];
    if (fingerprint is! String ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(fingerprint)) {
      throw const FormatException('Invalid table fingerprint');
    }
    final rows = input['partitions'];
    final cap = v2 ? maximumSnapshotEntriesV2 : maximumSnapshotEntriesV1;
    if (rows is! List || rows.length > (count < cap ? count : cap)) {
      throw const FormatException('Invalid GPT inventory');
    }
    final parts = rows
        .map(
          (row) => GptPartitionSnapshot.fromJson(
            row,
            entryCount: count,
            firstUsable: first,
            lastUsable: last,
            withName: v2,
          ),
        )
        .toList();
    final numbers = <int>{};
    final guids = {guid};
    for (final part in parts) {
      if (!numbers.add(part.number) || !guids.add(part.partitionGuid)) {
        throw const FormatException('Duplicate GPT identity');
      }
    }
    parts.sort((a, b) => a.startSector.compareTo(b.startSector));
    for (var i = 1; i < parts.length; i++) {
      if (parts[i].startSector <= parts[i - 1].endSector) {
        throw const FormatException('Overlapping GPT partitions');
      }
    }
    final snapshot = GptDiskSnapshot._(
      version,
      device,
      sector,
      first,
      last,
      count,
      entryBytes,
      primary,
      backup,
      guid,
      fingerprint,
      parts,
    );
    // The helper measures its compact JSON (ASCII only in v1, so the same bytes).
    if (!v2 &&
        utf8.encode(jsonEncode(snapshot.json)).length > maximumSnapshotJsonV1) {
      throw const FormatException('GPT snapshot exceeds output limit');
    }
    return snapshot;
  }
  List<FreeSectorExtent> get freeExtents {
    final result = <FreeSectorExtent>[];
    var cursor = firstUsableSector;
    for (final part in partitions) {
      if (cursor < part.startSector) {
        result.add(FreeSectorExtent(cursor, part.startSector - 1));
      }
      cursor = part.endSector + 1;
    }
    if (cursor <= lastUsableSector) {
      result.add(FreeSectorExtent(cursor, lastUsableSector));
    }
    return List.unmodifiable(result);
  }

  @override
  Map<String, dynamic> get json => {
    'schemaVersion': schemaVersion,
    if (schemaVersion == 2) 'partitionTable': 'gpt',
    'device': device.json,
    'logicalSectorBytes': logicalSectorBytes,
    'firstUsableSector': firstUsableSector,
    'lastUsableSector': lastUsableSector,
    'entryCount': entryCount,
    'entryBytes': entryBytes,
    'primaryEntriesLba': primaryEntriesLba,
    'backupEntriesLba': backupEntriesLba,
    'diskGuid': diskGuid,
    'tableFingerprint': tableFingerprint,
    'partitions': partitions.map((p) => p.json).toList(),
  };
  bool sameAs(GptDiskSnapshot other) => samePlanValue(json, other.json);
}
