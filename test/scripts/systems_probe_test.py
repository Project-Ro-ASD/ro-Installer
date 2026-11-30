#!/usr/bin/env python3
"""ESP system detection worker tests; temp directory trees and a fake runner only."""
import io
import json
import os
import shutil
from pathlib import Path
import tempfile
import unittest
from unittest import mock
from contextlib import redirect_stdout
import installer_helper_test as legacy

systems = legacy.load_module('systems_probe_worker', legacy.ROOT / 'linux/ro_installer_systems.py')
FIXTURE = legacy.ROOT / 'test/fixtures/lsblk_systems_probe.json'
ESP_GUID = 'c12a7328-f81f-11d2-ba4b-00a0c93ec93b'


def touch(root, relative):
    path = Path(root, relative)
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(b'MZ')
    return path


class Classify(unittest.TestCase):
    def classify(self, *files):
        with tempfile.TemporaryDirectory() as tmp:
            for name in files:
                touch(tmp, name)
            return systems.classify_esp_tree(Path(tmp))

    def test_windows_and_ubuntu_same_esp(self):
        found = self.classify('EFI/Microsoft/Boot/bootmgfw.efi', 'EFI/ubuntu/shimx64.efi')
        self.assertEqual(found, [
            {'kind': 'windows', 'label': 'Windows', 'loaderPath': '/EFI/Microsoft/Boot/bootmgfw.efi'},
            {'kind': 'linux', 'label': 'Ubuntu', 'loaderPath': '/EFI/ubuntu/shimx64.efi'}])

    def test_case_insensitive_names(self):
        found = self.classify('EFI/MICROSOFT/BOOT/BOOTMGFW.EFI')
        self.assertEqual(found[0]['loaderPath'], '/EFI/MICROSOFT/BOOT/BOOTMGFW.EFI')
        self.assertEqual(found[0]['kind'], 'windows')
        self.assertEqual(self.classify('efi/FEDORA/SHIMx64.efi')[0]['label'], 'Fedora')

    def test_boot_and_vendor_dirs_ignored(self):
        self.assertEqual(self.classify('EFI/BOOT/BOOTX64.EFI', 'EFI/Dell/x.efi'), [])

    def test_symlink_loader_ignored(self):
        with tempfile.TemporaryDirectory() as tmp:
            touch(tmp, 'target.efi')
            Path(tmp, 'EFI/ubuntu').mkdir(parents=True)
            os.symlink(Path(tmp, 'target.efi'), Path(tmp, 'EFI/ubuntu/shimx64.efi'))
            self.assertEqual(systems.classify_esp_tree(Path(tmp)), [])

    def test_symlink_dir_ignored(self):
        with tempfile.TemporaryDirectory() as tmp, tempfile.TemporaryDirectory() as other:
            touch(other, 'shimx64.efi')
            Path(tmp, 'EFI').mkdir()
            os.symlink(other, Path(tmp, 'EFI/ubuntu'))
            self.assertEqual(systems.classify_esp_tree(Path(tmp)), [])

    def test_unknown_dir_generic_label(self):
        found = self.classify('EFI/MyOS_1.0/grubx64.efi')
        self.assertEqual(found, [{'kind': 'linux', 'label': 'Linux (EFI/MyOS_1.0)',
                                  'loaderPath': '/EFI/MyOS_1.0/grubx64.efi'}])

    def test_unsafe_dir_name_skipped(self):
        self.assertEqual(self.classify('EFI/a b/shimx64.efi', 'EFI/' + 'a' * 33 + '/shimx64.efi'), [])

    def test_systemd_boot_and_fedora(self):
        found = self.classify('EFI/systemd/systemd-bootx64.efi', 'EFI/fedora/shimx64.efi', 'EFI/fedora/grubx64.efi')
        self.assertEqual([(s['label'], s['loaderPath']) for s in found], [
            ('Fedora', '/EFI/fedora/shimx64.efi'),
            ('Linux (systemd-boot)', '/EFI/systemd/systemd-bootx64.efi')])

    def test_first_matching_loader_wins(self):
        found = self.classify('EFI/ubuntu/grubx64.efi', 'EFI/ubuntu/shimx64.efi')
        self.assertEqual(found[0]['loaderPath'], '/EFI/ubuntu/shimx64.efi')

    def test_missing_efi_dir_is_empty(self):
        self.assertEqual(self.classify('other/file'), [])

    def test_limit_17_systems_fails(self):
        files = [f'EFI/os{n}/shimx64.efi' for n in range(17)]
        with self.assertRaises(ValueError):
            self.classify(*files)
        self.assertEqual(len(self.classify(*files[:16])), 16)

    def test_entry_overflow_is_unreadable_signal(self):
        with tempfile.TemporaryDirectory() as tmp:
            for n in range(65):
                touch(tmp, f'EFI/aa{n:03d}/x.txt')
            with self.assertRaises(systems.Unreadable):
                systems.classify_esp_tree(Path(tmp))
            Path(tmp, 'EFI/aa064').rename(Path(tmp, 'EFI/gone'))
            Path(tmp, 'EFI/gone/x.txt').unlink()
            Path(tmp, 'EFI/gone').rmdir()
            self.assertEqual(systems.classify_esp_tree(Path(tmp)), [])  # exactly 64 is fine

    def test_listing_failure_is_unreadable_not_empty(self):
        with tempfile.TemporaryDirectory() as tmp:
            touch(tmp, 'EFI/ubuntu/shimx64.efi')
            with mock.patch.object(systems.os, 'scandir', side_effect=OSError(5, 'EIO')):
                with self.assertRaises(systems.Unreadable):
                    systems.classify_esp_tree(Path(tmp))
        with tempfile.TemporaryDirectory() as tmp:
            touch(tmp, 'EFI/ubuntu/shimx64.efi')
            with mock.patch.object(systems.os, 'lstat', side_effect=OSError(5, 'EIO')):
                with self.assertRaises(systems.Unreadable):
                    systems.classify_esp_tree(Path(tmp))

    def test_realistic_windows_boot_dir(self):
        with tempfile.TemporaryDirectory() as tmp:
            boot = 'EFI/Microsoft/Boot/'
            for n in range(48):
                Path(tmp, boot, f'{chr(97 + n % 26)}{chr(97 + n // 2 % 26)}-{chr(65 + n % 26)}{chr(65 + n // 2 % 26)}{n}').mkdir(parents=True, exist_ok=True)
            for name in ('BCD', 'bootmgfw.efi', 'bootmgr.efi', 'memtest.efi'):
                touch(tmp, boot + name)
            Path(tmp, boot, 'Fonts').mkdir()
            Path(tmp, boot, 'Resources').mkdir()
            self.assertGreater(len(os.listdir(Path(tmp, boot))), 52)
            self.assertEqual(systems.classify_esp_tree(Path(tmp)),
                             [{'kind': 'windows', 'label': 'Windows',
                               'loaderPath': '/EFI/Microsoft/Boot/bootmgfw.efi'}])

    def test_large_boot_dir_over_65_entries_still_found(self):
        with tempfile.TemporaryDirectory() as tmp:
            for n in range(100):
                Path(tmp, 'EFI/Microsoft/Boot', f'd{n:03d}').mkdir(parents=True, exist_ok=True)
            touch(tmp, 'EFI/Microsoft/Boot/bootmgfw.efi')
            self.assertEqual(len(systems.classify_esp_tree(Path(tmp))), 1)

    def test_visited_bound_exceeded_is_unreadable(self):
        with tempfile.TemporaryDirectory() as tmp:
            Path(tmp, 'EFI/ubuntu').mkdir(parents=True)
            with mock.patch.object(systems, 'MAX_VISITED', 5):
                for n in range(6):
                    touch(tmp, f'EFI/ubuntu/f{n}')
                with self.assertRaises(systems.Unreadable):
                    systems.classify_esp_tree(Path(tmp))

    def test_ambiguous_case_duplicate_is_unreadable(self):
        with tempfile.TemporaryDirectory() as tmp:
            touch(tmp, 'EFI/ubuntu/shimx64.efi')
            touch(tmp, 'EFI/ubuntu/SHIMX64.EFI')
            if len(os.listdir(Path(tmp, 'EFI/ubuntu'))) != 2:
                self.skipTest('case-insensitive host filesystem')
            with self.assertRaises(systems.Unreadable):
                systems.classify_esp_tree(Path(tmp))

    def test_missing_efi_dir_still_legitimately_empty(self):
        with tempfile.TemporaryDirectory() as tmp:
            self.assertEqual(systems.classify_esp_tree(Path(tmp)), [])


