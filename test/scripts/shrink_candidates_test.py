#!/usr/bin/env python3
"""Shrink candidates: NTFS rows with floors and reasons; fake blkid/mount/facts, no device is read."""
import contextlib
import io
import json
import sys
import unittest
from unittest import mock
import replace_candidates_test as rc
from replace_candidates_test import Fake, blkid, disk, worker, ESP, LINUX, NTFS, MSR, GIB, MIB, ZERO, EXT4

KEYS = {'number', 'sizeBytes', 'label', 'usedBytes', 'system', 'shrinkable', 'reason', 'state', 'minimumBytes',
        'keepFloorBytes', 'roMinBytes', 'roMaxBytes', 'roDefaultBytes', 'inspectionFingerprint'}
NTFS_SIG = {'signature': blkid('ntfs')}
WINDOWS_TREE = {'WINDOWS/System32/config/SYSTEM': b'x'}
FP = 'c' * 64
BIG = 200 * GIB
USED = 600 * 4096


def clean(size=BIG, minimum=30 * GIB, cluster=4096):
    return {'deviceBytes': size, 'volumeBytes': (size - 512) // cluster * cluster + 512, 'clusterBytes': cluster,
            'minimumBytes': minimum, 'state': 'clean', 'inspectionFingerprint': FP}


def resumable(size=BIG, volume=100 * GIB - 3584, minimum=30 * GIB):
    return {'deviceBytes': size, 'volumeBytes': volume, 'clusterBytes': 4096, 'minimumBytes': minimum,
            'state': 'resumable', 'inspectionFingerprint': FP}


def probe(snapshot, specs, facts, **setup):
    fake = Fake(snapshot, specs)
    for key, value in setup.items():
        setattr(fake, key, value)
    run = lambda path, expected: worker.probe_shrink_candidates(path, expected, facts)
    with mock.patch.object(worker, 'probe_replace_candidates', run):
        result = fake.run()
    fake.result = result
    fake.by = {r['number']: r for r in result['candidates']}
    return fake


def esp_disk(*parts):
    return disk((1, ESP, 512 * MIB, ZERO), *parts)


