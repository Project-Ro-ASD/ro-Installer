#!/usr/bin/python3 -I
"""Private NTFS shrink engine: read-only facts, the bounded trial and the one
ntfsresize write. The CLI is never installation admission; the helper owns
plans, identity and the partition table."""
import ctypes as c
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
import time

LIBRARY = '/usr/lib64/libntfs-3g.so.89'
NTFSRESIZE = '/usr/bin/ntfsresize'
MAX_BYTES = 8 * 1024**4
MIB = 1024**2
GIB = 1024**3
BLKGETSIZE64 = 0x80081272
BLKSSZGET = 0x1268
RO_FORENSIC = 0x04000001
sys.dont_write_bytecode = True
FILLDIR = c.CFUNCTYPE(c.c_int, c.c_void_p, c.c_void_p, c.c_int, c.c_int, c.c_int64, c.c_uint64, c.c_uint)
REFUSALS = frozenset({'hibernated', 'dirty', 'unreadable', 'changed', 'trial_failed', 'resize_failed'})


class NtfsRefusal(ValueError):
    """A user-facing reason. Still a ValueError for every read-only caller."""
    def __init__(self, reason, message=None):
        if reason not in REFUSALS:
            raise ValueError('Unknown NTFS refusal')
        super().__init__(message or reason)
        self.reason = reason


def boot_sector(fd, size, sector):
    if type(size) is not int or not 1024**2 <= size <= MAX_BYTES or sector not in (512, 4096) or size % sector:
        raise ValueError('Unsupported NTFS geometry')
    raw = os.pread(fd, sector, 0)
    if (len(raw) != sector or raw[3:11] != b'NTFS    ' or raw[510:512] != b'\x55\xaa'
            or struct.unpack_from('<H', raw, 11)[0] != sector):
        raise ValueError('NTFS boot sector required')
    clusters = raw[13]
    total, mft, mirror = struct.unpack_from('<QQQ', raw, 40)
    if (not clusters or clusters & (clusters - 1) or not 512 <= clusters * sector <= 65536
            or (total + 1) * sector != size or not 0 < mft < total // clusters
            or not 0 < mirror < total // clusters or mft == mirror
            or os.pread(fd, sector, size - sector) != raw):
        raise ValueError('Unsupported NTFS extent or backup boot sector')
    return raw, clusters * sector


def resized_boot_sector(fd, original_size, target_bytes, sector, original_boot):
    """Read only: validate the exact decimal-size ntfsresize boot geometry.

    The kernel partition still has its old size until a later GPT transaction.
    This is not initial eligibility, filesystem mutation or write admission.
    """
    if (type(original_size) is not int or type(target_bytes) is not int
            or not 1048576 <= target_bytes < original_size <= MAX_BYTES
            or sector not in (512, 4096) or original_size % sector or target_bytes % 1048576
            or not isinstance(original_boot, bytes) or len(original_boot) != sector
            or original_boot[3:11] != b'NTFS    ' or original_boot[510:512] != b'\x55\xaa'
            or struct.unpack_from('<H', original_boot, 11)[0] != sector):
        raise ValueError('Invalid original NTFS geometry')
    units = original_boot[13]; cluster = units * sector
    old_total, old_mft, old_mirror = struct.unpack_from('<QQQ', original_boot, 40)
    if (not units or units & (units - 1) or not 512 <= cluster <= 65536
            or (old_total + 1) * sector != original_size
            or not 0 < old_mft < old_total // units or not 0 < old_mirror < old_total // units
            or old_mft == old_mirror):
        raise ValueError('Invalid original NTFS extent')
    current = os.pread(fd, sector, 0)
    if len(current) != sector:
        raise ValueError('Short resized NTFS boot sector')
    masked = []
    for raw in (original_boot, current):
        protected = bytearray(raw); protected[40:64] = bytes(24); masked.append(protected)
    if masked[0] != masked[1]:
        raise ValueError('Protected NTFS boot fields changed')
    total, mft, mirror = struct.unpack_from('<QQQ', current, 40)
    clusters = (target_bytes - sector) // cluster
    if (total != clusters * units or not 0 < mft < clusters or not 0 < mirror < clusters
            or mft == mirror or os.pread(fd, sector, target_bytes - sector) != current):
        raise ValueError('Resized NTFS extent or backup mismatch')
    return current, cluster


def resized_volume_information(raw):
    # ntfsresize schedules Windows chkdsk. No other volume flags are admitted.
    if len(raw) != 12 or raw[:8] != bytes(8) or raw[8:10] != b'\x03\x01' or raw[10:12] != b'\x01\x00':
        raise ValueError('Unexpected post-resize NTFS volume state')


