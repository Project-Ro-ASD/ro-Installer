import '../services/helper_protocol.dart';
import 'gpt_disk_snapshot.dart';
import 'manual_candidate.dart';
import 'manual_installation_plan.dart';

/// Why the helper refuses to offer a partition for replacement.
enum ReplaceReason {
  esp('esp'),
  msr('msr'),
  recovery('recovery'),
  required('required'),
  busy('busy'),
  live('live'),
  encrypted('encrypted'),
  lvm('lvm'),
  raid('raid'),
  multiDevice('multi_device'),
  unreadable('unreadable'),
  hibernated('hibernated'),
  tooSmall('too_small'),
  swapActive('swap_active'),
  noSlot('no_slot');

  const ReplaceReason(this.wire);
  final String wire;
}

/// File systems the helper may call replaceable.
const replaceFileSystems = {'ext4', 'xfs', 'btrfs', 'ntfs', 'vfat', 'swap'};
final _fileSystemUuid = RegExp(
  r'^(?:[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}|[0-9a-f]{4}-[0-9a-f]{4}|[0-9a-f]{16})$',
);

/// Null or a lower-case file system UUID, as the helper writes them.
String? replaceFileSystemUuid(Object? value) {
  if (value == null) return null;
  if (value is! String || !_fileSystemUuid.hasMatch(value)) {
    throw const FormatException('Invalid file system UUID');
  }
  return value;
}

/// An operating system the probe recognised on a partition.
final class ReplaceSystem {
  const ReplaceSystem._(this.kind, this.name);

  /// For parsers of other modes that describe the same kind of system.
  const ReplaceSystem.parsed(this.kind, this.name);
  final String kind, name;
}

/// One partition as the helper describes it. Display and selection only: the
/// helper decides again, from fresh evidence, when it validates a plan.
final class ReplaceCandidate {
  const ReplaceCandidate._({
    required this.number,
    required this.sizeBytes,
    required this.typeGuid,
    required this.label,
    required this.fileSystem,
    required this.fsUuid,
    required this.usedBytes,
    required this.system,
    required this.replaceable,
    required this.reason,
    required this.linkedBoot,
  });
  final int number, sizeBytes;
  final int? usedBytes;
  final String typeGuid;
  final String? label, fileSystem, fsUuid, linkedBoot;
  final ReplaceSystem? system;
  final bool replaceable;
  final ReplaceReason? reason;
  bool get selectable => replaceable && reason == null;

  static const fields = {
    'number',
    'sizeBytes',
    'typeGuid',
    'label',
    'fileSystem',
    'fsUuid',
    'usedBytes',
    'system',
    'replaceable',
    'reason',
    'linkedBoot',
  };
  static final _fileSystem = RegExp(r'^[A-Za-z0-9_+.-]{1,20}$');
  static final _label = RegExp('^[${ManualCandidate.labelCharacters}]{1,24}\$');
  static final _name = RegExp('^[${ManualCandidate.labelCharacters}]{1,64}\$');
  static final _guid = RegExp(r'^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$');

  /// Strict: any deviation throws. A row is never half understood.
  factory ReplaceCandidate.fromJson(Object? value) {
    if (value is! Map<String, dynamic> || !exactFields(value, fields)) {
      throw const FormatException('Invalid replace candidate');
    }
    final number = snapshotInteger(value['number'], 1, 4096);
    final size = snapshotInteger(value['sizeBytes'], 1, maximumSnapshotBytes);
    final type = value['typeGuid'];
    if (type is! String || !_guid.hasMatch(type)) {
      throw const FormatException('Invalid replace candidate type');
    }
    String? text(Object? item, RegExp pattern) {
      if (item == null) return null;
      if (item is! String || !pattern.hasMatch(item)) {
        throw const FormatException('Invalid replace candidate text');
      }
      return item;
    }

    final used = value['usedBytes'];
    final rawSystem = value['system'];
    ReplaceSystem? system;
    if (rawSystem != null) {
      if (rawSystem is! Map<String, dynamic> ||
          !exactFields(rawSystem, {'kind', 'name'}) ||
          !const ['windows', 'linux'].contains(rawSystem['kind'])) {
        throw const FormatException('Invalid replace candidate system');
      }
      system = ReplaceSystem._(
        rawSystem['kind'] as String,
        text(rawSystem['name'], _name) ??
            (throw const FormatException('Invalid system name')),
      );
    }
    final replaceable = value['replaceable'];
    final rawReason = value['reason'];
    final reason = rawReason == null
        ? null
        : ReplaceReason.values.where((r) => r.wire == rawReason).firstOrNull;
    if (replaceable is! bool ||
        (rawReason != null && reason == null) ||
        replaceable != (reason == null)) {
      throw const FormatException('Invalid replace candidate verdict');
    }
    final fileSystem = text(value['fileSystem'], _fileSystem);
    if (replaceable && !replaceFileSystems.contains(fileSystem)) {
      throw const FormatException('Replaceable file system not allowed');
    }
    return ReplaceCandidate._(
      number: number,
      sizeBytes: size,
      typeGuid: type,
      label: text(value['label'], _label),
      fileSystem: fileSystem,
      fsUuid: replaceFileSystemUuid(value['fsUuid']),
      usedBytes: used == null
          ? null
          : snapshotInteger(used, 0, maximumSnapshotBytes),
      system: system,
      replaceable: replaceable,
      reason: reason,
      linkedBoot: replaceFileSystemUuid(value['linkedBoot']),
    );
  }
}

