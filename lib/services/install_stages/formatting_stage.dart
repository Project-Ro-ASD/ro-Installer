import 'dart:convert';

import '../../models/standard_storage_layout.dart';
import '../../models/storage_plan.dart';
import '../storage_topology_guard.dart';
import 'full_disk_readiness.dart';
import 'manual_v2_execution.dart';
import 'stage_context.dart';
import 'stage_result.dart';

/// AŞAMA 3: Biçimlendirme (Formatting)
///
/// Bölümleri dosya sistemiyle biçimlendirir:
/// - EFI → FAT32
/// - /boot → ext4 (Btrfs değil: GRUB ortam dosyasını yazabilsin)
/// - Root → BTRFS
/// - SWAP → linux-swap
/// - Manuel modda: Kullanıcının planladığı bölümler biçimlendirilir
class FormattingStage {
  const FormattingStage();

  Future<StageResult> execute(StageContext ctx) async {
    if (!ctx.approvedStateMatches) {
      return StageResult.fail('Onaylanan disk planı değişti.');
    }
    final selectedDisk = ctx.state['selectedDisk'] as String;
    final partitionMethod = ctx.state['partitionMethod'] as String;
    final String rootFs = ctx.state['fileSystem'] ?? 'btrfs';
    if (ctx.approvedManualV2Plan != null) return formatApprovedManualV2(ctx);
    if (ctx.usesManualLayout) {
      if (!ctx.usesStandardStorage || !await ctx.verifyManualLayoutNow()) {
        return StageResult.fail('Manuel hedefler değişti.');
      }
      if (ctx.approvedManualPlan!.plan.esp.formatOnInstall) {
        if (!await ctx.runCmd(
          'mkfs.fat',
          ['-F32', ctx.espPartition],
          ctx.log,
          isMock: ctx.isMock,
        )) {
          return StageResult.fail('Seçilen EFI biçimlendirilemedi.');
        }
      }
      if (!await ctx.verifyManualLayoutNow()) {
        return StageResult.fail('/boot öncesi manuel hedef değişti.');
      }
      if (!await _formatPartition(ctx, ctx.bootPartition, 'ext4')) {
        return StageResult.fail('Seçilen /boot biçimlendirilemedi.');
      }
      if (!await ctx.verifyManualLayoutNow()) {
        return StageResult.fail('Root öncesi manuel hedef değişti.');
      }
      if (!await _formatPartition(ctx, ctx.rootPartition, 'btrfs')) {
        return StageResult.fail('Seçilen root biçimlendirilemedi.');
      }
      return StageResult.ok(
        'Yalnız onaylanan manuel hedefler biçimlendirildi.',
      );
    }
    if (partitionMethod == 'free_space') {
      if (!ctx.usesStandardStorage || !await ctx.verifyFreeSpaceLayoutNow()) {
        return StageResult.fail('Doğrulanmış yeni bölüm kimlikleri gerekli.');
      }
      if (!await ctx.runCmd(
        'mkfs.fat',
        ['-F32', ctx.espPartition],
        ctx.log,
        isMock: ctx.isMock,
      )) {
        return StageResult.fail('Yeni EFI biçimlendirilemedi.');
      }
      if (!await ctx.verifyFreeSpaceLayoutNow()) {
        return StageResult.fail('/boot biçimlendirme öncesi GPT değişti.');
      }
      if (!await _formatPartition(ctx, ctx.bootPartition, 'ext4')) {
        return StageResult.fail('Yeni /boot biçimlendirilemedi.');
      }
      if (!await ctx.verifyFreeSpaceLayoutNow()) {
        return StageResult.fail('Root biçimlendirme öncesi GPT değişti.');
      }
      if (!await _formatPartition(ctx, ctx.rootPartition, 'btrfs')) {
        return StageResult.fail('Yeni Btrfs root biçimlendirilemedi.');
      }
      return StageResult.ok('Yeni EFI, /boot ve Btrfs biçimlendirildi.');
    }
    if (rootFs != 'btrfs') {
      return StageResult.fail(
        'Ro-ASD yalnızca Btrfs dosya sistemiyle kurulabilir: $rootFs',
      );
    }
    final topologyFailure = await _validateUnsupportedStorageTopology(
      ctx,
      selectedDisk,
    );
    if (topologyFailure != null) {
      return topologyFailure;
    }

    ctx.log('════════════════════════════════════════════');
    ctx.log(
      '[AŞAMA 3] Biçimlendirme Başlatılıyor (Dosya Sistemi: ${rootFs.toUpperCase()})',
    );
    ctx.log('════════════════════════════════════════════');

    late final StoragePlan storagePlan;
    try {
      storagePlan = StoragePlanBuilder.fromState(ctx.state);
      ctx.state['_formatStoragePlan'] = jsonEncode(storagePlan.toJson());
    } on StoragePlanException catch (e) {
      return StageResult.fail(e.message);
    }

    switch (partitionMethod) {
      case 'full':
        return _formatFullDisk(ctx, selectedDisk, rootFs, storagePlan);
      default:
        return StageResult.fail(
          'Bilinmeyen bölümleme yöntemi: $partitionMethod',
        );
    }
  }

