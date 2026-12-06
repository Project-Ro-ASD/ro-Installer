#!/usr/bin/env python3
"""Shrink-one-partition (NTFS, ext4, Btrfs) helper operations; fakes only, no device is read."""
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
from types import SimpleNamespace
from unittest import mock
import installer_helper_test as legacy
import replace_install_test as replace

helper = legacy.helper
gpt = helper.gpt_module()
worker = legacy.load_module('shrink_install_worker', legacy.ROOT / 'linux/ro_installer_manual.py')
ntfs = worker.ntfs_module()

MIB = 1048576
GIB = 1024 * MIB
ESP = gpt.ESP_TYPE
PART2_GUID = replace.PART2_GUID
FP = 'c' * 64
OTHER_FP = 'd' * 64
WINDOWS = replace.WINDOWS
UBUNTU, ARCH, ELSEWHERE = replace.UBUNTU, replace.ARCH, replace.ELSEWHERE
KEYS = ('number', 'sizeBytes', 'label', 'usedBytes', 'system', 'fileSystem', 'shrinkable', 'reason', 'state', 'minimumBytes',
        'keepFloorBytes', 'roMinBytes', 'roMaxBytes', 'roDefaultBytes', 'inspectionFingerprint')
USED = 20 * GIB
RO = 45 * GIB


def snapshot(esp=True):
    return replace.snapshot(esp)


def size_of(s, number):
    p = next(p for p in s['partitions'] if p['number'] == number)
    return (p['endSector'] - p['startSector'] + 1) * s['logicalSectorBytes']


def clean(s, number=2, minimum=10 * GIB, fingerprint=FP):
    size = size_of(s, number)
    return {'deviceBytes': size, 'volumeBytes': gpt.ntfs_volume_bytes(size, 512, 4096), 'clusterBytes': 4096,
            'minimumBytes': minimum, 'state': 'clean', 'inspectionFingerprint': fingerprint}


def resumable(s, number=2, fingerprint=FP):
    size = size_of(s, number)
    return {'deviceBytes': size, 'volumeBytes': gpt.ntfs_volume_bytes(30 * GIB, 512, 4096), 'clusterBytes': 4096,
            'minimumBytes': 10 * GIB, 'state': 'resumable', 'inspectionFingerprint': fingerprint}


def linux_facts(s, fs='ext4', number=2, minimum=10 * GIB, fingerprint=FP, resume=False):
    """ext4 (128 MiB groups) or Btrfs (4 KiB sectors) facts as ro_installer_linuxfs --check-dev gives them."""
    size = size_of(s, number); unit = 128 * MIB if fs == 'ext4' else 4096
    volume = gpt.fs_volume_bytes(fs, 30 * GIB if resume else size, 512, unit)
    return {'fileSystem': fs, 'deviceBytes': size, 'volumeBytes': volume, 'clusterBytes': unit, 'minimumBytes': minimum,
            'state': 'resumable' if resume else 'clean', 'inspectionFingerprint': fingerprint}


def linux_snapshot(esp=True, linux_type=True):
    """The same table with #2 as a Linux filesystem entry (or basic data when linux_type is False)."""
    s = snapshot(esp)
    if linux_type:
        next(p for p in s['partitions'] if p['number'] == 2)['typeGuid'] = gpt.LINUX_TYPE
    return s


def esp_of(s):
    esps = [p['number'] for p in s['partitions'] if p['typeGuid'] == ESP]
    return {'number': esps[0]} if len(esps) == 1 else None


def candidate_rows(s, facts, windows=True, change=None, kinds=None):
    """What the --shrink-candidates worker answers for this table and these facts
    (kinds: the file system each entry's signature shows, NTFS by default)."""
    rows = []
    esp = esp_of(s)
    for p in sorted(s['partitions'], key=lambda p: p['number']):
        if p['typeGuid'] not in (gpt.BASIC_DATA_TYPE, gpt.LINUX_TYPE) or int(p['attributesHex'], 16) & 1:
            continue
        n = p['number']; row = dict.fromkeys(KEYS)
        row.update(number=n, sizeBytes=size_of(s, n), shrinkable=False, fileSystem=(kinds or {}).get(n, 'ntfs'))
        fs = row['fileSystem']; linux = fs != 'ntfs'
        given = facts.get(n)
        if fs == 'xfs':
            row['reason'] = 'cannot_shrink'
        elif given is None:
            row['reason'] = 'unreadable'
        elif 'refusal' in given:
            row['reason'] = given['refusal']
        elif n != 2:
            row['reason'] = 'too_small'
        else:
            resume = given['state'] == 'resumable'
            row.update(label='Ubuntu' if linux else 'Windows', state=given['state'], minimumBytes=given['minimumBytes'],
                       inspectionFingerprint=given['inspectionFingerprint'])
            if windows and not resume:
                row['system'] = {'kind': 'linux', 'name': 'Ubuntu'} if linux else {'kind': 'windows', 'name': 'Windows'}
            if not resume:
                row['usedBytes'] = USED
            if linux:
                floor = row['keepFloorBytes'] = worker.keep_floor(given['minimumBytes'], {'kind': 'linux'} if resume else row['system'])
            else:
                floor = row['keepFloorBytes'] = ntfs.keep_floor(given['minimumBytes'], resume or windows)
            if resume:
                plan = gpt.shrink_plan(s, n, 1, given, floor, esp, True)
                row['roMinBytes'] = row['roMaxBytes'] = row['roDefaultBytes'] = row['sizeBytes'] - plan['shrunk']['targetBytes']
            else:
                row['roMinBytes'] = gpt.BOOT_BYTES + gpt.MIN_ROOT_BYTES + (0 if esp else gpt.ESP_BYTES)
                row['roMaxBytes'] = (row['sizeBytes'] - floor) // MIB * MIB
                row['roDefaultBytes'] = ntfs.ro_default(given['volumeBytes'], USED, row['roMinBytes'], row['roMaxBytes'])
        if n == 2:
            row.update(change or {})
        row['shrinkable'] = row['reason'] is None
        rows.append(row)
    return {'tableFingerprint': s['tableFingerprint'], 'candidates': rows}


class System(replace.System):
    """Target /dev/vda: ESP #1, NTFS Windows #2 (~79.5 GiB), NTFS data #7 (10 GiB).
    kinds: the file system each partition's magic shows (NTFS by default)."""
    def __init__(self, esp=True):
        super().__init__(esp)
        self.available = 64 * MIB
        self.facts = {2: clean(self.snapshot), 7: clean(self.snapshot, 7, minimum=5 * GIB)}
        self.windows = True; self.row = {}; self.inspect_error = {}; self.kinds = {}

    def shrink_filesystem(self, s, source):
        self.tick('magic')
        kind = self.kinds.get(source['number'], 'ntfs')
        if isinstance(kind, Exception):
            raise kind
        return None if kind == 'xfs' else kind

    def inspect_linuxfs(self, s, source, fs):
        self.tick('inspect')
        self.calls.append(('inspect', source['number'], fs))
        assert hasattr(self, 'lease_fd') and fs in ('ext4', 'btrfs')
        if source['number'] in self.inspect_error:
            raise self.inspect_error[source['number']]
        return copy.deepcopy(self.facts[source['number']])

    def gpt_snapshot(self, device, layout_slots=None, shrunk=None, **kwargs):
        assert not kwargs, kwargs
        self.tick('gpt')
        value = copy.deepcopy(self.snapshot)
        if layout_slots is None:
            assert shrunk is None
            return value
        self.calls.append(('slots', list(layout_slots), shrunk))
        return {'snapshot': value, 'preservationFingerprint': 'c' * 64}

    def inspect_ntfs(self, s, source):
        self.tick('inspect')
        self.calls.append(('inspect', source['number']))
        assert hasattr(self, 'lease_fd')
        if source['number'] in self.inspect_error:
            raise self.inspect_error[source['number']]
        return copy.deepcopy(self.facts[source['number']])

    def shrink_candidates(self, device, facts):
        self.tick('candidates')
        assert device.path == '/dev/vda' and hasattr(self, 'lease_fd')
        self.calls.append(('facts', copy.deepcopy(facts)))
        return candidate_rows(self.snapshot, facts, self.windows, self.row, self.kinds)

    def partition_node(self, s, source):
        return '/dev/vda%d' % source['number']


