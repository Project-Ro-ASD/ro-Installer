#!/usr/bin/env python3
"""Manual v2 executor (Task 4): the executor program (step order, intermediate tables and proof states),
the exact sfdisk scripts (run for real on sparse image files: never a device), the table writer
ro_installer_partition.py (dry run, write, proof, crash points), R3 (proof_spec_v2 rebuilds the plan),
the helper's approval/program binding, payload caps and digest gate, the grow engines and the session's
write guard for them. Synthetic disks, image files and fakes only."""
import contextlib
import copy
import dataclasses
import errno
import functools
import hashlib
import io
import json
import os
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

import installer_helper_test as legacy
import gpt_proof_v2_test as proof_test
from gpt_proof_v2_test import (FIXTURE, MIB, Disk, RawDisk, fixture_disk, create, request, allocation, guid_of,
                               REUSE_OPS, DELETE_OPS, MIXED_OPS)
import manual_v2_admission_test as admission
from manual_v2_admission_test import V2System, install_request, linux_disk, OLD_LINUX_OPS, ESP_KEEP, resize, ext4_facts, ntfs_facts

helper = legacy.helper
gpt = proof_test.gpt
writer = legacy.load_module('ro_partition_writer', legacy.ROOT / 'linux/ro_installer_partition.py')
linuxfs = legacy.load_module('ro_linuxfs_grow', legacy.ROOT / 'linux/ro_installer_linuxfs.py')
ntfs = legacy.load_module('ro_ntfs_grow', legacy.ROOT / 'linux/ro_installer_ntfs.py')
session = legacy.load_module('ro_session_grow', legacy.ROOT / 'linux/ro-installer-session')
GIB = 1024 * MIB
LINUX = gpt.LINUX_TYPE
NEW_TABLE_OPS = proof_test.NewTable.OPS
SFDISK = shutil.which('sfdisk')
WIPEFS = shutil.which('wipefs')


def multi_disk():
    """ESP 1, ext4 2 (40 GiB), NTFS 3 (60 GiB), XFS 4 (20 GiB), free tail (256 GiB disk)."""
    s = copy.deepcopy(FIXTURE['snapshot']); m = 2048
    rows = [(1, 1, 512, gpt.ESP_TYPE), (2, 513, 40960, LINUX), (3, 41473, 61440, gpt.BASIC_DATA_TYPE), (4, 102913, 20480, LINUX)]
    s['partitions'] = [{'number': n, 'startSector': start * m, 'endSector': (start + size) * m - 1, 'typeGuid': kind,
                        'partitionGuid': guid_of(100 + n), 'attributesHex': '0' * 16} for n, start, size, kind in rows]
    return Disk(s, names={1: 'EFI', 2: 'old root', 3: 'data', 4: 'xfs'})


# keep ESP; shrink ext4 2 and NTFS 3; grow XFS 4 into the tail; / and /boot in the freed space.
MULTI_OPS = [ESP_KEEP, resize(2, 20480, 'ext4', '/srv'), resize(3, 30720, 'ntfs'), resize(4, 40960, 'xfs', '/data'),
             create(20993, 20480, 'btrfs', '/'), create(72193, 1024, 'ext4', '/boot')]
# delete NTFS 3 and grow ext4 2 into it.
GROW_INTO_DELETED_OPS = [ESP_KEEP, resize(2, 81920, 'ext4', '/srv'), {'kind': 'delete', 'number': 3},
                         create(123393, 20480, 'btrfs', '/')]


def shrinks_for(plan, fingerprint='a' * 64):
    sector = plan['logicalSectorBytes']
    return {r['number']: {'targetBytes': (r['endSector'] - r['startSector'] + 1) * sector, 'inspectionFingerprint': fingerprint}
            for r in plan['partitions'] if r['operation'] == 'resize' and r['endSector'] < r['oldEndSector']}


class Case:
    """An approved plan on a synthetic disk and its program."""

    def __init__(self, disk, ops, new_table=False, subvolumes=None):
        self.disk = disk
        self.approved = proof_test.Approved(disk, ops, new_table, guid_of(1000) if new_table else None, subvolumes)
        self.snapshot, self.plan, self.alloc, self.spec = (self.approved.snapshot, self.approved.plan, self.approved.alloc,
                                                           self.approved.spec)
        self.steps = gpt.executor_steps_v2(self.snapshot, self.plan, self.alloc, shrinks_for(self.plan))
        self.states = gpt.executor_states_v2(self.snapshot, self.plan, self.alloc, self.steps)
        self.reuses = False  # D2: the helper proved the kept ESP's EFI/fedora belongs to an erased system
        self.kept = {}  # Phase 2a / D: {"<number>": free bytes} of partitions kept empty at /, /boot or /var

    def approval(self):
        return {'intent': self.plan, 'allocationGuids': self.alloc, 'proofSpec': self.spec,
                'preservationFingerprint': self.approved.first.get('preservationFingerprint'), 'steps': self.steps,
                'reusesEspFedora': self.reuses, 'keptFreeBytes': self.kept}

    def program(self):
        return writer.Program({'snapshot': self.snapshot, 'approval': self.approval()}, '/dev/vda', self.snapshot['device'])