def volume_information(raw):
    if len(raw) == 12 and raw[:8] == bytes(8) and raw[8:10] == b'\x03\x01' and raw[10:12] == b'\x01\x00':
        raise NtfsRefusal('dirty', 'NTFS volume is scheduled for a disk check')
    if len(raw) != 12 or raw[:8] != bytes(8) or raw[8:10] != b'\x03\x01' or raw[10:12] != bytes(2):
        raise ValueError('Only clean NTFS 3.1 volume metadata is supported')


def resumable_volume_information(raw):
    # A volume shrunk by our own ntfsresize carries its scheduled-check bit
    # until Windows runs chkdsk; both values are the same resumable state.
    if len(raw) != 12 or raw[:8] != bytes(8) or raw[8:10] != b'\x03\x01' or raw[10:12] not in (bytes(2), b'\x01\x00'):
        raise ValueError('Unexpected resumable NTFS volume state')


def hibernation_header(raw):
    # Like ntfs-3g: any non-zero header page is a hibernated or Fast Startup
    # image (hibr/HIBR/wake/...). A short page is unreadable, not hibernation.
    if len(raw) != 4096:
        raise ValueError('Unknown hibernation header')
    if raw != bytes(4096):
        raise NtfsRefusal('hibernated', 'Active hibernation header')


def restart_header(raw):
    """Version filter after libntfs-3g has validated the restart page."""
    if len(raw) != 32 or raw[:4] != b'RSTR' or struct.unpack_from('<hh', raw, 26) != (1, 1):
        raise ValueError('Unsupported or cached NTFS journal')


