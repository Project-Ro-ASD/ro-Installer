#!/usr/bin/env python3
"""ESP system detection worker tests; temp directory trees and a fake runner only."""
import io
import json
import os
from pathlib import Path
import tempfile
import unittest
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

    def test_entry_read_cap_64(self):
        with tempfile.TemporaryDirectory() as tmp:
            for n in range(70):
                touch(tmp, f'EFI/aa{n:03d}/x.txt')
            self.assertEqual(len(systems._entries(Path(tmp, 'EFI'))), 64)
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
    def __init__(self, trees, blkid=None, mount_rc=None, umount_rc=0):
        self.trees = trees
        self.blkid = blkid if blkid is not None else {}
        self.mount_rc = mount_rc or {}
        self.umount_rc = umount_rc
        self.calls = []
        self.mounted = None

    def __call__(self, argv):
        self.calls.append(tuple(argv))
        name = Path(argv[0]).name
        if name == 'lsblk':
            return 0, FIXTURE.read_text()
        if name == 'blkid':
            return self.blkid.get(argv[-1], (0, 'TYPE=vfat\nUUID=AAAA-0001\n'))
        if name == 'mount':
            device, target = argv[-2], argv[-1]
            rc = self.mount_rc.get(device, 0)
            if rc == 0:
                for rel in self.trees.get(device, []):
                    touch(target, rel)
            return rc, ''
        if name == 'umount':
            return self.umount_rc, ''
        raise AssertionError(argv)


class Probe(unittest.TestCase):
    def test_probe_reports_systems_and_unreadable(self):
        runner = FakeRunner({'/dev/sda1': ['EFI/Microsoft/Boot/bootmgfw.efi', 'EFI/ubuntu/shimx64.efi'],
                             '/dev/nvme0n1p1': ['EFI/fedora/shimx64.efi']},
                            mount_rc={'/dev/sdb1': 32})
        out = systems.probe(runner, set())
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
        out = systems.probe(runner, set())
        self.assertEqual(out['systems'], [])
        self.assertEqual(len(out['unreadable']), 3)
        mounts = [c for c in runner.calls if c[0].endswith('mount') and not c[0].endswith('umount')]
        self.assertTrue(mounts)
        for call in mounts:
            self.assertIn('ro', call[call.index('-o') + 1].split(','))
        self.assertFalse([c for c in runner.calls if c[0].endswith('umount')])

    def test_non_vfat_or_missing_uuid_unreadable(self):
        runner = FakeRunner({'/dev/sda1': ['EFI/ubuntu/shimx64.efi']},
                            blkid={'/dev/sda1': (0, 'TYPE=ntfs\nUUID=AAAA-0001\n'),
                                   '/dev/nvme0n1p1': (0, 'TYPE=vfat\n'),
                                   '/dev/sdb1': (2, '')})
        out = systems.probe(runner, set())
        self.assertEqual(out['systems'], [])
        self.assertEqual(len(out['unreadable']), 3)
        self.assertFalse([c for c in runner.calls if c[0].endswith('mount')])

    def test_umount_failure_exits_2(self):
        runner = FakeRunner({}, umount_rc=1)
        with self.assertRaises(SystemExit) as caught:
            systems.probe(runner, set())
        self.assertEqual(caught.exception.code, 2)

    def test_total_over_16_raises(self):
        runner = FakeRunner({'/dev/sda1': [f'EFI/a{n}/shimx64.efi' for n in range(10)],
                             '/dev/nvme0n1p1': [f'EFI/b{n}/shimx64.efi' for n in range(7)]})
        with self.assertRaises(ValueError):
            systems.probe(runner, set())

    def test_mount_dir_removed(self):
        runner = FakeRunner({'/dev/sda1': ['EFI/ubuntu/shimx64.efi']})
        systems.probe(runner, set())
        target = [c for c in runner.calls if c[0].endswith('/mount')][0][-1]
        self.assertFalse(os.path.exists(target))


class Cli(unittest.TestCase):
    def run_main(self, argv, runner):
        buffer = io.StringIO()
        with redirect_stdout(buffer):
            code = systems.main(argv, runner=runner)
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
        self.assertEqual((code, raw), (2, ''))

    def test_source_conventions(self):
        text = (legacy.ROOT / 'linux/ro_installer_systems.py').read_text()
        self.assertTrue(text.startswith('#!/usr/bin/python3 -I\n'))


if __name__ == '__main__':
    unittest.main()
