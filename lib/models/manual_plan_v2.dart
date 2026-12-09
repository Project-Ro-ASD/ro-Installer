import '../services/helper_protocol.dart';
import 'approved_full_disk_plan.dart';
import 'gpt_disk_snapshot.dart';
import 'manual_installation_plan.dart';
import 'standard_storage_layout.dart';

/// Manual plan v2 (schemaVersion 2): a user-defined layout.
///
/// Pure planning: canonical request, sector placement, slot numbers, type GUIDs
/// and attributes. No probes, admission or proof. The helper's
/// `manual_request_v2`/`manual_plan_v2` (linux/ro_installer_gpt.py) make the
/// same checks in the same order and reject with the same [ManualPlanV2Error]
/// codes; test/scripts/manual_plan_v2_parity.py proves it. The schema is
/// documented in outputs/ui-review/manual-v2/progress.md (Task 1).
final class ManualPlanV2Error extends FormatException {
  const ManualPlanV2Error(super.message);
  String get code => message;
}

enum ManualV2Kind { create, delete, format, keep, resize }

abstract final class ManualPlanV2Rules {
  static const mib = 1024 * 1024;
  static const maxMib = maximumSnapshotBytes ~/ mib;
  static const maxOperations = 64;

  /// Phase 2a / D: mount points where a partition kept unformatted must be
  /// proven empty by the helper (the copy writes the new system there).
  static const emptyProofMountPoints = {'/', '/boot', '/var'};

  /// Final entries of a plan and entries of a v2 snapshot (Task 2 raised it
  /// from 32). The size caps below are the helper's V2_MAX_* constants
  /// (linux/ro_installer_gpt.py); the parity test reads them from Python.
  static const maxPartitions = maximumSnapshotEntriesV2;
  static const maxSnapshotJson = 32768;
  static const maxOwnedSlots = 128;
  static const maxOwnedJson = 32768;
  static const maxProofJson = 40960;
  static const maxRequestJson = 65536;
  static const maxPlanJson = 98304;
  static const maxMessageBytes = 131072;
  static const maxBackendBytes = 262144;
  static const keys = {
    'delete': {'kind', 'number'},
    'keep': {'kind', 'number', 'fileSystem', 'mountPoint', 'mountOptions'},
    'resize': {
      'kind',
      'number',
      'sizeMiB',
      'fileSystem',
      'mountPoint',
      'mountOptions',
    },
    'format': {
      'kind',
      'number',
      'fileSystem',
      'mountPoint',
      'label',
      'mountOptions',
      'gptName',
      'flags',
      'reservedPercent',
    },
    'create': {
      'kind',
      'startMiB',
      'sizeMiB',
      'fileSystem',
      'mountPoint',
      'label',
      'mountOptions',
      'gptName',
      'flags',
      'reservedPercent',
    },
  };
  static const fileSystems = {
    'create': ['btrfs', 'ext4', 'xfs', 'vfat', 'swap', 'none'],
    'format': ['btrfs', 'ext4', 'xfs', 'vfat', 'swap', 'none'],
    'keep': ['btrfs', 'ext4', 'xfs', 'vfat', 'swap', 'ntfs'],
    'resize': ['btrfs', 'ext4', 'xfs', 'ntfs'],
  };
  static const mountFileSystems = {
    '/': ['btrfs', 'ext4', 'xfs'],
    '/home': ['btrfs', 'ext4', 'xfs'],
    '/var': ['btrfs', 'ext4', 'xfs'],
    '/tmp': ['btrfs', 'ext4', 'xfs'],
    '/boot': ['ext4'],
    '/boot/efi': ['vfat'],
    'swap': ['swap'],
  };
  static const customFileSystems = ['btrfs', 'ext4', 'xfs', 'vfat', 'ntfs'];

  /// A custom path may not be, or lie under, one of these.
  static const reservedPaths = [
    '/proc',
    '/sys',
    '/dev',
    '/run',
    '/usr',
    '/etc',
    '/bin',
    '/sbin',
    '/lib',
    '/lib64',
    '/boot',
    '/var/run',
    '/var/lock',
    '/efi',
  ];
  static const pathComponent = r'[A-Za-z0-9_][A-Za-z0-9_.-]{0,63}';
  static const labelMax = {
    'btrfs': 64,
    'ext4': 16,
    'xfs': 12,
    'vfat': 11,
    'swap': 15,
  };

  /// The closed flag whitelist, in canonical order.
  static const flags = ['bios_grub', 'boot', 'esp', 'hidden', 'msftdata'];
  static const typeFlags = ['bios_grub', 'esp', 'msftdata'];
  static const swapTypeGuid = '0657fd6d-a4ab-43c4-84e5-0933c84b4f4f';
  static const biosBootTypeGuid = '21686148-6449-6e6f-744e-656564454649';
  static const fsMinimumMib = {
    'btrfs': 256,
    'ext4': 32,
    'xfs': 300,
    'vfat': 64,
    'swap': 32,
    'none': 1,
    'ntfs': 1,
  };

