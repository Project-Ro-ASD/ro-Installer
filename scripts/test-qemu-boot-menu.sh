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
# Pre-existing partitions are hashed before and after (the reused ESP differs).
# Extra knobs for unattended campaigns, all optional environment variables:
#   RO_RUN_TAG        name added to the run directory
#   RO_KEEP_UNBOOTED  keep a copy of the installed disk before its first boot
#   RO_ENFORCING      live system enforcing while the installer runs
#   RO_ESP_MIB        size of the pre-made ESP (t3, m2, m3)
#   RO_SREL           put loader/entries.srel (type1) on the pre-made ESP
#   RO_NTFS           NTFS image written into the fake Windows data partition
#   RO_KILL_COPY      kill QEMU during the copy (regex: leading GB digits)
#   RO_DISK1_FROM, RO_VARS_FROM  start from an existing disk and variable store
#   RO_TPM_FROM       w1: swtpm state directory to copy (the Windows install's TPM)
# Layout graded: ESP, 2 GiB ext4 /boot (RoASD_Boot), Btrfs root; the grubenv is
# a plain 1024-byte file on /boot.
# Every disk is a sparse raw image under outputs/vm/; nothing needs root.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

usage() {
  cat <<'EOF'
Usage:
  scripts/test-qemu-boot-menu.sh --scenario t1..t4|v1|m1..m3 --iso PATH [options]

Options:
  --scenario NAME        t1..t4, v1, m1..m3 (see header of this script).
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
  t1|t2|t3|t4|v1|w1|m1|m2|m3) ;;
  *) fail "--scenario must be one of t1, t2, t3, t4. Got: ${SCENARIO:-<none>}" ;;
esac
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
if [[ ${SCENARIO} == w1 ]]; then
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
  [[ ${SCENARIO} != w1 ]] || drives=(-drive "file=${DISK1},format=raw,if=none,id=d1,cache=unsafe"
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
  if [[ "$(cut -d' ' -f1,2 "${out}")" == "$(cut -d' ' -f1,2 "${RUN_DIR}/foreign-before.txt")" ]]; then
    record PASS "foreign $1: pre-existing partitions/disk byte-identical"
  else record INFO "foreign $1: pre-existing content DIFFERS (see foreign-*.txt)"; fi
  if [[ $1 == after-install ]]; then
    # Only an ESP that is shared may change (EFI/fedora is added there).
    if cmp -s <(grep -vi 'C12A7328-F81F-11D2-BA4B-00A0C93EC93B' "${out}" | cut -d' ' -f1,2) \
              <(grep -vi 'C12A7328-F81F-11D2-BA4B-00A0C93EC93B' "${RUN_DIR}/foreign-before.txt" | cut -d' ' -f1,2); then
      record PASS "foreign $1: every pre-existing partition except the ESP is byte-identical"
    else
      record FAIL "foreign $1: a pre-existing partition other than the ESP changed"
    fi
  fi
  cmp -s <(cut -d' ' -f3- "${out}") <(cut -d' ' -f3- "${RUN_DIR}/foreign-before.txt") &&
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

boot_live_and_install() {
  local serial="${RUN_DIR}/serial-live.log"
  info "Booting live ISO (SELinux permissive for the confined guest agent)."
  local live=(-cdrom "${ISO_PATH}" -boot once=d)
  [[ ${SCENARIO} != v1 ]] || LIVE_TARGET=/dev/vdb
  if [[ ${SCENARIO} == w1 ]]; then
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
  if [[ ${status} -eq 0 ]]; then
    record PASS "install: $(grep -a 'INSTALL_OK' "${RUN_DIR}/driver-qga.log" | tail -n 1)"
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
  live_grubenv "after-install" || true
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
  if sed -n 2p "${RUN_DIR}/grubenv-guest-${label}.txt" | grep -qE '^/dev/[sv]da[0-9]+ ext4 /boot$'; then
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
  # 41_ro_other_systems is the last generator: End selects its entry.
  keys --combo end; sleep 1
  keys --combo ret
  if [[ ${SCENARIO} == w1 ]]; then
    # Signed by Microsoft: it must start with Secure Boot on as well.
    if wait_serial "${BOOT_SERIAL}" 'RO_WINDOWS_UP' 420; then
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
  w1) [[ -f "${RO_DISK1_FROM:-}" ]] || fail "w1 needs RO_DISK1_FROM (an installed Windows disk)."
    cp --reflink=auto --sparse=always "${RO_DISK1_FROM}" "${DISK1}"; chmod u+w "${DISK1}"
    [[ -z "${RO_VARS_FROM:-}" ]] || cp -f "${RO_VARS_FROM}" "${VARS}"
    [[ -z "${RO_TPM_FROM:-}" ]] || cp -r "${RO_TPM_FROM}" "${RUN_DIR}/tpm"; chmod -R u+w "${RUN_DIR}/tpm" ;;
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
[[ ${SCENARIO} =~ ^(t[14]|v1)$ ]] || foreign_hash after-install
if (( install_ok )); then
  case "${SCENARIO}" in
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
    t2|t3|m2|w1)
      read_grubenv "after-install" || true
      live_has menu_auto_hide=1 && record FAIL "install: menu_auto_hide set although Windows was retained" ||
        record PASS "install: no menu_auto_hide (visible policy)"
      check_windows_entry boot1
      # The Ro-ASD entry of the same menu, on a fresh start.
      boot_installed boot2
      wait_serial "${BOOT_SERIAL}" 'Press enter to boot the selected OS|highlighted' 120 || record FAIL "boot2: menu not shown"
      sleep 1; shot menu-boot2; keys --combo ret
      wait_booted boot2 && { sleep 45; shot screen-boot2; } || true
      power_off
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
