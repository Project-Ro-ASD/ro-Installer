import 'dart:convert';

import '../../models/installer_handoff.dart';
import 'bootloader_stage.dart'
    show
        espGrubenvPath,
        grubenvLinkPath,
        grubenvLinkTarget,
        otherSystemsScriptPath;
import 'other_systems_menu.dart';
import 'prepared_kernel_artifacts.dart';
import 'stage_context.dart';
import 'stage_result.dart';

const postInstallKernelImageValidationScript =
    'set -e\n$preparedKernelDiscoveryScript'
    r'''
candidates="$(discover_prepared_kernels)"
while IFS="$(printf '\t')" read -r kver image; do
  test -s "/boot/initramfs-$kver.img"
done <<CANDIDATES
$candidates
CANDIDATES
''';

const postInstallNoLiveUserSddmValidationScript = r'''
set -e
for path in /mnt/etc/sddm.conf /mnt/etc/sddm.conf.d /mnt/var/lib/sddm /mnt/var/lib/AccountsService; do
  if [ -e "$path" ] || [ -L "$path" ]; then
    status=0
    grep -R -I -E '(^User=liveuser$|liveuser)' "$path" >/dev/null 2>&1 || status=$?
    [ "$status" -eq 1 ]
  fi
done
''';

const postInstallPlasmaLauncherValidationScript = r'''
set -e
bad=0
desktop_id_exists() {
  local desktop_id="$1"
  [ -f "/usr/share/applications/${desktop_id}" ] ||
    [ -f "/usr/local/share/applications/${desktop_id}" ] ||
    [ -f "/var/lib/flatpak/exports/share/applications/${desktop_id}" ]
}

while IFS= read -r file; do
  while IFS= read -r line || [ -n "$line" ]; do
    [[ "$line" == launchers=* ]] || continue
    IFS=',' read -r -a launchers <<< "${line#launchers=}"
    for item in "${launchers[@]}"; do
      [[ "$item" == applications:* ]] || continue
      desktop_id="${item#applications:}"
      if ! desktop_id_exists "$desktop_id"; then
        printf 'Missing launcher desktop id in %s: %s\n' "$file" "$desktop_id" >&2
        bad=1
      fi
    done
  done < "$file"
done < <(
  find \
    /etc/xdg \
    /etc/skel \
    /home \
    /root \
    -path '*/.config/plasma-org.kde.plasma.desktop-appletsrc' \
    -type f 2>/dev/null || true
)
exit "$bad"
''';

const postInstallNoGpuDebugArgsValidationScript = r'''
status=0
grep -R -E '(^|[[:space:]])(nomodeset|ro\.live\.software_render=1|ro\.live\.session=[^[:space:]]*|nouveau\.config=[^[:space:]]*|nouveau\.modeset=0|i915\.modeset=0|xe\.modeset=0|rd\.driver\.blacklist=[^[:space:]]*(nouveau|i915|xe)|modprobe\.blacklist=[^[:space:]]*(nouveau|i915|xe)|blacklist=(nouveau|i915|xe))([[:space:]]|$)' /mnt/etc/kernel/cmdline /mnt/boot/loader/entries >/dev/null 2>&1 || status=$?
[ "$status" -eq 1 ]
''';

/// IDs are checked without printing their contents. Absolute D-Bus links are
/// interpreted in the target namespace, rather than followed on the live host.
const postInstallMachineIdentityValidationScript = r'''
set -e
test -f /mnt/etc/machine-id
test -r /mnt/etc/machine-id
test ! -L /mnt/etc/machine-id
[ "$(wc -c < /mnt/etc/machine-id)" -le 33 ]
identity="$(cat /mnt/etc/machine-id)"
[ "${#identity}" -eq 32 ]
case "$identity" in
  *[!0123456789abcdefABCDEF]*|00000000000000000000000000000000) exit 1 ;;
esac
if [ -r /etc/machine-id ]; then
  live_identity="$(cat /etc/machine-id)"
  [ "$(printf '%s' "$identity" | tr A-F a-f)" != "$(printf '%s' "$live_identity" | tr A-F a-f)" ]
fi
dbus=/mnt/var/lib/dbus/machine-id
if [ -L "$dbus" ]; then
  link="$(readlink "$dbus")"
  [ "$link" = /etc/machine-id ] ||
    [ "$(readlink -f "$dbus")" = /mnt/etc/machine-id ]
else
  test -f "$dbus"
  test -r "$dbus"
  cmp -s /mnt/etc/machine-id "$dbus"
fi
''';

