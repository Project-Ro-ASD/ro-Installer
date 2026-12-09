#!/usr/bin/env python3
"""Manual v2 probe and preservation proof (Task 2): v2 snapshots with GPT names, the 'other'
form for disks without a usable GPT, the N-slot proof spec, the new-table intent and the v2
size caps. Synthetic sparse disks only; no block-device access."""
import copy
import importlib.util
import json
from pathlib import Path
import struct
import sys
import tempfile
import unittest
import uuid
import zlib
from unittest import mock

import installer_helper_test as legacy

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location('gpt_proof_v2', ROOT / 'linux/ro_installer_gpt.py')
gpt = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gpt)
helper = legacy.helper
FIXTURE = json.loads((ROOT / 'test/fixtures/manual_installation_plan_v2.json').read_text())
MIB = 1048576
NAMES = {1: 'EFI system partition', 2: 'Microsoft reserved partition', 3: 'Basic data partition', 4: ''}


def guid_of(n):
    return str(uuid.UUID(int=0xabc0000 + n))


class Disk:
    """A sparse disk whose GPT is built from a v1/v2 snapshot dict (rows may carry 'name').
    Entries are edited in place (put/clear/patch) as sfdisk would; blocks() rebuilds the CRCs."""

    def __init__(self, snapshot, names=None):
        s = copy.deepcopy(snapshot)
        self.device, self.sector = s['device'], s['logicalSectorBytes']
        self.count, self.entry = s['entryCount'], s['entryBytes']
        self.first, self.last = s['firstUsableSector'], s['lastUsableSector']
        self.p_lba, self.b_lba, self.disk_guid = s['primaryEntriesLba'], s['backupEntriesLba'], s['diskGuid']
        self.total = self.device['size'] // self.sector
        self.reserved = (max(16384, self.count * self.entry) + self.sector - 1) // self.sector
        self.array = bytearray(self.reserved * self.sector)
        self.mbr = bytearray(self.sector)
        self.mbr[510:512] = b'\x55\xaa'; self.mbr[450] = 0xee
        struct.pack_into('<II', self.mbr, 454, 1, min(self.total - 1, 0xffffffff))
        self.extra = {}  # offset -> bytes outside the GPT metadata
        for p in s['partitions']:
            self.put(dict(p, name=p.get('name', (names or NAMES).get(p['number'], ''))))

    def put(self, row):
        base = (row['number'] - 1) * self.entry
        raw = bytearray(self.entry)
        raw[0:16] = uuid.UUID(row['typeGuid']).bytes_le
        raw[16:32] = uuid.UUID(row['partitionGuid']).bytes_le
        struct.pack_into('<QQQ', raw, 32, row['startSector'], row['endSector'], int(row['attributesHex'], 16))
        name = row.get('name', '').encode('utf-16-le', 'surrogatepass')
        raw[56:56 + len(name)] = name
        self.array[base:base + self.entry] = raw

    def clear(self, number):
        base = (number - 1) * self.entry
        self.array[base:base + self.entry] = bytes(self.entry)

    def patch(self, number, offset, value):
        base = (number - 1) * self.entry + offset
        self.array[base:base + len(value)] = value

    def row(self, number):
        return next(p for p in self.v2()['partitions'] if p['number'] == number)

    def blocks(self):
        crc = zlib.crc32(self.array[:self.count * self.entry])

        def header(own, other, lba):
            raw = bytearray(self.sector)
            gpt.HEADER.pack_into(raw, 0, b'EFI PART', 0x10000, 92, 0, 0, own, other, self.first, self.last,
                                 uuid.UUID(self.disk_guid).bytes_le, lba, self.count, self.entry, crc)
            struct.pack_into('<I', raw, 16, zlib.crc32(raw[:92]))
            return bytes(raw)
        return {0: bytes(self.mbr), self.sector: header(1, self.total - 1, self.p_lba),
                (self.total - 1) * self.sector: header(self.total - 1, 1, self.b_lba),
                self.p_lba * self.sector: bytes(self.array), self.b_lba * self.sector: bytes(self.array), **self.extra}

    def read(self, offset, length):
        out = bytearray(length)
        for start, raw in self.blocks().items():
            lo, hi = max(offset, start), min(offset + length, start + len(raw))
            if lo < hi:
                out[lo - offset:hi - offset] = raw[lo - start:hi - start]
        return bytes(out)

    def v2(self, owned=None, kernel=None):
        return gpt.verified_disk(self.read, self.device, self.sector, owned, kernel=kernel)

    def v1(self):
        return gpt.verified_snapshot(self.read, self.device, self.sector)


class RawDisk(Disk):
    """A disk without a GPT: explicit sparse bytes only."""

    def __init__(self, size=FIXTURE['snapshot']['device']['size'], sector=512):
        self.device = dict(FIXTURE['snapshot']['device'], size=size)
        self.sector = sector
        self.extra = {}

    def blocks(self):
        return dict(self.extra)


def fixture_disk(sector=512):
    s = copy.deepcopy(FIXTURE['snapshot'])
    if sector != 512:
        for p in s['partitions']:
            p['startSector'] = p['startSector'] * 512 // sector
            p['endSector'] = (p['endSector'] + 1) * 512 // sector - 1
        total = s['device']['size'] // sector
        reserved = (max(s['entryCount'] * s['entryBytes'], 16384) + sector - 1) // sector
        s.update(logicalSectorBytes=sector, firstUsableSector=MIB // sector, lastUsableSector=total - reserved - 2,
                 backupEntriesLba=total - reserved - 1)
    return Disk(s)


def request(ops, new_table=False, subvolumes=None):
    out = {'schemaVersion': 2, 'mode': 'manual', 'newTable': new_table, 'operations': copy.deepcopy(ops)}
    if subvolumes is not None:  # Phase 2a / E
        out['subvolumes'] = copy.deepcopy(subvolumes)
    return out


def create(start, size, fs='ext4', mount=None, **extra):
    row = {'kind': 'create', 'startMiB': start, 'sizeMiB': size, 'fileSystem': fs, 'mountPoint': mount, 'label': None,
           'mountOptions': [], 'gptName': None, 'flags': [], 'reservedPercent': 5 if fs == 'ext4' else None}
    row.update(extra)
    return row


def allocation(plan, disk_guid=None):
    return {'diskGuid': disk_guid, 'partitions': {str(r['number']): guid_of(r['number'])
                                                  for r in plan['partitions'] if r['operation'] == 'create'}}


