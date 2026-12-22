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
#   t5  t1 + firmware entry (Faz 1 F1-H): one "Ro-ASD" entry for \EFI\fedora\shimx64.efi, no
#       "Fedora" entry, EFI/fedora/BOOTX64.CSV says Ro-ASD; shim's fallback (the removable path
#       \EFI\BOOT\BOOTX64.EFI through BootNext) keeps it so, the stock "Fedora" CSV adds a
#       "Fedora" entry (control), and with the OS entries gone the fallback recreates "Ro-ASD"
#   v1  t1 with the live ISO on a built-in disk (as Ventoy does): menu shown
#   w1  real Windows disk (RO_DISK1_FROM, SATA, TPM): free-space install beside it,
#       menu shown, the Windows entry starts Windows (it writes RO_WINDOWS_UP to COM1)
#   r1  copy of the real Windows disk (as w1) + a fake Ubuntu ext4 partition; its
#       EFI/ubuntu stub and NVRAM entry exist; "replace one partition" on the Ubuntu
#       partition: EFI/ubuntu and its entry are gone, Windows stays and starts
#   r2  blank ESP + a data ext4 partition: replace the data partition
#   r3  LUKS partition: refused with reason "encrypted", the whole disk unchanged
#   r4  Ubuntu with an embedded GRUB (EFI/ubuntu without grub.cfg): folder kept, still in the menu
#   r5  disk without an ESP and one ext4 partition: a new ESP comes first in the range
#   r6  a disk Ro-ASD is already installed on (RO_DISK1_FROM: disk1.img of a t1 run): replace its Btrfs root (slot 3).
#       EFI/fedora names the old separate /boot (slot 2), which provably starts only that root: the folder is taken
#       over, the old /boot stays byte-identical, the new system has its own /boot and boots with a hidden menu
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
#   u1..u15 manual partitioning v2 (the app's RO_MANUAL_V2 path: the driver sends a v2 plan like the GUI,
#       the packaged helper admits it and runs the real backend, stages 1-9). The campaign calls them M1..M9
#       (the old manual-v1 scenarios m1..m3 are gone). RO_U_CASE picks a variant:
#   u1  blank disk, new table: new ESP, ext4 /boot (2 GiB), Btrfs root, swap, separate /var (ext4) and /tmp (XFS):
#       boots, stage 8 passed, swap active, no resume=
#   u2  as u1 with an ext4 root; u3 an XFS root (xfs.ko in every initramfs)
#   u4  prepared Windows disk (RO_DISK1_FROM, like s1): keep the ESP, shrink C:, create /boot + root; Windows still starts
#   u5  grow NTFS, ext4, Btrfs and XFS, each into the space a deleted neighbour leaves (RO_U_CASE=all|ntfs|ext4|btrfs|xfs)
#   u6  fake old Ubuntu (ESP with EFI/ubuntu, ext4 root, ext4 /home): format the root as Btrfs /, keep /home;
#       the old menu entry is dropped (D1), the files of /home are unchanged
#   u7  one plan: delete + shrink + grow + create; RO_U_CASE=crash: the guest powers off after the 2nd table write,
#       a second live boot re-plans and the install ends (untouched partitions unchanged)
#   u8  refusals, disk byte-identical (RO_U_CASE=mbr|lvm|lvmkeep|luks|hiber)
#   u9  RO_U_CASE=4k (4096-byte logical sectors) | clone (kept ext4 with a duplicate UUID: PARTUUID in fstab) |
#       ntfs (kept NTFS at a custom path: ntfs3, ro, nofail, partition byte-identical)
#   u10 fake old Fedora/Ro-ASD (ESP with EFI/fedora whose stub names the old ext4 /boot's UUID, ext4 /boot,
#       Btrfs root): format /boot and the root in place, keep the ESP (D2: the helper proves EFI/fedora is the
#       erased system's and reuses it); EFI/fedora/grub.cfg then names the new /boot, the system boots, no old entry
#   u11 blank disk, new table: new ESP and a Btrfs root, NO separate /boot (phase 2a / C; campaign label m10): /boot
#       is a directory of the root's `root` subvolume; BLS paths /root/boot/..., the ESP stub names the root's UUID
#       with prefix /root/boot/grub2, grubenv has blsdir=/root/boot/loader/entries; the menu is always visible
#       (decision a); boots twice with no GRUB "error:" on serial; boot1/boot2 00_header lines are saved
#   u12 as u11 with an ext4 root (campaign label m11): BLS paths /boot/..., stub prefix /boot/grub2, no blsdir,
#       hidden menu
#   u13 as u12 with an XFS root (xfs.ko in every initramfs; GRUB reads /boot on the XFS root)
#   u14 blank disk, new table: ESP, ext4 /boot, Btrfs root with an edited subvolume list (phase 2a / E; campaign
#       label m13): home removed, var_cache renamed to cache, an added data at /srv/data with compress zstd, var_tmp
#       with compression off (none) and an unmounted scratch; the install passes, the top-level subvolumes are exactly
#       the planned ones, data's compression property is zstd and var_tmp's none, fstab has exactly the planned
#       subvolume lines with the root row's options and no compress= anywhere (findmnt options recorded)
#   u15 an existing GPT whose only partition is an EMPTY ext4 (only lost+found; phase 2a / D): kept unformatted as /
#       (noatime) beside a new ESP and a new ext4 /boot; the helper proves it empty, the root keeps its old UUID,
#       fstab names it `UUID=<old> / ext4 defaults,noatime 1 1`, the system boots and is graded like u2.
#       RO_U_CASE=file: the same ext4 holds one file: validation and install both refuse kept_not_empty 1, the
#       whole disk byte-identical; dirty: empty but needs_recovery set (debugfs): refused the same way; xfs / btrfs: the
#       kept empty root is XFS (fstab 0 0) / Btrfs (the standard subvolumes are made in its top level); boot: the empty
#       ext4 (3 GiB) is kept as /boot beside a new ESP and a new Btrfs root. Every installing variant: the kept file
#       system keeps its UUID and its root directory belongs to 0:0 in the booted system
#   u16 blank disk, new table: ESP, plain ext4 /boot, ENCRYPTED (LUKS2) Btrfs root (phase 2a / F; campaign label m14;
#       needs a build with RO_INSTALLER_ENABLE_MANUAL_V2_LUKS=1): the driver sends the test passphrase as the GUI's
#       frame; the live guest opens the root to read it; at boot the passphrase is typed with QMP send-key (retried
#       until the guest agent answers); the booted root is a dm-crypt device named luks-<UUID>, crypttab and
#       rd.luks.uuid name that UUID, the header is LUKS2, the initramfs has systemd-cryptsetup
#   u17 as u16 with a plain Btrfs root and an ENCRYPTED ext4 /home (campaign label m15): no rd.luks.uuid, crypttab
#       names /home's LUKS device, the passphrase is asked by the booted system
#       u16/u17: after the install the live guest appends console=ttyS0 to the BLS entries (test only) so the
#       passphrase prompt shows on serial; the passphrase is typed once per prompt seen there (a relabel reboot asks
#       again). RO_U_CASE=tr (u16): the live X layout is Turkish Q (localectl) before the install: the installed
#       /etc/vconsole.conf and the initramfs must say KEYMAP=trq (review 1)
# Pre-existing partitions are hashed before and after (the reused ESP differs; in the
# r and s scenarios the replaced or shrunk slot is left out and the ESP files are compared one by one).
# Extra knobs for unattended campaigns, all optional environment variables:
#   RO_RUN_TAG        name added to the run directory
#   RO_KEEP_UNBOOTED  keep a copy of the installed disk before its first boot
#   RO_ENFORCING      live system enforcing while the installer runs
#   RO_U_CASE         u5, u7, u8, u9: the variant (see above)
#   RO_U_CRASH_AFTER  u7 crash: the guest powers off after this table write (default 2)
#   RO_ESP_MIB        size of the pre-made ESP (t3)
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
  scripts/test-qemu-boot-menu.sh --scenario t1..t5|v1|w1|r1..r6|s1..s6|l1..l5|u1..u15 --iso PATH [options]

Options:
  --scenario NAME        t1..t5, v1, w1, r1..r6, s1..s6, l1..l5, u1..u15 (see header of this script).
  --prepare-only         build the disk image and the plan, resolve the plan with the helper's own planner and
                         stop (no ISO, RPM or KVM needed; for u1..u15).
  --iso PATH             External Compose test ISO; or set RO_ASD_TEST_ISO.
  --iso-label LABEL      Volume label for root=live:CDLABEL= when the live entry is
                         typed at the GRUB prompt; or set RO_ISO_LABEL. Default: the
                         ISO's own label (blkid), else Ro-ASD-44 (older ISOs: Fedora_Linux).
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
ISO_LABEL="${RO_ISO_LABEL:-}"
RPM_PATH=""
EXTRA_RPMS=()
MEMORY_MB=3072
CPU_COUNT=4
DISK_SIZE="64G"
INSTALL_TIMEOUT=2400
SESSION_WAIT=150
SECURE_BOOT=0
PREPARE_ONLY=0
# The target as the live system sees it. v1 puts the ISO on the first virtio slot.
LIVE_TARGET=/dev/vda

while [[ $# -gt 0 ]]; do
  case "$1" in
    --scenario) [[ $# -ge 2 ]] || fail "--scenario needs a value."; SCENARIO="$2"; shift 2 ;;
    --iso) [[ $# -ge 2 ]] || fail "--iso needs a value."; ISO_PATH="$2"; shift 2 ;;
    --iso-label) [[ $# -ge 2 ]] || fail "--iso-label needs a value."; ISO_LABEL="$2"; shift 2 ;;
    --rpm) [[ $# -ge 2 ]] || fail "--rpm needs a value."; RPM_PATH="$2"; shift 2 ;;
    --extra-rpm) [[ $# -ge 2 ]] || fail "--extra-rpm needs a value."; EXTRA_RPMS+=("$2"); shift 2 ;;
    --memory) [[ $# -ge 2 ]] || fail "--memory needs a value."; MEMORY_MB="$2"; shift 2 ;;
    --cpus) [[ $# -ge 2 ]] || fail "--cpus needs a value."; CPU_COUNT="$2"; shift 2 ;;
    --disk-size) [[ $# -ge 2 ]] || fail "--disk-size needs a value."; DISK_SIZE="$2"; shift 2 ;;
    --install-timeout) [[ $# -ge 2 ]] || fail "--install-timeout needs a value."; INSTALL_TIMEOUT="$2"; shift 2 ;;
    --session-wait) [[ $# -ge 2 ]] || fail "--session-wait needs a value."; SESSION_WAIT="$2"; shift 2 ;;
    --secure-boot) SECURE_BOOT=1; shift ;;
    --prepare-only) PREPARE_ONLY=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) fail "Unknown argument: $1" ;;
  esac
done

case "${SCENARIO}" in
  t1|t2|t3|t4|t5|v1|w1|r1|r2|r3|r4|r5|r6|s1|s2|s3|s4|s5|s6|l1|l2|l3|l4|l5|u1|u2|u3|u4|u5|u6|u7|u8|u9|u10|u11|u12|u13|u14|u15|u16|u17) ;;
  *) fail "--scenario must be one of t1..t5, v1, w1, r1..r6, s1..s6, l1..l5, u1..u17. Got: ${SCENARIO:-<none>}" ;;
esac
# u scenarios: the variant, checked here so a typo never runs half a campaign.
U_CASE="${RO_U_CASE:-}"
case "${SCENARIO}:${U_CASE}" in
  u5:|u5:all) U_CASE=all ;;
  u5:ntfs|u5:ext4|u5:btrfs|u5:xfs) ;;
  u7:|u7:plain) U_CASE=plain ;;
  u7:crash) ;;
  u8:mbr|u8:lvm|u8:lvmkeep|u8:luks|u8:hiber) ;;
  u9:4k|u9:clone|u9:ntfs) ;;
  u15:|u15:empty) U_CASE=empty ;;
  u15:file|u15:dirty|u15:xfs|u15:btrfs|u15:boot) ;;
  u[1-4]:|u6:|u10:|u11:|u12:|u13:|u14:|u16:|u17:) ;;
  u16:tr) ;;
  u*) fail "${SCENARIO}: RO_U_CASE '${U_CASE}' is not a variant of this scenario (see the header)." ;;
esac
# Real Windows hardware model (SATA, TPM, 4 MiB OVMF): w1 and r1.
WINHW=0
[[ ${SCENARIO} =~ ^(w1|r1|s1|s2|s5|u4)$ || ${SCENARIO}:${U_CASE} == u8:hiber ]] && WINHW=1
# RO_SATA=1 (t1, r6): the target is a SATA disk, /dev/sda. grub2-mkconfig writes other lines for it than for virtio
# or NVMe ("set root='hd0,gpt2'" and a search with hints), so r6 must start from a t1 disk that was installed this way.
SATA=${RO_SATA:-0}
if [[ ${SATA} != 0 ]]; then
  [[ ${SATA} == 1 && ${SCENARIO} =~ ^(t1|r6)$ ]] || fail "RO_SATA=1 is for t1 and r6 only."
  LIVE_TARGET=/dev/sda
fi
# 4096-byte logical sectors (u9:4k): the disk is a virtio-blk device with that block size; offline readers get the size.
DISK_SECTOR=512
[[ ${SCENARIO}:${U_CASE} == u9:4k ]] && DISK_SECTOR=4096
export RO_DISK_SECTOR=${DISK_SECTOR}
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
  r6) REPL_N=3; REPL_SYSTEMS=linux; REPL_DRIVER="--replace-number 3 --expect-leftover fedora=hide" ;;
esac
# Partitions named RoASD_Boot after the install: r6 keeps the old one (slot 2), the new one has the highest slot.
BOOT_PARTS=1; [[ ${SCENARIO} != r6 ]] || BOOT_PARTS=2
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
if (( ! PREPARE_ONLY )); then
[[ -n "${ISO_PATH}" ]] ||
  fail "An external Compose-produced test ISO is required. Pass --iso PATH or set RO_ASD_TEST_ISO."
[[ -f "${ISO_PATH}" && -r "${ISO_PATH}" ]] || fail "ISO not found or unreadable: ${ISO_PATH}"
ISO_PATH="$(cd "$(dirname "${ISO_PATH}")" && pwd)/$(basename "${ISO_PATH}")"
# Typed at the GRUB prompt as root=live:CDLABEL=: Compose ISOs say Ro-ASD-44
# since Ro-image-compose PR #36, older ones Fedora_Linux.
[[ -n "${ISO_LABEL}" ]] || ISO_LABEL="$(blkid -p -o value -s LABEL "${ISO_PATH}" 2>/dev/null || true)"
[[ -n "${ISO_LABEL}" ]] || ISO_LABEL=Ro-ASD-44
[[ "${ISO_LABEL}" =~ ^[A-Za-z0-9_.-]{1,32}$ ]] || fail "--iso-label must be [A-Za-z0-9_.-]{1,32}. Got: ${ISO_LABEL}"
if [[ -z "${RPM_PATH}" && -f "${REPO_ROOT}/rpm-outputs/latest-rpm-path.txt" ]]; then
  RPM_PATH="$(head -n 1 "${REPO_ROOT}/rpm-outputs/latest-rpm-path.txt")"
fi
[[ -n "${RPM_PATH}" && -f "${RPM_PATH}" ]] || fail "RPM not found; build with scripts/01-build-rpm.sh or pass --rpm PATH."
[[ -r /dev/kvm && -w /dev/kvm ]] || fail "KVM is required (/dev/kvm)."
fi
for cmd in qemu-system-x86_64 python3 sfdisk truncate debugfs; do
  (( PREPARE_ONLY )) && [[ ${cmd} == qemu-system-x86_64 ]] && continue
  command -v "${cmd}" >/dev/null 2>&1 || fail "${cmd} not found."
done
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
[[ -n "${OVMF_CODE}" ]] || (( PREPARE_ONLY )) || fail "${CODE_NAME}/${VARS_NAME} not found (edk2-ovmf)."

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
# s6 and l5 boot the live ISO twice; phase 2 is the reinstall. u7 crash does the same after a power cut.
PHASE=1
TWO_PHASE=0
[[ ${SCENARIO} =~ ^(s6|l5)$ || ${SCENARIO}:${U_CASE} == u7:crash ]] && TWO_PHASE=1