/// Status 1 alone is ambiguous: RPM database/tool failures must not pass.
/// Enumerate the DB successfully and require the C-locale absence diagnostic.
const postInstallInstallerRemovalValidationScript = r'''
set -e
export LC_ALL=C
packages="$(rpm -qa --qf '%{NAME}\n')"
status=0
result="$(rpm -q ro-installer 2>&1)" || status=$?
[ "$status" -eq 1 ]
[ "$result" = "package ro-installer is not installed" ]
if printf '%s\n' "$packages" | grep -Fxq ro-installer; then exit 1; fi
''';

const postInstallStandardStorageValidationScript = r'''
set -e
root_uuid="$1"
efi_uuid="$2"
while read -r subvol mountpoint; do
  target="/mnt$mountpoint"
  [ "$mountpoint" != / ] || target=/mnt
  actual="$(findmnt -rn -o FSTYPE,UUID,FSROOT --mountpoint "$target")"
  set -- $actual
  [ "$#" -eq 3 ]
  [ "$1" = btrfs ] && [ "$2" = "$root_uuid" ] && [ "$3" = "/$subvol" ] || exit 1
  awk -v uuid="UUID=$root_uuid" -v point="$mountpoint" -v subvol="$subvol" '
    $2 == point {
      rows++
      if ($1 != uuid || $3 != "btrfs") exit 1
      n=split($4, opts, ",")
      for (i=1; i<=n; i++) if (opts[i] == "subvol=" subvol) found++
    }
    END { if (rows != 1 || found != 1) exit 1 }
  ' /mnt/etc/fstab
done <<'LAYOUT'
root /
home /home
var_log /var/log
var_cache /var/cache
var_tmp /var/tmp
LAYOUT
actual="$(findmnt -rn -o FSTYPE,UUID --mountpoint /mnt/boot/efi)"
set -- $actual
[ "$#" -eq 2 ] && [ "$1" = vfat ] && [ "$2" = "$efi_uuid" ] || exit 1
awk -v uuid="UUID=$efi_uuid" '
  $2 == "/boot/efi" { rows++; if ($1 != uuid || $3 != "vfat") bad=1 }
  $3 == "swap" || $2 == "/boot" { bad=1 }
  END { exit bad || rows != 1 }
' /mnt/etc/fstab
status=0
findmnt -rn --mountpoint /mnt/boot >/dev/null || status=$?
[ "$status" -eq 1 ]
''';

