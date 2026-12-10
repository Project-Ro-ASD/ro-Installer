#!/usr/bin/env bash
set -Eeuo pipefail

# Make a Windows test disk that an NTFS shrink can start from (scenarios s1, s2, s5).
#
# The installed Windows 11 disk has a 43 GiB C: and WinRE right behind it; Ro-ASD
# needs at least 42 GiB next to the 20 GiB Windows keeps, so C: must be bigger first.
#   prepare IN_DIR OUT_DIR [GIB]   IN_DIR holds win.img, win.fd and tpm/ (never changed).
#                                  OUT_DIR gets win.img, win.fd and tpm/ with C: grown to
#                                  GIB (default 100) and WinRE moved to the end of the disk.
#   grow IN_IMG OUT_IMG [GIB]      only the offline part of prepare (no Windows boot).
#   settle IMG VARS TPM_DIR        boot Windows once, wait for RO_WINDOWS_UP on COM1 (chkdsk
#                                  has run by then), shut it down with ACPI, wait for QEMU.
# ntfsresize leaves the volume flagged; one real Windows boot with a clean shutdown
# clears that, and only then is C: "clean" for the helper. Nothing needs root; no
# host block device is touched. Run it once; the result is the RO_DISK1_FROM of s1/s2/s5.

info() { printf '[%s] %s\n' "$(date '+%F %T')" "$*"; }
fail() { info "[FATAL] $*"; exit 1; }

for cmd in python3 sfdisk ntfsresize fallocate dd; do
  command -v "${cmd}" >/dev/null 2>&1 || fail "${cmd} not found."
done

grow() {
  local in="$1" out="$2" gib="${3:-100}" scratch table
  [[ -f "${in}" ]] || fail "disk image not found: ${in}"
  [[ ${gib} =~ ^[0-9]+$ ]] || fail "GIB must be numeric."
  [[ ! -e "${out}" ]] || fail "${out} exists; refusing to overwrite."
  table="$(python3 - "${in}" "${gib}" <<'PY'
import json, subprocess, sys
img, gib = sys.argv[1], int(sys.argv[2])
t = json.loads(subprocess.run(['sfdisk', '-J', img], capture_output=True, check=True, text=True).stdout)['partitiontable']
parts = t['partitions']
num = lambda p: int(p['node'].rsplit('img', 1)[1])
ntfs = [p for p in parts if p['type'].upper() == 'EBD0A0A2-B9E5-4433-87C0-68B6B72699C7']
rec = [p for p in parts if p['type'].upper() == 'DE94BBA4-06D1-4D40-A16A-BFD50179D6AC']
if len(ntfs) != 1 or len(rec) != 1 or rec[0]['start'] < ntfs[0]['start'] + ntfs[0]['size']:
    sys.exit('expected one basic data partition followed by one recovery partition')
if any(p['start'] > rec[0]['start'] for p in parts):
    sys.exit('the recovery partition must be the last one')
# Windows' own geometry: the NTFS volume fills the partition exactly (boot-sector total
# sectors + 1 backup sector == partition sectors), and the installer refuses anything else.
# ntfsresize ends the volume on a cluster boundary, so the partition is sized to make that exact.
with open(img, 'rb') as f:
    f.seek(ntfs[0]['start'] * 512)
    spc = f.read(512)[13]
if not spc or spc & (spc - 1):
    sys.exit('C: has no NTFS boot sector with a sane cluster size')
size = gib * 2048 * 1024 - (spc - 1)
new_re = (t['lastlba'] + 1 - rec[0]['size']) // 2048 * 2048
if ntfs[0]['start'] + size > new_re or size <= ntfs[0]['size']:
    sys.exit('GIB does not fit the disk or does not grow C:')
print(num(ntfs[0]), ntfs[0]['start'], ntfs[0]['size'], size, num(rec[0]), rec[0]['start'], rec[0]['size'], new_re)
PY
)" || fail "partition table of ${in}: ${table}"
  local n nstart nsize newsize r rstart rsize newre
  read -r n nstart nsize newsize r rstart rsize newre <<< "${table}"
  info "C: is slot ${n} (${nsize} sectors) -> ${newsize} sectors; WinRE slot ${r} ${rstart} -> ${newre}"
  cp --reflink=auto --sparse=always "${in}" "${out}"; chmod u+w "${out}"
  # WinRE moves to the end of the disk (bytes first, then the table entry, then its old place is cleared).
  dd if="${out}" of="${out}" bs=1M iflag=skip_bytes,count_bytes oflag=seek_bytes conv=notrunc status=none \
    skip=$((rstart * 512)) seek=$((newre * 512)) count=$((rsize * 512))
  printf 'start=%d, size=%d\n' "${newre}" "${rsize}" | sfdisk --quiet --no-reread --no-tell-kernel -N "${r}" "${out}"
  fallocate --punch-hole --offset $((rstart * 512)) --length $((rsize * 512)) "${out}"
  printf 'size=%d\n' "${newsize}" | sfdisk --quiet --no-reread --no-tell-kernel -N "${n}" "${out}"
  python3 - "${in}" "${out}" "${n}" "${r}" <<'PY' || fail "type, GUID, name or attributes changed while editing the table"
