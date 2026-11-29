import 'prepared_kernel_artifacts.dart';

/// Every later kernel update runs a plain `kernel-install add`. Without this
/// file it takes the ESP as its boot root and, if another system left a
/// `loader/entries.srel` there, writes the kernel into that system's ESP where
/// GRUB never finds it.
///
/// Runs in the target. The file that applies there today (the first existing
/// one; /run is the live system's) keeps its other lines; the two keys are
/// replaced. A line this simple reader cannot judge fails instead of being
/// rewritten. The result replaces a link, it is never written through one.
const kernelInstallConfigScript = r'''
set -e
dir=/etc/kernel
conf="$dir/install.conf"
[ -d "$dir" ] && [ ! -L "$dir" ] || exit 1
if [ -d "$conf" ]; then exit 1; fi
source=""
for file in "$conf" /usr/local/lib/kernel/install.conf /usr/lib/kernel/install.conf; do
  if [ -e "$file" ]; then source="$file"; break; fi
done
tmp="$(mktemp "$dir/.install.conf.XXXXXX")"
trap 'rm -f -- "$tmp"' EXIT
# Anything but a regular file is systemd's "masked" idiom: no settings.
if [ -n "$source" ] && [ -f "$source" ]; then
  [ "$(wc -c < "$source")" -le 65536 ]
  awk '
    /\\$/ { exit 1 }
    /^[[:space:]]*([#;].*)?$/ { print; next }
    !/^[[:space:]]*[A-Za-z_][A-Za-z0-9_]*[[:space:]]*=[[:space:]]*([^"'\''\\]*|"[^"\\]*"|'\''[^'\''\\]*'\'')[[:space:]]*$/ { exit 1 }
    /^[[:space:]]*(BOOT_ROOT|layout)[[:space:]]*=/ { next }
    { print }
  ' "$source" > "$tmp"
fi
printf '%s\n' 'BOOT_ROOT=/boot' 'layout=other' >> "$tmp"
chown 0:0 "$tmp"
chmod 0644 "$tmp"
mv -fT -- "$tmp" "$conf"
''';

/// Runs in the target, after stage 7. First the file itself and that no drop-in
/// outranks it, then what kernel-install makes of it without any help from the
/// environment.
const postInstallKernelInstallConfigValidationScript =
    'set -e\n$preparedKernelDiscoveryScript'
    r'''
conf=/etc/kernel/install.conf
[ -f "$conf" ] && [ ! -L "$conf" ] || exit 1
[ "$(stat -c '%u:%g:%a' "$conf")" = 0:0:644 ]
awk '
  /^[[:space:]]*(BOOT_ROOT|layout)[[:space:]]*=/ { keys++ }
  $0 == "BOOT_ROOT=/boot" { root++ }
  $0 == "layout=other" { layout++ }
  END { exit !(keys == 2 && root == 1 && layout == 1) }
' "$conf"
for file in /etc/kernel/install.conf.d/*.conf /usr/local/lib/kernel/install.conf.d/*.conf /usr/lib/kernel/install.conf.d/*.conf; do
  [ -f "$file" ] || continue
  # A continued line could hide a key from the simple match.
  status=0
  grep -Eq '^[[:space:]]*(BOOT_ROOT|layout)[[:space:]]*=|\\$' "$file" || status=$?
  [ "$status" -eq 1 ] || exit 1
done
candidates="$(discover_prepared_kernels)"
tab="$(printf '\t')"
first="$(printf '%s\n' "$candidates" | head -n 1)"
# Every supported systemd has inspect. Nothing from outside may help it.
report="$(env -i PATH="$PATH" LC_ALL=C kernel-install inspect "${first%%"$tab"*}" "${first#*"$tab"}")"
printf '%s\n' "$report" | awk '
  $1 == "Layout:" { layouts++; if ($2 != "other" || NF != 2) bad=1 }
  $1 == "Boot" && $2 == "Root:" { roots++; if ($3 != "/boot" || NF != 3) bad=1 }
  END { exit bad || layouts != 1 || roots != 1 }
'
''';