  /// FAT32 needs 65525 clusters; a cluster is at least one 4 KiB sector.
  static const vfat4kMinimumMib = 288;
  static const roleMinimumMib = {'/': 10240, '/boot': 512, '/boot/efi': 256};
  static const resizeTypes = {
    'ntfs': [ManualInstallationPlan.basicDataTypeGuid],
    'ext4': [
      ManualInstallationPlan.rootTypeGuid,
      ManualInstallationPlan.basicDataTypeGuid,
    ],
    'btrfs': [
      ManualInstallationPlan.rootTypeGuid,
      ManualInstallationPlan.basicDataTypeGuid,
    ],
    'xfs': [
      ManualInstallationPlan.rootTypeGuid,
      ManualInstallationPlan.basicDataTypeGuid,
    ],
  };
  static const shrinkable = ['ntfs', 'ext4', 'btrfs'];
  static const optionFlags = {
    '*': [
      'lazytime',
      'noatime',
      'noauto',
      'nodev',
      'nodiratime',
      'noexec',
      'nofail',
      'nosuid',
      'relatime',
      'ro',
      'strictatime',
      'x-gvfs-show',
      'x-systemd.automount',
    ],
    'btrfs': [
      'autodefrag',
      'discard',
      'noautodefrag',
      'nodiscard',
      'nossd',
      'ssd',
    ],
    'ext4': ['discard', 'nodiscard'],
    'xfs': ['discard', 'nodiscard'],
    'vfat': ['flush', 'utf8'],
    'ntfs': ['discard', 'windows_names'],
  };
  static const _compress = 'zstd(?::(?:[1-9]|1[0-5]))?|lzo|zlib(?::[1-9])?|no';
  static const _mode = '[0-7]{3,4}';
  static const _id = '0|[1-9][0-9]{0,4}';
  static const _seconds = '[1-9][0-9]{0,2}';
  static const optionValues = {
    '*': {'x-systemd.device-timeout': '(?:0|[1-9][0-9]{0,3})s'},
    'btrfs': {
      'commit': _seconds,
      'compress': _compress,
      'compress-force': _compress,
      'space_cache': 'v2',
    },
    'ext4': {
      'commit': _seconds,
      'data': 'ordered|writeback|journal',
      'errors': 'continue|remount-ro|panic',
    },
    'vfat': {
      'dmask': _mode,
      'fmask': _mode,
      'gid': _id,
      'shortname': 'lower|win95|winnt|mixed',
      'uid': _id,
      'umask': _mode,
    },
    'ntfs': {
      'dmask': _mode,
      'fmask': _mode,
      'gid': _id,
      'uid': _id,
      'umask': _mode,
    },
  };
  static const optionLimits = {'commit': 300, 'gid': 65535, 'uid': 65535};
  static const optionConflicts = [
    ['noatime', 'relatime', 'strictatime'],
    ['discard', 'nodiscard'],
    ['nossd', 'ssd'],
    ['autodefrag', 'noautodefrag'],
    ['compress', 'compress-force'],
  ];
  static const optionForbidden = {
    '/': [
      'noauto',
      'nodev',
      'noexec',
      'nofail',
      'nosuid',
      'ro',
      'x-systemd.automount',
    ],
    '/boot': ['noauto', 'ro', 'x-systemd.automount'],
    '/boot/efi': ['noauto', 'ro', 'x-systemd.automount'],
    '/var': ['noauto', 'ro', 'x-systemd.automount'],
  };

  /// Phase 2a / E: the optional `subvolumes` list of a new Btrfs root
  /// (absent = `StandardStorageLayout.subvolumes` minus those a partition
  /// mount covers). The helper's V2_SUBVOLUME_* constants. Compression is
  /// the subvolume root's `compression` property: an algorithm only (Btrfs
  /// has no per-subvolume level), `none` = off.
  static const subvolumeName = r'[A-Za-z0-9_][A-Za-z0-9_.-]{0,31}';
  static const subvolumeCompress = r'zstd|lzo|zlib|none';

  /// The standard names and their only mount points (the helper's
  /// V2_STANDARD_SUBVOLUMES): the handoff carries names only, so a standard
  /// name elsewhere (or unmounted) would mislead Btrfs Manager / roll-back.
  static const standardSubvolumes = StandardStorageLayout.subvolumes;
  static const subvolumesLimit = 16;
  static const subvolumeReserved = ['/boot', '/boot/efi'];

  /// Phase 2a / F: optional `encrypt` on create/format (absent = false; the
  /// canonical form omits false): LUKS2 under a new Btrfs/ext4/XFS file
  /// system that is mounted, never at /boot (nor ESP, swap: their file systems
  /// are not listed). An encrypted `/` needs a separate, unencrypted /boot.
  static const optionalKeys = {'encrypt'};
  static const encryptFileSystems = ['btrfs', 'ext4', 'xfs'];
}

