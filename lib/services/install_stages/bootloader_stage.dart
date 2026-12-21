import '../command_runner.dart';
import '../../models/manual_v2_luks.dart';
import 'kernel_install_config.dart';
import 'other_systems_menu.dart';
import 'prepared_kernel_artifacts.dart';
import 'firmware_boot_entry.dart';
import 'leftover_cleanup.dart';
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
  # BOOT_ROOT, not --boot-path: the option also demands the XBOOTLDR partition
  # type, which /boot deliberately does not have. install.conf already says the
  # same for later updates; the environment also outranks every drop-in, such as
  # one in the live system's /run, before stage 8 has checked the result.
  # Fedora's dracut plugin skips regeneration when an initrd is supplied.
  BOOT_ROOT=/boot kernel-install add "$kver" "$image" "$initrd"
  # Plugins may run depmod again with the inherited restrictive mask.
  # Only depmod gets 0022; kernel-install and all its other plugins keep 0077.
  (umask 022; exec depmod -a "$kver")
done <<CANDIDATES
$candidates
CANDIDATES
''';

const otherSystemsScriptPath = '/mnt/etc/grub.d/41_ro_other_systems';

/// A regular file on the ext4 /boot, as on stock Fedora: GRUB, grub2-editenv and
/// grub2-set-bootflag all read and write this one file. On Btrfs, Fedora's tools
/// split it between the file and a raw block.
const grubenvPath = '/boot/grub2/grubenv';

/// rsync never copies the live environment; only a missing file is created, so
/// an existing one keeps its keys. Runs in the target.
const grubenvCreateScript = r'''
set -e
env=/boot/grub2/grubenv
if [ -L "$env" ]; then rm -f -- "$env"; fi
[ -e "$env" ] || grub2-editenv "$env" create
[ -f "$env" ] && [ ! -L "$env" ]
''';

/// Regular file, exactly 1024 bytes, GRUB's signature line. Runs on the live
/// system against the mounted target.
const grubenvFileCheck =
    'set -e; env=/mnt$grubenvPath; '
    r'[ -f "$env" ] && [ ! -L "$env" ]; '
    r'[ "$(stat -c %s "$env")" = 1024 ]; '
    r'[ "$(head -n 1 "$env")" = "# GRUB Environment Block" ]';

/// [boot] is the approved /boot partition: it must be mounted as ext4, whole.
bool isApprovedBootMount(CommandResult result, String boot) {
  final fields = result.stdout.trim().split(RegExp(r'\s+'));
  return result.started &&
      result.exitCode == 0 &&
      fields.length == 3 &&
      fields[0] == boot &&
      fields[1] == 'ext4' &&
      fields[2] == '/';
}

/// Manual v2 without a separate /boot (phase 2a / C): /mnt/boot must be a
/// real directory of the mounted root (no link, no mount point; the same
/// device as /mnt, i.e. inside a Btrfs root's `root` subvolume and not a
/// nested subvolume). Runs on the live system. Each test is its own command:
/// `set -e` ignores a failure inside an `&&` list.
const bootDirectoryInRootCheck =
    'set -e; [ -d /mnt/boot ]; [ ! -L /mnt/boot ]; '
    r'[ "$(stat -c %d /mnt/boot)" = "$(stat -c %d /mnt)" ]; '
    '! findmnt -rn --mountpoint /mnt/boot >/dev/null 2>&1';

/// Phase 2a / C, review fix 1: without a separate /boot, GRUB's own reader
/// (grub2-probe, the same file-system drivers as grubx64.efi of the same
/// grub2 build) must read the file system holding /boot/grub2: its UUID
/// must be [uuid] (the one the ESP stub searches) and its GRUB name [fsName]
/// (`ext2` for ext4). A feature GRUB cannot read (a new XFS or ext4 incompat
/// flag, say) fails here, before the first boot; grub2-mkconfig hides such
/// probe errors. Runs in the target; the failure message, or null.
Future<String?> grubProbeProblem(
  StageContext ctx,
  String uuid,
  String fsName,
) async {
  if (ctx.isMock) return null;
  final seen = <String>[];
  for (final target in ['fs_uuid', 'fs']) {
    final result = await ctx.commandRunner.run('chroot', [
      '/mnt',
      'grub2-probe',
      '--target=$target',
      '/boot/grub2',
    ]);
    if (!result.started || result.exitCode != 0) {
      return 'GRUB /boot/grub2 dosya sistemini okuyamıyor (grub2-probe).';
    }
    seen.add(result.stdout.trim());
  }
  if (seen[0] != uuid) {
    return 'GRUB /boot için başka bir dosya sistemi görüyor (UUID).';
  }
  if (seen[1] != fsName) {
    return 'GRUB /boot dosya sistemini $fsName olarak tanımıyor.';
  }
  return null;
}

const bootMountQuery = [
  '-rn',
  '-o',
  'SOURCE,FSTYPE,FSROOT',
  '--mountpoint',
  '/mnt/boot',
];

final _savedEntryPattern = RegExp(r'^[A-Za-z0-9._:+-]{1,200}$');
final _controlChars = RegExp(r'[\x00-\x1f\x7f]');

final _envBlockPattern = RegExp(r'^[0-9]{1,12}\+[0-9]{1,6}$');

/// Checks `grub2-editenv - list` output. Required: `boot_success=1` and, iff
/// [hidden], `menu_auto_hide=1`. Optional Fedora keys: `saved_entry`,
/// `boot_indeterminate`, `kernelopts`. `env_block` and `blsdir` belong to a
/// Btrfs /boot; they and every other key fail, except for a /boot inside a
/// Btrfs root (manual v2, phase 2a / C), given as [btrfsBlsDir]: Fedora's
/// grub2-mkconfig then sets `blsdir` to exactly that path (required: GRUB's
/// blscfg finds no entry without it), and Fedora's grub2-editenv may keep
/// the boot flags in a raw block of the Btrfs header
/// (`env_block=SECTOR+COUNT`, optional, digits only).
/// Returns the failure message, or null when it passes.
String? grubenvListProblem(
  String output, {
  required bool hidden,
  String? btrfsBlsDir,
}) {
  final lines = output
      .split('\n')
      .map((line) => line.trim())
      .where((line) => line.isNotEmpty)
      .toList();
  if (btrfsBlsDir == null) {
    for (final key in ['env_block', 'blsdir']) {
      if (lines.any((l) => l.startsWith('$key='))) {
        return 'grubenv $key içeriyor; /boot ayrı ext4 bölümü gibi görünmüyor.';
      }
    }
  }
  final values = <String, String>{};
  for (final line in lines) {
    final eq = line.indexOf('=');
    if (eq <= 0 || values.containsKey(line.substring(0, eq))) {
      return 'grubenv içinde geçersiz satır var.';
    }
    values[line.substring(0, eq)] = line.substring(eq + 1);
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
  if (btrfsBlsDir != null) {
    if (values['blsdir'] != btrfsBlsDir) {
      return 'grubenv blsdir $btrfsBlsDir değil; GRUB BLS girdilerini bulamaz.';
    }
    final block = values['env_block'];
    if (block != null && !_envBlockPattern.hasMatch(block)) {
      return 'grubenv env_block değeri geçersiz.';
    }
  }
  final allowed = {
    'boot_success',
    'menu_auto_hide',
    'saved_entry',
    'boot_indeterminate',
    'kernelopts',
    if (btrfsBlsDir != null) ...['blsdir', 'env_block'],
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

/// Manual v2 with an XFS root: XFS is a module in Fedora's kernel, so every
/// initramfs (this install's and every later kernel's) must carry it to mount
/// the root. ext4 and Btrfs are built into the kernel.
const manualV2XfsDracutConf =
    '/etc/dracut.conf.d/90-ro-installer-root-xfs.conf';
const manualV2XfsDracutLine = 'add_drivers+=" xfs "';

/// Writes [manualV2XfsDracutConf] into the target (path and line as argv).
const manualV2XfsDracutScript =
    r'mkdir -p "/mnt$(dirname "$1")" && printf "%s\n" "$2" > "/mnt$1"';

/// Phase 2a / F review 1: writes `$1` as the target's /etc/vconsole.conf.
const manualV2LuksVconsoleScript = r'printf "%s" "$1" > /mnt/etc/vconsole.conf';

/// GRUB_CMDLINE_LINUX of every install but manual v2.
const standardGrubCmdlineLinux = 'rhgb quiet';

/// Writes /mnt/etc/default/grub. Fedora's grub2-mkconfig (10_linux
/// `update_bls_cmdline`, on every run) rewrites every BLS `options` line, and
/// /etc/kernel/cmdline when it is older than this file, to
/// `root=<device> ro [rootflags=subvol=<root subvolume>] <cmdlineLinux>`:
/// [cmdlineLinux] must hold every argument of the kernel command line after
/// those.
String grubDefaultsScript(String cmdlineLinux) =>
    '''