def describe_request(s=None):
    s = s or snapshot()
    return {'protocolVersion': 2, 'operation': 'describe-shrink-candidates', 'disk': '/dev/vda',
            'expectedDevice': replace.identity(s), 'tableFingerprint': s['tableFingerprint']}


def validate_request(system, number=2, ro=RO, fingerprint=FP, fs='ntfs', **change):
    s = system.snapshot
    data = {'protocolVersion': 2, 'operation': 'validate-shrink-plan', 'disk': '/dev/vda', 'expectedDevice': replace.identity(s),
            'tableFingerprint': s['tableFingerprint'], 'systemsFingerprint': system.systems['systemsFingerprint'],
            'shrink': {'number': number, 'roBytes': ro, 'partitionGuid': PART2_GUID, 'inspectionFingerprint': fingerprint,
                       'fileSystem': fs}}
    data.update(change)
    return data


def expected_plan(s=None, ro=RO, facts=None, floor=30 * GIB):
    s = s or snapshot()
    return gpt.shrink_plan(s, 2, ro, facts or clean(s), floor, esp_of(s), True)


def install_request(system, plan=None):
    s = system.snapshot
    return {'protocolVersion': 2, 'operation': 'install-shrink', 'disk': '/dev/vda', 'expectedDevice': replace.identity(s),
            'confirmDestructive': True, 'confirmedPlan': plan if plan is not None else expected_plan(s),
            'confirmedSystemsFingerprint': system.systems['systemsFingerprint']}


class Base(replace.Base):
    pass


class RequestTests(Base):
    def test_three_operations_are_v2_only_with_exact_fields(self):
        system = System()
        for data in (describe_request(), validate_request(system), install_request(system)):
            with self.subTest(operation=data['operation']):
                self.assertEqual(self.parse(data).operation, data['operation'])
                self.error('INVALID_REQUEST', self.parse, {**data, 'protocolVersion': 1}, 1)
                for field in ('command', 'argv', 'sourceSnapshot', 'allocationGuids', 'shrinkDevice', 'facts', 'replace'):
                    self.error('INVALID_REQUEST', self.parse, {**data, field: True})
                for key in data:
                    if key not in ('protocolVersion', 'operation'):
                        self.error('INVALID_REQUEST', self.parse, {k: v for k, v in data.items() if k != key})
        self.error('INVALID_REQUEST', self.parse, {**describe_request(), 'systemsFingerprint': 'a' * 64})
        self.error('INVALID_REQUEST', self.parse, {**describe_request(), 'shrink': validate_request(system)['shrink']})
        with mock.patch.object(helper.os, 'geteuid', return_value=0):
            for operation in ('describe-shrink-candidates', 'validate-shrink-plan', 'install-shrink'):
                self.error('INVALID_REQUEST', helper.handle, helper.Request(operation, '/dev/vda', protocol_version=1), system)
        self.assertIn('install-shrink', helper.INSTALL_OPERATIONS)

    def test_shrink_identity_is_strict(self):
        system = System()
        self.assertEqual(self.parse(validate_request(system)).shrink_choices,
                         {'number': 2, 'roBytes': RO, 'partitionGuid': PART2_GUID, 'inspectionFingerprint': FP, 'fileSystem': 'ntfs'})
        for fs in ('ext4', 'btrfs'):
            self.assertEqual(self.parse(validate_request(system, fs=fs)).shrink_choices['fileSystem'], fs)
        for wrong in ({'fileSystem': 'xfs'}, {'fileSystem': None}, {'fileSystem': 'NTFS'}, {'number': True}, {'number': 0}, {'number': '2'}, {'number': 4097}, {'roBytes': 0}, {'roBytes': -1},
                      {'roBytes': 1.0}, {'roBytes': True}, {'roBytes': gpt.MAX_BYTES + 1},
                      {'partitionGuid': PART2_GUID.upper().replace('3', 'A')}, {'partitionGuid': 'x'},
                      {'inspectionFingerprint': 'C' * 64}, {'inspectionFingerprint': 'c' * 63}, {'inspectionFingerprint': None},
                      {'extra': 1}):
            data = validate_request(system); data['shrink'].update(wrong)
            with self.subTest(wrong=wrong):
                self.error('INVALID_REQUEST', self.parse, data)
        for key in ('number', 'roBytes', 'partitionGuid', 'inspectionFingerprint', 'fileSystem'):
            data = validate_request(system); del data['shrink'][key]
            self.error('INVALID_REQUEST', self.parse, data)
        for wrong in (None, [], 'a' * 64):
            self.error('INVALID_REQUEST', self.parse, validate_request(system, shrink=wrong))
        for wrong in ('A' * 64, 'a' * 63, None, True):
            self.error('INVALID_REQUEST', self.parse, validate_request(system, systemsFingerprint=wrong))
            self.error('INVALID_REQUEST', self.parse, validate_request(system, tableFingerprint=wrong))

    def test_confirmed_plan_is_parsed_strictly(self):
        system = System()
        request = self.parse(install_request(system))
        self.assertEqual(request.shrink_choices, {'number': 2, 'roBytes': RO, 'partitionGuid': PART2_GUID, 'inspectionFingerprint': FP,
                                                  'fileSystem': 'ntfs'})
        self.assertEqual(request.confirmed_plan, expected_plan())
        mutations = [lambda p: p.update(extra=1), lambda p: p.update(mode='replace'), lambda p: p.pop('shrunk'),
                     lambda p: p['shrunk'].update(extra=1), lambda p: p['shrunk'].update(resume=1),
                     lambda p: p['shrunk'].update(inspectionFingerprint='x'), lambda p: p['root'].update(number=2),
                     lambda p: p.update(leftovers=[]), lambda p: p['device'].update(diskSequence=99),
                     lambda p: p['shrunk'].update(fileSystem='xfs'), lambda p: p['shrunk'].pop('fileSystem')]
        for mutate in mutations:
            data = install_request(system); mutate(data['confirmedPlan'])
            self.error('INVALID_REQUEST', self.parse, data)
        for change in ({'confirmDestructive': False}, {'confirmDestructive': 1}):
            self.error('INVALID_REQUEST', self.parse, {**install_request(system), **change})


