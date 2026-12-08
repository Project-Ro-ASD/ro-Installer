#!/usr/bin/python3 -I
"""Private ext4 / single-device Btrfs shrink engine: read-only facts, the
bounded read-only trial, the one never-killed write and its post-check.
Also the manual v2 grow (ext4, Btrfs, XFS) of a partition the table already
grew: `--grow <fs> <dev> <oldBytes>` (see grow()).

Same contract as ro_installer_ntfs.py. The CLI is never installation
admission; the helper owns plans, identity and the partition table.

Never: replay an ext4 journal or a Btrfs log, `e2fsck -y`, `btrfs check
--repair`, any force flag. ext4 write: read-only `e2fsck -fn` clean, then
`e2fsck -f -p`, then `resize2fs <dev> <N>s`. Btrfs write: `rw,noatime,
skip_balance` mount in a private mount namespace, `btrfs filesystem resize
1:<bytes>`, sync, unmount.
"""
import contextlib
import ctypes
import fcntl
import hashlib
import hmac
import json
import os
import re
import resource
import select
import signal
import stat
import struct
import subprocess
import sys
import tempfile
import time

sys.dont_write_bytecode = True

BLKID = '/usr/sbin/blkid'
DUMPE2FS = '/usr/sbin/dumpe2fs'
E2FSCK = '/usr/sbin/e2fsck'
RESIZE2FS = '/usr/sbin/resize2fs'
BTRFS = '/usr/sbin/btrfs'
XFS_REPAIR = '/usr/sbin/xfs_repair'
XFS_GROWFS = '/usr/sbin/xfs_growfs'
MOUNT = '/usr/bin/mount'
UMOUNT = '/usr/bin/umount'
MOUNT_BASE = '/run/ro-installer-linuxfs'
MAX_BYTES = 8 * 1024**4
MIB = 1024**2
GIB = 1024**3
BLKGETSIZE64 = 0x80081272
FILE_SYSTEMS = ('ext4', 'btrfs')
GROW_FILE_SYSTEMS = ('ext4', 'btrfs', 'xfs')
REFUSALS = frozenset({'dirty', 'unreadable', 'multi_device', 'busy_fs', 'changed', 'trial_failed', 'resize_failed'})
TOOL_ENV = {'PATH': '/usr/sbin:/usr/bin', 'LC_ALL': 'C'}
# Read-only tools are bounded; a killed read-only tool changes nothing.
FACTS_TIMEOUT = 90
# The read-only consistency checks (trial before the write, post-check after
# it, resume check) take time with the file system: a fixed base plus a share
# per GiB of its volume as inspected (waiting is cheap, a trap is not), capped. A check
# that times out after a finished write leaves resize_failed / unreadable, so
# a bound too small for a big disk would trap it for good. The write itself
# is never bounded; these bounds only wrap read-only tools.
TRIAL_TIMEOUT = 300
CHECK_TIMEOUT = 600
CHECK_SECONDS_PER_GIB = 60
CHECK_TIMEOUT_CAP = 8 * 60 * 60
MOUNT_TIMEOUT = 30
# ext4 features that mean "the owning system has unfinished work".
# 8 x block size blocks per group at most (one bitmap block): 8 * 64 KiB * 64 KiB.
EXT4_MAX_GROUP = 8 * 65536 * 65536
EXT4_DIRTY_FEATURES = frozenset({'needs_recovery', 'orphan_present'})
# ext4 layouts this engine does not shrink.
EXT4_UNSUPPORTED_FEATURES = frozenset({'bigalloc', 'journal_dev'})
# Btrfs incompat bits refused: ZONED, EXTENT_TREE_V2, RAID_STRIPE_TREE.
BTRFS_UNSUPPORTED_INCOMPAT = (1 << 12) | (1 << 13) | (1 << 14)
RO_MOUNT = 'ro,nosuid,nodev,noexec,noatime,rescue=nologreplay'
RW_MOUNT = 'rw,nosuid,nodev,noexec,noatime,skip_balance'
XFS_RW_MOUNT = 'rw,nosuid,nodev,noexec,noatime'
SUSPEND_SIGNATURES = (b'S1SUSPEND', b'S2SUSPEND', b'ULSUSPEND', b'LINHIB0001')


class LinuxFsRefusal(ValueError):
    """A user-facing reason. Still a ValueError for every read-only caller."""
    def __init__(self, reason, message=None):
        if reason not in REFUSALS:
            raise ValueError('Unknown Linux file system refusal')
        super().__init__(message or reason)
        self.reason = reason


def valid_target(target_bytes):
    return type(target_bytes) is int and MIB <= target_bytes <= MAX_BYTES and not target_bytes % MIB


def _power_of_two(value, low, high):
    return type(value) is int and low <= value <= high and not value & (value - 1)


