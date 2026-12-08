import 'free_space_readiness.dart';
import 'full_disk_readiness.dart';
import 'manual_partitioning.dart';
import 'manual_v2_execution.dart';
import 'dart:convert';

import '../../models/storage_plan.dart';
import '../../models/approved_full_disk_plan.dart';
import '../../models/free_space_installation_plan.dart';
import '../../models/standard_storage_layout.dart';
import '../storage_topology_guard.dart';
import 'stage_context.dart';
import 'stage_result.dart';

/// AŞAMA 2: Bölümleme (Partitioning)
///
/// Seçilen yönteme göre disk bölümlerini oluşturur:
/// - 'full': Tüm diski silip EFI + /boot + Btrfs Root oluşturur
/// - 'manual': Kullanıcının UI'da belirlediği planı uygular (format işlemi bir sonraki aşamada)
///
/// Bu aşama sadece bölüm tablolarını oluşturur, biçimlendirme yapmaz.
class PartitioningStage {
  const PartitioningStage();

  Future<bool> _hasCommand(StageContext ctx, String command) async {
    if (ctx.isMock) {
      return true;
    }

    final result = await ctx.commandRunner.run('sh', [
      '-c',
      'command -v $command >/dev/null 2>&1',
    ]);
    return result.started && result.exitCode == 0;
  }

  Future<StageResult> execute(StageContext ctx) async {
    if (!ctx.approvedStateMatches) {
      return StageResult.fail('Onaylanan disk planı değişti.');
    }
    final selectedDisk = ctx.state['selectedDisk'] as String;
    final partitionMethod = ctx.state['partitionMethod'] as String;
    if (ctx.approvedManualV2Plan != null) return partitionApprovedManualV2(ctx);
    if (ctx.usesManualLayout) return partitionApprovedManual(ctx);

    ctx.log('════════════════════════════════════════════');
    ctx.log(
      '[AŞAMA 2] Bölümleme Başlatılıyor: $selectedDisk (Yöntem: $partitionMethod)',
    );
    ctx.log('════════════════════════════════════════════');

    final contractFailure = _validateBtrfsOnlyContract(ctx.state);
    if (contractFailure != null) {
      return StageResult.fail(contractFailure);
    }
    final topologyFailure = await _validateUnsupportedStorageTopology(
      ctx,
      selectedDisk,
    );
    if (topologyFailure != null) {
      return topologyFailure;
    }
    if (partitionMethod == 'free_space') {
      return _freeSpacePartition(ctx, selectedDisk);
    }
    late final StoragePlan storagePlan;
    try {
      storagePlan = StoragePlanBuilder.fromState(ctx.state);
      final storagePlanJson = jsonEncode(storagePlan.toJson());
      ctx.state['_storagePlan'] = storagePlanJson;
      ctx.log('Storage plan hazirlandi: $storagePlanJson');
    } on StoragePlanException catch (e) {
      return StageResult.fail(e.message);
    }

    switch (partitionMethod) {
      case 'full':
        return _fullDiskPartition(ctx, selectedDisk, storagePlan);
      default:
        return StageResult.fail(
          'Bilinmeyen bölümleme yöntemi: $partitionMethod',
        );
    }
  }

