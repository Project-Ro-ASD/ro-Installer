import 'dart:convert';

import '../../models/standard_storage_layout.dart';
import '../../models/installer_handoff.dart';
import '../command_runner.dart';
import 'fstab_verification.dart';
import 'manual_v2_identities.dart';
import 'stage_context.dart';
import 'stage_result.dart';

/// Hides the installed system's /boot from Dolphin's "Devices" and the device
/// notifier: udisks marks the file system HintIgnore, which KDE's Solid
/// honours. The ESP needs no rule (udisks already ignores its type GUID).
/// Mounting, GRUB and partition tools are untouched.
const bootHideRulePath = '/etc/udev/rules.d/90-ro-asd-gizli-boot.rules';

final _ruleUuid = RegExp(r'^[A-Za-z0-9-]{1,64}$');

/// The rule for the /boot file system [uuid], or null when [uuid] is not a
/// plain identifier (never written into a rule unchecked).
String? bootHideRule(String uuid) => _ruleUuid.hasMatch(uuid)
    ? '# ro-Installer: sistem /boot bölümü dosya yöneticisinde görünmesin.\n'
          'SUBSYSTEM=="block", ENV{ID_FS_UUID}=="$uuid", '
          'ENV{UDISKS_IGNORE}="1"\n'
    : null;

/// Writes stdin to `$2` and sets the mode `$1`.
const targetFileWriteScript = r'cat > "$2" && chmod "$1" "$2"';

/// Live-only packages of the image. Nothing requires them, no dracut
/// configuration names their modules, and stage 7 builds the target's
/// initramfs after they are gone.
const liveOnlyPackages = ['livesys-scripts', 'dracut-live'];