cat > /mnt/etc/default/grub << 'EOF'
GRUB_TIMEOUT=5
GRUB_DISTRIBUTOR="\$(sed 's, release .*\$,,g' /etc/system-release)"
GRUB_DEFAULT=saved
GRUB_DISABLE_SUBMENU=true
GRUB_TERMINAL_OUTPUT="console"
GRUB_CMDLINE_LINUX="$cmdlineLinux"
GRUB_DISABLE_RECOVERY="true"
GRUB_ENABLE_BLSCFG=true
GRUB_DISABLE_OS_PROBER=true
EOF
      ''';

/// The block markers of ro-theme's `ro-grub-theme`, so that on the installed
/// system `ro-grub-theme status` reports the theme on and `ro-grub-theme
/// disable` removes it. Unlike `ro-grub-theme enable`, the installer's block
/// sets only the theme and the graphical terminal: the hidden menu (grubenv
/// menu_auto_hide; shown again after a failed boot through Fedora's
/// boot_success) and the UEFI firmware entry stay the installer's decisions.
const roGrubThemeBegin =
    '# BEGIN ro-theme (ro-grub-theme tarafından yönetilir; '
    'kaldırmak için: ro-grub-theme disable)';
const roGrubThemeEnd = '# END ro-theme';

/// Puts ro-theme's GRUB theme where GRUB reads it at boot ($1 is the target
/// root, $2 and $3 the block markers). The package installs it under
/// /usr/share; GRUB needs it under /boot, and grub2-mkconfig turns the path
/// into the right device and path (separate /boot, Btrfs subvolume). No
/// theme in the target, or a copy that fails, leaves the plain console menu.
const grubThemeScript = r'''
root="$1"
src="$root/usr/share/grub/themes/ro"
dst="$root/boot/grub2/themes/ro"
if [ ! -f "$src/theme.txt" ]; then
  echo "Ro GRUB teması yok ($src); menü düz metin kalır."
  exit 0
