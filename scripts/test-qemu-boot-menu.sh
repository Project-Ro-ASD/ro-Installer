#!/usr/bin/env bash
set -Eeuo pipefail

# Faz 1 boot-menu / dual-boot acceptance on a real UEFI (OVMF) VM.
#
# Exercises the packaged helper path users get: the RPM built from this tree is
# installed into the live overlay, scripts/qemu-helper-driver.py speaks helper
# protocol v2 to /usr/libexec/ro-installer-helper (probe-systems + install),
# then the installed disk is booted and graded from the serial console:
#   t1  empty disk, full install            -> GRUB menu hidden, system boots
#   t2  full install + fake Windows disk 2  -> menu shown, "Windows" -> Shell>
#   t3  fake Windows ESP + free space       -> free-space install, same as t2
#   t4  t1 system: interrupted boot -> menu shown next boot; normal boot with a
#       desktop session (>=150 s) -> menu hidden again
#   v1  t1 with the live ISO on a built-in disk (as Ventoy does): menu shown
#   w1  real Windows disk (RO_DISK1_FROM, SATA, TPM): free-space install beside it,
#       menu shown, the Windows entry starts Windows (it writes RO_WINDOWS_UP to COM1)
#   m1  manual install, new ESP + /boot + root beside an existing partition
#   m2  manual install reusing the fake Windows ESP
#   m3  manual install formatting an existing empty ESP
#   r1  copy of the real Windows disk (as w1) + a fake Ubuntu ext4 partition; its
#       EFI/ubuntu stub and NVRAM entry exist; "replace one partition" on the Ubuntu
#       partition: EFI/ubuntu and its entry are gone, Windows stays and starts
#   r2  blank ESP + a data ext4 partition: replace the data partition
#   r3  LUKS partition: refused with reason "encrypted", the whole disk unchanged
#   r4  Ubuntu with an embedded GRUB (EFI/ubuntu without grub.cfg): folder kept, still in the menu
#   r5  disk without an ESP and one ext4 partition: a new ESP comes first in the range
#   s1  Windows disk with a grown C: (scripts/qemu-prepare-windows.sh): "shrink an NTFS
#       partition" on C: -> Ro-ASD in the freed tail; C: keeps start/type/GUID/name/attributes
#       and ends where planned, its NTFS volume is the planned size, every other partition is
#       byte-identical, Ro-ASD boots first and the menu lists Windows; real Windows boots LAST
#       (chkdsk once is expected). Run it with and without --secure-boot (RO_VARS_FROM=win.fd).
#   s2  the same disk with a hiberfil.sys that carries an active header (written offline into the
#       copy): refused with reason "hibernated", the whole disk byte-identical
#   s3  a data NTFS volume alone on the disk (no ESP): shrunk, a new 512 MiB ESP comes first
#   s4  as s3, the Ro-ASD share at the slider's end: RO_SHRINK_SIZE=min or max (default min)
#   s5  as s1 (needs RO_VARS_FROM and --secure-boot like the r1sb lane); QEMU is killed during
#       the copy (RO_KILL_COPY, default 2 = after 2 GB): Windows must still start
#   s6  as s3, ntfsresize done: the guest powers off at the partition-table write (a sfdisk
#       wrapper in the disposable live overlay); a second live boot reinstalls: the row is
#       "resumable", the plan is a resume (the CLI answers resized:false) and the install ends
#   l1  fake Ubuntu: GPT with an ESP (EFI/ubuntu stub), a 58 GiB ext4 root (etc/os-release, 256 MiB of
#       data) and a bystander partition; "shrink an ext4 partition" on the Ubuntu root: it keeps
#       start/type/GUID/name and ends where planned, its ext4 has the planned (block group aligned)
#       size and `e2fsck -fn` is clean, its files are unchanged, every other partition is byte-identical,
#       Ro-ASD boots and the menu lists Ubuntu
#   l2  a Btrfs data partition alone on the disk (a new 512 MiB ESP comes first): shrunk, total_bytes
#       (dump-super) is the planned size, `btrfs check --readonly` is clean, files unchanged
#   l3  an XFS partition: refused with reason "cannot_shrink", the whole disk byte-identical
#   l4  an ext4 with needs_recovery set offline (debugfs, in the copy): refused with reason "dirty"
#       (the journal is never replayed), the whole disk byte-identical
#   l5  as an ext4 data disk like s6: the guest powers off at the partition-table write, right after
#       the resize succeeded; a second live boot reinstalls: "resumable", resized:false, install ends
# Pre-existing partitions are hashed before and after (the reused ESP differs; in the
# r and s scenarios the replaced or shrunk slot is left out and the ESP files are compared one by one).
# Extra knobs for unattended campaigns, all optional environment variables:
#   RO_RUN_TAG        name added to the run directory
#   RO_KEEP_UNBOOTED  keep a copy of the installed disk before its first boot
#   RO_ENFORCING      live system enforcing while the installer runs
#   RO_ESP_MIB        size of the pre-made ESP (t3, m2, m3)
#   RO_SREL           put loader/entries.srel (type1) on the pre-made ESP
#   RO_NTFS           NTFS image written into the fake Windows data partition
#   RO_KILL_COPY      kill QEMU during the copy (regex: leading GB digits)
#   RO_SHRINK_SIZE    s1, s3, s4, s5, s6: Ro-ASD share min, max, default or whole GiB
#   RO_NTFS_GIB       s3, s4, s6: size of the data NTFS partition (default: disk size - 4)
#   RO_LINUX_GIB      l2..l5: size of the data partition (default: disk size - 4, XFS 8); l1: the Ubuntu root (58)
#   RO_DISK1_FROM, RO_VARS_FROM  start from an existing disk and variable store (s1, s2, s5: the
#                     prepared Windows disk, never win.img itself)
#   RO_TPM_FROM       w1: swtpm state directory to copy (the Windows install's TPM)
# Layout graded: ESP, 2 GiB ext4 /boot (RoASD_Boot), Btrfs root; the grubenv is
# a plain 1024-byte file on /boot.
# Every disk is a sparse raw image under outputs/vm/; nothing needs root.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

usage() {
  cat <<'EOF'
Usage:
  scripts/test-qemu-boot-menu.sh --scenario t1..t4|v1|w1|m1..m3|r1..r5|s1..s6|l1..l5 --iso PATH [options]

Options:
  --scenario NAME        t1..t4, v1, w1, m1..m3, r1..r5, s1..s6, l1..l5 (see header of this script).
  --iso PATH             External Compose test ISO; or set RO_ASD_TEST_ISO.
  --rpm PATH             ro-installer RPM to install into the live overlay.
                         Default: rpm-outputs/latest-rpm-path.txt.
  --extra-rpm PATH       Dependency RPM (e.g. gdisk) the live ISO lacks; it is
                         signature-checked (rpm -K) and installed with deps
                         before the installer RPM. Repeatable.
  --memory MB            VM memory. Default: 3072.
  --cpus N               VM CPU count. Default: 4.
  --disk-size SIZE       Target disk size. Default: 64G.
  --install-timeout SEC  Live install timeout. Default: 2400.
  --secure-boot          Boot with Secure Boot on (OVMF secboot build, fresh
                         enrolled variable store, q35 with SMM). The unsigned
                         fake Windows loader must then be refused.
  --session-wait SEC     t4: desktop session time before power-off. Default: 150.
  -h, --help             Show help.

Results: outputs/vm/bootmenu-<scenario>-<stamp>/ (serial-*.log, qga.log,
driver.log, grubenv-*.txt, result.txt). Exit 0 only when every check passed.
EOF
}

info() { printf '[%s] %s\n' "$(date '+%F %T')" "$*"; }
fail() { info "[FATAL] $*"; exit 1; }

SCENARIO=""
ISO_PATH="${RO_ASD_TEST_ISO:-}"
RPM_PATH=""
EXTRA_RPMS=()
MEMORY_MB=3072
CPU_COUNT=4
DISK_SIZE="64G"
INSTALL_TIMEOUT=2400
SESSION_WAIT=150
SECURE_BOOT=0
# The target as the live system sees it. v1 puts the ISO on the first virtio slot.
LIVE_TARGET=/dev/vda

while [[ $# -gt 0 ]]; do
  case "$1" in
    --scenario) [[ $# -ge 2 ]] || fail "--scenario needs a value."; SCENARIO="$2"; shift 2 ;;
    --iso) [[ $# -ge 2 ]] || fail "--iso needs a value."; ISO_PATH="$2"; shift 2 ;;
    --rpm) [[ $# -ge 2 ]] || fail "--rpm needs a value."; RPM_PATH="$2"; shift 2 ;;
    --extra-rpm) [[ $# -ge 2 ]] || fail "--extra-rpm needs a value."; EXTRA_RPMS+=("$2"); shift 2 ;;
    --memory) [[ $# -ge 2 ]] || fail "--memory needs a value."; MEMORY_MB="$2"; shift 2 ;;
    --cpus) [[ $# -ge 2 ]] || fail "--cpus needs a value."; CPU_COUNT="$2"; shift 2 ;;
    --disk-size) [[ $# -ge 2 ]] || fail "--disk-size needs a value."; DISK_SIZE="$2"; shift 2 ;;
    --install-timeout) [[ $# -ge 2 ]] || fail "--install-timeout needs a value."; INSTALL_TIMEOUT="$2"; shift 2 ;;
    --session-wait) [[ $# -ge 2 ]] || fail "--session-wait needs a value."; SESSION_WAIT="$2"; shift 2 ;;
    --secure-boot) SECURE_BOOT=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) fail "Unknown argument: $1" ;;
  esac
done

case "${SCENARIO}" in
  t1|t2|t3|t4|v1|w1|m1|m2|m3|r1|r2|r3|r4|r5|s1|s2|s3|s4|s5|s6|l1|l2|l3|l4|l5) ;;
  *) fail "--scenario must be one of t1..t4, v1, w1, m1..m3, r1..r5, s1..s6, l1..l5. Got: ${SCENARIO:-<none>}" ;;
esac
# Real Windows hardware model (SATA, TPM, 4 MiB OVMF): w1 and r1.
WINHW=0
[[ ${SCENARIO} =~ ^(w1|r1|s1|s2|s5)$ ]] && WINHW=1
# Replace scenarios: the partition slot that is replaced, the expected leftover
# folder actions and the systems the live probe must find.
REPL_N=""
REPL_DRIVER=""
REPL_SYSTEMS=none
case "${SCENARIO}" in
  r1) REPL_N=5; REPL_SYSTEMS=any; REPL_DRIVER="--replace-number 5 --expect-leftover Microsoft=keep --expect-leftover ubuntu=delete" ;;
  r2) REPL_N=2; REPL_DRIVER="--replace-number 2" ;;
  r3) REPL_DRIVER="--replace-number 2 --expect-reason encrypted" ;;
  r4) REPL_N=2; REPL_SYSTEMS=any; REPL_DRIVER="--replace-number 2 --expect-leftover ubuntu=keep" ;;
  r5) REPL_N=1; REPL_DRIVER="--replace-number 1" ;;
esac
# Shrink scenarios reuse the same three variables: the shrunk slot, the driver arguments
# and the systems the live probe must find. s5 kills QEMU during the copy by default.
SHRINK_SIZE="${RO_SHRINK_SIZE:-default}"
case "${SCENARIO}" in
  s1) REPL_N=3; REPL_SYSTEMS=windows; REPL_DRIVER="--shrink-number 3 --ro-size ${SHRINK_SIZE}" ;;
  s2) REPL_SYSTEMS=windows; REPL_DRIVER="--shrink-number 3 --expect-reason hibernated" ;;
  s3) REPL_N=1; REPL_DRIVER="--shrink-number 1 --ro-size ${SHRINK_SIZE}" ;;
  s4) REPL_N=1; REPL_DRIVER="--shrink-number 1 --ro-size ${RO_SHRINK_SIZE:-min}"; SHRINK_SIZE="${RO_SHRINK_SIZE:-min}" ;;
  s5) REPL_N=3; REPL_SYSTEMS=windows; REPL_DRIVER="--shrink-number 3 --ro-size ${RO_SHRINK_SIZE:-min}"; SHRINK_SIZE="${RO_SHRINK_SIZE:-min}"
    RO_KILL_COPY="${RO_KILL_COPY:-2}"; EXPECT_KILL=copy ;;
  s6) REPL_N=1; REPL_DRIVER="--shrink-number 1 --ro-size min"; SHRINK_SIZE=min; EXPECT_KILL=trap ;;
  # Linux shrink (Faz 3): l1 slot 2 is the Ubuntu root; l3/l4 are refusals and never write.
  l1) REPL_N=2; REPL_SYSTEMS=any; REPL_DRIVER="--shrink-number 2 --ro-size ${SHRINK_SIZE}" ;;
  l2) REPL_N=1; REPL_DRIVER="--shrink-number 1 --ro-size ${SHRINK_SIZE}" ;;
  l3) REPL_DRIVER="--shrink-number 1 --expect-reason cannot_shrink" ;;
  l4) REPL_DRIVER="--shrink-number 1 --expect-reason dirty" ;;
  l5) REPL_N=1; REPL_DRIVER="--shrink-number 1 --ro-size min"; SHRINK_SIZE=min; EXPECT_KILL=trap ;;
esac
[[ ! ${SCENARIO} =~ ^[sl] || ${SHRINK_SIZE} =~ ^(min|max|default|[1-9][0-9]{0,5})$ ]] ||
  fail "RO_SHRINK_SIZE must be min, max, default or whole GiB. Got: ${SHRINK_SIZE}"
UBUNTU_UUID=6d1f0a52-3b7e-4c9a-8d21-9a4c7e5b1f30
for numeric in MEMORY_MB CPU_COUNT INSTALL_TIMEOUT SESSION_WAIT; do
  [[ "${!numeric}" =~ ^[0-9]+$ ]] || fail "${numeric} must be numeric. Got: ${!numeric}"
done
[[ -n "${ISO_PATH}" ]] ||
  fail "An external Compose-produced test ISO is required. Pass --iso PATH or set RO_ASD_TEST_ISO."
[[ -f "${ISO_PATH}" && -r "${ISO_PATH}" ]] || fail "ISO not found or unreadable: ${ISO_PATH}"
ISO_PATH="$(cd "$(dirname "${ISO_PATH}")" && pwd)/$(basename "${ISO_PATH}")"
if [[ -z "${RPM_PATH}" && -f "${REPO_ROOT}/rpm-outputs/latest-rpm-path.txt" ]]; then
  RPM_PATH="$(head -n 1 "${REPO_ROOT}/rpm-outputs/latest-rpm-path.txt")"
fi
[[ -n "${RPM_PATH}" && -f "${RPM_PATH}" ]] || fail "RPM not found; build with scripts/01-build-rpm.sh or pass --rpm PATH."

for cmd in qemu-system-x86_64 python3 sfdisk truncate debugfs; do
  command -v "${cmd}" >/dev/null 2>&1 || fail "${cmd} not found."
