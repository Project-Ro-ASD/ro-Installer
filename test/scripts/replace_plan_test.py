#!/usr/bin/env python3
"""Replace-one-partition plan: layout, slots, ESP choice and preservation; synthetic GPT bytes only."""
import copy
import json
import unittest
import installer_helper_test as legacy
from gpt_probe_test import Image, gpt

MIB = 1048576
GIB = 1024 * MIB
MSR = 'e3c9e316-0b5c-4db8-817d-f92df00215ae'
RECOVERY = 'de94bba4-06d1-4d40-a16a-bfd50179d6ac'
NTFS = 'ebd0a0a2-b9e5-4433-87c0-68b6b72699c7'


def fixture():
    """Windows-like disk: ESP #1 (bit 63, 512 MiB), NTFS #2 (~79.5 GiB), data #7 (10 GiB)."""
    return json.loads((legacy.ROOT/'test/fixtures/gpt_disk_snapshot_v1.json').read_text())


def part(s, number):
    return next(p for p in s['partitions'] if p['number'] == number)


def intent(plan):
    return copy.deepcopy(plan)


class ReplacePlanTests(unittest.TestCase):
    def test_layout_order_and_alignment(self):
        s = fixture(); p = part(s, 2)
        p['startSector'] = 1050625; p['endSector'] = 167772158  # both ends off the 1 MiB grid
        plan = gpt.replace_plan(s, 2, {'number': 1}, True)
        align = MIB // 512
        self.assertEqual(plan['mode'], 'replace')
        self.assertEqual(plan['esp']['source'], 'existing')
        self.assertEqual(plan['esp']['number'], 1)
        boot, root = plan['boot'], plan['root']
        self.assertEqual(boot['startSector'], 1050624 + align)  # first aligned sector inside N
        self.assertEqual((boot['endSector'] - boot['startSector'] + 1) * 512, gpt.BOOT_BYTES)
        self.assertEqual(root['startSector'], boot['endSector'] + 1)
        self.assertEqual(root['endSector'], 167772160 - align - 1)  # last aligned end inside N, root = rest
        for role in (boot, root):
            self.assertEqual(role['startSector'] % align, 0)
            self.assertEqual((role['endSector'] + 1) % align, 0)
            self.assertGreaterEqual(role['startSector'], p['startSector'])
            self.assertLessEqual(role['endSector'], p['endSector'])
            self.assertEqual(role['source'], 'create')
            self.assertEqual(role['typeGuid'], gpt.LINUX_TYPE)
        self.assertEqual(boot['fileSystem'], 'ext4'); self.assertEqual(root['fileSystem'], 'btrfs')
        self.assertEqual(plan['replaced'], {'number': 2, 'partitionGuid': p['partitionGuid'],
            'startSector': 1050625, 'endSector': 167772158, 'typeGuid': NTFS})
        self.assertEqual(plan['tableFingerprint'], s['tableFingerprint'])
        self.assertEqual(plan['layoutVersion'], gpt.LAYOUT_VERSION)
        self.assertEqual(set(plan), {'schemaVersion', 'layoutVersion', 'mode', 'device', 'tableFingerprint',
                                     'fileSystem', 'diskSwap', 'subvolumes', 'esp', 'boot', 'root', 'replaced'})

    def test_reuses_slot_n_for_root(self):
        s = fixture()
        plan = gpt.replace_plan(s, 2, {'number': 1}, True)
        self.assertEqual(plan['root']['number'], 2)
        self.assertEqual(plan['boot']['number'], 3)  # lowest slot free on the real table, never N
        self.assertEqual(gpt.replace_slots(plan), [2, 3])
        s = fixture(); part(s, 2)['number'] = 5  # N is not the lowest free slot after removal
        plan = gpt.replace_plan(s, 5, {'number': 1}, True)
        self.assertEqual((plan['root']['number'], plan['boot']['number']), (5, 2))
        self.assertEqual(gpt.replace_slots(plan), [5, 2])

    def test_new_esp_when_none(self):
        s = fixture(); s['partitions'] = [p for p in s['partitions'] if p['number'] != 1]
        plan = gpt.replace_plan(s, 2, None, False)
        esp, boot, root = plan['esp'], plan['boot'], plan['root']
        self.assertEqual(esp['source'], 'create')
        self.assertEqual(esp['startSector'], 1050624)
        self.assertEqual((esp['endSector'] - esp['startSector'] + 1) * 512, gpt.ESP_BYTES)
        self.assertEqual(esp['formatOnInstall'], True)
        self.assertEqual(boot['startSector'], esp['endSector'] + 1)
        self.assertEqual(root['startSector'], boot['endSector'] + 1)
        self.assertEqual(root['endSector'], 167772159)
        self.assertEqual(root['number'], 2)
        self.assertEqual((esp['number'], boot['number']), (1, 3))
        self.assertEqual(gpt.replace_slots(plan), [2, 1, 3])

    def test_windows_esp_bit63_and_100mib_reused(self):
        s = fixture(); esp = part(s, 1)
        esp['endSector'] = 2048 + 100 * MIB // 512 - 1
        self.assertEqual(esp['attributesHex'], '8000000000000000')
        plan = gpt.replace_plan(s, 2, {'number': 1}, True)
        self.assertEqual(plan['esp'], {'source': 'existing', 'number': 1, 'startSector': 2048,
            'endSector': esp['endSector'], 'typeGuid': gpt.ESP_TYPE, 'fileSystem': 'fat32',
            'mountPoint': '/boot/efi', 'formatOnInstall': False,
            'partitionGuid': esp['partitionGuid'], 'attributesHex': '8000000000000000'})
        with self.assertRaisesRegex(ValueError, '^Insufficient ESP space$'):
            gpt.replace_plan(s, 2, {'number': 1}, False)
        # Manual mode keeps its own stricter rules for the same ESP.
        with self.assertRaises(ValueError):
            gpt.manual_plan(s, {'esp': {'source': 'existing', 'number': 1, 'formatOnInstall': False},
                'boot': {'source': 'create', 'startSector': 167772160, 'endSector': 167772160 + gpt.BOOT_BYTES // 512 - 1},
                'root': {'source': 'create', 'startSector': 167772160 + gpt.BOOT_BYTES // 512, 'endSector': 335544319}})

    def test_two_esps_refused(self):
        s = fixture(); part(s, 7)['typeGuid'] = gpt.ESP_TYPE
        for esp in ({'number': 1}, {'number': 7}, None):
            with self.assertRaisesRegex(ValueError, '^Ambiguous ESP$'):
                gpt.replace_plan(s, 2, esp, True)
        s = fixture()
        for esp in (None, {'number': 7}, {'number': 9}):  # ESP exists but not named
            with self.assertRaisesRegex(ValueError, '^Ambiguous ESP$'):
                gpt.replace_plan(s, 2, esp, True)
        s['partitions'] = [p for p in s['partitions'] if p['number'] != 1]
        with self.assertRaisesRegex(ValueError, '^Ambiguous ESP$'):
            gpt.replace_plan(s, 2, {'number': 1}, True)
        for esp in ({}, {'number': True}, {'number': 1, 'x': 0}, [1], 1):
            with self.assertRaises(ValueError):
                gpt.replace_plan(fixture(), 2, esp, True)
        for verdict in (None, 1, 'yes'):
            with self.assertRaises(ValueError):
                gpt.replace_plan(fixture(), 2, {'number': 1}, verdict)

    def test_refused_types(self):
        with self.assertRaisesRegex(ValueError, '^Not replaceable type$'):
            gpt.replace_plan(fixture(), 1, {'number': 1}, True)
        for type_guid in (MSR, RECOVERY):
            s = fixture(); part(s, 2)['typeGuid'] = type_guid
            with self.assertRaisesRegex(ValueError, '^Not replaceable type$'):
                gpt.replace_plan(s, 2, {'number': 1}, True)
        for attrs in ('0000000000000001', '8000000000000001'):
            s = fixture(); part(s, 2)['attributesHex'] = attrs
            with self.assertRaisesRegex(ValueError, '^Not replaceable type$'):
                gpt.replace_plan(s, 2, {'number': 1}, True)
        s = fixture(); part(s, 2)['attributesHex'] = '8000000000000000'  # bit 63 alone is no platform flag
        self.assertEqual(gpt.replace_plan(s, 2, {'number': 1}, True)['root']['number'], 2)
        for number in (3, 128):
            with self.assertRaisesRegex(ValueError, '^Replaced partition missing$'):
                gpt.replace_plan(fixture(), number, {'number': 1}, True)
        for number in (0, 129, True, '2'):
            with self.assertRaises(ValueError):
                gpt.replace_plan(fixture(), number, {'number': 1}, True)

    def test_too_small(self):
        with self.assertRaisesRegex(ValueError, '^Range too small$'):
            gpt.replace_plan(fixture(), 7, {'number': 1}, True)  # 10 GiB
        need = (gpt.BOOT_BYTES + gpt.MIN_ROOT_BYTES) // 512
        start = 335544320
        for extra, esp, ok in ((0, {'number': 1}, True), (-1, {'number': 1}, False),
                               (gpt.ESP_BYTES // 512, None, True), (gpt.ESP_BYTES // 512 - 1, None, False)):
            s = fixture(); p = part(s, 7); p['endSector'] = start + need + extra - 1
            if esp is None:
                s['partitions'] = [q for q in s['partitions'] if q['number'] != 1]
            if ok:
                plan = gpt.replace_plan(s, 7, esp, True)
                self.assertEqual((plan['root']['endSector'] - plan['root']['startSector'] + 1) * 512, gpt.MIN_ROOT_BYTES)
            else:
                with self.assertRaisesRegex(ValueError, '^Range too small$'):
                    gpt.replace_plan(s, 7, esp, True)
        s = fixture(); p = part(s, 7); p['startSector'] = start + 1; p['endSector'] = start + need  # unaligned exact size
        with self.assertRaisesRegex(ValueError, '^Range too small$'):
            gpt.replace_plan(s, 7, {'number': 1}, True)

    def test_no_slot(self):
        s = fixture(); s['entryCount'] = 3
        for p in s['partitions']:
            if p['number'] == 7: p['number'] = 3
        with self.assertRaisesRegex(ValueError, '^No unused GPT slot$'):
            gpt.replace_plan(s, 2, {'number': 1}, True)
        s['entryCount'] = 4  # one free slot: enough with a reused ESP, not for a new one
        self.assertEqual(gpt.replace_slots(gpt.replace_plan(s, 2, {'number': 1}, True)), [2, 4])
        s['partitions'] = [p for p in s['partitions'] if p['number'] != 1]; s['entryCount'] = 3
        with self.assertRaisesRegex(ValueError, '^No unused GPT slot$'):
            gpt.replace_plan(s, 2, None, True)

    def after(self, source, plan):
        """The table the install writes: N gone, roles created in their slots, everything else byte-equal."""
        s = copy.deepcopy(source)
        s['partitions'] = [p for p in s['partitions'] if p['number'] != plan['replaced']['number']]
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

    def proof(self, data, slots, name='PRIVATE_PARTITION_NAME'):
        image = Image(data=data, name=name)
        return gpt.verified_snapshot(image.read, data['device'], 512, slots)['preservationFingerprint']

    def test_preservation_masks_only_slots(self):
        cases = [(fixture(), {'number': 1})]
        s = fixture(); s['partitions'] = [p for p in s['partitions'] if p['number'] != 1]; cases.append((s, None))
        for source, esp in cases:
            plan = gpt.replace_plan(source, 2, esp, True)
            slots = gpt.replace_slots(plan)
            self.assertEqual(slots[0], 2); self.assertLessEqual(len(slots), 3)
            before = self.proof(source, slots)
            after = self.after(source, plan)
            self.assertEqual(self.proof(after, slots), before)
            others = [p['number'] for p in after['partitions'] if p['number'] not in slots]
            self.assertTrue(others)
            for number in others:
                for field, value in (('attributesHex', '0000000000000004'),
                                     ('partitionGuid', '88888888-8888-8888-8888-888888888888'),
                                     ('endSector', part(after, number)['endSector'] - 1)):
                    changed = copy.deepcopy(after); part(changed, number)[field] = value
                    self.assertNotEqual(self.proof(changed, slots), before, (number, field))
            extra = copy.deepcopy(after)  # a partition in any slot outside the plan
            free = next(n for n in range(1, 129) if n not in {p['number'] for p in after['partitions']})
            extra['partitions'].append({'number': free, 'startSector': 100 * GIB // 512, 'endSector': 101 * GIB // 512 - 1,
                'typeGuid': NTFS, 'partitionGuid': '99999999-9999-9999-9999-999999999999', 'attributesHex': '0000000000000000'})
            extra['partitions'].sort(key=lambda p: p['startSector'])
            self.assertNotEqual(self.proof(extra, slots), before)
            self.assertNotEqual(self.proof(after, slots, name='OTHER_PRIVATE_NAME'), before)  # names of kept entries count

    def test_manual_plan_defaults_unchanged(self):
        s = fixture(); part(s, 1)['attributesHex'] = '0000000000000000'
        choices = {'esp': {'source': 'existing', 'number': 1, 'formatOnInstall': False},
                   'boot': {'source': 'create', 'startSector': 167772160, 'endSector': 167772160 + gpt.BOOT_BYTES // 512 - 1},
                   'root': {'source': 'create', 'startSector': 167772160 + gpt.BOOT_BYTES // 512, 'endSector': 335544319}}
        plan = gpt.manual_plan(s, choices)
        self.assertEqual(plan['mode'], 'manual'); self.assertNotIn('replaced', plan)
        part(s, 1)['endSector'] = 2048 + 100 * MIB // 512 - 1
        with self.assertRaisesRegex(ValueError, '^Manual role below safety floor$'):
            gpt.manual_plan(s, choices)


class ReplaceIntentTests(unittest.TestCase):
    def expected(self):return fixture()['device']

    def test_round_trip_reused_and_new_esp(self):
        plan = gpt.replace_plan(fixture(), 2, {'number': 1}, True)
        self.assertEqual(gpt.replace_intent_choices(intent(plan), self.expected()), {'number': 2, 'esp': {'number': 1}})
        s = fixture(); s['partitions'] = [p for p in s['partitions'] if p['number'] != 1]
        plan = gpt.replace_plan(s, 2, None, True)
        self.assertEqual(gpt.replace_intent_choices(intent(plan), self.expected()), {'number': 2, 'esp': None})

    def test_strict_shape(self):
        base = gpt.replace_plan(fixture(), 2, {'number': 1}, True)
        def bad(change):
            value = intent(base); change(value)
            with self.assertRaises(ValueError):gpt.replace_intent_choices(value, self.expected())
        bad(lambda v: v.update(mode='manual'))
        bad(lambda v: v.pop('replaced'))
        bad(lambda v: v.update(extra=1))
        bad(lambda v: v['replaced'].update(extra=1))
        bad(lambda v: v['replaced'].pop('typeGuid'))
        bad(lambda v: v['replaced'].update(number=True))
        bad(lambda v: v['replaced'].update(partitionGuid='nope'))
        bad(lambda v: v['root'].update(number=3))  # root must reuse N
        bad(lambda v: v['boot'].update(source='existing'))
        bad(lambda v: v['root'].update(formatOnInstall=False))
        bad(lambda v: v['esp'].update(formatOnInstall=True))  # a reused ESP is never formatted
        bad(lambda v: v['esp'].update(attributesHex='x'))
        bad(lambda v: v.update(layoutVersion=1))
        bad(lambda v: v.update(diskSwap=True))
        bad(lambda v: v['device'].update(diskSequence=12))
        bad(lambda v: v.update(tableFingerprint='A' * 64))
        with self.assertRaises(ValueError):gpt.replace_intent_choices([], self.expected())
        s = fixture(); s['partitions'] = [p for p in s['partitions'] if p['number'] != 1]
        created = gpt.replace_plan(s, 2, None, True)
        value = intent(created); value['esp']['formatOnInstall'] = False
        with self.assertRaises(ValueError):gpt.replace_intent_choices(value, self.expected())


if __name__ == '__main__':
    unittest.main()