  /// Tam disk modunda EFI ve Root bölümlerini biçimlendirir
  Future<StageResult> _formatFullDisk(
    StageContext ctx,
    String selectedDisk,
    String rootFs,
    StoragePlan storagePlan,
  ) async {
    ctx.progress(
      0.2,
      'stage_progress_format_full_disk',
      'Bölümler biçimlendiriliyor... (${rootFs.toUpperCase()})',
      {'fs': rootFs.toUpperCase()},
    );

    final efiPart = _partitionPath(selectedDisk, 1);
    final bootPart = _partitionPath(selectedDisk, 2);
    final rootPart = _partitionPath(selectedDisk, 3);

    // EFI bölümünü FAT32 olarak biçimlendir
    var planFailure = _requirePlannedDestructiveOperation(
      storagePlan,
      type: 'format_efi',
      target: efiPart,
    );
    if (planFailure != null) return planFailure;
    if (!await _fullDiskTargetUnchanged(ctx)) {
      return StageResult.fail('Biçimlendirme öncesi hedef disk değişti.');
    }
    if (!await ctx.runCmd(
      'mkfs.fat',
      ['-F32', efiPart],
      ctx.log,
      isMock: ctx.isMock,
    )) {
      return StageResult.fail('EFI bölümü biçimlendirilemedi: $efiPart');
    }

    planFailure = _requirePlannedDestructiveOperation(
      storagePlan,
      type: 'format_boot',
      target: bootPart,
    );
    if (planFailure != null) return planFailure;
    if (!await _fullDiskTargetUnchanged(ctx)) {
      return StageResult.fail('Biçimlendirme öncesi hedef disk değişti.');
    }
    if (!await _formatPartition(ctx, bootPart, 'ext4')) {
      return StageResult.fail('/boot bölümü biçimlendirilemedi: $bootPart');
    }

    // Root bölümünü seçilen dosya sistemiyle biçimlendir
    planFailure = _requirePlannedDestructiveOperation(
      storagePlan,
      type: 'format_btrfs_root',
      target: rootPart,
    );
    if (planFailure != null) return planFailure;
    if (!await _fullDiskTargetUnchanged(ctx)) {
      return StageResult.fail('Biçimlendirme öncesi hedef disk değişti.');
    }
    if (!await _formatPartition(ctx, rootPart, rootFs)) {
      return StageResult.fail('Root bölümü biçimlendirilemedi: $rootPart');
    }

    ctx.state.remove('_resolvedSwapPart');
    ctx.state['_resolvedRootPart'] = rootPart;

    ctx.log('[AŞAMA 3] Tam disk biçimlendirme tamamlandı.');
    return StageResult.ok(
      ctx.t(
        'stage_result_format_full_done',
        'Tam disk biçimlendirme tamamlandı.',
      ),
    );
  }

  /// Only a mock run or the helper-less legacy path has no approved plan to
  /// compare with; partitioning skips its readiness check for the same two.
  Future<bool> _fullDiskTargetUnchanged(StageContext ctx) async =>
      ctx.isMock ||
      ctx.approvedPlan == null ||
      await fullDiskLayoutUnchanged(ctx);

  Future<bool> _formatPartition(
    StageContext ctx,
    String partition,
    String fsType,
  ) async {
    switch (fsType) {
      case 'fat32':
      case 'vfat':
        return ctx.runCmd(
          'mkfs.fat',
          ['-F32', partition],
          ctx.log,
          isMock: ctx.isMock,
        );
      case 'ext4':
        return ctx.runCmd(
          'mkfs.ext4',
          ['-F', '-L', StandardStorageLayout.bootName, partition],
          ctx.log,
          isMock: ctx.isMock,
        );
      case 'btrfs':
        return ctx.runCmd(
          'mkfs.btrfs',
          ['-f', '-L', StandardStorageLayout.rootLabel, partition],
          ctx.log,
          isMock: ctx.isMock,
        );
      case 'linux-swap':
      case 'swap':
        return ctx.runCmd('mkswap', [partition], ctx.log, isMock: ctx.isMock);
      default:
        ctx.log('HATA: Desteklenmeyen dosya sistemi türü: $fsType');
        return false;
    }
  }

  StageResult? _requirePlannedDestructiveOperation(
    StoragePlan storagePlan, {
    required String type,
    required String target,
    Map<String, dynamic> details = const <String, dynamic>{},
  }) {
    if (storagePlan.hasOperation(
      type,
      target,
      destructiveOnly: true,
      details: details,
    )) {
      return null;
    }
    return StageResult.fail(
      'Storage plan dışı destructive format işlemi engellendi: $type -> $target',
    );
  }

  Future<StageResult?> _validateUnsupportedStorageTopology(
    StageContext ctx,
    String selectedDisk,
  ) async {
    var report = unsupportedStorageTopologyFromState(ctx.state);
    if (!report.hasBlockers && !ctx.isMock) {
      report = await detectUnsupportedStorageTopologyOnDisk(
        ctx.commandRunner,
        selectedDisk,
      );
    }
    if (report.inspectionFailed) {
      return StageResult.fail(
        'Disk topolojisi dogrulanamadi; format islemi baslatilmadi: '
        '${report.inspectionError}',
      );
    }
    if (!report.hasBlockers) {
      return null;
    }
    return StageResult.fail(unsupportedStorageTopologyMessage(report));
  }

  String _partitionPath(String disk, int partitionNumber) {
    final needsP =
        disk.contains('nvme') ||
        disk.contains('loop') ||
        disk.contains('mmcblk');
    return needsP ? '${disk}p$partitionNumber' : '$disk$partitionNumber';
  }
}
