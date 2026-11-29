#!/usr/bin/python3 -I
"""Bounded, read-only manual role eligibility worker. No installation API."""
import contextlib
import errno
import fcntl
import importlib.util
import json
import os
from pathlib import Path
import re
import select
import stat
import struct
import subprocess
import sys
import time
import unicodedata

FILESYSTEM_TIMEOUT = 2
CANDIDATES_TIMEOUT = 15
MAX_LABEL = 24
# Fixed code points, not categories: Python and Dart know different Unicode
# versions. lib/models/manual_candidate.dart has the same text; a test compares.
LABEL_CHARACTERS = r' -~\u00c0-\u024f\u0400-\u0481\u0621-\u063a\u0641-\u064a\u067e\u0686\u0698\u06a9\u06af\u06cc\u3041-\u3096\u30a1-\u30fa\u30fc\u4e00-\u9fff'
LINUX_FILESYSTEMS = {'btrfs', 'ext4', 'xfs'}
ROLE_SIGNATURES = {'esp': {'vfat'}, 'boot': LINUX_FILESYSTEMS, 'root': LINUX_FILESYSTEMS}
EFI_SOURCE = '/boot/efi/EFI/fedora'
ESP_MOUNT_TARGETS = {'/mnt/.ro-installer-esp-probe', '/mnt/.ro-installer-esp-stage'}
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location('ro_manual_gpt', Path(__file__).with_name('ro_installer_gpt.py'))
gpt = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gpt)
probe_device = gpt.probe_device
manual_plan = gpt.manual_plan


class NoSignature(ValueError):
    """blkid read the partition and recognised nothing on it."""


def blkid_fields(raw):
    if len(raw) > 4096:
        raise ValueError('Filesystem probe output limit')
    fields = {}
    for line in raw.decode('utf-8', errors='strict').splitlines():
        key, separator, value = line.partition('=')
        if not separator or not re.fullmatch('[A-Z_0-9]+', key) or key in fields:
            raise ValueError('Invalid filesystem probe')
        fields[key] = value
    return fields


def parse_blkid(raw):
    # Admission keeps only the filesystem class, never a label or UUID.
    fields = blkid_fields(raw)
    if fields.get('USAGE') != 'filesystem' or fields.get('TYPE') not in {'vfat', 'btrfs', 'ext4', 'xfs'}:
        raise ValueError('Unsupported or ambiguous filesystem')
    if fields['TYPE'] == 'vfat' and fields.get('VERSION') != 'FAT32':
        raise ValueError('FAT32 required')
    return fields['TYPE']


def partition_descriptor(snapshot, binding, fd=None):
    disk = snapshot['device']
    suffix = ('p' if disk['path'][-1].isdigit() else '') + str(binding['number'])
    path = disk['path'] + suffix
    parent = Path('/sys/dev/block/' + disk['majorMinor']).resolve(strict=True)
    child = parent / Path(path).name
    expected_size = (binding['endSector'] - binding['startSector'] + 1) * snapshot['logicalSectorBytes']
    number = (child / 'dev').read_text().strip()
    if (not re.fullmatch(r'(0|[1-9][0-9]*):(0|[1-9][0-9]*)', number)
            or int((parent / 'diskseq').read_text()) != disk['diskSequence']
            or int((parent / 'size').read_text()) * 512 != disk['size']
            or int((child / 'partition').read_text()) != binding['number']
            or int((child / 'start').read_text()) * 512 != binding['startSector'] * snapshot['logicalSectorBytes']
            or int((child / 'size').read_text()) * 512 != expected_size):
        raise ValueError('Partition geometry or sequence changed')
    if fd is not None:
        info = os.fstat(fd)
        if (not stat.S_ISBLK(info.st_mode) or f'{os.major(info.st_rdev)}:{os.minor(info.st_rdev)}' != number
                or struct.unpack('=Q', fcntl.ioctl(fd, 0x80081272, bytes(8)))[0] != expected_size
                or struct.unpack('=Q', fcntl.ioctl(fd, 0x80081280, bytes(8)))[0] != disk['diskSequence']):
            raise ValueError('Opened partition identity changed')
    return path, number


