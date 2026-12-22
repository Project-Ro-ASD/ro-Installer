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
        self.assertEqual(self.classify('efi/FEDORA/SHIMx64.efi')[0]['label'], 'Ro-ASD / Fedora')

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
            ('Ro-ASD / Fedora', '/EFI/fedora/shimx64.efi'),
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


UBUNTU_FS = '6c1f2a3b-4d5e-4f60-8a7b-9c0d1e2f3a4b'
BOOT_FS = '0a1b2c3d-1111-4222-8333-944455566677'
PART = 'ab12cd34-5678-4abc-9def-0123456789ab'
# Exact stub texts written by the distros' grub-install (EFI/<dir>/grub.cfg).
UBUNTU_STUB = (f"search.fs_uuid {UBUNTU_FS} root hd0,gpt2 \n"
               "set prefix=($root)'/boot/grub'\n"
               "configfile $prefix/grub.cfg\n")  # Ubuntu 24.04 / Debian 12
FEDORA_STUB = (f"search --no-floppy --root-dev-only --fs-uuid --set=dev {UBUNTU_FS}\n"
               "set prefix=($dev)/grub2\n"
               "\n"
               "export $prefix\n"
               "configfile $prefix/grub.cfg\n")  # Fedora 41 / RHEL
OPENSUSE_STUB = ('set btrfs_relative_path="yes"\n'
                 f"search --fs-uuid --set=root {UBUNTU_FS}\n"
                 "set prefix=(${root})/boot/grub2\n"
                 'source "${prefix}/grub.cfg"\n')  # openSUSE Tumbleweed


def write_stub(root, directory, text, name='grub.cfg'):
    path = Path(root, 'EFI', directory, name)
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(text.encode() if isinstance(text, str) else text)
    return path


