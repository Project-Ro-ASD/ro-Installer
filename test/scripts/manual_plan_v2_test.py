#!/usr/bin/env python3
"""Manual plan v2 (schemaVersion 2): pure canonicalisation and layout rules; no devices."""
import copy
import importlib.util
import json
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location('manual_v2_gpt', ROOT / 'linux/ro_installer_gpt.py')
gpt = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gpt)
FIXTURE = json.loads((ROOT / 'test/fixtures/manual_installation_plan_v2.json').read_text())
RESOLVED = json.loads((ROOT / 'test/fixtures/manual_installation_plan_v2_resolved.json').read_text())
GIB_MIB = 1024


def split(value):
    value = copy.deepcopy(value)
    return value.pop('snapshot'), value


def plan(value):
    snapshot, request = split(value)
    return gpt.manual_plan_v2(snapshot, request)


def code(value):
    try:
        plan(value)
    except gpt.ManualPlanError as error:
        return error.code
    return None


def op(value, kind=None, number=None, mount=None):
    """The fixture operation selected by kind/number/mount (first match)."""
    return next(o for o in value['operations'] if (kind is None or o['kind'] == kind)
                and (number is None or o.get('number') == number) and (mount is None or o.get('mountPoint') == mount))


def create(start, size, fs='ext4', mount=None, **extra):
    row = {'kind': 'create', 'startMiB': start, 'sizeMiB': size, 'fileSystem': fs, 'mountPoint': mount, 'label': None,
           'mountOptions': [], 'gptName': None, 'flags': [], 'reservedPercent': 5 if fs == 'ext4' else None}
    row.update(extra)
    return row


def with_sector(value, sector):
    """The same disk at another logical sector size (byte offsets unchanged)."""
    v = copy.deepcopy(value)
    s = v['snapshot']
    for p in s['partitions']:
        p['startSector'] = p['startSector'] * 512 // sector
        p['endSector'] = (p['endSector'] + 1) * 512 // sector - 1
    total = s['device']['size'] // sector
    reserved = (max(s['entryCount'] * s['entryBytes'], 16384) + sector - 1) // sector
    s.update(logicalSectorBytes=sector, firstUsableSector=1048576 // sector, lastUsableSector=total - reserved - 2,
             backupEntriesLba=total - reserved - 1)
    return v


def new_table(value, ops):
    v = copy.deepcopy(value)
    v['newTable'] = True
    v['operations'] = ops
    return v


def standard_creates(start=1):
    return [create(start, 600, 'vfat', '/boot/efi', flags=['esp'], reservedPercent=None),
            create(start + 600, 1024, 'ext4', '/boot'),
            create(start + 1624, 40 * GIB_MIB, 'btrfs', '/', reservedPercent=None)]


class ResolvedFixture(unittest.TestCase):
    def test_fixture_resolves_to_the_hand_computed_plan(self):
        self.assertEqual(plan(FIXTURE), RESOLVED)

    def test_request_canonicalisation_is_idempotent(self):
        _, request = split(FIXTURE)
        once = gpt.manual_request_v2(request)
        self.assertEqual(gpt.manual_request_v2(once), once)
        self.assertEqual([o.get('number', o.get('startMiB')) for o in once['operations']], [1, 3, 102929, 103953, 164864, 246784])

    def test_operation_order_in_the_request_does_not_matter(self):
        v = copy.deepcopy(FIXTURE)
        v['operations'].reverse()
        self.assertEqual(plan(v), RESOLVED)

    def test_4096_byte_sectors_place_the_same_bytes(self):
        resolved = plan(with_sector(FIXTURE, 4096))
        for small, big in zip(RESOLVED['partitions'], resolved['partitions']):
            self.assertEqual(small['startSector'] * 512, big['startSector'] * 4096)
            self.assertEqual((small['endSector'] + 1) * 512, (big['endSector'] + 1) * 4096)
            self.assertEqual(small['number'], big['number'])


