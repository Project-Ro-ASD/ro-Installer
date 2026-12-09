import '../models/prepared_boot_capacity.dart';
import '../models/prepared_root_capacity.dart';
import 'dart:convert';
import 'command_runner.dart';
import '../models/manual_plan_v2.dart';
import '../models/manual_v2_mount_layout.dart';
import '../models/manual_v2_target.dart';
import '../models/prepared_mount_capacity.dart';
import '../models/standard_storage_layout.dart';
import 'install_stages/file_copy_stage.dart';
import 'install_stages/prepared_kernel_artifacts.dart';
import 'install_stages/stage_context.dart';

/// Read-only, before stage 1 and before the final device-identity handshake.
/// Uses existing Ro-ASD release metadata, not a new Compose marker.
class InstallPreflight {
  const InstallPreflight();
  static const tools = [
    'rsync',
    'findmnt',
    'mount',
    'umount',
    'lsblk',
    'blockdev',
    'wipefs',
    'partprobe',
    'udevadm',
    'mkfs.fat',
    'mkfs.ext4',
    'mkfs.btrfs',
    'btrfs',
    'chroot',
    'blkid',
    'sh',
    'bash',
    'test',
    'mkdir',
    'rm',
    'cp',
    'cat',
    'sed',
    'awk',
    'grep',
    'find',
    'sort',
    'tee',
    'chmod',
    'readlink',
    'dirname',
    'basename',
    'sync',
    'systemd-machine-id-setup',
    'dracut',
    'kernel-install',
    'depmod',
    'modprobe',
    'grub2-mkconfig',
    'efibootmgr',
  ];
  // Names are fixed argv entries; the shell only checks them, never executes them.
  static const toolCheckScript =
      r'for tool in "$@"; do command -v "$tool" >/dev/null 2>&1 || exit 1; done';
  static List<String> get toolCheckArguments => [
    '-c',
    toolCheckScript,
    'ro-installer-preflight',
    ...tools,
  ];

  /// True when every read-only check passes. See [inspect] for the reason.
  Future<bool> check(StageContext ctx) async => await inspect(ctx) == null;

  static String _gib(int bytes) =>
      '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(1)}GiB';
  static String _short(String what, int need, int have) =>
      '${what}_too_small need=${_gib(need)} have=${_gib(have)}';

