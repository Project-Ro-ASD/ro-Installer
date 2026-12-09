#!/usr/bin/python3 -I
"""Manual v2 table writer: one step of an approved plan's executor program at a time.

The program (gpt executor_steps_v2) is rebuilt from the source snapshot and the approval on stdin and
must equal the approval's; nothing else is ever written. Never a file system, a mount or a tool the
step does not name (--mount-point only creates an empty directory under /mnt).

--table <k>: before writing, the disk must be exactly in the state the program expects before step
k (preservation fingerprint and every owned slot's state; the kernel's partitions equal the GPT).
The step's exact sfdisk script then runs on a sparse image of the disk's size and logical sector size
that holds the disk's current GPT metadata (a new table: an empty image), in a private directory under
the helper's run directory, never on a device; the proof there must show the state after step k. Only
then is the same script written to the disk (a new table first zeroes the disk's first and last MiB and
wipes its signatures), the kernel re-reads the table and the proof on the disk must show the state after
step k. The entry of a slot an earlier shrink step shrank is written only when the file system's own primary super
block, re-read on the held descriptor (NTFS boot sector, ext4 or Btrfs super block; no tool), ends inside the new entry
(Task 4b F6: the shrink CLI's answer alone is not trusted). The disk writes (zeroing, wipefs, sfdisk) all go through one descriptor opened O_EXCL and checked
(identity, size, disk sequence) before and after them; the tools reach it as /proc/self/fd/N (pass_fds),
never by the /dev name, and they are never killed (the session runs --table as a protected write, like the
resize CLIs). wipefs gets --force because our own exclusive hold would make its exclusive open fail; sfdisk
(libfdisk) falls back to a shared open when its exclusive one is busy. partprobe and udevadm run after the
descriptor is closed, by name (they only make the kernel re-read; they write nothing to the disk). Answer: {"step": k, "state": "after"}; {"step": k, "refusal": "unchanged"} when it stopped before
its first write; exit 2 without an answer when the disk may have changed.

--node <k>: for a file-system step (shrink, grow, format) only: the disk is in the state before step k
and the kernel node of the slot has exactly the start and size the program expects there; it can be
opened exclusively. Answer: {"step": k, "node": "/dev/..."}.

--mounts <k>: k is the program's length (every step ran): the disk is in the final planned state and, for
every slot the plan mounts (a mount point other than swap), the kernel node whose start and size are the
plan row's, opened exclusively (nothing holds or mounts it) and re-bound on that descriptor. Answer:
{"step": k, "mounts": [{"number", "node", "majorMinor"}, ...]} by number. The installer mounts exactly
these nodes and checks the MAJ:MIN again before and after each mount. Nodes are found by the kernel's start,
size and disk sequence only (never a name, label or UUID); on the exclusive descriptor the file system
signature (blkid -p, one unambiguous signature) must be the plan row's file system.

--mount-point <target> <mode> (no input): the mount point directory <target> (/mnt/...) is found or
created one component at a time relative to the directory already opened, never following a symlink
(O_NOFOLLOW | O_DIRECTORY on every component, /mnt included, so a link or a non-directory anywhere stops
it before anything is created through it). A missing component is created 0755 (the last one <mode>);
an existing last component must be an empty directory (a mount would hide its data). Answer:
{"created": bool}; exit 2 without an answer on any refusal.
"""
import contextlib
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import stat
import struct
import subprocess
import sys
import tempfile
import time

sys.dont_write_bytecode = True
_spec = importlib.util.spec_from_file_location('ro_partition_gpt', Path(__file__).with_name('ro_installer_gpt.py'))
gpt = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(gpt)