class Candidates(unittest.TestCase):
    def lsblk(self):
        return json.loads(FIXTURE.read_text())

    def test_select_candidates_excludes_live_and_loop(self):
        found = systems.select_candidates(self.lsblk(), '', {'/dev/sdb'})
        self.assertEqual(found, [
            {'disk': '/dev/nvme0n1', 'partitionNumber': 1,
             'partitionGuid': '22222222-2222-4222-8222-111111111111', 'device': '/dev/nvme0n1p1'},
            {'disk': '/dev/sda', 'partitionNumber': 1,
             'partitionGuid': '11111111-1111-4111-8111-111111111111', 'device': '/dev/sda1'}])

    def test_no_live_disks_keeps_other_gpt_esps_only(self):
        found = systems.select_candidates(self.lsblk(), '', set())
        self.assertEqual([c['device'] for c in found], ['/dev/nvme0n1p1', '/dev/sda1', '/dev/sdb1'])

    def test_fingerprint_stable_and_order_independent(self):
        a = {'kind': 'windows', 'label': 'Windows', 'disk': '/dev/sda', 'partitionNumber': 1,
             'partitionGuid': 'g1', 'espUuid': 'AAAA-AAAA', 'loaderPath': '/EFI/Microsoft/Boot/bootmgfw.efi'}
        b = dict(a, kind='linux', label='Ubuntu', disk='/dev/sdb', loaderPath='/EFI/ubuntu/shimx64.efi')
        u1, u2 = {'disk': '/dev/sdc', 'partitionNumber': 1}, {'disk': '/dev/sdd', 'partitionNumber': 2}
        first = systems.fingerprint([a, b], [u1, u2])
        self.assertEqual(first, systems.fingerprint([b, a], [u2, u1]))
        self.assertRegex(first, '^[0-9a-f]{64}$')
        self.assertNotEqual(first, systems.fingerprint([a], [u1, u2]))
        self.assertNotEqual(first, systems.fingerprint([a, b], [u1]))