/// Validate installed options everywhere, then match each prepared kernel to a
/// BLS entry by version and actual referenced artifacts, independent of filename.
const postInstallBlsValidationScript =
    'set -e\n$preparedKernelDiscoveryScript'
    r'''
root_uuid="$1"
validate_options() {
  awk -v uuid="root=UUID=$root_uuid" '
    {
      for (i=1; i<=NF; i++) {
        if ($i == uuid) root++
        if ($i == "rootflags=subvol=root") subvol++
        if ($i ~ /^root=/ && $i != uuid) bad=1
        if ($i ~ /^rootflags=/ && $i != "rootflags=subvol=root") bad=1
        if ($i ~ /^resume=/ || $i ~ /rd.live.image|inst.stage2|CDLABEL|root=live:/) bad=1
      }
    }
    END { exit bad || root != 1 || subvol != 1 }
  '
}
resolve_boot_path() {
  case "$1" in /*) ;; *) return 1 ;; esac
  case "$1" in */../*|*/..|*/./*|*/.|*//*) return 1 ;; esac
  case "$1" in
    # GRUB sees the Btrfs top level; validation runs inside the root subvolume.
    /root/boot/*) boot_file="/boot/${1#/root/boot/}" ;;
    /root|/root/*) return 1 ;;
    *)
      if [ -f "$1" ] && [ -s "$1" ]; then
        boot_file="$1"
      else
        # Traditional BLS paths are relative to the boot filesystem.
        boot_file="/boot$1"
      fi
      ;;
  esac
  test -f "$boot_file" && test -s "$boot_file" || return 1
  printf '%s\n' "$boot_file"
}
test -r /etc/kernel/cmdline
validate_options < /etc/kernel/cmdline
for entry in /boot/loader/entries/*.conf; do
  test -r "$entry"
  options="$(awk '$1 == "options" { $1=""; print }' "$entry")"
  printf '%s\n' "$options" | validate_options
done
candidates="$(discover_prepared_kernels)"
while IFS="$(printf '\t')" read -r kver image; do
  matched=0
  for entry in /boot/loader/entries/*.conf; do
    version="$(awk '$1 == "version" { print $2 }' "$entry")"
    [ "$version" = "$kver" ] || continue
    linux="$(awk '$1 == "linux" { print $2 }' "$entry")"
    linux_file="$(resolve_boot_path "$linux")" || continue
    cmp -s "$linux_file" "$image" || continue
    initrd_matched=0
    initrd_valid=1
    initrds="$(awk '$1 == "initrd" { for (i=2; i<=NF; i++) print $i }' "$entry")"
    while IFS= read -r initrd; do
      [ -n "$initrd" ] || continue
      case "$initrd" in
        '$tuned_initrd') continue ;;
        *'$'*) initrd_valid=0; break ;;
      esac
      initrd_file="$(resolve_boot_path "$initrd")" || { initrd_valid=0; break; }
      if cmp -s "$initrd_file" "/boot/initramfs-$kver.img"; then initrd_matched=1; fi
    done <<INITRDS
$initrds
INITRDS
    if [ "$initrd_valid" -eq 1 ] && [ "$initrd_matched" -eq 1 ]; then matched=1; break; fi
  done
  if [ "$matched" -ne 1 ]; then
    echo "No coherent BLS entry for prepared kernel: $kver" >&2
    exit 1
  fi
done <<CANDIDATES
$candidates
CANDIDATES
''';

const postInstallGrubStubValidationScript = r'''
set -e
root_uuid="$1"
stub=/mnt/boot/efi/EFI/fedora/grub.cfg
test -r "$stub"
# The ESP stub must be exactly these four lines (blank lines ignored), in order:
# prefix stays on the ESP so GRUB's bare load_env/save_env use the FAT grubenv.
awk -v search="search --no-floppy --fs-uuid --set=dev $root_uuid" '
  BEGIN {
    want[1] = search
    want[2] = "set prefix=($root)/EFI/fedora"
    want[3] = "export prefix"
    want[4] = "configfile ($dev)/root/boot/grub2/grub.cfg"
  }
  /^[[:space:]]*$/ { next }
  { n++; if (n > 4 || $0 != want[n]) bad=1 }
  END { exit bad || n != 4 }
' "$stub"
if grep -Fq '/@/boot/grub2' "$stub"; then exit 1; fi
test -s /mnt/boot/grub2/grub.cfg
''';

/// Stage 8 verifies deployed storage, boot artifacts, cleanup, identity and
/// firstboot handoff. It does not enforce Compose product composition policy.
class PostInstallValidationStage {
  const PostInstallValidationStage();

