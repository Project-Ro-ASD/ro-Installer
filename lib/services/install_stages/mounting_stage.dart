import '../../models/standard_storage_layout.dart';
import 'leftover_cleanup.dart';
import 'stage_context.dart';
import 'stage_result.dart';

/// Anything written here would stay hidden under the /boot mount, so the
/// directory on Btrfs must be new or empty before /boot is mounted on it.
const emptyBootMountpointScript = r'''
set -e
[ ! -L /mnt/boot ]
mkdir -p /mnt/boot
entries="$(ls -A /mnt/boot)"
[ -z "$entries" ]
''';

/// AŞAMA 4: Bağlama (Mounting)
///
/// Biçimlendirilmiş bölümleri /mnt hedefine bağlar:
/// - BTRFS ise: @ ve @home subvolume'ları oluşturur ve bağlar
/// - /boot (ext4) bölümünü /mnt/boot'a, EFI bölümünü /mnt/boot/efi'ye bağlar
/// - SWAP varsa aktif eder
class MountingStage {
  const MountingStage();

  Future<StageResult> execute(StageContext ctx) async {
    if (!ctx.approvedStateMatches) {
      return StageResult.fail('Onaylanan hedef yerleşimi değişti.');
    }
    final selectedDisk = ctx.state['selectedDisk'] as String;
    final partitionMethod = ctx.state['partitionMethod'] as String;
    final String rootFs = ctx.state['fileSystem'] ?? 'btrfs';
    if (rootFs != 'btrfs') {
      return StageResult.fail(
        'Ro-ASD yalnızca Btrfs root dosya sistemini destekler: $rootFs',
      );
    }

    ctx.log('════════════════════════════════════════════');
    ctx.log('[AŞAMA 4] Bağlama Başlatılıyor (Hedef: /mnt)');
    ctx.log('════════════════════════════════════════════');

    if (ctx.mountSession == null) {
      return StageResult.fail('Verified mount session required.');
    }
    ctx.progress(
      0.3,
      'stage_progress_mount_target',
      'Bölümler (/mnt) hedefine bağlanıyor...',
    );

    switch (partitionMethod) {
      case 'full':
        return _mountFullDisk(ctx, selectedDisk, rootFs);
      case 'alongside':
        return _mountAlongside(ctx, selectedDisk, rootFs);
      case 'free_space':
        if (!ctx.usesStandardStorage || !await ctx.verifyFreeSpaceLayoutNow()) {
          return StageResult.fail(
            'Bağlama öncesi yeni bölüm kimlikleri doğrulanamadı.',
          );
        }
        if (!await _mountStandardRoot(ctx, ctx.rootPartition)) {
          return StageResult.fail('Yeni root bağlanamadı.');
        }
        if (!await _mountBoot(ctx, ctx.bootPartition)) {
          return StageResult.fail('Yeni /boot bağlanamadı.');
        }
        if (!await _mountEfi(ctx, ctx.espPartition)) {
          return StageResult.fail('Yeni EFI bağlanamadı.');
        }
        return StageResult.ok('Boş alan kurulumu bağlamaları tamamlandı.');
      case 'manual':
      case 'replace':
        if (!ctx.usesStandardStorage || !await ctx.verifyManualLayoutNow()) {
          return StageResult.fail('Manuel mount hedefleri değişti.');
        }
        if (!await _mountStandardRoot(ctx, ctx.rootPartition)) {
          return StageResult.fail('Manuel root bağlanamadı.');
        }
        if (!await _mountBoot(ctx, ctx.bootPartition)) {
          return StageResult.fail('Manuel /boot bağlanamadı.');
        }
        // A reused ESP of a replace plan loses the proven leftover folders
        // while it is mounted writable, before its free space is measured.
        final session = ctx.mountSession!;
        final esp = ctx.reusesEsp
            ? await session.mountProtectedEsp()
            : await _mountEfi(ctx, ctx.espPartition);
        if (partitionMethod == 'replace') {
          ctx.leftoverCleanup = session.leftoverCleanup;
          if (ctx.leftoverCleanup == LeftoverCleanup.failed) {
            ctx.log(
              'UYARI: Eski sistemin EFI klasörlerinden biri silinemedi; '
              'kurulum devam ediyor.',
            );
          }
          if (!esp && session.espSpaceShort) {
            return StageResult.fail(
              ctx.leftoverCleanup == LeftoverCleanup.failed
                  ? 'EFI bölümünde yer kalmadı; eski sistemin klasörü silinemedi.'
                  : 'EFI bölümünde yer kalmadı.',
            );
          }
        }
        if (!esp) return StageResult.fail('Manuel EFI güvenli bağlanamadı.');
        return StageResult.ok('Manuel hedefler doğrulanarak bağlandı.');
      default:
        return StageResult.fail(
          'Bilinmeyen bölümleme yöntemi: $partitionMethod',
        );
    }
  }