  /// Tüm diski silip yeniden bölümlendirir:
  /// EFI (512 MiB) + /boot (2 GiB) + Btrfs Root (kalan)
  Future<StageResult> _fullDiskPartition(
    StageContext ctx,
    String selectedDisk,
    StoragePlan storagePlan,
  ) async {
    ctx.progress(
      0.05,
      'stage_progress_partition_reset_disk',
      'Disk sıfırlanıyor ve bağlantılar kesiliyor...',
    );

    final diskBytes = await _readDiskSizeBytes(ctx, selectedDisk);
    if (!ctx.isMock && diskBytes == null) {
      return StageResult.fail('Hedef disk boyutu güvenli şekilde okunamadı.');
    }
    if (diskBytes != null &&
        diskBytes < StandardStorageLayout.minimumDiskBytes) {
      return StageResult.fail(
        'Disk geçici prepared-root güvenlik sınırı için küçük. '
        'Bu sınır nihai Ro-ASD minimumu değildir.',
      );
    }

    final hasSgdisk = await _hasCommand(ctx, 'sgdisk');
    if (!hasSgdisk && !await _hasCommand(ctx, 'parted')) {
      return StageResult.fail(
        'Disk araçları eksik: sgdisk ve parted bulunamadı.',
      );
    }

    // Wipefs ile disk imzalarını temizle
    final wipePlanFailure = _requirePlannedDestructiveOperation(
      storagePlan,
      type: 'wipe_disk',
      target: selectedDisk,
    );
    if (wipePlanFailure != null) return wipePlanFailure;
    // All read-only planning/tool checks are complete. The helper revalidates
    // the confirmed disk under its installation lock at this exact boundary.
    await ctx.beforeFirstMutation?.call();
    if (!matchesApprovedPlan(ctx.state, expected: ctx.approvedPlan)) {
      return StageResult.fail('Onaylanan disk planı değişti.');
    }
    if (!await ctx.runCmd(
      'wipefs',
      ['-a', selectedDisk],
      ctx.log,
      isMock: ctx.isMock,
    )) {
      return StageResult.fail('Disk imzaları temizlenemedi: $selectedDisk');
    }

    ctx.progress(
      0.1,
      'stage_progress_partition_full_disk',
      'Tüm disk sıfırlanıyor ve yapılandırılıyor: $selectedDisk',
      {'disk': selectedDisk},
    );

    if (hasSgdisk) {
      final createEfiPlanFailure = _requirePlannedDestructiveOperation(
        storagePlan,
        type: 'create_efi',
        target: selectedDisk,
      );
      if (createEfiPlanFailure != null) return createEfiPlanFailure;
      final createBootPlanFailure = _requirePlannedDestructiveOperation(
        storagePlan,
        type: 'create_boot',
        target: selectedDisk,
      );
      if (createBootPlanFailure != null) return createBootPlanFailure;
      final createRootPlanFailure = _requirePlannedDestructiveOperation(
        storagePlan,
        type: 'create_btrfs_root',
        target: selectedDisk,
      );
      if (createRootPlanFailure != null) return createRootPlanFailure;

      if (!await ctx.runCmd(
        'sgdisk',
        ['-Z', selectedDisk],
        ctx.log,
        isMock: ctx.isMock,
      )) {
        return StageResult.fail(
          'Disk GPT tablosu sıfırlanamadı: $selectedDisk',
        );
      }

      if (!await ctx.runCmd(
        'sgdisk',
        [
          '-n',
          '1:0:+512M',
          '-t',
          '1:ef00',
          '-c',
          '1:${StandardStorageLayout.espName}',
          selectedDisk,
        ],
        ctx.log,
        isMock: ctx.isMock,
      )) {
        return StageResult.fail('EFI bölümü oluşturulamadı.');
      }

      if (!await ctx.runCmd(
        'sgdisk',
        [
          '-n',
          '2:0:+2048M',
          '-t',
          '2:8300',
          '-c',
          '2:${StandardStorageLayout.bootName}',
          selectedDisk,
        ],
        ctx.log,
        isMock: ctx.isMock,
      )) {
        return StageResult.fail('/boot bölümü oluşturulamadı.');
      }

      if (!await ctx.runCmd(
        'sgdisk',
        [
          '-n',
          '3:0:0',
          '-t',
          '3:8300',
          '-c',
          '3:${StandardStorageLayout.rootName}',
          selectedDisk,
        ],
        ctx.log,
        isMock: ctx.isMock,
      )) {
        return StageResult.fail('Root bölümü oluşturulamadı.');
      }
    } else {
      ctx.log(
        '[UYARI] sgdisk bulunamadi, full kurulum icin parted fallback kullaniliyor.',
      );

      final createEfiPlanFailure = _requirePlannedDestructiveOperation(
        storagePlan,
        type: 'create_efi',
        target: selectedDisk,
      );
      if (createEfiPlanFailure != null) return createEfiPlanFailure;
      final createBootPlanFailure = _requirePlannedDestructiveOperation(
        storagePlan,
        type: 'create_boot',
        target: selectedDisk,
      );
      if (createBootPlanFailure != null) return createBootPlanFailure;
      final createRootPlanFailure = _requirePlannedDestructiveOperation(
        storagePlan,
        type: 'create_btrfs_root',
        target: selectedDisk,
      );
      if (createRootPlanFailure != null) return createRootPlanFailure;

      if (!await ctx.runCmd(
        'parted',
        ['-s', selectedDisk, 'mklabel', 'gpt'],
        ctx.log,
        isMock: ctx.isMock,
      )) {
        return StageResult.fail('GPT etiketi parted ile oluşturulamadı.');
      }

      if (!await ctx.runCmd(
        'parted',
        [
          '-s',
          selectedDisk,
          'mkpart',
          StandardStorageLayout.espName,
          'fat32',
          '1MiB',
          '513MiB',
        ],
        ctx.log,
        isMock: ctx.isMock,
      )) {
        return StageResult.fail('EFI bölümü parted ile oluşturulamadı.');
      }

      if (!await ctx.runCmd(
        'parted',
        ['-s', selectedDisk, 'set', '1', 'esp', 'on'],
        ctx.log,
        isMock: ctx.isMock,
      )) {
        return StageResult.fail('EFI bayrağı parted ile ayarlanamadı.');
      }

      if (!await ctx.runCmd(
        'parted',
        [
          '-s',
          selectedDisk,
          'mkpart',
          StandardStorageLayout.bootName,
          'ext4',
          '513MiB',
          '2561MiB',
        ],
        ctx.log,
        isMock: ctx.isMock,
      )) {
        return StageResult.fail('/boot bölümü parted ile oluşturulamadı.');
      }

      if (!await ctx.runCmd(
        'parted',
        [
          '-s',
          selectedDisk,
          'mkpart',
          StandardStorageLayout.rootName,
          'btrfs',
          '2561MiB',
          '100%',
        ],
        ctx.log,
        isMock: ctx.isMock,
      )) {
        return StageResult.fail('Root bölümü parted ile oluşturulamadı.');
      }
    }

    // Kernel'ın yeni bölüm tablosunu okuması için bekle
    final rescanFailure = await _rescanDisk(
      ctx,
      selectedDisk,
      fullWriter: hasSgdisk
          ? FullDiskPartitionWriter.sgdisk
          : FullDiskPartitionWriter.parted,
    );
    if (rescanFailure != null) return rescanFailure;

    ctx.state.remove('_resolvedSwapPart');
    ctx.state['_resolvedRootPart'] = _partitionPath(selectedDisk, 3);
    ctx.log('[AŞAMA 2] Tam disk bölümleme tamamlandı.');
    return StageResult.ok(
      ctx.t(
        'stage_result_partition_full_done',
        'Tam disk bölümleme tamamlandı: EFI + /boot + Btrfs Root',
      ),
    );
  }

