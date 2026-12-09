#!/usr/bin/env python3
"""Oracle for the Dart manual v2 executor tests: approvals ({snapshot, approval}) exactly as the helper
builds them (gpt executor_steps_v2 included) for the synthetic disks of manual_v2_executor_test.py."""
import json

from gpt_proof_v2_test import MIXED_OPS, REUSE_OPS, RawDisk, create, fixture_disk
from manual_v2_admission_test import ESP_KEEP
from manual_v2_executor_test import GROW_INTO_DELETED_OPS, MULTI_OPS, NEW_TABLE_OPS, Case, multi_disk

# Task 5 (mounting): separate /var and /tmp beside a Btrfs root; an XFS root (not mountable yet).
SEPARATE_OPS = [ESP_KEEP, create(164864, 1024, 'ext4', '/boot'), create(165888, 40960, 'btrfs', '/'),
                create(206848, 8192, 'ext4', '/var', mountOptions=['noatime', 'nofail']),
                create(215040, 2048, 'xfs', '/tmp', mountOptions=['nodev', 'nosuid']), create(217088, 2048, 'swap', 'swap')]
XFS_ROOT_OPS = [ESP_KEEP, create(164864, 1024, 'ext4', '/boot'), create(165888, 40960, 'xfs', '/')]
# Task 6: kept ext4 /srv and kept NTFS /win (read-only, nofail) beside a fresh Btrfs root and a swap.
KEPT_OPS = [ESP_KEEP, {'kind': 'keep', 'number': 2, 'fileSystem': 'ext4', 'mountPoint': '/srv', 'mountOptions': []},
            {'kind': 'keep', 'number': 3, 'fileSystem': 'ntfs', 'mountPoint': '/win', 'mountOptions': ['windows_names']},
            create(123393, 1024, 'ext4', '/boot'), create(124417, 40960, 'btrfs', '/'), create(165377, 4096, 'swap', 'swap')]
# Task 7: an ext4 root with a separate /home (no subvolumes anywhere); a mount below a read-only mount (final fixes
# G3: no longer below the kept NTFS, which the plan now refuses as below_kept, but below a new ext4 mounted ro).
EXT4_ROOT_OPS = [ESP_KEEP, create(164864, 1024, 'ext4', '/boot'), create(165888, 40960, 'ext4', '/', mountOptions=['noatime']),
                 create(206848, 8192, 'btrfs', '/home'), create(215040, 2048, 'swap', 'swap')]
BELOW_READ_ONLY_OPS = KEPT_OPS + [create(169473, 1024, 'ext4', '/data', mountOptions=['ro']), create(170497, 1024, 'ext4', '/data/linux')]
# Phase 2a / C: no separate /boot; /boot is a directory of the root file system (Btrfs `root` subvolume, ext4, XFS).
BTRFS_NO_BOOT_OPS = [ESP_KEEP, create(164864, 43008, 'btrfs', '/', mountOptions=['compress=zstd:1', 'noatime']),
                     create(207872, 2048, 'swap', 'swap')]
EXT4_NO_BOOT_OPS = [ESP_KEEP, create(164864, 43008, 'ext4', '/', mountOptions=['noatime'])]
XFS_NO_BOOT_OPS = [ESP_KEEP, create(164864, 43008, 'xfs', '/')]
# Phase 2a / E: an edited subvolume list on a new Btrfs root (renamed home, a compressed /srv/data, one unmounted,
# var_log with compression off).
SUBVOLUME_OPS = [ESP_KEEP, create(164864, 1024, 'ext4', '/boot'),
                 create(165888, 40960, 'btrfs', '/', mountOptions=['compress=zstd:1', 'noatime']), create(206848, 2048, 'swap', 'swap')]
SUBVOLUMES = [{'name': 'root', 'mountPoint': '/', 'compress': None}, {'name': 'users', 'mountPoint': '/home', 'compress': None},
              {'name': 'data', 'mountPoint': '/srv/data', 'compress': 'zstd'}, {'name': 'scratch', 'mountPoint': None, 'compress': 'lzo'},
              {'name': 'var_log', 'mountPoint': '/var/log', 'compress': 'none'}]