done
[[ -r /dev/kvm && -w /dev/kvm ]] || fail "KVM is required (/dev/kvm)."
OVMF_CODE=""
if (( SECURE_BOOT )); then CODE_NAME=OVMF_CODE.secboot.fd; VARS_NAME=OVMF_VARS.secboot.fd
else CODE_NAME=OVMF_CODE.fd; VARS_NAME=OVMF_VARS.fd; fi
FW_FORMAT=raw
# Windows 11 needs the TPM support of the 4 MiB build (and keeps its variables).
if (( WINHW )); then
  FW_FORMAT=qcow2
  if (( SECURE_BOOT )); then CODE_NAME=OVMF_CODE_4M.secboot.qcow2; VARS_NAME=OVMF_VARS_4M.secboot.qcow2
  else CODE_NAME=OVMF_CODE_4M.qcow2; VARS_NAME=OVMF_VARS_4M.qcow2; fi
fi
for dir in /usr/share/edk2/ovmf /usr/share/OVMF /usr/share/edk2/ovmf/x64; do
  if [[ -f "${dir}/${CODE_NAME}" && -f "${dir}/${VARS_NAME}" ]]; then
    OVMF_CODE="${dir}/${CODE_NAME}"; OVMF_VARS="${dir}/${VARS_NAME}"; break
  fi
done
[[ -n "${OVMF_CODE}" ]] || fail "${CODE_NAME}/${VARS_NAME} not found (edk2-ovmf)."

STAMP="$(date +%Y%m%d-%H%M%S)"
RUN_REL="outputs/vm/bootmenu-${SCENARIO}${RO_RUN_TAG:+-${RO_RUN_TAG}}-${STAMP}"
RUN_DIR="${REPO_ROOT}/${RUN_REL}"
mkdir -p "${RUN_DIR}"
chmod 700 "${RUN_DIR}"
exec > >(tee -a "${RUN_DIR}/harness.log") 2>&1

HOST_MOUNT=/run/ro-host
GUEST_STAGE=/run/ro-test-stage
# AF_UNIX paths are limited to 107 bytes: stay in the run directory and use
# relative socket names.
cd "${RUN_DIR}"
QGA_SOCKET="qga.sock"
QMP_SOCKET="qmp.sock"
QGA_LOG="${RUN_DIR}/qga.log"
RESULT="${RUN_DIR}/result.txt"
VARS="${RUN_DIR}/OVMF_VARS.fd"
DISK1="${RUN_DIR}/disk1.img"
DISK2="${RUN_DIR}/disk2-windows.img"
QEMU_PID=""
FAILURES=0
# s5, s6 and l5 end a live run on purpose (QEMU killed / guest powered off): which kind.
EXPECT_KILL="${EXPECT_KILL:-}"
# s6 and l5 boot the live ISO twice; phase 2 is the reinstall.
PHASE=1

cleanup() {
  if [[ -n "${QEMU_PID}" ]] && kill -0 "${QEMU_PID}" 2>/dev/null; then
    kill "${QEMU_PID}" 2>/dev/null || true
    wait "${QEMU_PID}" 2>/dev/null || true
  fi
}
trap cleanup EXIT INT TERM

record() {
  # record PASS|FAIL|INFO text
  printf '%s %s\n' "$1" "$2" | tee -a "${RESULT}"
  [[ "$1" != FAIL ]] || FAILURES=$((FAILURES + 1))
}

part_geom() {
  # part_geom IMAGE N -> "start size" (sectors) of GPT slot N
  python3 - "$1" "$2" <<'PY'
import json, subprocess, sys
parts = json.loads(subprocess.run(['sfdisk', '-J', sys.argv[1]], capture_output=True, check=True, text=True).stdout)['partitiontable']['partitions']
hit = [p for p in parts if p['node'].endswith('img' + sys.argv[2])]
if len(hit) != 1: sys.exit(1)
print(hit[0]['start'], hit[0]['size'])
PY
}

mkfs_ext4_in() {
  # mkfs_ext4_in IMAGE N LABEL UUID DIR: an ext4 filled from DIR inside GPT slot N (no root needed).
  local img="$1" n="$2" label="$3" uuid="$4" dir="$5" start size
  read -r start size < <(part_geom "${img}" "${n}") || fail "slot ${n} not in ${img}"
  mkfs.ext4 -q -F -d "${dir}" -L "${label}" -U "${uuid}" -N 65536 \
    -E "offset=$((start * 512)),lazy_itable_init=1,lazy_journal_init=1" "${img}" "$((size * 512 / 1024))k"
}

make_fake_ubuntu() {
  # make_fake_ubuntu IMAGE N ESP with-cfg|no-cfg: ext4 with etc/os-release in slot N, and
  # EFI/ubuntu on the ESP. with-cfg is the exact stub real Ubuntu installs write (it names
  # the root file system by UUID and a hint); no-cfg is an embedded GRUB without grub.cfg.
  local img="$1" n="$2" esp="$3" cfg="$4" root="${RUN_DIR}/ubuntu-src" estart off
  mkdir -p "${root}/etc" "${root}/boot/grub"
  printf 'PRETTY_NAME="Ubuntu 24.04 LTS"\nNAME="Ubuntu"\nID=ubuntu\nVERSION_ID="24.04"\n' > "${root}/etc/os-release"
  printf 'menuentry "Ubuntu" {\n  linux /boot/vmlinuz root=UUID=%s\n}\n' "${UBUNTU_UUID}" > "${root}/boot/grub/grub.cfg"
  head -c 65536 /dev/urandom > "${root}/boot/vmlinuz"
  if [[ -n "${UBUNTU_FILLER_MIB:-}" ]]; then
    mkdir -p "${root}/var"; head -c $((UBUNTU_FILLER_MIB * 1048576)) /dev/urandom > "${root}/var/big.bin"
  fi
  mkfs_ext4_in "${img}" "${n}" ubuntu-root "${UBUNTU_UUID}" "${root}"
  read -r estart _ < <(part_geom "${img}" "${esp}")
  off="${img}@@$((estart * 512))"
  mkdir -p "${RUN_DIR}/ubuntu-esp"
  head -c 4096 /dev/urandom > "${RUN_DIR}/ubuntu-esp/shimx64.efi"
  head -c 8192 /dev/urandom > "${RUN_DIR}/ubuntu-esp/grubx64.efi"
  MTOOLS_SKIP_CHECK=1 mmd -i "${off}" ::/EFI 2>/dev/null || true
  MTOOLS_SKIP_CHECK=1 mmd -i "${off}" ::/EFI/ubuntu
  MTOOLS_SKIP_CHECK=1 mcopy -i "${off}" "${RUN_DIR}/ubuntu-esp/shimx64.efi" "${RUN_DIR}/ubuntu-esp/grubx64.efi" ::/EFI/ubuntu/
  if [[ ${cfg} == with-cfg ]]; then
    cat > "${RUN_DIR}/ubuntu-esp/grub.cfg" <<'STUB'
search.fs_uuid @UUID@ root hd0,gpt@N@
set prefix=($root)'/boot/grub'
configfile $prefix/grub.cfg
STUB
    sed -i "s/@UUID@/${UBUNTU_UUID}/; s/@N@/${n}/" "${RUN_DIR}/ubuntu-esp/grub.cfg"
    MTOOLS_SKIP_CHECK=1 mcopy -i "${off}" "${RUN_DIR}/ubuntu-esp/grub.cfg" ::/EFI/ubuntu/
  fi
}

make_linux_data_disk() {
  # make_linux_data_disk ext4|btrfs|xfs [needs_recovery]: disk 1 = one Linux data partition and nothing else
  # (no ESP, no system). Files go in through the file system's own tool (hashes in fs-files.txt); a Btrfs or
  # XFS volume is made in a scratch file and copied into slot 1. needs_recovery is set offline in the
  # copy with debugfs (the journal is never replayed by anything).
  local fs="$1" flag="${2:-}" gib="${RO_LINUX_GIB:-}" scratch="${RUN_DIR}/linux-volume.img" src="${RUN_DIR}/linux-src" start size
  [[ ${DISK_SIZE} =~ ^[0-9]+G$ ]] || fail "${SCENARIO}: --disk-size must be whole GiB (e.g. 64G). Got: ${DISK_SIZE}"
  if [[ -z "${gib}" ]]; then gib=$(( ${DISK_SIZE%G} - 4 )); [[ ${fs} != xfs ]] || gib=8; fi
  for cmd in mkfs.ext4 e2fsck debugfs mkfs.btrfs btrfs mkfs.xfs; do command -v "${cmd}" >/dev/null 2>&1 || fail "${cmd} not found (e2fsprogs, btrfs-progs, xfsprogs)."; done
  truncate -s "${DISK_SIZE}" "${DISK1}"
  printf 'label: gpt\nstart=2048, size=%sG, type=0FC63DAF-8483-4772-8E79-3D69D8477DE4, name="userdata"\n' "${gib}" |
    sfdisk --quiet --no-reread --no-tell-kernel "${DISK1}"
  mkdir -p "${src}"
  head -c $((256 * 1048576)) /dev/urandom > "${src}/big.bin"
  cp "${REPO_ROOT}/linux/ro-installer-helper" "${src}/small.txt"
  local name
  for name in big.bin small.txt; do
    printf '%s  /%s\n' "$(sha256sum < "${src}/${name}" | cut -d' ' -f1)" "${name}" >> "${RUN_DIR}/fs-files.txt"
  done
  read -r start size < <(part_geom "${DISK1}" 1) || fail "slot 1 not in ${DISK1}"
  case "${fs}" in
    ext4) mkfs_ext4_in "${DISK1}" 1 userdata "$(cat /proc/sys/kernel/random/uuid)" "${src}" ;;
    btrfs)
      truncate -s "${gib}G" "${scratch}"
      mkfs.btrfs -q -f -L userdata --rootdir "${src}" "${scratch}" >/dev/null || fail "mkfs.btrfs failed on the scratch volume." ;;
    xfs)
      truncate -s "${gib}G" "${scratch}"
      mkfs.xfs -q -f -L userdata "${scratch}" || fail "mkfs.xfs failed on the scratch volume." ;;
  esac
  if [[ -f "${scratch}" ]]; then
    dd if="${scratch}" of="${DISK1}" bs=4M oflag=seek_bytes seek=$((start * 512)) conv=notrunc,sparse status=none
    rm -f "${scratch}"
  fi
  rm -f "${src}/big.bin"
  if [[ ${flag} == needs_recovery ]]; then
    debugfs -w -R 'feature needs_recovery' "${DISK1}?offset=$((start * 512))" >/dev/null 2>&1 || fail "debugfs could not set needs_recovery."
    debugfs -R 'stats -h' "${DISK1}?offset=$((start * 512))" 2>/dev/null | grep -aq 'needs_recovery' ||
      fail "needs_recovery is not set in the copy after debugfs."
  fi
}

make_l1_disk() {
  # make_l1_disk: ESP (with EFI/ubuntu), fake Ubuntu ext4 root in slot 2 (big enough to shrink), a bystander in slot 3.
  local gib="${RO_LINUX_GIB:-58}" start size
  truncate -s "${DISK_SIZE}" "${DISK1}"
  printf 'label: gpt\nstart=2048, size=614400, type=C12A7328-F81F-11D2-BA4B-00A0C93EC93B, name="EFI system partition"\nsize=%sG, type=0FC63DAF-8483-4772-8E79-3D69D8477DE4, name="ubuntu-root"\nsize=1G, type=0FC63DAF-8483-4772-8E79-3D69D8477DE4, name="bystander"\n' "${gib}" |
    sfdisk --quiet --no-reread --no-tell-kernel "${DISK1}" || fail "the disk is too small for the ${gib} GiB Ubuntu root (use a larger --disk-size)."
  MTOOLS_SKIP_CHECK=1 mformat -i "${DISK1}@@1048576" -F -T 614400 -h 64 -s 32 -N 5A1E0003 -v OLDESP ::
  UBUNTU_FILLER_MIB=256 make_fake_ubuntu "${DISK1}" 2 1 with-cfg
  local path
  for path in etc/os-release boot/vmlinuz var/big.bin; do
    printf '%s  /%s\n' "$(sha256sum < "${RUN_DIR}/ubuntu-src/${path}" | cut -d' ' -f1)" "${path}" >> "${RUN_DIR}/fs-files.txt"
  done
  read -r start size < <(part_geom "${DISK1}" 3) || fail "slot 3 not in ${DISK1}"
  dd if=/dev/urandom of="${DISK1}" bs=1M count=64 oflag=seek_bytes seek=$((start * 512)) conv=notrunc status=none
  rm -f "${RUN_DIR}/ubuntu-src/var/big.bin"
}

keys() { python3 "${REPO_ROOT}/linux/qmp_send_keys.py" --socket "${QMP_SOCKET}" "$@"; }
qmp() {
  python3 - "${QMP_SOCKET}" "$1" <<'PY'
import json, socket, sys
with socket.socket(socket.AF_UNIX) as s:
    s.connect(sys.argv[1]); f = s.makefile('rw', buffering=1)
    f.readline(); f.write(json.dumps({'execute': 'qmp_capabilities'}) + '\n'); f.readline()
    f.write(json.dumps({'execute': sys.argv[2]}) + '\n'); print(f.readline().strip())
PY
}
qga() { python3 "${REPO_ROOT}/linux/qga_client.py" --socket "${QGA_SOCKET}" "$@"; }
guest() {
  # guest TIMEOUT SCRIPT: run a root shell script in the guest, output to qga.log
  local timeout="$1"; shift
  printf '\n### guest %s\n%s\n' "$(date '+%T')" "$1" >> "${QGA_LOG}"
  qga --timeout "${timeout}" exec /bin/sh -c "PATH=/usr/sbin:/usr/bin; export PATH; $1" >> "${QGA_LOG}" 2>&1
}

wait_serial() {
  # wait_serial LOG REGEX TIMEOUT -> 0 when seen, 1 on timeout/QEMU exit
  local log="$1" pattern="$2" timeout="$3" waited=0
  while (( waited < timeout )); do
    if [[ -f "${log}" ]] && grep -aqE "${pattern}" "${log}"; then return 0; fi
    kill -0 "${QEMU_PID}" 2>/dev/null || return 1
    sleep 1; waited=$((waited + 1))
  done
  return 1
}

wait_qemu_exit() {
  local timeout="$1" waited=0
  while kill -0 "${QEMU_PID}" 2>/dev/null; do
    (( waited < timeout )) || return 1
    sleep 1; waited=$((waited + 1))
  done
  wait "${QEMU_PID}" 2>/dev/null || true
  QEMU_PID=""
}

