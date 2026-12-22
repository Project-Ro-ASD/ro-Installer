#!/usr/bin/env python3
"""Replace-one-partition helper operations and the ESP evidence worker; fakes only, no device is read."""
import contextlib
import copy
import io
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
import uuid
from contextlib import redirect_stdout
from types import SimpleNamespace
from unittest import mock
import installer_helper_test as legacy

helper = legacy.helper
gpt = helper.gpt_module()
worker = legacy.load_module('replace_evidence_worker', legacy.ROOT / 'linux/ro_installer_manual.py')

MIB = 1048576
GIB = 1024 * MIB
ESP = gpt.ESP_TYPE
NTFS = 'ebd0a0a2-b9e5-4433-87c0-68b6b72699c7'
UUID2 = '0a1b2c3d-1111-4222-8333-444455556666'
BOOT_UUID = '9f8e7d6c-1111-4222-8333-444455556666'
ESP_GUID = '22222222-2222-2222-2222-222222222222'
PART2_GUID = '33333333-3333-3333-3333-333333333333'


def snapshot(esp=True):
    """ESP #1 (bit 63), #2 ~79.5 GiB (replaced), #7 10 GiB."""
    value = json.loads((legacy.ROOT / 'test/fixtures/gpt_disk_snapshot_v1.json').read_text())
    if not esp:
        value['partitions'] = [p for p in value['partitions'] if p['number'] != 1]
    return value


def system_row(directory, loader, kind='linux', label=None, disk='/dev/vda', number=1, guid=ESP_GUID, esp_uuid='1234-ABCD'):
    return {'kind': kind, 'label': label or directory, 'disk': disk, 'partitionNumber': number, 'partitionGuid': guid,
            'espUuid': esp_uuid, 'loaderPath': '/EFI/%s/%s' % (directory, loader)}


UBUNTU = system_row('ubuntu', 'shimx64.efi', label='Ubuntu')
WINDOWS = system_row('Microsoft', 'Boot/bootmgfw.efi', kind='windows', label='Windows')
ARCH = system_row('arch', 'grubx64.efi', label='Arch Linux')
ELSEWHERE = system_row('ubuntu', 'shimx64.efi', label='Ubuntu', disk='/dev/sdb', guid='aaaaaaaa-0000-4000-8000-000000000001', esp_uuid='9999-9999')


def candidates(s, second=None, seventh=None):
    size = lambda p: (p['endSector'] - p['startSector'] + 1) * 512
    rows = []
    for p in s['partitions']:
        row = {'number': p['number'], 'sizeBytes': size(p), 'typeGuid': p['typeGuid'], 'label': None, 'fileSystem': None,
               'fsUuid': None, 'usedBytes': None, 'system': None, 'replaceable': False, 'reason': None, 'linkedBoot': None}
        if p['typeGuid'] == ESP:
            row['reason'] = 'esp'
        elif p['number'] == 2:
            row.update(label='Ubuntu', fileSystem='ext4', fsUuid=UUID2, usedBytes=10 * GIB,
                       system={'kind': 'linux', 'name': 'Ubuntu 24.04.1 LTS'}, replaceable=True)
            row.update(second or {})
        else:
            row.update(label='Data', fileSystem='ntfs', fsUuid='0123456789abcdef', usedBytes=GIB,
                       system={'kind': 'windows', 'name': 'Windows'}, reason='too_small')
            row.update(seventh or {})
        rows.append(row)
    return {'tableFingerprint': s['tableFingerprint'], 'candidates': rows}


class System(legacy.FakeSystem):
    """Target /dev/vda; /dev/sda is the live USB stick of the legacy fake."""
    def __init__(self, esp=True):
        super().__init__()
        self.snapshot = snapshot(esp)
        size = self.snapshot['device']['size']
        self.data['blockdevices'][0]['size'] = size; self.infos['252:0']['size'] = size
        self.systems = legacy.systems_output([UBUNTU, WINDOWS, ARCH, ELSEWHERE] if esp else [ELSEWHERE])
        self.second = {}; self.seventh = {}
        self.stubs = {'ubuntu': {'kind': 'fs', 'uuid': UUID2}}
        self.dir_bytes = {'ubuntu': 25 * MIB, 'arch': 40 * MIB}
        self.available = 10 * MIB; self.required = 30 * MIB
        self.other_menu = set()  # folders whose stub reads another menu than /grub2
        self.fs_unique = True; self.part_unique = True; self.evidence_uuid = UUID2
        self.calls = []; self.after = {}

    def tick(self, name):
        self.calls.append(name)
        count = self.calls.count(name)
        for change in self.after.get((name, count), ()):
            change(self)

    def gpt_snapshot(self, device, layout_slots=None, **kwargs):
        assert not kwargs, kwargs
        self.tick('gpt')
        value = copy.deepcopy(self.snapshot)
        if layout_slots is None:
            return value
        self.calls.append(('slots', list(layout_slots)))
        return {'snapshot': value, 'preservationFingerprint': 'c' * 64}

    def replace_candidates(self, device):
        self.tick('candidates')
        assert device.path == '/dev/vda' and hasattr(self, 'lease_fd')
        return candidates(self.snapshot, self.second, self.seventh)

    def replace_evidence(self, device, request):
        self.tick('evidence')
        self.calls.append(('evidence', copy.deepcopy(request)))
        esp = None
        if request['esp'] is not None:
            esp = {'availableBytes': self.available, 'requiredBytes': self.required,
                   'directories': [{'directory': d, 'stub': copy.deepcopy(self.stubs.get(d)),
                                    'stubOnBoot': d in self.stubs and d not in self.other_menu, 'bytes': self.dir_bytes.get(d, 0)}
                                   for d in request['directories']]}
        replaced = None
        if request['replaced'] is not None:
            replaced = {'fsUuid': self.evidence_uuid, 'fsUnique': self.fs_unique, 'partUnique': self.part_unique}
        return {'tableFingerprint': self.snapshot['tableFingerprint'], 'replaced': replaced, 'esp': esp}

    def replace_boot(self, device, request):
        self.tick('boot')
        self.calls.append(('boot', copy.deepcopy(request)))
        if isinstance(self.boot_evidence, Exception):
            raise self.boot_evidence
        return copy.deepcopy(self.boot_evidence)


def identity(s):
    return {k: v for k, v in s['device'].items() if k != 'path'}


def describe_request(s=None):
    s = s or snapshot()
    return {'protocolVersion': 2, 'operation': 'describe-replace-candidates', 'disk': '/dev/vda',
            'expectedDevice': identity(s), 'tableFingerprint': s['tableFingerprint']}


def validate_request(system, number=2, **change):
    s = system.snapshot
    data = {'protocolVersion': 2, 'operation': 'validate-replace-plan', 'disk': '/dev/vda', 'expectedDevice': identity(s),
            'tableFingerprint': s['tableFingerprint'], 'systemsFingerprint': system.systems['systemsFingerprint'],
            'replace': {'number': number, 'partitionGuid': PART2_GUID, 'fsUuid': UUID2}}
    data.update(change)
    return data


def expected_plan(s=None, leftovers=None, esp=True, freed=None):
    s = s or snapshot(esp)
    plan = gpt.replace_plan(s, 2, {'number': 1} if esp else None, True)
    plan['replacedContent'] = {'fileSystem': 'ext4', 'fsUuid': UUID2}
    plan['leftovers'] = leftovers if leftovers is not None else (
        [{'directory': 'Microsoft', 'kind': 'windows', 'action': 'keep'},
         {'directory': 'arch', 'kind': 'linux', 'action': 'keep'},
         {'directory': 'ubuntu', 'kind': 'linux', 'action': 'delete'}] if esp else [])
    # Bytes of the deleted folders the ESP budget was credited with (ubuntu: 25 MiB).
    if freed is None:
        freed = 25 * MIB if any(row['action'] == 'delete' for row in plan['leftovers']) else 0
    plan['leftoverBytes'] = freed
    return plan


def install_request(system, plan=None):
    s = system.snapshot
    return {'protocolVersion': 2, 'operation': 'install-replace', 'disk': '/dev/vda', 'expectedDevice': identity(s),
            'confirmDestructive': True, 'confirmedPlan': plan if plan is not None else expected_plan(esp=any(p['typeGuid'] == ESP for p in s['partitions'])),
            'confirmedSystemsFingerprint': system.systems['systemsFingerprint']}


class Base(unittest.TestCase):
    def error(self, code, action, *args, **kwargs):
        with self.assertRaises(helper.HelperError) as caught:
            action(*args, **kwargs)
        self.assertEqual(caught.exception.code, code, caught.exception.message)
        return caught.exception

    def parse(self, data, version=2):
        return helper.parse_request(json.dumps(data).encode(), version)

    @contextlib.contextmanager
    def privileged(self, backend_result=None):
        with mock.patch.object(helper.os, 'geteuid', return_value=0), mock.patch.object(helper, 'InstallerLock') as lock, \
             mock.patch.object(helper, 'run_backend', return_value={'installed': True}) as backend, \
             mock.patch.object(helper.uuid, 'uuid4', side_effect=[uuid.UUID(int=n) for n in range(1, 9)]):
            lock.return_value.__enter__.return_value.fd = 123
            yield backend

    def handle(self, data, system):
        with self.privileged() as backend:
            try:
                result = helper.handle(self.parse(data), system)
            finally:
                self.assertFalse(hasattr(system, 'lease_fd'))
            return result, backend