# Manual v2 (u1..u15): what the driver plans and what the booted system must show (the plan itself is written
# with the disk, see write_u_plan). FH_SKIP: the pre-existing slots the plan changes (left out of the byte compare).
U_MENU=hidden; U_ROOT=btrfs; U_SWAPS=0; U_SYSTEMS=none; U_MOUNTS="/:btrfs /boot:ext4 /boot/efi:vfat"
# U_NOBOOT=1: the plan has no /boot partition (u11..u13); /boot is a directory of the root.
U_NOBOOT=0
U_DRIVER_EXTRA="--expect-erased ''"; U_FSTAB_RE=(); U_FSTAB_ABSENT=(); FH_SKIP=""; U_TRAP=""
# U_SUBVOLUMES: the plan's own subvolume list (JSON, u14); U_SUBVOLUME_NAMES: the top-level names the booted system must show.
U_SUBVOLUMES=""; U_SUBVOLUME_NAMES=""
# U_LUKS (phase 2a / F): which mount point is encrypted (u16 /, u17 /home); LUKS_TEST_PASSPHRASE must equal the driver's
# (lower-case letters without i and digits: the same keys in the US and Turkish Q console keymaps).
U_LUKS=""
LUKS_TEST_PASSPHRASE=rotestluks2026
# u15: the UUID of the old empty file system kept as the root or /boot (phase 2a / D); it must survive the install.
# U15_FS: its file system, U15_AT: where the plan keeps it.
U15_ROOT_UUID=6a2f4c1e-15d0-4e2b-9c3a-7b8d9e0f1a2b
U15_FS=ext4; U15_AT=/
case "${SCENARIO}:${U_CASE}" in u15:xfs) U15_FS=xfs ;; u15:btrfs) U15_FS=btrfs ;; u15:boot) U15_AT=/boot ;; esac
case "${SCENARIO}:${U_CASE}" in
  u1:*) U_SWAPS=1; U_MOUNTS="${U_MOUNTS} /var:ext4 /tmp:xfs"; U_FSTAB_RE=('^(UUID|PARTUUID)=[^ ]+ +none +swap ' '^(UUID|PARTUUID)=[^ ]+ +/tmp +xfs ') ;;
  u2:*) U_ROOT=ext4; U_MOUNTS="/:ext4 /boot:ext4 /boot/efi:vfat" ;;
  u3:*) U_ROOT=xfs; U_MOUNTS="/:xfs /boot:ext4 /boot/efi:vfat" ;;
  u4:*) U_MENU=visible; U_SYSTEMS=windows; FH_SKIP=3 ;;
  u5:all) FH_SKIP='2|3|4|5|6|7|8|9' ;;
  u5:ntfs) FH_SKIP='2|3' ;;
  u5:ext4) FH_SKIP='4|5' ;;
  u5:btrfs) FH_SKIP='6|7' ;;
  u5:xfs) FH_SKIP='8|9' ;;
  u6:*) U_SYSTEMS=any; FH_SKIP='2|3'; U_MOUNTS="${U_MOUNTS} /home:ext4"; U_DRIVER_EXTRA="--confirm-erase --expect-erased 2:linux"
        U_FSTAB_RE=('^(UUID|PARTUUID)=[^ ]+ +/home +ext4 ') ;;
  u7:*) FH_SKIP='2|3|4'; [[ ${U_CASE} != crash ]] || { U_TRAP="${RO_U_CRASH_AFTER:-2}"; EXPECT_KILL=trap; } ;;
  u8:mbr) U_SYSTEMS=any; U_DRIVER_EXTRA="--expect-refusal erase_systems --list-erased" ;;
  u8:lvm) U_SYSTEMS=any; U_DRIVER_EXTRA="--expect-refusal lvm_raid:2" ;;
  u8:luks) U_SYSTEMS=any; U_DRIVER_EXTRA="--expect-refusal unreadable:2" ;;
  u8:lvmkeep) U_SYSTEMS=any; U_DRIVER_EXTRA="--expect-erased '' --expect-install-failure" ;;
  u8:hiber) U_SYSTEMS=windows; U_DRIVER_EXTRA="--expect-refusal hibernated:3" ;;
  u9:clone) FH_SKIP='2|3'; U_MOUNTS="${U_MOUNTS} /home:ext4 /data:ext4"
        U_FSTAB_RE=('^PARTUUID=[^ ]+ +/home +ext4 ' '^PARTUUID=[^ ]+ +/data +ext4 ')
        U_FSTAB_ABSENT=('^UUID=3b1f0a52-9b7e-4c9a-8d21-9a4c7e5b1f77 ') ;;
  u9:ntfs) U_MOUNTS="${U_MOUNTS} /windata:ntfs3"; U_FSTAB_RE=(' /windata +ntfs3 [^ ]*\bro\b' ' /windata +ntfs3 [^ ]*\bnofail\b') ;;
  # u10: the old Fedora on this disk is what the scan must find (and the plan then erases).
  u10:*) U_SYSTEMS=linux; FH_SKIP='2|3'
        U_DRIVER_EXTRA="--confirm-erase --expect-erased 2:linux,3:linux --expect-reuses-esp-fedora" ;;
  # u11: a Btrfs root without /boot always gets a visible menu (review decision a).
  u11:*) U_NOBOOT=1; U_MENU=visible; U_MOUNTS="/:btrfs /boot/efi:vfat"; U_FSTAB_ABSENT=(' /boot +') ;;
  u12:*) U_NOBOOT=1; U_ROOT=ext4; U_MOUNTS="/:ext4 /boot/efi:vfat"; U_FSTAB_ABSENT=(' /boot +') ;;
  u13:*) U_NOBOOT=1; U_ROOT=xfs; U_MOUNTS="/:xfs /boot/efi:vfat"; U_FSTAB_ABSENT=(' /boot +') ;;
  # u14: exactly the planned subvolume lines, each with the root row's options (no compress): a subvolume's own
  # compression is only its root directory's property (G/E review E1).
  u14:*) U_MOUNTS="${U_MOUNTS} /srv/data:btrfs /var/log:btrfs /var/cache:btrfs /var/tmp:btrfs"
        U_FSTAB_RE=('^UUID=[^ ]+ +/srv/data +btrfs +defaults,noatime,subvol=data +0 0$'
                    '^UUID=[^ ]+ +/var/tmp +btrfs +defaults,noatime,subvol=var_tmp +0 0$'
                    '^UUID=[^ ]+ +/var/cache +btrfs +defaults,noatime,subvol=cache +0 0$'
                    '^UUID=[^ ]+ +/ +btrfs +defaults,noatime,subvol=root +0 0$')
        U_FSTAB_ABSENT=(' /home +' 'subvol=home' 'subvol=scratch' 'subvol=var_cache' 'compress')
        U_SUBVOLUMES='[{"name":"root","mountPoint":"/","compress":null},{"name":"data","mountPoint":"/srv/data","compress":"zstd"},{"name":"scratch","mountPoint":null,"compress":null},{"name":"var_log","mountPoint":"/var/log","compress":null},{"name":"cache","mountPoint":"/var/cache","compress":null},{"name":"var_tmp","mountPoint":"/var/tmp","compress":"none"}]'
        U_SUBVOLUME_NAMES='cache data root scratch var_log var_tmp' ;;
  # u16/u17: the encrypted file system is named by its own UUID in fstab (the mapper's file system).
  u16:*) U_LUKS=/ ;;
  u17:*) U_LUKS=/home; U_MOUNTS="${U_MOUNTS} /home:ext4"; U_FSTAB_RE=('^UUID=[^ ]+ +/home +ext4 +defaults +1 2$') ;;
  # u15: the kept empty ext4 root keeps its UUID; no nofail on a system mount.
  u15:empty) U_ROOT=ext4; U_MOUNTS="/:ext4 /boot:ext4 /boot/efi:vfat"; FH_SKIP='1'
        U_FSTAB_RE=("^UUID=${U15_ROOT_UUID} +/ +ext4 +defaults,noatime +1 1\$")
        U_FSTAB_ABSENT=(' / +ext4 +[^ ]*nofail') ;;
  u15:xfs) U_ROOT=xfs; U_MOUNTS="/:xfs /boot:ext4 /boot/efi:vfat"; FH_SKIP='1'
        U_FSTAB_RE=("^UUID=${U15_ROOT_UUID} +/ +xfs +defaults,noatime +0 0\$")
        U_FSTAB_ABSENT=(' / +xfs +[^ ]*nofail') ;;
  u15:btrfs) FH_SKIP='1'
        U_FSTAB_RE=("^UUID=${U15_ROOT_UUID} +/ +btrfs +defaults,noatime,subvol=root +0 0\$")
        U_FSTAB_ABSENT=(' / +btrfs +[^ ]*nofail') ;;
  u15:boot) FH_SKIP='1'
        U_FSTAB_RE=("^UUID=${U15_ROOT_UUID} +/boot +ext4 +defaults +1 2\$")
        U_FSTAB_ABSENT=(' /boot +ext4 +[^ ]*nofail') ;;
  u15:file|u15:dirty) U_ROOT=ext4; U_DRIVER_EXTRA="--expect-refusal kept_not_empty:1" ;;
esac

u_boot_prefix() {
  # /boot as GRUB sees it on the file system it reads /boot from (what Fedora's grub2-mkrelpath /boot prints there):
  # '' on a separate /boot; /root/boot inside a Btrfs root's `root` subvolume; /boot inside an ext4 or XFS root.
  if (( ! U_NOBOOT )); then printf ''; elif [[ ${U_ROOT} == btrfs ]]; then printf '/root/boot'; else printf '/boot'; fi
}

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
  # t5 live steps: with a bootindex on the CD only, OVMF deletes the disk's boot options.
  [[ -z "${DISK_BOOTINDEX:-}" ]] || drives=(-drive "file=${DISK1},format=raw,if=none,id=d1,cache=unsafe"
    -device "virtio-blk-pci,drive=d1,bootindex=${DISK_BOOTINDEX}")
  (( DISK_SECTOR == 512 )) || drives=(-drive "file=${DISK1},format=raw,if=none,id=d1,cache=unsafe"
    -device "virtio-blk-pci,drive=d1,logical_block_size=${DISK_SECTOR},physical_block_size=${DISK_SECTOR}")
  # Windows has no virtio driver: its disk stays on SATA, as it was installed.
  (( ! WINHW )) || drives=(-drive "file=${DISK1},format=raw,if=none,id=d1,cache=unsafe"
    -device ide-hd,drive=d1,bus=ide.0,bootindex=1)
  (( ! SATA )) || drives=(-drive "file=${DISK1},format=raw,if=none,id=d1,cache=unsafe" -device ide-hd,drive=d1,bus=ide.0)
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
  if [[ -n "${FH_SKIP}" ]]; then grep -vE "^(${FH_SKIP}) "
  elif [[ -n "${REPL_N}" ]]; then grep -v "^${REPL_N} "; else cat; fi
}