class NativeNtfs:
    """Only stable exported ABI functions; no native volume-struct dereferences."""
    def __init__(self):
        if sys.byteorder != 'little' or c.sizeof(c.c_void_p) != 8:
            raise ValueError('Unsupported NTFS library ABI')
        self.lib = c.CDLL(LIBRARY, use_errno=True)
        def bind(name, args, result):
            fn = getattr(self.lib, name); fn.argtypes = args; fn.restype = result
            return fn
        self.mount = bind('ntfs_mount', [c.c_char_p, c.c_ulong], c.c_void_p)
        self.unmount = bind('ntfs_umount', [c.c_void_p, c.c_int], c.c_int)
        self.shown = bind('ntfs_set_shown_files', [c.c_void_p, c.c_int, c.c_int, c.c_int], c.c_int)
        self.inode = bind('ntfs_inode_open', [c.c_void_p, c.c_uint64], c.c_void_p)
        self.close_inode = bind('ntfs_inode_close', [c.c_void_p], c.c_int)
        self.readdir = bind('ntfs_readdir', [c.c_void_p, c.POINTER(c.c_int64), c.c_void_p, FILLDIR], c.c_int)
        self.attribute = bind('ntfs_attr_open', [c.c_void_p, c.c_uint32, c.c_void_p, c.c_uint32], c.c_void_p)
        self.close_attribute = bind('ntfs_attr_close', [c.c_void_p], None)
        self.read_attribute = bind('ntfs_attr_pread', [c.c_void_p, c.c_int64, c.c_int64, c.c_void_p], c.c_int64)
        self.check_log = bind('ntfs_check_logfile', [c.c_void_p, c.POINTER(c.c_void_p)], c.c_int)
        self.clean_log = bind('ntfs_is_logfile_clean', [c.c_void_p, c.c_void_p], c.c_int)
        bind('ntfs_log_set_levels', [c.c_uint32], c.c_uint32)(0)
        bind('ntfs_log_set_handler', [c.c_void_p], None)(c.cast(self.lib.ntfs_log_handler_null, c.c_void_p))
        self.unnamed = c.addressof(c.c_uint16.in_dll(self.lib, 'AT_UNNAMED'))
        libc = c.CDLL(None)
        self.free = libc.free; self.free.argtypes = [c.c_void_p]; self.free.restype = None

    def read(self, inode, kind, count):
        attr = self.attribute(inode, kind, self.unnamed, 0)
        if not attr:
            raise ValueError('NTFS attribute unavailable')
        try:
            buffer = c.create_string_buffer(count)
            if self.read_attribute(attr, 0, count, buffer) != count:
                raise ValueError('NTFS attribute truncated')
            return buffer.raw
        finally:
            self.close_attribute(attr)

    def hibernation(self, volume):
        inode = self.inode(volume, 10)  # $UpCase, not Python/host Unicode rules.
        if not inode:
            raise ValueError('NTFS case mapping unavailable')
        try:
            raw_upcase = self.read(inode, 0x80, 131072)
        finally:
            if self.close_inode(inode) != 0:
                raise ValueError('NTFS case mapping close failed')
        upcase = struct.unpack('<65536H', raw_upcase)
        if any(upcase[upcase[n]] != upcase[n] for n in range(65536)) or any(upcase[n] != n - 32 for n in range(97, 123)) or any(upcase[n] != n for n in range(65, 91)) or upcase[46] != 46:
            raise ValueError('Unsupported NTFS case mapping')
        target = tuple(upcase[n] for n in b'hiberfil.sys')
        root = self.inode(volume, 5)
        if not root:
            raise ValueError('NTFS root directory unavailable')
        matches = set(); count = 0; invalid = False
        @FILLDIR
        def visit(_context, name, length, _name_type, _position, reference, kind):
            nonlocal count, invalid
            try:
                count += 1
                if count > 4096 or not name or not 1 <= length <= 255:
                    invalid = True; return -1
                if length == len(target):
                    units = struct.unpack('<12H', c.string_at(name, 24))
                    if tuple(upcase[n] for n in units) == target:
                        if kind != 8 or reference == 2**64-1 or (reference & (2**48-1)) < 16:
                            invalid = True; return -1
                        matches.add(reference)
                        if len(matches) > 1:
                            invalid = True; return -1
                return 0
            except BaseException:
                invalid = True; return -1  # Never let an exception cross C.
        try:
            position = c.c_int64(0)
            if self.readdir(root, c.byref(position), None, visit) != 0 or invalid:
                raise ValueError('Ambiguous or oversized NTFS root inventory')
        finally:
            if self.close_inode(root) != 0:
                raise ValueError('NTFS root directory close failed')
        mapping = hashlib.sha256(raw_upcase).digest()
        if not matches:
            return mapping + b'absent'
        reference = next(iter(matches))
        inode = self.inode(volume, reference & (2**48-1))
        if not inode:
            raise ValueError('NTFS hibernation metadata unavailable')
        try:
            hibernation_header(self.read(inode, 0x80, 4096))
            return mapping + b'zero-header' + struct.pack('<Q', reference)
        finally:
            if self.close_inode(inode) != 0:
                raise ValueError('NTFS hibernation metadata close failed')

    def metadata(self, fd):
        return self._metadata(fd, volume_information)

    def resized_metadata(self, fd):
        return self._metadata(fd, resized_volume_information)

    def resumable_metadata(self, fd):
        return self._metadata(fd, resumable_volume_information)

    def _metadata(self, fd, check_volume):
        """Refusal priority: hibernated, then dirty, then anything else.

        Fast Startup must always read as hibernated even when its volume flag
        or journal also looks dirty; a dirty flag outranks later failures.
        """
        volume = self.mount(f'/proc/self/fd/{fd}'.encode(), RO_FORENSIC)
        if not volume:
            raise ValueError('Read-only NTFS metadata open failed')
        try:
            # Default directory filters can hide Windows hibernation metadata.
            if self.shown(volume, 1, 1, 0) != 0:
                raise ValueError('Complete NTFS directory visibility unavailable')
            inode = self.inode(volume, 3)  # $Volume / VOLUME_INFORMATION
            if not inode:
                raise ValueError('NTFS volume metadata missing')
            try:
                info = self.read(inode, 0x70, 12)
            finally:
                if self.close_inode(inode) != 0:
                    raise ValueError('NTFS volume metadata close failed')
            deferred = None
            try:
                check_volume(info)
            except NtfsRefusal as refusal:
                deferred = refusal
            try:
                hiber = self.hibernation(volume)
            except NtfsRefusal:
                raise
            except ValueError:
                if deferred: raise deferred from None
                raise
            try:
                journal = self.journal(volume)
            except NtfsRefusal:
                raise
            except ValueError:
                if deferred: raise deferred from None
                raise
            if deferred:
                raise deferred
            return info + hiber + journal
        finally:
            if self.unmount(volume, 0) != 0:
                raise ValueError('Read-only NTFS metadata close failed')

    def journal(self, volume):
        inode = self.inode(volume, 2)  # $LogFile / DATA
        if not inode:
            raise ValueError('NTFS journal missing')
        try:
            attr = self.attribute(inode, 0x80, self.unnamed, 0)
            if not attr:
                raise ValueError('NTFS journal data missing')
            restart = c.c_void_p()
            try:
                if self.check_log(attr, c.byref(restart)) != 1:
                    raise ValueError('NTFS journal is not valid')
                if self.clean_log(attr, restart) != 1:
                    raise NtfsRefusal('dirty', 'NTFS journal is not clean')
                if restart.value:
                    journal = c.string_at(restart, 32)
                    restart_header(journal)
                else:
                    journal = b'empty-validated-journal'
            finally:
                if restart.value:
                    self.free(restart)
                self.close_attribute(attr)
        finally:
            if self.close_inode(inode) != 0:
                raise ValueError('NTFS journal close failed')
        return journal


TOOL_ENV = {'PATH':'/usr/sbin:/usr/bin','LC_ALL':'C'}


def valid_target(target_bytes):
    return type(target_bytes) is int and MIB <= target_bytes <= MAX_BYTES and not target_bytes % MIB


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


