import '../services/helper_protocol.dart';
import 'gpt_disk_snapshot.dart';
import 'manual_candidate.dart';
import 'manual_installation_plan.dart';
import 'replace_candidate.dart';
import 'shrink_installation_plan.dart';

/// Why the helper refuses to shrink a partition.
enum ShrinkReason {
  bitlocker('bitlocker'),
  hibernated('hibernated'),
  dirty('dirty'),
  unreadable('unreadable'),
  busy('busy'),
  live('live'),
  tooSmall('too_small'),
  noSlot('no_slot'),
  twoEsps('two_esps'),

  /// XFS cannot be made smaller.
  cannotShrink('cannot_shrink'),

  /// A Btrfs file system that spans more than one device.
  multiDevice('multi_device'),

  /// A Btrfs balance or device replace is paused or running.
  busyFs('busy_fs'),

  /// The ESP to be reused already holds EFI/fedora.
  sharesBootDir('shares_boot_dir');

  const ShrinkReason(this.wire);
  final String wire;
}

/// A `clean` volume is shrunk now; a `resumable` one was already shrunk by an
/// earlier attempt of ours and only needs its partition entry finished.
enum ShrinkState {
  clean('clean'),
  resumable('resumable');

  const ShrinkState(this.wire);
  final String wire;
}

/// One NTFS, ext4, Btrfs or XFS partition as the helper describes it. Display
/// and selection only: the helper decides again, from fresh evidence, when it
/// validates a plan.
final class ShrinkCandidate {
  const ShrinkCandidate._({
    required this.number,
    required this.sizeBytes,
    required this.label,
    required this.usedBytes,
    required this.system,
    required this.fileSystem,
    required this.shrinkable,
    required this.reason,
    required this.state,
    required this.minimumBytes,
    required this.keepFloorBytes,
    required this.roMinBytes,
    required this.roMaxBytes,
    required this.roDefaultBytes,
    required this.inspectionFingerprint,
  });
  final int number, sizeBytes;
  final String? label;
  final int? usedBytes;
  final ReplaceSystem? system;

  /// 'ntfs', 'ext4', 'btrfs' or 'xfs'; null when no signature was read (a
  /// busy partition, BitLocker).
  final String? fileSystem;
  final bool shrinkable;
  final ShrinkReason? reason;
  final ShrinkState? state;

  /// What the volume needs at least, what we always leave to the old system,
  /// and the bounds and default of the Ro-ASD share. Null on refused rows.
  final int? minimumBytes,
      keepFloorBytes,
      roMinBytes,
      roMaxBytes,
      roDefaultBytes;

  /// Identifies the facts this row was measured from; the helper compares it.
  final String? inspectionFingerprint;

  bool get selectable => shrinkable && reason == null;
  bool get resumable => state == ShrinkState.resumable;
  bool get isNtfs => fileSystem == 'ntfs';

  static const fields = {
    'number',
    'sizeBytes',
    'label',
    'usedBytes',
    'system',
    'fileSystem',
    'shrinkable',
    'reason',
    'state',
    'minimumBytes',
    'keepFloorBytes',
    'roMinBytes',
    'roMaxBytes',
    'roDefaultBytes',
    'inspectionFingerprint',
  };
  static const mebibyte = 1024 * 1024;
  static final _label = RegExp('^[${ManualCandidate.labelCharacters}]{1,24}\$');
  static final _name = RegExp('^[${ManualCandidate.labelCharacters}]{1,64}\$');
  static final _fingerprint = RegExp(r'^[0-9a-f]{64}$');

