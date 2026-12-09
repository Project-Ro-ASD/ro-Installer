import '../services/helper_protocol.dart';
import 'manual_plan_v2.dart';
import 'standard_storage_layout.dart';

/// Mount options that only mean something to fstab and systemd at boot; they
/// are never passed to mount(8) during the install (fstab keeps them, Task 6).
const manualV2BootOnlyOptions = {
  'noauto',
  'nofail',
  'x-gvfs-show',
  'x-systemd.automount',
};
const manualV2BootOnlyOptionPrefixes = ['x-systemd.device-timeout='];

/// mount(8) `-t` and /proc/self/mountinfo type of each plan file system.
const manualV2MountTypes = {
  'btrfs': 'btrfs',
  'ext4': 'ext4',
  'xfs': 'xfs',
  'vfat': 'vfat',
  'ntfs': 'ntfs3',
};

/// One install-time mount of a v2 layout: a plan row, or a subvolume of the
/// Btrfs root. Everything here comes from the resolved plan; nothing from
/// the caller.
final class ManualV2Mount {
  const ManualV2Mount._({
    required this.mountPoint,
    required this.number,
    required this.fileSystem,
    required this.subvolume,
    required this.options,
    required this.kept,
    required this.protectedEsp,
    this.compress,
  });

  /// The path in the installed system: '/', '/home', '/boot/efi', ...
  final String mountPoint;

  /// The GPT slot (the root's for a subvolume).
  final int number;

  /// The plan's file system (`ntfs` mounts as [type] ntfs3).
  final String fileSystem;

  /// The root Btrfs subvolume this mount shows; null for a plan row.
  final String? subvolume;

  /// Phase 2a / E: the subvolume's own compression, set and checked only as
  /// the `compression` property of its root (`zstd`, `lzo`, `zlib`, `none`);
  /// null = none set. Never a mount option: Btrfs takes `compress=` per file
  /// system, so the mount and fstab line keep the root row's options.
  final String? compress;

  /// The `-o` tokens: the plan's canonical options without the boot-only
  /// ones, `ro` when the plan says so or for NTFS (only ever kept), else
  /// `rw`, `subvol=` for a subvolume; sorted.
  final List<String> options;

  /// Data kept (keep/resize): never chmod'ed.
  final bool kept;

  /// A kept ESP: mounted by `MountSession.mountProtectedEsp` (read-only base,
  /// writable EFI/fedora only), never as a whole writable file system.
  final bool protectedEsp;

  String get target => mountPoint == '/' ? '/mnt' : '/mnt$mountPoint';
  String get type => manualV2MountTypes[fileSystem]!;
  int get depth => mountPoint == '/' ? 0 : mountPoint.split('/').length - 1;
  bool get readOnly => options.contains('ro');

  /// Mode of a mount point directory the installer creates (as v1: /boot
  /// 0555, the ESP 0700, temporary directories 1777).
  String get directoryMode => switch (mountPoint) {
    '/boot' => '0555',
    '/boot/efi' => '0700',
    '/tmp' || '/var/tmp' => '1777',
    _ => '0755',
  };

  /// The mode the mounted root gets: fresh Linux file systems only (a new
  /// one is 0755 or 0700 by mkfs/umask), and (Phase 2a / D) a kept one at
  /// /, /boot or /var, which the helper proved empty and the copy fills like
  /// a new one; null = left as it is.
  String? get rootMode =>
      (kept && !ManualPlanV2Rules.emptyProofMountPoints.contains(mountPoint)) ||
          readOnly ||
          !_unixModes.contains(fileSystem)
      ? null
      : mountPoint == '/tmp' || mountPoint == '/var/tmp'
      ? '1777'
      : '0755';
  static const _unixModes = {'btrfs', 'ext4', 'xfs'};

  List<String> argv(String node) => [
    '-t',
    type,
    '-o',
    options.join(','),
    node,
    target,
  ];
}

