#!/usr/bin/env python3
"""Replace candidates: every partition with a reason; fake blkid/mount/statvfs, no device is read."""
import contextlib
import copy
import errno
import io
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest import mock
import installer_helper_test as legacy
from gpt_probe_test import gpt

worker = legacy.load_module('replace_worker', legacy.ROOT / 'linux/ro_installer_manual.py')
MIB = 1048576
GIB = 1024 * MIB
MSR = 'e3c9e316-0b5c-4db8-817d-f92df00215ae'
RECOVERY = 'de94bba4-06d1-4d40-a16a-bfd50179d6ac'
NTFS = 'ebd0a0a2-b9e5-4433-87c0-68b6b72699c7'
LINUX = gpt.LINUX_TYPE
ESP = gpt.ESP_TYPE
KEYS = {'number', 'sizeBytes', 'typeGuid', 'label', 'fileSystem', 'fsUuid', 'usedBytes', 'system', 'replaceable', 'reason', 'linkedBoot'}
UUID = '0a1b2c3d-1111-4222-8333-444455556666'
BOOT_UUID = '9f8e7d6c-1111-4222-8333-444455556666'
OS_RELEASE = b'NAME="Fedora Linux"\nPRETTY_NAME="Fedora Linux 44 (Workstation)"\n'
BIG = 100 * GIB


def blkid(kind, usage='filesystem', uuid=UUID):
    return (f'DEVNAME=/proc/self/fd/3\nUUID={uuid}\nTYPE={kind}\nUSAGE={usage}\n'
            'PART_ENTRY_SCHEME=gpt\nPART_ENTRY_NUMBER=2\n').encode()


BTRFS_SUPER = (b'bytenr\t\t\t\t65536\nflags\t\t\t\t0x1\nmagic\t\t\t\t_BHRfS_M [match]\ncsum\t\t\t\t0x1234 [match]\n'
               b'num_devices\t\t\t1\n')


def disk(*parts):
    """parts: (number, type, size bytes, attributes). Consecutive, 1 MiB aligned, 512-byte sectors."""
    rows = []; cursor = 2048
    for number, type_guid, size, attrs in parts:
        sectors = size // 512
        rows.append({'number': number, 'startSector': cursor, 'endSector': cursor + sectors - 1, 'typeGuid': type_guid,
                     'partitionGuid': f'{number:08x}-0000-4000-8000-000000000000', 'attributesHex': attrs})
        cursor += sectors
    return {'schemaVersion': 1, 'device': {'path': '/dev/vda', 'majorMinor': '252:0', 'size': 8192 * GIB, 'diskSequence': 11},
            'logicalSectorBytes': 512, 'firstUsableSector': 2048, 'lastUsableSector': 8192 * GIB // 512 - 2048,
            'entryCount': 128, 'entryBytes': 128, 'primaryEntriesLba': 2, 'backupEntriesLba': 8192 * GIB // 512 - 33,
            'diskGuid': '11111111-1111-1111-1111-111111111111', 'tableFingerprint': 'a' * 64, 'partitions': rows}


ZERO = '0' * 16