  Future<StageResult> execute(StageContext ctx) async {
    if (ctx.reusesEsp && !await ctx.mountSession!.verifyProtectedEsp()) {
      return StageResult.fail('EFI yazı koruması değişti.');
    }
    if (!ctx.usesStandardStorage) {
      return StageResult.fail(
        'Technical validation requires full/Btrfs storage.',
      );
    }
    ctx.log('[AŞAMA 8] Teknik kurulum doğrulaması başlatılıyor.');
    ctx.progress(
      0.97,
      'stage_progress_post_validate_boot',
      'Kurulu sistemin boot doğrulaması yapılıyor...',
    );

    StageResult? failure = await _requireCommand(ctx, 'test', [
      '-f',
      '/mnt/etc/fstab',
    ], '/etc/fstab bulunamadı.');
    if (failure != null) return failure;
    failure = await _validateHandoff(ctx);
    if (failure != null) return failure;
    failure = await _requireCommand(ctx, 'sh', [
      '-c',
      postInstallMachineIdentityValidationScript,
    ], 'Hedef machine-id veya D-Bus kimliği geçersiz.');
    if (failure != null) return failure;
    failure = await _requireCommand(
      ctx,
      'chroot',
      ['/mnt', 'sh', '-c', postInstallInstallerRemovalValidationScript],
      'Installer RPM kaldırılması veya hedef RPM veritabanı doğrulanamadı.',
    );
    if (failure != null) return failure;

    for (final path in [
      '/usr/bin/ro-installer',
      '/usr/bin/ro_installer',
      '/usr/libexec/ro-installer-launcher.sh',
      '/usr/libexec/ro-installer-helper',
      '/usr/libexec/ro-installer-backend',
      '/usr/libexec/ro-installer-session',
      '/usr/libexec/ro-installer-export',
      '/usr/libexec/ro_installer_records.py',
      '/usr/libexec/ro-installer-observability.json',
      '/usr/lib64/ro-installer',
      '/usr/lib/ro-installer',
      '/usr/share/applications/ro-installer.desktop',
      '/usr/share/polkit-1/actions/org.roasd.installer.helper.policy',
      '/usr/share/polkit-1/actions/org.roasd.installer.policy',
      '/etc/polkit-1/rules.d/49-ro-installer-live.rules',
      '/etc/sudoers.d/ro-installer-live',
    ]) {
      failure = await _requireCommand(ctx, 'test', [
        '!',
        '-e',
        '/mnt$path',
      ], 'Installer/live dosyası hedefte kalmış: $path');
      if (failure != null) return failure;
      failure = await _requireCommand(ctx, 'test', [
        '!',
        '-L',
        '/mnt$path',
      ], 'Installer/live symlink hedefte kalmış: $path');
      if (failure != null) return failure;
    }
    failure = await _requireCommand(ctx, 'chroot', [
      '/mnt',
      'sh',
      '-c',
      'status=0; getent passwd liveuser >/dev/null || status=\$?; [ "\$status" -eq 2 ]',
    ], 'liveuser hesabı kalmış veya hesap veritabanı okunamadı.');
    if (failure != null) return failure;
    failure = await _requireCommand(ctx, 'sh', [
      '-c',
      postInstallNoLiveUserSddmValidationScript,
    ], 'SDDM liveuser/autologin kalıntısı hedefe sızmış.');
    if (failure != null) return failure;
    failure = await _requireCommand(ctx, 'chroot', [
      '/mnt',
      'bash',
      '-c',
      postInstallPlasmaLauncherValidationScript,
    ], 'Plasma launcher hedefi bulunamadı.');
    if (failure != null) return failure;

    failure = await _requireCommand(ctx, 'findmnt', [
      '--verify',
      '--tab-file',
      '/mnt/etc/fstab',
    ], '/etc/fstab doğrulaması başarısız.');
    if (failure != null) return failure;
    final rootUuid = await _readUuid(ctx, '/mnt');
    if (rootUuid == null) return StageResult.fail('Root UUID okunamadı.');
    final efiUuid = await _readUuid(ctx, '/mnt/boot/efi');
    if (efiUuid == null) return StageResult.fail('EFI UUID okunamadı.');
    failure = await _requireCommand(ctx, 'sh', [
      '-c',
      postInstallStandardStorageValidationScript,
      'storage-validation',
      rootUuid,
      efiUuid,
    ], 'Standart Btrfs mount/fstab veya ESP sözleşmesi tutarsız.');
    if (failure != null) return failure;
    failure = await _requireCommand(ctx, 'chroot', [
      '/mnt',
      'sh',
      '-c',
      postInstallKernelImageValidationScript,
    ], 'Tam kernel adayı veya eşleşen initramfs bulunamadı.');
    if (failure != null) return failure;
    failure = await _requireCommand(ctx, 'chroot', [
      '/mnt',
      'sh',
      '-c',
      postInstallBlsValidationScript,
      'bls-validation',
      rootUuid,
    ], 'Kernel cmdline veya kernel başına BLS referansları tutarsız.');
    if (failure != null) return failure;
    failure = await _requireCommand(ctx, 'sh', [
      '-c',
      postInstallNoGpuDebugArgsValidationScript,
    ], 'Live/debug GPU boot argümanları hedefe sızmış.');
    if (failure != null) return failure;
    for (final binary in ['shimx64.efi', 'grubx64.efi']) {
      failure = await _requireCommand(ctx, 'test', [
        '-s',
        '/mnt/boot/efi/EFI/fedora/$binary',
      ], 'EFI boot binary bulunamadı veya boş: $binary');
      if (failure != null) return failure;
    }
    failure = await _requireCommand(ctx, 'sh', [
      '-c',
      postInstallGrubStubValidationScript,
      'grub-validation',
      rootUuid,
    ], 'GRUB stub UUID/prefix/yönlendirme veya ana grub.cfg tutarsız.');
    if (failure != null) return failure;
    failure = await _validateBootMenu(ctx);
    if (failure != null) return failure;

    ctx.log('[AŞAMA 8] Teknik doğrulama tamamlandı.');
    return StageResult.ok(
      ctx.t(
        'stage_result_post_validation_done',
        'Kurulum sonrası doğrulama tamamlandı.',
      ),
    );
  }