  /// Strict: any deviation throws. A row is never half understood.
  factory ShrinkCandidate.fromJson(Object? value) {
    if (value is! Map<String, dynamic> || !exactFields(value, fields)) {
      throw const FormatException('Invalid shrink candidate');
    }
    int? count(String key) => value[key] == null
        ? null
        : snapshotInteger(value[key], 0, maximumSnapshotBytes);
    final label = value['label'];
    if (label != null && (label is! String || !_label.hasMatch(label))) {
      throw const FormatException('Invalid shrink candidate label');
    }
    final rawSystem = value['system'];
    ReplaceSystem? system;
    if (rawSystem != null) {
      final name = rawSystem is Map<String, dynamic> ? rawSystem['name'] : null;
      if (rawSystem is! Map<String, dynamic> ||
          !exactFields(rawSystem, {'kind', 'name'}) ||
          !const ['windows', 'linux'].contains(rawSystem['kind']) ||
          name is! String ||
          !_name.hasMatch(name)) {
        throw const FormatException('Invalid shrink candidate system');
      }
      system = ReplaceSystem.parsed(rawSystem['kind'] as String, name);
    }
    final shrinkable = value['shrinkable'];
    final rawReason = value['reason'];
    final reason = rawReason == null
        ? null
        : ShrinkReason.values.where((r) => r.wire == rawReason).firstOrNull;
    if (shrinkable is! bool ||
        (rawReason != null && reason == null) ||
        shrinkable != (reason == null)) {
      throw const FormatException('Invalid shrink candidate verdict');
    }
    // The helper's rules: only NTFS, ext4 and Btrfs are offered; XFS is
    // exactly cannot_shrink; multi-device and balance refusals are Btrfs/ext4
    // facts; a BitLocker volume has no readable signature.
    final fileSystem = value['fileSystem'];
    final shrinkFs = ShrunkPartition.sourceTypes.containsKey(fileSystem);
    if ((fileSystem != null && fileSystem != 'xfs' && !shrinkFs) ||
        (shrinkable && !shrinkFs) ||
        (fileSystem == 'xfs') != (reason == ShrinkReason.cannotShrink) ||
        ((reason == ShrinkReason.multiDevice ||
                reason == ShrinkReason.busyFs) &&
            (fileSystem != 'ext4' && fileSystem != 'btrfs')) ||
        (reason == ShrinkReason.sharesBootDir && !shrinkFs) ||
        (reason == ShrinkReason.bitlocker && fileSystem != null)) {
      throw const FormatException('Invalid shrink candidate file system');
    }
    final rawState = value['state'];
    final state = rawState == null
        ? null
        : ShrinkState.values.where((s) => s.wire == rawState).firstOrNull;
    if (rawState != null && state == null) {
      throw const FormatException('Invalid shrink candidate state');
    }
    final fingerprint = value['inspectionFingerprint'];
    if (fingerprint != null &&
        (fingerprint is! String || !_fingerprint.hasMatch(fingerprint))) {
      throw const FormatException('Invalid shrink candidate fingerprint');
    }
    final used = count('usedBytes');
    final minimum = count('minimumBytes');
    final floor = count('keepFloorBytes');
    final roMin = count('roMinBytes');
    final roMax = count('roMaxBytes');
    final roDefault = count('roDefaultBytes');
    final size = snapshotInteger(value['sizeBytes'], 1, maximumSnapshotBytes);
    if (shrinkable) {
      // An offered row must be complete and internally consistent.
      if (state == null ||
          minimum == null ||
          floor == null ||
          roMin == null ||
          roMax == null ||
          roDefault == null ||
          fingerprint == null ||
          (state == ShrinkState.clean && used == null) ||
          roMin > roMax ||
          roDefault < roMin ||
          roDefault > roMax ||
          floor % mebibyte != 0 ||
          (state == ShrinkState.clean &&
              (roMin % mebibyte != 0 ||
                  roMax % mebibyte != 0 ||
                  roDefault % mebibyte != 0)) ||
          (state == ShrinkState.resumable &&
              (roMin != roMax || roMin != roDefault)) ||
          floor < minimum ||
          roMax >= size) {
        throw const FormatException('Incomplete shrinkable candidate');
      }
    }
    return ShrinkCandidate._(
      number: snapshotInteger(value['number'], 1, 4096),
      sizeBytes: size,
      label: label as String?,
      usedBytes: used,
      system: system,
      fileSystem: fileSystem as String?,
      shrinkable: shrinkable,
      reason: reason,
      state: state,
      minimumBytes: minimum,
      keepFloorBytes: floor,
      roMinBytes: roMin,
      roMaxBytes: roMax,
      roDefaultBytes: roDefault,
      inspectionFingerprint: fingerprint as String?,
    );
  }
}

/// The Ro-ASD size the helper will be asked for: [requested] rounded down to
/// 1 MiB and kept inside the row's own bounds. A resumable volume has exactly
/// one size, the tail its earlier shrink already freed.
int clampRoBytes(ShrinkCandidate candidate, int requested) {
  final min = candidate.roMinBytes, max = candidate.roMaxBytes;
  if (!candidate.selectable || min == null || max == null) {
    throw ArgumentError('Candidate is not shrinkable');
  }
  if (candidate.resumable) return min;
  final aligned =
      requested ~/ ShrinkCandidate.mebibyte * ShrinkCandidate.mebibyte;
  return aligned < min
      ? min
      : aligned > max
      ? max
      : aligned;
}

/// The helper's answer to describe-shrink-candidates, checked against the
/// snapshot it was asked about.
final class ShrinkCandidates {
  const ShrinkCandidates._(this.candidates, this.esp, this.espReason);
  final List<ShrinkCandidate> candidates;
  final ReplaceEspInfo? esp;

  /// 'two_esps' when the disk has more than one ESP: nothing is shrinkable.
  final String? espReason;

  ShrinkCandidate? candidate(int number) =>
      candidates.where((c) => c.number == number).firstOrNull;

  factory ShrinkCandidates.fromJson(
    Object? rows,
    Object? esp,
    Object? espReason,
    GptDiskSnapshot snapshot,
  ) {
    // Only basic-data and Linux file system entries without the
    // platform-required bit can hold a volume we shrink; the helper lists a
    // subset of them, in slot order, each of a type its file system may use.
    final sources = {
      for (final p in snapshot.partitions)
        if ((p.typeGuid == ManualInstallationPlan.basicDataTypeGuid ||
                p.typeGuid == ManualInstallationPlan.rootTypeGuid) &&
            int.parse(p.attributesHex[15], radix: 16) & 1 == 0)
          p.number: p,
    };
    if (rows is! List || rows.length > sources.length) {
      throw const FormatException('Candidates do not match the table');
    }
    final result = <ShrinkCandidate>[];
    var previous = 0;
    for (final item in rows) {
      final row = ShrinkCandidate.fromJson(item);
      final part = sources[row.number];
      final types = ShrunkPartition.sourceTypes[row.fileSystem];
      if (part == null ||
          row.number <= previous ||
          (types != null && !types.contains(part.typeGuid)) ||
          (row.reason == ShrinkReason.bitlocker &&
              part.typeGuid != ManualInstallationPlan.basicDataTypeGuid) ||
          row.sizeBytes !=
              (part.endSector - part.startSector + 1) *
                  snapshot.logicalSectorBytes) {
        throw const FormatException('Candidate does not match its partition');
      }
      previous = row.number;
      result.add(row);
    }
    final (info, reason) = ReplaceEspInfo.parse(esp, espReason, snapshot);
    // With two ESPs nothing may be offered; with an ESP-less table the
    // helper adds a new one, so this cannot be checked further here.
    if (reason != null && result.any((c) => c.selectable)) {
      throw const FormatException('Shrinkable row with two ESPs');
    }
    return ShrinkCandidates._(List.unmodifiable(result), info, reason);
  }
}