def volume_bytes(fs, target, unit, *, sector=None):
    """The volume a MiB-aligned partition of `target` bytes will hold.

    ntfs ((T-sector)//cluster)*cluster+sector; ext4 (T//group)*group with
    group = blocks per group x block size (resize2fs drops a short last
    group, so only whole groups are ever asked for); btrfs
    (T//sectorsize)*sectorsize. `unit` is the facts' clusterBytes.
    """
    if not valid_target(target):
        raise ValueError('Invalid shrink target')
    if fs == 'ext4':
        if type(unit) is not int or not 8 * 1024 <= unit <= EXT4_MAX_GROUP or unit % 1024:
            raise ValueError('Invalid ext4 block group size')
        return (target // unit) * unit
    if not _power_of_two(unit, 512, 65536):
        raise ValueError('Invalid shrink unit')
    if fs == 'ntfs':
        if sector not in (512, 4096) or unit < sector:
            raise ValueError('NTFS rounding needs its sector size')
        return ((target - sector) // unit) * unit + sector
    if fs == 'btrfs' and unit >= 4096:
        return (target // unit) * unit
    raise ValueError('Unsupported file system rounding')


def suspend_signature(path_or_fd):
    """True when a swap area carries a hibernation image signature.

    The swap header ends each page size: the signature sits at pagesize - 10
    (4 KiB and 64 KiB pages). 'SWAPSPACE2' is an ordinary swap area.
    """
    if type(path_or_fd) is int:
        fd, owned = path_or_fd, False
    else:
        fd, owned = os.open(path_or_fd, os.O_RDONLY | os.O_CLOEXEC | os.O_NOFOLLOW), True
    try:
        raw = os.pread(fd, 65536, 0)
    finally:
        if owned:
            os.close(fd)
    if len(raw) < 4096:
        raise ValueError('Swap header unreadable')
    for page in (4096, 65536):
        if len(raw) >= page and raw[page - 10:page].startswith(SUSPEND_SIGNATURES):
            return True
    return False


def inherited_fds(fd):
    """The source descriptor plus the helper's installation lease, if any."""
    inherited = [fd]
    lease = os.environ.get('RO_INSTALLER_LEASE_FD')
    if lease is not None:
        if not re.fullmatch('[0-9]{1,6}', lease):
            raise ValueError('Invalid inspection lease')
        lease_fd = int(lease)
        if lease_fd < 3 or lease_fd == fd or not stat.S_ISREG(os.fstat(lease_fd).st_mode):
            raise ValueError('Invalid inspection lease descriptor')
        inherited.append(lease_fd)
    return tuple(sorted(set(inherited)))


def node(fd):
    return f'/proc/self/fd/{fd}'


class ToolTimeout(ValueError):
    """A bounded read-only tool ran out of time and was killed."""


def run_tool(argv, fd, *, timeout, limit=65536, tail=None):
    """Bounded read-only tool. Returns (status, stdout). Never the write.

    `tail`, when a bytearray, receives the last 2 KiB of stdout+stderr for
    the log, also when the tool times out or overflows."""
    process = subprocess.Popen(argv, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        close_fds=True, pass_fds=inherited_fds(fd), env=dict(TOOL_ENV))
    streams = [process.stdout, process.stderr]; output = bytearray(); total = 0
    deadline = time.monotonic() + timeout
    try:
        while streams:
            remaining = deadline - time.monotonic()
            ready = select.select(streams, [], [], max(0, remaining))[0]
            if remaining <= 0 or not ready:
                raise ToolTimeout('Linux file system inspection deadline')
            for stream in ready:
                chunk = os.read(stream.fileno(), 4096); total += len(chunk)
                if tail is not None:
                    tail.extend(chunk); del tail[:-2048]
                if total > limit:
                    raise ValueError('Linux file system inspection output limit')
                if not chunk: streams.remove(stream)
                elif stream is process.stdout: output.extend(chunk)
        return process.wait(timeout=max(0.01, deadline - time.monotonic())), bytes(output)
    finally:
        if process.poll() is None: process.kill()
        process.wait(); process.stdout.close(); process.stderr.close()


def _ignore_session_signals():
    # Runs in the write child before exec; ignored dispositions survive exec.
    for number in (signal.SIGPIPE, signal.SIGHUP, signal.SIGINT, signal.SIGTERM):
        signal.signal(number, signal.SIG_IGN)


def run_write(argv, fd, *, log_fd):
    """A step that may write: no timeout, no kill, own session, HUP/INT/TERM/
    PIPE ignored, output to log_fd (stderr). Returns the exit status.
    A launch failure raises OSError: nothing ran."""
    process = subprocess.Popen(argv, stdin=subprocess.DEVNULL, stdout=log_fd, stderr=log_fd, close_fds=True,
        pass_fds=inherited_fds(fd), env=dict(TOOL_ENV), start_new_session=True, restore_signals=False,
        preexec_fn=_ignore_session_signals)
    return process.wait()


def log(log_fd, text):
    try:
        os.write(log_fd, f'ro-installer-linuxfs: {text}\n'.encode())
    except OSError:
        pass


def _signature(fd, fs):
    status, raw = run_tool((BLKID, '-p', '-o', 'export', '--', node(fd)), fd, timeout=2, limit=4096)
    if status != 0:
        raise ValueError('Ambiguous or missing file system signature')
    fields = {}
    for row in raw.decode('utf-8', errors='strict').splitlines():
        key, sep, value = row.partition('=')
        if not sep or not re.fullmatch('[A-Z_0-9]+', key) or key in fields:
            raise ValueError('Ambiguous file system signature')
        fields[key] = value
    if fields.get('TYPE') != fs or fields.get('USAGE') != 'filesystem':
        raise ValueError('Unambiguous file system signature required')


def _fields(text, names, pattern):
    result = {}
    for name in names:
        rows = re.findall(pattern(re.escape(name)), text, re.M)
        if len(rows) > 1:
            raise ValueError('Ambiguous file system field')
        if rows:
            result[name] = rows[0].strip()
    return result


def _int(value, base=10):
    if not isinstance(value, str) or not re.fullmatch('[0-9]{1,20}' if base == 10 else '0x[0-9a-fA-F]{1,16}', value):
        raise ValueError('Invalid file system number')
    return int(value, base)


def _state(size, volume, unit, threshold=None):
    """'resumable' when the volume is at least `threshold` (default one `unit`)
    short of its partition, else 'clean'. The volume is a whole number of units."""
    if not 0 < volume <= size or volume % unit:
        raise ValueError('File system extent does not fit its partition')
    return 'resumable' if size - volume >= (unit if threshold is None else threshold) else 'clean'


def check_timeout(base, volume_bytes):
    """Bound of one read-only check: `base` seconds plus CHECK_SECONDS_PER_GIB
    per started GiB of `volume_bytes`, at most CHECK_TIMEOUT_CAP."""
    if type(volume_bytes) is not int or not 0 <= volume_bytes <= MAX_BYTES:
        raise ValueError('Invalid file system size')
    return min(CHECK_TIMEOUT_CAP, base + CHECK_SECONDS_PER_GIB * -(-volume_bytes // GIB))


def facts_fingerprint(fs, evidence, result):
    return hashlib.sha256(b'ro-linuxfs-shrink-facts-v1\0' + fs.encode() + b'\0'
                          + struct.pack('<Q', len(evidence)) + evidence
                          + json.dumps(result, sort_keys=True).encode()).hexdigest()


# ---------------------------------------------------------------- ext4

EXT4_FIELDS = ('Filesystem magic number', 'Filesystem revision #', 'Filesystem features', 'Filesystem state',
               'Block count', 'Block size', 'Blocks per group', 'FS Error count', 'Journal start', 'Journal device', 'Journal UUID')


def ext4_superblock(fd):
    raw = os.pread(fd, 1024, 1024)
    if len(raw) != 1024 or struct.unpack_from('<H', raw, 56)[0] != 0xEF53:
        raise ValueError('ext4 super block required')
    return raw


def ext4_header(fd):
    """dumpe2fs -h, read only. Dirty states refuse; the journal is never replayed."""
    status, raw = run_tool((DUMPE2FS, '-h', node(fd)), fd, timeout=FACTS_TIMEOUT)
    if status != 0 or b'\0' in raw:
        raise ValueError('ext4 header unreadable')
    fields = _fields(raw.decode('utf-8', errors='strict'), EXT4_FIELDS, lambda name: r'^' + name + r':[ \t]*([^\n]*)$')
    for name in EXT4_FIELDS[:7]:
        if name not in fields:
            raise ValueError('ext4 header incomplete')
    features = set(fields['Filesystem features'].split())
    if (fields['Filesystem magic number'] != '0xEF53' or not fields['Filesystem revision #'].startswith('1 ')
            or features & EXT4_UNSUPPORTED_FEATURES or 'Journal device' in fields or 'Journal UUID' in fields):
        raise ValueError('Unsupported ext4 layout')
    block = _int(fields['Block size']); count = _int(fields['Block count']); per_group = _int(fields['Blocks per group'])
    if (not _power_of_two(block, 1024, 65536) or not 0 < count <= MAX_BYTES // block
            or not 8 <= per_group <= 8 * block or per_group % 8):
        raise ValueError('Unsupported ext4 geometry')
    if (features & EXT4_DIRTY_FEATURES or fields['Filesystem state'] != 'clean'
            or fields.get('FS Error count', '0') != '0' or fields.get('Journal start', '0') != '0'):
        raise LinuxFsRefusal('dirty', 'ext4 needs its own system to finish recovery')
    return {'blockBytes': block, 'groupBytes': block * per_group, 'volumeBytes': block * count}


def _ext4_facts(fd, size):
    before = ext4_superblock(fd)
    _signature(fd, 'ext4')
    header = ext4_header(fd)
    block, volume = header['blockBytes'], header['volumeBytes']
    # Resumable only when at least one whole block group short: mke2fs drops a
    # short last group and our own shrink leaves T - (T//group)*group beyond
    # the volume, so any smaller gap is an ordinary clean volume.
    state = _state(size, volume, block, header['groupBytes'])
    status, raw = run_tool((RESIZE2FS, '-P', node(fd)), fd, timeout=FACTS_TIMEOUT)
    rows = re.findall(r'^Estimated minimum size of the filesystem: ([0-9]{1,20})$', raw.decode('utf-8', errors='strict'), re.M)
    if status != 0 or len(rows) != 1 or not 0 < int(rows[0]) <= MAX_BYTES // block:
        raise ValueError('ext4 minimum unavailable')
    if ext4_superblock(fd) != before or ext4_header(fd) != header:
        raise ValueError('ext4 changed during inspection')
    # The rounding unit is one whole block group (see volume_bytes).
    result = {'fileSystem': 'ext4', 'deviceBytes': size, 'volumeBytes': volume, 'clusterBytes': header['groupBytes'],
              'minimumBytes': int(rows[0]) * block, 'state': state}
    return {**result, 'inspectionFingerprint': facts_fingerprint('ext4', before, result)}, before


def read_only_check(label, argv, fd, timeout):
    """('clean' | 'unclean' | 'timeout' | 'error', log detail) of one bounded
    read-only consistency check. Only 'unclean' is evidence of damage."""
    tail = bytearray()
    try:
        status, _ = run_tool(argv, fd, timeout=timeout, limit=1024**2, tail=tail)
    except ToolTimeout:
        return 'timeout', f'{label} timeout after {timeout} s'
    except ValueError:
        return 'unclean', f'{label} output over the limit'
    except OSError as error:
        return 'error', f'{label} could not run: {error.strerror}'
    if status == 0:
        return 'clean', ''
    text = tail.decode('utf-8', errors='replace').strip().replace('\n', ' | ')
    return 'unclean', f'{label} exit {status}: {text}'


def ext4_clean(fd, timeout):
    """`e2fsck -fn`: opens read only, answers no, never replays the journal."""
    return read_only_check('e2fsck -fn', (E2FSCK, '-fn', node(fd)), fd, timeout)


def _ext4_shrink(fd, facts, evidence, volume, log_fd):
    if volume < facts['minimumBytes']:
        raise LinuxFsRefusal('trial_failed', 'Target below the ext4 minimum')
    verdict, detail = ext4_clean(fd, check_timeout(TRIAL_TIMEOUT, facts['volumeBytes']))
    if verdict != 'clean':
        log(log_fd, f'trial: {detail}; nothing written')
        raise LinuxFsRefusal('trial_failed', 'Read-only ext4 check was not clean')
    if ext4_superblock(fd) != evidence:
        raise LinuxFsRefusal('changed')
    try:
        # resize2fs demands a fresh forced check; -p fixes only what is safe
        # without questions and stops otherwise. Exit 0/1 only.
        preen = run_write((E2FSCK, '-f', '-p', node(fd)), fd, log_fd=log_fd)
    except OSError:
        raise LinuxFsRefusal('trial_failed') from None
    if preen not in (0, 1):
        log(log_fd, f'e2fsck -f -p exit {preen}; resize2fs not run')
        raise LinuxFsRefusal('trial_failed')
    try:
        status = run_write((RESIZE2FS, node(fd), f'{volume // 512}s'), fd, log_fd=log_fd)
    except OSError:
        raise LinuxFsRefusal('resize_failed') from None
    if status != 0:
        log(log_fd, f'resize2fs exit {status}')
        raise LinuxFsRefusal('resize_failed')
    try:
        header = ext4_header(fd)
    except (ValueError, OSError, UnicodeError) as error:
        log(log_fd, f'post-check: ext4 header after resize unreadable or dirty ({error})')
        raise LinuxFsRefusal('resize_failed') from None
    if header['volumeBytes'] != volume or header['groupBytes'] != facts['clusterBytes']:
        log(log_fd, f'post-check: extent mismatch, volumeBytes {header["volumeBytes"]} != target {volume}')
        raise LinuxFsRefusal('resize_failed')
    verdict, detail = ext4_clean(fd, check_timeout(CHECK_TIMEOUT, facts['volumeBytes']))
    if verdict != 'clean':
        log(log_fd, f'post-check: resized ext4 not verified clean: {detail}')
        raise LinuxFsRefusal('resize_failed')


# ---------------------------------------------------------------- Btrfs

BTRFS_FIELDS = ('csum', 'bytenr', 'flags', 'magic', 'fsid', 'generation', 'log_root', 'total_bytes', 'bytes_used',
                'sectorsize', 'num_devices', 'incompat_flags', 'dev_item.fsid', 'dev_item.total_bytes', 'dev_item.devid')


def btrfs_superblock(fd):
    raw = os.pread(fd, 4096, 65536)
    if len(raw) != 4096 or raw[64:72] != b'_BHRfS_M':
        raise ValueError('Btrfs super block required')
    return raw


def btrfs_super(fd):
    """dump-super of the primary super block, read only, no mount, no root."""
    status, raw = run_tool((BTRFS, 'inspect-internal', 'dump-super', node(fd)), fd, timeout=FACTS_TIMEOUT)
    if status != 0 or b'\0' in raw:
        raise ValueError('Btrfs super block unreadable')
    fields = _fields(raw.decode('utf-8', errors='strict'), BTRFS_FIELDS, lambda name: r'^' + name + r'[ \t]+([^\n]+)$')
    if set(fields) != set(BTRFS_FIELDS):
        raise ValueError('Btrfs super block incomplete')
    if (not re.fullmatch(r'0x[0-9a-fA-F]+ \[match\]', fields['csum']) or fields['magic'] != '_BHRfS_M [match]'
            or fields['bytenr'] != '65536' or not fields['dev_item.fsid'].endswith(' [match]')):
        raise ValueError('Btrfs super block does not verify')
    if _int(fields['num_devices']) != 1:
        raise LinuxFsRefusal('multi_device', 'Btrfs spans more than one device')
    if _int(fields['log_root']) != 0:
        raise LinuxFsRefusal('dirty', 'Btrfs has a log tree to replay')
    sector = _int(fields['sectorsize']); total = _int(fields['total_bytes'])
    if (fields['flags'] != '0x1' or _int(fields['incompat_flags'], 16) & BTRFS_UNSUPPORTED_INCOMPAT
            or _int(fields['dev_item.devid']) != 1 or not _power_of_two(sector, 4096, 65536)
            or _int(fields['dev_item.total_bytes']) != total or not 0 < total <= MAX_BYTES):
        raise ValueError('Unsupported Btrfs layout')
    return {'sectorBytes': sector, 'volumeBytes': total, 'fsid': fields['fsid'],
            'generation': _int(fields['generation']), 'bytesUsed': _int(fields['bytes_used']),
            'devid': _int(fields['dev_item.devid'])}


def parse_min_dev_size(raw):
    rows = re.findall(r'^([0-9]{1,20}) bytes \([^)\n]*\)$', raw.decode('utf-8', errors='strict'), re.M)
    if len(rows) != 1 or not 0 < int(rows[0]) <= MAX_BYTES:
        raise ValueError('Btrfs minimum unavailable')
    return int(rows[0])


def replace_idle(raw):
    text = raw.decode('utf-8', errors='strict').strip()
    if text == 'Never started' or re.fullmatch(r'Started on [^\n]*, (finished|canceled) on [^\n]*', text):
        return
    raise LinuxFsRefusal('busy_fs', 'Btrfs device replace is pending')


def require_private_namespace():
    """Mounts only in a private mount namespace nobody else can see."""
    if os.geteuid() != 0 or os.readlink('/proc/self/ns/mnt') == os.readlink('/proc/1/ns/mnt'):
        raise ValueError('Private mount namespace required')
    with open('/proc/self/mountinfo') as info:
        if any('shared:' in line.split(' - ')[0] for line in info):
            raise ValueError('Mount propagation is not private')


def private_namespace():
    os.unshare(os.CLONE_NEWNS)
    libc = ctypes.CDLL(None, use_errno=True)
    if libc.mount(None, b'/', None, 16384 | 262144, None) != 0:  # MS_REC | MS_PRIVATE
        raise OSError(ctypes.get_errno(), 'private propagation failed')
    require_private_namespace()


def mount_rows(target):
    with open('/proc/self/mountinfo') as info:
        return [line.split() for line in info if len(line.split()) > 4 and line.split()[4] == target]


def mount_source_is(target, fd):
    rows = mount_rows(target)
    if len(rows) != 1 or '-' not in rows[0]:
        return False
    source = rows[0][rows[0].index('-') + 2]
    info = os.stat(source) if source.startswith('/dev/') else None
    return info is not None and stat.S_ISBLK(info.st_mode) and info.st_rdev == os.fstat(fd).st_rdev


def device_mounts(mountinfo, rdev):
    """How many rows of a mountinfo file have this block device as source."""
    count = 0
    with open(mountinfo) as info:
        for line in info:
            _, sep, tail = line.partition(' - ')
            fields = tail.split()
            if not sep or len(fields) < 2 or not fields[1].startswith('/dev/'):
                continue
            try:
                found = os.stat(fields[1])
            except OSError:
                continue
            if stat.S_ISBLK(found.st_mode) and found.st_rdev == rdev:
                count += 1
    return count


def require_unclaimed(device, fd):
    """Immediately before our mount: nobody (init namespace or ours) has the
    device mounted and nothing holds it exclusively."""
    rdev = os.fstat(fd).st_rdev
    if device_mounts('/proc/1/mountinfo', rdev) or device_mounts('/proc/self/mountinfo', rdev):
        raise ValueError('Device is mounted elsewhere')
    try:
        os.close(os.open(device, os.O_RDONLY | os.O_CLOEXEC | os.O_NOFOLLOW | os.O_EXCL))
    except OSError:
        raise ValueError('Device is claimed elsewhere') from None


def require_only_ours(fd):
    """Immediately after our mount: exactly our private mount, none outside."""
    rdev = os.fstat(fd).st_rdev
    if device_mounts('/proc/1/mountinfo', rdev) or device_mounts('/proc/self/mountinfo', rdev) != 1:
        raise ValueError('Device is mounted elsewhere')


def mount_base():
    os.makedirs(MOUNT_BASE, mode=0o700, exist_ok=True)
    info = os.lstat(MOUNT_BASE)
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != 0 or info.st_mode & 0o077:
        raise ValueError('Unsafe mount directory')
    return MOUNT_BASE


def require_block(device, fd):
    if not stat.S_ISBLK(os.fstat(fd).st_mode) or not stat.S_ISBLK(os.stat(device).st_mode):
        raise ValueError('Block device required to mount')


@contextlib.contextmanager
def mounted(device, fd, options, *, log_fd=None, fs='btrfs'):
    """Mount the inspected block device in this private namespace.

    The read-only mount is bounded; the writable one (log_fd given) is not,
    like every step that may write. Whatever happened, a mount that exists
    is released before returning; an unmount failure raises.
    """
    require_private_namespace()
    require_block(device, fd)
    if fs not in ('btrfs', 'xfs'):
        raise ValueError('Unsupported mount')
    target = tempfile.mkdtemp(prefix=fs + '-', dir=mount_base())
    argv = (MOUNT, '-t', fs, '-o', options, '--', device, target)
    try:
        require_unclaimed(device, fd)
        try:
            code = run_write(argv, fd, log_fd=log_fd) if log_fd is not None else run_tool(argv, fd, timeout=MOUNT_TIMEOUT)[0]
        except ValueError:
            code = None
        if code != 0:
            raise ValueError('Mount failed')
        if not mount_source_is(target, fd):
            raise ValueError('Mounted source is not the inspected device')
        require_only_ours(fd)
        yield target
    finally:
        if mount_rows(target):  # also after a timed-out or failed mount
            status = (run_write((UMOUNT, target), fd, log_fd=log_fd) if log_fd is not None
                      else run_tool((UMOUNT, target), fd, timeout=MOUNT_TIMEOUT)[0])
            if status != 0 or mount_rows(target):
                if log_fd is not None:
                    log(log_fd, 'unmount failed; the private namespace drops it on exit')
                raise ValueError('Unmount failed')
        try:
            os.rmdir(target)
        except OSError:
            pass


def btrfs_busy(target, fd):
    status, _ = run_tool((BTRFS, 'balance', 'status', target), fd, timeout=FACTS_TIMEOUT)
    if status == 1:
        raise LinuxFsRefusal('busy_fs', 'Btrfs balance is running or paused')
    if status != 0:
        raise ValueError('Btrfs balance status unavailable')
    status, raw = run_tool((BTRFS, 'replace', 'status', '-1', target), fd, timeout=FACTS_TIMEOUT)
    if status != 0:
        raise ValueError('Btrfs replace status unavailable')
    replace_idle(raw)


def btrfs_mounted_facts(fd, device):
    """Read-only mount (log never replayed): no balance or replace pending,
    and the minimum device size. Root and a block device only."""
    with mounted(device, fd, RO_MOUNT) as target:
        btrfs_busy(target, fd)
        status, raw = run_tool((BTRFS, 'inspect-internal', 'min-dev-size', '--id', '1', target), fd, timeout=FACTS_TIMEOUT)
        if status != 0:
            raise ValueError('Btrfs minimum unavailable')
        return parse_min_dev_size(raw)


def _btrfs_facts(fd, device, size):
    before = btrfs_superblock(fd)
    _signature(fd, 'btrfs')
    header = btrfs_super(fd)
    unit, volume = header['sectorBytes'], header['volumeBytes']
    state = _state(size, volume, unit)
    minimum = btrfs_mounted_facts(fd, device)
    if type(minimum) is not int or not 0 < minimum <= MAX_BYTES:
        raise ValueError('Btrfs minimum unavailable')
    if btrfs_superblock(fd) != before or btrfs_super(fd) != header:
        raise ValueError('Btrfs changed during inspection')
    result = {'fileSystem': 'btrfs', 'deviceBytes': size, 'volumeBytes': volume, 'clusterBytes': unit,
              'minimumBytes': minimum, 'state': state}
    return {**result, 'inspectionFingerprint': facts_fingerprint('btrfs', before, result)}, before


def btrfs_clean(fd, timeout):
    return read_only_check('btrfs check --readonly', (BTRFS, 'check', '--readonly', node(fd)), fd, timeout)


def _btrfs_shrink(fd, device, facts, evidence, volume, log_fd):
    # No read-only trial exists for a Btrfs resize: demand headroom instead.
    if volume < facts['minimumBytes'] + GIB:
        raise LinuxFsRefusal('trial_failed', 'Not enough Btrfs headroom')
    if btrfs_superblock(fd) != evidence:
        raise LinuxFsRefusal('changed')
    status = None
    try:
        with mounted(device, fd, RW_MOUNT, log_fd=log_fd) as target:
            btrfs_busy(target, fd)
            require_only_ours(fd)
            status = run_write((BTRFS, 'filesystem', 'resize', f'1:{volume}', target), fd, log_fd=log_fd)
            if status == 0 and run_write((BTRFS, 'filesystem', 'sync', target), fd, log_fd=log_fd) != 0:
                status = -1
    except LinuxFsRefusal:
        raise  # busy_fs, found before the resize ran
    except (ValueError, OSError) as error:
        if status is None:
            log(log_fd, f'no resize: {error}')
            raise LinuxFsRefusal('trial_failed') from None  # the resize never ran
        log(log_fd, f'btrfs resize exit {status}; sync or unmount failed')
        raise LinuxFsRefusal('resize_failed') from None
    if status != 0:
        try:
            log(log_fd, f'btrfs resize exit {status}; volumeBytes {btrfs_super(fd)["volumeBytes"]}')
        except (ValueError, OSError, UnicodeError):
            log(log_fd, f'btrfs resize exit {status}; volume unreadable')
        raise LinuxFsRefusal('resize_failed')
    try:
        after = btrfs_super(fd)['volumeBytes']
    except (ValueError, OSError, UnicodeError) as error:
        log(log_fd, f'post-check: Btrfs super block after resize unreadable or dirty ({error})')
        raise LinuxFsRefusal('resize_failed') from None
    if after != volume:
        log(log_fd, f'post-check: extent mismatch, volumeBytes {after} != target {volume}')
        raise LinuxFsRefusal('resize_failed')
    verdict, detail = btrfs_clean(fd, check_timeout(CHECK_TIMEOUT, facts['volumeBytes']))
    if verdict != 'clean':
        log(log_fd, f'post-check: resized Btrfs not verified clean: {detail}')
        raise LinuxFsRefusal('resize_failed')


# ---------------------------------------------------------------- shared

def open_device(device):
    fd = os.open(device, os.O_RDONLY | os.O_CLOEXEC | os.O_NOFOLLOW)
    try:
        info = os.fstat(fd)
        if stat.S_ISBLK(info.st_mode):
            # Mounted or claimed elsewhere: not ours to inspect. Probe only.
            try:
                os.close(os.open(device, os.O_RDONLY | os.O_CLOEXEC | os.O_NOFOLLOW | os.O_EXCL))
            except OSError:
                raise ValueError('Device is in use') from None
            size = struct.unpack('=Q', fcntl.ioctl(fd, BLKGETSIZE64, bytes(8)))[0]
        elif stat.S_ISREG(info.st_mode):
            size = info.st_size
        else:
            raise ValueError('Block device or image required')
        return fd, size
    except BaseException:
        os.close(fd)
        raise


def _facts(fs, fd, device, size):
    try:
        if fs == 'ext4':
            return _ext4_facts(fd, size)
        return _btrfs_facts(fd, device, size)
    except LinuxFsRefusal:
        raise
    except (ValueError, OSError, UnicodeError, TypeError, KeyError, struct.error):
        raise LinuxFsRefusal('unreadable') from None


def _check_request(fs, size):
    if fs not in FILE_SYSTEMS:
        raise ValueError('Unsupported file system')
    if type(size) is not int or not MIB <= size <= MAX_BYTES:
        raise ValueError('Unsupported partition size')


def shrink_facts(fs, device, size):
    """Read-only shrink eligibility of one ext4 / Btrfs partition.

    state 'clean': the volume fills its partition (less than one unit short;
    for ext4 less than one block group, the rounding unit).
    state 'resumable': a finished earlier resize left the volume at least one
    unit (ext4: one block group) short of the partition. Raises LinuxFsRefusal('dirty' | 'unreadable'
    | 'multi_device' | 'busy_fs'); never replays a journal or a log.
    """
    _check_request(fs, size)
    fd, actual = open_device(device)
    try:
        if actual != size:
            raise ValueError('Partition size mismatch')
        return _facts(fs, fd, device, size)[0]
    finally:
        os.close(fd)


def shrink(fs, device, target_bytes, expected_fingerprint, *, log_fd=2):
    """Shrink the file system on `device` so it fits `target_bytes`.

    Facts are re-read and must carry expected_fingerprint. A resumable volume
    of exactly the planned size is re-checked read only and reported as
    {'resized': False}. Otherwise: bounded read-only trial, the never-killed
    write, the post-check. Returns {'resized', 'volumeBytes'}.
    """
    if fs not in FILE_SYSTEMS:
        raise ValueError('Unsupported file system')
    if not isinstance(expected_fingerprint, str) or not re.fullmatch('[0-9a-f]{64}', expected_fingerprint):
        raise ValueError('Invalid fingerprint')
    if not valid_target(target_bytes):
        raise ValueError('Invalid shrink target')
    fd, size = open_device(device)
    try:
        _check_request(fs, size)
        if target_bytes >= size:
            raise ValueError('Target does not shrink the partition')
        facts, evidence = _facts(fs, fd, device, size)
        if not hmac.compare_digest(facts['inspectionFingerprint'], expected_fingerprint):
            raise LinuxFsRefusal('changed')
        volume = volume_bytes(fs, target_bytes, facts['clusterBytes'])
        if facts['state'] == 'resumable':
            if volume != facts['volumeBytes']:
                raise LinuxFsRefusal('changed')
            # Only a finished write is resumed; a cut one never reads clean.
            # A check that could not finish proves nothing: unreadable.
            verdict, detail = (ext4_clean if fs == 'ext4' else btrfs_clean)(fd, check_timeout(CHECK_TIMEOUT, facts['volumeBytes']))
            if verdict != 'clean':
                log(log_fd, f'resume check: {detail}')
                raise LinuxFsRefusal('dirty' if verdict == 'unclean' else 'unreadable')
            return {'resized': False, 'volumeBytes': facts['volumeBytes']}
        if volume >= facts['volumeBytes']:
            raise ValueError('Target does not shrink the volume')
        if fs == 'ext4':
            _ext4_shrink(fd, facts, evidence, volume, log_fd)
        else:
            _btrfs_shrink(fd, device, facts, evidence, volume, log_fd)
        return {'resized': True, 'volumeBytes': volume}
    finally:
        os.close(fd)


# ---------------------------------------------------------------- grow (manual v2)

def xfs_superblock(fd):
    """(raw primary super block, volume bytes): magic, block size and data blocks, read only."""
    raw = os.pread(fd, 512, 0)
    if len(raw) != 512 or raw[:4] != b'XFSB':
        raise ValueError('XFS super block required')
    block, blocks = struct.unpack_from('>I', raw, 4)[0], struct.unpack_from('>Q', raw, 8)[0]
    if not _power_of_two(block, 512, 65536) or not 0 < blocks <= MAX_BYTES // block:
        raise ValueError('Unsupported XFS geometry')
    return raw, block * blocks


def xfs_clean(fd, timeout):
    """`xfs_repair -n`: no modify mode; a log that needs replay or any damage is not clean."""
    return read_only_check('xfs_repair -n', (XFS_REPAIR, '-n', node(fd)), fd, timeout)


def _grown(fs, before, after, size, log_fd):
    if not before < after <= size:
        log(log_fd, f'post-check: {fs} volumeBytes {after} did not grow from {before} within {size}')
        raise LinuxFsRefusal('resize_failed')


def _ext4_grow(fd, facts, evidence, size, log_fd):
    verdict, detail = ext4_clean(fd, check_timeout(TRIAL_TIMEOUT, facts['volumeBytes']))
    if verdict != 'clean':
        log(log_fd, f'trial: {detail}; nothing written')
        raise LinuxFsRefusal('trial_failed', 'Read-only ext4 check was not clean')
    if ext4_superblock(fd) != evidence:
        raise LinuxFsRefusal('changed')
    try:
        preen = run_write((E2FSCK, '-f', '-p', node(fd)), fd, log_fd=log_fd)
    except OSError:
        raise LinuxFsRefusal('trial_failed') from None
    if preen not in (0, 1):
        log(log_fd, f'e2fsck -f -p exit {preen}; resize2fs not run')
        raise LinuxFsRefusal('trial_failed')
    try:
        status = run_write((RESIZE2FS, node(fd)), fd, log_fd=log_fd)  # no size: the whole (grown) partition
    except OSError:
        raise LinuxFsRefusal('resize_failed') from None
    if status != 0:
        log(log_fd, f'resize2fs exit {status}')
        raise LinuxFsRefusal('resize_failed')
    try:
        header = ext4_header(fd)
    except (ValueError, OSError, UnicodeError) as error:
        log(log_fd, f'post-check: ext4 header after resize unreadable or dirty ({error})')
        raise LinuxFsRefusal('resize_failed') from None
    _grown('ext4', facts['volumeBytes'], header['volumeBytes'], size, log_fd)
    verdict, detail = ext4_clean(fd, check_timeout(CHECK_TIMEOUT, header['volumeBytes']))
    if verdict != 'clean':
        log(log_fd, f'post-check: grown ext4 not verified clean: {detail}')
        raise LinuxFsRefusal('resize_failed')
    return header['volumeBytes']


def _mounted_grow(fs, fd, device, options, argv, log_fd):
    """The never-killed grow of a mounted file system in this private namespace: the exit status, or
    trial_failed when the tool never ran, resize_failed when sync or the unmount failed after it."""
    status = None
    try:
        with mounted(device, fd, options, log_fd=log_fd, fs=fs) as target:
            if fs == 'btrfs':
                btrfs_busy(target, fd)
            require_only_ours(fd)
            status = run_write((*argv, target), fd, log_fd=log_fd)
            if status == 0 and fs == 'btrfs' and run_write((BTRFS, 'filesystem', 'sync', target), fd, log_fd=log_fd) != 0:
                status = -1
    except LinuxFsRefusal:
        raise  # busy_fs, found before the grow ran
    except (ValueError, OSError) as error:
        if status is None:
            log(log_fd, f'no grow: {error}')
            raise LinuxFsRefusal('trial_failed') from None
        log(log_fd, f'{fs} grow exit {status}; sync or unmount failed')
        raise LinuxFsRefusal('resize_failed') from None
    if status != 0:
        log(log_fd, f'{fs} grow exit {status}')
        raise LinuxFsRefusal('resize_failed')


def _btrfs_grow(fd, device, facts, evidence, size, log_fd):
    if btrfs_superblock(fd) != evidence:
        raise LinuxFsRefusal('changed')
    try:
        # The device id this super block names (btrfs_super accepts only 1 today; never assumed here).
        devid = btrfs_super(fd)['devid']
    except (ValueError, OSError, UnicodeError):
        raise LinuxFsRefusal('unreadable') from None
    _mounted_grow('btrfs', fd, device, RW_MOUNT, (BTRFS, 'filesystem', 'resize', f'{devid}:max'), log_fd)
    try:
        after = btrfs_super(fd)['volumeBytes']
    except (ValueError, OSError, UnicodeError) as error:
        log(log_fd, f'post-check: Btrfs super block after grow unreadable or dirty ({error})')
        raise LinuxFsRefusal('resize_failed') from None
    _grown('btrfs', facts['volumeBytes'], after, size, log_fd)
    verdict, detail = btrfs_clean(fd, check_timeout(CHECK_TIMEOUT, after))
    if verdict != 'clean':
        log(log_fd, f'post-check: grown Btrfs not verified clean: {detail}')
        raise LinuxFsRefusal('resize_failed')
    return after


def _xfs_grow(fd, device, old_bytes, size, log_fd):
    """XFS has no facts engine: the volume must fit the old extent, carry one unambiguous XFS
    signature and pass `xfs_repair -n` (a dirty log refuses: nothing replays it here)."""
    try:
        evidence, volume = xfs_superblock(fd)
        _signature(fd, 'xfs')
    except (ValueError, OSError, UnicodeError):
        raise LinuxFsRefusal('unreadable') from None
    if volume > old_bytes:
        raise LinuxFsRefusal('changed')
    verdict, detail = xfs_clean(fd, check_timeout(TRIAL_TIMEOUT, volume))
    if verdict != 'clean':
        log(log_fd, f'trial: {detail}; nothing written')
        raise LinuxFsRefusal('dirty' if verdict == 'unclean' else 'trial_failed')
    if xfs_superblock(fd)[0] != evidence:
        raise LinuxFsRefusal('changed')
    _mounted_grow('xfs', fd, device, XFS_RW_MOUNT, (XFS_GROWFS,), log_fd)
    try:
        after = xfs_superblock(fd)[1]
    except (ValueError, OSError) as error:
        log(log_fd, f'post-check: XFS super block after grow unreadable ({error})')
        raise LinuxFsRefusal('resize_failed') from None
    _grown('xfs', volume, after, size, log_fd)
    verdict, detail = xfs_clean(fd, check_timeout(CHECK_TIMEOUT, after))
    if verdict != 'clean':
        log(log_fd, f'post-check: grown XFS not verified clean: {detail}')
        raise LinuxFsRefusal('resize_failed')
    return after


def grow(fs, device, old_bytes, *, log_fd=2):
    """Grow the file system on `device`, whose partition the table already grew from `old_bytes`, to
    fill the partition. ext4/Btrfs: the facts read as if the partition still had its old size must be
    'clean' (the volume fills the old extent; dirty, multi-device, busy refuse); XFS: see _xfs_grow.
    Then a bounded read-only check, the never-killed write and its post-check (the volume grew, fits the
    partition and checks clean). Returns {'resized': True, 'volumeBytes'}. Refusals before the write:
    dirty, unreadable, multi_device, busy_fs, changed, trial_failed; after it: resize_failed."""
    if fs not in GROW_FILE_SYSTEMS:
        raise ValueError('Unsupported file system')
    fd, size = open_device(device)
    try:
        if type(old_bytes) is not int or not MIB <= old_bytes < size <= MAX_BYTES or old_bytes % MIB or size % MIB:
            raise ValueError('Invalid grow extent')
        if fs == 'xfs':
            return {'resized': True, 'volumeBytes': _xfs_grow(fd, device, old_bytes, size, log_fd)}
        facts, evidence = _facts(fs, fd, device, old_bytes)
        if facts['state'] != 'clean':
            raise LinuxFsRefusal('changed')
        grown = (_ext4_grow(fd, facts, evidence, size, log_fd) if fs == 'ext4'
                 else _btrfs_grow(fd, device, facts, evidence, size, log_fd))
        return {'resized': True, 'volumeBytes': grown}
    finally:
        os.close(fd)


def restrict_limit(kind, maximum):
    soft, hard = resource.getrlimit(kind)
    hard = maximum if hard == resource.RLIM_INFINITY else min(hard, maximum)
    soft = hard if soft == resource.RLIM_INFINITY else min(soft, hard)
    resource.setrlimit(kind, (soft, hard))


DEVICE_PATTERN = re.compile('/dev/[A-Za-z0-9_./:-]{1,250}')


def main():
    armed = False
    try:
        if os.geteuid() != 0: return 2
        args = sys.argv[1:]
        if not args or args[0] not in ('--check-dev', '--shrink', '--grow'): return 2
        if (len(args) != {'--check-dev': 3, '--shrink': 5, '--grow': 4}[args[0]]
                or args[1] not in (GROW_FILE_SYSTEMS if args[0] == '--grow' else FILE_SYSTEMS)
                or not DEVICE_PATTERN.fullmatch(args[2]) or '..' in args[2]):
            return 2
        if args[0] == '--grow' and not re.fullmatch('[1-9][0-9]{0,15}', args[3]): return 2
        fs, device = args[1], args[2]
        if args[0] == '--shrink' and (not re.fullmatch('[1-9][0-9]{0,15}', args[3])
                                      or not re.fullmatch('[0-9a-f]{64}', args[4])):
            return 2
        if not stat.S_ISBLK(os.stat(device).st_mode): return 2
        restrict_limit(resource.RLIMIT_CORE, 0)
        private_namespace()
        if args[0] == '--check-dev':
            restrict_limit(resource.RLIMIT_CPU, 120)
            signal.alarm(120)
            armed = True
            def action():
                fd, size = open_device(device)
                os.close(fd)
                return shrink_facts(fs, device, size)
        elif args[0] == '--grow':
            # Like --shrink: no alarm and no caps for the never-killed write.
            old_bytes = int(args[3])
            def action():
                return grow(fs, device, old_bytes)
        else:
            # No alarm and no CPU/memory caps: limits are inherited by the
            # write, which must never be stopped half way.
            target, fingerprint = int(args[3]), args[4]
            def action():
                return shrink(fs, device, target, fingerprint)
        try:
            result = action()
        except LinuxFsRefusal as refusal:
            result = {'refusal': refusal.reason}
        raw = json.dumps(result, separators=(',', ':'))
        if len(raw.encode()) > 1023: return 2
        sys.stdout.write(raw + '\n')
        sys.stdout.flush()
        return 0
    except Exception:
        return 2
    finally:
        if armed: signal.alarm(0)


if __name__ == '__main__':
    sys.exit(main())