  Future<StageResult> _freeSpacePartition(
    StageContext ctx,
    String selectedDisk,
  ) async {
    final approved = ctx.approvedFreeSpacePlan;
    if (approved == null || !approved.matchesState(ctx.state)) {
      return StageResult.fail('Doğrulanmış boş alan onayı gerekli.');
    }
    ctx.state['_storagePlan'] = jsonEncode(approved.plan.intentJson);
    if (!await _hasCommand(ctx, 'sfdisk')) {
      return StageResult.fail('sfdisk bulunamadı.');
    }
    try {
      final before = await ctx.probeFreeSpaceMetadata();
      if (!samePlanValue(before['snapshot'], approved.plan.snapshot.json) ||
          before['preservationFingerprint'] !=
              approved.preservationFingerprint) {
        return StageResult.fail('Boş alan planı değişti.');
      }
      await ctx.beforeFirstMutation?.call();
      if (!ctx.approvedStateMatches) {
        return StageResult.fail('Onaylanan boş alan planı değişti.');
      }
      final lines = <String>[];
      for (final role in ['esp', 'boot', 'root']) {
        final spec = approved.plan.intentJson[role] as Map;
        final type = role == 'esp'
            ? FreeSpaceInstallationPlan.espTypeGuid
            : FreeSpaceInstallationPlan.linuxTypeGuid;
        final (guid, name) = switch (role) {
          'esp' => (approved.espGuid, StandardStorageLayout.espName),
          'boot' => (approved.bootGuid, StandardStorageLayout.bootName),
          _ => (approved.rootGuid, StandardStorageLayout.rootName),
        };
        lines.add(
          '${spec['number']} : start=${spec['startSector']}, size=${(spec['endSector'] as int) - (spec['startSector'] as int) + 1}, type=$type, uuid=$guid, name="$name"',
        );
      }
      final result = await ctx.commandRunner.run(
        'sfdisk',
        [
          '--append',
          '--no-reread',
          '--no-tell-kernel',
          '--wipe',
          'never',
          '--wipe-partitions',
          'never',
          selectedDisk,
        ],
        stdinText: '${lines.join('\n')}\n',
        isMock: ctx.isMock,
      );
      if (!result.started || result.exitCode != 0) {
        return StageResult.fail('Boş alanda bölüm oluşturulamadı.');
      }
      final rescan = await _rescanDisk(
        ctx,
        selectedDisk,
        verifiedFreeSpace: true,
      );
      if (rescan != null) return rescan;
      final layout = ctx.isMock
          ? await readCreatedFreeSpaceLayout(ctx)
          : await waitForFreeSpaceLayout(ctx);
      if (layout == null) {
        return StageResult.fail('Onaylanan boş alan yerleşimi hazır değil.');
      }
      ctx.bindCreatedFreeSpaceLayout(layout);
      ctx.state['_resolvedRootPart'] = layout.rootPath;
      ctx.state['_resolvedEfiPart'] = layout.espPath;
      return StageResult.ok(
        'Boş alanda EFI, /boot ve Btrfs bölümleri doğrulandı.',
      );
    } catch (_) {
      return StageResult.fail('GPT koruma ve bölüm kimliği doğrulanamadı.');
    }
  }