RUN_DIRECTORY = '/run/ro-installer'
INPUT_LIMIT = gpt.V2_MAX_BACKEND_BYTES
APPROVAL_KEYS = {'intent', 'allocationGuids', 'proofSpec', 'preservationFingerprint', 'steps', 'reusesEspFedora', 'keptFreeBytes'}
# Phase 2a / D: partitions kept unformatted here carry the helper's empty proof (keptFreeBytes).
EMPTY_PROOF_MOUNTS = ('/', '/boot', '/var')
TOOL_ENV = {'PATH': '/usr/sbin:/usr/bin', 'LC_ALL': 'C'}
SFDISK_TIMEOUT = 60          # the dry run on the image only
WRITE_TIMEOUT = None         # sfdisk / wipefs on the disk: never killed half way
RESCAN_TIMEOUT = 30
PROOF_ATTEMPTS = 10
PROOF_PAUSE = 0.5
METADATA_LIMIT = 16 * 1048576
FS_STEPS = ('shrink', 'grow', 'format')


class Unchanged(Exception):
    """The step stopped before its first write: the disk is as it was."""


def unique_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError('Duplicate JSON field')
        result[key] = value
    return result


class Program:
    """An approval checked against its source snapshot: the plan is the resolved one, the spec and the
    program are the ones they rebuild to, and the expected state before and after every step."""

    def __init__(self, value, device_path, device):
        if not isinstance(value, dict) or set(value) != {'snapshot', 'approval'}:
            raise ValueError('Invalid executor input')
        device = gpt.identity(device)
        if device['path'] != device_path:
            raise ValueError('Device path mismatch')
        self.snapshot = gpt.normalize_snapshot(value['snapshot'], device)
        approval = value['approval']
        if self.snapshot['schemaVersion'] != 2 or not isinstance(approval, dict) or set(approval) != APPROVAL_KEYS:
            raise ValueError('Invalid approval')
        self.device, self.plan = device, approval['intent']
        self.allocation = gpt.normalize_allocation(approval['allocationGuids'], self.plan, self.snapshot)
        self.spec = gpt.proof_spec_v2(self.snapshot, self.plan, self.allocation)
        if self.spec != approval['proofSpec']:
            raise ValueError('Proof spec is not the approved plan\'s')
        self.steps = gpt.executor_steps_v2(self.snapshot, self.plan, self.allocation, gpt.shrinks_of_steps_v2(approval['steps']))
        if self.steps != approval['steps']:
            raise ValueError('Executor program is not the approved plan\'s')
        self.fingerprint = approval['preservationFingerprint']
        if (self.fingerprint is None) != self.spec['newTable'] or self.fingerprint is not None and not gpt._hex64(self.fingerprint):
            raise ValueError('Invalid preservation fingerprint')
        # D2: the helper proved the kept ESP's EFI/fedora belongs to an erased system (only on an existing table with
        # a kept ESP at /boot/efi); the mount session may then rewrite that folder in place.
        self.reuses_esp_fedora = approval['reusesEspFedora']
        if type(self.reuses_esp_fedora) is not bool or self.reuses_esp_fedora and (self.spec['newTable'] or not any(
                r['operation'] == 'keep' and r['mountPoint'] == '/boot/efi' for r in self.plan['partitions'])):
            raise ValueError('Invalid EFI/fedora reuse verdict')
        # Phase 2a / D: exactly the partitions kept at /, /boot or /var, each with its measured free bytes.
        kept = approval['keptFreeBytes']
        if (not isinstance(kept, dict) or set(kept) != {str(r['number']) for r in self.plan['partitions']
                                                         if r['operation'] == 'keep' and r['mountPoint'] in EMPTY_PROOF_MOUNTS}
                or any(type(v) is not int or not 0 <= v <= gpt.MAX_BYTES for v in kept.values())):
            raise ValueError('Invalid kept file system proof')
        self.states = gpt.executor_states_v2(self.snapshot, self.plan, self.allocation, self.steps)
        self.tables = gpt.executor_tables_v2(self.snapshot, self.plan, self.allocation, self.steps)
        self.sector = self.snapshot['logicalSectorBytes']

    def step(self, k, kinds):
        if type(k) is not int or not 0 <= k < len(self.steps) or self.steps[k]['kind'] not in kinds:
            raise ValueError('Not a step of this kind')
        return self.steps[k]

    def matches(self, proof, k):
        """True when a read_disk answer is exactly the state before step k (k = len: after the last)."""
        state = self.states[k]
        if self.spec['newTable']:
            return proof.get('state') == state
        return (proof.get('preservationFingerprint') == self.fingerprint
                and {slot['number']: slot['state'] for slot in proof.get('slots', [])} == state)