def execute(disk, plan, alloc, *, only=None):
    """What the executor will do to the table, in its order (delete, resize, format, create);
    `only` limits it to some of those kinds (a run interrupted between table writes)."""
    for r in plan['removed']:
        if only is None or 'delete' in only:
            disk.clear(r['number'])
    for r in plan['partitions']:
        kind = r['operation']
        if only is not None and kind not in only:
            continue
        if kind == 'resize':
            disk.patch(r['number'], 40, struct.pack('<Q', r['endSector']))
        elif kind == 'format':
            row = dict(disk.row(r['number']), typeGuid=r['typeGuid'], attributesHex=r['attributesHex'])
            if r['gptName'] is not None:
                row['name'] = r['gptName']
            disk.clear(r['number']); disk.put(row)
        elif kind == 'create':
            disk.put({'number': r['number'], 'startSector': r['startSector'], 'endSector': r['endSector'],
                      'typeGuid': r['typeGuid'], 'partitionGuid': alloc['partitions'][str(r['number'])],
                      'attributesHex': r['attributesHex'], 'name': r['gptName'] or ''})


# Windows disk: keep ESP 1, delete MSR 2 and NTFS 3, format nothing, create /boot + / + swap in
# the freed range (numbers 2, 3 reused, 5 new) -> owned: 2, 3 (recreated), 5 (fresh).
REUSE_OPS = [{'kind': 'keep', 'number': 1, 'fileSystem': 'vfat', 'mountPoint': '/boot/efi', 'mountOptions': []},
             {'kind': 'delete', 'number': 2}, {'kind': 'delete', 'number': 3},
             create(600, 1024, 'ext4', '/boot', gptName='boot'),
             create(1624, 40960, 'btrfs', '/', label='RoASD', gptName='Ro ASD root'),
             create(42584, 8192, 'swap', 'swap')]
# delete 2 and 3, one create only: slot 2 recreated, slot 3 deleted for good.
DELETE_OPS = [REUSE_OPS[0], REUSE_OPS[1], REUSE_OPS[2], create(600, 40960, 'btrfs', '/')]
# Every kind at once: resize 3 (shrink), format 2 (MSR -> /data ext4, new name), keep 1, creates.
MIXED_OPS = copy.deepcopy(FIXTURE['operations']) + [
    {'kind': 'format', 'number': 2, 'fileSystem': 'none', 'mountPoint': None, 'label': None, 'mountOptions': [],
     'gptName': 'spare', 'flags': ['hidden'], 'reservedPercent': None}]


class Approved:
    """Admission as the helper will do it: v2 snapshot, plan, allocation, spec, first proof."""

    def __init__(self, disk, ops, new_table=False, disk_guid=None, subvolumes=None):
        self.disk = disk
        self.snapshot = disk.v2()
        self.plan = gpt.manual_plan_v2(self.snapshot, request(ops, new_table, subvolumes))
        self.alloc = allocation(self.plan, disk_guid)
        self.spec = gpt.proof_spec_v2(self.snapshot, self.plan, self.alloc)
        self.first = disk.v2(self.spec)

    def accepted(self, state='after'):
        """True only if a fresh proof matches the approval and every owned slot is in `state`."""
        try:
            now = self.disk.v2(self.spec)
        except ValueError:
            return False
        return (now.get('preservationFingerprint') == self.first.get('preservationFingerprint')
                and gpt.proof_states(now, self.spec, state))


class V2Snapshot(unittest.TestCase):
    def test_names_are_added_without_changing_v1_or_the_table_fingerprint(self):
        for sector in (512, 4096):
            disk = fixture_disk(sector)
            v1, v2 = disk.v1(), disk.v2()
            self.assertEqual(v1['schemaVersion'], 1)
            self.assertNotIn('Basic data', json.dumps(v1))  # v1 stays name-free
            self.assertEqual(v2['tableFingerprint'], v1['tableFingerprint'])
            self.assertEqual((v2['schemaVersion'], v2['partitionTable']), (2, 'gpt'))
            self.assertEqual({p['number']: p['name'] for p in v2['partitions']}, NAMES)
            strip = lambda s: {k: v for k, v in s.items() if k not in ('schemaVersion', 'partitionTable', 'partitions')}
            self.assertEqual(strip(v2), strip(v1))
            self.assertEqual([{k: v for k, v in p.items() if k != 'name'} for p in v2['partitions']], v1['partitions'])
            self.assertEqual(gpt.normalize_snapshot(v2, disk.device), v2)

    def test_a_name_change_changes_the_fingerprint(self):
        disk = fixture_disk(); before = disk.v2()['tableFingerprint']
        disk.put(dict(disk.row(4), name='x'))
        self.assertNotEqual(disk.v2()['tableFingerprint'], before)

    def test_names_are_lossless(self):
        odd = ['Ro ASD root', 'Türkçe ğüşıöç', 'emoji \U0001F600', 'lone \ud800 surrogate', 'inner\x00nul', 'x' * 36,
               '\x01\x1b[31m', 'Z' * 35 + '\ud83d', '']
        for name in odd:
            with self.subTest(name=repr(name)):
                disk = fixture_disk(); disk.put(dict(disk.row(4), name=name))
                got = disk.row(4)['name']
                self.assertEqual(got, name)
                raw = got.encode('utf-16-le', 'surrogatepass').ljust(72, b'\0')
                base = 3 * disk.entry
                self.assertEqual(raw, bytes(disk.array[base + 56:base + 128]))
                # and it survives the JSON round trip the helper and the UI make
                self.assertEqual(gpt.normalize_snapshot(json.loads(json.dumps(disk.v2())), disk.device)['partitions'],
                                 disk.v2()['partitions'])

    def test_name_rules(self):
        v2 = fixture_disk().v2()
        for bad in (None, 1, 'x' * 37, '\U0001F600' * 18 + 'x', 'trailing\x00'):
            broken = copy.deepcopy(v2); broken['partitions'][0]['name'] = bad
            with self.subTest(name=repr(bad)), self.assertRaises(ValueError):
                gpt.normalize_snapshot(broken)
        for mutate in (lambda s: s['partitions'][0].pop('name'), lambda s: s.pop('partitionTable'),
                       lambda s: s.update(partitionTable='mbr'), lambda s: s.update(schemaVersion=3)):
            broken = copy.deepcopy(v2); mutate(broken)
            with self.assertRaises(ValueError):
                gpt.normalize_snapshot(broken)
        v1 = fixture_disk().v1(); v1['partitions'][0]['name'] = ''
        with self.assertRaises(ValueError):
            gpt.normalize_snapshot(v1)  # a v1 row never carries a name

    def test_entry_caps_v1_32_v2_64(self):
        s = copy.deepcopy(FIXTURE['snapshot']); s['partitions'] = []
        for n in range(1, 66):
            s['partitions'].append({'number': n, 'startSector': 2048 * n, 'endSector': 2048 * n + 1023, 'typeGuid': gpt.LINUX_TYPE,
                                    'partitionGuid': str(uuid.UUID(int=n + 100)), 'attributesHex': '0' * 16, 'name': f'p{n}'})
        full = Disk(s)
        with self.assertRaises(ValueError):
            full.v1()
        self.assertEqual(full.v2()['partitionTable'], 'other')  # beyond the v2 probe's limit: no usable GPT
        full.clear(65)
        self.assertEqual(len(full.v2()['partitions']), 64)
        with self.assertRaises(ValueError):
            full.v1()
        for n in range(33, 65):
            full.clear(n)
        self.assertEqual(len(full.v1()['partitions']), 32)
        snapshot = full.v2(); snapshot['partitions'] = snapshot['partitions'] * 3
        with self.assertRaises(ValueError):
            gpt.normalize_snapshot(snapshot)