foreign_hash() {
  # foreign_hash LABEL: sha256 and GPT row of every partition that existed
  # before the install (disk 1) and of the whole second disk.
  local out="${RUN_DIR}/foreign-$1.txt"
  python3 - "${DISK1}" "${RUN_DIR}/foreign-parts.json" > "${out}" <<'PY'
import hashlib, json, os, subprocess, sys
img, keep = sys.argv[1:]
ss = int(os.environ.get('RO_DISK_SECTOR', '512'))
run = subprocess.run(['sfdisk', '--sector-size', str(ss), '-J', img], capture_output=True, text=True)
now = json.loads(run.stdout)['partitiontable']['partitions'] if run.returncode == 0 and run.stdout else []
if not os.path.exists(keep): json.dump(now, open(keep, 'w'))
rows = {p['node']: p for p in now}
for p in json.load(open(keep)):
    h = hashlib.sha256()
    with open(img, 'rb') as f:
        f.seek(p['start'] * ss); left = p['size'] * ss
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
  # Byte offset of the installed system's RoASD_Boot (the last one, see BOOT_PARTS) on the disk 1 image.
  python3 - "${DISK1}" "${BOOT_PARTS}" <<'PY'
import json, os, subprocess, sys
table = json.loads(subprocess.run(['sfdisk', '--sector-size', os.environ.get('RO_DISK_SECTOR', '512'), '-J', sys.argv[1]], capture_output=True, check=True, text=True).stdout)
parts = [p for p in table['partitiontable']['partitions'] if p.get('name') == 'RoASD_Boot']
if len(parts) == int(sys.argv[2]) and parts[-1]['type'].upper() == '0FC63DAF-8483-4772-8E79-3D69D8477DE4':
    print(parts[-1]['start'] * table['partitiontable'].get('sectorsize', 512))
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
    [ \$(printf '%s\n' \"\$boot\" | grep -c .) -eq ${BOOT_PARTS} ] || exit 1
    boot=\$(printf '%s\n' \"\$boot\" | sort -V | tail -n 1)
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
  # The replace scenarios reuse the disk's ESP (any size) except r5, which gets a new one.
  [[ ! ${SCENARIO} =~ ^(r[1246]|s[15]|l1)$ ]] || esp_row="[^ ]+ c12a7328-f81f-11d2-ba4b-00a0c93ec93b vfat [0-9.]+[MG]"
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

check_new_boot() {
  # r6: the running system uses its own new /boot (slot 4), and EFI/fedora names that one, not the old slot 2.
  local out="${RUN_DIR}/r6-boot.txt"
  guest_to "${out}" 60 "echo \"mounted \$(findmnt -rno SOURCE --mountpoint /boot)\"; echo \"new \$(findmnt -rno UUID --mountpoint /boot)\"
    echo \"old \$(blkid -p -o value -s UUID ${LIVE_TARGET}2)\"; efibootmgr | sed 's/^/nvram /'" || true
  # The guest agent may not read the ESP (SELinux): the stub is read from the disk image (the ESP is slot 1).
  MTOOLS_SKIP_CHECK=1 mtype -i "${DISK1}@@$(( $(part_geom "${DISK1}" 1 | cut -d' ' -f1) * 512 ))" ::/EFI/fedora/grub.cfg | sed 's/^/stub /' >> "${out}" || true
  local new old
  new="$(sed -n 's/^new //p' "${out}")"; old="$(sed -n 's/^old //p' "${out}")"
  if [[ -n ${new} && -n ${old} && ${new} != "${old}" ]] && grep -qx "mounted ${LIVE_TARGET}4" "${out}" &&
      grep -q "^stub search .*${new}" "${out}" && ! grep -q "^stub .*${old}" "${out}"; then
    record PASS "r6: the new system runs from its own /boot and EFI/fedora names it"
  else record FAIL "r6: /boot or the EFI/fedora stub is not the new one (r6-boot.txt)"; fi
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
kept = {(p['start'], p['size']) for p in old if p is not repl[0]}
by = {p.get('name'): p for p in now if (p['start'], p['size']) not in kept}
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
  dd if="${DISK1}" of="${scratch}" bs=4M iflag=skip_bytes,count_bytes skip=$((start * 512)) count=$((size * 512)) conv=sparse status=none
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
  keys --text "linux (\$root)/boot/x86_64/loader/linux quiet root=live:CDLABEL=${ISO_LABEL} rd.live.image enforcing=0" --enter; sleep 1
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
    r?) mode="replace ${REPL_DRIVER}"; expect=${REPL_SYSTEMS} ;;
    u[0-9]|u[1-9][0-9]) mode="manual-v2 --v2-plan ${GUEST_STAGE}/$([[ ${PHASE} == 2 ]] && echo v2-plan2.json || echo v2-plan.json) ${U_DRIVER_EXTRA}"; expect=${U_SYSTEMS} ;;
    [sl]?) mode="shrink ${REPL_DRIVER}"; expect=${REPL_SYSTEMS}
      # The second live boot of s6 and l5 must find the interrupted shrink and resume it.
      [[ ! ${SCENARIO} =~ ^(s6|l5)$ || ${PHASE} != 2 ]] || mode="${mode} --expect-state resumable" ;;
  esac
  # The helper refuses to run while any mount with unknown backing storage
  # (the 9p share) exists, so stage everything in tmpfs and unmount first.
  guest 300 "mkdir -p ${HOST_MOUNT} ${GUEST_STAGE} && mount -t 9p -o trans=virtio hostshare ${HOST_MOUNT} &&
    cp ${HOST_MOUNT}/${RUN_REL}/ro-installer.rpm ${HOST_MOUNT}/scripts/qemu-helper-driver.py ${GUEST_STAGE}/ &&
    { cp ${HOST_MOUNT}/${RUN_REL}/v2-plan.json ${HOST_MOUNT}/${RUN_REL}/v2-plan2.json ${HOST_MOUNT}/${RUN_REL}/sfdisk-trap.sh ${GUEST_STAGE}/ 2>/dev/null || true; } &&
    mkdir -p ${GUEST_STAGE}/extra && cp -r ${HOST_MOUNT}/${RUN_REL}/extra-rpms/. ${GUEST_STAGE}/extra/ &&
    umount ${HOST_MOUNT} &&
    for pkg in ${GUEST_STAGE}/extra/*.rpm; do
      [ -f \"\$pkg\" ] || continue
      # The live session may still hold the RPM lock (PackageKit): 10 tries, 6 s apart, like the installer RPM below.
      echo RO_EXTRA_RPM_CHECK; if rpm -K \"\$pkg\"; then sig=; else echo RO_EXTRA_RPM_UNVERIFIED; sig=--nosignature; fi
      ok=0; for try in 1 2 3 4 5 6 7 8 9 10; do rpm -Uvh \$sig \"\$pkg\" && { ok=1; break; }; sleep 6; done
      [ \$ok = 1 ] || exit 1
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
  if [[ ${SCENARIO} =~ ^(r[1-6]|s[1346]|l[125]|u[1-79]|u1[0-5])$ && ${PHASE} == 1 ]]; then
    esp_manifest before || record FAIL "${SCENARIO}: the ESP could not be listed before the install"
  fi
  if [[ ${SCENARIO} =~ ^(s6|l5)$ && ${PHASE} == 1 ]]; then
    # A disposable live overlay: the first sfdisk write to a single entry (-N, the shrunk partition's new
    # end) powers the guest off at once, after the resize CLI has already reported success.
    guest 60 "echo 1 > /proc/sys/kernel/sysrq && mv /usr/sbin/sfdisk /usr/sbin/sfdisk.real &&
      printf '%s\n' '#!/bin/sh' 'case \" \$* \" in *\" -N \"*) echo RO_S6_TRAP > /dev/ttyS0; sync; echo o > /proc/sysrq-trigger; sleep 600;; esac' 'exec /usr/sbin/sfdisk.real \"\$@\"' > /usr/sbin/sfdisk &&
      chmod 755 /usr/sbin/sfdisk && cat /usr/sbin/sfdisk" || fail "could not install the s6 sfdisk trap."
  fi
  if [[ -n "${U_TRAP}" && ${PHASE} == 1 ]]; then
    # A disposable live overlay: the U_TRAP-th write of a table step (sfdisk on the writer's /proc/self/fd/N) powers
    # the guest off at once, after that sfdisk has succeeded. The dry runs on the scratch image do not count.
    guest 60 "echo 1 > /proc/sys/kernel/sysrq && mv /usr/sbin/sfdisk /usr/sbin/sfdisk.real &&
      cp ${GUEST_STAGE}/sfdisk-trap.sh /usr/sbin/sfdisk && chmod 755 /usr/sbin/sfdisk && rm -f /run/ro-trap-count && cat /usr/sbin/sfdisk" ||
      fail "could not install the sfdisk trap."
  fi
  if [[ ${SCENARIO}:${U_CASE} =~ ^u8:(lvm|lvmkeep|luks)$ ]]; then
    # The fake LVM label / the LUKS header must look like the real thing to blkid, or this refusal proves nothing.
    guest_to "${RUN_DIR}/u8-blkid.txt" 60 "blkid -p -o value -s TYPE ${LIVE_TARGET}2" || true
    if grep -aqE '^(LVM2_member|crypto_LUKS)$' "${RUN_DIR}/u8-blkid.txt"; then record PASS "${SCENARIO} ${U_CASE}: blkid in the live system recognises the prepared partition ($(head -n 1 "${RUN_DIR}/u8-blkid.txt"))"
    else record FAIL "${SCENARIO} ${U_CASE}: HARNESS: blkid does not recognise the prepared partition (u8-blkid.txt); the refusal below proves nothing"; fi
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
  # u16 tr (review 1): the live session's X layout is Turkish Q, as localed keeps it.
  [[ ${SCENARIO}:${U_CASE} != u16:tr ]] || guest 60 "localectl set-x11-keymap tr && cat /etc/X11/xorg.conf.d/00-keyboard.conf" ||
    record FAIL "u16 tr: the live X layout could not be set to tr"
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
  # A QEMU that was killed or powered off may still be exiting (VM triage hl5/s6): give it up to 60 s before the test.
  if [[ ${EXPECT_KILL} == trap || ${EXPECT_KILL} == copy ]] && [[ -n "${QEMU_PID}" ]]; then wait_qemu_exit 60 || true; fi
  if [[ -n "${EXPECT_KILL}" ]] && { [[ -z "${QEMU_PID}" ]] || ! kill -0 "${QEMU_PID}" 2>/dev/null; }; then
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
    record PASS "install: $(grep -aE 'INSTALL_OK|DESCRIBE_OK|REFUSED_INSTALL|INSTALL_REFUSED' "${RUN_DIR}/driver-qga.log" | tail -n 1)"
  elif grep -aq 'progress stage=9' "${RUN_DIR}/driver-qga.log" &&
      grep -aq 'RO_DRIVER FAIL' "${RUN_DIR}/driver-qga.log"; then
    # Stages 1-8 (incl. post-install validation) passed and only the cleanup
    # stage failed: keep the failure on record but still grade the boot.
    record FAIL "install: stage 9 (cleanup) failed after stages 1-8 succeeded: $(grep -aE 'FAIL' "${RUN_DIR}/driver-qga.log" | tail -n 1)"
    record INFO "install: continuing to the boot checks; mounts left behind are in mount-watch.log"
  else
    record FAIL "install: $(grep -aE 'FAIL|INSTALL_OK' "${RUN_DIR}/driver-qga.log" | tail -n 1)"
    # The helper's failure detail: the failing program's last lines and/or the
    # engine's reason for a failed check (stage 8 verifications run no command).
    local detail
    while IFS= read -r detail; do record INFO "failure detail: ${detail}"; done \
      < <(grep -a '^RO_DRIVER DETAIL' "${RUN_DIR}/driver-qga.log" | sed 's/^RO_DRIVER //')
    # Evidence for a failed install: what is still mounted, then flush and
    # power off cleanly so the installed disk can be inspected offline.
    guest 60 "sync" || true
    if [[ ${SCENARIO} =~ ^u ]]; then
      # The v1 probe expects a 512 MiB ESP and a Btrfs root/subvol=root; v2 layouts differ.
      live_probe_v2 "after-failed-install" || true
      u_failed_target_dump || true
    else
      live_grubenv "after-failed-install" || true
    fi
    qga --timeout 30 submit /bin/sh -c 'sleep 2; /usr/bin/systemctl poweroff -f' >> "${QGA_LOG}" 2>&1 || true
    wait_qemu_exit 120 || true
    read_grubenv "after-failed-install" || true
    return 1
  fi
  record INFO "detected: $(grep -a 'SYSTEMS_OK' "${RUN_DIR}/driver-qga.log" | tail -n 1)"
  if [[ ${SCENARIO} =~ ^(r3|s2|l3|l4|u8)$ || ${SCENARIO}:${U_CASE} =~ ^u15:(file|dirty)$ ]]; then
    # Refused before any write: nothing else to do in the live system (the plan line is not expected either).
    case "${SCENARIO}" in r3) ;; u8|u15) check_u8_log ;; *) check_refusal_log ;; esac
    guest 60 "sync" || true
    qga --timeout 30 submit /bin/sh -c 'sleep 2; /usr/bin/systemctl poweroff' >> "${QGA_LOG}" 2>&1 || true
    wait_qemu_exit 180 || fail "Live VM did not power off."
    return 0
  fi
  if [[ ${SCENARIO} =~ ^u ]]; then live_probe_v2 "after-install" || true; u_live_checks; [[ -z ${U_LUKS} ]] || u_luks_console
  else live_grubenv "after-install" || true; check_live_leftovers "after-install"; fi
  if [[ ${SCENARIO} =~ ^(u[1-79]|u1[0-5])$ ]]; then
    esp_manifest after || record FAIL "${SCENARIO}: the ESP could not be listed after the install"
    check_esp_manifest
    save_driver_serial "phase${PHASE}"
  fi
  if [[ ${SCENARIO} =~ ^r[1-6]$ ]]; then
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

check_live_leftovers() {
  # What the live session changed must not reach the installed system (beta audit B-01, B-03, B-11, B-12, B-26).
  # Read from the live guest (permissive) on the fresh root: in the booted system SELinux confines the guest agent,
  # which then has no systemctl or rpm, and every "is not there" check would pass for nothing.
  # One "ok|bad NAME" line per check; NAMES must all be there, so a script that died early never passes.
  local label="$1" out="${RUN_DIR}/live-leftovers-$1.txt" name
  local names=(readable root-locked firstboot services rtcsync chrony-verify markers packages modes)
  guest_to "${out}" 90 "say() { if [ \$1 = 0 ]; then echo \"ok \$2\"; else echo \"bad \$2\"; fi; }
    t=/run/ro-left-probe; mkdir -p \$t; root=\$(lsblk -nrpo NAME,PARTLABEL ${LIVE_TARGET} | awk '\$2==\"RoASD_Root\"{print \$1}')
    mount -o ro,subvol=root \"\$root\" \$t || exit 1
    rpm --root \$t -q systemd chrony && [ -d \$t/var/lib/systemd ] && [ -s \$t/etc/chrony.conf ]; say \$? readable
    [ \"\$(awk -F: '\$1==\"root\"{print substr(\$2,1,1)}' \$t/etc/shadow)\" = '!' ] && grep -q '^root:x:' \$t/etc/passwd; say \$? root-locked
    [ ! -e \$t/var/lib/ro-store/firstboot ]; say \$? firstboot
    r=0; for u in crond atd abrtd mdmonitor; do s=\$(systemctl --root=\$t is-enabled \$u.service); echo \"\$u \$s\"; [ \"\$s\" = enabled ] || r=1; done; say \$r services
    grep -qx rtcsync \$t/etc/chrony.conf; say \$? rtcsync
    ! rpm --root \$t -V chrony | grep -E '^..5.* /etc/chrony.conf'; say \$? chrony-verify
    r=0; for f in /.liveimg-configured /.liveimg-late-configured /etc/sysconfig/livesys /etc/sysconfig/livesys.rpmsave /var/lib/livesys; do [ ! -e \$t\$f ] || { r=1; echo \"left \$f\"; }; done; say \$r markers
    ! rpm --root \$t -q livesys-scripts && ! rpm --root \$t -q dracut-live; say \$? packages
    [ \"\$(stat -c %a \$t/etc/fstab \$t/etc/kernel/cmdline | sort -u)\" = 644 ]; say \$? modes
    umount \$t" || true
  for name in "${names[@]}"; do
    if grep -qx "ok ${name}" "${out}"; then record PASS "${label}: live leftovers: ${name}"
    else record FAIL "${label}: live leftovers: ${name} (see ${out})"; fi
  done
}

check_hidden_boot() {
  local label="$1"
  # u11..u13 have no /boot partition to read offline; live_probe_v2 read the file on the root.
  (( U_NOBOOT )) || read_grubenv "before-${label}" || true
  boot_installed "${label}"
  wait_booted "${label}" || return 1
  guest_to "${RUN_DIR}/grubenv-guest-${label}.txt" 60 "stat -c '%F %s %n' /boot/grub2/grubenv; findmnt -rn -o SOURCE,FSTYPE,TARGET --mountpoint /boot; echo \"### devs \$(stat -c %d /) \$(stat -c %d /boot)\"; echo '### file'; tr -d '#' < /boot/grub2/grubenv; echo '### grub2-editenv list'; grub2-editenv - list" || true
  BOOTED_ENV_VALUES="$(parse_env_values "${RUN_DIR}/grubenv-guest-${label}.txt")"
  record INFO "grubenv ${label} (booted guest: file + grub2-editenv list): ${BOOTED_ENV_VALUES}"
  local passes
  passes="$(grep -ac 'BdsDxe: starting Boot' "${BOOT_SERIAL}" || true)"
  if [[ "${passes}" == 1 ]]; then
    record PASS "${label}: one firmware pass (no automatic restart)"
  else
    record FAIL "${label}: ${passes} firmware passes on serial (expected 1)"
  fi
  if (( U_NOBOOT )); then
    # u11..u13: /boot is a directory of the root (same device, no mount); a Btrfs root keeps blsdir (and env_block).
    if [[ ${U_ROOT} == btrfs ]]; then
      [[ " ${BOOTED_ENV_VALUES} " == *" blsdir=/root/boot/loader/entries "* ]] &&
        record PASS "${label}: grubenv blsdir=/root/boot/loader/entries" || record FAIL "${label}: grubenv blsdir missing or wrong"
    else
      check_plain_env "grubenv ${label} (booted)" "${BOOTED_ENV_VALUES}"
    fi
    if ! grep -qE ' /boot$' "${RUN_DIR}/grubenv-guest-${label}.txt" && grep -aqE '^### devs ([0-9]+) \1$' "${RUN_DIR}/grubenv-guest-${label}.txt"; then
      record PASS "${label}: /boot is a directory of the root file system (no mount, same device)"
    else
      record FAIL "${label}: /boot is a mount or another device (grubenv-guest-${label}.txt)"
    fi
  else
  check_plain_env "grubenv ${label} (booted)" "${BOOTED_ENV_VALUES}"
  # grep, not a fixed line: grub2-editenv warnings on stderr may come first.
  if grep -qE '^/dev/[sv]da[0-9]+ ext4 /boot$' "${RUN_DIR}/grubenv-guest-${label}.txt"; then
    record PASS "${label}: /boot is the ext4 partition"
  else
    record FAIL "${label}: /boot is not mounted from an ext4 partition"
  fi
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
  if [[ ${SCENARIO} =~ ^(r1|s1|u4)$ ]]; then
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
    if wait_serial "${BOOT_SERIAL}" 'RO_WINDOWS_UP' $([[ ${SCENARIO} =~ ^(s|u4) ]] && echo 1200 || echo 420); then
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

t5_entries() {
  # t5_entries FILE: "<Boot####> <label>" of every entry that starts exactly \EFI\fedora\shimx64.efi
  # from a GPT partition (not the live medium's CD-ROM entry).
  python3 - "$1" <<'PY'
import re, sys
for line in open(sys.argv[1], 'rb').read().decode('utf-8', 'replace').splitlines():
    m = re.match(r'^Boot([0-9A-F]{4})[* ] (.*?)\t(.*)$', line.rstrip())
    if m and re.search(r'HD\([^)]*\)/(File\()?\\EFI\\fedora\\shimx64\.efi\)?$', m.group(3), re.I):
        print(m.group(1), m.group(2))
PY
}

t5_check() {
  # t5_check LABEL WANT: roasd = one Ro-ASD entry and no Fedora entry for the installed shim;
  # fedora = the control: a Fedora entry for it exists. The installed system's qemu-ga is
  # confined by SELinux: it may read the firmware variables, nothing on the ESP.
  local label="$1" want="$2" file="${RUN_DIR}/nvram-$1.txt" entries roasd fedora
  guest_to "${file}" 60 "efibootmgr -v" || { record FAIL "${label}: efibootmgr -v failed in the guest"; return 1; }
  entries="$(t5_entries "${file}")"
  record INFO "${label}: entries for the installed shim: $(printf '%s' "${entries}" | tr '\n' ';')"
  record INFO "${label}: every Fedora entry: $(grep -aE '^Boot[0-9A-F]{4}[* ] Fedora' "${file}" | tr '\t\n' ' ;' | cut -c1-400)"
  roasd="$(printf '%s\n' "${entries}" | grep -c ' Ro-ASD$' || true)"
  fedora="$(printf '%s\n' "${entries}" | grep -ciE ' fedora( linux)?$' || true)"
  if [[ ${want} == fedora ]]; then
    (( fedora >= 1 )) && record PASS "${label}: control: the stock CSV made shim's fallback add a Fedora entry" ||
      record FAIL "${label}: control: no Fedora entry, the fallback did not run (nvram-${label}.txt)"
    return 0
  fi
  [[ ${roasd} == 1 ]] && record PASS "${label}: exactly one Ro-ASD entry for \\EFI\\fedora\\shimx64.efi" ||
    record FAIL "${label}: ${roasd} Ro-ASD entries for \\EFI\\fedora\\shimx64.efi (nvram-${label}.txt)"
  [[ ${fedora} == 0 ]] && record PASS "${label}: no Fedora entry for the installed shim" ||
    record FAIL "${label}: ${fedora} Fedora entries for the installed shim (nvram-${label}.txt)"
}

t5_live() {
  # t5_live LABEL SCRIPT: boot the live ISO beside the installed disk (/dev/vda there), run
  # SCRIPT as root (enforcing=0, unconfined guest agent), output to LABEL.txt, power off.
  local label="$1" serial="${RUN_DIR}/serial-$1.log" rc=0
  info "Booting the live ISO (${label})."
  # The variable store already starts Ro-ASD first and OVMF ignores -boot once=d:
  # the CD needs its own bootindex, and the disk one too, or OVMF prunes its entries.
  DISK_BOOTINDEX=1 start_qemu "${serial}" -drive "file=${ISO_PATH},media=cdrom,if=none,id=cd,readonly=on" \
    -device ide-cd,drive=cd,bus=ide.1,bootindex=0
  if ! wait_serial "${serial}" 'Start (Ro-ASD|Fedora)' 90; then
    record FAIL "${label}: live GRUB menu not seen on serial"
    qmp quit >/dev/null 2>&1 || true; wait_qemu_exit 30 || true
    return 1
  fi
  sleep 2
  keys --combo c; sleep 1
  keys --text "linux (\$root)/boot/x86_64/loader/linux quiet root=live:CDLABEL=${ISO_LABEL} rd.live.image enforcing=0" --enter; sleep 1
  keys --text 'initrd ($root)/boot/x86_64/loader/initrd' --enter; sleep 1
  keys --text 'boot' --enter
  if qga --timeout 420 ready >> "${QGA_LOG}" 2>&1; then
    printf '\n### guest %s (%s)\n%s\n' "$(date '+%T')" "${label}" "$2" >> "${QGA_LOG}"
    guest_to "${RUN_DIR}/${label}.txt" 120 "$2" || rc=1
  else
    record FAIL "${label}: live guest agent not ready"; rc=1
  fi
  power_off
  (( rc == 0 )) || record FAIL "${label}: the live step failed (${label}.txt)"
  return "${rc}"
}

# Live steps. The installed ESP is /dev/vda1 there; the removable path \EFI\BOOT\BOOTX64.EFI
# (shim -> fbx64.efi -> EFI/*/BOOTX64.CSV) starts once through a create-only entry: it never
# joins BootOrder, the only entries the fallback compares with.
T5_MOUNT=$(cat <<'SH'
set -e
mkdir -p /run/t5esp
mount /dev/vda1 /run/t5esp
SH
)
T5_NEXT=$(cat <<'SH'
umount /run/t5esp
# efibootmgr 18 prints the path after a tab even without -v.
pick() { efibootmgr | sed -n 's/^Boot\([0-9A-F]\{4\}\)\* ro-removable-test\(\t.*\)\{0,1\}$/\1/p' | head -n 1; }
n=$(pick)
[ -n "$n" ] || { efibootmgr -C -d /dev/vda -p 1 -L ro-removable-test -l '\EFI\BOOT\BOOTX64.EFI' >/dev/null; n=$(pick); }
[ -n "$n" ]
efibootmgr -n "$n"
echo "### next $n"
SH
)
T5_READ=$(cat <<'SH'
echo '### csv'; iconv -f UTF-16 -t UTF-8 /run/t5esp/EFI/fedora/BOOTX64.CSV
echo '### removable'; ls /run/t5esp/EFI/BOOT/
SH
)
T5_STOCK=$(cat <<'SH'
cp -f /run/t5esp/EFI/fedora/BOOTX64.CSV /run/t5esp/ro-t5-roasd.csv
{ printf '\377\376'; printf 'shimx64.efi,Fedora,,This is the boot entry for Fedora\n' | iconv -f UTF-8 -t UTF-16LE; } > /run/t5esp/EFI/fedora/BOOTX64.CSV
echo '### csv'; iconv -f UTF-16 -t UTF-8 /run/t5esp/EFI/fedora/BOOTX64.CSV
SH
)
T5_LOSE=$(cat <<'SH'
mv -f /run/t5esp/ro-t5-roasd.csv /run/t5esp/EFI/fedora/BOOTX64.CSV
echo '### csv'; iconv -f UTF-16 -t UTF-8 /run/t5esp/EFI/fedora/BOOTX64.CSV
for n in $(efibootmgr -v | sed -n 's/^Boot\([0-9A-F]\{4\}\)\* \(Ro-ASD\|Fedora\)\tHD(.*$/\1/p'); do
  efibootmgr -q -b "$n" -B; echo "### deleted $n"
done
SH
)

t5_kept() {
  # The fallback boot that follows tests an existing Ro-ASD entry only when it is still there.
  grep -aqE $'^Boot[0-9A-F]{4}\\* Ro-ASD\tHD\\(' "${RUN_DIR}/$1.txt" &&
    record PASS "$1: the Ro-ASD entry is in NVRAM before the fallback boot" ||
    record FAIL "$1: the Ro-ASD entry is gone before the fallback boot ($1.txt)"
}

scenario_t5() {
  # boot1: t1's checks, then the firmware entries the install left.
  if ! check_hidden_boot boot1; then power_off; return; fi
  t5_check boot1 roasd
  power_off
  # live1: the CSV the install wrote; BootNext -> the removable path.
  t5_live live1 "${T5_MOUNT}
${T5_READ}
${T5_NEXT}" || return
  grep -aqxF 'shimx64.efi,Ro-ASD,,This is the boot entry for Ro-ASD' "${RUN_DIR}/live1.txt" &&
    record PASS "live1: EFI/fedora/BOOTX64.CSV names Ro-ASD" ||
    record FAIL "live1: EFI/fedora/BOOTX64.CSV does not name Ro-ASD (live1.txt)"
  grep -aqix 'fbx64.efi' "${RUN_DIR}/live1.txt" && record PASS "live1: EFI/BOOT has shim's fallback (fbx64.efi)" ||
    record FAIL "live1: no EFI/BOOT/fbx64.efi, the fallback checks prove nothing"
  t5_kept live1
  # boot2: the fallback with the Ro-ASD CSV finds the Ro-ASD entry and adds nothing.
  boot_installed boot2
  if ! wait_booted boot2; then power_off; return; fi
  t5_check boot2 roasd
  grep -aq 'BdsDxe: starting Boot.*ro-removable-test' "${BOOT_SERIAL}" &&
    record PASS "boot2: the firmware started the removable path (shim fallback)" ||
    record FAIL "boot2: the removable path was not started (serial-boot2.log)"
  power_off
  # live2 -> boot3 (control): the stock CSV makes the fallback add "Fedora".
  t5_live live2 "${T5_MOUNT}
${T5_STOCK}
${T5_NEXT}" || return
  t5_kept live2
  boot_installed boot3
  if ! wait_booted boot3; then power_off; return; fi
  t5_check boot3 fedora
  power_off
  # live3 -> boot4: the Ro-ASD CSV back, the OS entries gone (as when the firmware loses
  # them): the fallback recreates the entry as "Ro-ASD".
  t5_live live3 "${T5_MOUNT}
${T5_LOSE}
${T5_NEXT}" || return
  grep -aq '^### deleted' "${RUN_DIR}/live3.txt" && record PASS "live3: the OS entries were deleted (as when the firmware loses them)" ||
    record FAIL "live3: no OS entry was there to delete (live3.txt)"
  boot_installed boot4
  if ! wait_booted boot4; then power_off; return; fi
  t5_check boot4 roasd
  power_off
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

# ---- Manual partitioning v2 (scenarios u1..u15) ------------------------------------------------------------
# The driver sends a v2 plan exactly like the GUI (probe-manual-v2, validate-manual-plan, install-manual); the
# packaged helper admits it and runs the real backend (mount, fstab, bootloader, validation = Dart stages 1-9).
# Verdicts: the disk image offline (scripts/qemu-v2-grade.py), then the installed system's own boot.

U_FILES="${RUN_DIR}/u-files.txt"
GIB=$((1024 * 1024 * 1024))

put_fs() {
  # put_fs IMAGE N FS LABEL SRC_DIR [UUID]: the file system of GPT slot N, filled from the top-level files of SRC_DIR
  # (ext4 straight into the slot, the others in a scratch volume that is copied in; no root). Hashes -> u-files.txt.
  local img="$1" n="$2" fs="$3" label="$4" src="$5" uuid="${6:-}" start size scratch="${RUN_DIR}/put-volume.img" name proto
  read -r start size < <(part_geom "${img}" "${n}") || fail "slot ${n} not in ${img}"
  case "${fs}" in
    ext4) mkfs_ext4_in "${img}" "${n}" "${label}" "${uuid:-$(cat /proc/sys/kernel/random/uuid)}" "${src}" ;;
    btrfs)
      truncate -s $((size * 512)) "${scratch}"
      mkfs.btrfs -q -f -L "${label}" --rootdir "${src}" "${scratch}" >/dev/null || fail "mkfs.btrfs failed for slot ${n}." ;;
    xfs)
      proto="${RUN_DIR}/put-proto"
      { printf '/dev/null\n0 0\nd--755 0 0\n'; for name in "${src}"/*; do printf '%s ---644 0 0 %s\n' "$(basename "${name}")" "${name}"; done; printf '$\n'; } > "${proto}"
      truncate -s $((size * 512)) "${scratch}"
      mkfs.xfs -q -f -L "${label}" -p "${proto}" "${scratch}" || fail "mkfs.xfs failed for slot ${n}." ;;
    ntfs)
      truncate -s $((size * 512)) "${scratch}"
      mkntfs -F -Q -q -L "${label}" "${scratch}" >/dev/null 2>&1 || fail "mkntfs failed for slot ${n}."
      for name in "${src}"/*; do ntfscp "${scratch}" "${name}" "/$(basename "${name}")" >/dev/null 2>&1 || fail "ntfscp could not write ${name}."; done ;;
    *) fail "put_fs: ${fs}" ;;
  esac
  if [[ -f "${scratch}" ]]; then
    dd if="${scratch}" of="${img}" bs=4M oflag=seek_bytes seek=$((start * 512)) conv=notrunc,sparse status=none
    rm -f "${scratch}" "${proto:-}"
  fi
  while IFS= read -r name; do
    printf '%s %s %s %s\n' "${n}" "${fs}" "$(sha256sum < "${src}/${name}" | cut -d' ' -f1)" "/${name}" >> "${U_FILES}"
  done < <(cd "${src}" && find . -type f -printf '%P\n' | sort)
}

u_data_dir() {
  # u_data_dir DIR MIB: a random big file and a small text file
  mkdir -p "$1"; head -c $(( $2 * 1048576 )) /dev/urandom > "$1/big.bin"; cp "${REPO_ROOT}/linux/ro-installer-helper" "$1/small.txt"
}

u_esp() {
  # u_esp IMAGE START_SECTOR SECTORS SERIAL: a blank FAT32 ESP (no system on it)
  MTOOLS_SKIP_CHECK=1 mformat -i "$1@@$(( $2 * 512 ))" -F -T "$3" -h 64 -s 32 -N "$4" -v OLDESP ::
}

u_table() {
  # u_table SCRIPT: a 512-byte-sector GPT from an sfdisk script on a fresh sparse DISK1
  truncate -s "${DISK_SIZE}" "${DISK1}"
  printf '%s\n' "$1" | sfdisk --quiet --no-reread --no-tell-kernel "${DISK1}" || fail "${SCENARIO}: the disk (${DISK_SIZE}) is too small for this layout."
}

U_ESP_T=C12A7328-F81F-11D2-BA4B-00A0C93EC93B
U_LIN_T=0FC63DAF-8483-4772-8E79-3D69D8477DE4
U_NTFS_T=EBD0A0A2-B9E5-4433-87C0-68B6B72699C7
U_LVM_T=E6D6D379-F507-44C2-A23C-238F2A3DF928
U_ESP_SECTORS=1228800

make_u5_disk() {
  # ESP, then four data volumes (NTFS, ext4, Btrfs, XFS) each followed by a throw-away ext4 that the plan deletes.
  local script="label: gpt
start=2048, size=${U_ESP_SECTORS}, type=${U_ESP_T}, name=\"EFI system partition\"
size=4G, type=${U_NTFS_T}, name=\"u5-ntfs\"
size=3G, type=${U_LIN_T}, name=\"u5-old1\"
size=4G, type=${U_LIN_T}, name=\"u5-ext4\"
size=3G, type=${U_LIN_T}, name=\"u5-old2\"
size=4G, type=${U_LIN_T}, name=\"u5-btrfs\"
size=3G, type=${U_LIN_T}, name=\"u5-old3\"
size=4G, type=${U_LIN_T}, name=\"u5-xfs\"
size=3G, type=${U_LIN_T}, name=\"u5-old4\""
  u_table "${script}"
  u_esp "${DISK1}" 2048 "${U_ESP_SECTORS}" 5A1E0005
  local fs n dir
  for fs in ntfs:2 ext4:4 btrfs:6 xfs:8; do
    n=${fs#*:}; fs=${fs%:*}
    dir="${RUN_DIR}/u5-src-${fs}"; u_data_dir "${dir}" 64
    put_fs "${DISK1}" "${n}" "${fs}" "u5${fs}" "${dir}"
    # the neighbour a delete frees: plain ext4 with one file
    dir="${RUN_DIR}/u5-old-${fs}"; u_data_dir "${dir}" 16
    put_fs "${DISK1}" "$((n + 1))" ext4 "u5old${n}" "${dir}"
    rm -rf "${RUN_DIR}/u5-src-${fs}" "${RUN_DIR}/u5-old-${fs}"
  done
  # the neighbours' files are not graded (they are deleted): keep only the four data volumes' hashes
  grep -E '^(2|4|6|8) ' "${U_FILES}" > "${U_FILES}.keep" && mv "${U_FILES}.keep" "${U_FILES}"
}

make_u6_disk() {
  # The old Ubuntu: ESP with the stub EFI/ubuntu, ext4 root (os-release, kernel), ext4 /home with a user's files.
  u_table "label: gpt
start=2048, size=${U_ESP_SECTORS}, type=${U_ESP_T}, name=\"EFI system partition\"
size=45G, type=${U_LIN_T}, name=\"ubuntu-root\"
size=14G, type=${U_LIN_T}, name=\"ubuntu-home\""
  u_esp "${DISK1}" 2048 "${U_ESP_SECTORS}" 5A1E0006
  UBUNTU_FILLER_MIB=64 make_fake_ubuntu "${DISK1}" 2 1 with-cfg
  mkdir -p "${RUN_DIR}/u6-home/user"; head -c $((128 * 1048576)) /dev/urandom > "${RUN_DIR}/u6-home/user/doc.bin"
  cp "${REPO_ROOT}/linux/ro-installer-helper" "${RUN_DIR}/u6-home/user/note.txt"
  mkfs_ext4_in "${DISK1}" 3 ubuntu-home 7c1e3a52-5d7e-4c9a-8d21-9a4c7e5b1f31 "${RUN_DIR}/u6-home"
  local f
  for f in user/doc.bin user/note.txt; do printf '3 ext4 %s /%s\n' "$(sha256sum < "${RUN_DIR}/u6-home/${f}" | cut -d' ' -f1)" "${f}" >> "${U_FILES}"; done
}

make_u7_disk() {
  # ESP, ext4 that grows into its deleted neighbour, the neighbour, an NTFS volume that shrinks; free space behind it.
  u_table "label: gpt
start=2048, size=${U_ESP_SECTORS}, type=${U_ESP_T}, name=\"EFI system partition\"
size=6G, type=${U_LIN_T}, name=\"u7-grow\"
size=4G, type=${U_LIN_T}, name=\"u7-old\"
size=24G, type=${U_NTFS_T}, name=\"u7-ntfs\""
  u_esp "${DISK1}" 2048 "${U_ESP_SECTORS}" 5A1E0007
  u_data_dir "${RUN_DIR}/u7-grow" 64; put_fs "${DISK1}" 2 ext4 u7grow "${RUN_DIR}/u7-grow"
  u_data_dir "${RUN_DIR}/u7-old" 16;  put_fs "${DISK1}" 3 ext4 u7old "${RUN_DIR}/u7-old"
  u_data_dir "${RUN_DIR}/u7-ntfs" 200; put_fs "${DISK1}" 4 ntfs u7ntfs "${RUN_DIR}/u7-ntfs"
  grep -E '^(2|4) ' "${U_FILES}" > "${U_FILES}.keep" && mv "${U_FILES}.keep" "${U_FILES}"
}

make_u8_disk() {
  # The refusal disks; whole-before.txt is the proof that nothing was written.
  local start size
  case "${U_CASE}" in
    mbr)
      truncate -s "${DISK_SIZE}" "${DISK1}"
      printf 'label: dos\nstart=2048, size=204800, type=ef\nsize=6G, type=7\n' | sfdisk --quiet --no-reread --no-tell-kernel "${DISK1}"
      MTOOLS_SKIP_CHECK=1 mformat -i "${DISK1}@@1048576" -F -T 204800 -h 64 -s 32 -N 5A1E0008 -v WINESP ::
      mkdir -p "${RUN_DIR}/u8-esp"; head -c 8192 /dev/urandom > "${RUN_DIR}/u8-esp/bootmgfw.efi"
      MTOOLS_SKIP_CHECK=1 mmd -i "${DISK1}@@1048576" ::/EFI ::/EFI/Microsoft ::/EFI/Microsoft/Boot
      MTOOLS_SKIP_CHECK=1 mcopy -i "${DISK1}@@1048576" "${RUN_DIR}/u8-esp/bootmgfw.efi" ::/EFI/Microsoft/Boot/
      read -r start size < <(python3 -c "
import json, subprocess, sys
p = json.loads(subprocess.run(['sfdisk', '-J', sys.argv[1]], capture_output=True, text=True).stdout)['partitiontable']['partitions'][1]
print(p['start'], p['size'])" "${DISK1}")
      local scratch="${RUN_DIR}/u8-ntfs.img"
      truncate -s $((size * 512)) "${scratch}"; mkntfs -F -Q -q -L oldwin "${scratch}" >/dev/null 2>&1 || fail "mkntfs failed."
      dd if="${scratch}" of="${DISK1}" bs=4M oflag=seek_bytes seek=$((start * 512)) conv=notrunc,sparse status=none; rm -f "${scratch}" ;;
    lvm|lvmkeep)
      u_table "label: gpt
start=2048, size=${U_ESP_SECTORS}, type=${U_ESP_T}, name=\"EFI system partition\"
size=20G, type=${U_LVM_T}, name=\"lvm-pv\""
      u_esp "${DISK1}" 2048 "${U_ESP_SECTORS}" 5A1E0009
      read -r start size < <(part_geom "${DISK1}" 2)
      # A real LVM2 label (LABELONE, sector 1, LVM2 001, the LVM CRC) so that blkid reports LVM2_member.
      python3 - "${DISK1}" "$((start * 512))" <<'PY'
import struct, sys
img, base = sys.argv[1], int(sys.argv[2])
crctab = [0x00000000, 0x1db71064, 0x3b6e20c8, 0x26d930ac, 0x76dc4190, 0x6b6b51f4, 0x4db26158, 0x5005713c,
          0xedb88320, 0xf00f9344, 0xd6d6a3e8, 0xcb61b38c, 0x9b64c2b0, 0x86d3d2d4, 0xa00ae278, 0xbdbdf21c]
def crc(data, c=0xf597a6cf):
    for b in data:
        c ^= b
        c = (c >> 4) ^ crctab[c & 0xf]
        c = (c >> 4) ^ crctab[c & 0xf]
    return c & 0xffffffff
sector = bytearray(512)
sector[0:8] = b'LABELONE'
struct.pack_into('<Q', sector, 8, 1)
struct.pack_into('<I', sector, 20, 32)
sector[24:32] = b'LVM2 001'
sector[32:64] = b'RoTeStPvUuIdRoTeStPvUuIdRoTeStPv'
struct.pack_into('<Q', sector, 64, 20 * 1024 ** 3)
struct.pack_into('<I', sector, 16, crc(bytes(sector[20:])))
with open(img, 'r+b') as f:
    f.seek(base + 512); f.write(sector)
PY
      ;;
    luks)
      u_table "label: gpt
start=2048, size=${U_ESP_SECTORS}, type=${U_ESP_T}, name=\"EFI system partition\"
size=20G, type=${U_LIN_T}, name=\"secret\""
      u_esp "${DISK1}" 2048 "${U_ESP_SECTORS}" 5A1E000A
      read -r start size < <(part_geom "${DISK1}" 2)
      truncate -s $((size * 512)) "${RUN_DIR}/luks.img"; head -c 64 /dev/urandom > "${RUN_DIR}/luks.key"
      cryptsetup luksFormat --batch-mode --type luks2 --pbkdf pbkdf2 --pbkdf-force-iterations 1000 \
        --key-file "${RUN_DIR}/luks.key" "${RUN_DIR}/luks.img" || fail "cryptsetup luksFormat failed on the scratch file."
      dd if="${RUN_DIR}/luks.img" of="${DISK1}" bs=1M seek=$((start * 512 / 1048576)) count=32 conv=notrunc status=none
      rm -f "${RUN_DIR}/luks.img" "${RUN_DIR}/luks.key" ;;
  esac
  sha256sum "${DISK1}" > "${RUN_DIR}/whole-before.txt"
}

make_u9_disk() {
  local dir start size
  case "${U_CASE}" in
    4k) truncate -s "${DISK_SIZE}" "${DISK1}" ;;
    clone)
      u_table "label: gpt
start=2048, size=${U_ESP_SECTORS}, type=${U_ESP_T}, name=\"EFI system partition\"
size=4G, type=${U_LIN_T}, name=\"u9-home\"
size=4G, type=${U_LIN_T}, name=\"u9-clone\""
      u_esp "${DISK1}" 2048 "${U_ESP_SECTORS}" 5A1E000B
      dir="${RUN_DIR}/u9-src"; u_data_dir "${dir}" 64
      put_fs "${DISK1}" 2 ext4 u9data "${dir}" 3b1f0a52-9b7e-4c9a-8d21-9a4c7e5b1f77
      # slot 3 is a byte copy of slot 2: the same file system UUID on two partitions
      read -r start size < <(part_geom "${DISK1}" 2)
      local start3 size3; read -r start3 size3 < <(part_geom "${DISK1}" 3)
      dd if="${DISK1}" of="${DISK1}" bs=4M iflag=skip_bytes,count_bytes oflag=seek_bytes skip=$((start * 512)) seek=$((start3 * 512)) count=$((size * 512)) conv=notrunc,sparse status=none
      sed -n 's/^2 /3 /p' "${U_FILES}" > "${U_FILES}.copy"; cat "${U_FILES}.copy" >> "${U_FILES}"; rm -f "${U_FILES}.copy" ;;
    ntfs)
      u_table "label: gpt
start=2048, size=${U_ESP_SECTORS}, type=${U_ESP_T}, name=\"EFI system partition\"
size=8G, type=${U_NTFS_T}, name=\"u9-windata\""
      u_esp "${DISK1}" 2048 "${U_ESP_SECTORS}" 5A1E000C
      dir="${RUN_DIR}/u9-src"; u_data_dir "${dir}" 100
      put_fs "${DISK1}" 2 ntfs windata "${dir}" ;;
  esac
}

# The plan files (JSON, the driver resolves the symbolic sizes; see resolve_v2_spec in qemu-helper-driver.py).
U_OP_ESP='{"kind":"create","startMiB":"prev","sizeMiB":600,"fileSystem":"vfat","mountPoint":"/boot/efi","label":"RoASD_EFI","gptName":"RoASD_EFI","flags":["esp"]}'
U10_BOOT_UUID=4f1d2c3b-6a5e-4d7c-8b9a-0e1f2a3b4c5d
make_u10_disk() {
  # The old Fedora / Ro-ASD: ESP with EFI/fedora (shim, GRUB and Fedora's stock stub naming the old /boot's UUID),
  # ext4 /boot (kernel, initramfs, BLS entry, grub2), Btrfs root with an os-release. The plan formats 2 and 3.
  u_table "label: gpt
start=2048, size=${U_ESP_SECTORS}, type=${U_ESP_T}, name=\"EFI system partition\"
size=2G, type=${U_LIN_T}, name=\"fedora-boot\"
size=50G, type=${U_LIN_T}, name=\"fedora-root\""
  u_esp "${DISK1}" 2048 "${U_ESP_SECTORS}" 5A1E0010
  local boot="${RUN_DIR}/u10-boot" root="${RUN_DIR}/u10-root" esp="${RUN_DIR}/u10-esp" off="${DISK1}@@$((2048 * 512))"
  mkdir -p "${boot}/loader/entries" "${boot}/grub2" "${root}/etc" "${esp}"
  head -c 65536 /dev/urandom > "${boot}/vmlinuz-6.8.5-301.fc40.x86_64"
  head -c 65536 /dev/urandom > "${boot}/initramfs-6.8.5-301.fc40.x86_64.img"
  printf 'title Fedora Linux (6.8.5-301.fc40.x86_64) 40\nlinux /vmlinuz-6.8.5-301.fc40.x86_64\n' > "${boot}/loader/entries/old-6.8.5.conf"
  printf 'blscfg\n' > "${boot}/grub2/grub.cfg"
  printf 'NAME="Fedora Linux"\nID=fedora\nVERSION_ID=40\nPRETTY_NAME="Fedora Linux 40"\n' > "${root}/etc/os-release"
  mkfs_ext4_in "${DISK1}" 2 fedora-boot "${U10_BOOT_UUID}" "${boot}"
  put_fs "${DISK1}" 3 btrfs fedora "${root}"
  head -c 4096 /dev/urandom > "${esp}/shimx64.efi"; head -c 8192 /dev/urandom > "${esp}/grubx64.efi"
  printf 'search --no-floppy --root-dev-only --fs-uuid --set=dev %s\nset prefix=($dev)/grub2\nexport $prefix\nconfigfile $prefix/grub.cfg\n' \
    "${U10_BOOT_UUID}" > "${esp}/grub.cfg"
  MTOOLS_SKIP_CHECK=1 mmd -i "${off}" ::/EFI ::/EFI/fedora
  MTOOLS_SKIP_CHECK=1 mcopy -i "${off}" "${esp}/shimx64.efi" "${esp}/grubx64.efi" "${esp}/grub.cfg" ::/EFI/fedora/
  # Both old file systems are formatted: no file of theirs is graded.
  : > "${U_FILES}"
  rm -rf "${boot}" "${root}"
}

make_u15_disk() {
  # Phase 2a / D: one old file system as the only partition (56 GiB as a root, 3 GiB as /boot), empty: ext4 by
  # mkfs.ext4 -d from an empty directory (only lost+found), XFS / Btrfs made empty in a scratch volume and copied in.
  # file: the ext4 holds one file; dirty: empty, needs_recovery set offline (debugfs). The rest of the disk is free.
  local size=56G src="${RUN_DIR}/u15-src" start psize scratch="${RUN_DIR}/u15-volume.img"
  [[ ${U15_AT} == / ]] || size=3G
  u_table "label: gpt
start=2048, size=${size}, type=${U_LIN_T}, name=\"old-${U15_FS}\""
  rm -rf "${src}"; mkdir -p "${src}"
  [[ ${U_CASE} != file ]] || printf 'left behind\n' > "${src}/notes.txt"
  read -r start psize < <(part_geom "${DISK1}" 1) || fail "slot 1 not in ${DISK1}"
  case "${U15_FS}" in
    ext4) mkfs_ext4_in "${DISK1}" 1 oldroot "${U15_ROOT_UUID}" "${src}" ;;
    xfs|btrfs)
      truncate -s $((psize * 512)) "${scratch}"
      if [[ ${U15_FS} == xfs ]]; then mkfs.xfs -q -f -L oldroot -m uuid="${U15_ROOT_UUID}" "${scratch}" || fail "mkfs.xfs failed (u15)."
      else mkfs.btrfs -q -f -L oldroot -U "${U15_ROOT_UUID}" "${scratch}" >/dev/null || fail "mkfs.btrfs failed (u15)."; fi
      dd if="${scratch}" of="${DISK1}" bs=4M oflag=seek_bytes seek=$((start * 512)) conv=notrunc,sparse status=none
      rm -f "${scratch}" ;;
  esac
  if [[ ${U_CASE} == dirty ]]; then
    debugfs -w -R 'feature needs_recovery' "${DISK1}?offset=$((start * 512))" >/dev/null 2>&1 || fail "debugfs could not set needs_recovery (u15)."
    debugfs -R 'stats -h' "${DISK1}?offset=$((start * 512))" 2>/dev/null | grep -aq 'needs_recovery' ||
      fail "needs_recovery is not set after debugfs (u15)."
  fi
  # The kept file system is written by the install; the refused cases are graded byte for byte instead.
  : > "${U_FILES}"
  rm -rf "${src}"
}

u_op_boot() { printf '{"kind":"create","startMiB":%s,"sizeMiB":2048,"fileSystem":"ext4","mountPoint":"/boot","label":"RoASD_Boot","gptName":"RoASD_Boot"}' "$1"; }
u_op_root() { printf '{"kind":"create","startMiB":%s,"sizeMiB":"fill","fileSystem":"%s","mountPoint":"/","label":"RoASD","gptName":"RoASD_Root","mountOptions":%s}' "$1" "$2" "${3:-[]}"; }
# u_encrypted OP: the same create op with "encrypt": true (phase 2a / F).
u_encrypted() { printf '%s,"encrypt":true}' "${1%\}}"; }
U_OP_KEEP_ESP='{"kind":"keep","number":1,"fileSystem":"vfat","mountPoint":"/boot/efi","mountOptions":[]}'
u_plan() {
  # u_plan FILE NEWTABLE OP...: with U_SUBVOLUMES set, the plan carries that subvolume list (u14).
  local file="$1" new="$2" first=1 op; shift 2
  { printf '{"newTable":%s,"operations":[' "${new}"
    for op in "$@"; do (( first )) || printf ','; first=0; printf '%s' "${op}"; done
    printf ']'
    [[ -z "${U_SUBVOLUMES}" ]] || printf ',"subvolumes":%s' "${U_SUBVOLUMES}"
    printf '}\n'; } > "${file}"
}

write_u_plan() {
  local f="${RUN_DIR}/v2-plan.json" btrfs_opts='["compress=zstd:1","noatime"]'
  case "${SCENARIO}:${U_CASE}" in
    u1:*) u_plan "${f}" true "${U_OP_ESP}" \
      "$(u_op_boot '"prev"')" \
      '{"kind":"create","startMiB":"prev","sizeMiB":2048,"fileSystem":"swap","mountPoint":"swap","label":"RoASD_Swap","gptName":"RoASD_Swap"}' \
      '{"kind":"create","startMiB":"prev","sizeMiB":8192,"fileSystem":"ext4","mountPoint":"/var","label":"RoASD_Var","gptName":"RoASD_Var","mountOptions":["noatime"]}' \
      '{"kind":"create","startMiB":"prev","sizeMiB":2048,"fileSystem":"xfs","mountPoint":"/tmp","label":"RoASD_Tmp","gptName":"RoASD_Tmp"}' \
      "$(u_op_root '"prev"' btrfs "${btrfs_opts}")" ;;
    u2:*) u_plan "${f}" true "${U_OP_ESP}" "$(u_op_boot '"prev"')" "$(u_op_root '"prev"' ext4 '["noatime"]')" ;;
    u3:*) u_plan "${f}" true "${U_OP_ESP}" "$(u_op_boot '"prev"')" "$(u_op_root '"prev"' xfs '["noatime"]')" ;;
    u4:*) u_plan "${f}" false "${U_OP_KEEP_ESP}" \
      '{"kind":"resize","number":3,"sizeMiB":{"keepFloorPlusMiB":2048},"fileSystem":"ntfs","mountPoint":null,"mountOptions":[]}' \
      "$(u_op_boot '{"after":3}')" "$(u_op_root '"prev"' btrfs "${btrfs_opts}")" ;;
    u5:*)
      local ops=("${U_OP_KEEP_ESP}") grown_last=0 fs pair a b
      for pair in ntfs:2:3 ext4:4:5 btrfs:6:7 xfs:8:9; do
        fs=${pair%%:*}; pair=${pair#*:}; a=${pair%:*}; b=${pair#*:}
        [[ ${U_CASE} == all || ${U_CASE} == "${fs}" ]] || continue
        ops+=("{\"kind\":\"resize\",\"number\":${a},\"sizeMiB\":{\"through\":${b}},\"fileSystem\":\"${fs}\",\"mountPoint\":null,\"mountOptions\":[]}"
              "{\"kind\":\"delete\",\"number\":${b}}")
        grown_last=${a}
      done
      # behind the last grown volume when every neighbour is gone, behind the last slot otherwise
      local after=9; [[ ${U_CASE} == all || ${U_CASE} == xfs ]] && after=${grown_last}
      ops+=("$(u_op_boot "{\"after\":${after}}")" "$(u_op_root '"prev"' btrfs "${btrfs_opts}")")
      u_plan "${f}" false "${ops[@]}" ;;
    u6:*) u_plan "${f}" false "${U_OP_KEEP_ESP}" \
      '{"kind":"format","number":2,"fileSystem":"btrfs","mountPoint":"/","label":"RoASD","gptName":"RoASD_Root","mountOptions":["compress=zstd:1","noatime"]}' \
      '{"kind":"keep","number":3,"fileSystem":"ext4","mountPoint":"/home","mountOptions":["noatime"]}' \
      "$(u_op_boot '{"after":3}')" ;;
    u7:*)
      local pre="${U_OP_KEEP_ESP}" grow='{"kind":"resize","number":2,"sizeMiB":{"untilStartOf":4},"fileSystem":"ext4","mountPoint":null,"mountOptions":[]}'
      local shrink='{"kind":"resize","number":4,"sizeMiB":{"keepFloorPlusMiB":512},"fileSystem":"ntfs","mountPoint":null,"mountOptions":[]}'
      u_plan "${f}" false "${pre}" "${grow}" '{"kind":"delete","number":3}' "${shrink}" \
        "$(u_op_boot '{"after":4}')" "$(u_op_root '"prev"' btrfs "${btrfs_opts}")"
      # the re-plan after the power cut: slot 3 is gone and slot 4 is already shrunk
      u_plan "${RUN_DIR}/v2-plan2.json" false "${pre}" "${grow}" "$(u_op_boot '{"after":4}')" "$(u_op_root '"prev"' btrfs "${btrfs_opts}")" ;;
    u8:mbr) u_plan "${f}" true "${U_OP_ESP}" "$(u_op_boot '"prev"')" "$(u_op_root '"prev"' btrfs "${btrfs_opts}")" ;;
    u8:lvm|u8:luks) u_plan "${f}" false "${U_OP_KEEP_ESP}" '{"kind":"delete","number":2}' \
      "$(u_op_boot '{"after":1}')" "$(u_op_root '"prev"' btrfs "${btrfs_opts}")" ;;
    u8:lvmkeep) u_plan "${f}" false "${U_OP_KEEP_ESP}" "$(u_op_boot '{"after":2}')" "$(u_op_root '"prev"' btrfs "${btrfs_opts}")" ;;
    u8:hiber) u_plan "${f}" false "${U_OP_KEEP_ESP}" \
      '{"kind":"resize","number":3,"sizeMiB":{"deltaMiB":-20480},"fileSystem":"ntfs","mountPoint":null,"mountOptions":[]}' \
      "$(u_op_boot '{"after":3}')" "$(u_op_root '"prev"' btrfs "${btrfs_opts}")" ;;
    u9:4k) u_plan "${f}" true "${U_OP_ESP}" "$(u_op_boot '"prev"')" "$(u_op_root '"prev"' btrfs "${btrfs_opts}")" ;;
    u9:clone) u_plan "${f}" false "${U_OP_KEEP_ESP}" \
      '{"kind":"keep","number":2,"fileSystem":"ext4","mountPoint":"/home","mountOptions":[]}' \
      '{"kind":"keep","number":3,"fileSystem":"ext4","mountPoint":"/data","mountOptions":[]}' \
      "$(u_op_boot '{"after":3}')" "$(u_op_root '"prev"' btrfs "${btrfs_opts}")" ;;
    u9:ntfs) u_plan "${f}" false "${U_OP_KEEP_ESP}" \
      '{"kind":"keep","number":2,"fileSystem":"ntfs","mountPoint":"/windata","mountOptions":[]}' \
      "$(u_op_boot '{"after":2}')" "$(u_op_root '"prev"' btrfs "${btrfs_opts}")" ;;
    u11:*) u_plan "${f}" true "${U_OP_ESP}" "$(u_op_root '"prev"' btrfs "${btrfs_opts}")" ;;
    u12:*) u_plan "${f}" true "${U_OP_ESP}" "$(u_op_root '"prev"' ext4 '["noatime"]')" ;;
    u13:*) u_plan "${f}" true "${U_OP_ESP}" "$(u_op_root '"prev"' xfs '["noatime"]')" ;;
    u14:*) u_plan "${f}" true "${U_OP_ESP}" "$(u_op_boot '"prev"')" "$(u_op_root '"prev"' btrfs '["noatime"]')" ;;
    u16:*) u_plan "${f}" true "${U_OP_ESP}" "$(u_op_boot '"prev"')" "$(u_encrypted "$(u_op_root '"prev"' btrfs "${btrfs_opts}")")" ;;
    u17:*) u_plan "${f}" true "${U_OP_ESP}" "$(u_op_boot '"prev"')" \
      "$(u_encrypted '{"kind":"create","startMiB":"prev","sizeMiB":8192,"fileSystem":"ext4","mountPoint":"/home","label":"RoASD_Home","gptName":"RoASD_Home"}')" \
      "$(u_op_root '"prev"' btrfs "${btrfs_opts}")" ;;
    u15:boot) u_plan "${f}" false '{"kind":"keep","number":1,"fileSystem":"ext4","mountPoint":"/boot","mountOptions":[]}' \
      '{"kind":"create","startMiB":{"after":1},"sizeMiB":600,"fileSystem":"vfat","mountPoint":"/boot/efi","label":"RoASD_EFI","gptName":"RoASD_EFI","flags":["esp"]}' \
      "$(u_op_root '"prev"' btrfs "${btrfs_opts}")" ;;
    u15:*) u_plan "${f}" false "{\"kind\":\"keep\",\"number\":1,\"fileSystem\":\"${U15_FS}\",\"mountPoint\":\"/\",\"mountOptions\":[\"noatime\"]}" \
      '{"kind":"create","startMiB":{"after":1},"sizeMiB":600,"fileSystem":"vfat","mountPoint":"/boot/efi","label":"RoASD_EFI","gptName":"RoASD_EFI","flags":["esp"]}' \
      "$(u_op_boot '"prev"')" ;;
    u10:*) u_plan "${f}" false "${U_OP_KEEP_ESP}" \
      '{"kind":"format","number":2,"fileSystem":"ext4","mountPoint":"/boot","label":"RoASD_Boot","gptName":"RoASD_Boot","mountOptions":[]}' \
      '{"kind":"format","number":3,"fileSystem":"btrfs","mountPoint":"/","label":"RoASD","gptName":"RoASD_Root","mountOptions":["compress=zstd:1","noatime"]}' ;;
  esac
}

u_grade_lines() {
  # u_grade_lines LABEL CMD...: run the grader; every PASS/FAIL line becomes a result line, a crash a FAIL.
  local label="$1" out rc=0 line; shift
  out="$("$@" 2>&1)" || rc=$?
  while IFS= read -r line; do
    case "${line}" in PASS\ *) record PASS "${line#PASS }" ;; FAIL\ *) record FAIL "${line#FAIL }" ;; *) [[ -z "${line}" ]] || record INFO "${label}: ${line}" ;; esac
  done <<< "${out}"
  if (( rc != 0 )) && ! grep -aq '^FAIL ' <<< "${out}"; then record FAIL "${label}: the grader exited ${rc} without a verdict (${out:0:200})"; fi
  if ! grep -aq '^PASS ' <<< "${out}" && (( rc == 0 )); then record FAIL "${label}: the grader printed no verdict"; fi
}

u_offline_checks() {
  # The disk image after the install: table against the helper's own plan, file systems, files.
  u_grade_lines "table" python3 "${SCRIPT_DIR}/qemu-v2-grade.py" table "${DISK1}" --before "${RUN_DIR}/foreign-parts.json" --run "${RUN_DIR}" --sector "${DISK_SECTOR}" $([[ ${SCENARIO} != u4 ]] || echo --no-fsck)
  if [[ -s "${U_FILES}" ]]; then
    u_grade_lines "files" python3 "${SCRIPT_DIR}/qemu-v2-grade.py" files "${DISK1}" --list "${U_FILES}" --run "${RUN_DIR}" --sector "${DISK_SECTOR}"
  fi
}

check_v2_install_log() {
  # The driver's own lines: the plan the helper validated, and that the backend went through stage 8 (validation) and 9.
  local log="${RUN_DIR}/driver-qga.log"
  grep -aq 'RO_DRIVER V2_PLAN ' "${log}" && record PASS "${SCENARIO}: the helper validated the v2 plan (V2_PLAN)" || record FAIL "${SCENARIO}: no V2_PLAN line in the driver log"
  if grep -aq 'RO_DRIVER progress stage=8 ' "${log}" && grep -aq 'RO_DRIVER progress stage=9 ' "${log}" && grep -aq 'RO_DRIVER INSTALL_OK operation=install-manual' "${log}"; then
    record PASS "${SCENARIO}: stage 8 (post-install validation) passed and the install finished (stage 9)"
  elif grep -aq 'UNSUPPORTED_MODE' "${log}"; then
    record FAIL "${SCENARIO}: UNSUPPORTED_MODE: the RPM was built without --dart-define=RO_MANUAL_V2=true (harness/campaign build step)"
  else record FAIL "${SCENARIO}: the install did not reach stage 8 and 9 (driver-qga.log)"; fi
}

check_u8_log() {
  local log="${RUN_DIR}/driver-qga.log" code line
  case "${U_CASE}" in
    mbr) code='erase_systems number=-' ;;
    lvm) code='lvm_raid number=2' ;;
    luks) code='unreadable number=2' ;;
    hiber) code='hibernated number=3' ;;
    lvmkeep) code='' ;;
    file|dirty) code='kept_not_empty number=1' ;;
  esac
  if [[ -n "${code}" ]]; then
    if grep -aq "RO_DRIVER REFUSED code=${code}[[:space:]]*\$" "${log}" && grep -aq "RO_DRIVER REFUSED_INSTALL code=${code}[[:space:]]*\$" "${log}"; then
      record PASS "${SCENARIO} ${U_CASE}: validation and install both refused with ${code}"
    else record FAIL "${SCENARIO} ${U_CASE}: no matching REFUSED / REFUSED_INSTALL pair for ${code} (driver-qga.log)"; fi
  fi
  if [[ ${U_CASE} == mbr ]]; then
    line="$(grep -a 'RO_DRIVER V2_ERASED ' "${log}" | tail -n 1 | sed 's/.*V2_ERASED //')"
    if [[ -n "${line}" && "${line}" != "-" ]]; then record PASS "u8 mbr: with the confirmation request the helper lists what would be erased: ${line}"
    else record FAIL "u8 mbr: the helper listed nothing to erase for a disk with an MBR Windows (V2_ERASED ${line:-missing})"; fi
  fi
  if [[ ${U_CASE} == lvmkeep ]]; then
    line="$(grep -a 'RO_DRIVER INSTALL_REFUSED ' "${log}" | tail -n 1 | sed 's/.*INSTALL_REFUSED //')"
    if [[ -n "${line}" ]]; then record PASS "u8 lvmkeep: the install was stopped before any write (${line:0:120})"
    else record FAIL "u8 lvmkeep: the install was not refused"; fi
    local top; top="$(grep -ao 'progress stage=[0-9]*' "${log}" | sed 's/.*=//' | sort -n | tail -n 1)"
    if [[ -z "${top}" || ${top} -le 2 ]]; then record PASS "u8 lvmkeep: the backend never got past stage ${top:-0} (partitioning guard)"
    else record FAIL "u8 lvmkeep: the backend reached stage ${top} although the disk holds an LVM member"; fi
  fi
}

live_probe_v2_noboot() {
  # live_probe_v2_noboot LABEL (u11..u13): no /boot partition; /boot is a directory of the root. Mount the root and the
  # ESP read-only: grubenv, BLS paths (with GRUB's prefix of /boot), the ESP stub (the root's UUID and that prefix).
  # Two statements: `local` expands every word before it assigns any (set -u: label unbound).
  local label="$1" ropts=ro prefix bad uuid
  local out="${RUN_DIR}/grubenv-file-${label}.txt"
  prefix="$(u_boot_prefix)"
  [[ ${U_ROOT} != btrfs ]] || ropts=ro,subvol=root
  [[ ${U_ROOT} != xfs ]] || ropts=ro,norecovery
  guest_to "${out}" 120 "t=/run/ro-env-probe; e=/run/ro-esp-stub; mkdir -p \$t \$e
    echo '### layout'; lsblk -nrpo NAME,PARTLABEL,PARTTYPE,FSTYPE,SIZE ${LIVE_TARGET}
    root=\$(lsblk -nrpo NAME,PARTLABEL ${LIVE_TARGET} | awk '\$2==\"RoASD_Root\"{print \$1}')
    [ \$(printf '%s\n' \"\$root\" | grep -c .) -eq 1 ] || exit 1
    echo \"### root uuid \$(blkid -s UUID -o value \"\$root\")\"
    mount -o ${ropts} \"\$root\" \$t || exit 1
    echo \"### bootdir \$(stat -c '%F' \$t/boot)\"
    echo '### stat'; stat -c '%F %s %n' \$t/boot/grub2/grubenv
    echo '### file'; cat \$t/boot/grub2/grubenv | tr -d '#'
    echo '### boot'; ls -la \$t/boot \$t/boot/loader/entries
    echo '### bls'; grep -hE '^(version|linux|initrd) ' \$t/boot/loader/entries/*.conf
    if [ -e \$t/.autorelabel ]; then echo 'AUTORELABEL present'; else echo 'AUTORELABEL absent'; fi
    echo '### fstab'; cat \$t/etc/fstab
    umount \$t
    esp=\$(lsblk -nrpo NAME,PARTTYPE ${LIVE_TARGET} | awk 'tolower(\$2)==\"c12a7328-f81f-11d2-ba4b-00a0c93ec93b\"{print \$1}' | head -n 1)
    [ -n \"\$esp\" ] && mount -o ro \"\$esp\" \$e || exit 1
    echo '### stub'; cat \$e/EFI/fedora/grub.cfg
    umount \$e" || { record FAIL "${label}: the installed root and ESP could not be read in the live guest (see ${out})"; return 1; }
  GRUBENV_FILE_VALUES="$(parse_env_values "${out}")"
  record INFO "grubenv ${label} (file on the root, from the live guest): ${GRUBENV_FILE_VALUES}"
  if [[ ${U_ROOT} == btrfs ]]; then
    # Fedora's grub2-mkconfig (10_linux) points GRUB's blscfg at the entries inside the subvolume.
    [[ " ${GRUBENV_FILE_VALUES} " == *" blsdir=/root/boot/loader/entries "* ]] &&
      record PASS "${label}: grubenv blsdir=/root/boot/loader/entries (BLS entries inside the Btrfs root)" ||
      record FAIL "${label}: grubenv has no blsdir=/root/boot/loader/entries; GRUB would find no BLS entry"
  else
    check_plain_env "grubenv ${label} (live)" "${GRUBENV_FILE_VALUES}"
  fi
  if grep -aqE '^regular file 1024 ' "${out}"; then record PASS "${label}: grubenv is a regular 1024-byte file"
  else record FAIL "${label}: grubenv is not a regular 1024-byte file"; fi
  if grep -aqx '### bootdir directory' "${out}"; then record PASS "${label}: /boot is a directory of the root file system"
  else record FAIL "${label}: /boot is not a plain directory of the root (see ${out})"; fi
  if grep -aqE ' RoASD_Boot ' "${out}"; then record FAIL "${label}: the layout has a RoASD_Boot partition although the plan has none"
  else record PASS "${label}: no /boot partition in the layout"; fi
  if grep -aqx 'AUTORELABEL absent' "${out}"; then record PASS "${label}: labels were written during the install (no /.autorelabel)"
  else record FAIL "${label}: /.autorelabel is left; the first boot would restart itself"; fi
  # Every BLS path: GRUB's prefix of /boot exactly once, then a file of /boot (Fedora's 20-grub.install, grub2-mkrelpath).
  bad="$({ grep -aE '^(linux|initrd) ' "${out}" || true; } | awk -v p="${prefix}" '{
    for (i = 2; i <= NF; i++) { t = $i; if (t == "$tuned_initrd") continue
      if (index(t, p "/") != 1) { print t; continue }
      if (substr(t, length(p) + 1) ~ /^\/(boot|root)(\/|$)/) print t } }')"
  if [[ -n "${bad}" ]]; then record FAIL "${label}: BLS paths without exactly the prefix ${prefix}: ${bad//$'\n'/ }"
  elif grep -aqE "^linux ${prefix}/vmlinuz-" "${out}" && grep -aqE "^initrd ${prefix}/initramfs-" "${out}"; then
    record PASS "${label}: BLS entries use ${prefix}/vmlinuz- and ${prefix}/initramfs- (GRUB reads the root file system)"
  else record FAIL "${label}: no BLS entry with ${prefix}/vmlinuz- and ${prefix}/initramfs- paths"; fi
  uuid="$(sed -n 's/^### root uuid //p' "${out}" | tr -d '\r\0 ')"
  if [[ -n "${uuid}" ]] && grep -aqxF "search --no-floppy --root-dev-only --fs-uuid --set=dev ${uuid}" "${out}" &&
      grep -aqxF "set prefix=(\$dev)${prefix}/grub2" "${out}"; then
    record PASS "${label}: the ESP stub names the root (${uuid}) with prefix ${prefix}/grub2"
  else record FAIL "${label}: the ESP stub does not name the root ${uuid:-?} with prefix ${prefix}/grub2 (see ${out})"; fi
}

live_probe_v2() {
  # live_probe_v2 LABEL: in the live guest, mount the installed /boot and root read-only; the v2 counterpart of live_grubenv.
  if (( U_NOBOOT )); then live_probe_v2_noboot "$@"; return; fi
  # Two statements: `local` expands every word before it assigns any (set -u: label unbound).
  local label="$1" ropts=ro
  local out="${RUN_DIR}/grubenv-file-${label}.txt"
  [[ ${U_ROOT} != btrfs ]] || ropts=ro,subvol=root
  [[ ${U_ROOT} != xfs ]] || ropts=ro,norecovery
  guest_to "${out}" 120 "t=/run/ro-env-probe; mkdir -p \$t
    echo '### layout'; lsblk -nrpo NAME,PARTLABEL,PARTTYPE,FSTYPE,SIZE ${LIVE_TARGET}
    boot=\$(lsblk -nrpo NAME,PARTLABEL ${LIVE_TARGET} | awk '\$2==\"RoASD_Boot\"{print \$1}')
    [ \$(printf '%s\n' \"\$boot\" | grep -c .) -eq 1 ] || exit 1
    mount -o ro \"\$boot\" \$t || exit 1
    echo '### stat'; stat -c '%F %s %n' \$t/grub2/grubenv
    echo '### file'; cat \$t/grub2/grubenv | tr -d '#'
    echo '### boot'; ls -la \$t \$t/loader/entries
    echo '### bls'; grep -hE '^(version|linux|initrd) ' \$t/loader/entries/*.conf
    umount \$t
    root=\$(lsblk -nrpo NAME,PARTLABEL ${LIVE_TARGET} | awk '\$2==\"RoASD_Root\"{print \$1}')
    [ \$(printf '%s\n' \"\$root\" | grep -c .) -eq 1 ] || exit 1
    $( [[ ${U_LUKS:-} != / ]] || printf '%s' "printf '%s' '${LUKS_TEST_PASSPHRASE}' | cryptsetup open --type luks2 --key-file=- \"\$root\" ro-probe-root || exit 1; root=/dev/mapper/ro-probe-root" )
    mount -o ${ropts} \"\$root\" \$t || exit 1
    if [ -e \$t/.autorelabel ]; then echo 'AUTORELABEL present'; else echo 'AUTORELABEL absent'; fi
    echo '### fstab'; cat \$t/etc/fstab
    echo '### crypttab'; cat \$t/etc/crypttab 2>/dev/null
    umount \$t
    $( [[ ${U_LUKS:-} != / ]] || printf '%s' 'cryptsetup close ro-probe-root' )" || { record FAIL "${label}: the installed /boot and root could not be read in the live guest (see ${out})"; return 1; }
  GRUBENV_FILE_VALUES="$(parse_env_values "${out}")"
  record INFO "grubenv ${label} (file, from the live guest): ${GRUBENV_FILE_VALUES}"
  check_plain_env "grubenv ${label} (live)" "${GRUBENV_FILE_VALUES}"
  if grep -aqE '^regular file 1024 ' "${out}"; then record PASS "${label}: grubenv is a regular 1024-byte file"
  else record FAIL "${label}: grubenv is not a regular 1024-byte file"; fi
  if grep -aqx 'AUTORELABEL absent' "${out}"; then record PASS "${label}: labels were written during the install (no /.autorelabel)"
  else record FAIL "${label}: /.autorelabel is left; the first boot would restart itself"; fi
  if grep -aE '^(linux|initrd) ' "${out}" | tr ' ' '\n' | grep -aqE '^/(boot|root)(/|$)'; then record FAIL "${label}: a BLS entry names a path below /boot or /root"
  elif grep -aqE '^linux /vmlinuz-' "${out}" && grep -aqE '^initrd /initramfs-' "${out}"; then record PASS "${label}: BLS entries use paths relative to /boot"
  else record FAIL "${label}: no BLS entry with /vmlinuz- and /initramfs- paths"; fi
  if grep -aE ' RoASD_Boot 0fc63daf-8483-4772-8e79-3d69d8477de4 ext4 2G$' "${out}" >/dev/null; then record PASS "${label}: /boot is a 2 GiB ext4 partition named RoASD_Boot"
  else record FAIL "${label}: no 2 GiB ext4 RoASD_Boot partition in the layout (see ${out})"; fi
}

u_failed_target_dump() {
  # After a failed v2 install: the installed target's boot configuration, read in the live guest with every file
  # system mounted read-only (an ext4 journal is not replayed), into target-after-failed-install.txt.
  local out="${RUN_DIR}/target-after-failed-install.txt" ropts=ro,noload
  [[ ${U_ROOT} != btrfs ]] || ropts=ro,subvol=root
  [[ ${U_ROOT} != xfs ]] || ropts=ro,norecovery
  guest_to "${out}" 180 "t=/run/ro-fail-probe; b=/run/ro-fail-boot; v=/run/ro-fail-var; mkdir -p \$t \$b \$v
    show() { for f in \"\$@\"; do echo \"### \$f\"; if [ -f \"\$f\" ]; then cat \"\$f\"; else echo '(missing)'; fi; done; }
    echo '### layout'; lsblk -o NAME,SIZE,FSTYPE,PARTLABEL,PARTTYPE,PARTUUID,UUID,MOUNTPOINTS ${LIVE_TARGET}
    echo '### mounts'; findmnt -rn -o TARGET,SOURCE,FSTYPE,OPTIONS | grep -E '^/mnt|${LIVE_TARGET}' || true
    root=\$(lsblk -nrpo NAME,PARTLABEL ${LIVE_TARGET} | awk '\$2==\"RoASD_Root\"{print \$1}')
    boot=\$(lsblk -nrpo NAME,PARTLABEL ${LIVE_TARGET} | awk '\$2==\"RoASD_Boot\"{print \$1}')
    if [ \$(printf '%s\n' \"\$root\" | grep -c .) -eq 1 ] && mount -o ${ropts} \"\$root\" \$t; then
      show \$t/etc/kernel/cmdline \$t/etc/fstab \$t/etc/default/grub \$t/etc/kernel/install.conf
      echo \"### fstab bytes \$(wc -c < \$t/etc/fstab), last byte \$(tail -c 1 \$t/etc/fstab | od -An -c)\"
      if [ -z \"\$boot\" ]; then
        # u11..u13: /boot is a directory of the root.
        for f in \$t/boot/loader/entries/*.conf; do show \"\$f\"; done
        show \$t/boot/grub2/grub.cfg
        echo '### grubenv (file)'; tr -d '#' < \$t/boot/grub2/grubenv
      fi
      var=\$(awk '\$2==\"/var\" && \$1 ~ /^UUID=/ {sub(/^UUID=/,\"\",\$1); print \$1}' \$t/etc/fstab)
      vroot=\$t/var
      if [ -n \"\$var\" ] && dev=\$(blkid -U \"\$var\") &&
          { mount -o ro,noload \"\$dev\" \$v || mount -o ro,norecovery \"\$dev\" \$v || mount -o ro \"\$dev\" \$v; } 2>/dev/null; then
        vroot=\$v
      fi
      show \$vroot/lib/ro-asd/install/metadata.json
      logs=\$vroot/log
      echo \"### \$logs/ro-installer*\"; ls -laR \$logs/ro-installer* 2>&1 | head -n 200
      for f in \$(find \$logs/ro-installer* -maxdepth 2 -type f -size -256k 2>/dev/null | head -n 20); do show \"\$f\"; done
      mountpoint -q \$v && umount \$v
      umount \$t
    else echo '(root not mounted)'; fi
    if [ \$(printf '%s\n' \"\$boot\" | grep -c .) -eq 1 ] && mount -o ro,noload \"\$boot\" \$b; then
      for f in \$b/loader/entries/*.conf; do show \"\$f\"; done
      show \$b/grub2/grub.cfg
      echo '### grub2-editenv list'; grub2-editenv \$b/grub2/grubenv list
      umount \$b
    else echo '(/boot not mounted)'; fi
    esp=\$(lsblk -nrpo NAME,PARTTYPE ${LIVE_TARGET} | awk '\$2==\"c12a7328-f81f-11d2-ba4b-00a0c93ec93b\"{print \$1}' | head -n 1)
    if [ -n \"\$esp\" ] && mount -o ro \"\$esp\" \$b; then show \$b/EFI/fedora/grub.cfg; ls -la \$b/EFI/*; umount \$b; fi
    true" < /dev/null || { record INFO "failed install: the target could not be read in full (see ${out})"; return 1; }
  record INFO "failed install: kernel cmdline $(grep -a -A1 '^### .*/etc/kernel/cmdline$' "${out}" | tail -n 1)"
  record INFO "failed install: target boot configuration in ${out}"
}

