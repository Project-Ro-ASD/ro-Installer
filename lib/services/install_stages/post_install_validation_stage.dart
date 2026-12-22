import 'dart:convert';

import '../../models/approved_full_disk_plan.dart' show samePlanValue;
import '../../models/installer_handoff.dart';
import '../../models/manual_v2_luks.dart';
import '../../models/manual_v2_target.dart';
import 'bootloader_stage.dart'
    show
        bootDirectoryInRootCheck,
        grubenvFileCheck,
        grubenvListProblem,
        grubProbeProblem,
        manualV2XfsDracutConf,
        manualV2XfsDracutLine,
        otherSystemsScriptPath;
import 'fstab_verification.dart';
import 'kernel_install_config.dart';
import 'manual_v2_identities.dart';
import 'other_systems_menu.dart';
import 'prepared_kernel_artifacts.dart';
import 'stage_context.dart';
import 'stage_result.dart';
import 'target_finalization_stage.dart'
    show keptTreeShellFilter, replaceOnceInScript;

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

/// Stage 6 must have undone the live session's changes that open the installed
/// system or break its first boot: root's password is locked (never empty),
/// Ro-Store's first-boot state and the livesys marker are gone, and the files
/// everyone may read are not left at the session's umask.
const postInstallLiveStateValidationScript = r'''
set -e
awk -F: '
  $1 == "root" { rows++; if ($2 ~ /^[!*]/) locked++ }
  END { exit !(rows == 1 && locked == 1) }
' /mnt/etc/shadow || { echo "root parolası kilitli değil" >&2; exit 1; }
for path in /mnt/var/lib/ro-store/firstboot /mnt/.liveimg-configured; do
  if [ -e "$path" ] || [ -L "$path" ]; then
    echo "Canlı oturum kalıntısı: $path" >&2
    exit 1
  fi
done
for path in /mnt/etc/fstab /mnt/etc/kernel/cmdline; do
  mode="$(stat -c %a "$path")"
  [ "$mode" = 644 ] || { echo "Beklenmeyen izin: $path $mode" >&2; exit 1; }
done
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
  done <<< "$launcher_files"
fi
exit "$bad"
''';

/// Manual v2 (final fixes G1): the same check without kept mounts (the
/// positional arguments), which stage 6 leaves as they were.
final postInstallPlasmaLauncherValidationScriptV2 =
    keptTreeShellFilter +
    replaceOnceInScript(
      postInstallPlasmaLauncherValidationScript,
      '  while IFS= read -r file; do\n',
      '  while IFS= read -r file; do\n    under_kept "\$file" && continue\n',
    );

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
boot_uuid="$2"
efi_uuid="$3"
boot_source="$4"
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
actual="$(findmnt -rn -o SOURCE,FSTYPE,UUID,FSROOT --mountpoint /mnt/boot)"
set -- $actual
[ "$#" -eq 4 ]
[ "$1" = "$boot_source" ] && [ "$2" = ext4 ] && [ "$3" = "$boot_uuid" ] && [ "$4" = / ] || exit 1
actual="$(findmnt -rn -o FSTYPE,UUID --mountpoint /mnt/boot/efi)"
set -- $actual
[ "$#" -eq 2 ] && [ "$1" = vfat ] && [ "$2" = "$efi_uuid" ] || exit 1
awk -v boot="UUID=$boot_uuid /boot ext4 defaults 1 2" -v uuid="UUID=$efi_uuid" '
  $2 == "/boot" { boots++; if ($0 != boot) bad=1 }
  $2 == "/boot/efi" { rows++; if ($1 != uuid || $3 != "vfat") bad=1; if (boots != 1) bad=1 }
  $3 == "swap" { bad=1 }
  END { exit bad || rows != 1 || boots != 1 }