class Fake:
    """What each partition number holds, and what mounting it shows."""
    def __init__(self, snapshot, specs):
        self.snapshot = snapshot; self.specs = specs; self.mounts = {}; self.log = []; self.touched = []
        self.live = set(); self.swaps = set(); self.drift = False; self.mount_ok = True
        self.base = None

    def number_of(self, path): return int(path.rsplit('a', 1)[1])

    def descriptor(self, snapshot, binding, fd=None):
        n = binding['number']; return (f'/dev/vda{n}', f'252:{n}')

    @contextlib.contextmanager
    def opened(self, snapshot, binding):
        n = binding['number']; self.touched.append(n)
        spec = self.specs[n]
        if spec.get('busy'): raise OSError(errno.EBUSY, 'busy')
        yield f'/dev/vda{n}', n, ()

    def probe(self, kind, fd, inherited, uuid=None):
        spec = self.specs[fd]
        if kind == 'signature':
            if spec.get('signature') is None: raise worker.NoSignature()
            return spec['signature']
        if kind == 'label':
            return b'ID_FS_LABEL_ENC=' + spec.get('label', b'data') + b'\n'
        if kind == 'btrfs-super':
            return spec.get('btrfs', BTRFS_SUPER)
        raise AssertionError(kind)

    def tool(self, argv, timeout):
        self.log.append(argv)
        if argv[0] == worker.MOUNT:
            _, _, fstype, _, options, _, device, target = argv
            n = self.number_of(device); spec = self.specs[n]
            if not self.mount_ok or 'mount_error' in spec:
                return 32, spec.get('mount_error', 'mount: wrong fs type')
            for name, content in spec.get('tree', {}).items():
                path = Path(target) / name; path.parent.mkdir(parents=True, exist_ok=True)
                if isinstance(content, str): os.symlink(content, path)
                else: path.write_bytes(content)
            self.mounts[target] = n
            return 0, ''
        if argv[0] == worker.UMOUNT:
            if spec_fail := self.specs.get('umount_fails'): return 1, 'busy'
            self.mounts.pop(argv[1])
            for child in Path(argv[1]).iterdir():
                shutil.rmtree(child) if child.is_dir() and not child.is_symlink() else child.unlink()
            return 0, ''
        raise AssertionError(argv)

    def statvfs(self, fd):
        return SimpleNamespace(f_blocks=1000, f_bfree=400, f_frsize=4096)

    def run(self, expected=None, **overrides):
        snapshot = copy.deepcopy(self.snapshot)
        with tempfile.TemporaryDirectory() as base, contextlib.ExitStack() as stack:
            self.base = base
            stack.enter_context(mock.patch.object(worker, 'REPLACE_MOUNT_BASE', base))
            stack.enter_context(mock.patch.object(worker, 'probe_device', side_effect=lambda *a, **k: copy.deepcopy(
                dict(snapshot, tableFingerprint='b' * 64) if self.drift and self.touched else snapshot)))
            stack.enter_context(mock.patch.object(worker, 'partition_descriptor', side_effect=self.descriptor))
            stack.enter_context(mock.patch.object(worker, 'opened_partition', side_effect=self.opened))
            stack.enter_context(mock.patch.object(worker, 'run_probe', side_effect=self.probe))
            stack.enter_context(mock.patch.object(worker, 'run_tool', side_effect=self.tool))
            stack.enter_context(mock.patch.object(worker, 'live_devices', return_value=self.live))
            stack.enter_context(mock.patch.object(worker, 'swap_devices', return_value=self.swaps))
            stack.enter_context(mock.patch.object(worker, 'mount_matches', return_value=True))
            stack.enter_context(mock.patch.object(worker, 'target_is_mounted', side_effect=lambda t: t in self.mounts))
            stack.enter_context(mock.patch.object(worker.os, 'fstatvfs', side_effect=self.statvfs))
            for name, value in overrides.items(): stack.enter_context(mock.patch.object(worker, name, value))
            result = worker.probe_replace_candidates('/dev/vda', {'majorMinor': '252:0'} if expected is None else expected)
            self.leftover = list(Path(base).iterdir())
            return result

    def rows(self, **kw):
        return {r['number']: r for r in self.run(**kw)['candidates']}


def reasons(snapshot, specs, **setup):
    fake = Fake(snapshot, specs)
    for key, value in setup.items(): setattr(fake, key, value)
    return {n: r['reason'] for n, r in fake.rows().items()}


EXT4 = {'signature': blkid('ext4')}