def run_probe(kind, fd, inherited, uuid=None):
    node = '/proc/self/fd/' + str(fd)
    commands = {
        'signature': ('/usr/sbin/blkid', '-p', '-o', 'export', '--', node),
        # Export mode encodes labels lossily; only this one is reversible.
        'label': ('/usr/sbin/blkid', '-p', '-o', 'udev', '--', node),
        'fat-check': ('/usr/sbin/fsck.fat', '-n', node),
        'btrfs-super': ('/usr/bin/btrfs', 'inspect-internal', 'dump-super', '--super', '0', node),
    }
    if kind == 'uuid':
        if not isinstance(uuid, str) or not re.fullmatch(r'[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}', uuid):
            raise ValueError('Missing reusable ESP UUID')
        argv = ('/usr/sbin/blkid', '-c', '/dev/null', '-t', 'UUID=' + uuid, '-o', 'device')
    else:
        argv = commands[kind]
    limit = 4096 if kind in ('signature', 'label') else 65536
    process = subprocess.Popen(argv, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        close_fds=True, pass_fds=inherited, env={'PATH': '/usr/sbin:/usr/bin', 'LC_ALL': 'C'})
    output = bytearray(); total = 0; streams = [process.stdout, process.stderr]
    deadline = time.monotonic() + (FILESYSTEM_TIMEOUT if kind in ('signature', 'label') else 8)
    try:
        while streams:
            remaining = deadline - time.monotonic()
            ready = select.select(streams, [], [], max(0, remaining))[0]
            if remaining <= 0 or not ready:
                raise ValueError('Filesystem probe deadline')
            for stream in ready:
                chunk = os.read(stream.fileno(), 4096); total += len(chunk)
                if total > limit:
                    raise ValueError('Filesystem probe output limit')
                if not chunk: streams.remove(stream)
                elif stream is process.stdout: output.extend(chunk)
        status = process.wait(timeout=max(0.01, deadline - time.monotonic()))
        if kind == 'signature' and status == 2 and not output:
            raise NoSignature()
        if status != 0:
            raise ValueError('Filesystem probe failed or found inconsistency')
        return bytes(output)
    finally:
        if process.poll() is None: process.kill()
        process.wait(); process.stdout.close(); process.stderr.close()


def require_single_btrfs(raw):
    text = raw.decode('utf-8', errors='strict')
    def field(name):
        rows = re.findall(r'^' + re.escape(name) + r'[ \t]+([^\n]+)$', text, re.M)
        if len(rows) != 1:
            raise ValueError('Ambiguous Btrfs superblock field')
        return rows[0].strip()
    if (field('num_devices') != '1' or field('bytenr') != '65536' or field('flags') != '0x1'
            or not re.fullmatch(r'0x[0-9a-fA-F]+ \[match\]', field('csum'))
            or field('magic') != '_BHRfS_M [match]'):
        raise ValueError('Only a healthy non-seeding single-device Btrfs root is supported')


@contextlib.contextmanager
def opened_partition(snapshot, binding):
    """Read-only and exclusive; identity is checked before and after the body."""
    path, number = partition_descriptor(snapshot, binding)
    fd = os.open(path, os.O_RDONLY | os.O_CLOEXEC | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_EXCL)
    try:
        if partition_descriptor(snapshot, binding, fd) != (path, number):
            raise ValueError('Partition changed before probe')
        inherited = (fd,)
        lease = os.environ.get('RO_INSTALLER_LEASE_FD')
        if lease is not None:
            lease_fd = int(lease); os.fstat(lease_fd)
            inherited += (lease_fd,)
        yield path, fd, inherited
        if partition_descriptor(snapshot, binding, fd) != (path, number):
            raise ValueError('Partition changed during probe')
    finally:
        os.close(fd)