  /// Null when every check passes; otherwise a short fixed-vocabulary
  /// reason for the first refusal, e.g. `root_too_small need=15.0GiB
  /// have=13.2GiB` (sizes rounded, mount points only, no paths, no command
  /// output). The refusal itself is the same as [check]'s.
  Future<String?> inspect(StageContext ctx) async {
    if (ctx.isMock) {
      return null; // Explicit simulation, never selected by GUI input.
    }
    try {
      await ctx.mountSession!.assertEmpty();
      final disk = ctx.state['selectedDisk'] as String;
      final method = ctx.state['partitionMethod'];
      final available = await _read(
        ctx,
        'preflight.tools',
        'sh',
        toolCheckArguments,
      );
      if (!available.started || available.exitCode != 0) return 'tools_missing';
      final gpt = await _read(ctx, 'preflight.gpt.sgdisk', 'sh', [
        '-c',
        'command -v sgdisk >/dev/null 2>&1',
      ]);
      if (!gpt.started || gpt.exitCode != 0) {
        final fallback = await _read(ctx, 'preflight.gpt.parted', 'sh', [
          '-c',
          'command -v parted >/dev/null 2>&1',
        ]);
        if (!fallback.started || fallback.exitCode != 0) {
          return 'partition_tool_missing';
        }
      }
      final sourceExcludes =
          await (ctx.observation?.span(
                'preflight.source',
                () => const FileCopyStage().inspectSource(ctx),
                success: (value) => value != null,
              ) ??
              const FileCopyStage().inspectSource(ctx));
      if (sourceExcludes == null) return 'source_measure_failed';
      for (final path in FileCopyStage.requiredFiles) {
        for (final flag in ['-f', '-s', '-r']) {
          final index = FileCopyStage.requiredFiles.indexOf(path);
          final operation = const [
            'preflight.file.os-release',
            'preflight.file.systemd',
            'preflight.file.shim',
            'preflight.file.grub',
          ][index];
          final result = await _read(ctx, operation, 'test', [flag, path]);
          if (!result.started || result.exitCode != 0) {
            return 'source_file_missing';
          }
        }
      }
      final release = await _read(ctx, 'preflight.metadata', 'cat', [
        '/usr/lib/ro-asd/release.json',
      ]);
      if (!release.started || release.exitCode != 0) {
        return 'release_metadata_unreadable';
      }
      final data = jsonDecode(release.stdout);
      if (data is! Map ||
          data['schema_version'] != 'ro-asd-release-metadata-v1' ||
          data['product'] is! Map ||
          data['product']['name'] != 'Ro-ASD' ||
          data['product']['release'] != 44 ||
          data['base'] is! Map ||
          data['base']['distribution'] != 'Fedora Linux' ||
          data['base']['release'] != 44 ||
          data['primary_architecture'] != 'x86_64') {
        return 'release_metadata_mismatch';
      }
      final capacity = await _read(ctx, 'preflight.capacity', 'blockdev', [
        '--getsize64',
        disk,
      ]);
      final diskBytes = int.tryParse(capacity.stdout.trim());
      if (!capacity.started || capacity.exitCode != 0 || diskBytes == null) {
        return 'disk_size_unreadable';
      }
      final minimumDisk = ctx.approvedManualV2Plan != null
          ? StandardStorageLayout.manualV2MinimumDiskBytes
          : StandardStorageLayout.minimumDiskBytes;
      if (diskBytes < minimumDisk) {
        return _short('disk', minimumDisk, diskBytes);
      }
      final targetProblem = ctx.approvedManualV2Plan == null
          ? null
          : manualV2TargetProblem(ctx.approvedManualV2Plan!.plan);
      if (targetProblem != null) return 'target_problem $targetProblem';
      final rootBytes = _rootCapacity(ctx, diskBytes);
      final bootBytes = _bootCapacity(ctx, diskBytes);
      if (rootBytes == null) return 'root_unavailable';
      if (bootBytes == null) return 'boot_unavailable';
      final btrfs = await _read(ctx, 'preflight.btrfs', 'sh', [
        '-c',
        'grep -qw btrfs /proc/filesystems || modprobe -n -q btrfs',
      ]);
      if (!btrfs.started || btrfs.exitCode != 0) {
        return 'kernel_fs_unsupported btrfs';
      }
      // Manual v2: the kernel must also mount every other planned type.
      for (final type in _manualV2KernelTypes(ctx)) {
        final support = await _read(ctx, 'preflight.filesystem', 'sh', [
          '-c',
          r'grep -qw "$1" /proc/filesystems || modprobe -n -q "$1"',
          'ro-installer-filesystem',
          type,
        ]);
        if (!support.started || support.exitCode != 0) {
          return 'kernel_fs_unsupported $type';
        }
      }
      final kernels = await _read(ctx, 'preflight.kernels', 'sh', [
        '-c',
        '$preparedKernelDiscoveryScript\ndiscover_prepared_kernels',
      ]);
      if (!kernels.started ||
          kernels.exitCode != 0 ||
          kernels.stdout.trim().isEmpty) {
        return 'no_kernels';
      }
      final inventory = await _read(
        ctx,
        'preflight.source-size',
        'rsync',
        // /boot is its own partition and has its own budget below.
        FileCopyStage.mainCopyArguments([
          ...sourceExcludes,
          '--exclude=/boot/*',
        ], dryRun: true),
        timeout: const Duration(seconds: 60),
      );
      if (!inventory.started || inventory.exitCode != 0) {
        return 'source_measure_failed';
      }
      final PreparedRootCapacity budget;
      try {
        budget = PreparedRootCapacity.fromRsyncStats(inventory.stdout);
      } on FormatException {
        return 'source_measure_failed';
      }
      final bootInventory = await _read(
        ctx,
        'preflight.boot-size',
        'rsync',
        FileCopyStage.bootInventoryArguments,
        timeout: const Duration(seconds: 60),
      );
      if (!bootInventory.started || bootInventory.exitCode != 0) {
        return 'boot_measure_failed';
      }
      final PreparedBootCapacity bootBudget;
      try {
        bootBudget = PreparedBootCapacity(
          PreparedRootCapacity.fromRsyncStats(bootInventory.stdout),
          const LineSplitter().convert(kernels.stdout.trim()).length,
        );
      } on FormatException {
        return 'boot_measure_failed';
      }
      // Phase 2a / C: a v2 plan without a separate /boot keeps the kernels,
      // initramfs images and the rescue image on the root, which must then
      // hold both budgets (bootBytes is the root's size).
      final bootInRoot = _manualV2BootInRoot(ctx);
      if (bootBudget.kernelCount <= 0) return 'no_kernels';
      if (!bootInRoot && !bootBudget.fits(bootBytes)) {
        return _short(
          'boot',
          bootBudget.requiredFileBytes,
          PreparedBootCapacity.usableBytes(bootBytes),
        );
      }
      final mountReason = await _manualV2MountsFit(
        ctx,
        sourceExcludes,
        diskBytes,
      );
      if (mountReason != null) return mountReason;
      final rootNeed =
          (ctx.approvedManualV2Plan != null
              ? budget.requiredRootBytesAtLeast(
                  StandardStorageLayout.manualV2MinimumRootBytes,
                )
              : budget.requiredRootBytes) +
          (bootInRoot ? bootBudget.requiredFileBytes : 0);
      if (rootNeed > rootBytes) return _short('root', rootNeed, rootBytes);
      if (ctx.state['selectedDisk'] != disk ||
          ctx.state['partitionMethod'] != method ||
          _rootCapacity(ctx, diskBytes) != rootBytes ||
          _bootCapacity(ctx, diskBytes) != bootBytes) {
        return 'state_changed';
      }
      return null;
    } catch (_) {
      return 'check_error'; // No raw source metadata, command stderr or exception in UI errors.
    }
  }

