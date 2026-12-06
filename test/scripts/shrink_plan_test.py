#!/usr/bin/env python3
"""Shrink-one-partition plan (NTFS, ext4, Btrfs): tail layout, floors, rounding, resume, 4Kn, slots and
preservation; synthetic GPT bytes only."""
import copy
import json
import struct
import unittest
import unittest.mock
import zlib
import installer_helper_test as legacy
from gpt_probe_test import Image, gpt

MIB = 1048576
GIB = 1024 * MIB
RECOVERY = 'de94bba4-06d1-4d40-a16a-bfd50179d6ac'
NTFS = 'ebd0a0a2-b9e5-4433-87c0-68b6b72699c7'
FINGERPRINT = 'f' * 64
NEED = gpt.BOOT_BYTES + gpt.MIN_ROOT_BYTES


def fixture():
    """Windows-like disk: ESP #1 (bit 63, 512 MiB), NTFS #2 (81407 MiB), data #7 (10 GiB)."""
    return json.loads((legacy.ROOT/'test/fixtures/gpt_disk_snapshot_v1.json').read_text())


def part(s, number):
    return next(p for p in s['partitions'] if p['number'] == number)


def size_of(s, number):
    p = part(s, number)
    return (p['endSector'] - p['startSector'] + 1) * s['logicalSectorBytes']