def probe_filesystem(snapshot, binding, *, admission=False):
    with opened_partition(snapshot, binding) as (path, fd, inherited):
        raw = run_probe('signature', fd, inherited)
        result = parse_blkid(raw)
        if admission and binding['mountPoint'] == '/boot/efi' and not binding['formatOnInstall']:
            run_probe('fat-check', fd, inherited)
            rows = [line.partition('=')[2] for line in raw.decode().splitlines() if line.startswith('UUID=')]
            if len(rows) != 1:
                raise ValueError('Reusable ESP UUID unavailable')
            devices = run_probe('uuid', fd, inherited, rows[0]).decode().splitlines()
            if devices != [path]:
                raise ValueError('Reusable ESP UUID is ambiguous')
        if admission and result == 'btrfs':
            require_single_btrfs(run_probe('btrfs-super', fd, inherited))
        return result


def clean_label(raw):
    """Short printable text for display, or None. Untrusted disk content."""
    rows = [line.partition('=')[2] for line in raw.decode('utf-8', errors='replace').split('\n') if line.startswith('ID_FS_LABEL_ENC=')]
    if len(rows) != 1:
        return None
    data = re.sub(rb'\\x([0-9a-f]{2})', lambda m: bytes.fromhex(m[1].decode()), rows[0].encode())
    text = unicodedata.normalize('NFC', data.decode('utf-8', errors='replace'))
    # No controls, joiners or direction overrides; BMP only, as JSON escapes
    # count against a bounded answer.
    text = re.sub('[^' + LABEL_CHARACTERS + ']', '?', text)
    return text.strip()[:MAX_LABEL].strip() or None


def describe_candidate(snapshot, part):
    """What is on one partition, for display. Authorizes nothing: `usable` only
    repeats what the admission probe would decide about the filesystem."""
    unknown = {'number': part['number'], 'state': 'unknown', 'fileSystem': None, 'label': None, 'usable': False}
    try:
        with opened_partition(snapshot, part) as (_, fd, inherited):
            found = describe_content(part, fd, inherited, unknown)
        return found
    except OSError as error:
        return dict(unknown, state='busy') if error.errno == errno.EBUSY else unknown
    except (ValueError, subprocess.TimeoutExpired):
        return unknown


def describe_content(part, fd, inherited, unknown):
    try:
        raw = run_probe('signature', fd, inherited)
    except NoSignature:
        return dict(unknown, state='unrecognized')
    fields = blkid_fields(raw)
    # On a partition blkid always reports its table entry. No signature does not
    # mean empty: plain dm-crypt and unknown formats have none.
    if fields and all(key == 'DEVNAME' or key.startswith('PART_ENTRY_') for key in fields):
        return dict(unknown, state='unrecognized')
    kind = fields.get('TYPE', '')
    if not re.fullmatch(r'[A-Za-z0-9_+.-]{1,20}', kind):
        raise ValueError('Unknown content')
    found = dict(unknown, state='known', fileSystem=kind)
    try:
        found['label'] = clean_label(run_probe('label', fd, inherited))
    except (ValueError, subprocess.TimeoutExpired):
        pass
    try:
        signature = parse_blkid(raw)
        if signature == 'btrfs':
            require_single_btrfs(run_probe('btrfs-super', fd, inherited))
        role = 'esp' if part['typeGuid'] == gpt.ESP_TYPE else 'root'
        found['usable'] = signature in ROLE_SIGNATURES[role]
    except (ValueError, subprocess.TimeoutExpired):
        pass
    return found