class ReplaceCandidateTests(unittest.TestCase):
    def test_type_reasons_come_first_and_read_nothing(self):
        s = disk((1, ESP, 512 * MIB, '8000000000000000'), (2, MSR, 16 * MIB, ZERO), (3, RECOVERY, 1 * GIB, ZERO),
                 (4, NTFS, BIG, '0000000000000001'), (5, ESP, 512 * MIB, ZERO))
        fake = Fake(s, {n: EXT4 for n in range(1, 6)})
        got = {n: r['reason'] for n, r in fake.rows().items()}
        self.assertEqual(got, {1: 'esp', 2: 'msr', 3: 'recovery', 4: 'required', 5: 'esp'})
        self.assertEqual(fake.touched, [])
        self.assertEqual(fake.log, [])
        row = fake.rows()[1]
        self.assertEqual(set(row), KEYS)
        self.assertEqual((row['replaceable'], row['fileSystem'], row['usedBytes'], row['system'], row['linkedBoot']), (False, None, None, None, None))

    def test_content_reasons(self):
        s = disk(*[(n, LINUX, BIG, ZERO) for n in range(1, 12)])
        specs = {1: {'signature': blkid('crypto_LUKS', 'crypto')}, 2: {'signature': blkid('BitLocker', 'crypto')},
                 3: {'signature': blkid('LVM2_member', 'raid')}, 4: {'signature': blkid('linux_raid_member', 'raid')},
                 5: {'signature': blkid('btrfs'), 'btrfs': BTRFS_SUPER.replace(b'num_devices\t\t\t1', b'num_devices\t\t\t2')},
                 6: {'busy': True}, 7: {'signature': blkid('ext4'), 'mount_error': 'mount: wrong fs type'},
                 8: {'signature': None}, 9: {'signature': blkid('minix')},
                 10: {'signature': b'DEVNAME=/x\nPART_ENTRY_SCHEME=gpt\n'}, 11: {'signature': blkid('swap', 'other')}}
        got = reasons(s, specs, swaps={'252:11'})
        self.assertEqual(got, {1: 'encrypted', 2: 'encrypted', 3: 'lvm', 4: 'raid', 5: 'multi_device', 6: 'busy',
                               7: 'unreadable', 8: 'unreadable', 9: 'unreadable', 10: 'unreadable', 11: 'swap_active'})

    def test_unreadable_btrfs_superblock_is_not_multi_device(self):
        s = disk((1, LINUX, BIG, ZERO))
        bad = BTRFS_SUPER.replace(b'[match]', b'[DON\'T MATCH]', 1)
        self.assertEqual(reasons(s, {1: {'signature': blkid('btrfs'), 'btrfs': bad}}), {1: 'unreadable'})

    def test_live_wins_over_busy_and_content(self):
        s = disk((1, LINUX, BIG, ZERO), (2, LINUX, BIG, ZERO))
        specs = {1: {'busy': True}, 2: {'signature': blkid('crypto_LUKS', 'crypto')}}
        fake = Fake(s, specs); fake.live = {'252:1', '252:2'}
        self.assertEqual({n: r['reason'] for n, r in fake.rows().items()}, {1: 'live', 2: 'live'})
        self.assertEqual(fake.touched, [])

    def test_hibernated_only_for_refused_ntfs_that_says_so(self):
        s = disk((1, NTFS, BIG, ZERO), (2, NTFS, BIG, ZERO), (3, LINUX, BIG, ZERO))
        sig = {'signature': blkid('ntfs')}
        specs = {1: dict(sig, mount_error='Windows is hibernated, refused to mount.'), 2: dict(sig, mount_error='unknown error'),
                 3: {'signature': blkid('ext4'), 'mount_error': 'hibernated'}}
        self.assertEqual(reasons(s, specs), {1: 'hibernated', 2: 'unreadable', 3: 'unreadable'})

    def test_dirty_ntfs_is_hibernated_other_file_systems_are_not(self):
        s = disk((1, NTFS, BIG, ZERO), (2, LINUX, BIG, ZERO))
        error = 'ntfs3: volume is dirty and "force" flag is not set!'
        specs = {1: {'signature': blkid('ntfs'), 'mount_error': error}, 2: {'signature': blkid('ext4'), 'mount_error': 'Volume is DIRTY'}}
        self.assertEqual(reasons(s, specs), {1: 'hibernated', 2: 'unreadable'})

    def test_too_small_and_no_slot_come_from_the_plan_and_after_content(self):
        s = disk((1, ESP, 512 * MIB, ZERO), (2, LINUX, 10 * GIB, ZERO), (3, LINUX, 10 * GIB, ZERO), (4, LINUX, BIG, ZERO))
        specs = {1: EXT4, 2: EXT4, 3: {'signature': blkid('crypto_LUKS', 'crypto')}, 4: EXT4}
        self.assertEqual(reasons(s, specs), {1: 'esp', 2: 'too_small', 3: 'encrypted', 4: None})
        full = disk(*[(n, LINUX, 45 * GIB, ZERO) for n in range(1, 33)])
        self.assertEqual(set(reasons(full, {n: EXT4 for n in range(1, 33)}).values()), {'no_slot'})
        # 30 partitions + new ESP, boot, root = 33 > 32: no room for the two new entries
        short = disk(*[(n, LINUX, 45 * GIB, ZERO) for n in range(1, 32)])
        self.assertEqual(set(reasons(short, {n: EXT4 for n in range(1, 32)}).values()), {'no_slot'})
        fits = disk(*[(n, LINUX, 45 * GIB, ZERO) for n in range(1, 31)])
        self.assertEqual(set(reasons(fits, {n: EXT4 for n in range(1, 31)}).values()), {None})

    def test_two_esps_skip_the_plan_check(self):
        s = disk((1, ESP, 512 * MIB, ZERO), (2, ESP, 512 * MIB, ZERO), (3, LINUX, 10 * GIB, ZERO))
        self.assertEqual(reasons(s, {3: EXT4}), {1: 'esp', 2: 'esp', 3: None})

    def test_swap_inactive_is_replaceable_without_a_mount(self):
        s = disk((1, LINUX, BIG, ZERO))
        fake = Fake(s, {1: {'signature': blkid('swap', 'other')}})
        row = fake.rows()[1]
        self.assertEqual((row['reason'], row['replaceable'], row['fileSystem'], row['usedBytes']), (None, True, 'swap', None))
        self.assertEqual(fake.log, [])

    def test_windows_partition_is_described_from_system32(self):
        s = disk((1, NTFS, BIG, ZERO))
        tree = {'WINDOWS/System32/config/SYSTEM': b'x', 'Users/a.txt': b'x'}
        fake = Fake(s, {1: {'signature': blkid('ntfs'), 'label': b'OS', 'tree': tree}})
        row = fake.rows()[1]
        self.assertEqual(row, {'number': 1, 'sizeBytes': BIG, 'typeGuid': NTFS, 'label': 'OS', 'fileSystem': 'ntfs', 'fsUuid': UUID,
                               'usedBytes': 600 * 4096, 'system': {'kind': 'windows', 'name': 'Windows'}, 'replaceable': True,
                               'reason': None, 'linkedBoot': None})
        self.assertEqual(fake.log[0][:5], (worker.MOUNT, '-t', 'ntfs3', '-o', 'ro,nosuid,nodev,noexec,noatime'))
        self.assertEqual(fake.leftover, [])

    def test_linux_name_boot_link_and_options_per_file_system(self):
        fstab = f'# c\nUUID=11111111-1111-4222-8333-444455556666 / ext4 defaults 1 1\nUUID={BOOT_UUID.upper()} /boot ext4 defaults 1 2\n'.encode()
        tree = {'etc/os-release': OS_RELEASE, 'etc/fstab': fstab}
        s = disk((1, LINUX, BIG, ZERO), (2, LINUX, BIG, ZERO), (3, LINUX, BIG, ZERO), (4, LINUX, BIG, ZERO))
        specs = {1: {'signature': blkid('ext4'), 'tree': tree}, 2: {'signature': blkid('xfs'), 'tree': tree},
                 3: {'signature': blkid('btrfs'), 'tree': tree}, 4: {'signature': blkid('vfat')}}
        fake = Fake(s, specs); rows = fake.rows()
        for n in (1, 2, 3):
            self.assertEqual((rows[n]['system'], rows[n]['linkedBoot'], rows[n]['reason']),
                             ({'kind': 'linux', 'name': 'Fedora Linux 44 (Workstation)'}, BOOT_UUID, None))
        self.assertEqual((rows[4]['system'], rows[4]['linkedBoot'], rows[4]['reason']), (None, None, None))
        mounts = {a[6][-1]: a for a in fake.log if a[0] == worker.MOUNT}
        options = {a[6][-1]: (a[2], a[4]) for a in fake.log if a[0] == worker.MOUNT}
        self.assertEqual(options['1'], ('ext4', 'ro,nosuid,nodev,noexec,noatime,noload'))
        self.assertEqual(options['2'], ('xfs', 'ro,nosuid,nodev,noexec,noatime,norecovery'))
        self.assertEqual(options['3'], ('btrfs', 'ro,nosuid,nodev,noexec,noatime,rescue=nologreplay'))
        self.assertEqual(options['4'][0], 'vfat')
        self.assertTrue(options['4'][1].startswith('ro,nosuid,nodev,noexec,noatime'))
        self.assertEqual(fake.leftover, [])

    def test_fedora_btrfs_root_subvolume_and_usr_lib_os_release(self):
        s = disk((1, LINUX, BIG, ZERO))
        tree = {'root/usr/lib/os-release': b'NAME=Debian\nPRETTY_NAME=\'Debian GNU/Linux 13\'\n', 'root/etc/os-release': '../usr/lib/os-release'}
        row = Fake(s, {1: {'signature': blkid('btrfs'), 'tree': tree}}).rows()[1]
        self.assertEqual(row['system'], {'kind': 'linux', 'name': 'Debian GNU/Linux 13'})

    def test_boot_link_only_from_uuid_form_and_valid_values(self):
        s = disk((1, LINUX, BIG, ZERO))
        for line, want in [('LABEL=boot /boot ext4 defaults 1 2', None), ('/dev/sda2 /boot ext4 defaults 1 2', None),
                           ('UUID=zz /boot ext4 defaults 1 2', None), ('UUID=' + UUID + ' /boot/efi vfat defaults', None),
                           ('UUID=' + UUID + ' /boot ext4 defaults', UUID), ('UUID=1234-ABCD /boot ext4 d', '1234-abcd')]:
            row = Fake(s, {1: {'signature': blkid('ext4'), 'tree': {'etc/fstab': line.encode()}}}).rows()[1]
            self.assertEqual(row['linkedBoot'], want, line)

    def test_symlinks_never_leave_the_partition_and_names_are_bounded(self):
        s = disk((1, LINUX, BIG, ZERO))
        tree = {'etc/os-release': '/etc/os-release', 'usr/lib/os-release': '/proc/self/environ', 'etc/fstab': '/etc/fstab'}
        row = Fake(s, {1: {'signature': blkid('ext4'), 'tree': tree}}).rows()[1]
        self.assertEqual((row['system'], row['linkedBoot']), (None, None))
        hostile = 'PRETTY_NAME="' + 'A‮\t' * 80 + '\U0001f600"\n'
        row = Fake(s, {1: {'signature': blkid('ext4'), 'tree': {'etc/os-release': hostile.encode()}}}).rows()[1]
        self.assertLessEqual(len(row['system']['name']), 64)
        self.assertNotRegex(row['system']['name'], '[‮\t\U0001f600]')
        row = Fake(s, {1: {'signature': blkid('ext4'), 'tree': {'etc/os-release': b'ID=x\n'}}}).rows()[1]
        self.assertEqual(row['system'], {'kind': 'linux', 'name': 'Linux'})

    def test_label_and_uuid_are_cleaned_and_validated(self):
        s = disk((1, LINUX, BIG, ZERO))
        fake = Fake(s, {1: {'signature': blkid('ext4', uuid='not a uuid'), 'label': b'a\\x0ab\xe2\x80\xaec'}})
        row = fake.rows()[1]
        self.assertIsNone(row['fsUuid'])
        self.assertNotIn('\n', row['label']); self.assertNotIn('‮', row['label'])

    def test_mounts_are_read_only_exclusive_and_always_unmounted(self):
        s = disk((1, LINUX, BIG, ZERO), (2, LINUX, BIG, ZERO))
        fake = Fake(s, {1: {'signature': blkid('ext4'), 'tree': {'etc/os-release': OS_RELEASE}}, 2: {'signature': blkid('ext4')}})
        # The body fails after the mount: the mount still goes away.
        with mock.patch.object(worker, 'read_tree', side_effect=OSError(errno.EIO, 'x')):
            fake.run()
        self.assertEqual(fake.mounts, {})
        self.assertEqual(fake.leftover, [])
        for argv in fake.log:
            if argv[0] == worker.MOUNT:
                self.assertIn('ro', argv[4].split(','))
                self.assertEqual(argv[5], '--')
        # Not even the root of the private directory is world accessible.
        self.assertEqual(sum(1 for a in fake.log if a[0] == worker.MOUNT), sum(1 for a in fake.log if a[0] == worker.UMOUNT))

    def test_failed_unmount_stops_the_worker(self):
        s = disk((1, LINUX, BIG, ZERO))
        fake = Fake(s, {1: EXT4, 'umount_fails': True})
        with self.assertRaises(SystemExit) as caught:
            fake.run()
        self.assertEqual(caught.exception.code, 2)

    def test_mount_of_another_device_is_unreadable(self):
        s = disk((1, LINUX, BIG, ZERO))
        fake = Fake(s, {1: {'signature': blkid('ext4'), 'tree': {'etc/os-release': OS_RELEASE}}})
        row = fake.rows(mount_matches=lambda target, number: False)[1]
        self.assertEqual((row['reason'], row['system'], row['usedBytes']), ('unreadable', None, None))
        self.assertEqual(fake.mounts, {})

    def test_late_rows_are_unreadable_but_type_reasons_stay(self):
        s = disk((1, ESP, 512 * MIB, ZERO), (2, LINUX, BIG, ZERO))
        fake = Fake(s, {1: EXT4, 2: EXT4})
        with mock.patch.object(worker.time, 'monotonic', side_effect=[0, 100, 100, 100, 100, 100, 100]):
            got = {r['number']: r['reason'] for r in fake.run()['candidates']}
        self.assertEqual(got, {1: 'esp', 2: 'unreadable'})
        self.assertEqual(fake.touched, [])

    def test_table_change_during_the_probe_is_refused(self):
        s = disk((1, LINUX, BIG, ZERO))
        fake = Fake(s, {1: EXT4}); fake.drift = True
        with self.assertRaises(ValueError):
            fake.run()

    def test_answer_shape_and_order(self):
        s = disk((1, ESP, 512 * MIB, ZERO), (2, LINUX, BIG, ZERO), (7, LINUX, BIG, ZERO))
        result = Fake(s, {2: EXT4, 7: EXT4}).run()
        self.assertEqual(set(result), {'tableFingerprint', 'candidates'})
        self.assertEqual(result['tableFingerprint'], 'a' * 64)
        self.assertEqual([r['number'] for r in result['candidates']], [1, 2, 7])
        self.assertTrue(all(set(r) == KEYS for r in result['candidates']))

    def test_main_routes_replace_candidates_and_nothing_else_writes(self):
        out = io.StringIO()
        with mock.patch.object(worker.os, 'geteuid', return_value=0), \
             mock.patch.object(worker, 'probe_replace_candidates', return_value={'tableFingerprint': 'a' * 64, 'candidates': []}) as probe, \
             mock.patch.object(sys, 'argv', ['w', '--replace-candidates', '/dev/vda', '{"path":"/dev/vda"}']), \
             contextlib.redirect_stdout(out):
            self.assertEqual(worker.main(), 0)
        probe.assert_called_once_with('/dev/vda', {'path': '/dev/vda'})
        self.assertEqual(json.loads(out.getvalue()), {'tableFingerprint': 'a' * 64, 'candidates': []})
        with mock.patch.object(worker.os, 'geteuid', return_value=0), mock.patch.object(sys, 'argv', ['w', '--replace-candidates', '/dev/vda']):
            self.assertEqual(worker.main(), 2)

    def test_source_has_no_write_authority(self):
        source = (legacy.ROOT / 'linux/ro_installer_manual.py').read_text()
        for word in ('O_RDWR', 'O_WRONLY', 'O_CREAT', 'wipefs', 'sfdisk', 'mkfs', "'-o', 'rw"):
            self.assertNotIn(word, source)


