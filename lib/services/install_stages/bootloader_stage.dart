import 'other_systems_menu.dart';
import 'prepared_kernel_artifacts.dart';
import 'stage_context.dart';
import 'stage_result.dart';

const bootloaderKernelInstallScript =
    'set -e\n$preparedKernelDiscoveryScript'
    r'''
candidates="$(discover_prepared_kernels)"
while IFS="$(printf '\t')" read -r kver image; do
  echo "Preparing BLS entry for kernel: $kver"
  initrd="/boot/initramfs-$kver.img"
  [ -f "$initrd" ] && [ -s "$initrd" ] && [ -r "$initrd" ] && [ ! -L "$initrd" ] || exit 1
  # Fedora's dracut plugin skips regeneration when an initrd is supplied.
  kernel-install add "$kver" "$image" "$initrd"
  # Plugins may run depmod again with the inherited restrictive mask.
  # Only depmod gets 0022; kernel-install and all its other plugins keep 0077.
  (umask 022; exec depmod -a "$kver")
done <<CANDIDATES
$candidates
CANDIDATES
''';

final bootloaderManualKernelInstallScript = bootloaderKernelInstallScript
    .replaceAll('kernel-install add', 'kernel-install --boot-path=/boot add');

const otherSystemsScriptPath = '/mnt/etc/grub.d/41_ro_other_systems';

/// The GRUB environment is a regular file on the ESP, which GRUB can write as a
/// file; `/boot/grub2/grubenv` is the relative link to it, so grub2-mkconfig,
/// kernel-install and grub2-set-bootflag (which writes only the file, never a
/// raw Btrfs block) all reach the same environment. The ESP stub names it in
/// `env_block`; a key of that name inside the file would override the stub.
///
/// Every grub2-editenv call uses [grubenvEspPath]: for the default path it
/// probes the filesystem of /boot/grub2 (Btrfs) and adds a raw
/// `env_block=512+1`, whatever the link points to.
const grubenvPath = '/boot/grub2/grubenv';
const grubenvEspPath = '/boot/efi/EFI/fedora/grubenv';
const grubenvStubPath = '/EFI/fedora/grubenv';
const grubenvLinkTarget = '../efi/EFI/fedora/grubenv';
const grubenvLinkCheck =
    '[ -L /mnt$grubenvPath ] && '
    '[ "\$(readlink /mnt$grubenvPath)" = "$grubenvLinkTarget" ] && '
    '[ -f /mnt$grubenvEspPath ] && [ ! -L /mnt$grubenvEspPath ]';

const grubenvBlsdir = '/root/boot/loader/entries';
final _savedEntryPattern = RegExp(r'^[A-Za-z0-9._:+-]{1,200}$');
final _controlChars = RegExp(r'[\x00-\x1f\x7f]');

/// Checks `grub2-editenv` `list` output. Required:
/// `blsdir=/root/boot/loader/entries` (grub2-mkconfig's value; /boot lives in
/// the `root` subvolume, so without it blscfg finds no entries),
/// `boot_success=1` and, iff [hidden], `menu_auto_hide=1`.
/// Optional Fedora keys: `saved_entry`, `boot_indeterminate`, `kernelopts`.
/// `env_block` and every other key fail.
/// Returns the failure message, or null when it passes.
String? grubenvListProblem(String output, {required bool hidden}) {
  final lines = output
      .split('\n')
      .map((line) => line.trim())
      .where((line) => line.isNotEmpty)
      .toList();
  if (lines.any((l) => l.startsWith('env_block='))) {
    return 'grubenv env_block içeriyor; ESP yönlendirmesini geçersiz kılar.';
  }
  final values = <String, String>{};
  for (final line in lines) {
    final eq = line.indexOf('=');
    if (eq <= 0 || values.containsKey(line.substring(0, eq))) {
      return 'grubenv içinde geçersiz satır var.';
    }
    values[line.substring(0, eq)] = line.substring(eq + 1);
  }
  if (values['blsdir'] != grubenvBlsdir) {
    return 'grubenv blsdir=$grubenvBlsdir değil veya eksik; '
        'GRUB BLS girdilerini bulamaz.';
  }
  if (values['boot_success'] != '1') {
    return 'grubenv içinde boot_success=1 eksik.';
  }
  if (hidden && values['menu_auto_hide'] != '1') {
    return 'Gizli menü için grubenv menu_auto_hide=1 eksik.';
  }
  if (!hidden && values.containsKey('menu_auto_hide')) {
    return 'Görünür menüde grubenv menu_auto_hide içermemeli.';
  }
  final saved = values['saved_entry'];
  if (saved != null && !_savedEntryPattern.hasMatch(saved)) {
    return 'grubenv saved_entry değeri güvenli değil.';
  }
  final indeterminate = values['boot_indeterminate'];
  if (indeterminate != null && !{'0', '1', '2'}.contains(indeterminate)) {
    return 'grubenv boot_indeterminate değeri geçersiz.';
  }
  final kernelopts = values['kernelopts'];
  if (kernelopts != null &&
      (kernelopts.isEmpty || _controlChars.hasMatch(kernelopts))) {
    return 'grubenv kernelopts değeri geçersiz.';
  }
  const allowed = {
    'blsdir',
    'boot_success',
    'menu_auto_hide',
    'saved_entry',
    'boot_indeterminate',
    'kernelopts',
  };
  if (values.keys.any((k) => !allowed.contains(k))) {
    return 'grubenv içinde beklenmeyen anahtar var.';
  }
  return null;
}