/// Undoes what the live session did to the copied root (stage 5 copies the
/// RUNNING system). The root lock and the Ro-Store state must succeed; the
/// service and chrony defaults only warn.
const targetLiveCleanupScript = r'''
set -e
# livesys-main ran `passwd -d root`; the image ships root locked. Without this
# every local user becomes root with an empty password.
usermod -p '!' root
# The live session already "finished" Ro-Store's first boot: with that state
# the apps chosen on the installed system would never be installed.
rm -rf /var/lib/ro-store/firstboot
for service in livesys.service livesys-late.service ro-live-session-compat.service; do
  systemctl disable "$service" 2>/dev/null || true
done
# Never unlink files still owned by an installed RPM.
while IFS= read -r path; do
  [ -e "$path" ] || [ -L "$path" ] || continue
  if rpm -qf "$path" >/dev/null 2>&1; then continue; fi
  case "$path" in
    /usr/lib64/ro-installer|/usr/lib/ro-installer) rm -rf -- "$path" ;;
    *) rm -f -- "$path" ;;
  esac
done <<'LIVE_PATHS'
/etc/systemd/system/livesys.service
/etc/systemd/system/livesys-late.service
/etc/systemd/system/ro-live-session-compat.service
/usr/lib/systemd/system/livesys.service
/usr/lib/systemd/system/livesys-late.service
/usr/lib/systemd/system/ro-live-session-compat.service
/usr/libexec/ro-live-session-compat.sh
/etc/sddm.conf.d/10-ro-live-graphics.conf
/etc/sddm.conf.d/10-ro-live-wayland.conf
/etc/xdg/plasma-workspace/env/10-ro-live-cursor.sh
/etc/environment.d/10-ro-live-cursor.conf
/etc/environment.d/20-ro-live-graphics.conf
/etc/systemd/system/upower.service.d/10-ro-live-kernel-compat.conf
/etc/systemd/system/irqbalance.service.d/10-ro-live-kernel-compat.conf
/etc/xdg/autostart/ro-Installer.desktop
/usr/bin/ro-installer
/usr/bin/ro_installer
/usr/share/applications/ro-installer.desktop
/etc/xdg/autostart/ro-installer-live-icon.desktop
/usr/libexec/ro-installer-live-icon
/usr/libexec/ro-installer-launcher.sh
/usr/libexec/ro-installer-helper
/usr/libexec/ro-installer-session
/usr/libexec/ro-installer-export
/usr/libexec/ro_installer_records.py
/usr/libexec/ro-installer-observability.json
/usr/libexec/ro-installer-backend
/usr/lib64/ro-installer
/usr/lib/ro-installer
/usr/share/polkit-1/actions/org.roasd.installer.helper.policy
/usr/share/polkit-1/actions/org.roasd.installer.policy
/etc/polkit-1/rules.d/49-ro-installer-live.rules
/etc/sudoers.d/ro-installer-live
/var/lib/AccountsService/users/liveuser
/var/lib/AccountsService/icons/liveuser
LIVE_PATHS
if getent passwd liveuser >/dev/null 2>&1; then
  userdel -r liveuser
fi
# Live OOBE state must not suppress Plasma Setup on the fresh target's first boot.
rm -f /etc/plasma-setup-done
# livesys markers and settings (also what rpm saved of an edited config file).
rm -f /.liveimg-configured /.liveimg-late-configured
rm -f /etc/sysconfig/livesys /etc/sysconfig/livesys.rpmsave
rm -rf /var/lib/livesys
# livesys-main turned these off; the image's own presets decide again.
for service in crond.service atd.service abrtd.service mdmonitor.service mdmonitor-takeover.service; do
  [ -f "/usr/lib/systemd/system/$service" ] || continue
  systemctl preset "$service" || echo "UYARI: $service varsayılan durumuna döndürülemedi."
done
# livesys-main blanked the `rtcsync` line (the clock is never written back).
file=/etc/chrony.conf
if [ -f "$file" ] && ! grep -Eq '^[[:space:]]*rtcsync[[:space:]]*$' "$file"; then
  if restored=$(awk '
    !done && after && /^[[:space:]]*$/ { print "rtcsync"; done = 1; after = 0; next }
    { print; after = ($0 ~ /^# Enable kernel synchronization of the real-time clock/) }
    END { if (!done) print "rtcsync" }
  ' "$file") && [ -n "$restored" ]; then
    printf '%s\n' "$restored" > "$file"
  else
    echo "UYARI: $file içindeki rtcsync ayarı geri konamadı."
  fi
fi
# Clean only the main PLM config; KDE owns the temporary Plasma Setup override.
file=/etc/plasmalogin.conf
if [ -f "$file" ]; then
  tmp=$(mktemp "${file}.ro-clean.XXXXXX")
  trap 'rm -f -- "$tmp"' 0
  # Buffer each section so Session is handled even when it precedes User.
  awk '
    function flush_section( i) {
      for (i = 1; i <= count; i++) {
        if (autologin && lines[i] ~ /^[[:space:]]*User[[:space:]]*=[[:space:]]*liveuser[[:space:]]*$/) continue
        if (autologin && live_user && lines[i] ~ /^[[:space:]]*Session[[:space:]]*=/) continue
        print lines[i]
      }
    }
    /^[[:space:]]*\[.*\][[:space:]]*$/ {
      flush_section()
      count = 0
      autologin = ($0 ~ /^[[:space:]]*\[Autologin\][[:space:]]*$/)
      live_user = 0
    }
    {
      lines[++count] = $0
      if (autologin && $0 ~ /^[[:space:]]*User[[:space:]]*=/) {
        live_user = ($0 ~ /^[[:space:]]*User[[:space:]]*=[[:space:]]*liveuser[[:space:]]*$/)
      }
    }
    END { flush_section() }
  ' "$file" > "$tmp"
  # Retain the composed file's permissions, ownership and SELinux label.
  cat "$tmp" > "$file"
  rm -f -- "$tmp"
  trap - 0
fi
# Remove only the live autologin settings, preserving composed SDDM configuration.
for file in /etc/sddm.conf /etc/sddm.conf.d/*.conf; do
  [ -f "$file" ] || continue
  sed -i '/^User=liveuser$/d' "$file"
done
rm -f /var/lib/sddm/state.conf
rm -rf /var/lib/sddm/.cache /var/lib/sddm/.config /var/lib/sddm/.local
''';