fi
rm -rf "$dst"
if ! { mkdir -p "$root/boot/grub2/themes" && cp -a "$src" "$dst" \
       && [ -f "$dst/theme.txt" ]; }; then
  rm -rf "$dst"
  echo "UYARI: Ro GRUB teması /boot'a kopyalanamadı; menü düz metin kalır."
  exit 0
fi
printf '\n%s\n%s\n%s\n%s\n' "$2" \
  'GRUB_THEME="/boot/grub2/themes/ro/theme.txt"' \
  'GRUB_TERMINAL_OUTPUT="gfxterm"' "$3" >> "$root/etc/default/grub" || exit 1
echo "Ro GRUB teması /boot/grub2/themes/ro altına kuruldu."
''';

/// AŞAMA 7: Bootloader (Önyükleyici Kurulumu)
///
/// Fedora UEFI boot zincirini kurar ve yapılandırır:
/// - /etc/default/grub dosyasını temiz bir şekilde yazar
/// - dracut ile initramfs imajlarını yeniden oluşturur (grub'dan ÖNCE)
/// - kernel-install ile BLS girdilerini üretir
/// - korunan diğer sistemler için sabit chainload girdileri yazar (41_ro_other_systems)
/// - ESP üzerindeki grub.cfg stub dosyasını /boot'taki grub2/grub.cfg'ye yönlendirir
///   (ayrı ext4 /boot; elle bölümleme v2'de /boot kökün içinde de olabilir)
/// - /boot/grub2/grubenv dosyasına menü anahtarlarını yazar (menü gizli/görünür)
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
    final v2 = ctx.approvedManualV2Plan != null;
    if (v2 ? !ctx.usesManualV2Layout : !ctx.usesStandardStorage) {
      return StageResult.fail(
        'Bootloader requires the standard full/Btrfs layout.',
      );
    }
    final target = ctx.manualV2Target;
    final identities = ctx.manualV2Identities;
    // Phase 2a / C: without a separate /boot (v2 only) GRUB reads /boot from
    // the root file system.
    final separateBoot = !v2 || target!.separateBoot;
    // Stage 6 read every identity; GRUB finds /boot by its own UUID (the
    // /boot row's, or the root's when /boot lives inside it).
    final bootRow = v2 ? target!.bootFileSystem : null;
    if (v2 &&
        (identities == null ||
            identities[target!.root.number] == null ||
            identities[bootRow!.number] == null ||
            identities[bootRow.number]!.byPartition)) {
      return StageResult.fail('Elle bölümleme v2 kimlikleri okunamadı.');
    }
    // The root as mounted: v1 always the Btrfs `root` subvolume; v2 the
    // plan's root file system (its `root` subvolume when Btrfs).
    final rootType = v2 ? target!.layout.mounts.first.type : 'btrfs';
    final rootFsRoot = v2 && target!.rootFlags == null ? '/' : '/root';
    if (!ctx.isMock) {
      final rootMount = await ctx.commandRunner.run('findmnt', [
        '-rn',
        '-o',
        'FSTYPE,FSROOT',
        '--mountpoint',
        '/mnt',
      ]);
      final bool bootOk;
      if (separateBoot) {
        final bootMount = await ctx.commandRunner.run(
          'findmnt',
          bootMountQuery,
        );
        bootOk = isApprovedBootMount(bootMount, ctx.bootPartition);
      } else {
        final bootDir = await ctx.commandRunner.run('sh', [
          '-c',
          bootDirectoryInRootCheck,
        ]);
        bootOk = bootDir.started && bootDir.exitCode == 0;
      }
      final rootFields = rootMount.stdout.trim().split(RegExp(r'\s+'));
      if (!rootMount.started ||
          rootMount.exitCode != 0 ||
          (rootFields.length != 2 ||
              rootFields[0] != rootType ||
              rootFields[1] != rootFsRoot) ||
          !bootOk) {
        return StageResult.fail(
          separateBoot
              ? 'Bootloader requires root subvolume root and the approved ext4 /boot.'
              : 'Bootloader requires the approved root and /boot as a plain '
                    'directory of it.',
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
    if (!ctx.isMock && efiCheckResult.stdout.trim() != ctx.espPartition) {
      return StageResult.fail('EFI kaynağı onaylanan bölümle eşleşmiyor.');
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
    final String bootUuid;
    if (separateBoot) {
      final bootUuidResult = await ctx.commandRunner.run('findmnt', [
        '-rn',
        '-o',
        'UUID',
        '--mountpoint',
        '/mnt/boot',
      ]);
      bootUuid = ctx.isMock ? '5678-ef01' : bootUuidResult.stdout.trim();
      if (!ctx.isMock &&
          (!bootUuidResult.started ||
              bootUuidResult.exitCode != 0 ||
              !RegExp(
                r'^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$',
              ).hasMatch(bootUuid))) {
        return StageResult.fail('/boot bölümü UUID tespiti başarısız.');
      }
    } else {
      // /boot is a directory of the root: GRUB finds the root's UUID.
      bootUuid = ctx.isMock ? '1234-abcd' : rootUuid;
    }
    final cmdlineUuid = ctx.isMock ? '1234-abcd' : rootUuid;
    if (v2 &&
        !ctx.isMock &&
        (rootUuid != identities![target!.root.number]!.uuid ||
            bootUuid != identities[bootRow!.number]!.uuid)) {
      return StageResult.fail('Kök veya /boot kimliği değişti.');
    }
    final cmdline = v2
        ? target!.kernelCmdline(identities![target.root.number]!)
        : 'root=UUID=$cmdlineUuid ro rootflags=subvol=root rhgb quiet';
    final cmdlineWrite = await _requireCommand(ctx, 'sh', [
      '-c',
      'echo "$cmdline" > /mnt/etc/kernel/cmdline',
    ], '/etc/kernel/cmdline yazılamadı.');
    if (cmdlineWrite != null) return cmdlineWrite;
    // The session's umask is 077; Fedora ships this file world-readable.
    final cmdlineMode = await _requireCommand(ctx, 'chmod', [
      '0644',
      '/mnt/etc/kernel/cmdline',
    ], '/etc/kernel/cmdline izinleri ayarlanamadı.');
    if (cmdlineMode != null) return cmdlineMode;

    // ── 7.2: GRUB Yapılandırma Dosyası ──
    ctx.progress(
      0.90,
      'stage_progress_boot_configure_grub',
      'GRUB2 yapılandırılıyor...',
    );

    // LiveCD label hatalarından temizleyerek yaz
    final grubDefaultsWrite = await _requireCommand(ctx, 'sh', [
      '-c',
      grubDefaultsScript(
        v2
            // Phase 2a / F: an encrypted root's rd.luks.uuid= too.
            ? target!.grubCmdlineLinuxFor(identities![target.root.number]!)
            : standardGrubCmdlineLinux,
      ),
    ], '/etc/default/grub yazılamadı.');
    if (grubDefaultsWrite != null) return grubDefaultsWrite;

    for (final path in bootMenuPrerequisites) {
      final missing = await _requireCommand(ctx, 'test', [
        '-f',
        path,
      ], 'Önyükleme menüsü bileşeni eksik: $path');
      if (missing != null) return missing;
    }

    // The Ro theme for the menu (hidden or not); without it, the plain menu.
    final themeWrite = await _requireCommand(ctx, 'sh', [
      '-c',
      grubThemeScript,
      'sh',
      '/mnt',
      roGrubThemeBegin,
      roGrubThemeEnd,
    ], '/etc/default/grub içine GRUB teması yazılamadı.');
    if (themeWrite != null) return themeWrite;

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

    if (v2 && target!.rootFileSystem == 'xfs') {
      final conf = await _requireCommand(ctx, 'sh', [
        '-c',
        manualV2XfsDracutScript,
        'ro-installer-write',
        manualV2XfsDracutConf,
        manualV2XfsDracutLine,
      ], 'XFS kök için dracut ayarı yazılamadı.');
      if (conf != null) return conf;
    }

    // Phase 2a / F review 1: any encrypted row: the console keymap the
    // passphrase was typed in (stage 2 mapped the live layout), before dracut
    // copies vconsole.conf into the initramfs.
    if (v2 && target!.encryptedRows.isNotEmpty) {
      final keyboard = ctx.luksKeyboard;
      if (keyboard == null) {
        return StageResult.fail('Şifreleme için konsol klavye düzeni yok.');
      }
      final vconsole = await _requireCommand(ctx, 'sh', [
        '-c',
        manualV2LuksVconsoleScript,
        'ro-installer-write',
        ManualV2Luks.vconsole(keyboard),
      ], '/etc/vconsole.conf yazılamadı.');
      if (vconsole != null) return vconsole;
    }
    // Phase 2a / F: an encrypted root needs dracut's crypt module.
    if (v2 && target!.root.encrypt) {
      final conf = await _requireCommand(ctx, 'sh', [
        '-c',
        manualV2XfsDracutScript,
        'ro-installer-write',
        ManualV2Luks.dracutConf,
        ManualV2Luks.dracutLine,
      ], 'Şifreli kök için dracut ayarı yazılamadı.');
      if (conf != null) return conf;
    }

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

    // kernel-install writes saved_entry into it.
    final grubenvSetup = await _requireCommand(ctx, 'chroot', [
      '/mnt',
      'sh',
      '-c',
      grubenvCreateScript,
    ], '$grubenvPath oluşturulamadı.');
    if (grubenvSetup != null) return grubenvSetup;

    final kernelInstallConfig = await _requireCommand(ctx, 'chroot', [
      '/mnt',
      'sh',
      '-c',
      kernelInstallConfigScript,
    ], '/etc/kernel/install.conf yazılamadı.');
    if (kernelInstallConfig != null) return kernelInstallConfig;

    // Prepare every complete kernel supplied by Compose without selecting a channel.
    final kernelInstallResult = await _requireCommand(ctx, 'chroot', [
      '/mnt',
      'sh',
      '-c',
      bootloaderKernelInstallScript,
    ], 'kernel-install başarısız oldu.');
    if (kernelInstallResult != null) return kernelInstallResult;

    // Phase 2a / C: GRUB must read /boot inside the root before the stub
    // points it there. Phase 2a / D: also a kept /boot (an old ext4 whose
    // features this GRUB may not read), before the stub names it.
    if (!separateBoot || (bootRow?.keepsData ?? false)) {
      final problem = await grubProbeProblem(
        ctx,
        bootUuid,
        target!.grubFileSystem,
      );
      if (problem != null) {
        ctx.log('HATA: $problem');
        return StageResult.fail(problem);
      }
    }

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

    if (ctx.reusesEsp && !await ctx.mountSession!.verifyProtectedEsp()) {
      return StageResult.fail('EFI yazı koruması geçersiz.');
    }
    // Fedora's stock stub (grub2 gen_grub_cfgstub / Anaconda), unchanged:
    // the UUID of the file system holding /boot and `grub2-mkrelpath
    // /boot/grub2` (/grub2 on a separate /boot; phase 2a / C: /boot/grub2 or
    // /root/boot/grub2 inside the root).
    final grubDirectory = v2 ? target!.grubDirectory : '/grub2';
    failure = await _requireCommand(ctx, 'sh', [
      '-c',
      '''