  String? _validateBtrfsOnlyContract(Map<String, dynamic> state) {
    final rootFs = (state['fileSystem'] ?? 'btrfs').toString();
    if (rootFs != 'btrfs') {
      return 'Ro-ASD yalnızca Btrfs root dosya sistemini destekler: $rootFs';
    }

    return null;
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
        'Disk topolojisi dogrulanamadi; destructive islem baslatilmadi: '
        '${report.inspectionError}',
      );
    }
    if (!report.hasBlockers) {
      return null;
    }
    return StageResult.fail(unsupportedStorageTopologyMessage(report));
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
      'Storage plan dışı destructive disk işlemi engellendi: $type -> $target',
    );
  }

  Future<StageResult?> _rescanDisk(
    StageContext ctx,
    String selectedDisk, {
    FullDiskPartitionWriter? fullWriter,
    bool verifiedFreeSpace = false,
  }) async {
    if (!await ctx.runCmd(
      'partprobe',
      [selectedDisk],
      ctx.log,
      isMock: ctx.isMock,
    )) {
      return StageResult.fail(
        'Disk bolum tablosu yeniden okunamadi: $selectedDisk',
      );
    }
    if (!ctx.isMock) {
      if (!await ctx.runCmd(
        'udevadm',
        ['settle'],
        ctx.log,
        isMock: ctx.isMock,
      )) {
        return StageResult.fail(
          'udev yeni bolumleri kararlı hale getiremedi: $selectedDisk',
        );
      }
      if (ctx.approvedPlan != null) {
        if (fullWriter == null ||
            !await waitForFullDiskLayout(ctx, writer: fullWriter)) {
          return StageResult.fail('Onaylanan tam disk yerleşimi hazır değil.');
        }
      } else if (!verifiedFreeSpace) {
        await Future.delayed(const Duration(seconds: 2));
      }
      // The free-space path next verifies exact GPT/kernel layout with retries.
    }
    return null;
  }

  Future<int?> _readDiskSizeBytes(StageContext ctx, String selectedDisk) async {
    if (ctx.isMock) {
      return null;
    }

    final result = await ctx.commandRunner.run('blockdev', [
      '--getsize64',
      selectedDisk,
    ]);
    final size = int.tryParse(result.stdout.trim());
    if (result.exitCode == 0 && size != null && size > 0) {
      return size;
    }
    return null;
  }

  String _partitionPath(String disk, int partitionNumber) {
    final needsP =
        disk.contains('nvme') ||
        disk.contains('loop') ||
        disk.contains('mmcblk');
    return needsP ? '${disk}p$partitionNumber' : '$disk$partitionNumber';
  }
}
