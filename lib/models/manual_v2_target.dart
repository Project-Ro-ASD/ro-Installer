import 'manual_plan_v2.dart';
import 'manual_v2_luks.dart';
import 'manual_v2_mount_layout.dart';

/// Why the install cannot finish [plan], or null. Checked by InstallService
/// before the first write; the UI may show it earlier.
///
/// - `kept_system`: `/`, `/boot` or `/var` resized instead of formatted. The
///   copy would merge the live system into old content, and a resized file
///   system's free space is only known after the resize.
///
/// Phase 2a / D: a partition kept unformatted (not resized) at `/`, `/boot`
/// or `/var` is no longer refused here: the helper admits it only when it
/// proved the file system empty (nothing but an empty lost+found, clean, no
/// journal or log replay, a unique UUID), at admission and again at the
/// ready gate, and the approval carries its free bytes
/// (`ApprovedManualV2Plan.keptFreeBytes`; without them the approval does not
/// parse).
///
/// Phase 2a / C: a plan without a separate /boot is no longer refused (the
/// former `boot` code); /boot is then a directory of the root file system
/// ([ManualV2Target.separateBoot]).
String? manualV2TargetProblem(ManualPlanV2 plan) {
  final rows = plan.partitions;
  if (rows.any(
    (p) =>
        const {'/', '/boot', '/var'}.contains(p.mountPoint) &&
        p.operation == ManualV2Kind.resize,
  )) {
    return 'kept_system';
  }
  return null;
}

/// The installed system's view of a v2 plan: fstab, the kernel command line
/// and the install metadata, generated from the plan, the helper's partition
/// GUIDs and Task 5's mount allowlist ([ManualV2MountLayout]). Pure: the
/// identities that only exist after mkfs come in as [ManualV2Identity].
final class ManualV2Target {
  ManualV2Target._(this.plan, this.layout, this.rows);

  /// [partitionGuids]: the approval's `allocationGuids.partitions` (created
  /// rows; keys are slot numbers as strings).
  factory ManualV2Target(
    ManualPlanV2 plan,
    ManualV2MountLayout layout,
    Map<String, dynamic> partitionGuids,
  ) {
    final rows = <ManualV2TargetRow>[
      for (final p in plan.partitions)
        if (p.mountPoint != null)
          ManualV2TargetRow._(
            number: p.number,
            operation: p.operation,
            fileSystem: p.fileSystem,
            mountPoint: p.mountPoint!,
            options: List.unmodifiable(p.source.mountOptions),
            partitionGuid: _guidOf(p, partitionGuids),
            encrypt: p.encrypt,
          ),
    ]..sort((a, b) => a.number.compareTo(b.number));
    return ManualV2Target._(plan, layout, List.unmodifiable(rows));
  }

  final ManualPlanV2 plan;
  final ManualV2MountLayout layout;

  /// Every slot the installed system uses (mounted or swap), by number.
  final List<ManualV2TargetRow> rows;

  ManualV2TargetRow row(int number) =>
      rows.firstWhere((r) => r.number == number);
  ManualV2TargetRow get root => rows.firstWhere((r) => r.mountPoint == '/');
  ManualV2TargetRow get esp =>
      rows.firstWhere((r) => r.mountPoint == '/boot/efi');
  ManualV2TargetRow get boot => rows.firstWhere((r) => r.mountPoint == '/boot');

  /// Phase 2a / C: the plan has its own /boot partition. Without one, /boot
  /// is a directory of the root file system (inside the `root` subvolume of
  /// a Btrfs root): the kernels, initramfs images, BLS entries, grub.cfg and
  /// grubenv live there, and fstab has no /boot line.
  bool get separateBoot => rows.any((r) => r.mountPoint == '/boot');

  /// The file system GRUB loads /boot from: the /boot row, else the root.
  /// The ESP stub finds it by its file-system UUID, so its identity must be
  /// that UUID, never a PARTUUID.
  ManualV2TargetRow get bootFileSystem => separateBoot ? boot : root;

