#!/usr/bin/env python3
"""Manual v2 admission (Task 3): the enriched 'other' disk form, the read-only --admit-v2 evidence
worker, every helper admission rule (refusals and accept paths), the v2 validate/install requests, the
not-yet-supported install hook and the ready re-admission. Synthetic disks and fakes only; no block
device, mount or tool is ever touched."""
import copy
import dataclasses
import errno
import json
import os
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest
import uuid
from unittest import mock

import installer_helper_test as legacy
import gpt_proof_v2_test as proof_test
from gpt_proof_v2_test import (FIXTURE, MIB, Disk, RawDisk, fixture_disk, create, request as manual_request, REUSE_OPS,
                               NewTable, guid_of)

helper = legacy.helper
gpt = helper.gpt_module()
worker = legacy.load_module('manual_v2_worker', legacy.ROOT / 'linux/ro_installer_manual.py')
writer = legacy.load_module('manual_v2_admission_writer', legacy.ROOT / 'linux/ro_installer_partition.py')
DEVICE = FIXTURE['snapshot']['device']
GIB = 1024 * MIB
LINUX = '0fc63daf-8483-4772-8e79-3d69d8477de4'


def linux_disk():
    """An old Linux install: ESP 1 (512 MiB), ext4 root 2 (40 GiB), ext4 home 3 (100 GiB), free tail."""
    s = copy.deepcopy(FIXTURE['snapshot'])
    s['partitions'] = [
        dict(s['partitions'][0]),
        {'number': 2, 'startSector': 1050624, 'endSector': 84936703, 'typeGuid': LINUX,
         'partitionGuid': '66666666-6666-4666-8666-666666666666', 'attributesHex': '0' * 16},
        {'number': 3, 'startSector': 84936704, 'endSector': 294651903, 'typeGuid': LINUX,
         'partitionGuid': '77777777-7777-4777-8777-777777777777', 'attributesHex': '0' * 16}]
    return Disk(s, names={1: 'EFI', 2: 'root', 3: 'home'})


ESP_KEEP = {'kind': 'keep', 'number': 1, 'fileSystem': 'vfat', 'mountPoint': '/boot/efi', 'mountOptions': []}
HOME_KEEP = {'kind': 'keep', 'number': 3, 'fileSystem': 'ext4', 'mountPoint': '/home', 'mountOptions': []}
ROOT_FORMAT = {'kind': 'format', 'number': 2, 'fileSystem': 'btrfs', 'mountPoint': '/', 'label': None, 'mountOptions': [],
               'gptName': None, 'flags': [], 'reservedPercent': None}
OLD_LINUX_OPS = [ESP_KEEP, ROOT_FORMAT, HOME_KEEP]


def resize(number, size_mib, fs, mount=None):
    return {'kind': 'resize', 'number': number, 'sizeMiB': size_mib, 'fileSystem': fs, 'mountPoint': mount, 'mountOptions': []}