/// Fedora menu auto-hide and boot-success pieces the hidden/visible menu needs.
const bootMenuPrerequisites = [
  '/mnt/etc/grub.d/12_menu_auto_hide',
  '/mnt/etc/grub.d/10_reset_boot_success',
  '/mnt/usr/bin/grub2-editenv',
  '/mnt/usr/lib/systemd/user/grub-boot-success.timer',
];

const bootloaderDracutScript =
    'set -e\n$preparedKernelDiscoveryScript'
    r'''
candidates="$(discover_prepared_kernels)"
while IFS="$(printf '\t')" read -r kver image; do
  echo "Generating initramfs for kernel: $kver"
  # Regenerate even existing Live/Compose indexes before dracut consumes them.
  # A subshell keeps the installer and initramfs generation mask unchanged.
  (umask 022; exec depmod -a "$kver")
  dracut -f "/boot/initramfs-$kver.img" "$kver"
done <<CANDIDATES
$candidates
CANDIDATES
''';

/// AŞAMA 7: Bootloader (Önyükleyici Kurulumu)
///
/// Fedora UEFI boot zincirini kurar ve yapılandırır:
/// - /etc/default/grub dosyasını temiz bir şekilde yazar
/// - dracut ile initramfs imajlarını yeniden oluşturur (grub'dan ÖNCE)
/// - kernel-install ile BLS girdilerini üretir
/// - korunan diğer sistemler için sabit chainload girdileri yazar (41_ro_other_systems)
/// - ESP üzerindeki grub.cfg stub dosyasını /boot/grub2/grub.cfg'ye yönlendirir
/// - grubenv'i ESP üzerinde oluşturur, /boot/grub2/grubenv'i ona bağlar ve menü
///   anahtarlarını yazar (menü gizli/görünür)
/// - UEFI firmware kaydını shimx64.efi'ye yazar
/// - grub2-mkconfig ile grub.cfg üretir
///
/// Fedora'da UEFI/Secure Boot akışında grub2-install doğru araç değildir.
/// İmzalı shim + grub EFI binary'leri paketlerden gelir; installer yalnızca
/// doğru grub.cfg stub'unu ve firmware boot kaydını hazırlamalıdır.
class BootloaderStage {
  const BootloaderStage();