def volume_super(fs, volume, sector=512, *, devices=1, big=False):
    """(offset in the partition, bytes) of a minimal super block whose volume extent is `volume` (F6)."""
    if fs == 'ntfs':  # the backup boot sector is the volume's last sector
        raw = bytearray(sector); raw[3:11] = b'NTFS    '; raw[13] = 8; raw[510:512] = b'\x55\xaa'
        struct.pack_into('<H', raw, 11, sector); struct.pack_into('<Q', raw, 40, volume // sector - 1)
        return 0, bytes(raw)
    if fs == 'ext4':
        raw = bytearray(1024); count = volume // 4096
        struct.pack_into('<I', raw, 4, count & 0xffffffff); struct.pack_into('<I', raw, 24, 2); struct.pack_into('<H', raw, 56, 0xEF53)
        if big:
            struct.pack_into('<I', raw, 0x60, 0x80); struct.pack_into('<I', raw, 0x150, count >> 32)
        return 1024, bytes(raw)
    raw = bytearray(4096); raw[64:72] = b'_BHRfS_M'
    struct.pack_into('<Q', raw, 0x30, 65536); struct.pack_into('<Q', raw, 0x70, volume); struct.pack_into('<Q', raw, 0x88, devices)
    struct.pack_into('<Q', raw, 0xd1, volume)
    return 65536, bytes(raw)


def write_shrunk_volumes(case, image, volume=None):
    """Every shrink step's file system as its CLI left it: a super block of targetBytes (or `volume(step)`)
    at the slot's start, as the table writer re-reads it before the entry is shrunk (Task 4b F6)."""
    sector = case.snapshot['logicalSectorBytes']
    with open(image, 'r+b') as stream:
        for step in case.steps:
            if step['kind'] == 'shrink':
                row = next(p for p in case.snapshot['partitions'] if p['number'] == step['number'])
                offset, raw = volume_super(step['fileSystem'], volume(step) if volume else step['targetBytes'], sector)
                stream.seek(row['startSector'] * sector + offset); stream.write(raw)


def image_of(disk, path):
    with open(path, 'wb') as stream:
        stream.truncate(disk.device['size'])
        for offset, raw in disk.blocks().items():
            stream.seek(offset); stream.write(raw)


class ImageDevice:
    """writer.Device on an image file standing for /dev/vda (the kernel check is the real worker's)."""

    def __init__(self, image, device, sector):
        self.path, self.image, self.device, self.sector = '/dev/vda', image, device, sector
        self.zeroed = []; self.held = []  # descriptors handed out by exclusive() (closed after its body)

    def read(self, offset, length):
        with open(self.image, 'rb') as stream:
            stream.seek(offset); return stream.read(length)

    def proof(self, spec):
        return gpt.verified_disk(self.read, self.device, self.sector, spec)

    def read_ranges(self, ranges):
        return [(offset, self.read(offset, length)) for offset, length in ranges]

    @contextlib.contextmanager
    def exclusive(self):
        fd = os.open(self.image, os.O_RDWR | os.O_CLOEXEC); self.held.append(fd)
        try:
            yield fd
        finally:
            os.close(fd)

    def zero_ends(self, fd, span):
        assert fd in self.held
        self.zeroed.append(span)
        for offset in (0, self.device['size'] - span):
            os.pwrite(fd, bytes(span), offset)

    def digest(self):
        """Every allocated extent of the sparse image (holes read as zero anyway)."""
        digest = hashlib.sha256(); fd = os.open(self.image, os.O_RDONLY)
        try:
            size = os.fstat(fd).st_size; offset = 0
            while offset < size:
                try:
                    start = os.lseek(fd, offset, os.SEEK_DATA)
                except OSError:
                    break
                end = os.lseek(fd, start, os.SEEK_HOLE)
                digest.update(struct.pack('<QQ', start, end))
                for chunk in range(start, end, 4 * MIB):
                    raw = os.pread(fd, min(4 * MIB, end - chunk), chunk)
                    digest.update(raw)
                offset = end
            return digest.hexdigest()
        finally:
            os.close(fd)


class Runner:
    """Real sfdisk/wipefs on image files (the device path is mapped to its image; /proc/self/fd/N of the
    device's exclusive descriptor reaches the image through pass_fds, for real); partprobe and udevadm
    succeed. `fail` maps a tool to an exit status; every call is recorded (`argvs`: argv, timeout, pass_fds)."""

    def __init__(self, device, fail=None):
        self.device, self.fail, self.calls, self.argvs = device, fail or {}, [], []

    def __call__(self, argv, stdin, timeout, pass_fds=()):
        tool = argv[0]
        held = [item for item in argv if item.startswith('/proc/self/fd/')]
        assert all(int(item.rsplit('/', 1)[1]) in pass_fds for item in held), (argv, pass_fds)
        on_device = self.device.path in argv or bool(held)
        self.calls.append((tool, 'device' if on_device else 'image', stdin)); self.argvs.append((list(argv), timeout, tuple(pass_fds)))
        if (tool, 'device' if on_device else 'image') in self.fail:
            return self.fail[(tool, 'device' if on_device else 'image')]
        if tool in ('partprobe', 'udevadm'):
            return 0
        argv = [self.device.image if item == self.device.path else item for item in argv]
        return subprocess.run([shutil.which(tool), *argv[1:]], input=stdin, text=True, capture_output=True, timeout=timeout,
                              pass_fds=pass_fds).returncode


class Base(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(); self.addCleanup(self.tmp.cleanup)
        self.base = os.path.join(self.tmp.name, 'run'); os.mkdir(self.base, 0o700)

    def device_for(self, case):
        image = os.path.join(self.tmp.name, 'disk.img')
        if isinstance(case.disk, RawDisk):
            with open(image, 'wb') as stream:
                stream.truncate(case.disk.device['size'])
                for offset, raw in case.disk.blocks().items():
                    stream.seek(offset); stream.write(raw)
        else:
            image_of(case.disk, image)
        write_shrunk_volumes(case, image)
        return ImageDevice(image, case.snapshot['device'], case.snapshot['logicalSectorBytes'])

    def run_program(self, case, device, runner, upto=None):
        """Every table step in order (file-system steps change no table); returns the answers."""
        program = case.program(); answers = []
        for k, step in enumerate(case.steps[:upto]):
            if step['kind'] in gpt.V2_TABLE_STEPS:
                answers.append(writer.table_step(program, k, device, runner=runner, base=self.base, attempts=1))
        return answers


# ------------------------------------------------------------------ R3

class ProofSpecRebuildsThePlan(unittest.TestCase):
    def test_only_the_resolved_plan_has_a_spec(self):
        case = proof_test.Approved(fixture_disk(), MIXED_OPS)
        self.assertEqual(gpt.request_from_plan_v2(case.plan)['operations'], gpt.manual_request_v2(request(MIXED_OPS))['operations'])
        # Rebuilding proves the plan is a resolution of some request on this snapshot (which request is the
        # helper's binding): a row no request resolves to is refused.
        tampered = {
            'type': lambda p: next(r for r in p['partitions'] if r['operation'] == 'create').update(typeGuid=gpt.ESP_TYPE),
            'attributes': lambda p: next(r for r in p['partitions'] if r['operation'] == 'create').update(attributesHex='0' * 15 + '4'),
            'create number': lambda p: p['partitions'][-1].update(number=9),
            'old end': lambda p: next(r for r in p['partitions'] if r['operation'] == 'resize').update(oldEndSector=335544318),
            'keep guid': lambda p: p['partitions'][0].update(partitionGuid=guid_of(77)),
            'removed': lambda p: p['removed'].append(dict(case.snapshot['partitions'][3], name='x')),
            'fingerprint': lambda p: p.update(tableFingerprint='0' * 64),
            'unaligned create': lambda p: next(r for r in p['partitions'] if r['operation'] == 'create').update(startSector=210763777),
            'unknown op': lambda p: p['partitions'][0].update(operation='move')}
        for name, change in tampered.items():
            plan = copy.deepcopy(case.plan); change(plan)
            with self.subTest(name), self.assertRaisesRegex(ValueError, 'Plan does not belong to this snapshot'):
                gpt.proof_spec_v2(case.snapshot, plan, case.alloc)
        for junk in (None, [], 'plan', {'schemaVersion': 2}, dict(case.plan, partitions=None), dict(case.plan, newTable='no')):
            with self.subTest(junk=str(junk)[:20]), self.assertRaisesRegex(ValueError, 'Plan does not belong to this snapshot'):
                gpt.proof_spec_v2(case.snapshot, junk, case.alloc)
        with self.assertRaisesRegex(ValueError, 'Plan does not belong to this snapshot'):
            gpt.proof_spec_v2(case.snapshot, case.plan, {'diskGuid': None, 'partitions': {}})
        with self.assertRaisesRegex(ValueError, 'Plan does not belong to this snapshot'):
            gpt.proof_spec_v2(dict(case.snapshot, schemaVersion=1), case.plan, case.alloc)

    def test_defensive_checks_behind_the_rebuild(self):
        # These rows can only reach the unchecked core; each check must still refuse them.
        case = proof_test.Approved(fixture_disk(), DELETE_OPS); s = case.snapshot
        plan = copy.deepcopy(case.plan); plan['removed'][0]['name'] = 'not the snapshot'
        with self.assertRaisesRegex(ValueError, "Removed entry is not the snapshot's"):
            gpt._proof_spec_v2(s, plan, case.alloc)
        plan = copy.deepcopy(case.plan); plan['removed'].append(plan['removed'][0])
        with self.assertRaisesRegex(ValueError, "Removed entry is not the snapshot's"):
            gpt._proof_spec_v2(s, plan, case.alloc)
        mixed = proof_test.Approved(fixture_disk(), MIXED_OPS)
        for change in ({'startSector': 1083393}, {'partitionGuid': guid_of(77)}, {'oldEndSector': 1}):
            plan = copy.deepcopy(mixed.plan); next(r for r in plan['partitions'] if r['operation'] == 'resize').update(change)
            with self.subTest(change=change), self.assertRaisesRegex(ValueError, "Plan row is not the snapshot's"):
                gpt._proof_spec_v2(mixed.snapshot, plan, mixed.alloc)
        plan = copy.deepcopy(mixed.plan); plan['partitions'].append(next(dict(r) for r in plan['partitions'] if r['operation'] == 'resize'))
        with self.assertRaisesRegex(ValueError, 'Slot owned twice'):
            gpt._proof_spec_v2(mixed.snapshot, plan, mixed.alloc)
        plan = copy.deepcopy(mixed.plan); next(r for r in plan['partitions'] if r['operation'] == 'create')['number'] = 1
        with self.assertRaises(ValueError):
            gpt._proof_spec_v2(mixed.snapshot, plan, mixed.alloc)
        # New table: the layout it would write is validated (overlapping creates are not a table).
        table = proof_test.Approved(fixture_disk(), NEW_TABLE_OPS, True, guid_of(1000))
        plan = copy.deepcopy(table.plan); plan['partitions'][1]['startSector'] = plan['partitions'][0]['endSector']
        with self.assertRaisesRegex(ValueError, 'Overlapping GPT entries'):
            gpt._proof_spec_v2(table.snapshot, plan, table.alloc)
        plan = copy.deepcopy(table.plan); plan['partitions'][0]['startSector'] = 1
        with self.assertRaises(ValueError):
            gpt._proof_spec_v2(table.snapshot, plan, table.alloc)

    def test_an_edited_subvolume_list_travels_with_the_plan(self):
        # Phase 2a / E: the list is part of the resolved plan; the spec, program and writer ignore it otherwise.
        ops = [ESP_KEEP, create(164864, 1024, 'ext4', '/boot'), create(165888, 40960, 'btrfs', '/')]
        listed = [{'name': 'root', 'mountPoint': '/', 'compress': None}, {'name': 'data', 'mountPoint': '/srv', 'compress': 'zstd'}]
        edited, plain = Case(fixture_disk(), ops, subvolumes=listed), Case(fixture_disk(), ops)
        self.assertEqual(edited.plan['subvolumes'], listed)
        self.assertEqual({k: v for k, v in edited.plan.items() if k != 'subvolumes'}, plain.plan)
        self.assertEqual((edited.spec, edited.steps), (plain.spec, plain.steps))
        self.assertEqual(gpt.request_from_plan_v2(edited.plan)['subvolumes'], listed)
        edited.program()
        # A non-canonical list is no resolution of any request (another valid list is another plan: the approval binds it).
        for change in (lambda p: p['subvolumes'].reverse(), lambda p: p.update(subvolumes=[]),
                       lambda p: p['subvolumes'][1].update(mountPoint='/srv/')):
            plan = copy.deepcopy(edited.plan); change(plan)
            with self.subTest(plan['subvolumes']), self.assertRaisesRegex(ValueError, 'Plan does not belong to this snapshot'):
                gpt.proof_spec_v2(edited.snapshot, plan, edited.alloc)

    def test_owned_slot_beyond_the_entry_array_is_refused(self):
        disk = fixture_disk(); spec = {'schemaVersion': 2, 'newTable': False,
                                       'slots': [{'number': 129, 'mask': 'entry', 'before': None, 'after': 'a' * 64}]}
        with self.assertRaisesRegex(ValueError, 'Owned slot outside the GPT entry array'):
            disk.v2(spec)


# ------------------------------------------------------------------ the program

class Program(unittest.TestCase):
    def kinds(self, steps):
        return [(s['kind'], s.get('number', s.get('numbers'))) for s in steps]

    def test_step_order(self):
        self.assertEqual(self.kinds(Case(fixture_disk(), MIXED_OPS).steps),
                         [('shrink', 3), ('entry', 3), ('entry', 2), ('create', [5, 6, 7, 8]),
                          ('format', 2), ('format', 5), ('format', 6), ('format', 7), ('format', 8)])
        self.assertEqual(self.kinds(Case(fixture_disk(), REUSE_OPS).steps),
                         [('delete', [2, 3]), ('create', [2, 3, 5]), ('format', 2), ('format', 3), ('format', 5)])
        # Several shrinks, each its own file-system step and entry; then the table change; then the grows; then creates.
        case = Case(multi_disk(), MULTI_OPS)
        self.assertEqual(self.kinds(case.steps),
                         [('shrink', 2), ('entry', 2), ('shrink', 3), ('entry', 3), ('entry', 4), ('grow', 4),
                          ('create', [5, 6]), ('format', 5), ('format', 6)])
        shrink = case.steps[0]
        self.assertEqual(shrink, {'kind': 'shrink', 'number': 2, 'fileSystem': 'ext4', 'targetBytes': 20 * GIB,
                                  'inspectionFingerprint': 'a' * 64})
        self.assertEqual(case.steps[5], {'kind': 'grow', 'number': 4, 'fileSystem': 'xfs', 'oldBytes': 20 * GIB})
        # Deletes come first, so a grow may take the space a delete frees.
        self.assertEqual(self.kinds(Case(multi_disk(), GROW_INTO_DELETED_OPS).steps),
                         [('delete', [3]), ('entry', 2), ('grow', 2), ('create', [3]), ('format', 3)])
        self.assertEqual(self.kinds(Case(fixture_disk(), NEW_TABLE_OPS, True).steps),
                         [('table', None), ('format', 1), ('format', 2), ('format', 3)])
        self.assertEqual(self.kinds(Case(RawDisk(), NEW_TABLE_OPS, True).steps),
                         [('table', None), ('format', 1), ('format', 2), ('format', 3)])

    def test_states_between_steps(self):
        case = Case(fixture_disk(), REUSE_OPS)
        self.assertEqual(case.states, [{2: 'before', 3: 'before', 5: 'before'}, {2: 'empty', 3: 'empty', 5: 'before'}]
                         + [{2: 'after', 3: 'after', 5: 'after'}] * 4)
        case = Case(fixture_disk(), DELETE_OPS)
        self.assertEqual(case.states[1], {2: 'empty', 3: 'after'})  # 3 is deleted for good
        case = Case(multi_disk(), MULTI_OPS)
        self.assertEqual([case.states[k][2] for k in range(3)], ['before', 'before', 'after'])
        self.assertEqual(case.states[-1], {n: 'after' for n in case.states[-1]})
        self.assertEqual(Case(RawDisk(), NEW_TABLE_OPS, True).states, ['before', 'after', 'after', 'after', 'after'])

    def test_every_intermediate_table_is_free_of_overlaps_and_keeps_the_rest(self):
        case = Case(multi_disk(), GROW_INTO_DELETED_OPS)
        steps = copy.deepcopy(case.steps)
        # The grow written before the delete would overlap 3.
        with self.assertRaisesRegex(ValueError, 'Intermediate table overlaps'):
            gpt.executor_states_v2(case.snapshot, case.plan, case.alloc, [steps[1], steps[0], *steps[2:]])
        mixed = Case(fixture_disk(), MIXED_OPS)
        # A create before the shrink's entry lands on the old extent.
        order = [mixed.steps[3], *mixed.steps[:3], *mixed.steps[4:]]
        with self.assertRaisesRegex(ValueError, 'Intermediate table overlaps'):
            gpt.executor_states_v2(mixed.snapshot, mixed.plan, mixed.alloc, order)
        for name, steps in {
                'touches an untouched slot': [{'kind': 'delete', 'numbers': [4]}, *mixed.steps],
                'skips an entry': [s for s in mixed.steps if s != {'kind': 'entry', 'number': 2}],
                'never creates': [s for s in mixed.steps if s['kind'] != 'create'],
                'deletes twice': [{'kind': 'delete', 'numbers': [2]}] * 2,
                'unknown kind': [{'kind': 'move', 'number': 2}],
                'extra key': [dict(mixed.steps[0], extra=1)],
                'table step on an existing table': [{'kind': 'table'}, *mixed.steps]}.items():
            with self.subTest(name), self.assertRaises(ValueError):
                gpt.executor_states_v2(mixed.snapshot, mixed.plan, mixed.alloc, steps)
        table = Case(fixture_disk(), NEW_TABLE_OPS, True)
        with self.assertRaises(ValueError):
            gpt.executor_states_v2(table.snapshot, table.plan, table.alloc, table.steps[1:] + table.steps[:1])

    def test_shrink_facts_must_match_the_plan(self):
        case = Case(fixture_disk(), MIXED_OPS); good = shrinks_for(case.plan)
        for bad in ({}, {3: dict(good[3], targetBytes=good[3]['targetBytes'] + MIB)}, {3: dict(good[3], inspectionFingerprint='x')},
                    {**good, 2: good[3]}, {3: {**good[3], 'extra': 1}}, None):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                gpt.executor_steps_v2(case.snapshot, case.plan, case.alloc, bad)
        self.assertEqual(gpt.shrinks_of_steps_v2(case.steps), good)

    def test_sfdisk_scripts(self):
        case = Case(fixture_disk(), MIXED_OPS)
        common = ['sfdisk', '--sector-size', '512', '--no-reread', '--no-tell-kernel', '--wipe', 'never', '--wipe-partitions', 'never']
        self.assertEqual(gpt.sfdisk_step_v2(case.snapshot, case.plan, case.alloc, case.steps, 1, 'T'),
                         (common + ['-N', '3', 'T'], 'start=1083392, size=209715200\n'))
        # A format rewrites type and attributes (hidden = GUID:62) and, when set, the name.
        self.assertEqual(gpt.sfdisk_step_v2(case.snapshot, case.plan, case.alloc, case.steps, 2, 'T'),
                         (common + ['-N', '2', 'T'],
                          'start=1050624, size=32768, type=0fc63daf-8483-4772-8e79-3d69d8477de4, attrs="GUID:62", name="spare"\n'))
        argv, script = gpt.sfdisk_step_v2(case.snapshot, case.plan, case.alloc, case.steps, 3, 'T')
        self.assertEqual(argv, common + ['--append', 'T'])
        self.assertEqual(script.splitlines()[1], '6 : start=212895744, size=83886080, type=0fc63daf-8483-4772-8e79-3d69d8477de4, '
                         f'uuid={guid_of(6)}, name="Ro ASD root", attrs=""')
        reuse = Case(fixture_disk(), REUSE_OPS)
        self.assertEqual(gpt.sfdisk_step_v2(reuse.snapshot, reuse.plan, reuse.alloc, reuse.steps, 0, 'T'),
                         (common + ['--delete', 'T', '2', '3'], None))
        table = Case(fixture_disk(4096), NEW_TABLE_OPS, True)
        argv, script = gpt.sfdisk_step_v2(table.snapshot, table.plan, table.alloc, table.steps, 0, 'T')
        self.assertEqual(argv, ['sfdisk', '--sector-size', '4096', *common[3:], 'T'])
        self.assertEqual(script.splitlines()[:7], ['label: gpt', f'label-id: {guid_of(1000)}', 'first-lba: 6',
                                                   f"last-lba: {table.plan['lastUsableSector']}", 'table-length: 128',
                                                   'sector-size: 4096', 'unit: sectors'])
        self.assertTrue(script.splitlines()[7].startswith('1 : start=256, size=153600, type=c12a7328'))
        with self.assertRaisesRegex(ValueError, 'Not a table step'):
            gpt.sfdisk_step_v2(case.snapshot, case.plan, case.alloc, case.steps, 0, 'T')
        self.assertEqual(gpt._sfdisk_attrs('8000000000000004'), 'LegacyBIOSBootable GUID:63')
        for bad in ('0000000000000008', ):
            with self.assertRaises(ValueError):
                gpt._sfdisk_attrs(bad)
        for bad in ('a"b', 'x\ny', 'é', ' lead'):
            with self.assertRaises(ValueError):
                gpt._sfdisk_name(bad)


@unittest.skipUnless(SFDISK, 'sfdisk is not installed')
class RealSfdiskOnImages(Base):
    """The exact scripts, run by the real sfdisk on sparse image files, leave the proven tables."""

    def check(self, case):
        device = self.device_for(case); runner = Runner(device)
        program = case.program()
        for k, step in enumerate(case.steps):
            if step['kind'] in gpt.V2_TABLE_STEPS:
                self.assertEqual(writer.table_step(program, k, device, runner=runner, base=self.base, attempts=1),
                                 {'step': k, 'state': 'after'})
            self.assertTrue(program.matches(device.proof(case.spec), k + 1), (k, step))
        self.assertEqual(os.listdir(self.base), [])  # every dry-run image is gone
        return device, runner

    def test_programs(self):
        for name, case in {'mixed': lambda: Case(fixture_disk(), MIXED_OPS), 'reuse': lambda: Case(fixture_disk(), REUSE_OPS),
                           'delete': lambda: Case(fixture_disk(), DELETE_OPS), 'multi': lambda: Case(multi_disk(), MULTI_OPS),
                           'grow into deleted': lambda: Case(multi_disk(), GROW_INTO_DELETED_OPS),
                           'mixed 4k': lambda: Case(fixture_disk(4096), proof_test.MIXED_OPS)}.items():
            with self.subTest(name):
                case = case(); _, runner = self.check(case)
                writes = [call for call in runner.calls if call[0] == 'sfdisk']
                # Each table step: the dry run on the image, then the same script on the device.
                self.assertEqual([where for _, where, _ in writes], ['image', 'device'] * (len(writes) // 2))
                self.assertEqual([s for _, _, s in writes][::2], [s for _, _, s in writes][1::2])

    @unittest.skipUnless(WIPEFS, 'wipefs is not installed')
    def test_new_tables(self):
        for case in (Case(fixture_disk(), NEW_TABLE_OPS, True), Case(RawDisk(), NEW_TABLE_OPS, True),
                     Case(fixture_disk(4096), NEW_TABLE_OPS, True)):
            with self.subTest(sector=case.snapshot['logicalSectorBytes'], table=case.snapshot['partitionTable']):
                device, runner = self.check(case)
                self.assertEqual(device.zeroed, [MIB])  # on the held exclusive descriptor (ImageDevice asserts it)
                order = [(tool, where) for tool, where, _ in runner.calls if tool in ('sfdisk', 'wipefs')]
                self.assertEqual(order, [('sfdisk', 'image'), ('wipefs', 'device'), ('sfdisk', 'device')])
                self.assertEqual(gpt.layout_digest(device.proof(None)), case.spec['after'])


# ------------------------------------------------------------------ the table writer

@unittest.skipUnless(SFDISK and WIPEFS, 'sfdisk/wipefs are not installed')
class TableWriter(Base):
    def test_each_proof_failure_stops_before_the_next_write(self):
        case = Case(fixture_disk(), MIXED_OPS)
        # Not in the state before the step (step 2 asked first, or the table drifted): nothing runs.
        for k, change in ((2, None), (1, lambda d: d.put(dict(d.row(4), name='moved')))):
            device = self.device_for(case); runner = Runner(device)
            if change:
                disk = copy.deepcopy(case.disk); change(disk); image_of(disk, device.image)
            before = device.digest()
            with self.subTest(k=k), self.assertRaises(writer.Unchanged):
                writer.table_step(case.program(), k, device, runner=runner, base=self.base, attempts=1)
            self.assertEqual((runner.calls, device.digest()), ([], before))
        # The dry run fails or leaves another table: the device is never written.
        for fail in ({('sfdisk', 'image'): 1}, ):
            device = self.device_for(case); runner = Runner(device, fail); before = device.digest()
            with self.assertRaises(writer.Unchanged):
                writer.table_step(case.program(), 1, device, runner=runner, base=self.base, attempts=1)
            self.assertEqual(([w for _, w, _ in runner.calls], device.digest()), (['image'], before))
        # A script that leaves another provable table (an unexpected end, a no-op, a name of an untouched slot).
        for script in ('-N 3', 'start=1083392, size=209713152\n'), ('-N 3', 'start=1083392, size=334460928\n'), ('-N 4', 'name="x"\n'):
            device = self.device_for(case); runner = Runner(device); before = device.digest()
            wrong = lambda *a, script=script: ('sfdisk --sector-size 512 --no-reread --no-tell-kernel --wipe never --wipe-partitions never'
                                               .split() + script[0].split() + [a[-1]], script[1])
            with self.subTest(script=script), mock.patch.object(writer.gpt, 'sfdisk_step_v2', side_effect=wrong), \
                    self.assertRaises(writer.Unchanged):
                writer.table_step(case.program(), 1, device, runner=runner, base=self.base, attempts=1)
            self.assertEqual(([w for _, w, _ in runner.calls], device.digest()), (['image'], before))
        self.assertEqual(os.listdir(self.base), [])
        # The write fails, or the kernel/proof does not show the planned table afterwards: an error, never Unchanged.
        for fail in ({('sfdisk', 'device'): 1}, {('partprobe', 'device'): 1}, {('udevadm', 'image'): 1}):
            device = self.device_for(case); runner = Runner(device, fail)
            with self.subTest(fail=fail), self.assertRaises(ValueError) as raised:
                writer.table_step(case.program(), 1, device, runner=runner, base=self.base, attempts=1)
            self.assertNotIsInstance(raised.exception, writer.Unchanged)
        device = self.device_for(case); runner = Runner(device)
        with mock.patch.object(device, 'proof', side_effect=[device.proof(case.spec)] * 3 + [ValueError('kernel')] * 2), \
                self.assertRaisesRegex(ValueError, 'Disk does not show the planned table'):
            writer.table_step(case.program(), 1, device, runner=runner, base=self.base, attempts=2)

    def test_a_busy_disk_is_reported_as_unchanged(self):
        # Final fixes G5: the exclusive open comes before the first write, so a disk something holds (EBUSY) is
        # 'nothing written' (Unchanged), never the misleading 'the table may have changed'.
        case = Case(fixture_disk(), MIXED_OPS)
        device = self.device_for(case); runner = Runner(device); before = device.digest()
        with mock.patch.object(device, 'exclusive', side_effect=OSError(errno.EBUSY, 'busy')), \
                self.assertRaises(writer.Unchanged):
            writer.table_step(case.program(), 1, device, runner=runner, base=self.base, attempts=1)
        self.assertEqual(([w for _, w, _ in runner.calls], device.digest()), (['image'], before))
        @contextlib.contextmanager
        def held():
            raise OSError(errno.EBUSY, 'busy')
            yield  # pragma: no cover
        with mock.patch.object(device, 'exclusive', held), self.assertRaises(writer.Unchanged):
            writer.table_step(case.program(), 1, device, runner=runner, base=self.base, attempts=1)
        self.assertEqual(device.digest(), before)

    def test_crash_points_never_reapply_a_step(self):
        """A run stopped after any table step leaves a table only the next step accepts; the old request no
        longer admits (its tableFingerprint is gone)."""
        case = Case(multi_disk(), MULTI_OPS); table_steps = [k for k, s in enumerate(case.steps) if s['kind'] in gpt.V2_TABLE_STEPS]
        for done in range(len(table_steps) + 1):
            device = self.device_for(case); runner = Runner(device); program = case.program()
            for k in table_steps[:done]:
                writer.table_step(program, k, device, runner=runner, base=self.base, attempts=1)
            for k in table_steps:
                if k in table_steps[done:done + 1]:
                    continue
                before = device.digest()
                with self.subTest(done=done, k=k), self.assertRaises(writer.Unchanged):
                    writer.table_step(program, k, device, runner=Runner(device), base=self.base, attempts=1)
                self.assertEqual(device.digest(), before)
            now = gpt.verified_disk(device.read, device.device, 512)
            self.assertEqual(now['tableFingerprint'] == case.snapshot['tableFingerprint'], done == 0)

    def test_new_table_writes_only_after_its_dry_run(self):
        case = Case(fixture_disk(), NEW_TABLE_OPS, True)
        device = self.device_for(case); runner = Runner(device, {('sfdisk', 'image'): 1}); before = device.digest()
        with self.assertRaises(writer.Unchanged):
            writer.table_step(case.program(), 0, device, runner=runner, base=self.base, attempts=1)
        self.assertEqual((device.zeroed, device.digest()), ([], before))
        device = self.device_for(case); runner = Runner(device, {('wipefs', 'device'): 1})
        with self.assertRaisesRegex(ValueError, 'Disk signatures could not be wiped'):
            writer.table_step(case.program(), 0, device, runner=runner, base=self.base, attempts=1)
        self.assertNotIn(('sfdisk', 'device'), [(t, w) for t, w, _ in runner.calls])

    def test_device_writes_go_through_the_held_exclusive_descriptor_and_are_never_killed(self):
        # Task 4b F4/F5: wipefs and sfdisk reach the disk only as /proc/self/fd/N of one O_EXCL descriptor held
        # from the zeroing to the end of the write (pass_fds), without a timeout; the dry run keeps its timeout
        # and the rescan its own; partprobe names the disk after the descriptor is closed.
        for case in (Case(fixture_disk(), MIXED_OPS), Case(fixture_disk(), NEW_TABLE_OPS, True)):
            device = self.device_for(case); runner = Runner(device); program = case.program()
            k = next(k for k, s in enumerate(case.steps) if s['kind'] in gpt.V2_TABLE_STEPS)
            writer.table_step(program, k, device, runner=runner, base=self.base, attempts=1)
            self.assertEqual(len(device.held), 1)
            target = '/proc/self/fd/%d' % device.held[0]
            on_device = [(argv, timeout, fds) for argv, timeout, fds in runner.argvs if argv[0] in ('sfdisk', 'wipefs') and target in argv]
            self.assertEqual([argv[0] for argv, _, _ in on_device], (["wipefs"] if case.spec["newTable"] else []) + ["sfdisk"])
            for argv, timeout, fds in on_device:
                self.assertEqual((timeout, fds, device.path in argv), (None, (device.held[0],), False))
            if case.spec["newTable"]:
                self.assertEqual(on_device[0][0], ["wipefs", "--force", "-a", target])
            dry = [(argv, timeout) for argv, timeout, _ in runner.argvs if argv[0] == 'sfdisk' and target not in argv]
            self.assertEqual([timeout for _, timeout in dry], [writer.SFDISK_TIMEOUT])
            rescan = [(argv, timeout) for argv, timeout, _ in runner.argvs if argv[0] in ('partprobe', 'udevadm')]
            self.assertEqual(rescan, [(['partprobe', '/dev/vda'], writer.RESCAN_TIMEOUT), (['udevadm', 'settle'], writer.RESCAN_TIMEOUT)])
        self.assertIsNone(writer.WRITE_TIMEOUT)

    def test_shrunk_volume_must_fit_the_new_entry_before_it_is_written(self):
        # Task 4b F6: the entry of a shrunk slot is written only when the file system's own super block, re-read
        # on the held descriptor, ends inside the new entry; otherwise nothing is written (Unchanged) and the disk
        # stays 'shrink done, entry not written' (crash table: resumable, refused as dirty by a new admission).
        btrfs_ops = [ESP_KEEP, resize(2, 20480, 'btrfs', '/srv'), create(20993, 18432, 'btrfs', '/'), create(39425, 1024, 'ext4', '/boot')]
        for ops, number, fs in ((MULTI_OPS, 2, 'ext4'), (MULTI_OPS, 3, 'ntfs'), (btrfs_ops, 2, 'btrfs')):
            case = Case(multi_disk(), ops)
            k = next(k for k, s in enumerate(case.steps) if s['kind'] == 'entry' and s['number'] == number)
            self.assertEqual(case.steps[k - 1], dict(case.steps[k - 1], kind='shrink', number=number, fileSystem=fs))
            target = case.steps[k - 1]['targetBytes']
            for volume, fits in ((target, True), (target - 4 * MIB, True), (target + 4096, False), (2 * target, False)):
                device = self.device_for(case); runner = Runner(device); program = case.program()
                for j in range(k):
                    if case.steps[j]['kind'] in gpt.V2_TABLE_STEPS:
                        writer.table_step(program, j, device, runner=runner, base=self.base, attempts=1)
                write_shrunk_volumes(case, device.image, lambda s: volume if s['number'] == number else s['targetBytes'])
                before = device.digest(); runner = Runner(device)
                with self.subTest(fs=fs, volume=volume):
                    if fits:
                        self.assertEqual(writer.table_step(program, k, device, runner=runner, base=self.base, attempts=1),
                                         {'step': k, 'state': 'after'})
                    else:
                        with self.assertRaisesRegex(writer.Unchanged, 'does not fit'):
                            writer.table_step(program, k, device, runner=runner, base=self.base, attempts=1)
                        self.assertEqual(([w for t, w, _ in runner.calls if t == 'sfdisk'], device.digest()), (['image'], before))
        # No super block of that file system at the slot's start (wiped, another one): refused the same way.
        case = Case(multi_disk(), MULTI_OPS); device = self.device_for(case); program = case.program()
        k = next(k for k, s in enumerate(case.steps) if s['kind'] == 'entry')
        start = case.disk.row(2)['startSector'] * 512
        with open(device.image, 'r+b') as stream:
            stream.seek(start); stream.write(bytes(2 * MIB))
        before = device.digest()
        with self.assertRaises(writer.Unchanged):
            writer.table_step(program, k, device, runner=Runner(device), base=self.base, attempts=1)
        self.assertEqual(device.digest(), before)

    def test_shrunk_volume_reread_drops_whole_pages_around_the_super_block(self):
        # Phase 2a G1: posix_fadvise(DONTNEED) drops whole pages only; the 512-byte NTFS boot sector at 0 and the ext4
        # super block at 1024 cover no whole 4 KiB page, so the dropped range is widened to page boundaries.
        btrfs_ops = [ESP_KEEP, resize(2, 20480, 'btrfs', '/srv'), create(20993, 18432, 'btrfs', '/'), create(39425, 1024, 'ext4', '/boot')]
        for ops, number, fs in ((MULTI_OPS, 2, 'ext4'), (MULTI_OPS, 3, 'ntfs'), (btrfs_ops, 2, 'btrfs')):
            case = Case(multi_disk(), ops)
            k = next(k for k, s in enumerate(case.steps) if s['kind'] == 'entry' and s['number'] == number)
            device = self.device_for(case); runner = Runner(device); program = case.program()
            for j in range(k):
                if case.steps[j]['kind'] in gpt.V2_TABLE_STEPS:
                    writer.table_step(program, j, device, runner=runner, base=self.base, attempts=1)
            advised, read = [], []
            real_pread = os.pread
            def pread(fd, length, offset):
                read.append((offset, length)); return real_pread(fd, length, offset)
            def fadvise(fd, offset, length, advice):
                self.assertEqual(advice, os.POSIX_FADV_DONTNEED); advised.append((offset, length))
            fd = os.open(device.image, os.O_RDONLY)
            try:
                with mock.patch.object(writer.os, 'posix_fadvise', fadvise), mock.patch.object(writer.os, 'pread', pread):
                    writer.shrunk_volume_fits(program, k, fd)
            finally:
                os.close(fd)
            with self.subTest(fs=fs):
                self.assertEqual(len(advised), len(read))
                self.assertGreaterEqual(writer.FADVISE_PAGE, 4096)
                for (first, length), (offset, size) in zip(advised, read):
                    self.assertEqual((first % writer.FADVISE_PAGE, length % writer.FADVISE_PAGE), (0, 0))
                    self.assertTrue(length > 0 and first <= offset and offset + size <= first + length, (first, length, offset, size))
                    self.assertLess(offset - first, writer.FADVISE_PAGE)
                    self.assertLess(first + length - (offset + size), writer.FADVISE_PAGE)

    def test_a_refusal_whose_held_descriptor_check_fails_reports_a_changed_disk(self):
        # Phase 2a G2, final review (c): on a refusal the held descriptor is closed, which runs exclusive()'s
        # after-body identity check. The refusal alone is Unchanged; a failing identity check (or close) means the
        # disk may have changed under us, so it is a plain error (writer exit 2), as before G2. Nothing is written.
        case = Case(multi_disk(), MULTI_OPS); device = self.device_for(case); program = case.program()
        k = next(k for k, s in enumerate(case.steps) if s['kind'] == 'entry')
        for j in range(k):
            if case.steps[j]['kind'] in gpt.V2_TABLE_STEPS:
                writer.table_step(program, j, device, runner=Runner(device), base=self.base, attempts=1)
        write_shrunk_volumes(case, device.image, lambda s: 2 * s['targetBytes'])
        @contextlib.contextmanager
        def held():
            fd = os.open(device.image, os.O_RDWR | os.O_CLOEXEC); device.held.append(fd)
            try:
                yield fd
                raise ValueError('Disk identity changed')
            finally:
                os.close(fd)
        before = device.digest(); runner = Runner(device)
        with mock.patch.object(device, 'exclusive', held), self.assertRaises(Exception) as raised:
            writer.table_step(program, k, device, runner=runner, base=self.base, attempts=1)
        self.assertNotIsInstance(raised.exception, writer.Unchanged)
        self.assertEqual(([w for t, w, _ in runner.calls if t == 'sfdisk'], device.digest()), (['image'], before))
        # The same refusal with a passing check stays Unchanged.
        @contextlib.contextmanager
        def held_ok():
            fd = os.open(device.image, os.O_RDWR | os.O_CLOEXEC); device.held.append(fd)
            try:
                yield fd
            finally:
                os.close(fd)
        with mock.patch.object(device, 'exclusive', held_ok), self.assertRaisesRegex(writer.Unchanged, 'does not fit'):
            writer.table_step(program, k, device, runner=runner, base=self.base, attempts=1)
        self.assertEqual(device.digest(), before)
        # main: the changed-disk error is exit 2 with no answer; the plain refusal exit 3 'unchanged'.
        for factory, code in ((held, 2), (held_ok, 3)):
            out = io.StringIO()
            # main's root check sees 0; the run directory's owner check afterwards sees the real user.
            uids = [0] + [os.geteuid()] * 64
            with mock.patch.object(writer.os, 'geteuid', side_effect=uids), \
                    mock.patch.object(writer, 'Program', return_value=program), \
                    mock.patch.object(writer, 'Device', return_value=device), \
                    mock.patch.object(device, 'exclusive', factory), \
                    mock.patch.object(writer, 'table_step', functools.partial(writer.table_step, runner=runner,
                                                                              base=self.base, attempts=1)):
                self.assertEqual(writer.main(['--table', str(k), '/dev/vda', '{}'], io.BytesIO(b'{}'), out), code)
            self.assertEqual(out.getvalue(), '' if code == 2 else json.dumps({'step': k, 'refusal': 'unchanged'},
                                                                              separators=(',', ':')) + '\n')

    def test_run_never_kills_a_write_without_timeout(self):
        with mock.patch.object(writer.subprocess, 'Popen') as popen:
            popen.return_value.communicate.return_value = ('', '')
            popen.return_value.returncode = 0
            self.assertEqual(writer.run(['sfdisk', '/proc/self/fd/7'], 'x', None, pass_fds=(7,)), 0)
        self.assertEqual(popen.return_value.communicate.call_args.kwargs, {'timeout': None})
        self.assertEqual(popen.call_args.kwargs['pass_fds'], (7,))
        popen.return_value.kill.assert_not_called()

    def test_exclusive_descriptor_is_checked_before_and_after_the_body(self):
        disk = writer.Device('/dev/vda', {'path': '/dev/vda', 'majorMinor': '252:0', 'size': 1, 'diskSequence': 3})
        with mock.patch.object(writer.os, 'open', return_value=41) as opened, mock.patch.object(writer.os, 'close') as closed, \
                mock.patch.object(writer.gpt, 'fd_geometry') as geometry:
            with disk.exclusive() as fd:
                self.assertEqual((fd, geometry.call_count), (41, 1))
            self.assertEqual(geometry.call_count, 2)
        self.assertTrue(opened.call_args.args[1] & os.O_EXCL and opened.call_args.args[1] & os.O_RDWR)
        closed.assert_called_once_with(41)
        with mock.patch.object(writer.os, 'open', return_value=41), mock.patch.object(writer.os, 'close') as closed, \
                mock.patch.object(writer.gpt, 'fd_geometry', side_effect=[None, ValueError('changed')]):
            with self.assertRaises(ValueError):
                with disk.exclusive():
                    pass
        closed.assert_called_once_with(41)

    def test_dry_run_directory(self):
        case = Case(fixture_disk(), MIXED_OPS)
        os.chmod(self.base, 0o755)
        with self.assertRaisesRegex(ValueError, 'Unsafe run directory'):
            writer.scratch_directory(self.base)
        os.chmod(self.base, 0o700)
        link = os.path.join(self.tmp.name, 'link'); os.symlink(self.base, link)
        with self.assertRaisesRegex(ValueError, 'Unsafe run directory'):
            writer.scratch_directory(link)
        self.assertEqual(writer.metadata_ranges(case.snapshot), [(0, 2048 * 512), (536870879 * 512, 33 * 512)])
        self.assertEqual(writer.metadata_ranges(RawDisk().v2(kernel={})), [])


class ShrunkVolume(unittest.TestCase):
    """Task 4b F6: the volume extent from a file system's own primary super block."""

    def read_of(self, offset, raw, size=4 * MIB):
        image = bytearray(size); image[offset:offset + len(raw)] = raw
        return lambda at, length: bytes(image[at:at + length])

    def test_extent_of_each_file_system(self):
        for fs, sector in (('ntfs', 512), ('ntfs', 4096), ('ext4', 512), ('btrfs', 512), ('btrfs', 4096)):
            with self.subTest(fs=fs, sector=sector):
                self.assertEqual(writer.volume_extent(fs, self.read_of(*volume_super(fs, 3 * MIB, sector)), sector), 3 * MIB)
        big = 20 * 1024 * GIB  # ext4 64bit: the high half of the block count counts
        self.assertEqual(writer.volume_extent('ext4', self.read_of(*volume_super('ext4', big, big=True)), 512), big)
        offset, raw = volume_super('ext4', big, big=True); raw = bytearray(raw); struct.pack_into('<I', raw, 0x60, 0)
        self.assertEqual(writer.volume_extent('ext4', self.read_of(offset, bytes(raw)), 512), big % (4096 << 32))

    def test_anything_else_is_refused(self):
        def changed(fs, at, value, fmt='<Q', sector=512):
            offset, raw = volume_super(fs, 3 * MIB, sector); raw = bytearray(raw)
            if isinstance(value, bytes):
                raw[at:at + len(value)] = value
            else:
                struct.pack_into(fmt, raw, at, value)
            return self.read_of(offset, bytes(raw))
        cases = {'ntfs oem': ('ntfs', changed('ntfs', 3, b'EXFAT   ')), 'ntfs 55aa': ('ntfs', changed('ntfs', 510, b'\0\0')),
                 'ntfs sector size': ('ntfs', changed('ntfs', 11, 4096, '<H')),
                 'ext4 magic': ('ext4', changed('ext4', 56, 0, '<H')), 'ext4 block size': ('ext4', changed('ext4', 24, 7, '<I')),
                 'ext4 empty': ('ext4', changed('ext4', 4, 0, '<I')),
                 'btrfs magic': ('btrfs', changed('btrfs', 64, b'_BHRfS_X')), 'btrfs bytenr': ('btrfs', changed('btrfs', 0x30, 0)),
                 'btrfs devices': ('btrfs', changed('btrfs', 0x88, 2)),
                 'btrfs device larger': ('btrfs', changed('btrfs', 0xd1, 4 * MIB)),
                 'btrfs total larger': ('btrfs', changed('btrfs', 0x70, 4 * MIB)),
                 'zeros': ('ext4', self.read_of(0, b'')), 'xfs': ('xfs', self.read_of(0, b''))}
        for name, (fs, read) in cases.items():
            with self.subTest(name):
                try:
                    extent = writer.volume_extent(fs, read, 512)
                except ValueError:
                    continue
                self.assertGreater(extent, 3 * MIB)  # a larger claim never fits the shrunk entry
        with self.assertRaises(ValueError):
            writer.volume_extent('ext4', lambda at, length: b'', 512)  # short read

    @unittest.skipUnless(shutil.which('mkfs.ext4') and shutil.which('resize2fs') and shutil.which('mkfs.btrfs')
                         and shutil.which('mkntfs'), 'mkfs tools are not installed')
    def test_real_file_systems_on_image_files(self):
        # The offsets match what the real tools write (image files only, never a device).
        with tempfile.TemporaryDirectory() as tmp:
            image = os.path.join(tmp, 'fs.img')
            def fresh(size):
                with open(image, 'wb') as stream:
                    stream.truncate(size)
            def extent():
                fd = os.open(image, os.O_RDONLY)
                try:
                    return writer.volume_extent(fs, lambda at, length: os.pread(fd, length, at), 512)
                finally:
                    os.close(fd)
            quiet = dict(stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True)
            fs = 'ext4'; fresh(256 * MIB)
            subprocess.run(['mkfs.ext4', '-q', '-F', '-b', '4096', image], **quiet)
            self.assertEqual(extent(), 256 * MIB)
            subprocess.run(['resize2fs', image, '200M'], **quiet)
            self.assertEqual(extent(), 200 * MIB)
            fs = 'btrfs'; fresh(256 * MIB)
            subprocess.run(['mkfs.btrfs', '-q', '-f', image], **quiet)
            self.assertEqual(extent(), 256 * MIB)
            fs = 'ntfs'; fresh(64 * MIB)
            subprocess.run(['mkntfs', '-q', '-F', '-Q', '-s', '512', '-p', '0', '-H', '0', '-S', '0', image], **quiet)
            self.assertEqual(extent(), 64 * MIB)


    @unittest.skipUnless(shutil.which('mkntfs') and os.path.exists(ntfs.NTFSRESIZE), 'ntfs-3g tools are not installed')
    def test_real_ntfsresize_leaves_a_volume_that_fits_its_target(self):
        # Phase 2a G3: the shrink CLI's own ntfsresize call (run_resize: -P --size T on /proc/self/fd/N, answered 'y',
        # no sudo, an image file) leaves a volume whose extent (backup boot sector included) fits T, so the F6 check
        # cannot refuse every real NTFS shrink.
        with tempfile.TemporaryDirectory() as tmp:
            image = os.path.join(tmp, 'ntfs.img')
            for target in (40 * MIB, 33 * MIB):  # a fresh volume each time (ntfsresize leaves a scheduled check)
                with open(image, 'wb') as stream:
                    stream.truncate(64 * MIB)
                subprocess.run(['mkntfs', '-q', '-F', '-Q', '-s', '512', '-p', '0', '-H', '0', '-S', '0', image],
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True)
                fd = os.open(image, os.O_RDONLY); log = os.open(os.devnull, os.O_WRONLY)
                try:
                    self.assertEqual(ntfs.run_resize(fd, target, log_fd=log), 0)
                    extent = writer.volume_extent('ntfs', lambda at, length: os.pread(fd, length, at), 512)
                finally:
                    os.close(fd); os.close(log)
                with self.subTest(target=target):
                    self.assertLessEqual(extent, target)
                    self.assertEqual(extent, gpt.fs_volume_bytes('ntfs', target, 512, 4096))


class Approval(unittest.TestCase):
    def test_program_must_be_the_approved_one(self):
        case = Case(fixture_disk(), MIXED_OPS)
        program = case.program()
        self.assertEqual((program.steps, program.states), (case.steps, case.states))
        good = {'snapshot': case.snapshot, 'approval': case.approval()}
        tampered = {
            'steps order': lambda a: a.update(steps=a['steps'][1:] + a['steps'][:1]),
            'fingerprint in a step': lambda a: a['steps'][0].update(inspectionFingerprint='b' * 64 + 'x'),
            'extra format': lambda a: a['steps'].append({'kind': 'format', 'number': 4, 'fileSystem': 'ext4'}),
            'spec': lambda a: a.update(proofSpec=dict(a['proofSpec'], slots=a['proofSpec']['slots'][1:])),
            'no fingerprint': lambda a: a.update(preservationFingerprint=None),
            'allocation': lambda a: a.update(allocationGuids={'diskGuid': None, 'partitions': {}}),
            'plan': lambda a: a['intent']['partitions'][-1].update(gptName='other name'),
            'extra key': lambda a: a.update(extra=1),
            'no reuse verdict': lambda a: a.pop('reusesEspFedora'),
            'reuse verdict not a bool': lambda a: a.update(reusesEspFedora=1),
            # Phase 2a / D: the empty proof belongs to partitions kept at /, /boot or /var only.
            'no kept proof map': lambda a: a.pop('keptFreeBytes'),
            'kept proof not a map': lambda a: a.update(keptFreeBytes=[]),
            'kept proof of a created row': lambda a: a.update(keptFreeBytes={'5': 1})}
        for name, change in tampered.items():
            value = copy.deepcopy(good); change(value['approval'])
            with self.subTest(name), self.assertRaises(ValueError):
                writer.Program(value, '/dev/vda', case.snapshot['device'])
        with self.assertRaises(ValueError):
            writer.Program(good, '/dev/vdb', case.snapshot['device'])
        with self.assertRaises(ValueError):
            writer.Program(dict(good, snapshot=dict(case.snapshot, tableFingerprint='0' * 64)), '/dev/vda', case.snapshot['device'])
        # A different fingerprint in a shrink step is a different (still consistent) program: the shrink CLI checks it.
        value = copy.deepcopy(good); value['approval']['steps'][0]['inspectionFingerprint'] = 'b' * 64
        self.assertEqual(writer.Program(value, '/dev/vda', case.snapshot['device']).steps[0]['inspectionFingerprint'], 'b' * 64)
        # D2: reusing an existing EFI/fedora needs a kept ESP at /boot/efi on an existing table.
        value = copy.deepcopy(good); value['approval']['reusesEspFedora'] = True
        self.assertTrue(writer.Program(value, '/dev/vda', case.snapshot['device']).reuses_esp_fedora)
        self.assertFalse(case.program().reuses_esp_fedora)
        new = Case(fixture_disk(), NEW_TABLE_OPS, True); new.reuses = True
        with self.assertRaisesRegex(ValueError, 'EFI/fedora'):
            new.program()

    def test_kept_system_partitions_carry_exactly_their_empty_proof(self):
        # Phase 2a / D: keptFreeBytes names every partition kept unformatted at /, /boot or /var, nothing else.
        import manual_v2_executor_oracle as oracle
        case = oracle.CASES['keptRoot'](); program = case.program()
        self.assertEqual([s['kind'] for s in program.steps], ['create', 'format', 'format'])
        self.assertNotIn(2, [s.get('number') for s in program.steps])
        for kept in ({}, {'2': 1}, {'2': 1, '4': 1, '1': 1}, {'2': -1, '4': 1}, {'2': True, '4': 1}, {'2': 1.0, '4': 1},
                     {'2': gpt.MAX_BYTES + 1, '4': 1}, {2: 1, 4: 1}):
            case.kept = kept
            with self.subTest(kept=kept), self.assertRaisesRegex(ValueError, 'kept file system proof'):
                case.program()
        case.kept = {'2': 0, '4': gpt.MAX_BYTES}
        case.program()
        # A kept /home or data mount needs none (and may not carry one).
        kept = oracle.CASES['kept'](); kept.program()
        kept.kept = {'2': 1}
        with self.assertRaisesRegex(ValueError, 'kept file system proof'):
            kept.program()

    def test_node_step(self):
        case = Case(multi_disk(), MULTI_OPS); program = case.program()
        disk = mock.Mock(path='/dev/vda'); proof = case.disk.v2(case.spec); disk.proof.return_value = proof
        calls = []
        def descriptor(layout, binding, fd=None):
            calls.append((binding['number'], binding['startSector'], binding['endSector'], fd))
            return '/dev/vda%d' % binding['number'], '252:%d' % binding['number']
        with mock.patch.object(writer.os, 'close'):
            self.assertEqual(writer.node_step(program, 0, disk, descriptor=descriptor, opener=lambda *a: 41),
                             {'step': 0, 'node': '/dev/vda2'})
        # The shrink works on the old extent; node 41 was opened O_EXCL and bound to the same partition.
        p2 = case.disk.row(2)
        self.assertEqual(calls, [(2, p2['startSector'], p2['endSector'], None), (2, p2['startSector'], p2['endSector'], 41)])
        for k in (1, 4):  # an entry step; a grow whose entry is not written yet
            with self.subTest(k=k), self.assertRaises(ValueError):
                writer.node_step(program, k, disk, descriptor=descriptor, opener=lambda *a: 41)
        with mock.patch.object(writer.os, 'close'), self.assertRaisesRegex(ValueError, 'Unexpected partition node'):
            writer.node_step(program, 0, disk, descriptor=lambda *a: ('/dev/vdb2', '1:1'), opener=lambda *a: 41)
        disk.proof.side_effect = [proof, dict(proof, preservationFingerprint='0' * 64)]
        with mock.patch.object(writer.os, 'close'), self.assertRaisesRegex(ValueError, 'Disk changed while the node was resolved'):
            writer.node_step(program, 0, disk, descriptor=descriptor, opener=lambda *a: 41)

    def test_cli_answers(self):
        case = Case(fixture_disk(), MIXED_OPS)
        payload = json.dumps({'snapshot': case.snapshot, 'approval': case.approval()}).encode()
        device = json.dumps(case.snapshot['device'])
        def main(args, data=payload, uid=0):
            out = io.StringIO()
            with mock.patch.object(writer.os, 'geteuid', return_value=uid):
                code = writer.main(args, io.BytesIO(data), out)
            return code, out.getvalue()
        for args in (['--table', '1', '/dev/vda'], ['--write', '1', '/dev/vda', device], ['--table', '-1', '/dev/vda', device],
                     ['--table', '01', '/dev/vda', device], ['--table', '1', 'vda', device]):
            self.assertEqual(main(args), (2, ''))
        refused = (3, '{"step":1,"refusal":"unchanged"}\n')
        self.assertEqual(main(['--table', '1', '/dev/vda', device], uid=1000), refused)
        self.assertEqual(main(['--table', '1', '/dev/vda', device], b'{' * (writer.INPUT_LIMIT + 1)), refused)
        self.assertEqual(main(['--table', '1', '/dev/vda', device], payload.replace(b'"steps"', b'"Steps"')), refused)
        with mock.patch.object(writer, 'table_step', side_effect=writer.Unchanged('x')):
            self.assertEqual(main(['--table', '1', '/dev/vda', device]), refused)
        with mock.patch.object(writer, 'table_step', side_effect=ValueError('written')):
            self.assertEqual(main(['--table', '1', '/dev/vda', device]), (2, ''))
        with mock.patch.object(writer, 'table_step', return_value={'step': 1, 'state': 'after'}):
            self.assertEqual(main(['--table', '1', '/dev/vda', device]), (0, '{"step":1,"state":"after"}\n'))
        with mock.patch.object(writer, 'node_step', side_effect=ValueError('x')):
            self.assertEqual(main(['--node', '0', '/dev/vda', device]), (3, '{"step":0,"refusal":"unchanged"}\n'))
        with mock.patch.object(writer, 'node_step', return_value={'step': 0, 'node': '/dev/vda3'}):
            self.assertEqual(main(['--node', '0', '/dev/vda', device]), (0, '{"step":0,"node":"/dev/vda3"}\n'))
        self.assertEqual(writer.INPUT_LIMIT, gpt.V2_MAX_BACKEND_BYTES)


# ------------------------------------------------------------------ helper

class Helper(admission.Fixture):
    def multi_system(self):
        system = V2System(multi_disk()); snapshot = system.disk.v2()
        system.fs.update({2: 'ext4', 3: 'ntfs'})
        system.facts.update({2: ext4_facts(admission.part_bytes(snapshot, 2)), 3: ntfs_facts(admission.part_bytes(snapshot, 3), 10 * GIB)})
        system.rows.update({4: {'state': 'ok', 'fileSystem': 'xfs'}, 2: {'state': 'ok', 'fileSystem': 'ext4'},
                            3: {'state': 'ok', 'fileSystem': 'ntfs'}})
        return system

    def test_approval_carries_the_program_with_the_shrink_facts(self):
        system = self.multi_system(); backend = mock.Mock(return_value={'installed': True})
        self.run_handle(install_request(system.disk, MULTI_OPS), system, backend=backend)
        approval = backend.call_args.args[0].confirmed_plan
        self.assertEqual([s['kind'] for s in approval['steps']],
                         ['shrink', 'entry', 'shrink', 'entry', 'entry', 'grow', 'create', 'format', 'format'])
        self.assertEqual(approval['steps'][0], {'kind': 'shrink', 'number': 2, 'fileSystem': 'ext4', 'targetBytes': 20 * GIB,
                                                'inspectionFingerprint': 'e' * 64})
        self.assertEqual(approval['steps'][2]['inspectionFingerprint'], 'f' * 64)

    def test_ready_gate_rebuilds_the_program(self):
        system = self.multi_system(); request = self.parse(install_request(system.disk, MULTI_OPS)); device = system.device()
        shrinks = {}
        snapshot, plan, _, reuses = helper.manual_v2_admission(request, system, device, admission.scan_with(), shrinks)
        approval = helper.manual_v2_approval(system, device, snapshot, plan, shrinks, reuses=reuses)
        effective = dataclasses.replace(request, confirmed_plan=approval, source_snapshot=snapshot)
        with mock.patch.object(helper, 'systems_scan', return_value=admission.scan_with()), mock.patch.object(helper, 'refuse_live_target'):
            helper.manual_v2_readmission(effective, system, device)
            # The volume changed since admission (another inspection fingerprint): another program.
            system.facts[2] = dict(system.facts[2], inspectionFingerprint='d' * 64)
            with self.assertRaises(helper.HelperError) as caught:
                helper.manual_v2_readmission(effective, system, device)
            self.assertEqual(caught.exception.code, 'DEVICE_CHANGED')
            system.facts[2] = dict(system.facts[2], inspectionFingerprint='e' * 64)
            tampered = dataclasses.replace(effective, confirmed_plan=dict(approval, steps=approval['steps'][:-1]))
            with self.assertRaises(helper.HelperError) as caught:
                helper.manual_v2_readmission(tampered, system, device)
            self.assertEqual(caught.exception.code, 'DEVICE_CHANGED')

    def test_backend_payload_caps(self):
        v2 = dataclasses.replace(self.parse(install_request(linux_disk(), OLD_LINUX_OPS)), confirmed_plan={'x': 'y' * 100000},
                                 source_snapshot={}, retained_systems=[], boot_menu='hidden')
        confirmed = helper.Device('/dev/vda', '252:0', 1, 11, '/sys')
        self.assertLess(len(helper.backend_payload(v2, confirmed)), gpt.V2_MAX_BACKEND_BYTES)
        with self.assertRaises(helper.HelperError):
            helper.backend_payload(dataclasses.replace(v2, confirmed_plan={'x': 'y' * gpt.V2_MAX_BACKEND_BYTES}), confirmed)
        other = dataclasses.replace(v2, operation='install-replace', manual_v2=None)
        with self.assertRaises(helper.HelperError):
            helper.backend_payload(other, confirmed)  # every other install keeps 8192

    def test_ready_frames(self):
        digest = 'a' * 64
        ready = lambda **extra: json.dumps({'protocolVersion': 1, 'type': 'ready', **extra}).encode()
        self.assertEqual(helper.backend_message(ready(payloadDigest=digest), payload_digest=digest)['payloadDigest'], digest)
        for raw in (ready(payloadDigest='b' * 64), ready(), ready(confirmedPlan={'a': 1}), ready(payloadDigest=digest, confirmedPlan={})):
            with self.assertRaises(helper.HelperError):
                helper.backend_message(raw, payload_digest=digest, confirmed_plan={'a': 1})
        # Without a digest the full echo stays exactly as before.
        self.assertEqual(helper.backend_message(ready(confirmedPlan={'a': 1}), confirmed_plan={'a': 1})['type'], 'ready')
        with self.assertRaises(helper.HelperError):
            helper.backend_message(ready(payloadDigest=digest), confirmed_plan={'a': 1})


# ------------------------------------------------------------------ grow engines and the session

class Grow(unittest.TestCase):
    def test_session_guards_the_grow_writes_like_shrinks(self):
        ntfs_grow = ['-I', '/usr/libexec/ro_installer_ntfs.py', '--grow', '/dev/vda3', str(30 * GIB)]
        self.assertTrue(session.shrink_write('/usr/bin/python3', ntfs_grow))
        self.assertFalse(session.shrink_write('/usr/bin/python3', ntfs_grow[:-1]))
        for fs in ('ext4', 'btrfs', 'xfs'):
            args = ['-I', '/usr/libexec/ro_installer_linuxfs.py', '--grow', fs, '/dev/vda4', str(20 * GIB)]
            self.assertTrue(session.shrink_write('/usr/bin/python3', args), fs)
            self.assertFalse(session.shrink_write('/usr/bin/python3', args + ['x']))
            self.assertFalse(session.shrink_write('python3', args))
        self.assertFalse(session.shrink_write('/usr/bin/python3', ['-I', '/usr/libexec/ro_installer_linuxfs.py', '--grow', 'ntfs', '/dev/vda4', '1']))
        self.assertFalse(session.shrink_write('/usr/bin/python3', ['-I', '/usr/libexec/ro_installer_linuxfs.py', '--shrink', 'xfs', '/dev/vda4', '1', 'a' * 64]))

    def test_session_guards_the_table_writer_as_a_write(self):
        # Task 4b F4: --table k <disk> <device-json> is a protected write (no timeout, never killed); unlike the
        # resize CLIs it reads its approval on stdin. --node / --mounts stay ordinary (killable) commands.
        table = ['-I', '/usr/libexec/ro_installer_partition.py', '--table', '3', '/dev/vda', '{"path":"/dev/vda"}']
        self.assertTrue(session.protected_write('/usr/bin/python3', table))
        self.assertTrue(session.table_write('/usr/bin/python3', table))
        for args in (table[:-1], table + ['x'], [*table[:3], '03', *table[4:]], [*table[:3], '12345', *table[4:]],
                     [*table[:4], 'vda', table[5]], [*table[:4], '/dev/vda;x', table[5]],
                     [*table[:2], '--node', *table[3:]], [*table[:2], '--mounts', *table[3:]], table[1:]):
            self.assertFalse(session.protected_write('/usr/bin/python3', args), args)
        self.assertFalse(session.protected_write('python3', table))
        self.assertFalse(session.protected_write('/usr/bin/python3', ['-I', '/tmp/ro_installer_partition.py', *table[2:]]))
        fields = lambda timeout, stdin: {'op': 'command', 'command': '/usr/bin/python3', 'args': table, 'stdin': stdin, 'timeoutMs': timeout}
        session.refuse_write_fields('/usr/bin/python3', table, fields(None, '{}'))
        session.refuse_write_fields('/usr/bin/python3', table, fields(None, None))
        with self.assertRaisesRegex(RuntimeError, 'must run without timeout'):
            session.refuse_write_fields('/usr/bin/python3', table, fields(600000, '{}'))
        grow = ['-I', '/usr/libexec/ro_installer_ntfs.py', '--grow', '/dev/vda3', str(30 * GIB)]
        self.assertTrue(session.protected_write('/usr/bin/python3', grow))
        with self.assertRaisesRegex(RuntimeError, 'must run without timeout'):
            session.refuse_write_fields('/usr/bin/python3', grow, dict(fields(None, 'x'), args=grow))
        session.refuse_write_fields('/usr/bin/python3', grow, dict(fields(None, None), args=grow))
        session.refuse_write_fields('sfdisk', ['/dev/vda'], dict(fields(5000, 'x'), command='sfdisk', args=['/dev/vda']))

    @unittest.skipUnless(shutil.which('mkfs.ext4') and shutil.which('resize2fs'), 'e2fsprogs missing')
    def test_ext4_grow_on_an_image(self):
        with tempfile.TemporaryDirectory() as td:
            path = Path(td) / 'ext4.img'
            with path.open('xb') as stream:
                stream.truncate(256 * MIB)
            subprocess.run(['mkfs.ext4', '-q', '-F', '-b', '4096', str(path)], check=True, capture_output=True, timeout=60)
            os.truncate(path, 512 * MIB)  # the table grew the partition
            log = os.open(Path(td) / 'log', os.O_CREAT | os.O_WRONLY, 0o600)
            try:
                result = linuxfs.grow('ext4', str(path), 256 * MIB, log_fd=log)
                self.assertEqual(result, {'resized': True, 'volumeBytes': 512 * MIB})
                # Grown already: the volume no longer fills the old extent's facts, a second run refuses.
                with self.assertRaises(linuxfs.LinuxFsRefusal) as refused:
                    linuxfs.grow('ext4', str(path), 256 * MIB, log_fd=log)
                self.assertEqual(refused.exception.reason, 'unreadable')
                # A volume that does not fill the old extent is not the admitted one.
                os.truncate(path, 1024 * MIB)
                with self.assertRaises(linuxfs.LinuxFsRefusal) as refused:
                    linuxfs.grow('ext4', str(path), 768 * MIB, log_fd=log)
                self.assertEqual(refused.exception.reason, 'changed')
                for old in (1024 * MIB, 0, 768 * MIB + 1):
                    with self.assertRaises(ValueError):
                        linuxfs.grow('ext4', str(path), old, log_fd=log)
            finally:
                os.close(log)
            checked = subprocess.run(['e2fsck', '-fn', str(path)], capture_output=True, timeout=60)
            self.assertEqual(checked.returncode, 0)

    @unittest.skipUnless(shutil.which('mkfs.xfs'), 'xfsprogs missing')
    def test_xfs_super_block_and_refusals(self):
        with tempfile.TemporaryDirectory() as td:
            path = Path(td) / 'xfs.img'
            with path.open('xb') as stream:
                stream.truncate(512 * MIB)
            subprocess.run(['mkfs.xfs', '-q', '-f', str(path)], check=True, capture_output=True, timeout=60)
            fd = os.open(path, os.O_RDONLY)
            try:
                raw, volume = linuxfs.xfs_superblock(fd)
                self.assertEqual((raw[:4], volume), (b'XFSB', 512 * MIB))
            finally:
                os.close(fd)
            os.truncate(path, 1024 * MIB)
            # Fits a smaller old extent? No: the admitted volume must fit it.
            with self.assertRaises(linuxfs.LinuxFsRefusal) as refused:
                linuxfs.grow('xfs', str(path), 256 * MIB)
            self.assertEqual(refused.exception.reason, 'changed')
            with mock.patch.object(linuxfs, 'xfs_clean', return_value=('unclean', 'log needs replay')), \
                    mock.patch.object(linuxfs, '_mounted_grow', side_effect=AssertionError('never mounted')):
                with self.assertRaises(linuxfs.LinuxFsRefusal) as refused:
                    linuxfs.grow('xfs', str(path), 512 * MIB, log_fd=2)
            self.assertEqual(refused.exception.reason, 'dirty')
            # The mounted grow runs xfs_growfs on the private mount; the post-check needs the volume to grow.
            with mock.patch.object(linuxfs, 'xfs_clean', return_value=('clean', '')), \
                    mock.patch.object(linuxfs, '_mounted_grow') as grown:
                with self.assertRaises(linuxfs.LinuxFsRefusal) as refused:
                    linuxfs.grow('xfs', str(path), 512 * MIB, log_fd=2)
            self.assertEqual(refused.exception.reason, 'resize_failed')
            self.assertEqual(grown.call_args.args[0], 'xfs')
            self.assertEqual(grown.call_args.args[3:5], (linuxfs.XFS_RW_MOUNT, (linuxfs.XFS_GROWFS,)))

    def test_mounted_grow_failure_semantics(self):
        class Mount:
            def __init__(self, fail_enter=False, fail_exit=False):
                self.fail_enter, self.fail_exit = fail_enter, fail_exit
            def __call__(self, *a, **k):
                return self
            def __enter__(self):
                if self.fail_enter:
                    raise ValueError('Mount failed')
                return '/run/x'
            def __exit__(self, *a):
                if self.fail_exit:
                    raise ValueError('Unmount failed')
        for mount, status, reason in ((Mount(fail_enter=True), 0, 'trial_failed'), (Mount(fail_exit=True), 0, 'resize_failed'),
                                      (Mount(), 1, 'resize_failed')):
            with mock.patch.object(linuxfs, 'mounted', mount), mock.patch.object(linuxfs, 'require_only_ours'), \
                    mock.patch.object(linuxfs, 'run_write', return_value=status), mock.patch.object(linuxfs, 'btrfs_busy'):
                with self.subTest(reason=reason), self.assertRaises(linuxfs.LinuxFsRefusal) as refused:
                    linuxfs._mounted_grow('btrfs', 3, '/dev/vda2', linuxfs.RW_MOUNT, (linuxfs.BTRFS, 'filesystem', 'resize', '1:max'), 2)
                self.assertEqual(refused.exception.reason, reason)
        with mock.patch.object(linuxfs, 'mounted', Mount()), mock.patch.object(linuxfs, 'require_only_ours'), \
                mock.patch.object(linuxfs, 'btrfs_busy'), mock.patch.object(linuxfs, 'run_write', return_value=0) as write:
            linuxfs._mounted_grow('btrfs', 3, '/dev/vda2', linuxfs.RW_MOUNT, (linuxfs.BTRFS, 'filesystem', 'resize', '1:max'), 2)
        self.assertEqual([c.args[0] for c in write.call_args_list],
                         [(linuxfs.BTRFS, 'filesystem', 'resize', '1:max', '/run/x'), (linuxfs.BTRFS, 'filesystem', 'sync', '/run/x')])

    def test_btrfs_grow_resizes_the_device_id_its_super_block_names(self):
        # Task 4b F7: never a hard-coded devid 1; the id comes from the super block read right before the grow.
        facts = {'volumeBytes': 20 * GIB}
        for devid in (1, 2, 7):
            supers = iter([{'devid': devid, 'volumeBytes': 20 * GIB}, {'devid': devid, 'volumeBytes': 30 * GIB}])
            with mock.patch.object(linuxfs, 'btrfs_superblock', return_value=b'e'), \
                    mock.patch.object(linuxfs, 'btrfs_super', side_effect=lambda fd: next(supers)), \
                    mock.patch.object(linuxfs, '_mounted_grow') as grown, mock.patch.object(linuxfs, '_grown'), \
                    mock.patch.object(linuxfs, 'btrfs_clean', return_value=('clean', '')):
                self.assertEqual(linuxfs._btrfs_grow(3, '/dev/vda2', facts, b'e', 30 * GIB, 2), 30 * GIB)
            self.assertEqual(grown.call_args.args[4], (linuxfs.BTRFS, 'filesystem', 'resize', '%d:max' % devid))
        with mock.patch.object(linuxfs, 'btrfs_superblock', return_value=b'e'), \
                mock.patch.object(linuxfs, 'btrfs_super', side_effect=ValueError('unreadable')), \
                mock.patch.object(linuxfs, '_mounted_grow', side_effect=AssertionError('never grown')):
            with self.assertRaises(linuxfs.LinuxFsRefusal) as refused:
                linuxfs._btrfs_grow(3, '/dev/vda2', facts, b'e', 30 * GIB, 2)
        self.assertEqual(refused.exception.reason, 'unreadable')
        # The parsed super block carries the id (dump-super's dev_item.devid).
        dump = '\n'.join(['csum_type\t\t0 (crc32c)', 'csum\t\t\t0xabc [match]', 'bytenr\t\t\t65536', 'flags\t\t\t0x1',
                          'magic\t\t\t_BHRfS_M [match]', 'fsid\t\t\tf', 'generation\t\t9', 'log_root\t\t0',
                          'total_bytes\t\t%d' % (20 * GIB), 'bytes_used\t\t1', 'sectorsize\t\t4096', 'num_devices\t\t1',
                          'incompat_flags\t\t0x0', 'dev_item.fsid\t\tf [match]', 'dev_item.total_bytes\t%d' % (20 * GIB),
                          'dev_item.devid\t\t1', '']).encode()
        with mock.patch.object(linuxfs, 'run_tool', return_value=(0, dump)), mock.patch.object(linuxfs, 'node', return_value='/dev/vda2'):
            self.assertEqual(linuxfs.btrfs_super(3)['devid'], 1)

    def test_ntfs_grow_test_of_real_ntfsresize(self):
        # VM u5 (fm5, fm5n): ntfsresize 2026.2.25 on a 4 GiB mkntfs volume whose partition grew to 7 GiB.
        # It reports the old volume as whole clusters plus one sector (4 GiB - 3584), never the partition.
        sector, cluster, old, size = 512, 4096, 4 * GIB, 7 * GIB
        raw = b"""ntfsresize v2026.2.25 (libntfs-3g)
Device name        : /proc/self/fd/4
NTFS volume version: 3.1
Cluster size       : 4096 bytes
Current volume size: 4294963712 bytes (4295 MB)
Current device size: 7516192768 bytes (7517 MB)
New volume size    : 7516189184 bytes (7517 MB)
Checking filesystem consistency ...
100.00 percent completed
Accounting clusters ...
Space in use       : 23 MB (0.5%)
Collecting resizing constraints ...
Schedule chkdsk for NTFS consistency check at Windows boot time ...
Resetting $LogFile ... (this might take a while)
Updating $BadClust file ...
Updating $Bitmap file ...
Updating Boot record ...
The read-only test run ended successfully.
"""
        ntfs.validate_grow_test(raw, old, size, cluster, sector)
        # A volume that does not fill the old extent (one cluster short) is still refused.
        with self.assertRaises(ValueError):
            ntfs.validate_grow_test(raw.replace(b'4294963712', b'4294959616'), old, size, cluster, sector)

    def test_ntfs_grow(self):
        sector, cluster, old, size = 512, 4096, 30 * GIB, 40 * GIB
        boot = bytearray(sector); boot[3:11] = b'NTFS    '; boot[510:512] = b'\x55\xaa'
        struct.pack_into('<H', boot, 11, sector); boot[13] = cluster // sector
        struct.pack_into('<QQQ', boot, 40, old // sector - 1, 4, 8)
        # ntfsresize's volume: whole clusters plus the backup boot sector (a full-size volume of `old`).
        current = ((old - sector) // cluster) * cluster + sector
        test = '\n'.join([f'Current device size: {size} bytes ({size // MIB} MB)', f'Current volume size: {current} bytes ({old // MIB} MB)',
                          f'Cluster size       : {cluster} bytes',
                          f'New volume size    : {((size - sector) // cluster) * cluster + sector} bytes (1 MB)',
                          'The read-only test run ended successfully.']).encode()
        ntfs.validate_grow_test(test, old, size, cluster, sector)
        for bad in (test.replace(b'successfully', b'badly'), test.replace(str(current).encode(), b'1'),
                    test.replace(str(current).encode(), str(old).encode())):
            with self.assertRaises(ValueError):
                ntfs.validate_grow_test(bad, old, size, cluster, sector)
        grown = bytearray(boot); struct.pack_into('<Q', grown, 40, (size - sector) // cluster * (cluster // sector))
        image = {0: bytes(grown), size - sector: bytes(grown)}
        with mock.patch.object(ntfs.os, 'pread', side_effect=lambda fd, n, off: image.get(off, bytes(n))):
            self.assertEqual(ntfs.grown_boot_sector(3, old, size, sector, bytes(boot)), bytes(grown))
            moved = bytearray(grown); struct.pack_into('<Q', moved, 48, 5); image[0] = bytes(moved)
            with self.assertRaises(ValueError):
                ntfs.grown_boot_sector(3, old, size, sector, bytes(boot))
        native = mock.Mock(); native.return_value.metadata.return_value = b'm'
        patches = lambda **kw: [mock.patch.object(ntfs, name, value) for name, value in {
            'boot_sector': mock.Mock(return_value=(bytes(boot), cluster)), '_signature': mock.Mock(), 'NativeNtfs': native,
            'run_tool': mock.Mock(return_value=test), 'run_resize': mock.Mock(return_value=0),
            'grown_boot_sector': mock.Mock(return_value=bytes(grown)), **kw}.items()]
        def grow(**kw):
            with contextlib_stack(patches(**kw)):
                return ntfs.grow_fd(3, size, sector, old)
        self.assertEqual(grow(), {'resized': True, 'volumeBytes': ((size - sector) // cluster) * cluster + sector})
        for kw, reason in (({'run_resize': mock.Mock(return_value=1)}, 'resize_failed'),
                           ({'grown_boot_sector': mock.Mock(side_effect=ValueError)}, 'resize_failed'),
                           ({'run_tool': mock.Mock(return_value=b'nonsense')}, 'trial_failed'),
                           ({'boot_sector': mock.Mock(side_effect=ValueError)}, 'unreadable'),
                           ({'NativeNtfs': mock.Mock(side_effect=ntfs.NtfsRefusal('hibernated'))}, 'hibernated')):
            with self.subTest(reason=reason), self.assertRaises(ntfs.NtfsRefusal) as refused:
                grow(**kw)
            self.assertEqual(refused.exception.reason, reason)
        with self.assertRaises(ValueError):
            ntfs.grow_fd(3, old, sector, size)


def contextlib_stack(managers):
    import contextlib
    stack = contextlib.ExitStack()
    for manager in managers:
        stack.enter_context(manager)
    return stack


if __name__ == '__main__':
    unittest.main()