const plasmaLauncherCleanupScript = r'''
set -e

desktop_id_exists() {
  local desktop_id="$1"
  [ -f "/usr/share/applications/${desktop_id}" ] ||
    [ -f "/usr/local/share/applications/${desktop_id}" ] ||
    [ -f "/var/lib/flatpak/exports/share/applications/${desktop_id}" ]
}

append_launcher() {
  local current="$1"
  local item="$2"
  if [ -z "$current" ]; then
    printf '%s' "$item"
  else
    printf '%s,%s' "$current" "$item"
  fi
}

sanitize_launcher_file() {
  local file="$1"
  [ -f "$file" ] || return 0
  local tmp="${file}.ro-clean"
  local changed=0

  while IFS= read -r line || [ -n "$line" ]; do
    if [[ "$line" == launchers=* ]]; then
      local raw="${line#launchers=}"
      local cleaned=""
      local item desktop_id
      IFS=',' read -r -a launchers <<< "$raw"
      for item in "${launchers[@]}"; do
        [ -n "$item" ] || continue
        if [[ "$item" == applications:* ]]; then
          desktop_id="${item#applications:}"
          if desktop_id_exists "$desktop_id"; then
            cleaned="$(append_launcher "$cleaned" "$item")"
          else
            changed=1
          fi
        else
          cleaned="$(append_launcher "$cleaned" "$item")"
        fi
      done
      printf 'launchers=%s\n' "$cleaned"
    else
      printf '%s\n' "$line"
    fi
  done < "$file" > "$tmp"

  if [ "$changed" -eq 1 ]; then
    cat "$tmp" > "$file"
  fi
  rm -f "$tmp"
}

# A command substitution, never a process substitution: bash waits for this
# one, so nothing of the script outlives it (the session counts that a leak).
launcher_files="$(
  find \
    /etc/xdg \
    /etc/skel \
    /home \
    /root \
    -path '*/.config/plasma-org.kde.plasma.desktop-appletsrc' \
    -type f 2>/dev/null || true
)"
if [ -n "$launcher_files" ]; then
  while IFS= read -r file; do
    sanitize_launcher_file "$file"
  done <<< "$launcher_files"
fi

rm -f /home/*/.cache/icon-cache.kcache /home/*/.cache/ksycoca* 2>/dev/null || true
''';

/// Manual v2 (final fixes G1): the positional arguments are the kept mount
/// points; `under_kept PATH` is true at or below one of them. Shared by the
/// stage 6 cleanup and the stage 8 check.
const keptTreeShellFilter = r'''
KEPT=("$@")
under_kept() {
  local k
  for k in "${KEPT[@]}"; do
    case "$1" in "$k"|"$k"/*) return 0 ;; esac
  done
  return 1
}
''';

/// [text] with its single [from] replaced; a mismatch is a programming error.
String replaceOnceInScript(String text, String from, String to) {
  if (from.allMatches(text).length != 1) {
    throw StateError('Script fragment not found exactly once');
  }
  return text.replaceFirst(from, to);
}

/// Manual v2 (final fixes G1): the Plasma launcher cleanup that never
/// rewrites a launcher file or deletes a cache inside a kept mount (a kept
/// /home belongs to its users; the plan only says "keep"). Arguments: the
/// kept mount points ([ManualV2Target.copyExcludedMountPoints]).
final plasmaLauncherCleanupScriptV2 =
    keptTreeShellFilter +
    replaceOnceInScript(
      replaceOnceInScript(
        plasmaLauncherCleanupScript,
        '    sanitize_launcher_file "\$file"\n',
        '    under_kept "\$file" || sanitize_launcher_file "\$file"\n',
      ),
      'rm -f /home/*/.cache/icon-cache.kcache /home/*/.cache/ksycoca* '
          '2>/dev/null || true\n',
      'for cache in /home/*/.cache/icon-cache.kcache /home/*/.cache/ksycoca*; '
          'do\n'
          '  under_kept "\$cache" || rm -f "\$cache" 2>/dev/null || true\n'
          'done\n',
    );