class Device:
    """The target disk (block device, opened by path; identity checked on every descriptor)."""

    def __init__(self, path, device):
        self.path, self.device = path, device

    def proof(self, spec):
        return gpt.probe_device_v2(self.path, self.device, spec)

    def _open(self, flags):
        fd = os.open(self.path, flags | os.O_CLOEXEC | os.O_NOFOLLOW | os.O_EXCL)
        try:
            gpt.fd_geometry(fd, self.device)
        except BaseException:
            os.close(fd)
            raise
        return fd

    def read_ranges(self, ranges):
        fd = self._open(os.O_RDONLY | os.O_NONBLOCK)
        try:
            out = []
            for offset, length in ranges:
                raw = os.pread(fd, length, offset)
                if len(raw) != length:
                    raise ValueError('Short metadata read')
                out.append((offset, raw))
            return out
        finally:
            os.close(fd)

    @contextlib.contextmanager
    def exclusive(self):
        """The disk read-write and exclusive (nothing mounts or claims it while held), its identity checked on
        the descriptor before and after the body. Tools reach it as /proc/self/fd/N."""
        fd = self._open(os.O_RDWR)
        try:
            yield fd
            gpt.fd_geometry(fd, self.device)
        finally:
            os.close(fd)

    def zero_ends(self, fd, span):
        for offset in (0, self.device['size'] - span):
            if os.pwrite(fd, bytes(span), offset) != span:
                raise OSError('Short zero write')
        os.fsync(fd)


def volume_extent(fs, read, sector):
    """Bytes from the partition start that the file system's primary super block claims, read by read(offset, length)
    relative to the partition (Task 4b F6). NTFS: the volume and its backup boot sector; ext4: block count x block size
    (64bit: both halves); Btrfs (one device): the larger of total_bytes and the device item's total_bytes. Anything
    else is a ValueError."""
    def exact(offset, length):
        raw = read(offset, length)
        if len(raw) != length:
            raise ValueError('Short super block read')
        return raw
    if fs == 'ntfs':
        raw = exact(0, sector)
        if raw[3:11] != b'NTFS    ' or raw[510:512] != b'\x55\xaa' or struct.unpack_from('<H', raw, 11)[0] != sector:
            raise ValueError('NTFS boot sector required')
        extent = (struct.unpack_from('<Q', raw, 40)[0] + 1) * sector
    elif fs == 'ext4':
        raw = exact(1024, 1024)
        if struct.unpack_from('<H', raw, 56)[0] != 0xEF53 or struct.unpack_from('<I', raw, 24)[0] > 6:
            raise ValueError('ext4 super block required')
        count = struct.unpack_from('<I', raw, 4)[0]
        if struct.unpack_from('<I', raw, 0x60)[0] & 0x80:  # INCOMPAT_64BIT
            count |= struct.unpack_from('<I', raw, 0x150)[0] << 32
        extent = count * (1024 << struct.unpack_from('<I', raw, 24)[0])
    elif fs == 'btrfs':
        raw = exact(65536, 4096)
        if raw[64:72] != b'_BHRfS_M' or struct.unpack_from('<Q', raw, 0x30)[0] != 65536 or struct.unpack_from('<Q', raw, 0x88)[0] != 1:
            raise ValueError('Single-device Btrfs super block required')
        extent = max(struct.unpack_from('<Q', raw, 0x70)[0], struct.unpack_from('<Q', raw, 0xd1)[0])
    else:
        raise ValueError('Not a shrinkable file system')
    if extent <= 0:
        raise ValueError('Empty file system extent')
    return extent