  Future<StageResult> execute(StageContext ctx) async {
    if (ctx.reusesEsp && !await ctx.mountSession!.verifyProtectedEsp()) {
      return StageResult.fail('EFI yazı koruması geçersiz.');
    }
    if (ctx.bootMenuHidden && ctx.retainedSystems.isNotEmpty) {
      return StageResult.fail(
        'Boot menu cannot be hidden while other systems are retained.',
      );
    }
    final String otherSystemsScript;
    try {
      otherSystemsScript = renderOtherSystemsScript(ctx.retainedSystems);
    } on ArgumentError {
      return StageResult.fail('Retained system entries are invalid.');
    }
    if (!ctx.usesStandardStorage) {
      return StageResult.fail(
        'Bootloader requires the standard full/Btrfs layout.',
      );
    }
    if (!ctx.isMock) {
      final rootMount = await ctx.commandRunner.run('findmnt', [
        '-rn',
        '-o',
        'FSTYPE,FSROOT',
        '--mountpoint',
        '/mnt',
      ]);
      final separateBoot = await ctx.commandRunner.run('findmnt', [
        '-rn',
        '--mountpoint',
        '/mnt/boot',
      ]);
      final rootFields = rootMount.stdout.trim().split(RegExp(r'\s+'));
      if (!rootMount.started ||
          rootMount.exitCode != 0 ||
          (rootFields.length != 2 ||
              rootFields[0] != 'btrfs' ||
              rootFields[1] != '/root') ||
          !separateBoot.started ||
          separateBoot.exitCode != 1) {
        return StageResult.fail(
          'Bootloader requires root subvolume root and no separate /boot mount.',
        );
      }
    }
    ctx.log('════════════════════════════════════════════');
    ctx.log('[AŞAMA 7] Bootloader Kurulumu Başlatılıyor');
    ctx.log('════════════════════════════════════════════');

    // ── 7.0: EFI Bağlama Doğrulaması ──
    ctx.progress(
      0.88,
      'stage_progress_boot_verify_efi',
      'EFI bağlama noktası doğrulanıyor...',
    );

    final efiCheckResult = await ctx.commandRunner.run('findmnt', [
      '-rn',
      '-o',
      'SOURCE',
      '/mnt/boot/efi',
    ]);
    if (!efiCheckResult.started ||
        efiCheckResult.exitCode != 0 ||
        efiCheckResult.stdout.trim().isEmpty) {
      if (!ctx.isMock) {
        ctx.log('HATA: /mnt/boot/efi bağlı değil! Bootloader kurulamaz.');
        return StageResult.fail('EFI bölümü /mnt/boot/efi\'ye bağlı değil.');
      }
    }
    if (const ['free_space', 'manual'].contains(ctx.state['partitionMethod']) &&
        !ctx.isMock &&
        efiCheckResult.stdout.trim() != ctx.espPartition) {
      return StageResult.fail('EFI kaynağı onaylanan yeni bölümle eşleşmiyor.');
    }
    ctx.log('EFI doğrulandı: ${efiCheckResult.stdout.trim()} → /mnt/boot/efi');

    // ── 7.1: Root UUID Tespiti ve Kernel Cmdline ──
    ctx.progress(
      0.89,
      'stage_progress_boot_prepare_args',
      'Boot parametreleri hazırlanıyor...',
    );
    final uuidResult = await ctx.commandRunner.run('findmnt', [
      '-rn',
      '-o',
      'UUID',
      '/mnt',
    ]);
    final rootUuid = uuidResult.stdout.trim();
    if ((!uuidResult.started || uuidResult.exitCode != 0 || rootUuid.isEmpty) &&
        !ctx.isMock) {
      return StageResult.fail('Root bölümü UUID tespiti başarısız.');
    }
    final cmdlineUuid = ctx.isMock ? '1234-abcd' : rootUuid;
    final cmdlineWrite = await _requireCommand(ctx, 'sh', [
      '-c',
      'echo "root=UUID=$cmdlineUuid ro rootflags=subvol=root rhgb quiet" > /mnt/etc/kernel/cmdline',
    ], '/etc/kernel/cmdline yazılamadı.');
    if (cmdlineWrite != null) return cmdlineWrite;

    // ── 7.2: GRUB Yapılandırma Dosyası ──
    ctx.progress(
      0.90,
      'stage_progress_boot_configure_grub',
      'GRUB2 yapılandırılıyor...',
    );

    // LiveCD label hatalarından temizleyerek yaz
    final grubDefaultsWrite = await _requireCommand(ctx, 'sh', [
      '-c',
      '''
cat > /mnt/etc/default/grub << 'EOF'
GRUB_TIMEOUT=5
GRUB_DISTRIBUTOR="\$(sed 's, release .*\$,,g' /etc/system-release)"
GRUB_DEFAULT=saved
GRUB_DISABLE_SUBMENU=true
GRUB_TERMINAL_OUTPUT="console"
GRUB_CMDLINE_LINUX="rhgb quiet"
GRUB_DISABLE_RECOVERY="true"
GRUB_ENABLE_BLSCFG=true
GRUB_DISABLE_OS_PROBER=true
EOF
      ''',
    ], '/etc/default/grub yazılamadı.');
    if (grubDefaultsWrite != null) return grubDefaultsWrite;

    for (final path in bootMenuPrerequisites) {
      final missing = await _requireCommand(ctx, 'test', [
        '-f',
        path,
      ], 'Önyükleme menüsü bileşeni eksik: $path');
      if (missing != null) return missing;
    }

    // Static chainload entries for retained systems; os-prober stays disabled.
    final otherSystemsWrite = ctx.retainedSystems.isEmpty
        ? await _removeOtherSystemsScript(ctx)
        : await _writeOtherSystemsScript(ctx, otherSystemsScript);
    if (otherSystemsWrite != null) return otherSystemsWrite;

    // ── 7.3: Initramfs Yeniden Oluşturma (Dracut) — GRUB'DAN ÖNCE ──
    ctx.progress(
      0.92,
      'stage_progress_boot_update_initramfs',
      'Initramfs imajları güncelleniyor (Dracut)...',
    );

    final dracutResult = await _requireCommand(ctx, 'chroot', [
      '/mnt',
      'sh',
      '-c',
      bootloaderDracutScript,
    ], 'Dracut initramfs oluşturma başarısız.');
    if (dracutResult != null) return dracutResult;
    ctx.log('✓ Dracut initramfs başarıyla oluşturuldu.');

    // ── 7.4: BLS (Boot Loader Spec) Girişleri (kernel-install) ──
    ctx.progress(
      0.93,
      'stage_progress_boot_create_bls',
      'Bootloader girişleri oluşturuluyor (BLS)...',
    );

    // The link must exist first: kernel-install's saved_entry and
    // grub2-mkconfig's blsdir are written through it.
    final grubenvSetup = await _createGrubenv(ctx);
    if (grubenvSetup != null) return grubenvSetup;

    // Prepare every complete kernel supplied by Compose without selecting a channel.
    final kernelInstallResult = await _requireCommand(ctx, 'chroot', [
      '/mnt',
      'sh',
      '-c',
      ctx.approvedManualPlan != null
          ? bootloaderManualKernelInstallScript
          : bootloaderKernelInstallScript,
    ], 'kernel-install başarısız oldu.');
    if (kernelInstallResult != null) return kernelInstallResult;

    // ── 7.5: ESP stub ve EFI binary doğrulaması ──
    ctx.progress(
      0.94,
      'stage_progress_boot_validate_chain',
      'EFI önyükleme zinciri doğrulanıyor...',
    );

    StageResult? failure = await _requireCommand(ctx, 'test', [
      '-f',
      '/mnt/boot/efi/EFI/fedora/shimx64.efi',
    ], 'shimx64.efi ESP üzerinde bulunamadı.');
    if (failure != null) return failure;

    failure = await _requireCommand(ctx, 'test', [
      '-f',
      '/mnt/boot/efi/EFI/fedora/grubx64.efi',
    ], 'grubx64.efi ESP üzerinde bulunamadı.');
    if (failure != null) return failure;

    final prefixUuid = cmdlineUuid;

    if (ctx.reusesEsp && !await ctx.mountSession!.verifyProtectedEsp()) {
      return StageResult.fail('EFI yazı koruması geçersiz.');
    }
    // prefix must stay on Btrfs: Fedora's 10_linux points blscfg at the BLS
    // entries relative to it (an ESP prefix leaves the menu without kernels).
    // env_block has no device: Fedora's 00_header prepends (${dev}) when that
    // variable is set, else (${root}) (the ESP), so nothing here is named dev.
    failure = await _requireCommand(ctx, 'sh', [
      '-c',
      '''
cat > /mnt/boot/efi/EFI/fedora/grub.cfg << 'EOF'
search --no-floppy --fs-uuid --set=ro_root $prefixUuid
set prefix=(\$ro_root)/root/boot/grub2
export prefix
set env_block=$grubenvStubPath
export env_block
configfile \$prefix/grub.cfg
EOF
      ''',
    ], 'ESP grub.cfg yönlendirme dosyası yazılamadı.');
    if (failure != null) return failure;
    ctx.log('✓ EFI grub.cfg yönlendirme stub dosyası yazıldı.');

    // ── 7.6: GRUB Konfigürasyon Dosyası Üretimi — DRACUT'DAN SONRA ──
    ctx.progress(
      0.96,
      'stage_progress_boot_generate_grub_config',
      'GRUB konfigürasyonu üretiliyor...',
    );

    final grubMkconfigResult = await _requireCommand(ctx, 'chroot', [
      '/mnt',
      'grub2-mkconfig',
      '-o',
      '/boot/grub2/grub.cfg',
    ], 'grub2-mkconfig başarısız oldu.');
    if (grubMkconfigResult != null) return grubMkconfigResult;
    ctx.log('✓ GRUB konfigürasyonu üretildi.');

    if (!ctx.isMock) {
      final cfg = await ctx.commandRunner.run('cat', [
        '/mnt/boot/grub2/grub.cfg',
      ]);
      if (!cfg.started || cfg.exitCode != 0) {
        return StageResult.fail('Üretilen grub.cfg okunamadı.');
      }
      final errors = verifyOtherSystemsInGrubCfg(
        cfg.stdout,
        ctx.retainedSystems,
      );
      if (errors.isNotEmpty) {
        for (final error in errors) {
          ctx.log('HATA: $error');
        }
        return StageResult.fail(
          'grub.cfg diğer sistem girdileri doğrulanamadı.',
        );
      }
    }

    // Written after grub2-mkconfig (which exports GRUB_GRUBENV_UPDATE=yes) so
    // the strict key check below reflects the final environment block.
    final grubenvResult = await _writeGrubenv(ctx);
    if (grubenvResult != null) return grubenvResult;

    // ── 7.7: EFI firmware boot kaydı ──
    ctx.progress(
      0.97,
      'stage_progress_boot_write_firmware_entry',
      'UEFI firmware boot girdisi yazılıyor...',
    );
    final efiDevice = _parseEfiPartition(efiCheckResult.stdout.trim());
    if (efiDevice == null && !ctx.isMock) {
      return StageResult.fail(
        'EFI bölüm aygıtı ayrıştırılamadı: ${efiCheckResult.stdout.trim()}',
      );
    }

    final isFree = ctx.state['partitionMethod'] == 'free_space';
    final manual = ctx.approvedManualPlan;
    final efiDisk = manual != null
        ? manual.plan.snapshot.device.path
        : isFree
        ? ctx.approvedFreeSpacePlan!.plan.snapshot.device.path
        : ctx.isMock
        ? '/dev/vda'
        : efiDevice!.disk;
    final efiPartNum = manual != null
        ? '${manual.plan.esp.number}'
        : isFree
        ? '${ctx.approvedFreeSpacePlan!.plan.espNumber}'
        : ctx.isMock
        ? '1'
        : efiDevice!.partition;
    failure = await _requireCommand(ctx, 'efibootmgr', [
      '-c',
      '-d',
      efiDisk,
      '-p',
      efiPartNum,
      '-L',
      'Ro-ASD',
      '-l',
      r'\EFI\fedora\shimx64.efi',
    ], 'EFI boot kaydı oluşturulamadı.');
    if (failure != null) return failure;
    ctx.log('✓ UEFI firmware kaydı shimx64.efi için oluşturuldu.');

    ctx.log('[AŞAMA 7] Bootloader kurulumu tamamlandı.');
    return StageResult.ok(
      ctx.t('stage_result_bootloader_done', 'Bootloader kurulumu tamamlandı.'),
    );
  }