def run_tool(kind, fd, *, target_bytes=None):
    """Bounded read-only tools. Never the write: see run_resize."""
    if kind == 'trial' and not valid_target(target_bytes):
        raise ValueError('Invalid read-only NTFS target')
    node = f'/proc/self/fd/{fd}'
    argv = {'signature': ('/usr/sbin/blkid', '-p', '-o', 'export', '--', node),
            'minimum': (NTFSRESIZE, '--info', '--no-action', '-P', node),
            # Post-check and resumable state only: allow the independently
            # verified dirty bit for a read-only allocation scan. Initial
            # eligibility of a full-size volume never uses force.
            'resized-minimum': (NTFSRESIZE, '--info', '--no-action', '--force', '-P', node),
            'trial': (NTFSRESIZE, '--no-action', '-P', '--size', str(target_bytes), node)}[kind]
    inherited = inherited_fds(fd)
    process = subprocess.Popen(argv, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        close_fds=True, pass_fds=inherited, env=dict(TOOL_ENV))
    streams = [process.stdout, process.stderr]; output = bytearray(); total = 0
    limit = 4096 if kind == 'signature' else 65536
    # The trial walks every allocation like the write, without writing.
    deadline = time.monotonic() + {'signature': 2, 'trial': 300}.get(kind, 90)
    try:
        while streams:
            remaining = deadline - time.monotonic()
            ready = select.select(streams, [], [], max(0, remaining))[0]
            if remaining <= 0 or not ready:
                raise ValueError('NTFS inspection deadline')
            for stream in ready:
                chunk = os.read(stream.fileno(), 4096); total += len(chunk)
                if total > limit:
                    raise ValueError('NTFS inspection output limit')
                if not chunk: streams.remove(stream)
                elif stream is process.stdout: output.extend(chunk)
        if process.wait(timeout=max(0.01, deadline-time.monotonic())) != 0:
            raise ValueError('NTFS tool refused inspection')
        return bytes(output)
    finally:
        if process.poll() is None: process.kill()
        process.wait(); process.stdout.close(); process.stderr.close()