typedef _R = ManualPlanV2Rules;

bool _full(String pattern, String value) =>
    RegExp('^(?:$pattern)\$').hasMatch(value);

int _int(Object? value, int low, int high, String code) {
  if (value is! int || value < low || value > high) {
    throw ManualPlanV2Error(code);
  }
  return value;
}

/// Canonical mount point: null (no mount), 'swap', or a normalised absolute
/// path. Empty text means no mount.
String? canonicalMountPoint(Object? value) {
  if (value == null || value == '') return null;
  if (value == 'swap') return 'swap';
  if (value is! String || !value.startsWith('/') || value.length > 256) {
    throw const ManualPlanV2Error('mount_point');
  }
  var path = value.replaceAll(RegExp('/+'), '/');
  if (path.length > 1 && path.endsWith('/')) {
    path = path.substring(0, path.length - 1);
  }
  if (path != '/') {
    final parts = path.substring(1).split('/');
    if (path.length > 128 ||
        parts.length > 8 ||
        parts.any((p) => !_full(_R.pathComponent, p)) ||
        (!_R.mountFileSystems.containsKey(path) &&
            _R.reservedPaths.any((r) => path == r || path.startsWith('$r/')))) {
      throw const ManualPlanV2Error('mount_point');
    }
  }
  return path;
}

/// Canonical file system label for [fileSystem]; empty text means none.
String? canonicalLabel(Object? value, String fileSystem) {
  if (value == null || value == '') return null;
  if (value is! String || !_R.labelMax.containsKey(fileSystem)) {
    throw const ManualPlanV2Error('label');
  }
  if (fileSystem == 'vfat') {
    if (!_full('[A-Za-z0-9_][A-Za-z0-9_-]{0,10}', value)) {
      throw const ManualPlanV2Error('label');
    }
    return value.toUpperCase();
  }
  if (value.length > _R.labelMax[fileSystem]! ||
      !_full('[A-Za-z0-9_.][A-Za-z0-9_.-]*', value)) {
    throw const ManualPlanV2Error('label');
  }
  return value;
}

/// Canonical GPT partition name: outer spaces dropped, inner runs collapsed.
String? canonicalGptName(Object? value) {
  if (value == null) return null;
  if (value is! String || value.length > 256) {
    throw const ManualPlanV2Error('gpt_name');
  }
  final name = value
      .replaceAll(RegExp(r'^ +| +$'), '')
      .replaceAll(RegExp(' +'), ' ');
  if (name.isEmpty) return null;
  if (name.length > 36 ||
      !_full('[A-Za-z0-9_.-]+(?: [A-Za-z0-9_.-]+)*', name)) {
    throw const ManualPlanV2Error('gpt_name');
  }
  return name;
}

/// Canonical flags: whitelisted, deduplicated, sorted; combinations checked.
List<String> canonicalFlags(Object? value, String fileSystem, String? mount) {
  if (value is! List ||
      value.length > 8 ||
      value.any((f) => f is! String || !_R.flags.contains(f))) {
    throw const ManualPlanV2Error('flags');
  }
  final flags = value.cast<String>().toSet().toList()..sort();
  if (flags.where(_R.typeFlags.contains).length > 1 ||
      (flags.contains('esp') &&
          (fileSystem != 'vfat' || (mount != null && mount != '/boot/efi'))) ||
      (flags.contains('bios_grub') &&
          (fileSystem != 'none' || mount != null)) ||
      (flags.contains('msftdata') &&
          (fileSystem == 'swap' ||
              const ['/', '/boot', '/boot/efi'].contains(mount)))) {
    throw const ManualPlanV2Error('flags');
  }
  if (mount == '/boot/efi' && !flags.contains('esp')) {
    throw const ManualPlanV2Error('esp_type');
  }
  return flags;
}