def probe_candidates(path, expected):
    deadline = time.monotonic() + CANDIDATES_TIMEOUT
    snapshot = probe_device(path, expected)
    rows = []
    for part in sorted(snapshot['partitions'], key=lambda row: row['number']):
        if part['typeGuid'] in gpt.ROLE_TYPES.values() and part['attributesHex'] == '0' * 16:
            late = time.monotonic() > deadline
            rows.append({'number': part['number'], 'state': 'unknown', 'fileSystem': None, 'label': None, 'usable': False}
                        if late else describe_candidate(snapshot, part))
    if probe_device(path, expected) != snapshot:
        raise ValueError('GPT changed during candidate probe')
    return {'tableFingerprint': snapshot['tableFingerprint'], 'candidates': rows}


def probe_manual(path, expected, choices, *, admission=False):
    snapshot = probe_device(path, expected)
    plan = manual_plan(snapshot, choices)
    for role in gpt.ROLES:
        binding = plan[role]
        if binding['source'] == 'existing':
            fs = probe_filesystem(snapshot, binding, admission=True) if admission else probe_filesystem(snapshot, binding)
            if fs not in ROLE_SIGNATURES[role]:
                raise ValueError('Filesystem does not match selected role')
    if probe_device(path, expected) != snapshot:
        raise ValueError('GPT changed during filesystem eligibility probe')
    return {'snapshot': snapshot, 'plan': plan}


def probe_layout(path, expected, slots):
    if (not isinstance(slots,list) or len(slots)>len(gpt.ROLES)
            or any(type(n) is not int or not 1<=n<=4096 for n in slots)
            or len(set(slots))!=len(slots)):
        raise ValueError('Invalid owned GPT slots')
    return gpt.probe_device(path,expected,preserve_slots=slots)


def mount_id(fd):
    """Mount an open descriptor lies on.

    st_dev cannot tell: on the live overlay root regular files report another
    device than directories although no mount boundary is crossed.
    """
    with open(f'/proc/self/fdinfo/{fd}') as info:
        rows = [line.split() for line in info if line.startswith('mnt_id:')]
    if len(rows) != 1 or len(rows[0]) != 2 or not rows[0][1].isdigit():
        raise ValueError('Mount identity unavailable')
    return int(rows[0][1])


def source_budget(path, cluster):
    if type(cluster) is not int or not 512 <= cluster <= 1048576 or cluster & (cluster - 1):
        raise ValueError('Unsupported filesystem allocation size')
    count = files = source_bytes = allocated = 0
    required_files = set()
    flags = os.O_RDONLY | os.O_CLOEXEC | os.O_DIRECTORY | os.O_NOFOLLOW
    def walk(fd, depth):
        nonlocal count, files, source_bytes, allocated
        if depth > 8:
            raise ValueError('EFI source exceeds depth limit')
        names = set()
        with os.scandir(fd) as entries:
            for entry in entries:
                count += 1
                if count > 4096 or not re.fullmatch(r'[A-Za-z0-9_-][A-Za-z0-9_.-]{0,254}', entry.name) or entry.name.endswith('.'):
                    raise ValueError('Unsupported EFI source inventory')
                lower = entry.name.lower()
                if lower in names:
                    raise ValueError('Case-colliding EFI source names')
                names.add(lower)
                handle = os.open(entry.name, os.O_PATH | os.O_CLOEXEC | os.O_NOFOLLOW, dir_fd=fd)
                try:
                    info = os.fstat(handle)
                    if mount_id(handle) != root_mount:
                        raise ValueError('EFI source crosses a mount boundary')
                finally:
                    os.close(handle)
                if stat.S_ISDIR(info.st_mode):
                    child = os.open(entry.name, flags, dir_fd=fd)
                    try:
                        opened = os.fstat(child)
                        if ((opened.st_dev, opened.st_ino) != (info.st_dev, info.st_ino)
                                or mount_id(child) != root_mount):
                            raise ValueError('EFI source changed during traversal')
                        walk(child, depth + 1)
                    finally:
                        os.close(child)
                elif stat.S_ISREG(info.st_mode):
                    files += 1
                    source_bytes += info.st_size
                    if info.st_size < 0 or source_bytes > 1024**3:
                        raise ValueError('EFI source exceeds byte limit')
                    allocated += (info.st_size + cluster - 1) // cluster * cluster
                    if depth == 0 and lower in {'shimx64.efi', 'grubx64.efi'} and info.st_size > 0:
                        required_files.add(lower)
                else:
                    raise ValueError('EFI source symlink or special file')
    fd = os.open(path, flags)
    try:
        root_mount = mount_id(fd)
        walk(fd, 0)
    finally:
        os.close(fd)
    if len(required_files) != 2:
        raise ValueError('Required EFI source binaries missing')
    # Per-entry directory slack and parent growth plus fixed operational headroom.
    return {'requiredBytes': allocated + (2 * count + 4) * cluster + 16 * 1048576,
            'sourceBytes': source_bytes, 'fileCount': files, 'clusterBytes': cluster}