def validate_resize_target_test(raw, inspection, target_bytes, sector):
    if len(raw) > 65536 or b'\0' in raw:
        raise ValueError('Invalid NTFS target test output')
    text = raw.decode('utf-8', errors='strict')
    def field(pattern):
        values = re.findall(pattern, text, re.M)
        if len(values) != 1: raise ValueError('Ambiguous NTFS target test')
        return int(values[0])
    device = field(r'^Current device size\s*: ([0-9]+) bytes \([0-9]+ MB\)$')
    volume = field(r'^Current volume size\s*: ([0-9]+) bytes \([0-9]+ MB\)$')
    cluster = field(r'^Cluster size\s*: ([0-9]+) bytes$')
    target = field(r'^New volume size\s*: ([0-9]+) bytes \([0-9]+ MB\)$')
    if (device != inspection['deviceBytes'] or volume != inspection['volumeBytes']
            or cluster != inspection['clusterBytes'] or target != ((target_bytes-sector)//cluster)*cluster+sector
            or len(re.findall(r'^The read-only test run ended successfully\.$', text, re.M)) != 1):
        raise ValueError('NTFS target test does not match preparation')


def _info_fields(raw):
    text = raw.decode('utf-8', errors='strict')
    def field(pattern):
        values = re.findall(pattern, text, re.M)
        if len(values) != 1:
            raise ValueError('Ambiguous NTFS inspection output')
        return int(values[0])
    volume = field(r'^Current volume size\s*: ([0-9]+) bytes \([0-9]+ MB\)$')
    device = field(r'^Current device size\s*: ([0-9]+) bytes \([0-9]+ MB\)$')
    unit = field(r'^Cluster size\s*: ([0-9]+) bytes$')
    minimum = field(r'^You might resize at ([0-9]+) bytes or [0-9]+ MB \(freeing [0-9]+ MB\)\.$')
    return {'deviceBytes':device, 'volumeBytes':volume, 'clusterBytes':unit, 'minimumBytes':minimum}


def parse_minimum(raw, size, sector, cluster, allow_smaller_volume=False):
    """Full-size volumes only, unless the resumable path asks for a volume
    that is smaller than its partition by at least one cluster (and then
    requires exactly that)."""
    result = _info_fields(raw)
    device, volume, unit, minimum = (result[key] for key in ('deviceBytes', 'volumeBytes', 'clusterBytes', 'minimumBytes'))
    if (device != size or unit != cluster or not 0 < minimum <= volume <= size
            or minimum % sector or (volume-sector) % cluster
            or (size-volume >= cluster) != bool(allow_smaller_volume)):
        raise ValueError('NTFS inspection geometry mismatch')
    return {'deviceBytes':device, 'volumeBytes':volume, 'clusterBytes':unit, 'minimumBytes':minimum}


def parse_resized_minimum(raw, device_bytes, target_bytes, sector, cluster):
    result = _info_fields(raw)
    volume = ((target_bytes - sector) // cluster) * cluster + sector
    if (result['deviceBytes'] != device_bytes or result['clusterBytes'] != cluster
            or result['volumeBytes'] != volume or not 0 < result['minimumBytes'] <= volume
            or result['minimumBytes'] % sector):
        raise ValueError('Post-resize allocation geometry mismatch')
    return result


def inspect_resized_fd(fd, original_size, target_bytes, sector, original_boot, *, partition_bytes=None):
    """Inspect either pre-GPT physical extent or the exact refreshed target.

    The caller still binds the partition FD/identity; original boot protection
    always uses the original extent, including after the kernel table refresh.
    """
    current_size = original_size if partition_bytes is None else partition_bytes
    if type(current_size) is not int or current_size not in (original_size, target_bytes):
        raise ValueError('Unexpected post-resize partition extent')
    if fcntl.fcntl(fd, fcntl.F_GETFL) & os.O_ACCMODE != os.O_RDONLY:
        raise ValueError('Read-only post-resize descriptor required')
    before, cluster = resized_boot_sector(fd, original_size, target_bytes, sector, original_boot)
    native = NativeNtfs(); metadata = native.resized_metadata(fd)
    result = parse_resized_minimum(run_tool('resized-minimum', fd), current_size, target_bytes, sector, cluster)
    if (resized_boot_sector(fd, original_size, target_bytes, sector, original_boot) != (before, cluster)
            or native.resized_metadata(fd) != metadata):
        raise ValueError('NTFS changed during post-resize inspection')
    result = {**result, 'targetBytes': target_bytes}
    digest = hashlib.sha256(b'ro-ntfs-resized-inspection-v1\0' + original_boot + before + metadata
                            + json.dumps(result, sort_keys=True).encode())
    return {'schemaVersion': 1, **result, 'inspectionFingerprint': digest.hexdigest()}


def inspect_fd(fd, size, sector):
    if fcntl.fcntl(fd, fcntl.F_GETFL) & os.O_ACCMODE != os.O_RDONLY:
        raise ValueError('Read-only source descriptor required')
    before, cluster = boot_sector(fd, size, sector)
    signature = run_tool('signature', fd).decode('utf-8', errors='strict')
    fields = {}
    for row in signature.splitlines():
        key, sep, value = row.partition('=')
        if not sep or not re.fullmatch('[A-Z_0-9]+', key) or key in fields:
            raise ValueError('Ambiguous filesystem signature')
        fields[key] = value
    if fields.get('TYPE') != 'ntfs' or fields.get('USAGE') != 'filesystem':
        raise ValueError('Unambiguous NTFS signature required')
    native = NativeNtfs()
    metadata = native.metadata(fd)
    result = parse_minimum(run_tool('minimum', fd), size, sector, cluster)
    if boot_sector(fd, size, sector) != (before, cluster) or native.metadata(fd) != metadata:
        raise ValueError('NTFS metadata changed during inspection')
    digest = hashlib.sha256(b'ro-ntfs-inspection-v1\0' + before + metadata + json.dumps(result, sort_keys=True).encode())
    return {'schemaVersion':1, **result, 'inspectionFingerprint':digest.hexdigest()}


def facts_fingerprint(boot_evidence, metadata, result):
    """deviceBytes and volumeBytes are separate fields of the digest."""
    return hashlib.sha256(b'ro-ntfs-shrink-facts-v1\0' + struct.pack('<Q', len(boot_evidence)) + boot_evidence
                          + struct.pack('<Q', len(metadata)) + metadata
                          + json.dumps(result, sort_keys=True).encode()).hexdigest()


def ceil_mib(value):
    return -(-value // MIB) * MIB


def _signature(fd):
    signature = run_tool('signature', fd).decode('utf-8', errors='strict')
    fields = {}
    for row in signature.splitlines():
        key, sep, value = row.partition('=')
        if not sep or not re.fullmatch('[A-Z_0-9]+', key) or key in fields:
            raise ValueError('Ambiguous filesystem signature')
        fields[key] = value
    if fields.get('TYPE') != 'ntfs' or fields.get('USAGE') != 'filesystem':
        raise ValueError('Unambiguous NTFS signature required')


def _read_facts(fd, size, sector):
    if type(size) is not int or not 1024**2 <= size <= MAX_BYTES or sector not in (512, 4096) or size % sector:
        raise ValueError('Unsupported NTFS geometry')
    primary = os.pread(fd, sector, 0)
    if len(primary) != sector or primary[3:11] != b'NTFS    ':
        raise ValueError('NTFS boot sector required')
    volume_boot = (struct.unpack_from('<Q', primary, 40)[0] + 1) * sector
    native = NativeNtfs()
    if volume_boot == size:
        def boot():
            return boot_sector(fd, size, sector)
        state, tool, metadata_of = 'clean', 'minimum', native.metadata
    else:
        # A volume shrunk by a previous attempt whose partition table was
        # never written: the original backup boot sector still ends the
        # partition and binds the old full-size geometry; the new backup sits
        # at the MiB-aligned target ntfsresize was given.
        original = os.pread(fd, sector, size - sector)
        target = ceil_mib(volume_boot)
        def boot():
            current, unit = resized_boot_sector(fd, size, target, sector, original)
            return original + current, unit
        state, tool, metadata_of = 'resumable', 'resized-minimum', native.resumable_metadata
    before, cluster = boot()
    _signature(fd)
    metadata = metadata_of(fd)
    result = parse_minimum(run_tool(tool, fd), size, sector, cluster, allow_smaller_volume=state == 'resumable')
    if state == 'resumable' and result['volumeBytes'] != volume_boot:
        raise ValueError('Resumable NTFS volume size mismatch')
    if boot() != (before, cluster) or metadata_of(fd) != metadata:
        raise ValueError('NTFS metadata changed during inspection')
    result = {**result, 'state': state}
    return {**result, 'inspectionFingerprint': facts_fingerprint(before, metadata, result)}, before


def _facts(fd, size, sector):
    if fcntl.fcntl(fd, fcntl.F_GETFL) & os.O_ACCMODE != os.O_RDONLY:
        raise ValueError('Read-only source descriptor required')
    try:
        return _read_facts(fd, size, sector)
    except NtfsRefusal:
        raise
    except (ValueError, OSError, UnicodeError, TypeError, KeyError, struct.error):
        raise NtfsRefusal('unreadable') from None


def shrink_facts(fd, size, sector):
    """Read-only shrink eligibility of one NTFS partition (fd, size in bytes).

    state 'clean': volume fills the partition, clean, not hibernated.
    state 'resumable': a previous resize shrank the volume by at least one
    cluster but the partition was never shortened; only the scheduled-check
    bit left by that resize is accepted. Raises NtfsRefusal('hibernated' |
    'dirty' | 'unreadable'); never --force for a full-size volume.
    """
    return _facts(fd, size, sector)[0]


def _ignore_session_signals():
    # Runs in the write child before exec; ignored dispositions survive exec.
    # A vanished log reader (SIGPIPE) or a closing session must never stop
    # ntfsresize half way.
    for number in (signal.SIGPIPE, signal.SIGHUP, signal.SIGINT, signal.SIGTERM):
        signal.signal(number, signal.SIG_IGN)


def run_resize(fd, target_bytes, *, log_fd=2):
    """The only NTFS write: ntfsresize on the inspected descriptor's inode.

    No --force, no timeout, no kill: the call waits as long as ntfsresize
    runs. Output goes to log_fd (stderr). Returns the exit status.
    A launch failure means nothing was written: NtfsRefusal('trial_failed').
    """
    if not valid_target(target_bytes):
        raise ValueError('Invalid NTFS target')
    argv = (NTFSRESIZE, '-P', '--size', str(target_bytes), f'/proc/self/fd/{fd}')
    inherited = inherited_fds(fd)
    try:
        process = subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=log_fd, stderr=log_fd, close_fds=True,
            pass_fds=inherited, env=dict(TOOL_ENV), start_new_session=True, restore_signals=False,
            preexec_fn=_ignore_session_signals)
    except OSError:
        raise NtfsRefusal('trial_failed') from None
    try:
        try:
            process.stdin.write(b'y\n'); process.stdin.close()
        except (BrokenPipeError, OSError):
            pass  # ntfsresize stopped before its question; its status decides.
    finally:
        status = process.wait()
    return status


def shrink_fd(fd, size, sector, target_bytes, expected_fingerprint, *, log_fd=2):
    """Testable core of shrink() on any read-only descriptor of the partition."""
    if not isinstance(expected_fingerprint, str) or not re.fullmatch('[0-9a-f]{64}', expected_fingerprint):
        raise ValueError('Invalid NTFS fingerprint')
    if not valid_target(target_bytes) or type(size) is not int or not target_bytes < size:
        raise ValueError('Invalid NTFS target')
    facts, boot = _facts(fd, size, sector)
    if not hmac.compare_digest(facts['inspectionFingerprint'], expected_fingerprint):
        raise NtfsRefusal('changed')
    cluster = facts['clusterBytes']
    volume = ((target_bytes - sector) // cluster) * cluster + sector
    if facts['state'] == 'resumable':
        # The plan was built from this volume; nothing is written again.
        if volume != facts['volumeBytes']:
            raise NtfsRefusal('changed')
        return {'resized': False, 'volumeBytes': facts['volumeBytes']}
    if volume >= facts['volumeBytes']:
        raise ValueError('NTFS target does not shrink the volume')
    try:
        validate_resize_target_test(run_tool('trial', fd, target_bytes=target_bytes), facts, target_bytes, sector)
        if boot_sector(fd, size, sector)[0] != boot:
            raise ValueError('NTFS boot sector changed before resize')
    except (ValueError, OSError, UnicodeError):
        raise NtfsRefusal('trial_failed') from None
    if run_resize(fd, target_bytes, log_fd=log_fd) != 0:
        raise NtfsRefusal('resize_failed')
    try:
        checked = inspect_resized_fd(fd, size, target_bytes, sector, boot)
        if checked['volumeBytes'] != volume:
            raise ValueError('Resized NTFS volume mismatch')
    except Exception:
        raise NtfsRefusal('resize_failed') from None
    return {'resized': True, 'volumeBytes': volume}


def shrink(device, target_bytes, expected_fingerprint):
    """Shrink the NTFS volume on one block device to target_bytes.

    The device is opened read-only and without O_EXCL (ntfsresize claims it
    exclusively itself, which also refuses a mounted volume); facts are re-read
    and must carry expected_fingerprint. Returns {'resized', 'volumeBytes'}.
    """
    fd = os.open(device, os.O_RDONLY | os.O_CLOEXEC | os.O_NOFOLLOW)
    try:
        if not stat.S_ISBLK(os.fstat(fd).st_mode):
            raise ValueError('Block device required')
        size = struct.unpack('=Q', fcntl.ioctl(fd, BLKGETSIZE64, bytes(8)))[0]
        sector = struct.unpack('=I', fcntl.ioctl(fd, BLKSSZGET, bytes(4)))[0]
        return shrink_fd(fd, size, sector, target_bytes, expected_fingerprint)
    finally:
        os.close(fd)


def validate_grow_test(raw, old_bytes, size, cluster, sector):
    """The read-only `--no-action --size <partition>` run of a full-size volume of `old_bytes` on a
    partition grown to `size`: the exact geometry and the success line."""
    if len(raw) > 65536 or b'\0' in raw:
        raise ValueError('Invalid NTFS grow test output')
    text = raw.decode('utf-8', errors='strict')
    def field(pattern):
        values = re.findall(pattern, text, re.M)
        if len(values) != 1: raise ValueError('Ambiguous NTFS grow test')
        return int(values[0])
    # ntfsresize counts a volume as whole clusters plus the backup boot sector (vol_size()); a full-size
    # volume of the old partition is therefore `old_bytes` rounded down that way, not `old_bytes` itself.
    if (field(r'^Current device size\s*: ([0-9]+) bytes \([0-9]+ MB\)$') != size
            or field(r'^Current volume size\s*: ([0-9]+) bytes \([0-9]+ MB\)$')
            != ((old_bytes - sector) // cluster) * cluster + sector
            or field(r'^Cluster size\s*: ([0-9]+) bytes$') != cluster
            or field(r'^New volume size\s*: ([0-9]+) bytes \([0-9]+ MB\)$') != ((size - sector) // cluster) * cluster + sector
            or len(re.findall(r'^The read-only test run ended successfully\.$', text, re.M)) != 1):
        raise ValueError('NTFS grow test does not match preparation')


def grown_boot_sector(fd, old_bytes, size, sector, original_boot):
    """Read only: after the grow only the total sector count changed (MFT and mirror stay) and the
    backup boot sector ends the grown partition."""
    units = original_boot[13]; cluster = units * sector
    current = os.pread(fd, sector, 0)
    if len(current) != sector or current[:40] + current[48:] != original_boot[:40] + original_boot[48:]:
        raise ValueError('Protected NTFS boot fields changed')
    total = struct.unpack_from('<Q', current, 40)[0]
    if total != (size - sector) // cluster * units or os.pread(fd, sector, size - sector) != current:
        raise ValueError('Grown NTFS extent or backup mismatch')
    return current


def grow_fd(fd, size, sector, old_bytes, *, log_fd=2):
    """Testable core of grow(): the volume must exactly fill the old extent (`old_bytes`, as admitted),
    be clean and not hibernated; a bounded read-only trial; the never-killed ntfsresize; the post-check."""
    if not valid_target(size) or not valid_target(old_bytes) or not old_bytes < size:
        raise ValueError('Invalid NTFS grow extent')
    try:
        boot, cluster = boot_sector(fd, old_bytes, sector)
        _signature(fd)
        native = NativeNtfs(); metadata = native.metadata(fd)
        if boot_sector(fd, old_bytes, sector) != (boot, cluster) or native.metadata(fd) != metadata:
            raise ValueError('NTFS changed during inspection')
    except NtfsRefusal:
        raise
    except (ValueError, OSError, UnicodeError, TypeError, KeyError, struct.error):
        raise NtfsRefusal('unreadable') from None
    volume = ((size - sector) // cluster) * cluster + sector
    try:
        validate_grow_test(run_tool('trial', fd, target_bytes=size), old_bytes, size, cluster, sector)
        if boot_sector(fd, old_bytes, sector) != (boot, cluster):
            raise ValueError('NTFS boot sector changed before resize')
    except (ValueError, OSError, UnicodeError):
        raise NtfsRefusal('trial_failed') from None
    if run_resize(fd, size, log_fd=log_fd) != 0:
        raise NtfsRefusal('resize_failed')
    try:
        grown_boot_sector(fd, old_bytes, size, sector, boot)
        NativeNtfs().resized_metadata(fd)
    except Exception:
        raise NtfsRefusal('resize_failed') from None
    return {'resized': True, 'volumeBytes': volume}


def grow(device, old_bytes):
    """Grow the NTFS volume on one block device (its partition already grown from old_bytes) to fill it."""
    fd = os.open(device, os.O_RDONLY | os.O_CLOEXEC | os.O_NOFOLLOW)
    try:
        if not stat.S_ISBLK(os.fstat(fd).st_mode):
            raise ValueError('Block device required')
        size = struct.unpack('=Q', fcntl.ioctl(fd, BLKGETSIZE64, bytes(8)))[0]
        sector = struct.unpack('=I', fcntl.ioctl(fd, BLKSSZGET, bytes(4)))[0]
        return grow_fd(fd, size, sector, old_bytes)
    finally:
        os.close(fd)


def _byte_count(value):
    if type(value) is not int or value < 0:
        raise ValueError('Invalid byte count')
    return value


def keep_floor(minimum, windows):
    """Smallest size the NTFS partition may keep: measured minimum + 20 GiB
    on the Windows partition (feature updates), + 1 GiB otherwise; MiB up."""
    if _byte_count(minimum) == 0 or type(windows) is not bool:
        raise ValueError('Invalid keep floor input')
    return ceil_mib(minimum + (20 if windows else 1) * GIB)


def ro_default(volume, used, ro_min, ro_max):
    """Half of the NTFS free space (volume - used), MiB down, clamped."""
    for value in (volume, used, ro_min, ro_max):
        _byte_count(value)
    if used > volume or ro_min % MIB or ro_max % MIB or ro_min > ro_max:
        raise ValueError('Invalid Ro-ASD size bounds')
    return min(max((volume - used) // 2 // MIB * MIB, ro_min), ro_max)


def restrict_limit(kind, maximum):
    soft, hard = resource.getrlimit(kind)
    hard = maximum if hard == resource.RLIM_INFINITY else min(hard, maximum)
    soft = hard if soft == resource.RLIM_INFINITY else min(soft, hard)
    resource.setrlimit(kind, (soft, hard))


def main():
    armed = False
    try:
        if os.geteuid() != 0: return 2
        args = sys.argv[1:]
        if len(args) == 4 and args[0] == '--check-fd':
            fd, size, sector = (int(v) for v in args[1:])
            if fd < 3 or not stat.S_ISBLK(os.fstat(fd).st_mode): return 2
            restrict_limit(resource.RLIMIT_CORE, 0)
            restrict_limit(resource.RLIMIT_AS, 1024**3)
            restrict_limit(resource.RLIMIT_CPU, 120)
            signal.alarm(120)
            armed = True
            def action():
                return shrink_facts(fd, size, sector)
        elif len(args) == 3 and args[0] == '--grow':
            device, old_bytes = args[1:]
            if (not re.fullmatch('/dev/[A-Za-z0-9_./:-]{1,250}', device) or '..' in device
                    or not re.fullmatch('[1-9][0-9]{0,15}', old_bytes)):
                return 2
            restrict_limit(resource.RLIMIT_CORE, 0)  # no alarm or caps: inherited by the write
            def action():
                return grow(device, int(old_bytes))
        elif len(args) == 4 and args[0] == '--shrink':
            device, target, fingerprint = args[1:]
            if (not re.fullmatch('/dev/[A-Za-z0-9_./:-]{1,250}', device) or '..' in device
                    or not re.fullmatch('[1-9][0-9]{0,15}', target)
                    or not re.fullmatch('[0-9a-f]{64}', fingerprint)):
                return 2
            # No alarm and no CPU/memory caps: limits are inherited by the
            # ntfsresize write, which must never be stopped half way.
            restrict_limit(resource.RLIMIT_CORE, 0)
            def action():
                return shrink(device, int(target), fingerprint)
        else: return 2
        try:
            result = action()
        except NtfsRefusal as refusal:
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