class RequestTests(Base):
    def test_three_operations_are_v2_only_with_exact_fields(self):
        system = System()
        for data in (describe_request(), validate_request(system), install_request(system)):
            with self.subTest(operation=data['operation']):
                self.assertEqual(self.parse(data).operation, data['operation'])
                self.error('INVALID_REQUEST', self.parse, {**data, 'protocolVersion': 1}, 1)
                for field in ('command', 'argv', 'sourceSnapshot', 'allocationGuids', 'preservationFingerprint', 'liveDisks'):
                    self.error('INVALID_REQUEST', self.parse, {**data, field: True})
                for key in data:
                    if key not in ('protocolVersion', 'operation'):
                        self.error('INVALID_REQUEST', self.parse, {k: v for k, v in data.items() if k != key})
        self.error('INVALID_REQUEST', self.parse, {**describe_request(), 'systemsFingerprint': 'a' * 64})
        self.error('INVALID_REQUEST', self.parse, {**describe_request(), 'replace': validate_request(system)['replace']})
        with mock.patch.object(helper.os, 'geteuid', return_value=0):
            for operation in ('describe-replace-candidates', 'validate-replace-plan', 'install-replace'):
                self.error('INVALID_REQUEST', helper.handle, helper.Request(operation, '/dev/vda', protocol_version=1), system)

    def test_replace_identity_is_strict(self):
        system = System()
        self.assertEqual(self.parse(validate_request(system)).replace_choices, {'number': 2, 'partitionGuid': PART2_GUID, 'fsUuid': UUID2})
        for fs in (None, '1234-abcd', '0123456789abcdef'):
            data = validate_request(system); data['replace']['fsUuid'] = fs
            self.assertEqual(self.parse(data).replace_choices['fsUuid'], fs)
        for wrong in ({'number': True}, {'number': 0}, {'number': '2'}, {'partitionGuid': 'abcdef00-0000-4000-8000-000000000000'.upper()},
                      {'partitionGuid': '0' * 36}, {'fsUuid': UUID2.upper()}, {'fsUuid': 'x' * 8}, {'fsUuid': 1},
                      {'extra': 1}):
            data = validate_request(system); data['replace'].update(wrong)
            with self.subTest(wrong=wrong):
                self.error('INVALID_REQUEST', self.parse, data)
        for wrong in (None, [], {'number': 2}, 'a' * 64):
            self.error('INVALID_REQUEST', self.parse, validate_request(system, replace=wrong))
        for wrong in ('A' * 64, 'a' * 63, None, True):
            self.error('INVALID_REQUEST', self.parse, validate_request(system, systemsFingerprint=wrong))
            self.error('INVALID_REQUEST', self.parse, validate_request(system, tableFingerprint=wrong))

    def test_confirmed_plan_is_parsed_strictly(self):
        system = System()
        request = self.parse(install_request(system))
        self.assertEqual(request.replace_choices, {'number': 2, 'partitionGuid': PART2_GUID, 'fsUuid': UUID2})
        self.assertEqual(request.confirmed_plan, expected_plan())
        mutations = [
            lambda p: p.pop('leftovers'), lambda p: p.pop('replacedContent'), lambda p: p.update(extra=1),
            lambda p: p.update(mode='manual'), lambda p: p['root'].update(number=3),
            lambda p: p['leftovers'].append({'directory': 'zz', 'kind': 'linux', 'action': 'remove'}),
            lambda p: p['leftovers'].append({'directory': '..', 'kind': 'linux', 'action': 'keep'}),
            lambda p: p['leftovers'].append({'directory': 'zz', 'kind': 'macos', 'action': 'keep'}),
            lambda p: p['leftovers'].append({'directory': 'zz', 'kind': 'linux', 'action': 'keep', 'x': 1}),
            lambda p: p['leftovers'].insert(0, {'directory': 'zz', 'kind': 'linux', 'action': 'keep'}),
            lambda p: p['leftovers'].append(dict(p['leftovers'][-1])),
            lambda p: p.update(leftovers=[{'directory': 'd%02d' % i, 'kind': 'linux', 'action': 'keep'} for i in range(17)]),
            lambda p: p.update(leftovers=None),
            lambda p: p['replacedContent'].update(fileSystem='crypto_LUKS'),
            lambda p: p['replacedContent'].update(fsUuid='ZZ'),
            lambda p: p['replacedContent'].update(extra=1),
            lambda p: p.update(replacedContent=None),
            lambda p: p.pop('leftoverBytes'), lambda p: p.update(leftoverBytes=-1),
            lambda p: p.update(leftoverBytes=True), lambda p: p.update(leftoverBytes=1.0),
            lambda p: p.update(leftoverBytes=gpt.MAX_BYTES + 1),
            # Credit without a deleted folder.
            lambda p: p['leftovers'][-1].update(action='keep'),
        ]
        for mutate in mutations:
            data = install_request(system); mutate(data['confirmedPlan'])
            with self.subTest(plan=data['confirmedPlan'].get('leftovers')):
                self.error('INVALID_REQUEST', self.parse, data)
        for change in ({'confirmDestructive': False}, {'confirmDestructive': 1}):
            self.error('INVALID_REQUEST', self.parse, {**install_request(system), **change})
        data = install_request(system); data['confirmedPlan']['device'] = {**data['confirmedPlan']['device'], 'diskSequence': 99}
        self.error('INVALID_REQUEST', self.parse, data)


class DescribeTests(Base):
    def test_candidates_esp_and_budget_under_lease(self):
        system = System()
        result, backend = self.handle(describe_request(), system)
        backend.assert_not_called()
        s = system.snapshot
        self.assertEqual(result, {'candidates': candidates(s)['candidates'],
                                  'esp': {'number': 1, 'sizeBytes': 512 * MIB,
                                          'budget': {'availableBytes': 10 * MIB, 'requiredBytes': 30 * MIB}},
                                  'espReason': None})
        self.assertIn(('evidence', {'replaced': None, 'esp': 1, 'directories': []}), system.calls)

    def test_no_esp_and_two_esps(self):
        system = System(esp=False)
        result, _ = self.handle(describe_request(system.snapshot), system)
        self.assertEqual((result['esp'], result['espReason']), (None, None))
        self.assertNotIn('evidence', system.calls)
        system = System(); second = dict(system.snapshot['partitions'][2], typeGuid=ESP)
        system.snapshot['partitions'][2] = second
        result, _ = self.handle(describe_request(system.snapshot), system)
        self.assertEqual((result['esp'], result['espReason']), (None, 'two_esps'))
        self.assertNotIn('evidence', system.calls)

    def test_unreadable_esp_shows_no_budget(self):
        system = System()
        system.replace_evidence = mock.Mock(side_effect=helper.HelperError('AMBIGUOUS_TOPOLOGY', 'x'))
        result, _ = self.handle(describe_request(), system)
        self.assertEqual(result['esp'], {'number': 1, 'sizeBytes': 512 * MIB, 'budget': None})

    def test_stale_table_and_live_disk_refused_before_any_probe(self):
        system = System()
        self.error('DEVICE_CHANGED', self.handle, {**describe_request(), 'tableFingerprint': 'b' * 64}, system)
        self.assertNotIn('candidates', system.calls)
        system = System()
        with mock.patch.object(helper, 'live_medium_disks', return_value=(set(), {'/dev/vda'})):
            self.error('UNSAFE_DEVICE', self.handle, describe_request(), system)
        self.assertEqual(system.calls, [])
        system = System(); system.after[('candidates', 1)] = [lambda s: s.snapshot.update(tableFingerprint='b' * 64)]
        self.error('DEVICE_CHANGED', self.handle, describe_request(), system)

    def test_worker_rows_are_never_trusted(self):
        s = snapshot()
        good = candidates(s)
        bad = []
        for change in ({'reason': 'nope'}, {'replaceable': True}, {'replaceable': 1}, {'sizeBytes': 1}, {'typeGuid': NTFS.upper()},
                       {'label': 'x' * 25}, {'label': 'a\nb'}, {'fileSystem': 'a b'}, {'fsUuid': 'ZZ'}, {'usedBytes': -1},
                       {'usedBytes': True}, {'system': {'kind': 'macos', 'name': 'x'}}, {'system': {'kind': 'linux', 'name': ''}},
                       {'system': {'kind': 'linux'}}, {'linkedBoot': 'x'}, {'extra': 1}):
            value = copy.deepcopy(good); value['candidates'][2].update(change); bad.append(value)
        value = copy.deepcopy(good); value['candidates'][1].update(fileSystem='crypto_LUKS'); bad.append(value)  # replaceable needs a readable fs
        value = copy.deepcopy(good); value['candidates'][0].update(reason=None, replaceable=True, fileSystem='vfat'); bad.append(value)  # ESP never
        value = copy.deepcopy(good); value['candidates'].pop(); bad.append(value)
        value = copy.deepcopy(good); value['candidates'].reverse(); bad.append(value)
        bad += [dict(good, extra=1), {'candidates': good['candidates']}, None, []]
        for value in bad:
            with self.subTest(value=value if not isinstance(value, dict) else value.get('candidates', [None])[-1:]):
                self.assertRaises(ValueError, helper.normalize_replace_candidates, value, s)
        self.assertEqual(helper.normalize_replace_candidates(good, s), good['candidates'])
        system = System(); system.replace_candidates = lambda device: bad[0]
        self.error('AMBIGUOUS_TOPOLOGY', self.handle, describe_request(), system)

    def test_oversized_answer_is_a_clean_refusal(self):
        # 32 rows with long non-ASCII names cannot be one bounded result frame (8192 bytes).
        s = snapshot(); template = s['partitions'][2]
        s['partitions'] = [dict(template, number=n, partitionGuid='%08x-0000-4000-8000-000000000000' % n,
                                startSector=2048 + (n - 1) * 2 * 2048, endSector=2048 + (n - 1) * 2 * 2048 + 2047)
                           for n in range(1, 33)]
        rows = candidates(s)
        for row in rows['candidates']:
            row.update(label='一' * 24, system={'kind': 'linux', 'name': '一' * 64}, reason='too_small', replaceable=False)
        system = System(); system.snapshot = s; system.replace_candidates = lambda device: copy.deepcopy(rows)
        error = self.error('AMBIGUOUS_TOPOLOGY', self.handle, describe_request(s), system)
        self.assertEqual(error.message, 'Candidate description exceeds the protocol limit.')