u_live_checks() {
  # In the live guest, right after the install: the evidence listing; the XFS volumes' files (XFS cannot be read offline);
  # u8 never gets here.
  # ro,norecovery: a plain ro XFS mount may still write (log recovery); fm5e saw untouched slot 8 change after this read
  # while the installer's own mount watch never mounted it. The later byte compare must see the volume as the install left it.
  guest_to "${RUN_DIR}/lsblk-after-install.txt" 60 "lsblk -o NAME,SIZE,FSTYPE,PARTLABEL,PARTTYPE,PARTUUID,UUID ${LIVE_TARGET}; blockdev --getss ${LIVE_TARGET}" || true
  local slot fs hash path
  while read -r slot fs hash path; do
    [[ ${fs} == xfs ]] || continue
    if guest_to "${RUN_DIR}/u-xfs-guest.txt" 120 "t=/run/ro-xfs-probe; mkdir -p \$t
      dev=\$(lsblk -nrpo NAME,PARTN ${LIVE_TARGET} | awk '\$2==${slot}{print \$1}'); [ -n \"\$dev\" ]
      mount -o ro,norecovery \"\$dev\" \$t && cd \$t && printf '%s  %s\n' '${hash}' '${path#/}' | sha256sum -c -; rc=\$?; cd /; umount \$t; exit \$rc" < /dev/null; then
      record PASS "v2 files: slot ${slot} xfs ${path} is unchanged (read in the live guest)"
    else record FAIL "v2 files: slot ${slot} xfs ${path} differs or the XFS volume cannot be mounted (u-xfs-guest.txt)"; fi
  done < "${U_FILES}" 2>/dev/null || true
}

v2_inspect() {
  # v2_inspect LABEL: in the booted installed system: cmdline, fstab, mounts, swap, initramfs, evidence.
  local label="$1" mount_row line swaps
  guest_to "${RUN_DIR}/cmdline-${label}.txt" 30 "cat /proc/cmdline; echo '### bls'; grep -h '^options' /boot/loader/entries/*.conf" || true
  guest_to "${RUN_DIR}/fstab-${label}.txt" 30 "cat /etc/fstab" || true
  guest_to "${RUN_DIR}/mounts-${label}.txt" 30 "findmnt -rn -o TARGET,FSTYPE,OPTIONS" || true
  guest_to "${RUN_DIR}/swaps-${label}.txt" 30 "swapon --noheadings --show=NAME,TYPE" || true
  guest_to "${RUN_DIR}/lsblk-${label}.txt" 30 "lsblk -o NAME,SIZE,FSTYPE,PARTLABEL,PARTUUID,UUID,MOUNTPOINTS; blockdev --getss ${LIVE_TARGET}" || true
  guest_to "${RUN_DIR}/system-${label}.txt" 60 "systemctl is-system-running; systemctl --failed --no-legend --plain; ls /etc/grub.d" || true
  # Measurements for the size floors (root 40 GiB, /boot 2 GiB): what a finished Ro-ASD really takes.
  guest_to "${RUN_DIR}/sizes-${label}.txt" 240 "df -B1 / /boot /boot/efi 2>&1; btrfs filesystem usage -b / 2>&1 | head -30; du -sxb /usr /var /home 2>/dev/null" || true
  local cmd="${RUN_DIR}/cmdline-${label}.txt"
  if grep -aq 'resume=' "${cmd}"; then record FAIL "${label}: resume= is on the kernel command line or in a BLS entry (see cmdline-${label}.txt)"
  else record PASS "${label}: no resume= on the kernel command line or in a BLS entry"; fi
  grep -aq 'systemd.gpt_auto=0' "${cmd}" && record PASS "${label}: systemd.gpt_auto=0 on the kernel command line" || record FAIL "${label}: systemd.gpt_auto=0 missing"
  grep -aqE 'root=(UUID|PARTUUID)=' "${cmd}" && record PASS "${label}: the root is named by UUID or PARTUUID" || record FAIL "${label}: no root=UUID/PARTUUID on the command line"
  if (( U_NOBOOT )); then
    guest_to "${RUN_DIR}/bootdir-${label}.txt" 30 "findmnt -rn -o SOURCE,FSTYPE,TARGET --mountpoint /boot; echo \"### devs \$(stat -c %d /) \$(stat -c %d /boot)\"; grub2-editenv - list" || true
    if ! grep -aqE ' /boot$' "${RUN_DIR}/bootdir-${label}.txt" && grep -aqE '^### devs ([0-9]+) \1$' "${RUN_DIR}/bootdir-${label}.txt"; then
      record PASS "${label}: /boot is a directory of the root file system (no mount, same device)"
    else record FAIL "${label}: /boot is a mount or another device (bootdir-${label}.txt)"; fi
    if [[ ${U_ROOT} == btrfs ]]; then
      grep -aqx 'blsdir=/root/boot/loader/entries' "${RUN_DIR}/bootdir-${label}.txt" && record PASS "${label}: grubenv blsdir=/root/boot/loader/entries" ||
        record FAIL "${label}: grubenv blsdir missing or wrong (bootdir-${label}.txt)"
      grep -aq '^menu_auto_hide=' "${RUN_DIR}/bootdir-${label}.txt" && record FAIL "${label}: menu_auto_hide set on a Btrfs root without /boot" ||
        record PASS "${label}: no menu_auto_hide (Btrfs root without /boot: visible menu)"
    fi
    # GRUB passes the BLS linux path it loaded as BOOT_IMAGE: the entry with GRUB's prefix of /boot booted.
    local prefix; prefix="$(u_boot_prefix)"
    head -n 1 "${cmd}" | grep -aqE "BOOT_IMAGE=(\([^)]*\))?${prefix}/vmlinuz-" &&
      record PASS "${label}: GRUB booted the BLS entry ${prefix}/vmlinuz-... (BOOT_IMAGE)" ||
      record FAIL "${label}: BOOT_IMAGE is not ${prefix}/vmlinuz-... (cmdline-${label}.txt)"
  fi
  if [[ ${U_ROOT} == btrfs ]]; then
    grep -aq 'rootflags=subvol=root' "${cmd}" && record PASS "${label}: rootflags=subvol=root for the Btrfs root" || record FAIL "${label}: rootflags=subvol=root missing for a Btrfs root"
  else
    grep -aq 'rootflags=' "${cmd}" && record FAIL "${label}: rootflags= although the root is ${U_ROOT}" || record PASS "${label}: no rootflags for the ${U_ROOT} root"
  fi
  local missing=""
  for mount_row in ${U_MOUNTS}; do
    grep -aqE "^${mount_row%%:*} ${mount_row#*:} " "${RUN_DIR}/mounts-${label}.txt" || missing+=" ${mount_row}"
  done
  [[ -z "${missing}" ]] && record PASS "${label}: every planned mount is there with its file system (${U_MOUNTS})" || record FAIL "${label}: missing mounts:${missing} (mounts-${label}.txt)"
  swaps="$(grep -acE '^/dev/(vd|sd|nvme)' "${RUN_DIR}/swaps-${label}.txt" || true)"
  if [[ ${swaps} == "${U_SWAPS}" ]]; then record PASS "${label}: ${U_SWAPS} swap partition(s) active"
  else record FAIL "${label}: ${swaps} swap partition(s) active, expected ${U_SWAPS} (swaps-${label}.txt)"; fi
  for line in "${U_FSTAB_RE[@]}"; do
    grep -aqE "${line}" "${RUN_DIR}/fstab-${label}.txt" && record PASS "${label}: fstab has a line matching ${line}" || record FAIL "${label}: no fstab line matching ${line} (fstab-${label}.txt)"
  done
  for line in "${U_FSTAB_ABSENT[@]}"; do
    grep -aqE "${line}" "${RUN_DIR}/fstab-${label}.txt" && record FAIL "${label}: fstab has a line matching ${line} (fstab-${label}.txt)" || record PASS "${label}: no fstab line matching ${line}"
  done
  record INFO "${label}: systemd says $(head -n 1 "${RUN_DIR}/system-${label}.txt" | tr -d '\0'); failed units: $(sed -n '2,$p' "${RUN_DIR}/system-${label}.txt" | grep -a 'failed' | tr -s ' ' | cut -d' ' -f1 | tr '\n' ' ')"
  case "${SCENARIO}:${U_CASE}" in
    u3:*|u13:*)
      guest_to "${RUN_DIR}/xfs-initramfs-${label}.txt" 120 "for i in /boot/initramfs-*.img; do n=\$(lsinitrd \"\$i\" 2>/dev/null | grep -c 'kernel/fs/xfs/xfs\\.ko'); echo \"\$i \$n\"; done" || true
      if [[ -s "${RUN_DIR}/xfs-initramfs-${label}.txt" ]] && ! grep -aqE ' 0$' "${RUN_DIR}/xfs-initramfs-${label}.txt"; then
        record PASS "${label}: xfs.ko is in every initramfs ($(wc -l < "${RUN_DIR}/xfs-initramfs-${label}.txt") images)"
      else record FAIL "${label}: an initramfs lacks xfs.ko (xfs-initramfs-${label}.txt)"; fi ;;
    u6:*)
      if grep -aq '41_ro_other_systems' "${RUN_DIR}/system-${label}.txt"; then record FAIL "u6: 41_ro_other_systems exists: the erased Ubuntu is still a menu entry (D1)"
      else record PASS "u6: no 41_ro_other_systems: the erased Ubuntu is not in the boot menu (D1)"; fi
      guest_to "${RUN_DIR}/u6-home-${label}.txt" 60 "ls -la /home /home/user; cd /home/user && sha256sum doc.bin note.txt" || true
      while read -r _ _ hash path; do
        grep -aq "^${hash}  ${path#/user/}\$" "${RUN_DIR}/u6-home-${label}.txt" && record PASS "u6: /home${path} reads unchanged in the booted system" || record FAIL "u6: /home${path} differs in the booted system (u6-home-${label}.txt)"
      done < "${U_FILES}" ;;
    u10:*)
      if grep -aq '41_ro_other_systems' "${RUN_DIR}/system-${label}.txt"; then record FAIL "u10: 41_ro_other_systems exists: the erased old Fedora is still a menu entry (D1)"
      else record PASS "u10: no 41_ro_other_systems: the erased old Fedora is not in the boot menu (D1)"; fi
      guest_to "${RUN_DIR}/u10-stub-${label}.txt" 30 "findmnt -no UUID /boot; cat /boot/efi/EFI/fedora/grub.cfg" || true
      local new_boot; new_boot="$(head -n 1 "${RUN_DIR}/u10-stub-${label}.txt" | tr -d '\r\0 ')"
      if [[ -n "${new_boot}" && ${new_boot} != "${U10_BOOT_UUID}" ]] &&
          grep -aqE "^search --no-floppy --root-dev-only --fs-uuid --set=dev ${new_boot}\$" "${RUN_DIR}/u10-stub-${label}.txt" &&
          ! grep -aqi "${U10_BOOT_UUID}" "${RUN_DIR}/u10-stub-${label}.txt"; then
        record PASS "u10: EFI/fedora/grub.cfg names the new /boot (${new_boot}), not the old one (D2)"
      else record FAIL "u10: EFI/fedora/grub.cfg does not name the new /boot (u10-stub-${label}.txt)"; fi ;;
    u14:*)
      # Top-level subvolumes (top level 5) only: systemd may add nested ones (var/lib/machines) below root.
      guest_to "${RUN_DIR}/u14-subvolumes-${label}.txt" 60 "btrfs subvolume list /; echo '### property'; btrfs property get -t inode /srv/data compression; echo '### property off'; btrfs property get -t inode /var/tmp compression; echo '### findmnt'; findmnt -rn -o TARGET,FSROOT,OPTIONS -t btrfs" || true
      local names; names="$(awk '/^### property/ { exit } / top level 5 path / { print $NF }' "${RUN_DIR}/u14-subvolumes-${label}.txt" | sort | tr '\n' ' ' | sed 's/ $//')"
      [[ ${names} == "${U_SUBVOLUME_NAMES}" ]] && record PASS "u14: the top-level subvolumes are exactly the planned ones (${names})" ||
        record FAIL "u14: top-level subvolumes '${names}', expected '${U_SUBVOLUME_NAMES}' (u14-subvolumes-${label}.txt)"
      grep -aqx 'compression=zstd' "${RUN_DIR}/u14-subvolumes-${label}.txt" && record PASS "u14: /srv/data (subvolume data) has compression=zstd" ||
        record FAIL "u14: /srv/data has no compression=zstd property (u14-subvolumes-${label}.txt)"
      grep -aqx 'compression=none' "${RUN_DIR}/u14-subvolumes-${label}.txt" && record PASS "u14: /var/tmp (subvolume var_tmp) has compression=none" ||
        record FAIL "u14: /var/tmp has no compression=none property (u14-subvolumes-${label}.txt)"
      grep -aqE '^/srv/data /data ' "${RUN_DIR}/u14-subvolumes-${label}.txt" && record PASS "u14: /srv/data shows the data subvolume (FSROOT /data)" ||
        record FAIL "u14: /srv/data is not the data subvolume (u14-subvolumes-${label}.txt)"
      grep -aqE '^/home ' "${RUN_DIR}/u14-subvolumes-${label}.txt" && record FAIL "u14: something is mounted at /home although home was removed" ||
        record PASS "u14: nothing mounted at /home (home removed from the list)"
      # Btrfs applies compress= per file system (the first mount's wins): no subvolume line carries one (G/E review E1);
      # the options are recorded, not graded.
      record INFO "u14: findmnt options / = $(awk '$1 == "/" { print $3 }' "${RUN_DIR}/u14-subvolumes-${label}.txt" | head -n 1); /srv/data = $(awk '$1 == "/srv/data" { print $3 }' "${RUN_DIR}/u14-subvolumes-${label}.txt" | head -n 1)" ;;
    u15:*)
      # Phase 2a / D: the kept file system was never reformatted (same UUID), its root belongs to root (review 6) and
      # it is labelled like a new one.
      guest_to "${RUN_DIR}/u15-kept-${label}.txt" 60 "findmnt -no UUID,FSTYPE ${U15_AT}; stat -c 'owner %u %g' ${U15_AT}; ls -Z -d /etc /usr/bin" || true
      if grep -aqiE "^${U15_ROOT_UUID} +${U15_FS}\$" "${RUN_DIR}/u15-kept-${label}.txt"; then
        record PASS "u15 ${U_CASE}: ${U15_AT} is the kept ${U15_FS} with its old UUID ${U15_ROOT_UUID}"
      else record FAIL "u15 ${U_CASE}: ${U15_AT} is not the kept ${U15_FS} ${U15_ROOT_UUID} (u15-kept-${label}.txt)"; fi
      if grep -aqx 'owner 0 0' "${RUN_DIR}/u15-kept-${label}.txt"; then record PASS "u15 ${U_CASE}: ${U15_AT} belongs to 0:0"
      else record FAIL "u15 ${U_CASE}: ${U15_AT} does not belong to 0:0 (u15-kept-${label}.txt)"; fi
      if grep -aq 'unlabeled_t' "${RUN_DIR}/u15-kept-${label}.txt"; then record FAIL "u15 ${U_CASE}: unlabelled files (u15-kept-${label}.txt)"
      else record PASS "u15 ${U_CASE}: /etc and /usr/bin carry SELinux labels"; fi ;;
    u9:4k)
      [[ "$(tail -n 1 "${RUN_DIR}/lsblk-${label}.txt" | tr -d '\r\0 ')" == 4096 ]] && record PASS "u9 4k: the installed system sees 4096-byte logical sectors" || record FAIL "u9 4k: the guest does not see 4096-byte sectors (lsblk-${label}.txt)" ;;
    u9:ntfs)
      guest_to "${RUN_DIR}/u9-ntfs-${label}.txt" 60 "ls -la /windata; cd /windata && sha256sum big.bin small.txt; findmnt -rn -o OPTIONS /windata" || true
      while read -r _ _ hash path; do
        grep -aq "^${hash}  ${path#/}\$" "${RUN_DIR}/u9-ntfs-${label}.txt" && record PASS "u9 ntfs: ${path} reads unchanged from the read-only NTFS" || record FAIL "u9 ntfs: ${path} differs on the NTFS mount (u9-ntfs-${label}.txt)"
      done < "${U_FILES}" ;;
  esac
}