/// The mount allowlist of an approved v2 plan, in mount order.
///
/// Order: `/` first, then by depth (fewer path components first), ties by
/// the path's code units; unmounting is the reverse (the session's cleanup
/// unmounts deepest first; mounts of one depth are never nested).
/// A Btrfs root carries [StandardStorageLayout.subvolumes], except those
/// whose path equals or lies under another planned mount point (a separate
/// /home drops `home`, a separate /var drops `var_log`, `var_cache`,
/// `var_tmp`, a custom /var/log drops `var_log`); `root` always stays. An
/// ext4 or XFS root (Task 7) has no subvolumes: it is mounted whole at /mnt
/// like any other row. Swap rows are never mounted. Phase 2a / E: a plan
/// with its own `subvolumes` list (a new Btrfs root only) gets exactly that
/// list instead; a subvolume without a mount point is created, not mounted.
final class ManualV2MountLayout {
  ManualV2MountLayout._(
    List<ManualV2Mount> mounts,
    Map<String, String?> subvolumes,
    Map<String, String> compression,
    this.rootNumber,
    this.rootKept,
  ) : mounts = List.unmodifiable(mounts),
      subvolumes = Map.unmodifiable(subvolumes),
      compression = Map.unmodifiable(compression);

  final List<ManualV2Mount> mounts;

  /// Root subvolumes to create (name -> mount point, null = not mounted),
  /// `root` first: [StandardStorageLayout.subvolumes] order, or the plan's
  /// canonical list.
  final Map<String, String?> subvolumes;

  /// Subvolumes with their own compression (name -> `compress` value).
  final Map<String, String> compression;
  final int rootNumber;

  /// The root partition keeps its data (its top level is user-controlled;
  /// its `root` subvolume is still created fresh).
  final bool rootKept;

  /// The plan mounts its own /tmp: the installer's scratch tmpfs on /mnt/tmp
  /// is never mounted for such a plan (the partition serves the chroot).
  bool get ownsTmp => mounts.any((m) => m.mountPoint == '/tmp');
  bool get reusesEsp => mounts.any((m) => m.protectedEsp);
  Set<int> get numbers => {for (final m in mounts) m.number};

  /// Throws [FormatException] for anything that would mount unsafely (a
  /// mount point below a read-only mount); never a partial layout.
  factory ManualV2MountLayout.fromPlan(ManualPlanV2 plan) {
    final rows = [
      for (final p in plan.partitions)
        if (p.mountPoint != null && p.mountPoint != 'swap') p,
    ];
    final points = <String>{};
    for (final row in rows) {
      final point = row.mountPoint!;
      // Already canonical in a resolved plan; re-checked, never trusted.
      if (canonicalMountPoint(point) != point ||
          (point != '/' &&
              point
                  .substring(1)
                  .split('/')
                  .any((c) => c.isEmpty || c == '.' || c == '..')) ||
          !manualV2MountTypes.containsKey(row.fileSystem) ||
          !points.add(point)) {
        throw const FormatException('Invalid mount in the plan');
      }
    }
    final roots = rows.where((r) => r.mountPoint == '/').toList();
    if (roots.length != 1) throw const FormatException('No root mount');
    final root = roots.single;
    if (!const {'btrfs', 'ext4', 'xfs'}.contains(root.fileSystem)) {
      throw const FormatException('Unsupported root file system');
    }
    bool covered(String path) =>
        points.any((p) => p != '/' && (path == p || path.startsWith('$p/')));
    // Subvolumes only on a Btrfs root; an ext4 or XFS root is one plain mount.
    final edited = plan.subvolumes;
    if (edited != null &&
        (root.fileSystem != 'btrfs' ||
            _kept(root) ||
            edited.first.name != 'root' ||
            edited.first.mountPoint != '/')) {
      throw const FormatException('Subvolumes need a new Btrfs root');
    }
    final Map<String, String?> subvolumes = root.fileSystem != 'btrfs'
        ? const <String, String?>{}
        : edited != null
        ? {for (final v in edited) v.name: v.mountPoint}
        : {
            for (final MapEntry(key: name, value: path)
                in StandardStorageLayout.subvolumes.entries)
              if (path == '/' || !covered(path)) name: path,
          };
    if (edited != null) checkSubvolumeMounts(edited, points);
    final compression = {
      for (final v in edited ?? const <ManualV2Subvolume>[])
        if (v.compress != null) v.name: v.compress!,
    };
    final rootOptions = _runtime(root.source.mountOptions);
    final mounts = [
      for (final MapEntry(key: name, value: path) in subvolumes.entries)
        if (path != null)
          ManualV2Mount._(
            mountPoint: path,
            number: root.number,
            fileSystem: 'btrfs',
            subvolume: name,
            // The root row's options: a `compress=` here would not be the
            // subvolume's own (Btrfs applies it file-system wide).
            options: _sorted([...rootOptions, 'rw', 'subvol=$name']),
            kept: false,
            protectedEsp: false,
            compress: compression[name],
          ),
      for (final row in rows)
        if (row != root || subvolumes.isEmpty)
          ManualV2Mount._(
            mountPoint: row.mountPoint!,
            number: row.number,
            fileSystem: row.fileSystem,
            subvolume: null,
            // A kept NTFS is never written during the install (it may be a
            // hibernated or dirty Windows volume the admission could not
            // fully judge; the copy has no business there).
            options: _sorted([
              ..._runtime(row.source.mountOptions),
              if (row.source.mountOptions.contains('ro') ||
                  row.fileSystem == 'ntfs')
                'ro'
              else
                'rw',
            ]),
            kept: _kept(row),
            protectedEsp: row.mountPoint == '/boot/efi' && _kept(row),
          ),
    ];
    mounts.sort((a, b) {
      final depth = a.depth.compareTo(b.depth);
      return depth != 0 ? depth : a.mountPoint.compareTo(b.mountPoint);
    });
    // A mount point under a read-only mount cannot be created at install time.
    for (final m in mounts) {
      if (mounts.any(
        (r) => r.readOnly && m.mountPoint.startsWith('${r.mountPoint}/'),
      )) {
        throw const FormatException('Mount point below a read-only mount');
      }
    }
    return ManualV2MountLayout._(
      mounts,
      subvolumes,
      compression,
      root.number,
      _kept(root),
    );
  }