/// Canonical mount options for [fileSystem] at [mount]: closed per-file-system
/// grammar, deduplicated, sorted, no key twice, no conflicting pair.
List<String> canonicalMountOptions(
  Object? value,
  String fileSystem,
  String? mount,
) {
  if (value is! List || value.length > 16 || value.any((t) => t is! String)) {
    throw const ManualPlanV2Error('mount_options');
  }
  final tokens = value.cast<String>().toSet().toList()..sort();
  if (tokens.isNotEmpty && (mount == null || mount == 'swap')) {
    throw const ManualPlanV2Error('mount_options');
  }
  final flags = [..._R.optionFlags['*']!, ...?_R.optionFlags[fileSystem]];
  final values = {..._R.optionValues['*']!, ...?_R.optionValues[fileSystem]};
  final keys = <String>[];
  for (final token in tokens) {
    final eq = token.indexOf('=');
    final key = eq < 0 ? token : token.substring(0, eq);
    if (eq >= 0) {
      final val = token.substring(eq + 1);
      final pattern = values[key];
      if (pattern == null ||
          !_full(pattern, val) ||
          (_R.optionLimits.containsKey(key) &&
              int.parse(val) > _R.optionLimits[key]!)) {
        throw const ManualPlanV2Error('mount_options');
      }
    } else if (!flags.contains(token)) {
      throw const ManualPlanV2Error('mount_options');
    }
    if (keys.contains(key) ||
        (_R.optionForbidden[mount]?.contains(key) ?? false)) {
      throw const ManualPlanV2Error('mount_options');
    }
    keys.add(key);
  }
  if (_R.optionConflicts.any((g) => g.where(keys.contains).length > 1)) {
    throw const ManualPlanV2Error('mount_options');
  }
  return tokens;
}

/// One Btrfs subvolume of a new root (Phase 2a / E): created in the top
/// level, mounted at [mountPoint] (null: created, not mounted), new files
/// compressed with [compress] (its root's `compression` property; null: the
/// root row's mount options, which Btrfs applies to the whole file system).
final class ManualV2Subvolume {
  const ManualV2Subvolume(this.name, this.mountPoint, this.compress);
  final String name;
  final String? mountPoint, compress;

  Map<String, dynamic> get json => {
    'name': name,
    'mountPoint': mountPoint,
    'compress': compress,
  };
}

/// Canonical subvolume list: `root` (at `/`, only it) first, then by name;
/// unique names and mount points. [ManualPlanV2Error] `subvolumes` otherwise.
List<ManualV2Subvolume> canonicalSubvolumes(Object? value) {
  const error = ManualPlanV2Error('subvolumes');
  if (value is! List || value.isEmpty || value.length > _R.subvolumesLimit) {
    throw error;
  }
  final out = <ManualV2Subvolume>[];
  for (final item in value) {
    if (item is! Map<String, dynamic> ||
        !exactFields(item, {'name', 'mountPoint', 'compress'})) {
      throw error;
    }
    final name = item['name'], compress = item['compress'];
    if (name is! String || !_full(_R.subvolumeName, name)) throw error;
    if (compress != null &&
        (compress is! String || !_full(_R.subvolumeCompress, compress))) {
      throw error;
    }
    final String? mount;
    try {
      mount = canonicalMountPoint(item['mountPoint']);
    } on ManualPlanV2Error {
      throw error;
    }
    if (mount == 'swap' ||
        _R.subvolumeReserved.contains(mount) ||
        (mount == '/') != (name == 'root') ||
        (_R.standardSubvolumes.containsKey(name) &&
            _R.standardSubvolumes[name] != mount)) {
      throw error;
    }
    out.add(ManualV2Subvolume(name, mount, compress as String?));
  }
  final names = [for (final v in out) v.name];
  final mounts = [
    for (final v in out)
      if (v.mountPoint != null) v.mountPoint!,
  ];
  if (!names.contains('root') ||
      names.toSet().length != names.length ||
      mounts.toSet().length != mounts.length) {
    throw error;
  }
  out.sort(
    (a, b) => (a.name == 'root') != (b.name == 'root')
        ? (a.name == 'root' ? -1 : 1)
        : a.name.compareTo(b.name),
  );
  return List.unmodifiable(out);
}

/// Splits the UI's comma-separated option text into tokens for
/// [canonicalMountOptions]. UI convenience only; not part of the wire.
List<String> mountOptionsFromText(String text) => [
  for (final part in text.split(','))
    if (part.trim().isNotEmpty) part.trim(),
];

/// One canonical v2 operation (one affected slot, or one new partition).
final class ManualV2Operation {
  const ManualV2Operation._(
    this.kind, {
    this.number,
    this.startMiB,
    this.sizeMiB,
    this.fileSystem,
    this.mountPoint,
    this.label,
    this.gptName,
    this.flags = const [],
    this.mountOptions = const [],
    this.reservedPercent,
    this.encrypt = false,
  });
  final ManualV2Kind kind;

  /// Phase 2a / F: LUKS2 under the new file system (create/format only).
  final bool encrypt;
  final int? number, startMiB, sizeMiB, reservedPercent;
  final String? fileSystem, mountPoint, label, gptName;
  final List<String> flags, mountOptions;
  bool get isCreate => kind == ManualV2Kind.create;