  /// Independently re-verifies the final boot menu state written by stage 7:
  /// ESP grubenv, its symlink, the other-systems script, grub.cfg and defaults.
  Future<StageResult?> _validateBootMenu(StageContext ctx) async {
    const espGrubenv = '/mnt$espGrubenvPath';
    // Command-only checks also run in mock mode; stdout checks do not.
    var failure = await _requireCommand(ctx, 'test', [
      '-f',
      espGrubenv,
    ], 'ESP üzerindeki grubenv gerçek bir dosya değil.');
    if (failure != null) return failure;
    failure = await _requireCommand(ctx, 'test', [
      '!',
      '-L',
      espGrubenv,
    ], 'ESP üzerindeki grubenv sembolik bağlantı olmamalı.');
    if (failure != null) return failure;
    failure = await _requireCommand(ctx, 'test', [
      '-L',
      grubenvLinkPath,
    ], '/boot/grub2/grubenv sembolik bağlantı değil.');
    if (failure != null) return failure;

    final retained = ctx.retainedSystems;
    if (retained.isEmpty) {
      failure = await _requireCommand(ctx, 'sh', [
        '-c',
        '[ ! -e $otherSystemsScriptPath ] && [ ! -L $otherSystemsScriptPath ]',
      ], 'Korunan sistem yokken 41_ro_other_systems betiği mevcut.');
    } else {
      failure = await _requireCommand(ctx, 'test', [
        '-f',
        otherSystemsScriptPath,
      ], '41_ro_other_systems betiği eksik.');
    }
    if (failure != null) return failure;
    if (ctx.isMock) return null;

    final link = await ctx.commandRunner.run('readlink', [grubenvLinkPath]);
    if (!link.started ||
        link.exitCode != 0 ||
        link.stdout.trim() != grubenvLinkTarget) {
      return _bootFail(
        ctx,
        '/boot/grub2/grubenv bağlantı hedefi beklenen değil.',
      );
    }

    final env = await _readFile(ctx, espGrubenv);
    if (env == null) return _bootFail(ctx, 'ESP grubenv okunamadı.');
    final values = <String, String>{};
    for (final raw in env.split('\n')) {
      final line = raw.trim();
      if (line.isEmpty || line.startsWith('#')) continue;
      final eq = line.indexOf('=');
      if (eq <= 0) return _bootFail(ctx, 'grubenv içinde geçersiz satır var.');
      values[line.substring(0, eq)] = line.substring(eq + 1);
    }
    if (values['boot_success'] != '1') {
      return _bootFail(ctx, 'grubenv içinde boot_success=1 eksik.');
    }
    if (ctx.bootMenuHidden && values['menu_auto_hide'] != '1') {
      return _bootFail(ctx, 'Gizli menü için grubenv menu_auto_hide=1 eksik.');
    }
    if (!ctx.bootMenuHidden && values.containsKey('menu_auto_hide')) {
      return _bootFail(
        ctx,
        'Görünür menüde grubenv menu_auto_hide içermemeli.',
      );
    }
    final expectedKeys = ctx.bootMenuHidden ? 2 : 1;
    if (values.length != expectedKeys) {
      return _bootFail(ctx, 'grubenv içinde beklenmeyen anahtar var.');
    }

    if (retained.isNotEmpty) {
      final mode = await ctx.commandRunner.run('stat', [
        '-c',
        '%a',
        otherSystemsScriptPath,
      ]);
      if (!mode.started || mode.exitCode != 0 || mode.stdout.trim() != '755') {
        return _bootFail(ctx, '41_ro_other_systems kipi 0755 değil.');
      }
      final script = await _readFile(ctx, otherSystemsScriptPath);
      if (script == null) {
        return _bootFail(ctx, '41_ro_other_systems okunamadı.');
      }
      final entries = script
          .split('\n')
          .where((l) => l.trim().startsWith('menuentry '))
          .length;
      if (entries != retained.length ||
          verifyOtherSystemsInGrubCfg(script, retained).isNotEmpty) {
        return _bootFail(
          ctx,
          '41_ro_other_systems girdileri korunan sistemlerle tutarsız.',
        );
      }
    }

    final defaults = await _readFile(ctx, '/mnt/etc/default/grub');
    if (defaults == null ||
        !defaults
            .split('\n')
            .map((l) => l.trim())
            .contains('GRUB_DISABLE_OS_PROBER=true')) {
      return _bootFail(ctx, '/etc/default/grub içinde OS prober kapalı değil.');
    }

    final cfg = await _readFile(ctx, '/mnt/boot/grub2/grub.cfg');
    if (cfg == null) return _bootFail(ctx, 'grub.cfg okunamadı.');
    final problems = verifyOtherSystemsInGrubCfg(cfg, retained);
    if (problems.isNotEmpty) {
      for (final p in problems) {
        ctx.log('HATA: $p');
      }
      return _bootFail(ctx, 'grub.cfg diğer sistem girdileri tutarsız.');
    }
    return null;
  }