def mounted_esp_budget(path, device):
    if path not in ESP_MOUNT_TARGETS or not isinstance(device, str) or not re.fullmatch(r'(0|[1-9][0-9]*):(0|[1-9][0-9]*)', device):
        raise ValueError('Invalid inspected ESP target')
    fd = os.open(path, os.O_RDONLY | os.O_CLOEXEC | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        info = os.fstat(fd)
        if f'{os.major(info.st_dev)}:{os.minor(info.st_dev)}' != device:
            raise ValueError('Inspected ESP mount changed')
        fs = os.fstatvfs(fd)
        # Linux fat_statfs reports the cluster allocation unit in f_bsize.
        if fs.f_frsize != fs.f_bsize or not 0 <= fs.f_bavail <= fs.f_blocks:
            raise ValueError('Invalid ESP allocation counters')
        result = source_budget(EFI_SOURCE, fs.f_bsize)
        current = os.fstatvfs(fd)
        if current.f_bsize != fs.f_bsize or current.f_frsize != fs.f_frsize or not 0 <= current.f_bavail <= current.f_blocks:
            raise ValueError('ESP allocation geometry changed')
        available = current.f_bavail * current.f_frsize
        if not 0 <= available <= gpt.MAX_BYTES:
            raise ValueError('ESP capacity exceeds safety limit')
        return {**result, 'availableBytes': available, 'sufficient': available >= result['requiredBytes']}
    finally:
        os.close(fd)


def main():
    try:
        if os.geteuid() != 0:
            return 2
        if len(sys.argv)==3 and sys.argv[1]=='--new-efi-budget':
            available=gpt.integer(int(sys.argv[2]),512*1048576,gpt.MAX_BYTES)
            budget=source_budget(EFI_SOURCE,1048576)
            result={**budget,'availableBytes':available,'sufficient':available>=budget['requiredBytes']}
        elif len(sys.argv)==5 and sys.argv[1]=='--admit':
            result=probe_manual(sys.argv[2],json.loads(sys.argv[3]),json.loads(sys.argv[4]),admission=True)
        elif len(sys.argv)==4 and sys.argv[1]=='--candidates':
            result=probe_candidates(sys.argv[2],json.loads(sys.argv[3]))
        elif len(sys.argv)==4 and sys.argv[1]=='--efi-budget':
            result=mounted_esp_budget(sys.argv[2],sys.argv[3])
        elif len(sys.argv)==5 and sys.argv[1]=='--layout':
            result=probe_layout(sys.argv[2],json.loads(sys.argv[3]),json.loads(sys.argv[4]))
        elif len(sys.argv)==4:
            result=probe_manual(sys.argv[1],json.loads(sys.argv[2]),json.loads(sys.argv[3]))
        else:
            return 2
        raw = json.dumps(result, separators=(',', ':'))
        if len(raw.encode()) > 8191:
            return 2
        sys.stdout.write(raw + '\n')
        return 0
    except Exception:
        return 2  # Never return labels, UUIDs, paths or exception excerpts.


if __name__ == '__main__':
    sys.dont_write_bytecode = True
    sys.exit(main())