class NormalizeTests(Base):
    def test_ntfs_facts_or_a_known_refusal(self):
        s = snapshot(); source = s['partitions'][1]
        self.assertEqual(helper.normalize_ntfs_facts(clean(s), s, source), clean(s))
        self.assertEqual(helper.normalize_ntfs_facts(resumable(s), s, source), resumable(s))
        for reason in ('hibernated', 'dirty', 'unreadable'):
            self.assertEqual(helper.normalize_ntfs_facts({'refusal': reason}, s, source), {'refusal': reason})
        bad = [None, [], {}, {'refusal': 'changed'}, {'refusal': 'trial_failed'}, {'refusal': 'hibernated', 'x': 1},
               dict(clean(s), schemaVersion=1), dict(clean(s), deviceBytes=1), dict(clean(s), state='dirty'),
               dict(clean(s), state='resumable'), dict(resumable(s), state='clean'), dict(clean(s), clusterBytes=128 * 1024),
               dict(clean(s), minimumBytes=0), dict(clean(s), inspectionFingerprint='C' * 64), dict(clean(s), volumeBytes=True)]
        for value in bad:
            with self.subTest(value=value):
                self.assertRaises(ValueError, helper.normalize_ntfs_facts, value, s, source)

    def test_worker_rows_are_never_trusted(self):
        s = snapshot(); facts = {2: clean(s), 7: clean(s, 7, minimum=5 * GIB)}
        good = candidate_rows(s, facts)
        self.assertEqual(helper.normalize_shrink_candidates(good, s, facts), good['candidates'])
        resume = {2: resumable(s)}
        self.assertEqual(helper.normalize_shrink_candidates(candidate_rows(s, resume), s, resume), candidate_rows(s, resume)['candidates'])
        bad = []
        for change in ({'reason': 'nope'}, {'shrinkable': 1}, {'sizeBytes': 1}, {'label': 'x' * 25}, {'usedBytes': -1},
                       {'system': {'kind': 'macos', 'name': 'x'}}, {'state': 'dirty'}, {'inspectionFingerprint': OTHER_FP},
                       {'minimumBytes': 11 * GIB}, {'keepFloorBytes': 11 * GIB}, {'system': None},  # Windows floor needs Windows
                       {'roMinBytes': 1 * GIB}, {'roMaxBytes': 79 * GIB}, {'roDefaultBytes': 60 * GIB},
                       {'roDefaultBytes': 43 * GIB + 1}, {'state': 'resumable'}, {'usedBytes': None}, {'extra': 1}):
            value = candidate_rows(s, facts); value['candidates'][0].update(change); bad.append(value)
        value = candidate_rows(s, facts); value['candidates'][1].update(reason=None, shrinkable=True); bad.append(value)
        value = candidate_rows(s, facts); value['candidates'].reverse(); bad.append(value)
        value = candidate_rows(s, facts); value['candidates'].append(dict(value['candidates'][0], number=1)); bad.append(value)
        bad += [dict(good, extra=1), {'candidates': good['candidates']}, None, []]
        for value in bad:
            with self.subTest(value=value if not isinstance(value, dict) else value.get('candidates', [None])[:1]):
                self.assertRaises(ValueError, helper.normalize_shrink_candidates, value, s, facts)
        # A row is shrinkable only for the facts the helper itself measured.
        self.assertRaises(ValueError, helper.normalize_shrink_candidates, good, s, {2: {'refusal': 'hibernated'}})
        self.assertRaises(ValueError, helper.normalize_shrink_candidates, good, s, {})
        two = snapshot(); two['partitions'].append({'number': 8, 'startSector': 400000000, 'endSector': 401048575, 'typeGuid': ESP,
                                                    'partitionGuid': '55555555-5555-5555-5555-555555555555', 'attributesHex': '0' * 16})
        self.assertRaises(ValueError, helper.normalize_shrink_candidates, candidate_rows(s, facts), two, facts)


class DescribeTests(Base):
    def test_facts_for_every_basic_data_partition_then_rows_and_esp(self):
        system = System()
        result, backend = self.handle(describe_request(), system)
        backend.assert_not_called()
        self.assertEqual(result, {'candidates': candidate_rows(system.snapshot, system.facts)['candidates'],
                                  'esp': {'number': 1, 'sizeBytes': 512 * MIB,
                                          'budget': {'availableBytes': 64 * MIB, 'requiredBytes': 30 * MIB}},
                                  'espReason': None})
        self.assertEqual([c for c in system.calls if isinstance(c, tuple) and c[0] == 'inspect'], [('inspect', 2), ('inspect', 7)])
        self.assertIn(('facts', system.facts), system.calls)
        self.assertIn(('evidence', {'replaced': None, 'esp': 1, 'directories': ['fedora']}), system.calls)

    def test_one_partition_that_cannot_be_inspected_does_not_hide_the_others(self):
        system = System(); system.inspect_error[7] = helper.HelperError('AMBIGUOUS_TOPOLOGY', 'busy')
        system.facts[2] = {'refusal': 'hibernated'}
        result, _ = self.handle(describe_request(), system)
        self.assertIn(('facts', {2: {'refusal': 'hibernated'}}), system.calls)
        self.assertEqual([(r['number'], r['reason']) for r in result['candidates']], [(2, 'hibernated'), (7, 'unreadable')])
        system = System(); system.inspect_error[7] = helper.HelperError('UNSAFE_LOCK', 'x')
        self.error('UNSAFE_LOCK', self.handle, describe_request(), system)
        system = System(); system.inspect_error[7] = helper.HelperError('DEVICE_CHANGED', 'x')
        self.error('DEVICE_CHANGED', self.handle, describe_request(), system)

    def test_no_esp_and_two_esps(self):
        system = System(esp=False)
        result, _ = self.handle(describe_request(system.snapshot), system)
        self.assertEqual((result['esp'], result['espReason']), (None, None))
        self.assertEqual(result['candidates'][0]['roMinBytes'], 42 * GIB + 512 * MIB)
        system = System(); system.snapshot['partitions'][2]['typeGuid'] = ESP; del system.facts[7]
        system.row = {'reason': 'two_esps', 'shrinkable': False}
        result, _ = self.handle(describe_request(system.snapshot), system)
        self.assertEqual((result['esp'], result['espReason']), (None, 'two_esps'))
        self.assertEqual(result['candidates'][0]['reason'], 'two_esps')

    def test_stale_table_live_disk_and_changes_during_probe(self):
        system = System()
        self.error('DEVICE_CHANGED', self.handle, {**describe_request(), 'tableFingerprint': 'b' * 64}, system)
        self.assertNotIn('inspect', system.calls)
        system = System()
        with mock.patch.object(helper, 'live_medium_disks', return_value=(set(), {'/dev/vda'})):
            self.error('UNSAFE_DEVICE', self.handle, describe_request(), system)
        self.assertEqual(system.calls, [])
        for name in ('inspect', 'candidates'):
            system = System(); system.after[(name, 1)] = [lambda s: s.snapshot.update(tableFingerprint='b' * 64)]
            self.error('DEVICE_CHANGED', self.handle, describe_request(), system)
        system = System(); system.shrink_candidates = lambda device, facts: {'tableFingerprint': 'b' * 64, 'candidates': []}
        self.error('DEVICE_CHANGED', self.handle, describe_request(), system)
        system = System(); system.row = {'keepFloorBytes': 11 * GIB}
        self.error('AMBIGUOUS_TOPOLOGY', self.handle, describe_request(), system)