' /mnt/etc/fstab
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
  # Paths are relative to the /boot filesystem. A /boot or Btrfs subvolume
  # prefix means the entry was written for another layout; GRUB would not
  # find the file.
  case "$1" in /boot|/boot/*|/root|/root/*) return 1 ;; esac
  boot_file="/boot$1"
  test -f "$boot_file" && test -s "$boot_file" || return 1
  printf '%s\n' "$boot_file"
}
test -r /etc/kernel/cmdline
validate_options < /etc/kernel/cmdline
for entry in /boot/loader/entries/*.conf; do
  test -r "$entry"
  options="$(awk '$1 == "options" { $1=""; print }' "$entry")"
  printf '%s\n' "$options" | validate_options
  # Every entry, the rescue one included, must name files GRUB can read.
  linux="$(awk '$1 == "linux" { print $2 }' "$entry")"
  resolve_boot_path "$linux" >/dev/null
  initrds="$(awk '$1 == "initrd" { for (i=2; i<=NF; i++) print $i }' "$entry")"
  while IFS= read -r initrd; do
    [ -n "$initrd" ] || continue
    case "$initrd" in
      '$tuned_initrd') continue ;;
      *'$'*) exit 1 ;;
    esac
    resolve_boot_path "$initrd" >/dev/null
  done <<INITRDS
$initrds
INITRDS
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

const _blsV1Options = r'''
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
''';

/// Manual v2: `$1` the exact `root=` token (`root=UUID=…` or
/// `root=PARTUUID=…`), `$2` the exact `rootflags=` token or empty (a non-Btrfs
/// root has none, so any `rootflags=` fails), `$3` a token that must appear
/// once (`systemd.gpt_auto=0`). The rest of the script is v1's.
final String postInstallBlsValidationScriptV2 = () {
  const v2 = r'''
root_arg="$1"
flags_arg="$2"
required_arg="$3"
validate_options() {
  awk -v want_root="$root_arg" -v flags="$flags_arg" -v required="$required_arg" '
    {
      for (i=1; i<=NF; i++) {
        if ($i == want_root) roots++
        if (flags != "" && $i == flags) subvol++
        if ($i == required) extra++
        if ($i ~ /^root=/ && $i != want_root) bad=1
        if ($i ~ /^rootflags=/ && (flags == "" || $i != flags)) bad=1
        if ($i ~ /^resume=/ || $i ~ /rd.live.image|inst.stage2|CDLABEL|root=live:/) bad=1
      }
    }
    END { exit bad || roots != 1 || subvol != (flags != "") || extra != 1 }
  '
}
''';
  if (!postInstallBlsValidationScript.contains(_blsV1Options)) {
    throw StateError('BLS validation script changed');
  }
  return postInstallBlsValidationScript.replaceFirst(_blsV1Options, v2);
}();

const _blsV1ResolveHead = r'''
resolve_boot_path() {
  case "$1" in /*) ;; *) return 1 ;; esac
  case "$1" in */../*|*/..|*/./*|*/.|*//*) return 1 ;; esac
  # Paths are relative to the /boot filesystem. A /boot or Btrfs subvolume
  # prefix means the entry was written for another layout; GRUB would not
  # find the file.
  case "$1" in /boot|/boot/*|/root|/root/*) return 1 ;; esac
  boot_file="/boot$1"
''';

/// Manual v2 with /boot inside the root (phase 2a / C): [postInstallBlsValidationScriptV2]
/// with one more argument, `$4`, the prefix GRUB needs in front of every
/// `linux`/`initrd` path because it reads the root file system from its top
/// level: `/boot` (ext4 or XFS root) or `/root/boot` (Btrfs root). Fedora's
/// kernel-install (20-grub.install: `grub2-mkrelpath /boot<path>`) writes the
/// entries that way, and the rescue entry is a copy of one. Every path must
/// start with exactly that prefix; what follows is checked like v1's paths
/// relative to /boot (no second /boot or /root prefix). The rest is v2's.
final String postInstallBlsValidationScriptV2InRoot = () {
  const inRoot = r'''
resolve_boot_path() {
  case "$1" in /*) ;; *) return 1 ;; esac
  case "$1" in */../*|*/..|*/./*|*/.|*//*) return 1 ;; esac
  # /boot is a directory of the root: GRUB reads the root file system from
  # its top level, so each path carries the prefix of /boot there ($4).
  [ -n "$boot_prefix" ] || return 1
  case "$1" in "$boot_prefix"/*) ;; *) return 1 ;; esac
  rel="${1#"$boot_prefix"}"
  case "$rel" in /boot|/boot/*|/root|/root/*) return 1 ;; esac
  boot_file="/boot$rel"
''';
  const args = 'required_arg="\$3"\n';
  final v2 = postInstallBlsValidationScriptV2;
  if (!v2.contains(_blsV1ResolveHead) || !v2.contains(args)) {
    throw StateError('BLS validation script changed');
  }
  return v2
      .replaceFirst(_blsV1ResolveHead, inRoot)
      .replaceFirst(args, '${args}boot_prefix="\$4"\n');
}();

/// Manual v2 with an XFS root: the dracut drop-in is in place and every
/// prepared kernel's initramfs carries the xfs module. Runs in the target.
const postInstallXfsInitramfsValidationScript =
    'set -e\n$preparedKernelDiscoveryScript'
    '\ngrep -Fxq \'$manualV2XfsDracutLine\' $manualV2XfsDracutConf\n'
    r'''
candidates="$(discover_prepared_kernels)"
[ -n "$candidates" ]
while IFS="$(printf '\t')" read -r kver image; do
  lsinitrd "/boot/initramfs-$kver.img" | grep -Eq '/kernel/fs/xfs/xfs\.ko(\.(xz|zst|gz))?$'
done <<CANDIDATES
$candidates
CANDIDATES
''';

/// At least one BLS entry must be a regular (non-symlink) file.
const postInstallBlsEntryPresenceCheck =
    r'for f in /mnt/boot/loader/entries/*.conf; do '
    r'[ -f "$f" ] && [ ! -L "$f" ] && exit 0; done; exit 1';

const postInstallGrubStubValidationScript = r'''
set -e
boot_uuid="$1"
stub=/mnt/boot/efi/EFI/fedora/grub.cfg
test -r "$stub"
# The ESP stub must be exactly Fedora's four lines (blank lines ignored).
awk -v search="search --no-floppy --root-dev-only --fs-uuid --set=dev $boot_uuid" '
  BEGIN {
    want[1] = search
    want[2] = "set prefix=($dev)/grub2"
    want[3] = "export $prefix"
    want[4] = "configfile $prefix/grub.cfg"
  }
  /^[[:space:]]*$/ { next }
  { n++; if (n > 4 || $0 != want[n]) bad=1 }
  END { exit bad || n != 4 }
' "$stub"
test -s /mnt/boot/grub2/grub.cfg
''';

/// Manual v2 with /boot inside the root (phase 2a / C): the same four stock
/// lines as [postInstallGrubStubValidationScript], naming the root's UUID
/// (`$1`) and the prefix `grub2-mkrelpath /boot/grub2` gives there (`$2`:
/// `/boot/grub2` or `/root/boot/grub2`, never `/grub2`).
final String postInstallGrubStubValidationScriptInRoot = () {
  const from = '  want[2] = "set prefix=(\$dev)/grub2"\n';
  const head = 'boot_uuid="\$1"\n';
  const awk = 'awk -v search=';
  final v1 = postInstallGrubStubValidationScript;
  if (!v1.contains(from) || !v1.contains(head) || !v1.contains(awk)) {
    throw StateError('GRUB stub validation script changed');
  }
  return v1
      .replaceFirst(
        head,
        '$head'
        'grub_dir="\$2"\n'
        '[ -n "\$grub_dir" ]\n',
      )
      .replaceFirst(awk, 'awk -v grub_dir="\$grub_dir" -v search=')
      .replaceFirst(from, '  want[2] = "set prefix=(\$dev)" grub_dir\n');
}();

/// Prints `<`, the file `$1` byte for byte, then `>`. Both production
/// command runners hand back trimmed output (`BoundedCommandOutput.value`),
/// so a plain `cat` loses the file's final newline and any leading or
/// trailing blank: VM campaigns 1 and 2 failed stage 8's byte comparison of
/// /etc/fstab on exactly that. The markers survive the trim.
const exactFileReadScript = "printf '<' && cat -- \"\$1\" && printf '>'";

/// The file content between [exactFileReadScript]'s markers, or null.
String? exactFileContent(String stdout) =>
    stdout.length >= 2 && stdout.startsWith('<') && stdout.endsWith('>')
    ? stdout.substring(1, stdout.length - 1)
    : null;

String _clip(String value, [int max = 80]) =>
    value.length <= max ? value : '${value.substring(0, max)}…';

/// How an fstab source names a file system, without the value: UUIDs and
/// PARTUUIDs are masked in the failure detail anyway, so the kind and length
/// tell the two apart.
String _sourceKind(String source) {
  final eq = source.indexOf('=');
  return eq > 0
      ? '${source.substring(0, eq + 1)}… (${source.length - eq - 1} karakter)'
      : _clip(source);
}

/// Manual v2, stage 8: where the read /etc/fstab ([actual]) differs from
/// the generated one ([expected]), as at most three `HATA:` lines naming the
/// line, its mount point and the field (expected vs. read). Empty when they
/// are byte-equal.
List<String> fstabDifferences(String expected, String? actual) {
  if (actual == null) return ['HATA: /mnt/etc/fstab okunamadı.'];
  if (actual == expected) return const [];
  final want = expected.split('\n'), got = actual.split('\n');
  final problems = <String>[];
  if (actual.trimRight() == expected.trimRight()) {
    problems.add(
      'HATA: fstab yalnızca sonundaki boşluk/satır sonunda farklı '
      '(beklenen ${expected.length} bayt, okunan ${actual.length} bayt).',
    );
    return problems;
  }
  if (want.length != got.length) {
    problems.add(
      'HATA: fstab satır sayısı farklı: beklenen ${want.length}, '
      'okunan ${got.length}.',
    );
  }
  const names = ['kaynak', 'yol', 'tür', 'seçenekler', 'dump', 'pass'];
  for (var i = 0; i < want.length || i < got.length; i++) {
    // An empty line (the end of the file) counts as no line.
    final w = i < want.length && want[i].isNotEmpty ? want[i] : null;
    final g = i < got.length && got[i].isNotEmpty ? got[i] : null;
    if (w == g) continue;
    final wf = w?.split(' ') ?? const <String>[];
    final gf = g?.trim().split(RegExp(r'\s+')) ?? const <String>[];
    final point = wf.length > 1 ? wf[1] : (gf.length > 1 ? gf[1] : '?');
    final at = 'HATA: fstab satır ${i + 1} ($point)';
    if (w == null || g == null) {
      problems.add(
        w == null
            ? '$at fazla: ${_clip(gf.skip(1).join(' '))}'
            : '$at eksik: ${_clip(wf.skip(1).join(' '))}',
      );
    } else if (wf.join(' ') == gf.join(' ')) {
      problems.add('$at yalnızca boşluklarda farklı.');
    } else if (wf.length != gf.length) {
      problems.add(
        '$at alan sayısı farklı: beklenen ${wf.length}, okunan ${gf.length} '
        '(${_clip(gf.skip(1).join(' '))}).',
      );
    } else {
      for (var f = 0; f < wf.length; f++) {
        if (wf[f] == gf[f]) continue;
        final name = f < names.length ? names[f] : '${f + 1}. alan';
        problems.add(
          f == 0
              ? '$at $name farklı: beklenen ${_sourceKind(wf[f])}, '
                    'okunan ${_sourceKind(gf[f])}.'
              : '$at $name farklı: beklenen ${_clip(wf[f])}, '
                    'okunan ${_clip(gf[f])}.',
        );
        break;
      }
    }
    if (problems.length >= 3) break;
  }
  return problems.take(3).toList();
}

/// Manual v2, stage 8: the identities read again against the ones stage 6
/// wrote fstab from, as `HATA:` lines naming the row and the field (at most
/// three). Empty when they are equal.
List<String> identityDifferences(
  ManualV2Target target,
  Map<int, ManualV2Identity> written,
  Map<int, ManualV2Identity> read,
) {
  String point(int n) =>
      target.rows.where((r) => r.number == n).firstOrNull?.mountPoint ?? '#$n';
  final problems = <String>[];
  for (final n in {...written.keys, ...read.keys}.toList()..sort()) {
    final w = written[n], r = read[n];
    if (w == r) continue;
    final at = 'HATA: ${point(n)} kimliği aşama 6\'dakinden farklı';
    if (w == null || r == null) {
      problems.add('$at: ${w == null ? 'yeni' : 'artık okunamıyor'}.');
    } else if (w.node != r.node) {
      problems.add('$at: düğüm ${w.node} yerine ${r.node}.');
    } else if (w.uuid != r.uuid) {
      problems.add('$at: dosya sistemi UUID\'si değişti.');
    } else if (w.partitionGuid != r.partitionGuid) {
      problems.add('$at: PARTUUID değişti.');
    } else if (w.luksUuid != r.luksUuid) {
      problems.add('$at: LUKS UUID\'si değişti.');
    } else {
      problems.add(
        '$at: fstab kaynağı ${w.byPartition ? 'PARTUUID' : 'UUID'} yerine '
        '${r.byPartition ? 'PARTUUID' : 'UUID'}.',
      );
    }
  }
  if (problems.length > 3) {
    return [
      ...problems.take(2),
      'HATA: … ve ${problems.length - 2} kimlik daha.',
    ];
  }
  return problems;
}

/// Manual v2, stage 8: why one `findmnt -rn -o FSTYPE,UUID,FSROOT,SOURCE`
/// row differs from the plan, field by field; null when it matches.
String? findmntRowProblem(
  String output, {
  required String type,
  required String uuid,
  required String fsRoot,
  required String node,
}) {
  final lines = output
      .split('\n')
      .map((l) => l.trim())
      .where((l) => l.isNotEmpty)
      .toList();
  if (lines.length != 1) {
    return '${lines.length} satır (${_clip(lines.join(' | '), 120)})';
  }
  final fields = lines.single.split(RegExp(r'\s+'));
  if (fields.length != 4) {
    return '${fields.length} alan, 4 bekleniyordu (${_clip(lines.single, 120)})';
  }
  if (fields[0] != type) {
    return 'FSTYPE beklenen $type, okunan ${_clip(fields[0])}';
  }
  if (fields[1] != uuid) {
    return 'UUID farklı (beklenen ${uuid.length}, okunan '
        '${fields[1].length} karakter)';
  }
  if (fields[2] != fsRoot) {
    return 'FSROOT beklenen $fsRoot, okunan ${_clip(fields[2])}';
  }
  if (fields[3] != node && fields[3] != '$node[$fsRoot]') {
    return 'SOURCE beklenen $node veya $node[$fsRoot], okunan '
        '${_clip(fields[3])}';
  }
  return null;
}

/// `wipefs --output TYPE` of a new file system shows nothing but its own
/// signature. libblkid reports a FAT file system once per magic it checks
/// (boot sector type string, jump byte, 0x55AA: three lines, all `vfat`);
/// every other type exactly once. Any other type, or more lines, is an old
/// signature next to the new one.
bool showsOnlyOwnSignature(List<String> types, String type) => type == 'vfat'
    ? types.isNotEmpty && types.length <= 3 && types.every((t) => t == 'vfat')
    // Phase 2a / F: LUKS2 has a primary and a secondary header.
    : type == 'crypto_LUKS'
    ? types.isNotEmpty &&
          types.length <= 2 &&
          types.every((t) => t == 'crypto_LUKS')
    : types.length == 1 && types.single == type;

/// Phase 2a / F, stage 8 (in the target chroot): `$1` the exact
/// `rd.luks.uuid=` token of the encrypted root, `$2` the exact
/// GRUB_CMDLINE_LINUX value. /etc/default/grub carries exactly that value
/// (grub2-mkconfig regenerates every entry from it), and /etc/kernel/cmdline
/// and every BLS entry's options name exactly that one LUKS device, once.
const postInstallLuksCmdlineValidationScript = r'''
set -e
token="$1"
grep -Fxq "GRUB_CMDLINE_LINUX=\"$2\"" /etc/default/grub
check() {
  awk -v token="$token" '
    { for (i=1; i<=NF; i++) { if ($i == token) n++; else if ($i ~ /^rd\.luks\.uuid=/) bad=1 } }
    END { exit bad || n != 1 }
  '
}
check < /etc/kernel/cmdline
found=0
for entry in /boot/loader/entries/*.conf; do
  test -r "$entry"
  awk '$1 == "options" { $1=""; print }' "$entry" | check
  found=1
done
[ "$found" -eq 1 ]
''';

/// Phase 2a / F, stage 8 (in the target chroot): the crypt drop-in is there
/// and every prepared kernel's initramfs holds dracut's crypt module,
/// systemd-cryptsetup and dm-crypt (a module, or built into that kernel).
const postInstallLuksInitramfsValidationScript =
    'set -e\n$preparedKernelDiscoveryScript'
    '\ngrep -Fxq \'${ManualV2Luks.dracutLine}\' ${ManualV2Luks.dracutConf}\n'
    r'''
candidates="$(discover_prepared_kernels)"
[ -n "$candidates" ]
while IFS="$(printf '\t')" read -r kver image; do
  img="/boot/initramfs-$kver.img"
  lsinitrd -m "$img" | grep -qx crypt
  lsinitrd -f etc/vconsole.conf "$img" | grep -Fxq "KEYMAP=$1"
  listing="$(lsinitrd "$img")"
  printf '%s\n' "$listing" | grep -Eq ' usr/lib/systemd/systemd-cryptsetup$'
  printf '%s\n' "$listing" | grep -Eq '/dm-crypt\.ko(\.(xz|zst|gz))?$' ||
    grep -Eq '/dm-crypt\.ko$' "/lib/modules/$kver/modules.builtin"
done <<CANDIDATES
$candidates
CANDIDATES
''';

/// Stage 8 verifies deployed storage, boot artifacts, cleanup, identity and
/// firstboot handoff. It does not enforce Compose product composition policy.
class PostInstallValidationStage {
  const PostInstallValidationStage();

  Future<StageResult> execute(StageContext ctx) async {
    if (ctx.reusesEsp && !await ctx.mountSession!.verifyProtectedEsp()) {
      return StageResult.fail('EFI yazı koruması değişti.');
    }
    final v2 = ctx.approvedManualV2Plan != null;
    if (v2 ? !ctx.usesManualV2Layout : !ctx.usesStandardStorage) {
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
    failure = await _requireCommand(ctx, 'chroot', [
      '/mnt',
      'sh',
      '-c',
      postInstallInstallerRemovalValidationScript,
    ], 'Installer RPM kaldırılması veya hedef RPM veritabanı doğrulanamadı.');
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
      '/etc/xdg/autostart/ro-installer-live-icon.desktop',
      '/usr/libexec/ro-installer-live-icon',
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
      postInstallLiveStateValidationScript,
    ], 'Root parolası kilitli değil veya canlı oturum kalıntısı var.');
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
      if (ctx.approvedManualV2Plan != null) ...[
        postInstallPlasmaLauncherValidationScriptV2,
        'ro-installer-launchers',
        ...?ctx.manualV2Target?.copyExcludedMountPoints,
      ] else
        postInstallPlasmaLauncherValidationScript,
    ], 'Plasma launcher hedefi bulunamadı.');
    if (failure != null) return failure;

    if (!await verifyTargetFstab(ctx, v2: v2)) {
      const message = '/etc/fstab doğrulaması başarısız.';
      ctx.log('HATA: $message');
      return StageResult.fail(message);
    }
    final List<String> blsArguments;
    final String bootUuid;
    if (v2) {
      final target = ctx.manualV2Target!;
      final ids = await _validateManualV2Storage(ctx, target);
      if (ids == null) {
        return StageResult.fail(
          'Elle bölümleme v2 bağlama/fstab sözleşmesi tutarsız.',
        );
      }
      // Every file system this install made must carry exactly its own
      // signature (old bytes of a deleted or formatted partition included).
      failure = await _validateSingleSignatures(ctx, [
        for (final row in target.rows)
          if (row.formatted) (ids[row.number]!.node, row.blkidType),
        // Phase 2a / F: the partition under a mapper carries only LUKS.
        for (final row in target.encryptedRows)
          (ctx.manualV2Mounts!.partitionNode(row.number), 'crypto_LUKS'),
      ]);
      if (failure != null) return failure;
      if (target.encryptedRows.isNotEmpty) {
        failure = await _validateLuks(ctx, target, ids);
        if (failure != null) return failure;
      }
      // Phase 2a / C: /boot inside the root is a real directory there.
      if (!target.separateBoot) {
        failure = await _requireCommand(ctx, 'sh', [
          '-c',
          bootDirectoryInRootCheck,
        ], '/boot kök dosya sisteminin içinde bir dizin değil.');
        if (failure != null) return failure;
      }
      blsArguments = [
        'root=${ids[target.root.number]!.spec}',
        target.rootFlags ?? '',
        ManualV2Target.gptAutoOff,
        if (!target.separateBoot) target.grubBootPrefix,
      ];
      bootUuid = ids[target.bootFileSystem.number]!.uuid;
    } else {
      final rootUuid = await _readUuid(ctx, '/mnt');
      if (rootUuid == null) return StageResult.fail('Root UUID okunamadı.');
      final boot = await _readUuid(ctx, '/mnt/boot');
      if (boot == null) return StageResult.fail('/boot UUID okunamadı.');
      final efiUuid = await _readUuid(ctx, '/mnt/boot/efi');
      if (efiUuid == null) return StageResult.fail('EFI UUID okunamadı.');
      failure = await _requireCommand(ctx, 'sh', [
        '-c',
        postInstallStandardStorageValidationScript,
        'storage-validation',
        rootUuid,
        boot,
        efiUuid,
        ctx.bootPartition,
      ], 'Standart Btrfs, /boot veya ESP mount/fstab sözleşmesi tutarsız.');
      if (failure != null) return failure;
      // Old bytes of a replaced partition or of a shrunk partition's freed tail
      // must not leave a second signature next to the new file systems.
      if (ctx.state['partitionMethod'] == 'replace' ||
          ctx.state['partitionMethod'] == 'shrink') {
        failure = await _validateSingleSignatures(ctx, [
          (ctx.bootPartition, 'ext4'),
          (ctx.rootPartition, 'btrfs'),
        ]);
        if (failure != null) return failure;
      }
      blsArguments = [rootUuid];
      bootUuid = boot;
    }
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
      !v2
          ? postInstallBlsValidationScript
          : ctx.manualV2Target!.separateBoot
          ? postInstallBlsValidationScriptV2
          : postInstallBlsValidationScriptV2InRoot,
      'bls-validation',
      ...blsArguments,
    ], 'Kernel cmdline veya kernel başına BLS referansları tutarsız.');
    if (failure != null) return failure;
    failure = await _requireCommand(ctx, 'chroot', [
      '/mnt',
      'sh',
      '-c',
      postInstallKernelInstallConfigValidationScript,
    ], 'Sonraki kernel güncellemeleri için kernel-install ayarı geçersiz.');
    if (failure != null) return failure;
    if (v2 && ctx.manualV2Target!.rootFileSystem == 'xfs') {
      failure = await _requireCommand(ctx, 'chroot', [
        '/mnt',
        'sh',
        '-c',
        postInstallXfsInitramfsValidationScript,
      ], 'XFS kök için initramfs xfs modülünü içermiyor.');
      if (failure != null) return failure;
    }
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
    final inRoot = v2 && !ctx.manualV2Target!.separateBoot;
    // Phase 2a / D: a kept /boot is probed like /boot inside the root.
    if (inRoot || (v2 && ctx.manualV2Target!.bootFileSystem.keepsData)) {
      final problem = await grubProbeProblem(
        ctx,
        bootUuid,
        ctx.manualV2Target!.grubFileSystem,
      );
      if (problem != null) return _bootFail(ctx, problem);
    }
    failure = await _requireCommand(ctx, 'sh', [
      '-c',
      inRoot
          ? postInstallGrubStubValidationScriptInRoot
          : postInstallGrubStubValidationScript,
      'grub-validation',
      bootUuid,
      if (inRoot) ctx.manualV2Target!.grubDirectory,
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
  /// grubenv, BLS entries, the other-systems script,
  /// grub.cfg and defaults.
  Future<StageResult?> _validateBootMenu(StageContext ctx) async {
    // Command-only checks also run in mock mode; stdout checks do not.
    var failure = await _requireCommand(ctx, 'sh', [
      '-c',
      grubenvFileCheck,
    ], '/boot/grub2/grubenv geçerli bir GRUB ortam dosyası değil.');
    if (failure != null) return failure;
    failure = await _requireCommand(ctx, 'sh', [
      '-c',
      postInstallBlsEntryPresenceCheck,
    ], '/boot/loader/entries altında BLS girdisi yok.');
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

    final list = await ctx.commandRunner.run('chroot', [
      '/mnt',
      'grub2-editenv',
      '-',
      'list',
    ]);
    if (!list.started || list.exitCode != 0) {
      return _bootFail(ctx, 'grubenv okunamadı.');
    }
    final envProblem = grubenvListProblem(
      list.stdout,
      hidden: ctx.bootMenuHiddenApplied,
      btrfsBlsDir: ctx.manualV2Target?.grubBlsDir,
    );
    if (envProblem != null) return _bootFail(ctx, envProblem);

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
    if (!cfg.split('\n').any((l) => l.trim() == 'blscfg')) {
      return _bootFail(ctx, 'grub.cfg içinde blscfg satırı yok.');
    }
    return null;
  }

  StageResult _bootFail(StageContext ctx, String message) {
    ctx.log('HATA: $message');
    return StageResult.fail(message);
  }

  /// Manual v2: the identities read again must be the ones fstab was written
  /// from (stage 6), fstab must be exactly the generated one, and every
  /// allowlisted mount must show its planned file system, UUID and subvolume
  /// (and, for a whole non-Btrfs file system, its proven node). Null on any
  /// mismatch, after a `HATA:` line naming it (the failure reason channel
  /// carries those lines out of the session).
  Future<Map<int, ManualV2Identity>?> _validateManualV2Storage(
    StageContext ctx,
    ManualV2Target target,
  ) async {
    final written = ctx.manualV2Identities;
    if (written == null) {
      ctx.log('HATA: Aşama 6\'nın okuduğu kimlikler yok.');
      return null;
    }
    final ids = await readManualV2Identities(ctx);
    if (ids == null) {
      ctx.log('HATA: Kimlikler aşama 8\'de yeniden okunamadı.');
      return null;
    }
    final changed = identityDifferences(target, written, ids);
    if (changed.isNotEmpty) {
      changed.forEach(ctx.log);
      return null;
    }
    if (ctx.isMock) return ids;
    final fstab = await _readFileExact(ctx, '/mnt/etc/fstab');
    final differences = fstabDifferences(target.fstab(ids), fstab);
    if (differences.isNotEmpty) {
      differences.forEach(ctx.log);
      return null;
    }
    for (final m in target.layout.mounts) {
      final result = await ctx.commandRunner.run('findmnt', [
        '-rn',
        '-o',
        'FSTYPE,UUID,FSROOT,SOURCE',
        '--mountpoint',
        m.target,
      ]);
      final id = ids[m.number]!;
      final root = m.subvolume == null ? '/' : '/${m.subvolume}';
      final problem = !result.started || result.exitCode != 0
          ? 'findmnt çıkış kodu ${result.started ? result.exitCode : 'başlamadı'}'
          : findmntRowProblem(
              result.stdout,
              type: m.type,
              uuid: id.uuid,
              fsRoot: root,
              node: id.node,
            );
      if (problem != null) {
        ctx.log('HATA: ${m.mountPoint} bağlaması plana uymuyor: $problem.');
        return null;
      }
      // Phase 2a / E: a subvolume's own compression is its root directory's
      // `compression` property (the `compress=` option is per file system).
      final compress = m.compress;
      if (compress != null) {
        final property = await ctx.commandRunner.run('btrfs', [
          'property',
          'get',
          '-t',
          'inode',
          m.target,
          'compression',
        ]);
        final want = 'compression=$compress';
        if (!property.started ||
            property.exitCode != 0 ||
            property.stdout.trim() != want) {
          ctx.log(
            'HATA: ${m.mountPoint} sıkıştırması plana uymuyor: beklenen '
            '$want, okunan ${_clip(property.stdout.trim())} '
            '(çıkış ${property.exitCode}).',
          );
          return null;
        }
      }
    }
    return ids;
  }

  /// Phase 2a / F: /etc/crypttab exactly the generated one; every encrypted
  /// partition's header is LUKS2 with the identity's UUID (`cryptsetup
  /// luksDump`: header fields only, never key material); an encrypted root:
  /// the kernel command line names it ([postInstallLuksCmdlineValidationScript])
  /// and every initramfs can open it ([postInstallLuksInitramfsValidationScript]).
  Future<StageResult?> _validateLuks(
    StageContext ctx,
    ManualV2Target target,
    Map<int, ManualV2Identity> ids,
  ) async {
    StageResult fail(String why) {
      ctx.log('HATA: Şifreleme: $why.');
      return StageResult.fail('Şifreli bölümler plana uymuyor.');
    }

    if (!ctx.isMock) {
      // Review 1: the console keymap the passphrase was typed in.
      final keyboard = ctx.luksKeyboard;
      final vconsole = await _readFileExact(ctx, '/mnt/etc/vconsole.conf');
      if (keyboard == null || vconsole != ManualV2Luks.vconsole(keyboard)) {
        return fail('/etc/vconsole.conf açılış klavyesini taşımıyor');
      }
      final want = target.crypttab(ids)!;
      final read = await _readFileExact(ctx, '/mnt/etc/crypttab');
      if (read != want) {
        return fail(
          read == null
              ? '/etc/crypttab okunamadı'
              : '/etc/crypttab üretilenle aynı değil '
                    '(${read.split('\n').length - 1} satır, beklenen '
                    '${want.split('\n').length - 1})',
        );
      }
    }
    for (final row in target.encryptedRows) {
      final partition = ctx.manualV2Mounts!.partitionNode(row.number);
      final dump = await ctx.commandRunner.run(
        ManualV2Luks.cryptsetup,
        ['luksDump', partition],
        isMock: ctx.isMock,
        timeout: const Duration(seconds: 30),
      );
      if (ctx.isMock) continue;
      final lines = dump.stdout.split('\n').map((l) => l.trim()).toList();
      String? field(String key) {
        final hits = [
          for (final l in lines)
            if (RegExp('^$key:\\s').hasMatch(l))
              l.substring(key.length + 1).trim(),
        ];
        return hits.length == 1 ? hits.single : null;
      }

      if (!dump.started ||
          dump.exitCode != 0 ||
          field('Version') != '2' ||
          field('UUID') != ids[row.number]!.luksUuid) {
        return fail(
          '${row.mountPoint} LUKS başlığı LUKS2 değil ya da UUID\'si farklı '
          '(çıkış ${dump.exitCode})',
        );
      }
    }
    if (target.root.encrypt) {
      final root = ids[target.root.number]!;
      var failure = await _requireCommand(ctx, 'chroot', [
        '/mnt',
        'sh',
        '-c',
        postInstallLuksCmdlineValidationScript,
        'luks-cmdline',
        target.luksRootToken(root)!,
        target.grubCmdlineLinuxFor(root),
      ], 'Çekirdek komut satırı şifreli kökü adlandırmıyor.');
      if (failure != null) return failure;
      failure = await _requireCommand(ctx, 'chroot', [
        '/mnt',
        'sh',
        '-c',
        postInstallLuksInitramfsValidationScript,
        'luks-initramfs',
        ctx.luksKeyboard?.consoleKeymap ?? '',
      ], 'Initramfs şifreli kökü açamıyor (crypt modülü veya klavye eksik).');
      if (failure != null) return failure;
    }
    return null;
  }

  /// New file systems on reused ranges (replace, shrink, manual v2) must each
  /// show exactly their own signature, no old one beside it.
  Future<StageResult?> _validateSingleSignatures(
    StageContext ctx,
    List<(String, String)> devices,
  ) async {
    for (final (device, type) in devices) {
      final result = await ctx.commandRunner.run(
        'wipefs',
        ['--noheadings', '--output', 'TYPE', device],
        isMock: ctx.isMock,
        timeout: const Duration(seconds: 30),
      );
      final types = result.stdout
          .split('\n')
          .map((line) => line.trim())
          .where((line) => line.isNotEmpty)
          .toList();
      if (!result.started ||
          result.exitCode != 0 ||
          !showsOnlyOwnSignature(types, type)) {
        ctx.log(
          'HATA: $device üzerinde ${types.length} imza bulundu '
          '(${_clip(types.join(' '))}; beklenen yalnızca $type, '
          'çıkış ${result.exitCode}).',
        );
        return StageResult.fail(
          'Yeni bölümlerde eski dosya sistemi imzası kalmış.',
        );
      }
    }
    return null;
  }

  Future<String?> _readFile(StageContext ctx, String path) async {
    final result = await ctx.commandRunner.run('cat', [path]);
    return result.started && result.exitCode == 0 ? result.stdout : null;
  }

  /// [path] byte for byte (see [exactFileReadScript]), or null.
  Future<String?> _readFileExact(StageContext ctx, String path) async {
    final result = await ctx.commandRunner.run('sh', [
      '-c',
      exactFileReadScript,
      'exact-read',
      path,
    ]);
    return result.started && result.exitCode == 0
        ? exactFileContent(result.stdout)
        : null;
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
    if (ctx.isMock) {
      return switch (mountPoint) {
        '/mnt' => 'MOCK-ROOT',
        '/mnt/boot' => 'MOCK-BOOT',
        _ => 'MOCK-EFI',
      };
    }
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
          ctx.log('HATA: $path okunamadı (çıkış ${result.exitCode}).');
          return StageResult.fail(
            'Firstboot seed veya install metadata okunamadı.',
          );
        }
        try {
          values.add(jsonDecode(result.stdout));
        } on FormatException {
          // Parse errors can include source excerpts; never log them.
          ctx.log('HATA: $path geçerli JSON değil.');
          rethrow;
        }
      }
      final expected = ctx.manualV2Target?.metadata();
      if (isValidInstallerHandoff(
        values[0],
        values[1],
        expectedMode: ctx.state['partitionMethod'] ?? 'full',
        expectedMetadata: expected,
      )) {
        return null;
      }
      final metadata = values[1];
      if (expected != null && metadata is Map) {
        // Manual v2: name the keys whose values differ (never the values).
        final keys = {
          ...expected.keys,
          ...metadata.keys.map((k) => '$k'),
        }.where((k) => !samePlanValue(expected[k], metadata[k])).toList();
        if (keys.isNotEmpty) {
          ctx.log(
            'HATA: install metadata v2 alanları farklı: '
            '${_clip(keys.join(', '), 160)}.',
          );
        } else {
          ctx.log('HATA: firstboot seed sözleşmesi geçersiz.');
        }
      }
    } catch (_) {
      // JSON parse errors can include source excerpts; never log them.
    }
    return StageResult.fail(
      'Firstboot seed veya install metadata v1 sözleşmesi geçersiz.',
    );
  }
}