class OtherDisks(unittest.TestCase):
    def kernel(self):
        return {1: (MIB, 100 * MIB)}

    def test_blank_and_mbr_disks_are_other_and_bound_to_their_bytes(self):
        blank = RawDisk()
        snapshot = blank.v2(kernel={})
        self.assertEqual(snapshot, {'schemaVersion': 2, 'partitionTable': 'other', 'device': blank.device,
                                    'logicalSectorBytes': 512, 'tableFingerprint': snapshot['tableFingerprint'], 'partitions': [],
                                    'reason': 'blank', 'kernelPartitions': [], 'signature': None})
        self.assertEqual(gpt.normalize_snapshot(snapshot, blank.device), snapshot)
        mbr = RawDisk(); raw = bytearray(512); raw[510:512] = b'\x55\xaa'; raw[450] = 0x83
        struct.pack_into('<II', raw, 454, 2048, 204800); mbr.extra[0] = bytes(raw)
        prints = {snapshot['tableFingerprint'], mbr.v2(kernel=self.kernel())['tableFingerprint']}
        changed = RawDisk(); changed.extra[0] = bytes(raw[:454]) + struct.pack('<I', 4096) + bytes(raw[458:])
        prints.add(changed.v2(kernel=self.kernel())['tableFingerprint'])
        prints.add(mbr.v2(kernel={1: (MIB, 50 * MIB)})['tableFingerprint'])  # the kernel's view is part of it
        tail = RawDisk(); tail.extra[tail.device['size'] - 512] = b'\x01' * 512
        prints.add(tail.v2(kernel={})['tableFingerprint'])
        self.assertEqual(len(prints), 5)
        middle = RawDisk(); middle.extra[100 * MIB] = b'\x01' * 512  # data, not metadata
        self.assertEqual(middle.v2(kernel={})['tableFingerprint'], snapshot['tableFingerprint'])

    def test_damaged_or_hybrid_gpt_is_other_and_a_valid_one_never_is(self):
        self.assertEqual(fixture_disk().v2()['partitionTable'], 'gpt')
        disk = fixture_disk(); blocks = disk.blocks
        disk.blocks = lambda: {**blocks(), disk.sector: bytes(disk.sector)}  # primary header gone
        self.assertEqual(disk.v2()['partitionTable'], 'other')
        hybrid = fixture_disk(); hybrid.mbr[466] = 7
        self.assertEqual(hybrid.v2()['partitionTable'], 'other')

    def test_other_snapshot_shape_is_strict(self):
        snapshot = RawDisk().v2(kernel={})
        for mutate in (lambda s: s.update(partitions=[{}]), lambda s: s.update(tableFingerprint='A' * 64),
                       lambda s: s.update(diskGuid=gpt.ESP_TYPE), lambda s: s.update(logicalSectorBytes=1024),
                       lambda s: s.update(schemaVersion=1)):
            broken = copy.deepcopy(snapshot); mutate(broken)
            with self.assertRaises(ValueError):
                gpt.normalize_snapshot(broken)
        with self.assertRaises(ValueError):
            gpt.normalize_snapshot(snapshot, dict(snapshot['device'], diskSequence=12))

    def test_only_a_new_table_may_be_planned_on_an_other_disk(self):
        snapshot = RawDisk().v2(kernel={})
        ops = [create(1, 600, 'vfat', '/boot/efi', flags=['esp']), create(601, 40960, 'btrfs', '/')]
        with self.assertRaises(gpt.ManualPlanError) as error:
            gpt.manual_plan_v2(snapshot, request(ops))
        self.assertEqual(error.exception.code, 'new_table_required')
        plan = gpt.manual_plan_v2(snapshot, request(ops, True))
        self.assertEqual((plan['removed'], plan['firstUsableSector'], [r['number'] for r in plan['partitions']]), ([], 34, [1, 2]))