class ValidateTests(Base):
    def test_windows_plan_with_existing_esp(self):
        system = System()
        result, backend = self.handle(validate_request(system), system)
        backend.assert_not_called()
        self.assertEqual(result, {'plan': expected_plan()})
        self.assertEqual([c for c in system.calls if isinstance(c, tuple) and c[0] == 'inspect'], [('inspect', 2)])
        self.assertIn(('facts', {2: clean(system.snapshot)}), system.calls)
        self.assertEqual(len(system.system_probes), 1)

    def test_data_partition_floor_new_esp_and_resume(self):
        system = System(); system.windows = False
        # 79.5 GiB - 45 GiB keeps 34.5 GiB: fine for data (11 GiB floor) and Windows (30 GiB).
        self.assertEqual(self.handle(validate_request(system, ro=60 * GIB), system)[0],
                         {'plan': expected_plan(ro=60 * GIB, floor=11 * GIB)})
        system = System()
        self.assertEqual(self.error('INVALID_REQUEST', self.handle, validate_request(system, ro=60 * GIB), system).message, 'Below keep floor')
        system = System(esp=False)
        self.assertEqual(self.handle(validate_request(system), system)[0], {'plan': expected_plan(snapshot(False))})
        self.assertNotIn('evidence', system.calls)
        system = System(); system.facts[2] = resumable(system.snapshot)
        plan = self.handle(validate_request(system, ro=1), system)[0]['plan']
        self.assertEqual(plan, expected_plan(ro=1, facts=resumable(system.snapshot)))
        self.assertTrue(plan['shrunk']['resume'])
        self.assertEqual(plan['shrunk']['targetBytes'], 30 * GIB)

    def test_refusals_and_changes(self):
        system = System(); system.facts[2] = {'refusal': 'hibernated'}
        self.assertEqual(self.error('INVALID_REQUEST', self.handle, validate_request(system), system).message, 'Partition is not shrinkable.')
        self.assertNotIn('candidates', system.calls)
        system = System(); system.row = {'reason': 'busy', 'shrinkable': False}
        self.assertEqual(self.error('INVALID_REQUEST', self.handle, validate_request(system), system).message, 'Partition is not shrinkable.')
        for number in (1, 7, 9):
            system = System(); data = validate_request(system, number=number)
            if number == 7:
                data['shrink']['partitionGuid'] = '44444444-4444-4444-4444-444444444444'
            self.assertEqual(self.error('INVALID_REQUEST', self.handle, data, system).message, 'Partition is not shrinkable.')
        system = System(); system.available = 10 * MIB
        self.assertEqual(self.error('INVALID_REQUEST', self.handle, validate_request(system), system).message, 'Insufficient ESP space')
        system = System(); system.snapshot['partitions'][2]['typeGuid'] = ESP; del system.facts[7]
        self.assertEqual(self.error('INVALID_REQUEST', self.handle, validate_request(system), system).message, 'Ambiguous ESP')
        system = System()
        self.error('DEVICE_CHANGED', self.handle, validate_request(system, fingerprint=OTHER_FP), system)
        system = System(); data = validate_request(system); data['shrink']['partitionGuid'] = '99999999-9999-4999-8999-999999999999'
        self.error('DEVICE_CHANGED', self.handle, data, system)
        self.assertNotIn('inspect', system.calls)
        system = System()
        self.error('DEVICE_CHANGED', self.handle, validate_request(system, systemsFingerprint='f' * 64), system)
        self.assertNotIn('inspect', system.calls)
        system = System(); system.after[('candidates', 1)] = [lambda s: s.snapshot.update(tableFingerprint='b' * 64)]
        self.error('DEVICE_CHANGED', self.handle, validate_request(system), system)
        system = System()
        with mock.patch.object(helper, 'live_medium_disks', return_value=({'/dev/vda'}, set())):
            self.error('UNSAFE_DEVICE', self.handle, validate_request(system), system)
        self.assertNotIn('inspect', system.calls)

    def test_plan_errors_are_allow_listed(self):
        real = gpt.shrink_plan
        def failing(error):
            # Only the requested size fails; the row bounds (roMin/roMax) still plan.
            def plan(s, number, ro, *rest):
                if ro == RO:
                    raise error
                return real(s, number, ro, *rest)
            return plan
        for message in ('Below keep floor', 'Resumable volume mismatch', 'Invalid shrink facts', 'Invalid keep floor',
                        'Invalid shrink target', 'Insufficient ESP space', 'Range too small', 'No unused GPT slot',
                        'Unsupported file system'):
            system = System()
            with mock.patch.object(gpt, 'shrink_plan', side_effect=failing(ValueError(message))), mock.patch.object(helper, 'gpt_module', return_value=gpt):
                self.assertEqual(self.error('INVALID_REQUEST', self.handle, validate_request(system), system).message, message)
        for error in (ValueError('SECRET /dev/vda2'), ValueError('Not NTFS'), TypeError('SECRET'), KeyError('SECRET')):
            system = System()
            with mock.patch.object(gpt, 'shrink_plan', side_effect=failing(error)), mock.patch.object(helper, 'gpt_module', return_value=gpt):
                self.assertEqual(self.error('INVALID_REQUEST', self.handle, validate_request(system), system).message,
                                 'Invalid shrink allocation.')