class Canonicalisation(unittest.TestCase):
    def canonical(self, **fields):
        v = copy.deepcopy(FIXTURE)
        op(v, mount='/home').update(fields)
        return next(p for p in plan(v)['partitions'] if p['number'] == 7)

    def test_mount_paths_collapse_slashes_and_drop_the_trailing_one(self):
        self.assertEqual(self.canonical(mountPoint='//srv//data/')['mountPoint'], '/srv/data')
        self.assertEqual(self.canonical(mountPoint='/home/')['mountPoint'], '/home')
        self.assertIsNone(self.canonical(mountPoint='', mountOptions=[])['mountPoint'])

    def test_free_text_fields_normalise(self):
        row = self.canonical(label='', gptName='  Ro   home  ', flags=['hidden', 'boot', 'hidden'],
                             mountOptions=['nosuid', 'noatime', 'nosuid'])
        self.assertIsNone(row['label'])
        self.assertEqual(row['gptName'], 'Ro home')
        self.assertEqual(row['flags'], ['boot', 'hidden'])
        self.assertEqual(row['attributesHex'], '4000000000000004')
        self.assertEqual(row['mountOptions'], ['noatime', 'nosuid'])
        self.assertIsNone(self.canonical(gptName='   ')['gptName'])

    def test_vfat_labels_are_upper_case(self):
        v = copy.deepcopy(FIXTURE)
        v['operations'][0] = {'kind': 'format', 'number': 1, 'fileSystem': 'vfat', 'mountPoint': '/boot/efi', 'label': 'efi_1',
                              'mountOptions': ['umask=0077'], 'gptName': 'EFI', 'flags': ['esp'], 'reservedPercent': None}
        row = plan(v)['partitions'][0]
        self.assertEqual((row['operation'], row['label'], row['typeGuid']), ('format', 'EFI_1', gpt.ESP_TYPE))
        self.assertEqual(row['partitionGuid'], '22222222-2222-2222-2222-222222222222')

    def test_flags_map_to_type_and_attribute_bits(self):
        for flags, fs, mount, type_guid, attrs in (
                (['msftdata'], 'vfat', '/srv', gpt.BASIC_DATA_TYPE, '0000000000000000'),
                (['bios_grub'], 'none', None, gpt.BIOS_BOOT_TYPE, '0000000000000000'),
                (['boot'], 'ext4', '/data', gpt.LINUX_TYPE, '0000000000000004'),
                ([], 'swap', None, gpt.SWAP_TYPE, '0000000000000000')):
            v = copy.deepcopy(FIXTURE)
            v['operations'].append(create(260000, 64, fs, mount, flags=flags, reservedPercent=5 if fs == 'ext4' else None))
            row = next(p for p in plan(v)['partitions'] if p['startSector'] == 260000 * 2048)
            self.assertEqual((row['typeGuid'], row['attributesHex']), (type_guid, attrs), flags)


