import '../services/helper_protocol.dart';
import 'approved_full_disk_plan.dart';
import 'gpt_disk_snapshot.dart';
import 'manual_installation_plan.dart';
import 'replace_candidate.dart';
import 'standard_storage_layout.dart';

enum ReplaceLeftoverKind { windows, linux }

/// What happens to the boot-loader folder of a system that lived on the
/// replaced partition. Only the helper proves a folder deletable.
enum ReplaceLeftoverAction { delete, hide, keep }

final class ReplaceLeftover {
  const ReplaceLeftover._(this.directory, this.kind, this.action);
  final String directory;
  final ReplaceLeftoverKind kind;
  final ReplaceLeftoverAction action;

  static final _directory = RegExp(r'^[A-Za-z0-9._-]{1,32}$');
  static const maximum = 16;

  factory ReplaceLeftover.fromJson(Object? value) {
    if (value is! Map<String, dynamic> ||
        !exactFields(value, {'directory', 'kind', 'action'})) {
      throw const FormatException('Invalid leftover');
    }
    final directory = value['directory'];
    final kind = ReplaceLeftoverKind.values
        .where((k) => k.name == value['kind'])
        .firstOrNull;
    final action = ReplaceLeftoverAction.values
        .where((a) => a.name == value['action'])
        .firstOrNull;
    if (directory is! String ||
        !_directory.hasMatch(directory) ||
        directory == '.' ||
        directory == '..' ||
        kind == null ||
        action == null) {
      throw const FormatException('Invalid leftover');
    }
    return ReplaceLeftover._(directory, kind, action);
  }

  Map<String, dynamic> get json => {
    'directory': directory,
    'kind': kind.name,
    'action': action.name,
  };
}

/// What the replaced partition held when the plan was validated.
final class ReplacedContent {
  const ReplacedContent._(this.fileSystem, this.fsUuid);
  final String fileSystem;
  final String? fsUuid;

  factory ReplacedContent.fromJson(Object? value) {
    if (value is! Map<String, dynamic> ||
        !exactFields(value, {'fileSystem', 'fsUuid'}) ||
        !replaceFileSystems.contains(value['fileSystem'])) {
      throw const FormatException('Invalid replaced content');
    }
    return ReplacedContent._(
      value['fileSystem'] as String,
      replaceFileSystemUuid(value['fsUuid']),
    );
  }

  Map<String, dynamic> get json => {'fileSystem': fileSystem, 'fsUuid': fsUuid};
}

/// A plan the helper validated: partition N is deleted and its range holds
/// [ESP] -> boot -> root. Nothing here is built from caller input; it is the
/// helper's answer, re-derived and compared before it is believed.
final class ReplaceInstallationPlan {
  ReplaceInstallationPlan._(
    this.manual,
    this.content,
    this.leftovers,
    this.leftoverBytes,
  );

  /// The layout, in the manual plan's terms. Its root takes slot N.
  final ManualInstallationPlan manual;
  final ReplacedContent content;
  final List<ReplaceLeftover> leftovers;

  /// Allocated bytes of the `delete` folders the helper credited to the ESP
  /// budget (0 without one). The install re-measures after deleting them.
  final int leftoverBytes;

  GptPartitionSnapshot get replaced => manual.replaced!;
  int get replacedNumber => replaced.number;
  GptDiskSnapshot get snapshot => manual.snapshot;

  static const _expectedKeys = {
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
    'replaced',
  };

  factory ReplaceInstallationPlan.fromHelper(
    Object? value,
    GptDiskSnapshot snapshot,
  ) {
    if (value is! Map<String, dynamic> ||
        !exactFields(value, {
          ..._expectedKeys,
          'replacedContent',
          'leftovers',
          'leftoverBytes',
        }) ||
        value['mode'] != 'replace' ||
        value['replaced'] is! Map<String, dynamic> ||
        value['leftovers'] is! List) {
      throw const FormatException('Invalid replace plan');
    }
    final layout = {for (final key in _expectedKeys) key: value[key]};
    final number = snapshotInteger(
      (layout['replaced'] as Map<String, dynamic>)['number'],
      1,
      4096,
    );
    final manual = ManualInstallationPlan.build(
      snapshot: snapshot,
      esp: ManualPartitionChoice.fromBinding(layout['esp']),
      boot: ManualPartitionChoice.fromBinding(layout['boot']),
      root: ManualPartitionChoice.fromBinding(layout['root']),
      replacedNumber: number,
    );
    // Every binding, the replaced entry, device and fingerprint, byte for byte.
    if (!samePlanValue(manual.intentJson, layout)) {
      throw const FormatException('Replace layout mismatch');
    }
    final expected = _derivedChoices(snapshot, manual.replaced!);
    if (!samePlanValue(manual.esp.choice.json, expected[0].json) ||
        !samePlanValue(manual.boot.choice.json, expected[1].json) ||
        !samePlanValue(manual.root.choice.json, expected[2].json)) {
      throw const FormatException('Replace layout is not the canonical one');
    }
    final rows = value['leftovers'] as List;
    if (rows.length > ReplaceLeftover.maximum) {
      throw const FormatException('Too many leftovers');
    }
    final leftovers = [for (final row in rows) ReplaceLeftover.fromJson(row)];
    final names = leftovers.map((l) => l.directory).toList();
    final sorted = names.toSet().toList()..sort();
    if (names.length != sorted.length ||
        List.generate(
          names.length,
          (i) => names[i] == sorted[i],
        ).contains(false)) {
      throw const FormatException('Leftovers must be unique and sorted');
    }
    final credit = value['leftoverBytes'];
    if (credit is! int ||
        credit < 0 ||
        credit > 9007199254740991 ||
        (credit != 0 &&
            !leftovers.any((l) => l.action == ReplaceLeftoverAction.delete))) {
      throw const FormatException('Invalid leftover credit');
    }
    return ReplaceInstallationPlan._(
      manual,
      ReplacedContent.fromJson(value['replacedContent']),
      List.unmodifiable(leftovers),
      credit,
    );
  }

  /// [ESP] -> boot -> root, 1 MiB aligned inward, in the freed range only.
  static List<ManualPartitionChoice> _derivedChoices(
    GptDiskSnapshot snapshot,
    GptPartitionSnapshot replaced,
  ) {
    final sector = snapshot.logicalSectorBytes;
    final align = 1024 * 1024 ~/ sector;
    final start = (replaced.startSector + align - 1) ~/ align * align;
    final end = (replaced.endSector + 1) ~/ align * align - 1;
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
  Map<String, dynamic> get json => {
    ...manual.intentJson,
    'replacedContent': content.json,
    'leftovers': [for (final l in leftovers) l.json],
    'leftoverBytes': leftoverBytes,
  };
}