import json, subprocess, sys
get = lambda img: {int(p['node'].rsplit('img', 1)[1]): p for p in json.loads(subprocess.run(
    ['sfdisk', '-J', img], capture_output=True, check=True, text=True).stdout)['partitiontable']['partitions']}
before, after = get(sys.argv[1]), get(sys.argv[2])
assert set(before) == set(after)
for n in map(int, sys.argv[3:]):
    assert all(before[n].get(k) == after[n].get(k) for k in ('type', 'uuid', 'name', 'attrs')), n
PY
  # The NTFS grows inside a scratch file (ntfsresize cannot work at an offset): out and back in.
  scratch="${out}.c-volume"
  dd if="${out}" of="${scratch}" bs=4M iflag=skip_bytes,count_bytes skip=$((nstart * 512)) count=$((nsize * 512)) conv=sparse status=none
  truncate -s $((newsize * 512)) "${scratch}"
  ntfsresize --force --no-progress-bar -s $((newsize * 512)) "${scratch}" < /dev/null
  # ntfsresize leaves "chkdsk scheduled" set and Windows 11 boots without clearing it, so the
  # settle check below would always fail. ntfsfix checks $MFT/$MFTMirr and clears that flag;
  # the Windows boot and clean shutdown that follow are still verified by settle.
  command -v ntfsfix >/dev/null 2>&1 || fail "ntfsfix not found."
  ntfsfix -d "${scratch}" < /dev/null
  # Clear the whole old range first: a sparse write never writes zero blocks.
  fallocate --punch-hole --offset $((nstart * 512)) --length $((nsize * 512)) "${out}"
  dd if="${scratch}" of="${out}" bs=4M oflag=seek_bytes seek=$((nstart * 512)) conv=notrunc,sparse status=none
  python3 - "${scratch}" "${newsize}" <<'PY' || fail "the grown NTFS does not fill C: exactly (Windows geometry)"
import struct, sys
img, sectors = sys.argv[1], int(sys.argv[2])
with open(img, 'rb') as f:
    boot = f.read(512); f.seek((sectors - 1) * 512); backup = f.read(512)
assert boot[3:11] == b'NTFS    ' and struct.unpack_from('<Q', boot, 40)[0] + 1 == sectors and backup == boot
PY
  rm -f "${scratch}"
  info "grown: ${out}"
}