  factory ManualV2Operation.fromJson(Object? op) {
    if (op is! Map<String, dynamic>) throw const ManualPlanV2Error('shape');
    final kind = op['kind'];
    if (kind is! String || !_R.keys.containsKey(kind)) {
      throw const ManualPlanV2Error('kind');
    }
    if (!exactFields(op, {
      ..._R.keys[kind]!,
      if ((kind == 'create' || kind == 'format') && op.containsKey('encrypt'))
        'encrypt',
    })) {
      throw const ManualPlanV2Error('shape');
    }
    final k = ManualV2Kind.values.byName(kind);
    int? number, start, size;
    if (k == ManualV2Kind.create) {
      start = _int(op['startMiB'], 0, _R.maxMib, 'size');
    } else {
      number = _int(op['number'], 1, 4096, 'number');
    }
    if (k == ManualV2Kind.create || k == ManualV2Kind.resize) {
      size = _int(op['sizeMiB'], 1, _R.maxMib, 'size');
    }
    if (k == ManualV2Kind.delete) return ManualV2Operation._(k, number: number);
    final fs = op['fileSystem'];
    if (fs is! String || !_R.fileSystems[kind]!.contains(fs)) {
      throw const ManualPlanV2Error('file_system');
    }
    final mount = canonicalMountPoint(op['mountPoint']);
    if (mount != null &&
        !(_R.mountFileSystems[mount] ?? _R.customFileSystems).contains(fs)) {
      throw const ManualPlanV2Error('mount_fs');
    }
    String? label, gptName;
    var flags = const <String>[];
    int? reserved;
    final full = k == ManualV2Kind.create || k == ManualV2Kind.format;
    if (full) {
      label = canonicalLabel(op['label'], fs);
      gptName = canonicalGptName(op['gptName']);
      flags = canonicalFlags(op['flags'], fs, mount);
      final value = op['reservedPercent'];
      if ((fs == 'ext4' && (value is! int || value < 0 || value > 50)) ||
          (fs != 'ext4' && value != null)) {
        throw const ManualPlanV2Error('reserved_percent');
      }
      reserved = value as int?;
    }
    final options = canonicalMountOptions(op['mountOptions'], fs, mount);
    if (k == ManualV2Kind.keep && mount == null) {
      throw const ManualPlanV2Error('noop');
    }
    final encrypt = op['encrypt'];
    if (op.containsKey('encrypt') &&
        (encrypt is! bool ||
            encrypt &&
                (!_R.encryptFileSystems.contains(fs) ||
                    mount == null ||
                    mount == '/boot'))) {
      throw const ManualPlanV2Error('encrypt');
    }
    return ManualV2Operation._(
      k,
      number: number,
      startMiB: start,
      sizeMiB: size,
      fileSystem: fs,
      mountPoint: mount,
      label: label,
      gptName: gptName,
      flags: List.unmodifiable(flags),
      mountOptions: List.unmodifiable(options),
      reservedPercent: reserved,
      encrypt: encrypt == true,
    );
  }

  Map<String, dynamic> get json => {
    'kind': kind.name,
    'startMiB': ?startMiB,
    'number': ?number,
    'sizeMiB': ?sizeMiB,
    if (kind != ManualV2Kind.delete) ...{
      'fileSystem': fileSystem,
      'mountPoint': mountPoint,
    },
    if (isCreate || kind == ManualV2Kind.format) ...{
      'label': label,
      'gptName': gptName,
      'flags': List<String>.of(flags),
      'reservedPercent': reservedPercent,
    },
    if (kind != ManualV2Kind.delete)
      'mountOptions': List<String>.of(mountOptions),
    if (encrypt) 'encrypt': true,
  };
}

/// The canonical v2 request: what the UI sends, without its snapshot.
final class ManualPlanV2Request {
  ManualPlanV2Request._(
    this.newTable,
    List<ManualV2Operation> operations,
    this.subvolumes,
  ) : operations = List.unmodifiable(operations);
  final bool newTable;

  /// Phase 2a / E: the root's subvolume list; null = the standard one.
  final List<ManualV2Subvolume>? subvolumes;

  /// Existing slots by number, then new partitions by start.
  final List<ManualV2Operation> operations;

  factory ManualPlanV2Request.fromJson(Object? value) {
    const keys = {'schemaVersion', 'mode', 'newTable', 'operations'};
    if (value is! Map<String, dynamic> ||
        !exactFields(value, {
          ...keys,
          if (value.containsKey('subvolumes')) 'subvolumes',
        }) ||
        value['schemaVersion'] is! int ||
        value['schemaVersion'] != 2 ||
        value['mode'] != 'manual' ||
        value['newTable'] is! bool ||
        value['operations'] is! List) {
      throw const ManualPlanV2Error('shape');
    }
    final raw = value['operations'] as List;
    if (raw.length > _R.maxOperations) {
      throw const ManualPlanV2Error('too_many_operations');
    }
    final ops = raw.map(ManualV2Operation.fromJson).toList()
      ..sort(
        (a, b) => a.isCreate != b.isCreate
            ? (a.isCreate ? 1 : -1)
            : a.isCreate
            ? a.startMiB!.compareTo(b.startMiB!)
            : a.number!.compareTo(b.number!),
      );
    final numbers = [
      for (final o in ops)
        if (!o.isCreate) o.number!,
    ];
    final starts = [
      for (final o in ops)
        if (o.isCreate) o.startMiB!,
    ];
    if (value['newTable'] == true && numbers.isNotEmpty) {
      throw const ManualPlanV2Error('new_table_ops');
    }
    if (numbers.toSet().length != numbers.length) {
      throw const ManualPlanV2Error('duplicate_slot');
    }
    if (starts.toSet().length != starts.length) {
      throw const ManualPlanV2Error('overlap');
    }
    return ManualPlanV2Request._(
      value['newTable'] as bool,
      ops,
      value.containsKey('subvolumes')
          ? canonicalSubvolumes(value['subvolumes'])
          : null,
    );
  }