/// Stage 6: narrow, offline finalization of the Compose-prepared target.
class TargetFinalizationStage {
  const TargetFinalizationStage();

  Future<StageResult> execute(StageContext ctx) async {
    final v2 = ctx.approvedManualV2Plan != null;
    if (v2 ? !ctx.usesManualV2Layout : !ctx.usesStandardStorage) {
      return StageResult.fail(
        'Target finalization requires the full/Btrfs MVP layout.',
      );
    }
    ctx.log('[AŞAMA 6] Hedef Sonlandırma Başlatılıyor');
    ctx.progress(
      0.7,
      'stage_progress_target_bind_mounts',
      'Hedef sistem bağlamaları hazırlanıyor...',
    );
    StageResult? failure;
    // Rsync tarafından dışlanan dizinlerin bağlama noktalarını oluştur
    failure = await _requireCommand(ctx, 'mkdir', [
      '-p',
      '/mnt/dev',
      '/mnt/proc',
      '/mnt/sys',
      '/mnt/run',
      '/mnt/tmp',
    ], 'Chroot bağlama dizinleri oluşturulamadı.');
    if (failure != null) return failure;

    // /tmp için tmpfs mount et (os-prober ve dracut için şart). A v2 plan
    // with its own /tmp partition already has it mounted there (stage 4).
    if (ctx.manualV2Mounts?.layout.ownsTmp != true) {
      failure = await _requireCommand(ctx, 'mount', [
        '-t',
        'tmpfs',
        'tmpfs',
        '/mnt/tmp',
      ], '/mnt/tmp için tmpfs bağlanamadı.');
      if (failure != null) return failure;
    }

    // --rbind: /dev/pts, /dev/shm, /sys/firmware/efi/efivars gibi alt mount'ları da dahil eder
    // Bu dracut ve grub2-install için EFI ve cihaz erişiminde kritik önemdedir
    failure = await _requireCommand(ctx, 'mount', [
      '--rbind',
      '/dev',
      '/mnt/dev',
    ], '/dev bağı hedef sisteme aktarılamadı.');
    if (failure != null) return failure;
    failure = await _requireCommand(ctx, 'mount', [
      '--make-rprivate',
      '/mnt/dev',
    ], '/mnt/dev için rslave ayarı uygulanamadı.');
    if (failure != null) return failure;
    failure = await _requireCommand(ctx, 'mount', [
      '--rbind',
      '/proc',
      '/mnt/proc',
    ], '/proc bağı hedef sisteme aktarılamadı.');
    if (failure != null) return failure;
    failure = await _requireCommand(ctx, 'mount', [
      '--make-rprivate',
      '/mnt/proc',
    ], '/mnt/proc için rslave ayarı uygulanamadı.');
    if (failure != null) return failure;
    failure = await _requireCommand(ctx, 'mount', [
      '--rbind',
      '/sys',
      '/mnt/sys',
    ], '/sys bağı hedef sisteme aktarılamadı.');
    if (failure != null) return failure;
    failure = await _requireCommand(ctx, 'mount', [
      '--make-rprivate',
      '/mnt/sys',
    ], '/mnt/sys için rslave ayarı uygulanamadı.');
    if (failure != null) return failure;
    // /run is bound NON-recursively: the live session's per-user mounts
    // (/run/user/UID, the xdg-document-portal fuse mount) must not be dragged
    // into the target, where cleanup cannot unmount them. The chroot tools only
    // need plain files/sockets under /run (udev, lvm, lock dirs).
    failure = await _requireCommand(ctx, 'mount', [
      '--bind',
      '/run',
      '/mnt/run',
    ], '/run bağı hedef sisteme aktarılamadı.');
    if (failure != null) return failure;
    failure = await _requireCommand(ctx, 'mount', [
      '--make-rprivate',
      '/mnt/run',
    ], '/mnt/run için rslave ayarı uygulanamadı.');
    if (failure != null) return failure;

    // Clear both possible copied IDs. --root uses offline random generation,
    // rather than borrowing identity from the bind-mounted live /run.
    failure = await _requireCommand(ctx, 'rm', [
      '-f',
      '/mnt/etc/machine-id',
      '/mnt/var/lib/dbus/machine-id',
    ], 'Kopyalanmış machine-id temizlenemedi.');
    if (failure != null) return failure;
    failure = await _requireCommand(ctx, 'systemd-machine-id-setup', [
      '--root=/mnt',
    ], 'Machine ID oluşturulamadı.');
    if (failure != null) return failure;
    failure = await _requireCommand(ctx, 'mkdir', [
      '-p',
      '/mnt/var/lib/dbus',
    ], 'D-Bus dizini oluşturulamadı.');
    if (failure != null) return failure;
    failure = await _requireCommand(ctx, 'ln', [
      '-sf',
      '/etc/machine-id',
      '/mnt/var/lib/dbus/machine-id',
    ], 'D-Bus machine-id bağı oluşturulamadı.');
    if (failure != null) return failure;

    ctx.progress(
      0.82,
      'stage_progress_target_cleanup_live',
      'Live kalıntıları temizleniyor...',
    );
    failure = await _removeInstallerPackage(ctx);
    if (failure != null) return failure;
    await _removeLiveOnlyPackages(ctx);
    failure = await _requireCommand(ctx, 'chroot', [
      '/mnt',
      'sh',
      '-c',
      targetLiveCleanupScript,
    ], 'Live kalıntıları temizlenemedi.');
    if (failure != null) return failure;
    failure = await _requireCommand(ctx, 'chroot', [
      '/mnt',
      'bash',
      '-c',
      if (v2) ...[
        plasmaLauncherCleanupScriptV2,
        'ro-installer-launchers',
        ...ctx.manualV2Target!.copyExcludedMountPoints,
      ] else
        plasmaLauncherCleanupScript,
    ], 'Plasma launcher kalıntıları temizlenemedi.');
    if (failure != null) return failure;

    ctx.progress(
      0.85,
      'stage_progress_target_fstab_selinux',
      'Fstab ve hedef handoff hazırlanıyor...',
    );
    final String fstab;
    String? bootUuid;
    if (v2) {
      // Every row's identity, read after mkfs; stages 7 and 8 use these.
      final identities = await readManualV2Identities(ctx);
      if (identities == null) {
        return StageResult.fail('/etc/fstab için UUID okunamadı.');
      }
      ctx.manualV2Identities = identities;
      fstab = ctx.manualV2Target!.fstab(identities);
      bootUuid = ctx.manualV2Target!.separateBoot
          ? identities[ctx.manualV2Target!.boot.number]?.uuid
          : null;
    } else {
      final rootUuid = await _lookupUuid(ctx, ctx.rootPartition);
      bootUuid = await _lookupUuid(ctx, ctx.bootPartition);
      final espUuid = await _lookupUuid(ctx, ctx.espPartition);
      if (rootUuid == null || bootUuid == null || espUuid == null) {
        return StageResult.fail('/etc/fstab için UUID okunamadı.');
      }
      final lines = StringBuffer('# /etc/fstab generated by ro-Installer\n');
      for (final entry in StandardStorageLayout.subvolumes.entries) {
        lines.writeln(
          'UUID=$rootUuid ${entry.value} btrfs '
          'defaults,${StandardStorageLayout.mountOptions(entry.key)} 0 0',
        );
      }
      lines.writeln('UUID=$bootUuid /boot ext4 defaults 1 2');
      lines.writeln(
        'UUID=$espUuid /boot/efi vfat umask=0077,shortname=winnt 0 2',
      );
      fstab = lines.toString();
    }
    failure = await _writeTargetFile(ctx, '/mnt/etc/fstab', fstab);
    if (failure != null) return failure;
    if (!await verifyTargetFstab(ctx, v2: v2)) {
      const message = '/etc/fstab doğrulanamadı.';
      ctx.log('HATA: $message');
      return StageResult.fail(message);
    }
    await _hideBoot(ctx, bootUuid);
    // Phase 2a / F: the encrypted rows' LUKS devices (only when there are any;
    // otherwise /etc/crypttab stays the copied one).
    if (v2) {
      final crypttab = ctx.manualV2Target!.crypttab(ctx.manualV2Identities!);
      if (crypttab != null) {
        failure = await _writeTargetFile(
          ctx,
          '/mnt/etc/crypttab',
          crypttab,
          mode: '0600',
        );
        if (failure != null) return failure;
      }
    }

    failure = await _requireCommand(ctx, 'mkdir', [
      '-p',
      '/mnt/var/lib/ro-asd/firstboot',
      '/mnt/var/lib/ro-asd/install',
    ], 'Firstboot ve metadata dizinleri oluşturulamadı.');
    if (failure != null) return failure;
    final seed = installerSeed(
      (ctx.state['selectedLanguage'] ?? 'tr').toString(),
    );
    for (final entry in {
      installerSeedPath: seed,
      installMetadataPath: v2
          ? ctx.manualV2Target!.metadata()
          : installMetadata(mode: ctx.state['partitionMethod'] ?? 'full'),
    }.entries) {
      failure = await _writeTargetFile(
        ctx,
        '/mnt${entry.key}',
        '${jsonEncode(entry.value)}\n',
      );
      if (failure != null) return failure;
    }
    if (ctx.state['vmTestMode'] == true) {
      ctx.progress(
        0.86,
        'stage_progress_target_vm_smoke',
        'VM test ilk acilis servisi hazirlaniyor...',
      );
      failure = await _requireCommand(ctx, 'sh', [
        '-c',
        '''
cat > /mnt/etc/systemd/system/ro-installer-vm-smoke.service << 'EOF'
[Unit]
Description=Ro-Installer VM Smoke Test Marker
After=local-fs.target systemd-user-sessions.service
ConditionPathExists=!/var/lib/ro-installer-vm-smoke.done

[Service]
Type=oneshot
ExecStart=/bin/sh -c 'echo RO_INSTALLER_VM_BOOT_OK > /dev/ttyS0; touch /var/lib/ro-installer-vm-smoke.done; systemctl --no-block poweroff'
StandardOutput=journal+console
StandardError=journal+console

[Install]
WantedBy=multi-user.target
EOF
        ''',
      ], 'VM smoke test servisi olusturulamadi.');
      if (failure != null) return failure;
      failure = await _requireCommand(ctx, 'chroot', [
        '/mnt',
        'systemctl',
        'enable',
        'ro-installer-vm-smoke.service',
      ], 'VM smoke test servisi etkinlestirilemedi.');
      if (failure != null) return failure;
    }

    return StageResult.ok(
      ctx.t(
        'stage_result_target_finalization_done',
        'Hedef sonlandırma tamamlandı.',
      ),
    );
  }