start_qemu() {
  # start_qemu SERIAL_LOG [extra args...]
  local serial="$1"; shift
  rm -f "${QGA_SOCKET}" "${QMP_SOCKET}"
  local machine=()
  (( ! SECURE_BOOT )) || machine=(-machine q35,smm=on
    -global driver=cfi.pflash01,property=secure,value=on -global ICH9-LPC.disable_s3=1)
  local drives=(-drive "file=${DISK1},format=raw,if=virtio,cache=unsafe")
  # Windows has no virtio driver: its disk stays on SATA, as it was installed.
  (( ! WINHW )) || drives=(-drive "file=${DISK1},format=raw,if=none,id=d1,cache=unsafe"
    -device ide-hd,drive=d1,bus=ide.0,bootindex=1)
  if [[ -d "${RUN_DIR}/tpm" ]]; then
    # A Unix socket path must stay short; the state itself stays in the run directory.
    local tpm_socket="${XDG_RUNTIME_DIR:-/tmp}/ro-tpm-$$.sock"
    rm -f "${tpm_socket}"
    swtpm socket --tpm2 --tpmstate "dir=${RUN_DIR}/tpm" --ctrl "type=unixio,path=${tpm_socket}" --terminate &
    sleep 1
    drives+=(-chardev "socket,id=tpm,path=${tpm_socket}" -tpmdev emulator,id=tpm0,chardev=tpm -device tpm-crb,tpmdev=tpm0)
  fi
  [[ ! -f "${DISK2}" ]] || drives+=(-drive "file=${DISK2},format=raw,if=virtio,cache=unsafe")
  qemu-system-x86_64 -name "ro-bootmenu-${SCENARIO}" -enable-kvm -cpu host \
    -m "${MEMORY_MB}" -smp "${CPU_COUNT}" "${machine[@]}" \
    -drive "if=pflash,format=${FW_FORMAT},readonly=on,file=${OVMF_CODE}" \
    -drive "if=pflash,format=${FW_FORMAT},file=${VARS}" \
    "${drives[@]}" \
    -fsdev "local,security_model=none,id=fsdev0,path=${REPO_ROOT}" \
    -device virtio-9p-pci,id=fs0,fsdev=fsdev0,mount_tag=hostshare \
    -net nic,model=virtio -net user -vga virtio -display none \
    -device virtio-serial-pci,id=virtio_serial0 \
    -chardev "socket,id=qga,path=${QGA_SOCKET},server=on,wait=off" \
    -device virtserialport,bus=virtio_serial0.0,nr=1,chardev=qga,name=org.qemu.guest_agent.0 \
    -serial "file:${serial}" -qmp "unix:${QMP_SOCKET},server=on,wait=off" \
    "$@" > "${serial%.log}.qemu.log" 2>&1 &
  QEMU_PID=$!
  local waited=0
  until [[ -S "${QMP_SOCKET}" ]]; do
    sleep 1; waited=$((waited + 1))
    (( waited < 30 )) || fail "QMP socket not ready."
  done
}

shot() {
  python3 - "${QMP_SOCKET}" "${RUN_DIR}/$1.png" <<'PY' >/dev/null 2>&1 || true
import json, socket, sys
with socket.socket(socket.AF_UNIX) as s:
    s.settimeout(20); s.connect(sys.argv[1]); f = s.makefile('rw', buffering=1)
    f.readline(); f.write(json.dumps({'execute': 'qmp_capabilities'}) + '\n'); f.readline()
    f.write(json.dumps({'execute': 'screendump', 'arguments': {'filename': sys.argv[2], 'format': 'png'}}) + '\n'); f.readline()
PY
}

fh_filter() {
  # The replaced slot changes on purpose: leave it out of every comparison.
  if [[ -n "${REPL_N}" ]]; then grep -v "^${REPL_N} "; else cat; fi
}

foreign_hash() {
  # foreign_hash LABEL: sha256 and GPT row of every partition that existed
  # before the install (disk 1) and of the whole second disk.
  local out="${RUN_DIR}/foreign-$1.txt"
  python3 - "${DISK1}" "${RUN_DIR}/foreign-parts.json" > "${out}" <<'PY'
import hashlib, json, os, subprocess, sys
img, keep = sys.argv[1:]
run = subprocess.run(['sfdisk', '-J', img], capture_output=True, text=True)
now = json.loads(run.stdout)['partitiontable']['partitions'] if run.returncode == 0 and run.stdout else []
if not os.path.exists(keep): json.dump(now, open(keep, 'w'))
rows = {p['node']: p for p in now}
for p in json.load(open(keep)):
    h = hashlib.sha256()
    with open(img, 'rb') as f:
        f.seek(p['start'] * 512); left = p['size'] * 512
        while left:
            b = f.read(min(left, 1 << 22)); left -= len(b); h.update(b)
    print(p['node'].rsplit('img', 1)[1], h.hexdigest(), json.dumps(rows.get(p['node']), sort_keys=True))
PY
  [[ ! -f "${DISK2}" ]] || sha256sum < "${DISK2}" >> "${out}"
  [[ "$1" == before ]] && return 0
  if [[ "$(fh_filter < "${out}" | cut -d' ' -f1,2)" == "$(fh_filter < "${RUN_DIR}/foreign-before.txt" | cut -d' ' -f1,2)" ]]; then
    record PASS "foreign $1: pre-existing partitions/disk byte-identical"
  else record INFO "foreign $1: pre-existing content DIFFERS (see foreign-*.txt)"; fi
  if [[ $1 == after-install ]]; then
    # Only an ESP that is shared may change (EFI/fedora is added there).
    if cmp -s <(fh_filter < "${out}" | grep -vi 'C12A7328-F81F-11D2-BA4B-00A0C93EC93B' | cut -d' ' -f1,2) \
              <(fh_filter < "${RUN_DIR}/foreign-before.txt" | grep -vi 'C12A7328-F81F-11D2-BA4B-00A0C93EC93B' | cut -d' ' -f1,2); then
      record PASS "foreign $1: every pre-existing partition except the ESP is byte-identical"
    else
      record FAIL "foreign $1: a pre-existing partition other than the ESP changed"
    fi
  fi
  cmp -s <(fh_filter < "${out}" | cut -d' ' -f3-) <(fh_filter < "${RUN_DIR}/foreign-before.txt" | cut -d' ' -f3-) &&
    record PASS "foreign $1: GPT rows of pre-existing partitions unchanged" ||
    record FAIL "foreign $1: GPT rows of pre-existing partitions changed"
}

guest_to() {
  # guest_to FILE TIMEOUT SCRIPT: like guest, but the output goes to FILE.
  local file="$1" timeout="$2"; shift 2
  qga --timeout "${timeout}" exec /bin/sh -c "PATH=/usr/sbin:/usr/bin; export PATH; $1" > "${file}" 2>&1
}

parse_env_values() {
  # parse_env_values FILE...: boot policy variables of grubenv text/raw blocks.
  grep -ahE '^(boot_success|boot_indeterminate|menu_auto_hide|saved_entry|kernelopts|env_block|blsdir)=' "$@" 2>/dev/null | tr -d '\0' | sort -u | tr '\n' ' '
}

boot_offset() {
  # Byte offset of the one partition named RoASD_Boot on the disk 1 image.
  python3 - "${DISK1}" <<'PY'
import json, subprocess, sys
table = json.loads(subprocess.run(['sfdisk', '-J', sys.argv[1]], capture_output=True, check=True, text=True).stdout)
parts = [p for p in table['partitiontable']['partitions'] if p.get('name') == 'RoASD_Boot']
if len(parts) == 1 and parts[0]['type'].upper() == '0FC63DAF-8483-4772-8E79-3D69D8477DE4':
    print(parts[0]['start'] * table['partitiontable'].get('sectorsize', 512))
PY
}

read_grubenv() {
  # read_grubenv LABEL: offline read of /grub2/grubenv on the ext4 /boot of
  # disk 1 (no guest, no mount). After an unclean stop the ext4 journal is not
  # replayed; GRUB rewrites the existing file blocks in place, so they are read
  # as the next boot's GRUB would read them.
  local label="$1" offset out
  out="${RUN_DIR}/grubenv-${label}.txt"
  GRUBENV_VALUES=""
  offset="$(boot_offset)"
  if [[ -z "${offset}" ]]; then
    record FAIL "grubenv ${label}: disk 1 has no single RoASD_Boot partition of type Linux filesystem"
    return 1
  fi
  debugfs -R 'cat /grub2/grubenv' "${DISK1}?offset=${offset}" > "${out}" 2>/dev/null || true
  if [[ "$(stat -c %s "${out}")" != 1024 || "$(head -n 1 "${out}")" != "# GRUB Environment Block" ]]; then
    record FAIL "grubenv ${label}: not a 1024-byte GRUB environment block on /boot (see ${out})"
    return 1
  fi
  GRUBENV_VALUES="$(parse_env_values "${out}")"
  record INFO "grubenv ${label} (file on the ext4 /boot): ${GRUBENV_VALUES}"
  check_plain_env "grubenv ${label}" "${GRUBENV_VALUES}"
}

check_plain_env() {
  # check_plain_env LABEL VALUES: nothing of a Btrfs /boot may show up.
  if [[ " $2" == *" env_block="* || " $2" == *" blsdir="* ]]; then
    record FAIL "$1: contains env_block or blsdir"
  fi
}