  Map<String, dynamic> get json => {
    'schemaVersion': 2,
    'mode': 'manual',
    'newTable': newTable,
    'operations': [for (final o in operations) o.json],
    if (subvolumes != null) 'subvolumes': [for (final v in subvolumes!) v.json],
  };
}

/// One slot as it will be after the install: resolved, never caller-chosen.
final class ManualPlanV2Partition {
  const ManualPlanV2Partition._(
    this.operation,
    this.number,
    this.startSector,
    this.endSector,
    this.oldEndSector,
    this.typeGuid,
    this.attributesHex,
    this.partitionGuid,
    this.source,
  );
  final ManualV2Kind operation;
  final int number, startSector, endSector;

  /// Set for a resize only: the end before it.
  final int? oldEndSector;
  final String typeGuid, attributesHex;

  /// The existing entry's GUID; null for a create (the helper allocates it).
  final String? partitionGuid;
  final ManualV2Operation source;
  String get fileSystem => source.fileSystem!;
  String? get mountPoint => source.mountPoint;

  /// Phase 2a / F: LUKS2 under the new file system.
  bool get encrypt => source.encrypt;

  Map<String, dynamic> get json => {
    'operation': operation.name,
    'number': number,
    'startSector': startSector,
    'endSector': endSector,
    'oldEndSector': ?oldEndSector,
    'typeGuid': typeGuid,
    'attributesHex': attributesHex,
    'partitionGuid': ?partitionGuid,
    'fileSystem': source.fileSystem,
    'mountPoint': source.mountPoint,
    'mountOptions': List<String>.of(source.mountOptions),
    if (operation == ManualV2Kind.create ||
        operation == ManualV2Kind.format) ...{
      'label': source.label,
      'gptName': source.gptName,
      'flags': List<String>.of(source.flags),
      'reservedPercent': source.reservedPercent,
    },
    if (source.encrypt) 'encrypt': true,
  };
}

(String, String) _typeOf(List<String> flags, String fs) {
  final type = flags.contains('esp')
      ? ManualInstallationPlan.espTypeGuid
      : flags.contains('bios_grub')
      ? _R.biosBootTypeGuid
      : flags.contains('msftdata')
      ? ManualInstallationPlan.basicDataTypeGuid
      : fs == 'swap'
      ? _R.swapTypeGuid
      : ManualInstallationPlan.rootTypeGuid;
  final attributes =
      (flags.contains('hidden') ? 1 << 62 : 0) |
      (flags.contains('boot') ? 4 : 0);
  return (type, attributes.toRadixString(16).padLeft(16, '0'));
}

/// A v2 manual request resolved against a snapshot.
final class ManualPlanV2 {
  ManualPlanV2._(
    this.snapshot,
    this.request,
    this.firstUsableSector,
    this.lastUsableSector,
    List<ManualPlanV2Partition> partitions,
    List<GptPartitionSnapshot> removed,
  ) : partitions = List.unmodifiable(partitions),
      removed = List.unmodifiable(removed);
  final DiskTableSnapshot snapshot;
  final ManualPlanV2Request request;

  /// The usable range of the table the plan targets: the snapshot's, or for a
  /// new table the one sfdisk/sgdisk write (128 entries of 128 bytes).
  final int firstUsableSector, lastUsableSector;

  /// Every affected slot after the install, by start sector. Slots of the
  /// snapshot that are not listed here or in [removed] stay untouched.
  final List<ManualPlanV2Partition> partitions;

  /// Deleted entries (all of them for a new table), by number.
  final List<GptPartitionSnapshot> removed;
  bool get newTable => request.newTable;

  /// Phase 2a / E: the new Btrfs root's own subvolume list; null = standard.
  List<ManualV2Subvolume>? get subvolumes => request.subvolumes;

