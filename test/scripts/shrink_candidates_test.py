#!/usr/bin/env python3
"""Shrink candidates: NTFS rows with floors and reasons; fake blkid/mount/facts, no device is read."""
import contextlib
import io
import json
import os
import sys
import unittest
from unittest import mock
import replace_candidates_test as rc
from replace_candidates_test import BTRFS_SUPER, Fake, blkid, disk, worker, ESP, LINUX, NTFS, MSR, GIB, MIB, ZERO, EXT4

KEYS = {'number', 'sizeBytes', 'label', 'usedBytes', 'system', 'fileSystem', 'shrinkable', 'reason', 'state', 'minimumBytes',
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
        self.assertEqual(list(fake.by), [3, 4])  # the ext4 partition is listed now; without facts it is unreadable
        self.assertEqual((fake.by[3]['fileSystem'], fake.by[4]['fileSystem'], fake.by[4]['reason']), ('ntfs', 'ext4', 'unreadable'))
        self.assertEqual(set(fake.result), {'tableFingerprint', 'candidates'})
        self.assertEqual(set(fake.by[3]), KEYS)
        self.assertEqual(fake.leftover, [])

    def test_windows_floor_default_and_bounds_with_existing_esp(self):
        s = esp_disk((2, NTFS, BIG, ZERO))
        fake = probe(s, {2: dict(NTFS_SIG, label=b'OS', tree=WINDOWS_TREE)}, {2: clean()})
        row = fake.by[2]
        volume = clean()['volumeBytes']
        self.assertEqual(row, {
            'number': 2, 'sizeBytes': BIG, 'label': 'OS', 'usedBytes': USED, 'system': {'kind': 'windows', 'name': 'Windows'}, 'fileSystem': 'ntfs',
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
        fake = probe(s, {**{n: {'signature': blkid('vfat')} for n in range(1, 31)}, 31: NTFS_SIG}, {31: clean()})
        self.assertEqual(list(fake.by), [31])
        self.assertEqual(fake.by[31]['reason'], 'no_slot')
        ok = disk(*[(n, LINUX, GIB, ZERO) for n in range(1, 29)], (29, NTFS, BIG, ZERO))
        self.assertIsNone(probe(ok, {**{n: {'signature': blkid('vfat')} for n in range(1, 29)}, 29: NTFS_SIG}, {29: clean()}).by[29]['reason'])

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


# ---- ext4 and Btrfs ----------------------------------------------------------------------------
SUSPENDED = b'S1SUSPEND'
FS_UUID = rc.UUID
OTHER_UUID = '11111111-2222-4333-8444-555555555555'
UBUNTU = {'etc/os-release': b'ID=ubuntu\nPRETTY_NAME="Ubuntu 24.04"\n', 'etc/fstab': b'# fstab\n'}
FEDORA = {'etc/os-release': b'ID=fedora\nPRETTY_NAME="Fedora Linux 44"\n', 'etc/fstab': b'# fstab\n'}
STUB = ('search --no-floppy --root-dev-only --fs-uuid --set=dev %s\nset prefix=($dev)/grub2\n\nexport $prefix\n'
        'configfile $prefix/grub.cfg\n')
ESP_EMPTY = {'tree': {}}


def esp_with(stub=None, loader=True, folder='fedora'):
    tree = {}
    if loader:
        tree['EFI/%s/shimx64.efi' % folder] = b'x'
    if stub is not None:
        tree['EFI/%s/grub.cfg' % folder] = stub.encode()
    return {'tree': tree}


def lfacts(fs, size=BIG, minimum=20 * GIB, **kw):
    unit = 128 * MIB if fs == 'ext4' else 4096
    return dict({'fileSystem': fs, 'deviceBytes': size, 'volumeBytes': size, 'clusterBytes': unit, 'minimumBytes': minimum,
                 'state': 'clean', 'inspectionFingerprint': FP}, **kw)


class PartFd(int):
    """A partition descriptor of the fake (never a real fd)."""


class SwapFake(Fake):
    @contextlib.contextmanager
    def opened(self, snapshot, binding):
        with super().opened(snapshot, binding) as (path, n, inherited):
            yield path, PartFd(n), inherited


def fake_suspend(specs):
    def check(fd):
        if isinstance(fd, PartFd):
            return bool(specs[int(fd)].get('suspend'))
        return os.pread(fd, 16, 0).startswith(SUSPENDED)
    return check


def lprobe(snapshot, specs, facts, other=(), **setup):
    """`other`: hibernated swap areas found on other disks (a list), or None when they could not be read."""
    fake = SwapFake(snapshot, specs)
    for key, value in setup.items():
        setattr(fake, key, value)
    run = lambda path, expected: worker.probe_shrink_candidates(path, expected, facts)
    found = None if other is None else list(other)
    with mock.patch.object(worker, 'probe_replace_candidates', run), \
         mock.patch.object(worker, 'suspend_signature', fake_suspend(specs)), \
         mock.patch.object(worker, 'other_swap_hibernated', return_value=found):
        result = fake.run()
    fake.result = result
    fake.by = {r['number']: r for r in result['candidates']}
    return fake


def ext4(tree=None, **kw):
    return dict({'signature': blkid('ext4'), 'tree': tree if tree is not None else {}}, **kw)


def btrfs(tree=None, **kw):
    return dict({'signature': blkid('btrfs'), 'tree': tree if tree is not None else {}}, **kw)


class LinuxShrinkCandidateTests(unittest.TestCase):
    def test_floors_by_system_kind_and_exact_agreement_with_the_plan(self):
        s = esp_disk((2, LINUX, BIG, ZERO), (3, LINUX, BIG, ZERO), (4, LINUX, BIG, ZERO), (5, LINUX, BIG, ZERO))
        specs = {1: ESP_EMPTY, 2: ext4(UBUNTU), 3: ext4(), 4: btrfs(UBUNTU), 5: btrfs()}
        facts = {2: lfacts('ext4'), 3: lfacts('ext4'), 4: lfacts('btrfs'), 5: lfacts('btrfs')}
        fake = lprobe(s, specs, facts)
        snapshot = rc.Fake(s, {}).snapshot
        for n, extra, fs in ((2, 30, 'ext4'), (3, 21, 'ext4'), (4, 30, 'btrfs'), (5, 21, 'btrfs')):
            row = fake.by[n]
            self.assertEqual((row['fileSystem'], row['shrinkable'], row['reason'], row['state']), (fs, True, None, 'clean'))
            self.assertEqual((row['minimumBytes'], row['keepFloorBytes']), (20 * GIB, extra * GIB))
            self.assertEqual((row['roMinBytes'], row['roMaxBytes']), (42 * GIB, BIG - extra * GIB))
            self.assertEqual(set(row), KEYS)
            self.assertEqual(row['system'] is not None, extra == 30)
            for ro in (row['roMinBytes'], row['roMaxBytes']):
                plan = worker.gpt.shrink_plan(snapshot, n, ro, facts[n], row['keepFloorBytes'], {'number': 1}, True)
                self.assertGreaterEqual(plan['shrunk']['targetBytes'], row['keepFloorBytes'])
        self.assertEqual(fake.leftover, [])

    def test_ext4_group_rounding_keeps_the_maximum_valid(self):
        size = BIG + 100 * MIB  # not a whole number of 128 MiB groups: the produced volume rounds down
        s = esp_disk((2, LINUX, size, ZERO))
        facts = {2: lfacts('ext4', size=size, volumeBytes=size // (128 * MIB) * (128 * MIB))}
        row = lprobe(s, {1: ESP_EMPTY, 2: ext4(UBUNTU)}, facts).by[2]
        self.assertEqual((row['reason'], row['roMaxBytes']), (None, (size - 30 * GIB) // MIB * MIB))

    def test_windows_ntfs_and_ubuntu_ext4_rows_are_independent(self):
        s = esp_disk((2, NTFS, BIG, ZERO), (3, LINUX, BIG, ZERO))
        specs = {1: ESP_EMPTY, 2: dict(NTFS_SIG, tree=WINDOWS_TREE), 3: ext4(UBUNTU)}
        fake = lprobe(s, specs, {2: clean(), 3: lfacts('ext4')})
        self.assertEqual((fake.by[2]['fileSystem'], fake.by[2]['keepFloorBytes']), ('ntfs', 50 * GIB))
        self.assertEqual((fake.by[3]['fileSystem'], fake.by[3]['keepFloorBytes']), ('ext4', 30 * GIB))
        self.assertTrue(fake.by[2]['shrinkable'] and fake.by[3]['shrinkable'])

    def test_xfs_is_listed_as_cannot_shrink_without_facts_or_mount(self):
        s = esp_disk((2, LINUX, BIG, ZERO))
        fake = lprobe(s, {1: ESP_EMPTY, 2: {'signature': blkid('xfs'), 'label': b'XF'}}, {})
        row = fake.by[2]
        self.assertEqual((row['fileSystem'], row['reason'], row['shrinkable'], row['label']), ('xfs', 'cannot_shrink', False, 'XF'))
        self.assertEqual([a for a in fake.log if a[0] == worker.MOUNT], [])
        self.assertEqual((row['minimumBytes'], row['roMaxBytes'], row['inspectionFingerprint']), (None, None, None))

    def test_unlisted_linux_partitions(self):
        s = esp_disk((2, LINUX, BIG, ZERO), (3, LINUX, BIG, ZERO), (4, LINUX, BIG, ZERO), (5, LINUX, BIG, ZERO))
        specs = {1: ESP_EMPTY, 2: {'signature': blkid('swap', 'other')}, 3: {'signature': blkid('crypto_LUKS', 'crypto')},
                 4: {'signature': blkid('ntfs')}, 5: {'signature': blkid('ext3')}}
        self.assertEqual(lprobe(s, specs, {}).by, {})

    def test_mounted_ext4_is_busy_and_never_asks_for_facts(self):
        s = esp_disk((2, LINUX, BIG, ZERO), (3, LINUX, BIG, ZERO))
        fake = lprobe(s, {1: ESP_EMPTY, 2: {'busy': True}, 3: ext4(UBUNTU)}, {}, live={'252:3'})
        self.assertEqual({n: r['reason'] for n, r in fake.by.items()}, {2: 'busy', 3: 'live'})
        self.assertEqual([a for a in fake.log if a[0] == worker.MOUNT], [])

    def test_engine_refusals_and_mismatched_facts(self):
        s = esp_disk(*[(n, LINUX, BIG, ZERO) for n in range(2, 9)])
        specs = {1: ESP_EMPTY, 2: ext4(), 3: ext4(), 4: btrfs(), 5: btrfs(), 6: ext4(), 7: btrfs(),
                 8: btrfs(btrfs=BTRFS_SUPER.replace(b'num_devices\t\t\t1', b'num_devices\t\t\t2'))}
        facts = {2: {'refusal': 'dirty'}, 3: {'refusal': 'busy_fs'}, 4: {'refusal': 'busy_fs'}, 5: {'refusal': 'multi_device'},
                 6: lfacts('btrfs'), 7: clean(), 8: lfacts('btrfs')}
        fake = lprobe(s, specs, facts)
        self.assertEqual({n: r['reason'] for n, r in fake.by.items()},
                         {2: 'dirty', 3: 'busy_fs', 4: 'busy_fs', 5: 'multi_device', 6: 'unreadable', 7: 'unreadable', 8: 'multi_device'})
        bad = lprobe(esp_disk((2, LINUX, BIG, ZERO)), {1: ESP_EMPTY, 2: ext4()}, {2: {'refusal': 'hibernated'}})
        self.assertEqual(bad.by[2]['reason'], 'unreadable')  # ntfs-only refusal does not apply

    def test_swap_partition_with_a_suspend_signature_refuses_every_linux_candidate(self):
        s = esp_disk((2, LINUX, BIG, ZERO), (3, LINUX, BIG, ZERO), (4, LINUX, 8 * GIB, ZERO), (5, NTFS, BIG, ZERO))
        swap = {'signature': blkid('swap', 'other'), 'suspend': True}
        specs = {1: ESP_EMPTY, 2: ext4(UBUNTU), 3: btrfs(), 4: swap, 5: dict(NTFS_SIG, tree=WINDOWS_TREE)}
        facts = {2: lfacts('ext4'), 3: lfacts('btrfs'), 5: clean()}
        fake = lprobe(s, specs, facts)
        self.assertEqual({n: r['reason'] for n, r in fake.by.items()}, {2: 'hibernated', 3: 'hibernated', 5: None})
        plain = lprobe(s, {**specs, 4: dict(swap, suspend=False)}, facts)
        self.assertEqual({n: r['reason'] for n, r in plain.by.items()}, {2: None, 3: None, 5: None})
        active = lprobe(s, specs, facts, swaps={'252:4'})
        self.assertEqual(active.by[2]['reason'], None)  # a swap the kernel is using holds no image

    def test_hibernated_swap_on_another_disk_refuses_linux_rows(self):
        s = esp_disk((2, LINUX, BIG, ZERO), (3, LINUX, BIG, ZERO), (4, NTFS, BIG, ZERO))
        specs = {1: ESP_EMPTY, 2: ext4(UBUNTU), 3: btrfs(), 4: dict(NTFS_SIG, tree=WINDOWS_TREE)}
        facts = {2: lfacts('ext4'), 3: lfacts('btrfs'), 4: clean()}
        area = {'uuid': OTHER_UUID, 'partuuid': None}
        fake = lprobe(s, specs, facts, other=[area])
        self.assertEqual({n: r['reason'] for n, r in fake.by.items()}, {2: 'hibernated', 3: 'hibernated', 4: None})
        self.assertEqual((fake.by[2]['shrinkable'], fake.by[2]['roMaxBytes']), (False, None))
        # Other disks unreadable: Linux rows fail safe, NTFS rows are not concerned.
        unknown = lprobe(s, specs, facts, other=None)
        self.assertEqual({n: r['reason'] for n, r in unknown.by.items()}, {2: 'unreadable', 3: 'unreadable', 4: None})

    def test_hibernated_swap_spares_only_provably_unrelated_roots(self):
        swap_uuid = '22222222-3333-4444-8555-666666666666'
        root2, root3, data4 = (f'{n}{n}{n}{n}{n}{n}{n}{n}-0000-4000-8000-00000000000{n}' for n in (2, 3, 4))
        def system(fs_uuid, swap_spec=None, extra=b''):
            fstab = b'UUID=%s / ext4 defaults 0 1\n' % fs_uuid.encode() + extra
            if swap_spec is not None:
                fstab += b'%s none swap sw 0 0\n' % swap_spec
            return {'etc/os-release': UBUNTU['etc/os-release'], 'etc/fstab': fstab}
        def sig(fs, uuid):
            return blkid(fs, uuid=uuid)
        s = esp_disk((2, LINUX, BIG, ZERO), (3, LINUX, BIG, ZERO), (4, LINUX, BIG, ZERO), (5, LINUX, 8 * GIB, ZERO))
        swap = {'signature': blkid('swap', 'other', uuid=swap_uuid), 'suspend': True}
        facts = {2: lfacts('ext4'), 3: lfacts('ext4'), 4: lfacts('btrfs')}
        base = {1: ESP_EMPTY, 2: ext4(system(root2, b'UUID=' + swap_uuid.encode()), signature=sig('ext4', root2)),
                3: ext4(system(root3), signature=sig('ext4', root3)), 4: btrfs(signature=sig('btrfs', data4)), 5: swap}
        reasons = lambda specs, **kw: {n: r['reason'] for n, r in lprobe(s, specs, facts, **kw).by.items()}
        # The hibernated root (2) and a data partition (4, no system) are refused; another system's root (3)
        # that names no hibernated swap and is not mounted by the hibernated system is spared.
        self.assertEqual(reasons(base), {2: 'hibernated', 3: None, 4: 'hibernated'})
        # The same swap named by partition GUID or by-* paths.
        guid = b'00000005-0000-4000-8000-000000000000'
        for spec in (b'PARTUUID=' + guid, b'/dev/disk/by-partuuid/' + guid, b'/dev/disk/by-uuid/' + swap_uuid.encode()):
            got = reasons({**base, 2: ext4(system(root2, spec), signature=sig('ext4', root2))})
            self.assertEqual(got, {2: 'hibernated', 3: None, 4: 'hibernated'})
        # The hibernated system mounts root 3 (by UUID or PARTUUID): not provably unrelated.
        for mount in (b'UUID=%s /mnt ext4 defaults 0 2\n' % root3.encode(),
                      b'PARTUUID=00000003-0000-4000-8000-000000000000 /mnt ext4 defaults 0 2\n'):
            got = reasons({**base, 2: ext4(system(root2, b'UUID=' + swap_uuid.encode(), mount), signature=sig('ext4', root2))})
            self.assertEqual(got, {2: 'hibernated', 3: 'hibernated', 4: 'hibernated'})
        # The hibernated system's fstab cannot be fully matched (LABEL=): nothing is spared.
        got = reasons({**base, 2: ext4(system(root2, b'UUID=' + swap_uuid.encode(), b'LABEL=d /d ext4 d 0 2\n'), signature=sig('ext4', root2))})
        self.assertEqual(got, {2: 'hibernated', 3: 'hibernated', 4: 'hibernated'})
        # Root 3's own swap entry cannot be matched (LABEL=, kernel name): it may be the hibernated one.
        for spec in (b'LABEL=swap', b'/dev/sda3'):
            self.assertEqual(reasons({**base, 3: ext4(system(root3, spec), signature=sig('ext4', root3))}),
                             {2: 'hibernated', 3: 'hibernated', 4: 'hibernated'})
        # Nobody here names the area: it belongs to a system we cannot read. Every row is refused.
        self.assertEqual(reasons({**base, 2: ext4(system(root2), signature=sig('ext4', root2))}),
                         {2: 'hibernated', 3: 'hibernated', 4: 'hibernated'})
        # An area on another disk is judged the same way.
        self.assertEqual(reasons({**base, 5: dict(swap, suspend=False)}, other=[{'uuid': swap_uuid, 'partuuid': None}]),
                         {2: 'hibernated', 3: None, 4: 'hibernated'})
        # No hibernated area: nothing is refused.
        self.assertEqual(reasons({**base, 5: dict(swap, suspend=False)}), {2: None, 3: None, 4: None})

    def test_hibernated_root_and_its_separate_btrfs_data_partition_are_both_refused(self):
        swap_uuid = '22222222-3333-4444-8555-666666666666'
        home = '99999999-0000-4000-8000-000000000009'
        fstab = (b'UUID=%s / ext4 defaults 0 1\nUUID=%s /home btrfs defaults 0 2\nUUID=%s none swap sw 0 0\n'
                 % (FS_UUID.encode(), home.encode(), swap_uuid.encode()))
        s = esp_disk((2, LINUX, BIG, ZERO), (3, LINUX, BIG, ZERO), (4, LINUX, 8 * GIB, ZERO))
        specs = {1: ESP_EMPTY, 2: ext4({'etc/os-release': UBUNTU['etc/os-release'], 'etc/fstab': fstab}),
                 3: btrfs({'user/notes.txt': b'x'}, signature=blkid('btrfs', uuid=home)),
                 4: {'signature': blkid('swap', 'other', uuid=swap_uuid), 'suspend': True}}
        fake = lprobe(s, specs, {2: lfacts('ext4'), 3: lfacts('btrfs')})
        self.assertEqual({n: r['reason'] for n, r in fake.by.items()}, {2: 'hibernated', 3: 'hibernated'})
        self.assertFalse(fake.by[3]['shrinkable'])

    def test_resumable_row_cannot_be_attributed_and_is_refused_with_the_owner(self):
        swap_uuid = '22222222-3333-4444-8555-666666666666'
        fstab = b'UUID=%s none swap sw 0 0\n' % swap_uuid.encode()
        s = esp_disk((2, LINUX, BIG, ZERO), (3, LINUX, BIG, ZERO))
        facts = {2: lfacts('ext4'), 3: lfacts('ext4', volumeBytes=100 * GIB, state='resumable')}
        specs = {1: ESP_EMPTY, 2: ext4({'etc/os-release': UBUNTU['etc/os-release'], 'etc/fstab': fstab}), 3: ext4()}
        fake = lprobe(s, specs, facts, other=[{'uuid': swap_uuid, 'partuuid': None}])
        self.assertEqual({n: r['reason'] for n, r in fake.by.items()}, {2: 'hibernated', 3: 'hibernated'})
        self.assertEqual(lprobe(s, specs, facts).by[3]['reason'], None)

    def test_fstab_swap_refs_and_refusal_rule(self):
        u = '22222222-3333-4444-8555-666666666666'
        refs = worker.fstab_swap_refs(('# c\nUUID="%s" none swap sw 0 0\n/swap.img none swap sw 0 0\n'
                                       'PARTUUID=%s none swap sw\nUUID=x / ext4 d 0 1\n' % (u.upper(), OTHER_UUID)).encode())
        self.assertEqual(refs, frozenset({('uuid', u), ('partuuid', OTHER_UUID)}))
        self.assertEqual(worker.fstab_swap_refs(b'# none\n'), frozenset())
        for bad in (b'LABEL=s none swap sw 0 0\n', b'/dev/mapper/swap none swap sw 0 0\n', b'UUID=zz none swap sw 0 0\n'):
            self.assertIsNone(worker.fstab_swap_refs(bad))
        self.assertEqual(worker.fstab_mount_refs(('UUID=%s / ext4 d 0 1\ntmpfs /tmp tmpfs d 0 0\nUUID=%s none swap sw\n'
                                                   '/srv /x none bind 0 0\nPARTUUID=%s /b ext4 d\n' % (u, OTHER_UUID, OTHER_UUID)).encode()),
                         frozenset({('uuid', u), ('partuuid', OTHER_UUID)}))
        for bad in (b'LABEL=d /d ext4 d 0 2\n', b'/dev/sdb1 /d ext4 d 0 2\n', b'PARTLABEL=x /d ext4 d 0 2\n'):
            self.assertIsNone(worker.fstab_mount_refs(bad))
        area = {'uuid': u, 'partuuid': None}
        rule = worker.hibernation_refusals
        claim = lambda root=True, swap=frozenset(), mounts=frozenset(), ids=frozenset(): \
            {'root': root, 'swap': swap, 'mounts': mounts, 'ids': set(ids)}
        owner = claim(swap=frozenset({('uuid', u)}))
        self.assertEqual(rule([], {2: claim(root=False, swap=None, mounts=None)}), set())
        self.assertEqual(rule([area], {2: owner, 3: claim(), 4: claim(root=False, swap=None, mounts=None)}), {2, 4})
        self.assertEqual(rule([area], {2: claim(), 3: claim(swap=frozenset({('uuid', OTHER_UUID)}))}), {2, 3})
        self.assertEqual(rule([area], {2: dict(owner, mounts=None), 3: claim()}), {2, 3})
        self.assertEqual(rule([area], {2: dict(owner, mounts=frozenset({('uuid', OTHER_UUID)})),
                                       3: claim(ids={('uuid', OTHER_UUID)})}), {2, 3})
        self.assertEqual(rule([area, {'uuid': None, 'partuuid': None}], {2: owner, 3: claim()}), {2, 3})

    def test_other_disk_swap_scan(self):
        s = rc.Fake(esp_disk((2, LINUX, BIG, ZERO)), {}).snapshot
        devices = {'/dev/sdb2': ('8:18', blkid('swap', 'other', uuid=OTHER_UUID), True),
                   '/dev/sdb3': ('8:19', blkid('swap', 'other'), False),
                   '/dev/zram0': ('251:0', blkid('swap', 'other'), True),   # active swap: skipped
                   '/dev/vda5': ('252:5', blkid('swap', 'other'), True)}    # this disk: read by the disk scan
        opened = {}
        def open_block(path):
            if path == '/dev/gone':
                return None
            fd = os.open('/dev/null', os.O_RDONLY); opened[fd] = path
            return fd, devices[path][0]
        def signature(kind, fd, inherited, uuid=None):
            self.assertEqual(kind, 'signature')
            return devices[opened[fd]][1]
        def run(listing, code=0):
            with mock.patch.object(worker, 'run_tool', return_value=(code, listing)) as tool, \
                 mock.patch.object(worker, 'disk_children', return_value={'252:5'}), \
                 mock.patch.object(worker, 'open_block_device', side_effect=open_block), \
                 mock.patch.object(worker, 'run_probe', side_effect=signature), \
                 mock.patch.object(worker, 'suspend_signature', side_effect=lambda fd: devices[opened[fd]][2]):
                result = worker.other_swap_hibernated(s, {'251:0'}, worker.time.monotonic() + 30)
            self.assertEqual(tool.call_args.args[0], ('/usr/sbin/blkid', '-c', '/dev/null', '-t', 'TYPE=swap', '-o', 'device'))
            return result
        listing = b'/dev/sdb2\n/dev/sdb3\n/dev/zram0\n/dev/vda5\n/dev/gone\n'
        self.assertEqual(run(listing), [{'uuid': OTHER_UUID, 'partuuid': None}])
        self.assertEqual(run(b'', code=2), [])
        self.assertIsNone(run(b'', code=4))  # the search failed: cannot be told
        self.assertIsNone(run(b'/dev/sdb2\n' * 65))  # too many to read in time
        self.assertIsNone(worker.other_swap_hibernated(s, set(), worker.time.monotonic() - 1))

    def test_unreadable_swap_probe_fails_safe(self):
        s = esp_disk((2, LINUX, BIG, ZERO), (3, LINUX, 8 * GIB, ZERO))
        specs = {1: ESP_EMPTY, 2: ext4(UBUNTU), 3: {'signature': b'garbage'}}
        fake = lprobe(s, specs, {2: lfacts('ext4')})
        self.assertEqual(fake.by[2]['reason'], 'unreadable')

    def test_swap_file_in_fstab_with_a_suspend_signature(self):
        fstab = b'UUID=x / ext4 defaults 0 1\n/swap.img none swap sw 0 0\n'
        tree = {'etc/os-release': UBUNTU['etc/os-release'], 'etc/fstab': fstab, 'swap.img': SUSPENDED + b'\0' * 100}
        s = esp_disk((2, LINUX, BIG, ZERO))
        fake = lprobe(s, {1: ESP_EMPTY, 2: ext4(tree)}, {2: lfacts('ext4')})
        self.assertEqual(fake.by[2]['reason'], 'hibernated')
        tree['swap.img'] = b'SWAPSPACE2'
        self.assertIsNone(lprobe(s, {1: ESP_EMPTY, 2: ext4(tree)}, {2: lfacts('ext4')}).by[2]['reason'])
        del tree['swap.img']  # ext4: a listed file that is not there holds nothing
        self.assertIsNone(lprobe(s, {1: ESP_EMPTY, 2: ext4(tree)}, {2: lfacts('ext4')}).by[2]['reason'])

    def test_btrfs_swap_file_in_the_swap_subvolume(self):
        fstab = b'UUID=x /swap btrfs subvol=@swap 0 0\n/swap/swapfile none swap defaults 0 0\n'
        base = {'etc/os-release': b'ID=arch\nNAME="Arch Linux"\n', 'etc/fstab': fstab}
        s = esp_disk((2, LINUX, BIG, ZERO))
        hib = dict(base, **{'@swap/swapfile': SUSPENDED + b'\0' * 100})
        self.assertEqual(lprobe(s, {1: ESP_EMPTY, 2: btrfs(hib)}, {2: lfacts('btrfs')}).by[2]['reason'], 'hibernated')
        ok = dict(base, **{'@swap/swapfile': b'SWAPSPACE2'})
        self.assertIsNone(lprobe(s, {1: ESP_EMPTY, 2: btrfs(ok)}, {2: lfacts('btrfs')}).by[2]['reason'])
        # The swap file's subvolume is not visible in this mount: it cannot be checked, so the row fails safe.
        self.assertEqual(lprobe(s, {1: ESP_EMPTY, 2: btrfs(base)}, {2: lfacts('btrfs')}).by[2]['reason'], 'unreadable')

    def test_shares_boot_dir_when_the_stub_names_the_candidate(self):
        s = esp_disk((2, LINUX, BIG, ZERO))
        fake = lprobe(s, {1: esp_with(STUB % FS_UUID), 2: ext4(FEDORA)}, {2: lfacts('ext4')})
        self.assertEqual((fake.by[2]['reason'], fake.by[2]['shrinkable']), ('shares_boot_dir', False))
        # Not a Fedora system, but the stub names it (it is the /boot of one): still refused.
        data = lprobe(s, {1: esp_with(STUB % FS_UUID), 2: ext4()}, {2: lfacts('ext4')})
        self.assertEqual(data.by[2]['reason'], 'shares_boot_dir')
        # The stub names this partition by its /boot link in the candidate's fstab.
        boot = dict(FEDORA, **{'etc/fstab': b'UUID=%s /boot ext4 defaults 1 2\n' % OTHER_UUID.encode()})
        linked = lprobe(s, {1: esp_with(STUB % OTHER_UUID), 2: btrfs(boot)}, {2: lfacts('btrfs')})
        self.assertEqual(linked.by[2]['reason'], 'shares_boot_dir')
        part = 'search --no-floppy --part-uuid --set=dev %s\nset prefix=($dev)/grub2\nconfigfile $prefix/grub.cfg\n'
        guid = lprobe(s, {1: esp_with(part % '00000002-0000-4000-8000-000000000000'), 2: ext4()}, {2: lfacts('ext4')})
        self.assertEqual(guid.by[2]['reason'], 'shares_boot_dir')

    def test_other_boot_folders_and_other_owners_are_fine(self):
        s = esp_disk((2, LINUX, BIG, ZERO))
        for esp in (ESP_EMPTY, esp_with(folder='ubuntu', stub=STUB % FS_UUID), esp_with(STUB % OTHER_UUID)):
            row = lprobe(s, {1: esp, 2: ext4(UBUNTU)}, {2: lfacts('ext4')}).by[2]
            self.assertEqual((row['reason'], row['shrinkable']), (None, True))
        # EFI/fedora owned by another partition: a Fedora candidate that does not use it is not refused.
        self.assertIsNone(lprobe(s, {1: esp_with(STUB % OTHER_UUID), 2: ext4(FEDORA)}, {2: lfacts('ext4')}).by[2]['reason'])
        # No ESP yet: Ro-ASD makes its own, nothing is shared.
        self.assertIsNone(lprobe(disk((2, LINUX, BIG, ZERO)), {2: ext4(FEDORA)}, {2: lfacts('ext4')}).by[2]['reason'])

    def test_unprovable_stub_refuses_only_fedora_family(self):
        s = esp_disk((2, LINUX, BIG, ZERO))
        for stub in (None, 'configfile /nonsense\n'):
            esp = esp_with(stub)
            self.assertEqual(lprobe(s, {1: esp, 2: ext4(FEDORA)}, {2: lfacts('ext4')}).by[2]['reason'], 'shares_boot_dir')
            roasd = {'etc/os-release': b'ID=ro-asd\nNAME="Ro-ASD"\n'}
            self.assertEqual(lprobe(s, {1: esp, 2: btrfs(roasd)}, {2: lfacts('btrfs')}).by[2]['reason'], 'shares_boot_dir')
            self.assertIsNone(lprobe(s, {1: esp, 2: ext4(UBUNTU)}, {2: lfacts('ext4')}).by[2]['reason'])
            self.assertIsNone(lprobe(s, {1: esp, 2: ext4()}, {2: lfacts('ext4')}).by[2]['reason'])

    def test_unreadable_esp_refuses_only_fedora_family(self):
        s = esp_disk((2, LINUX, BIG, ZERO))
        esp = dict(ESP_EMPTY, mount_error='mount: wrong fs type')
        self.assertEqual(lprobe(s, {1: esp, 2: ext4(FEDORA)}, {2: lfacts('ext4')}).by[2]['reason'], 'shares_boot_dir')
        self.assertIsNone(lprobe(s, {1: esp, 2: ext4(UBUNTU)}, {2: lfacts('ext4')}).by[2]['reason'])

    def test_opensuse_root_in_the_default_subvolume_is_a_linux_system(self):
        suse = {'@/.snapshots/12/snapshot/etc/os-release': b'ID="opensuse-tumbleweed"\nPRETTY_NAME="openSUSE Tumbleweed"\n',
                '@/.snapshots/12/snapshot/etc/fstab': b'# x\n', '@/.snapshots/3/snapshot/etc/os-release': b'ID=old\n'}
        s = esp_disk((2, LINUX, BIG, ZERO))
        row = lprobe(s, {1: ESP_EMPTY, 2: btrfs(suse)}, {2: lfacts('btrfs')}).by[2]
        self.assertEqual(row['system'], {'kind': 'linux', 'name': 'openSUSE Tumbleweed'})
        self.assertEqual((row['keepFloorBytes'], row['reason']), (30 * GIB, None))
        plain = {'etc/os-release': b'ID="opensuse-tumbleweed"\nPRETTY_NAME="openSUSE Tumbleweed"\n'}
        self.assertEqual(lprobe(s, {1: ESP_EMPTY, 2: btrfs(plain)}, {2: lfacts('btrfs')}).by[2]['keepFloorBytes'], 30 * GIB)

    def test_resumable_linux_volumes(self):
        s = esp_disk((2, LINUX, BIG, ZERO), (3, LINUX, BIG, ZERO), (4, LINUX, BIG, ZERO), (5, LINUX, BIG, ZERO))
        specs = {1: ESP_EMPTY, 2: ext4(), 3: ext4(), 4: btrfs(), 5: btrfs()}
        vol = 100 * GIB  # a whole number of 128 MiB groups and MiB
        facts = {2: lfacts('ext4', volumeBytes=vol, state='resumable'),
                 3: lfacts('ext4', volumeBytes=vol - 4096, state='resumable'),  # not what our own shrink produces
                 4: lfacts('btrfs', volumeBytes=vol, state='resumable'),
                 5: lfacts('btrfs', volumeBytes=vol - 2048, state='resumable')}  # not sector aligned
        fake = lprobe(s, specs, facts)
        for n in (2, 4):
            row = fake.by[n]
            self.assertEqual((row['state'], row['shrinkable'], row['reason']), ('resumable', True, None))
            self.assertEqual((row['roMinBytes'], row['roMaxBytes'], row['roDefaultBytes']), (BIG - vol,) * 3)
        self.assertEqual((fake.by[3]['reason'], fake.by[5]['reason']), ('unreadable', 'unreadable'))
        self.assertEqual([a for a in fake.log if a[0] == worker.MOUNT and a[2] in ('ext4', 'btrfs')], [])

    def test_linux_too_small_uses_the_linux_floor(self):
        size = 51 * GIB  # floor 30 GiB leaves 21 GiB < 42 GiB
        s = esp_disk((2, LINUX, size, ZERO))
        row = lprobe(s, {1: ESP_EMPTY, 2: ext4(UBUNTU)}, {2: lfacts('ext4', size=size, volumeBytes=size)}).by[2]
        self.assertEqual((row['reason'], row['roMaxBytes']), ('too_small', size - 30 * GIB))

    def test_probe_only_mounts_read_only(self):
        s = esp_disk((2, LINUX, BIG, ZERO))
        fake = lprobe(s, {1: ESP_EMPTY, 2: ext4(UBUNTU)}, {2: lfacts('ext4')})
        mounts = [a for a in fake.log if a[0] == worker.MOUNT]
        self.assertEqual(len(mounts), 2)
        for argv in mounts:
            self.assertEqual(argv[4].split(',')[0], 'ro')


if __name__ == '__main__':
    unittest.main()