cat > /mnt/boot/efi/EFI/fedora/grub.cfg << 'EOF'
search --no-floppy --root-dev-only --fs-uuid --set=dev $bootUuid
set prefix=(\$dev)$grubDirectory
export \$prefix
configfile \$prefix/grub.cfg
EOF
      ''',
    ], 'ESP grub.cfg yönlendirme dosyası yazılamadı.');
    if (failure != null) return failure;
    ctx.log('✓ EFI grub.cfg yönlendirme stub dosyası yazıldı.');

    // shim's fallback recreates a lost firmware entry from this file; with
    // the stock "Fedora" label it would also add a "Fedora" entry next to
    // the Ro-ASD one whenever the firmware starts the removable path. Only
    // the label is at stake: a failure keeps the stock file and is a warning.
    if (await ctx.runCmd('sh', [
      '-c',
      fallbackCsvScript('/mnt/boot/efi/EFI/fedora'),
    ], ctx.log, isMock: ctx.isMock)) {
      ctx.log('✓ shim fallback girdisi (BOOTX64.CSV) Ro-ASD olarak yazıldı.');
    } else {
      ctx.log(
        'UYARI: EFI BOOTX64.CSV yazılamadı; shim fallback "Fedora" '
        'girdisi ekleyebilir.',
      );
    }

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
      ctx.log(
        cfg.stdout.contains('set theme=')
            ? '✓ GRUB menüsü Ro temasıyla açılacak.'
            : 'GRUB menüsü düz metin (tema yok).',
      );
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
    final efiDisk = v2
        ? ctx.approvedManualV2Plan!.device.path
        : manual != null
        ? manual.plan.snapshot.device.path
        : isFree
        ? ctx.approvedFreeSpacePlan!.plan.snapshot.device.path
        : ctx.isMock
        ? '/dev/vda'
        : efiDevice!.disk;
    final efiPartNum = v2
        ? '${target!.esp.number}'
        : manual != null
        ? '${manual.plan.esp.number}'
        : isFree
        ? '${ctx.approvedFreeSpacePlan!.plan.espNumber}'
        : ctx.isMock
        ? '1'
        : efiDevice!.partition;
    await _removeLeftoverBootEntries(ctx);
    // Mock runs list nothing: the cleanup below never runs there.
    final entriesBefore = ctx.isMock ? null : await _firmwareEntries(ctx);
    failure = await _requireCommand(ctx, 'efibootmgr', [
      '-c',
      '-d',
      efiDisk,
      '-p',
      efiPartNum,
      '-L',
      roAsdBootLabel,
      '-l',
      roAsdLoaderPath,
    ], 'EFI boot kaydı oluşturulamadı.');
    if (failure != null) return failure;
    ctx.log('✓ UEFI firmware kaydı shimx64.efi için oluşturuldu.');
    await _removeSupersededBootEntries(ctx, entriesBefore, efiPartNum);

    ctx.log('[AŞAMA 7] Bootloader kurulumu tamamlandı.');
    return StageResult.ok(
      ctx.t('stage_result_bootloader_done', 'Bootloader kurulumu tamamlandı.'),
    );
  }

  /// Replace installs: deletes only the firmware entries that start a proven
  /// leftover folder from this very ESP (number and partition GUID). Any
  /// failure is a warning; the Ro-ASD entry is created either way.
  Future<void> _removeLeftoverBootEntries(StageContext ctx) async {
    final approved = ctx.approvedManualPlan;
    final directories = deletableLeftoverDirectories(approved);
    final esp = approved?.plan.esp.existingPartition;
    if (approved == null || directories.isEmpty || esp == null) return;
    var removed = true;
    try {
      final list = await ctx.commandRunner.run(
        'efibootmgr',
        ['-v'],
        isMock: ctx.isMock,
        timeout: const Duration(seconds: 30),
      );
      if (!list.started || list.exitCode != 0) {
        removed = false;
      } else {
        for (final number in leftoverBootEntries(
          list.stdout,
          espNumber: esp.number,
          espPartitionGuid: esp.partitionGuid,
          directories: directories,
        )) {
          if (!await ctx.runCmd(
            'efibootmgr',
            ['-b', number, '-B'],
            ctx.log,
            isMock: ctx.isMock,
          )) {
            removed = false;
          }
        }
      }
    } catch (_) {
      removed = false;
    }
    if (removed) {
      ctx.leftoverCleanup ??= LeftoverCleanup.done;
    } else {
      ctx.log(
        'UYARI: Eski sistemin firmware girdisi silinemedi; kurulum devam ediyor.',
      );
      ctx.leftoverCleanup = LeftoverCleanup.failed;
    }
  }

  /// `efibootmgr -v`; null when it cannot be read.
  Future<String?> _firmwareEntries(StageContext ctx) async {
    try {
      final list = await ctx.commandRunner.run(
        'efibootmgr',
        ['-v'],
        isMock: ctx.isMock,
        timeout: const Duration(seconds: 30),
      );
      return list.started && list.exitCode == 0 ? list.stdout : null;
    } catch (_) {
      return null;
    }
  }

  /// After the Ro-ASD entry exists: deletes the older entries that start the
  /// same shim from the same ESP under a Fedora or Ro-ASD label (an old
  /// Fedora's, shim fallback's, an earlier install's). Only an entry this
  /// call provably created is the reference; anything unclear deletes
  /// nothing. Failures are warnings: the new entry already boots.
  Future<void> _removeSupersededBootEntries(
    StageContext ctx,
    String? before,
    String espNumber,
  ) async {
    if (ctx.isMock) return;
    final after = before == null ? null : await _firmwareEntries(ctx);
    final number = int.tryParse(espNumber);
    final created = after == null || number == null
        ? null
        : createdRoAsdEntry(before!, after, espNumber: number);
    if (created == null) {
      ctx.log(
        'UYARI: Yeni Ro-ASD firmware girdisi listede doğrulanamadı; '
        'eski Fedora girdileri silinmedi.',
      );
      return;
    }
    for (final old in supersededBootEntries(after!, created: created)) {
      if (await ctx.runCmd('efibootmgr', ['-b', old, '-B'], ctx.log)) {
        ctx.log(
          '✓ Aynı yükleyiciyi gösteren eski firmware girdisi silindi: Boot$old',
        );
      } else {
        ctx.log('UYARI: Eski firmware girdisi silinemedi: Boot$old');
      }
    }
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

  Future<StageResult?> _writeGrubenv(StageContext ctx) async {
    for (final args in [
      ['set', 'boot_success=1'],
      if (ctx.bootMenuHiddenApplied)
        ['set', 'menu_auto_hide=1']
      else
        ['unset', 'menu_auto_hide'],
    ]) {
      final failure = await _requireCommand(ctx, 'chroot', [
        '/mnt',
        'grub2-editenv',
        '-',
        ...args,
      ], 'grubenv yazılamadı.');
      if (failure != null) return failure;
    }
    final file = await _requireCommand(ctx, 'sh', [
      '-c',
      grubenvFileCheck,
    ], '$grubenvPath geçerli bir GRUB ortam dosyası değil.');
    if (file != null) return file;
    if (ctx.isMock) return null;

    final list = await ctx.commandRunner.run('chroot', [
      '/mnt',
      'grub2-editenv',
      '-',
      'list',
    ]);
    if (!list.started || list.exitCode != 0) {
      return StageResult.fail('grubenv okunamadı.');
    }
    final problem = grubenvListProblem(
      list.stdout,
      hidden: ctx.bootMenuHiddenApplied,
      btrfsBlsDir: ctx.manualV2Target?.grubBlsDir,
    );
    if (problem != null) {
      ctx.log('HATA: $problem');
      return StageResult.fail(problem);
    }
    ctx.log(
      '✓ grubenv hazır (menü: '
      '${ctx.bootMenuHiddenApplied ? 'gizli' : 'görünür'}).',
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
