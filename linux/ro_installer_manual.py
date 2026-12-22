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
import tempfile
import time
import unicodedata

FILESYSTEM_TIMEOUT = 2
CANDIDATES_TIMEOUT = 15
# The shrink probe mounts every Linux candidate and the ESP and reads swap areas on
# every disk: a larger budget than replace's, so one slow disk does not turn the
# rest of the list unreadable. Hard limit as for replace: the budget plus the last
# row's probes (blkid 2 s + 2 s, btrfs 8 s), one swap-area probe and the table reads.
SHRINK_CANDIDATES_TIMEOUT = 45
SHRINK_CANDIDATES_HARD_LIMIT = 75
MAX_LABEL = 24
# Fixed code points, not categories: Python and Dart know different Unicode
# versions. lib/models/manual_candidate.dart has the same text; a test compares.
LABEL_CHARACTERS = r' -~\u00c0-\u024f\u0400-\u0481\u0621-\u063a\u0641-\u064a\u067e\u0686\u0698\u06a9\u06af\u06cc\u3041-\u3096\u30a1-\u30fa\u30fc\u4e00-\u9fff'
LINUX_FILESYSTEMS = {'btrfs', 'ext4', 'xfs'}
ROLE_SIGNATURES = {'esp': {'vfat'}, 'boot': LINUX_FILESYSTEMS, 'root': LINUX_FILESYSTEMS}
EFI_SOURCE = '/boot/efi/EFI/fedora'
ESP_MOUNT_TARGETS = {'/mnt/.ro-installer-esp-probe', '/mnt/.ro-installer-esp-stage'}
REPLACE_MOUNT_BASE = '/run/ro-installer-replace'
MOUNT = '/usr/bin/mount'
UMOUNT = '/usr/bin/umount'
MOUNT_TIMEOUT = 4
UMOUNT_TIMEOUT = 4
READ_BUDGET = 2
# A partition is only mounted when mount + read + unmount still end inside the
# CANDIDATES_TIMEOUT budget, so a kill after the hard limit never finds a mount.
# The hard limit: that budget plus the probes of the last row (blkid 2 s + 2 s,
# btrfs 8 s), the plan check and the final table read. Killing earlier can leave
# a mount behind; the helper uses this as its kill timeout.
REPLACE_CANDIDATES_HARD_LIMIT = 30
# --replace-evidence: one ESP mount (mount + read + unmount) inside ESP_EVIDENCE_TIMEOUT,
# plus the replaced partition's signature and two whole-system UUID searches
# (UNIQUE_TIMEOUT each) and the table reads. The helper kills the worker after
# the hard limit; it runs in a private mount namespace, so no mount outlives it.
ESP_EVIDENCE_TIMEOUT = 20
UNIQUE_TIMEOUT = 4
ESP_EVIDENCE_HARD_LIMIT = 40
MAX_LEFTOVER_DIRECTORIES = 16
# --replace-boot: one mount of a separate /boot, its signature and two UUID searches; the ESP evidence's limits.
MAX_BOOT_ENTRIES = 64
MENU_LIMIT = 65536
SAFE_DIRECTORY = re.compile(r'[A-Za-z0-9._-]{1,32}')
RAW_UUID = re.compile(r'[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}|[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}|[0-9A-Fa-f]{16}')
MAX_SYSTEM_NAME = 64
READ_LIMIT = 16384
SCAN_LIMIT = 4096
REPLACE_TOOL_ENV = {'PATH': '/usr/sbin:/usr/bin', 'LC_ALL': 'C'}
# Read-only on every file system; no journal replay, so reading never writes.
MOUNT_COMMON = 'ro,nosuid,nodev,noexec,noatime'
REPLACE_MOUNTS = {'ext4': ('ext4', ',noload'), 'xfs': ('xfs', ',norecovery'), 'btrfs': ('btrfs', ',rescue=nologreplay'),
                  'ntfs': ('ntfs3', ''), 'vfat': ('vfat', ',umask=077')}
REPLACE_READABLE = set(REPLACE_MOUNTS) | {'swap'}
KIND_REASONS = {'crypto_LUKS': 'encrypted', 'BitLocker': 'encrypted', 'LVM2_member': 'lvm', 'linux_raid_member': 'raid'}
LIVE_MOUNTS = {'/', '/run/initramfs/live', '/run/initramfs/medium', '/run/rootfsbase', '/cdrom', '/run/live/medium'}
BTRFS_PREFIXES = ((), ('root',), ('@',))
SNAPSHOT_TRIES = 3
MAX_SWAPFILES = 8
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location('ro_manual_gpt', Path(__file__).with_name('ro_installer_gpt.py'))
gpt = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gpt)
probe_device = gpt.probe_device


def ntfs_module():
    loaded = importlib.util.spec_from_file_location('ro_manual_ntfs', Path(__file__).with_name('ro_installer_ntfs.py'))
    module = importlib.util.module_from_spec(loaded)
    loaded.loader.exec_module(module)
    return module


def linuxfs_module():
    loaded = importlib.util.spec_from_file_location('ro_manual_linuxfs', Path(__file__).with_name('ro_installer_linuxfs.py'))
    module = importlib.util.module_from_spec(loaded)
    loaded.loader.exec_module(module)
    return module


def suspend_signature(path_or_fd):
    """True when a swap area (descriptor or path) holds a hibernation image; reads only."""
    return linuxfs_module().suspend_signature(path_or_fd)


def systems_module():
    loaded = importlib.util.spec_from_file_location('ro_manual_systems', Path(__file__).with_name('ro_installer_systems.py'))
    module = importlib.util.module_from_spec(loaded)
    loaded.loader.exec_module(module)
    return module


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
        yield path, fd, probe_fds(fd)
        if partition_descriptor(snapshot, binding, fd) != (path, number):
            raise ValueError('Partition changed during probe')
    finally:
        os.close(fd)


def probe_fds(fd):
    """Descriptors a probe of `fd` inherits: it and the installation lease, if any."""
    inherited = (fd,)
    lease = os.environ.get('RO_INSTALLER_LEASE_FD')
    if lease is not None:
        lease_fd = int(lease); os.fstat(lease_fd)
        inherited += (lease_fd,)
    return inherited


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
    return clean_text(data.decode('utf-8', errors='replace'), MAX_LABEL)


def clean_text(text, limit):
    text = unicodedata.normalize('NFC', text)
    # No controls, joiners or direction overrides; BMP only, as JSON escapes
    # count against a bounded answer.
    text = re.sub('[^' + LABEL_CHARACTERS + ']', '?', text)
    return text.strip()[:limit].strip() or None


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
        if part['typeGuid'] in gpt.MANUAL_CANDIDATE_TYPES and part['attributesHex'] == '0' * 16:
            late = time.monotonic() > deadline
            rows.append({'number': part['number'], 'state': 'unknown', 'fileSystem': None, 'label': None, 'usable': False}
                        if late else describe_candidate(snapshot, part))
    if probe_device(path, expected) != snapshot:
        raise ValueError('GPT changed during candidate probe')
    return {'tableFingerprint': snapshot['tableFingerprint'], 'candidates': rows}

def run_tool(argv, timeout, *, output=False):
    """Fixed argv, minimal env. Returns (returncode or None on timeout, stderr text),
    or (returncode or None, stdout bytes) with `output`."""
    try:
        done = subprocess.run(list(argv), stdin=subprocess.DEVNULL, stdout=subprocess.PIPE if output else subprocess.DEVNULL,
                              stderr=subprocess.DEVNULL if output else subprocess.PIPE,
                              close_fds=True, env=REPLACE_TOOL_ENV, timeout=max(0.01, timeout))
    except subprocess.TimeoutExpired:
        return None, b'' if output else ''
    if output:
        return done.returncode, done.stdout
    return done.returncode, done.stderr[:4096].decode('utf-8', errors='replace')


def live_devices():
    """Device numbers of the running system's root and live medium mounts."""
    found = set()
    with open('/proc/self/mountinfo') as info:
        for line in info:
            fields = line.split()
            if len(fields) > 4 and fields[4] in LIVE_MOUNTS and re.fullmatch(r'[0-9]+:[0-9]+', fields[2]):
                found.add(fields[2])
    return found


def swap_devices():
    found = set()
    with open('/proc/swaps') as info:
        for line in list(info)[1:]:
            fields = line.split()
            try:
                node = os.stat(fields[0])
            except (IndexError, OSError):
                continue
            if stat.S_ISBLK(node.st_mode):
                found.add(f'{os.major(node.st_rdev)}:{os.minor(node.st_rdev)}')
    return found


def mountinfo_text():
    with open('/proc/self/mountinfo') as info:
        return info.read()


def mount_rows(target):
    return [line.split() for line in mountinfo_text().splitlines() if len(line.split()) > 4 and line.split()[4] == target]


def target_is_mounted(target):
    return bool(mount_rows(target))


def mount_matches(target, number):
    """The mounted source is the partition. st_dev of the target cannot tell:
    Btrfs reports an anonymous per-subvolume device number."""
    rows = mount_rows(target)
    if not rows or '-' not in rows[-1] or rows[-1].index('-') + 2 >= len(rows[-1]):
        return False
    source = rows[-1][rows[-1].index('-') + 2]
    if not source.startswith('/dev/'):
        return False
    info = os.stat(source)
    return stat.S_ISBLK(info.st_mode) and f'{os.major(info.st_rdev)}:{os.minor(info.st_rdev)}' == number


def replace_mount_base():
    os.makedirs(REPLACE_MOUNT_BASE, mode=0o700, exist_ok=True)
    os.chmod(REPLACE_MOUNT_BASE, 0o700)
    info = os.lstat(REPLACE_MOUNT_BASE)
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.geteuid() or info.st_mode & 0o077:
        raise ValueError('Unsafe mount directory')
    return REPLACE_MOUNT_BASE


def open_directory(parent, name):
    return os.open(name, os.O_RDONLY | os.O_CLOEXEC | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=parent)


def read_small(root, *names, limit=None):
    """A regular file below `root`, its first `limit` bytes, no symlink followed anywhere; None when absent, odd or
    when fewer bytes come back than the file has."""
    handle = os.dup(root)
    try:
        for name in names[:-1]:
            child = open_directory(handle, name)
            os.close(handle); handle = child
        file_fd = os.open(names[-1], os.O_RDONLY | os.O_CLOEXEC | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=handle)
        try:
            info = os.fstat(file_fd)
            if not stat.S_ISREG(info.st_mode):
                return None
            want = min(info.st_size, READ_LIMIT if limit is None else limit); data = b''
            while len(data) < want:
                part = os.read(file_fd, want - len(data))
                if not part:
                    return None
                data += part
            return data
        finally:
            os.close(file_fd)
    except OSError:
        return None
    finally:
        os.close(handle)


def child_named(directory, lower):
    """Directory entry whose name equals `lower` ignoring case, directories only."""
    with os.scandir(directory) as entries:
        for count, entry in enumerate(entries):
            if count >= SCAN_LIMIT:
                return None
            if entry.name.lower() == lower and entry.is_dir(follow_symlinks=False):
                return entry.name
    return None


def has_windows(root):
    try:
        windows = child_named(root, 'windows')
        if windows is None:
            return False
        inner = open_directory(root, windows)
        try:
            return child_named(inner, 'system32') is not None
        finally:
            os.close(inner)
    except OSError:
        return False