  Future<StageResult?> _writeOtherSystemsScript(
    StageContext ctx,
    String script,
  ) async {
    final write = await _requireCommand(ctx, 'sh', [
      '-c',
      "cat > $otherSystemsScriptPath << 'RO_OTHER_SYSTEMS_EOF'\n"
          '${script}RO_OTHER_SYSTEMS_EOF\n',
    ], 'Diğer sistemler menü betiği yazılamadı.');
    if (write != null) return write;
    return _requireCommand(ctx, 'chmod', [
      '0755',
      otherSystemsScriptPath,
    ], 'Diğer sistemler menü betiği çalıştırılabilir yapılamadı.');
  }

  Future<StageResult?> _removeOtherSystemsScript(StageContext ctx) async {
    final remove = await _requireCommand(ctx, 'rm', [
      '-f',
      otherSystemsScriptPath,
    ], 'Eski diğer sistemler menü betiği silinemedi.');
    if (remove != null) return remove;
    return _requireCommand(ctx, 'sh', [
      '-c',
      '[ ! -e $otherSystemsScriptPath ] && [ ! -L $otherSystemsScriptPath ]',
    ], 'Eski diğer sistemler menü betiği hâlâ mevcut.');
  }

  /// Creates the empty ESP environment and points [grubenvPath] at it.
  Future<StageResult?> _createGrubenv(StageContext ctx) async {
    if (ctx.reusesEsp && !await ctx.mountSession!.verifyProtectedEsp()) {
      return StageResult.fail('EFI yazı koruması geçersiz.');
    }
    return await _requireCommand(ctx, 'chroot', [
          '/mnt',
          'grub2-editenv',
          grubenvEspPath,
          'create',
        ], 'ESP grubenv oluşturulamadı.') ??
        // No -r: a directory here is unexpected and must fail, not disappear.
        await _requireCommand(ctx, 'rm', [
          '-f',
          '/mnt$grubenvPath',
        ], 'Eski $grubenvPath silinemedi.') ??
        await _requireCommand(ctx, 'ln', [
          '-sT',
          grubenvLinkTarget,
          '/mnt$grubenvPath',
        ], '$grubenvPath bağlantısı oluşturulamadı.');
  }