  factory ManualPlanV2.build({
    required Object? snapshot,
    required Object? request,
  }) {
    final req = ManualPlanV2Request.fromJson(request);
    final DiskTableSnapshot s;
    try {
      s = DiskTableSnapshot.fromJson(snapshot);
    } on FormatException {
      throw const ManualPlanV2Error('snapshot');
    }
    // A disk without a usable GPT has nothing to keep: only a new table.
    if (s is! GptDiskSnapshot && !req.newTable) {
      throw const ManualPlanV2Error('new_table_required');
    }
    final sector = s.logicalSectorBytes;
    final spm = _R.mib ~/ sector;
    final int first, last, entries;
    if (req.newTable) {
      final reserved = 16384 ~/ sector;
      first = 2 + reserved;
      last = s.device.size ~/ sector - reserved - 2;
      entries = 128;
    } else {
      final gpt = s as GptDiskSnapshot;
      first = gpt.firstUsableSector;
      last = gpt.lastUsableSector;
      entries = gpt.entryCount;
    }
    final byNumber = {for (final p in s.partitions) p.number: p};

    void minimum(ManualV2Kind kind, String fs, String? mount, int length) {
      var need = kind == ManualV2Kind.keep
          ? 0
          : fs == 'vfat' && sector == 4096
          ? _R.vfat4kMinimumMib
          : _R.fsMinimumMib[fs]!;
      final role = _R.roleMinimumMib[mount];
      // A kept ESP's free space is measured by the helper instead.
      if (role != null &&
          !(kind == ManualV2Kind.keep && mount == '/boot/efi')) {
        if (role > need) need = role;
      }
      if (length * sector < need * _R.mib) {
        throw const ManualPlanV2Error('below_minimum');
      }
    }

    final rows = <ManualPlanV2Partition>[];
    var removed = <GptPartitionSnapshot>[];
    final touched = <int>{};
    for (final op in req.operations) {
      if (op.isCreate) continue;
      final p = byNumber[op.number];
      if (p == null) throw const ManualPlanV2Error('unknown_slot');
      touched.add(p.number);
      // Attribute bit 0 (platform required) is the last hex digit's low bit.
      if (op.kind != ManualV2Kind.keep &&
          int.parse(p.attributesHex[15], radix: 16) & 1 != 0) {
        throw const ManualPlanV2Error('protected_slot');
      }
      if (op.kind == ManualV2Kind.delete) {
        removed.add(p);
        continue;
      }
      if (op.kind == ManualV2Kind.keep &&
          op.mountPoint == '/boot/efi' &&
          p.typeGuid != ManualInstallationPlan.espTypeGuid) {
        throw const ManualPlanV2Error('esp_type');
      }
      final start = p.startSector;
      var end = p.endSector;
      if (op.kind == ManualV2Kind.resize) {
        if (!_R.resizeTypes[op.fileSystem]!.contains(p.typeGuid)) {
          throw const ManualPlanV2Error('resize_type');
        }
        final length = op.sizeMiB! * spm;
        if (length == end - start + 1) throw const ManualPlanV2Error('noop');
        if (length < end - start + 1 &&
            !_R.shrinkable.contains(op.fileSystem)) {
          throw const ManualPlanV2Error('resize_type');
        }
        end = start + length - 1;
        if (end > last) throw const ManualPlanV2Error('outside_disk');
      }
      minimum(op.kind, op.fileSystem!, op.mountPoint, end - start + 1);
      final (type, attributes) = op.kind == ManualV2Kind.format
          ? _typeOf(op.flags, op.fileSystem!)
          : (p.typeGuid, p.attributesHex);
      rows.add(
        ManualPlanV2Partition._(
          op.kind,
          p.number,
          start,
          end,
          op.kind == ManualV2Kind.resize ? p.endSector : null,
          type,
          attributes,
          p.partitionGuid,
          op,
        ),
      );
    }
    if (req.newTable) {
      removed = [...s.partitions]..sort((a, b) => a.number.compareTo(b.number));
    }
    final created = <(int, int, ManualV2Operation)>[];
    for (final op in req.operations) {
      if (!op.isCreate) continue;
      final start = op.startMiB! * spm;
      final end = start + op.sizeMiB! * spm - 1;
      if (start < first || end > last) {
        throw const ManualPlanV2Error('outside_disk');
      }
      minimum(op.kind, op.fileSystem!, op.mountPoint, end - start + 1);
      created.add((start, end, op));
    }
    final untouched = req.newTable
        ? const <GptPartitionSnapshot>[]
        : s.partitions.where((p) => !touched.contains(p.number)).toList();
    final extents =
        [
          for (final r in rows) (r.startSector, r.endSector),
          for (final c in created) (c.$1, c.$2),
          for (final p in untouched) (p.startSector, p.endSector),
        ]..sort(
          (a, b) => a.$1 != b.$1 ? a.$1.compareTo(b.$1) : a.$2.compareTo(b.$2),
        );
    for (var i = 1; i < extents.length; i++) {
      if (extents[i].$1 <= extents[i - 1].$2) {
        throw const ManualPlanV2Error('overlap');
      }
    }
    if (extents.length > _R.maxPartitions) {
      throw const ManualPlanV2Error('slots');
    }
    final used = {
      for (final r in rows) r.number,
      for (final p in untouched) p.number,
    };
    var next = 1;
    for (final (start, end, op) in created) {
      while (next <= entries && used.contains(next)) {
        next++;
      }
      if (next > entries) throw const ManualPlanV2Error('slots');
      final (type, attributes) = _typeOf(op.flags, op.fileSystem!);
      rows.add(
        ManualPlanV2Partition._(
          ManualV2Kind.create,
          next++,
          start,
          end,
          null,
          type,
          attributes,
          null,
          op,
        ),
      );
    }
    final mounts = [
      for (final r in rows)
        if (r.mountPoint != null && r.mountPoint != 'swap') r.mountPoint!,
    ];
    if (mounts.toSet().length != mounts.length) {
      throw const ManualPlanV2Error('duplicate_mount');
    }
    if (!mounts.contains('/')) throw const ManualPlanV2Error('no_root');
    if (!mounts.contains('/boot/efi')) throw const ManualPlanV2Error('no_esp');
    // G4: a kept ESP is mounted only as the ESP (another system's loaders
    // never at a writable data path).
    if (rows.any(
      (r) =>
          r.operation == ManualV2Kind.keep &&
          r.typeGuid == ManualInstallationPlan.espTypeGuid &&
          r.mountPoint != null &&
          r.mountPoint != '/boot/efi',
    )) {
      throw const ManualPlanV2Error('esp_mount');
    }
    // G3: nothing below a kept or resized mount: stage 4 would make (or find
    // non-empty) its mount point dir inside the kept file system after the
    // table writes. A kept / or /boot is the Dart kept_system refusal.
    final kept = [
      for (final r in rows)
        if ((r.operation == ManualV2Kind.keep ||
                r.operation == ManualV2Kind.resize) &&
            r.mountPoint != null &&
            !const ['swap', '/', '/boot'].contains(r.mountPoint))
          r.mountPoint!,
    ];
    if (kept.any((k) => mounts.any((m) => m.startsWith('$k/')))) {
      throw const ManualPlanV2Error('below_kept');
    }
    // Phase 2a / F: GRUB reads the kernels from an unencrypted /boot; an
    // encrypted / never holds them.
    if (rows.any((r) => r.mountPoint == '/' && r.encrypt) &&
        !mounts.contains('/boot')) {
      throw const ManualPlanV2Error('encrypt_boot');
    }
    // Phase 2a / E: only a new (created or formatted) Btrfs root has an
    // editable list; no subvolume at or below a partition's mount point.
    final subvolumes = req.subvolumes;
    if (subvolumes != null) {
      final root = rows.firstWhere((r) => r.mountPoint == '/');
      if (root.fileSystem != 'btrfs' ||
          (root.operation != ManualV2Kind.create &&
              root.operation != ManualV2Kind.format)) {
        throw const ManualPlanV2Error('subvolumes_root');
      }
      final parts = mounts.where((m) => m != '/');
      if (subvolumes.any(
        (v) =>
            v.mountPoint != null &&
            v.mountPoint != '/' &&
            parts.any(
              (p) => v.mountPoint == p || v.mountPoint!.startsWith('$p/'),
            ),
      )) {
        throw const ManualPlanV2Error('subvolume_mount');
      }
    }
    rows.sort((a, b) => a.startSector.compareTo(b.startSector));
    return ManualPlanV2._(s, req, first, last, rows, removed);
  }