  /// /boot as GRUB sees it on [bootFileSystem], which GRUB reads from its
  /// top level; what Fedora's `grub2-mkrelpath /boot` prints there: '' for a
  /// separate /boot, `/boot` inside an ext4 or XFS root and
  /// `/<root subvolume>/boot` inside a Btrfs root. Fedora's kernel-install
  /// (20-grub.install) writes the BLS `linux`/`initrd` paths with it.
  String get grubBootPrefix => separateBoot
      ? ''
      : rootFlags == null
      ? '/boot'
      : '/$_rootSubvolume/boot';

  /// The ESP stub's prefix path: Fedora's gen_grub_cfgstub writes
  /// `grub2-mkrelpath /boot/grub2`.
  String get grubDirectory => '$grubBootPrefix/grub2';

  /// The grubenv `blsdir` Fedora's grub2-mkconfig (10_linux) sets when the
  /// BLS entries are on Btrfs and not at `/loader/entries` or
  /// `/boot/loader/entries` of that file system: `/root/boot/loader/entries`
  /// for /boot inside a Btrfs root, which GRUB's blscfg cannot find without
  /// it. Null for every other layout (blscfg finds `/loader/entries` on a
  /// separate /boot and `/boot/loader/entries` on an ext4 or XFS root).
  String? get grubBlsDir => !separateBoot && rootFlags != null
      ? '$grubBootPrefix/loader/entries'
      : null;

  /// What `grub2-probe --target=fs` names [bootFileSystem]: GRUB's driver
  /// names (ext2 reads ext4).
  String get grubFileSystem => switch (bootFileSystem.fileSystem) {
    'ext4' => 'ext2',
    final fs => fs,
  };

  String get _rootSubvolume =>
      layout.subvolumes.entries.firstWhere((e) => e.value == '/').key;

  List<ManualV2TargetRow> get swaps => [
    for (final r in rows)
      if (r.mountPoint == 'swap') r,
  ];
  String get rootFileSystem => root.fileSystem;

  /// Mount points needed to boot and run the system: never `nofail`.
  static const systemMountPoints = {'/', '/boot', '/boot/efi', '/var'};

  /// Kept mounts the copy must not enter (their own data stays as it is; a
  /// read-only kept NTFS would even fail it): kept rows outside
  /// [systemMountPoints].
  List<String> get copyExcludedMountPoints => keptDataMountPoints(layout);

  /// [copyExcludedMountPoints] of [layout] (the preflight has no target yet).
  static List<String> keptDataMountPoints(ManualV2MountLayout layout) => [
    for (final m in layout.mounts)
      if (m.subvolume == null &&
          m.kept &&
          !systemMountPoints.contains(m.mountPoint))
        m.mountPoint,
  ];