live_grubenv() {
  # live_grubenv LABEL: in the live guest, mount the installed /boot read-only,
  # grade the partition layout and record the grubenv file.
  local label="$1"
  local out="${RUN_DIR}/grubenv-file-${label}.txt"
  guest_to "${out}" 120 "t=/run/ro-env-probe; mkdir -p \$t
    echo '### layout'; lsblk -nrpo NAME,PARTLABEL,PARTTYPE,FSTYPE,SIZE ${LIVE_TARGET}
    boot=\$(lsblk -nrpo NAME,PARTLABEL ${LIVE_TARGET} | awk '\$2==\"RoASD_Boot\"{print \$1}')
    [ \$(printf '%s\n' \"\$boot\" | grep -c .) -eq 1 ] || exit 1
    echo '### ext4 features'; dumpe2fs -h \"\$boot\" 2>/dev/null | grep -E '^Filesystem (volume name|features):'
    mount -o ro \"\$boot\" \$t || exit 1
    echo '### stat'; stat -c '%F %s %n' \$t/grub2/grubenv
    echo '### file'; cat \$t/grub2/grubenv | tr -d '#'
    echo '### grub2-editenv list'; grub2-editenv \$t/grub2/grubenv list
    echo '### boot'; ls -la \$t \$t/loader/entries; df -k \$t
    echo '### bls'; grep -hE '^(version|linux|initrd) ' \$t/loader/entries/*.conf
    umount \$t
    root=\$(lsblk -nrpo NAME,PARTLABEL ${LIVE_TARGET} | awk '\$2==\"RoASD_Root\"{print \$1}')
    mount -o ro,subvol=root \"\$root\" \$t || exit 1
    if [ -e \$t/.autorelabel ]; then echo 'AUTORELABEL present'; else echo 'AUTORELABEL absent'; fi
    umount \$t" || { record FAIL "${label}: the installed /boot could not be read in the live guest (see ${out})"; return 1; }
  GRUBENV_FILE_VALUES="$(parse_env_values "${out}")"
  record INFO "grubenv ${label} (file, from the live guest): ${GRUBENV_FILE_VALUES}"
  record INFO "${label}: $(grep -a '^Filesystem features:' "${out}" | tr -s ' ')"
  check_plain_env "grubenv ${label} (live)" "${GRUBENV_FILE_VALUES}"
  if grep -aqE '^regular file 1024 ' "${out}"; then
    record PASS "${label}: grubenv is a regular 1024-byte file"
  else
    record FAIL "${label}: grubenv is not a regular 1024-byte file"
  fi
  local esp_row='RoASD_EFI c12a7328-f81f-11d2-ba4b-00a0c93ec93b vfat 512M'
  # m2/m3 use an existing ESP, which keeps its own name and size.
  [[ ! ${SCENARIO} =~ ^m[23]$ ]] || esp_row="[^ ]+ c12a7328-f81f-11d2-ba4b-00a0c93ec93b vfat ${RO_ESP_MIB:-[0-9]+}M"
  # The replace scenarios reuse the disk's ESP (any size) except r5, which gets a new one.
  [[ ! ${SCENARIO} =~ ^(r[124]|s[15]|l1)$ ]] || esp_row="[^ ]+ c12a7328-f81f-11d2-ba4b-00a0c93ec93b vfat [0-9.]+[MG]"
  if grep -aqE " ${esp_row}\$" "${out}" &&
      grep -aqE ' RoASD_Boot 0fc63daf-8483-4772-8e79-3d69d8477de4 ext4 2G$' "${out}" &&
      grep -aqE ' RoASD_Root 0fc63daf-8483-4772-8e79-3d69d8477de4 btrfs ' "${out}"; then
    record PASS "${label}: ESP 512 MiB vfat, /boot 2 GiB ext4 and Btrfs root present"
  else
    record FAIL "${label}: partition layout differs from ESP / ext4 /boot / Btrfs root (see ${out})"
  fi
  if grep -aqx 'AUTORELABEL absent' "${out}"; then
    record PASS "${label}: labels were written during the install (no /.autorelabel)"
  else
    record FAIL "${label}: /.autorelabel is left; the first boot would restart itself"
  fi
  if grep -aE '^(linux|initrd) ' "${out}" | tr ' ' '\n' | grep -aqE '^/(boot|root)(/|$)'; then
    record FAIL "${label}: a BLS entry names a path below /boot or /root"
  elif grep -aqE '^linux /vmlinuz-' "${out}" && grep -aqE '^initrd /initramfs-' "${out}"; then
    record PASS "${label}: BLS entries use paths relative to /boot"
  else
    record FAIL "${label}: no BLS entry with /vmlinuz- and /initramfs- paths"
  fi
}

grubenv_has() { [[ " ${GRUBENV_VALUES} " == *" $1 "* ]]; }
live_has() { [[ " ${GRUBENV_FILE_VALUES} " == *" $1 "* ]]; }

esp_manifest() {
  # esp_manifest before|after: sha256 of every file on the disk's ESP (live guest).
  guest_to "${RUN_DIR}/esp-$1.txt" 120 "t=/run/ro-esp-probe; mkdir -p \$t
    esp=\$(lsblk -nrpo NAME,PARTTYPE ${LIVE_TARGET} | awk 'tolower(\$2)==\"c12a7328-f81f-11d2-ba4b-00a0c93ec93b\"{print \$1}')
    [ \$(printf '%s\n' \"\$esp\" | grep -c .) -le 1 ] || exit 1
    if [ -z \"\$esp\" ]; then echo NOESP; exit 0; fi
    mount -o ro \"\$esp\" \$t || exit 1
    (cd \$t && find . -type f -print0 | sort -z | xargs -0 -r sha256sum)
    umount \$t"
}

check_esp_manifest() {
  # Only EFI/fedora may be added or changed; r1 also loses EFI/ubuntu, nothing else moves.
  local line verdict
  verdict="$(python3 - "${RUN_DIR}/esp-before.txt" "${RUN_DIR}/esp-after.txt" "${SCENARIO}" <<'PY'
import re, sys
def load(path):
    lines = open(path, errors='replace').read().splitlines()
    if lines == ['NOESP']: return None
    rows = {}
    for line in lines:
        m = re.fullmatch(r'([0-9a-f]{64})  (\./.*)', line)
        if not m: continue
        rows[m.group(2)] = m.group(1)
    return rows
before, after, scen = load(sys.argv[1]), load(sys.argv[2]), sys.argv[3]
if after is None:
    print('FAIL ESP listing unreadable or no ESP after the install (esp-*.txt)'); sys.exit()
new = lambda n: n.lower().startswith('./efi/fedora/')
# A new ESP also gets what the shim/grub2 packages ship next to EFI/fedora:
# the removable-media fallback EFI/BOOT and grub2-efi's Mac stubs.
ours = lambda n: new(n) or n.lower().startswith(('./efi/boot/', './system/library/coreservices/')) or n.lower() == './mach_kernel'
if not any(new(n) for n in after): print('FAIL no EFI/fedora file on the ESP after the install')
else: print('PASS ESP: EFI/fedora is on the ESP')
if before is None:
    bad = sorted(n for n in after if not ours(n))
    print('PASS ESP: the new ESP only holds Ro-ASD files' if not bad else 'FAIL ESP: new ESP holds unexpected files: ' + ' '.join(bad[:6])); sys.exit()
changed = sorted(n for n in after if before.get(n) != after[n] and not new(n))
removed = sorted(n for n in before if n not in after)
want = sorted(n for n in before if n.lower().startswith('./efi/ubuntu/')) if scen == 'r1' else []
print('PASS ESP: every file outside EFI/fedora is byte-identical (%d files)' % sum(1 for n in before if n in after and not new(n))
      if not changed else 'FAIL ESP: changed or added outside EFI/fedora: ' + ' '.join(changed[:6]))
if scen == 'r1':
    print('PASS ESP: EFI/ubuntu (%d files) is gone and nothing else was removed' % len(want) if removed == want and want
          else 'FAIL ESP: removed files %s, expected exactly EFI/ubuntu %s' % (removed[:6], want[:6]))
else:
    print('PASS ESP: no file was removed' if not removed else 'FAIL ESP: files removed: ' + ' '.join(removed[:6]))
PY
)" || { record FAIL "${SCENARIO}: the ESP comparison could not run (esp-before.txt / esp-after.txt missing or unreadable)"; return 0; }
  while IFS= read -r line; do
    case "${line}" in
      PASS*) record PASS "${line#PASS }" ;;
      *) record FAIL "${line#FAIL }" ;;
    esac
  done <<< "${verdict}"
}

nvram_probe() { guest_to "${RUN_DIR}/nvram-$1.txt" 60 "efibootmgr -v"; }

check_nvram() {
  local after="${RUN_DIR}/nvram-after.txt" before="${RUN_DIR}/nvram-before.txt"
  if grep -aqiE '^Boot[0-9A-F]{4}\*? +ubuntu' "${after}"; then
    record FAIL "r1: the Ubuntu NVRAM entry is still there after the install (nvram-after.txt)"
  else
    record PASS "r1: the Ubuntu NVRAM entry was removed"
  fi
  if grep -aqE '^Boot[0-9A-F]{4}\*? +Ro-ASD' "${after}"; then
    record PASS "r1: the Ro-ASD NVRAM entry exists"
  else
    record FAIL "r1: no Ro-ASD NVRAM entry after the install (nvram-after.txt)"
  fi
  # A fresh variable store (Secure Boot off) has no Windows entry to keep.
  if grep -aq 'Windows Boot Manager' "${before}"; then
    grep -aq 'Windows Boot Manager' "${after}" && record PASS "r1: the Windows Boot Manager NVRAM entry remains" ||
      record FAIL "r1: the Windows Boot Manager NVRAM entry is gone"
  else
    record INFO "r1: the variable store had no Windows Boot Manager entry to keep"
  fi
}

check_replace_install_log() {
  # The driver's own plan line: what the helper intended for the leftovers and the layout.
  if grep -aq 'RO_DRIVER REPLACE_PLAN' "${RUN_DIR}/driver-qga.log"; then record PASS "${SCENARIO}: the helper's replace plan was validated"
  else record FAIL "${SCENARIO}: no REPLACE_PLAN line in the driver log"; fi
}

check_replace_range() {
  # Offline, on the disk image: the new partitions lie inside the replaced range, in order.
  local line verdict
  verdict="$(python3 - "${DISK1}" "${RUN_DIR}/foreign-parts.json" "${REPL_N}" "${SCENARIO}" <<'PY'
import json, subprocess, sys
img, keep, n = sys.argv[1], sys.argv[2], sys.argv[3]
now = json.loads(subprocess.run(['sfdisk', '-J', img], capture_output=True, text=True).stdout)['partitiontable']['partitions']
old = json.load(open(keep))
repl = [p for p in old if p['node'].endswith('img' + n)]
if len(repl) != 1: print('FAIL replaced partition %s not in the saved table' % n); sys.exit()
lo, hi = repl[0]['start'], repl[0]['start'] + repl[0]['size']
by = {p.get('name'): p for p in now}
boot, root, esp = by.get('RoASD_Boot'), by.get('RoASD_Root'), by.get('RoASD_EFI')
if not boot or not root: print('FAIL RoASD_Boot / RoASD_Root missing'); sys.exit()
new = [p for p in (esp, boot, root) if p]
print('PASS new partitions lie inside the replaced range' if all(lo <= p['start'] and p['start'] + p['size'] <= hi for p in new)
      else 'FAIL a new partition lies outside the replaced range')
print('PASS root keeps the replaced slot' if root['node'].endswith('img' + n) else 'FAIL root is not on slot %s' % n)
order = [p['start'] for p in new]
print('PASS order inside the range is ESP, boot, root' if order == sorted(order) and len(set(order)) == len(order)
      else 'FAIL order inside the range is wrong')
want = len(old) + (2 if esp else 1)
print('PASS partition count %d -> %d' % (len(old), len(now)) if len(now) == want
      else 'FAIL partition count %d -> %d (expected %d)' % (len(old), len(now), want))
if (sys.argv[4] == 'r5') != bool(esp):
    print('FAIL a new RoASD_EFI exists only when the disk had no ESP (r5)')
PY
)" || { record FAIL "${SCENARIO}: the range check could not run (see ${RUN_DIR}/foreign-parts.json)"; return 0; }
  while IFS= read -r line; do
    case "${line}" in PASS*) record PASS "${line#PASS }" ;; *) record FAIL "${line#FAIL }" ;; esac
  done <<< "${verdict}"
}

make_ntfs_data_disk() {
  # make_ntfs_data_disk: disk 1 = one NTFS data partition and nothing else (no ESP, no system).
  # The volume is made in a scratch file (mkntfs cannot work at an offset), gets a few files
  # through ntfscp (their hashes are kept in ntfs-files.txt) and is copied into slot 1.
  local gib="${RO_NTFS_GIB:-}" scratch="${RUN_DIR}/ntfs-volume.img" src="${RUN_DIR}/ntfs-src"
  [[ ${DISK_SIZE} =~ ^[0-9]+G$ ]] || fail "${SCENARIO}: --disk-size must be whole GiB (e.g. 64G). Got: ${DISK_SIZE}"
  [[ -n "${gib}" ]] || gib=$(( ${DISK_SIZE%G} - 4 ))
  for cmd in mkntfs ntfscp ntfscat; do command -v "${cmd}" >/dev/null 2>&1 || fail "${cmd} not found (ntfsprogs)."; done
  truncate -s "${DISK_SIZE}" "${DISK1}"
  printf 'label: gpt\nstart=2048, size=%sG, type=EBD0A0A2-B9E5-4433-87C0-68B6B72699C7, name="Basic data partition"\n' "${gib}" |
    sfdisk --quiet --no-reread --no-tell-kernel "${DISK1}"
  mkdir -p "${src}"
  head -c $((300 * 1024 * 1024)) /dev/urandom > "${src}/big.bin"
  cp "${REPO_ROOT}/linux/ro-installer-helper" "${src}/small.txt"
  truncate -s "${gib}G" "${scratch}"
  mkntfs -F -Q -q -L datavol "${scratch}" >/dev/null 2>&1 || fail "mkntfs failed on the scratch volume."
  local name
  for name in big.bin small.txt; do
    ntfscp "${scratch}" "${src}/${name}" "/${name}" >/dev/null 2>&1 || fail "ntfscp could not write ${name}."
    printf '%s  /%s\n' "$(sha256sum < "${src}/${name}" | cut -d' ' -f1)" "${name}" >> "${RUN_DIR}/ntfs-files.txt"
  done
  dd if="${scratch}" of="${DISK1}" bs=4M oflag=seek_bytes seek=1048576 conv=notrunc,sparse status=none
  rm -f "${scratch}" "${src}/big.bin"
}

patch_hiberfil() {
  # patch_hiberfil IMAGE N: put a hiberfil.sys with an active header (HIBR page) into the NTFS in slot N.
  # The volume goes out into a scratch file, ntfscp writes the file, the slot is cleared and written back.
  local img="$1" n="$2" scratch="${RUN_DIR}/c-volume.img" start size
  for cmd in ntfscp fallocate; do command -v "${cmd}" >/dev/null 2>&1 || fail "${cmd} not found."; done
  read -r start size < <(part_geom "${img}" "${n}") || fail "slot ${n} not in ${img}"
  python3 -c "import sys; sys.stdout.buffer.write(b'HIBR' + bytes(1048572))" > "${RUN_DIR}/hiberfil.bin"
  dd if="${img}" of="${scratch}" bs=4M iflag=skip_bytes,count_bytes skip=$((start * 512)) count=$((size * 512)) conv=sparse status=none
  ntfscp "${scratch}" "${RUN_DIR}/hiberfil.bin" /hiberfil.sys >/dev/null 2>&1 || fail "ntfscp could not write hiberfil.sys (is C: clean? prepare it with scripts/qemu-prepare-windows.sh)."
  fallocate --punch-hole --offset $((start * 512)) --length $((size * 512)) "${img}"
  dd if="${scratch}" of="${img}" bs=4M oflag=seek_bytes seek=$((start * 512)) conv=notrunc,sparse status=none
  rm -f "${scratch}" "${RUN_DIR}/hiberfil.bin"
}

check_windows_c_size() {
  # check_windows_c_size IMAGE N: the shrink scenarios need room for Ro-ASD next to what Windows keeps.
  local img="$1" n="$2" start size
  read -r start size < <(part_geom "${img}" "${n}") || fail "slot ${n} not in ${img}"
  (( size * 512 >= 80 * 1024 ** 3 )) ||
    fail "${SCENARIO}: C: (slot ${n}) is $((size * 512 / 1073741824)) GiB; prepare the disk first: scripts/qemu-prepare-windows.sh prepare outputs/vm/win OUTDIR"
}

check_shrink_install_log() {
  # The driver's own plan line: what the helper intended for the shrunk partition and the layout.
  if grep -aq 'RO_DRIVER SHRINK_PLAN' "${RUN_DIR}/driver-qga.log"; then record PASS "${SCENARIO}: the helper's shrink plan was validated"
  else record FAIL "${SCENARIO}: no SHRINK_PLAN line in the driver log"; fi
}

save_driver_serial() {
  # save_driver_serial LABEL: the driver's lines as the serial console saw them (a killed run has no QGA output).
  grep -ao 'RO_DRIVER .*' "${RUN_DIR}/serial-live.log" 2>/dev/null | tr -d '\r' > "${RUN_DIR}/driver-serial-$1.log" || true
}

check_shrink_table() {
  # check_shrink_table done|interrupted: offline, on the disk image, against the driver's SHRINK_PLAN line.
  # done: N ends where planned, its file system (NTFS, ext4, Btrfs) has the planned size, the new partitions lie in the
  # freed tail in order; interrupted (s6/l5 after the resize): the table still has the old end while the
  # volume is already the planned size. Either way N keeps start/type/GUID/name/attributes and
  # every other partition row is unchanged.
  local mode="$1" line verdict
  verdict="$(python3 - "${mode}" "${DISK1}" "${RUN_DIR}/foreign-parts.json" "${REPL_N}" "${SCENARIO}" "${SHRINK_SIZE}" "${RUN_DIR}" <<'PY'
import glob, json, os, re, subprocess, sys
mode, img, keep, n, scen, choice, run = sys.argv[1:]
MIB, GIB = 1 << 20, 1 << 30
rows = lambda raw: {p['node'].rsplit('img', 1)[1]: p for p in json.loads(raw)['partitiontable']['partitions']} if raw else {}
now = rows(subprocess.run(['sfdisk', '-J', img], capture_output=True, text=True).stdout)
old = {p['node'].rsplit('img', 1)[1]: p for p in json.load(open(keep))}
plan = None
for path in sorted(glob.glob(os.path.join(run, 'driver-serial-*.log'))) + [os.path.join(run, 'driver-qga.log')]:
    if os.path.exists(path):
        for line in open(path, errors='replace'):
            m = re.search(r'SHRINK_PLAN (\{.*\})\s*$', line)
            if m:
                try: plan = json.loads(m.group(1))
                except ValueError: pass
if plan is None or n not in old or n not in now:
    print('FAIL no SHRINK_PLAN line or slot %s missing (driver-*.log, foreign-parts.json)' % n); sys.exit()
sh, row = plan['shrunk'], plan['row']
out = lambda ok, msg: print(('PASS ' if ok else 'FAIL ') + msg)
o, w = old[n], now[n]
out(w['start'] == o['start'] == sh['startSector'], 'slot %s keeps its start sector' % n)
out(all(w.get(k) == o.get(k) for k in ('type', 'uuid', 'name', 'attrs')), 'slot %s keeps type, GUID, name and attributes' % n)
want_end = sh['newEndSector'] if mode == 'done' else sh['oldEndSector']
out(w['start'] + w['size'] - 1 == want_end,
    'slot %s ends at %d (%s)' % (n, want_end, 'the planned new end' if mode == 'done' else 'still the old end'))
# The file system's own volume size, read from its on-disk header at the partition start:
# NTFS boot sector (ends with its backup sector), ext4 superblock (blocks x block size; the rounding unit is
# one block group), Btrfs superblock (total_bytes; the unit is the sectorsize).
fs = sh.get('fileSystem')
want_fs = {'l1': 'ext4', 'l2': 'btrfs', 'l5': 'ext4'}.get(scen, 'ntfs')
out(fs == want_fs, 'the plan names the file system %s (got %s)' % (want_fs, fs))
u = lambda b, o, n: int.from_bytes(b[o:o + n], 'little')
found = None
with open(img, 'rb') as f:
    base = w['start'] * 512
    if fs == 'ntfs':
        f.seek(base); b = f.read(512)
        if b[3:11] == b'NTFS    ':
            sector, cluster = u(b, 11, 2), u(b, 11, 2) * b[13]
            found = ((u(b, 0x28, 8) + 1) * sector, lambda t: ((t - sector) // cluster) * cluster + sector)
    elif fs == 'ext4':
        f.seek(base + 1024); b = f.read(1024)
        if b[56:58] == b'\x53\xef':
            bs = 1024 << u(b, 24, 4); group = u(b, 32, 4) * bs
            blocks = u(b, 4, 4) | ((u(b, 0x150, 4) << 32) if u(b, 0x60, 4) & 0x80 else 0)
            found = (blocks * bs, lambda t: (t // group) * group)
    elif fs == 'btrfs':
        f.seek(base + 65536); b = f.read(4096)
        if b[0x40:0x48] == b'_BHRfS_M':
            sectorsize = u(b, 0x90, 4)
            found = (u(b, 0x70, 8), lambda t: (t // sectorsize) * sectorsize)
if found is None:
    print('FAIL slot %s has no %s superblock' % (n, fs)); sys.exit()
volume, rounded = found
open(os.path.join(run, 'shrink-fs.txt'), 'w').write('%s\n' % fs)
if mode == 'done' and sh['resume']:
    try: expect = int(open(os.path.join(run, 'shrink-volume-interrupted.txt')).read())
    except (OSError, ValueError): expect = None
else:
    expect = rounded(sh['targetBytes'])
if expect is None: print('FAIL no volume size recorded from the interrupted run')
else: out(volume == expect, '%s volume is %d bytes (expected %d)' % (fs, volume, expect))
out(volume <= w['size'] * 512, 'the %s volume fits its partition' % fs)
open(os.path.join(run, 'shrink-volume-%s.txt' % mode), 'w').write('%d\n' % volume)
others = lambda t: {k: {x: y for x, y in v.items() if x != 'node'} for k, v in t.items() if k != n and not v.get('name', '').startswith('RoASD_')}
out(others(old) == others(now), 'every other pre-existing partition row is unchanged')
new = {k: v for k, v in now.items() if v.get('name', '').startswith('RoASD_')}
if mode == 'interrupted':
    out(not new and len(now) == len(old), 'no Ro-ASD partition exists yet (the table write did not happen)')
    sys.exit()
by = {v['name']: v for v in new.values()}
had_esp = any(v['type'].upper() == 'C12A7328-F81F-11D2-BA4B-00A0C93EC93B' for v in old.values())
need = ('RoASD_Boot', 'RoASD_Root') + (() if had_esp else ('RoASD_EFI',))
out(sorted(by) == sorted(need) and len(now) == len(old) + len(need), 'the new partitions are %s (a new ESP only when the disk had none)' % ', '.join(sorted(need)))
if sorted(by) == sorted(need):
    order = [by[k] for k in ('RoASD_EFI', 'RoASD_Boot', 'RoASD_Root') if k in by]
    lo, hi = sh['newEndSector'] + 1, sh['oldEndSector']
    out(all(lo <= p['start'] and p['start'] + p['size'] - 1 <= hi for p in order), 'the new partitions lie inside the freed tail')
    out([p['start'] for p in order] == sorted(p['start'] for p in order), 'order in the tail is ESP, boot, root')
    out(all(p['start'] % 2048 == 0 and p['size'] % 2048 == 0 for p in order), 'the new partitions are 1 MiB aligned')
    out(by['RoASD_Boot']['size'] * 512 == 2 * GIB and by['RoASD_Root']['size'] * 512 >= 40 * GIB, 'boot is 2 GiB, root at least 40 GiB')
    if 'RoASD_EFI' in by: out(by['RoASD_EFI']['size'] * 512 == 512 * MIB, 'the new ESP is 512 MiB')
if scen in ('s6', 'l5'): out(sh['resume'] is True, '%s: the second plan is a resume of the interrupted shrink' % scen)
elif sh['resume']: out(False, '%s: the plan is a resume although nothing was interrupted' % scen)
if not sh['resume']:
    tail = row['sizeBytes'] - sh['targetBytes']
    if choice == 'min': out(row['roMinBytes'] <= tail < row['roMinBytes'] + MIB, 'slider minimum: freed %d bytes, minimum %d' % (tail, row['roMinBytes']))
    elif choice == 'max': out(sh['targetBytes'] == row['keepFloorBytes'], 'slider maximum: C: keeps exactly its keep floor (%d bytes)' % row['keepFloorBytes'])
    elif choice == 'default': out(tail >= row['roDefaultBytes'], 'default share: freed %d bytes, default %d' % (tail, row['roDefaultBytes']))
out(sh['targetBytes'] >= row['keepFloorBytes'] or sh['resume'], 'C: keeps at least its keep floor')
PY
)" || { record FAIL "${SCENARIO}: the shrink table check could not run"; return 0; }
  while IFS= read -r line; do
    case "${line}" in PASS*) record PASS "${line#PASS }" ;; *) record FAIL "${line#FAIL }" ;; esac
  done <<< "${verdict}"
}

check_ntfs_data() {
  # check_ntfs_data: the files written into the data volume are still readable and equal after the shrink
  # (the volume goes out into a scratch file at its new size; no root, no mount).
  local scratch="${RUN_DIR}/ntfs-after.img" start size volume line hash name
  read -r start size < <(part_geom "${DISK1}" 1) || { record FAIL "${SCENARIO}: slot 1 missing"; return 0; }
  volume="$(head -n 1 "${RUN_DIR}/shrink-volume-done.txt" 2>/dev/null || true)"
  [[ ${volume} =~ ^[0-9]+$ ]] || { record FAIL "${SCENARIO}: no NTFS volume size recorded"; return 0; }
  dd if="${DISK1}" of="${scratch}" bs=4M iflag=skip_bytes,count_bytes skip=$((start * 512)) count="${volume}" conv=sparse status=none
  while read -r hash name; do
    if [[ "$(ntfscat -f "${scratch}" "${name}" 2>/dev/null | sha256sum | cut -d' ' -f1)" == "${hash}" ]]; then
      record PASS "${SCENARIO}: ${name} is unchanged inside the shrunk NTFS volume"
    else record FAIL "${SCENARIO}: ${name} differs or is unreadable after the shrink"; fi
  done < "${RUN_DIR}/ntfs-files.txt"
  line="$(ntfsfix -n "${scratch}" 2>&1 | tr '\n' ' ' | cut -c1-300 || true)"
  record INFO "${SCENARIO}: ntfsfix -n on the shrunk volume: ${line}"
  rm -f "${scratch}"
}

check_linux_fs() {
  # check_linux_fs done|interrupted|final: the shrunk ext4 / Btrfs with the host's own tools, on the image FILE only
  # (ext4 through debugfs/e2fsck at an offset, Btrfs from a scratch copy of the volume; no root, no mount, no
  # block device): the real tools agree with the planned size, the file system is clean and its files unchanged.
  local mode="$1" volume fs start size off out rc scratch line hash name vfile
  vfile="${RUN_DIR}/shrink-volume-$([[ ${mode} == interrupted ]] && echo interrupted || echo done).txt"
  volume="$(head -n 1 "${vfile}" 2>/dev/null || true)"
  fs="$(head -n 1 "${RUN_DIR}/shrink-fs.txt" 2>/dev/null || true)"
  [[ ${volume} =~ ^[0-9]+$ && ${fs} =~ ^(ext4|btrfs)$ ]] || { record FAIL "${SCENARIO}: no recorded volume size or file system for the ${mode} check (shrink-volume-*.txt, shrink-fs.txt)"; return 0; }
  read -r start size < <(part_geom "${DISK1}" "${REPL_N}") || { record FAIL "${SCENARIO}: slot ${REPL_N} missing"; return 0; }
  off=$((start * 512))
  out="${RUN_DIR}/fscheck-${mode}.txt"
  if [[ ${fs} == ext4 ]]; then
    rc=0; e2fsck -fn "${DISK1}?offset=${off}" > "${out}" 2>&1 || rc=$?
    if (( rc == 0 )) && grep -aq 'Pass 5' "${out}"; then record PASS "${SCENARIO} ${mode}: e2fsck -fn is clean on the shrunk ext4"
    else record FAIL "${SCENARIO} ${mode}: e2fsck -fn exit ${rc} (see fscheck-${mode}.txt)"; fi
    debugfs -R 'stats -h' "${DISK1}?offset=${off}" > "${RUN_DIR}/fsstats-${mode}.txt" 2>&1 || true
    local blocks bsize
    blocks="$(sed -n 's/^Block count: *//p' "${RUN_DIR}/fsstats-${mode}.txt")"
    bsize="$(sed -n 's/^Block size: *//p' "${RUN_DIR}/fsstats-${mode}.txt")"
    if [[ ${blocks} =~ ^[0-9]+$ && ${bsize} =~ ^[0-9]+$ ]] && (( blocks * bsize == volume )); then
      record PASS "${SCENARIO} ${mode}: debugfs reports ${blocks} blocks of ${bsize} = the planned ${volume} bytes"
    else record FAIL "${SCENARIO} ${mode}: debugfs block count ${blocks:-?} x ${bsize:-?} is not the planned ${volume} bytes (fsstats-${mode}.txt)"; fi
    if ! grep -aq '^Filesystem features:' "${RUN_DIR}/fsstats-${mode}.txt"; then
      record FAIL "${SCENARIO} ${mode}: no feature line from debugfs (fsstats-${mode}.txt)"
    elif grep -a '^Filesystem features:' "${RUN_DIR}/fsstats-${mode}.txt" | grep -aq needs_recovery; then
      record FAIL "${SCENARIO} ${mode}: needs_recovery is set on the shrunk ext4"
    else record PASS "${SCENARIO} ${mode}: no needs_recovery on the shrunk ext4"; fi
    while read -r hash name; do
      if [[ "$(debugfs -R "cat ${name}" "${DISK1}?offset=${off}" 2>/dev/null | sha256sum | cut -d' ' -f1)" == "${hash}" ]]; then
        record PASS "${SCENARIO} ${mode}: ${name} is unchanged inside the shrunk ext4"
      else record FAIL "${SCENARIO} ${mode}: ${name} differs or is unreadable after the shrink"; fi
    done < "${RUN_DIR}/fs-files.txt"
    return 0
  fi
  scratch="${RUN_DIR}/btrfs-after.img"
  dd if="${DISK1}" of="${scratch}" bs=4M iflag=skip_bytes,count_bytes skip="${off}" count="${volume}" conv=sparse status=none ||
    { record FAIL "${SCENARIO} ${mode}: the volume could not be copied out of the image"; return 0; }
  rc=0; btrfs check --readonly "${scratch}" > "${out}" 2>&1 || rc=$?
  if (( rc == 0 )); then record PASS "${SCENARIO} ${mode}: btrfs check --readonly is clean on the shrunk volume"
  else record FAIL "${SCENARIO} ${mode}: btrfs check --readonly exit ${rc} (see fscheck-${mode}.txt)"; fi
  line="$(btrfs inspect-internal dump-super "${scratch}" 2>/dev/null | awk '$1=="total_bytes"{print $2}')"
  if [[ ${line} == "${volume}" ]]; then record PASS "${SCENARIO} ${mode}: dump-super total_bytes is the planned ${volume}"
  else record FAIL "${SCENARIO} ${mode}: dump-super total_bytes ${line:-?} is not the planned ${volume}"; fi
  rm -rf "${RUN_DIR}/btrfs-restore"; mkdir -p "${RUN_DIR}/btrfs-restore"
  btrfs restore "${scratch}" "${RUN_DIR}/btrfs-restore" >> "${out}" 2>&1 || true
  while read -r hash name; do
    if [[ -f "${RUN_DIR}/btrfs-restore${name}" && "$(sha256sum < "${RUN_DIR}/btrfs-restore${name}" | cut -d' ' -f1)" == "${hash}" ]]; then
      record PASS "${SCENARIO} ${mode}: ${name} is unchanged inside the shrunk Btrfs"
    else record FAIL "${SCENARIO} ${mode}: ${name} differs or is missing after the shrink (btrfs restore)"; fi
  done < "${RUN_DIR}/fs-files.txt"
  rm -rf "${scratch}" "${RUN_DIR}/btrfs-restore"
}

check_refusal_log() {
  # check_refusal_log: a refusal scenario proves nothing without the driver's own DESCRIBE_OK line for the expected reason.
  local reason
  reason="$(sed -n 's/.*--expect-reason \([a-z_]*\).*/\1/p' <<< "${REPL_DRIVER}")"
  if [[ -n "${reason}" ]] && grep -aqE "RO_DRIVER DESCRIBE_OK number=[0-9]+ reason=${reason}[[:space:]]*\$" "${RUN_DIR}/driver-qga.log"; then
    record PASS "${SCENARIO}: the helper refused the partition with reason ${reason} and validation refused it too"
  else record FAIL "${SCENARIO}: no DESCRIBE_OK line with reason ${reason:-?} in the driver log (driver-qga.log)"; fi
}

boot_live_and_install() {
  local serial="${RUN_DIR}/serial-live.log"
  info "Booting live ISO (SELinux permissive for the confined guest agent)."
  local live=(-cdrom "${ISO_PATH}" -boot once=d)
  [[ ${SCENARIO} != v1 ]] || LIVE_TARGET=/dev/vdb
  if (( WINHW )); then
    LIVE_TARGET=/dev/sda
    # The Windows variable store boots Windows first: the CD needs its own bootindex.
    live=(-drive "file=${ISO_PATH},media=cdrom,if=none,id=cd,readonly=on" -device ide-cd,drive=cd,bus=ide.1,bootindex=0)
  fi
  [[ ${SCENARIO} != v1 ]] || live=(-drive "file=${ISO_PATH},format=raw,if=none,id=live,readonly=on"
    -device virtio-blk-pci,drive=live,bootindex=0)
  start_qemu "${serial}" "${live[@]}"
  wait_serial "${serial}" 'Start (Ro-ASD|Fedora)' 90 || fail "Live GRUB menu not seen on serial."
  sleep 2
  # Boot the default live entry from the GRUB prompt with enforcing=0: the
  # Fedora qemu-ga SELinux domain cannot run mount/rpm/the helper otherwise.
  keys --combo c; sleep 1
  keys --text 'linux ($root)/boot/x86_64/loader/linux quiet root=live:CDLABEL=Fedora_Linux rd.live.image enforcing=0' --enter; sleep 1
  keys --text 'initrd ($root)/boot/x86_64/loader/initrd' --enter; sleep 1
  keys --text 'boot' --enter
  qga --timeout 420 ready >> "${QGA_LOG}" 2>&1 || fail "Live guest agent not ready."
  cp -f "${RPM_PATH}" "${RUN_DIR}/ro-installer.rpm"
  mkdir -p "${RUN_DIR}/extra-rpms"
  local extra
  for extra in "${EXTRA_RPMS[@]}"; do cp -f "${extra}" "${RUN_DIR}/extra-rpms/"; done
  local mode=full disk=${LIVE_TARGET} expect=none
  case "${SCENARIO}" in
    t2) expect=windows ;;
    t3|w1) mode=free-space; expect=windows ;;
    v1) mode='full --allow-unreadable' ;;
    m1) mode=manual ;;
    m3) mode='manual --existing-esp 1 --format-esp' ;;
    m2) mode='manual --existing-esp 1'; expect=windows ;;
    r?) mode="replace ${REPL_DRIVER}"; expect=${REPL_SYSTEMS} ;;
    [sl]?) mode="shrink ${REPL_DRIVER}"; expect=${REPL_SYSTEMS}
      # The second live boot of s6 and l5 must find the interrupted shrink and resume it.
      [[ ! ${SCENARIO} =~ ^(s6|l5)$ || ${PHASE} != 2 ]] || mode="${mode} --expect-state resumable" ;;
  esac
  # The helper refuses to run while any mount with unknown backing storage
  # (the 9p share) exists, so stage everything in tmpfs and unmount first.
  guest 300 "mkdir -p ${HOST_MOUNT} ${GUEST_STAGE} && mount -t 9p -o trans=virtio hostshare ${HOST_MOUNT} &&
    cp ${HOST_MOUNT}/${RUN_REL}/ro-installer.rpm ${HOST_MOUNT}/scripts/qemu-helper-driver.py ${GUEST_STAGE}/ &&
    mkdir -p ${GUEST_STAGE}/extra && cp -r ${HOST_MOUNT}/${RUN_REL}/extra-rpms/. ${GUEST_STAGE}/extra/ &&
    umount ${HOST_MOUNT} &&
    for pkg in ${GUEST_STAGE}/extra/*.rpm; do
      [ -f \"\$pkg\" ] || continue
      echo RO_EXTRA_RPM_CHECK; if rpm -K \"\$pkg\"; then rpm -Uvh \"\$pkg\" || exit 1;
      else echo RO_EXTRA_RPM_UNVERIFIED; rpm -Uvh --nosignature \"\$pkg\" || exit 1; fi
    done &&
    # The live session may still hold the RPM lock (PackageKit) for a while.
    for try in 1 2 3 4 5 6 7 8 9 10; do rpm -Uvh --force --nodeps ${GUEST_STAGE}/ro-installer.rpm && break; sleep 6; done &&
    rpm -q ro-installer >/dev/null &&
    rpm -q ro-installer && ls -l /usr/libexec/ro-installer-helper /usr/libexec/ro_installer_systems.py &&
    getenforce && lsblk -o NAME,SIZE,TYPE,PTTYPE,PARTTYPE" || fail "RPM install into the live overlay failed (see ${QGA_LOG})."
  # Evidence for cleanup problems: the installer works in a private mount
  # namespace, so a watcher snapshots its /mnt mounts whenever they change.
  qga --timeout 30 submit /bin/sh -c "cat > ${GUEST_STAGE}/mount-watch.sh <<'WATCH'
last=
while :; do
  for pid in \$(pgrep -f 'ro-installer-(session|helper)|ro-installer-engine|ro_installer' 2>/dev/null); do
    [ -r /proc/\$pid/mountinfo ] || continue
    cur=\$(grep -E ' /mnt( |/)' /proc/\$pid/mountinfo 2>/dev/null)
    [ -n \"\$cur\" ] || continue
    sig=\$(printf '%s' \"\$cur\" | md5sum)
    if [ \"\$sig\" != \"\$last\" ]; then
      last=\$sig
      { echo \"### \$(date +%T) pid \$pid rows \$(printf '%s\\n' \"\$cur\" | wc -l)\"; printf '%s\\n' \"\$cur\"; } >> ${GUEST_STAGE}/mount-watch.log
    fi
  done
  sleep 1
done
WATCH
nohup sh ${GUEST_STAGE}/mount-watch.sh >/dev/null 2>&1 &" >> "${QGA_LOG}" 2>&1 || true
  if [[ ${SCENARIO} =~ ^(r[1-5]|s[1346]|l[125])$ && ${PHASE} == 1 ]]; then
    esp_manifest before || record FAIL "${SCENARIO}: the ESP could not be listed before the install"
  fi
  if [[ ${SCENARIO} =~ ^(s6|l5)$ && ${PHASE} == 1 ]]; then
    # A disposable live overlay: the first sfdisk write to a single entry (-N, the shrunk partition's new
    # end) powers the guest off at once, after the resize CLI has already reported success.
    guest 60 "echo 1 > /proc/sys/kernel/sysrq && mv /usr/sbin/sfdisk /usr/sbin/sfdisk.real &&
      printf '%s\n' '#!/bin/sh' 'case \" \$* \" in *\" -N \"*) echo RO_S6_TRAP > /dev/ttyS0; sync; echo o > /proc/sysrq-trigger; sleep 600;; esac' 'exec /usr/sbin/sfdisk.real \"\$@\"' > /usr/sbin/sfdisk &&
      chmod 755 /usr/sbin/sfdisk && cat /usr/sbin/sfdisk" || fail "could not install the s6 sfdisk trap."
  fi
  if [[ ${SCENARIO} == r1 ]]; then
    # The fake Ubuntu's firmware entry, made from inside the live VM like a real install would.
    local loader='\EFI\ubuntu\shimx64.efi'
    guest 60 "efibootmgr -c -d ${LIVE_TARGET} -p 1 -L ubuntu -l '${loader}'" || fail "could not add the fake Ubuntu NVRAM entry."
    nvram_probe before || record FAIL "r1: efibootmgr -v failed before the install"
    grep -aqiE '^Boot[0-9A-F]{4}\*? +ubuntu' "${RUN_DIR}/nvram-before.txt" ||
      record FAIL "r1: the fake Ubuntu NVRAM entry is not there before the install (see nvram-before.txt)"
  fi
  info "Running the helper driver (${mode}, expect systems: ${expect})."
  local status=0
  if [[ -n "${RO_KILL_COPY:-}" ]]; then
    ( until grep -aqE "RO_DRIVER copy phase=.* bytes=(${RO_KILL_COPY})[0-9]{9} " "${serial}"; do sleep 1; kill -0 "${QEMU_PID}" || exit; done
      kill -9 "${QEMU_PID}"; record INFO "QEMU killed during copy: $(grep -a 'RO_DRIVER copy' "${serial}" | tail -n 1)" ) &
  fi
  local run_driver="python3 -I ${GUEST_STAGE}/qemu-helper-driver.py --mode ${mode} --disk ${disk} --expect-systems ${expect} --log ${GUEST_STAGE}/driver.log"
  if [[ -n "${RO_ENFORCING:-}" ]]; then
    # Like pkexec from the desktop: unconfined_t while the live system enforces.
    guest "${INSTALL_TIMEOUT}" "printf '%s\n' 'setenforce 1; id -Z; echo before \$(getenforce)' '${run_driver}; rc=\$?' 'echo after \$(getenforce); setenforce 0; echo \$rc > ${GUEST_STAGE}/rc' > ${GUEST_STAGE}/enf.sh
      systemd-run --unit=ro-enf --collect runcon unconfined_u:unconfined_r:unconfined_t:s0-s0:c0.c1023 /bin/sh -c 'sh ${GUEST_STAGE}/enf.sh > ${GUEST_STAGE}/enf.log 2>&1'
      until [ -s ${GUEST_STAGE}/rc ]; do sleep 2; done; cat ${GUEST_STAGE}/enf.log; journalctl -b --no-pager | grep -iE 'avc: .*denied' | tail -40; exit \$(cat ${GUEST_STAGE}/rc)" || status=$?
  else
    guest "${INSTALL_TIMEOUT}" "${run_driver}" || status=$?
  fi
  guest 120 "mount -t 9p -o trans=virtio hostshare ${HOST_MOUNT} && cp ${GUEST_STAGE}/driver.log ${HOST_MOUNT}/${RUN_REL}/ && { cp ${GUEST_STAGE}/mount-watch.log ${HOST_MOUNT}/${RUN_REL}/ 2>/dev/null || true; } &&
    mkdir -p ${HOST_MOUNT}/${RUN_REL}/guest-records && cp -r /var/log/ro-installer* /run/ro-installer* ${HOST_MOUNT}/${RUN_REL}/guest-records/ 2>/dev/null;
    umount ${HOST_MOUNT}" || true
  record INFO "report selinuxRelabel: $(grep -rhaoE '"selinuxRelabel": ?"?[A-Za-z]+"?' "${RUN_DIR}/guest-records" | sort | uniq -c | tr '\n' ' ')"
  grep -a '^RO_DRIVER' "${QGA_LOG}" > "${RUN_DIR}/driver-qga.log" || true
  if [[ -n "${EXPECT_KILL}" ]] && ! kill -0 "${QEMU_PID}" 2>/dev/null; then
    # s5: QEMU was killed during the copy; s6 phase 1: the guest powered itself off at the table write.
    wait "${QEMU_PID}" 2>/dev/null || true; QEMU_PID=""
    save_driver_serial "phase${PHASE}"
    if [[ ${EXPECT_KILL} == trap ]]; then
      if grep -aq 'RO_S6_TRAP' "${serial}"; then record PASS "${SCENARIO}: the guest powered off at the partition-table write, right after the resize"
      else record FAIL "${SCENARIO}: the VM ended without reaching the sfdisk trap (serial-live.log)"; fi
      cp -f "${serial}" "${RUN_DIR}/serial-live-phase1.log"
    elif grep -aq 'QEMU killed during copy' "${RESULT}" && grep -aq 'RO_DRIVER copy phase=' "${serial}"; then
      record PASS "s5: QEMU was killed during the copy"
    else record FAIL "s5: the VM ended without the planned kill during the copy (result.txt, serial-live.log)"; fi
    return 0
  fi
  if [[ ${EXPECT_KILL} == copy ]]; then
    # The install ran to the end (or failed some other way): nothing was interrupted, so s5 proves nothing.
    record FAIL "s5: QEMU was not killed during the copy (RO_KILL_COPY=${RO_KILL_COPY} never matched); the scenario is void"
    return 1
  fi
  if [[ ${status} -eq 0 ]]; then
    record PASS "install: $(grep -aE 'INSTALL_OK|DESCRIBE_OK' "${RUN_DIR}/driver-qga.log" | tail -n 1)"
  elif grep -aq 'progress stage=9' "${RUN_DIR}/driver-qga.log" &&
      grep -aq 'RO_DRIVER FAIL' "${RUN_DIR}/driver-qga.log"; then
    # Stages 1-8 (incl. post-install validation) passed and only the cleanup
    # stage failed: keep the failure on record but still grade the boot.
    record FAIL "install: stage 9 (cleanup) failed after stages 1-8 succeeded: $(grep -aE 'FAIL' "${RUN_DIR}/driver-qga.log" | tail -n 1)"
    record INFO "install: continuing to the boot checks; mounts left behind are in mount-watch.log"
  else
    record FAIL "install: $(grep -aE 'FAIL|INSTALL_OK' "${RUN_DIR}/driver-qga.log" | tail -n 1)"
    # Evidence for a failed install: what is still mounted, then flush and
    # power off cleanly so the installed disk can be inspected offline.
    guest 60 "sync" || true
    live_grubenv "after-failed-install" || true
    qga --timeout 30 submit /bin/sh -c 'sleep 2; /usr/bin/systemctl poweroff -f' >> "${QGA_LOG}" 2>&1 || true
    wait_qemu_exit 120 || true
    read_grubenv "after-failed-install" || true
    return 1
  fi
  record INFO "detected: $(grep -a 'SYSTEMS_OK' "${RUN_DIR}/driver-qga.log" | tail -n 1)"
  if [[ ${SCENARIO} =~ ^(r3|s2|l3|l4)$ ]]; then
    # Refused before any write: nothing else to do in the live system (the plan line is not expected either).
    [[ ${SCENARIO} == r3 ]] || check_refusal_log
    guest 60 "sync" || true
    qga --timeout 30 submit /bin/sh -c 'sleep 2; /usr/bin/systemctl poweroff' >> "${QGA_LOG}" 2>&1 || true
    wait_qemu_exit 180 || fail "Live VM did not power off."
    return 0
  fi
  live_grubenv "after-install" || true
  if [[ ${SCENARIO} =~ ^r[1-5]$ ]]; then
    esp_manifest after || record FAIL "${SCENARIO}: the ESP could not be listed after the install"
    check_esp_manifest
    check_replace_install_log
  fi
  if [[ ${SCENARIO} =~ ^(s[1346]|l[125])$ ]]; then
    esp_manifest after || record FAIL "${SCENARIO}: the ESP could not be listed after the install"
    check_esp_manifest
    check_shrink_install_log
    save_driver_serial "phase${PHASE}"
  fi
  if [[ ${SCENARIO} == r1 ]]; then
    nvram_probe after || record FAIL "r1: efibootmgr -v failed after the install"
    check_nvram
  fi
  if [[ "${SCENARIO}" == t4 ]]; then
    prepare_session_fixture || return 1
  fi
  guest 60 "sync" || true
  qga --timeout 30 submit /bin/sh -c 'sleep 2; /usr/bin/systemctl poweroff' >> "${QGA_LOG}" 2>&1 || true
  wait_qemu_exit 180 || fail "Live VM did not power off."
  # Campaign evidence: keep the never-booted installed disk (reflink, cheap).
  if [[ -n "${RO_KEEP_UNBOOTED:-}" ]]; then
    cp --reflink=auto --sparse=always "${DISK1}" "${RUN_DIR}/disk1-unbooted.img"
    cp "${VARS}" "${RUN_DIR}/vars-unbooted.fd"
  fi
}

prepare_session_fixture() {
  # T4 needs a real desktop session on the installed system. Plasma Setup
  # (first-boot OOBE) cannot be driven headless, so the harness stands in for
  # the user finishing it: a test user with display-manager autologin.
  # Only the disposable installed image is changed; product code is untouched.
  info "Preparing the T4 desktop-session fixture on the installed root."
  guest 180 "set -e; t=/run/ro-t4-target; mkdir -p \$t
    root=\$(lsblk -nrpo NAME,PARTLABEL /dev/vda | awk '\$2==\"RoASD_Root\"{print \$1}')
    [ -n \"\$root\" ]; mount -o subvol=root \"\$root\" \$t
    chroot \$t /usr/sbin/useradd -m -G wheel -c 'Ro T4 test' rot4
    chroot \$t /usr/bin/passwd -d rot4
    touch \$t/etc/plasma-setup-done
    session=\$(ls \$t/usr/share/wayland-sessions/ | grep -m1 plasma || true)
    for dm in plasmalogin sddm; do
      mkdir -p \$t/etc/\$dm.conf.d
      printf '[Autologin]\nUser=rot4\nSession=%s\nRelogin=false\n' \"\$session\" > \$t/etc/\$dm.conf.d/zz-ro-t4-autologin.conf
    done
    # The confined guest agent and a headless run cannot reach a real Plasma
    # session (plasmalogin autologin did not start one), so a system unit runs
    # the same command as the user unit grub-boot-success.service, as the
    # unprivileged test user, two minutes after boot.
    ex=\$(sed -n 's/^ExecStart=//p' \$t/usr/lib/systemd/user/grub-boot-success.service | head -n1)
    printf '[Unit]\nDescription=Ro T4 stand-in for the user grub-boot-success timer\n[Service]\nType=oneshot\nExecStartPre=/usr/bin/sleep 120\nExecStart=/usr/sbin/runuser -u rot4 -- %s\n[Install]\nWantedBy=multi-user.target\n' \"\$ex\" > \$t/etc/systemd/system/ro-t4-bootsuccess.service
    mkdir -p \$t/etc/systemd/system/multi-user.target.wants
    ln -sf /etc/systemd/system/ro-t4-bootsuccess.service \$t/etc/systemd/system/multi-user.target.wants/ro-t4-bootsuccess.service
    cat \$t/etc/systemd/system/ro-t4-bootsuccess.service
    chroot \$t /usr/bin/systemctl get-default
    ls \$t/usr/lib/systemd/user/grub-boot-success.* \$t/usr/lib/systemd/user/timers.target.wants/ 2>&1 | head -20
    cat \$t/etc/plasmalogin.conf 2>/dev/null | head -30
    # Label the new files now: an autorelabel boot would disturb the boot-1 reset.
    setfiles -r \$t \$t/etc/selinux/targeted/contexts/files/file_contexts \$t/etc \$t/home || true
    umount \$t" || { record FAIL "t4 session fixture could not be prepared (see ${QGA_LOG})"; return 1; }
}

boot_installed() {
  # boot_installed LABEL: boot disk 1 until the guest agent answers.
  local label="$1"
  BOOT_SERIAL="${RUN_DIR}/serial-${label}.log"
  info "Booting the installed disk (${label})."
  start_qemu "${BOOT_SERIAL}" -boot order=c
}

menu_entries() {
  # menu_entries LOG: the GRUB menu entry names of the first menu drawn on LOG.
  # GRUB draws the key hint first, then each entry at column 3 of a row inside the
  # box (ESC[row;003H name); the countdown line ends the first drawing.
  python3 - "$1" <<'PY'
import re, sys
text = open(sys.argv[1], 'rb').read().decode('utf-8', 'replace')
i = text.find('Use the ')
if i >= 0:
    j = text.find('executed automatically', i)
    block = text[i:j if j > 0 else len(text)]
    seen = []
    for m in re.finditer(r'\x1b\[0*[0-9]+;0*3H([^\x1b]*)', block):
        name = m.group(1).strip().lstrip('*').strip()
        if name and name not in seen:
            seen.append(name)
    print('\n'.join(seen))
PY
}

menu_seen() { grep -aqE 'Press enter to boot the selected OS|Use the .* keys to (select|change the selection)|highlighted' "$1"; }

wait_booted() {
  # The installed system is up once its guest agent answers a real command.
  local label="$1"
  if qga --timeout 300 ready >> "${QGA_LOG}" 2>&1 &&
      guest 60 "cat /proc/cmdline; head -n 2 /etc/os-release; systemctl is-system-running || true"; then
    record PASS "${label}: installed system booted (guest agent answered)"
    if (( SECURE_BOOT )); then check_secure_boot "${label}"; fi
    return 0
  fi
  record FAIL "${label}: installed system did not boot to the guest agent"
  return 1
}

check_secure_boot() {
  # The firmware variable (4 attribute bytes, then 1 = enabled).
  local out="${RUN_DIR}/secureboot-$1.txt"
  guest_to "${out}" 60 "od -An -v -t u1 /sys/firmware/efi/efivars/SecureBoot-8be4df61-93ca-11d2-aa0d-00e098032b8c; journalctl -kb --no-pager -o cat | grep -iE 'secure boot|locked down'" || true
  if grep -qE '^ +[0-9]+ +0 +0 +0 +1 *$' "${out}"; then
    record PASS "$1: Secure Boot is enabled in the guest"
  else
    record FAIL "$1: Secure Boot is not enabled in the guest (see ${out})"
  fi
}

power_off() {
  qga --timeout 30 submit /bin/sh -c 'sleep 1; /usr/bin/systemctl poweroff' >> "${QGA_LOG}" 2>&1 || qmp system_powerdown >/dev/null
  wait_qemu_exit 240 || { qmp quit >/dev/null 2>&1 || true; wait_qemu_exit 30 || true; }
}

check_hidden_boot() {
  local label="$1"
  read_grubenv "before-${label}" || true
  boot_installed "${label}"
  wait_booted "${label}" || return 1
  guest_to "${RUN_DIR}/grubenv-guest-${label}.txt" 60 "stat -c '%F %s %n' /boot/grub2/grubenv; findmnt -rn -o SOURCE,FSTYPE,TARGET --mountpoint /boot; echo '### file'; tr -d '#' < /boot/grub2/grubenv; echo '### grub2-editenv list'; grub2-editenv - list" || true
  BOOTED_ENV_VALUES="$(parse_env_values "${RUN_DIR}/grubenv-guest-${label}.txt")"
  record INFO "grubenv ${label} (booted guest: file + grub2-editenv list): ${BOOTED_ENV_VALUES}"
  local passes
  passes="$(grep -ac 'BdsDxe: starting Boot' "${BOOT_SERIAL}" || true)"
  if [[ "${passes}" == 1 ]]; then
    record PASS "${label}: one firmware pass (no automatic restart)"
  else
    record FAIL "${label}: ${passes} firmware passes on serial (expected 1)"
  fi
  check_plain_env "grubenv ${label} (booted)" "${BOOTED_ENV_VALUES}"
  # grep, not a fixed line: grub2-editenv warnings on stderr may come first.
  if grep -qE '^/dev/[sv]da[0-9]+ ext4 /boot$' "${RUN_DIR}/grubenv-guest-${label}.txt"; then
    record PASS "${label}: /boot is the ext4 partition"
  else
    record FAIL "${label}: /boot is not mounted from an ext4 partition"
  fi
  sleep 45; shot "screen-${label}"
  if menu_seen "${BOOT_SERIAL}"; then
    record FAIL "${label}: GRUB menu was drawn on serial (expected hidden)"
  else
    record PASS "${label}: no GRUB menu text on serial (menu hidden)"
  fi
}

check_windows_entry() {
  local label="$1"
  read_grubenv "before-${label}" || true
  boot_installed "${label}"
  if ! wait_serial "${BOOT_SERIAL}" 'Press enter to boot the selected OS|highlighted' 120; then
    record FAIL "${label}: GRUB menu not shown on serial (expected visible)"
    return 1
  fi
  record PASS "${label}: GRUB menu shown on serial"
  sleep 1
  if grep -aq 'Windows' "${BOOT_SERIAL}"; then
    record PASS "${label}: menu lists a \"Windows\" entry"
  else
    record FAIL "${label}: no \"Windows\" entry in the menu text"
  fi
  shot "menu-${label}"
  if [[ ${SCENARIO} =~ ^(r1|s1)$ ]]; then
    # The replaced Ubuntu was proven a leftover (s1 never had one): only Windows may stay in the menu.
    menu_entries "${BOOT_SERIAL}" > "${RUN_DIR}/menu-entries-${label}.txt"
    if ! grep -aq 'Windows' "${RUN_DIR}/menu-entries-${label}.txt"; then record FAIL "${label}: the menu entry block does not list Windows (menu-entries-${label}.txt)"
    elif grep -aiq 'ubuntu' "${RUN_DIR}/menu-entries-${label}.txt"; then record FAIL "${label}: the menu still lists Ubuntu"
    else record PASS "${label}: the menu lists Windows and no Ubuntu"; fi
  fi
  # 41_ro_other_systems is the last generator: End selects its entry.
  keys --combo end; sleep 1
  keys --combo ret
  if (( WINHW )); then
    # Signed by Microsoft: it must start with Secure Boot on as well.
    # After a shrink Windows runs chkdsk on the resized volume first.
    if wait_serial "${BOOT_SERIAL}" 'RO_WINDOWS_UP' $([[ ${SCENARIO} =~ ^s ]] && echo 1200 || echo 420); then
      record PASS "${label}: the \"Windows\" entry started the real Windows (RO_WINDOWS_UP on COM1)"
    else
      record FAIL "${label}: real Windows did not report RO_WINDOWS_UP after its menu entry"
    fi
    shot "windows-${label}"
    grep -aq 'BitLocker\|recovery' "${BOOT_SERIAL}" && record INFO "${label}: BitLocker/recovery text on serial"
  elif (( SECURE_BOOT )); then
    # The fake loader is the unsigned EFI Shell; shim must refuse it.
    if wait_serial "${BOOT_SERIAL}" 'bad shim signature' 60; then
      record PASS "${label}: the unsigned \"Windows\" loader was refused by shim"
    else
      record FAIL "${label}: no 'bad shim signature' after selecting \"Windows\""
    fi
    if grep -aq 'Shell>' "${BOOT_SERIAL}"; then
      record FAIL "${label}: the unsigned loader ran under Secure Boot"
    fi
    # Back in the same menu, without a reset, Ro-ASD must still boot.
    keys --combo ret; sleep 3
    keys --combo home; sleep 1
    keys --combo ret
    wait_booted "${label}-after-refusal" || true
  elif wait_serial "${BOOT_SERIAL}" 'Shell>' 60; then
    record PASS "${label}: \"Windows\" entry chainloaded the fake bootmgfw.efi (Shell> on serial)"
  else
    record FAIL "${label}: Shell> prompt not reached after selecting \"Windows\""
  fi
  qmp quit >/dev/null 2>&1 || true
  wait_qemu_exit 30 || true
}

scenario_t4() {
  # (a) boot 1: GRUB hands off, reset before any session -> boot 2 shows menu.
  read_grubenv "before-boot1" || true
  grubenv_has boot_success=1 && record PASS "boot1: installer left boot_success=1" ||
    record FAIL "boot1: boot_success=1 missing after install"
  boot_installed boot1
  # GRUB's hidden countdown is ~1 s and the kernel needs seconds more: give it
  # time to hand off, then reset long before the 2-minute session timer.
  sleep 25
  # The fresh system may reboot itself once early on; that second firmware
  # pass legitimately shows the menu (the first pass reset boot_success), so
  # only the first "BdsDxe: loading Boot0007" pass is graded.
  awk '/BdsDxe: loading Boot/ { n++ } n < 2 { print }' "${BOOT_SERIAL}" > "${RUN_DIR}/serial-boot1-prereset.log"
  qmp system_reset >/dev/null; info "boot1: system_reset sent 25 s after power-on."
  sleep 5; qmp quit >/dev/null 2>&1 || true; wait_qemu_exit 30 || true
  if menu_seen "${RUN_DIR}/serial-boot1-prereset.log"; then record FAIL "boot1: menu drawn on an install-fresh boot (before the reset)"
  else record PASS "boot1: no GRUB menu before the reset (hidden on an install-fresh boot)"; fi
  read_grubenv "after-boot1-reset" || true
  grubenv_has boot_success=0 && record PASS "boot1: GRUB save_env reset boot_success=0 in the grubenv on /boot" ||
    record FAIL "boot1: boot_success was not reset by GRUB (save_env on /boot)"
  # (b) boot 2 must show the menu; then a normal boot with a desktop session.
  boot_installed boot2
  if wait_serial "${BOOT_SERIAL}" 'Press enter to boot the selected OS|highlighted' 120; then
    record PASS "boot2: GRUB menu shown after the interrupted boot (T4a)"
  else
    record FAIL "boot2: GRUB menu not shown after the interrupted boot (T4a)"
  fi
  wait_booted boot2 || return 1
  guest 300 "for i in \$(seq 1 60); do loginctl list-sessions --no-legend | grep -q rot4 && break; sleep 5; done; loginctl list-sessions --no-legend" ||
    record FAIL "boot2: no rot4 desktop session appeared"
  info "boot2: waiting ${SESSION_WAIT} s inside the desktop session."
  sleep "${SESSION_WAIT}"
  guest 60 "loginctl list-sessions --no-legend; ls -la /boot/grub2/grubenv; stat -c '%F' /boot/grub2/grubenv; readlink /boot/grub2/grubenv;
    grub2-editenv list; systemctl --machine=rot4@ --user list-timers --all 2>/dev/null | grep -i grub || true;
    journalctl -b --no-pager -o cat 2>/dev/null | grep -iE 'grub-boot-success|boot.?success|set-bootflag' | tail -n 20" || true
  power_off
  read_grubenv "after-boot2-session" || true
  grubenv_has boot_success=1 && record PASS "boot2: session marked boot_success=1 in the grubenv on /boot" ||
    record FAIL "boot2: boot_success=1 not written to the grubenv on /boot after the session"
  check_hidden_boot boot3
  power_off
  # grub-boot-success / grub2-set-bootflag must not have turned the grubenv
  # into something else.
  read_grubenv "after-boot3" || true
  [[ "$(head -n 1 "${RUN_DIR}/grubenv-guest-boot3.txt")" == "regular file 1024 "* ]] &&
    record PASS "boot3: /boot/grub2/grubenv is still a regular 1024-byte file" ||
    record FAIL "boot3: /boot/grub2/grubenv is no longer a regular 1024-byte file"
}

info "Scenario ${SCENARIO}; run directory ${RUN_DIR}"
record INFO "scenario=${SCENARIO} secure_boot=${SECURE_BOOT} iso=${ISO_PATH} rpm=${RPM_PATH} extra=${EXTRA_RPMS[*]:-none} git=$(git -C "${REPO_ROOT}" rev-parse --short HEAD 2>/dev/null || echo unknown)"
cp -f "${OVMF_VARS}" "${VARS}"
case "${SCENARIO}" in
  w1|r1|s1|s2|s5) [[ -f "${RO_DISK1_FROM:-}" ]] || fail "${SCENARIO} needs RO_DISK1_FROM (an installed Windows disk)."
    cp --reflink=auto --sparse=always "${RO_DISK1_FROM}" "${DISK1}"; chmod u+w "${DISK1}"
    [[ -z "${RO_VARS_FROM:-}" ]] || cp -f "${RO_VARS_FROM}" "${VARS}"
    [[ -z "${RO_TPM_FROM:-}" ]] || cp -r "${RO_TPM_FROM}" "${RUN_DIR}/tpm"; chmod -R u+w "${RUN_DIR}/tpm"
    if [[ ${SCENARIO} == r1 ]]; then
      # The copy's free space at the end holds the fake Ubuntu (slot 5, 44 GiB) and its ESP stub.
      printf 'size=44G, type=0FC63DAF-8483-4772-8E79-3D69D8477DE4, name="ubuntu-root"\n' |
        sfdisk --quiet --append --no-reread --no-tell-kernel "${DISK1}" || fail "no room for the fake Ubuntu partition (grow the copy)."
      make_fake_ubuntu "${DISK1}" 5 1 with-cfg
    fi
    if [[ ${SCENARIO} =~ ^s ]]; then
      # The prepared disk (scripts/qemu-prepare-windows.sh), never the original win.img.
      check_windows_c_size "${DISK1}" 3
      [[ ${SCENARIO} != s5 || -n "${RO_VARS_FROM:-}" ]] ||
        fail "s5 needs RO_VARS_FROM (the Windows variable store) so that the firmware starts Windows."
      [[ ${SCENARIO} != s5 || ${SECURE_BOOT} == 1 ]] ||
        fail "s5 is the Secure Boot lane: pass --secure-boot together with RO_VARS_FROM (win.fd)."
      if [[ ${SCENARIO} == s2 ]]; then
        patch_hiberfil "${DISK1}" 3
        sha256sum "${DISK1}" > "${RUN_DIR}/whole-before.txt"
      fi
    fi ;;
  s3|s4|s6) make_ntfs_data_disk ;;
  l1) make_l1_disk ;;
  l2|l5) make_linux_data_disk "$([[ ${SCENARIO} == l2 ]] && echo btrfs || echo ext4)" ;;
  l3) make_linux_data_disk xfs; sha256sum "${DISK1}" > "${RUN_DIR}/whole-before.txt" ;;
  l4) make_linux_data_disk ext4 needs_recovery; sha256sum "${DISK1}" > "${RUN_DIR}/whole-before.txt" ;;
  r2|r4) truncate -s "${DISK_SIZE}" "${DISK1}"
    printf 'label: gpt\nstart=2048, size=614400, type=C12A7328-F81F-11D2-BA4B-00A0C93EC93B, name="EFI system partition"\nsize=44G, type=0FC63DAF-8483-4772-8E79-3D69D8477DE4, name="data"\n' |
      sfdisk --quiet --no-reread --no-tell-kernel "${DISK1}"
    MTOOLS_SKIP_CHECK=1 mformat -i "${DISK1}@@1048576" -F -T 614400 -h 64 -s 32 -N 5A1E0003 -v OLDESP ::
    if [[ ${SCENARIO} == r4 ]]; then make_fake_ubuntu "${DISK1}" 2 1 no-cfg
    else
      mkdir -p "${RUN_DIR}/data-src"; cp "${REPO_ROOT}/linux/ro-installer-helper" "${RUN_DIR}/data-src/"
      mkfs_ext4_in "${DISK1}" 2 userdata "$(cat /proc/sys/kernel/random/uuid)" "${RUN_DIR}/data-src"
    fi ;;
  r3) truncate -s "${DISK_SIZE}" "${DISK1}"
    printf 'label: gpt\nstart=2048, size=614400, type=C12A7328-F81F-11D2-BA4B-00A0C93EC93B, name="EFI system partition"\nsize=44G, type=0FC63DAF-8483-4772-8E79-3D69D8477DE4, name="secret"\n' |
      sfdisk --quiet --no-reread --no-tell-kernel "${DISK1}"
    MTOOLS_SKIP_CHECK=1 mformat -i "${DISK1}@@1048576" -F -T 614400 -h 64 -s 32 -N 5A1E0003 -v OLDESP ::
    # A real LUKS2 header (throwaway key) written into slot 2 through a scratch file of the same size.
    read -r start size < <(part_geom "${DISK1}" 2)
    truncate -s $((size * 512)) "${RUN_DIR}/luks.img"
    head -c 64 /dev/urandom > "${RUN_DIR}/luks.key"
    cryptsetup luksFormat --batch-mode --type luks2 --pbkdf pbkdf2 --pbkdf-force-iterations 1000 \
      --key-file "${RUN_DIR}/luks.key" "${RUN_DIR}/luks.img" || fail "cryptsetup luksFormat failed on the scratch file."
    dd if="${RUN_DIR}/luks.img" of="${DISK1}" bs=1M seek=$((start * 512 / 1048576)) count=32 conv=notrunc status=none
    rm -f "${RUN_DIR}/luks.img" "${RUN_DIR}/luks.key"
    sha256sum "${DISK1}" > "${RUN_DIR}/whole-before.txt" ;;
  r5) truncate -s "${DISK_SIZE}" "${DISK1}"
    printf 'label: gpt\nstart=2048, size=44G, type=0FC63DAF-8483-4772-8E79-3D69D8477DE4, name="userdata"\n' |
      sfdisk --quiet --no-reread --no-tell-kernel "${DISK1}"
    mkdir -p "${RUN_DIR}/data-src"; cp "${REPO_ROOT}/linux/ro-installer-helper" "${RUN_DIR}/data-src/"
    mkfs_ext4_in "${DISK1}" 1 userdata "$(cat /proc/sys/kernel/random/uuid)" "${RUN_DIR}/data-src" ;;
  t3|m2) "${SCRIPT_DIR}/qemu-fake-windows-esp.sh" --output "${DISK1}" --disk-size "${DISK_SIZE}" --esp-mib "${RO_ESP_MIB:-260}"
    # MSR and a data partition with random content, like a Windows disk.
    printf 'size=32768, type=E3C9E316-0B5C-4DB8-817D-F92DF00215AE, name="Microsoft reserved partition"\nsize=8388608, type=EBD0A0A2-B9E5-4433-87C0-68B6B72699C7, name="Basic data partition"\n' |
      sfdisk --quiet --append --no-reread --no-tell-kernel "${DISK1}"
    off="$(sfdisk -J "${DISK1}" | python3 -c 'import json,sys; print(json.load(sys.stdin)["partitiontable"]["partitions"][2]["start"])')"
    dd if=/dev/urandom of="${DISK1}" bs=1M count=256 seek=$((off / 2048 + 100)) conv=notrunc status=none
    if [[ -n "${RO_SREL:-}" ]]; then
      printf 'type1\n' > "${RUN_DIR}/entries.srel"
      MTOOLS_SKIP_CHECK=1 mmd -i "${DISK1}@@1048576" ::/loader
      MTOOLS_SKIP_CHECK=1 mcopy -i "${DISK1}@@1048576" "${RUN_DIR}/entries.srel" ::/loader/entries.srel
    fi
    [[ ! -f "${RO_NTFS:-/x}" ]] || dd if="${RO_NTFS}" of="${DISK1}" bs=1M seek=$((off / 2048)) conv=notrunc status=none ;;
  m3) truncate -s "${DISK_SIZE}" "${DISK1}"
    # an existing FAT ESP without any system, then free space
    printf 'label: gpt\nstart=2048, size=1228800, type=C12A7328-F81F-11D2-BA4B-00A0C93EC93B, name="EFI system partition"\n' | sfdisk --quiet --no-reread --no-tell-kernel "${DISK1}"
    MTOOLS_SKIP_CHECK=1 mformat -i "${DISK1}@@1048576" -F -T 1228800 -h 64 -s 32 -N 5A1E0002 -v OLDESP :: ;;
  m1) truncate -s "${DISK_SIZE}" "${DISK1}"
    # an existing Linux data partition (ext4 with a file) and free space
    printf 'label: gpt\nstart=2048, size=8388608, type=0FC63DAF-8483-4772-8E79-3D69D8477DE4, name="userdata"\n' | sfdisk --quiet --no-reread --no-tell-kernel "${DISK1}"
    mkfs.ext4 -q -F -d "${REPO_ROOT}/linux" -E offset=1048576 -L userdata "${DISK1}" 4G ;;
  *) if [[ -n "${RO_DISK1_FROM:-}" ]]; then cp --reflink=auto --sparse=always "${RO_DISK1_FROM}" "${DISK1}"; cp -f "${RO_VARS_FROM:-${OVMF_VARS}}" "${VARS}"; fi
    truncate -s "${DISK_SIZE}" "${DISK1}" ;;
esac
[[ "${SCENARIO}" != t2 ]] || "${SCRIPT_DIR}/qemu-fake-windows-esp.sh" --output "${DISK2}" --disk-size 2G

foreign_hash before
install_ok=0
boot_live_and_install && install_ok=1
[[ ${SCENARIO} =~ ^(t[14]|v1|s6|l5)$ ]] || foreign_hash after-install
if (( install_ok )) && [[ ${SCENARIO} =~ ^r[1245]$ ]]; then check_replace_range; fi
if (( install_ok )) && [[ ${SCENARIO} =~ ^(s6|l5)$ ]]; then
  # Phase 1 ended at the table write; the second live boot reinstalls and must resume.
  foreign_hash after-interrupt
  check_shrink_table interrupted
  [[ ${SCENARIO} != l5 ]] || check_linux_fs interrupted
  PHASE=2; install_ok=0
  boot_live_and_install && install_ok=1
  foreign_hash after-install
fi
if (( install_ok )) && [[ ${SCENARIO} =~ ^(s[13456]|l[125])$ ]]; then check_shrink_table done; fi
if (( install_ok )) && [[ ${SCENARIO} =~ ^s[346]$ ]]; then check_ntfs_data; fi
if (( install_ok )) && [[ ${SCENARIO} =~ ^l[125]$ ]]; then check_linux_fs done; fi
if (( install_ok )); then
  case "${SCENARIO}" in
    r3|s2|l3|l4)
      # Refused: not one byte of the disk may differ.
      sha256sum "${DISK1}" > "${RUN_DIR}/whole-after.txt"
      cmp -s "${RUN_DIR}/whole-before.txt" "${RUN_DIR}/whole-after.txt" &&
        record PASS "${SCENARIO}: the whole disk is byte-identical after the refusal" ||
        record FAIL "${SCENARIO}: the disk changed although the partition was refused" ;;
    r2|r5|s3|s4|s6|l2|l5)
      read_grubenv "after-install" || true
      live_has menu_auto_hide=1 && record PASS "install: menu_auto_hide=1 (hidden policy)" ||
        record FAIL "install: menu_auto_hide=1 missing although no other system is kept"
      check_hidden_boot boot1 && power_off ;;
    l1)
      # Ubuntu stays: the menu is visible, lists Ro-ASD and the shrunk Ubuntu, and Ro-ASD (the default entry) boots.
      read_grubenv "after-install" || true
      live_has menu_auto_hide=1 && record FAIL "install: menu_auto_hide set although Ubuntu was kept" ||
        record PASS "install: no menu_auto_hide (visible policy)"
      boot_installed boot1
      if wait_serial "${BOOT_SERIAL}" 'Press enter to boot the selected OS|highlighted' 120; then
        record PASS "boot1: GRUB menu shown on serial"
        sleep 1; shot menu-boot1
        menu_entries "${BOOT_SERIAL}" > "${RUN_DIR}/menu-entries-boot1.txt"
        if grep -aiq 'ubuntu' "${RUN_DIR}/menu-entries-boot1.txt"; then record PASS "boot1: the shrunk Ubuntu is listed in the menu"
        else record FAIL "boot1: the shrunk Ubuntu is missing from the menu (menu-entries-boot1.txt)"; fi
        if grep -aqiE 'ro-asd|fedora' "${RUN_DIR}/menu-entries-boot1.txt"; then record PASS "boot1: the menu lists Ro-ASD"
        else record FAIL "boot1: the menu does not list Ro-ASD (menu-entries-boot1.txt)"; fi
        keys --combo ret
      else record FAIL "boot1: menu not shown"; fi
      wait_booted boot1 && { sleep 45; shot screen-boot1; } || true
      power_off
      foreign_hash after-boots
      check_linux_fs final ;;
    r4)
      read_grubenv "after-install" || true
      live_has menu_auto_hide=1 && record FAIL "install: menu_auto_hide set although the Ubuntu folder was kept" ||
        record PASS "install: no menu_auto_hide (visible policy)"
      boot_installed boot1
      if wait_serial "${BOOT_SERIAL}" 'Press enter to boot the selected OS|highlighted' 120; then
        record PASS "boot1: GRUB menu shown on serial"
        sleep 1; shot menu-boot1
        menu_entries "${BOOT_SERIAL}" > "${RUN_DIR}/menu-entries-boot1.txt"
        if grep -aiq 'ubuntu' "${RUN_DIR}/menu-entries-boot1.txt"; then record PASS "boot1: the kept Ubuntu is still listed in the menu"
        else record FAIL "boot1: the kept Ubuntu is missing from the menu"; fi
        keys --combo ret
      else record FAIL "boot1: menu not shown"; fi
      wait_booted boot1 && { sleep 45; shot screen-boot1; } || true
      power_off
      foreign_hash after-boots ;;
    t1|m1|m3)
      read_grubenv "after-install" || true
      live_has menu_auto_hide=1 && record PASS "install: menu_auto_hide=1 (hidden policy)" ||
        record FAIL "install: menu_auto_hide=1 missing for a single-system install"
      live_has boot_success=1 && record PASS "install: boot_success=1" ||
        record FAIL "install: boot_success=1 missing"
      check_hidden_boot boot1 && power_off ;;
    v1)
      read_grubenv "after-install" || true
      live_has menu_auto_hide=1 && record FAIL "install: menu_auto_hide set although the live ISO ran from an internal disk" ||
        record PASS "install: no menu_auto_hide (visible policy)"
      boot_installed boot1
      wait_serial "${BOOT_SERIAL}" 'Press enter to boot the selected OS|highlighted' 120 &&
        record PASS "boot1: GRUB menu shown on serial" || record FAIL "boot1: menu not shown"
      wait_booted boot1 || true
      power_off ;;
    s5)
      # Windows first and alone: Ro-ASD was never finished, the disk must still start Windows.
      boot_installed boot1
      if wait_serial "${BOOT_SERIAL}" 'RO_WINDOWS_UP' 1200; then
        record PASS "boot1: real Windows started after the interrupted install (RO_WINDOWS_UP on COM1)"
      else record FAIL "boot1: real Windows did not report RO_WINDOWS_UP after the interrupted install"; fi
      shot windows-boot1
      qmp quit >/dev/null 2>&1 || true
      wait_qemu_exit 30 || true ;;
    t2|t3|m2|w1|r1|s1)
      read_grubenv "after-install" || true
      live_has menu_auto_hide=1 && record FAIL "install: menu_auto_hide set although Windows was retained" ||
        record PASS "install: no menu_auto_hide (visible policy)"
      # Ro-ASD first: a real Windows boot may put "Windows Boot Manager" ahead of
      # Ro-ASD in the firmware BootOrder (known; left to the user by design).
      boot_installed boot1
      wait_serial "${BOOT_SERIAL}" 'Press enter to boot the selected OS|highlighted' 120 || record FAIL "boot1: menu not shown"
      sleep 1; shot menu-boot1-roasd; keys --combo ret
      wait_booted boot1 && { sleep 45; shot screen-boot1; } || true
      power_off
      check_windows_entry boot2
      foreign_hash after-boots ;;
    t4) scenario_t4 ;;
  esac
fi

if (( FAILURES == 0 )); then
  record PASS "scenario ${SCENARIO}: all checks passed"
  exit 0
fi
record FAIL "scenario ${SCENARIO}: ${FAILURES} check(s) failed; artifacts in ${RUN_DIR}"
exit 1