  /// Bytes of a manual v2 plan's [mountPoint] row; the plan (not the
  /// legacy `fileSystem` state key) decides the root file system. Phase 2a
  /// / D: a partition kept at /, /boot or /var offers what its file system
  /// has free, as the helper measured it on the read-only mount of the
  /// proven empty file system (`keptFreeBytes`), never its partition size
  /// (the file system may be smaller, ext4 reserves blocks).
  int? _manualV2Bytes(StageContext ctx, String mountPoint, int diskBytes) {
    final approved = ctx.approvedManualV2Plan!;
    if (manualV2TargetProblem(approved.plan) != null) return null;
    final rows = approved.plan.partitions.where(
      (p) => p.mountPoint == mountPoint,
    );
    if (rows.length != 1) return null;
    final row = rows.single;
    final bytes = row.operation == ManualV2Kind.keep
        ? approved.keptFreeBytes[row.number]
        : (row.endSector - row.startSector + 1) * approved.logicalSectorBytes;
    return bytes != null && bytes <= diskBytes ? bytes : null;
  }

  /// Manual v2: the root row must hold the whole measured payload with the
  /// measured 15 GiB floor of Phase 2a / H
  /// ([PreparedRootCapacity.requiredRootBytesAtLeast]; every other mode keeps
  /// the temporary 40 GiB floor); a separate /home, /var or
  /// custom mount does not lower it (conservative). The plan's own 10 GiB
  /// root floor only blocks plans that can never work.
  int? _rootCapacity(StageContext ctx, int diskBytes) {
    if (ctx.approvedStateMatches && ctx.approvedManualV2Plan != null) {
      return _manualV2Bytes(ctx, '/', diskBytes);
    }
    if (!ctx.approvedStateMatches ||
        (ctx.state['fileSystem'] ?? 'btrfs') != 'btrfs') {
      return null;
    }
    switch (ctx.state['partitionMethod']) {
      case 'full':
        return diskBytes -
            StandardStorageLayout.espBytes -
            StandardStorageLayout.bootBytes -
            2 * 1048576;
      case 'free_space':
        final plan = ctx.approvedFreeSpacePlan?.plan;
        if (plan == null) return null;
        final bytes =
            (plan.rootEnd - plan.rootStart + 1) *
            plan.snapshot.logicalSectorBytes;
        return bytes <= diskBytes ? bytes : null;
      case 'manual':
      case 'replace':
      case 'shrink':
        final plan = ctx.approvedManualPlan?.plan;
        if (plan == null) return null;
        final bytes =
            (plan.root.endSector - plan.root.startSector + 1) *
            plan.snapshot.logicalSectorBytes;
        return bytes <= diskBytes ? bytes : null;
      default:
        return null;
    }
  }

  /// A manual v2 plan without a /boot row: /boot is a directory of the root.
  bool _manualV2BootInRoot(StageContext ctx) {
    final approved = ctx.approvedManualV2Plan;
    return approved != null &&
        !approved.plan.partitions.any((p) => p.mountPoint == '/boot');
  }

  int? _bootCapacity(StageContext ctx, int diskBytes) {
    if (!ctx.approvedStateMatches) return null;
    if (ctx.approvedManualV2Plan != null) {
      return _manualV2Bytes(
        ctx,
        _manualV2BootInRoot(ctx) ? '/' : '/boot',
        diskBytes,
      );
    }
    switch (ctx.state['partitionMethod']) {
      case 'full':
        return StandardStorageLayout.bootBytes;
      case 'free_space':
        final plan = ctx.approvedFreeSpacePlan?.plan;
        if (plan == null) return null;
        return (plan.bootEnd - plan.bootStart + 1) *
            plan.snapshot.logicalSectorBytes;
      case 'manual':
      case 'replace':
      case 'shrink':
        final plan = ctx.approvedManualPlan?.plan;
        if (plan == null) return null;
        final bytes =
            (plan.boot.endSector - plan.boot.startSector + 1) *
            plan.snapshot.logicalSectorBytes;
        return bytes <= diskBytes ? bytes : null;
      default:
        return null;
    }
  }

