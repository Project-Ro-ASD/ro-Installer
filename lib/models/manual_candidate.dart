import '../services/helper_protocol.dart';
import 'gpt_disk_snapshot.dart';
import 'manual_installation_plan.dart';

enum ManualCandidateState { known, empty, unknown }

/// What the read-only probe saw on one existing partition. Display only: it is
/// not part of a plan, and [usable] only repeats what admission would decide
/// about the filesystem.
final class ManualCandidate {
  const ManualCandidate._(this.state, this.fileSystem, this.label, this.usable);
  final ManualCandidateState state;
  final String? fileSystem, label;
  final bool usable;

  static final _fileSystem = RegExp(r'^[A-Za-z0-9_+.-]{1,20}$');
  static final _label = RegExp(
    r'^[ \p{L}\p{N}\p{P}\p{S}]{1,24}$',
    unicode: true,
  );

  static bool possible(GptPartitionSnapshot partition) =>
      partition.attributesHex == '0000000000000000' &&
      ManualPartitionRole.values
          .map(ManualInstallationPlan.typeGuidOf)
          .contains(partition.typeGuid);

  /// Exactly one row per possible partition of [snapshot], by number.
  static Map<int, ManualCandidate> listFromJson(
    Object? value,
    GptDiskSnapshot snapshot,
  ) {
    final expected = snapshot.partitions.where(possible).toList()
      ..sort((a, b) => a.number.compareTo(b.number));
    if (value is! List || value.length != expected.length) {
      throw const FormatException('Candidate inventory mismatch');
    }
    return {
      for (var i = 0; i < expected.length; i++)
        expected[i].number: ManualCandidate._fromJson(value[i], expected[i]),
    };
  }

  factory ManualCandidate._fromJson(
    Object? value,
    GptPartitionSnapshot partition,
  ) {
    const fields = {'number', 'state', 'fileSystem', 'label', 'usable'};
    if (value is! Map<String, dynamic> ||
        !exactFields(value, fields) ||
        value['number'] is! int ||
        value['number'] != partition.number ||
        value['usable'] is! bool) {
      throw const FormatException('Invalid candidate');
    }
    final usable = value['usable'] as bool;
    final fileSystem = value['fileSystem'], label = value['label'];
    final state = ManualCandidateState.values
        .where((s) => s.name == value['state'])
        .firstOrNull;
    if (state == null) throw const FormatException('Invalid candidate state');
    if (state != ManualCandidateState.known) {
      if (fileSystem != null || label != null || usable) {
        throw const FormatException('Inconsistent candidate');
      }
      return ManualCandidate._(state, null, null, false);
    }
    final accepted = partition.typeGuid == ManualInstallationPlan.espTypeGuid
        ? const {'vfat'}
        : const {'btrfs', 'ext4', 'xfs'};
    if (fileSystem is! String ||
        !_fileSystem.hasMatch(fileSystem) ||
        (usable && !accepted.contains(fileSystem)) ||
        (label != null && (label is! String || !_label.hasMatch(label)))) {
      throw const FormatException('Invalid candidate content');
    }
    return ManualCandidate._(state, fileSystem, label as String?, usable);
  }
}