  /// `/etc/fstab` of the target. [identities] holds every row's identity
  /// read after mkfs. One line per allowlisted mount, in mount order (Btrfs
  /// subvolumes with `subvol=` and the root row's options, Phase 2a / E
  /// edited ones too: their compression is a property, not an option), then
  /// the swap rows. A subvolume without a mount point has no line.
  /// Options: the plan's own, boot-only ones included (unlike the install-time
  /// mounts), plus `nofail` on kept data mounts, `ro` on NTFS (it may be a
  /// hibernated Windows volume) and Fedora's ESP defaults.
  String fstab(Map<int, ManualV2Identity> identities) {
    ManualV2Identity id(int number) {
      final value = identities[number];
      if (value == null) throw const FormatException('Missing identity');
      return value;
    }

    final buffer = StringBuffer('# /etc/fstab generated by ro-Installer\n');
    for (final m in layout.mounts) {
      final row = this.row(m.number);
      // Phase 2a / E: a subvolume line keeps the root row's options (its own
      // compression is the `compression` property, never `compress=`).
      final options = [...row.options];
      void add(String token) {
        final key = token.split('=').first;
        if (!options.any((o) => o.split('=').first == key)) options.add(token);
      }

      if (m.subvolume != null) {
        options.add('subvol=${m.subvolume}');
      } else {
        if (row.mountPoint == '/boot/efi') {
          if (!options.any(
            (o) =>
                o.startsWith('umask=') ||
                o.startsWith('fmask=') ||
                o.startsWith('dmask='),
          )) {
            add('umask=0077');
          }
          add('shortname=winnt');
        }
        if (row.fileSystem == 'ntfs') add('ro');
        // Review 8 (phase 2a / F): an encrypted data mount waits for its
        // passphrase as long as it takes (systemd's 90 s device timeout
        // would end in emergency mode while the user types). The root is
        // opened by the initramfs, never through fstab.
        if (row.encrypt && row.mountPoint != '/') {
          add('x-systemd.device-timeout=0');
        }
        if (row.keepsData && !systemMountPoints.contains(row.mountPoint)) {
          add('nofail');
        }
      }
      final passes = switch (row.fileSystem) {
        'ext4' => row.mountPoint == '/' ? '1 1' : '1 2',
        'vfat' => '0 2',
        _ => '0 0',
      };
      buffer.writeln(
        '${id(row.number).spec} ${m.mountPoint} ${m.type} '
        '${['defaults', ...options].join(',')} $passes',
      );
    }
    for (final row in swaps) {
      final options = [...row.options, if (row.keepsData) 'nofail'];
      buffer.writeln(
        '${id(row.number).spec} none swap '
        '${['defaults', ...options].join(',')} 0 0',
      );
    }
    return buffer.toString();
  }

  /// `rootflags=subvol=root` when the root is Btrfs, else null.
  String? get rootFlags => layout.subvolumes.isEmpty
      ? null
      : 'rootflags=subvol=${layout.subvolumes.keys.first}';

  /// Disables systemd's partition auto-discovery: a swap partition of another
  /// system on the root disk is never activated (its hibernation image would
  /// be lost); only the plan's swap rows are used, through fstab.
  static const gptAutoOff = 'systemd.gpt_auto=0';

  /// Everything after `root=… ro [rootflags=…]`: GRUB_CMDLINE_LINUX in
  /// /etc/default/grub, from which grub2-mkconfig regenerates the BLS options
  /// and /etc/kernel/cmdline (Fedora's 10_linux adds `root=`, `ro` and, for a
  /// Btrfs root, `rootflags=subvol=` itself).
  static const grubCmdlineLinux = '$gptAutoOff rhgb quiet';

  /// Phase 2a / F: [grubCmdlineLinux] of this target; an encrypted root is
  /// named first (`rd.luks.uuid=<LUKS UUID>`, from [root]'s identity), so
  /// every regenerated BLS entry keeps asking for its passphrase in the
  /// initramfs. Equal to [grubCmdlineLinux] when the root is not encrypted.
  String grubCmdlineLinuxFor(ManualV2Identity root) =>
      [?luksRootToken(root), grubCmdlineLinux].join(' ');

  /// `rd.luks.uuid=<LUKS UUID>` of an encrypted root, else null.
  String? luksRootToken(ManualV2Identity root) {
    if (!this.root.encrypt) return null;
    final uuid = root.luksUuid;
    if (uuid == null) throw const FormatException('Missing LUKS identity');
    return ManualV2Luks.cmdlineToken(uuid);
  }

  /// `/etc/kernel/cmdline`. Never a `resume=`: no hibernation image is read
  /// from any swap area, least of all from another system's.
  String kernelCmdline(ManualV2Identity root) => [
    'root=${root.spec}',
    'ro',
    ?rootFlags,
    grubCmdlineLinuxFor(root),
  ].join(' ');

  /// Phase 2a / F: the encrypted rows (by number).
  List<ManualV2TargetRow> get encryptedRows => [
    for (final r in rows)
      if (r.encrypt) r,
  ];

