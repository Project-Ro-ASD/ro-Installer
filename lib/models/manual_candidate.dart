import '../services/helper_protocol.dart';
import 'gpt_disk_snapshot.dart';
import 'manual_installation_plan.dart';

enum ManualCandidateState { known, unrecognized, unknown, busy }

/// What the read-only probe saw on one existing partition. Display only: it is
/// not part of a plan, and [usable] only repeats what admission would decide
/// about the filesystem.
final class ManualCandidate {
  const ManualCandidate._(this.state, this.fileSystem, this.label, this.usable);
  final ManualCandidateState state;
  final String? fileSystem, label;
  final bool usable;

  /// Same text as LABEL_CHARACTERS in ro_installer_manual.py (a test compares).
  static const labelCharacters =
      r' -~\u00c0-\u024f\u0400-\u0481\u0621-\u063a\u0641-\u064a\u067e\u0686\u0698\u06a9\u06af\u06cc\u3041-\u3096\u30a1-\u30fa\u30fc\u4e00-\u9fff';
  static final _label = RegExp('^[$labelCharacters]{1,24}\$');
  static final _fileSystem = RegExp(r'^[A-Za-z0-9_+.-]{1,20}$');
  static const _unknown = ManualCandidate._(
    ManualCandidateState.unknown,
    null,
    null,
    false,
  );

  /// The partition types the probe describes (ESP, Linux data, Basic data):
  /// the same set as MANUAL_CANDIDATE_TYPES in ro_installer_gpt.py (a test
  /// compares). Basic data since phase 2a / G: an unsigned one may be plain
  /// dm-crypt or VeraCrypt.
  static const candidateTypes = {
    ManualInstallationPlan.espTypeGuid,
    ManualInstallationPlan.rootTypeGuid,
    ManualInstallationPlan.basicDataTypeGuid,
  };

  static bool possible(GptPartitionSnapshot partition) =>
      partition.attributesHex == '0000000000000000' &&
      candidateTypes.contains(partition.typeGuid);

  /// One entry per possible partition of [snapshot]. A row that is not
  /// understood is unknown; it never blocks the others.
  static Map<int, ManualCandidate> listFromJson(
    Object? value,
    GptDiskSnapshot snapshot,
  ) {
    final expected = snapshot.partitions.where(possible).toList()
      ..sort((a, b) => a.number.compareTo(b.number));
    final rows = value is List && value.length == expected.length
        ? value
        : List.filled(expected.length, null);
    return {
      for (var i = 0; i < expected.length; i++)
        expected[i].number: _fromJson(rows[i], expected[i]),
    };
  }

  static ManualCandidate _fromJson(
    Object? value,
    GptPartitionSnapshot partition,
  ) {
    const fields = {'number', 'state', 'fileSystem', 'label', 'usable'};
    if (value is! Map<String, dynamic> ||
        !exactFields(value, fields) ||
        value['number'] is! int ||
        value['number'] != partition.number ||
        value['usable'] is! bool) {
      return _unknown;
    }
    final usable = value['usable'] as bool;
    final fileSystem = value['fileSystem'], label = value['label'];
    final state = ManualCandidateState.values
        .where((s) => s.name == value['state'])
        .firstOrNull;
    if (state != ManualCandidateState.known) {
      return state == null || fileSystem != null || label != null || usable
          ? _unknown
          : ManualCandidate._(state, null, null, false);
    }
    final accepted = partition.typeGuid == ManualInstallationPlan.espTypeGuid
        ? const {'vfat'}
        : const {'btrfs', 'ext4', 'xfs'};
    if (fileSystem is! String ||
        !_fileSystem.hasMatch(fileSystem) ||
        (usable && !accepted.contains(fileSystem))) {
      return _unknown;
    }
    return ManualCandidate._(
      state!,
      fileSystem,
      label is String && _label.hasMatch(label) ? label : null,
      usable,
    );
  }
}