class FakeRunner:
    """Records argv; mount populates the mount dir from a per-device tree."""
    def __init__(self, trees, blkid=None, mount_rc=None, umount_rc=0, lsblk=None, mount_hook=None):
        self.trees = trees
        self.lsblk = lsblk
        self.mount_hook = mount_hook
        self.blkid = blkid if blkid is not None else {}
        self.mount_rc = mount_rc or {}
        self.umount_rc = umount_rc
        self.calls = []
        self.mounted = None

    def __call__(self, argv):
        self.calls.append(tuple(argv))
        name = Path(argv[0]).name
        if name == 'lsblk':
            return 0, self.lsblk if self.lsblk is not None else FIXTURE.read_text()
        if name == 'blkid':
            return self.blkid.get(argv[-1], (0, 'TYPE=vfat\nUUID=AAAA-0001\n'))
        if name == 'mount':
            device, target = argv[-2], argv[-1]
            rc = self.mount_rc.get(device, 0)
            if rc == 0 and self.mount_hook:
                self.mount_hook(device, target)
            if rc == 0:
                for rel in self.trees.get(device, []):
                    touch(target, rel)
            return rc, ''
        if name == 'umount':
            if self.umount_rc == 0:  # a real umount hides the files again
                for child in os.listdir(argv[-1]):
                    shutil.rmtree(os.path.join(argv[-1], child))
            return self.umount_rc, ''
        raise AssertionError(argv)