  StageResult _bootFail(StageContext ctx, String message) {
    ctx.log('HATA: $message');
    return StageResult.fail(message);
  }

  Future<String?> _readFile(StageContext ctx, String path) async {
    final result = await ctx.commandRunner.run('cat', [path]);
    return result.started && result.exitCode == 0 ? result.stdout : null;
  }

  Future<StageResult?> _requireCommand(
    StageContext ctx,
    String cmd,
    List<String> args,
    String errorMessage,
  ) async {
    final ok = await ctx.runCmd(cmd, args, ctx.log, isMock: ctx.isMock);
    if (ok) return null;
    ctx.log('HATA: $errorMessage');
    return StageResult.fail(errorMessage);
  }

  Future<String?> _readUuid(StageContext ctx, String mountPoint) async {
    if (ctx.isMock) return mountPoint == '/mnt' ? 'MOCK-ROOT' : 'MOCK-EFI';
    final result = await ctx.commandRunner.run('findmnt', [
      '-rn',
      '-o',
      'UUID',
      '--mountpoint',
      mountPoint,
    ]);
    final value = result.stdout.trim();
    return result.started &&
            result.exitCode == 0 &&
            RegExp(r'^[A-Za-z0-9-]+$').hasMatch(value)
        ? value
        : null;
  }

  Future<StageResult?> _validateHandoff(StageContext ctx) async {
    if (ctx.isMock) return null;
    try {
      final values = <Object?>[];
      for (final path in [installerSeedPath, installMetadataPath]) {
        final result = await ctx.commandRunner.run('cat', ['/mnt$path']);
        if (!result.started || result.exitCode != 0) {
          return StageResult.fail(
            'Firstboot seed veya install metadata okunamadı.',
          );
        }
        values.add(jsonDecode(result.stdout));
      }
      if (isValidInstallerHandoff(
        values[0],
        values[1],
        expectedMode: ctx.state['partitionMethod'] ?? 'full',
      )) {
        return null;
      }
    } catch (_) {
      // JSON parse errors can include source excerpts; never log them.
    }
    return StageResult.fail(
      'Firstboot seed veya install metadata v1 sözleşmesi geçersiz.',
    );
  }
}