class OwnedProof(unittest.TestCase):
    def test_spec_owns_exactly_the_changed_slots(self):
        approved = Approved(fixture_disk(), MIXED_OPS)
        slots = {s['number']: s for s in approved.spec['slots']}
        self.assertEqual({n: s['mask'] for n, s in slots.items()}, {2: 'type_name', 3: 'end', 5: 'entry', 6: 'entry', 7: 'entry', 8: 'entry'})
        self.assertTrue(all(slots[n]['before'] is None for n in (5, 6, 7, 8)))
        self.assertTrue(all(s['before'] and s['after'] for n, s in slots.items() if n in (2, 3)))
        self.assertEqual([s['state'] for s in approved.first['slots']], ['before'] * 6)
        reuse = Approved(fixture_disk(), REUSE_OPS)
        self.assertEqual([(s['number'], s['mask'], s['before'] is None, s['after'] is None) for s in reuse.spec['slots']],
                         [(2, 'entry', False, False), (3, 'entry', False, False), (5, 'entry', True, False)])
        deleted = Approved(fixture_disk(), DELETE_OPS)
        self.assertEqual([(s['number'], s['before'] is None, s['after'] is None) for s in deleted.spec['slots']],
                         [(2, False, False), (3, False, True)])

    def test_executing_the_plan_keeps_the_proof_and_reaches_after(self):
        for sector in (512, 4096):
            for ops in (MIXED_OPS, REUSE_OPS, DELETE_OPS):
                with self.subTest(sector=sector, ops=len(ops)):
                    approved = Approved(fixture_disk(sector), ops)
                    self.assertTrue(approved.accepted('before'))
                    self.assertFalse(approved.accepted('after'))
                    execute(approved.disk, approved.plan, approved.alloc)
                    self.assertTrue(approved.accepted('after'))
                    self.assertFalse(approved.accepted('before'))

    def test_interrupted_runs_show_each_slot_before_after_or_empty(self):
        approved = Approved(fixture_disk(), REUSE_OPS)
        execute(approved.disk, approved.plan, approved.alloc, only={'delete'})
        now = approved.disk.v2(approved.spec)
        self.assertEqual(now['preservationFingerprint'], approved.first['preservationFingerprint'])
        self.assertEqual([s['state'] for s in now['slots']], ['empty', 'empty', 'before'])
        mixed = Approved(fixture_disk(), MIXED_OPS)
        execute(mixed.disk, mixed.plan, mixed.alloc, only={'resize'})
        self.assertEqual([s['state'] for s in mixed.disk.v2(mixed.spec)['slots']], ['before', 'after'] + ['before'] * 4)

    def test_a_changed_untouched_entry_is_rejected(self):
        changes = {'name': lambda d: d.put(dict(d.row(4), name='changed')),
                   'attributes': lambda d: d.patch(4, 48, struct.pack('<Q', 1)),
                   'end': lambda d: d.patch(4, 40, struct.pack('<Q', d.row(4)['endSector'] - 1)),
                   'kept entry': lambda d: d.put(dict(d.row(1), name='other')),
                   'unused bytes of an empty slot': lambda d: d.patch(20, 100, b'\x01'),
                   'header': lambda d: setattr(d, 'disk_guid', guid_of(999)),
                   'protective mbr': lambda d: d.mbr.__setitem__(100, 1)}
        for name, change in changes.items():
            with self.subTest(change=name):
                approved = Approved(fixture_disk(), MIXED_OPS)
                execute(approved.disk, approved.plan, approved.alloc)
                change(approved.disk)
                self.assertFalse(approved.accepted('after'))

    def test_a_resized_entry_may_change_only_its_end(self):
        fields = {'start': (32, struct.pack('<Q', 1083392 + 2048)), 'type': (0, uuid.UUID(gpt.LINUX_TYPE).bytes_le),
                  'guid': (16, uuid.UUID(guid_of(77)).bytes_le), 'attributes': (48, struct.pack('<Q', 4)),
                  'name': (56, 'x'.encode('utf-16-le')), 'other end': (40, struct.pack('<Q', 200000000))}
        for name, (offset, value) in fields.items():
            with self.subTest(field=name):
                approved = Approved(fixture_disk(), MIXED_OPS)
                execute(approved.disk, approved.plan, approved.alloc)
                approved.disk.patch(3, offset, value)
                self.assertFalse(approved.accepted('after'))
                self.assertFalse(approved.accepted('before'))
        approved = Approved(fixture_disk(), MIXED_OPS)
        execute(approved.disk, approved.plan, approved.alloc)
        approved.disk.clear(3)  # only a slot masked whole may be empty
        with self.assertRaises(ValueError):
            approved.disk.v2(approved.spec)

    def test_a_formatted_entry_keeps_extent_and_guid_and_an_unnamed_format_keeps_its_name(self):
        approved = Approved(fixture_disk(), MIXED_OPS)
        execute(approved.disk, approved.plan, approved.alloc)
        approved.disk.patch(2, 16, uuid.UUID(guid_of(88)).bytes_le)
        self.assertFalse(approved.accepted())
        ops = copy.deepcopy(MIXED_OPS); ops[-1]['gptName'] = None
        unnamed = Approved(fixture_disk(), ops)
        self.assertEqual(next(s['mask'] for s in unnamed.spec['slots'] if s['number'] == 2), 'type')
        execute(unnamed.disk, unnamed.plan, unnamed.alloc)
        self.assertTrue(unnamed.accepted())
        unnamed.disk.put(dict(unnamed.disk.row(2), name='renamed'))
        self.assertFalse(unnamed.accepted())

    def test_a_format_that_changes_no_entry_byte_is_not_owned(self):
        disk = fixture_disk(); disk.put(dict(disk.row(3), typeGuid=gpt.LINUX_TYPE))
        ops = [FIXTURE['operations'][0], {'kind': 'format', 'number': 3, 'fileSystem': 'btrfs', 'mountPoint': '/', 'label': None,
                                          'mountOptions': [], 'gptName': None, 'flags': [], 'reservedPercent': None}]
        approved = Approved(disk, ops)
        self.assertEqual(approved.spec['slots'], [])
        approved.disk.patch(3, 48, struct.pack('<Q', 4))
        self.assertFalse(approved.accepted())

    def test_a_deleted_slot_may_not_reappear(self):
        for name, content in {'other entry': lambda d: d.put(dict(d.row(1), number=3, partitionGuid=guid_of(55),
                                                                  startSector=300000000, endSector=300002047, name='')),
                              'leftover bytes': lambda d: d.patch(3, 60, b'\x01')}.items():
            with self.subTest(content=name):
                approved = Approved(fixture_disk(), DELETE_OPS)
                execute(approved.disk, approved.plan, approved.alloc)
                self.assertTrue(approved.accepted())
                content(approved.disk)
                self.assertFalse(approved.accepted())
        approved = Approved(fixture_disk(), DELETE_OPS)
        execute(approved.disk, approved.plan, approved.alloc, only={'create'})  # slot 3 never deleted
        self.assertFalse(approved.accepted('after'))

    def test_a_created_slot_must_be_exactly_the_planned_entry(self):
        approved = Approved(fixture_disk(), REUSE_OPS)
        execute(approved.disk, approved.plan, approved.alloc)
        created = approved.disk.row(5)
        variants = {'overlaps an untouched entry': dict(created, endSector=approved.disk.row(4)['startSector']),
                    'other extent': dict(created, endSector=created['endSector'] - 2048),
                    'other guid': dict(created, partitionGuid=guid_of(66)), 'other type': dict(created, typeGuid=gpt.LINUX_TYPE),
                    'other name': dict(created, name='swap'), 'attributes': dict(created, attributesHex='0000000000000004')}
        for name, row in variants.items():
            with self.subTest(variant=name):
                approved.disk.put(row)
                self.assertFalse(approved.accepted())
                approved.disk.put(created)
                self.assertTrue(approved.accepted())

    def test_extra_or_missing_entries_are_rejected(self):
        approved = Approved(fixture_disk(), REUSE_OPS)
        execute(approved.disk, approved.plan, approved.alloc)
        approved.disk.put({'number': 9, 'startSector': 520000000, 'endSector': 520002047, 'typeGuid': gpt.LINUX_TYPE,
                           'partitionGuid': guid_of(9), 'attributesHex': '0' * 16, 'name': ''})
        self.assertFalse(approved.accepted())
        approved.disk.clear(9); self.assertTrue(approved.accepted())
        approved.disk.clear(4); self.assertFalse(approved.accepted())  # an untouched entry missing
        approved = Approved(fixture_disk(), REUSE_OPS)
        execute(approved.disk, approved.plan, approved.alloc)
        approved.disk.clear(5); self.assertFalse(approved.accepted())  # a created entry missing

    def test_a_stale_fingerprint_or_plan_is_rejected(self):
        disk = fixture_disk(); old = disk.v2()
        plan = gpt.manual_plan_v2(old, request(MIXED_OPS)); alloc = allocation(plan)
        disk.put(dict(disk.row(4), name='changed since the plan'))
        with self.assertRaises(ValueError):
            gpt.proof_spec_v2(disk.v2(), plan, alloc)  # the plan's tableFingerprint is stale
        approved = Approved(fixture_disk(), MIXED_OPS)
        approved.disk.put(dict(approved.disk.row(4), name='changed after approval'))
        self.assertFalse(approved.accepted('before'))
        execute(approved.disk, approved.plan, approved.alloc)
        self.assertFalse(approved.accepted('after'))

    def test_the_fingerprint_binds_the_spec(self):
        approved = Approved(fixture_disk(), MIXED_OPS)
        other = copy.deepcopy(approved.spec); other['slots'][0]['after'] = 'f' * 64
        self.assertNotEqual(approved.disk.v2(other)['preservationFingerprint'], approved.first['preservationFingerprint'])
        fewer = copy.deepcopy(approved.spec); fewer['slots'] = fewer['slots'][1:]
        self.assertNotEqual(approved.disk.v2(fewer)['preservationFingerprint'], approved.first['preservationFingerprint'])

    def test_spec_shape_is_strict(self):
        base = Approved(fixture_disk(), MIXED_OPS).spec
        mutations = [lambda s: s.update(extra=1), lambda s: s.update(schemaVersion=1), lambda s: s.update(newTable=0),
                     lambda s: s['slots'].reverse(), lambda s: s['slots'].append(dict(s['slots'][-1])),
                     lambda s: s['slots'][0].update(mask='all'), lambda s: s['slots'][0].update(before=None),
                     lambda s: s['slots'][0].update(after=s['slots'][0]['before']), lambda s: s['slots'][0].update(number=0),
                     lambda s: s['slots'][0].update(number=True), lambda s: s['slots'][2].update(before=None, after=None),
                     lambda s: s['slots'][0].update(after='A' * 64), lambda s: s.update(slots=s['slots'] * 30)]
        for index, mutate in enumerate(mutations):
            broken = copy.deepcopy(base); mutate(broken)
            with self.subTest(index=index), self.assertRaises(ValueError):
                gpt.normalize_owned(broken)
        with self.assertRaises(ValueError):
            fixture_disk().v2(dict(base, slots=[dict(base['slots'][0], number=129)]))  # past the entry array

    def test_spec_refuses_plans_that_do_not_match_the_snapshot(self):
        disk = fixture_disk(); snapshot = disk.v2()
        plan = gpt.manual_plan_v2(snapshot, request(MIXED_OPS)); alloc = allocation(plan)
        bad_plans = [lambda p: p.update(tableFingerprint='b' * 64), lambda p: p['device'].update(diskSequence=12),
                     lambda p: next(r for r in p['partitions'] if r['operation'] == 'resize').update(oldEndSector=5),
                     lambda p: next(r for r in p['partitions'] if r['operation'] == 'keep').update(endSector=5),
                     lambda p: next(r for r in p['partitions'] if r['operation'] == 'format').update(partitionGuid=guid_of(3)),
                     lambda p: next(r for r in p['partitions'] if r['operation'] == 'create').update(number=4)]
        for index, mutate in enumerate(bad_plans):
            broken = copy.deepcopy(plan); mutate(broken)
            with self.subTest(index=index), self.assertRaises((ValueError, KeyError)):
                gpt.proof_spec_v2(snapshot, broken, allocation(broken))
        bad_alloc = [lambda a: a['partitions'].popitem(), lambda a: a.update(diskGuid=guid_of(1)),
                     lambda a: a['partitions'].update({'5': a['partitions']['6']}),
                     lambda a: a['partitions'].update({'5': '22222222-2222-2222-2222-222222222222'}),
                     lambda a: a['partitions'].update({'5': snapshot['diskGuid']}), lambda a: a['partitions'].update({'9': guid_of(9)})]
        for index, mutate in enumerate(bad_alloc):
            broken = copy.deepcopy(alloc); mutate(broken)
            with self.subTest(allocation=index), self.assertRaises(ValueError):
                gpt.proof_spec_v2(snapshot, plan, broken)
        with self.assertRaises(ValueError):
            gpt.proof_spec_v2(disk.v1(), plan, alloc)  # v2 snapshots only

    def test_v1_preservation_is_unchanged(self):
        disk = fixture_disk(); snapshot = disk.v1()
        proof = gpt.verified_snapshot(disk.read, disk.device, 512, [5, 6])
        self.assertEqual(proof['snapshot'], snapshot)
        self.assertEqual(gpt.verified_snapshot(disk.read, disk.device, 512, [3, 5], shrunk=3)['snapshot'], snapshot)
        with self.assertRaises(ValueError):
            gpt.verified_snapshot(disk.read, disk.device, 512, [1, 2, 3, 4])