  Future<StageResult?> _writeGrubenv(StageContext ctx) async {
    if (ctx.reusesEsp && !await ctx.mountSession!.verifyProtectedEsp()) {
      return StageResult.fail('EFI yazı koruması geçersiz.');
    }
    final link = await _requireCommand(
      ctx,
      'sh',
      ['-c', grubenvLinkCheck],
      'grub2-mkconfig sonrası $grubenvPath, ESP grubenv dosyasına beklenen '
          'bağlantı değil.',
    );
    if (link != null) return link;
    // kernel-install and 10_linux use the default path, which adds env_block.
    for (final args in [
      ['unset', 'env_block'],
      ['set', 'boot_success=1'],
      if (ctx.bootMenuHidden)
        ['set', 'menu_auto_hide=1']
      else
        ['unset', 'menu_auto_hide'],
    ]) {
      final failure = await _requireCommand(ctx, 'chroot', [
        '/mnt',
        'grub2-editenv',
        grubenvEspPath,
        ...args,
      ], 'grubenv yazılamadı.');
      if (failure != null) return failure;
    }
    if (ctx.isMock) return null;

    final list = await ctx.commandRunner.run('chroot', [
      '/mnt',
      'grub2-editenv',
      grubenvEspPath,
      'list',
    ]);
    if (!list.started || list.exitCode != 0) {
      return StageResult.fail('grubenv okunamadı.');
    }
    final problem = grubenvListProblem(list.stdout, hidden: ctx.bootMenuHidden);
    if (problem != null) {
      ctx.log('HATA: $problem');
      return StageResult.fail(problem);
    }
    ctx.log(
      '✓ ESP grubenv hazır (menü: '
      '${ctx.bootMenuHidden ? 'gizli' : 'görünür'}).',
    );
    return null;
  }