u_after_boot_offline() {
  # After the first boot has been powered off: the kept volumes must still be clean (the mounts above are ro or ext4-clean).
  case "${SCENARIO}:${U_CASE}" in
    u6:*|u9:clone) u_grade_lines "fsck after boot" python3 "${SCRIPT_DIR}/qemu-v2-grade.py" table "${DISK1}" --before "${RUN_DIR}/foreign-parts.json" --run "${RUN_DIR}" --sector "${DISK_SECTOR}" ;;
  esac
}

u_boot_checks() {
  # u_boot_checks hidden|visible: the first boot of the installed disk and what the system looks like from inside.
  local menu="$1"
  if [[ ${menu} == hidden ]]; then
    check_hidden_boot boot1 || { power_off; return 1; }
  else
    boot_installed boot1
    wait_serial "${BOOT_SERIAL}" 'Press enter to boot the selected OS|highlighted' 120 && record PASS "boot1: GRUB menu shown on serial" || record FAIL "boot1: menu not shown"
    sleep 1; shot menu-boot1-roasd; keys --combo ret
    wait_booted boot1 || { power_off; return 1; }
    sleep 45; shot screen-boot1
  fi
  v2_inspect boot1
  power_off
  (( ! U_NOBOOT )) || grub_serial_errors boot1
}