def ntfs_facts(size, minimum=30 * GIB, state='clean'):
    cluster = 4096; volume = ((size - 512) // cluster) * cluster + 512
    if state == 'resumable':
        volume -= 8 * cluster
    return {'deviceBytes': size, 'volumeBytes': volume, 'clusterBytes': cluster, 'minimumBytes': minimum, 'state': state,
            'inspectionFingerprint': 'f' * 64}


def ext4_facts(size, minimum=5 * GIB):
    group = 128 * MIB
    return {'fileSystem': 'ext4', 'deviceBytes': size, 'volumeBytes': size // 1024 * 1024, 'clusterBytes': group,
            'minimumBytes': minimum, 'state': 'clean', 'inspectionFingerprint': 'e' * 64}


def part_bytes(snapshot, number):
    p = next(p for p in snapshot['partitions'] if p['number'] == number)
    return (p['endSector'] - p['startSector'] + 1) * snapshot['logicalSectorBytes']


def scan_with(systems=(), unreadable=()):
    return legacy.systems_output(systems, unreadable)


def esp_system(number=1, kind='windows', directory='Microsoft', guid='22222222-2222-2222-2222-222222222222', disk='/dev/vda'):
    loader = '/EFI/%s/Boot/bootmgfw.efi' % directory if kind == 'windows' else '/EFI/%s/shimx64.efi' % directory
    return {'kind': kind, 'label': 'Windows' if kind == 'windows' else 'Linux', 'disk': disk, 'partitionNumber': number,
            'partitionGuid': guid, 'espUuid': '1234-ABCD', 'loaderPath': loader}


class V2System:
    """The helper's System for v2 admission: a synthetic disk behind the real v2 answer checks."""

    def __init__(self, disk, kernel=None):
        self.disk = disk; self.kernel = kernel or {}
        self.rows = {}; self.hibernation = False; self.esp = {}
        self.fs = {}; self.facts = {}
        self.tools = set(helper.MANUAL_V2_TOOLS.values())
        self.calls = []; self.after_evidence = None
        # D1 replace evidence: {number: replaced identity}, {(esp, folder): stub}; 'fail' makes the worker fail.
        self.identities = {}; self.stubs = {}; self.evidence_fails = False

    def platform_supported(self):
        return True

    def device(self):
        return helper.Device(DEVICE['path'], DEVICE['majorMinor'], self.disk.device['size'], DEVICE['diskSequence'], '/sys/devices/mock/vda')

    def gpt_snapshot(self, device, v2=False, owned=None):
        assert v2 or owned is not None
        self.calls.append('proof' if owned is not None else 'probe')
        spec = helper.System._gpt_v2_spec(owned)
        return helper.System._gpt_v2_answer(self.disk.v2(spec, kernel=self.kernel), device, spec)

    def manual_v2_evidence(self, device, manual):
        self.calls.append('evidence')
        snapshot = self.disk.v2(kernel=self.kernel)
        plan = gpt.manual_plan_v2(snapshot, manual)
        ops = {o['number']: o for o in manual['operations'] if o['kind'] != 'create'}
        rows = []
        for part, role in worker.admission_slots_v2(snapshot, plan):
            n = part['number']
            row = worker.v2_row(n, role)
            if role == 'keep':
                row.update(state='ok', fileSystem=ops[n]['fileSystem'])
            else:
                row.update(state='none')
            row.update(self.rows.get(n, {}))
            rows.append(row)
        esp = next((r for r in plan['partitions'] if r['operation'] == 'keep' and r['mountPoint'] == '/boot/efi'), None)
        if esp is not None:
            esp = dict({'number': esp['number'], 'usable': True, 'availableBytes': 400 * MIB, 'requiredBytes': 100 * MIB,
                        'fedora': False}, **self.esp)
        if self.after_evidence:
            self.after_evidence()
        return {'tableFingerprint': snapshot['tableFingerprint'], 'rows': rows, 'hibernation': self.hibernation, 'esp': esp}

    def shrink_filesystem(self, snapshot, source):
        return self.fs[source['number']]

    def replace_evidence(self, device, request):
        self.calls.append(('replace-evidence', request['replaced'], request['esp'], tuple(request['directories'])))
        if self.evidence_fails:
            helper.fail('AMBIGUOUS_TOPOLOGY', 'Replace evidence failed.')
        snapshot = self.disk.v2(kernel=self.kernel)
        replaced = None if request['replaced'] is None else self.identities.get(
            request['replaced'], {'fsUuid': None, 'fsUnique': False, 'partUnique': True})
        esp = None if request['esp'] is None else {
            'availableBytes': 400 * MIB, 'requiredBytes': 100 * MIB,
            'directories': [{'directory': d, 'stub': self.stubs.get((request['esp'], d)),
                             'stubOnBoot': False, 'bytes': 0} for d in request['directories']]}
        return {'tableFingerprint': snapshot['tableFingerprint'], 'replaced': replaced, 'esp': esp}

    def inspect_ntfs(self, snapshot, source):
        self.calls.append(('facts', source['number']))
        return helper.normalize_ntfs_facts(self.facts[source['number']], snapshot, source)

    def inspect_linuxfs(self, snapshot, source, fs):
        self.calls.append(('facts', source['number']))
        return helper.normalize_shrink_facts(self.facts[source['number']], snapshot, source, fs)

    def tool_available(self, path):
        return path in self.tools


def validate_request(disk, ops, new_table=False, erase=False, scan=None, kernel=None):
    snapshot = disk.v2(kernel=kernel or {})
    return {'protocolVersion': 2, 'operation': 'validate-manual-plan', 'disk': DEVICE['path'],
            'expectedDevice': {k: v for k, v in snapshot['device'].items() if k != 'path'},
            'tableFingerprint': snapshot['tableFingerprint'],
            'systemsFingerprint': (scan or scan_with())['systemsFingerprint'],
            'manual': manual_request(ops, new_table), 'eraseSystems': erase}


def install_request(disk, ops, new_table=False, erased=(), scan=None, kernel=None, reuses=False):
    """Task 4b F2: an install carries the exact erasedSystems list the user confirmed (no eraseSystems flag) and
    (D2 review) whether the Summary said the kept ESP's EFI/fedora is replaced."""
    data = validate_request(disk, ops, new_table, False, scan, kernel)
    data['operation'] = 'install-manual'; data['confirmDestructive'] = True
    data['confirmedSystemsFingerprint'] = data.pop('systemsFingerprint')
    del data['eraseSystems']; data['confirmedErasedSystems'] = [dict(row) for row in erased]
    data['confirmedReusesEspFedora'] = reuses
    return data


class Fixture(unittest.TestCase):
    def parse(self, data):
        return helper.parse_request(json.dumps(data).encode(), 2)

    def run_handle(self, data, system, scan=None, backend=None):
        scan = scan or scan_with()
        with mock.patch.object(helper.os, 'geteuid', return_value=0), mock.patch.object(helper, 'InstallerLock') as lock, \
                mock.patch.object(helper, 'systems_scan', return_value=scan), mock.patch.object(helper, 'refuse_live_target'), \
                mock.patch.object(helper, 'validate_device', return_value=system.device()), \
                mock.patch.object(helper, 'run_backend', backend or mock.Mock(side_effect=AssertionError('no backend for a validation'))):
            lock.return_value.__enter__.return_value.fd = 9
            try:
                return helper.handle(self.parse(data), system)
            finally:
                self.assertFalse(hasattr(system, 'lease_fd'))

    def validate(self, system, ops, new_table=False, erase=False, scan=None):
        return self.run_handle(validate_request(system.disk, ops, new_table, erase, scan, system.kernel), system, scan)

    def refused(self, expected, system, ops, new_table=False, erase=False, scan=None):
        with self.assertRaises(helper.HelperError) as caught:
            self.validate(system, ops, new_table, erase, scan)
        self.assertEqual((caught.exception.code, caught.exception.message), ('INVALID_REQUEST', expected))
        return caught.exception


class OtherDiskForm(unittest.TestCase):
    """R1: a disk without a usable GPT says why, lists the kernel's partitions and its whole-disk signature."""

    def raw(self, at, data, disk=None):
        disk = disk or RawDisk(); disk.extra[at] = data
        return disk

    def mbr(self, types=(0x83,)):
        raw = bytearray(512); raw[510:512] = b'\x55\xaa'
        for i, kind in enumerate(types):
            raw[446 + 16 * i + 4] = kind; struct.pack_into('<II', raw, 446 + 16 * i + 8, 2048 + i * 4096, 2048)
        return bytes(raw)

    def test_reasons(self):
        self.assertEqual(RawDisk().v2(kernel={})['reason'], 'blank')
        self.assertEqual(self.raw(0, self.mbr()).v2(kernel={1: (MIB, MIB)})['reason'], 'mbr')
        hybrid = fixture_disk(); hybrid.mbr[466] = 7
        self.assertEqual(hybrid.v2()['reason'], 'hybrid')
        damaged = fixture_disk(); blocks = damaged.blocks
        damaged.blocks = lambda: {**blocks(), damaged.sector: bytes(damaged.sector)}  # primary header gone, backup stays
        self.assertEqual(damaged.v2()['reason'], 'gpt_invalid')
        with mock.patch.object(proof_test.gpt, 'V2_MAX_PARTITIONS', 2):
            self.assertEqual(fixture_disk().v2()['reason'], 'gpt_too_large')
        self.assertEqual(self.raw(1080, b'\x53\xef').v2(kernel={})['reason'], 'unknown')
        # Bytes without a known signature or table are not blank either.
        self.assertEqual(self.raw(100, b'\x01').v2(kernel={})['reason'], 'unknown')
        self.assertEqual(RawDisk().v2(kernel={1: (MIB, MIB)})['reason'], 'unknown')

    def test_whole_disk_signatures(self):
        size = RawDisk().device['size']
        cases = {'crypto_LUKS': (0, b'LUKS\xba\xbe'), 'BitLocker': (3, b'-FVE-FS-'),
                 'LVM2_member': (512, b'LABELONE' + bytes(16) + b'LVM2 001'), 'linux_raid_member': (4096, struct.pack('<I', 0xa92b4efc)),
                 'ntfs': (3, b'NTFS    '), 'xfs': (0, b'XFSB'), 'btrfs': (65600, b'_BHRfS_M'), 'ext4': (1080, b'\x53\xef'),
                 'swap': (4086, b'SWAPSPACE2'), 'vfat': (82, b'FAT32   '), 'iso9660': (32769, b'CD001')}
        for name, (offset, magic) in cases.items():
            with self.subTest(name=name):
                self.assertEqual(self.raw(offset, magic).v2(kernel={})['signature'], name)
        md_end = ((size & ~65535) - 65536)
        self.assertEqual(self.raw(md_end, struct.pack('<I', 0xa92b4efc)).v2(kernel={})['signature'], 'linux_raid_member')
        # Intel IMSM and DDF metadata at the disk's end (Task 4b F1: DDF's anchor in the last or second-last block).
        self.assertEqual(self.raw(size - 1024, b'Intel Raid ISM Cfg Sig. ').v2(kernel={})['signature'], 'isw_raid_member')
        for at in (size - 512, size - 1024):
            for magic in (b'\xde\x11\xde\x11', b'\x11\xde\x11\xde'):
                self.assertEqual(self.raw(at, magic).v2(kernel={})['signature'], 'ddf_raid_member')
        self.assertIsNone(self.raw(size - 1536, b'\xde\x11\xde\x11').v2(kernel={})['signature'])
        luks_ext4 = self.raw(1080, b'\x53\xef', self.raw(0, b'LUKS\xba\xbe'))
        self.assertEqual(luks_ext4.v2(kernel={})['signature'], 'crypto_LUKS')  # a container wins
        self.assertIsNone(self.raw(0, self.mbr()).v2(kernel={1: (MIB, MIB)})['signature'])

    def test_kernel_partitions_and_fingerprint(self):
        disk = self.raw(0, self.mbr((0x07, 0x83)))
        snapshot = disk.v2(kernel={5: (10 * MIB, MIB), 1: (MIB, MIB)})
        self.assertEqual(snapshot['kernelPartitions'], [[1, MIB, MIB], [5, 10 * MIB, MIB]])
        self.assertNotEqual(snapshot['tableFingerprint'], disk.v2(kernel={1: (MIB, MIB)})['tableFingerprint'])
        self.assertEqual(gpt.normalize_snapshot(snapshot, snapshot['device']), snapshot)
        for mutate in (lambda s: s.update(reason='weird'), lambda s: s.update(signature='bad name!'),
                       lambda s: s.update(kernelPartitions=[[5, 0, 1], [1, 0, 1]]), lambda s: s.update(kernelPartitions=[[1, 0, 0]]),
                       lambda s: s.update(kernelPartitions=[[1, s['device']['size'], 1]]), lambda s: s.update(kernelPartitions=[[1, 0, True]]),
                       lambda s: s.update(reason='blank'), lambda s: s.pop('signature'),
                       lambda s: s.update(kernelPartitions=[[n, 0, 1] for n in range(1, 66)])):
            broken = copy.deepcopy(snapshot); mutate(broken)
            with self.assertRaises(ValueError):
                gpt.normalize_snapshot(broken)

    def test_reserved_var_run_and_lock(self):  # R6
        for path in ('/var/run', '/var/lock', '/var/run/x', '/var/lock/a/b'):
            ops = [create(1, 600, 'vfat', '/boot/efi', flags=['esp']), create(601, 40960, 'btrfs', '/'), create(41561, 1024, 'ext4', path)]
            with self.assertRaises(gpt.ManualPlanError) as error:
                gpt.manual_plan_v2(fixture_disk().v2(), manual_request(ops, True))
            self.assertEqual(error.exception.code, 'mount_point')
        ops = [create(1, 600, 'vfat', '/boot/efi', flags=['esp']), create(601, 40960, 'btrfs', '/'), create(41561, 1024, 'ext4', '/var/runner')]
        gpt.manual_plan_v2(fixture_disk().v2(), manual_request(ops, True))


class EvidenceWorker(unittest.TestCase):
    """The read-only --admit-v2 worker, its probes faked at the module boundary."""

    def test_slots_follow_the_plan(self):
        snapshot = linux_disk().v2()
        plan = gpt.manual_plan_v2(snapshot, manual_request(OLD_LINUX_OPS))
        self.assertEqual([(p['number'], role) for p, role in worker.admission_slots_v2(snapshot, plan)], [(1, 'keep'), (2, 'erase'), (3, 'keep')])
        plan = gpt.manual_plan_v2(snapshot, manual_request([ESP_KEEP, {'kind': 'delete', 'number': 2}, HOME_KEEP, create(600, 40000, 'btrfs', '/')]))
        self.assertEqual([(p['number'], role) for p, role in worker.admission_slots_v2(snapshot, plan)], [(1, 'keep'), (2, 'erase'), (3, 'keep')])
        plan = gpt.manual_plan_v2(snapshot, manual_request(NewTable.OPS, True))
        self.assertEqual([(p['number'], role) for p, role in worker.admission_slots_v2(snapshot, plan)], [(1, 'erase'), (2, 'erase'), (3, 'erase')])
        other = RawDisk().v2(kernel={1: (MIB, 100 * MIB), 5: (200 * MIB, 4096)})
        plan = gpt.manual_plan_v2(other, manual_request(NewTable.OPS, True))
        self.assertEqual(worker.admission_slots_v2(other, plan),
                         [({'number': 1, 'startSector': 2048, 'endSector': 206847}, 'erase'),
                          ({'number': 5, 'startSector': 409600, 'endSector': 409607}, 'erase')])

    def inspect(self, *, signature=b'TYPE=ext4\nUSAGE=filesystem\n', mount=None, tree=None, live=(), swaps=(), opened=None, suspend=False,
                type_guid=None, ends=None, prove_empty=False, clean=None, role='erase', problem='unclean'):
        snapshot = linux_disk().v2(); part = dict(snapshot['partitions'][1])
        if type_guid is not None:
            part['typeGuid'] = type_guid
        if type_guid == '':
            part = {k: part[k] for k in ('number', 'startSector', 'endSector')}  # a kernel partition of an 'other' disk
        zero_ends = mock.Mock(side_effect=AssertionError('ends not read') if ends is None else None, return_value=ends)

        class Opened:
            def __enter__(self):
                if opened is not None:
                    raise opened
                return '/dev/vda2', 5, (5,)

            def __exit__(self, *_):
                return False

        def probe(kind, fd, inherited, uuid=None):
            if kind == 'signature':
                if signature is None:
                    raise worker.NoSignature()
                return signature
            if kind == 'btrfs-super':
                return b'num_devices 1\n'
            raise AssertionError(kind)

        def mounted(snapshot, part, path, number, kind, row, deadline, reader=None):
            self.assertIs(reader, worker.read_admission_tree)
            # Phase 2a / D: the empty proof is asked of the read-only mount only after empty_clean held.
            self.assertIs('emptyFreeBytes' in row, bool(clean))
            if mount is not None:
                return mount
            row.update(usedBytes=1, **(tree or {}))
            return None
        clean_check = mock.Mock(side_effect=AssertionError('no empty proof asked') if clean is None else None,
                                return_value=None if clean else problem)
        with mock.patch.object(worker, 'partition_descriptor', return_value=('/dev/vda2', '252:2')), \
                mock.patch.object(worker, 'opened_partition', return_value=Opened()), mock.patch.object(worker, 'run_probe', side_effect=probe), \
                mock.patch.object(worker, 'mount_and_read', side_effect=mounted), mock.patch.object(worker, 'require_single_btrfs'), \
                mock.patch.object(worker, 'suspend_signature', return_value=suspend), \
                mock.patch.object(worker, 'partition_ends_zero', zero_ends), mock.patch.object(worker, 'empty_clean', clean_check):
            row = worker.inspect_v2_row(snapshot, part, role, worker.time.monotonic() + 30, set(live), set(swaps), prove_empty=prove_empty)
        if clean is not None:
            self.assertEqual(clean_check.call_args.args[1:], (5, '/dev/vda2', worker.blkid_fields(signature)))
        if ends is not None:
            self.assertEqual(zero_ends.call_args.args, (5, (part['endSector'] - part['startSector'] + 1) * snapshot['logicalSectorBytes']))
        return row

    def test_no_signature_is_empty_only_for_plain_types_or_zero_ends(self):
        # Task 4b F3: blkid finding nothing proves nothing for a foreign type (plain dm-crypt, a format blkid
        # does not know): such a partition is empty only when its first and last MiB are all zero.
        base = worker.v2_row(2, 'erase')
        for kind in (gpt.LINUX_TYPE, gpt.SWAP_TYPE, gpt.BASIC_DATA_TYPE, gpt.ESP_TYPE):
            for signature in (None, b'PART_ENTRY_NUMBER=2\n'):
                self.assertEqual(self.inspect(signature=signature, type_guid=kind), dict(base, state='none'))
        for kind in ('48465300-0000-11aa-aa11-00306543ecac', 'e6d6d379-f507-44c2-a23c-238f2a3df928', ''):
            for signature in (None, b'PART_ENTRY_NUMBER=2\n'):
                with self.subTest(kind=kind, signature=signature):
                    self.assertEqual(self.inspect(signature=signature, type_guid=kind, ends=True), dict(base, state='none'))
                    self.assertEqual(self.inspect(signature=signature, type_guid=kind, ends=False), base)

    def test_partition_ends_zero_reads_the_first_and_last_mib(self):
        with tempfile.TemporaryDirectory() as td:
            path = Path(td) / 'part'
            for size, offset, expected in ((4 * MIB, None, True), (4 * MIB, 0, False), (4 * MIB, MIB - 1, False),
                                           (4 * MIB, MIB, True), (4 * MIB, 3 * MIB - 1, True), (4 * MIB, 3 * MIB, False),
                                           (4 * MIB, 4 * MIB - 1, False), (512 * 1024, None, True), (512 * 1024, 4096, False)):
                with self.subTest(size=size, offset=offset):
                    path.write_bytes(bytes(size))
                    if offset is not None:
                        with path.open('r+b') as stream:
                            stream.seek(offset); stream.write(b'\x01')
                    fd = os.open(path, os.O_RDONLY)
                    try:
                        self.assertIs(worker.partition_ends_zero(fd, size), expected)
                    finally:
                        os.close(fd)
            path.write_bytes(bytes(MIB))
            fd = os.open(path, os.O_RDONLY)
            try:
                with self.assertRaises(ValueError):
                    worker.partition_ends_zero(fd, 2 * MIB)  # a short read is never 'zero'
            finally:
                os.close(fd)

    def test_row_states(self):
        base = worker.v2_row(2, 'erase')
        self.assertEqual(self.inspect(signature=None), dict(base, state='none'))
        self.assertEqual(self.inspect(signature=b'PART_ENTRY_NUMBER=2\n'), dict(base, state='none'))
        self.assertEqual(self.inspect(live={'252:2'}), dict(base, state='live'))
        self.assertEqual(self.inspect(swaps={'252:2'}), dict(base, state='swap_active'))
        self.assertEqual(self.inspect(opened=OSError(errno.EBUSY, 'busy')), dict(base, state='busy'))
        self.assertEqual(self.inspect(opened=OSError(errno.EIO, 'io')), base)
        for kind in (b'crypto_LUKS', b'LVM2_member', b'linux_raid_member', b'BitLocker', b'zfs_member'):
            self.assertEqual(self.inspect(signature=b'TYPE=' + kind + b'\n'), dict(base, fileSystem=kind.decode()))
        self.assertEqual(self.inspect(signature=b'TYPE=ntfs\n', mount='hibernated'), dict(base, state='hibernated', fileSystem='ntfs'))
        self.assertEqual(self.inspect(mount='unreadable'), dict(base, fileSystem='ext4'))
        self.assertEqual(self.inspect(signature=b'TYPE=swap\n', suspend=True), dict(base, state='ok', fileSystem='swap', swapHibernated=True))
        self.assertEqual(self.inspect(tree={'system': {'kind': 'linux', 'name': 'Fedora'}, 'bootFiles': None, 'espLoaders': []}),
                         dict(base, state='ok', fileSystem='ext4', system='linux'))
        self.assertEqual(self.inspect(tree={'bootFiles': 'linux', 'swapUnknown': True}),
                         dict(base, state='ok', fileSystem='ext4', bootFiles='linux', swapUnknown=True))
        late = worker.inspect_v2_row(linux_disk().v2(), linux_disk().v2()['partitions'][1], 'erase', 0, set(), set())
        self.assertEqual(late, base)

    def test_empty_proof_of_a_kept_system_partition(self):
        # Phase 2a / D: a kept /, /boot or /var: the clean check on the exclusive descriptor, then the read-only mount's view.
        base = worker.v2_row(2, 'keep')
        signature = b'TYPE=ext4\nUUID=0f0e0d0c-0b0a-4908-8706-050403020100\n'
        self.assertEqual(self.inspect(signature=signature, role='keep', prove_empty=True, clean=True,
                                      tree={'emptyFreeBytes': 7 * GIB, 'keptProblem': None}),
                         dict(base, state='ok', fileSystem='ext4', emptyFreeBytes=7 * GIB))
        # Not clean (journal to replay, UUID twice, features): the mount view is never asked; the reason travels.
        for problem in ('unclean', 'uuid', 'features'):
            self.assertEqual(self.inspect(signature=signature, role='keep', prove_empty=True, clean=False, problem=problem,
                                          tree={'emptyFreeBytes': 7 * GIB}),
                             dict(base, state='ok', fileSystem='ext4', keptProblem=problem))
        # The mount view found content or a flagged top directory: nothing proven, its reason; a failed mount: unreadable.
        for problem in ('content', 'features'):
            self.assertEqual(self.inspect(signature=signature, role='keep', prove_empty=True, clean=True,
                                          tree={'emptyFreeBytes': None, 'keptProblem': problem}),
                             dict(base, state='ok', fileSystem='ext4', keptProblem=problem))
        self.assertEqual(self.inspect(signature=signature, role='keep', prove_empty=True, clean=True, mount='unreadable'),
                         dict(base, fileSystem='ext4'))
        # Without the request nothing is checked (every other row).
        self.assertEqual(self.inspect(signature=signature, role='keep', tree={'emptyFreeBytes': 7 * GIB, 'keptProblem': 'content'}),
                         dict(base, state='ok', fileSystem='ext4'))
        # Swap and unreadable kinds never reach the proof.
        self.assertEqual(self.inspect(signature=b'TYPE=swap\n', role='keep', prove_empty=True), dict(base, state='ok', fileSystem='swap'))
        self.assertEqual(self.inspect(signature=b'TYPE=crypto_LUKS\n', role='keep', prove_empty=True), dict(base, fileSystem='crypto_LUKS'))

    def test_empty_free_bytes_reads_only_an_empty_top_level(self):
        def view(build, kind='ext4', root='/', flags=0):
            with tempfile.TemporaryDirectory() as td:
                build(Path(td))
                with mock.patch.object(worker, 'mount_rows', return_value=[['1', '2', '0:1', root, td]]), \
                        mock.patch.object(worker, 'top_flags', **({'side_effect': flags} if isinstance(flags, Exception)
                                                                   else {'return_value': flags})):
                    return worker.empty_free_bytes(td, kind)
        free = lambda: (lambda st: st.f_bavail * st.f_frsize)(os.statvfs(tempfile.gettempdir()))
        self.assertGreater(view(lambda r: None)[0], 0)
        self.assertIsNone(view(lambda r: None)[1])
        found, problem = view(lambda r: (r / 'lost+found').mkdir())
        self.assertAlmostEqual(found, free(), delta=64 * MIB)
        self.assertIsNone(problem)
        content = {
            'a file': lambda r: (r / 'etc').write_text('x'),
            'a hidden file': lambda r: (r / '.keep').write_text(''),
            'a hidden dir': lambda r: (r / '.snapshots').mkdir(),
            'a file beside lost+found': lambda r: ((r / 'lost+found').mkdir(), (r / 'x').mkdir()),
            'files inside lost+found': lambda r: ((r / 'lost+found').mkdir(), (r / 'lost+found' / '#1234').write_text('x')),
            'a hidden file inside lost+found': lambda r: ((r / 'lost+found').mkdir(), (r / 'lost+found' / '.x').write_text('')),
            'lost+found a file': lambda r: (r / 'lost+found').write_text(''),
            'lost+found a link': lambda r: ((r / 'elsewhere').mkdir(), (r / 'lost+found').symlink_to(r / 'elsewhere')),
            'lost+found a dangling link': lambda r: (r / 'lost+found').symlink_to('/nonexistent'),
            'another name': lambda r: (r / 'Lost+Found').mkdir(),
        }
        for name, build in content.items():
            with self.subTest(name):
                try:
                    self.assertEqual(view(build), (None, 'content'))
                except OSError:
                    pass  # a link opened with O_NOFOLLOW fails: unreadable, never empty
        # Btrfs: only the top level (default subvolume 5) proves there are no other subvolumes.
        self.assertGreater(view(lambda r: None, 'btrfs')[0], 0)
        self.assertEqual(view(lambda r: None, 'btrfs', '/root'), (None, 'content'))
        self.assertEqual(view(lambda r: None, 'btrfs', '/@'), (None, 'content'))
        # Review 3: an immutable, append-only or case-folded top directory, or flags that cannot be read.
        for flags in (0x10, 0x20, 0x40000000, 0x10 | 0x80000, OSError(25, 'ENOTTY')):
            with self.subTest(flags=flags):
                self.assertEqual(view(lambda r: (r / 'lost+found').mkdir(), flags=flags), (None, 'features'))
        self.assertGreater(view(lambda r: None, flags=0x80000)[0], 0)  # extents flag: harmless

    def test_top_flags_reads_the_directory_flags(self):
        with tempfile.TemporaryDirectory() as td:
            fd = os.open(td, os.O_RDONLY | os.O_DIRECTORY)
            try:
                try:
                    flags = worker.top_flags(fd)
                except OSError:
                    self.skipTest('no FS_IOC_GETFLAGS on this file system')
                self.assertEqual(flags & worker.KEPT_TOP_FLAGS, 0)
            finally:
                os.close(fd)

    def image(self, fs, size, *args):
        tool = shutil.which('mkfs.' + fs)
        if tool is None:
            self.skipTest('mkfs.' + fs + ' missing')
        d = tempfile.TemporaryDirectory(); self.addCleanup(d.cleanup)
        path = os.path.join(d.name, fs + '.img')
        with open(path, 'wb') as out:
            out.truncate(size)
        subprocess.run([tool, *args, path], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        return path

    def clean(self, path, kind, *, devices=None):
        fd = os.open(path, os.O_RDONLY)
        try:
            raw = subprocess.run(['blkid', '-p', '-o', 'export', path], capture_output=True, check=True).stdout
            fields = worker.blkid_fields(raw)
            with mock.patch.object(worker, 'devices_with', return_value=[path] if devices is None else devices) as search:
                result = worker.empty_clean(kind, fd, path, fields)
            if search.called:
                self.assertEqual(search.call_args.args, ('UUID', fields['UUID']))
            return result
        finally:
            os.close(fd)

    def test_empty_clean_on_real_file_systems(self):
        # Read only, no mount, no replay: dumpe2fs -h / dump-super / xfs_repair -n on fresh images. None = proven clean.
        ext4 = self.image('ext4', 64 * MIB, '-q', '-F')
        self.assertIsNone(self.clean(ext4, 'ext4'))
        self.assertEqual(self.clean(ext4, 'xfs'), 'unclean')  # the claimed kind must be the probed one
        self.assertEqual(self.clean(ext4, 'vfat'), 'unclean')
        self.assertEqual(self.clean(ext4, 'ext4', devices=[ext4, '/dev/sdz1']), 'uuid')  # cloned UUID (review 4)
        self.assertEqual(self.clean(ext4, 'ext4', devices=['/dev/sdz1', ext4]), 'uuid')
        self.assertEqual(self.clean(ext4, 'ext4', devices=[]), 'unclean')
        self.assertEqual(self.clean(ext4, 'ext4', devices=['/dev/other']), 'unclean')
        with mock.patch.object(worker, 'devices_with', return_value=None):
            fd = os.open(ext4, os.O_RDONLY)
            try:
                self.assertEqual(worker.empty_clean('ext4', fd, ext4, {'UUID': '0f0e0d0c-0b0a-4908-8706-050403020100'}), 'unclean')
                self.assertEqual(worker.empty_clean('ext4', fd, ext4, {}), 'unclean')  # no UUID at all
            finally:
                os.close(fd)
        if shutil.which('debugfs'):
            # A journal that needs recovery (what a crash leaves): never proven, the install's rw mount would replay it.
            subprocess.run(['debugfs', '-w', '-R', 'feature needs_recovery', ext4], check=True, capture_output=True)
            self.assertEqual(self.clean(ext4, 'ext4'), 'unclean')
            dirty = self.image('ext4', 64 * MIB, '-q', '-F')
            subprocess.run(['debugfs', '-w', '-R', 'ssv state 0', dirty], check=True, capture_output=True)
            self.assertEqual(self.clean(dirty, 'ext4'), 'unclean')
        # Review 3: features outside Fedora's mkfs.ext4 defaults, 128-byte inodes; older defaults (a subset) pass.
        for args in (['-O', 'casefold'], ['-O', 'inline_data'], ['-O', 'encrypt'], ['-O', 'large_dir'], ['-O', 'quota'],
                     ['-I', '128']):
            with self.subTest(args=args):
                self.assertEqual(self.clean(self.image('ext4', 64 * MIB, '-q', '-F', *args), 'ext4'), 'features')
        self.assertIsNone(self.clean(self.image('ext4', 64 * MIB, '-q', '-F', '-O', '^orphan_file,^metadata_csum_seed'), 'ext4'))
        xfs = self.image('xfs', 320 * MIB, '-q', '-f')
        self.assertIsNone(self.clean(xfs, 'xfs'))
        self.assertEqual(self.clean(self.image('xfs', 320 * MIB, '-q', '-f', '-m', 'crc=0', '-n', 'ftype=0'), 'xfs'), 'features')
        def patched(**attrs):
            module = worker.linuxfs_module()
            for name, value in attrs.items():
                setattr(module, name, value)
            return mock.patch.object(worker, 'linuxfs_module', return_value=module)
        with patched(xfs_clean=mock.Mock(return_value=('unclean', 'dirty log'))):
            self.assertEqual(self.clean(xfs, 'xfs'), 'unclean')
        with patched(xfs_clean=mock.Mock(return_value=('timeout', ''))):
            self.assertEqual(self.clean(xfs, 'xfs'), 'unclean')
        btrfs = self.image('btrfs', 128 * MIB, '-q', '-f')
        self.assertIsNone(self.clean(btrfs, 'btrfs'))
        refusal = worker.linuxfs_module().LinuxFsRefusal
        with patched(btrfs_super=mock.Mock(side_effect=refusal('dirty', 'Btrfs has a log tree to replay'))):
            self.assertEqual(self.clean(btrfs, 'btrfs'), 'unclean')
        with patched(ext4_header=mock.Mock(side_effect=OSError('read error'))):
            self.assertEqual(self.clean(self.image('ext4', 64 * MIB, '-q', '-F'), 'ext4'), 'unclean')

    def test_kept_feature_parsers(self):
        raw = bytearray(512); raw[:4] = b'XFSB'
        for version, incompat, want in ((5, 1, None), (5, 0, 'features'), (4, 1, 'features'), (5, 0xf, None)):
            struct.pack_into('>H', raw, 100, 0xb4a0 | version); struct.pack_into('>I', raw, 216, incompat)
            self.assertEqual(worker.xfs_kept_features(bytes(raw)), want, (version, incompat))
        def header(features, inode='256', status=0):
            module = worker.linuxfs_module()
            module.run_tool = mock.Mock(return_value=(status, ('Filesystem features:      %s\nInode size:\t          %s\n'
                                                                % (features, inode)).encode()))
            with mock.patch.object(worker, 'linuxfs_module', return_value=module):
                return worker.ext4_kept_features(7)
        self.assertIsNone(header(' '.join(sorted(worker.EXT4_KEPT_FEATURES))))
        self.assertIsNone(header('has_journal extent'))
        self.assertEqual(header('has_journal extent casefold'), 'features')
        self.assertEqual(header('has_journal something_new'), 'features')
        self.assertEqual(header('has_journal extent', '128'), 'features')
        for bad in (dict(status=1), dict(inode='x')):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                header('has_journal', **bad)

    def test_probe_asks_the_empty_proof_only_for_kept_system_rows(self):
        disk = linux_disk(); snapshot = disk.v2()
        ops = [ESP_KEEP, {'kind': 'keep', 'number': 2, 'fileSystem': 'ext4', 'mountPoint': '/', 'mountOptions': []}, HOME_KEEP,
               create(143880, 1024, 'ext4', '/boot')]
        with mock.patch.object(worker.gpt, 'probe_device_v2', side_effect=[snapshot, snapshot]), \
                mock.patch.object(worker, 'live_devices', return_value=set()), mock.patch.object(worker, 'swap_devices', return_value=set()), \
                mock.patch.object(worker, 'inspect_v2_row', side_effect=lambda s, p, role, d, l, w, prove_empty: worker.v2_row(p['number'], role)) as rows, \
                mock.patch.object(worker, 'kept_esp_v2', return_value={'number': 1}), \
                mock.patch.object(worker, 'swap_partitions_hibernated', return_value=False):
            worker.probe_manual_v2('/dev/vda', DEVICE, manual_request(ops))
        self.assertEqual({c.args[1]['number']: c.kwargs['prove_empty'] for c in rows.call_args_list}, {1: False, 2: True, 3: False})

    def test_boot_files_and_esp_loaders_on_a_real_tree(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            fd = os.open(td, os.O_RDONLY | os.O_DIRECTORY)
            try:
                self.assertIsNone(worker.boot_files(fd))
                (root / 'Documents').mkdir(); (root / 'vmlinuz.txt').mkdir()
                self.assertIsNone(worker.boot_files(fd))
                (root / 'vmlinuz-6.1').write_text('')
                self.assertEqual(worker.boot_files(fd), 'linux')
                (root / 'vmlinuz-6.1').unlink(); (root / 'GRUB2').mkdir()
                self.assertEqual(worker.boot_files(fd), 'linux')
                (root / 'GRUB2').rmdir(); (root / 'BOOTMGR').write_text('')
                self.assertEqual(worker.boot_files(fd), 'windows')
            finally:
                os.close(fd)
            (root / 'BOOTMGR').unlink()
            (root / 'EFI/Microsoft/Boot').mkdir(parents=True); (root / 'EFI/Microsoft/Boot/bootmgfw.efi').write_text('x')
            row = dict(worker.new_detail(), bootFiles=None, espLoaders=[])
            worker.read_admission_tree(td, 'vfat', row)
            self.assertEqual((row['espLoaders'], row['bootFiles']), (['windows'], None))

    def test_probe_runs_every_slot_the_esp_and_the_hibernation_scan(self):
        disk = linux_disk(); snapshot = disk.v2()
        with mock.patch.object(worker.gpt, 'probe_device_v2', side_effect=[snapshot, snapshot]), \
                mock.patch.object(worker, 'live_devices', return_value=set()), mock.patch.object(worker, 'swap_devices', return_value=set()), \
                mock.patch.object(worker, 'inspect_v2_row', side_effect=lambda s, p, role, d, l, w, prove_empty: worker.v2_row(p['number'], role)) as rows, \
                mock.patch.object(worker, 'kept_esp_v2', return_value={'number': 1}) as esp, \
                mock.patch.object(worker, 'swap_partitions_hibernated', return_value=None):
            result = worker.probe_manual_v2('/dev/vda', DEVICE, manual_request(OLD_LINUX_OPS))
        self.assertEqual([c.args[1]['number'] for c in rows.call_args_list], [1, 2, 3])
        self.assertEqual([c.kwargs for c in rows.call_args_list], [{'prove_empty': False}] * 3)  # no kept /, /boot, /var
        self.assertEqual(esp.call_args.args[1]['number'], 1)
        self.assertEqual((result['hibernation'], result['esp'], len(result['rows'])), (None, {'number': 1}, 3))
        changed = copy.deepcopy(snapshot); changed['tableFingerprint'] = 'b' * 64
        with mock.patch.object(worker.gpt, 'probe_device_v2', side_effect=[snapshot, changed]), \
                mock.patch.object(worker, 'live_devices', return_value=set()), mock.patch.object(worker, 'swap_devices', return_value=set()), \
                mock.patch.object(worker, 'inspect_v2_row'), mock.patch.object(worker, 'kept_esp_v2'), \
                mock.patch.object(worker, 'swap_partitions_hibernated', return_value=False):
            with self.assertRaises(ValueError):
                worker.probe_manual_v2('/dev/vda', DEVICE, manual_request(OLD_LINUX_OPS))

    def test_kept_esp_unknown_stays_refused(self):
        part = linux_disk().v2()['partitions'][0]
        with mock.patch.object(worker, 'probe_filesystem', side_effect=ValueError()), \
                mock.patch.object(worker, 'read_esp_evidence', side_effect=ValueError()):
            self.assertEqual(worker.kept_esp_v2({}, part, 0),
                             {'number': 1, 'usable': False, 'availableBytes': None, 'requiredBytes': None, 'fedora': True})
        evidence = {'availableBytes': 5, 'requiredBytes': 3, 'directories': [{'directory': 'fedora', 'stub': None, 'bytes': 0, 'present': False}]}
        with mock.patch.object(worker, 'probe_filesystem', return_value='vfat'), mock.patch.object(worker, 'read_esp_evidence', return_value=evidence):
            self.assertEqual(worker.kept_esp_v2({}, part, 0),
                             {'number': 1, 'usable': True, 'availableBytes': 5, 'requiredBytes': 3, 'fedora': False})

    def test_kept_esp_with_any_fedora_folder_is_occupied(self):
        # Review item 1: an empty EFI/fedora, zero-byte files only, any spelling, or a lookup that fails means
        # occupied (fedora True): the plan is refused before writes or goes through the D2 proof, never reaches
        # the mount session's refusal after the erase.
        def tree(build):
            d = tempfile.TemporaryDirectory(); self.addCleanup(d.cleanup)
            build(Path(d.name)); return d.name
        def present(path):
            fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY)
            try:return worker.esp_folder_present(fd, 'fedora')
            finally:os.close(fd)
        cases = {
            'no EFI': (lambda r: None, False),
            'EFI without fedora': (lambda r: (r / 'EFI' / 'ubuntu').mkdir(parents=True), False),
            'empty EFI/fedora': (lambda r: (r / 'EFI' / 'fedora').mkdir(parents=True), True),
            'zero-byte files': (lambda r: ((r / 'efi' / 'Fedora').mkdir(parents=True), (r / 'efi' / 'Fedora' / 'grubenv').touch()), True),
            'EFI/FEDORA is a file': (lambda r: ((r / 'EFI').mkdir(), (r / 'EFI' / 'FEDORA').touch()), True),
            'EFI is a file': (lambda r: (r / 'EFI').touch(), True),
            'ambiguous EFI': (lambda r: ((r / 'EFI').mkdir(), (r / 'efi').mkdir()), True),
            'ambiguous fedora': (lambda r: ((r / 'EFI' / 'fedora').mkdir(parents=True), (r / 'EFI' / 'Fedora').mkdir()), True),
        }
        for name, (build, want) in cases.items():
            with self.subTest(name):
                self.assertIs(present(tree(build)), want)
        failing = worker.systems_module(); failing._child_at = mock.Mock(side_effect=OSError('measurement failed'))
        with mock.patch.object(worker, 'systems_module', return_value=failing):
            self.assertIs(present(tree(lambda r: None)), True)
        part = linux_disk().v2()['partitions'][0]
        for row, want in (({'stub': None, 'bytes': 0, 'present': True}, True), ({'stub': None, 'bytes': 0, 'present': False}, False),
                          ({'stub': None, 'bytes': 0}, True)):
            evidence = {'availableBytes': 5, 'requiredBytes': 3, 'directories': [dict(row, directory='fedora')]}
            seen = {}
            def read(*args, **kw):
                seen.update(kw); return evidence
            with self.subTest(row=row), mock.patch.object(worker, 'probe_filesystem', return_value='vfat'), \
                    mock.patch.object(worker, 'read_esp_evidence', side_effect=read):
                self.assertIs(worker.kept_esp_v2({}, part, 0)['fedora'], want)
                self.assertEqual(seen, {'presence': True})

    def test_cli_mode_and_output_cap(self):
        with mock.patch.object(worker.os, 'geteuid', return_value=0), mock.patch.object(worker, 'probe_manual_v2', return_value={'x': 'y' * 20000}), \
                mock.patch.object(sys, 'argv', ['w', '--admit-v2', '/dev/vda', '{}', '{}']), mock.patch.object(worker.sys, 'stdout') as out:
            self.assertEqual(worker.main(), 0)
        self.assertIn('y' * 100, out.write.call_args.args[0])
        with mock.patch.object(worker.os, 'geteuid', return_value=0), \
                mock.patch.object(worker, 'probe_manual_v2', return_value={'x': 'y' * worker.MANUAL_V2_OUTPUT_LIMIT}), \
                mock.patch.object(sys, 'argv', ['w', '--admit-v2', '/dev/vda', '{}', '{}']):
            self.assertEqual(worker.main(), 2)


class Requests(Fixture):
    def test_v2_validate_and_install_shapes(self):
        disk = linux_disk()
        data = validate_request(disk, OLD_LINUX_OPS)
        request = self.parse(data)
        self.assertEqual(request.manual_v2, gpt.manual_request_v2(data['manual']))
        self.assertEqual((request.erase_systems, request.manual_choices, request.systems_fingerprint), (False, None, data['systemsFingerprint']))
        for change in ({'eraseSystems': 1}, {'systemsFingerprint': 'x'}, {'tableFingerprint': None},
                       {'esp': {}}, {'confirmedPlan': {}}, {'confirmDestructive': True}):
            with self.subTest(change=change), self.assertRaises(helper.HelperError) as caught:
                self.parse({**data, **change})
            self.assertEqual(caught.exception.code, 'INVALID_REQUEST')
        for drop in ('eraseSystems', 'systemsFingerprint', 'tableFingerprint', 'expectedDevice'):
            with self.assertRaises(helper.HelperError):
                self.parse({k: v for k, v in data.items() if k != drop})
        bad = copy.deepcopy(data); bad['manual']['operations'][0]['mountPoint'] = '/proc'
        with self.assertRaises(helper.HelperError) as caught:
            self.parse(bad)
        self.assertEqual(caught.exception.message, 'Manual plan invalid: mount_point')
        self.assertTrue(self.parse(validate_request(disk, NewTable.OPS, True, True)).erase_systems)
        # Task 3b: an existing table may erase systems too (admission decides whether anything is erased).
        self.assertTrue(self.parse({**data, 'eraseSystems': True}).erase_systems)
        with self.assertRaises(helper.HelperError):
            self.parse({**data, 'protocolVersion': 1})
        install = install_request(disk, OLD_LINUX_OPS)
        self.assertEqual(self.parse(install).manual_v2, request.manual_v2)
        self.assertEqual((self.parse(install).erase_systems, self.parse(install).confirmed_erased), (False, []))
        # Task 4b F2: install confirms the exact list (was: eraseSystems true/false).
        for change in ({'confirmDestructive': False}, {'confirmedPlan': {}}, {'systemsFingerprint': 'a' * 64}, {'eraseSystems': True},
                       {'confirmedErasedSystems': None}, {'confirmedErasedSystems': {}}, {'confirmedErasedSystems': [{'number': 2}]},
                       {'confirmedErasedSystems': [{'number': 2, 'kind': 'mac'}]}, {'confirmedErasedSystems': [{'number': -1, 'kind': 'linux'}]},
                       {'confirmedErasedSystems': [{'number': 4097, 'kind': 'linux'}]}, {'confirmedErasedSystems': [{'number': True, 'kind': 'linux'}]},
                       {'confirmedErasedSystems': [{'number': 2, 'kind': 'linux', 'x': 1}]},
                       {'confirmedErasedSystems': [{'number': 3, 'kind': 'linux'}, {'number': 2, 'kind': 'linux'}]},
                       {'confirmedErasedSystems': [{'number': 2, 'kind': 'linux'}, {'number': 2, 'kind': 'linux'}]},
                       {'confirmedErasedSystems': [{'number': 2, 'kind': 'windows'}, {'number': 2, 'kind': 'linux'}]},
                       {'confirmedErasedSystems': [{'number': n, 'kind': 'linux'} for n in range(130)]}):
            with self.subTest(change=change), self.assertRaises(helper.HelperError) as caught:
                self.parse({**install, **change})
            self.assertEqual(caught.exception.code, 'INVALID_REQUEST')
        with self.assertRaises(helper.HelperError):
            self.parse({k: v for k, v in install.items() if k != 'confirmedErasedSystems'})
        # D2 review: the install confirms the EFI/fedora verdict the Summary showed (a bool, install only).
        self.assertIs(self.parse(install).confirmed_reuses, False)
        self.assertIs(self.parse({**install, 'confirmedReusesEspFedora': True}).confirmed_reuses, True)
        self.assertIsNone(self.parse(data).confirmed_reuses)
        for bad in ({k: v for k, v in install.items() if k != 'confirmedReusesEspFedora'}, {**install, 'confirmedReusesEspFedora': 1},
                    {**install, 'confirmedReusesEspFedora': None}, {**data, 'confirmedReusesEspFedora': False}):
            with self.subTest(bad=bad), self.assertRaises(helper.HelperError) as caught:
                self.parse(bad)
            self.assertEqual(caught.exception.code, 'INVALID_REQUEST')
        confirmed = [{'number': 0, 'kind': 'encrypted'}, {'number': 2, 'kind': 'linux'}, {'number': 2, 'kind': 'windows'}]
        parsed = self.parse({**install, 'confirmedErasedSystems': confirmed})
        self.assertEqual((parsed.erase_systems, parsed.confirmed_erased), (True, confirmed))
        self.assertTrue(self.parse({**install, 'confirmedErasedSystems': [{'number': n, 'kind': 'linux'} for n in range(129)]}).erase_systems)
        self.assertEqual(self.parse({**install, 'uiLanguage': 'tr', 'includeFailureTail': True}).ui_language, 'tr')

    def test_request_size_caps(self):
        self.assertEqual(helper.MAX_V2_MANUAL_REQUEST_BYTES, gpt.V2_MAX_REQUEST_JSON)
        disk = fixture_disk()
        options = ['commit=300', 'data=ordered', 'discard', 'errors=remount-ro', 'lazytime', 'noatime', 'nodev', 'noexec', 'nofail',
                   'nosuid', 'x-gvfs-show', 'x-systemd.device-timeout=9999s']
        ops = [create(1 + 700 * i, 600, 'ext4', '/d%02d/%s/%s' % (i, 'a' * 50, 'b' * 50), gptName='n' * 30, label='l' * 16,
                      mountOptions=options) for i in range(64)]
        data = validate_request(disk, ops, True)
        raw = json.dumps(data).encode()
        self.assertGreater(len(raw), helper.MAX_REQUEST_BYTES)
        self.assertEqual(helper.parse_request(raw, 2).operation, 'validate-manual-plan')
        padded = json.dumps({**legacy.install_request(), 'protocolVersion': 2, 'confirmedSystemsFingerprint': 'a' * 64}).encode()
        padded = padded[:-1] + b' ' * (helper.MAX_REQUEST_BYTES) + b'}'
        with self.assertRaises(helper.HelperError) as caught:
            helper.parse_request(padded, 2)
        self.assertEqual(caught.exception.code, 'REQUEST_TOO_LARGE')
        with self.assertRaises(helper.HelperError) as caught:
            helper.parse_request(raw[:-1] + b' ' * helper.MAX_V2_MANUAL_REQUEST_BYTES + b'}', 2)
        self.assertEqual(caught.exception.code, 'REQUEST_TOO_LARGE')


class Admission(Fixture):
    def windows(self):
        system = V2System(fixture_disk()); size = part_bytes(system.disk.v2(), 3)
        system.fs[3] = 'ntfs'; system.facts[3] = ntfs_facts(size)
        system.rows[3] = {'state': 'ok', 'fileSystem': 'ntfs', 'system': 'windows'}
        return system

    # ---- accept paths ----
    def test_windows_fixture_plan_is_admitted(self):
        system = self.windows()
        result = self.validate(system, FIXTURE['operations'])
        self.assertEqual(result, {'plan': gpt.manual_plan_v2(system.disk.v2(), manual_request(FIXTURE['operations'])), 'erasedSystems': [],
                                  'reusesEspFedora': False})
        self.assertEqual(system.calls, ['probe', 'evidence', ('facts', 3), 'probe'])

    def test_old_linux_reuse_with_kept_home_and_grows(self):
        system = V2System(linux_disk())
        self.assertIn('plan', self.validate(system, OLD_LINUX_OPS[:1] + [{'kind': 'delete', 'number': 2}, HOME_KEEP,
                                                                         create(600, 40000, 'btrfs', '/')]))
        size = part_bytes(system.disk.v2(), 3)
        system.fs[3] = 'ext4'; system.facts[3] = ext4_facts(size)
        grow = [ESP_KEEP, {'kind': 'delete', 'number': 2}, resize(3, 122880, 'ext4', '/home'), create(600, 40000, 'btrfs', '/')]
        self.assertIn('plan', self.validate(system, grow))
        self.assertIn(('facts', 3), system.calls)
        system.calls.clear(); system.fs[3] = 'xfs'; system.rows[3] = {'fileSystem': 'xfs'}
        self.assertIn('plan', self.validate(system, [dict(op, fileSystem='xfs') if op.get('number') == 3 else op for op in grow]))
        self.assertNotIn(('facts', 3), system.calls)  # XFS has no facts engine: it only grows

    def test_new_table_on_blank_disks_needs_no_confirmation(self):
        self.assertEqual(self.validate(V2System(RawDisk()), NewTable.OPS, True)['erasedSystems'], [])
        empty = copy.deepcopy(FIXTURE['snapshot']); empty['partitions'] = []
        self.assertEqual(self.validate(V2System(Disk(empty)), NewTable.OPS, True)['erasedSystems'], [])

    def test_format_of_an_unoccupied_esp_and_a_plain_data_partition(self):
        system = V2System(linux_disk()); system.rows[2] = {'state': 'ok', 'fileSystem': 'ext4'}
        ops = [dict(ROOT_FORMAT, number=1, fileSystem='vfat', mountPoint='/boot/efi', flags=['esp']), dict(ROOT_FORMAT), HOME_KEEP]
        self.assertIn('plan', self.validate(system, ops))

    # ---- refusals ----
    def test_other_os_partition_is_erased_only_with_the_confirmation(self):
        # Task 3b (prototype "Eski Linux'lu disk"): an OS tree or boot files on a deleted or formatted
        # partition is an erased system that needs eraseSystems, like a new table (was: other_os).
        for change in ({'system': 'linux'}, {'system': 'windows'}, {'bootFiles': 'linux'}, {'bootFiles': 'windows'}):
            kind = change.get('system') or change['bootFiles']
            for ops in (OLD_LINUX_OPS, [ESP_KEEP, {'kind': 'delete', 'number': 2}, HOME_KEEP, create(600, 40000, 'btrfs', '/')]):
                system = V2System(linux_disk()); system.rows[2] = {'state': 'ok', 'fileSystem': 'ext4', **change}
                self.refused('Manual plan refused: erase_systems', system, ops)
                self.assertEqual(self.validate(system, ops, erase=True)['erasedSystems'], [{'number': 2, 'kind': kind}])
        # Windows' MSR and recovery partitions by type, before any partition is opened: never, confirmed or not.
        system = self.windows()
        self.refused('Manual plan refused: other_os 2', system, [{'kind': 'delete', 'number': 2}, *FIXTURE['operations']], erase=True)
        self.assertEqual(system.calls, ['probe'])
        # The fixture's Recovery entry is platform-required (attribute bit 0): the plan itself refuses it.
        self.refused('Manual plan invalid: protected_slot', self.windows(), [{'kind': 'delete', 'number': 4}, *FIXTURE['operations']],
                     erase=True)

    def test_old_linux_root_is_replaced_and_home_kept_after_confirmation(self):
        system = V2System(linux_disk()); system.rows[2] = {'state': 'ok', 'fileSystem': 'ext4', 'system': 'linux', 'bootFiles': 'linux'}
        self.refused('Manual plan refused: erase_systems', system, OLD_LINUX_OPS)
        result = self.validate(system, OLD_LINUX_OPS, erase=True, scan=scan_with([esp_system(kind='linux', directory='ubuntu')]))
        self.assertEqual(result, {'plan': gpt.manual_plan_v2(system.disk.v2(), manual_request(OLD_LINUX_OPS)),
                                  'erasedSystems': [{'number': 2, 'kind': 'linux'}], 'reusesEspFedora': False})
        home = next(r for r in result['plan']['partitions'] if r['number'] == 3)
        self.assertEqual((home['operation'], home['mountPoint']), ('keep', '/home'))

    def test_kept_system_path_holding_an_os_is_refused(self):
        # Task 5: the copy writes the new system into whatever is mounted at /, /boot and /var. A kept partition
        # there that holds an OS tree or boot files would be overwritten in place: refused, confirmed or not
        # (admission inspects kept rows like erased ones). Final fixes G1: the same at every other mount point
        # (a kept /home or data path holding an OS tree or boot files is refused) unless it is mounted read-only.
        def keep(mount, options=()):
            return [ESP_KEEP, {'kind': 'keep', 'number': 2, 'fileSystem': 'ext4', 'mountPoint': mount, 'mountOptions': list(options)},
                    create(143880, 40000, 'btrfs', '/') if mount != '/' else create(143880, 1024, 'ext4', '/boot')]
        for mount in ('/', '/boot', '/var'):
            for evidence in ({'system': 'linux'}, {'bootFiles': 'linux'}, {'system': 'windows', 'bootFiles': 'windows'}):
                with self.subTest(mount=mount, evidence=evidence):
                    system = V2System(linux_disk()); system.rows[2] = dict(evidence)
                    self.refused('Manual plan refused: other_os 2', system, keep(mount))
                    self.refused('Manual plan refused: other_os 2', system, keep(mount), erase=True)
            with self.subTest(mount=mount, evidence=None):
                # Phase 2a / D: without an OS tree it still needs the worker's empty proof.
                self.refused('Manual plan refused: kept_not_empty 2', V2System(linux_disk()), keep(mount))
                system = V2System(linux_disk()); system.rows[2] = {'emptyFreeBytes': 30 * GIB}
                self.assertIn('plan', self.validate(system, keep(mount)))
        for mount in ('/home', '/srv/old'):
            for evidence in ({'system': 'linux'}, {'bootFiles': 'linux'}, {'system': 'linux', 'bootFiles': 'linux'}):
                with self.subTest(mount=mount, evidence=evidence):
                    system = V2System(linux_disk()); system.rows[2] = dict(evidence)
                    self.refused('Manual plan refused: other_os 2', system, keep(mount))
                    self.refused('Manual plan refused: other_os 2', system, keep(mount), erase=True)
                    # Read-only: nothing of the install writes it, the new system mounts it read-only too.
                    self.assertIn('plan', self.validate(system, keep(mount, ['ro'])))
            with self.subTest(mount=mount, evidence=None):
                self.assertIn('plan', self.validate(V2System(linux_disk()), keep(mount)))
        # The copy targets stay refused even read-only (the plan forbids ro at /, /boot and /var anyway).
        system = V2System(linux_disk()); system.rows[2] = {'system': 'linux'}
        self.refused('Manual plan invalid: mount_options', system, keep('/var', ['ro']))

    def test_kept_system_path_only_when_proven_empty(self):
        # Phase 2a / D: a partition kept unformatted as /, /boot or /var: only with the worker's empty proof (clean, no
        # replay, unique UUID, nothing but an empty lost+found), confirmed or not; an OS tree stays other_os first.
        def keep(mount, fs='ext4'):
            return [ESP_KEEP, {'kind': 'keep', 'number': 2, 'fileSystem': fs, 'mountPoint': mount, 'mountOptions': []},
                    create(143880, 40000, 'btrfs', '/') if mount != '/' else create(143880, 2048, 'ext4', '/boot')]
        for mount in ('/', '/boot', '/var'):
            for fs in ('ext4',) if mount == '/boot' else ('ext4', 'xfs', 'btrfs'):  # /boot is ext4 (plan rule mount_fs)
                with self.subTest(mount=mount, fs=fs):
                    system = V2System(linux_disk()); system.rows[2] = {'fileSystem': fs}
                    self.refused('Manual plan refused: kept_not_empty 2', system, keep(mount, fs))
                    self.refused('Manual plan refused: kept_not_empty 2', system, keep(mount, fs), erase=True)
                    system.rows[2]['emptyFreeBytes'] = 0
                    self.assertEqual(self.validate(system, keep(mount, fs))['erasedSystems'], [])
            for evidence in ({'system': 'linux'}, {'bootFiles': 'linux'}):
                with self.subTest(mount=mount, evidence=evidence):
                    system = V2System(linux_disk()); system.rows[2] = dict(evidence, emptyFreeBytes=GIB)
                    self.refused('Manual plan refused: other_os 2', system, keep(mount))
        # Other kept mount points need no proof (unchanged), and get none from the worker.
        self.assertIn('plan', self.validate(V2System(linux_disk()), keep('/srv')))
        # Review 2: a resized partition at /, /boot or /var is refused here too (was: left to Dart's kept_system), before
        # any resize facts are read; at a data mount point it stays a resize.
        for mount in ('/', '/boot', '/var'):
            with self.subTest(resized=mount):
                system = V2System(linux_disk()); system.fs[2] = 'ext4'; system.facts[2] = ext4_facts(part_bytes(system.disk.v2(), 2))
                system.rows[2] = {'emptyFreeBytes': GIB}
                ops = [ESP_KEEP, resize(2, 40000, 'ext4', mount),
                       create(143880, 2048, 'ext4', '/boot') if mount == '/' else create(143880, 40000, 'btrfs', '/')]
                self.refused('Manual plan refused: kept_resized 2', system, ops)
                self.assertNotIn(('facts', 2), system.calls)
        system = V2System(linux_disk()); system.fs[2] = 'ext4'; system.facts[2] = ext4_facts(part_bytes(system.disk.v2(), 2))
        self.assertIn('plan', self.validate(system, [ESP_KEEP, resize(2, 40000, 'ext4', '/srv'), create(143880, 40000, 'btrfs', '/')]))
        # Reviews 3/4: the worker's reason picks the refusal; content, unclean or no reason is kept_not_empty.
        for problem, code in (('uuid', 'kept_uuid_duplicate'), ('features', 'kept_features'), ('content', 'kept_not_empty'),
                              ('unclean', 'kept_not_empty'), (None, 'kept_not_empty')):
            with self.subTest(problem=problem):
                system = V2System(linux_disk()); system.rows[2] = {'keptProblem': problem}
                self.refused('Manual plan refused: %s 2' % code, system, keep('/'))

    def test_kept_fat_with_efi_loaders_only_as_the_esp(self):
        # Final fixes G4: the plan refuses a kept ESP-type partition anywhere but /boot/efi (esp_mount); a FAT data
        # partition holding EFI loaders (another system's boot) is refused by its evidence at any mount point.
        ops = [ESP_KEEP, {'kind': 'keep', 'number': 3, 'fileSystem': 'vfat', 'mountPoint': '/srv/fat', 'mountOptions': []},
               create(143880, 40000, 'btrfs', '/')]
        for loaders in (['windows'], ['linux'], ['linux', 'windows']):
            with self.subTest(loaders=loaders):
                system = V2System(linux_disk()); system.rows[3] = {'fileSystem': 'vfat', 'espLoaders': loaders}
                self.refused('Manual plan refused: occupied_esp 3', system, ops)
                self.refused('Manual plan refused: occupied_esp 3', system, ops[:1] + [dict(ops[1], mountOptions=['ro'])] + ops[2:])
        self.assertIn('plan', self.validate(V2System(linux_disk()), ops))
        moved = [dict(ESP_KEEP, mountPoint='/srv/efi'), create(143880, 600, 'vfat', '/boot/efi', flags=['esp']),
                 create(144480, 40000, 'btrfs', '/')]
        self.refused('Manual plan invalid: esp_mount', V2System(linux_disk()), moved)

    def test_windows_data_partition_is_deleted_after_confirmation(self):
        ops = [ESP_KEEP, {'kind': 'delete', 'number': 3}, *FIXTURE['operations'][2:]]
        scan = scan_with([esp_system()])
        system = self.windows()
        self.refused('Manual plan refused: erase_systems', system, ops, scan=scan)
        self.assertEqual(self.validate(system, ops, erase=True, scan=scan)['erasedSystems'], [{'number': 3, 'kind': 'windows'}])
        # A hibernated (Fast Startup) Windows is never erased, confirmed or not.
        system = self.windows(); system.rows[3] = {'state': 'hibernated', 'fileSystem': 'ntfs'}
        self.refused('Manual plan refused: hibernated 3', system, ops, erase=True, scan=scan)

    def test_confirmation_never_unlocks_the_hard_refusals(self):
        esp_format = [dict(ROOT_FORMAT, number=1, fileSystem='vfat', mountPoint='/boot/efi', flags=['esp']), dict(ROOT_FORMAT), HOME_KEEP]
        linux_root = {'state': 'ok', 'fileSystem': 'ext4', 'system': 'linux'}
        # Windows' ESP: by the scan, by its loaders, by boot files on an ESP-type partition; unreadable ESP.
        for scan, row, code in ((scan_with([esp_system()]), {}, 'occupied_esp'),
                                (scan_with(), {'state': 'ok', 'fileSystem': 'vfat', 'espLoaders': ['windows']}, 'occupied_esp'),
                                (scan_with(), {'state': 'ok', 'fileSystem': 'vfat', 'bootFiles': 'windows'}, 'other_os'),
                                (scan_with([], [{'disk': '/dev/vda', 'partitionNumber': 1}]), {}, 'unreadable_esp')):
            system = V2System(linux_disk()); system.rows[2] = linux_root
            if row:system.rows[1] = row
            self.refused('Manual plan refused: %s 1' % code, system, esp_format, erase=True, scan=scan)
        # Uninspectable, hibernated or in-use content of an erased partition.
        for row, code in (({'state': 'unreadable', 'fileSystem': 'crypto_LUKS'}, 'unreadable'),
                          ({'state': 'unreadable', 'fileSystem': 'BitLocker'}, 'unreadable'),
                          ({'state': 'unreadable', 'fileSystem': None}, 'unreadable'),
                          ({'state': 'ok', 'fileSystem': 'swap', 'swapHibernated': True}, 'hibernated'),
                          ({'state': 'busy', 'fileSystem': None}, 'busy'), ({'state': 'live', 'fileSystem': None}, 'live'),
                          ({'state': 'swap_active', 'fileSystem': None}, 'swap_active')):
            system = V2System(linux_disk()); system.rows[2] = row
            self.refused('Manual plan refused: %s 2' % code, system, OLD_LINUX_OPS, erase=True)
        system = V2System(linux_disk()); system.rows[2] = linux_root; system.hibernation = True
        self.refused('Manual plan refused: hibernated 2', system, OLD_LINUX_OPS, erase=True)

    def test_a_confirmation_with_nothing_to_erase_is_refused(self):
        # Canonical requests: eraseSystems is true exactly when something is erased (existing or new table).
        self.refused('Manual plan refused: nothing_to_erase', V2System(linux_disk()), OLD_LINUX_OPS, erase=True)
        self.refused('Manual plan refused: nothing_to_erase', V2System(RawDisk()), NewTable.OPS, True, True)

    def test_occupied_or_unreadable_esp_is_never_formatted_or_deleted(self):
        ops = [dict(ROOT_FORMAT, number=1, fileSystem='vfat', mountPoint='/boot/efi', flags=['esp']), dict(ROOT_FORMAT), HOME_KEEP]
        for scan in (scan_with([esp_system()]), scan_with([esp_system(number=9, disk='/dev/sdz', guid='22222222-2222-2222-2222-222222222222')]),
                     scan_with([esp_system(kind='linux', directory='ubuntu')])):
            system = V2System(linux_disk()); system.rows[2] = {'state': 'ok', 'fileSystem': 'ext4'}
            self.refused('Manual plan refused: occupied_esp 1', system, ops, scan=scan)
            self.assertEqual(system.calls, ['probe'])
        system = V2System(linux_disk())
        self.refused('Manual plan refused: unreadable_esp 1', system, ops, scan=scan_with([], [{'disk': '/dev/vda', 'partitionNumber': 1}]))
        system = V2System(linux_disk()); system.rows[1] = {'state': 'ok', 'fileSystem': 'vfat', 'espLoaders': ['linux']}
        self.refused('Manual plan refused: occupied_esp 1', system, ops)
        # Another disk's systems never block; a kept occupied ESP is reused (v1 semantics).
        self.assertIn('plan', self.validate(V2System(linux_disk()), OLD_LINUX_OPS,
                                            scan=scan_with([esp_system(number=1, disk='/dev/sdz', guid='99999999-9999-4999-8999-999999999999')])))
        self.assertIn('plan', self.validate(V2System(linux_disk()), OLD_LINUX_OPS, scan=scan_with([esp_system()])))

    def test_mounted_live_or_swapping_partitions_are_refused_in_every_role(self):
        for state in ('busy', 'live', 'swap_active'):
            for number in (1, 2, 3):
                system = V2System(linux_disk()); system.rows[number] = {'state': state, 'fileSystem': None}
                self.refused('Manual plan refused: %s %d' % (state, number), system, OLD_LINUX_OPS)
            system = V2System(linux_disk()); system.rows[2] = {'state': state, 'fileSystem': None}
            self.refused('Manual plan refused: %s 2' % state, system, NewTable.OPS, True, True)

    def test_file_system_claim_must_match_the_probe(self):
        for row in ({'fileSystem': 'xfs'}, {'state': 'none', 'fileSystem': None}, {'state': 'unreadable', 'fileSystem': 'crypto_LUKS'}):
            system = V2System(linux_disk()); system.rows[3] = row
            self.refused('Manual plan refused: fs_mismatch 3', system, OLD_LINUX_OPS)
        system = V2System(linux_disk()); system.rows[3] = {'state': 'unreadable', 'fileSystem': 'ext4'}
        self.refused('Manual plan refused: unreadable 3', system, OLD_LINUX_OPS)
        system = V2System(fixture_disk()); system.fs[3] = 'ext4'; system.facts[3] = ext4_facts(part_bytes(system.disk.v2(), 3))
        self.refused('Manual plan refused: fs_mismatch 3', system, FIXTURE['operations'])  # engine magic says ext4

    def test_grow_only_into_adjacent_free_space(self):
        system = V2System(linux_disk())
        # Partition 2 cannot grow over partition 3: the plan's overlap rule.
        self.refused('Manual plan invalid: overlap', system, [ESP_KEEP, resize(2, 81920, 'ext4', '/'), HOME_KEEP])
        # Defence in depth: a plan claiming such a grow is refused by the helper's own range check. (Görev D review 2:
        # at /srv, since a resized / is now kept_resized before any range check.)
        ops = [ESP_KEEP, resize(2, 30720, 'ext4', '/srv'), HOME_KEEP, create(143880, 40000, 'btrfs', '/')]
        snapshot = system.disk.v2(); plan = gpt.manual_plan_v2(snapshot, manual_request(ops))
        row = next(r for r in plan['partitions'] if r['number'] == 2)
        row.update(oldEndSector=row['endSector'] - 2048, endSector=84936703 + 4096)
        system.rows[2] = {'fileSystem': 'ext4'}
        with mock.patch.object(helper, 'manual_v2_plan', return_value=plan):
            self.refused('Manual plan refused: grow_not_free 2', system, ops)

    def test_xfs_never_shrinks(self):
        system = V2System(linux_disk())
        self.refused('Manual plan invalid: resize_type', system, [ESP_KEEP, ROOT_FORMAT, resize(3, 51200, 'xfs', '/home')])
        snapshot = system.disk.v2(); plan = gpt.manual_plan_v2(snapshot, manual_request([ESP_KEEP, ROOT_FORMAT, resize(3, 51200, 'ext4', '/home')]))
        next(r for r in plan['partitions'] if r['number'] == 3)['fileSystem'] = 'xfs'
        with mock.patch.object(helper, 'manual_v2_plan', return_value=plan):
            self.refused('Manual plan refused: cannot_shrink 3', system, [ESP_KEEP, ROOT_FORMAT, resize(3, 51200, 'ext4', '/home')])

    def test_ntfs_shrink_follows_the_faz3_rules(self):
        for refusal, code in (('hibernated', 'hibernated'), ('dirty', 'dirty'), ('unreadable', 'unreadable')):
            system = self.windows(); system.facts[3] = {'refusal': refusal}
            self.refused('Manual plan refused: %s 3' % code, system, FIXTURE['operations'])
        system = self.windows(); system.rows[3] = {'state': 'hibernated', 'fileSystem': 'ntfs'}
        self.refused('Manual plan refused: hibernated 3', system, FIXTURE['operations'])
        system = self.windows(); system.facts[3] = ntfs_facts(part_bytes(system.disk.v2(), 3), state='resumable')
        self.refused('Manual plan refused: dirty 3', system, FIXTURE['operations'])
        # Windows keeps its minimum + 20 GiB; plain data + 1 GiB.
        system = self.windows(); system.facts[3] = ntfs_facts(part_bytes(system.disk.v2(), 3), minimum=81 * GIB)
        self.refused('Manual plan refused: below_keep_floor 3', system, FIXTURE['operations'])
        system.rows[3] = {'system': None}
        self.assertIn('plan', self.validate(system, FIXTURE['operations']))
        system = self.windows(); system.tools.discard('/usr/bin/ntfsresize')
        self.refused('Manual plan refused: resize_tool 3', system, FIXTURE['operations'])
        system = self.windows(); system.fs[3] = None
        self.refused('Manual plan refused: unreadable 3', system, FIXTURE['operations'])

    def test_a_cut_the_rounding_unit_swallows_is_refused(self):
        disk = linux_disk(); disk.put(dict(disk.row(3), endSector=294651903 + 64 * 2048))  # 100 GiB + 64 MiB
        system = V2System(disk); size = part_bytes(disk.v2(), 3)
        system.fs[3] = 'ext4'; facts = ext4_facts(size); facts['volumeBytes'] = 100 * GIB  # 800 whole groups
        system.facts[3] = facts
        self.refused('Manual plan refused: cannot_shrink 3', system, [ESP_KEEP, ROOT_FORMAT, resize(3, 102400 + 63, 'ext4', '/home')])
        self.assertIn('plan', self.validate(system, [ESP_KEEP, ROOT_FORMAT, resize(3, 102400 - 200, 'ext4', '/home')]))

    def test_hibernation_anywhere_refuses_linux_file_systems(self):
        for setup, code in ((lambda s: setattr(s, 'hibernation', True), 'hibernated'), (lambda s: setattr(s, 'hibernation', None), 'unreadable'),
                            (lambda s: s.rows.update({3: {'swapHibernated': True}}), 'hibernated'),
                            (lambda s: s.rows.update({3: {'swapUnknown': True}}), 'unreadable')):
            system = V2System(linux_disk()); setup(system)
            self.refused('Manual plan refused: %s 3' % code, system, OLD_LINUX_OPS)
        # Nothing Linux touched: the scan does not matter.
        system = V2System(fixture_disk()); system.hibernation = None
        self.assertIn('plan', self.validate(system, REUSE_OPS[:1] + [create(164864, 40960, 'btrfs', '/')]))
        swap = V2System(linux_disk()); swap.rows[2] = {'state': 'ok', 'fileSystem': 'swap', 'swapHibernated': True}
        self.refused('Manual plan refused: hibernated 2', swap, OLD_LINUX_OPS)

    def test_content_that_cannot_be_inspected_is_never_erased(self):
        for row in ({'state': 'unreadable', 'fileSystem': 'crypto_LUKS'}, {'state': 'unreadable', 'fileSystem': 'BitLocker'},
                    {'state': 'unreadable', 'fileSystem': None}):
            system = V2System(linux_disk()); system.rows[2] = row
            self.refused('Manual plan refused: unreadable 2', system, OLD_LINUX_OPS)
        # Task 4b F1: LVM and RAID members have their own refusal (was: unreadable 2).
        for kind in ('LVM2_member', 'linux_raid_member'):
            system = V2System(linux_disk()); system.rows[2] = {'state': 'unreadable', 'fileSystem': kind}
            self.refused('Manual plan refused: lvm_raid 2', system, OLD_LINUX_OPS)

    def test_lvm_and_raid_members_are_refused_in_every_role(self):
        # Task 4b F1: an LVM PV or a RAID member (md, Intel IMSM, DDF) is never erased, kept or resized, confirmed
        # or not, under a new table too: by its content signature, by its type GUID, or as the whole disk.
        for kind in helper.MANUAL_V2_MEMBERS:
            for number, ops, new_table in ((2, OLD_LINUX_OPS, False), (3, OLD_LINUX_OPS, False), (2, NewTable.OPS, True)):
                for erase in (False, True):
                    with self.subTest(kind=kind, number=number, new_table=new_table, erase=erase):
                        system = V2System(linux_disk()); system.rows[number] = {'state': 'unreadable', 'fileSystem': kind}
                        self.refused('Manual plan refused: lvm_raid %d' % number, system, ops, new_table, erase)
        for guid in helper.MANUAL_V2_MEMBER_TYPES:
            # (A resize of such a type never gets here: the plan refuses it as resize_type.)
            for number, ops, new_table in ((2, OLD_LINUX_OPS, False), (3, OLD_LINUX_OPS, False), (2, NewTable.OPS, True)):
                with self.subTest(guid=guid, number=number, new_table=new_table):
                    disk = linux_disk(); disk.put(dict(disk.row(number), typeGuid=guid))
                    system = V2System(disk); system.rows[number] = {'state': 'ok', 'fileSystem': 'ext4'}
                    system.fs[3] = 'ext4'; system.facts[3] = ext4_facts(part_bytes(disk.v2(), 3))
                    self.refused('Manual plan refused: lvm_raid %d' % number, system, ops, new_table, new_table)
                    self.assertEqual(system.calls, ['probe'])  # before any partition is opened
        size = RawDisk().device['size']
        for magic in ((512, b'LABELONE' + bytes(16) + b'LVM2 001'), (4096, struct.pack('<I', 0xa92b4efc)),
                      (size - 1024, b'Intel Raid ISM Cfg Sig. '), (size - 512, b'\xde\x11\xde\x11')):
            disk = RawDisk(); disk.extra[magic[0]] = magic[1]
            for erase in (False, True):
                system = V2System(disk)
                self.refused('Manual plan refused: lvm_raid 0', system, NewTable.OPS, True, erase)
                self.assertEqual(system.calls, ['probe'])
        # A kernel partition of a disk without a GPT (an MBR LVM PV) by its content.
        mbr = bytearray(512); mbr[510:512] = b'\x55\xaa'; mbr[450] = 0x8e; struct.pack_into('<II', mbr, 454, 2048, 204800)
        disk = RawDisk(); disk.extra[0] = bytes(mbr)
        system = V2System(disk, kernel={1: (MIB, 100 * MIB)}); system.rows[1] = {'state': 'unreadable', 'fileSystem': 'LVM2_member'}
        self.refused('Manual plan refused: lvm_raid 1', system, NewTable.OPS, True, True)

    def test_encrypted_content_is_named_encrypted(self):
        # Task 4b F1: LUKS and BitLocker are 'encrypted' in erasedSystems (a new table); an existing table still refuses them.
        for kind in ('crypto_LUKS', 'BitLocker'):
            system = V2System(linux_disk()); system.rows[2] = {'state': 'unreadable', 'fileSystem': kind}
            self.assertEqual(self.validate(system, NewTable.OPS, True, True)['erasedSystems'], [{'number': 2, 'kind': 'encrypted'}])
            self.refused('Manual plan refused: unreadable 2', system, OLD_LINUX_OPS, erase=True)
        system = V2System(linux_disk()); system.rows[2] = {'state': 'unreadable', 'fileSystem': None}
        self.assertEqual(self.validate(system, NewTable.OPS, True, True)['erasedSystems'], [{'number': 2, 'kind': 'unknown'}])
        for offset, magic in ((0, b'LUKS\xba\xbe'), (3, b'-FVE-FS-')):
            disk = RawDisk(); disk.extra[offset] = magic
            self.assertEqual(self.validate(V2System(disk), NewTable.OPS, True, True)['erasedSystems'], [{'number': 0, 'kind': 'encrypted'}])

    def test_kept_esp_checks(self):
        for change, code in (({'usable': False}, 'esp_unusable'), ({'availableBytes': 10 * MIB}, 'esp_space'),
                             ({'availableBytes': None, 'requiredBytes': None}, 'esp_space'), ({'fedora': True}, 'shares_boot_dir')):
            system = V2System(linux_disk()); system.esp = change
            self.refused('Manual plan refused: %s 1' % code, system, OLD_LINUX_OPS)
        self.refused('Manual plan refused: shares_boot_dir 1', V2System(linux_disk()), OLD_LINUX_OPS,
                     scan=scan_with([esp_system(kind='linux', directory='Fedora')]))

    def test_old_fedora_esp_folder_is_reused_only_when_its_stub_proves_the_erased_system(self):
        # D2: an old Fedora / Ro-ASD on an existing table: its root (2) is formatted, the ESP (1) is kept and its
        # EFI/fedora stub names the erased root's file-system UUID (or its PARTUUID), unique on the computer: the
        # install may rewrite EFI/fedora in place (reusesEspFedora). Any other evidence keeps shares_boot_dir.
        root_uuid = '0b6c3f4e-1111-4222-8333-444455556666'
        root_guid = '66666666-6666-4666-8666-666666666666'
        home_uuid = '7c1e3a52-5d7e-4c9a-8d21-9a4c7e5b1f31'
        fedora = esp_system(kind='linux', directory='fedora')

        def old_fedora(change=None):
            system = V2System(linux_disk()); system.esp = {'fedora': True}
            system.rows[2] = {'state': 'ok', 'fileSystem': 'ext4', 'system': 'linux', 'bootFiles': 'linux'}
            system.identities[2] = {'fsUuid': root_uuid, 'fsUnique': True, 'partUnique': True}
            system.identities[3] = {'fsUuid': home_uuid, 'fsUnique': True, 'partUnique': True}
            system.stubs[(1, 'fedora')] = {'kind': 'fs', 'uuid': root_uuid}
            if change:
                change(system)
            return system

        system = old_fedora()
        result = self.validate(system, OLD_LINUX_OPS, erase=True, scan=scan_with([fedora]))
        self.assertEqual(result, {'plan': gpt.manual_plan_v2(system.disk.v2(), manual_request(OLD_LINUX_OPS)),
                                  'erasedSystems': [{'number': 2, 'kind': 'linux'}], 'reusesEspFedora': True})
        # Read-only evidence: the ESP's fedora stub and the identity of the erased system's partition, nothing else.
        self.assertEqual([c for c in system.calls if isinstance(c, tuple) and c[0] == 'replace-evidence'],
                         [('replace-evidence', None, 1, ('fedora',)), ('replace-evidence', 2, None, ())])
        # The PARTUUID form of the stub, and a deleted (not formatted) root, prove it too; so does a folder no scan found.
        self.assertTrue(self.validate(old_fedora(lambda s: s.stubs.update({(1, 'fedora'): {'kind': 'part', 'uuid': root_guid}})),
                                      OLD_LINUX_OPS, erase=True)['reusesEspFedora'])
        delete = [ESP_KEEP, {'kind': 'delete', 'number': 2}, HOME_KEEP, create(600, 40000, 'btrfs', '/')]
        self.assertTrue(self.validate(old_fedora(), delete, erase=True)['reusesEspFedora'])
        # Without the confirmation the plan is refused for the erase (the UI asks again with eraseSystems), never accepted.
        self.refused('Manual plan refused: erase_systems', old_fedora(), OLD_LINUX_OPS)
        refusals = {
            'stub names the kept /home': lambda s: s.stubs.update({(1, 'fedora'): {'kind': 'fs', 'uuid': home_uuid}}),
            'stub names a partition on another disk': lambda s: s.stubs.update(
                {(1, 'fedora'): {'kind': 'fs', 'uuid': '1' * 8 + '-1111-4111-8111-' + '1' * 12}}),
            'file-system UUID exists twice': lambda s: s.identities[2].update(fsUnique=False),
            'PARTUUID exists twice': lambda s: (s.stubs.update({(1, 'fedora'): {'kind': 'part', 'uuid': root_guid}}),
                                                s.identities[2].update(partUnique=False)),
            'no file-system UUID': lambda s: s.identities[2].update(fsUuid=None, fsUnique=False),
            'stub cannot be read': lambda s: s.stubs.clear(),
            'evidence fails': lambda s: setattr(s, 'evidence_fails', True),
            'formatted root is no erased system': lambda s: s.rows.update({2: {'state': 'ok', 'fileSystem': 'ext4'}}),
        }
        for name, change in refusals.items():
            with self.subTest(name):
                system = old_fedora(change)
                erase = name != 'formatted root is no erased system'
                self.refused('Manual plan refused: shares_boot_dir 1', system, OLD_LINUX_OPS, erase=erase)
        # Review: the stub names an erased system the helper did not see as Linux (a Windows tree, or Linux and Windows
        # evidence on the same partition): refused.
        for change in ({'system': 'windows', 'bootFiles': None}, {'system': 'linux', 'bootFiles': 'windows'}):
            with self.subTest(change=change):
                system = old_fedora(lambda s: s.rows[2].update(change))
                self.refused('Manual plan refused: shares_boot_dir 1', system, OLD_LINUX_OPS, erase=True)
        # Review: the scan could not read that ESP (its loaders are unknown): refused.
        self.refused('Manual plan refused: shares_boot_dir 1', old_fedora(), OLD_LINUX_OPS, erase=True,
                     scan=scan_with([], [{'disk': '/dev/vda', 'partitionNumber': 1}]))
        self.assertTrue(self.validate(old_fedora(), OLD_LINUX_OPS, erase=True,
                                      scan=scan_with([], [{'disk': '/dev/sdz', 'partitionNumber': 1}]))['reusesEspFedora'])
        # A Windows loader in EFI/fedora (the folder is not only the old Fedora's): refused.
        odd = dict(esp_system(kind='windows', directory='fedora'))
        self.refused('Manual plan refused: shares_boot_dir 1', old_fedora(), OLD_LINUX_OPS, erase=True, scan=scan_with([fedora, odd]))
        # A new table never reuses anything; no evidence is read.
        system = old_fedora()
        self.assertFalse(helper.manual_v2_fedora_reusable(system, system.device(), system.disk.v2(),
                                                          {'newTable': True, 'removed': [{'number': 2}], 'partitions': []}, 1,
                                                          [{'number': 2, 'kind': 'linux'}], scan_with(), '/dev/vda'))
        self.assertEqual(system.calls, [])

    def test_new_table_over_a_disk_with_windows(self):
        system = self.windows(); scan = scan_with([esp_system()])
        error = self.refused('Manual plan refused: erase_systems', system, NewTable.OPS, True, False, scan)
        result = self.validate(system, NewTable.OPS, True, True, scan)
        self.assertEqual(result['erasedSystems'], [{'number': 1, 'kind': 'windows'}, {'number': 2, 'kind': 'windows'},
                                                   {'number': 3, 'kind': 'windows'}, {'number': 4, 'kind': 'unknown'},
                                                   {'number': 4, 'kind': 'windows'}])
        self.assertTrue(error)

    def test_new_table_over_an_mbr_windows_disk(self):
        mbr = bytearray(512); mbr[510:512] = b'\x55\xaa'; mbr[450] = 0x07; struct.pack_into('<II', mbr, 454, 2048, 204800)
        disk = RawDisk(); disk.extra[0] = bytes(mbr)
        system = V2System(disk, kernel={1: (MIB, 100 * MIB)}); system.rows[1] = {'state': 'ok', 'fileSystem': 'ntfs', 'system': 'windows'}
        self.refused('Manual plan refused: erase_systems', system, NewTable.OPS, True)
        self.assertEqual(self.validate(system, NewTable.OPS, True, True)['erasedSystems'],
                         [{'number': 0, 'kind': 'unknown'}, {'number': 1, 'kind': 'windows'}])
        # Not blank by itself: a whole-disk LUKS container or file system needs the same confirmation.
        luks = RawDisk(); luks.extra[0] = b'LUKS\xba\xbe'
        self.refused('Manual plan refused: erase_systems', V2System(luks), NewTable.OPS, True)
        # Task 4b F1: a LUKS container is 'encrypted' (was 'unknown').
        self.assertEqual(self.validate(V2System(luks), NewTable.OPS, True, True)['erasedSystems'], [{'number': 0, 'kind': 'encrypted'}])

    def test_new_table_over_a_disk_without_gpt_lists_its_scanned_systems(self):
        # Task 4b F8: a system the ESP scan found on the target disk is an erasedSystems item there too.
        mbr = bytearray(512); mbr[510:512] = b'\x55\xaa'; mbr[450] = 0xef; struct.pack_into('<II', mbr, 454, 2048, 204800)
        disk = RawDisk(); disk.extra[0] = bytes(mbr)
        elsewhere = esp_system(number=1, disk='/dev/sdz', guid='99999999-9999-4999-8999-999999999999')
        scan = scan_with([esp_system(number=1, kind='linux', directory='ubuntu'), elsewhere])
        system = V2System(disk, kernel={1: (MIB, 100 * MIB)})
        self.refused('Manual plan refused: erase_systems', system, NewTable.OPS, True, False, scan)
        self.assertEqual(self.validate(system, NewTable.OPS, True, True, scan)['erasedSystems'],
                         [{'number': 0, 'kind': 'unknown'}, {'number': 1, 'kind': 'linux'}])
        unreadable = scan_with([], [{'disk': '/dev/vda', 'partitionNumber': 1}])
        self.assertEqual(self.validate(system, NewTable.OPS, True, True, unreadable)['erasedSystems'],
                         [{'number': 0, 'kind': 'unknown'}, {'number': 1, 'kind': 'unknown'}])
        # Only the other disk's system: nothing more than the disk itself.
        self.assertEqual(self.validate(system, NewTable.OPS, True, True, scan_with([elsewhere]))['erasedSystems'],
                         [{'number': 0, 'kind': 'unknown'}])
        # A scanned system on this disk outside the kernel's partitions: the scan and the probe disagree.
        stray = scan_with([esp_system(number=3, kind='linux', directory='ubuntu')])
        with self.assertRaises(helper.HelperError) as caught:
            self.validate(system, NewTable.OPS, True, True, stray)
        self.assertEqual(caught.exception.code, 'AMBIGUOUS_TOPOLOGY')

    def test_table_drift_is_device_changed(self):
        system = V2System(linux_disk()); data = validate_request(system.disk, OLD_LINUX_OPS)
        system.disk.put(dict(system.disk.row(3), name='moved'))
        with self.assertRaises(helper.HelperError) as caught:
            self.run_handle(data, system)
        self.assertEqual(caught.exception.code, 'DEVICE_CHANGED')
        system = V2System(linux_disk()); system.after_evidence = lambda: system.disk.put(dict(system.disk.row(3), name='moved'))
        with self.assertRaises(helper.HelperError) as caught:
            self.validate(system, OLD_LINUX_OPS)
        self.assertEqual(caught.exception.code, 'DEVICE_CHANGED')

    def test_worker_answers_are_strict(self):
        system = V2System(linux_disk())
        snapshot = system.disk.v2(); plan = gpt.manual_plan_v2(snapshot, manual_request(OLD_LINUX_OPS))
        slots = worker.admission_slots_v2(snapshot, plan)
        good = system.manual_v2_evidence(None, manual_request(OLD_LINUX_OPS))
        self.assertEqual(helper.normalize_manual_v2_evidence(good, snapshot, slots), good)
        proven = copy.deepcopy(good); proven['rows'][2]['emptyFreeBytes'] = 0
        self.assertEqual(helper.normalize_manual_v2_evidence(proven, snapshot, slots), proven)
        unproven = copy.deepcopy(good); unproven['rows'][2]['keptProblem'] = 'features'
        self.assertEqual(helper.normalize_manual_v2_evidence(unproven, snapshot, slots), unproven)
        for mutate in (lambda v: v['rows'].pop(), lambda v: v['rows'][0].update(number=2), lambda v: v['rows'][1].update(role='keep'),
                       lambda v: v['rows'][0].update(state='mounted'), lambda v: v['rows'][0].update(system='mac'),
                       lambda v: v['rows'][0].update(espLoaders=['windows', 'linux']), lambda v: v['rows'][1].update(system='linux'),
                       lambda v: v['rows'][0].update(fileSystem=None), lambda v: v['rows'][0].update(extra=1),
                       lambda v: v.update(hibernation=0), lambda v: v['esp'].update(usable=1), lambda v: v['esp'].update(requiredBytes=None),
                       lambda v: v.update(esp=[]),
                       # Phase 2a / D: free bytes only on a readable kept row, an int within the limits.
                       lambda v: v['rows'][1].update(emptyFreeBytes=5), lambda v: v['rows'][1].update(state='ok', fileSystem='ext4', emptyFreeBytes=5),
                       lambda v: v['rows'][2].update(emptyFreeBytes=True),
                       lambda v: v['rows'][2].update(emptyFreeBytes=-1), lambda v: v['rows'][2].update(emptyFreeBytes=gpt.MAX_BYTES + 1),
                       lambda v: v['rows'][2].update(emptyFreeBytes=5, state='unreadable', fileSystem=None),
                       lambda v: v['rows'][2].pop('emptyFreeBytes'),
                       # Review 3/4: a reason only on an unproven, readable kept row, one of the worker's.
                       lambda v: v['rows'][2].update(keptProblem='other'), lambda v: v['rows'][2].update(keptProblem='uuid', emptyFreeBytes=5),
                       lambda v: v['rows'][1].update(state='ok', fileSystem='ext4', keptProblem='uuid'),
                       lambda v: v['rows'][2].update(keptProblem='uuid', state='unreadable', fileSystem=None),
                       lambda v: v['rows'][2].pop('keptProblem')):
            broken = copy.deepcopy(good); mutate(broken)
            with self.assertRaises(ValueError):
                helper.normalize_manual_v2_evidence(broken, snapshot, slots)
        system.manual_v2_evidence = lambda device, manual: dict(good, esp=None)
        with self.assertRaises(helper.HelperError) as caught:
            self.validate(system, OLD_LINUX_OPS)
        self.assertEqual(caught.exception.code, 'AMBIGUOUS_TOPOLOGY')

    def test_refusal_codes_are_closed(self):
        with self.assertRaises(ValueError):
            helper.refuse_manual('anything')
        self.assertEqual(sorted(gpt.V2_ADMISSION_REFUSALS), list(gpt.V2_ADMISSION_REFUSALS))


class Install(Fixture):
    def test_install_admits_then_runs_the_backend_with_the_approval(self):
        # Task 4: the Task 3 hook ('Manual v2 installation is not yet supported.') became the backend run.
        system = V2System(linux_disk()); backend = mock.Mock(return_value={'installed': True})
        self.assertEqual(self.run_handle(install_request(system.disk, OLD_LINUX_OPS), system, backend=backend), {'installed': True})
        self.assertEqual(system.calls, ['probe', 'evidence', 'probe', 'proof'])
        effective, confirmed = backend.call_args.args[:2]
        self.assertEqual(confirmed, system.device())
        self.assertEqual(effective.source_snapshot, system.disk.v2())
        self.assertEqual(set(effective.confirmed_plan), {'intent', 'allocationGuids', 'proofSpec', 'preservationFingerprint', 'steps',
                                                        'reusesEspFedora', 'keptFreeBytes'})
        self.assertIs(effective.confirmed_plan['reusesEspFedora'], False)
        self.assertEqual(effective.confirmed_plan['keptFreeBytes'], {})
        # The old root keeps its Linux type, attributes and name: no table write, only its mkfs.
        self.assertEqual(effective.confirmed_plan['steps'], [{'kind': 'format', 'number': 2, 'fileSystem': 'btrfs'}])
        self.assertEqual((effective.retained_systems, effective.boot_menu), ([], 'hidden'))
        system = V2System(linux_disk()); system.rows[2] = {'state': 'ok', 'fileSystem': 'ext4', 'system': 'linux'}
        with self.assertRaises(helper.HelperError) as caught:
            self.run_handle(install_request(system.disk, OLD_LINUX_OPS), system)
        self.assertEqual(caught.exception.message, 'Manual plan refused: erase_systems')
        backend = mock.Mock(return_value={'installed': True})
        self.run_handle(install_request(system.disk, OLD_LINUX_OPS, erased=[{'number': 2, 'kind': 'linux'}]), system, backend=backend)
        backend.assert_called_once()
        system = V2System(fixture_disk()); scan = scan_with([esp_system()])
        with self.assertRaises(helper.HelperError) as caught:
            self.run_handle(install_request(system.disk, NewTable.OPS, True, (), scan), system, scan)
        self.assertEqual(caught.exception.message, 'Manual plan refused: erase_systems')

    def test_install_requires_exactly_the_confirmed_erase_list(self):
        # Task 4b F2 (= D3): the confirmation is the list the dialog showed, not a blanket flag.
        system = self.windows_system(); scan = scan_with([esp_system()])
        shown = self.validate(system, NewTable.OPS, True, True, scan)['erasedSystems']
        self.assertEqual(len(shown), 5)
        backend = mock.Mock(return_value={'installed': True})
        self.run_handle(install_request(system.disk, NewTable.OPS, True, shown, scan), system, scan, backend)
        backend.assert_called_once()
        for confirmed, code in ((shown[:-1], 'erase_systems'), (shown + [{'number': 9, 'kind': 'linux'}], 'erase_systems'),
                                ([dict(row, kind='unknown') if row['number'] == 3 else row for row in shown], 'erase_systems'),
                                ((), 'erase_systems')):
            with self.subTest(confirmed=confirmed), self.assertRaises(helper.HelperError) as caught:
                self.run_handle(install_request(system.disk, NewTable.OPS, True, confirmed, scan), system, scan)
            self.assertEqual(caught.exception.message, 'Manual plan refused: ' + code)
        # Content that changed since the dialog: one more system appears (the list differs) or the shown one vanishes.
        system = V2System(linux_disk()); system.rows[2] = {'state': 'ok', 'fileSystem': 'ext4', 'system': 'linux'}
        confirmed = [{'number': 2, 'kind': 'linux'}]
        system.rows[2] = {'state': 'ok', 'fileSystem': 'ext4', 'system': 'linux', 'bootFiles': 'windows'}
        with self.assertRaises(helper.HelperError) as caught:
            self.run_handle(install_request(system.disk, OLD_LINUX_OPS, erased=confirmed), system)
        self.assertEqual(caught.exception.message, 'Manual plan refused: erase_systems')
        system.rows[2] = {'state': 'ok', 'fileSystem': 'ext4'}
        with self.assertRaises(helper.HelperError) as caught:
            self.run_handle(install_request(system.disk, OLD_LINUX_OPS, erased=confirmed), system)
        self.assertEqual(caught.exception.message, 'Manual plan refused: nothing_to_erase')

    def test_kept_empty_root_travels_in_the_approval_and_is_reproven_at_the_gate(self):
        # Phase 2a / D: the free bytes of a partition kept empty at /, /boot or /var are the approval's keptFreeBytes (the
        # preflight's capacity); the ready gate re-proves emptiness and requires the same bytes.
        ops = [ESP_KEEP, {'kind': 'keep', 'number': 2, 'fileSystem': 'ext4', 'mountPoint': '/', 'mountOptions': []}, HOME_KEEP,
               create(143880, 2048, 'ext4', '/boot')]
        system = V2System(linux_disk()); system.rows[2] = {'emptyFreeBytes': 38 * GIB}
        backend = mock.Mock(return_value={'installed': True})
        self.run_handle(install_request(system.disk, ops), system, backend=backend)
        approval = backend.call_args.args[0].confirmed_plan
        self.assertEqual(approval['keptFreeBytes'], {'2': 38 * GIB})
        # The executor's Program accepts exactly that shape (no format step for the kept root).
        self.assertNotIn(2, [step.get('number') for step in approval['steps']])
        self.assertEqual(writer.Program({'snapshot': system.disk.v2(), 'approval': approval}, DEVICE['path'], DEVICE).plan, approval['intent'])
        request, device = self.approved(system, ops)
        self.assertEqual(request.confirmed_plan['keptFreeBytes'], {'2': 38 * GIB})
        self.readmit(request, system, device)
        for name, change, error in (
                ('content appeared', lambda: system.rows[2].update(emptyFreeBytes=None), ('INVALID_REQUEST', 'Manual plan refused: kept_not_empty 2')),
                ('free space changed', lambda: system.rows[2].update(emptyFreeBytes=38 * GIB - 4096), ('DEVICE_CHANGED', None))):
            with self.subTest(name):
                system.rows[2] = {'emptyFreeBytes': 38 * GIB}; change()
                with self.assertRaises(helper.HelperError) as caught:
                    self.readmit(request, system, device)
                self.assertEqual(caught.exception.code, error[0])
                if error[1]:
                    self.assertEqual(caught.exception.message, error[1])
        system.rows[2] = {'emptyFreeBytes': 38 * GIB}
        for kept in ({}, {'2': 38 * GIB + 1}, {'2': 38 * GIB, '3': 1}, {'3': 38 * GIB}):
            with self.subTest(kept=kept), self.assertRaises(helper.HelperError) as caught:
                self.readmit(dataclasses.replace(request, confirmed_plan=dict(request.confirmed_plan, keptFreeBytes=kept)), system, device)
            self.assertEqual(caught.exception.code, 'DEVICE_CHANGED')

    def test_a_kept_empty_partition_another_system_still_boots_from_is_refused(self):
        # Review 5: an EFI/ubuntu stub naming the kept-empty root's unique UUID or PARTUUID: refused (kept_in_use), at
        # validation, install and the ready gate; a stub naming nothing of it, Windows, or no scanned system: admitted.
        root_uuid = '0b6c3f4e-1111-4222-8333-444455556666'; root_guid = '66666666-6666-4666-8666-666666666666'
        ubuntu = esp_system(kind='linux', directory='ubuntu'); windows = esp_system(kind='windows', directory='Microsoft')
        scan = scan_with([ubuntu, windows])
        ops = [ESP_KEEP, {'kind': 'keep', 'number': 2, 'fileSystem': 'ext4', 'mountPoint': '/', 'mountOptions': []}, HOME_KEEP,
               create(143880, 2048, 'ext4', '/boot')]
        def system(stub=None, unique=True):
            s = V2System(linux_disk()); s.rows[2] = {'emptyFreeBytes': 38 * GIB}
            s.identities[2] = {'fsUuid': root_uuid, 'fsUnique': unique, 'partUnique': True}
            if stub is not None:
                s.stubs[(1, 'ubuntu')] = stub
            return s
        for stub in ({'kind': 'fs', 'uuid': root_uuid}, {'kind': 'part', 'uuid': root_guid}):
            with self.subTest(stub=stub):
                named = system(stub)
                self.refused('Manual plan refused: kept_in_use 2', named, ops, scan=scan)
                self.assertIn(('replace-evidence', 2, None, ()), named.calls)
                with self.assertRaises(helper.HelperError) as caught:
                    self.run_handle(install_request(named.disk, ops, scan=scan), named, scan)
                self.assertEqual(caught.exception.message, 'Manual plan refused: kept_in_use 2')
        other = system({'kind': 'fs', 'uuid': '1' * 8 + '-1111-4111-8111-' + '1' * 12})
        self.assertIn('plan', self.validate(other, ops, scan=scan))
        self.assertIn('plan', self.validate(system(), ops, scan=scan))
        quiet = system(); self.assertIn('plan', self.validate(quiet, ops))
        self.assertNotIn('replace-evidence', [c[0] for c in quiet.calls if isinstance(c, tuple)])
        # Doubt is refused: failing evidence, an unreadable ESP of this disk.
        failing = system(); failing.evidence_fails = True
        self.refused('Manual plan refused: kept_in_use 2', failing, ops, scan=scan)
        self.refused('Manual plan refused: kept_in_use 2', system(), ops, scan=scan_with([ubuntu], [{'disk': DEVICE['path'], 'partitionNumber': 1}]))
        # Another disk's systems are not read (and do not refuse).
        self.assertIn('plan', self.validate(system(), ops, scan=scan_with([esp_system(kind='linux', directory='debian', disk='/dev/sdz',
                                                                                       guid='99999999-9999-4999-8999-999999999999')])))
        # The ready gate sees a stub that appeared after the approval.
        late = system(); request, device = self.approved(late, ops, scan=scan)
        late.stubs[(1, 'ubuntu')] = {'kind': 'fs', 'uuid': root_uuid}
        with self.assertRaises(helper.HelperError) as caught:
            self.readmit(request, late, device, scan)
        self.assertEqual(caught.exception.message, 'Manual plan refused: kept_in_use 2')

    def approved(self, system, ops, new_table=False, erase=False, scan=None):
        validated = self.validate(system, ops, new_table, True, scan) if erase else {'erasedSystems': (), 'reusesEspFedora': False}
        request = self.parse(install_request(system.disk, ops, new_table, validated['erasedSystems'], scan,
                                             reuses=validated['reusesEspFedora']))
        device = system.device()
        with mock.patch.object(helper, 'systems_scan', return_value=scan or scan_with()):
            empty = {}
            snapshot, plan, _, reuses = helper.manual_v2_admission(request, system, device, scan or scan_with(), None, empty)
            approval = helper.manual_v2_approval(system, device, snapshot, plan, reuses=reuses, empty=empty)
        return dataclasses.replace(request, confirmed_plan=approval, source_snapshot=snapshot), device

    def readmit(self, request, system, device, scan=None):
        with mock.patch.object(helper, 'systems_scan', return_value=scan or scan_with()), mock.patch.object(helper, 'refuse_live_target'):
            helper.manual_v2_readmission(request, system, device)

    def test_ready_readmission(self):
        for ops, new_table in ((OLD_LINUX_OPS, False), (NewTable.OPS, True)):
            system = V2System(linux_disk() if not new_table else RawDisk())
            request, device = self.approved(system, ops, new_table)
            approval = request.confirmed_plan
            self.assertEqual(approval['proofSpec']['newTable'], new_table)
            self.readmit(request, system, device)
            for key, value in (('proofSpec', dict(approval['proofSpec'], schemaVersion=3)), ('preservationFingerprint', 'c' * 64),
                               ('intent', dict(approval['intent'], partitions=[]))):
                tampered = dataclasses.replace(request, confirmed_plan=dict(approval, **{key: value}))
                if new_table and key == 'preservationFingerprint':
                    tampered = dataclasses.replace(request, confirmed_plan=dict(approval, preservationFingerprint='c' * 64))
                with self.subTest(key=key, new_table=new_table), self.assertRaises(helper.HelperError) as caught:
                    self.readmit(tampered, system, device)
                self.assertEqual(caught.exception.code, 'DEVICE_CHANGED')
        # A rule that now refuses (the partition got mounted) refuses at the gate too.
        system = V2System(linux_disk()); request, device = self.approved(system, OLD_LINUX_OPS)
        system.rows[3] = {'state': 'busy', 'fileSystem': None}
        with self.assertRaises(helper.HelperError) as caught:
            self.readmit(request, system, device)
        self.assertEqual(caught.exception.message, 'Manual plan refused: busy 3')
        # An existing-table erase confirmed at install passes the gate; the erased root vanishing refuses there.
        system = V2System(linux_disk()); system.rows[2] = {'state': 'ok', 'fileSystem': 'ext4', 'system': 'linux'}
        request, device = self.approved(system, OLD_LINUX_OPS, erase=True)
        self.readmit(request, system, device)
        system.rows[2] = {'state': 'ok', 'fileSystem': 'ext4'}
        with self.assertRaises(helper.HelperError) as caught:
            self.readmit(request, system, device)
        self.assertEqual(caught.exception.message, 'Manual plan refused: nothing_to_erase')
        # Task 4b F2: a different list at the gate (another system appeared on the erased root) refuses there too.
        system.rows[2] = {'state': 'ok', 'fileSystem': 'ext4', 'system': 'linux', 'bootFiles': 'windows'}
        with self.assertRaises(helper.HelperError) as caught:
            self.readmit(request, system, device)
        self.assertEqual(caught.exception.message, 'Manual plan refused: erase_systems')
        system = V2System(linux_disk()); request, device = self.approved(system, OLD_LINUX_OPS)
        system.disk.put(dict(system.disk.row(3), name='moved'))
        with self.assertRaises(helper.HelperError) as caught:
            self.readmit(request, system, device)
        self.assertEqual(caught.exception.code, 'DEVICE_CHANGED')

    def test_old_fedora_esp_reuse_is_approved_and_rechecked_at_the_gate(self):
        # D2: the verdict travels in the approval (reusesEspFedora) and the ready gate recomputes it.
        root_uuid = '0b6c3f4e-1111-4222-8333-444455556666'
        fedora = scan_with([esp_system(kind='linux', directory='fedora')])
        system = V2System(linux_disk()); system.esp = {'fedora': True}
        system.rows[2] = {'state': 'ok', 'fileSystem': 'ext4', 'system': 'linux'}
        system.identities[2] = {'fsUuid': root_uuid, 'fsUnique': True, 'partUnique': True}
        system.stubs[(1, 'fedora')] = {'kind': 'fs', 'uuid': root_uuid}
        backend = mock.Mock(return_value={'installed': True})
        self.run_handle(install_request(system.disk, OLD_LINUX_OPS, erased=[{'number': 2, 'kind': 'linux'}], scan=fedora, reuses=True),
                        system, fedora, backend)
        effective = backend.call_args.args[0]
        self.assertIs(effective.confirmed_plan['reusesEspFedora'], True)
        # Review: the install repeats the verdict the Summary showed; any mismatch refuses before the backend.
        with self.assertRaises(helper.HelperError) as caught:
            self.run_handle(install_request(system.disk, OLD_LINUX_OPS, erased=[{'number': 2, 'kind': 'linux'}], scan=fedora),
                            system, fedora)
        self.assertEqual(caught.exception.message, 'Manual plan refused: shares_boot_dir 1')
        with self.assertRaises(helper.HelperError) as caught:
            self.run_handle(install_request(V2System(linux_disk()).disk, OLD_LINUX_OPS, reuses=True), V2System(linux_disk()))
        self.assertEqual(caught.exception.message, 'Manual plan refused: shares_boot_dir 1')
        self.assertEqual(effective.retained_systems, [])  # D1: the old Fedora leaves the menu by the same proof
        request, device = self.approved(system, OLD_LINUX_OPS, erase=True, scan=fedora)
        self.assertIs(request.confirmed_plan['reusesEspFedora'], True)
        self.readmit(request, system, device, fedora)
        tampered = dataclasses.replace(request, confirmed_plan=dict(request.confirmed_plan, reusesEspFedora=False))
        with self.assertRaises(helper.HelperError) as caught:
            self.readmit(tampered, system, device, fedora)
        self.assertEqual(caught.exception.code, 'DEVICE_CHANGED')
        # The stub changed after the approval: the gate refuses before any write.
        system.stubs[(1, 'fedora')] = {'kind': 'fs', 'uuid': '1' * 8 + '-1111-4111-8111-' + '1' * 12}
        with self.assertRaises(helper.HelperError) as caught:
            self.readmit(request, system, device, fedora)
        self.assertEqual(caught.exception.message, 'Manual plan refused: shares_boot_dir 1')
        # An approval without the proof cannot be turned into one at the gate either.
        system = V2System(linux_disk()); request, device = self.approved(system, OLD_LINUX_OPS)
        self.assertIs(request.confirmed_plan['reusesEspFedora'], False)
        tampered = dataclasses.replace(request, confirmed_plan=dict(request.confirmed_plan, reusesEspFedora=True))
        with self.assertRaises(helper.HelperError) as caught:
            self.readmit(tampered, system, device)
        self.assertEqual(caught.exception.code, 'DEVICE_CHANGED')

    def test_retained_systems_drop_what_a_new_table_erases(self):
        elsewhere = esp_system(number=1, disk='/dev/sdz', guid='99999999-9999-4999-8999-999999999999')
        scan = scan_with([esp_system(), elsewhere], [{'disk': '/dev/vda', 'partitionNumber': 5}])
        system = self.windows_system()
        request, _ = self.approved(system, NewTable.OPS, True, True, scan)
        bound = helper.bind_retained(request, scan, 'manual')
        self.assertEqual((bound.retained_systems, bound.boot_menu), ([elsewhere], 'visible'))
        only_target = scan_with([esp_system()], [{'disk': '/dev/vda', 'partitionNumber': 5}])
        request, _ = self.approved(self.windows_system(), NewTable.OPS, True, True, only_target)
        bound = helper.bind_retained(request, only_target, 'manual')
        self.assertEqual((bound.retained_systems, bound.boot_menu), ([], 'hidden'))
        # An existing table keeps every scanned system (its ESP stays; see progress.md, Task 3b).
        system = V2System(linux_disk()); system.rows[2] = {'state': 'ok', 'fileSystem': 'ext4', 'system': 'linux'}
        ubuntu = scan_with([esp_system(kind='linux', directory='ubuntu')])
        request, _ = self.approved(system, OLD_LINUX_OPS, erase=True, scan=ubuntu)
        bound = helper.bind_retained(request, ubuntu, 'manual')
        self.assertEqual((bound.retained_systems, bound.boot_menu), (ubuntu['systems'], 'visible'))

    def windows_system(self):
        system = V2System(fixture_disk()); system.rows[3] = {'state': 'ok', 'fileSystem': 'ntfs', 'system': 'windows'}
        return system

    def test_erased_root_leaves_the_boot_menu_when_its_stub_proves_it(self):
        # D1 (Task 6): an existing-table plan formats the old Ubuntu root (2); the ESP's EFI/ubuntu stub names that
        # root's file-system UUID (or its PARTUUID), unique on the computer: Ubuntu leaves the menu. Windows (no GRUB
        # stub), a stub naming something else, a UUID that exists twice or failing evidence keep the system.
        root_uuid = '0b6c3f4e-1111-4222-8333-444455556666'
        root_guid = '66666666-6666-4666-8666-666666666666'
        ubuntu = esp_system(kind='linux', directory='ubuntu')
        windows = esp_system(kind='windows', directory='Microsoft')
        elsewhere = esp_system(kind='linux', directory='debian', disk='/dev/sdz', guid='99999999-9999-4999-8999-999999999999')
        scan = scan_with([ubuntu, windows, elsewhere])

        def install(change=None):
            system = V2System(linux_disk()); system.rows[2] = {'state': 'ok', 'fileSystem': 'ext4', 'system': 'linux'}
            system.identities[2] = {'fsUuid': root_uuid, 'fsUnique': True, 'partUnique': True}
            system.stubs[(1, 'ubuntu')] = {'kind': 'fs', 'uuid': root_uuid}
            if change:
                change(system)
            backend = mock.Mock(return_value={'installed': True})
            self.run_handle(install_request(system.disk, OLD_LINUX_OPS, erased=[{'number': 2, 'kind': 'linux'}], scan=scan), system, scan, backend)
            effective = backend.call_args.args[0]
            return system, [row['loaderPath'] for row in effective.retained_systems], effective.boot_menu

        system, retained, menu = install()
        self.assertEqual((retained, menu), ([windows['loaderPath'], elsewhere['loaderPath']], 'visible'))
        # Read-only evidence of the erased partition and of the target ESP's folders; nothing else.
        self.assertEqual([c for c in system.calls if isinstance(c, tuple) and c[0] == 'replace-evidence'],
                         [('replace-evidence', 2, None, ()), ('replace-evidence', None, 1, ('Microsoft', 'ubuntu'))])
        _, retained, _ = install(lambda s: s.stubs.update({(1, 'ubuntu'): {'kind': 'part', 'uuid': root_guid}}))
        self.assertEqual(retained, [windows['loaderPath'], elsewhere['loaderPath']])
        everything = [ubuntu['loaderPath'], windows['loaderPath'], elsewhere['loaderPath']]
        for name, change in {
            'stub names another file system': lambda s: s.stubs.update({(1, 'ubuntu'): {'kind': 'fs', 'uuid': '1' * 8 + '-1111-4111-8111-' + '1' * 12}}),
            'file-system UUID exists twice': lambda s: s.identities[2].update(fsUnique=False),
            'PARTUUID exists twice': lambda s: (s.stubs.update({(1, 'ubuntu'): {'kind': 'part', 'uuid': root_guid}}),
                                                s.identities[2].update(partUnique=False)),
            'no stub': lambda s: s.stubs.clear(),
            'evidence fails': lambda s: setattr(s, 'evidence_fails', True),
        }.items():
            with self.subTest(name):
                self.assertEqual(install(change)[1], everything)

    def test_erased_loaders_skip_new_tables_and_untouched_disks(self):
        system = V2System(linux_disk())
        scan = scan_with([esp_system(kind='linux', directory='ubuntu')])
        backend = mock.Mock(return_value={'installed': True})
        # Nothing erased (only a keep of /home and creates): no evidence read, every system stays.
        ops = [ESP_KEEP, HOME_KEEP, create(143880, 1024, 'ext4', '/boot'), create(144904, 40000, 'btrfs', '/')]
        self.run_handle(install_request(system.disk, ops, scan=scan), system, scan, backend)
        self.assertFalse(any(isinstance(c, tuple) and c[0] == 'replace-evidence' for c in system.calls))
        self.assertEqual(backend.call_args.args[0].retained_systems, scan['systems'])
        # A new table drops the whole target disk elsewhere (retained_systems): no evidence is read here.
        system.identities[2] = {'fsUuid': '0b6c3f4e-1111-4222-8333-444455556666', 'fsUnique': True, 'partUnique': True}
        system.stubs[(1, 'ubuntu')] = {'kind': 'fs', 'uuid': '0b6c3f4e-1111-4222-8333-444455556666'}
        calls = len(system.calls)
        self.assertEqual(helper.manual_v2_erased_loaders(system, system.device(), system.disk.v2(),
                                                         {'newTable': True, 'removed': [{'number': 2}], 'partitions': []},
                                                         scan, '/dev/vda'),
                         frozenset())
        self.assertEqual(len(system.calls), calls)
        self.assertEqual(helper.manual_v2_erased_loaders(system, system.device(), system.disk.v2(),
                                                         {'newTable': False, 'removed': [{'number': 2}], 'partitions': []},
                                                         scan, '/dev/vda'),
                         frozenset({(1, 'ubuntu')}))

    def test_ready_gate_dispatches_v2_to_the_readmission(self):
        request = dataclasses.replace(self.parse(install_request(linux_disk(), OLD_LINUX_OPS)), confirmed_plan={'v2': True},
                                      source_snapshot={'small': True})
        system = legacy.FakeSystem(); confirmed = helper.validate_device(system, '/dev/vda')
        request = dataclasses.replace(request, expected_device={k: v for k, v in confirmed.public().items() if k != 'path'})
        # Task 4: a v2 ready/continue pair carries the SHA-256 of the payload line, not the approval.
        body = '''import hashlib,json,sys
line=sys.stdin.buffer.readline();request=json.loads(line);digest=hashlib.sha256(line.rstrip(b'\\n')).hexdigest()
print(json.dumps({'protocolVersion':1,'type':'ready','payloadDigest':digest}),flush=True)
gate=json.loads(sys.stdin.readline())
assert gate=={'protocolVersion':1,'type':'continue','device':gate['device'],'payloadDigest':digest} and 'confirmedPlan' in request
print(json.dumps({'protocolVersion':1,'type':'result','ok':True,'code':'OK'}),flush=True)
'''
        with tempfile.TemporaryDirectory() as td:
            path = Path(td) / 'backend.py'; path.write_text(body)
            with mock.patch.object(helper, 'BACKEND_ARGV', (sys.executable, '-I', str(path))), \
                    mock.patch.object(helper, 'manual_v2_readmission') as readmit, \
                    mock.patch.object(helper.System, 'gpt_snapshot', side_effect=AssertionError('no v1 manual gate')):
                self.assertEqual(helper.run_backend(request, confirmed, system, lambda _: None), {'installed': True})
            readmit.assert_called_once_with(request, system, confirmed)
            with mock.patch.object(helper, 'BACKEND_ARGV', (sys.executable, '-I', str(path))), \
                    mock.patch.object(helper, 'manual_v2_readmission', side_effect=helper.HelperError('DEVICE_CHANGED', 'x')):
                with self.assertRaises(helper.HelperError) as caught:
                    helper.run_backend(request, confirmed, system, lambda _: None)
            self.assertEqual(caught.exception.code, 'DEVICE_CHANGED')


class ReviewChecks(unittest.TestCase):
    def device(self, disk):
        return helper.Device('/dev/vda', '252:0', disk.device['size'], 11, '/sys/devices/mock/vda')

    def test_r7_helper_rederives_the_worker_verdict(self):
        disk = linux_disk(); snapshot = disk.v2(); device = self.device(disk)
        plan = gpt.manual_plan_v2(snapshot, manual_request(OLD_LINUX_OPS[:1] + [{'kind': 'delete', 'number': 2}, HOME_KEEP,
                                                                                 create(600, 40000, 'btrfs', '/')]))
        alloc = {'diskGuid': None, 'partitions': {'2': guid_of(2)}}
        spec = gpt.proof_spec_v2(snapshot, plan, alloc)
        answer = disk.v2(spec)
        self.assertEqual(helper.System._gpt_v2_answer(answer, device, spec)['slots'], answer['slots'])
        lying = dict(answer, slots=[dict(s, state='after') for s in answer['slots']])
        with self.assertRaises(ValueError):
            helper.System._gpt_v2_answer(lying, device, spec)
        table = {'schemaVersion': 2, 'newTable': True, 'before': 'd' * 64, 'after': 'e' * 64}
        with self.assertRaises(ValueError):
            helper.System._gpt_v2_answer({'snapshot': snapshot, 'state': 'before'}, device, table)
        with self.assertRaises(ValueError):
            helper.System._gpt_v2_answer({'snapshot': snapshot, 'state': 'after'}, device, dict(table, before=snapshot['tableFingerprint']))

    def test_r4_v1_paths_never_take_a_v2_snapshot(self):
        v1 = fixture_disk().v1()
        self.assertEqual(helper.v1_snapshot(v1, v1['device']), v1)
        for value in (fixture_disk().v2(), RawDisk().v2(kernel={})):
            with self.assertRaises(ValueError):
                helper.v1_snapshot(value, value['device'])
        with tempfile.TemporaryDirectory() as td:
            stub = Path(td) / 'w.py'; stub.write_text('print(%r)\n' % json.dumps(fixture_disk().v2()))
            with mock.patch.object(helper, 'GPT_ARGV', (sys.executable, '-I', str(stub))):
                with self.assertRaises(helper.HelperError) as caught:
                    helper.System().gpt_snapshot(self.device(fixture_disk()))
            self.assertEqual(caught.exception.code, 'AMBIGUOUS_TOPOLOGY')

    def test_helper_tool_check_requires_a_root_owned_executable(self):
        system = helper.System()
        with tempfile.TemporaryDirectory() as td:
            path = Path(td) / 'tool'; path.write_text(''); os.chmod(path, 0o755)
            self.assertEqual(system.tool_available(str(path)), os.geteuid() == 0)
            self.assertFalse(system.tool_available(str(Path(td) / 'missing')))


if __name__ == '__main__':
    unittest.main()
