#!/usr/bin/env bash
set -Eeuo pipefail

# Builds a rootless raw GPT disk image whose first partition is an EFI System
# Partition that looks like a Windows install to the ESP detector:
#   EFI/Microsoft/Boot/bootmgfw.efi  (a copy of the OVMF EFI Shell)
# Selecting the GRUB "Windows" entry therefore lands on the EFI Shell prompt.
# Only image files are touched: sfdisk on a regular file, mtools via @@offset.

usage() {
  cat <<'EOF'
Usage:
  scripts/qemu-fake-windows-esp.sh --output PATH [options]

Creates a sparse raw GPT disk image with a fake Windows ESP as partition 1.
The rest of the disk stays unallocated (free space for --scenario t3).

Options:
  --output PATH     Raw image to create (must not exist).
  --disk-size SIZE  Total image size accepted by truncate. Default: 2G.
  --esp-mib N       ESP size in MiB. Default: 260.
  --shell PATH      EFI binary copied as bootmgfw.efi.
                    Default: OVMF Shell.efi (/usr/share/edk2/ovmf/Shell.efi).
  --print-offset    Print the ESP byte offset (for mtools -i IMG@@OFFSET).
  -h, --help        Show help.
EOF
}

fail() {
  printf '[HATA] %s\n' "$*" >&2
  exit 1
}

OUTPUT=""
DISK_SIZE="2G"
ESP_MIB=260
SHELL_EFI=""
PRINT_OFFSET=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --output) [[ $# -ge 2 ]] || fail "--output needs a value."; OUTPUT="$2"; shift 2 ;;
    --disk-size) [[ $# -ge 2 ]] || fail "--disk-size needs a value."; DISK_SIZE="$2"; shift 2 ;;
    --esp-mib) [[ $# -ge 2 ]] || fail "--esp-mib needs a value."; ESP_MIB="$2"; shift 2 ;;
    --shell) [[ $# -ge 2 ]] || fail "--shell needs a value."; SHELL_EFI="$2"; shift 2 ;;
    --print-offset) PRINT_OFFSET=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) fail "Unknown argument: $1" ;;
  esac
done

[[ -n "${OUTPUT}" ]] || fail "--output is required."
[[ ! -e "${OUTPUT}" ]] || fail "Refusing to overwrite existing path: ${OUTPUT}"
[[ "${ESP_MIB}" =~ ^[0-9]+$ ]] && (( ESP_MIB >= 64 )) || fail "--esp-mib must be an integer >= 64."
for cmd in sfdisk mformat mmd mcopy mdir truncate; do
  command -v "${cmd}" >/dev/null 2>&1 || fail "${cmd} not found (Fedora: util-linux, mtools, coreutils)."
done
if [[ -z "${SHELL_EFI}" ]]; then
  for candidate in /usr/share/edk2/ovmf/Shell.efi /usr/share/OVMF/Shell.efi \
      /usr/share/edk2/ovmf/x64/Shell.efi /usr/share/edk2-ovmf/x64/Shell.efi; do
    if [[ -f "${candidate}" ]]; then SHELL_EFI="${candidate}"; break; fi
  done
fi
[[ -n "${SHELL_EFI}" && -f "${SHELL_EFI}" ]] || fail "EFI Shell binary not found; pass --shell PATH (edk2-ovmf ships Shell.efi)."

START_SECTOR=2048
ESP_SECTORS=$(( ESP_MIB * 2048 ))
OFFSET=$(( START_SECTOR * 512 ))

truncate -s "${DISK_SIZE}" "${OUTPUT}"
# The fake Windows ESP; everything after it stays unallocated free space.
printf 'label: gpt\nfirst-lba: 2048\nstart=%d, size=%d, type=C12A7328-F81F-11D2-BA4B-00A0C93EC93B, name="EFI system partition"\n' \
  "${START_SECTOR}" "${ESP_SECTORS}" | sfdisk --quiet --no-reread --no-tell-kernel "${OUTPUT}" >/dev/null

IMG="${OUTPUT}@@${OFFSET}"
export MTOOLS_SKIP_CHECK=1
mformat -i "${IMG}" -F -T "${ESP_SECTORS}" -h 64 -s 32 -N 5A1E0001 -v WINESP ::
mmd -i "${IMG}" ::/EFI ::/EFI/Microsoft ::/EFI/Microsoft/Boot
mcopy -i "${IMG}" "${SHELL_EFI}" ::/EFI/Microsoft/Boot/bootmgfw.efi
# No EFI/Boot fallback copy: the Shell must only be reachable through GRUB.

mdir -i "${IMG}" ::/EFI/Microsoft/Boot >&2
if [[ ${PRINT_OFFSET} -eq 1 ]]; then
  printf '%s\n' "${OFFSET}"
fi