class RealMountMatchesTests(unittest.TestCase):
    TARGET = '/run/ro-installer-replace/ro-replace-ab12'

    def check(self, text, number='252:2', source_rdev=(252, 2), mode=0o060660):
        real = os.stat
        def fake(path, *a, **k):
            if path in ('/dev/vda2', '/dev/vda5'):
                return SimpleNamespace(st_mode=mode, st_rdev=os.makedev(*(source_rdev if path == '/dev/vda2' else (252, 5))), st_dev=os.makedev(0, 45))
            return real(path, *a, **k)
        with mock.patch.object(worker, 'mountinfo_text', return_value=text), mock.patch.object(worker.os, 'stat', side_effect=fake):
            return worker.mount_matches(self.TARGET, number)

    def line(self, fstype, source='/dev/vda2', dev='0:45', target=None):
        return f'61 29 {dev} / {target or self.TARGET} ro,nosuid,nodev,noexec,noatime shared:5 - {fstype} {source} ro\n'

    def test_btrfs_with_anonymous_st_dev_matches_through_the_mount_source(self):
        text = '22 1 0:20 / /proc rw - proc proc rw\n' + self.line('btrfs')
        self.assertTrue(self.check(text))
        self.assertTrue(self.check(self.line('ext4', dev='252:2')))

    def test_other_device_non_block_or_unknown_target_does_not_match(self):
        self.assertFalse(self.check(self.line('btrfs'), number='252:3'))
        self.assertFalse(self.check(self.line('btrfs'), source_rdev=(252, 9)))
        self.assertFalse(self.check(self.line('btrfs'), mode=0o100644))
        self.assertFalse(self.check(self.line('btrfs', source='tmpfs')))
        self.assertFalse(self.check(self.line('btrfs', target='/run/other')))
        self.assertFalse(self.check(''))
        # Stacked mounts on one target: the last one is what is read.
        self.assertFalse(self.check(self.line('ext4', source='/dev/vda1') + self.line('ext4', source='/dev/vda5')))