class ValidateTests(Base):
    def test_plan_with_leftovers_and_budget(self):
        system = System()
        result, backend = self.handle(validate_request(system), system)
        backend.assert_not_called()
        self.assertEqual(result, {'plan': expected_plan()})
        self.assertIn(('evidence', {'replaced': 2, 'esp': 1, 'directories': ['Microsoft', 'arch', 'ubuntu']}), system.calls)
        self.assertEqual(len(system.system_probes), 1)

    def test_budget_counts_only_deleted_folders(self):
        system = System(); system.dir_bytes['ubuntu'] = 5 * MIB  # 10 + 5 < 30; arch is kept, its 40 MiB never count
        error = self.error('INVALID_REQUEST', self.handle, validate_request(system), system)
        self.assertEqual(error.message, 'Insufficient ESP space')
        system = System(); system.available = 30 * MIB; system.dir_bytes['ubuntu'] = 0
        self.assertEqual(self.handle(validate_request(system), system)[0], {'plan': expected_plan(freed=0)})

    def test_uuid_seen_elsewhere_or_unknown_keeps_the_folder(self):
        keep = [{'directory': 'Microsoft', 'kind': 'windows', 'action': 'keep'}, {'directory': 'arch', 'kind': 'linux', 'action': 'keep'},
                {'directory': 'ubuntu', 'kind': 'linux', 'action': 'keep'}]
        for setup in (lambda s: setattr(s, 'fs_unique', False),
                      lambda s: s.stubs.update(ubuntu={'kind': 'part', 'uuid': PART2_GUID}) or setattr(s, 'part_unique', False)):
            system = System(); setup(system); system.available = 64 * MIB
            self.assertEqual(self.handle(validate_request(system), system)[0], {'plan': expected_plan(leftovers=keep)})
        system = System(); system.stubs['ubuntu'] = {'kind': 'part', 'uuid': PART2_GUID}
        self.assertEqual(self.handle(validate_request(system), system)[0], {'plan': expected_plan()})

    def test_windows_rules_use_candidate_rows(self):
        windows = {'system': {'kind': 'windows', 'name': 'Windows'}, 'fileSystem': 'ntfs', 'label': None}
        system = System(); system.second = windows; system.available = 64 * MIB
        plan = self.handle(validate_request(system), system)[0]['plan']
        self.assertEqual(plan['leftovers'][0], {'directory': 'Microsoft', 'kind': 'windows', 'action': 'keep'})  # Windows on #7 stays
        system = System(); system.second = windows; system.seventh = {'system': None}; system.available = 64 * MIB
        plan = self.handle(validate_request(system), system)[0]['plan']
        self.assertEqual(plan['leftovers'][0], {'directory': 'Microsoft', 'kind': 'windows', 'action': 'hide'})
        self.assertEqual(plan['replacedContent'], {'fileSystem': 'ntfs', 'fsUuid': UUID2})

    def test_linked_boot_hides(self):
        system = System(); system.second = {'linkedBoot': '9f8e7d6c-1111-4222-8333-444455556666'}
        system.stubs['arch'] = {'kind': 'fs', 'uuid': '9f8e7d6c-1111-4222-8333-444455556666'}
        plan = self.handle(validate_request(system), system)[0]['plan']
        self.assertEqual(plan['leftovers'][1], {'directory': 'arch', 'kind': 'linux', 'action': 'hide'})

    def test_fedora_of_the_replaced_system_is_hidden_not_refused(self):
        # A previous Ro-ASD/Fedora on N: its EFI/fedora is rewritten by the install.
        fedora = system_row('fedora', 'shimx64.efi', label='Fedora Linux')
        system = System(); system.systems = legacy.systems_output([fedora, WINDOWS])
        system.stubs = {'fedora': {'kind': 'fs', 'uuid': UUID2}}; system.available = 64 * MIB
        hide = [{'directory': 'Microsoft', 'kind': 'windows', 'action': 'keep'},
                {'directory': 'fedora', 'kind': 'linux', 'action': 'hide'}]
        plan = self.handle(validate_request(system), system)[0]['plan']
        self.assertEqual(plan, expected_plan(leftovers=hide))
        result, backend = self.handle(install_request(system, plan), system)
        self.assertEqual(result, {'installed': True})
        payload = json.loads(helper.backend_payload(*backend.call_args.args[:2]))
        self.assertEqual(payload['retainedSystems'], [WINDOWS])

    def test_fedora_is_hidden_only_with_unique_evidence(self):
        # Hide lets the install rewrite EFI/fedora: never without proof that the
        # stub's UUID is N's alone. Seen elsewhere or not measurable (the worker
        # reports False) -> keep.
        fedora = system_row('fedora', 'shimx64.efi', label='Fedora Linux')
        keep = [{'directory': 'Microsoft', 'kind': 'windows', 'action': 'keep'},
                {'directory': 'fedora', 'kind': 'linux', 'action': 'keep'}]
        cases = [
            lambda s: setattr(s, 'fs_unique', False),
            lambda s: s.stubs.update(fedora={'kind': 'part', 'uuid': PART2_GUID}) or setattr(s, 'part_unique', False),
            # Stub on N's separate /boot (linkedBoot) that no partition of this disk holds.
            lambda s: setattr(s, 'second', {'linkedBoot': BOOT_UUID}) or s.stubs.update(fedora={'kind': 'fs', 'uuid': BOOT_UUID}),
        ]
        for index, setup in enumerate(cases):
            system = System(); system.systems = legacy.systems_output([fedora, WINDOWS])
            system.stubs = {'fedora': {'kind': 'fs', 'uuid': UUID2}}; system.available = 64 * MIB
            setup(system)
            with self.subTest(case=index):
                plan = self.handle(validate_request(system), system)[0]['plan']
                self.assertEqual(plan['leftovers'], keep)
        system = System(); system.systems = legacy.systems_output([fedora, WINDOWS])
        system.stubs = {'fedora': {'kind': 'part', 'uuid': PART2_GUID}}; system.available = 64 * MIB
        plan = self.handle(validate_request(system), system)[0]['plan']
        self.assertEqual(plan['leftovers'][1], {'directory': 'fedora', 'kind': 'linux', 'action': 'hide'})

    def linked(self):
        """Ro-ASD's own default layout: EFI/fedora names #7, the separate /boot of the root on #2."""
        fedora = system_row('fedora', 'shimx64.efi', label='Ro-ASD')
        system = System(); system.systems = legacy.systems_output([fedora, WINDOWS]); system.available = 64 * MIB
        system.second = {'linkedBoot': BOOT_UUID}
        system.seventh = {'fileSystem': 'ext4', 'fsUuid': BOOT_UUID, 'system': None, 'label': 'RoASD_Boot'}
        system.stubs = {'fedora': {'kind': 'fs', 'uuid': BOOT_UUID}}
        system.boot_evidence = {'tableFingerprint': system.snapshot['tableFingerprint'],
                                'boot': {'fsUuid': BOOT_UUID, 'fsUnique': True, 'partUnique': True}, 'roots': [UUID2],
                                'needsRecovery': False, 'loaders': []}
        return system

    def fedora_action(self, system):
        plan = self.handle(validate_request(system), system)[0]['plan']
        return plan, next(r['action'] for r in plan['leftovers'] if r['directory'] == 'fedora')

    def test_fedora_behind_the_replaced_systems_own_boot_is_hidden(self):
        system = self.linked()
        plan, action = self.fedora_action(system)
        self.assertEqual(action, 'hide')
        self.assertIn(('boot', {'boot': 7}), system.calls)
        # The old /boot is not part of the plan: only N changes, a new /boot is made inside its range.
        self.assertEqual((plan['replaced']['number'], plan['root']['number']), (2, 2))
        self.assertNotIn(7, (plan['boot']['number'], plan['esp']['number']))
        result, backend = self.handle(install_request(system, plan), system)
        self.assertEqual(result, {'installed': True})
        payload = json.loads(helper.backend_payload(*backend.call_args.args[:2]))
        self.assertEqual(payload['retainedSystems'], [WINDOWS])

    def test_fedora_behind_a_boot_that_is_not_proven_is_kept(self):
        OTHER = '7c7c7c7c-1111-4222-8333-444455556666'
        cases = {
            'boot UUID elsewhere too': lambda s: s.boot_evidence['boot'].update(fsUnique=False),
            'boot truthy, not True': lambda s: s.boot_evidence['boot'].update(fsUnique=1),
            'another boot file system': lambda s: s.boot_evidence['boot'].update(fsUuid=OTHER),
            'root UUID elsewhere too': lambda s: setattr(s, 'fs_unique', False),
            'entries of a second system': lambda s: s.boot_evidence.update(roots=sorted([UUID2, OTHER])),
            'entries of another system only': lambda s: s.boot_evidence.update(roots=[OTHER]),
            'entries not proven': lambda s: s.boot_evidence.update(roots=None),
            'no entries': lambda s: s.boot_evidence.update(roots=[]),
            'odd answer': lambda s: setattr(s, 'boot_evidence', {'roots': [UUID2]}),
            'not an answer': lambda s: setattr(s, 'boot_evidence', None),
            'unreadable': lambda s: setattr(s, 'boot_evidence', helper.HelperError('AMBIGUOUS_TOPOLOGY', 'x')),
            'timeout': lambda s: setattr(s, 'boot_evidence', helper.HelperError('SYSTEM_ERROR', 'x')),
            'another system shares it': lambda s: s.seventh.update(linkedBoot=BOOT_UUID),
            'boot not on this disk': lambda s: s.seventh.update(fsUuid=OTHER),
            'stub names a third partition': lambda s: s.stubs.update(fedora={'kind': 'fs', 'uuid': OTHER}),
            'stub by partition GUID': lambda s: s.stubs.update(fedora={'kind': 'part', 'uuid': '44444444-4444-4444-4444-444444444444'}),
            'stub reads another menu': lambda s: s.other_menu.add('fedora'),
            'no stub': lambda s: s.stubs.clear(),
            'the root names no /boot': lambda s: s.second.update(linkedBoot=None),
        }
        for name, change in cases.items():
            with self.subTest(case=name):
                system = self.linked(); change(system)
                self.assertEqual(self.fedora_action(system)[1], 'keep')

    def test_loaders_in_the_old_menu_must_be_in_the_scan(self):
        esp = WINDOWS['espUuid'].lower()
        def action(*loaders):
            system = self.linked(); system.boot_evidence['loaders'] = list(loaders)
            return self.fedora_action(system)[1]
        self.assertEqual(action([esp, 'microsoft']), 'hide')
        # Not found by the scan (an MBR disk, an unreadable ESP): the new menu would not list it.
        for loaders in ([[esp, 'microsoft'], [esp, 'ubuntu']], [['9999-9999', 'microsoft']], [['', 'microsoft']], ['x'], [[esp]], [None]):
            with self.subTest(loaders=loaders):
                self.assertEqual(action(*loaders), 'keep')
        system = self.linked(); del system.boot_evidence['loaders']
        self.assertEqual(self.fedora_action(system)[1], 'keep')

    def test_the_boot_is_a_third_partition(self):
        # The worker would call any of these proven: the helper must not even ask about the ESP or the replaced partition.
        system = self.linked(); s = system.snapshot; device = SimpleNamespace(path='/dev/vda')
        rows = candidates(s, {'linkedBoot': BOOT_UUID}, {'fsUuid': BOOT_UUID})['candidates']
        root = next(r for r in rows if r['number'] == 2); esp = next(r for r in rows if r['number'] == 1); boot = next(r for r in rows if r['number'] == 7)
        proven = lambda: helper.replaced_boot_proven(system, device, s, rows, root, 1, [])
        self.assertTrue(proven())
        for name, holder in {'the ESP': esp, 'the replaced partition': root}.items():
            with self.subTest(name):
                saved = [(r, r['fsUuid']) for r in rows]; system.calls = []
                boot['fsUuid'] = None; holder['fsUuid'] = BOOT_UUID
                if holder is root:
                    system.boot_evidence['roots'] = [BOOT_UUID]
                self.assertFalse(proven()); self.assertNotIn('boot', system.calls)
                for r, value in saved:
                    r['fsUuid'] = value
                system.boot_evidence['roots'] = [UUID2]
        self.assertTrue(proven())

    def test_boot_proof_is_repeated_at_install_and_table_changes_stop_it(self):
        system = self.linked(); plan, _ = self.fedora_action(system)
        system.boot_evidence['roots'] = None
        self.error('DEVICE_CHANGED', self.handle, install_request(system, plan), system)
        system = self.linked(); system.boot_evidence['tableFingerprint'] = 'b' * 64
        self.error('DEVICE_CHANGED', self.handle, validate_request(system), system)
        system = self.linked(); system.boot_evidence = helper.HelperError('DEVICE_CHANGED', 'x')
        self.error('DEVICE_CHANGED', self.handle, validate_request(system), system)

    def test_a_boot_that_was_not_unmounted_cleanly_is_refused_with_its_own_message(self):
        message = 'The old /boot was not unmounted cleanly.'
        dart = (Path(__file__).resolve().parents[2] / 'lib/widgets/helper_error_text.dart').read_text()
        self.assertIn("case '%s':" % message, dart)
        dirty = lambda s: s.boot_evidence.update(roots=None, needsRecovery=True)
        system = self.linked(); plan, _ = self.fedora_action(system); dirty(system)
        self.assertEqual(self.error('INVALID_REQUEST', self.handle, validate_request(system), system).message, message)
        # Dirty since the approval: the disk changed.
        self.error('DEVICE_CHANGED', self.handle, install_request(system, plan), system)
        # Entries that look proven change nothing, and an odd answer is no proof.
        system = self.linked(); system.boot_evidence['needsRecovery'] = True
        self.error('INVALID_REQUEST', self.handle, validate_request(system), system)
        for odd in (None, 0, 'no'):
            system = self.linked(); system.boot_evidence['needsRecovery'] = odd
            self.assertEqual(self.fedora_action(system)[1], 'keep')
        system = self.linked(); del system.boot_evidence['needsRecovery']
        self.assertEqual(self.fedora_action(system)[1], 'keep')
        # Another file system than the linked one: starting the old system would not help.
        system = self.linked(); dirty(system); system.boot_evidence['boot']['fsUnique'] = False
        self.assertEqual(self.fedora_action(system)[1], 'keep')

    def test_new_esp_when_disk_has_none(self):
        system = System(esp=False)
        result, _ = self.handle(validate_request(system), system)
        self.assertEqual(result, {'plan': expected_plan(esp=False)})
        self.assertIn(('evidence', {'replaced': 2, 'esp': None, 'directories': []}), system.calls)

    def test_refusals(self):
        system = System(); system.second = {'replaceable': False, 'reason': 'busy'}
        self.assertEqual(self.error('INVALID_REQUEST', self.handle, validate_request(system), system).message, 'Partition is not replaceable.')
        system = System()
        self.error('INVALID_REQUEST', self.handle, validate_request(system, number=7, replace={'number': 7, 'partitionGuid': '44444444-4444-4444-4444-444444444444', 'fsUuid': '0123456789abcdef'}), system)
        self.error('INVALID_REQUEST', self.handle, validate_request(system, replace={'number': 9, 'partitionGuid': PART2_GUID, 'fsUuid': UUID2}), system)
        self.error('INVALID_REQUEST', self.handle, validate_request(system, replace={'number': 1, 'partitionGuid': ESP_GUID, 'fsUuid': None}), system)
        system = System(); system.snapshot['partitions'][2]['typeGuid'] = ESP
        self.assertEqual(self.error('INVALID_REQUEST', self.handle, validate_request(system), system).message, 'Ambiguous ESP')
        for change in ({'fsUuid': '1234-abcd'}, {'partitionGuid': '99999999-9999-4999-8999-999999999999'}):
            system = System(); data = validate_request(system); data['replace'].update(change)
            self.error('DEVICE_CHANGED', self.handle, data, system)
        system = System(); system.evidence_uuid = '1234-abcd'
        self.error('DEVICE_CHANGED', self.handle, validate_request(system), system)
        system = System()
        self.error('DEVICE_CHANGED', self.handle, validate_request(system, systemsFingerprint='f' * 64), system)
        self.assertNotIn('candidates', system.calls)
        system = System(); system.after[('evidence', 1)] = [lambda s: s.snapshot.update(tableFingerprint='b' * 64)]
        self.error('DEVICE_CHANGED', self.handle, validate_request(system), system)
        system = System()
        with mock.patch.object(helper, 'live_medium_disks', return_value=({'/dev/vda'}, set())):
            self.error('UNSAFE_DEVICE', self.handle, validate_request(system), system)
        self.assertNotIn('candidates', system.calls)

    def test_evidence_is_never_trusted(self):
        system = System()
        good = system.replace_evidence(SimpleNamespace(path='/dev/vda'), {'replaced': 2, 'esp': 1, 'directories': ['arch', 'ubuntu']})
        request = {'replaced': 2, 'esp': 1, 'directories': ['arch', 'ubuntu']}
        self.assertEqual(helper.normalize_replace_evidence(good, system.snapshot, request), good)
        bad = []
        for mutate in (lambda v: v.update(extra=1), lambda v: v.update(tableFingerprint='x'), lambda v: v.update(replaced=None),
                       lambda v: v.update(esp=None), lambda v: v['replaced'].update(fsUnique=1), lambda v: v['replaced'].update(fsUuid='ZZ'),
                       lambda v: v['esp'].update(availableBytes=-1), lambda v: v['esp'].update(requiredBytes=True),
                       lambda v: v['esp'].update(requiredBytes=MIB), lambda v: v['esp']['directories'].pop(),
                       lambda v: v['esp']['directories'].reverse(), lambda v: v['esp']['directories'][0].update(bytes=-1),
                       lambda v: v['esp']['directories'][1].update(stub={'kind': 'disk', 'uuid': UUID2}),
                       lambda v: v['esp']['directories'][1].update(stub={'kind': 'fs', 'uuid': 'A;B'}),
                       lambda v: v['esp']['directories'][1].update(stub=['fs', UUID2]),
                       lambda v: v['esp']['directories'][0].update(directory='ubuntu')):
            value = copy.deepcopy(good); mutate(value); bad.append(value)
        for value in bad + [None, []]:
            with self.subTest(value=value):
                self.assertRaises(ValueError, helper.normalize_replace_evidence, value, system.snapshot, request)
        system.replace_evidence = lambda device, request: bad[0]
        self.error('AMBIGUOUS_TOPOLOGY', self.handle, validate_request(system), system)