class StubTarget(unittest.TestCase):
    def target(self, text, directory='ubuntu', name='grub.cfg'):
        with tempfile.TemporaryDirectory() as tmp:
            write_stub(tmp, directory, text, name)
            return systems.stub_target(Path(tmp), directory)

    def test_the_folder_a_stub_reads_its_menu_from(self):
        ours = 'search --no-floppy --root-dev-only --fs-uuid --set=dev %s\nset prefix=($dev)%s\nexport $prefix\nconfigfile $prefix/grub.cfg\n'
        is_boot = lambda text: systems.stub_prefix_is(text, '/grub2')
        self.assertTrue(is_boot(ours % (UBUNTU_FS, '/grub2')))
        for text in (ours % (UBUNTU_FS, '/other/grub2'), ours % (UBUNTU_FS, '/boot/grub2'), ours % (UBUNTU_FS, '/grub2/../x'), UBUNTU_STUB,
                     (ours % (UBUNTU_FS, '/grub2')).replace('$prefix/grub.cfg', '$prefix/b/grub.cfg'),
                     (ours % (UBUNTU_FS, '/grub2')).replace('$prefix/grub.cfg', '($dev)/x/grub.cfg'),
                     (ours % (UBUNTU_FS, '/grub2')).replace('export $prefix', 'set prefix=($dev)/x'),
                     (ours % (UBUNTU_FS, '/grub2')).replace('set prefix', 'set prefix=($dev)/x\nset prefix'),
                     'search --fs-uuid --set=root %s\nconfigfile ($root)/grub2/grub.cfg\n' % UBUNTU_FS, 'boot\n', '',
                     'search --fs-uuid --set=d %s\nset e=($d)/x\nset prefix=($e)/grub2\n' % UBUNTU_FS,
                     # Two targets: parse_stub itself proves nothing.
                     (ours % (UBUNTU_FS, '/grub2')) + 'search --fs-uuid --set=x 1234-ABCD\n'):
            with self.subTest(text=text):
                self.assertFalse(is_boot(text))

    def test_ubuntu_stub(self):
        self.assertEqual(self.target(UBUNTU_STUB), ('fs', UBUNTU_FS))

    def test_real_distro_stubs(self):
        self.assertEqual(self.target(UBUNTU_STUB), ('fs', UBUNTU_FS))
        self.assertEqual(self.target(FEDORA_STUB, directory='fedora'), ('fs', UBUNTU_FS))
        self.assertEqual(self.target(OPENSUSE_STUB, directory='opensuse'), ('fs', UBUNTU_FS))
        self.assertEqual(self.target(UBUNTU_STUB.replace('root hd0,gpt2', 'root hd0,gpt2 hd1,gpt3')),
                         ('fs', UBUNTU_FS))
        self.assertEqual(self.target(f'search.fs_uuid {UBUNTU_FS} -r\n'), None)
        self.assertEqual(self.target(FEDORA_STUB.replace('--root-dev-only', '-r')), ('fs', UBUNTU_FS))

    def test_bad_hint_is_none(self):
        for hint in ('hd0,gpt2/x', '(hd0,gpt2)', '$x', '--set=y'):
            with self.subTest(hint=hint):
                self.assertIsNone(self.target(UBUNTU_STUB.replace('hd0,gpt2', hint)))

    def test_device_must_come_from_search_variable(self):
        # GRUB would load from the ESP's own root here, not the searched file system.
        self.assertIsNone(self.target(f'search --fs-uuid --set=dev {UBUNTU_FS}\n'
                                      'configfile ($root)/grub.cfg\n'))
        self.assertIsNone(self.target(f'search --fs-uuid --set=dev {UBUNTU_FS}\n'
                                      "set prefix=($root)'/boot/grub'\nconfigfile $prefix/grub.cfg\n"))
        self.assertIsNone(self.target(f'search.fs_uuid {UBUNTU_FS} dev\nconfigfile $root/grub.cfg\n'))
        self.assertIsNone(self.target(f'search --fs-uuid {UBUNTU_FS}\nconfigfile ($root)/grub.cfg\n'))
        self.assertIsNone(self.target(f'configfile ($root)/grub.cfg\nsearch.fs_uuid {UBUNTU_FS} root\n'))
        self.assertIsNone(self.target(f'search.fs_uuid {UBUNTU_FS} root\nset other=$x/y\n'
                                      'configfile $other/grub.cfg\n'))
        self.assertIsNone(self.target(FEDORA_STUB.replace('configfile $prefix', 'configfile $other')))
        # Defaults: search.fs_uuid without a variable and search --set both set root.
        self.assertEqual(self.target(f'search.fs_uuid {UBUNTU_FS}\nconfigfile ($root)/grub.cfg\n'),
                         ('fs', UBUNTU_FS))
        self.assertEqual(self.target(f'search --fs-uuid --set {UBUNTU_FS}\nconfigfile ($root)/grub.cfg\n'),
                         ('fs', UBUNTU_FS))

    def test_fedora_style_search_with_hints_and_case(self):
        text = ('search --no-floppy --fs-uuid --set=dev --hint-efi=hd0,gpt2 %s\n'
                'set prefix=($dev)/grub2\nexport $prefix\nconfigfile $prefix/grub.cfg\n' % UBUNTU_FS.upper())
        self.assertEqual(self.target(text, name='GRUB.CFG'), ('fs', UBUNTU_FS))

    def test_opensuse_style_source(self):
        text = ('set btrfs_relative_path="yes"\nsearch --fs-uuid --set=root %s\n'
                'set prefix=(${root})/boot/grub2\nsource "${prefix}/grub.cfg"\n' % UBUNTU_FS)
        self.assertEqual(self.target(text), ('fs', UBUNTU_FS))

    def test_part_uuid_forms(self):
        self.assertEqual(self.target('search --part-uuid --set=root %s\nconfigfile ($root)/boot/grub/grub.cfg\n'
                                     % PART.upper()), ('part', PART))
        self.assertEqual(self.target('search.part_uuid %s root\nconfigfile $root/grub.cfg\n' % PART),
                         ('part', PART))

    def test_same_target_twice_is_one_target(self):
        self.assertEqual(self.target(UBUNTU_STUB + 'search.fs_uuid %s root\n' % UBUNTU_FS), ('fs', UBUNTU_FS))

    def test_two_targets_is_none(self):
        self.assertIsNone(self.target(UBUNTU_STUB + 'search.fs_uuid %s root\n' % BOOT_FS))
        self.assertIsNone(self.target(UBUNTU_STUB + 'search.part_uuid %s root\n' % PART))

    def test_embedded_config_no_grub_cfg_is_none(self):
        with tempfile.TemporaryDirectory() as tmp:
            touch(tmp, 'EFI/arch/grubx64.efi')
            self.assertIsNone(systems.stub_target(Path(tmp), 'arch'))
            self.assertIsNone(systems.stub_target(Path(tmp), 'missing'))
            self.assertIsNone(systems.stub_target(Path(tmp, 'nothing'), 'arch'))

    def test_no_search_is_none(self):
        self.assertIsNone(self.target("set prefix=($root)/boot/grub\nconfigfile $prefix/grub.cfg\n"))

    def test_configfile_of_another_file_is_none(self):
        self.assertIsNone(self.target(UBUNTU_STUB + 'configfile (hd0,gpt5)/boot/grub/grub.cfg\n'))
        self.assertIsNone(self.target(f'search.fs_uuid {UBUNTU_FS} root\nconfigfile /EFI/x/grub.cfg\n'))
        self.assertIsNone(self.target(f'search.fs_uuid {UBUNTU_FS} root\nset root=(hd0,gpt5)\n'
                                      'configfile $prefix/grub.cfg\n'))

    def test_literal_device_through_variable_is_none(self):
        for extra in ('set root=hd0,gpt5\n', 'set prefix=/boot/grub\n',
                      'set dev=hd0\nconfigfile ($dev)/grub.cfg\n'):
            with self.subTest(extra=extra):
                self.assertIsNone(self.target(UBUNTU_STUB + extra))
        self.assertEqual(self.target('set timeout=5\n' + UBUNTU_STUB), ('fs', UBUNTU_FS))

    def test_unparseable_is_none(self):
        for text in (UBUNTU_STUB + 'menuentry x {\n}\n',
                     UBUNTU_STUB + 'if true; then echo; fi\n',
                     'search --label --set=root ubuntu\nconfigfile $prefix/grub.cfg\n',
                     'search --file --set=root /vmlinuz\n',
                     'search.fs_uuid\n',
                     'search.fs_uuid bad/uuid root\n',
                     'search --fs-uuid --set=root a b\n',
                     "search.fs_uuid 'unterminated\n",
                     b'search.fs_uuid \xff\xfe root\n',
                     UBUNTU_STUB + 'x\0\n'):
            with self.subTest(text=text):
                self.assertIsNone(self.target(text))

    def test_comments_and_blank_lines_ok(self):
        self.assertEqual(self.target('# stub\n\n' + UBUNTU_STUB), ('fs', UBUNTU_FS))

    def test_size_limit(self):
        padded = UBUNTU_STUB + '#' * (4096 - len(UBUNTU_STUB) - 1) + '\n'
        self.assertEqual(len(padded), 4096)
        self.assertEqual(self.target(padded), ('fs', UBUNTU_FS))
        self.assertIsNone(self.target(padded + '\n'))

    def test_symlink_grub_cfg_is_none(self):
        with tempfile.TemporaryDirectory() as tmp:
            real = write_stub(tmp, 'other', UBUNTU_STUB)
            Path(tmp, 'EFI/ubuntu').mkdir()
            os.symlink(real, Path(tmp, 'EFI/ubuntu/grub.cfg'))
            self.assertIsNone(systems.stub_target(Path(tmp), 'ubuntu'))

    def test_symlink_dir_or_efi_is_none(self):
        with tempfile.TemporaryDirectory() as tmp, tempfile.TemporaryDirectory() as other:
            write_stub(other, 'ubuntu', UBUNTU_STUB)
            Path(tmp, 'EFI').mkdir()
            os.symlink(Path(other, 'EFI/ubuntu'), Path(tmp, 'EFI/ubuntu'))
            self.assertIsNone(systems.stub_target(Path(tmp), 'ubuntu'))
        with tempfile.TemporaryDirectory() as tmp, tempfile.TemporaryDirectory() as other:
            write_stub(other, 'ubuntu', UBUNTU_STUB)
            os.symlink(Path(other, 'EFI'), Path(tmp, 'EFI'))
            self.assertIsNone(systems.stub_target(Path(tmp), 'ubuntu'))

    def test_non_regular_grub_cfg_is_none(self):
        with tempfile.TemporaryDirectory() as tmp:
            Path(tmp, 'EFI/ubuntu/grub.cfg').mkdir(parents=True)
            self.assertIsNone(systems.stub_target(Path(tmp), 'ubuntu'))
        with tempfile.TemporaryDirectory() as tmp:
            Path(tmp, 'EFI/ubuntu').mkdir(parents=True)
            os.mkfifo(Path(tmp, 'EFI/ubuntu/grub.cfg'))
            self.assertIsNone(systems.stub_target(Path(tmp), 'ubuntu'))

    def test_case_insensitive_efi_and_dir(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp, 'efi', 'Ubuntu', 'grub.cfg')
            path.parent.mkdir(parents=True)
            path.write_text(UBUNTU_STUB)
            self.assertEqual(systems.stub_target(Path(tmp), 'ubuntu'), ('fs', UBUNTU_FS))

    def test_unsafe_directory_name_is_none(self):
        with tempfile.TemporaryDirectory() as tmp:
            write_stub(tmp, 'ubuntu', UBUNTU_STUB)
            for bad in ('../EFI/ubuntu', 'a/b', '', '.', '..'):
                self.assertIsNone(systems.stub_target(Path(tmp), bad))

    def test_read_error_is_none(self):
        with tempfile.TemporaryDirectory() as tmp:
            write_stub(tmp, 'ubuntu', UBUNTU_STUB)
            with mock.patch.object(systems.os, 'read', side_effect=OSError(5, 'EIO')):
                self.assertIsNone(systems.stub_target(Path(tmp), 'ubuntu'))

    def test_never_writes(self):
        with tempfile.TemporaryDirectory() as tmp:
            write_stub(tmp, 'ubuntu', UBUNTU_STUB)
            before = {p: p.stat().st_mtime_ns for p in Path(tmp).rglob('*')}
            real_open = os.open
            flags_seen = []

            def spy(path, flags, *args, **kwargs):
                flags_seen.append(flags)
                return real_open(path, flags, *args, **kwargs)
            with mock.patch.object(systems.os, 'open', side_effect=spy):
                systems.stub_target(Path(tmp), 'ubuntu')
            self.assertEqual(before, {p: p.stat().st_mtime_ns for p in Path(tmp).rglob('*')})
            self.assertGreaterEqual(len(flags_seen), 3)
            for flags in flags_seen:
                self.assertEqual(flags & (os.O_WRONLY | os.O_RDWR | os.O_CREAT | os.O_TRUNC), 0)
            for flags in flags_seen[1:]:
                self.assertTrue(flags & os.O_NOFOLLOW)