  /// Tam disk modunda bağlama
  Future<StageResult> _mountFullDisk(
    StageContext ctx,
    String selectedDisk,
    String rootFs,
  ) async {
    final efiPart = _partitionPath(selectedDisk, 1);
    final bootPart = _partitionPath(selectedDisk, 2);
    final rootPart = _partitionPath(selectedDisk, 3);

    // Root bölümünü bağla
    if (!await _mountStandardRoot(ctx, rootPart)) {
      return StageResult.fail('Root bölümü bağlanamadı: $rootPart');
    }

    if (!await _mountBoot(ctx, bootPart)) {
      return StageResult.fail('/boot bölümü bağlanamadı: $bootPart');
    }

    // EFI bölümünü bağla
    if (!await _mountEfi(ctx, efiPart)) {
      return StageResult.fail('EFI bölümü bağlanamadı: $efiPart');
    }

    ctx.log('[AŞAMA 4] Tam disk bağlama tamamlandı.');
    return StageResult.ok(
      ctx.t('stage_result_mount_full_done', 'Tam disk bağlama tamamlandı.'),
    );
  }

  /// Alongside modunda bağlama
  Future<StageResult> _mountAlongside(
    StageContext ctx,
    String selectedDisk,
    String rootFs,
  ) async {
    final String rootPart = ctx.state['_resolvedRootPart'] ?? '';
    final String swapPart = ctx.state['_resolvedSwapPart'] ?? '';
    final bool hasExistingEfi = ctx.state['hasExistingEfi'] == true;
    final String existingEfiPart =
        (ctx.state['existingEfiPartition'] ?? '') as String;

    if (rootPart.isEmpty) {
      return StageResult.fail(
        'Root bölüm yolu bulunamadı (formatting aşamasından gelmedi).',
      );
    }

    // Root bölümünü bağla
    if (!await _mountRoot(ctx, rootPart, rootFs)) {
      return StageResult.fail('Root bölümü bağlanamadı: $rootPart');
    }

    // EFI bölümünü bağla (mevcut olanı kullan, formatlamadan)
    if (hasExistingEfi && existingEfiPart.isNotEmpty) {
      ctx.log(
        'Mevcut EFI bölümü kullanılıyor (formatlanmayacak): $existingEfiPart',
      );
      if (!await _mountEfi(ctx, existingEfiPart)) {
        return StageResult.fail(
          'Mevcut EFI bölümü bağlanamadı: $existingEfiPart',
        );
      }
    } else {
      ctx.log(
        'UYARI: Mevcut EFI bulunamadı, bootloader kurulumu başarısız olabilir.',
      );
    }

    // SWAP'ı aktif et
    if (swapPart.isNotEmpty) {
      await ctx.runCmd('swapon', [swapPart], ctx.log, isMock: ctx.isMock);
    }

    ctx.log('[AŞAMA 4] Alongside bağlama tamamlandı.');
    return StageResult.ok(
      ctx.t(
        'stage_result_mount_alongside_done',
        'Alongside bağlama tamamlandı.',
      ),
    );
  }

  /// Stock Fedora modes (rpm filesystem) of the mount-point directories that
  /// the installer creates; the root directory itself is fixed after its mount.
  static const _mountPointModes = {
    '/home': '0755',
    '/var/log': '0755',
    '/var/cache': '0755',
    '/var/tmp': '1777',
  };

  Future<bool> _mountStandardRoot(StageContext ctx, String rootPart) async {
    if (!await ctx.runCmd(
      'mkdir',
      ['-p', '/mnt'],
      ctx.log,
      isMock: ctx.isMock,
    )) {
      return false;
    }
    // Explicit ID 5 ensures all five subvolumes are flat siblings.
    if (!await _mount(
      ctx,
      ['-o', 'subvolid=5', rootPart, '/mnt'],
      ctx.log,
      isMock: ctx.isMock,
    )) {
      return false;
    }
    for (final name in StandardStorageLayout.subvolumes.keys) {
      if (!await ctx.runCmd(
        'btrfs',
        ['subvolume', 'create', '/mnt/$name'],
        ctx.log,
        isMock: ctx.isMock,
      )) {
        return false;
      }
    }
    if (!await ctx.mountSession!.unmount('/mnt')) {
      return false;
    }
    for (final entry in StandardStorageLayout.subvolumes.entries) {
      final target = entry.value == '/' ? '/mnt' : '/mnt${entry.value}';
      final mode = _mountPointModes[entry.value];
      // The session runs with umask 077: a bare mkdir would leave 0700.
      if (mode != null &&
          !await ctx.runCmd(
            'mkdir',
            ['-p', '-m', mode, target],
            ctx.log,
            isMock: ctx.isMock,
          )) {
        return false;
      }
      if (!await _mount(
        ctx,
        ['-o', StandardStorageLayout.mountOptions(entry.key), rootPart, target],
        ctx.log,
        isMock: ctx.isMock,
      )) {
        return false;
      }
      // A new subvolume root also gets 0700. The copy usually sets the final
      // mode, but not where the live system has a tmpfs; and rsync copies the
      // live /mnt (this very root) into the target as /mnt.
      if (!await ctx.runCmd(
        'chmod',
        [mode ?? '0755', target],
        ctx.log,
        isMock: ctx.isMock,
      )) {
        return false;
      }
    }
    return true;
  }