class InstallTests(Base):
    def test_admission_payload_and_retained_systems(self):
        for esp in (True, False):
            system = System(esp)
            result, backend = self.handle(install_request(system), system)
            self.assertEqual(result, {'installed': True})
            effective, device = backend.call_args.args[:2]
            approval = effective.confirmed_plan
            self.assertEqual(approval['intent'], expected_plan(esp=esp))
            self.assertEqual(approval['preservationFingerprint'], 'c' * 64)
            roles = ['boot', 'root'] if esp else ['esp', 'boot', 'root']
            self.assertEqual(sorted(approval['allocationGuids']), sorted(roles))
            used = {p['partitionGuid'] for p in system.snapshot['partitions']}
            self.assertFalse(used & set(approval['allocationGuids'].values()))
            self.assertIn(('slots', [2, 3] if esp else [2, 1, 3]), system.calls)
            self.assertEqual(effective.source_snapshot, system.snapshot)
            payload = json.loads(helper.backend_payload(effective, device))
            self.assertEqual(payload['operation'], 'install-replace')
            self.assertEqual(payload['confirmedPlan'], approval)
            # Deleted (ubuntu on this ESP) and hidden folders leave the menu; kept ones and other disks stay.
            self.assertEqual(payload['retainedSystems'], [WINDOWS, ARCH, ELSEWHERE] if esp else [ELSEWHERE])
            self.assertEqual(payload['bootMenu'], 'visible')
            self.assertLessEqual(len(helper.backend_payload(effective, device)), helper.MAX_MESSAGE_BYTES)

    def test_hidden_systems_are_not_retained(self):
        system = System(); system.second = {'linkedBoot': '9f8e7d6c-1111-4222-8333-444455556666'}
        system.stubs['arch'] = {'kind': 'fs', 'uuid': '9f8e7d6c-1111-4222-8333-444455556666'}
        plan = expected_plan(leftovers=[{'directory': 'Microsoft', 'kind': 'windows', 'action': 'keep'},
                                        {'directory': 'arch', 'kind': 'linux', 'action': 'hide'},
                                        {'directory': 'ubuntu', 'kind': 'linux', 'action': 'delete'}])
        _, backend = self.handle(install_request(system, plan), system)
        payload = json.loads(helper.backend_payload(*backend.call_args.args[:2]))
        self.assertEqual(payload['retainedSystems'], [WINDOWS, ELSEWHERE])
        request = helper.Request('install-replace', '/dev/vda', protocol_version=2,
                                 confirmed_plan={'intent': dict(plan, leftovers=[dict(r, action='hide') for r in plan['leftovers']])})
        scan = legacy.systems_output([UBUNTU, WINDOWS, ARCH])
        self.assertEqual(helper.bind_retained(request, scan, 'replace').boot_menu, 'hidden')
        scan = legacy.systems_output([UBUNTU], [{'disk': '/dev/vda', 'partitionNumber': 9}])
        self.assertEqual(helper.bind_retained(request, scan, 'replace').boot_menu, 'visible')

    def test_changes_since_confirmation_are_device_changed(self):
        # Review Focus 3: table, candidate identity or leftovers differ -> nothing reaches the backend.
        setups = {
            'table': lambda s: s.snapshot.update(tableFingerprint='b' * 64),
            'fsUuid': lambda s: (s.second.update(fsUuid='1234-abcd'), setattr(s, 'evidence_uuid', '1234-abcd')),
            'fileSystem': lambda s: s.second.update(fileSystem='xfs'),
            'partitionGuid': lambda s: s.snapshot['partitions'][1].update(partitionGuid='99999999-9999-4999-8999-999999999999'),
            'range': lambda s: s.snapshot['partitions'][1].update(endSector=s.snapshot['partitions'][1]['endSector'] - 2048),
            'leftovers': lambda s: (s.stubs.clear(), setattr(s, 'available', 64 * MIB)),
            'uniqueness': lambda s: (setattr(s, 'fs_unique', False), setattr(s, 'available', 64 * MIB)),
            'windows': lambda s: (s.second.update(system={'kind': 'windows', 'name': 'Windows'}), s.seventh.update(system=None)),
        }
        for name, setup in setups.items():
            with self.subTest(change=name):
                system = System(); data = install_request(system); setup(system)
                self.error('DEVICE_CHANGED', self.handle, data, system)
        system = System(); data = install_request(system); system.systems = legacy.systems_output([UBUNTU])
        self.error('DEVICE_CHANGED', self.handle, data, system)
        self.assertNotIn('candidates', system.calls)

    def test_not_replaceable_or_live_is_refused(self):
        system = System(); data = install_request(system); system.second = {'replaceable': False, 'reason': 'busy'}
        self.error('INVALID_REQUEST', self.handle, data, system)
        system = System()
        with mock.patch.object(helper, 'live_medium_disks', return_value=(set(), {'/dev/vda'})):
            self.error('UNSAFE_DEVICE', self.handle, install_request(system), system)
        self.assertNotIn('candidates', system.calls)

    def test_uuid_collision_is_rejected_before_backend(self):
        system = System()
        with mock.patch.object(helper.os, 'geteuid', return_value=0), mock.patch.object(helper, 'InstallerLock'), \
             mock.patch.object(helper.uuid, 'uuid4', return_value=uuid.UUID(PART2_GUID)), mock.patch.object(helper, 'run_backend') as backend:
            self.error('SYSTEM_ERROR', helper.handle, self.parse(install_request(system)), system)
            backend.assert_not_called()

    def run_child(self, system, data=None):
        body = legacy.BackendBridgeTests.prefix + '''
assert request['operation']=='install-replace'
assert request['confirmedPlan']['intent']['mode']=='replace'
print(json.dumps({'protocolVersion':1,'type':'ready','confirmedPlan':request['confirmedPlan']}),flush=True)
gate=json.loads(sys.stdin.readline())
assert gate['confirmedPlan']==request['confirmedPlan']
print(json.dumps({'protocolVersion':1,'type':'result','ok':True,'code':'OK'}),flush=True)
'''
        with tempfile.TemporaryDirectory() as td:
            path = Path(td) / 'backend.py'; path.write_text(body)
            with mock.patch.object(helper.os, 'geteuid', return_value=0), mock.patch.object(helper, 'InstallerLock') as lock, \
                 mock.patch.object(helper, 'BACKEND_ARGV', (sys.executable, '-I', str(path))), \
                 mock.patch.object(helper.uuid, 'uuid4', side_effect=[uuid.UUID(int=n) for n in range(1, 9)]):
                lock.return_value.__enter__.return_value.fd = None
                try:
                    return helper.handle(self.parse(data or install_request(system)), system)
                finally:
                    self.assertFalse(hasattr(system, 'lease_fd'))

    def test_ready_gate_repeats_every_check(self):
        system = System()
        self.assertEqual(self.run_child(system), {'installed': True})
        for name in ('candidates', 'evidence'):
            self.assertEqual(system.calls.count(name), 2)
        self.assertEqual(len(system.system_probes), 2)
        self.assertEqual([c for c in system.calls if isinstance(c, tuple) and c[0] == 'slots'], [('slots', [2, 3])] * 2)

    def test_ready_gate_refuses_changes(self):
        changes = {
            ('candidates', 2): lambda s: s.second.update(fsUuid='1234-abcd'),
            ('evidence', 2): lambda s: s.stubs.clear(),
            ('gpt', 3): lambda s: s.snapshot.update(tableFingerprint='b' * 64),
        }
        for key, change in changes.items():
            with self.subTest(change=key):
                system = System(); system.available = 64 * MIB; system.after[key] = [change]
                self.error('DEVICE_CHANGED', self.run_child, system)
        system = System(); system.after[('candidates', 1)] = [lambda s: setattr(s, 'systems', legacy.systems_output([UBUNTU]))]
        self.error('DEVICE_CHANGED', self.run_child, system)