/// The table's only ESP, with what a reused ESP would have to hold.
final class ReplaceEspInfo {
  const ReplaceEspInfo._(
    this.number,
    this.sizeBytes,
    this.availableBytes,
    this.requiredBytes,
  );
  final int number, sizeBytes;

  /// Null when the ESP could not be measured (unreadable); the helper then
  /// decides at validation.
  final int? availableBytes, requiredBytes;
  bool get measured => availableBytes != null;

  /// The table's ESP description and reason, checked against [snapshot]. Shared
  /// by every mode that reuses the disk's only ESP.
  static (ReplaceEspInfo?, String?) parse(
    Object? esp,
    Object? espReason,
    GptDiskSnapshot snapshot,
  ) {
    final parts = snapshot.partitions;
    final esps = parts
        .where((p) => p.typeGuid == ManualInstallationPlan.espTypeGuid)
        .toList();
    if (espReason != null && espReason != 'two_esps') {
      throw const FormatException('Unknown ESP reason');
    }
    if ((espReason != null) != (esps.length > 1)) {
      throw const FormatException('ESP reason does not match the table');
    }
    ReplaceEspInfo? info;
    if (esp == null) {
      if (esps.length == 1) throw const FormatException('ESP missing');
    } else {
      if (esp is! Map<String, dynamic> ||
          !exactFields(esp, {'number', 'sizeBytes', 'budget'}) ||
          esps.length != 1 ||
          esp['number'] != esps.single.number ||
          esp['sizeBytes'] !=
              (esps.single.endSector - esps.single.startSector + 1) *
                  snapshot.logicalSectorBytes) {
        throw const FormatException('Invalid ESP description');
      }
      final budget = esp['budget'];
      int? available, required;
      if (budget != null) {
        if (budget is! Map<String, dynamic> ||
            !exactFields(budget, {'availableBytes', 'requiredBytes'})) {
          throw const FormatException('Invalid ESP budget');
        }
        available = snapshotInteger(
          budget['availableBytes'],
          0,
          maximumSnapshotBytes,
        );
        required = snapshotInteger(
          budget['requiredBytes'],
          0,
          maximumSnapshotBytes,
        );
      }
      info = ReplaceEspInfo._(
        esps.single.number,
        esp['sizeBytes'] as int,
        available,
        required,
      );
    }
    return (info, espReason as String?);
  }
}

/// The helper's answer to describe-replace-candidates, checked against the
/// snapshot it was asked about.
final class ReplaceCandidates {
  const ReplaceCandidates._(this.candidates, this.esp, this.espReason);
  final List<ReplaceCandidate> candidates;
  final ReplaceEspInfo? esp;

  /// 'two_esps' when the disk has more than one ESP: nothing is replaceable.
  final String? espReason;

  ReplaceCandidate? candidate(int number) =>
      candidates.where((c) => c.number == number).firstOrNull;

  factory ReplaceCandidates.fromJson(
    Object? rows,
    Object? esp,
    Object? espReason,
    GptDiskSnapshot snapshot,
  ) {
    final parts = [...snapshot.partitions]
      ..sort((a, b) => a.number.compareTo(b.number));
    if (rows is! List || rows.length != parts.length) {
      throw const FormatException('Candidates do not match the table');
    }
    final result = <ReplaceCandidate>[];
    for (var i = 0; i < parts.length; i++) {
      final row = ReplaceCandidate.fromJson(rows[i]);
      final part = parts[i];
      if (row.number != part.number ||
          row.typeGuid != part.typeGuid ||
          row.sizeBytes !=
              (part.endSector - part.startSector + 1) *
                  snapshot.logicalSectorBytes ||
          (row.replaceable &&
              (ManualInstallationPlan.notReplaceableTypes.contains(
                    part.typeGuid,
                  ) ||
                  int.parse(part.attributesHex[15], radix: 16) & 1 != 0))) {
        throw const FormatException('Candidate does not match its partition');
      }
      result.add(row);
    }
    final (info, reason) = ReplaceEspInfo.parse(esp, espReason, snapshot);
    return ReplaceCandidates._(List.unmodifiable(result), info, reason);
  }
}