class NewTable(unittest.TestCase):
    OPS = [create(1, 600, 'vfat', '/boot/efi', flags=['esp'], gptName='EFI'), create(601, 1024, 'ext4', '/boot'),
           create(1625, 40960, 'btrfs', '/', gptName='Ro ASD root')]

    def write(self, approved):
        layout = gpt.new_table_layout(approved.plan, approved.alloc)
        return Disk(dict(layout, tableFingerprint='0' * 64))

    def test_new_table_on_a_gpt_disk(self):
        approved = Approved(fixture_disk(), self.OPS, True, guid_of(1000))
        self.assertEqual(approved.spec['before'], approved.snapshot['tableFingerprint'])
        self.assertEqual(approved.first['state'], 'before')
        self.assertEqual([r['number'] for r in approved.plan['removed']], [1, 2, 3, 4])
        written = self.write(approved); approved.disk = written
        self.assertTrue(approved.accepted('after'))
        for name, change in {'disk guid': lambda d: setattr(d, 'disk_guid', guid_of(1001)),
                             'extra entry': lambda d: d.put(dict(d.row(1), number=9, partitionGuid=guid_of(9), startSector=500000000, endSector=500002047)),
                             'name': lambda d: d.put(dict(d.row(1), name='ESP')),
                             'first usable': lambda d: setattr(d, 'first', 2048)}.items():
            with self.subTest(change=name):
                approved.disk = self.write(approved); change(approved.disk)
                self.assertFalse(approved.accepted('after'))

    def test_new_table_on_an_other_disk(self):
        blank = RawDisk()
        snapshot = blank.v2(kernel={})
        plan = gpt.manual_plan_v2(snapshot, request(self.OPS, True)); alloc = allocation(plan, guid_of(1000))
        spec = gpt.proof_spec_v2(snapshot, plan, alloc)
        self.assertEqual(blank.v2(spec, kernel={})['state'], 'before')
        changed = RawDisk(); changed.extra[0] = b'\x01'
        with self.assertRaises(ValueError):
            changed.v2(spec, kernel={})
        written = Disk(dict(gpt.new_table_layout(plan, alloc), tableFingerprint='0' * 64))
        self.assertEqual(written.v2(spec)['state'], 'after')
        with self.assertRaises(ValueError):
            gpt.proof_spec_v2(snapshot, plan, dict(alloc, diskGuid=None))
        with self.assertRaises(ValueError):  # an owned-slot spec needs a GPT
            blank.v2({'schemaVersion': 2, 'newTable': False, 'slots': []}, kernel={})

    def test_the_planned_table_is_valid_on_both_sector_sizes(self):
        for sector in (512, 4096):
            approved = Approved(fixture_disk(sector), self.OPS, True, guid_of(1000))
            layout = gpt.new_table_layout(approved.plan, approved.alloc)
            self.assertEqual((layout['firstUsableSector'], layout['backupEntriesLba']),
                             (2 + 16384 // sector, layout['lastUsableSector'] + 1))
            self.assertEqual(self.write(approved).v2()['partitions'], layout['partitions'])


class Caps(unittest.TestCase):
    """Every v2 cap holds the worst case of every bounded field (and the Dart model mirrors them)."""
    DEV = {'path': '/dev/' + 'a' * 128, 'majorMinor': '4095:1048575', 'size': gpt.MAX_BYTES, 'diskSequence': (1 << 63) - 1}

    def size(self, value):
        return len(json.dumps(value, separators=(',', ':')).encode())

    def longest_options(self, fs):
        flags = list(gpt.V2_OPTION_FLAGS['*'] + gpt.V2_OPTION_FLAGS.get(fs, ()))
        longest = {'x-systemd.device-timeout': '9999s', 'commit': '300', 'compress': 'zstd:15', 'compress-force': 'zstd:15',
                   'space_cache': 'v2', 'data': 'writeback', 'errors': 'remount-ro', 'dmask': '0777', 'fmask': '0777',
                   'umask': '0777', 'uid': '65535', 'gid': '65535', 'shortname': 'winnt'}
        values = dict(gpt.V2_OPTION_VALUES['*'], **gpt.V2_OPTION_VALUES.get(fs, {}))
        best = []
        for token in sorted(flags + [f'{k}={longest[k]}' for k in values], key=len, reverse=True):
            try:
                gpt._v2_options(best + [token], fs, '/data'); best.append(token)
            except gpt.ManualPlanError:
                pass
        return best[:16]

    def worst(self):
        options = max((self.longest_options(fs) for fs in ('btrfs', 'ext4', 'xfs', 'vfat', 'ntfs')), key=self.size)
        mount = '/' + '/'.join(['a' * 15] * 8)[:127]
        srow = {'number': 4096, 'startSector': gpt.MAX_BYTES, 'endSector': gpt.MAX_BYTES, 'typeGuid': '0' * 36,
                'partitionGuid': '0' * 36, 'attributesHex': '0' * 16, 'name': '\x01' * 36}
        snapshot = {'schemaVersion': 2, 'partitionTable': 'gpt', 'device': self.DEV, 'logicalSectorBytes': 4096,
                    'firstUsableSector': gpt.MAX_BYTES, 'lastUsableSector': gpt.MAX_BYTES, 'entryCount': 4096, 'entryBytes': 1024,
                    'primaryEntriesLba': gpt.MAX_BYTES, 'backupEntriesLba': gpt.MAX_BYTES, 'diskGuid': '0' * 36,
                    'tableFingerprint': 'a' * 64, 'partitions': [srow] * gpt.V2_MAX_PARTITIONS}
        row = {'operation': 'create', 'number': 4096, 'startSector': gpt.MAX_BYTES, 'endSector': gpt.MAX_BYTES, 'typeGuid': '0' * 36,
               'attributesHex': '0' * 16, 'fileSystem': 'btrfs', 'mountPoint': mount, 'mountOptions': options, 'label': 'x' * 64,
               'gptName': 'x' * 36, 'flags': ['boot', 'hidden', 'msftdata'], 'reservedPercent': 50, 'partitionGuid': '0' * 36,
               'oldEndSector': gpt.MAX_BYTES}
        plan = {'schemaVersion': 2, 'mode': 'manual', 'device': self.DEV, 'tableFingerprint': 'a' * 64, 'logicalSectorBytes': 4096,
                'newTable': True, 'firstUsableSector': gpt.MAX_BYTES, 'lastUsableSector': gpt.MAX_BYTES,
                'partitions': [row] * gpt.V2_MAX_PARTITIONS, 'removed': [srow] * gpt.V2_MAX_PARTITIONS,
                'subvolumes': [{'name': 'x' * 32, 'mountPoint': mount, 'compress': 'zstd:15'}] * gpt.V2_SUBVOLUMES_LIMIT}
        op = {'kind': 'create', 'startMiB': gpt.V2_MAX_MIB, 'sizeMiB': gpt.V2_MAX_MIB, 'fileSystem': 'btrfs', 'mountPoint': mount,
              'label': 'x' * 64, 'mountOptions': options, 'gptName': 'x' * 36, 'flags': ['boot', 'hidden', 'msftdata'], 'reservedPercent': 50}
        canonical = {'schemaVersion': 2, 'mode': 'manual', 'newTable': False, 'operations': [op] * gpt.V2_MAX_OPERATIONS,
                     'subvolumes': plan['subvolumes']}
        owned = {'schemaVersion': 2, 'newTable': False,
                 'slots': [{'number': 4096, 'mask': 'type_name', 'before': 'a' * 64, 'after': 'b' * 64}] * gpt.V2_MAX_OWNED_SLOTS}
        proof = {'snapshot': snapshot, 'preservationFingerprint': 'a' * 64,
                 'slots': [{'number': 4096, 'state': 'before'}] * gpt.V2_MAX_OWNED_SLOTS}
        guids = {'diskGuid': '0' * 36, 'partitions': {str(4000 + n): '0' * 36 for n in range(gpt.V2_MAX_PARTITIONS)}}
        return snapshot, plan, canonical, owned, proof, guids

    def test_each_cap_holds_its_worst_case(self):
        snapshot, plan, canonical, owned, proof, guids = self.worst()
        self.assertLessEqual(len(self.longest_options('btrfs')), 16)
        self.assertLessEqual(self.size(snapshot), gpt.V2_MAX_SNAPSHOT_JSON)
        self.assertLessEqual(self.size(owned), gpt.V2_MAX_OWNED_JSON)
        self.assertLessEqual(self.size(proof), gpt.V2_MAX_PROOF_JSON)
        self.assertLessEqual(self.size({'protocolVersion': 2, 'operation': 'install-manual', 'disk': self.DEV['path'],
                                        'expectedDevice': self.DEV, 'confirmDestructive': True, 'confirmedPlan': canonical,
                                        'confirmedSystemsFingerprint': 'a' * 64}), gpt.V2_MAX_REQUEST_JSON)
        self.assertLessEqual(self.size(plan), gpt.V2_MAX_PLAN_JSON)
        frame = {'protocolVersion': 2, 'operation': 'validate-manual-plan-v2', 'ok': True, 'type': 'result', 'plan': plan}
        self.assertLessEqual(self.size(frame) + 1, gpt.V2_MAX_MESSAGE_BYTES)
        approval = {'intent': plan, 'allocationGuids': guids, 'preservationFingerprint': 'a' * 64, 'proofSpec': owned}
        payload = {'protocolVersion': 1, 'operation': 'install-manual', 'disk': self.DEV['path'], 'expectedDevice': self.DEV,
                   'confirmedPlan': approval, 'sourceSnapshot': snapshot, 'retainedSystems': [], 'bootMenu': 'x' * 16}
        # retained systems: whatever the v1 payload cap (8192 bytes) leaves room for today
        self.assertLessEqual(self.size(payload) + helper.MAX_MESSAGE_BYTES + 1, gpt.V2_MAX_BACKEND_BYTES)
        # caps stay ordered and finite
        self.assertLess(gpt.V2_MAX_SNAPSHOT_JSON, gpt.V2_MAX_PROOF_JSON)
        self.assertLess(gpt.V2_MAX_PLAN_JSON + 1024, gpt.V2_MAX_MESSAGE_BYTES)
        self.assertEqual((gpt.MAX_PARTITIONS, gpt.MAX_JSON), (32, 7168))  # v1 unchanged

    def test_the_largest_probe_snapshot_is_accepted(self):
        s = copy.deepcopy(FIXTURE['snapshot']); s['partitions'] = []
        for n in range(1, 65):
            s['partitions'].append({'number': n, 'startSector': 4096 * n, 'endSector': 4096 * n + 2047, 'typeGuid': gpt.LINUX_TYPE,
                                    'partitionGuid': str(uuid.UUID(int=n + 100)), 'attributesHex': 'f' * 16,
                                    'name': '\U0001F600' * 18})
        snapshot = Disk(s).v2()
        self.assertEqual(len(snapshot['partitions']), 64)
        self.assertLessEqual(self.size(snapshot), gpt.V2_MAX_SNAPSHOT_JSON)


class Worker(unittest.TestCase):
    def run_main(self, *args, result=None, root=True):
        out = []
        with mock.patch.object(gpt.sys, 'argv', ['gpt', *args]), mock.patch.object(gpt.os, 'geteuid', return_value=0 if root else 1000), \
                mock.patch.object(gpt, 'probe_device_v2', return_value=result) as probe, \
                mock.patch.object(gpt.sys, 'stdout', mock.Mock(write=out.append)):
            code = gpt.main()
        return code, ''.join(out), probe

    def test_cli_modes_and_caps(self):
        disk = fixture_disk(); snapshot = disk.v2(); device = json.dumps(disk.device)
        code, out, probe = self.run_main('--probe-v2', '/dev/vda', device, result=snapshot)
        self.assertEqual((code, json.loads(out)), (0, snapshot))
        probe.assert_called_once_with('/dev/vda', disk.device, None)
        approved = Approved(fixture_disk(), MIXED_OPS)
        code, out, probe = self.run_main('--probe-v2', '/dev/vda', device, '--owned', json.dumps(approved.spec), result=approved.first)
        self.assertEqual((code, json.loads(out)), (0, approved.first))
        self.assertEqual(probe.call_args.args[2], approved.spec)
        for args in (('--probe-v2', '/dev/vda', device, '--slots', '[]'), ('--probe-v2', '/dev/vda', device, '--owned', '{}'),
                     ('--probe-v2', '/dev/vda', device, '--owned', json.dumps(dict(approved.spec, pad='x' * gpt.V2_MAX_OWNED_JSON))),
                     ('--probe-v2', '/dev/vda')):
            self.assertEqual(self.run_main(*args, result=snapshot)[:2], (2, ''))
        self.assertEqual(self.run_main('--probe-v2', '/dev/vda', device, result=snapshot, root=False)[:2], (2, ''))
        big = dict(snapshot, pad='x' * gpt.V2_MAX_SNAPSHOT_JSON)
        self.assertEqual(self.run_main('--probe-v2', '/dev/vda', device, result=big)[:2], (2, ''))

    def test_probe_device_v2_checks_identity_kernel_and_geometry(self):
        disk = fixture_disk(); snapshot = disk.v2()
        kernel = {p['number']: (p['startSector'] * 512, (p['endSector'] - p['startSector'] + 1) * 512) for p in snapshot['partitions']}
        proxy = mock.Mock(O_RDONLY=0, O_CLOEXEC=0, O_NOFOLLOW=0, O_NONBLOCK=0, O_EXCL=0o200, open=mock.Mock(return_value=7),
                          close=mock.Mock(), pread=lambda fd, n, off: disk.read(off, n))
        with mock.patch.object(gpt, 'os', proxy), mock.patch.object(gpt, 'fd_geometry', return_value=512), \
                mock.patch.object(gpt, 'kernel_layout', return_value=kernel):
            self.assertEqual(gpt.probe_device_v2('/dev/vda', disk.device), snapshot)
            self.assertTrue(proxy.open.call_args.args[1] & 0o200)  # O_EXCL
            with self.assertRaises(ValueError):
                gpt.probe_device_v2('/dev/vdb', disk.device)
        with mock.patch.object(gpt, 'os', proxy), mock.patch.object(gpt, 'fd_geometry', return_value=512), \
                mock.patch.object(gpt, 'kernel_layout', side_effect=[kernel, {}]):
            with self.assertRaises(ValueError):
                gpt.probe_device_v2('/dev/vda', disk.device)  # kernel changed during the probe
        with mock.patch.object(gpt, 'os', proxy), mock.patch.object(gpt, 'fd_geometry', return_value=512), \
                mock.patch.object(gpt, 'kernel_layout', return_value={1: (MIB, MIB)}):
            with self.assertRaises(ValueError):
                gpt.probe_device_v2('/dev/vda', disk.device)  # GPT and kernel disagree
        with mock.patch.object(gpt, 'os', proxy), mock.patch.object(gpt, 'fd_geometry', side_effect=[512, 4096]), \
                mock.patch.object(gpt, 'kernel_layout', return_value=kernel):
            with self.assertRaises(ValueError):
                gpt.probe_device_v2('/dev/vda', disk.device)
        self.assertEqual(proxy.close.call_count, proxy.open.call_count)


class HelperPlumbing(unittest.TestCase):
    def error(self, code, function, *args, **kwargs):
        with self.assertRaises(helper.HelperError) as caught:
            function(*args, **kwargs)
        self.assertEqual(caught.exception.code, code)

    def device(self, disk):
        return helper.Device('/dev/vda', '252:0', disk.device['size'], 11, '/sys/devices/mock/vda')

    def stub(self, td, value):
        stub = Path(td) / 'worker.py'
        stub.write_text('import json,sys\nopen(%r,"w").write(json.dumps(sys.argv[1:]))\nprint(%r)\n'
                        % (str(Path(td) / 'argv.json'), value if isinstance(value, str) else json.dumps(value)))
        return stub

    def test_gpt_snapshot_v2_modes_validate_the_worker_answer(self):
        disk = fixture_disk(); device = self.device(disk); snapshot = disk.v2()
        approved = Approved(fixture_disk(), MIXED_OPS)
        with tempfile.TemporaryDirectory() as td:
            argv_file = Path(td) / 'argv.json'
            def call(value, **kwargs):
                stub = self.stub(td, value)
                with mock.patch.object(helper, 'GPT_V2_ARGV', (sys.executable, '-I', str(stub))):
                    return helper.System().gpt_snapshot(device, **kwargs)
            self.assertEqual(call(snapshot, v2=True), snapshot)
            self.assertEqual(json.loads(argv_file.read_text()), ['/dev/vda', json.dumps(device.public(), separators=(',', ':'))])
            self.assertEqual(call(approved.first, owned=approved.spec), approved.first)
            self.assertEqual(json.loads(argv_file.read_text())[2:], ['--owned', json.dumps(approved.spec, separators=(',', ':'))])
            bad = [(disk.v1(), {'v2': True}), (dict(approved.first, slots=approved.first['slots'][1:]), {'owned': approved.spec}),
                   (dict(approved.first, slots=[dict(s, state='empty') for s in approved.first['slots']]), {'owned': approved.spec}),
                   (dict(approved.first, preservationFingerprint='x'), {'owned': approved.spec}),
                   ({'snapshot': snapshot, 'state': 'before'}, {'owned': approved.spec}),
                   ('x' * (gpt.V2_MAX_PROOF_JSON + 10), {'owned': approved.spec})]
            for value, kwargs in bad:
                with self.subTest(kwargs=list(kwargs), value=str(value)[:40]):
                    self.error('AMBIGUOUS_TOPOLOGY', call, value, **kwargs)
            spec = {'schemaVersion': 2, 'newTable': True, 'before': snapshot['tableFingerprint'], 'after': 'c' * 64}
            self.assertEqual(call({'snapshot': snapshot, 'state': 'before'}, owned=spec), {'snapshot': snapshot, 'state': 'before'})
            self.error('AMBIGUOUS_TOPOLOGY', call, {'snapshot': snapshot, 'state': 'empty'}, owned=spec)
            self.error('INVALID_REQUEST', call, snapshot, owned={'schemaVersion': 2})
            for conflict in ({'v2': True, 'preserve_slots': [1, 2, 3]}, {'owned': spec, 'layout_slots': [5]}, {'owned': spec, 'candidates': True}):
                self.error('INVALID_REQUEST', call, snapshot, **conflict)

    def test_probe_manual_v2_operation(self):
        disk = fixture_disk(); snapshot = disk.v2()
        request = helper.parse_request(json.dumps({'protocolVersion': 2, 'operation': 'probe-manual-v2', 'disk': '/dev/vda'}).encode(), 2)
        self.assertEqual(request.operation, 'probe-manual-v2')
        self.error('INVALID_REQUEST', helper.parse_request,
                   json.dumps({'protocolVersion': 1, 'operation': 'probe-manual-v2', 'disk': '/dev/vda'}).encode(), 1)
        self.error('INVALID_REQUEST', helper.parse_request,
                   json.dumps({'protocolVersion': 2, 'operation': 'probe-manual-v2', 'disk': '/dev/vda', 'tableFingerprint': 'a' * 64}).encode(), 2)
        device = self.device(disk); system = mock.Mock()
        system.platform_supported.return_value = True
        system.gpt_snapshot.return_value = snapshot
        with mock.patch.object(helper.os, 'geteuid', return_value=0), mock.patch.object(helper, 'InstallerLock') as lock, \
                mock.patch.object(helper, 'validate_device', return_value=device):
            lock.return_value.__enter__.return_value.fd = 5
            self.assertEqual(helper.handle(request, system), {'snapshot': snapshot})
        system.gpt_snapshot.assert_called_once_with(device, v2=True)
        other = RawDisk().v2(kernel={}); system.gpt_snapshot.return_value = other
        with mock.patch.object(helper.os, 'geteuid', return_value=0), mock.patch.object(helper, 'InstallerLock') as lock, \
                mock.patch.object(helper, 'validate_device', side_effect=[device, device]):
            lock.return_value.__enter__.return_value.fd = 5
            self.assertEqual(helper.handle(request, system), {'snapshot': other})
        moved = helper.Device('/dev/vda', '252:0', disk.device['size'], 12, '/sys/devices/mock/vda')
        with mock.patch.object(helper.os, 'geteuid', return_value=0), mock.patch.object(helper, 'InstallerLock') as lock, \
                mock.patch.object(helper, 'validate_device', side_effect=[device, moved]):
            lock.return_value.__enter__.return_value.fd = 5
            self.error('DEVICE_CHANGED', helper.handle, request, system)

    def test_helper_allocates_every_new_identity(self):
        approved = Approved(fixture_disk(), REUSE_OPS)
        ids = helper.allocation_guids_v2(approved.snapshot, approved.plan)
        self.assertEqual((ids['diskGuid'], sorted(ids['partitions'])), (None, ['2', '3', '5']))
        self.assertTrue(gpt.proof_states(approved.disk.v2(gpt.proof_spec_v2(approved.snapshot, approved.plan, ids)),
                                         gpt.proof_spec_v2(approved.snapshot, approved.plan, ids), 'before'))
        wiped = Approved(fixture_disk(), NewTable.OPS, True, guid_of(1000))
        ids = helper.allocation_guids_v2(wiped.snapshot, wiped.plan)
        self.assertEqual(len({ids['diskGuid'], *ids['partitions'].values()}), 4)
        taken = '22222222-2222-2222-2222-222222222222'  # the ESP's GUID
        with mock.patch.object(helper.uuid, 'uuid4', return_value=uuid.UUID(taken)):
            with self.assertRaises(helper.HelperError):
                helper.allocation_guids_v2(approved.snapshot, approved.plan)

    def test_v2_result_frames_use_the_v2_cap_and_others_keep_8192(self):
        read, write = __import__('os').pipe()
        try:
            big = {'type': 'result', 'operation': 'probe-free-space', 'snapshot': 'x' * 20000}
            self.assertFalse(helper.emit_message(big, 2, write))
            self.assertFalse(helper.emit_message(dict(big, type='progress', operation='probe-manual-v2'), 2, write))
            self.assertTrue(helper.emit_message(dict(big, operation='probe-manual-v2'), 2, write))
            self.assertFalse(helper.emit_message(dict(big, operation='probe-manual-v2', snapshot='x' * gpt.V2_MAX_MESSAGE_BYTES), 2, write))
            self.assertEqual(helper.message_limit('probe-free-space'), helper.MAX_MESSAGE_BYTES)
            self.assertEqual(helper.message_limit('probe-manual-v2'), gpt.V2_MAX_MESSAGE_BYTES)
        finally:
            __import__('os').close(read); __import__('os').close(write)


if __name__ == '__main__':
    unittest.main()