class BootRecoveryTests(unittest.TestCase):
    def state(self, kind, image):
        fd = os.open(image, os.O_RDONLY)
        try:
            return worker.boot_needs_recovery(kind, fd)
        finally:
            os.close(fd)

    def test_real_ext4(self):
        import subprocess
        with tempfile.TemporaryDirectory() as td:
            image = Path(td) / 'boot.img'; image.touch(); os.truncate(image, 64 * MIB)
            subprocess.run(['mkfs.ext4', '-q', '-F', str(image)], check=True, capture_output=True)
            self.assertIs(self.state('ext4', image), False)
            subprocess.run(['debugfs', '-w', '-R', 'feature needs_recovery', str(image)], check=True, capture_output=True)
            self.assertIs(self.state('ext4', image), True)
            image.write_bytes(bytes(MIB))
            self.assertIsNone(self.state('ext4', image))

    def test_btrfs_and_xfs(self):
        linuxfs = worker.linuxfs_module()
        patch = mock.patch.object(worker, 'linuxfs_module', return_value=linuxfs); patch.start(); self.addCleanup(patch.stop)
        for effect, want in ((None, False), (linuxfs.LinuxFsRefusal('dirty'), True),
                             (linuxfs.LinuxFsRefusal('multi_device'), None), (ValueError('x'), None), (OSError('x'), None)):
            with self.subTest(effect=effect), mock.patch.object(linuxfs, 'btrfs_super', side_effect=effect):
                self.assertIs(worker.boot_needs_recovery('btrfs', 9), want)
        for verdict, want in (('clean', False), ('unclean', True), ('timeout', None), ('error', None)):
            with self.subTest(verdict=verdict), mock.patch.object(linuxfs, 'xfs_clean', return_value=(verdict, '')):
                self.assertIs(worker.boot_needs_recovery('xfs', 9), want)


class TransportTests(Base):
    def test_workers_run_in_a_private_mount_namespace_with_their_hard_limits(self):
        self.assertEqual(helper.REPLACE_ARGV, ('/usr/bin/unshare', '--mount', '--propagation', 'private',
                                               '/usr/bin/python3', '-I', '/usr/libexec/ro_installer_manual.py'))
        device = helper.Device('/dev/vda', '252:0', 274877906944, 11, '/sys/mock/vda')
        system = helper.System()
        with mock.patch.object(system, 'replace_worker', return_value={'x': 1}) as call:
            system.replace_candidates(device)
            system.replace_evidence(device, {'replaced': 2, 'esp': 1, 'directories': ['ubuntu']})
            system.replace_boot(device, {'boot': 7})
        public = json.dumps(device.public(), separators=(',', ':'))
        self.assertEqual(call.call_args_list[0].args, (('--replace-candidates', '/dev/vda', public), worker.REPLACE_CANDIDATES_HARD_LIMIT))
        self.assertEqual(call.call_args_list[1].args, (('--replace-evidence', '/dev/vda', public,
                                                         '{"replaced":2,"esp":1,"directories":["ubuntu"]}'), worker.ESP_EVIDENCE_HARD_LIMIT))
        self.assertEqual(call.call_args_list[2].args, (('--replace-boot', '/dev/vda', public, '{"boot":7}'), worker.ESP_EVIDENCE_HARD_LIMIT))
        self.assertEqual(worker.REPLACE_CANDIDATES_HARD_LIMIT, 30)

    def test_real_worker_transport_limits(self):
        with tempfile.TemporaryDirectory() as td:
            script = Path(td) / 'worker.py'
            def run(body, timeout=5):
                lease = os.open(td, os.O_RDONLY)
                try:
                    script.write_text('import json,os,sys\nLEASE=%d\n' % lease + body)
                    with mock.patch.object(helper, 'REPLACE_ARGV', (sys.executable, '-I', str(script))):
                        system = helper.System(); system.lease_fd = lease
                        return system.replace_worker(('--replace-candidates', '/dev/vda', '{}'), timeout)
                finally:
                    os.close(lease)
            value = run('assert sys.argv[1:]==["--replace-candidates","/dev/vda","{}"],sys.argv\nos.fstat(LEASE)\n'
                        'assert dict(os.environ)=={"PATH":"/usr/sbin:/usr/bin","LC_ALL":"C","HOME":"/root","RO_INSTALLER_LEASE_FD":str(LEASE)},dict(os.environ)\n'
                        'print(json.dumps({"ok":1}))\n')
            self.assertEqual(value, {'ok': 1})
            self.error('AMBIGUOUS_TOPOLOGY', run, 'sys.exit(2)\n')
            self.error('SYSTEM_ERROR', run, 'import time;time.sleep(5)\n', timeout=0.3)
            self.error('AMBIGUOUS_TOPOLOGY', run, 'sys.stdout.write("x"*8193)\n')
            self.error('AMBIGUOUS_TOPOLOGY', run, 'print("{")\n')
            self.error('AMBIGUOUS_TOPOLOGY', run, 'print(\'{"a":1,"a":2}\')\n')
            # The kill reaches the whole group, so a stuck mount child is stopped with the worker.
            marker = Path(td) / 'alive'
            self.error('SYSTEM_ERROR', run, 'import subprocess,time\nsubprocess.Popen([sys.executable,"-c","import time,pathlib;time.sleep(0.6);pathlib.Path(%r).write_text(\'x\')"])\ntime.sleep(5)\n' % str(marker), timeout=0.2)
            import time; time.sleep(0.8)
            self.assertFalse(marker.exists())