grub_serial_errors() {
  # grub_serial_errors LABEL: GRUB's part of serial-LABEL.log (up to the kernel) has no "error:" line (env_block,
  # blsdir, BLS paths, a file system GRUB cannot read would all print one).
  local label="$1" log="${RUN_DIR}/serial-$1.log" out="${RUN_DIR}/grub-errors-$1.txt"
  awk '/EFI stub:|Linux version/ { exit } /error:/' "${log}" > "${out}" 2>/dev/null || true
  if [[ -s "${out}" ]]; then record FAIL "${label}: GRUB printed errors on serial: $(head -n 3 "${out}" | tr -d '\r\0' | tr '\n' ' ')"
  else record PASS "${label}: no GRUB error: line on serial"; fi
}

grub_cfg_header() {
  # grub_cfg_header LABEL: the generated 00_header lines of the target grub.cfg (how env_block is resolved) and the
  # environment the booted system sees, into grubcfg-00_header-LABEL.txt.
  local out="${RUN_DIR}/grubcfg-00_header-$1.txt"
  guest_to "${out}" 30 "sed -n '/BEGIN \/etc\/grub.d\/00_header/,/END \/etc\/grub.d\/00_header/p' /boot/grub2/grub.cfg; echo '### grub2-editenv list'; grub2-editenv - list" || true
  record INFO "$1: 00_header env lines: $(grep -aE 'env_block|load_env' "${out}" | tr -s ' ' | tr '\n' ';' | cut -c1-400)"
}