# posix_fadvise(DONTNEED) drops whole pages only (Phase 2a G1); 4 KiB at least, larger where the kernel's page is.
FADVISE_PAGE = max(4096, os.sysconf('SC_PAGE_SIZE'))


def shrunk_volume_fits(program, k, fd):
    """Table step k rewrites the entry of a slot an earlier step shrank: the file system there, re-read from the disk
    (cached pages of the range dropped first), must end inside the new entry. Any other step: nothing to check."""
    step = program.steps[k]
    if step['kind'] != 'entry':
        return
    shrink = next((s for s in program.steps[:k] if s['kind'] == 'shrink' and s['number'] == step['number']), None)
    if shrink is None:
        return
    before, after = program.tables[k][step['number']], program.tables[k + 1][step['number']]
    if before['startSector'] != after['startSector']:
        raise ValueError('A shrunk entry keeps its start')
    start, size = before['startSector'] * program.sector, (after['endSector'] - after['startSector'] + 1) * program.sector

    def read(offset, length):
        # DONTNEED drops whole pages only: widen the range to page boundaries (a 512-byte NTFS boot sector or the
        # ext4 super block at 1024 covers no whole page; the bytes around it are clean cache, dropping them is harmless).
        first = (start + offset) // FADVISE_PAGE * FADVISE_PAGE
        end = -(-(start + offset + length) // FADVISE_PAGE) * FADVISE_PAGE
        os.posix_fadvise(fd, first, end - first, os.POSIX_FADV_DONTNEED)
        return os.pread(fd, length, start + offset)
    if volume_extent(shrink['fileSystem'], read, program.sector) > size:
        raise ValueError('The shrunk file system does not fit the new entry')


def run(argv, stdin=None, timeout=SFDISK_TIMEOUT, pass_fds=()):
    """One fixed tool; its output goes to stderr (the answer is ours alone). Exit status, -1 on a timeout;
    timeout None: a disk write, waited for however long it takes and never killed."""
    process = subprocess.Popen(argv, stdin=subprocess.PIPE if stdin is not None else subprocess.DEVNULL, stdout=2, stderr=2,
                               env=dict(TOOL_ENV), close_fds=True, pass_fds=tuple(pass_fds), text=True)
    try:
        process.communicate(stdin, timeout=timeout)
        return process.returncode
    except subprocess.TimeoutExpired:
        process.kill(); process.wait()
        return -1


def metadata_ranges(snapshot):
    """Every byte outside the usable range of the table the program starts from (the PMBR, both
    headers and arrays, and the gaps around them); none for a disk without a GPT."""
    if snapshot['partitionTable'] != 'gpt':
        return []
    sector, size = snapshot['logicalSectorBytes'], snapshot['device']['size']
    ranges = [(0, snapshot['firstUsableSector'] * sector), ((snapshot['lastUsableSector'] + 1) * sector,
                                                              size - (snapshot['lastUsableSector'] + 1) * sector)]
    if sum(length for _, length in ranges) > METADATA_LIMIT:
        raise ValueError('GPT metadata area too large for a dry run')
    return ranges


def scratch_directory(base=RUN_DIRECTORY):
    """A private directory for the dry-run image under the helper's root-owned run directory."""
    info = os.lstat(base)
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.geteuid() or stat.S_IMODE(info.st_mode) & 0o077:
        raise ValueError('Unsafe run directory')
    return tempfile.mkdtemp(prefix='dry-run-', dir=base)


def dry_run(program, k, ranges, *, runner=run, base=RUN_DIRECTORY):
    """The exact sfdisk script of step k on a sparse image with the given metadata; the image's proof
    must be the state after step k. Never touches a device."""
    directory = scratch_directory(base)
    try:
        image = os.path.join(directory, 'disk.img')
        fd = os.open(image, os.O_RDWR | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
        try:
            os.ftruncate(fd, program.device['size'])
            for offset, raw in ranges:
                if os.pwrite(fd, raw, offset) != len(raw):
                    raise OSError('Short image write')
        finally:
            os.close(fd)
        argv, stdin = gpt.sfdisk_step_v2(program.snapshot, program.plan, program.allocation, program.steps, k, image)
        if runner(argv, stdin, SFDISK_TIMEOUT) != 0:
            raise ValueError('Dry run of the table step failed')
        fd = os.open(image, os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC)
        try:
            if os.fstat(fd).st_size != program.device['size']:
                raise ValueError('Dry-run image changed size')
            proof = gpt.verified_disk(lambda offset, length: os.pread(fd, length, offset), program.device, program.sector, program.spec)
        finally:
            os.close(fd)
        if not program.matches(proof, k + 1):
            raise ValueError('Dry run does not leave the planned table')
    finally:
        shutil.rmtree(directory, ignore_errors=True)


def proven(disk, program, k, attempts=1, pause=PROOF_PAUSE):
    """The disk's proof is the state before step k; a few attempts while the kernel settles."""
    for attempt in range(attempts):
        try:
            if program.matches(disk.proof(program.spec), k):
                return True
        except (OSError, ValueError):
            pass
        if attempt + 1 < attempts:
            time.sleep(pause)
    return False


def table_step(program, k, disk, *, runner=run, base=RUN_DIRECTORY, attempts=PROOF_ATTEMPTS):
    """Table step k (see the module doc). Raises Unchanged before the first write, anything else after it."""
    held = contextlib.ExitStack()
    try:
        program.step(k, gpt.V2_TABLE_STEPS)
        first = disk.proof(program.spec)
        if not program.matches(first, k):
            raise ValueError('Disk is not in the state before this step')
        ranges = disk.read_ranges(metadata_ranges(program.snapshot))
        if disk.proof(program.spec) != first:
            raise ValueError('Disk changed while its metadata was read')
        dry_run(program, k, [] if program.spec['newTable'] else ranges, runner=runner, base=base)
        if disk.proof(program.spec) != first:
            raise ValueError('Disk changed during the dry run')
        # Final fixes G5: held before the first write, so a busy disk (EBUSY) is still 'nothing written'.
        fd = held.enter_context(disk.exclusive())
        shrunk_volume_fits(program, k, fd)
    except Exception as error:
        try:
            held.close()  # exclusive()'s after-body identity check runs here
        except Exception:
            # Nothing was written by us, but the disk's identity no longer holds: it may have changed (exit 2).
            raise ValueError('Disk identity check failed after a refusal') from None
        raise Unchanged(str(error)) from None
    with held:
        target = '/proc/self/fd/%d' % fd
        argv, stdin = gpt.sfdisk_step_v2(program.snapshot, program.plan, program.allocation, program.steps, k, target)
        if program.spec['newTable']:
            disk.zero_ends(fd, min(program.device['size'], gpt.V2_RAW_SPAN))
            if runner(['wipefs', '--force', '-a', target], None, WRITE_TIMEOUT, pass_fds=(fd,)) != 0:
                raise ValueError('Disk signatures could not be wiped')
        if runner(argv, stdin, WRITE_TIMEOUT, pass_fds=(fd,)) != 0:
            raise ValueError('Table step failed')
    for command in (['partprobe', disk.path], ['udevadm', 'settle']):
        if runner(command, None, RESCAN_TIMEOUT) != 0:
            raise ValueError('Kernel did not re-read the table')
    if not proven(disk, program, k + 1, attempts):
        raise ValueError('Disk does not show the planned table')
    return {'step': k, 'state': 'after'}


def node_step(program, k, disk, *, descriptor=None, opener=None):
    """The kernel node of the slot file-system step k works on (see the module doc)."""
    step = program.step(k, FS_STEPS)
    first = disk.proof(program.spec)
    if not program.matches(first, k):
        raise ValueError('Disk is not in the state before this step')
    binding = program.tables[k][step['number']]
    layout = {'device': program.device, 'logicalSectorBytes': program.sector}
    descriptor = descriptor or manual_module().partition_descriptor
    path, number = descriptor(layout, binding)
    if not re.fullmatch('/dev/[A-Za-z0-9_-]{1,128}', path) or not path.startswith(disk.path) or path == disk.path:
        raise ValueError('Unexpected partition node')
    fd = (opener or os.open)(path, os.O_RDONLY | os.O_CLOEXEC | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_EXCL)
    try:
        if descriptor(layout, binding, fd) != (path, number):
            raise ValueError('Partition node changed')
    finally:
        os.close(fd)
    if disk.proof(program.spec) != first:
        raise ValueError('Disk changed while the node was resolved')
    return {'step': k, 'node': path}


def file_system_type(fd):
    """blkid -p TYPE of an opened partition (one unambiguous signature, else ValueError)."""
    manual = manual_module()
    return manual.blkid_fields(manual.run_probe('signature', fd, manual.probe_fds(fd))).get('TYPE')


def mount_nodes(program, k, disk, *, descriptor=None, opener=None, signature=file_system_type):
    """The kernel node of every slot the plan mounts, once the whole program ran (see the module doc)."""
    if type(k) is not int or k != len(program.steps):
        raise ValueError('Mount nodes need the finished program')
    first = disk.proof(program.spec)
    if not program.matches(first, k):
        raise ValueError('Disk is not in the planned final state')
    layout = {'device': program.device, 'logicalSectorBytes': program.sector}
    descriptor = descriptor or manual_module().partition_descriptor
    table, mounts = program.tables[k], []
    for row in sorted(program.plan['partitions'], key=lambda r: r['number']):
        if row['mountPoint'] in (None, 'swap'):
            continue
        binding = table.get(row['number'])
        if binding is None or (binding['startSector'], binding['endSector']) != (row['startSector'], row['endSector']):
            raise ValueError('Mounted slot is not the planned one')
        path, number = descriptor(layout, binding)
        if not re.fullmatch('/dev/[A-Za-z0-9_-]{1,128}', path) or not path.startswith(disk.path) or path == disk.path:
            raise ValueError('Unexpected partition node')
        fd = (opener or os.open)(path, os.O_RDONLY | os.O_CLOEXEC | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_EXCL)
        try:
            if descriptor(layout, binding, fd) != (path, number):
                raise ValueError('Partition node changed')
            # Created/formatted rows hold what mkfs wrote; kept/resized rows what admission probed. Either way
            # the content is re-read here, on the exclusive descriptor, right before mounting. Phase 2a / F: an
            # encrypted row's partition carries only its LUKS header (the file system is inside, on the mapper
            # stage 4 opens after this answer; nothing may hold the partition now).
            if signature(fd) != ('crypto_LUKS' if row.get('encrypt') is True else row['fileSystem']):
                raise ValueError('File system is not the planned one')
            if descriptor(layout, binding, fd) != (path, number):
                raise ValueError('Partition node changed')
        finally:
            os.close(fd)
        mounts.append({'number': row['number'], 'node': path, 'majorMinor': number})
    if len({m['node'] for m in mounts}) != len(mounts) or len({m['majorMinor'] for m in mounts}) != len(mounts):
        raise ValueError('Two mounts share a node')
    if disk.proof(program.spec) != first:
        raise ValueError('Disk changed while the nodes were resolved')
    return {'step': k, 'mounts': mounts}


MOUNT_POINT_MODES = {'0555': 0o555, '0700': 0o700, '0755': 0o755, '1777': 0o1777}
MOUNT_POINT_COMPONENT = re.compile(r'\.?[A-Za-z0-9_][A-Za-z0-9_.-]{0,63}')


def mount_point(target, mode, *, root='/'):
    """Find or create the mount point <target> under /mnt without following a symlink (see the module doc).
    <root> is the directory the absolute path is resolved in (tests only)."""
    parts = target.split('/') if isinstance(target, str) else []
    if (mode not in MOUNT_POINT_MODES or len(parts) < 3 or parts[0] != '' or parts[1] != 'mnt' or len(target) > 512
            or not all(MOUNT_POINT_COMPONENT.fullmatch(part) for part in parts[2:])):
        raise ValueError('Invalid mount point')
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC
    fd = os.open(root, flags)
    try:
        created = False
        for i, part in enumerate(parts[1:], 1):
            created = False
            if i > 1:  # /mnt itself is the session's; never created here
                try:
                    os.mkdir(part, 0o700, dir_fd=fd); created = True
                except FileExistsError:
                    pass
            # ELOOP for a symlink, ENOTDIR for anything else that is not a directory.
            child = os.open(part, flags, dir_fd=fd)
            os.close(fd); fd = child
            if created:
                os.fchmod(fd, MOUNT_POINT_MODES[mode] if i == len(parts) - 1 else 0o755)
        if not created and os.listdir(fd):
            raise ValueError('Mount point is not empty')
        return {'created': created}
    finally:
        os.close(fd)


def manual_module():
    loaded = importlib.util.spec_from_file_location('ro_partition_manual', Path(__file__).with_name('ro_installer_manual.py'))
    module = importlib.util.module_from_spec(loaded)
    loaded.loader.exec_module(module)
    return module


def main(argv=None, stdin=None, stdout=None):
    """Exit 0 with the answer; 3 with {"step", "refusal": "unchanged"} (nothing was written); 2 without
    an answer (a table step failed after its first write, or the arguments are not a step)."""
    args = sys.argv[1:] if argv is None else argv
    stdout = stdout or sys.stdout
    if args[:1] == ['--mount-point']:
        try:
            if len(args) != 3 or os.geteuid() != 0:
                raise ValueError('Invalid mount point call')
            result = mount_point(args[1], args[2])
        except Exception:
            return 2
        stdout.write(json.dumps(result, separators=(',', ':')) + '\n')
        stdout.flush()
        return 0
    if (len(args) != 4 or args[0] not in ('--table', '--node', '--mounts') or not re.fullmatch('0|[1-9][0-9]{0,3}', args[1])
            or not re.fullmatch('/dev/[A-Za-z0-9_-]{1,128}', args[2])):
        return 2
    k = int(args[1])
    try:
        if os.geteuid() != 0:
            raise ValueError('Root required')
        raw = (stdin or sys.stdin.buffer).read(INPUT_LIMIT + 1)
        if len(raw) > INPUT_LIMIT:
            raise ValueError('Executor input too large')
        program = Program(json.loads(raw.decode('utf-8'), object_pairs_hook=unique_object), args[2], json.loads(args[3]))
        disk = Device(args[2], program.device)
        result = (node_step(program, k, disk) if args[0] == '--node' else
                  mount_nodes(program, k, disk) if args[0] == '--mounts' else None)
    except Exception:
        result = {'step': k, 'refusal': 'unchanged'}  # nothing was written
    if result is None:
        try:
            result = table_step(program, k, disk)
        except Unchanged:
            result = {'step': k, 'refusal': 'unchanged'}
        except Exception:
            return 2  # No metadata, names, paths or exception text: the disk may have changed.
    stdout.write(json.dumps(result, separators=(',', ':')) + '\n')
    stdout.flush()
    return 3 if 'refusal' in result else 0


if __name__ == '__main__':
    sys.exit(main())