def system(directory, kind='linux'):
    return {'kind': kind, 'label': directory, 'loaderPath': '/EFI/%s/shimx64.efi' % directory}


class Leftovers(unittest.TestCase):
    REPLACED = {'fsUuid': UBUNTU_FS, 'partitionGuid': PART}

    def classify(self, found, stubs, linked_boot=None, replaced_is_windows=False, other_windows=False,
                 replaced=None):
        return systems.classify_leftovers(found, stubs, replaced or self.REPLACED, linked_boot,
                                          replaced_is_windows, other_windows)

    def test_ubuntu_stub_to_replaced_is_delete(self):
        rows = self.classify([system('ubuntu'), system('Microsoft', 'windows')],
                             {'ubuntu': ('fs', UBUNTU_FS), 'Microsoft': None})
        self.assertEqual(rows, [{'directory': 'Microsoft', 'kind': 'windows', 'action': 'keep'},
                                {'directory': 'ubuntu', 'kind': 'linux', 'action': 'delete'}])

    def test_part_uuid_match_and_case_is_delete(self):
        rows = self.classify([system('ubuntu')], {'ubuntu': ('part', PART.upper())})
        self.assertEqual(rows[0]['action'], 'delete')
        rows = self.classify([system('ubuntu')], {'ubuntu': ('fs', UBUNTU_FS.upper())})
        self.assertEqual(rows[0]['action'], 'delete')

    def test_kind_must_match(self):
        self.assertEqual(self.classify([system('ubuntu')], {'ubuntu': ('part', UBUNTU_FS)})[0]['action'], 'keep')
        self.assertEqual(self.classify([system('ubuntu')], {'ubuntu': ('fs', PART)})[0]['action'], 'keep')

    def test_stub_to_linked_boot_is_hide(self):
        # Review Focus 4: the replaced partition is Ubuntu's root; its stub points at a /boot that stays.
        rows = self.classify([system('ubuntu')], {'ubuntu': ('fs', BOOT_FS)}, linked_boot=BOOT_FS)
        self.assertEqual(rows, [{'directory': 'ubuntu', 'kind': 'linux', 'action': 'hide'}])
        rows = self.classify([system('ubuntu')], {'ubuntu': ('fs', BOOT_FS.upper())}, linked_boot=BOOT_FS)
        self.assertEqual(rows[0]['action'], 'hide')

    def test_stub_elsewhere_or_missing_is_keep(self):
        self.assertEqual(self.classify([system('ubuntu')], {'ubuntu': ('fs', BOOT_FS)})[0]['action'], 'keep')
        self.assertEqual(self.classify([system('arch')], {'arch': None})[0]['action'], 'keep')
        self.assertEqual(self.classify([system('arch')], {})[0]['action'], 'keep')

    def test_replaced_without_fs_uuid_never_matches_none(self):
        replaced = {'fsUuid': None, 'partitionGuid': PART}
        rows = self.classify([system('ubuntu')], {'ubuntu': None}, replaced=replaced)
        self.assertEqual(rows[0]['action'], 'keep')
        rows = self.classify([system('ubuntu')], {'ubuntu': ('part', PART)}, replaced=replaced)
        self.assertEqual(rows[0]['action'], 'delete')

    def test_microsoft_with_replaced_windows_is_hide_never_delete(self):
        found = [system('Microsoft', 'windows')]
        rows = self.classify(found, {'Microsoft': None}, replaced_is_windows=True)
        self.assertEqual(rows, [{'directory': 'Microsoft', 'kind': 'windows', 'action': 'hide'}])
        rows = self.classify(found, {'Microsoft': ('fs', UBUNTU_FS)}, replaced_is_windows=True)
        self.assertEqual(rows[0]['action'], 'hide')
        rows = self.classify(found, {'Microsoft': None}, replaced_is_windows=True, other_windows=True)
        self.assertEqual(rows[0]['action'], 'keep')
        rows = self.classify(found, {'Microsoft': None}, replaced_is_windows=False)
        self.assertEqual(rows[0]['action'], 'keep')

    def test_protected_dirs_never_delete(self):
        for directory in ('Microsoft', 'MICROSOFT', 'Boot', 'BOOT', 'fedora', 'Fedora'):
            with self.subTest(directory=directory):
                rows = self.classify([system(directory)], {directory: ('fs', UBUNTU_FS)})
                self.assertNotEqual(rows[0]['action'], 'delete')

    def test_sorted_deterministic_one_row_per_directory(self):
        found = [system('zorin'), system('arch'), system('ubuntu'), system('ubuntu')]
        stubs = {'ubuntu': ('fs', UBUNTU_FS), 'zorin': ('fs', BOOT_FS)}
        rows = self.classify(found, stubs, linked_boot=BOOT_FS)
        self.assertEqual(rows, [{'directory': 'arch', 'kind': 'linux', 'action': 'keep'},
                                {'directory': 'ubuntu', 'kind': 'linux', 'action': 'delete'},
                                {'directory': 'zorin', 'kind': 'linux', 'action': 'hide'}])
        self.assertEqual(rows, self.classify(list(reversed(found)), stubs, linked_boot=BOOT_FS))

    def test_end_to_end_from_esp_tree(self):
        with tempfile.TemporaryDirectory() as tmp:
            touch(tmp, 'EFI/Microsoft/Boot/bootmgfw.efi')
            touch(tmp, 'EFI/ubuntu/shimx64.efi')
            write_stub(tmp, 'ubuntu', UBUNTU_STUB)
            touch(tmp, 'EFI/arch/grubx64.efi')
            found = systems.classify_esp_tree(Path(tmp))
            stubs = {systems.system_directory(s): systems.stub_target(Path(tmp), systems.system_directory(s))
                     for s in found}
            rows = self.classify(found, stubs)
        self.assertEqual(rows, [{'directory': 'Microsoft', 'kind': 'windows', 'action': 'keep'},
                                {'directory': 'arch', 'kind': 'linux', 'action': 'keep'},
                                {'directory': 'ubuntu', 'kind': 'linux', 'action': 'delete'}])

    def test_malformed_system_rejected(self):
        for bad in ({'kind': 'linux', 'loaderPath': 'EFI/ubuntu/x.efi'},
                    {'kind': 'linux', 'loaderPath': '/EFI/../x.efi'},
                    {'kind': 'other', 'loaderPath': '/EFI/ubuntu/x.efi'},
                    {'kind': 'linux'}, 'ubuntu'):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                self.classify([bad], {})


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