  /// The UI/fixture form: the request plus the snapshot it was made on.
  factory ManualPlanV2.fromJson(Object? value) {
    if (value is! Map<String, dynamic> || !value.containsKey('snapshot')) {
      throw const ManualPlanV2Error('shape');
    }
    return ManualPlanV2.build(
      snapshot: value['snapshot'],
      request: {
        for (final entry in value.entries)
          if (entry.key != 'snapshot') entry.key: entry.value,
      },
    );
  }

  /// The resolved plan; equal to the helper's `manual_plan_v2` output.
  Map<String, dynamic> get intentJson => {
    'schemaVersion': 2,
    'mode': 'manual',
    'device': snapshot.device.json,
    'tableFingerprint': snapshot.tableFingerprint,
    'logicalSectorBytes': snapshot.logicalSectorBytes,
    'newTable': newTable,
    'firstUsableSector': firstUsableSector,
    'lastUsableSector': lastUsableSector,
    'partitions': [for (final p in partitions) p.json],
    'removed': [for (final p in removed) p.json],
    if (subvolumes != null) 'subvolumes': [for (final v in subvolumes!) v.json],
  };

  Map<String, dynamic> get json => {...request.json, 'snapshot': snapshot.json};
  bool matchesSnapshot(DiskTableSnapshot current) =>
      samePlanValue(snapshot.json, current.json);
}