  /// G/E review E5, defence in depth (a resolved plan already refuses
  /// these): an edited list's mount points are canonical, unique, `/` only
  /// and always for `root`, never swap, /boot or /boot/efi, never equal to
  /// or below a partition mount point in [partitionMounts] other than `/`.
  /// Throws [FormatException].
  static void checkSubvolumeMounts(
    List<ManualV2Subvolume> edited,
    Set<String> partitionMounts,
  ) {
    final seen = <String>{};
    for (final v in edited) {
      final point = v.mountPoint;
      if (point == null) {
        if (v.name == 'root') {
          throw const FormatException('Invalid subvolume mount in the plan');
        }
        continue;
      }
      bool canonical;
      try {
        canonical = canonicalMountPoint(point) == point;
      } on FormatException {
        canonical = false;
      }
      if (!canonical ||
          point == 'swap' ||
          (point == '/') != (v.name == 'root') ||
          ManualPlanV2Rules.subvolumeReserved.contains(point) ||
          partitionMounts.any(
            (p) => p != '/' && (point == p || point.startsWith('$p/')),
          ) ||
          !seen.add(point)) {
        throw const FormatException('Invalid subvolume mount in the plan');
      }
    }
  }

  static bool _kept(ManualPlanV2Partition row) =>
      row.operation == ManualV2Kind.keep ||
      row.operation == ManualV2Kind.resize;

  static List<String> _runtime(List<String> options) => [
    for (final o in options)
      if (o != 'rw' &&
          !manualV2BootOnlyOptions.contains(o) &&
          !manualV2BootOnlyOptionPrefixes.any(o.startsWith))
        o,
  ];

  static List<String> _sorted(List<String> options) =>
      List.unmodifiable(options.toSet().toList()..sort());
}

final _node = RegExp(r'^/dev/[A-Za-z0-9_-]{1,128}$');
final _majorMinor = RegExp(r'^(0|[1-9][0-9]*):(0|[1-9][0-9]*)$');

/// A [ManualV2MountLayout] bound to the kernel nodes the table writer proved
/// (`ro_installer_partition.py --mounts`): each mounted slot's node and
/// MAJ:MIN, after the whole program ran.
final class ManualV2BoundMounts {
  ManualV2BoundMounts._(
    this.layout,
    this.disk,
    this._nodes,
    this.reusesEspFedora, [
    Map<int, (String, String)>? partitions,
  ]) : _partitions = partitions ?? _nodes;
  final ManualV2MountLayout layout;
  final String disk;
  final Map<int, (String, String)> _nodes;

  /// The writer's partition nodes (for an encrypted row: the LUKS
  /// partition under its mapper).
  final Map<int, (String, String)> _partitions;

