#!/usr/bin/python3 -I
"""Manual v2 table writer: one step of an approved plan's executor program at a time.

The program (gpt executor_steps_v2) is rebuilt from the source snapshot and the approval on stdin and
must equal the approval's; nothing else is ever written. Never a file system, a mount or a tool the
step does not name.

--table <k>: before writing, the disk must be exactly in the state the program expects before step
k (preservation fingerprint and every owned slot's state; the kernel's partitions equal the GPT).
The step's exact sfdisk script then runs on a sparse image of the disk's size and logical sector size
that holds the disk's current GPT metadata (a new table: an empty image), in a private directory under
the helper's run directory, never on a device; the proof there must show the state after step k. Only
then is the same script written to the disk (a new table first zeroes the disk's first and last MiB and
wipes its signatures), the kernel re-reads the table and the proof on the disk must show the state after
step k. Answer: {"step": k, "state": "after"}; {"step": k, "refusal": "unchanged"} when it stopped before
its first write; exit 2 without an answer when the disk may have changed.

--node <k>: for a file-system step (shrink, grow, format) only: the disk is in the state before step k
and the kernel node of the slot has exactly the start and size the program expects there; it can be
opened exclusively. Answer: {"step": k, "node": "/dev/..."}.
"""
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import stat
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
APPROVAL_KEYS = {'intent', 'allocationGuids', 'proofSpec', 'preservationFingerprint', 'steps'}
TOOL_ENV = {'PATH': '/usr/sbin:/usr/bin', 'LC_ALL': 'C'}
SFDISK_TIMEOUT = 60
WIPEFS_TIMEOUT = 60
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

    def zero_ends(self, span):
        fd = self._open(os.O_RDWR)
        try:
            for offset in (0, self.device['size'] - span):
                if os.pwrite(fd, bytes(span), offset) != span:
                    raise OSError('Short zero write')
            os.fsync(fd)
        finally:
            os.close(fd)


def run(argv, stdin=None, timeout=SFDISK_TIMEOUT):
    """One fixed tool; its output goes to stderr (the answer is ours alone). Exit status, -1 on a timeout."""
    process = subprocess.Popen(argv, stdin=subprocess.PIPE if stdin is not None else subprocess.DEVNULL, stdout=2, stderr=2,
                               env=dict(TOOL_ENV), close_fds=True, text=True)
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
    except Exception as error:
        raise Unchanged(str(error)) from None
    argv, stdin = gpt.sfdisk_step_v2(program.snapshot, program.plan, program.allocation, program.steps, k, disk.path)
    if program.spec['newTable']:
        disk.zero_ends(min(program.device['size'], gpt.V2_RAW_SPAN))
        if runner(['wipefs', '-a', disk.path], None, WIPEFS_TIMEOUT) != 0:
            raise ValueError('Disk signatures could not be wiped')
    if runner(argv, stdin, SFDISK_TIMEOUT) != 0:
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


def manual_module():
    loaded = importlib.util.spec_from_file_location('ro_partition_manual', Path(__file__).with_name('ro_installer_manual.py'))
    module = importlib.util.module_from_spec(loaded)
    loaded.loader.exec_module(module)
    return module


def main(argv=None, stdin=None, stdout=None):
    """Exit 0 with the answer; 3 with {"step", "refusal": "unchanged"} (nothing was written); 2 without
    an answer (a table step failed after its first write, or the arguments are not a step)."""
    args = sys.argv[1:] if argv is None else argv
    if (len(args) != 4 or args[0] not in ('--table', '--node') or not re.fullmatch('0|[1-9][0-9]{0,3}', args[1])
            or not re.fullmatch('/dev/[A-Za-z0-9_-]{1,128}', args[2])):
        return 2
    k = int(args[1]); stdout = stdout or sys.stdout
    try:
        if os.geteuid() != 0:
            raise ValueError('Root required')
        raw = (stdin or sys.stdin.buffer).read(INPUT_LIMIT + 1)
        if len(raw) > INPUT_LIMIT:
            raise ValueError('Executor input too large')
        program = Program(json.loads(raw.decode('utf-8'), object_pairs_hook=unique_object), args[2], json.loads(args[3]))
        disk = Device(args[2], program.device)
        result = node_step(program, k, disk) if args[0] == '--node' else None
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