class MountSafetyTests(unittest.TestCase):
    def one(self, spec=None, **overrides):
        s = disk((1, LINUX, BIG, ZERO))
        fake = Fake(s, {1: spec or {'signature': blkid('ext4'), 'tree': {'etc/os-release': OS_RELEASE}}})
        return fake, fake.rows(**overrides)[1]

    def test_hard_limit_is_documented_and_covers_budget_plus_unmounted_tail(self):
        self.assertGreater(worker.REPLACE_CANDIDATES_HARD_LIMIT, worker.CANDIDATES_TIMEOUT)
        self.assertLessEqual(worker.MOUNT_TIMEOUT + worker.READ_BUDGET + worker.UMOUNT_TIMEOUT, worker.CANDIDATES_TIMEOUT)

    def test_no_mount_when_the_remaining_time_cannot_cover_mount_read_and_unmount(self):
        need = worker.MOUNT_TIMEOUT + worker.READ_BUDGET + worker.UMOUNT_TIMEOUT
        s = disk((1, LINUX, BIG, ZERO)); fake = Fake(s, {1: EXT4})
        # deadline = 0 + 15; the clock reads (15 - need) + 1 when the mount is considered
        times = iter([0, 1, (worker.CANDIDATES_TIMEOUT - need) + 1] + [(worker.CANDIDATES_TIMEOUT - need) + 1] * 20)
        with mock.patch.object(worker.time, 'monotonic', side_effect=lambda: next(times)):
            row = fake.run()['candidates'][0]
        self.assertEqual(row['reason'], 'unreadable')
        self.assertEqual([a for a in fake.log if a[0] == worker.MOUNT], [])
        # With enough time the same partition is mounted.
        fake, row = self.one({'signature': blkid('ext4')})
        self.assertIsNone(row['reason'])

    def test_reading_the_tree_has_a_time_limit_and_still_unmounts(self):
        s = disk((1, LINUX, BIG, ZERO)); fake = Fake(s, {1: {'signature': blkid('ext4'), 'tree': {'etc/os-release': OS_RELEASE}}})
        clock = {'now': 0.0}
        def tick():
            clock['now'] += 0.0  # frozen until the tree is read
            return clock['now']
        real = worker.read_small
        def slow(*a, **k):
            clock['now'] += worker.READ_BUDGET + 1
            return real(*a, **k)
        with mock.patch.object(worker.time, 'monotonic', side_effect=tick), mock.patch.object(worker, 'read_small', side_effect=slow):
            row = fake.run()['candidates'][0]
        self.assertEqual(row['reason'], 'unreadable')
        self.assertEqual(fake.mounts, {}); self.assertEqual(fake.leftover, [])

    def test_a_mount_that_failed_but_is_visible_in_mountinfo_is_unmounted(self):
        s = disk((1, LINUX, BIG, ZERO)); fake = Fake(s, {1: EXT4})
        original = fake.tool
        def tool(argv, timeout):
            if argv[0] == worker.MOUNT:
                Path(argv[-1], 'x').write_bytes(b'x'); fake.mounts[argv[-1]] = 1
                return 32, 'mount: something odd'
            return original(argv, timeout)
        with mock.patch.object(fake, 'tool', side_effect=tool):
            row = fake.run()['candidates'][0]
        self.assertEqual(row['reason'], 'unreadable')
        self.assertEqual(fake.mounts, {}); self.assertEqual(fake.leftover, [])
        self.assertEqual(sum(1 for a in fake.log if a[0] == worker.UMOUNT), 1)

    def test_unknown_mount_state_is_treated_as_mounted(self):
        for timed_out in (True, False):
            s = disk((1, LINUX, BIG, ZERO)); fake = Fake(s, {1: EXT4})
            original = fake.tool
            def tool(argv, timeout, original=original, timed_out=timed_out):
                if argv[0] == worker.MOUNT:
                    fake.mounts[argv[-1]] = 1; Path(argv[-1], 'x').write_bytes(b'x')
                    return (None, '') if timed_out else (32, 'boom')
                return original(argv, timeout)
            with mock.patch.object(fake, 'tool', side_effect=tool):
                row = fake.run(target_is_mounted=mock.Mock(side_effect=OSError(errno.EIO, 'mountinfo')))['candidates'][0]
            self.assertEqual(row['reason'], 'unreadable')
            self.assertEqual(fake.mounts, {})
            self.assertEqual(sum(1 for a in fake.log if a[0] == worker.UMOUNT), 1)
        # ... and a umount that then fails is fatal as before.
        s = disk((1, LINUX, BIG, ZERO)); fake = Fake(s, {1: EXT4, 'umount_fails': True})
        with mock.patch.object(fake, 'tool', side_effect=lambda argv, timeout: (None, '') if argv[0] == worker.MOUNT else (1, 'x')):
            with self.assertRaises(SystemExit):
                fake.run(target_is_mounted=mock.Mock(side_effect=OSError(errno.EIO, 'mountinfo')))


if __name__ == '__main__':
    unittest.main()