class EvidenceWorkerTests(unittest.TestCase):
    """--replace-evidence: mounts the ESP read-only in its own namespace, reads stubs and sizes, always unmounts."""
    def setUp(self):
        self.snapshot = snapshot(); self.log = []; self.mounted = {}; self.tree = {}
        self.signature = ('UUID=%s\nTYPE=ext4\nUSAGE=filesystem\n' % UUID2).encode()
        self.devices = {('UUID', UUID2): ['/dev/vda2'], ('PARTUUID', PART2_GUID): ['/dev/vda2']}
        self.recovery = False; self.mount_code = 0; self.umount_code = 0; self.drift = False; self.mount_number = '252:1'

    def tool(self, argv, timeout):
        self.log.append(argv)
        if argv[0] == worker.MOUNT:
            if self.mount_code:
                return self.mount_code, 'bad'
            target = argv[-1]
            for name, content in self.tree.items():
                path = Path(target) / name; path.parent.mkdir(parents=True, exist_ok=True); path.write_bytes(content)
            self.mounted[target] = True
            return 0, ''
        if argv[0] == worker.UMOUNT:
            if self.umount_code:
                return self.umount_code, 'busy'
            self.mounted.pop(argv[1])
            import shutil
            for child in Path(argv[1]).iterdir():
                shutil.rmtree(child)
            return 0, ''
        raise AssertionError(argv)

    @contextlib.contextmanager
    def opened(self, snapshot, binding):
        n = binding['number']; yield f'/dev/vda{n}', 100 + n, ()

    def probe(self, kind, fd, inherited, uuid=None):
        assert kind in ('signature', 'label') and fd == 102
        if kind == 'label':
            return b'ID_FS_LABEL_ENC=boot\n'
        return self.signature

    def run_worker(self, request, entry=None):
        calls = {'probe': 0}
        def probe_device(*args, **kwargs):
            calls['probe'] += 1
            value = copy.deepcopy(self.snapshot)
            if self.drift and calls['probe'] > 1:
                value['tableFingerprint'] = 'b' * 64
            return value
        with tempfile.TemporaryDirectory() as base, contextlib.ExitStack() as stack:
            os.chmod(base, 0o700)
            stack.enter_context(mock.patch.object(worker, 'REPLACE_MOUNT_BASE', base))
            stack.enter_context(mock.patch.object(worker, 'probe_device', side_effect=probe_device))
            stack.enter_context(mock.patch.object(worker, 'partition_descriptor', side_effect=lambda s, b, fd=None: (f'/dev/vda{b["number"]}', f'252:{b["number"]}')))
            stack.enter_context(mock.patch.object(worker, 'opened_partition', side_effect=self.opened))
            stack.enter_context(mock.patch.object(worker, 'run_probe', side_effect=self.probe))
            stack.enter_context(mock.patch.object(worker, 'run_tool', side_effect=self.tool))
            stack.enter_context(mock.patch.object(worker, 'boot_needs_recovery', side_effect=lambda kind, fd: self.recovery))
            stack.enter_context(mock.patch.object(worker, 'mount_matches', side_effect=lambda t, n: t in self.mounted and n == self.mount_number))
            stack.enter_context(mock.patch.object(worker, 'target_is_mounted', side_effect=lambda t: t in self.mounted))
            stack.enter_context(mock.patch.object(worker, 'devices_with', side_effect=lambda tag, value: self.devices.get((tag, value), [])))
            stack.enter_context(mock.patch.object(worker, 'esp_budget', side_effect=lambda fd, device: {
                'requiredBytes': 30 * MIB, 'availableBytes': 10 * MIB, 'sourceBytes': 1, 'fileCount': 2, 'clusterBytes': 4096, 'sufficient': False}))
            try:
                return (entry or worker.probe_replace_evidence)('/dev/vda', self.snapshot['device'], request)
            finally:
                self.leftover = list(Path(base).iterdir())
                if not self.umount_code:
                    self.assertEqual(self.mounted, {})

    def test_reads_stubs_sizes_budget_and_uniqueness(self):
        self.tree = {'EFI/ubuntu/grub.cfg': ("search.fs_uuid %s root\nset prefix=($root)'/boot/grub'\nconfigfile $prefix/grub.cfg\n" % UUID2).encode(),
                     'EFI/ubuntu/shimx64.efi': b'x' * 5000, 'EFI/arch/grubx64.efi': b'y' * 10}
        result = self.run_worker({'replaced': 2, 'esp': 1, 'directories': ['Microsoft', 'arch', 'ubuntu']})
        self.assertEqual(result, {'tableFingerprint': self.snapshot['tableFingerprint'],
                                  'replaced': {'fsUuid': UUID2, 'fsUnique': True, 'partUnique': True},
                                  'esp': {'availableBytes': 10 * MIB, 'requiredBytes': 30 * MIB, 'directories': [
                                      {'directory': 'Microsoft', 'stub': None, 'stubOnBoot': False, 'bytes': 0},
                                      {'directory': 'arch', 'stub': None, 'stubOnBoot': False, 'bytes': 4096},
                                      {'directory': 'ubuntu', 'stub': {'kind': 'fs', 'uuid': UUID2}, 'stubOnBoot': False, 'bytes': 3 * 4096}]}})
        mount = next(argv for argv in self.log if argv[0] == worker.MOUNT)
        self.assertEqual(mount[:5], (worker.MOUNT, '-t', 'vfat', '-o', 'ro,nosuid,nodev,noexec,noatime,umask=077'))
        self.assertEqual(mount[5:7], ('--', '/dev/vda1'))
        self.assertEqual(self.leftover, [])

    def test_uniqueness_needs_exactly_the_replaced_partition(self):
        for devices, fs, part in (({('UUID', UUID2): ['/dev/vda2', '/dev/sdb3'], ('PARTUUID', PART2_GUID): ['/dev/vda2']}, False, True),
                                  ({('UUID', UUID2): ['/dev/vda2'], ('PARTUUID', PART2_GUID): ['/dev/vda2', '/dev/sdc1']}, True, False),
                                  ({('UUID', UUID2): None, ('PARTUUID', PART2_GUID): None}, False, False),
                                  ({}, False, False)):
            self.devices = devices
            result = self.run_worker({'replaced': 2, 'esp': None, 'directories': []})
            self.assertEqual(result['replaced'], {'fsUuid': UUID2, 'fsUnique': fs, 'partUnique': part})
            self.assertIsNone(result['esp'])
        self.signature = b'TYPE=swap\nUSAGE=other\n'; self.devices = {('PARTUUID', PART2_GUID): ['/dev/vda2']}
        self.assertEqual(self.run_worker({'replaced': 2, 'esp': None, 'directories': []})['replaced'],
                         {'fsUuid': None, 'fsUnique': False, 'partUnique': True})

    def test_uuid_search_is_a_direct_blkid_probe(self):
        calls = []
        def tool(argv, timeout, output=False):
            calls.append((argv, timeout, output)); return answer
        for answer, expected in (((0, b'/dev/vda2\n'), ['/dev/vda2']), ((0, b'/dev/vda2\n/dev/sdb2\n'), ['/dev/vda2', '/dev/sdb2']),
                                 ((2, b''), []), ((None, b''), None), ((1, b'/dev/vda2\n'), None), ((0, b'\xff'), None),
                                 ((0, b'x' * 65537), None)):
            with mock.patch.object(worker, 'run_tool', side_effect=tool):
                self.assertEqual(worker.devices_with('UUID', UUID2.upper()), expected)
        self.assertEqual(calls[0], (('/usr/sbin/blkid', '-c', '/dev/null', '-t', 'UUID=' + UUID2.upper(), '-o', 'device'),
                                    worker.UNIQUE_TIMEOUT, True))
        for tag, value in (('LABEL', UUID2), ('UUID', 'a=b'), ('UUID', None), ('PARTUUID', 'x' * 40), ('UUID', UUID2 + ' x')):
            with self.assertRaises(ValueError):
                worker.devices_with(tag, value)

    def test_symlinked_or_odd_folder_counts_nothing(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td); (root / 'EFI/a').mkdir(parents=True); (root / 'EFI/a/f').write_bytes(b'x' * 10)
            os.symlink('/etc/passwd', root / 'EFI/a/link')
            (root / 'EFI/b').mkdir(); (root / 'EFI/b/f').write_bytes(b'x' * 4097)
            os.symlink(root / 'EFI/b', root / 'EFI/c')
            fd = os.open(td, os.O_RDONLY | os.O_DIRECTORY)
            try:
                self.assertEqual(worker.leftover_bytes(fd, 'a', 4096), 0)
                self.assertEqual(worker.leftover_bytes(fd, 'B', 4096), 8192)
                self.assertEqual(worker.leftover_bytes(fd, 'c', 4096), 0)
                self.assertEqual(worker.leftover_bytes(fd, 'missing', 4096), 0)
            finally:
                os.close(fd)

    def test_failures_never_leave_a_mount(self):
        self.mount_code = 32
        with self.assertRaises(ValueError):
            self.run_worker({'replaced': None, 'esp': 1, 'directories': []})
        self.assertFalse(any(argv[0] == worker.UMOUNT for argv in self.log) and self.mounted)
        self.mount_code = 0; self.drift = True
        with self.assertRaises(ValueError):
            self.run_worker({'replaced': None, 'esp': 1, 'directories': []})
        self.assertTrue(any(argv[0] == worker.UMOUNT for argv in self.log))
        self.drift = False; self.umount_code = 1; self.log = []
        with self.assertRaises(SystemExit):
            self.run_worker({'replaced': None, 'esp': 1, 'directories': []})
        self.mounted.clear()

    def test_request_is_strict(self):
        for request in (None, {}, {'replaced': 2, 'esp': 1}, {'replaced': True, 'esp': None, 'directories': []},
                        {'replaced': None, 'esp': 7, 'directories': []},  # not an ESP
                        {'replaced': 5, 'esp': None, 'directories': []},  # absent
                        {'replaced': None, 'esp': None, 'directories': ['ubuntu']},
                        {'replaced': None, 'esp': 1, 'directories': ['b', 'a']},
                        {'replaced': None, 'esp': 1, 'directories': ['a', 'a']},
                        {'replaced': None, 'esp': 1, 'directories': ['..']},
                        {'replaced': None, 'esp': 1, 'directories': ['a/b']},
                        {'replaced': None, 'esp': 1, 'directories': ['d%02d' % i for i in range(17)]}):
            with self.subTest(request=request), self.assertRaises((ValueError, TypeError, KeyError)):
                self.run_worker(request)

    def boot(self, tree, **request):
        self.tree = tree; self.mount_number = '252:2'
        return self.run_worker({'boot': 2, **request}, worker.probe_replace_boot)

    OTHER_SYSTEM = '7c1e3a52-5d7e-4c9a-8d21-9a4c7e5b1f31'
    # The grub.cfg of a real Ro-ASD install (3.1.0, a VM) with this file's UUIDs.
    MENU = (Path(__file__).resolve().parents[1] / 'fixtures/grub/ro-asd-grub.cfg').read_text().replace(
        '@ROOT@', BOOT_UUID).replace('@BOOT@', UUID2).encode()

    def test_a_boot_with_a_pending_journal_is_not_read(self):
        good = {'loader/entries/a.conf': b'options root=UUID=%s ro\n' % BOOT_UUID.encode(), 'grub2/grub.cfg': self.MENU}
        for recovery, want in ((False, ([BOOT_UUID], False)), (True, (None, True)), (None, (None, False))):
            with self.subTest(recovery=recovery):
                self.recovery = recovery
                result = self.boot(good)
                self.assertEqual((result['roots'], result['needsRecovery']), want)

    def test_the_boot_menu_must_start_no_other_system(self):
        # Review: a second Linux that only this menu starts (os-prober, 40_custom) would lose its way to boot.
        env = b'# GRUB Environment Block\nboot_success=1\n'
        good = {'loader/entries/a.conf': b'options root=UUID=%s ro\n' % BOOT_UUID.encode(),
                'grub2/grub.cfg': self.MENU, 'grub2/grubenv': env}
        self.assertEqual(self.boot(good)['roots'], [BOOT_UUID])
        windows = (b"menuentry 'Windows' --class windows --class os --id ro-os-%s {\n\tinsmod part_gpt\n\tinsmod fat\n\tunset ro_esp\n"
                   b"\tsearch --no-floppy --fs-uuid --set=ro_esp 1234-ABCD\n\tchainloader ($ro_esp)/EFI/Microsoft/Boot/bootmgfw.efi\n}\n"
                   % self.OTHER_SYSTEM.encode())
        for name, tree in {'Windows, by its own loader': {'grub2/grub.cfg': self.MENU + windows},
                           'password file': {'grub2/user.cfg': b'GRUB2_PASSWORD=grub.pbkdf2.sha512.10000.AB.CD\n'},
                           'empty custom.cfg': {'grub2/custom.cfg': b'# nothing\n'}}.items():
            with self.subTest(name):
                self.assertEqual(self.boot({**good, **tree})['roots'], [BOOT_UUID])
        prober = b"menuentry 'Fedora 42' {\n\tsearch --no-floppy --fs-uuid --set=root %s\n\tlinux /vmlinuz root=UUID=%s ro\n}\n"
        refused = {
            'os-prober entry': {'grub2/grub.cfg': self.MENU + prober % (self.OTHER_SYSTEM.encode(), self.OTHER_SYSTEM.encode())},
            'entry by device': {'grub2/grub.cfg': self.MENU + b"menuentry 'x' {\n linux /vmlinuz root=/dev/mapper/vg-root\n}\n"},
            'on one line': {'grub2/grub.cfg': self.MENU + b"menuentry 'x' { linux /vmlinuz root=/dev/sdb1; }\n"},
            'custom.cfg entry': {'grub2/custom.cfg': b"menuentry 'x' {\n linuxefi /vmlinuz\n}\n"},
            'other menu': {'grub2/custom.cfg': b'menuentry x {\n configfile (hd1,gpt2)/grub2/grub.cfg\n}\n'},
            'other script': {'grub2/custom.cfg': b'source /extra.cfg\n'},
            'chainloaded boot sector': {'grub2/custom.cfg': b'menuentry x {\n chainloader +1\n}\n'},
            'chainloaded EFI/fedora': {'grub2/custom.cfg': b'menuentry x {\n chainloader ($e)/EFI/fedora/shimx64.efi\n}\n'},
            'entries of another file system': {'grub2/grub.cfg': self.MENU.replace(UUID2.encode(), self.OTHER_SYSTEM.encode())},
            'other BLS folder': {'grub2/grub.cfg': self.MENU + b'blscfg (hd1,gpt2)/loader/entries\n'},
            'blsdir': {'grub2/grubenv': env + b'blsdir=/x\n'},
            'environment moves the prefix': {'grub2/grubenv': env + b'prefix=(hd1,gpt2)/grub2\n'},
            'environment moves the root': {'grub2/grubenv': env + b'root=hd1,gpt2\n'},
            'environment in raw blocks': {'grub2/grubenv': env + b'env_block=512+1\n'},
            'environment with another root': {'grub2/grubenv': env + b'kernelopts=root=UUID=%s ro\n' % self.OTHER_SYSTEM.encode()},
            'environment continued': {'grub2/grubenv': env + b'a=b\\\nblsdir=/x\n'},
            'environment not text': {'grub2/grubenv': b'\xff'},
            'environment cut off': {'grub2/grubenv': env + b'#' * worker.READ_LIMIT},
            'user.cfg entry': {'grub2/user.cfg': b"menuentry 'x' {\n linux /vmlinuz\n}\n"},
            'user.cfg moves the entries': {'grub2/user.cfg': b'set blsdir=/x\n'},
            'too long': {'grub2/grub.cfg': self.MENU + b'#' * worker.MENU_LIMIT},
            'not text': {'grub2/custom.cfg': b'\xff\xfe'},
        }
        for name, tree in refused.items():
            with self.subTest(name):
                self.assertIsNone(self.boot({**good, **tree})['roots'])
        # A grubenv that is there but cannot be read: a directory, a link (older Fedora's points into the ESP).
        self.assertIsNone(self.boot({**{k: v for k, v in good.items() if k != 'grub2/grubenv'}, 'grub2/grubenv/x': b''})['roots'])
        del good['grub2/grubenv']
        self.assertEqual(self.boot(good)['roots'], [BOOT_UUID])  # none at all is fine
        del good['grub2/grub.cfg']
        self.assertIsNone(self.boot(good)['roots'])

    def test_unknown_menu_lines_are_refused(self):
        """menu_is_own is an allow list: each line alone, before the blscfg Fedora's menu ends with."""
        own = {UUID2, BOOT_UUID}; other = self.OTHER_SYSTEM
        # The end of Fedora's 10_linux; the echo keeps a device name in `text` away from its search.
        end = '\necho end\nsearch --no-floppy --fs-uuid --set=root %s\nblscfg\n' % UUID2
        verdict = lambda text: worker.menu_is_own((text + end).encode(), own, UUID2, set())
        entry = lambda text: "menuentry 'x' --class os {\n %s\n}" % text
        esp = 'search --no-floppy --fs-uuid --set=root 565B-AA82\n search --no-floppy --fs-uuid --set=ro_esp 565B-AA82\n '
        self.assertIs(worker.menu_is_own(self.MENU, own, UUID2, set()), True)
        accepted = ['', '# linux /x', 'set timeout=5', "GRUB2_PASSWORD='a'", 'search --no-floppy --fs-uuid --set=root ' + UUID2,
                    'search --no-floppy --fs-uuid --set=root --hint-efi=hd0,gpt2 ' + UUID2.upper(),
                    'search --no-floppy --fs-uuid --set=boot 565B-AA82', 'set kernelopts="root=UUID=%s ro"' % BOOT_UUID,
                    'if [ -f $prefix/custom.cfg ]; then source $prefix/custom.cfg; fi', 'echo "normal boot"; set a=b',
                    'menuentry "UEFI" $menuentry_id_option "f" { fwsetup; }',
                    entry('search --no-floppy --fs-uuid --set=root 565B-AA82\n chainloader /EFI/ubuntu/shimx64.efi'),
                    entry(esp + 'chainloader ($ro_esp)/EFI/MICROSOFT/Boot/BOOTMGFW.EFI'),
                    entry(esp + 'chainloader ($ro_esp)/EFI/systemd/systemd-bootx64.efi')]
        for text in accepted:
            with self.subTest(accepted=text):
                self.assertIs(verdict(text), True)
        refused = [
            # The review's list.
            'search --label --set=root boot_b', 'set root=(hd1,gpt2)', "set root='hd1,gpt2'", 'root=hd1,gpt2', 'search.fs_uuid %s root' % other,
            'search.fs_uuid %s root' % UUID2, 'search --file --set=root /vmlinuz', 'set root=(lvm/vg-boot)',
            'set u=%s\nsearch --fs-uuid --set=root $u' % other, 'search --no-floppy --fs-uuid --set=root 565B-AA82',
            'set prefix=(hd1,gpt2)/grub2\nsource $prefix/custom.cfg', 'set config_directory=(hd1,gpt2)/grub2',
            entry('kfreebsd /kernel'), entry('kopenbsd /bsd'), entry('xnu_kernel64 /mach_kernel'), 'uki', 'bls_import',
            entry('chainloader /EFI/BOOT/../fedora/shimx64.efi'), entry('chainloader /EFI/fedora/shimx64.efi'), entry('chainloader /EFI/fedora./shimx64.efi'),
            # Loaders the ESP scan does not list: they would be missing from the new menu.
            entry('chainloader /EFI/Linux/arch.efi'), entry('chainloader /EFI/arch/vmlinuz.efi'), entry('chainloader /EFI/BOOT/BOOTX64.EFI'),
            entry('chainloader /EFI/tools/shimx64.efi'), entry('chainloader /EFI/BOOT/grubx64.efi'), entry('chainloader (hd1,gpt1)/EFI/ubuntu/shimx64.efi'),
            entry('chainloader /EFI/Microsoft/grubx64.efi'), entry('chainloader /EFI/ubuntu/shimx64.efi extra'), 'chainloader /EFI/ubuntu/shimx64.efi',
            # Commands.
            'normal', 'normal /x.cfg', 'eval "x"', 'boot', '. /x.cfg', 'configfile /x.cfg', 'source /x.cfg', 'source $x/custom.cfg',
            entry('linux /vmlinuz'), entry('linux16 /vmlinuz'), entry('initrd /x'), entry('multiboot2 /xen'), 'unknown', '$cmd /vmlinuz',
            'linux\\\n16 /vmlinuz', 'echo a \\', 'echo a | boot', 'echo a && boot', 'echo "$(x)"', "echo 'open", 'echo a; boot', 'echo a\x0cb',
            'for x in a b; do echo; done', 'while true; do echo; done', 'submenu x {\n}', 'function blscfg {\n echo\n}', '}', 'if [ a ]; then', 'fi',
            'menuentry x {', 'menuentry x --source "linux /x"', 'menuentry $x {\n}', 'function load_video {\n linux /x\n}',
            'insmod /x/bls.mod', 'insmod $x', 'load_env -f /x', 'load_env -f $x', 'save_env -f /x a',
            # Where the entries and scripts are read, and what the entries are started with.
            'set blsdir=/x', 'blsdir=/x', 'blscfg /x', entry('blscfg'), 'set boot=hd1,gpt1', 'unset prefix', 'set env_block=(hd1)1+1',
            'set kernelopts="root=UUID=%s"' % other, 'set kernelopts="root=/dev/sdb1"', 'set tuned_params="root=UUID=%s"' % other,
            'set tuned_params="$x"', 'set a=ro\nset tuned_params="${a}ot=UUID=%s"' % other, 'set menuentry_id_option=--source=x',
            'search --no-floppy --fs-uuid --set=root ' + other, 'search --fs-uuid ' + UUID2, 'search --fs-uuid --set=prefix ' + UUID2,
            'search --part-uuid --set=root ' + UUID2, 'search --fs-uuid --set=root %s %s' % (UUID2, other), 'search --fs-uuid --label --set=root ' + UUID2]
        refused += ["echo '$x'", 'set a="${b}c"', 'menuentry x{\n}', 'menuentry x {echo\n}', 'set a=b c', 'set a', 'save_env', 'save_env -f $env_block',
                    'set kernelopts="root=UUID=%s x=%s"' % (BOOT_UUID, other), 'set kernelopts="x=%s"' % other, 'menuentry x --other {\n}', 'menuentry {\n}']
        refused += ['search --no-floppy --set=root ' + UUID2, entry('source $prefix/custom.cfg'), 'menuentry x {\n echo', 'function load_video {',
                    'function load_video {\n search --no-floppy --fs-uuid --set=root %s\n}' % UUID2]
        # A loader of a partition that this entry did not search by its UUID.
        refused += [entry('chainloader /EFI/ubuntu/shimx64.efi'), entry(esp + 'chainloader ($x)/EFI/ubuntu/shimx64.efi'),
                    entry(esp + 'set ro_esp=hd1,gpt1\n chainloader ($ro_esp)/EFI/ubuntu/shimx64.efi'),
                    entry(esp + 'unset ro_esp\n chainloader ($ro_esp)/EFI/ubuntu/shimx64.efi'),
                    entry(esp) + '\n' + entry('chainloader ($ro_esp)/EFI/ubuntu/shimx64.efi'),
                    entry('search --fs-uuid --set=root %s\n chainloader /EFI/ubuntu/shimx64.efi' % UUID2)]
        for text in refused:
            with self.subTest(refused=text):
                self.assertIs(verdict(text), False)
        # Every loader check above fails for its own reason, not for a missing search.
        for path in ('BOOT/../fedora/shimx64.efi', 'fedora/shimx64.efi', 'fedora./shimx64.efi', 'Linux/arch.efi', 'arch/vmlinuz.efi', 'BOOT/BOOTX64.EFI',
                     'tools/shimx64.efi', 'BOOT/grubx64.efi', 'Microsoft/grubx64.efi', 'ubuntu/shimx64.efi extra'):
            with self.subTest(loader=path):
                self.assertIs(verdict(entry(esp + 'chainloader /EFI/' + path)), False)
        environment = lambda text: worker.menu_environment_is_own(text.encode(), own)
        self.assertIs(environment('# GRUB Environment Block\n# WARNING: x\nboot_success=1\nsaved_entry=a-7.3\nx=\n####'), True)
        for text in ('a=b\\', 'a=$b', 'word', '=x', 'a b=c', '#x\nword', 'dev=hd1', 'menuentry_id_option=x'):
            with self.subTest(environment=text):
                self.assertIs(environment(text), False)

    def test_the_menu_of_a_sata_disk(self):
        # The grub.cfg of a real Ro-ASD install on /dev/sda (3.1.0, a VM with a SATA disk).
        menu = (Path(__file__).resolve().parents[1] / 'fixtures/grub/ro-asd-grub-sda.cfg').read_text().replace(
            '@ROOT@', BOOT_UUID).replace('@BOOT@', UUID2)
        self.assertEqual(menu.count("set root='hd0,gpt"), 3)
        tree = {'loader/entries/a.conf': b'options root=UUID=%s ro\n' % BOOT_UUID.encode()}
        result = self.boot({**tree, 'grub2/grub.cfg': menu.encode()})
        self.assertEqual((result['roots'], result['loaders']), ([BOOT_UUID], []))
        # os-prober's Windows entry, as 30_os-prober writes it for such a disk (not taken from a real one).
        search = '  search --no-floppy --fs-uuid --set=root --hint-bios=hd0,gpt1 --hint-efi=hd0,gpt1 --hint-baremetal=ahci0,gpt1  1234-ABCD\n'
        windows = ("menuentry 'Windows Boot Manager (on /dev/sda1)' --class windows --class os $menuentry_id_option 'osprober-efi-1234-ABCD' {\n"
                   "\tinsmod part_gpt\n\tinsmod fat\n\tset root='hd0,gpt1'\n\tif [ x$feature_platform_search_hint = xy ]; then\n\t" + search +
                   "\telse\n\t  search --no-floppy --fs-uuid --set=root 1234-ABCD\n\tfi\n\tchainloader /EFI/Microsoft/Boot/bootmgfw.efi\n}\n")
        begin = '### BEGIN /etc/grub.d/30_os-prober ###\n'
        self.assertEqual(menu.count(begin), 1)
        result = self.boot({**tree, 'grub2/grub.cfg': menu.replace(begin, begin + windows).encode()})
        self.assertEqual((result['roots'], result['loaders']), ([BOOT_UUID], [['1234-abcd', 'microsoft']]))
        # A device name that lost its search, and another system's Linux entry, are still refused.
        for bad in (menu.replace('--set=boot F22C-CC6B', '--set=root ' + BOOT_UUID), menu.replace("set boot='hd0,gpt1'", "set root='hd0,gpt1'"),
                    menu.replace(begin, begin + "menuentry 'x' {\n\tset root='hd0,gpt5'\n\tlinux /vmlinuz root=/dev/sda5\n}\n")):
            self.assertIsNone(self.boot({**tree, 'grub2/grub.cfg': bad.encode()})['roots'])

    def test_a_device_name_counts_only_with_its_search(self):
        """grub2-mkconfig on a /dev/sdX disk: "set root='hd0,gpt2'", then the search by UUID with and without hints."""
        own = {UUID2, BOOT_UUID}; esp = '565B-AA82'; loaders = set()
        verdict = lambda text: worker.menu_is_own(text.encode(), own, UUID2, loaders)
        hints = "--hint-ieee1275='ieee1275//disk@0,gpt2' --hint-bios=hd0,gpt2 --hint-efi=hd0,gpt2 --hint-baremetal=ahci0,gpt2 "
        def form(uuid, name='root', second=None, hints=hints):
            return ("if [ x$feature_platform_search_hint = xy ]; then\n  search --no-floppy --fs-uuid --set=%s %s %s\nelse\n"
                    "  search --no-floppy --fs-uuid --set=%s %s\nfi\n" % (name, hints, uuid, name, second or uuid))
        root = "set root='hd0,gpt2'\n"; boot = "set boot='hd0,gpt1'\n"; one = 'search --no-floppy --fs-uuid --set=root %s\n' % UUID2
        for text in (root + form(UUID2) + boot + form(esp, 'boot') + 'blscfg\n', form(UUID2) + 'blscfg\n', root + one + 'blscfg\n',
                     "set root='hd1,msdos1'\n" + form(BOOT_UUID) + root + form(UUID2) + 'blscfg\n'):
            with self.subTest(accepted=text):
                self.assertIs(verdict(text), True)
        windows = ("menuentry 'Windows Boot Manager (on /dev/sda1)' --class windows --class os $menuentry_id_option 'osprober-efi-%s' {\n"
                   "insmod part_gpt\ninsmod fat\nset root='hd0,gpt1'\n%schainloader /EFI/Microsoft/Boot/bootmgfw.efi\n}\n" % (esp, form(esp)))
        self.assertIs(verdict(root + form(UUID2) + 'blscfg\n' + windows), True)
        self.assertEqual(loaders, {(esp.lower(), 'microsoft')})
        for text in (root, root + 'blscfg\n', one + root + 'blscfg\n', one + root + 'echo\n' + one + 'blscfg\n', root + boot + one + form(esp, 'boot'),
                     root + form(esp, 'boot'), root + form(self.OTHER_SYSTEM), root + form(UUID2, second=self.OTHER_SYSTEM),
                     root + form(UUID2, second=BOOT_UUID), root + form(UUID2).replace('else\n', 'else\nblscfg\n'),
                     root + form(UUID2).replace('platform', 'other'), root + 'if [ a ]; then\n' + one + 'fi\nblscfg\n',
                     "set root='hd0,gpt2/x'\n" + one, "set root='(hd0,gpt2)'\n" + one, "set root='lvm/vg-boot'\n" + one, "set prefix='hd0,gpt2'\n" + one,
                     "root='hd0,gpt2'\n" + one + 'blscfg\n', windows.replace(form(esp), ''),
                     # blscfg reads the entries of $root: only this /boot, searched last and for certain.
                     'blscfg\n', 'search --no-floppy --fs-uuid --set=boot %s\nblscfg\n' % esp, form(BOOT_UUID) + 'blscfg\n',
                     one + form(BOOT_UUID) + 'blscfg\n', 'if [ a ]; then\n' + one + 'fi\nblscfg\n', one + 'if [ a ]; then\n' + form(BOOT_UUID) + 'fi\nblscfg\n',
                     one + 'source $prefix/custom.cfg\nblscfg\n', "menuentry 'x' {\n" + one + '}\nblscfg\n'):
            with self.subTest(refused=text):
                self.assertIs(verdict(text), False)

    def test_short_reads_and_long_folders_prove_nothing(self):
        good = {'loader/entries/a.conf': b'options root=UUID=%s ro\n' % BOOT_UUID.encode(), 'grub2/grub.cfg': self.MENU}
        real = os.read
        with mock.patch.object(worker.os, 'read', side_effect=lambda fd, size: real(fd, min(size, 100))):
            self.assertEqual(self.boot(good)['roots'], [BOOT_UUID])  # short reads are continued
        ends = {}
        def cut(fd, size):  # the file ends before its size says so
            ends[fd] = ends.get(fd, 0) + 1
            return real(fd, 20) if ends[fd] == 1 else b''
        with tempfile.TemporaryDirectory() as td:
            Path(td, 'a').write_bytes(b'x' * 50); Path(td, 'empty').touch(); os.mkfifo(Path(td, 'pipe')); Path(td, 'link').symlink_to('a')
            fd = os.open(td, os.O_RDONLY)
            try:
                self.assertEqual(worker.read_small(fd, 'a'), b'x' * 50)
                self.assertEqual(worker.read_small(fd, 'a', limit=10), b'x' * 10)
                self.assertEqual(worker.read_small(fd, 'empty'), b'')
                for odd in ('pipe', 'link', 'missing', '.'):
                    self.assertIsNone(worker.read_small(fd, odd))
                with mock.patch.object(worker.os, 'read', side_effect=cut):
                    self.assertIsNone(worker.read_small(fd, 'a'))
            finally:
                os.close(fd)
        with mock.patch.object(worker, 'SCAN_LIMIT', 2):
            self.assertEqual(self.boot({**good, 'grub2/a': b''})['roots'], [BOOT_UUID])
            self.assertIsNone(self.boot({**good, 'grub2/a': b'', 'grub2/b': b''})['roots'])

    def test_boot_entries_name_their_roots(self):
        entry = lambda root, extra='': ('title x\nlinux /vmlinuz\noptions root=%s ro rootflags=subvol=root %s\n' % (root, extra)).encode()
        name = 'loader/entries/%s.conf'
        good = {name % 'a-6.1': entry('UUID=' + BOOT_UUID), name % 'a-0-rescue': entry('UUID=' + BOOT_UUID.upper()),
                name % 'a-6.2': entry('UUID=' + BOOT_UUID, '$tuned_params'), 'grub2/grub.cfg': self.MENU}
        result = self.boot(good)
        self.assertEqual(result, {'tableFingerprint': self.snapshot['tableFingerprint'],
                                  'boot': {'fsUuid': UUID2, 'fsUnique': True, 'partUnique': True}, 'roots': [BOOT_UUID], 'needsRecovery': False,
                                  'loaders': []})
        mount = next(argv for argv in self.log if argv[0] == worker.MOUNT)
        self.assertEqual(mount[1:7], ('-t', 'ext4', '-o', 'ro,nosuid,nodev,noexec,noatime,noload', '--', '/dev/vda2'))
        self.assertEqual(self.leftover, [])
        self.assertEqual(self.boot({**good, name % 'b': entry('UUID=' + UUID2)})['roots'], sorted([BOOT_UUID, UUID2]))
        self.assertEqual(self.boot({**good, 'loader/entries/notes.txt': b'x'})['roots'], [BOOT_UUID])
        for label, odd in {'device path': entry('/dev/sda3'), 'label': entry('LABEL=x'), 'variable': b'options $kernelopts\n',
                           'variable beside': entry('UUID=' + BOOT_UUID, '${tuned_params}x'), 'no options': b'title x\n',
                           'two roots': entry('UUID=' + BOOT_UUID, 'root=UUID=' + BOOT_UUID), 'binary': b'\xff\xfe',
                           'cut off': entry('UUID=' + BOOT_UUID) + b'#' * worker.READ_LIMIT}.items():
            with self.subTest(entry=label):
                self.assertIsNone(self.boot({**good, name % 'odd': odd})['roots'])
        self.assertIsNone(self.boot({'grub2/grub.cfg': b'x'})['roots'])
        self.assertIsNone(self.boot({'loader/entries/notes.txt': b'x', 'grub2/grub.cfg': self.MENU})['roots'])
        self.assertIsNone(self.boot({'grub2/grub.cfg': self.MENU, **{name % i: entry('UUID=' + BOOT_UUID)
                                                                    for i in range(worker.MAX_BOOT_ENTRIES + 1)}})['roots'])

    def test_a_boot_that_cannot_be_mounted_or_read_proves_nothing(self):
        tree = {'loader/entries/a.conf': b'options root=UUID=%s\n' % BOOT_UUID.encode(), 'grub2/grub.cfg': self.MENU}
        self.assertEqual(self.boot(tree)['roots'], [BOOT_UUID])
        self.mount_code = 32
        self.assertIsNone(self.boot(tree)['roots'])
        self.mount_code = 0; self.signature = b'UUID=x\nTYPE=crypto_LUKS\nUSAGE=crypto\n'
        self.assertIsNone(self.boot(tree)['roots'])
        self.signature = b'UUID=1234-ABCD\nTYPE=vfat\nUSAGE=filesystem\n'
        self.assertIsNone(self.boot(tree)['roots'])
        self.setUp(); self.drift = True
        with self.assertRaises(ValueError):
            self.boot(tree)
        self.drift = False
        for request in (None, {}, {'boot': 5}, {'boot': True}, {'boot': 2, 'x': 1}):
            with self.subTest(request=request), self.assertRaises((ValueError, TypeError, KeyError)):
                self.run_worker(request, worker.probe_replace_boot)

    def test_cli_and_answer_cap(self):
        out = io.StringIO()
        with mock.patch.object(worker.os, 'geteuid', return_value=0), mock.patch.object(worker, 'probe_replace_evidence', return_value={'ok': 1}) as probe, \
             mock.patch.object(sys, 'argv', ['w', '--replace-evidence', '/dev/vda', '{"majorMinor":"252:0"}', '{"replaced":2,"esp":null,"directories":[]}']), redirect_stdout(out):
            self.assertEqual(worker.main(), 0)
        probe.assert_called_once_with('/dev/vda', {'majorMinor': '252:0'}, {'replaced': 2, 'esp': None, 'directories': []})
        self.assertEqual(json.loads(out.getvalue()), {'ok': 1})
        # The worker answer is capped at 8191 bytes: a larger one is exit 2, nothing printed.
        for name, argv in (('probe_replace_evidence', ['w', '--replace-evidence', '/dev/vda', '{}', '{}']),
                           ('probe_replace_boot', ['w', '--replace-boot', '/dev/vda', '{}', '{}']),
                           ('probe_replace_candidates', ['w', '--replace-candidates', '/dev/vda', '{}'])):
            out = io.StringIO()
            with mock.patch.object(worker.os, 'geteuid', return_value=0), mock.patch.object(worker, name, return_value={'x': 'y' * 8200}), \
                 mock.patch.object(sys, 'argv', argv), redirect_stdout(out):
                self.assertEqual(worker.main(), 2)
            self.assertEqual(out.getvalue(), '')
        self.assertGreaterEqual(worker.ESP_EVIDENCE_HARD_LIMIT, worker.ESP_EVIDENCE_TIMEOUT + worker.UMOUNT_TIMEOUT + 2 * 4)


if __name__ == '__main__':
    unittest.main(verbosity=2)