def release_name(raw):
    values = {}
    for line in raw.decode('utf-8', errors='replace').splitlines():
        key, separator, value = line.partition('=')
        if separator and key in ('PRETTY_NAME', 'NAME') and key not in values:
            value = value.strip()
            if len(value) >= 2 and value[0] == value[-1] and value[0] in '"\'':
                value = value[1:-1]
            values[key] = value
    return clean_text(values.get('PRETTY_NAME') or values.get('NAME') or '', MAX_SYSTEM_NAME) or 'Linux'


def boot_uuid(raw):
    for line in raw.decode('utf-8', errors='replace').splitlines():
        fields = line.split('#')[0].split()
        if len(fields) >= 2 and fields[1] == '/boot':
            value = fields[0][5:] if fields[0].startswith('UUID=') else ''
            if re.fullmatch(r'[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}|[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}', value):
                return value.lower()
            return None
    return None


def snapshot_prefixes(root):
    """openSUSE: the root may live in the default subvolume @/.snapshots/N/snapshot; when the top level is
    mounted, the newest few snapshots are the candidates. Reads names only, no symlink is followed."""
    try:
        handle = open_directory(root, '@')
        try:
            inner = open_directory(handle, '.snapshots')
        finally:
            os.close(handle)
        try:
            with os.scandir(inner) as entries:
                numbers = [int(e.name) for _, e in zip(range(SCAN_LIMIT), entries)
                           if re.fullmatch('[1-9][0-9]{0,8}', e.name) and e.is_dir(follow_symlinks=False)]
        finally:
            os.close(inner)
    except OSError:
        return
    for number in sorted(numbers, reverse=True)[:SNAPSHOT_TRIES]:
        yield ('@', '.snapshots', str(number), 'snapshot')


def tree_prefixes(root, kind):
    if kind != 'btrfs':
        yield ()
        return
    yield from BTRFS_PREFIXES
    yield from snapshot_prefixes(root)


def release_ids(raw):
    """Lower-case ID, ID_LIKE tokens (and 'ro-asd' for Ro-ASD's own NAME) of an os-release file."""
    ids = set()
    for line in raw.decode('utf-8', errors='replace').splitlines():
        key, separator, value = line.partition('=')
        value = value.strip().strip('"\'').lower()
        if separator and key in ('ID', 'ID_LIKE'):
            ids.update(value.split())
        elif separator and key in ('NAME', 'PRETTY_NAME') and re.search('ro[- ]?asd', value):
            ids.add('ro-asd')
    return ids


def open_regular(root, names):
    """Descriptor of a regular file below `root` (no symlink followed), or None when it is absent."""
    handle = os.dup(root)
    try:
        for name in names[:-1]:
            child = open_directory(handle, name)
            os.close(handle); handle = child
        file_fd = os.open(names[-1], os.O_RDONLY | os.O_CLOEXEC | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=handle)
    except OSError as error:
        if error.errno in (errno.ENOENT, errno.ENOTDIR):
            return None
        raise
    finally:
        os.close(handle)
    if not stat.S_ISREG(os.fstat(file_fd).st_mode):
        os.close(file_fd)
        return None
    return file_fd


def fstab_swapfiles(fstab):
    """Path components of the swap files an fstab lists (partitions and anything outside the tree excluded)."""
    found = []
    for line in fstab.decode('utf-8', errors='replace').splitlines():
        fields = line.split('#')[0].split()
        if len(fields) >= 3 and fields[2] == 'swap' and fields[0].startswith('/') and not fields[0].startswith('/dev/'):
            names = tuple(fields[0].split('/')[1:])
            found.append(names if names and all(re.fullmatch(r'[^\\/\0]+', n) and n not in ('.', '..') for n in names) else None)
    return found[:MAX_SWAPFILES]


def check_swapfiles(root, kind, prefix, fstab, row):
    """Set row['swapHibernated'] when a swap file listed in the candidate's fstab carries a suspend signature,
    row['swapUnknown'] when a listed Btrfs swap file cannot be located (it may live in another subvolume)."""
    for names in fstab_swapfiles(fstab):
        if names is None:
            row['swapUnknown'] = True
            continue
        places = [prefix + names]
        if kind == 'btrfs' and len(names) > 1:
            places.append(('@swap',) + names[1:])
        located = False
        for place in places:
            try:
                file_fd = open_regular(root, place)
            except OSError:
                row['swapUnknown'] = True
                located = True
                break
            if file_fd is None:
                continue
            located = True
            try:
                if suspend_signature(file_fd):
                    row['swapHibernated'] = True
            except ValueError:
                pass  # shorter than a swap header: not a swap area
            finally:
                os.close(file_fd)
            break
        if not located and kind == 'btrfs':
            row['swapUnknown'] = True