settle() {
  local img="$1" vars="$2" tpm="$3" ovmf=/usr/share/edk2/ovmf work cimg sock serial qmp pid waited=0
  for f in "${img}" "${vars}"; do [[ -f "${f}" ]] || fail "missing ${f}"; done
  [[ -d "${tpm}" ]] || fail "missing TPM state ${tpm}"
  for cmd in qemu-system-x86_64 swtpm; do command -v "${cmd}" >/dev/null 2>&1 || fail "${cmd} not found."; done
  [[ -r /dev/kvm && -w /dev/kvm ]] || fail "KVM is required (/dev/kvm)."
  # Sockets need a short path (QEMU: < 108 bytes), so work stays in /tmp; the C:-sized copy
  # goes beside the image instead (cimg), since /tmp is a small tmpfs.
  work="$(mktemp -d)"; sock="${work}/tpm.sock"; serial="${work}/serial.log"; qmp="${work}/qmp.sock"
  cimg="$(dirname "${img}")/settle-c.img"
  # What Windows 11 was installed with: SATA disk, Secure Boot firmware, but no TPM here.
  # With a TPM, Windows 11 starts automatic device encryption on this boot and C: comes back
  # BitLocker-encrypted ("-FVE-FS-"), which the installer rightly refuses to shrink. Without a
  # TPM, device encryption cannot start. The scenarios still attach the TPM (${tpm} is kept).
  qemu-system-x86_64 -name ro-win-settle -enable-kvm -cpu host,hv_relaxed,hv_spinlocks=0x1fff,hv_vapic,hv_time \
    -m 4096 -smp 4 -machine q35,smm=on -global driver=cfi.pflash01,property=secure,value=on -global ICH9-LPC.disable_s3=1 \
    -drive "if=pflash,format=qcow2,readonly=on,file=${ovmf}/OVMF_CODE_4M.secboot.qcow2" \
    -drive "if=pflash,format=qcow2,file=${vars}" \
    -drive "file=${img},format=raw,if=none,id=d0,cache=unsafe" -device ide-hd,drive=d0,bus=ide.0,bootindex=1 \
    -net none -vga std -display none -rtc base=localtime \
    -serial "file:${serial}" -qmp "unix:${qmp},server=on,wait=off" > "${work}/qemu.log" 2>&1 &
  pid=$!
  info "Windows booting (chkdsk may run first); serial ${serial}"
  until grep -aq RO_WINDOWS_UP "${serial}" 2>/dev/null; do
    kill -0 "${pid}" 2>/dev/null || fail "QEMU ended before Windows reported RO_WINDOWS_UP (${work})."
    sleep 5; waited=$((waited + 5))
    (( waited < 2400 )) || { kill "${pid}"; fail "no RO_WINDOWS_UP after 40 minutes (${work})."; }
  done
  sleep 90
  python3 - "${qmp}" <<'PY'
import json, socket, sys
with socket.socket(socket.AF_UNIX) as s:
    s.connect(sys.argv[1]); f = s.makefile('rw', buffering=1)
    f.readline(); f.write(json.dumps({'execute': 'qmp_capabilities'}) + '\n'); f.readline()
    f.write(json.dumps({'execute': 'system_powerdown'}) + '\n'); f.readline()
PY
  waited=0
  while kill -0 "${pid}" 2>/dev/null; do
    sleep 5; waited=$((waited + 5))
    (( waited < 900 )) || { kill "${pid}"; fail "Windows did not shut down in 15 minutes (${work})."; }
  done
  # The shutdown must have left C: clean: ntfsresize --info without --force refuses a dirty volume.
  # C: is the largest basic-data partition that carries an NTFS boot sector
  # (grow leaves exactly one; a standalone settle may meet more).
  local start size volume
  volume="$(python3 - "${img}" <<'PY'
import json, subprocess, sys
img = sys.argv[1]
t = json.loads(subprocess.run(['sfdisk', '-J', img], capture_output=True, check=True, text=True).stdout)['partitiontable']
if t.get('sectorsize', 512) != 512:
    sys.exit('expected 512-byte sectors')
def ntfs(p):
    with open(img, 'rb') as f:
        f.seek(p['start'] * 512 + 3)
        return f.read(8) == b'NTFS    '
data = [p for p in t['partitions'] if p['type'].upper() == 'EBD0A0A2-B9E5-4433-87C0-68B6B72699C7' and ntfs(p)]
if not data:
    sys.exit('no basic-data NTFS partition')
c = max(data, key=lambda p: p['size'])
if sum(p['size'] == c['size'] for p in data) > 1:
    sys.exit('two basic-data NTFS partitions of the same largest size; C: is ambiguous')
print(c['start'], c['size'])
PY
)" || fail "cannot find C: in ${img}: ${volume}"
  read -r start size <<< "${volume}"
  [[ ${start:-} =~ ^[0-9]+$ && ${size:-} =~ ^[1-9][0-9]*$ ]] || fail "cannot find C: in ${img} (got '${volume}')."
  info "C: starts at sector ${start}, ${size} sectors"
  dd if="${img}" of="${cimg}" bs=4M iflag=skip_bytes,count_bytes skip=$((start * 512)) count=$((size * 512)) conv=sparse status=none
  ntfsresize --info --no-progress-bar "${cimg}" < /dev/null > "${work}/info.txt" 2>&1 ||
    fail "C: is still dirty or inconsistent after the shutdown (${work}/info.txt); run settle again."
  info "Windows shut down cleanly; the volume is clean."
  rm -rf "${work}" "${cimg}"
}

case "${1:-}" in
  grow) [[ $# -ge 3 ]] || fail "usage: grow IN_IMG OUT_IMG [GIB]"; grow "$2" "$3" "${4:-100}" ;;
  settle) [[ $# -eq 4 ]] || fail "usage: settle IMG VARS TPM_DIR"; settle "$2" "$3" "$4" ;;
  prepare)
    [[ $# -ge 3 ]] || fail "usage: prepare IN_DIR OUT_DIR [GIB]"
    in="$2"; out="$3"
    for f in "${in}/win.img" "${in}/win.fd" "${in}/tpm"; do [[ -e "${f}" ]] || fail "missing ${f}"; done
    [[ ! -e "${out}" ]] || fail "${out} exists; refusing to overwrite."
    mkdir -p "${out}"
    cp -r "${in}/tpm" "${out}/tpm"; cp "${in}/win.fd" "${out}/win.fd"; chmod -R u+w "${out}"
    grow "${in}/win.img" "${out}/win.img" "${4:-100}"
    settle "${out}/win.img" "${out}/win.fd" "${out}/tpm" ;;
  *) fail "usage: $0 prepare IN_DIR OUT_DIR [GIB] | grow IN_IMG OUT_IMG [GIB] | settle IMG VARS TPM_DIR" ;;
esac