class Probe(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.base = self._tmp.name
        os.chmod(self.base, 0o700)

    def leftovers(self):
        return os.listdir(self.base)

    def test_probe_reports_systems_and_unreadable(self):
        runner = FakeRunner({'/dev/sda1': ['EFI/Microsoft/Boot/bootmgfw.efi', 'EFI/ubuntu/shimx64.efi'],
                             '/dev/nvme0n1p1': ['EFI/fedora/shimx64.efi']},
                            mount_rc={'/dev/sdb1': 32})
        out = systems.probe(runner, set(), self.base)
        self.assertEqual(out['schemaVersion'], 1)
        self.assertEqual([(s['disk'], s['kind']) for s in out['systems']],
                         [('/dev/nvme0n1', 'linux'), ('/dev/sda', 'windows'), ('/dev/sda', 'linux')])
        self.assertEqual(out['unreadable'], [{'disk': '/dev/sdb', 'partitionNumber': 1}])
        self.assertEqual(out['systemsFingerprint'], systems.fingerprint(out['systems'], out['unreadable']))
        first = out['systems'][1]
        self.assertEqual(first['espUuid'], 'AAAA-0001')
        self.assertEqual(first['partitionGuid'], '11111111-1111-4111-8111-111111111111')

    def test_already_mounted_esp_read_via_namespace(self):
        runner = FakeRunner({}, mount_rc={'/dev/sda1': 32, '/dev/nvme0n1p1': 32, '/dev/sdb1': 32})
        out = systems.probe(runner, set(), self.base)
        self.assertEqual(out['systems'], [])
        self.assertEqual(len(out['unreadable']), 3)
        mounts = [c for c in runner.calls if c[0].endswith('mount') and not c[0].endswith('umount')]
        self.assertTrue(mounts)
        for call in mounts:
            self.assertEqual(call[:5], ('/usr/bin/mount', '-t', 'vfat', '-o',
                                        'ro,nosuid,nodev,noexec,noatime,umask=077'))
            self.assertTrue(call[-1].startswith(self.base + '/ro-esp-'))
        self.assertFalse([c for c in runner.calls if c[0].endswith('umount')])

    def test_non_vfat_or_missing_uuid_unreadable(self):
        runner = FakeRunner({'/dev/sda1': ['EFI/ubuntu/shimx64.efi']},
                            blkid={'/dev/sda1': (0, 'TYPE=ntfs\nUUID=AAAA-0001\n'),
                                   '/dev/nvme0n1p1': (0, 'TYPE=vfat\n'),
                                   '/dev/sdb1': (2, '')})
        out = systems.probe(runner, set(), self.base)
        self.assertEqual(out['systems'], [])
        self.assertEqual(len(out['unreadable']), 3)
        self.assertFalse([c for c in runner.calls if c[0].endswith('mount')])

    def test_umount_failure_exits_2(self):
        runner = FakeRunner({}, umount_rc=1)
        with self.assertRaises(SystemExit) as caught:
            systems.probe(runner, set(), self.base)
        self.assertEqual(caught.exception.code, 2)

    def test_total_over_16_raises(self):
        # LimitError is a ValueError
        runner = FakeRunner({'/dev/sda1': [f'EFI/a{n}/shimx64.efi' for n in range(10)],
                             '/dev/nvme0n1p1': [f'EFI/b{n}/shimx64.efi' for n in range(7)]})
        with self.assertRaises(ValueError):
            systems.probe(runner, set(), self.base)

    def test_mount_dir_removed(self):
        runner = FakeRunner({'/dev/sda1': ['EFI/ubuntu/shimx64.efi']})
        systems.probe(runner, set(), self.base)
        self.assertEqual(self.leftovers(), [])

    def test_mount_options_exact(self):
        runner = FakeRunner({'/dev/sda1': []})
        systems.probe(runner, set(), self.base)
        call = [c for c in runner.calls if c[0] == '/usr/bin/mount'][0]
        self.assertEqual(call[1:5], ('-t', 'vfat', '-o', 'ro,nosuid,nodev,noexec,noatime,umask=077'))

    def test_unreadable_tree_after_mount_goes_to_unreadable_and_unmounts(self):
        def break_tree(device, target):
            if device == '/dev/sda1':
                touch(target, 'EFI/ubuntu/shimx64.efi')
        runner = FakeRunner({'/dev/nvme0n1p1': ['EFI/fedora/shimx64.efi']}, mount_hook=break_tree)
        real = systems.os.scandir
        def flaky(path):
            if os.path.exists(os.path.join(str(path), 'EFI', 'ubuntu')):
                raise OSError(5, 'EIO')
            return real(path)
        with mock.patch.object(systems.os, 'scandir', side_effect=flaky):
            out = systems.probe(runner, set(), self.base)
        self.assertEqual([s['disk'] for s in out['systems']], ['/dev/nvme0n1'])
        self.assertIn({'disk': '/dev/sda', 'partitionNumber': 1}, out['unreadable'])
        self.assertEqual(len([c for c in runner.calls if c[0] == '/usr/bin/umount']), 3)
        self.assertEqual(self.leftovers(), [])

    def test_overflowing_esp_is_unreadable(self):
        runner = FakeRunner({'/dev/sda1': [f'EFI/d{n:03d}/x' for n in range(65)]})
        out = systems.probe(runner, set(), self.base)
        self.assertIn({'disk': '/dev/sda', 'partitionNumber': 1}, out['unreadable'])
        self.assertEqual(out['systems'], [])

    def test_missing_efi_dir_is_readable_empty(self):
        runner = FakeRunner({'/dev/sda1': ['notefi/file']})
        out = systems.probe(runner, set(), self.base)
        self.assertNotIn({'disk': '/dev/sda', 'partitionNumber': 1}, out['unreadable'])

    def test_unreadable_over_16_raises_limit(self):
        parts = [{"name": f"sda{n}", "path": f"/dev/sda{n}", "type": "part", "pkname": "sda", "pttype": "gpt",
                  "parttype": ESP_GUID, "partuuid": f"00000000-0000-4000-8000-{n:012d}", "partn": n}
                 for n in range(1, 18)]
        lsblk = json.dumps({"blockdevices": [{"name": "sda", "path": "/dev/sda", "type": "disk",
                                              "pttype": "gpt", "children": parts}]})
        runner = FakeRunner({}, mount_rc={p['path']: 32 for p in parts}, lsblk=lsblk)
        with self.assertRaises(systems.LimitError):
            systems.probe(runner, set(), self.base)


class Cli(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        os.chmod(self._tmp.name, 0o700)

    def run_main(self, argv, runner):
        buffer = io.StringIO()
        with redirect_stdout(buffer):
            code = systems.main(argv, runner=runner, mount_base=self._tmp.name)
        return code, buffer.getvalue()

    def test_cli_output_schema(self):
        runner = FakeRunner({'/dev/sda1': ['EFI/Microsoft/Boot/bootmgfw.efi']})
        code, raw = self.run_main(['x', '--probe', '["/dev/sdb"]'], runner)
        self.assertEqual(code, 0)
        self.assertEqual(raw.count('\n'), 1)
        payload = json.loads(raw)
        self.assertEqual(set(payload), {'schemaVersion', 'systems', 'unreadable', 'systemsFingerprint'})
        self.assertEqual(set(payload['systems'][0]),
                         {'kind', 'label', 'disk', 'partitionNumber', 'partitionGuid', 'espUuid', 'loaderPath'})

    def test_cli_bad_args_no_output(self):
        runner = FakeRunner({})
        for argv in (['x'], ['x', '--probe'], ['x', '--other', '[]'], ['x', '--probe', 'nope'],
                     ['x', '--probe', '{"a":1}'], ['x', '--probe', '["sda"]'], ['x', '--probe', '[1]'],
                     ['x', '--probe', '[]', 'extra']):
            code, raw = self.run_main(argv, runner)
            self.assertEqual((code, raw), (2, ''))

    def test_cli_over_limit_exits_nonzero_without_json(self):
        runner = FakeRunner({'/dev/sda1': [f'EFI/a{n}/shimx64.efi' for n in range(10)],
                             '/dev/nvme0n1p1': [f'EFI/b{n}/shimx64.efi' for n in range(7)]})
        code, raw = self.run_main(['x', '--probe', '[]'], runner)
        self.assertEqual((code, raw), (3, ''))

    def test_cli_unreadable_over_limit_exits_3(self):
        parts = [{"name": f"sda{n}", "path": f"/dev/sda{n}", "type": "part", "pkname": "sda", "pttype": "gpt",
                  "parttype": ESP_GUID, "partuuid": f"00000000-0000-4000-8000-{n:012d}", "partn": n}
                 for n in range(1, 18)]
        lsblk = json.dumps({"blockdevices": [{"name": "sda", "path": "/dev/sda", "type": "disk",
                                              "pttype": "gpt", "children": parts}]})
        runner = FakeRunner({}, mount_rc={p['path']: 32 for p in parts}, lsblk=lsblk)
        self.assertEqual(self.run_main(['x', '--probe', '[]'], runner), (3, ''))

    def test_cli_default_base_checks_owner_and_mode(self):
        base = os.path.join(self._tmp.name, 'base')
        runner = FakeRunner({})
        buffer = io.StringIO()
        os.mkdir(base, 0o777)
        with mock.patch.object(systems, 'MOUNT_BASE', base), redirect_stdout(buffer):
            # umask-widened pre-existing dir is narrowed to 0700
            with mock.patch.object(systems, 'EXPECTED_UID', os.getuid() + 1):  # someone else's directory
                self.assertEqual(systems.main(['x', '--probe', '[]'], runner=runner), 2)
            with mock.patch.object(systems, 'EXPECTED_UID', os.getuid()):
                self.assertEqual(systems.main(['x', '--probe', '[]'], runner=runner), 0)
        self.assertEqual(os.stat(base).st_mode & 0o777, 0o700)

    def test_cli_other_failure_exits_2(self):
        runner = FakeRunner({}, lsblk='not json')
        self.assertEqual(self.run_main(['x', '--probe', '[]'], runner), (2, ''))

    def test_source_conventions(self):
        text = (legacy.ROOT / 'linux/ro_installer_systems.py').read_text()
        self.assertTrue(text.startswith('#!/usr/bin/python3 -I\n'))


if __name__ == '__main__':
    unittest.main()