u_visible_noboot() {
  # u11: Btrfs root without /boot, visible menu (decision a). Two boots: GRUB must print no "error:" on either (the
  # second one reads boot_success from the Btrfs env_block written by the first); 00_header saved on both.
  local label
  for label in boot1 boot2; do
    boot_installed "${label}"
    if wait_serial "${BOOT_SERIAL}" 'Press enter to boot the selected OS|highlighted' 120; then record PASS "${label}: GRUB menu shown on serial (visible policy)"
    else record FAIL "${label}: GRUB menu not shown on serial (expected visible)"; fi
    sleep 1; shot "menu-${label}"; keys --combo ret
    if ! wait_booted "${label}"; then power_off; grub_serial_errors "${label}"; return 1; fi
    if [[ ${label} == boot1 ]]; then sleep 45; shot "screen-${label}"; v2_inspect "${label}"; fi
    grub_cfg_header "${label}"
    power_off
    grub_serial_errors "${label}"
  done
}

u_luks_console() {
  # u16, u17 (review 9; test only): console=ttyS0 on every BLS entry of the installed /boot, so the LUKS prompt is on
  # serial. Done in the live guest after every install check read the untouched entries.
  guest 60 "t=/run/ro-console; mkdir -p \$t
    boot=\$(lsblk -nrpo NAME,PARTLABEL ${LIVE_TARGET} | awk '\$2==\"RoASD_Boot\"{print \$1}')
    mount \"\$boot\" \$t && sed -i '/^options /s/\$/ console=tty0 console=ttyS0,115200/' \$t/loader/entries/*.conf &&
    grep -h '^options' \$t/loader/entries/*.conf; rc=\$?; umount \$t; exit \$rc" &&
    record INFO "u16/u17: console=ttyS0 added to the installed BLS entries (test only)" ||
    record FAIL "u16/u17: console=ttyS0 could not be added to the installed BLS entries"
}

LUKS_PROMPT='Please enter passphrase|[Pp]assphrase for'
luks_unlock() {
  # luks_unlock LABEL (u16, u17; review 9): the booted system waits for the LUKS passphrase (the initramfs for an
  # encrypted root, the system itself for /home). Type the test passphrase once per prompt seen on serial (a reboot
  # after a first-boot relabel asks again; so does a lost keystroke) until the guest agent answers. Without any prompt
  # on serial within 180 s, fall back to typing every 40 s. At most five tries; each one is logged.
  local label="$1" tries=0 seen=0 count waited=0
  while (( tries < 5 && waited < 900 )); do
    count="$(grep -acE "${LUKS_PROMPT}" "${BOOT_SERIAL}" 2>/dev/null || true)"; count="${count:-0}"
    if (( count > seen )) || (( count == 0 && waited >= 180 && waited % 40 == 0 )); then
      seen="${count}"; tries=$((tries + 1)); sleep 2
      shot "luks-prompt-${label}-${tries}"
      record INFO "${label}: LUKS try ${tries} ($( (( count )) && echo "prompt ${count} on serial" || echo 'no prompt on serial, timed'))"
      keys --text "${LUKS_TEST_PASSPHRASE}" --enter || true
    fi
    if (( tries )) && qga --timeout 5 ready >> "${QGA_LOG}" 2>&1; then
      record PASS "${label}: the LUKS passphrase typed at boot unlocked the system (${tries} tries, ${seen} prompts on serial)"
      return 0
    fi
    kill -0 "${QEMU_PID}" 2>/dev/null || break
    sleep 5; waited=$((waited + 5))
  done
  record FAIL "${label}: the system did not come up after ${tries} LUKS tries (${seen} prompts on serial; luks-prompt-${label}-*.png)"
  return 1
}

luks_inspect() {
  # luks_inspect LABEL (u16, u17): what the booted system shows of the encrypted file system.
  local label="$1" out="${RUN_DIR}/luks-$1.txt" uuid
  guest_to "${out}" 60 "echo '### source'; findmnt -no SOURCE --mountpoint '${U_LUKS}'; echo '### crypttab'; cat /etc/crypttab
    echo '### cmdline'; cat /proc/cmdline
    dev=\$(findmnt -no SOURCE --mountpoint '${U_LUKS}'); echo '### status'; cryptsetup status \"\$dev\"
    back=\$(cryptsetup status \"\$dev\" | awk '\$1==\"device:\"{print \$2}'); echo '### dump'; cryptsetup luksDump \"\$back\" | grep -E '^(Version|UUID):'
    echo '### initramfs'; lsinitrd -m /boot/initramfs-\$(uname -r).img | grep -x crypt; lsinitrd /boot/initramfs-\$(uname -r).img | grep -c 'usr/lib/systemd/systemd-cryptsetup\$'
    echo '### vconsole'; cat /etc/vconsole.conf; echo '### initramfs vconsole'; lsinitrd -f etc/vconsole.conf /boot/initramfs-\$(uname -r).img" || true
  # Review 1: the console keymap the passphrase was typed in (US live layout, or Turkish Q for u16 tr).
  local keymap=us; [[ ${U_CASE} != tr ]] || keymap=trq
  awk '/^### vconsole/ { d=1; next } /^###/ { d=0 } d' "${out}" | grep -aqx "KEYMAP=${keymap}" &&
    record PASS "${label}: /etc/vconsole.conf has KEYMAP=${keymap}" || record FAIL "${label}: /etc/vconsole.conf lacks KEYMAP=${keymap} (luks-${label}.txt)"
  if [[ ${U_LUKS} == / ]]; then
    awk '/^### initramfs vconsole/ { d=1; next } d' "${out}" | grep -aqx "KEYMAP=${keymap}" &&
      record PASS "${label}: the initramfs carries KEYMAP=${keymap}" || record FAIL "${label}: the initramfs lacks KEYMAP=${keymap} (luks-${label}.txt)"
  fi
  uuid="$(awk '/^### dump/ { d=1; next } d && $1 == "UUID:" { print $2; exit }' "${out}")"
  if [[ -n ${uuid} ]] && grep -aqx "/dev/mapper/luks-${uuid}" "${out}"; then record PASS "${label}: ${U_LUKS} is mounted from the dm-crypt device luks-${uuid}"
  else record FAIL "${label}: ${U_LUKS} is not mounted from its luks-<UUID> mapper (luks-${label}.txt)"; fi
  awk '/^### dump/ { d=1; next } /^###/ { d=0 } d' "${out}" | grep -aqE '^Version:\s+2$' && record PASS "${label}: the LUKS header is LUKS2" ||
    record FAIL "${label}: the LUKS header is not LUKS2 (luks-${label}.txt)"
  [[ -n ${uuid} ]] && grep -aqx "luks-${uuid} UUID=${uuid} none discard" "${out}" && record PASS "${label}: crypttab names the LUKS device (Fedora form)" ||
    record FAIL "${label}: crypttab lacks 'luks-${uuid} UUID=${uuid} none discard' (luks-${label}.txt)"
  local cmd; cmd="$(awk '/^### cmdline/ { getline; print; exit }' "${out}")"
  if [[ ${U_LUKS} == / ]]; then
    [[ -n ${uuid} && " ${cmd} " == *" rd.luks.uuid=${uuid} "* ]] && record PASS "${label}: rd.luks.uuid names the root's LUKS device" ||
      record FAIL "${label}: rd.luks.uuid=${uuid} missing from the kernel command line"
    awk '/^### initramfs/ { d=1; next } d' "${out}" | grep -aqx crypt && record PASS "${label}: the initramfs has dracut's crypt module" ||
      record FAIL "${label}: the initramfs lacks dracut's crypt module (luks-${label}.txt)"
  else
    [[ " ${cmd} " != *" rd.luks.uuid="* ]] && record PASS "${label}: no rd.luks.uuid (the root is not encrypted)" ||
      record FAIL "${label}: rd.luks.uuid on the command line although only ${U_LUKS} is encrypted"
  fi
}

u_finish_luks() {
  # u16, u17 (phase 2a / F): as u_finish with a hidden menu, but the boot waits for the LUKS passphrase.
  check_v2_install_log
  u_offline_checks
  read_grubenv "after-install" || true
  live_has menu_auto_hide=1 && record PASS "install: menu_auto_hide=1 (hidden policy)" || record FAIL "install: menu_auto_hide=1 missing although no other system is kept"
  boot_installed boot1
  if luks_unlock boot1 && wait_booted boot1; then
    sleep 30; shot screen-boot1
    luks_inspect boot1
    v2_inspect boot1
  fi
  power_off
}

u_finish() {
  # Everything after a finished v2 install, for u1..u7, u9..u13 (u8 never installs).
  check_v2_install_log
  u_offline_checks
  # u11..u13: no /boot partition to read offline (live_probe_v2 read grubenv on the root).
  (( U_NOBOOT )) || read_grubenv "after-install" || true
  if [[ ${U_MENU} == hidden ]]; then
    live_has menu_auto_hide=1 && record PASS "install: menu_auto_hide=1 (hidden policy)" || record FAIL "install: menu_auto_hide=1 missing although no other system is kept"
    u_boot_checks hidden || true
    u_after_boot_offline
  else
    live_has menu_auto_hide=1 && record FAIL "install: menu_auto_hide set although the menu must be visible" || record PASS "install: no menu_auto_hide (visible policy)"
    if (( U_NOBOOT )); then
      u_visible_noboot || true
    else
      u_boot_checks visible || true
      check_windows_entry boot2
      foreign_hash after-boots
    fi
  fi
}

u_plan_selfcheck() {
  # --prepare-only: the plan against the disk just built, with the helper's own planner (no VM).
  local plan="${RUN_DIR}/v2-plan.json" line
  python3 "${SCRIPT_DIR}/qemu-v2-grade.py" plan "${DISK1}" --plan "${plan}" --sector "${DISK_SECTOR}" || fail "${SCENARIO}: the plan does not resolve against its own disk (above)."
  if [[ -f "${RUN_DIR}/v2-plan2.json" ]]; then
    # The re-plan is for the table after the power cut (slot 3 deleted, slot 4 shrunk): make that table in a copy.
    cp --reflink=auto --sparse=always "${DISK1}" "${RUN_DIR}/disk-cut.img"
    sfdisk --quiet --no-reread --no-tell-kernel --delete "${RUN_DIR}/disk-cut.img" 3
    printf 'size=12G\n' | sfdisk --quiet --no-reread --no-tell-kernel -N 4 "${RUN_DIR}/disk-cut.img"
    python3 "${SCRIPT_DIR}/qemu-v2-grade.py" plan "${RUN_DIR}/disk-cut.img" --plan "${RUN_DIR}/v2-plan2.json" --sector "${DISK_SECTOR}" ||
      fail "${SCENARIO}: the re-plan does not resolve against the table after the power cut (above)."
    rm -f "${RUN_DIR}/disk-cut.img"
  fi
}


check_u7_interrupted() {
  # After the power cut: slot 3 deleted, slot 4 shrunk (clean), slots 1 and 2 untouched, no Ro-ASD partition yet.
  u_grade_lines "interrupted" python3 "${SCRIPT_DIR}/qemu-v2-grade.py" interrupted "${DISK1}" --before "${RUN_DIR}/foreign-parts.json" \
    --deleted 3 --shrunk 4 --intact 1,2 --run "${RUN_DIR}" --sector "${DISK_SECTOR}"
  if grep -aq 'RO_S6_TRAP' "${RUN_DIR}/serial-live-phase1.log" 2>/dev/null; then record PASS "u7: the table write the guest was cut at really happened (sfdisk trap fired)"
  else record FAIL "u7: no sfdisk trap in the first live run (serial-live-phase1.log)"; fi
}

info "Scenario ${SCENARIO}; run directory ${RUN_DIR}"
record INFO "scenario=${SCENARIO} secure_boot=${SECURE_BOOT} iso=${ISO_PATH} rpm=${RPM_PATH} extra=${EXTRA_RPMS[*]:-none} git=$(git -C "${REPO_ROOT}" rev-parse --short HEAD 2>/dev/null || echo unknown)"
(( PREPARE_ONLY )) || cp -f "${OVMF_VARS}" "${VARS}"
case "${SCENARIO}" in
  w1|r1|s1|s2|s5|u4) [[ -f "${RO_DISK1_FROM:-}" ]] || fail "${SCENARIO} needs RO_DISK1_FROM (an installed Windows disk)."
    cp --reflink=auto --sparse=always "${RO_DISK1_FROM}" "${DISK1}"; chmod u+w "${DISK1}"
    [[ -z "${RO_VARS_FROM:-}" ]] || cp -f "${RO_VARS_FROM}" "${VARS}"
    [[ -z "${RO_TPM_FROM:-}" ]] || cp -r "${RO_TPM_FROM}" "${RUN_DIR}/tpm"; chmod -R u+w "${RUN_DIR}/tpm"
    if [[ ${SCENARIO} == r1 ]]; then
      # The copy's free space at the end holds the fake Ubuntu (slot 5, 44 GiB) and its ESP stub.
      printf 'size=44G, type=0FC63DAF-8483-4772-8E79-3D69D8477DE4, name="ubuntu-root"\n' |
        sfdisk --quiet --append --no-reread --no-tell-kernel "${DISK1}" || fail "no room for the fake Ubuntu partition (grow the copy)."
      make_fake_ubuntu "${DISK1}" 5 1 with-cfg
    fi
    if [[ ${SCENARIO} =~ ^(s|u4) ]]; then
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
  r6) [[ -f "${RO_DISK1_FROM:-}" ]] || fail "r6 needs RO_DISK1_FROM (disk1.img of a t1 run)."
    cp --reflink=auto --sparse=always "${RO_DISK1_FROM}" "${DISK1}"; chmod u+w "${DISK1}" ;;
  s3|s4|s6) make_ntfs_data_disk ;;
  u16|u17) truncate -s "${DISK_SIZE}" "${DISK1}" ;;
  u1|u2|u3|u11|u12|u13|u14) truncate -s "${DISK_SIZE}" "${DISK1}" ;;
  u5) make_u5_disk ;;
  u6) make_u6_disk ;;
  u7) make_u7_disk
    if [[ -n "${U_TRAP}" ]]; then
      # sfdisk wrapper for the disposable live overlay (installed by boot_live_and_install)
      cat > "${RUN_DIR}/sfdisk-trap.sh" <<TRAP
#!/bin/sh
/usr/sbin/sfdisk.real "\$@"
rc=\$?
case " \$* " in
  *" /proc/self/fd/"*)
    if [ \$rc -eq 0 ]; then
      n=\$(cat /run/ro-trap-count 2>/dev/null || echo 0); n=\$((n + 1)); echo \$n > /run/ro-trap-count
      if [ \$n -eq ${U_TRAP} ]; then echo RO_S6_TRAP > /dev/ttyS0; sync; echo o > /proc/sysrq-trigger; sleep 600; fi
    fi ;;
esac
exit \$rc
TRAP
    fi ;;
  u8) if [[ ${U_CASE} == hiber ]]; then
      [[ -f "${RO_DISK1_FROM:-}" ]] || fail "u8 hiber needs RO_DISK1_FROM (the prepared Windows disk)."
      cp --reflink=auto --sparse=always "${RO_DISK1_FROM}" "${DISK1}"; chmod u+w "${DISK1}"
      [[ -z "${RO_VARS_FROM:-}" ]] || cp -f "${RO_VARS_FROM}" "${VARS}"
      [[ -z "${RO_TPM_FROM:-}" ]] || { cp -r "${RO_TPM_FROM}" "${RUN_DIR}/tpm"; chmod -R u+w "${RUN_DIR}/tpm"; }
      check_windows_c_size "${DISK1}" 3
      patch_hiberfil "${DISK1}" 3
      sha256sum "${DISK1}" > "${RUN_DIR}/whole-before.txt"
    else make_u8_disk; fi ;;
  u9) make_u9_disk ;;
  u10) make_u10_disk ;;
  u15) make_u15_disk
    [[ ! ${U_CASE} =~ ^(file|dirty)$ ]] || sha256sum "${DISK1}" > "${RUN_DIR}/whole-before.txt" ;;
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
  t3) "${SCRIPT_DIR}/qemu-fake-windows-esp.sh" --output "${DISK1}" --disk-size "${DISK_SIZE}" --esp-mib "${RO_ESP_MIB:-260}"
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
  *) if [[ -n "${RO_DISK1_FROM:-}" ]]; then cp --reflink=auto --sparse=always "${RO_DISK1_FROM}" "${DISK1}"; cp -f "${RO_VARS_FROM:-${OVMF_VARS}}" "${VARS}"; fi
    truncate -s "${DISK_SIZE}" "${DISK1}" ;;
esac
[[ "${SCENARIO}" != t2 ]] || "${SCRIPT_DIR}/qemu-fake-windows-esp.sh" --output "${DISK2}" --disk-size 2G

if [[ ${SCENARIO} =~ ^u ]]; then
  write_u_plan
  record INFO "u plan: $(tr -d '\n' < "${RUN_DIR}/v2-plan.json" | cut -c1-600)"
  if (( PREPARE_ONLY )); then u_plan_selfcheck; info "prepare-only: ${DISK1} and ${RUN_DIR}/v2-plan.json are ready."; exit 0; fi
fi
(( ! PREPARE_ONLY )) || { info "prepare-only: ${DISK1} is ready."; exit 0; }

foreign_hash before
install_ok=0
boot_live_and_install && install_ok=1
[[ ${SCENARIO} =~ ^(t[145]|v1)$ ]] || (( TWO_PHASE )) || foreign_hash after-install
if (( install_ok )) && [[ ${SCENARIO} =~ ^r[12456]$ ]]; then check_replace_range; fi
if (( install_ok )) && (( TWO_PHASE )); then
  # Phase 1 ended at the table write; the second live boot reinstalls and must resume (u7: re-plan).
  foreign_hash after-interrupt
  if [[ ${SCENARIO} == u7 ]]; then check_u7_interrupted; else check_shrink_table interrupted; fi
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
    u16|u17) u_finish_luks ;;
    u[1-79]|u1[0-4]) u_finish ;;
    u15)
      if [[ ! ${U_CASE} =~ ^(file|dirty)$ ]]; then u_finish
      else
        # Refused (kept_not_empty): not one byte of the disk may differ.
        sha256sum "${DISK1}" > "${RUN_DIR}/whole-after.txt"
        cmp -s "${RUN_DIR}/whole-before.txt" "${RUN_DIR}/whole-after.txt" &&
          record PASS "u15 ${U_CASE}: the whole disk is byte-identical after the refusal" ||
          record FAIL "u15 ${U_CASE}: the disk changed although the kept file system was refused"
      fi ;;
    r3|s2|l3|l4|u8)
      # Refused: not one byte of the disk may differ.
      sha256sum "${DISK1}" > "${RUN_DIR}/whole-after.txt"
      cmp -s "${RUN_DIR}/whole-before.txt" "${RUN_DIR}/whole-after.txt" &&
        record PASS "${SCENARIO}: the whole disk is byte-identical after the refusal" ||
        record FAIL "${SCENARIO}: the disk changed although the partition was refused" ;;
    r2|r5|r6|s3|s4|s6|l2|l5)
      read_grubenv "after-install" || true
      live_has menu_auto_hide=1 && record PASS "install: menu_auto_hide=1 (hidden policy)" ||
        record FAIL "install: menu_auto_hide=1 missing although no other system is kept"
      if check_hidden_boot boot1; then [[ ${SCENARIO} != r6 ]] || check_new_boot; power_off; fi ;;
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
    t1)
      read_grubenv "after-install" || true
      live_has menu_auto_hide=1 && record PASS "install: menu_auto_hide=1 (hidden policy)" ||
        record FAIL "install: menu_auto_hide=1 missing for a single-system install"
      live_has boot_success=1 && record PASS "install: boot_success=1" ||
        record FAIL "install: boot_success=1 missing"
      check_hidden_boot boot1 && power_off ;;
    t5) scenario_t5 ;;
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
    t2|t3|w1|r1|s1)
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