  /// Enumerating the DB distinguishes an unreadable DB from an absent package.
  Future<CommandResult> _targetPackages(StageContext ctx) =>
      ctx.commandRunner.run('chroot', [
        '/mnt',
        'rpm',
        '-qa',
        '--qf',
        '%{NAME}\n',
      ], isMock: ctx.isMock);

  /// A leftover live package is untidy, not harmful (its services are off):
  /// a failure is logged and the install goes on.
  Future<void> _removeLiveOnlyPackages(StageContext ctx) async {
    final before = await _targetPackages(ctx);
    final names = before.stdout.split('\n');
    final present = liveOnlyPackages.where(names.contains).toList();
    if (before.started && before.exitCode == 0) {
      if (present.isEmpty) return;
      final erased = await ctx.runCmd(
        'chroot',
        ['/mnt', 'rpm', '-e', ...present],
        ctx.log,
        isMock: ctx.isMock,
      );
      if (erased) return;
    }
    ctx.log('UYARI: Canlı oturum paketleri kaldırılamadı.');
  }

  Future<StageResult?> _removeInstallerPackage(StageContext ctx) async {
    final before = await _targetPackages(ctx);
    if (!before.started || before.exitCode != 0) {
      return StageResult.fail('Hedef RPM veritabanı okunamadı.');
    }
    if (!before.stdout.split('\n').contains('ro-installer')) return null;
    final failure = await _requireCommand(ctx, 'chroot', [
      '/mnt',
      'rpm',
      '-e',
      'ro-installer',
    ], 'ro-installer RPM kaldırma başarısız.');
    if (failure != null) return failure;
    final after = await _targetPackages(ctx);
    if (!after.started ||
        after.exitCode != 0 ||
        after.stdout.split('\n').contains('ro-installer')) {
      return StageResult.fail(
        'ro-installer hedef RPM veritabanında kalmış görünüyor.',
      );
    }
    return null;
  }