def rounded(target, sector, cluster):
    """Volume bytes ntfsresize produces for target T."""
    return ((target - sector) // cluster) * cluster + sector


def facts(s, number, *, minimum=5 * GIB, cluster=4096, volume=None, state='clean'):
    sector = s['logicalSectorBytes']; size = size_of(s, number)
    return {'deviceBytes': size, 'volumeBytes': rounded(size, sector, cluster) if volume is None else volume,
            'clusterBytes': cluster, 'minimumBytes': minimum, 'state': state, 'inspectionFingerprint': FINGERPRINT}


def no_esp(s):
    s['partitions'] = [p for p in s['partitions'] if p['number'] != 1]
    return s


def plan_for(s, number=2, ro=50 * GIB, *, floor=25 * GIB, esp=None, ok=True, **kw):
    if esp is None and any(p['typeGuid'] == gpt.ESP_TYPE for p in s['partitions']):
        esp = {'number': 1}
    return gpt.shrink_plan(s, number, ro, facts(s, number, **kw), floor, esp, ok)


class ShrinkPlanTests(unittest.TestCase):
    def check_roles(self, plan, s, tail_start, tail_end):
        align = MIB // s['logicalSectorBytes']
        for role in [r for r in gpt.ROLES if plan[r]['source'] == 'create']:
            b = plan[role]
            self.assertEqual(b['startSector'] % align, 0)
            self.assertEqual((b['endSector'] + 1) % align, 0)
            self.assertGreaterEqual(b['startSector'], tail_start)
            self.assertLessEqual(b['endSector'], tail_end)
            self.assertEqual(b['formatOnInstall'], True)

    def test_tail_layout_order_alignment(self):
        s = fixture(); p = part(s, 2)
        plan = plan_for(s)
        retained = 81407 * MIB - 50 * GIB
        new_end = p['startSector'] + retained // 512 - 1
        self.assertEqual(plan['mode'], 'shrink')
        self.assertEqual(plan['shrunk'], {'number': 2, 'partitionGuid': p['partitionGuid'], 'startSector': 1050624,
            'oldEndSector': 167772159, 'newEndSector': new_end, 'targetBytes': retained, 'resume': False,
            'roBytes': 50 * GIB, 'inspectionFingerprint': FINGERPRINT, 'fileSystem': 'ntfs'})
        self.assertEqual(plan['esp']['source'], 'existing'); self.assertEqual(plan['esp']['number'], 1)
        boot, root = plan['boot'], plan['root']
        self.assertEqual(boot['startSector'], new_end + 1)
        self.assertEqual((boot['endSector'] - boot['startSector'] + 1) * 512, gpt.BOOT_BYTES)
        self.assertEqual(root['startSector'], boot['endSector'] + 1)
        self.assertEqual(root['endSector'], 167772159)  # the whole freed tail, nothing past N's old end
        self.assertEqual((boot['typeGuid'], root['typeGuid']), (gpt.LINUX_TYPE, gpt.LINUX_TYPE))
        self.assertEqual((boot['fileSystem'], root['fileSystem']), ('ext4', 'btrfs'))
        self.assertEqual((boot['number'], root['number']), (3, 4))
        self.assertEqual(gpt.shrink_slots(plan), [2, 3, 4])
        self.check_roles(plan, s, new_end + 1, 167772159)
        self.assertEqual(plan['tableFingerprint'], s['tableFingerprint'])
        self.assertEqual(plan['layoutVersion'], gpt.LAYOUT_VERSION)
        self.assertEqual(set(plan), {'schemaVersion', 'layoutVersion', 'mode', 'device', 'tableFingerprint',
                                     'fileSystem', 'diskSwap', 'subvolumes', 'esp', 'boot', 'root', 'shrunk'})
        # Unaligned ro_bytes: retained is aligned down, so Ro-ASD gets slightly more, never less.
        plan = plan_for(fixture(), ro=50 * GIB + 4096)
        self.assertEqual(plan['shrunk']['targetBytes'], retained - MIB)
        self.assertEqual(plan['shrunk']['roBytes'], 50 * GIB + 4096)
        # N's start off the grid: the tail starts at the next aligned sector; old end off the grid: tail ends inward.
        s = fixture(); p = part(s, 2); p['startSector'] = 1050625; p['endSector'] = 167772158
        plan = plan_for(s)
        new_end = plan['shrunk']['newEndSector']
        self.assertEqual((new_end - 1050625 + 1) * 512, plan['shrunk']['targetBytes'])
        self.assertEqual(plan['shrunk']['targetBytes'] % MIB, 0)
        self.assertEqual(plan['boot']['startSector'], (new_end + 1 + 2047) // 2048 * 2048)
        self.assertEqual(plan['root']['endSector'], 167772160 - 2048 - 1)
        self.check_roles(plan, s, new_end + 1, 167772158)

    def test_new_esp_when_none(self):
        s = no_esp(fixture())
        plan = plan_for(s)
        new_end = plan['shrunk']['newEndSector']
        esp, boot, root = plan['esp'], plan['boot'], plan['root']
        self.assertEqual(esp['source'], 'create'); self.assertEqual(esp['formatOnInstall'], True)
        self.assertEqual(esp['startSector'], new_end + 1)
        self.assertEqual((esp['endSector'] - esp['startSector'] + 1) * 512, gpt.ESP_BYTES)
        self.assertEqual(boot['startSector'], esp['endSector'] + 1)
        self.assertEqual(root['startSector'], boot['endSector'] + 1)
        self.assertEqual(root['endSector'], 167772159)
        self.assertEqual((esp['number'], boot['number'], root['number']), (1, 3, 4))
        self.assertEqual(gpt.shrink_slots(plan), [2, 1, 3, 4])
        self.check_roles(plan, s, new_end + 1, 167772159)

    def test_windows_esp_100mib_bit63_reused(self):
        s = fixture(); esp = part(s, 1)
        esp['endSector'] = 2048 + 100 * MIB // 512 - 1
        self.assertEqual(esp['attributesHex'], '8000000000000000')
        plan = plan_for(s)
        self.assertEqual(plan['esp'], {'source': 'existing', 'number': 1, 'startSector': 2048,
            'endSector': esp['endSector'], 'typeGuid': gpt.ESP_TYPE, 'fileSystem': 'fat32',
            'mountPoint': '/boot/efi', 'formatOnInstall': False,
            'partitionGuid': esp['partitionGuid'], 'attributesHex': '8000000000000000'})
        self.assertEqual(gpt.shrink_slots(plan), [2, 3, 4])
        with self.assertRaisesRegex(ValueError, '^Insufficient ESP space$'):
            plan_for(s, ok=False)
        with self.assertRaisesRegex(ValueError, '^ESP not on this disk$'):
            plan_for(fixture(), esp={'number': 9})
        with self.assertRaisesRegex(ValueError, '^ESP not on this disk$'):
            plan_for(no_esp(fixture()), esp={'number': 1})
        with self.assertRaisesRegex(ValueError, '^Ambiguous ESP$'):  # an ESP exists but none was named
            gpt.shrink_plan(fixture(), 2, 50 * GIB, facts(fixture(), 2), 25 * GIB, None, True)
        s = fixture(); part(s, 7)['typeGuid'] = gpt.ESP_TYPE
        for choice in ({'number': 1}, {'number': 7}, None):
            with self.assertRaisesRegex(ValueError, '^Ambiguous ESP$'):
                gpt.shrink_plan(s, 2, 50 * GIB, facts(s, 2), 25 * GIB, choice, True)
        for choice in ({}, {'number': True}, {'number': 1, 'x': 0}, [1], 1):
            with self.assertRaises(ValueError):
                plan_for(fixture(), esp=choice)
        for verdict in (None, 1, 'yes'):
            with self.assertRaises(ValueError):
                plan_for(fixture(), ok=verdict)

    def test_keep_floor_refused(self):
        s = fixture(); size = size_of(s, 2)
        floor = 30 * GIB
        plan = plan_for(s, ro=size - floor, floor=floor)  # exactly the floor stays
        self.assertEqual(plan['shrunk']['targetBytes'], floor)
        for ro in (size - floor + 1, size - floor + MIB, size, size + MIB):
            with self.assertRaisesRegex(ValueError, '^Below keep floor$'):
                plan_for(s, ro=ro, floor=floor)
        # The volume ntfsresize produces may not fall below the measured minimum either.
        with self.assertRaisesRegex(ValueError, '^Below keep floor$'):
            plan_for(s, ro=size - floor, floor=floor, minimum=floor)
        for bad in (None, True, -1, floor + 1, 4 * GIB):  # not an int, not MiB aligned, below the minimum
            with self.assertRaises(ValueError):
                plan_for(s, floor=bad)
        for ro in (0, -MIB, True, None, '1'):
            with self.assertRaises(ValueError):
                plan_for(s, ro=ro)

    def test_ro_floor_refused(self):
        s = fixture()
        plan = plan_for(s, ro=NEED, floor=5 * GIB + MIB)
        self.assertEqual((plan['root']['endSector'] - plan['root']['startSector'] + 1) * 512, gpt.MIN_ROOT_BYTES)
        with self.assertRaisesRegex(ValueError, '^Range too small$'):
            plan_for(s, ro=NEED - MIB, floor=5 * GIB + MIB)
        s = no_esp(fixture())
        plan = plan_for(s, ro=NEED + gpt.ESP_BYTES, floor=5 * GIB + MIB)
        self.assertEqual(plan['esp']['source'], 'create')
        with self.assertRaisesRegex(ValueError, '^Range too small$'):
            plan_for(s, ro=NEED + gpt.ESP_BYTES - MIB, floor=5 * GIB + MIB)
        # N's old end off the grid: the inward-aligned tail loses its last partial MiB.
        self.assertEqual(plan_for(fixture(), ro=NEED - 512, floor=5 * GIB + MIB)['shrunk']['targetBytes'], 81407 * MIB - NEED)
        s = fixture(); part(s, 2)['endSector'] -= 1
        with self.assertRaisesRegex(ValueError, '^Range too small$'):
            plan_for(s, ro=NEED - 512, floor=5 * GIB + MIB)

    def test_recovery_after_n_untouched(self):
        s = fixture()
        recovery = {'number': 4, 'startSector': 167772160, 'endSector': 167772160 + 500 * MIB // 512 - 1,
                    'typeGuid': RECOVERY, 'partitionGuid': '55555555-5555-5555-5555-555555555555',
                    'attributesHex': '8000000000000001'}
        s['partitions'].insert(2, recovery)
        plan = plan_for(s)
        self.assertEqual(plan['root']['endSector'], part(s, 2)['endSector'])  # ends at N's old end
        self.assertEqual(plan['shrunk']['oldEndSector'], 167772159)
        self.assertEqual((plan['boot']['number'], plan['root']['number']), (3, 5))
        slots = gpt.shrink_slots(plan)
        self.assertNotIn(4, slots)
        for role in gpt.ROLES:
            self.assertTrue(plan[role]['endSector'] < recovery['startSector'] or plan[role]['startSector'] > recovery['endSector'])
        s = fixture(); s['partitions'].insert(2, dict(recovery, startSector=167772159 + 1))
        part(s, 2)['endSector'] = 167772158  # WinRE right after an unaligned end
        plan = plan_for(s)
        self.assertLess(plan['root']['endSector'], 167772159)
        # Shrinking WinRE itself or any non-data partition is refused.
        with self.assertRaisesRegex(ValueError, '^Unsupported file system$'):
            plan_for(s, number=4)
        with self.assertRaisesRegex(ValueError, '^Unsupported file system$'):
            plan_for(fixture(), number=1)
        s = fixture(); part(s, 2)['attributesHex'] = '0000000000000001'
        with self.assertRaisesRegex(ValueError, '^Unsupported file system$'):
            plan_for(s)
        with self.assertRaisesRegex(ValueError, '^Unsupported file system$'):
            gpt.shrink_plan(fixture(), 2, 50 * GIB, None, 25 * GIB, {'number': 1}, True)
        for number in (3, 128):
            with self.assertRaisesRegex(ValueError, '^Shrunk partition missing$'):
                gpt.shrink_plan(fixture(), number, 50 * GIB, facts(fixture(), 2), 25 * GIB, {'number': 1}, True)
        for number in (0, 129, True, '2'):
            with self.assertRaises(ValueError):
                gpt.shrink_plan(fixture(), number, 50 * GIB, facts(fixture(), 2), 25 * GIB, {'number': 1}, True)

    def test_resume_uses_volume_size(self):
        s = fixture(); p = part(s, 2)
        target = 30 * GIB
        volume = rounded(target, 512, 4096)  # what our earlier resize left behind
        self.assertLess(volume, target)
        for ro in (1, 50 * GIB, 10**12):  # ignored
            plan = plan_for(s, ro=ro, volume=volume, state='resumable', floor=29 * GIB)
            self.assertEqual(plan['shrunk']['targetBytes'], target)
            self.assertEqual(plan['shrunk']['resume'], True)
            self.assertEqual(plan['shrunk']['roBytes'], ro)
            self.assertEqual(plan['shrunk']['newEndSector'], p['startSector'] + target // 512 - 1)
            self.assertEqual(plan['boot']['startSector'], plan['shrunk']['newEndSector'] + 1)
            self.assertEqual(plan['root']['endSector'], 167772159)
        # The GPT never cuts into the file system: T = ceil_MiB(volume) must round back to exactly volume.
        for bad in (volume + 4096, volume - 4096, target, target - 512):
            with self.assertRaises(ValueError):
                plan_for(s, volume=bad, state='resumable')
        # A full-size volume is never resumable; a smaller one is never clean.
        with self.assertRaises(ValueError):
            plan_for(s, state='resumable')
        with self.assertRaises(ValueError):
            plan_for(s, volume=volume, state='clean')
        with self.assertRaises(ValueError):
            plan_for(s, volume=volume, state='dirty')
        # The resumed tail still needs Ro-ASD's floor.
        size = size_of(s, 2)
        with self.assertRaisesRegex(ValueError, '^Range too small$'):
            plan_for(s, volume=rounded(size - NEED + MIB, 512, 4096), state='resumable', floor=5 * GIB + MIB)

    def test_4kn_64k_cluster(self):
        s = Image(sector=4096).snapshot(); sector = 4096; cluster = 65536
        p = part(s, 2); size = size_of(s, 2)
        plan = plan_for(s, ro=45 * GIB + 123 * 4096, cluster=cluster, minimum=20 * GIB, floor=30 * GIB)
        shrunk = plan['shrunk']; target = shrunk['targetBytes']
        self.assertEqual(target, (size - 45 * GIB - 123 * 4096) // MIB * MIB)
        partition = (shrunk['newEndSector'] - p['startSector'] + 1) * sector
        self.assertEqual(partition, target)
        self.assertLessEqual(rounded(target, sector, cluster), partition)  # Review Focus 4
        self.assertGreaterEqual(rounded(target, sector, cluster), 20 * GIB)
        self.assertEqual(plan['boot']['startSector'], shrunk['newEndSector'] + 1)
        self.assertEqual((plan['boot']['endSector'] - plan['boot']['startSector'] + 1) * sector, gpt.BOOT_BYTES)
        self.assertEqual(plan['root']['endSector'], p['endSector'])
        self.check_roles(plan, s, shrunk['newEndSector'] + 1, p['endSector'])
        volume = rounded(35 * GIB, sector, cluster)
        self.assertEqual(35 * GIB - volume, cluster - sector)
        resumed = plan_for(s, volume=volume, state='resumable', cluster=cluster, minimum=20 * GIB, floor=30 * GIB)
        self.assertEqual(resumed['shrunk']['targetBytes'], 35 * GIB)
        with self.assertRaises(ValueError):  # a volume no ntfsresize target can produce
            plan_for(s, volume=volume + cluster - MIB + MIB // 2, state='resumable', cluster=cluster, minimum=20 * GIB)
        with self.assertRaises(ValueError):  # cluster smaller than a sector
            plan_for(s, cluster=512)

    def test_no_slot(self):
        s = fixture(); s['entryCount'] = 3; part(s, 7)['number'] = 3
        with self.assertRaisesRegex(ValueError, '^No unused GPT slot$'):
            plan_for(s)
        s['entryCount'] = 4  # one free slot: boot and root need two
        with self.assertRaisesRegex(ValueError, '^No unused GPT slot$'):
            plan_for(s)
        s['entryCount'] = 5
        self.assertEqual(gpt.shrink_slots(plan_for(s)), [2, 4, 5])
        s = no_esp(fixture()); s['entryCount'] = 4; part(s, 7)['number'] = 3  # 1 and 4 free, three needed
        with self.assertRaisesRegex(ValueError, '^No unused GPT slot$'):
            plan_for(s)

    def after(self, source, plan):
        """The table the install writes: N ends earlier, roles created in their slots, everything else byte-equal."""
        s = copy.deepcopy(source)
        part(s, plan['shrunk']['number'])['endSector'] = plan['shrunk']['newEndSector']
        guids = iter(('55555555-5555-5555-5555-555555555555', '66666666-6666-6666-6666-666666666666',
                      '77777777-7777-7777-7777-777777777777'))
        for role in gpt.ROLES:
            b = plan[role]
            if b['source'] == 'create':
                s['partitions'].append({'number': b['number'], 'startSector': b['startSector'],
                    'endSector': b['endSector'], 'typeGuid': b['typeGuid'],
                    'partitionGuid': next(guids), 'attributesHex': '0000000000000000'})
        s['partitions'].sort(key=lambda p: p['startSector'])
        return s

    def proof(self, data, slots, shrunk, name='PRIVATE_PARTITION_NAME', rename=None):
        image = Image(data=data, name=name)
        if rename is not None:  # a different name on one entry only
            s = image.data; offset = (rename - 1) * s['entryBytes']
            for lba in (s['primaryEntriesLba'], s['backupEntriesLba']):
                raw = bytearray(image.blocks[lba * 512]); raw[offset + 56:offset + 128] = bytes(72)
                label = 'RENAMED'.encode('utf-16-le'); raw[offset + 56:offset + 56 + len(label)] = label
                image.blocks[lba * 512] = bytes(raw)
            crc = zlib.crc32(image.blocks[s['primaryEntriesLba'] * 512][:s['entryCount'] * s['entryBytes']])
            image.header_change(13, crc); image.header_change(13, crc, backup=True)
        return gpt.verified_snapshot(image.read, data['device'], 512, slots, shrunk=shrunk)['preservationFingerprint']

    def test_preservation_masks_only_n_end_and_new_slots(self):
        for source in (fixture(), no_esp(fixture())):
            plan = plan_for(source)
            slots = gpt.shrink_slots(plan); n = plan['shrunk']['number']
            self.assertEqual(slots[0], n); self.assertLessEqual(len(slots), 4)
            before = self.proof(source, slots, n)
            after = self.after(source, plan)
            self.assertEqual(self.proof(after, slots, n), before)
            for field, value in (('startSector', part(after, n)['startSector'] + 2048),
                                 ('typeGuid', '88888888-8888-8888-8888-888888888888'),
                                 ('partitionGuid', '99999999-9999-9999-9999-999999999999'),
                                 ('attributesHex', '8000000000000000')):
                changed = copy.deepcopy(after); part(changed, n)[field] = value
                self.assertNotEqual(self.proof(changed, slots, n), before, field)
            self.assertNotEqual(self.proof(after, slots, n, rename=n), before)  # N's name counts
            self.assertEqual(self.proof(after, slots, n, rename=slots[1]), before)  # a new slot's name does not
            others = [p['number'] for p in after['partitions'] if p['number'] not in slots]
            self.assertTrue(others)
            for number in others:
                for field, value in (('attributesHex', '0000000000000004'),
                                     ('partitionGuid', '88888888-8888-8888-8888-888888888888'),
                                     ('endSector', part(after, number)['endSector'] - 1)):
                    changed = copy.deepcopy(after); part(changed, number)[field] = value
                    self.assertNotEqual(self.proof(changed, slots, n), before, (number, field))
                self.assertNotEqual(self.proof(after, slots, n, rename=number), before)
            extra = copy.deepcopy(after)  # a partition in any slot outside the plan
            free = next(k for k in range(1, 129) if k not in {p['number'] for p in after['partitions']})
            extra['partitions'].append({'number': free, 'startSector': 100 * GIB // 512, 'endSector': 101 * GIB // 512 - 1,
                'typeGuid': NTFS, 'partitionGuid': 'aaaaaaaa-0000-0000-0000-000000000001', 'attributesHex': '0000000000000000'})
            extra['partitions'].sort(key=lambda p: p['startSector'])
            self.assertNotEqual(self.proof(extra, slots, n), before)
            self.assertNotEqual(self.proof(after, slots, n, name='OTHER_PRIVATE_NAME'), before)
            # The shrink proof is its own domain: never equal to a whole-entry mask of the same slots.
            if len(slots) <= len(gpt.ROLES):
                self.assertNotEqual(self.proof(source, slots, None), before)
        image = Image()
        for slots, shrunk in (([2, 3, 4, 5], None), ([2, 3], 4), ([2, 3], True), ([2, 3, 4, 5, 6], 2)):
            with self.assertRaises(ValueError):
                gpt.read_snapshot(image.read, image.data['device'], 512, slots, shrunk=shrunk)
        with self.assertRaises(ValueError):
            gpt.read_snapshot(image.read, image.data['device'], 512, None, shrunk=2)


class ShrinkIntentTests(unittest.TestCase):
    def expected(self):return fixture()['device']

    def test_round_trip_and_strict_shape(self):
        for source in (fixture(), no_esp(fixture())):
            plan = plan_for(source)
            self.assertEqual(gpt.shrink_intent_choices(copy.deepcopy(plan), self.expected()),
                             {'number': 2, 'roBytes': 50 * GIB, 'partitionGuid': part(source, 2)['partitionGuid'],
                              'inspectionFingerprint': FINGERPRINT})
        base = plan_for(fixture())
        def bad(change):
            value = copy.deepcopy(base); change(value)
            with self.assertRaises(ValueError):gpt.shrink_intent_choices(value, self.expected())
        bad(lambda v: v.update(mode='replace'))
        bad(lambda v: v.pop('shrunk'))
        bad(lambda v: v.update(extra=1))
        bad(lambda v: v['shrunk'].update(extra=1))
        bad(lambda v: v['shrunk'].pop('resume'))
        bad(lambda v: v['shrunk'].update(resume=1))
        bad(lambda v: v['shrunk'].update(number=True))
        bad(lambda v: v['shrunk'].update(roBytes=0))
        bad(lambda v: v['shrunk'].update(targetBytes=v['shrunk']['targetBytes'] + 1))
        bad(lambda v: v['shrunk'].update(newEndSector=v['shrunk']['oldEndSector']))
        bad(lambda v: v['shrunk'].update(partitionGuid='nope'))
        bad(lambda v: v['shrunk'].update(inspectionFingerprint='A' * 64))
        bad(lambda v: v['root'].update(number=2))  # N keeps NTFS, never a role
        bad(lambda v: v['boot'].update(source='existing'))
        bad(lambda v: v['root'].update(formatOnInstall=False))
        bad(lambda v: v['esp'].update(formatOnInstall=True))
        bad(lambda v: v['esp'].update(attributesHex='x'))
        bad(lambda v: v.update(layoutVersion=1))
        bad(lambda v: v.update(diskSwap=True))
        bad(lambda v: v['device'].update(diskSequence=12))
        bad(lambda v: v.update(tableFingerprint='A' * 64))
        with self.assertRaises(ValueError):gpt.shrink_intent_choices([], self.expected())
        created = plan_for(no_esp(fixture()))
        value = copy.deepcopy(created); value['esp']['formatOnInstall'] = False
        with self.assertRaises(ValueError):gpt.shrink_intent_choices(value, self.expected())

    def test_slots_strict(self):
        plan = plan_for(fixture())
        for change in (lambda v: v.update(mode='replace'), lambda v: v.pop('shrunk'),
                       lambda v: v['shrunk'].update(number=True), lambda v: v['boot'].update(number=2)):
            value = copy.deepcopy(plan); change(value)
            with self.assertRaises(ValueError):gpt.shrink_slots(value)


def linux_facts(s, number, fs, *, unit, minimum=5 * GIB, volume=None, state='clean'):
    """ext4 (unit = one block group) or Btrfs (unit = sectorsize) facts as the Linux worker reports them."""
    size = size_of(s, number)
    return {'fileSystem': fs, 'deviceBytes': size, 'volumeBytes': size if volume is None else volume,
            'clusterBytes': unit, 'minimumBytes': minimum, 'state': state, 'inspectionFingerprint': FINGERPRINT}


def linux_disk(type_guid=gpt.LINUX_TYPE, sector=512):
    s = fixture() if sector == 512 else Image(sector=4096).snapshot()
    part(s, 2)['typeGuid'] = type_guid
    return s


def linux_plan(s, fs, *, ro=50 * GIB, floor=25 * GIB, number=2, **kw):
    esp = {'number': 1} if any(p['typeGuid'] == gpt.ESP_TYPE for p in s['partitions']) else None
    return gpt.shrink_plan(s, number, ro, linux_facts(s, number, fs, **kw), floor, esp, True)


class LinuxShrinkPlanTests(unittest.TestCase):
    GROUP = 128 * MIB  # 32768 blocks per group x 4 KiB

    def test_fs_volume_bytes_rules(self):
        self.assertEqual(gpt.fs_volume_bytes('ntfs', 30 * GIB, 512, 4096), rounded(30 * GIB, 512, 4096))
        self.assertEqual(gpt.fs_volume_bytes('ext4', 30 * GIB + 100 * MIB, 512, self.GROUP), 30 * GIB)
        self.assertEqual(gpt.fs_volume_bytes('ext4', 30 * GIB + 7 * MIB, 512, 8 * MIB), 30 * GIB)
        self.assertEqual(gpt.fs_volume_bytes('btrfs', 30 * GIB + MIB, 4096, 65536), 30 * GIB + MIB)
        with self.assertRaisesRegex(ValueError, '^Unsupported file system$'):
            gpt.fs_volume_bytes('xfs', 30 * GIB, 512, 4096)

    def test_ext4_4k_block_group_rounding(self):
        s = linux_disk(); p = part(s, 2)
        ro = 50 * GIB + 100 * MIB  # retained = 81407 - 51300 MiB = 30107 MiB, not a whole group
        plan = linux_plan(s, 'ext4', unit=self.GROUP, ro=ro)
        shrunk = plan['shrunk']; target = shrunk['targetBytes']
        self.assertEqual(shrunk['fileSystem'], 'ext4')
        self.assertEqual(target, 30107 * MIB)
        self.assertEqual((shrunk['newEndSector'] - p['startSector'] + 1) * 512, target)
        produced = gpt.fs_volume_bytes('ext4', target, 512, self.GROUP)
        self.assertEqual(produced, 235 * self.GROUP)  # 30107 MiB holds 235 whole 128 MiB groups
        self.assertEqual(produced % self.GROUP, 0)
        self.assertLessEqual(produced, target)
        self.assertEqual(plan['boot']['startSector'], shrunk['newEndSector'] + 1)
        # The minimum is checked against the volume resize2fs will produce, not the partition.
        with self.assertRaisesRegex(ValueError, '^Below keep floor$'):
            linux_plan(s, 'ext4', unit=self.GROUP, ro=ro, minimum=produced + MIB, floor=produced + MIB)
        self.assertEqual(linux_plan(s, 'ext4', unit=self.GROUP, ro=ro, minimum=produced, floor=produced)['shrunk']['targetBytes'], target)
        # The retained partition still honours the keep floor.
        with self.assertRaisesRegex(ValueError, '^Below keep floor$'):
            linux_plan(s, 'ext4', unit=self.GROUP, ro=ro, floor=target + MIB)

    def test_ext4_1k_block_group_and_4kn(self):
        s = linux_disk(); group = 8 * MIB  # 8192 blocks per group x 1 KiB
        plan = linux_plan(s, 'ext4', unit=group, ro=50 * GIB + 3 * MIB)
        target = plan['shrunk']['targetBytes']
        self.assertEqual(gpt.fs_volume_bytes('ext4', target, 512, group), target // group * group)
        s = linux_disk(sector=4096)
        plan = linux_plan(s, 'ext4', unit=self.GROUP, ro=45 * GIB + 5 * MIB, minimum=20 * GIB, floor=30 * GIB)
        target = plan['shrunk']['targetBytes']
        self.assertEqual(target % MIB, 0)
        self.assertLessEqual(gpt.fs_volume_bytes('ext4', target, 4096, self.GROUP), target)

    def test_btrfs_sectorsize_rounding(self):
        for sector in (512, 4096):
            for unit in (4096, 16384, 65536):
                s = linux_disk(sector=sector)
                plan = linux_plan(s, 'btrfs', unit=unit, ro=45 * GIB + 3 * MIB, minimum=10 * GIB, floor=20 * GIB)
                target = plan['shrunk']['targetBytes']
                self.assertEqual(plan['shrunk']['fileSystem'], 'btrfs')
                self.assertEqual(gpt.fs_volume_bytes('btrfs', target, sector, unit), target)  # MiB targets are whole sectors
                self.assertEqual(target, (size_of(s, 2) - 45 * GIB - 3 * MIB) // MIB * MIB)

    def test_unit_bounds_per_file_system(self):
        s = linux_disk()
        for fs, unit in (('ext4', 2 * GIB), ('ext4', 4096), ('ext4', 96 * MIB), ('btrfs', 2048),
                         ('btrfs', 131072), ('btrfs', 12288)):
            with self.assertRaisesRegex(ValueError, '^Invalid shrink facts$'):
                linux_plan(s, fs, unit=unit)
        self.assertEqual(linux_plan(s, 'ext4', unit=GIB)['shrunk']['fileSystem'], 'ext4')
        with self.assertRaisesRegex(ValueError, '^Invalid shrink facts$'):
            plan_for(fixture(), cluster=131072)  # NTFS clusters stop at 64 KiB, as in the NTFS worker
        size = size_of(fixture(), 2)
        for bad in ({'fileSystem': 'xfs'}, {'fileSystem': None}, {'fileSystem': 'NTFS'}):
            with self.assertRaisesRegex(ValueError, '^Invalid shrink facts$'):
                gpt.shrink_facts_for({**facts(fixture(), 2), **bad}, size, 512)
            with self.assertRaisesRegex(ValueError, '^Unsupported file system$'):
                gpt.shrink_plan(fixture(), 2, 50 * GIB, {**facts(fixture(), 2), **bad}, 25 * GIB, {'number': 1}, True)
        # NTFS facts with or without fileSystem give the same plan.
        self.assertEqual(gpt.shrink_plan(fixture(), 2, 50 * GIB, {**facts(fixture(), 2), 'fileSystem': 'ntfs'}, 25 * GIB,
                                         {'number': 1}, True), plan_for(fixture()))

    def test_partition_type_per_file_system(self):
        for fs, unit in (('ext4', self.GROUP), ('btrfs', 4096)):
            for type_guid in (gpt.LINUX_TYPE, NTFS):
                self.assertEqual(linux_plan(linux_disk(type_guid), fs, unit=unit)['shrunk']['fileSystem'], fs)
            for type_guid in (RECOVERY, gpt.ESP_TYPE):
                with self.assertRaisesRegex(ValueError, '^Unsupported file system$'):
                    linux_plan(linux_disk(type_guid), fs, unit=unit)
            s = linux_disk(); part(s, 2)['attributesHex'] = '0000000000000001'
            with self.assertRaisesRegex(ValueError, '^Unsupported file system$'):
                linux_plan(s, fs, unit=unit)
        # NTFS is never taken from a Linux filesystem entry.
        s = linux_disk()
        for extra in ({}, {'fileSystem': 'ntfs'}):
            with self.assertRaisesRegex(ValueError, '^Unsupported file system$'):
                gpt.shrink_plan(s, 2, 50 * GIB, {**facts(s, 2), **extra}, 25 * GIB, {'number': 1}, True)

    def test_state_consistency(self):
        s = linux_disk(); size = size_of(s, 2)
        # ext4: the worker's volume is whole blocks; resumable exactly when at least one group short.
        self.assertEqual(linux_plan(s, 'ext4', unit=self.GROUP, volume=size - 4096)['shrunk']['resume'], False)
        self.assertEqual(linux_plan(s, 'ext4', unit=self.GROUP, volume=size - self.GROUP + MIB)['shrunk']['resume'], False)
        for volume, state in ((size - self.GROUP, 'clean'), (size, 'resumable'), (size - 512, 'clean'),
                              (size - 4096, 'resumable'), (size - self.GROUP + MIB, 'resumable')):
            with self.assertRaisesRegex(ValueError, '^Invalid shrink facts$'):
                linux_plan(s, 'ext4', unit=self.GROUP, volume=volume, state=state)
        # Btrfs: resumable exactly when at least one sectorsize short.
        for volume, state in ((size - 4096, 'clean'), (size, 'resumable'), (size - 512, 'clean')):
            with self.assertRaisesRegex(ValueError, '^Invalid shrink facts$'):
                linux_plan(s, 'btrfs', unit=4096, volume=volume, state=state)
        with self.assertRaisesRegex(ValueError, '^Invalid shrink facts$'):
            linux_plan(s, 'btrfs', unit=4096, state='dirty')

    def test_clean_cut_eaten_by_the_rounding_unit_is_too_small(self):
        # A big ext4 group (64 KiB blocks) can swallow the whole cut: the resize would produce the volume it
        # already has. Never planned as a shrink. Small role sizes make the edge reachable in this fixture.
        s = linux_disk(); size = size_of(s, 2)
        volume = size // GIB * GIB  # 511 MiB short: less than one group, clean
        with unittest.mock.patch.object(gpt, 'BOOT_BYTES', 64 * MIB), unittest.mock.patch.object(gpt, 'MIN_ROOT_BYTES', 64 * MIB):
            with self.assertRaisesRegex(ValueError, '^Range too small$'):
                linux_plan(s, 'ext4', unit=GIB, ro=128 * MIB, volume=volume)
            # One more MiB of cut than the slack still lands in the same group: refused the same way.
            with self.assertRaisesRegex(ValueError, '^Range too small$'):
                linux_plan(s, 'ext4', unit=GIB, ro=511 * MIB, volume=volume)
        # At real role sizes the same facts shrink by whole groups.
        plan = linux_plan(s, 'ext4', unit=GIB, volume=volume)
        self.assertLess(gpt.fs_volume_bytes('ext4', plan['shrunk']['targetBytes'], 512, GIB), volume)

    def test_resume_per_file_system(self):
        s = linux_disk(); p = part(s, 2)
        for fs, unit in (('ext4', self.GROUP), ('ext4', 8 * MIB), ('btrfs', 4096), ('btrfs', 65536)):
            target = 30 * GIB
            volume = gpt.fs_volume_bytes(fs, target, 512, unit)  # what our earlier resize left behind
            for ro in (1, 50 * GIB):  # ignored
                plan = linux_plan(s, fs, unit=unit, ro=ro, volume=volume, state='resumable', floor=29 * GIB)
                self.assertEqual(plan['shrunk']['targetBytes'], target)
                self.assertEqual(plan['shrunk']['resume'], True)
                self.assertEqual(plan['shrunk']['fileSystem'], fs)
                self.assertEqual(plan['shrunk']['newEndSector'], p['startSector'] + target // 512 - 1)
            # The GPT never cuts into the file system and never ends past what a resize could have produced.
            for bad in (volume + 4096, volume - 4096, volume - MIB + 4096):
                with self.assertRaisesRegex(ValueError, '^(Resumable volume mismatch|Invalid shrink facts)$'):
                    linux_plan(s, fs, unit=unit, volume=bad, state='resumable', floor=29 * GIB)
        # An ext4 volume a few blocks short (not our whole-group resize) is not resumed.
        with self.assertRaisesRegex(ValueError, '^Resumable volume mismatch$'):
            linux_plan(s, 'ext4', unit=self.GROUP, volume=30 * GIB + 64 * MIB, state='resumable')

    def test_intent_round_trip(self):
        expected = fixture()['device']
        for fs, unit in (('ext4', self.GROUP), ('btrfs', 4096)):
            plan = linux_plan(linux_disk(), fs, unit=unit)
            self.assertEqual(gpt.shrink_intent_choices(copy.deepcopy(plan), expected),
                             {'number': 2, 'roBytes': 50 * GIB, 'partitionGuid': part(linux_disk(), 2)['partitionGuid'],
                              'inspectionFingerprint': FINGERPRINT})
            for bad in ('xfs', None, 'EXT4'):
                value = copy.deepcopy(plan); value['shrunk']['fileSystem'] = bad
                with self.assertRaises(ValueError):gpt.shrink_intent_choices(value, expected)
            value = copy.deepcopy(plan); value['shrunk'].pop('fileSystem')
            with self.assertRaises(ValueError):gpt.shrink_intent_choices(value, expected)


if __name__ == '__main__':
    unittest.main()