def read_tree(target, kind, row, until=None):
    """Used space, system and /boot link of a mounted partition. Reads, never writes."""
    def check():
        if until is not None and time.monotonic() > until:
            raise ValueError('Read deadline')
    root = os.open(target, os.O_RDONLY | os.O_CLOEXEC | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        fs = os.fstatvfs(root)
        used = (fs.f_blocks - fs.f_bfree) * fs.f_frsize
        row['usedBytes'] = used if used >= 0 else None
        check()
        if has_windows(root):
            row['system'] = {'kind': 'windows', 'name': 'Windows'}
        for prefix in tree_prefixes(root, kind):
            check()
            found = None
            for name in (('etc', 'os-release'), ('usr', 'lib', 'os-release')):
                found = found or read_small(root, *prefix, *name)
                check()
            fstab = read_small(root, *prefix, 'etc', 'fstab')
            check()
            if row['system'] is None and found is not None:
                row['system'] = {'kind': 'linux', 'name': release_name(found)}
            if found is not None and 'releaseIds' in row:
                row['releaseIds'] = release_ids(found)
            if row['linkedBoot'] is None and fstab is not None:
                row['linkedBoot'] = boot_uuid(fstab)
            if found is not None or fstab is not None:
                if fstab is not None and 'swapHibernated' in row:
                    check_swapfiles(root, kind, prefix, fstab, row)
                    check()
                break
    finally:
        os.close(root)


def btrfs_device_count(raw):
    rows = re.findall(r'^num_devices[ \t]+([0-9]+)$', raw.decode('utf-8', errors='strict'), re.M)
    if len(rows) != 1:
        raise ValueError('Ambiguous Btrfs superblock field')
    return int(rows[0])


def read_signature(fd, inherited, row):
    """Fill file system, label and UUID of an opened partition; returns (reason, kind)."""
    try:
        raw = run_probe('signature', fd, inherited)
    except NoSignature:
        return 'unreadable', None
    fields = blkid_fields(raw)
    kind = fields.get('TYPE', '')
    if not re.fullmatch(r'[A-Za-z0-9_+.-]{1,20}', kind):
        return 'unreadable', None
    row['fileSystem'] = kind
    uuid = fields.get('UUID', '')
    row['fsUuid'] = uuid.lower() if re.fullmatch(r'[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}|[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}|[0-9A-Fa-f]{16}', uuid) else None
    try:
        row['label'] = clean_label(run_probe('label', fd, inherited))
    except (ValueError, subprocess.TimeoutExpired):
        pass
    if kind in KIND_REASONS:
        return KIND_REASONS[kind], kind
    if kind not in REPLACE_READABLE:
        return 'unreadable', kind
    if kind == 'btrfs':
        super_block = run_probe('btrfs-super', fd, inherited)
        if btrfs_device_count(super_block) != 1:
            return 'multi_device', kind
        require_single_btrfs(super_block)
    return None, kind


def mount_and_read(snapshot, part, path, number, kind, row, deadline, reader=None):
    if deadline - time.monotonic() < MOUNT_TIMEOUT + READ_BUDGET + UMOUNT_TIMEOUT:
        return 'unreadable'
    target = tempfile.mkdtemp(prefix='ro-replace-', dir=replace_mount_base())
    attempted = False; code = None
    try:
        if partition_descriptor(snapshot, part) != (path, number):
            return 'unreadable'
        fstype, extra = REPLACE_MOUNTS[kind]
        attempted = True
        code, error = run_tool((MOUNT, '-t', fstype, '-o', MOUNT_COMMON + extra, '--', path, target), MOUNT_TIMEOUT)
        if code != 0:
            return 'hibernated' if kind == 'ntfs' and re.search('hibernat|dirty', error, re.I) else 'unreadable'
        if not mount_matches(target, number):
            return 'unreadable'
        (reader or read_tree)(target, kind, row, time.monotonic() + READ_BUDGET)
        return None
    finally:
        release_mount(target, attempted, code)


def release_mount(target, attempted, code):
    """Whatever happened, a mount that exists must go. Unknown state: assume mounted."""
    mounted = False
    if attempted:
        if code == 0:
            mounted = True
        else:
            try:
                mounted = target_is_mounted(target)
            except Exception:
                mounted = True
    if mounted:
        result, _ = run_tool((UMOUNT, target), UMOUNT_TIMEOUT)
        if result != 0:
            raise SystemExit(2)
    try:
        os.rmdir(target)
    except OSError:
        pass


def read_replace_row(snapshot, part, row, deadline, live, swaps):
    if time.monotonic() > deadline:
        return 'unreadable'
    try:
        path, number = partition_descriptor(snapshot, part)
        if number in live:
            return 'live'
        if number in swaps:
            return 'swap_active'
        with opened_partition(snapshot, part) as (_, fd, inherited):
            reason, kind = read_signature(fd, inherited, row)
        if reason is not None or kind == 'swap':
            return reason
        return mount_and_read(snapshot, part, path, number, kind, row, deadline)
    except OSError as error:
        return 'busy' if error.errno == errno.EBUSY else 'unreadable'
    except (ValueError, subprocess.TimeoutExpired, UnicodeDecodeError):
        return 'unreadable'


def replace_size_reason(snapshot, number):
    esps = [p['number'] for p in snapshot['partitions'] if p['typeGuid'] == gpt.ESP_TYPE]
    if len(esps) > 1:
        return None  # Disk-level ESP problems are refused when the plan is made.
    try:
        gpt.replace_plan(snapshot, number, {'number': esps[0]} if esps else None, True)
    except ValueError as error:
        return {'Range too small': 'too_small', 'No unused GPT slot': 'no_slot',
                'Manual inventory exceeds probe limit': 'no_slot'}.get(str(error), 'unreadable')
    return None


def probe_replace_candidates(path, expected):
    """Every partition with whether it can be replaced and why not. Reads only."""
    deadline = time.monotonic() + CANDIDATES_TIMEOUT
    snapshot = probe_device(path, expected)
    sector = snapshot['logicalSectorBytes']
    live = swaps = None
    rows = []
    for part in sorted(snapshot['partitions'], key=lambda item: item['number']):
        row = {'number': part['number'], 'sizeBytes': (part['endSector'] - part['startSector'] + 1) * sector,
               'typeGuid': part['typeGuid'], 'label': None, 'fileSystem': None, 'fsUuid': None, 'usedBytes': None,
               'system': None, 'replaceable': False, 'reason': None, 'linkedBoot': None}
        if part['typeGuid'] == gpt.ESP_TYPE:
            reason = 'esp'
        elif part['typeGuid'] == gpt.MSR_TYPE:
            reason = 'msr'
        elif part['typeGuid'] == gpt.RECOVERY_TYPE:
            reason = 'recovery'
        elif int(part['attributesHex'], 16) & 1:
            reason = 'required'
        else:
            if live is None:
                live, swaps = live_devices(), swap_devices()
            reason = read_replace_row(snapshot, part, row, deadline, live, swaps)
            reason = reason or replace_size_reason(snapshot, part['number'])
        row['reason'] = reason
        row['replaceable'] = reason is None
        rows.append(row)
    if probe_device(path, expected) != snapshot:
        raise ValueError('GPT changed during candidate probe')
    return {'tableFingerprint': snapshot['tableFingerprint'], 'candidates': rows}


SHRINK_ROW_KEYS = ('number', 'sizeBytes', 'label', 'usedBytes', 'system', 'fileSystem', 'shrinkable', 'reason', 'state',
                   'minimumBytes', 'keepFloorBytes', 'roMinBytes', 'roMaxBytes', 'roDefaultBytes', 'inspectionFingerprint')
# Refusals the file system's own worker may report in place of facts (the engine exits 2 for a mounted
# partition, which is marked busy before facts are ever needed).
FACT_REFUSALS = {'ntfs': {'hibernated', 'dirty', 'unreadable'}, 'ext4': {'dirty', 'unreadable', 'multi_device', 'busy_fs'},
                 'btrfs': {'dirty', 'unreadable', 'multi_device', 'busy_fs'}}
SHRINK_REFUSALS = set().union(*FACT_REFUSALS.values())
PLAN_REASONS = {'Range too small': 'too_small', 'No unused GPT slot': 'no_slot', 'Manual inventory exceeds probe limit': 'no_slot',
                # A volume a half-finished own shrink would have produced is exactly group/sector aligned; anything else
                # is not ours and is never resumed.
                'Resumable volume mismatch': 'unreadable'}
SHRINK_TYPES = (gpt.BASIC_DATA_TYPE, gpt.LINUX_TYPE)
KEEP_EXTRA_GIB = {'windows': 20, 'linux': 10, None: 1}
MIB = 1048576
GIB = 1024 * MIB


def keep_floor(minimum, system):
    """Smallest size the partition may keep: measured minimum + 20 GiB under Windows, + 10 GiB under a Linux
    system, + 1 GiB for plain data; MiB up. NTFS keeps ro_installer_ntfs.keep_floor's arithmetic."""
    if type(minimum) is not int or not 0 < minimum <= gpt.MAX_BYTES:
        raise ValueError('Invalid keep floor input')
    kind = system.get('kind') if isinstance(system, dict) else None
    return -(-(minimum + KEEP_EXTRA_GIB.get(kind, 1) * GIB) // MIB) * MIB


def shrink_row(part, sector):
    row = dict.fromkeys(SHRINK_ROW_KEYS)
    row.update(number=part['number'], sizeBytes=(part['endSector'] - part['startSector'] + 1) * sector, shrinkable=False)
    return row


def shrink_plan_reason(snapshot, number, ro_bytes, facts, floor, esp):
    """None, or why the plan for this size is refused. The same gpt.shrink_plan the install rebuilds."""
    if esp == 'two':
        return 'two_esps', None
    try:
        plan = gpt.shrink_plan(snapshot, number, ro_bytes, facts, floor, esp, True)
    except ValueError as error:
        return PLAN_REASONS.get(str(error), 'unreadable'), None
    return None, plan


def esp_fedora_dir(snapshot, esp_number, deadline):
    """What the reused ESP holds in EFI/fedora: {'present': bool, 'stub': ('fs'|'part', uuid) | None}, or None
    when the ESP cannot be read. Read-only mount."""
    part = next((p for p in snapshot['partitions'] if p['number'] == esp_number), None)
    if part is None or deadline - time.monotonic() < MOUNT_TIMEOUT + READ_BUDGET + UMOUNT_TIMEOUT:
        return None
    target = None; attempted = False; code = None
    try:
        path, number = partition_descriptor(snapshot, part)
        target = tempfile.mkdtemp(prefix='ro-replace-esp-', dir=replace_mount_base())
        fstype, extra = REPLACE_MOUNTS['vfat']
        attempted = True
        code, _ = run_tool((MOUNT, '-t', fstype, '-o', MOUNT_COMMON + extra, '--', path, target), MOUNT_TIMEOUT)
        if code != 0 or not mount_matches(target, number):
            return None
        systems = systems_module()
        fd = os.open(target, os.O_RDONLY | os.O_CLOEXEC | os.O_DIRECTORY | os.O_NOFOLLOW)
        try:
            efi = systems._child_at(fd, 'efi')
            present = False
            if efi is not None:
                handle = os.open(efi, os.O_RDONLY | os.O_CLOEXEC | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=fd)
                try:
                    present = systems._child_at(handle, systems.RO_ASD_DIR) is not None
                finally:
                    os.close(handle)
        finally:
            os.close(fd)
        return {'present': present, 'stub': systems.stub_target(target, systems.RO_ASD_DIR) if present else None}
    except (OSError, ValueError, subprocess.TimeoutExpired):
        return None
    finally:
        if target is not None:
            release_mount(target, attempted, code)


def shares_boot_dir(evidence, fedora_like, identities):
    """Whether the candidate's own system boots from EFI/fedora on the ESP Ro-ASD would reuse.
    The stub names the partition GRUB searches (root or /boot): the candidate's file-system UUID, its fstab /boot
    UUID or its partition GUID. Unprovable evidence counts only for a Fedora-family system (fail safe)."""
    if evidence is None:
        return fedora_like
    if not evidence['present']:
        return False
    if evidence['stub'] is None:
        return fedora_like
    kind, uuid = evidence['stub']
    return uuid.lower() in {i.lower() for i in identities[kind] if i}


def disk_swap_hibernated(snapshot, swaps, deadline):
    """True / False: does a swap partition of this disk hold a hibernation image. None: could not be told
    (fail safe). Active swap and mounted partitions cannot hold one the kernel does not already know."""
    skipped = (gpt.ESP_TYPE, gpt.MSR_TYPE, gpt.RECOVERY_TYPE)
    for part in sorted(snapshot['partitions'], key=lambda item: item['number']):
        if part['typeGuid'] in skipped:
            continue
        if time.monotonic() > deadline:
            return None
        try:
            _, number = partition_descriptor(snapshot, part)
            if number in swaps:
                continue
            with opened_partition(snapshot, part) as (_, fd, inherited):
                try:
                    fields = blkid_fields(run_probe('signature', fd, inherited))
                except NoSignature:
                    continue
                if fields.get('TYPE') == 'swap' and suspend_signature(fd):
                    return True
        except OSError as error:
            if error.errno != errno.EBUSY:
                return None
        except (ValueError, subprocess.TimeoutExpired, UnicodeDecodeError):
            return None
    return False


def disk_children(snapshot):
    """major:minor of this disk's partitions as the kernel lists them."""
    parent = Path('/sys/dev/block/' + snapshot['device']['majorMinor']).resolve(strict=True)
    return {(child / 'dev').read_text().strip() for child in parent.iterdir() if (child / 'partition').is_file()}


def open_block_device(path):
    """(read-only descriptor, major:minor) of a block device node, or None when it is not one."""
    real = os.path.realpath(path)
    if not re.fullmatch(r'/dev/[A-Za-z0-9_./:-]{1,250}', real) or '/../' in real + '/':
        raise ValueError('Unexpected device path')
    fd = os.open(real, os.O_RDONLY | os.O_CLOEXEC | os.O_NOFOLLOW | os.O_NONBLOCK)
    info = os.fstat(fd)
    if not stat.S_ISBLK(info.st_mode):
        os.close(fd)
        return None
    return fd, f'{os.major(info.st_rdev)}:{os.minor(info.st_rdev)}'


def other_swap_hibernated(snapshot, swaps, deadline):
    """Hibernation images in inactive swap areas of every other block device: a system on this disk may resume
    from a swap partition on another one. True / False, or None when that could not be told (fail safe).
    Read only: blkid lists swap signatures, each one is re-probed and its header read."""
    remaining = deadline - time.monotonic()
    if remaining <= 0:
        return None
    try:
        own = disk_children(snapshot)
        code, out = run_tool(('/usr/sbin/blkid', '-c', '/dev/null', '-t', 'TYPE=swap', '-o', 'device'),
                             min(UNIQUE_TIMEOUT, remaining), output=True)
        if code == 2 and not out:
            return False
        if code != 0 or len(out) > 65536:
            return None
        paths = out.decode('utf-8').splitlines()
    except (OSError, ValueError, UnicodeDecodeError):
        return None
    if len(paths) > 64:
        return None
    for path in paths:
        if time.monotonic() > deadline:
            return None
        try:
            opened = open_block_device(path)
            if opened is None:
                continue
            fd, number = opened
            try:
                if number in swaps or number in own:
                    continue  # active (holds no image) or this disk's (read above)
                try:
                    fields = blkid_fields(run_probe('signature', fd, probe_fds(fd)))
                except NoSignature:
                    continue
                if fields.get('TYPE') == 'swap' and suspend_signature(fd):
                    return True
            finally:
                os.close(fd)
        except (OSError, ValueError, subprocess.TimeoutExpired, UnicodeDecodeError):
            return None
    return False


def swap_partitions_hibernated(snapshot, swaps, deadline):
    """True when a swap partition on this disk or any other holds a hibernation image; None when either could not
    be told."""
    own = disk_swap_hibernated(snapshot, swaps, deadline)
    if own is not False:
        return own
    return other_swap_hibernated(snapshot, swaps, deadline)


def read_mounted(snapshot, part, path, device, kind, detail, deadline):
    """mount_and_read for a shrink row: any failure is 'unreadable', never an aborted probe."""
    try:
        return mount_and_read(snapshot, part, path, device, kind, detail, deadline)
    except (OSError, ValueError, subprocess.TimeoutExpired, UnicodeDecodeError):
        return 'unreadable'


def new_detail():
    return {'system': None, 'linkedBoot': None, 'usedBytes': None, 'releaseIds': set(), 'swapHibernated': False,
            'swapUnknown': False}


def note_swap_files(ctx, number, reason, detail):
    """Record what a Linux row's read showed about its swap files. A row only counts as checked when its tree
    was read; probe_shrink_candidates refuses every ext4/Btrfs row when any Linux row was not."""
    if reason is not None or detail['usedBytes'] is None:
        return
    ctx.setdefault('swapRead', set()).add(number)
    if detail['swapHibernated']:
        ctx['hibernated'] = True
    if detail['swapUnknown']:
        ctx['swapUnknown'] = True


def read_shrink_row(snapshot, part, row, deadline, live, swaps, facts_by_number, ctx, esp):
    """Fill `row` for one candidate partition; returns False when it is not a shrinkable-kind and must not be listed."""
    number = part['number']
    try:
        path, device = partition_descriptor(snapshot, part)
    except (OSError, ValueError):
        row['reason'] = 'unreadable'; return True
    if device in live:
        row['reason'] = 'live'; return True
    if device in swaps:
        return False
    try:
        with opened_partition(snapshot, part) as (_, fd, inherited):
            signature = {'fileSystem': None, 'fsUuid': None, 'label': None}
            reason, kind = read_signature(fd, inherited, signature)
    except OSError as error:
        row['reason'] = 'busy' if error.errno == errno.EBUSY else 'unreadable'
        return True
    except (ValueError, subprocess.TimeoutExpired, UnicodeDecodeError):
        row['reason'] = 'unreadable'; return True
    basic = part['typeGuid'] == gpt.BASIC_DATA_TYPE
    if kind == 'BitLocker' and basic:
        row['label'] = signature['label']; row['reason'] = 'bitlocker'; return True
    if kind not in ('ntfs', 'ext4', 'btrfs', 'xfs') or kind == 'ntfs' and not basic:
        return False
    row['label'] = signature['label']; row['fileSystem'] = kind
    if reason is not None:
        row['reason'] = reason; return True
    if kind == 'xfs':
        row['reason'] = 'cannot_shrink'; return True
    linux = kind != 'ntfs'
    def refuse_unread(reason):
        # A Linux row refused before its full read (dirty, no facts, ...): its swap files are still read
        # (read-only mount, no journal or log replay) so a hibernated system cannot hide behind its own refusal.
        if linux:
            detail = new_detail()
            note_swap_files(ctx, number, read_mounted(snapshot, part, path, device, kind, detail, deadline), detail)
        row['reason'] = reason
        return True
    given = facts_by_number.get(number)
    if isinstance(given, dict) and set(given) == {'refusal'} and given['refusal'] in FACT_REFUSALS[kind]:
        return refuse_unread(given['refusal'])
    sector = snapshot['logicalSectorBytes']
    try:
        facts = gpt.shrink_facts_for(given, row['sizeBytes'], sector)
        if gpt.shrink_filesystem(facts) != kind:
            raise ValueError('Facts of another file system')
    except ValueError:
        return refuse_unread('unreadable')
    resume = facts['state'] == 'resumable'
    if linux:
        # Hibernation, fail closed and never attributed to a row: any suspend signature in an inactive swap
        # partition on any disk, or in a swap file of any Linux row read here, refuses every ext4/Btrfs row
        # (probe_shrink_candidates, after the loop). A hibernated kernel may hold any of them mounted (/, /home,
        # data). Evidence that cannot be read refuses them as unreadable. Known limit: hibernation we cannot see
        # (encrypted swap, a swap file on XFS/LUKS/an unreadable file system, swap outside any fstab); the shrink
        # summary asks the user to make sure no Linux system is hibernated.
        if 'swap' not in ctx:
            ctx['swap'] = swap_partitions_hibernated(snapshot, swaps, deadline)
        if ctx['swap'] is None:
            row['reason'] = 'unreadable'; return True
        if ctx['swap']:
            ctx['hibernated'] = True
    detail = new_detail()
    if not resume or linux:
        # An NTFS volume we half-shrank is dirty by our own doing and is not mounted; everything else is read
        # mounted (a resumed ext4/Btrfs volume is clean: its swap files are read like any other row's).
        reason = read_mounted(snapshot, part, path, device, kind, detail, deadline)
        if linux:
            note_swap_files(ctx, number, reason, detail)
        if reason is not None or detail['usedBytes'] is None:
            row['reason'] = reason or 'unreadable'; return True
        if detail['swapHibernated']:
            row['reason'] = 'hibernated'; return True
        if detail['swapUnknown']:
            row['reason'] = 'unreadable'; return True
    system = detail['system']
    if resume:
        system = {'kind': 'windows'} if not linux else {'kind': 'linux'}  # floor only; a resumed volume is our own work
    row['system'] = detail['system']; row['usedBytes'] = detail['usedBytes']; row['state'] = facts['state']
    row['minimumBytes'] = facts['minimumBytes']
    row['inspectionFingerprint'] = facts['inspectionFingerprint']
    if linux:
        row['keepFloorBytes'] = floor = keep_floor(facts['minimumBytes'], system)
    else:
        row['keepFloorBytes'] = floor = ctx['ntfs'].keep_floor(facts['minimumBytes'], resume or (system or {}).get('kind') == 'windows')
    if linux and not resume and isinstance(esp, dict):
        if 'esp' not in ctx:
            ctx['esp'] = esp_fedora_dir(snapshot, esp['number'], deadline)
        fedora_like = bool(detail['releaseIds'] & {'fedora', 'ro-asd'})
        identities = {'fs': (signature['fsUuid'], detail['linkedBoot']), 'part': (part['partitionGuid'],)}
        if shares_boot_dir(ctx['esp'], fedora_like, identities):
            row['reason'] = 'shares_boot_dir'; return True
    if resume:
        reason, plan = shrink_plan_reason(snapshot, number, 1, facts, floor, esp)
        if plan is not None:
            tail = row['sizeBytes'] - plan['shrunk']['targetBytes']
            row['roMinBytes'] = row['roMaxBytes'] = row['roDefaultBytes'] = tail
        row['reason'] = reason
        return True
    row['roMinBytes'] = ro_min = gpt.BOOT_BYTES + gpt.MIN_ROOT_BYTES + (0 if esp is not None else gpt.ESP_BYTES)
    row['roMaxBytes'] = ro_max = max((row['sizeBytes'] - floor) // 1048576 * 1048576, 0)
    if ro_max < ro_min:
        row['reason'] = 'too_small'; return True
    # roMin and roMax are the extremes the install would accept: ask the plan for both (it applies the
    # file system's rounding, so roMax stays valid after ext4 group rounding).
    for ro in (ro_min, ro_max):
        reason, _ = shrink_plan_reason(snapshot, number, ro, facts, floor, esp)
        if reason is not None:
            row['reason'] = reason; return True
    try:
        row['roDefaultBytes'] = ctx['ntfs'].ro_default(facts['volumeBytes'], row['usedBytes'], ro_min, ro_max)
    except ValueError:
        # One odd partition (used > volume) must not abort the whole probe.
        row['roDefaultBytes'] = None; row['reason'] = 'unreadable'
    return True


def probe_shrink_candidates(path, expected, facts_by_number):
    """NTFS, ext4 and Btrfs partitions (and XFS ones, refused) with whether and by how much they can be shrunk.
    Reads only; `facts_by_number` is the root helper's inspection (never gathered here)."""
    deadline = time.monotonic() + SHRINK_CANDIDATES_TIMEOUT
    snapshot = probe_device(path, expected)
    sector = snapshot['logicalSectorBytes']
    ctx = {'ntfs': ntfs_module()}
    esps = [p['number'] for p in snapshot['partitions'] if p['typeGuid'] == gpt.ESP_TYPE]
    esp = 'two' if len(esps) > 1 else {'number': esps[0]} if esps else None
    live = swaps = None
    rows = []
    for part in sorted(snapshot['partitions'], key=lambda item: item['number']):
        if part['typeGuid'] not in SHRINK_TYPES or int(part['attributesHex'], 16) & 1:
            continue
        if live is None:
            live, swaps = live_devices(), swap_devices()
        row = shrink_row(part, sector)
        if time.monotonic() > deadline:
            row['reason'] = 'unreadable'
        elif not read_shrink_row(snapshot, part, row, deadline, live, swaps, facts_by_number, ctx, esp):
            continue
        rows.append(row)
    # Fail closed: hibernation evidence anywhere refuses every ext4/Btrfs row; a swap file that could not be
    # checked, or a non-NTFS row whose swap files were never read (refused early, mount failed, skipped at the
    # deadline, file system unknown), makes every one of them unreadable. Not counted: NTFS, BitLocker, XFS
    # (cannot_shrink; a swap file there is a known limit) and partitions the running live system holds
    # (live, busy). NTFS rows are not concerned.
    checked = ctx.get('swapRead', set())
    for row in rows:
        if (row['fileSystem'] not in ('ntfs', 'xfs') and row['reason'] not in ('live', 'busy', 'bitlocker')
                and row['number'] not in checked):
            ctx['swapUnknown'] = True
    blanket = 'hibernated' if ctx.get('hibernated') else 'unreadable' if ctx.get('swapUnknown') else None
    for row in rows:
        if blanket is not None and row['fileSystem'] in ('ext4', 'btrfs'):
            row.update(reason=blanket, roMinBytes=None, roMaxBytes=None, roDefaultBytes=None)
        row['shrinkable'] = row['reason'] is None
    if probe_device(path, expected) != snapshot:
        raise ValueError('GPT changed during candidate probe')
    return {'tableFingerprint': snapshot['tableFingerprint'], 'candidates': rows}


def devices_with(tag, value):
    """Every block device whose `tag` is `value`, probed directly (no blkid cache).
    [] when there is none; None when the search itself failed."""
    if tag not in ('UUID', 'PARTUUID') or not isinstance(value, str) or not RAW_UUID.fullmatch(value):
        raise ValueError('Invalid identity search')
    try:
        code, out = run_tool(('/usr/sbin/blkid', '-c', '/dev/null', '-t', f'{tag}={value}', '-o', 'device'),
                             UNIQUE_TIMEOUT, output=True)
    except OSError:
        return None
    if code == 2 and not out:
        return []
    if code != 0 or len(out) > 65536:
        return None
    try:
        return out.decode('utf-8').splitlines()
    except UnicodeDecodeError:
        return None


def replaced_identity(snapshot, part):
    """The replaced partition's file-system UUID and whether it and its PARTUUID
    exist on this partition only, among every block device of the computer."""
    with opened_partition(snapshot, part) as (path, fd, inherited):
        try:
            fields = blkid_fields(run_probe('signature', fd, inherited))
        except NoSignature:
            fields = {}
    raw = fields.get('UUID', '')
    known = RAW_UUID.fullmatch(raw) is not None
    return {'fsUuid': raw.lower() if known else None,
            'fsUnique': known and devices_with('UUID', raw) == [path],
            'partUnique': devices_with('PARTUUID', part['partitionGuid']) == [path]}


def leftover_bytes(root, directory, cluster):
    """Allocated bytes of the files below EFI/<directory> (case-insensitive names).
    0 when it cannot be measured completely, so nothing is credited to the ESP budget."""
    systems = systems_module()
    flags = os.O_RDONLY | os.O_CLOEXEC | os.O_DIRECTORY | os.O_NOFOLLOW
    opened = []
    try:
        handle = root
        for name in ('efi', directory.lower()):
            real = systems._child_at(handle, name)
            if real is None:
                return 0
            handle = os.open(real, flags, dir_fd=handle); opened.append(handle)
        total = count = 0
        def walk(fd, depth):
            nonlocal total, count
            if depth > 8:
                raise ValueError('Leftover folder too deep')
            with os.scandir(fd) as entries:
                for entry in entries:
                    count += 1
                    if count > SCAN_LIMIT:
                        raise ValueError('Leftover folder too large')
                    info = entry.stat(follow_symlinks=False)
                    if stat.S_ISDIR(info.st_mode):
                        child = os.open(entry.name, flags, dir_fd=fd)
                        try:
                            walk(child, depth + 1)
                        finally:
                            os.close(child)
                    elif stat.S_ISREG(info.st_mode):
                        total += (info.st_size + cluster - 1) // cluster * cluster
                    else:
                        raise ValueError('Symlink or special file in leftover folder')
        walk(handle, 0)
        return total
    except (OSError, ValueError):
        return 0
    finally:
        for fd in reversed(opened):
            os.close(fd)


def esp_folder_present(root, directory):
    """Whether EFI/<directory> exists on the ESP open at fd `root` in any form (any spelling, a directory, a file,
    empty or not). A lookup that fails (ambiguous names, EFI not a directory, too many entries) counts as present."""
    systems = systems_module()
    try:
        efi = systems._child_at(root, 'efi')
        if efi is None:
            return False
        fd = os.open(efi, os.O_RDONLY | os.O_CLOEXEC | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=root)
        try:
            return systems._child_at(fd, directory.lower()) is not None
        finally:
            os.close(fd)
    except (OSError, ValueError):
        return True


def read_esp_evidence(snapshot, part, directories, deadline, presence=False):
    """Mount the ESP read-only, measure the Ro-ASD budget, read each folder's stub and size (and, with presence,
    whether the folder exists at all: esp_folder_present)."""
    if deadline - time.monotonic() < MOUNT_TIMEOUT + READ_BUDGET + UMOUNT_TIMEOUT:
        raise ValueError('No time left to read the ESP')
    path, number = partition_descriptor(snapshot, part)
    target = tempfile.mkdtemp(prefix='ro-replace-esp-', dir=replace_mount_base())
    attempted = False; code = None
    try:
        fstype, extra = REPLACE_MOUNTS['vfat']
        attempted = True
        code, _ = run_tool((MOUNT, '-t', fstype, '-o', MOUNT_COMMON + extra, '--', path, target), MOUNT_TIMEOUT)
        if code != 0 or not mount_matches(target, number):
            raise ValueError('ESP could not be mounted')
        systems = systems_module()
        fd = os.open(target, os.O_RDONLY | os.O_CLOEXEC | os.O_DIRECTORY | os.O_NOFOLLOW)
        try:
            budget = esp_budget(fd, number)
            rows = []
            for directory in directories:
                found = systems.stub_target(target, directory)
                rows.append({'directory': directory, 'stub': None if found is None else {'kind': found[0], 'uuid': found[1]},
                             'stubOnBoot': found is not None and systems.stub_reads(target, directory, '/grub2'),
                             'bytes': leftover_bytes(fd, directory, budget['clusterBytes'])})
                if presence:
                    rows[-1]['present'] = esp_folder_present(fd, directory)
        finally:
            os.close(fd)
        return {'availableBytes': budget['availableBytes'], 'requiredBytes': budget['requiredBytes'], 'directories': rows}
    finally:
        release_mount(target, attempted, code)


def evidence_request(value):
    if not isinstance(value, dict) or set(value) != {'replaced', 'esp', 'directories'}:
        raise ValueError('Invalid evidence request')
    for key in ('replaced', 'esp'):
        if value[key] is not None:
            gpt.integer(value[key], 1, 4096)
    directories = value['directories']
    if (not isinstance(directories, list) or len(directories) > MAX_LEFTOVER_DIRECTORIES
            or any(not isinstance(d, str) or not SAFE_DIRECTORY.fullmatch(d) or d in ('.', '..') for d in directories)
            or directories != sorted(set(directories)) or directories and value['esp'] is None):
        raise ValueError('Invalid leftover folders')
    return value


def probe_replace_evidence(path, expected, request):
    """What install-replace needs beyond the candidate rows. Reads only."""
    request = evidence_request(request)
    deadline = time.monotonic() + ESP_EVIDENCE_TIMEOUT
    snapshot = probe_device(path, expected)
    parts = {p['number']: p for p in snapshot['partitions']}
    replaced = esp = None
    if request['replaced'] is not None:
        replaced = replaced_identity(snapshot, parts[request['replaced']])
    if request['esp'] is not None:
        part = parts[request['esp']]
        if part['typeGuid'] != gpt.ESP_TYPE:
            raise ValueError('Not an ESP')
        esp = read_esp_evidence(snapshot, part, request['directories'], deadline)
    if probe_device(path, expected) != snapshot:
        raise ValueError('GPT changed during evidence probe')
    return {'tableFingerprint': snapshot['tableFingerprint'], 'replaced': replaced, 'esp': esp}


def entry_root(raw):
    """The file-system UUID a BLS entry's only `root=` names, or None (no root=, two, unknown $variables, a device path)."""
    if raw is None or len(raw) >= READ_LIMIT:  # read_small cuts there: a second root= could be missing
        return None
    try:
        lines = raw.decode('utf-8').splitlines()
    except UnicodeDecodeError:
        return None
    options = [line.split()[1:] for line in lines if line.split()[:1] == ['options']]
    # tuned's kernel-install plug-in adds `$tuned_params` (tuning only) to every entry; any other GRUB variable
    # ($kernelopts) may hide the root.
    if any('$' in word and word != '$tuned_params' for words in options for word in words):
        return None
    roots = [word[5:] for words in options for word in words if word.startswith('root=')]
    if len(roots) != 1 or not roots[0].startswith('UUID=') or not RAW_UUID.fullmatch(roots[0][5:]):
        return None
    return roots[0][5:].lower()


# The GRUB menu of a separate /boot (menu_is_own) is read with allow lists: a command, option, name or path that is not
# below may start another system, so it refuses the whole menu.
#
# Commands that can neither start anything nor read another script or file system, whatever their arguments are.
MENU_HARMLESS = frozenset(('echo', '[', 'loadfont', 'terminal_output', 'terminal_input', 'password_pbkdf2', 'increment', 'decrement',
                           'fwsetup', 'export', 'load_video', 'savedefault'))
MENU_FUNCTIONS = ('load_video', 'savedefault')  # the two 00_header defines; their bodies are checked like any other line
# Variables that decide where GRUB reads scripts, kernels and boot entries. Only the forms below may set them.
MENU_LOCATIONS = frozenset(('root', 'boot', 'prefix', 'config_directory', 'config_file', 'cmdpath', 'blsdir', 'env_block', 'dev'))
MENU_ENV_BLOCK = ('($dev)$env_block', '($root)$env_block')
# Variables GRUB puts into the kernel command line of the boot entries.
MENU_KERNEL_WORDS = ('kernelopts', 'default_kernelopts', 'tuned_params', 'tuned_initrd', 'early_initrd')
MENU_SOURCES = ('$prefix/user.cfg', '$prefix/custom.cfg', '$config_directory/custom.cfg')
MENU_ENV_FILES = ('$env_block', '$config_directory/grubenv')
MENU_ENTRY_OPTIONS = ('--class', '--id', '--users', '--unrestricted', '--hotkey')
MENU_NAME = re.compile(r'[A-Za-z_][A-Za-z0-9_]*')
MENU_HINT = re.compile(r'--hint(?:-bios|-efi|-baremetal|-ieee1275|-arc)?=[A-Za-z0-9_,/@-]+')
MENU_DEVICE = re.compile(r'(root|boot)=hd[0-9]{1,3},(?:gpt|msdos)[0-9]{1,3}')
# Rows 0, 1, 2, 4 and 6 of a search with hints; 3 and 5 are the search itself.
MENU_SEARCH_FORM = [['if'], ['[', 'x$feature_platform_search_hint', '=', 'xy', ']'], ['then'], ['else'], ['fi']]
MENU_PLAIN_UUID = re.compile(r'[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}', re.I)
MENU_FAT_UUID = re.compile(r'[0-9a-f]{4}-[0-9a-f]{4}', re.I)
MENU_UUID = re.compile(r'(?<![0-9a-f])[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}(?![0-9a-f])', re.I)
# Another system's own loader, in the only forms the ESP scan finds (ro_installer_systems.classify_esp_tree): this install
# never touches its folder and the new menu lists it again. EFI/fedora is the folder in question.
MENU_CHAINLOAD = re.compile(r'(?:\(\$(?P<variable>[A-Za-z_][A-Za-z0-9_]*)\))?/EFI/(?:Microsoft/Boot/bootmgfw\.efi|systemd/systemd-bootx64\.efi'
                            r'|(?P<folder>[A-Za-z0-9_-](?:[A-Za-z0-9._-]{0,30}[A-Za-z0-9_-])?)/(?:shimx64|grubx64)\.efi)', re.I)


def menu_words(line):
    """The words of one GRUB script line, quotes removed and ${x} written $x; ';', '{' and '}' that stand alone are
    ('op', c), every other word is ('word', text). ValueError for anything beyond this plain subset."""
    found = []; word = None; quote = None; i = 0
    while i < len(line):
        c = line[i]
        if c == '\\' or ord(c) < 32 and c != '\t' or ord(c) == 127:
            raise ValueError('Escape or control character')
        if quote == "'":
            if c == "'":
                quote = None
            elif c == '$':  # literal here, a variable everywhere else
                raise ValueError('Literal $')
            else:
                word += c
        elif c == '$':
            match = re.compile(r'\$(?:\{([A-Za-z_][A-Za-z0-9_]*)\}|([A-Za-z_][A-Za-z0-9_]*))').match(line, i)
            if match is None:
                raise ValueError('Unknown expansion')
            word = (word or '') + '$' + (match[1] or match[2])
            i = match.end()
            # `${a}b` must not read as the variable `ab`.
            if match[1] and re.match('[A-Za-z0-9_]', line[i:i + 1]):
                raise ValueError('Joined variable')
            continue
        elif quote == '"':
            if c == '"':
                quote = None
            else:
                word += c
        elif c in '\'"':
            quote = c; word = word or ''
        elif c in ' \t;':
            if word is not None:
                found.append(('word', word)); word = None
            if c == ';':
                found.append(('op', c))
        elif c in '{}':
            if word is not None or line[i + 1:i + 2] not in ('', ' ', '\t', ';'):
                raise ValueError('Joined brace')
            found.append(('op', c))
        elif c == '#' and word is None:
            break
        elif c in '&|<>`':
            raise ValueError('Unknown operator')
        else:
            word = (word or '') + c
        i += 1
    if quote is not None:
        raise ValueError('Open quote')
    if word is not None:
        found.append(('word', word))
    return found


def menu_value_is_own(name, value, own):
    """Whether a menu or its environment block may give `name` this value."""
    if name in MENU_LOCATIONS:
        return name == 'env_block' and value in MENU_ENV_BLOCK
    if name == 'menuentry_id_option':
        return value in ('', '--id')
    if name in MENU_KERNEL_WORDS and '$' in value:
        return False
    if 'root=' in value or name in MENU_KERNEL_WORDS:
        roots = re.findall(r'root=(\S*)', value)
        return (all(root.startswith('UUID=') and root[5:].lower() in own for root in roots)
                and all(uuid.lower() in own for uuid in MENU_UUID.findall(value)))
    return True


def menu_search_is_own(args, own, in_entry):
    """`search` by the UUID of a file system in `own`. A FAT UUID names an ESP: Fedora's own `--set=boot`, or the
    partition of a chainloader inside one menu entry."""
    names = []; uuids = []; by_uuid = 0
    for word in args:
        if word == '--fs-uuid':
            by_uuid += 1
        elif word == '--set':
            names.append('root')
        elif word.startswith('--set='):
            names.append(word[6:])
        elif word.startswith('-'):
            if word != '--no-floppy' and not MENU_HINT.fullmatch(word):
                return False
        else:
            uuids.append(word)
    if by_uuid != 1 or len(names) != 1 or len(uuids) != 1 or not MENU_NAME.fullmatch(names[0]):
        return False
    if names[0] in MENU_LOCATIONS - {'root', 'boot'}:
        return False
    if MENU_PLAIN_UUID.fullmatch(uuids[0]):
        return uuids[0].lower() in own
    return MENU_FAT_UUID.fullmatch(uuids[0]) is not None and (in_entry or names[0] == 'boot')


def menu_command_is_own(words, own, in_entry):
    name, args = words[0], words[1:]
    if name in MENU_HARMLESS:
        return True
    if name == 'insmod':
        return len(args) == 1 and re.fullmatch(r'[a-z0-9_]+', args[0]) is not None
    if name == 'unset':
        return all(MENU_NAME.fullmatch(arg) and arg not in MENU_LOCATIONS for arg in args)
    if name == 'search':
        return menu_search_is_own(args, own, in_entry)
    if name == 'chainloader':
        match = MENU_CHAINLOAD.fullmatch(args[0]) if in_entry and len(args) == 1 else None
        folder = match and (match['folder'] or '').lower()
        return match is not None and folder not in {systems_module().RO_ASD_DIR, 'microsoft', 'systemd'} | systems_module().IGNORED_DIRS
    if name == 'blscfg':
        return not args and not in_entry
    if name == 'source':
        return len(args) == 1 and args[0] in MENU_SOURCES and not in_entry
    if name == 'load_env':
        return not args or len(args) == 2 and args[0] == '-f' and args[1] in MENU_ENV_FILES
    if name == 'save_env':
        if args[:1] == ['-f']:
            if args[1:2] != ['$env_block']:
                return False
            args = args[2:]
        return bool(args) and all(MENU_NAME.fullmatch(arg) for arg in args)
    if name == 'set':
        if len(args) != 1:
            return False
        name, args = args[0], []
    target, separator, value = name.partition('=')
    return bool(separator) and not args and MENU_NAME.fullmatch(target) is not None and menu_value_is_own(target, value, own)


def menu_steps(text):
    """The script as [(words, block, depth)]: one row per command and per if/then/elif/else/fi word. `block` is None,
    'function' or the menu entry's number; an entry starts with a ['menuentry'] row. ValueError unless every block and
    every `if` is closed."""
    steps = []; block = None; entries = 0; depth = 0
    for line in text.split('\n'):
        words = []
        for kind, word in menu_words(line) + [('op', ';')]:
            if kind == 'word':
                words.append(word); continue
            if word == '{':
                if words[:1] == ['function'] and len(words) == 2 and words[1] in MENU_FUNCTIONS and block is None:
                    block = 'function'
                elif words[:1] == ['menuentry'] and len(words) > 1 and block is None and all(
                        item in MENU_ENTRY_OPTIONS or item == '$menuentry_id_option' or item[:1] != '-' and '$' not in item
                        for item in words[1:]):
                    entries += 1; block = entries
                    steps.append((['menuentry'], block, depth))
                else:
                    raise ValueError('Unknown block')
                words = []; continue
            while words and words[0] in ('if', 'then', 'elif', 'else', 'fi'):
                keyword = words.pop(0)
                depth -= keyword == 'fi'
                if depth < 0:
                    raise ValueError('Unexpected fi')
                steps.append(([keyword], block, depth))
                depth += keyword == 'if'
            if words:
                if words[0] in ('menuentry', 'function'):
                    raise ValueError('Block without a body')
                steps.append((words, block, depth))
            words = []
            if word == '}':
                if block is None:
                    raise ValueError('Unexpected brace')
                block = None
    if block is not None or depth:
        raise ValueError('Open block')
    return steps


def menu_search_at(steps, i, own):
    """(the row after it, variable, lower-case UUID) of the search at row i, alone or in the two forms grub2-mkconfig
    writes one search in (with hints when GRUB knows them, else without); None when there is none in `own`."""
    def one(at):
        words, block, _ = steps[at] if at < len(steps) else ([''], None, 0)
        if words[0] != 'search' or not menu_search_is_own(words[1:], own, type(block) is int):
            return None
        name = next(word[6:] if word[5:] else 'root' for word in words if word.startswith('--set'))
        return name, next(word for word in words[1:] if word[0] != '-').lower()
    found = one(i)
    if found is not None:
        return (i + 1, *found)
    rows = [words for words, _, _ in steps[i:i + 7]]
    if len(rows) != 7 or [rows[n] for n in (0, 1, 2, 4, 6)] != MENU_SEARCH_FORM:
        return None
    found = one(i + 3)
    return (i + 7, *found) if found is not None and one(i + 5) == found else None


def menu_is_own(raw, own, boot, loaders):
    """True when a GRUB script (grub.cfg, custom.cfg, user.cfg) starts nothing but the BLS entries of the file system
    `boot` and other systems' own loaders, and searches no file system outside `own` (lower-case UUIDs). Those loaders
    are added to `loaders` as (UUID of their ESP, folder), lower case: the caller must know them from the ESP scan.
    Only what Fedora's and Ro-ASD's generated menus use is known here; anything else makes it False."""
    if raw is None or len(raw) >= MENU_LIMIT:
        return False
    try:
        steps = menu_steps(raw.decode('utf-8'))
    except (UnicodeDecodeError, ValueError):
        return False
    root = None  # the file system $root certainly names outside the menu entries
    found = {}  # in a menu entry: variable -> the UUID it was searched by
    i = 0
    while i < len(steps):
        words, block, depth = steps[i]
        name = words[0]
        search = menu_search_at(steps, i, own)
        if search is not None:
            i, variable, uuid = search
            if block == 'function':
                return False
            if block is not None:
                found[variable] = uuid
            elif variable == 'root':
                root = uuid if depth == 0 else None
            continue
        i += 1
        if name == 'menuentry':
            found = {}; continue
        if name in ('if', 'then', 'elif', 'else', 'fi'):
            continue
        device = MENU_DEVICE.fullmatch(words[1]) if name == 'set' and len(words) == 2 else None
        if device is not None:
            # On a /dev/sdX disk grub2-mkconfig names the device before it searches the same variable by UUID.
            search = menu_search_at(steps, i, own)
            if search is None or search[1] != device[1]:
                return False
            continue
        if not menu_command_is_own(words, own, type(block) is int):
            return False
        if name == 'blscfg' and (block is not None or root != boot):
            return False
        if name == 'source':
            root = None
        if name == 'chainloader':
            match = MENU_CHAINLOAD.fullmatch(words[1])
            uuid = found.get(match['variable'] or 'root', '')
            if not MENU_FAT_UUID.fullmatch(uuid):
                return False
            loaders.add((uuid, words[1].split('/')[2].lower()))
        for word in words:
            found.pop(word.partition('=')[0], None)
    return True


def menu_environment_is_own(raw, own):
    """The same for GRUB's environment block: load_env sets every variable in it."""
    if raw is None or len(raw) >= READ_LIMIT:
        return False
    try:
        for line in raw.decode('utf-8').split('\n'):
            if not line.strip('#') or line.startswith('# '):  # padding and the header
                continue
            name, separator, value = line.partition('=')
            if ('\\' in line or '$' in value or not separator or not MENU_NAME.fullmatch(name)
                    or not menu_value_is_own(name, value, own)):
                return False
    except UnicodeDecodeError:
        return False
    return True


def boot_menu_is_own(root, own, boot, loaders):
    """menu_is_own for the menu of the mounted /boot `boot`: grub2/grub.cfg must exist, custom.cfg, user.cfg and grubenv may."""
    grub = open_directory(root, 'grub2')
    try:
        with os.scandir(grub) as found:
            names = {entry.name for _, entry in zip(range(SCAN_LIMIT + 1), found)}
        if len(names) > SCAN_LIMIT:  # one of the files below could be among the rest
            return False
        for name in ('grub.cfg', 'custom.cfg', 'user.cfg'):
            if (name == 'grub.cfg' or name in names) and not menu_is_own(read_small(grub, name, limit=MENU_LIMIT), own, boot, loaders):
                return False
        return 'grubenv' not in names or menu_environment_is_own(read_small(grub, 'grubenv'), own)
    finally:
        os.close(grub)


def read_boot_roots(target, kind, row, until=None):
    """row['roots']: the sorted file-system UUIDs the BLS entries of a mounted /boot start. It stays None unless
    there is at least one entry, every one names exactly one root by UUID, and the GRUB menu starts no other
    system through this /boot (menu_is_own). row['loaders']: the other systems' loaders the menu starts.
    Reads, never writes."""
    root = os.open(target, os.O_RDONLY | os.O_CLOEXEC | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        loader = open_directory(root, 'loader')
        try:
            entries = open_directory(loader, 'entries')
        finally:
            os.close(loader)
        try:
            with os.scandir(entries) as found:
                names = [entry.name for _, entry in zip(range(MAX_BOOT_ENTRIES + 1), found)]
            names = [name for name in names if name.endswith('.conf')] if len(names) <= MAX_BOOT_ENTRIES else []
            roots = set()
            for name in names:
                if until is not None and time.monotonic() > until:
                    raise ValueError('Read deadline')
                roots.add(entry_root(read_small(entries, name)))
        finally:
            os.close(entries)
        boot = (row['fsUuid'] or '').lower(); loaders = set()
        if roots and None not in roots and boot_menu_is_own(root, roots | {boot}, boot, loaders):
            row.update(roots=sorted(roots), loaders=sorted(map(list, loaders)))
    finally:
        os.close(root)


def boot_needs_recovery(kind, fd):
    """The replay state of a /boot, on the exclusively opened partition before its read-only mount: False when nothing
    waits in its journal or log, True when it was not unmounted cleanly, None when that cannot be told. The mount
    replays nothing (noload, norecovery, nologreplay), so an entry that is only in the journal would not be seen."""
    linuxfs = linuxfs_module()
    try:
        if kind == 'ext4':
            linuxfs.ext4_header(fd)
        elif kind == 'btrfs':
            linuxfs.btrfs_super(fd)
        else:
            return {'clean': False, 'unclean': True}.get(linuxfs.xfs_clean(fd, EMPTY_CHECK_TIMEOUT)[0])
        return False
    except linuxfs.LinuxFsRefusal as error:
        return True if error.reason == 'dirty' else None
    except Exception:
        return None


def probe_replace_boot(path, expected, request):
    """A separate /boot partition: its identity (unique among every block device) and which roots its boot
    entries start (None: could not be proven; always so unless its journal is known to be empty). `needsRecovery`: it
    was not unmounted cleanly. `loaders`: other systems' loaders its menu starts, [ESP UUID, folder]. Reads only."""
    if not isinstance(request, dict) or set(request) != {'boot'}:
        raise ValueError('Invalid boot request')
    gpt.integer(request['boot'], 1, 4096)
    deadline = time.monotonic() + ESP_EVIDENCE_TIMEOUT
    snapshot = probe_device(path, expected)
    part = {p['number']: p for p in snapshot['partitions']}[request['boot']]
    device, number = partition_descriptor(snapshot, part)
    row = {'fileSystem': None, 'fsUuid': None, 'label': None, 'roots': None, 'loaders': []}
    with opened_partition(snapshot, part) as (_, fd, inherited):
        reason, kind = read_signature(fd, inherited, row)
        readable = reason is None and kind in ('ext4', 'xfs', 'btrfs')
        recovery = boot_needs_recovery(kind, fd) if readable else None
    identity = replaced_identity(snapshot, part)
    if recovery is False:
        try:
            if mount_and_read(snapshot, part, device, number, kind, row, deadline, read_boot_roots) is not None:
                row['roots'] = None
        except (OSError, ValueError, subprocess.TimeoutExpired):
            row['roots'] = None
    if probe_device(path, expected) != snapshot:
        raise ValueError('GPT changed during boot probe')
    return {'tableFingerprint': snapshot['tableFingerprint'], 'boot': identity, 'roots': row['roots'],
            'needsRecovery': recovery is True, 'loaders': row['loaders']}


def probe_layout(path, expected, slots, *, shrunk=None):
    """Preservation proof of everything but `slots`; with `shrunk`, that slot (one of
    them) is masked only in its endSector, so a fourth slot is allowed."""
    if (shrunk is not None and (type(shrunk) is not int or not 1<=shrunk<=4096)
            or not isinstance(slots,list) or len(slots)>len(gpt.ROLES)+(shrunk is not None)
            or any(type(n) is not int or not 1<=n<=4096 for n in slots)
            or len(set(slots))!=len(slots) or shrunk is not None and shrunk not in slots):
        raise ValueError('Invalid owned GPT slots')
    if shrunk is None:
        return gpt.probe_device(path,expected,preserve_slots=slots)
    return gpt.probe_device(path,expected,preserve_slots=slots,shrunk=shrunk)


# ---- Manual v2 admission evidence (read only; the helper applies the rules) ----
# --admit-v2 runs in a private mount namespace (the helper's REPLACE_ARGV): every partition a v2 plan
# touches is probed (blkid on an O_EXCL descriptor), file systems are mounted read-only without journal
# or log replay and their top level read; a kept ESP is checked and measured. Hard limit: the budget
# plus the last row's probes (blkid 2 s + 2 s, btrfs 8 s), the ESP checks (fsck.fat 8 s, UUID search
# 2 s, its mount ~10 s), the swap-area search and the table reads.
MANUAL_V2_TIMEOUT = 60
MANUAL_V2_HARD_LIMIT = 120
MANUAL_V2_OUTPUT_LIMIT = 32768
V2_ROW_KEYS = ('number', 'role', 'state', 'fileSystem', 'system', 'bootFiles', 'espLoaders', 'swapHibernated', 'swapUnknown',
               'emptyFreeBytes', 'keptProblem')
V2_ROW_STATES = ('ok', 'none', 'busy', 'live', 'swap_active', 'unreadable', 'hibernated')
V2_ESP_KEYS = ('number', 'usable', 'availableBytes', 'requiredBytes', 'fedora')
BOOT_DIRECTORIES = ('grub', 'grub2', 'loader')
# Types whose partitions blkid finding no signature on are empty (Task 4b F3): Linux data, Linux swap,
# Microsoft basic data and the ESP. Any other type (LVM, RAID, a foreign OS, plain dm-crypt behind any
# GUID) is empty only when its first and last MiB are all zero; else it is unreadable.
V2_UNSIGNED_EMPTY_TYPES = (gpt.LINUX_TYPE, gpt.SWAP_TYPE, gpt.BASIC_DATA_TYPE, gpt.ESP_TYPE)
V2_ZERO_SPAN = 1048576
BOOT_FILE_PREFIXES = ('vmlinuz', 'initrd', 'initramfs')
# Phase 2a / D: a partition kept unformatted at one of these mount points (the copy's targets) must be proven empty.
EMPTY_PROOF_MOUNTS = ('/', '/boot', '/var')
EMPTY_FILE_SYSTEMS = ('ext4', 'xfs', 'btrfs')
EMPTY_CHECK_TIMEOUT = 20


def admission_slots_v2(snapshot, plan):
    """[(binding, role)] by number: the partitions a resolved v2 plan touches and what happens to their
    content. 'erase': deleted or formatted, or every partition under a new table (the GPT's, or on a
    disk without one the kernel's, from the snapshot's fingerprinted kernelPartitions); 'keep': kept
    or resized, the data stays. Bindings carry number, startSector and endSector (and the GPT row's keys)."""
    sector = snapshot['logicalSectorBytes']
    if snapshot['partitionTable'] == 'other':
        return [({'number': n, 'startSector': start // sector, 'endSector': (start + size) // sector - 1}, 'erase')
                for n, start, size in snapshot['kernelPartitions']]
    by = {p['number']: p for p in snapshot['partitions']}
    if plan['newTable']:
        return [(dict(by[n]), 'erase') for n in sorted(by)]
    roles = {r['number']: 'erase' for r in plan['removed']}
    for r in plan['partitions']:
        if r['operation'] != 'create':
            roles[r['number']] = 'erase' if r['operation'] == 'format' else 'keep'
    return [(dict(by[n]), roles[n]) for n in sorted(roles)]


def boot_files(root):
    """'windows' or 'linux' when the top level of a mounted partition holds another system's boot
    files (Windows' legacy bootmgr; a separate Linux /boot: GRUB, BLS entries, kernels), else None."""
    with os.scandir(root) as entries:
        for count, entry in enumerate(entries):
            if count >= SCAN_LIMIT:
                raise ValueError('Top level too large')
            name = entry.name.lower()
            if name == 'bootmgr' and entry.is_file(follow_symlinks=False):
                return 'windows'
            if (name in BOOT_DIRECTORIES and entry.is_dir(follow_symlinks=False)
                    or name.startswith(BOOT_FILE_PREFIXES) and entry.is_file(follow_symlinks=False)):
                return 'linux'
    return None


# Görev D review 3: what a kept /, /boot or /var may carry. ext4: exactly the features Fedora's own mke2fs.conf sets for ext4 (what
# every new /boot of this installer has and GRUB 2.12 reads) or a subset (older defaults); anything else (casefold,
# encrypt, inline_data, large_dir, ea_inode, meta_bg, mmp, quota, project, verity, ...) is refused, unknown included.
# Inodes of 256 bytes at least (128-byte inodes have no room for extra timestamps). XFS: v5 with ftype only.
EXT4_KEPT_FEATURES = frozenset({'has_journal', 'ext_attr', 'resize_inode', 'dir_index', 'orphan_file', 'filetype', 'extent',
                                '64bit', 'flex_bg', 'metadata_csum_seed', 'sparse_super', 'large_file', 'huge_file',
                                'dir_nlink', 'extra_isize', 'metadata_csum', 'uninit_bg'})
EXT4_KEPT_MIN_INODE = 256
XFS_INCOMPAT_FTYPE = 0x1
# FS_IOC_GETFLAGS and the top directory flags a kept file system may not carry (immutable, append-only, casefold).
FS_IOC_GETFLAGS = 0x80086601
KEPT_TOP_FLAGS = 0x10 | 0x20 | 0x40000000
# Why a kept /, /boot or /var is not proven (the helper's refusal: kept_not_empty, kept_uuid_duplicate, kept_features).
KEPT_PROBLEMS = ('content', 'unclean', 'uuid', 'features')


def ext4_kept_features(fd):
    """None when the ext4 on `fd` has only EXT4_KEPT_FEATURES and inodes of 256 bytes or more, else 'features'
    (dumpe2fs -h, read only; an unreadable header raises)."""
    linuxfs = linuxfs_module()
    status, raw = linuxfs.run_tool((linuxfs.DUMPE2FS, '-h', linuxfs.node(fd)), fd, timeout=EMPTY_CHECK_TIMEOUT)
    text = raw.decode('utf-8', errors='strict')
    features = re.findall(r'^Filesystem features:[ \t]*([^\n]*)$', text, re.M)
    inode = re.findall(r'^Inode size:[ \t]*([0-9]{1,6})$', text, re.M)
    if status != 0 or len(features) != 1 or len(inode) != 1:
        raise ValueError('ext4 header unreadable')
    names = set(features[0].split())
    return None if names <= EXT4_KEPT_FEATURES and int(inode[0]) >= EXT4_KEPT_MIN_INODE else 'features'


def xfs_kept_features(raw):
    """None for a v5 XFS super block with ftype, else 'features'."""
    version = struct.unpack_from('>H', raw, 100)[0] & 0xf
    incompat = struct.unpack_from('>I', raw, 216)[0]
    return None if version == 5 and incompat & XFS_INCOMPAT_FTYPE else 'features'


def empty_clean(kind, fd, path, fields):
    """Phase 2a / D, on the exclusively opened partition before its read-only mount: None when the kept file system
    needs no journal or log replay (a replay at the install's read-write mount could bring back what the read-only
    view did not show), its file-system UUID exists on this partition only (fstab, GRUB and stage 8 name it by UUID)
    and its features are allowed; else why not: 'uuid' (the UUID is on another device too), 'features' (see
    EXT4_KEPT_FEATURES / xfs_kept_features), 'unclean' (anything else, doubt included).
    ext4: dumpe2fs -h clean (no needs_recovery or orphans, state clean, no errors, journal empty, no external
    journal); Btrfs: dump-super verifies, one device, no log tree; XFS: the super block and xfs_repair -n (a dirty
    log fails it). Read only."""
    uuid = fields.get('UUID', '')
    if kind not in EMPTY_FILE_SYSTEMS or not RAW_UUID.fullmatch(uuid):
        return 'unclean'
    found = devices_with('UUID', uuid)
    if found is None or path not in found:
        return 'unclean'
    if found != [path]:
        return 'uuid'
    linuxfs = linuxfs_module()
    try:
        if kind == 'ext4':
            linuxfs.ext4_header(fd)
            return ext4_kept_features(fd)
        if kind == 'btrfs':
            linuxfs.btrfs_super(fd)
            return None
        raw, _ = linuxfs.xfs_superblock(fd)
        if xfs_kept_features(raw) is not None:
            return 'features'
        return None if linuxfs.xfs_clean(fd, EMPTY_CHECK_TIMEOUT)[0] == 'clean' else 'unclean'
    except Exception:
        return 'unclean'


def top_flags(fd):
    """The inode flags (FS_IOC_GETFLAGS) of an open directory."""
    return struct.unpack('=i', fcntl.ioctl(fd, FS_IOC_GETFLAGS, bytes(8))[:4])[0]


def empty_free_bytes(target, kind):
    """Phase 2a / D: (free bytes, None) of a read-only mounted file system whose top level holds nothing but an empty
    lost+found directory, else (None, 'content'); (None, 'features') when its top directory is immutable, append-only
    or case-folded (review 3; flags that cannot be read count the same). Btrfs: the mount must show the top level
    (default subvolume 5; every other subvolume would be an entry there). Hidden names count; a lost+found that is a
    link or not empty counts as content."""
    if kind == 'btrfs':
        rows = mount_rows(target)
        if not rows or len(rows[-1]) < 4 or rows[-1][3] != '/':
            return None, 'content'
    root = os.open(target, os.O_RDONLY | os.O_CLOEXEC | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        with os.scandir(root) as entries:
            names = [entry.name for _, entry in zip(range(2), entries)]
        if names not in ([], ['lost+found']):
            return None, 'content'
        if names:
            found = open_directory(root, 'lost+found')
            try:
                with os.scandir(found) as entries:
                    if next(iter(entries), None) is not None:
                        return None, 'content'
            finally:
                os.close(found)
        try:
            if top_flags(root) & KEPT_TOP_FLAGS:
                return None, 'features'
        except OSError:
            return None, 'features'
        fs = os.fstatvfs(root)
        free = fs.f_bavail * fs.f_frsize
        return (free, None) if 0 <= free <= gpt.MAX_BYTES else (None, 'unclean')
    finally:
        os.close(root)


def read_admission_tree(target, kind, row, until=None):
    """read_tree plus the boot files at the top level and, on FAT, the EFI loaders an ESP scan would find; with an
    'emptyFreeBytes' key (Phase 2a / D) also the empty proof."""
    read_tree(target, kind, row, until)
    if 'emptyFreeBytes' in row:
        row['emptyFreeBytes'], row['keptProblem'] = empty_free_bytes(target, kind)
    root = os.open(target, os.O_RDONLY | os.O_CLOEXEC | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        row['bootFiles'] = boot_files(root)
    finally:
        os.close(root)
    if kind == 'vfat':
        systems = systems_module()
        try:
            found = systems.classify_esp_tree(target)
        except (systems.Unreadable, systems.LimitError):
            raise ValueError('EFI tree unreadable')
        row['espLoaders'] = sorted({item['kind'] for item in found})


def v2_row(number, role):
    return {'number': number, 'role': role, 'state': 'unreadable', 'fileSystem': None, 'system': None, 'bootFiles': None,
            'espLoaders': [], 'swapHibernated': False, 'swapUnknown': False, 'emptyFreeBytes': None,
            'keptProblem': None}


def partition_ends_zero(fd, size):
    """True when the first and last MiB (the whole partition when smaller) of an opened partition are
    all zero; a short read raises."""
    span = min(size, V2_ZERO_SPAN)
    for offset in sorted({0, size - span}):
        raw = os.pread(fd, span, offset)
        if len(raw) != span:
            raise ValueError('Short partition read')
        if any(raw):
            return False
    return True


def inspect_v2_row(snapshot, part, role, deadline, live, swaps, prove_empty=False):
    """What one touched partition holds. Never raises for one partition: what cannot be told is 'unreadable'.
    prove_empty (Phase 2a / D, a row kept at /, /boot or /var): emptyFreeBytes is the free space when empty_clean
    held on the exclusive descriptor and the read-only mount shows an empty top level, else None, and keptProblem
    says why (KEPT_PROBLEMS; None while proven or unreadable)."""
    row = v2_row(part['number'], role)
    if time.monotonic() > deadline:
        return row
    try:
        path, device = partition_descriptor(snapshot, part)
        if device in live:
            return dict(row, state='live')
        if device in swaps:
            return dict(row, state='swap_active')
        with opened_partition(snapshot, part) as (opened, fd, inherited):
            try:
                fields = blkid_fields(run_probe('signature', fd, inherited)); unsigned = False
            except NoSignature:
                fields = {}; unsigned = True
            if unsigned or fields and all(key == 'DEVNAME' or key.startswith('PART_ENTRY_') for key in fields):
                size = (part['endSector'] - part['startSector'] + 1) * snapshot['logicalSectorBytes']
                empty = part.get('typeGuid') in V2_UNSIGNED_EMPTY_TYPES or partition_ends_zero(fd, size)
                return dict(row, state='none') if empty else row
            kind = fields.get('TYPE', '')
            if not re.fullmatch(r'[A-Za-z0-9_+.-]{1,20}', kind):
                return row
            row['fileSystem'] = kind
            if kind in KIND_REASONS or kind not in REPLACE_READABLE:
                return row
            if kind == 'btrfs':
                super_block = run_probe('btrfs-super', fd, inherited)
                if btrfs_device_count(super_block) != 1:
                    return row
                require_single_btrfs(super_block)
            if kind == 'swap':
                try:
                    row['swapHibernated'] = bool(suspend_signature(fd))
                except ValueError:
                    return row
                return dict(row, state='ok')
            problem = empty_clean(kind, fd, opened, fields) if prove_empty else None
            clean = prove_empty and problem is None
        detail = dict(new_detail(), bootFiles=None, espLoaders=[])
        if clean:
            detail['emptyFreeBytes'] = None; detail['keptProblem'] = None
        reason = mount_and_read(snapshot, part, path, device, kind, detail, deadline, reader=read_admission_tree)
        if reason == 'hibernated':
            return dict(row, state='hibernated')
        if reason is not None or detail['usedBytes'] is None:
            return row
        return dict(row, state='ok', system=None if detail['system'] is None else detail['system']['kind'],
                    bootFiles=detail['bootFiles'], espLoaders=detail['espLoaders'],
                    swapHibernated=detail['swapHibernated'], swapUnknown=detail['swapUnknown'],
                    emptyFreeBytes=detail.get('emptyFreeBytes') if clean else None,
                    keptProblem=None if not prove_empty else detail.get('keptProblem') if clean else problem)
    except OSError as error:
        return dict(row, state='busy') if error.errno == errno.EBUSY else row
    except (ValueError, subprocess.TimeoutExpired, UnicodeDecodeError):
        return row


def kept_esp_v2(snapshot, part, deadline):
    """A kept ESP: v1's reuse checks (FAT32, fsck.fat -n clean, its UUID unique), the Ro-ASD budget
    and whether EFI/fedora already holds something. Unknown stays unusable / unmeasured / occupied."""
    result = {'number': part['number'], 'usable': False, 'availableBytes': None, 'requiredBytes': None, 'fedora': True}
    try:
        binding = dict(part, mountPoint='/boot/efi', formatOnInstall=False)
        result['usable'] = probe_filesystem(snapshot, binding, admission=True) == 'vfat'
    except (OSError, ValueError, subprocess.TimeoutExpired, UnicodeDecodeError):
        pass
    try:
        evidence = read_esp_evidence(snapshot, part, [systems_module().RO_ASD_DIR], deadline, presence=True)
        folder = evidence['directories'][0]
        # Any EFI/fedora at all (empty, zero-byte files, unmeasurable) is occupied: the mount session refuses an
        # existing one unless D2 proved it, so admission must see it before any write (review of Görev B).
        result.update(availableBytes=evidence['availableBytes'], requiredBytes=evidence['requiredBytes'],
                      fedora=folder['stub'] is not None or folder['bytes'] > 0 or folder.get('present', True) is not False)
    except (OSError, ValueError, subprocess.TimeoutExpired, UnicodeDecodeError, IndexError):
        pass
    return result


def probe_manual_v2(path, expected, request):
    """Read-only evidence for the helper's v2 admission of `request` on this disk (see admission_slots_v2)."""
    deadline = time.monotonic() + MANUAL_V2_TIMEOUT
    snapshot = gpt.probe_device_v2(path, expected)
    plan = gpt.manual_plan_v2(snapshot, request)
    live, swaps = live_devices(), swap_devices()
    prove = {r['number'] for r in plan['partitions'] if r['operation'] == 'keep' and r['mountPoint'] in EMPTY_PROOF_MOUNTS}
    rows = [inspect_v2_row(snapshot, part, role, deadline, live, swaps, prove_empty=part['number'] in prove)
            for part, role in admission_slots_v2(snapshot, plan)]
    esp = next((r for r in plan['partitions'] if r['operation'] == 'keep' and r['mountPoint'] == '/boot/efi'), None)
    if esp is not None:
        esp = kept_esp_v2(snapshot, next(p for p in snapshot['partitions'] if p['number'] == esp['number']), deadline)
    hibernation = swap_partitions_hibernated(snapshot, swaps, deadline)
    if gpt.probe_device_v2(path, expected) != snapshot:
        raise ValueError('Disk changed during manual admission probe')
    return {'tableFingerprint': snapshot['tableFingerprint'], 'rows': rows, 'hibernation': hibernation, 'esp': esp}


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
        return esp_budget(fd, device)
    finally:
        os.close(fd)


def esp_budget(fd, device):
    """Ro-ASD's EFI files against the free space of the ESP mounted at `fd` (device `major:minor`)."""
    if not isinstance(device, str) or not re.fullmatch(r'(0|[1-9][0-9]*):(0|[1-9][0-9]*)', device):
        raise ValueError('Invalid inspected ESP target')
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


def shrink_facts_argument(raw):
    """{"<partition number>": facts or {"refusal": ...}} -> {int: value}; anything else is refused."""
    value = json.loads(raw)
    if not isinstance(value, dict) or len(value) > 4096:
        raise ValueError('Invalid facts')
    result = {}
    for key, item in value.items():
        if not re.fullmatch('[1-9][0-9]{0,3}', key) or not isinstance(item, dict):
            raise ValueError('Invalid facts')
        result[int(key)] = item
    return result


def main():
    try:
        if os.geteuid() != 0:
            return 2
        if len(sys.argv)==3 and sys.argv[1]=='--new-efi-budget':
            available=gpt.integer(int(sys.argv[2]),512*1048576,gpt.MAX_BYTES)
            budget=source_budget(EFI_SOURCE,1048576)
            result={**budget,'availableBytes':available,'sufficient':available>=budget['requiredBytes']}
        elif len(sys.argv)==5 and sys.argv[1]=='--admit-v2':
            result=probe_manual_v2(sys.argv[2],json.loads(sys.argv[3]),json.loads(sys.argv[4]))
        elif len(sys.argv)==4 and sys.argv[1]=='--candidates':
            result=probe_candidates(sys.argv[2],json.loads(sys.argv[3]))
        elif len(sys.argv)==4 and sys.argv[1]=='--replace-candidates':
            result=probe_replace_candidates(sys.argv[2],json.loads(sys.argv[3]))
        elif len(sys.argv)==5 and sys.argv[1]=='--shrink-candidates':
            result=probe_shrink_candidates(sys.argv[2],json.loads(sys.argv[3]),shrink_facts_argument(sys.argv[4]))
        elif len(sys.argv)==5 and sys.argv[1]=='--replace-evidence':
            result=probe_replace_evidence(sys.argv[2],json.loads(sys.argv[3]),json.loads(sys.argv[4]))
        elif len(sys.argv)==5 and sys.argv[1]=='--replace-boot':
            result=probe_replace_boot(sys.argv[2],json.loads(sys.argv[3]),json.loads(sys.argv[4]))
        elif len(sys.argv)==4 and sys.argv[1]=='--efi-budget':
            result=mounted_esp_budget(sys.argv[2],sys.argv[3])
        elif len(sys.argv) in (5,6) and sys.argv[1]=='--layout':
            shrunk=None
            if len(sys.argv)==6:
                if not re.fullmatch('[1-9][0-9]{0,3}',sys.argv[5]) or int(sys.argv[5])>4096:return 2
                shrunk=int(sys.argv[5])
            result=probe_layout(sys.argv[2],json.loads(sys.argv[3]),json.loads(sys.argv[4]),shrunk=shrunk)
        else:
            return 2
        raw = json.dumps(result, separators=(',', ':'))
        if len(raw.encode()) > (MANUAL_V2_OUTPUT_LIMIT if sys.argv[1] == '--admit-v2' else 8191):
            return 2
        sys.stdout.write(raw + '\n')
        return 0
    except Exception:
        return 2  # Never return labels, UUIDs, paths or exception excerpts.


if __name__ == '__main__':
    sys.dont_write_bytecode = True
    sys.exit(main())