  Future<StageResult?> _requireCommand(
    StageContext ctx,
    String cmd,
    List<String> args,
    String errorMessage, {
    List<int> allowedExitCodes = const [0],
  }) async {
    final ok = await ctx.runCmd(
      cmd,
      args,
      ctx.log,
      isMock: ctx.isMock,
      allowedExitCodes: allowedExitCodes,
    );
    if (ok) {
      return null;
    }

    ctx.log('HATA: $errorMessage');
    return StageResult.fail(errorMessage);
  }

  _EfiPartition? _parseEfiPartition(String device) {
    if (!device.startsWith('/dev/')) return null;

    final nvmeOrMmc = RegExp(
      r'^(/dev/(?:nvme\d+n\d+|mmcblk\d+|loop\d+))p(\d+)$',
    );
    final classic = RegExp(r'^(/dev/[a-zA-Z]+)(\d+)$');

    final nvmeMatch = nvmeOrMmc.firstMatch(device);
    if (nvmeMatch != null) {
      return _EfiPartition(nvmeMatch.group(1)!, nvmeMatch.group(2)!);
    }

    final classicMatch = classic.firstMatch(device);
    if (classicMatch != null) {
      return _EfiPartition(classicMatch.group(1)!, classicMatch.group(2)!);
    }

    return null;
  }
}

class _EfiPartition {
  const _EfiPartition(this.disk, this.partition);

  final String disk;
  final String partition;
}