  /// Phase 2a / F: the partition node and MAJ:MIN of slot [number] (equal to
  /// [node]/[majorMinor] unless the row is encrypted).
  String partitionNode(int number) => _partitions[number]!.$1;
  String partitionMajorMinor(int number) => _partitions[number]!.$2;

  /// Phase 2a / F: the same binding with each encrypted slot's mount node
  /// replaced by its opened mapper (`/dev/mapper/ro-luks-<number>`, its
  /// MAJ:MIN as `lsblk` proved the mapper sits on exactly that partition).
  /// Only slots of the layout, each once, distinct MAJ:MIN.
  ManualV2BoundMounts withMappers(Map<int, String> mappers) {
    if (!identical(_partitions, _nodes)) {
      throw const FormatException('Mappers are already bound');
    }
    final nodes = Map.of(_nodes);
    for (final MapEntry(key: number, value: mm) in mappers.entries) {
      if (!nodes.containsKey(number) || !_majorMinor.hasMatch(mm)) {
        throw const FormatException('Invalid mapper binding');
      }
      nodes[number] = ('/dev/mapper/ro-luks-$number', mm);
    }
    if ({for (final v in nodes.values) v.$2}.length != nodes.length ||
        nodes.values.any(
          (v) =>
              _nodes.values.any((o) => o.$2 == v.$2) &&
              !_nodes.values.contains(v),
        )) {
      throw const FormatException('Mapper shares a device');
    }
    return ManualV2BoundMounts._(
      layout,
      disk,
      Map.unmodifiable(nodes),
      reusesEspFedora,
      _nodes,
    );
  }

  /// D2 (the approval's `reusesEspFedora`): the protected ESP may take over an
  /// existing plain `EFI/fedora` directory, which the helper proved belongs to
  /// a system this plan erases. False: an existing one is refused.
  final bool reusesEspFedora;

  String node(ManualV2Mount m) => _nodes[m.number]!.$1;
  String majorMinor(ManualV2Mount m) => _nodes[m.number]!.$2;
  List<String> argv(ManualV2Mount m) => m.argv(node(m));

  /// The root's top level (subvolid=5), mounted only to create subvolumes.
  List<String> get topLevelArgv => [
    '-t',
    'btrfs',
    '-o',
    'subvolid=5',
    _nodes[layout.rootNumber]!.$1,
    '/mnt',
  ];

  /// [answer] is the writer's `{step, mounts: [{number, node, majorMinor}]}`
  /// for [step] (the program's length): exactly the layout's slots, by
  /// number, each a distinct partition node of [disk]. [reusesEspFedora] is
  /// the approved D2 verdict; it needs a kept (protected) ESP.
  factory ManualV2BoundMounts.bind(
    ManualV2MountLayout layout,
    String disk,
    int step,
    Object? answer, {
    required bool reusesEspFedora,
  }) {
    if (reusesEspFedora && !layout.reusesEsp) {
      throw const FormatException('EFI/fedora reuse without a kept ESP');
    }
    if (answer is! Map<String, dynamic> ||
        !exactFields(answer, {'step', 'mounts'}) ||
        answer['step'] != step ||
        answer['mounts'] is! List) {
      throw const FormatException('Invalid mount nodes');
    }
    final rows = answer['mounts'] as List;
    final nodes = <int, (String, String)>{};
    int? last;
    for (final row in rows) {
      if (row is! Map<String, dynamic> ||
          !exactFields(row, {'number', 'node', 'majorMinor'})) {
        throw const FormatException('Invalid mount node');
      }
      final number = row['number'], node = row['node'], mm = row['majorMinor'];
      if (number is! int ||
          (last != null && number <= last) ||
          node is! String ||
          mm is! String ||
          !_node.hasMatch(node) ||
          !node.startsWith(disk) ||
          node == disk ||
          !_majorMinor.hasMatch(mm)) {
        throw const FormatException('Invalid mount node');
      }
      last = number;
      nodes[number] = (node, mm);
    }
    final keys = nodes.keys.toSet();
    if (keys.length != layout.numbers.length ||
        !keys.containsAll(layout.numbers) ||
        {for (final v in nodes.values) v.$1}.length != nodes.length ||
        {for (final v in nodes.values) v.$2}.length != nodes.length) {
      throw const FormatException('Mount nodes are not the plan\'s');
    }
    return ManualV2BoundMounts._(
      layout,
      disk,
      Map.unmodifiable(nodes),
      reusesEspFedora,
    );
  }
}