  /// Final fixes G2: every new file system mounted on its own below the root
  /// that receives part of the copy (a new /var, /home, /opt, /tmp or custom
  /// path) must hold its measured share ([PreparedMountCapacity]). Kept
  /// mounts receive nothing (stage 5 excludes them); the root budget stays
  /// the whole payload (conservative). True for every other mode.
  Future<String?> _manualV2MountsFit(
    StageContext ctx,
    List<String> sourceExcludes,
    int diskBytes,
  ) async {
    final approved = ctx.approvedManualV2Plan;
    if (approved == null) return null;
    final layout = ManualV2MountLayout.fromPlan(approved.plan);
    for (final mount in manualV2CopiedMountPoints(layout)) {
      final bytes = _manualV2Bytes(ctx, mount, diskBytes);
      if (bytes == null) return 'mount_unavailable $mount';
      final inventory = await _read(
        ctx,
        'preflight.mount-size',
        'rsync',
        manualV2MountInventoryArguments(sourceExcludes, layout, mount),
        timeout: const Duration(seconds: 60),
      );
      if (!inventory.started || inventory.exitCode != 0) {
        return 'mount_measure_failed $mount';
      }
      final PreparedMountCapacity budget;
      try {
        budget = PreparedMountCapacity.fromRsyncStats(inventory.stdout);
      } on FormatException {
        return 'mount_measure_failed $mount';
      }
      if (budget.requiredBytes > bytes) {
        return _short(
          'mount',
          budget.requiredBytes,
          bytes,
        ).replaceFirst('mount_too_small', 'mount_too_small $mount');
      }
    }
    return null;
  }

  static const _notCopiedInto = {'/', '/boot', '/boot/efi'};

  /// Mount points of [layout] that get their own new file system and part of
  /// the copy, in mount order. Root subvolumes live on the root; kept mounts
  /// are excluded from the copy, except (Phase 2a / D) a kept /var, which
  /// the helper proved empty and the copy fills like a new one.
  static List<String> manualV2CopiedMountPoints(ManualV2MountLayout layout) => [
    for (final m in layout.mounts)
      if (m.subvolume == null &&
          (!m.kept ||
              ManualPlanV2Rules.emptyProofMountPoints.contains(m.mountPoint)) &&
          !_notCopiedInto.contains(m.mountPoint))
        m.mountPoint,
  ];

  /// A dry run of the main copy limited to [mountPoint]'s subtree: the same
  /// excludes (fixed, [sourceExcludes], kept data mounts like stage 5), minus
  /// what other new mounts below it receive, then only the subtree. Mount
  /// paths are plan-canonical (no rsync wildcard characters).
  static List<String> manualV2MountInventoryArguments(
    List<String> sourceExcludes,
    ManualV2MountLayout layout,
    String mountPoint,
  ) {
    final parts = mountPoint.substring(1).split('/');
    return FileCopyStage.mainCopyArguments([
      ...sourceExcludes,
      for (final kept in ManualV2Target.keptDataMountPoints(layout)) ...[
        '--exclude=$kept/*',
        '--exclude=$kept',
      ],
      for (final other in manualV2CopiedMountPoints(layout))
        if (other.startsWith('$mountPoint/')) '--exclude=$other/*',
      for (var i = 1; i <= parts.length; i++)
        '--include=/${parts.take(i).join('/')}/',
      '--include=$mountPoint/**',
      '--exclude=*',
    ], dryRun: true);
  }

  /// Kernel file-system types a v2 layout mounts at install or boot, apart
  /// from Btrfs (checked for every mode above), sorted.
  static List<String> _manualV2KernelTypes(StageContext ctx) {
    final plan = ctx.approvedManualV2Plan?.plan;
    if (plan == null) return const [];
    return {
      for (final p in plan.partitions)
        if (p.mountPoint != null && p.mountPoint != 'swap')
          p.fileSystem == 'ntfs' ? 'ntfs3' : p.fileSystem,
    }.where((t) => t != 'btrfs').toList()..sort();
  }

  Future<CommandResult> _read(
    StageContext ctx,
    String operation,
    String command,
    List<String> args, {
    Duration? timeout,
  }) {
    Future<CommandResult> action() =>
        ctx.commandRunner.run(command, args, timeout: timeout);
    return ctx.observation?.span(
          operation,
          action,
          success: (r) => r.started && r.exitCode == 0,
        ) ??
        action();
  }
}