  /// Phase 2a / F: `/etc/crypttab` of the target, or null when nothing is
  /// encrypted (then no crypttab is written or checked). One Fedora line per
  /// encrypted row, by number: `luks-<U> UUID=<U> none discard`.
  String? crypttab(Map<int, ManualV2Identity> identities) {
    if (encryptedRows.isEmpty) return null;
    final buffer = StringBuffer('${ManualV2Luks.crypttabHeader}\n');
    for (final row in encryptedRows) {
      final uuid = identities[row.number]?.luksUuid;
      if (uuid == null) throw const FormatException('Missing LUKS identity');
      buffer.writeln(ManualV2Luks.crypttabLine(uuid));
    }
    return buffer.toString();
  }

  /// Install provenance: v1's keys (`filesystem` = the root's, `subvolumes`
  /// empty for a non-Btrfs root), `layout_schema_version` 2 and every used
  /// slot's mount point and file system, in mount order. No identities.
  Map<String, dynamic> metadata() => {
    'schema_version': 1,
    'layout_schema_version': 2,
    'install_mode': 'manual',
    'filesystem': rootFileSystem,
    'subvolumes': layout.subvolumes.keys.toList(),
    'mounts': [
      for (final m in layout.mounts)
        if (m.subvolume == null || m.mountPoint == '/')
          {'mountPoint': m.mountPoint, 'fileSystem': m.fileSystem},
      for (final _ in swaps) {'mountPoint': 'swap', 'fileSystem': 'swap'},
    ],
  };

  static String _guidOf(ManualPlanV2Partition p, Map<String, dynamic> guids) {
    final guid = p.partitionGuid ?? guids['${p.number}'];
    if (guid is! String || !_guid.hasMatch(guid)) {
      throw const FormatException('Invalid manual v2 partition GUID');
    }
    return guid;
  }
}

final _guid = RegExp(r'^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$');

/// One plan row the installed system uses.
final class ManualV2TargetRow {
  const ManualV2TargetRow._({
    required this.number,
    required this.operation,
    required this.fileSystem,
    required this.mountPoint,
    required this.options,
    required this.partitionGuid,
    this.encrypt = false,
  });
  final int number;

  /// Phase 2a / F: the file system lives in a LUKS2 container on the
  /// partition.
  final bool encrypt;
  final ManualV2Kind operation;

  /// btrfs, ext4, xfs, vfat, swap or ntfs (a `none` row has no mount).
  final String fileSystem;

  /// An absolute path or `swap`.
  final String mountPoint;

  /// The plan's canonical mount options (boot-only ones included).
  final List<String> options;

  /// The GPT entry's unique GUID (PARTUUID), lower case.
  final String partitionGuid;

  /// Kept or resized: its data predates this install.
  bool get keepsData =>
      operation == ManualV2Kind.keep || operation == ManualV2Kind.resize;

  /// mkfs'd by this install.
  bool get formatted =>
      operation == ManualV2Kind.create || operation == ManualV2Kind.format;

  /// blkid's TYPE of this row's file system.
  String get blkidType => fileSystem;
}

/// How fstab and the kernel command line name one file system: `UUID=`,
/// unless that UUID also exists on another block device (a cloned kept file
/// system); then the partition's PARTUUID, which must be unique itself.
final class ManualV2Identity {
  const ManualV2Identity(
    this.node,
    this.uuid,
    this.partitionGuid, {
    this.byPartition = false,
    this.luksUuid,
  });

  /// The kernel node it was read from (an encrypted row's: its mapper).
  final String node;
  final String uuid, partitionGuid;
  final bool byPartition;

  /// Phase 2a / F: the LUKS header's UUID of an encrypted row, else null.
  final String? luksUuid;
  String get spec => byPartition ? 'PARTUUID=$partitionGuid' : 'UUID=$uuid';

  @override
  bool operator ==(Object other) =>
      other is ManualV2Identity &&
      other.node == node &&
      other.uuid == uuid &&
      other.partitionGuid == partitionGuid &&
      other.byPartition == byPartition &&
      other.luksUuid == luksUuid;

  @override
  int get hashCode =>
      Object.hash(node, uuid, partitionGuid, byPartition, luksUuid);
}