# Phase 2a / D: partitions kept unformatted (proven empty) as / (ext4) and /var (XFS) beside a new /boot and swap; a kept
# Btrfs root without a separate /boot.
KEPT_ROOT_OPS = [ESP_KEEP, {'kind': 'keep', 'number': 2, 'fileSystem': 'ext4', 'mountPoint': '/', 'mountOptions': ['noatime']},
                 {'kind': 'keep', 'number': 4, 'fileSystem': 'xfs', 'mountPoint': '/var', 'mountOptions': []},
                 create(123393, 2048, 'ext4', '/boot'), create(125441, 4096, 'swap', 'swap')]
KEPT_BTRFS_ROOT_OPS = [ESP_KEEP, {'kind': 'keep', 'number': 2, 'fileSystem': 'btrfs', 'mountPoint': '/', 'mountOptions': []}]
GIB = 1073741824
# Phase 2a / F: an encrypted Btrfs root (separate plain /boot) and an encrypted XFS /home beside a plain swap; and an
# encrypted ext4 /home alone (the root and /boot plain, /boot inside the root).
LUKS_OPS = [ESP_KEEP, create(164864, 1024, 'ext4', '/boot'), create(165888, 40960, 'btrfs', '/', encrypt=True),
            create(206848, 8192, 'xfs', '/home', encrypt=True), create(215040, 2048, 'swap', 'swap')]
LUKS_HOME_OPS = [ESP_KEEP, create(164864, 43008, 'btrfs', '/'), create(207872, 8192, 'ext4', '/home', encrypt=True)]


def reusing(case):
    """D2: the helper proved the kept ESP's EFI/fedora belongs to a system the plan erases."""
    case.reuses = True
    return case


def emptied(case, kept):
    """Phase 2a / D: the helper proved these kept /, /boot, /var partitions empty ({"<number>": free bytes})."""
    case.kept = kept
    return case


CASES = {'mixed': lambda: Case(fixture_disk(), MIXED_OPS), 'reuse': lambda: Case(fixture_disk(), REUSE_OPS),
         'multi': lambda: Case(multi_disk(), MULTI_OPS), 'growIntoDeleted': lambda: Case(multi_disk(), GROW_INTO_DELETED_OPS),
         'newTable': lambda: Case(fixture_disk(), NEW_TABLE_OPS, True), 'blank': lambda: Case(RawDisk(), NEW_TABLE_OPS, True),
         'mixed4k': lambda: Case(fixture_disk(4096), MIXED_OPS),
         'separate': lambda: Case(fixture_disk(), SEPARATE_OPS), 'xfsRoot': lambda: Case(fixture_disk(), XFS_ROOT_OPS),
         'kept': lambda: Case(multi_disk(), KEPT_OPS), 'ext4Root': lambda: Case(fixture_disk(), EXT4_ROOT_OPS),
         'belowReadOnly': lambda: Case(multi_disk(), BELOW_READ_ONLY_OPS),
         'reusesFedora': lambda: reusing(Case(fixture_disk(), MIXED_OPS)),
         'btrfsNoBoot': lambda: Case(fixture_disk(), BTRFS_NO_BOOT_OPS), 'ext4NoBoot': lambda: Case(fixture_disk(), EXT4_NO_BOOT_OPS),
         'xfsNoBoot': lambda: Case(fixture_disk(), XFS_NO_BOOT_OPS),
         'subvolumes': lambda: Case(fixture_disk(), SUBVOLUME_OPS, subvolumes=SUBVOLUMES),
         'keptRoot': lambda: emptied(Case(multi_disk(), KEPT_ROOT_OPS), {'2': 38 * GIB, '4': 19 * GIB}),
         'keptBtrfsRoot': lambda: emptied(Case(multi_disk(), KEPT_BTRFS_ROOT_OPS), {'2': 39 * GIB}),
         'luks': lambda: Case(fixture_disk(), LUKS_OPS), 'luksHome': lambda: Case(fixture_disk(), LUKS_HOME_OPS)}

if __name__ == '__main__':
    print(json.dumps({name: (lambda case: {'snapshot': case.snapshot, 'approval': case.approval()})(build())
                      for name, build in CASES.items()}))