class Layout(unittest.TestCase):
    def test_new_table_wipes_everything_and_numbers_in_disk_order(self):
        for sector in (512, 4096):
            v = new_table(with_sector(FIXTURE, sector), list(reversed(standard_creates())))
            resolved = plan(v)
            reserved = 16384 // sector
            self.assertEqual((resolved['firstUsableSector'], resolved['lastUsableSector']),
                             (2 + reserved, v['snapshot']['device']['size'] // sector - reserved - 2))
            self.assertEqual([p['number'] for p in resolved['partitions']], [1, 2, 3])
            self.assertEqual([p['number'] for p in resolved['removed']], [1, 2, 3, 4])
            self.assertEqual(resolved['removed'][3], v['snapshot']['partitions'][3])

    def test_new_table_accepts_only_creates(self):
        for extra in ({'kind': 'delete', 'number': 3},
                      {'kind': 'keep', 'number': 1, 'fileSystem': 'vfat', 'mountPoint': '/data', 'mountOptions': []}):
            self.assertEqual(code(new_table(FIXTURE, standard_creates() + [extra])), 'new_table_ops')

    def test_deleted_slots_are_reused_lowest_first(self):
        v = copy.deepcopy(FIXTURE)
        v['operations'].append({'kind': 'delete', 'number': 2})
        resolved = plan(v)
        self.assertEqual([(p['mountPoint'], p['number']) for p in resolved['partitions'] if p['operation'] == 'create'],
                         [('/boot', 2), ('/', 5), ('/home', 6), ('swap', 7)])
        self.assertEqual(resolved['removed'], [v['snapshot']['partitions'][1]])

    def test_a_create_may_use_space_a_delete_frees_but_not_space_still_in_use(self):
        v = copy.deepcopy(FIXTURE)
        v['operations'].append(create(513, 16, 'none'))
        self.assertEqual(code(v), 'overlap')
        v['operations'].append({'kind': 'delete', 'number': 2})
        self.assertEqual(plan(v)['partitions'][1]['startSector'], 513 * 2048)

    def test_grow_only_into_free_or_freed_space(self):
        v = copy.deepcopy(FIXTURE)
        v['snapshot']['partitions'][3]['attributesHex'] = '0000000000000000'
        v['operations'] = [op(v, 'keep'), {'kind': 'resize', 'number': 3, 'sizeMiB': 163312, 'fileSystem': 'ntfs', 'mountPoint': None, 'mountOptions': []},
                           create(164864, 1024, 'ext4', '/boot'), create(165888, 40 * GIB_MIB, 'btrfs', '/', reservedPercent=None)]
        self.assertEqual(code(v), 'overlap')  # partition 4 follows directly
        v['operations'].append({'kind': 'delete', 'number': 4})
        self.assertEqual(plan(v)['partitions'][1]['endSector'], (529 + 163312) * 2048 - 1)
        v['operations'][1]['sizeMiB'] = 164336
        self.assertEqual(code(v), 'overlap')  # into the new /boot

    def test_several_partitions_shrink_in_one_plan_and_xfs_only_grows(self):
        v = copy.deepcopy(FIXTURE)
        v['snapshot']['partitions'][3].update(typeGuid=gpt.LINUX_TYPE, attributesHex='0000000000000000')
        v['operations'].append({'kind': 'resize', 'number': 4, 'sizeMiB': 512, 'fileSystem': 'ext4', 'mountPoint': '/data', 'mountOptions': []})
        resolved = plan(v)
        self.assertEqual([p['number'] for p in resolved['partitions'] if p['operation'] == 'resize'], [3, 4])
        v['operations'][-1]['fileSystem'] = 'xfs'
        self.assertEqual(code(v), 'resize_type')
        v['operations'][-1]['sizeMiB'] = 1024
        self.assertEqual(code(v), 'noop')
        v['operations'] = [o for o in v['operations'] if o.get('mountPoint') not in ('/home', 'swap')]
        v['operations'][-1]['sizeMiB'] = 4096
        row = next(p for p in plan(v)['partitions'] if p['number'] == 4)
        self.assertEqual((row['endSector'], row['oldEndSector']), (335544320 + 4096 * 2048 - 1, 337641471))

    def test_resize_keeps_an_unaligned_start(self):
        v = copy.deepcopy(FIXTURE)
        v['snapshot']['partitions'][2]['startSector'] = 1083400
        op(v, 'resize')['sizeMiB'] = 102399
        row = plan(v)['partitions'][1]
        self.assertEqual((row['startSector'], row['endSector']), (1083400, 1083400 + 102399 * 2048 - 1))


class Rejections(unittest.TestCase):
    def expect(self, expected, mutate, value=FIXTURE):
        v = copy.deepcopy(value)
        mutate(v)
        self.assertEqual(code(v), expected, json.dumps(v['operations'])[:400])

    def test_rejection_codes(self):
        cases = [
            ('shape', lambda v: v.update(schemaVersion=1)),
            ('shape', lambda v: v.update(mode='replace')),
            ('shape', lambda v: v.update(newTable=0)),
            ('shape', lambda v: v.update(extra=1)),
            ('shape', lambda v: v['operations'].append([])),
            ('shape', lambda v: op(v, mount='/').update(path='/dev/vda6')),
            ('shape', lambda v: op(v, mount='/').pop('label')),
            ('too_many_operations', lambda v: v['operations'].extend([{'kind': 'delete', 'number': 2}] * 65)),
            ('kind', lambda v: op(v, mount='/').update(kind='move')),
            ('kind', lambda v: op(v, mount='/').update(kind=['create'])),
            ('number', lambda v: op(v, 'keep').update(number=0)),
            ('number', lambda v: op(v, 'keep').update(number=True)),
            ('size', lambda v: op(v, mount='/').update(sizeMiB=0)),
            ('size', lambda v: op(v, mount='/').update(sizeMiB=1.5)),
            ('size', lambda v: op(v, mount='/').update(startMiB=-1)),
            ('file_system', lambda v: op(v, mount='/').update(fileSystem='ntfs')),
            ('file_system', lambda v: op(v, 'resize').update(fileSystem='vfat')),
            ('file_system', lambda v: op(v, 'keep').update(fileSystem='none')),
            ('mount_point', lambda v: op(v, mount='/home').update(mountPoint='home')),
            ('mount_point', lambda v: op(v, mount='/home').update(mountPoint='/home/../etc')),
            ('mount_point', lambda v: op(v, mount='/home').update(mountPoint='/home/a b')),
            ('mount_point', lambda v: op(v, mount='/home').update(mountPoint='/usr')),
            ('mount_point', lambda v: op(v, mount='/home').update(mountPoint='/boot/grub')),
            ('mount_point', lambda v: op(v, mount='/home').update(mountPoint='/boot/efi/x')),
            ('mount_point', lambda v: op(v, mount='/home').update(mountPoint='/proc/x')),
            ('mount_point', lambda v: op(v, mount='/home').update(mountPoint='/.hidden')),
            ('mount_point', lambda v: op(v, mount='/home').update(mountPoint='/a/b/c/d/e/f/g/h/i')),
            ('mount_point', lambda v: op(v, mount='/home').update(mountPoint='/höme')),
            ('mount_point', lambda v: op(v, mount='/home').update(mountPoint=7)),
            ('mount_fs', lambda v: op(v, mount='/boot').update(fileSystem='btrfs', reservedPercent=None)),
            ('mount_fs', lambda v: op(v, mount='/home').update(fileSystem='swap', label=None, mountOptions=[])),
            ('mount_fs', lambda v: op(v, mount='swap').update(fileSystem='ext4', reservedPercent=5)),
            ('mount_fs', lambda v: op(v, 'resize').update(mountPoint='/home')),
            ('mount_fs', lambda v: op(v, mount='/home').update(fileSystem='none', label=None, mountOptions=[])),
            ('label', lambda v: op(v, mount='/home').update(label='x' * 13)),
            ('label', lambda v: op(v, mount='/home').update(label='-home')),
            ('label', lambda v: op(v, mount='/home').update(label='ho me')),
            ('label', lambda v: op(v, mount='/boot').update(label='x' * 17)),
            ('label', lambda v: op(v, mount='/').update(label='x' * 65)),
            ('label', lambda v: op(v, mount='/').update(label=3)),
            ('gpt_name', lambda v: op(v, mount='/').update(gptName='x' * 37)),
            ('gpt_name', lambda v: op(v, mount='/').update(gptName='ro\troot')),
            ('gpt_name', lambda v: op(v, mount='/').update(gptName='kök')),
            ('flags', lambda v: op(v, mount='/').update(flags=['legacy_boot'])),
            ('flags', lambda v: op(v, mount='/').update(flags='esp')),
            ('flags', lambda v: op(v, mount='/').update(flags=['esp'])),
            ('flags', lambda v: op(v, mount='/').update(flags=['msftdata'])),
            ('flags', lambda v: op(v, mount='/home').update(flags=['esp', 'msftdata'])),
            ('flags', lambda v: op(v, mount='/home').update(flags=['bios_grub'])),
            ('reserved_percent', lambda v: op(v, mount='/boot').update(reservedPercent=51)),
            ('reserved_percent', lambda v: op(v, mount='/boot').update(reservedPercent=None)),
            ('reserved_percent', lambda v: op(v, mount='/').update(reservedPercent=5)),
            ('mount_options', lambda v: op(v, mount='/').update(mountOptions=['subvol=root'])),
            ('mount_options', lambda v: op(v, mount='/').update(mountOptions=['compress=zstd:16'])),
            ('mount_options', lambda v: op(v, mount='/').update(mountOptions=['compress=zstd', 'compress=lzo'])),
            ('mount_options', lambda v: op(v, mount='/').update(mountOptions=['compress=zstd', 'compress-force=lzo'])),
            ('mount_options', lambda v: op(v, mount='/').update(mountOptions=['noatime', 'relatime'])),
            ('mount_options', lambda v: op(v, mount='/').update(mountOptions=['ro'])),
            ('mount_options', lambda v: op(v, mount='/').update(mountOptions=['noexec'])),
            ('mount_options', lambda v: op(v, mount='/').update(mountOptions=['data=journal'])),
            ('mount_options', lambda v: op(v, mount='/').update(mountOptions=['commit=301'])),
            ('mount_options', lambda v: op(v, mount='/').update(mountOptions=[' noatime'])),
            ('mount_options', lambda v: op(v, mount='/').update(mountOptions='noatime')),
            ('mount_options', lambda v: op(v, mount='swap').update(mountOptions=['discard'])),
            ('mount_options', lambda v: op(v, 'resize').update(mountOptions=['noatime'])),
            ('mount_options', lambda v: op(v, mount='/boot').update(mountOptions=['noauto'])),
            ('mount_options', lambda v: op(v, mount='/home').update(mountOptions=['uid=65536'])),
            ('noop', lambda v: op(v, 'keep').update(mountPoint=None)),
            ('duplicate_slot', lambda v: v['operations'].append({'kind': 'delete', 'number': 3})),
            ('overlap', lambda v: v['operations'].append(create(102929, 1, 'none'))),
            ('unknown_slot', lambda v: v['operations'].append({'kind': 'delete', 'number': 9})),
            ('protected_slot', lambda v: v['operations'].append({'kind': 'delete', 'number': 4})),
            ('esp_type', lambda v: op(v, 'keep').update(number=2)),
            ('esp_type', lambda v: op(v, mount='/home').update(mountPoint='/boot/efi', fileSystem='vfat', label=None, mountOptions=[])),
            ('resize_type', lambda v: op(v, 'resize').update(number=2)),
            ('noop', lambda v: op(v, 'resize').update(sizeMiB=(335544320 - 1083392) // 2048)),
            ('outside_disk', lambda v: op(v, mount='swap').update(sizeMiB=262144)),
            ('outside_disk', lambda v: op(v, mount='/boot').update(startMiB=0)),
            ('below_minimum', lambda v: op(v, mount='/').update(sizeMiB=10239)),
            ('below_minimum', lambda v: op(v, mount='/boot').update(sizeMiB=511)),
            ('below_minimum', lambda v: op(v, mount='/home').update(sizeMiB=299)),
            ('below_minimum', lambda v: op(v, mount='swap').update(sizeMiB=31)),
            ('overlap', lambda v: op(v, mount='/').update(sizeMiB=70000)),
            ('overlap', lambda v: op(v, 'resize').update(sizeMiB=102401)),
            ('duplicate_mount', lambda v: op(v, mount='/home').update(mountPoint='/', mountOptions=[])),
            ('no_root', lambda v: op(v, mount='/').update(mountPoint='/srv')),
            ('no_esp', lambda v: op(v, 'keep').update(mountPoint='/srv')),
        ]
        for expected, mutate in cases:
            with self.subTest(expected=expected):
                self.expect(expected, mutate)

    def test_final_fixes_g3_g4_kept_mount_rules(self):
        """G3: nothing is mounted below a kept or resized partition (its mount point dir would be made in, or
        found non-empty on, the kept file system after the table writes); a kept / or /boot is not covered
        (kept_system, Dart). G4: a kept ESP-type partition only at /boot/efi; /efi is reserved."""
        second_esp = create(260000, 600, 'vfat', '/boot/efi', flags=['esp'], reservedPercent=None)
        cases = [
            ('below_kept', lambda v: (op(v, 'resize').update(mountPoint='/win'),
                                      v['operations'].append(create(260000, 1024, 'ext4', '/win/linux')))),
            ('below_kept', lambda v: (op(v, 'resize').update(mountPoint='/data'),
                                      op(v, mount='/home').update(mountPoint='/data/home'))),
            ('esp_mount', lambda v: (op(v, 'keep').update(mountPoint='/srv/efi'), v['operations'].append(second_esp))),
            ('esp_mount', lambda v: (op(v, 'keep').update(mountPoint='/win', fileSystem='vfat'), v['operations'].append(second_esp))),
            ('mount_point', lambda v: op(v, mount='/home').update(mountPoint='/efi', fileSystem='vfat', label=None, mountOptions=[])),
            ('mount_point', lambda v: op(v, mount='/home').update(mountPoint='/efi/x')),
        ]
        for expected, mutate in cases:
            with self.subTest(expected=expected):
                self.expect(expected, mutate)
        v = copy.deepcopy(FIXTURE)  # a prefix that is not a path below is fine; so is an ESP left alone
        op(v, 'resize').update(mountPoint='/win')
        op(v, mount='/home').update(mountPoint='/window')
        plan(v)
        v['operations'] = [o for o in v['operations'] if o['kind'] != 'keep'] + [second_esp]
        plan(v)
        self.assertIn('/efi', gpt.V2_RESERVED_PATHS)

    def test_no_separate_boot_is_accepted_for_every_root_file_system(self):
        """Phase 2a / C: /boot may live inside the root (Btrfs, ext4 or XFS). Fedora 44's signed GRUB has the xfs
        module built in, so the former boot_required rule (XFS root needs a separate /boot) is gone."""
        for fs in ('btrfs', 'ext4', 'xfs'):
            with self.subTest(fs=fs):
                v = copy.deepcopy(FIXTURE)
                op(v, mount='/').update(fileSystem=fs, label=None, mountOptions=[], reservedPercent=1 if fs == 'ext4' else None)
                op(v, mount='/boot').update(mountPoint='/data')
                result = plan(v)
                self.assertNotIn('/boot', [r['mountPoint'] for r in result['partitions']])
                self.assertEqual(next(r for r in result['partitions'] if r['mountPoint'] == '/')['fileSystem'], fs)

    def test_slot_exhaustion(self):
        v = copy.deepcopy(FIXTURE)
        v['snapshot']['entryCount'] = 8
        v['operations'].append(create(260000, 64, 'none'))
        self.assertEqual(code(v), 'slots')

    def test_inventory_limit(self):
        # Task 2 raised the final-entry cap from 32 to gpt.V2_MAX_PARTITIONS (64). The fixture
        # keeps 2 untouched entries; 62 affected rows make 64 entries, one more is 'slots'.
        self.assertEqual(gpt.V2_MAX_PARTITIONS, 64)
        v = copy.deepcopy(FIXTURE)
        v['operations'] += [create(255000 + n * 64, 64, 'none') for n in range(57)]
        self.assertEqual(code(v), 'slots')
        v['operations'].pop()
        self.assertEqual(len(plan(v)['partitions']) + 2, 64)

    def test_snapshot_errors_have_their_own_code(self):
        self.expect('snapshot', lambda v: v['snapshot'].update(schemaVersion=2))

    def test_errors_are_value_errors_for_existing_callers(self):
        self.assertTrue(issubclass(gpt.ManualPlanError, ValueError))

    def test_swap_may_repeat_and_vfat_floor_follows_sector_size(self):
        v = copy.deepcopy(FIXTURE)
        v['operations'].append(create(260000, 64, 'swap', 'swap', reservedPercent=None))
        self.assertEqual(sum(p['mountPoint'] == 'swap' for p in plan(v)['partitions']), 2)
        v['operations'].append(create(261000, 64, 'vfat', '/srv', reservedPercent=None))
        plan(v)
        self.assertEqual(code(with_sector(v, 4096)), 'below_minimum')


class Encrypt(unittest.TestCase):
    """Phase 2a / F: `encrypt` (optional on create/format) = LUKS2 under a new, mounted Btrfs/ext4/XFS; never /boot."""
    def mutated(self, mutate):
        value = copy.deepcopy(FIXTURE); mutate(value); return value

    def test_only_true_travels_and_only_on_its_row(self):
        value = self.mutated(lambda v: (op(v, mount='/').update(encrypt=True), op(v, mount='/home').update(encrypt=False)))
        result = plan(value)
        self.assertEqual([r['mountPoint'] for r in result['partitions'] if r.get('encrypt')], ['/'])
        self.assertEqual([r for r in result['partitions'] if 'encrypt' in r and r['encrypt'] is not True], [])
        request = gpt.manual_request_v2(split(value)[1])
        self.assertEqual([o['mountPoint'] for o in request['operations'] if 'encrypt' in o], ['/'])
        self.assertEqual(gpt.request_from_plan_v2(result), request)  # the proof spec rebuild sees the flag
        self.assertNotIn('encrypt', json.dumps(plan(FIXTURE)))  # plans without it: byte-identical

    def test_rejections(self):
        cases = [
            ('encrypt', lambda v: op(v, mount='/home').update(encrypt=1)),
            ('encrypt', lambda v: op(v, mount='/home').update(encrypt=None)),
            ('encrypt', lambda v: op(v, mount='swap').update(encrypt=True)),
            ('encrypt', lambda v: op(v, mount='/boot').update(encrypt=True)),
            ('encrypt', lambda v: v['operations'].append(create(260000, 64, 'ext4', None, encrypt=True))),
            ('shape', lambda v: op(v, kind='keep').update(encrypt=True)),
            ('shape', lambda v: op(v, kind='resize').update(encrypt=False)),
            ('encrypt_boot', lambda v: (op(v, mount='/').update(encrypt=True), op(v, mount='/boot').update(mountPoint='/data'))),
        ]
        for expected, mutate in cases:
            with self.subTest(expected=expected):
                self.assertEqual(code(self.mutated(mutate)), expected)

    def test_encrypted_home_without_boot_is_fine(self):
        value = self.mutated(lambda v: (op(v, mount='/home').update(encrypt=True), op(v, mount='/boot').update(mountPoint='/data')))
        self.assertIsNone(code(value))


def subvolume(name, mount=None, compress=None):
    return {'name': name, 'mountPoint': mount, 'compress': compress}


SUBVOLUMES = [subvolume('var_log', '/var/log'), subvolume('root', '/'), subvolume('data', '/srv/data/', 'zstd'),
              subvolume('scratch', None, 'lzo')]


class Subvolumes(unittest.TestCase):
    """Phase 2a / E: an optional request-level `subvolumes` list for a new Btrfs root."""

    def with_list(self, value=None):
        v = copy.deepcopy(FIXTURE)
        v['subvolumes'] = copy.deepcopy(SUBVOLUMES if value is None else value)
        return v

    def test_absent_list_keeps_the_resolved_plan_byte_identical(self):
        self.assertEqual(plan(FIXTURE), RESOLVED)
        self.assertNotIn('subvolumes', plan(FIXTURE))
        self.assertNotIn('subvolumes', gpt.manual_request_v2(split(FIXTURE)[1]))

    def test_list_is_canonical_root_first_then_by_name(self):
        expected = [subvolume('root', '/'), subvolume('data', '/srv/data', 'zstd'), subvolume('scratch', None, 'lzo'),
                    subvolume('var_log', '/var/log')]
        v = self.with_list()
        self.assertEqual(gpt.manual_request_v2(split(v)[1])['subvolumes'], expected)
        resolved = plan(v)
        self.assertEqual(resolved['subvolumes'], expected)
        self.assertEqual({k: x for k, x in resolved.items() if k != 'subvolumes'}, RESOLVED)
        again = self.with_list(expected)
        self.assertEqual(plan(again), resolved)
        self.assertEqual(gpt.request_from_plan_v2(resolved)['subvolumes'], expected)
        self.assertEqual(gpt.manual_plan_v2(split(v)[0], gpt.request_from_plan_v2(resolved)), resolved)

    def test_every_allowed_compression_and_an_empty_mount_point(self):
        for compress in [None, 'zstd', 'lzo', 'zlib', 'none']:
            with self.subTest(compress=compress):
                v = self.with_list([subvolume('root', '/', compress), subvolume('x', '', compress)])
                self.assertEqual(plan(v)['subvolumes'], [subvolume('root', '/', compress), subvolume('x', None, compress)])

    def test_format_of_an_existing_slot_is_a_new_root(self):
        v = self.with_list()
        v['operations'] = [o for o in v['operations'] if o.get('mountPoint') not in ('/', '/boot') and o.get('number') != 3]
        v['operations'].append({'kind': 'format', 'number': 3, 'fileSystem': 'btrfs', 'mountPoint': '/', 'label': None,
                                'mountOptions': [], 'gptName': None, 'flags': [], 'reservedPercent': None})
        self.assertEqual(len(plan(v)['subvolumes']), 4)

    def test_rejections(self):
        long_name = 'a' * 33
        cases = [
            ('subvolumes', lambda v: v.update(subvolumes=None)),
            ('subvolumes', lambda v: v.update(subvolumes='root')),
            ('subvolumes', lambda v: v.update(subvolumes=[])),
            ('subvolumes', lambda v: v.update(subvolumes=[subvolume('root', '/')] + [subvolume('s%d' % n) for n in range(16)])),
            ('subvolumes', lambda v: v['subvolumes'].append(['x'])),
            ('subvolumes', lambda v: v['subvolumes'][0].update(extra=1)),
            ('subvolumes', lambda v: v['subvolumes'][0].pop('compress')),
            *[('subvolumes', lambda v, n=n: v['subvolumes'][2].update(name=n))
              for n in ('', '.', '..', '.hidden', '-x', 'a b', 'a/b', 'ü', long_name, 5, None, 'x\n')],
            *[('subvolumes', lambda v, c=c: v['subvolumes'][2].update(compress=c))
              for c in ('', 'zstd:0', 'zstd:1', 'zstd:3', 'zstd:15', 'zstd:16', 'zstd:01', 'zlib:3', 'lzo:1', 'no', 'None',
                        'off', 'ZSTD', 'zstd ', 5, True)],
            # G/E review E3: the handoff carries names only, so a standard name lives only at its standard mount point.
            *[('subvolumes', lambda v, name=name, m=m: v['subvolumes'].append(subvolume(name, m)))
              for name, m in (('home', '/srv/home'), ('home', None), ('var_cache', '/var/cache2'), ('var_cache', None),
                              ('var_tmp', '/tmp'), ('var_tmp', '/var/tmp/x'))],
            ('subvolumes', lambda v: v['subvolumes'][0].update(mountPoint='/var/logs')),
            ('subvolumes', lambda v: v['subvolumes'][0].update(mountPoint=None)),
            *[('subvolumes', lambda v, m=m: v['subvolumes'][2].update(mountPoint=m))
              for m in ('swap', 'srv', '/usr', '/usr/x', '/boot', '/boot/efi', '/', '/srv/../etc', '/.x', 5, False)],
            ('subvolumes', lambda v: v['subvolumes'].pop(1)),
            ('subvolumes', lambda v: v['subvolumes'][1].update(mountPoint='/root')),
            ('subvolumes', lambda v: v['subvolumes'][1].update(mountPoint=None)),
            ('subvolumes', lambda v: v['subvolumes'][1].update(name='rootfs')),
            ('subvolumes', lambda v: v['subvolumes'].append(subvolume('data', '/srv/other'))),
            ('subvolumes', lambda v: v['subvolumes'].append(subvolume('other', '/srv//data'))),
            ('subvolume_mount', lambda v: v['subvolumes'][2].update(mountPoint='/home')),
            ('subvolume_mount', lambda v: v['subvolumes'][2].update(mountPoint='/home/data')),
            ('subvolumes_root', lambda v: op(v, mount='/').update(fileSystem='xfs', label=None, mountOptions=[])),
            ('subvolumes_root', lambda v: op(v, mount='/').update(fileSystem='ext4', label=None, mountOptions=[], reservedPercent=5)),
        ]
        for expected, mutate in cases:
            v = self.with_list()
            mutate(v)
            with self.subTest(expected=expected, subvolumes=v.get('subvolumes')):
                self.assertEqual(code(v), expected)
        # the request alone already refuses the shape errors, never the plan-level ones
        v = self.with_list(); v['subvolumes'][2]['mountPoint'] = '/home'
        gpt.manual_request_v2(split(v)[1])

    def test_a_kept_root_cannot_carry_a_list(self):
        v = self.with_list()
        v['operations'] = [o for o in v['operations'] if o.get('mountPoint') not in ('/', '/boot') and o.get('number') != 3]
        v['operations'].append({'kind': 'keep', 'number': 3, 'fileSystem': 'btrfs', 'mountPoint': '/', 'mountOptions': []})
        self.assertEqual(code(v), 'subvolumes_root')
        del v['subvolumes']
        self.assertIsNone(code(v))

    def test_request_shape_errors_come_before_the_snapshot(self):
        v = self.with_list(); v['subvolumes'] = 1; v['snapshot'] = {}
        self.assertEqual(code(v), 'subvolumes')


if __name__ == '__main__':
    unittest.main()