class InstallTests(Base):
    def test_admission_payload_and_retained_systems(self):
        for esp in (True, False):
            system = System(esp)
            result, backend = self.handle(install_request(system), system)
            self.assertEqual(result, {'installed': True})
            effective, device = backend.call_args.args[:2]
            approval = effective.confirmed_plan
            self.assertEqual(set(approval), {'intent', 'allocationGuids', 'preservationFingerprint', 'shrinkDevice'})
            self.assertEqual(approval['intent'], expected_plan(snapshot(esp)))
            self.assertEqual(approval['shrinkDevice'], '/dev/vda2')
            self.assertEqual(approval['preservationFingerprint'], 'c' * 64)
            roles = ['boot', 'root'] if esp else ['esp', 'boot', 'root']
            self.assertEqual(sorted(approval['allocationGuids']), sorted(roles))
            used = {p['partitionGuid'] for p in system.snapshot['partitions']}
            self.assertFalse(used & set(approval['allocationGuids'].values()))
            self.assertIn(('slots', [2, 3, 4] if esp else [2, 1, 3, 4], 2), system.calls)
            self.assertEqual(effective.source_snapshot, system.snapshot)
            payload = json.loads(helper.backend_payload(effective, device))
            self.assertEqual(payload['operation'], 'install-shrink')
            self.assertEqual(payload['confirmedPlan']['intent']['shrunk'], approval['intent']['shrunk'])
            self.assertEqual(payload['confirmedPlan']['shrinkDevice'], '/dev/vda2')
            # Nothing on the ESP is touched: Windows (from the pre-install scan) stays in the menu.
            self.assertEqual(payload['retainedSystems'], [UBUNTU, WINDOWS, ARCH, ELSEWHERE] if esp else [ELSEWHERE])
            self.assertEqual(payload['bootMenu'], 'visible')
            self.assertLessEqual(len(helper.backend_payload(effective, device)), helper.MAX_MESSAGE_BYTES)

    def test_changes_since_confirmation_are_device_changed(self):
        # Review Focus 3: table, identity, facts or plan differ -> nothing reaches the backend.
        setups = {
            'table': lambda s: s.snapshot.update(tableFingerprint='b' * 64),
            'partitionGuid': lambda s: s.snapshot['partitions'][1].update(partitionGuid='99999999-9999-4999-8999-999999999999'),
            'range': lambda s: (s.snapshot['partitions'][1].update(endSector=s.snapshot['partitions'][1]['endSector'] - 2048),
                                s.facts.update({2: clean(s.snapshot)})),
            'facts': lambda s: s.facts.update({2: clean(s.snapshot, fingerprint=OTHER_FP)}),
            # Same fingerprint, other facts: the rebuilt plan decides (a crash after ntfsresize).
            'resumed': lambda s: s.facts.update({2: resumable(s.snapshot)}),
            'systems': lambda s: setattr(s, 'systems', legacy.systems_output([UBUNTU])),
        }
        for name, setup in setups.items():
            with self.subTest(change=name):
                system = System(); data = install_request(system); setup(system)
                with self.privileged() as backend:
                    with self.assertRaises(helper.HelperError) as caught:
                        helper.handle(self.parse(data), system)
                    backend.assert_not_called()
                self.assertEqual(caught.exception.code, 'DEVICE_CHANGED', caught.exception.message)

    def test_resumable_plan_needs_resumable_facts(self):
        # The GUI sends the fixed tail of a resumable row as roBytes.
        s = snapshot(); plan = expected_plan(ro=size_of(s, 2) - 30 * GIB, facts=resumable(s))
        system = System(); system.facts[2] = resumable(s)
        result, backend = self.handle(install_request(system, plan), system)
        self.assertEqual(result, {'installed': True})
        self.assertTrue(backend.call_args.args[0].confirmed_plan['intent']['shrunk']['resume'])
        system = System()  # clean facts, same fingerprint
        self.error('DEVICE_CHANGED', self.handle, install_request(system, plan), system)

    def test_not_shrinkable_or_live_is_refused(self):
        system = System(); data = install_request(system); system.facts[2] = {'refusal': 'dirty'}
        self.error('INVALID_REQUEST', self.handle, data, system)
        system = System(); data = install_request(system); system.row = {'reason': 'busy', 'shrinkable': False}
        self.error('INVALID_REQUEST', self.handle, data, system)
        system = System()
        with mock.patch.object(helper, 'live_medium_disks', return_value=(set(), {'/dev/vda'})):
            self.error('UNSAFE_DEVICE', self.handle, install_request(system), system)
        self.assertNotIn('inspect', system.calls)

    def test_odd_partition_node_is_refused(self):
        for node in ('/dev/disk/by-partuuid/x', '/dev/vda2/../sda1', None):
            system = System(); system.partition_node = lambda s, source, node=node: node
            self.error('AMBIGUOUS_TOPOLOGY', self.handle, install_request(system), system)

    def run_child(self, system, data=None):
        body = legacy.BackendBridgeTests.prefix + '''
assert request['operation']=='install-shrink'
assert request['confirmedPlan']['intent']['mode']=='shrink' and request['confirmedPlan']['shrinkDevice']=='/dev/vda2'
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

    def test_ready_gate_repeats_facts_and_plan(self):
        system = System()
        self.assertEqual(self.run_child(system), {'installed': True})
        for name in ('inspect', 'candidates', 'evidence'):
            self.assertEqual(system.calls.count(name), 2)
        self.assertEqual(len(system.system_probes), 2)
        self.assertEqual([c for c in system.calls if isinstance(c, tuple) and c[0] == 'slots'], [('slots', [2, 3, 4], 2)] * 2)

    def test_ready_gate_refuses_changes(self):
        changes = [
            (('inspect', 2), lambda s: s.facts.update({2: clean(s.snapshot, fingerprint=OTHER_FP)})),
            (('inspect', 2), lambda s: s.facts.update({2: resumable(s.snapshot)})),
            (('gpt', 3), lambda s: s.snapshot.update(tableFingerprint='b' * 64)),
            (('gpt', 4), lambda s: s.snapshot.update(tableFingerprint='b' * 64)),
        ]
        for key, change in changes:
            with self.subTest(change=key):
                system = System(); system.after[key] = [change]
                self.error('DEVICE_CHANGED', self.run_child, system)
        system = System(); system.after[('inspect', 1)] = [lambda s: setattr(s, 'systems', legacy.systems_output([UBUNTU]))]
        self.error('DEVICE_CHANGED', self.run_child, system)
        system = System(); nodes = iter(['/dev/vda2', '/dev/vda22'])
        system.partition_node = lambda s, source: next(nodes)
        self.error('DEVICE_CHANGED', self.run_child, system)


class TransportTests(Base):
    def test_candidates_worker_and_partition_node(self):
        device = helper.Device('/dev/vda', '252:0', 274877906944, 11, '/sys/mock/vda')
        system = helper.System()
        with mock.patch.object(system, 'replace_worker', return_value={'x': 1}) as call:
            system.shrink_candidates(device, {2: {'refusal': 'dirty'}, 10: {'refusal': 'unreadable'}})
        public = json.dumps(device.public(), separators=(',', ':'))
        self.assertEqual(call.call_args.args, (('--shrink-candidates', '/dev/vda', public,
                                                 '{"2":{"refusal":"dirty"},"10":{"refusal":"unreadable"}}'),
                                                worker.SHRINK_CANDIDATES_HARD_LIMIT))
        # The shrink probe has its own, larger budget; replace keeps its own.
        self.assertGreater(worker.SHRINK_CANDIDATES_TIMEOUT, worker.CANDIDATES_TIMEOUT)
        self.assertGreaterEqual(worker.SHRINK_CANDIDATES_HARD_LIMIT, worker.SHRINK_CANDIDATES_TIMEOUT
                                + worker.REPLACE_CANDIDATES_HARD_LIMIT - worker.CANDIDATES_TIMEOUT)
        self.assertEqual(worker.REPLACE_CANDIDATES_HARD_LIMIT, 30)
        s = snapshot()
        fake = SimpleNamespace(partition_descriptor=mock.Mock(return_value=('/dev/vda2', '252:2')))
        with mock.patch.object(helper, 'manual_module', return_value=fake):
            self.assertEqual(system.partition_node(s, s['partitions'][1]), '/dev/vda2')
        fake.partition_descriptor.assert_called_once_with(s, s['partitions'][1])

    def test_layout_proof_passes_the_shrunk_slot(self):
        device = helper.Device('/dev/vda', '252:0', 274877906944, 11, '/sys/mock/vda')
        system = helper.System()
        with mock.patch.object(helper.subprocess, 'Popen', side_effect=OSError('stop')) as spawn:
            with self.assertRaises(OSError):
                system.gpt_snapshot(device, layout_slots=[2, 3, 4], shrunk=2)
        argv = spawn.call_args.args[0]
        public = json.dumps(device.public(), separators=(',', ':'))
        self.assertEqual(argv, (*helper.MANUAL_ARGV, '--layout', '/dev/vda', public, '[2,3,4]', '2'))
        self.error('INVALID_REQUEST', system.gpt_snapshot, device, shrunk=2)
        self.error('INVALID_REQUEST', system.gpt_snapshot, device, preserve_slots=[2, 3, 4], shrunk=2)


class ManualLayoutTests(unittest.TestCase):
    def test_probe_layout_accepts_four_slots_only_with_the_shrunk_slot(self):
        expected = snapshot()['device']
        with mock.patch.object(worker.gpt, 'probe_device', return_value={'ok': 1}) as probe:
            self.assertEqual(worker.probe_layout('/dev/vda', expected, [2, 3, 4], shrunk=2), {'ok': 1})
            probe.assert_called_with('/dev/vda', expected, preserve_slots=[2, 3, 4], shrunk=2)
            worker.probe_layout('/dev/vda', expected, [2, 1, 3, 4], shrunk=2)
            worker.probe_layout('/dev/vda', expected, [1, 3, 4])
            probe.assert_called_with('/dev/vda', expected, preserve_slots=[1, 3, 4])
            for slots, shrunk in (([1, 2, 3, 4], None), ([2, 1, 3, 4, 5], 2), ([3, 4], 2), ([2, 3, 4], 5),
                                  ([2, 3, 4], True), ([2, 3, 4], 0), ([2, 2, 4], 2)):
                with self.subTest(slots=slots, shrunk=shrunk):
                    self.assertRaises(ValueError, worker.probe_layout, '/dev/vda', expected, slots, shrunk=shrunk)

    def test_layout_cli_takes_an_optional_shrunk_number(self):
        expected = json.dumps(snapshot()['device'])
        with mock.patch.object(worker.os, 'geteuid', return_value=0), \
             mock.patch.object(worker, 'probe_layout', return_value={'snapshot': 1}) as layout:
            for argv, shrunk in ((['--layout', '/dev/vda', expected, '[2,3,4]', '2'], 2), (['--layout', '/dev/vda', expected, '[1,3,4]'], None)):
                with mock.patch.object(worker.sys, 'argv', ['x', *argv]), contextlib.redirect_stdout(io.StringIO()):
                    self.assertEqual(worker.main(), 0)
                self.assertEqual(layout.call_args.kwargs, {'shrunk': shrunk})
            for bad in ('02', '-2', 'x', '', '4097'):
                with mock.patch.object(worker.sys, 'argv', ['x', '--layout', '/dev/vda', expected, '[2,3,4]', bad]):
                    self.assertEqual(worker.main(), 2)


class RetainedTests(unittest.TestCase):
    def test_shrink_keeps_every_scanned_system(self):
        scan = legacy.systems_output([UBUNTU, WINDOWS, ELSEWHERE])
        self.assertEqual(helper.retained_systems(scan, 'shrink', '/dev/vda'), [UBUNTU, WINDOWS, ELSEWHERE])
        request = helper.Request('install-shrink', '/dev/vda', protocol_version=2, confirmed_plan={'intent': expected_plan()})
        bound = helper.bind_retained(request, scan, 'shrink')
        self.assertEqual((bound.retained_systems, bound.boot_menu), ([UBUNTU, WINDOWS, ELSEWHERE], 'visible'))



FEDORA = replace.system_row('fedora', 'shimx64.efi', label='Fedora')
FEDORA_ELSEWHERE = replace.system_row('fedora', 'shimx64.efi', label='Fedora', disk='/dev/sdb',
                                      guid='aaaaaaaa-0000-4000-8000-000000000001', esp_uuid='9999-9999')


def linux_system(fs='ext4', esp=True, linux_type=True, resume=False):
    """#2 an ext4/Btrfs Ubuntu (Linux filesystem type by default), #7 NTFS data."""
    system = System(esp); system.snapshot = linux_snapshot(esp, linux_type)
    system.kinds = {2: fs}; system.facts[2] = linux_facts(system.snapshot, fs, resume=resume)
    return system


def linux_plan(system, fs='ext4', ro=RO, resume=False):
    s = system.snapshot
    facts = linux_facts(s, fs, resume=resume)
    floor = worker.keep_floor(facts['minimumBytes'], {'kind': 'linux'})
    return gpt.shrink_plan(s, 2, ro, facts, floor, esp_of(s), True)


class LinuxNormalizeTests(Base):
    def test_facts_per_file_system(self):
        s = linux_snapshot(); source = s['partitions'][1]
        for fs in ('ext4', 'btrfs'):
            for resume in (False, True):
                facts = linux_facts(s, fs, resume=resume)
                self.assertEqual(helper.normalize_shrink_facts(facts, s, source, fs), facts)
            for reason in ('dirty', 'unreadable', 'multi_device', 'busy_fs'):
                self.assertEqual(helper.normalize_shrink_facts({'refusal': reason}, s, source, fs), {'refusal': reason})
            other = 'btrfs' if fs == 'ext4' else 'ext4'
            bad = [{'refusal': 'hibernated'}, {'refusal': 'changed'}, {'refusal': 'resize_failed'},
                   {k: v for k, v in linux_facts(s, fs).items() if k != 'fileSystem'},  # Linux facts name themselves
                   linux_facts(s, other), dict(linux_facts(s, fs), fileSystem='ntfs'), dict(linux_facts(s, fs), fileSystem='xfs'),
                   dict(linux_facts(s, fs), deviceBytes=1), dict(linux_facts(s, fs), state='dirty')]
            for value in bad:
                with self.subTest(fs=fs, value=value):
                    self.assertRaises(ValueError, helper.normalize_shrink_facts, value, s, source, fs)
        # ext4: one block group up to 1 GiB; Btrfs and NTFS: at most 64 KiB.
        size = size_of(s, 2)
        group = dict(linux_facts(s), clusterBytes=GIB, volumeBytes=size // GIB * GIB)
        self.assertEqual(helper.normalize_shrink_facts(group, s, source, 'ext4'), group)
        for fs, unit in (('ext4', 2 * GIB), ('ext4', 3 * 128 * MIB), ('btrfs', 128 * 1024)):
            value = dict(linux_facts(s, fs), clusterBytes=unit, volumeBytes=size // unit * unit)
            self.assertRaises(ValueError, helper.normalize_shrink_facts, value, s, source, fs)
        # NTFS facts may omit fileSystem; the NTFS engine never answers a Linux refusal.
        n = snapshot(); ntfs_source = n['partitions'][1]
        self.assertEqual(helper.normalize_shrink_facts(dict(clean(n), fileSystem='ntfs'), n, ntfs_source, 'ntfs'),
                         dict(clean(n), fileSystem='ntfs'))
        for value in ({'refusal': 'busy_fs'}, {'refusal': 'multi_device'}, dict(clean(n), fileSystem='ext4')):
            self.assertRaises(ValueError, helper.normalize_ntfs_facts, value, n, ntfs_source)
        self.assertRaises(ValueError, helper.normalize_shrink_facts, clean(n), n, ntfs_source, 'xfs')

    def test_linux_rows_are_checked_against_their_facts(self):
        for fs in ('ext4', 'btrfs'):
            for linux_type in (True, False):
                s = linux_snapshot(linux_type=linux_type)
                facts = {2: linux_facts(s, fs), 7: clean(s, 7, minimum=5 * GIB)}
                good = candidate_rows(s, facts, kinds={2: fs})
                with self.subTest(fs=fs, linux_type=linux_type):
                    self.assertEqual(helper.normalize_shrink_candidates(good, s, facts), good['candidates'])
                    row = good['candidates'][0]
                    self.assertTrue(row['shrinkable'])
                    self.assertEqual(row['keepFloorBytes'], 20 * GIB)  # Linux system: minimum + 10 GiB
            for resume in (False, True):
                s = linux_snapshot(); facts = {2: linux_facts(s, fs, resume=resume)}
                for windows in (True, False):  # Linux system or data (resumed volumes keep the Linux floor)
                    value = candidate_rows(s, facts, windows, kinds={2: fs})
                    self.assertEqual(helper.normalize_shrink_candidates(value, s, facts), value['candidates'])
        s = linux_snapshot(); facts = {2: linux_facts(s), 7: clean(s, 7, minimum=5 * GIB)}
        data = candidate_rows(s, facts, windows=False, kinds={2: 'ext4'})['candidates'][0]
        self.assertEqual(data['keepFloorBytes'], 11 * GIB)  # data: minimum + 1 GiB
        for change in ({'fileSystem': 'btrfs'}, {'fileSystem': 'ntfs'}, {'fileSystem': None}, {'fileSystem': 'xfs'},
                       {'fileSystem': 'vfat'}, {'keepFloorBytes': 30 * GIB}, {'keepFloorBytes': 11 * GIB},
                       {'roMaxBytes': (size_of(s, 2) - 11 * GIB) // MIB * MIB}, {'reason': 'cannot_shrink', 'shrinkable': False}):
            value = candidate_rows(s, facts, kinds={2: 'ext4'}); value['candidates'][0].update(change)
            with self.subTest(change=change):
                self.assertRaises(ValueError, helper.normalize_shrink_candidates, value, s, facts)
        # NTFS is never listed from a Linux filesystem entry.
        value = candidate_rows(s, {}, kinds={2: 'ntfs'})
        self.assertRaises(ValueError, helper.normalize_shrink_candidates, value, s, {})

    def test_new_reasons_pass_normalisation_with_their_file_systems(self):
        s = linux_snapshot()
        for fs, reason in (('xfs', 'cannot_shrink'), ('btrfs', 'multi_device'), ('ext4', 'busy_fs'), ('btrfs', 'busy_fs'),
                           ('ext4', 'shares_boot_dir'), ('ext4', 'hibernated'), ('btrfs', 'dirty'), ('ext4', 'too_small')):
            value = candidate_rows(s, {}, kinds={2: fs}); value['candidates'][0].update(reason=reason, shrinkable=False)
            with self.subTest(fs=fs, reason=reason):
                self.assertEqual(helper.normalize_shrink_candidates(value, s, {}), value['candidates'])
        for fs, reason in (('ntfs', 'cannot_shrink'), ('xfs', 'unreadable'), ('ntfs', 'busy_fs'), ('ntfs', 'multi_device'),
                           ('ntfs', 'shares_boot_dir'), ('ext4', 'bitlocker'), ('xfs', None)):
            n = snapshot(); value = candidate_rows(n, {}, kinds={2: fs}); value['candidates'][0].update(reason=reason, shrinkable=reason is None)
            with self.subTest(fs=fs, reason=reason):
                self.assertRaises(ValueError, helper.normalize_shrink_candidates, value, n, {})
        self.assertTrue({'cannot_shrink', 'multi_device', 'busy_fs', 'shares_boot_dir'} <= helper.SHRINK_REASONS)
        self.assertNotIn('Not NTFS', helper.SHRINK_PLAN_ERRORS)
        self.assertTrue({'Unsupported file system', 'Resumable volume mismatch'} <= helper.SHRINK_PLAN_ERRORS)


class LinuxFlowTests(Base):
    def test_describe_dispatches_each_file_system_to_its_engine(self):
        for fs in ('ext4', 'btrfs'):
            system = linux_system(fs)
            result, backend = self.handle(describe_request(system.snapshot), system)
            backend.assert_not_called()
            self.assertEqual([c for c in system.calls if isinstance(c, tuple) and c[0] == 'inspect'], [('inspect', 2, fs), ('inspect', 7)])
            self.assertIn(('facts', system.facts), system.calls)
            self.assertEqual(result['candidates'], candidate_rows(system.snapshot, system.facts, kinds={2: fs})['candidates'])
            self.assertEqual([(r['number'], r['fileSystem'], r['shrinkable']) for r in result['candidates']], [(2, fs, True), (7, 'ntfs', False)])
            self.assertEqual(len(system.system_probes), 1)
        # Busy (the engine exits 2) or no known signature: no facts, the worker's row says why; the rest stay.
        system = linux_system(); system.inspect_error[2] = helper.HelperError('AMBIGUOUS_TOPOLOGY', 'in use')
        system.row = {'reason': 'busy', 'shrinkable': False}
        result, _ = self.handle(describe_request(system.snapshot), system)
        self.assertIn(('facts', {7: system.facts[7]}), system.calls)
        self.assertEqual([(r['number'], r['reason']) for r in result['candidates']], [(2, 'busy'), (7, 'too_small')])
        system = linux_system(); system.kinds = {2: 'xfs'}
        result, _ = self.handle(describe_request(system.snapshot), system)
        self.assertEqual([(r['number'], r['fileSystem'], r['reason']) for r in result['candidates']],
                         [(2, 'xfs', 'cannot_shrink'), (7, 'ntfs', 'too_small')])
        self.assertNotIn(('inspect', 2, 'xfs'), system.calls)
        system = linux_system(); system.kinds = {2: helper.HelperError('AMBIGUOUS_TOPOLOGY', 'busy')}
        system.row = {'reason': 'busy', 'shrinkable': False, 'fileSystem': None}
        result, _ = self.handle(describe_request(system.snapshot), system)
        self.assertEqual(result['candidates'][0]['reason'], 'busy')
        system = linux_system(); system.facts[2] = {'refusal': 'busy_fs'}
        result, _ = self.handle(describe_request(system.snapshot), system)
        self.assertEqual(result['candidates'][0]['reason'], 'busy_fs')
        system = linux_system(); system.facts[2] = {'refusal': 'hibernated'}  # not an ext4 engine answer
        result, _ = self.handle(describe_request(system.snapshot), system)
        self.assertEqual(result['candidates'][0]['reason'], 'unreadable')

    def test_validate_and_install_payload(self):
        for fs in ('ext4', 'btrfs'):
            for linux_type in (True, False):
                with self.subTest(fs=fs, linux_type=linux_type):
                    system = linux_system(fs, linux_type=linux_type)
                    plan = linux_plan(system, fs)
                    self.assertEqual(plan['shrunk']['fileSystem'], fs)
                    self.assertEqual(self.handle(validate_request(system, fs=fs), system)[0], {'plan': plan})
                    system = linux_system(fs, linux_type=linux_type)
                    result, backend = self.handle(install_request(system, plan), system)
                    self.assertEqual(result, {'installed': True})
                    effective, device = backend.call_args.args[:2]
                    self.assertEqual(effective.shrink_choices['fileSystem'], fs)
                    payload = json.loads(helper.backend_payload(effective, device))
                    self.assertEqual(payload['confirmedPlan']['intent'], plan)
                    self.assertEqual(payload['confirmedPlan']['intent']['shrunk']['fileSystem'], fs)
                    self.assertEqual(payload['confirmedPlan']['shrinkDevice'], '/dev/vda2')
        # ext4 rounds to whole groups: the row's maximum still plans and keeps the minimum.
        system = linux_system('ext4'); rows = self.handle(describe_request(system.snapshot), system)[0]['candidates']
        top = rows[0]['roMaxBytes']; system = linux_system('ext4')
        plan = self.handle(validate_request(system, ro=top, fs='ext4'), system)[0]['plan']
        produced = gpt.fs_volume_bytes('ext4', plan['shrunk']['targetBytes'], 512, 128 * MIB)
        self.assertGreaterEqual(produced, system.facts[2]['minimumBytes'])
        # A resumed Linux volume plans its fixed tail.
        system = linux_system('btrfs', resume=True)
        plan = self.handle(validate_request(system, ro=1, fs='btrfs'), system)[0]['plan']
        self.assertTrue(plan['shrunk']['resume']); self.assertEqual(plan['shrunk']['targetBytes'], 30 * GIB)

    def test_file_system_change_is_device_changed(self):
        # The user picked an ext4 row; the partition now shows Btrfs (even with the same fingerprint text).
        system = linux_system('ext4'); system.kinds = {2: 'btrfs'}; system.facts[2] = linux_facts(system.snapshot, 'btrfs')
        self.error('DEVICE_CHANGED', self.handle, validate_request(system, fs='ext4'), system)
        system = linux_system('ext4')
        self.error('DEVICE_CHANGED', self.handle, validate_request(system, fs='btrfs'), system)
        system = linux_system('ext4'); data = install_request(system, linux_plan(system, 'ext4'))
        system.kinds = {2: 'btrfs'}; system.facts[2] = linux_facts(system.snapshot, 'btrfs')
        with self.privileged() as backend:
            with self.assertRaises(helper.HelperError) as caught:
                helper.handle(self.parse(data), system)
            backend.assert_not_called()
        self.assertEqual(caught.exception.code, 'DEVICE_CHANGED')
        # NTFS confirmed, an ext4 file system found at install time.
        system = System(); data = install_request(system)
        system.snapshot['partitions'][1]['typeGuid'] = gpt.BASIC_DATA_TYPE
        system.kinds = {2: 'ext4'}; system.facts[2] = linux_facts(system.snapshot, 'ext4')
        self.error('DEVICE_CHANGED', self.handle, data, system)

    def test_ready_gate_repeats_file_system_and_refuses_a_change(self):
        system = linux_system('ext4'); data = install_request(system, linux_plan(system, 'ext4'))
        self.assertEqual(InstallTests.run_child(self, system, data), {'installed': True})
        self.assertEqual([c for c in system.calls if isinstance(c, tuple) and c[0] == 'inspect'], [('inspect', 2, 'ext4')] * 2)
        system = linux_system('ext4'); data = install_request(system, linux_plan(system, 'ext4'))
        # Between admission and the ready gate the partition turns into Btrfs (the gate re-reads the magic).
        system.after[('magic', 2)] = [lambda s: (s.kinds.update({2: 'btrfs'}), s.facts.update({2: linux_facts(s.snapshot, 'btrfs')}))]
        self.error('DEVICE_CHANGED', InstallTests.run_child, self, system, data)


class SharedBootDirTests(Base):
    """An ESP that already holds EFI/fedora: the install would refuse it after confirmation, so no row is shrinkable."""
    def cases(self):
        scan = lambda s: setattr(s, 'systems', legacy.systems_output([UBUNTU, WINDOWS, FEDORA]))
        stub = lambda s: s.stubs.update({'fedora': {'kind': 'fs', 'uuid': replace.UUID2}})
        content = lambda s: s.dir_bytes.update({'fedora': 4096})
        return {'scan': scan, 'stub': stub, 'content': content}

    def test_describe_refuses_every_shrinkable_row(self):
        for name, setup in self.cases().items():
            for make in (System, linux_system):
                system = make(); setup(system)
                with self.subTest(evidence=name, fs=make.__name__):
                    result, _ = self.handle(describe_request(system.snapshot), system)
                    row = result['candidates'][0]
                    self.assertEqual((row['shrinkable'], row['reason']), (False, 'shares_boot_dir'))
                    self.assertEqual((row['roMinBytes'], row['roMaxBytes'], row['roDefaultBytes']), (None, None, None))
                    self.assertEqual(result['candidates'][1]['reason'], 'too_small')  # refused rows keep their reason
                    self.assertEqual(result['esp']['number'], 1)
        # Elsewhere (another disk's ESP) or no ESP at all on this disk: not shared.
        system = System(); system.systems = legacy.systems_output([UBUNTU, WINDOWS, FEDORA_ELSEWHERE])
        self.assertTrue(self.handle(describe_request(system.snapshot), system)[0]['candidates'][0]['shrinkable'])
        system = System(esp=False); system.systems = legacy.systems_output([FEDORA_ELSEWHERE])
        self.assertTrue(self.handle(describe_request(system.snapshot), system)[0]['candidates'][0]['shrinkable'])

    def test_validate_and_install_refuse(self):
        for name, setup in self.cases().items():
            for fs in ('ntfs', 'ext4'):
                with self.subTest(evidence=name, fs=fs):
                    system = System() if fs == 'ntfs' else linux_system(fs); setup(system)
                    message = self.error('INVALID_REQUEST', self.handle, validate_request(system, fs=fs), system).message
                    self.assertEqual(message, 'Partition is not shrinkable.')
                    system = System() if fs == 'ntfs' else linux_system(fs)
                    plan = expected_plan() if fs == 'ntfs' else linux_plan(system, fs)
                    data = install_request(system, plan); setup(system); data['confirmedSystemsFingerprint'] = system.systems['systemsFingerprint']
                    with self.privileged() as backend:
                        self.error('INVALID_REQUEST', helper.handle, self.parse(data), system)
                        backend.assert_not_called()


class LinuxTransportTests(Base):
    def test_magic_selects_the_engine(self):
        s = snapshot(); basic = s['partitions'][1]; linux = dict(basic, typeGuid=gpt.LINUX_TYPE)
        cases = [({3: b'NTFS    '}, basic, 'ntfs'), ({3: b'NTFS    '}, linux, None), ({1080: b'\x53\xef'}, linux, 'ext4'),
                 ({1080: b'\x53\xef'}, basic, 'ext4'), ({65600: b'_BHRfS_M'}, linux, 'btrfs'), ({}, basic, None), ({}, linux, None),
                 ({1080: b'\x53\xef', 65600: b'_BHRfS_M'}, linux, None), ({3: b'NTFS    ', 1080: b'\x53\xef'}, basic, 'ntfs')]
        system = helper.System()
        with tempfile.TemporaryDirectory() as td:
            for marks, source, expected in cases:
                path = Path(td) / 'part'; path.write_bytes(b'')
                with open(path, 'r+b') as handle:
                    handle.truncate(1 << 20)
                    for offset, raw in marks.items():
                        handle.seek(offset); handle.write(raw)
                fake = SimpleNamespace(partition_descriptor=mock.Mock(return_value=(str(path), '252:2')))
                with self.subTest(marks=marks, type=source['typeGuid']), mock.patch.object(helper, 'manual_module', return_value=fake):
                    self.assertEqual(system.shrink_filesystem(s, source), expected)
                    self.assertEqual(fake.partition_descriptor.call_count, 3)  # bound before and after the read
            fake = SimpleNamespace(partition_descriptor=mock.Mock(side_effect=[(str(path), '252:2'), ValueError('changed')]))
            with mock.patch.object(helper, 'manual_module', return_value=fake):
                self.error('AMBIGUOUS_TOPOLOGY', system.shrink_filesystem, s, basic)
            fake = SimpleNamespace(partition_descriptor=mock.Mock(return_value=(str(Path(td) / 'missing'), '252:2')))
            with mock.patch.object(helper, 'manual_module', return_value=fake):
                self.error('AMBIGUOUS_TOPOLOGY', system.shrink_filesystem, s, basic)

    def test_inspect_linuxfs_binds_the_kernel_node_and_holds_no_descriptor(self):
        s = linux_snapshot(); source = s['partitions'][1]; facts = linux_facts(s)
        system = helper.System()
        node = SimpleNamespace(st_mode=0o60600, st_rdev=os.makedev(252, 2))
        fake = SimpleNamespace(partition_descriptor=mock.Mock(return_value=('/dev/vda2', '252:2')))
        with mock.patch.object(helper, 'manual_module', return_value=fake), mock.patch.object(helper.os, 'stat', return_value=node), \
             mock.patch.object(helper.os, 'open', side_effect=AssertionError('no descriptor')), \
             mock.patch.object(system, 'linuxfs_worker', return_value=facts) as run:
            self.assertEqual(system.inspect_linuxfs(s, source, 'ext4'), facts)
            run.assert_called_once_with('ext4', '/dev/vda2')
            self.assertEqual(fake.partition_descriptor.call_args_list, [mock.call(s, source)] * 2)
            for value in (linux_facts(s, 'btrfs'), {'refusal': 'hibernated'}, {'x': 1}):
                run.return_value = value
                self.error('AMBIGUOUS_TOPOLOGY', system.inspect_linuxfs, s, source, 'ext4')
            run.return_value = {'refusal': 'busy_fs'}
            self.assertEqual(system.inspect_linuxfs(s, source, 'ext4'), {'refusal': 'busy_fs'})
            run.return_value = facts
            self.error('AMBIGUOUS_TOPOLOGY', system.inspect_linuxfs, s, source, 'ntfs')
        other = SimpleNamespace(st_mode=0o60600, st_rdev=os.makedev(252, 3))
        with mock.patch.object(helper, 'manual_module', return_value=fake), mock.patch.object(helper.os, 'stat', return_value=other), \
             mock.patch.object(system, 'linuxfs_worker', return_value=facts) as run:
            self.error('AMBIGUOUS_TOPOLOGY', system.inspect_linuxfs, s, source, 'ext4')
            run.assert_not_called()
        moved = SimpleNamespace(partition_descriptor=mock.Mock(side_effect=[('/dev/vda2', '252:2'), ('/dev/vda2', '252:9')]))
        with mock.patch.object(helper, 'manual_module', return_value=moved), mock.patch.object(helper.os, 'stat', return_value=node), \
             mock.patch.object(system, 'linuxfs_worker', return_value=facts):
            self.error('AMBIGUOUS_TOPOLOGY', system.inspect_linuxfs, s, source, 'ext4')

    def run_engine(self, body, timeout=2):
        with tempfile.TemporaryDirectory() as td:
            script = Path(td) / 'engine.py'
            script.write_text("import os,sys,json\n"
                              "assert sys.argv[1:]==['--check-dev','ext4','/dev/vda2'],sys.argv\n"
                              "assert os.getpid()==os.getpgrp() and 'RO_INSTALLER_LEASE_FD' in os.environ\n" + body)
            lease = os.open(Path(td) / 'lease', os.O_CREAT | os.O_RDWR, 0o600)
            system = helper.System(); system.lease_fd = lease
            try:
                with mock.patch.object(helper, 'LINUXFS_ARGV', (sys.executable, '-I', str(script), '--check-dev')), \
                     mock.patch.object(helper, 'LINUXFS_TIMEOUT', timeout):
                    return system.linuxfs_worker('ext4', '/dev/vda2')
            finally:
                os.close(lease)

    def test_engine_transport_is_bounded_and_capped(self):
        self.assertEqual(helper.LINUXFS_ARGV, ('/usr/bin/python3', '-I', '/usr/libexec/ro_installer_linuxfs.py', '--check-dev'))
        self.assertEqual(self.run_engine("print(json.dumps({'refusal':'dirty'}),flush=True)\n"), {'refusal': 'dirty'})
        for code, body, timeout in (('AMBIGUOUS_TOPOLOGY', "sys.exit(2)\n", 2), ('AMBIGUOUS_TOPOLOGY', "print('x'*4096)\n", 2),
                                    ('AMBIGUOUS_TOPOLOGY', "print('{\"a\":1,\"a\":2}')\n", 2),
                                    ('SYSTEM_ERROR', "import time;time.sleep(5)\n", 0.2)):
            with self.subTest(body=body):
                self.error(code, self.run_engine, body, timeout)
        system = helper.System()
        with mock.patch.object(helper.subprocess, 'Popen') as spawn:
            self.error('UNSAFE_LOCK', system.linuxfs_worker, 'ext4', '/dev/vda2')
            spawn.assert_not_called()

if __name__ == '__main__':
    unittest.main()