class ShrinkCandidateTests(unittest.TestCase):
    def test_only_ntfs_is_listed_with_exact_keys(self):
        s = disk((1, ESP, 512 * MIB, ZERO), (2, MSR, 16 * MIB, ZERO), (3, NTFS, BIG, ZERO), (4, LINUX, BIG, ZERO),
                 (5, NTFS, BIG, ZERO), (6, NTFS, BIG, ZERO))
        specs = {1: EXT4, 2: EXT4, 3: dict(NTFS_SIG, tree=WINDOWS_TREE), 4: EXT4, 5: {'signature': blkid('vfat')},
                 6: {'signature': None}}
        fake = probe(s, specs, {3: clean()})
        self.assertEqual(list(fake.by), [3])
        self.assertEqual(set(fake.result), {'tableFingerprint', 'candidates'})
        self.assertEqual(set(fake.by[3]), KEYS)
        self.assertEqual(fake.leftover, [])

    def test_windows_floor_default_and_bounds_with_existing_esp(self):
        s = esp_disk((2, NTFS, BIG, ZERO))
        fake = probe(s, {2: dict(NTFS_SIG, label=b'OS', tree=WINDOWS_TREE)}, {2: clean()})
        row = fake.by[2]
        volume = clean()['volumeBytes']
        self.assertEqual(row, {
            'number': 2, 'sizeBytes': BIG, 'label': 'OS', 'usedBytes': USED, 'system': {'kind': 'windows', 'name': 'Windows'},
            'shrinkable': True, 'reason': None, 'state': 'clean', 'minimumBytes': 30 * GIB, 'keepFloorBytes': 50 * GIB,
            'roMinBytes': 42 * GIB, 'roMaxBytes': BIG - 50 * GIB, 'roDefaultBytes': (volume - USED) // 2 // MIB * MIB,
            'inspectionFingerprint': FP})

    def test_data_partition_floor_is_one_gib_and_new_esp_adds_512_mib(self):
        s = disk((1, NTFS, BIG, ZERO))
        fake = probe(s, {1: NTFS_SIG}, {1: clean()})
        row = fake.by[1]
        self.assertEqual((row['system'], row['keepFloorBytes'], row['roMinBytes'], row['roMaxBytes']),
                         (None, 31 * GIB, 42 * GIB + 512 * MIB, BIG - 31 * GIB))
        self.assertTrue(row['shrinkable'])

    def test_default_is_clamped_to_the_bounds(self):
        s = esp_disk((2, NTFS, BIG, ZERO))
        low = probe(s, {2: NTFS_SIG}, {2: clean()}, statvfs=lambda fd: type('V', (), {'f_blocks': clean()['volumeBytes'] // 4096, 'f_bfree': 0, 'f_frsize': 4096})())
        self.assertEqual(low.by[2]['roDefaultBytes'], 42 * GIB)  # almost full: half the free space < floor
        high = probe(s, {2: NTFS_SIG}, {2: clean(minimum=GIB)})
        self.assertEqual(high.by[2]['roDefaultBytes'], (clean()['volumeBytes'] - USED) // 2 // MIB * MIB)

    def test_impossible_used_bytes_make_only_that_row_unreadable(self):
        # A mounted size larger than the measured volume: ro_default refuses it; the probe goes on.
        s = esp_disk((2, NTFS, BIG, ZERO), (3, NTFS, BIG, ZERO))
        odd = lambda fd: type('V', (), {'f_blocks': clean()['volumeBytes'] // 4096 + 10, 'f_bfree': 0, 'f_frsize': 4096})()
        fake = probe(s, {2: NTFS_SIG, 3: NTFS_SIG}, {2: clean(), 3: {'refusal': 'dirty'}}, statvfs=odd)
        row = fake.by[2]
        self.assertEqual((row['reason'], row['shrinkable'], row['roDefaultBytes']), ('unreadable', False, None))
        self.assertEqual(fake.by[3]['reason'], 'dirty')

    def test_resumable_row_is_fixed_to_the_tail_the_plan_creates(self):
        s = esp_disk((2, NTFS, BIG, ZERO))
        facts = resumable()
        fake = probe(s, {2: NTFS_SIG}, {2: facts})
        row = fake.by[2]
        retained = -(-facts['volumeBytes'] // MIB) * MIB
        tail = BIG - retained
        self.assertEqual((row['state'], row['shrinkable'], row['reason']), ('resumable', True, None))
        self.assertEqual((row['roMinBytes'], row['roMaxBytes'], row['roDefaultBytes']), (tail, tail, tail))
        # The dirty flag is ours: the volume is not mounted and nothing is claimed about it.
        self.assertEqual([a for a in fake.log if a[0] == worker.MOUNT], [])

    def test_reasons_from_signature_busy_live_and_facts(self):
        s = esp_disk(*[(n, NTFS, BIG, ZERO) for n in range(2, 10)])
        specs = {2: {'signature': blkid('BitLocker', 'crypto')}, 3: NTFS_SIG, 4: NTFS_SIG, 5: NTFS_SIG, 6: {'busy': True},
                 7: NTFS_SIG, 8: NTFS_SIG, 9: dict(NTFS_SIG, mount_error='Windows is hibernated')}
        facts = {3: {'refusal': 'hibernated'}, 4: {'refusal': 'dirty'}, 5: {'refusal': 'unreadable'}, 8: clean(),
                 9: clean()}  # 7 is missing
        fake = probe(s, specs, facts, live={'252:8'})
        got = {n: r['reason'] for n, r in fake.by.items()}
        self.assertEqual(got, {2: 'bitlocker', 3: 'hibernated', 4: 'dirty', 5: 'unreadable', 6: 'busy', 7: 'unreadable',
                               8: 'live', 9: 'hibernated'})
        for n, row in fake.by.items():
            self.assertFalse(row['shrinkable'])
            self.assertEqual(set(row), KEYS)
        for n in (2, 3, 4, 5, 6, 7, 8):
            self.assertEqual((fake.by[n]['minimumBytes'], fake.by[n]['roMaxBytes'], fake.by[n]['inspectionFingerprint']), (None, None, None))

    def test_refused_facts_never_mount(self):
        s = esp_disk((2, NTFS, BIG, ZERO))
        fake = probe(s, {2: NTFS_SIG}, {2: {'refusal': 'dirty'}})
        self.assertEqual([a for a in fake.log if a[0] == worker.MOUNT], [])

    def test_malformed_facts_are_unreadable(self):
        s = esp_disk((2, NTFS, BIG, ZERO), (3, NTFS, BIG, ZERO), (4, NTFS, BIG, ZERO))
        bad = dict(clean(), deviceBytes=BIG + MIB)
        facts = {2: bad, 3: {'refusal': 'bogus'}, 4: dict(clean(), extra=1)}
        fake = probe(s, {n: NTFS_SIG for n in (2, 3, 4)}, facts)
        self.assertEqual({n: r['reason'] for n, r in fake.by.items()}, {2: 'unreadable', 3: 'unreadable', 4: 'unreadable'})

    def test_two_esps(self):
        s = disk((1, ESP, 512 * MIB, ZERO), (2, ESP, 512 * MIB, ZERO), (3, NTFS, BIG, ZERO))
        fake = probe(s, {3: NTFS_SIG}, {3: clean()})
        self.assertEqual((fake.by[3]['reason'], fake.by[3]['shrinkable']), ('two_esps', False))

    def test_too_small_when_the_floors_do_not_fit(self):
        size = 60 * GIB  # keep floor 31 GiB leaves 29 GiB < 42.5 GiB
        s = disk((1, NTFS, size, ZERO))
        fake = probe(s, {1: NTFS_SIG}, {1: clean(size=size)})
        row = fake.by[1]
        self.assertEqual((row['reason'], row['shrinkable']), ('too_small', False))
        self.assertEqual((row['roMinBytes'], row['roMaxBytes'], row['roDefaultBytes']), (42 * GIB + 512 * MIB, size - 31 * GIB, None))
        edge = 31 * GIB + 42 * GIB + 512 * MIB  # exactly enough
        e = probe(disk((1, NTFS, edge, ZERO)), {1: NTFS_SIG}, {1: clean(size=edge)}).by[1]
        self.assertEqual((e['reason'], e['roMinBytes'] == e['roMaxBytes']), (None, True))
        e = probe(disk((1, NTFS, edge - MIB, ZERO)), {1: NTFS_SIG}, {1: clean(size=edge - MIB)}).by[1]
        self.assertEqual(e['reason'], 'too_small')

    def test_no_slot_when_the_table_is_full(self):
        parts = [(n, LINUX, GIB, ZERO) for n in range(1, 31)]
        s = disk(*parts, (31, NTFS, BIG, ZERO))
        fake = probe(s, {**{n: EXT4 for n in range(1, 31)}, 31: NTFS_SIG}, {31: clean()})
        self.assertEqual(list(fake.by), [31])
        self.assertEqual(fake.by[31]['reason'], 'no_slot')
        ok = disk(*[(n, LINUX, GIB, ZERO) for n in range(1, 29)], (29, NTFS, BIG, ZERO))
        self.assertIsNone(probe(ok, {**{n: EXT4 for n in range(1, 29)}, 29: NTFS_SIG}, {29: clean()}).by[29]['reason'])

    def test_agrees_with_the_plan_at_both_ends(self):
        s = esp_disk((2, NTFS, BIG, ZERO))
        row = probe(s, {2: NTFS_SIG}, {2: clean()}).by[2]
        snapshot = rc.Fake(s, {}).snapshot
        for ro in (row['roMinBytes'], row['roMaxBytes']):
            plan = worker.gpt.shrink_plan(snapshot, 2, ro, clean(), row['keepFloorBytes'], {'number': 1}, True)
            self.assertGreaterEqual(plan['shrunk']['targetBytes'], row['keepFloorBytes'])
        with self.assertRaises(ValueError):
            worker.gpt.shrink_plan(snapshot, 2, row['roMaxBytes'] + MIB, clean(), row['keepFloorBytes'], {'number': 1}, True)

    def test_table_change_during_the_probe_is_refused(self):
        s = esp_disk((2, NTFS, BIG, ZERO))
        with self.assertRaises(ValueError):
            probe(s, {2: NTFS_SIG}, {2: clean()}, drift=True)

    def test_main_routes_shrink_candidates(self):
        out = io.StringIO()
        facts = {'3': {'refusal': 'dirty'}}
        with mock.patch.object(worker.os, 'geteuid', return_value=0), \
             mock.patch.object(worker, 'probe_shrink_candidates', return_value={'tableFingerprint': 'a' * 64, 'candidates': []}) as p, \
             mock.patch.object(sys, 'argv', ['w', '--shrink-candidates', '/dev/vda', '{"path":"/dev/vda"}', json.dumps(facts)]), \
             contextlib.redirect_stdout(out):
            self.assertEqual(worker.main(), 0)
        p.assert_called_once_with('/dev/vda', {'path': '/dev/vda'}, {3: {'refusal': 'dirty'}})

    def test_main_refuses_malformed_facts(self):
        for raw in ('[]', '{"x":{"refusal":"dirty"}}', '{"3":1}'):
            with mock.patch.object(worker.os, 'geteuid', return_value=0), \
                 mock.patch.object(worker, 'probe_shrink_candidates') as p, \
                 mock.patch.object(sys, 'argv', ['w', '--shrink-candidates', '/dev/vda', '{"path":"/dev/vda"}', raw]), \
                 contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(worker.main(), 2)
            p.assert_not_called()


if __name__ == '__main__':
    unittest.main()
