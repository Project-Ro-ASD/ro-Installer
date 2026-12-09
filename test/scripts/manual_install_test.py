"""Read-only manual checks (the v1 manual install tests are gone with the v1 path); no block-device IO."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest import mock
from manual_probe_test import worker


class ReadonlyChecks(unittest.TestCase):
    def test_btrfs_super_requires_single_nonseeding_device_and_matching_checksum(self):
        good=b'num_devices 1\nbytenr 65536\nflags 0x1\ncsum 0x1234 [match]\nmagic _BHRfS_M [match]\n'
        worker.require_single_btrfs(good)
        for bad in [good.replace(b'num_devices 1',b'num_devices 2'),good.replace(b'flags 0x1',b'flags 0x101'),
                    good.replace(b'[match]',b'[bad]'),good+b'num_devices 1\n',good.replace(b'65536',b'0')]:
            with self.assertRaises(ValueError):worker.require_single_btrfs(bad)
    def test_real_normal_file_btrfs_super_and_fat_readonly_check(self):
        with tempfile.TemporaryDirectory() as td:
            paths=[Path(td)/name for name in ('a.img','b.img','fat.img')]
            for p in paths:
                with p.open('wb') as stream:stream.truncate(256*1024*1024)
            subprocess.run(['mkfs.btrfs','-q','-f',str(paths[0])],capture_output=True,check=True,timeout=15)
            fd=os.open(paths[0],os.O_RDONLY)
            try:worker.require_single_btrfs(worker.run_probe('btrfs-super',fd,(fd,)))
            finally:os.close(fd)
            subprocess.run(['mkfs.btrfs','-q','-f','-d','raid1','-m','raid1',str(paths[0]),str(paths[1])],capture_output=True,check=True,timeout=15)
            fd=os.open(paths[0],os.O_RDONLY)
            try:
                with self.assertRaises(ValueError):worker.require_single_btrfs(worker.run_probe('btrfs-super',fd,(fd,)))
            finally:os.close(fd)
            subprocess.run(['mkfs.fat','-F32',str(paths[2])],capture_output=True,check=True,timeout=10)
            fd=os.open(paths[2],os.O_RDONLY)
            try:worker.run_probe('fat-check',fd,(fd,))
            finally:os.close(fd)
    def test_fat_clean_and_uuid_uniqueness_use_same_verified_readonly_descriptor(self):
        with tempfile.TemporaryDirectory() as td:
            path=Path(td)/'file';path.touch()
            binding={'mountPoint':'/boot/efi','formatOnInstall':False}
            raw=b'TYPE=vfat\nVERSION=FAT32\nUSAGE=filesystem\nUUID=1234-ABCD\n'
            for duplicates in [False,True]:
                calls=[]
                def probe(kind,fd,inherited,uuid=None):
                    calls.append((kind,fd))
                    if kind=='signature':return raw
                    if kind=='fat-check':return b''
                    self.assertEqual(uuid,'1234-ABCD')
                    return (str(path)+'\n'+('/dev/other\n' if duplicates else '')).encode()
                with mock.patch.object(worker,'partition_descriptor',return_value=(str(path),'8:1')),mock.patch.object(worker,'run_probe',side_effect=probe):
                    if duplicates:
                        with self.assertRaises(ValueError):worker.probe_filesystem({},binding,admission=True)
                    else:self.assertEqual(worker.probe_filesystem({},binding,admission=True),'vfat')
                self.assertEqual([kind for kind,fd in calls],['signature','fat-check','uuid'])
                self.assertEqual(len({fd for kind,fd in calls}),1)
                with self.assertRaises(OSError):os.fstat(calls[0][1])


if __name__=='__main__':unittest.main(verbosity=2)