  /// Root bölümünü bağlar. BTRFS ise subvolume oluşturur.
  Future<bool> _mountRoot(
    StageContext ctx,
    String rootPart,
    String rootFs, {
    bool createHomeSubvolume = true,
  }) async {
    if (rootFs == 'btrfs') {
      // Önce geçici bağla, subvolume'ları oluştur
      if (!await _mount(ctx, [rootPart, '/mnt'], ctx.log, isMock: ctx.isMock)) {
        return false;
      }
      if (!await ctx.runCmd(
        'btrfs',
        ['subvolume', 'create', '/mnt/@'],
        ctx.log,
        isMock: ctx.isMock,
      )) {
        return false;
      }
      if (createHomeSubvolume) {
        if (!await ctx.runCmd(
          'btrfs',
          ['subvolume', 'create', '/mnt/@home'],
          ctx.log,
          isMock: ctx.isMock,
        )) {
          return false;
        }
      }
      await ctx.mountSession!.unmount('/mnt');

      // Subvolume'ları bağla (fstab ile tutarlı seçenekler: compress=zstd:1)
      if (!await _mount(
        ctx,
        ['-o', 'subvol=@,compress=zstd:1', rootPart, '/mnt'],
        ctx.log,
        isMock: ctx.isMock,
      )) {
        return false;
      }
      if (createHomeSubvolume) {
        if (!await ctx.runCmd(
          'mkdir',
          ['-p', '/mnt/home'],
          ctx.log,
          isMock: ctx.isMock,
        )) {
          return false;
        }
        if (!await _mount(
          ctx,
          ['-o', 'subvol=@home,compress=zstd:1', rootPart, '/mnt/home'],
          ctx.log,
          isMock: ctx.isMock,
        )) {
          return false;
        }
      }
    } else {
      if (!await _mount(ctx, [rootPart, '/mnt'], ctx.log, isMock: ctx.isMock)) {
        return false;
      }
    }
    return true;
  }

  /// /boot bölümünü boş /mnt/boot dizinine bağlar (root bağlandıktan sonra).
  Future<bool> _mountBoot(StageContext ctx, String bootPart) async {
    if (!await ctx.runCmd(
      'sh',
      ['-c', emptyBootMountpointScript],
      ctx.log,
      isMock: ctx.isMock,
    )) {
      return false;
    }
    if (!await ctx.runCmd(
      'chmod',
      ['0555', '/mnt/boot'],
      ctx.log,
      isMock: ctx.isMock,
    )) {
      return false;
    }
    return _mount(ctx, [bootPart, '/mnt/boot'], ctx.log, isMock: ctx.isMock);
  }

  /// EFI bölümünü /mnt/boot/efi'ye bağlar
  Future<bool> _mountEfi(StageContext ctx, String efiPart) async {
    if (!await ctx.runCmd(
      'mkdir',
      ['-p', '-m', '0700', '/mnt/boot/efi'],
      ctx.log,
      isMock: ctx.isMock,
    )) {
      return false;
    }
    if (!await _mount(
      ctx,
      [efiPart, '/mnt/boot/efi'],
      ctx.log,
      isMock: ctx.isMock,
    )) {
      return false;
    }
    return true;
  }

  Future<bool> _mount(
    StageContext ctx,
    List<String> args,
    void Function(String) log, {
    bool isMock = false,
  }) => ctx.mountSession!.mount(args);

  String _partitionPath(String disk, int partitionNumber) {
    final needsP =
        disk.contains('nvme') ||
        disk.contains('loop') ||
        disk.contains('mmcblk');
    return needsP ? '${disk}p$partitionNumber' : '$disk$partitionNumber';
  }
}