  /// Cosmetic: a failure is logged and the install goes on.
  Future<void> _hideBoot(StageContext ctx, String? bootUuid) async {
    if (bootUuid == null) return; // /boot lives inside the root.
    final rule = bootHideRule(bootUuid);
    if (rule == null ||
        await _writeTargetFile(ctx, '/mnt$bootHideRulePath', rule) != null) {
      ctx.log(
        'UYARI: /boot gizleme kuralı yazılamadı; dosya yöneticisinde '
        'görünebilir.',
      );
      return;
    }
    ctx.log('/boot dosya yöneticisinde gizlendi ($bootHideRulePath).');
  }

  /// The session runs with umask 077, so the mode is always set explicitly;
  /// until then a new file is readable by root only.
  Future<StageResult?> _writeTargetFile(
    StageContext ctx,
    String path,
    String content, {
    String mode = '0644',
  }) async {
    // Fixed command and separate arguments; all content travels over stdin.
    final result = await ctx.commandRunner.run(
      'sh',
      ['-c', targetFileWriteScript, 'ro-installer-write', mode, path],
      stdinText: content,
      isMock: ctx.isMock,
      onLog: (event) => ctx.log(event.displayMessage),
    );
    return result.started && result.exitCode == 0
        ? null
        : StageResult.fail('Hedef dosya yazılamadı: $path');
  }

  Future<StageResult?> _requireCommand(
    StageContext ctx,
    String cmd,
    List<String> args,
    String errorMessage, {
    List<int> allowedExitCodes = const [0],
  }) async {
    final ok = cmd == 'mount'
        ? await (ctx.mountSession?.mount(args) ?? Future.value(false))
        : await ctx.runCmd(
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

  Future<String?> _lookupUuid(StageContext ctx, String device) async {
    if (ctx.isMock) {
      final deviceId = device
          .split('/')
          .last
          .replaceAll(RegExp(r'[^A-Za-z0-9]'), '')
          .toUpperCase();
      return 'MOCK-$deviceId';
    }

    final result = await ctx.commandRunner.run('blkid', [
      '-s',
      'UUID',
      '-o',
      'value',
      device,
    ]);
    final uuid = result.stdout.trim();
    if (result.exitCode == 0 && uuid.isNotEmpty) {
      return uuid;
    }

    ctx.log('HATA: UUID okunamadı: $device');
    return null;
  }
}
