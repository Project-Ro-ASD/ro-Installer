"""Manual metadata/FS eligibility using fake devices and sparse regular files."""
import ast
import copy
import io
import json
import os
import errno
from pathlib import Path
import re
import stat
import struct
import subprocess
import sys
import tempfile
import unittest
from contextlib import redirect_stdout, redirect_stderr
from types import SimpleNamespace
from unittest import mock
import installer_helper_test as legacy
from gpt_probe_test import FakeGptSystem, SysPath

helper = legacy.helper
gpt = helper.gpt_module()
worker = legacy.load_module('manual_worker', legacy.ROOT / 'linux/ro_installer_manual.py')


def fixture():
    return json.loads((legacy.ROOT / 'test/fixtures/manual_installation_plan_v1.json').read_text())


def choices():
    f = fixture()
    return {role: f[role] for role in gpt.ROLES}


def request():
    s = fixture()['snapshot']
    return {'protocolVersion': 2, 'operation': 'validate-manual-plan', 'disk': s['device']['path'],
            'expectedDevice': {k: v for k, v in s['device'].items() if k != 'path'},
            'tableFingerprint': s['tableFingerprint'], **choices()}


class System(FakeGptSystem):
    def __init__(self):
        super().__init__(); self.snapshot = fixture()['snapshot']; self.manual_calls = 0; self.drift = False

    def gpt_snapshot(self, device, manual_roles=None):
        if manual_roles is None:
            return copy.deepcopy(self.snapshot)
        self.manual_calls += 1
        value = copy.deepcopy(self.snapshot)
        if self.drift:
            value['tableFingerprint'] = 'b' * 64
        return {'snapshot': value, 'plan': gpt.manual_plan(value, manual_roles)}


class AdmissionTests(unittest.TestCase):
    def error(self, code, action, *args, **kwargs):
        with self.assertRaises(helper.HelperError) as caught:
            action(*args, **kwargs)
        self.assertEqual(caught.exception.code, code)

    def parse(self, value=None, version=2):
        return helper.parse_request(json.dumps(value or request()).encode(), version)

    def test_strict_v2_choices_no_inventory_commands_or_write_authority(self):
        self.assertEqual(self.parse().manual_choices, choices())
        for patch in [{'sourceSnapshot': fixture()['snapshot']}, {'confirmDestructive': True},
                      {'confirmedPlan': {}}, {'tableFingerprint': True},
                      {'root': {'source': 'existing', 'number': 2, 'formatOnInstall': 1}},
                      {'root': {'source': 'existing', 'number': 2, 'formatOnInstall': False}},
                      {'boot': {'source': 'existing', 'number': 8, 'formatOnInstall': False}}, {'boot': None},
                      {'esp': {**choices()['esp'], 'path': '/dev/vdb1'}}]:
            self.error('INVALID_REQUEST', self.parse, {**request(), **patch})
        self.error('INVALID_REQUEST', self.parse, {**request(), 'protocolVersion': 1}, 1)
        self.error('INVALID_REQUEST', self.parse, {k: v for k, v in request().items() if k != 'boot'})
        for op in ('install-manual', 'install-manual-plan'):
            self.error('INVALID_REQUEST', self.parse, {**request(), 'operation': op})

    def test_under_lease_recomputes_roles_and_never_starts_backend(self):
        system = System()
        with mock.patch.object(helper.os, 'geteuid', return_value=0), \
             mock.patch.object(helper, 'InstallerLock') as lock, mock.patch.object(helper, 'run_backend') as backend:
            lock.return_value.__enter__.return_value.fd = 123
            self.assertEqual(helper.handle(self.parse(), system), {'plan': gpt.manual_plan(system.snapshot, choices())})
            self.assertEqual(system.manual_calls, 1)
            backend.assert_not_called()
            self.assertFalse(hasattr(system, 'lease_fd'))

    def test_stale_table_device_or_probe_drift_is_rejected(self):
        with mock.patch.object(helper.os, 'geteuid', return_value=0), mock.patch.object(helper, 'InstallerLock'):
            self.error('DEVICE_CHANGED', helper.handle, self.parse({**request(), 'tableFingerprint': 'b' * 64}), System())
            self.error('DEVICE_CHANGED', helper.handle, self.parse({**request(), 'expectedDevice': {**request()['expectedDevice'], 'diskSequence': 12}}), System())
            system = System(); system.drift = True
            self.error('DEVICE_CHANGED', helper.handle, self.parse(), system)
            self.assertFalse(hasattr(system, 'lease_fd'))

    def test_root_platform_busy_and_occupied_ranges_reject_before_fs_reader(self):
        system = System()
        with mock.patch.object(helper.os, 'geteuid', return_value=1000):
            self.error('ROOT_REQUIRED', helper.handle, self.parse(), system)
        with mock.patch.object(helper.os, 'geteuid', return_value=0):
            system.supported = False
            self.error('UNSUPPORTED_PLATFORM', helper.handle, self.parse(), system)
            system.supported = True
            with mock.patch.object(helper, 'InstallerLock', side_effect=helper.HelperError('BUSY', 'busy')):
                self.error('BUSY', helper.handle, self.parse(), system)
            with mock.patch.object(helper, 'InstallerLock'):
                bad = {**request(), 'root': {'source': 'create', 'startSector': 2048, 'endSector': 100000000}}
                self.error('INVALID_REQUEST', helper.handle, self.parse(bad), system)
        self.assertEqual(system.manual_calls, 0)

    def test_manual_worker_transport_checks_result_and_inherits_exact_lease(self):
        system = helper.System()
        device = helper.Device('/dev/vda', '252:0', fixture()['snapshot']['device']['size'], 11, '/sys/mock/vda')
        with tempfile.TemporaryDirectory() as td:
            lease = os.open(Path(td) / 'lease', os.O_CREAT | os.O_RDWR, 0o600)
            try:
                system.lease_fd = lease
                stub = Path(td) / 'worker.py'
                value = {'snapshot': fixture()['snapshot'], 'plan': gpt.manual_plan(fixture()['snapshot'], choices())}
                stub.write_text(f"import os\nos.fstat(int(os.environ['RO_INSTALLER_LEASE_FD']))\nprint({json.dumps(value)!r})\n")
                with mock.patch.object(helper, 'MANUAL_ARGV', (sys.executable, '-I', str(stub))):
                    self.assertEqual(system.gpt_snapshot(device, manual_roles=choices()), value)
                    value['plan']['esp']['formatOnInstall'] = True
                    stub.write_text(f'print({json.dumps(value)!r})\n')
                    self.error('AMBIGUOUS_TOPOLOGY', system.gpt_snapshot, device, manual_roles=choices())
                    stub.write_text("print('X'*9000)\n")
                    self.error('AMBIGUOUS_TOPOLOGY', system.gpt_snapshot, device, manual_roles=choices())
            finally:
                os.close(lease)


def candidates_request():
    s = fixture()['snapshot']
    return {'protocolVersion': 2, 'operation': 'describe-manual-candidates', 'disk': s['device']['path'],
            'expectedDevice': {k: v for k, v in s['device'].items() if k != 'path'},
            'tableFingerprint': s['tableFingerprint']}


def described():
    """One row per partition of the fixture that a role could use."""
    rows = [{'number': p['number'], 'state': 'known', 'fileSystem': 'vfat' if p['typeGuid'] == gpt.ESP_TYPE else 'ext4',
             'label': 'home', 'usable': True} for p in fixture()['snapshot']['partitions']
            if p['typeGuid'] in (gpt.ESP_TYPE, gpt.LINUX_TYPE) and p['attributesHex'] == '0' * 16]
    return {'tableFingerprint': fixture()['snapshot']['tableFingerprint'], 'candidates': sorted(rows, key=lambda r: r['number'])}


class CandidateSystem(FakeGptSystem):
    def __init__(self, value=None):
        super().__init__(); self.snapshot = fixture()['snapshot']; self.value = value or described()

    def gpt_snapshot(self, device, candidates=False):
        return copy.deepcopy(self.value if candidates else self.snapshot)


# What low-level blkid prints for a partition, blank or not (util-linux).
PART_ENTRY = (b'DEVNAME=/proc/self/fd/3\nPART_ENTRY_SCHEME=gpt\nPART_ENTRY_NAME=Linux\\ filesystem\nPART_ENTRY_UUID=0a1b2c3d-0000-4000-8000-000000000000\n'
              b'PART_ENTRY_TYPE=0fc63daf-8483-4772-8e79-3d69d8477de4\nPART_ENTRY_NUMBER=4\nPART_ENTRY_OFFSET=2048\nPART_ENTRY_SIZE=4194304\nPART_ENTRY_DISK=252:0\n')


class CandidateDescriptionTests(unittest.TestCase):
    def error(self, code, action, *args):
        with self.assertRaises(helper.HelperError) as caught: action(*args)
        self.assertEqual(caught.exception.code, code)

    def parse(self, value=None, version=2):
        return helper.parse_request(json.dumps(value or candidates_request()).encode(), version)

    def handle(self, value=None, request=None):
        system = CandidateSystem(value)
        with mock.patch.object(helper.os, 'geteuid', return_value=0), mock.patch.object(helper, 'InstallerLock'), \
             mock.patch.object(helper, 'run_backend') as backend:
            try: return helper.handle(self.parse(request), system)
            finally:
                backend.assert_not_called(); self.assertFalse(hasattr(system, 'lease_fd'))

    def test_request_is_strict_v2_and_carries_no_choice_or_authority(self):
        self.assertEqual(self.parse().operation, 'describe-manual-candidates')
        for patch in [{'number': 2}, {'esp': choices()['esp']}, {'confirmedPlan': {}}, {'confirmDestructive': True},
                      {'tableFingerprint': 'x'}, {'tableFingerprint': None}, {'expectedDevice': {}}, {'disk': '/dev/../vda'}]:
            self.error('INVALID_REQUEST', self.parse, {**candidates_request(), **patch})
        for missing in ('expectedDevice', 'tableFingerprint', 'disk'):
            self.error('INVALID_REQUEST', self.parse, {k: v for k, v in candidates_request().items() if k != missing})
        self.error('INVALID_REQUEST', self.parse, {**candidates_request(), 'protocolVersion': 1}, 1)

    def test_rows_are_returned_for_exactly_the_possible_targets(self):
        self.assertEqual(self.handle(), {'candidates': described()['candidates']})
        self.assertGreater(len(described()['candidates']), 1)

    def test_stale_device_or_table_is_refused(self):
        self.error('DEVICE_CHANGED', self.handle, None, {**candidates_request(), 'tableFingerprint': 'b' * 64})
        self.error('DEVICE_CHANGED', self.handle, None,
                   {**candidates_request(), 'expectedDevice': {**candidates_request()['expectedDevice'], 'diskSequence': 12}})
        self.error('DEVICE_CHANGED', self.handle, {**described(), 'tableFingerprint': 'b' * 64})

    def test_malformed_worker_rows_become_unknown_and_block_nothing(self):
        good = described()['candidates']
        blank = lambda n: {'number': n, 'state': 'unknown', 'fileSystem': None, 'label': None, 'usable': False}
        def first(**patch):
            value = described(); value['candidates'][0].update(patch); return value
        def rows(change):
            value = described(); change(value['candidates']); return value
        for patch in [dict(state='mounted'), dict(state='unrecognized'), dict(state='busy'), dict(state='unknown'), dict(state=[]), dict(fileSystem=None),
                      dict(fileSystem='x' * 21), dict(fileSystem='a b'), dict(usable=1), dict(extra=1), dict(fileSystem='ext4')]:
            self.assertEqual(self.handle(first(**patch)), {'candidates': [blank(good[0]['number']), *good[1:]]}, patch)
        for label in ['', 'x' * 25, 'a\nb', 'a\u202eb', 'a\u088fb', 1, [], 'a\n']:
            self.assertEqual(self.handle(first(label=label)), {'candidates': [dict(good[0], label=None), *good[1:]]})
        for value in [first(number=True), first(number=999), rows(lambda r: r.pop()), rows(lambda r: r.append(dict(r[0]))),
                      rows(lambda r: r.reverse()), rows(lambda r: r.__setitem__(0, 'x')), {**described(), 'candidates': {}}]:
            self.assertEqual(self.handle(value), {'candidates': [blank(r['number']) for r in good]})
        for state in ('unrecognized', 'busy'):
            want = dict(blank(good[0]['number']), state=state)
            self.assertEqual(self.handle(first(**want))['candidates'][0], want)
        # Without the bound table nothing is believed.
        for value in [{**described(), 'snapshot': {}}, {'candidates': []}]:
            self.error('AMBIGUOUS_TOPOLOGY', self.handle, value)

    def test_label_allow_list_is_one_text_and_the_worker_stays_inside_it(self):
        dart = (legacy.ROOT / 'lib/models/manual_candidate.dart').read_text()
        self.assertEqual(dart.count("r'" + worker.LABEL_CHARACTERS + "'"), 1)
        allowed = re.compile('[' + worker.LABEL_CHARACTERS + ']{1,24}')
        for code in range(0x110000):
            if 0xd800 <= code <= 0xdfff: continue
            label = worker.clean_label(b'ID_FS_LABEL_ENC=' + chr(code).encode() + b'\n')
            if label is not None: self.assertTrue(allowed.fullmatch(label), hex(code))

    def test_worst_case_answer_fits_every_transport_limit(self):
        rows = [{'number': 4065 + n, 'state': 'unknown', 'fileSystem': 'x' * 20, 'label': '\u6f22' * 24, 'usable': False} for n in range(32)]
        raw = json.dumps({'tableFingerprint': 'a' * 64, 'candidates': rows}, separators=(',', ':'))
        self.assertLessEqual(len(raw.encode()), 8191)
        out = json.dumps({'protocolVersion': 2, 'operation': 'describe-manual-candidates', 'ok': True, 'candidates': rows, 'type': 'result'}, separators=(',', ':'))
        self.assertLessEqual(len(out.encode()) + 1, helper.MAX_MESSAGE_BYTES)

    def test_worker_transport_uses_its_own_read_only_mode_and_the_lease(self):
        system = helper.System()
        device = helper.Device('/dev/vda', '252:0', fixture()['snapshot']['device']['size'], 11, '/sys/mock/vda')
        with tempfile.TemporaryDirectory() as td:
            lease = os.open(Path(td) / 'lease', os.O_CREAT | os.O_RDWR, 0o600)
            try:
                system.lease_fd = lease; stub = Path(td) / 'worker.py'
                stub.write_text("import os,sys\nos.fstat(int(os.environ['RO_INSTALLER_LEASE_FD']))\n"
                                f"assert sys.argv[1:3]==['--candidates','/dev/vda'] and len(sys.argv)==4\nprint({json.dumps(described())!r})\n")
                with mock.patch.object(helper, 'MANUAL_ARGV', (sys.executable, '-I', str(stub))):
                    self.assertEqual(system.gpt_snapshot(device, candidates=True), described())
                    stub.write_text("print('X'*9000)\n")
                    self.error('AMBIGUOUS_TOPOLOGY', lambda: system.gpt_snapshot(device, candidates=True))
                    self.error('INVALID_REQUEST', lambda: system.gpt_snapshot(device, manual_roles=choices(), candidates=True))
            finally: os.close(lease)

    def describe(self, prepare, part=None, **patches):
        """Runs the real tools on a regular file; no device is involved."""
        with tempfile.TemporaryDirectory() as td:
            path = Path(td) / 'part.img'
            with path.open('wb') as stream: stream.truncate(patches.pop('size', 64) * 1048576)
            prepare(path); before = path.read_bytes()[:1048576]
            local_os = SimpleNamespace(**vars(os))
            local_os.open = lambda name, flags: os.open(name, flags & ~os.O_EXCL)
            with mock.patch.object(worker, 'os', local_os), \
                 mock.patch.object(worker, 'partition_descriptor', return_value=(str(path), '252:1'), **patches):
                row = worker.describe_candidate(fixture()['snapshot'], part or {'number': 2, 'typeGuid': gpt.LINUX_TYPE})
            self.assertEqual(path.read_bytes()[:1048576], before)
            return row

    @staticmethod
    def tool(*argv):
        return lambda path: subprocess.run([*argv, str(path)], capture_output=True, check=True, timeout=20)

    def test_real_filesystems_are_described_like_the_admission_decides(self):
        known = lambda fs, label, usable: {'number': 2, 'state': 'known', 'fileSystem': fs, 'label': label, 'usable': usable}
        self.assertEqual(self.describe(self.tool('mkfs.ext4', '-q', '-F', '-L', 'home é "x\\')), known('ext4', 'home é "x\\', True))
        self.assertEqual(self.describe(self.tool('mkfs.ext4', '-q', '-F')), known('ext4', None, True))
        self.assertEqual(self.describe(self.tool('mkfs.btrfs', '-q', '-f', '-L', 'x' * 60), size=128), known('btrfs', 'x' * 24, True))
        self.assertEqual(self.describe(self.tool('mkswap')), known('swap', None, False))
        self.assertEqual(self.describe(self.tool('mkfs.fat', '-F32', '-n', 'ESP')), known('vfat', 'ESP', False))
        esp = {'number': 2, 'typeGuid': gpt.ESP_TYPE}
        self.assertEqual(self.describe(self.tool('mkfs.fat', '-F32', '-n', 'ESP'), esp), known('vfat', 'ESP', True))
        self.assertEqual(self.describe(self.tool('mkfs.fat', '-F16'), esp), known('vfat', None, False))
        self.assertEqual(self.describe(self.tool('mkfs.ext4', '-q', '-F'), esp), known('ext4', None, False))
        self.assertEqual(self.describe(lambda path: None), {'number': 2, 'state': 'unrecognized', 'fileSystem': None, 'label': None, 'usable': False})

    def test_hostile_labels_are_cleaned(self):
        row = self.describe(self.tool('mkfs.btrfs', '-q', '-f', '-L', 'a\tb\u202ec\u2028ID_FS_LABEL_ENC=z\U0001f600'), size=128)
        self.assertEqual(row['label'], 'a?b?c?ID_FS_LABEL_ENC=z?')
        # A letter one Unicode version knows and another does not.
        self.assertEqual(worker.clean_label('ID_FS_LABEL_ENC=a\u088fb\n'.encode()), 'a?b')
        self.assertIsNone(worker.clean_label(b'ID_FS_LABEL_ENC=\\x20\n'))

    def test_any_doubt_becomes_unknown_and_unusable(self):
        unknown = {'number': 2, 'state': 'unknown', 'fileSystem': None, 'label': None, 'usable': False}
        part = {'number': 2, 'typeGuid': gpt.LINUX_TYPE}
        for code in (errno.EBUSY, errno.EIO):
            with mock.patch.object(worker, 'partition_descriptor', return_value=('/dev/null', '252:1')), \
                 mock.patch.object(worker.os, 'open', side_effect=OSError(code, 'x')):
                self.assertEqual(worker.describe_candidate({}, part), dict(unknown, state='busy' if code == errno.EBUSY else 'unknown'))
        for error in (ValueError(), OSError(errno.EIO, 'x'), subprocess.TimeoutExpired('x', 1)):
            with mock.patch.object(worker, 'partition_descriptor', side_effect=error):
                self.assertEqual(worker.describe_candidate({}, part), unknown)
        # The identity changes between the check before and the one after reading.
        ok = ('/dev/null', '252:1')
        with mock.patch.object(worker, 'partition_descriptor', side_effect=[ok, ok, ValueError()]), \
             mock.patch.object(worker.os, 'open', return_value=os.open('/dev/null', os.O_RDONLY)), \
             mock.patch.object(worker, 'run_probe', return_value=b'TYPE=ext4\nUSAGE=filesystem\n'):
            self.assertEqual(worker.describe_candidate({}, part), unknown)
        for raw in (b'', b'PTTYPE=gpt\n', PART_ENTRY + b'PTTYPE=dos\n', PART_ENTRY + b'USAGE=other\n', b'TYPE=a b\n', b'TYPE=' + b'x' * 21 + b'\n', b'junk', b'\xff'):
            with mock.patch.object(worker, 'partition_descriptor', return_value=ok), \
                 mock.patch.object(worker.os, 'open', return_value=os.open('/dev/null', os.O_RDONLY)), \
                 mock.patch.object(worker, 'run_probe', return_value=raw):
                self.assertEqual(worker.describe_candidate({}, part), unknown)

    def test_realistic_partition_output_with_and_without_content(self):
        def describe(signature, part=None):
            def probe(kind, fd, inherited, uuid=None): return signature if kind == 'signature' else b'ID_FS_LABEL_ENC=data\n'
            with mock.patch.object(worker, 'partition_descriptor', return_value=('/dev/null', '252:1')), \
                 mock.patch.object(worker.os, 'open', return_value=os.open('/dev/null', os.O_RDONLY)), mock.patch.object(worker, 'run_probe', side_effect=probe):
                return worker.describe_candidate({}, part or {'number': 4, 'typeGuid': gpt.LINUX_TYPE})
        self.assertEqual(describe(PART_ENTRY), {'number': 4, 'state': 'unrecognized', 'fileSystem': None, 'label': None, 'usable': False})
        ext4 = b'DEVNAME=/proc/self/fd/3\nUUID=x\nVERSION=1.0\nFSBLOCKSIZE=4096\nBLOCK_SIZE=4096\nTYPE=ext4\nUSAGE=filesystem\n'
        self.assertEqual(describe(ext4 + PART_ENTRY[len(b'DEVNAME=/proc/self/fd/3\n'):]),
                         {'number': 4, 'state': 'known', 'fileSystem': 'ext4', 'label': 'data', 'usable': True})

    def test_unconfirmed_btrfs_is_shown_but_not_usable(self):
      for problem in (ValueError('two devices'), ValueError('tool failed'), subprocess.TimeoutExpired('x', 1)):
        def probe(kind, fd, inherited, uuid=None):
            if kind == 'btrfs-super': raise problem
            return b'TYPE=btrfs\nUSAGE=filesystem\n' if kind == 'signature' else b'ID_FS_LABEL_ENC=data\n'
        with mock.patch.object(worker, 'partition_descriptor', return_value=('/dev/null', '252:1')), \
             mock.patch.object(worker.os, 'open', return_value=os.open('/dev/null', os.O_RDONLY)), mock.patch.object(worker, 'run_probe', side_effect=probe):
            self.assertEqual(worker.describe_candidate({}, {'number': 2, 'typeGuid': gpt.LINUX_TYPE}),
                             {'number': 2, 'state': 'known', 'fileSystem': 'btrfs', 'label': 'data', 'usable': False})

    def test_only_possible_targets_are_opened_and_the_table_is_read_again(self):
        source = fixture()['snapshot']; device = source['device']; want = described()
        seen = []
        def describe(snapshot, part):
            seen.append(part['number']); return next(r for r in want['candidates'] if r['number'] == part['number'])
        with mock.patch.object(worker, 'probe_device', return_value=source) as probe, mock.patch.object(worker, 'describe_candidate', side_effect=describe):
            self.assertEqual(worker.probe_candidates('/dev/vda', device), want)
            self.assertEqual(probe.call_count, 2)
        self.assertEqual(seen, [r['number'] for r in want['candidates']])
        with mock.patch.object(worker, 'probe_device', side_effect=[source, {**source, 'tableFingerprint': 'b' * 64}]), \
             mock.patch.object(worker, 'describe_candidate', side_effect=describe):
            with self.assertRaises(ValueError): worker.probe_candidates('/dev/vda', device)
        # Out of time: the rest is unknown, not refused.
        with mock.patch.object(worker, 'probe_device', return_value=source), mock.patch.object(worker, 'describe_candidate', side_effect=describe), \
             mock.patch.object(worker.time, 'monotonic', side_effect=[0, 0] + [worker.CANDIDATES_TIMEOUT + 1] * 30):
            rows = worker.probe_candidates('/dev/vda', device)['candidates']
            self.assertEqual(rows[0], want['candidates'][0])
            self.assertEqual({r['state'] for r in rows[1:]}, {'unknown'}); self.assertFalse(any(r['usable'] for r in rows[1:]))


class ThreeRolePlanTests(unittest.TestCase):
    G = 1024**3 // 512

    def new(self, start, size, mib=0):
        return {'source': 'create', 'startSector': start * self.G, 'endSector': (start + size) * self.G + mib * 2048 - 1}

    def test_roles_are_told_apart_by_number_not_type(self):
        plan = gpt.manual_plan(fixture()['snapshot'], choices())
        self.assertEqual([plan[r]['number'] for r in gpt.ROLES], [1, 8, 2])
        self.assertEqual(plan['boot']['typeGuid'], plan['root']['typeGuid'])
        self.assertEqual((plan['boot']['fileSystem'], plan['boot']['mountPoint'], plan['boot']['formatOnInstall']), ('ext4', '/boot', True))
        self.assertEqual(plan['layoutVersion'], 2)

    def test_three_new_roles_take_slots_in_fixed_role_order(self):
        plan = gpt.manual_plan(fixture()['snapshot'], {'esp': self.new(172, 1), 'boot': self.new(80, 2), 'root': self.new(100, 50)})
        self.assertEqual([plan[r]['number'] for r in gpt.ROLES], [3, 4, 5])

    def test_shared_partition_overlap_small_boot_wrong_type_and_missing_role_are_rejected(self):
        s = fixture()['snapshot']; base = choices()
        existing = lambda n: {'source': 'existing', 'number': n, 'formatOnInstall': True}
        for patch in [{'boot': existing(2)}, {'root': existing(8)}, {'boot': existing(1)}, {'boot': existing(7)},
                      {'boot': {**existing(8), 'formatOnInstall': False}}, {'boot': self.new(80, 2, -1)},
                      {'boot': self.new(100, 2), 'root': self.new(80, 60)}, {'boot': self.new(80, 2), 'esp': self.new(81, 1)},
                      {'boot': self.new(80, 2, 0) | {'startSector': 80 * self.G + 1}}]:
            with self.assertRaises(ValueError): gpt.manual_plan(s, {**base, **patch})
        for missing in gpt.ROLES:
            with self.assertRaises(ValueError): gpt.manual_plan(s, {r: v for r, v in base.items() if r != missing})
        gpt.manual_plan(s, {**base, 'boot': self.new(80, 2)})

    def test_xbootldr_partition_is_not_accepted_as_boot(self):
        s = fixture()['snapshot']
        s['partitions'][-1]['typeGuid'] = 'bc13c2ff-59e6-4262-a352-b275fd6f7172'
        with self.assertRaises(ValueError): gpt.manual_plan(s, choices())

    def test_worst_case_inventory_fits_the_worker_output_limit(self):
        s = fixture()['snapshot']; first = 180 * self.G
        s['device']['path'] = '/dev/nvme0n1'
        for n in range(9, 9 + 28):
            start = first + (n - 9) * 2048
            s['partitions'].append({'number': n, 'startSector': start, 'endSector': start + 2047, 'typeGuid': gpt.LINUX_TYPE,
                                    'partitionGuid': f'{n:08d}-0000-4000-8000-000000000000', 'attributesHex': '0' * 16})
        s = gpt.normalize_snapshot(s)
        value = {'snapshot': s, 'plan': gpt.manual_plan(s, choices())}
        self.assertLessEqual(len(json.dumps(value, separators=(',', ':')).encode()), 8191)


class FilesystemTests(unittest.TestCase):
    def test_export_allowlist_rejects_crypto_raid_missing_ambiguous_and_duplicate_fields(self):
        self.assertEqual(worker.parse_blkid(b'TYPE=vfat\nVERSION=FAT32\nUSAGE=filesystem\nLABEL=PRIVATE\n'), 'vfat')
        for fs in ('btrfs', 'ext4', 'xfs'):
            self.assertEqual(worker.parse_blkid(f'TYPE={fs}\nUSAGE=filesystem\n'.encode()), fs)
        for raw in [b'TYPE=vfat\nVERSION=FAT16\nUSAGE=filesystem\n', b'TYPE=crypto_LUKS\nUSAGE=crypto\n',
                    b'TYPE=LVM2_member\nUSAGE=raid\n', b'TYPE=ext4\n', b'TYPE=xfs\nTYPE=ext4\nUSAGE=filesystem\n',
                    b'TYPE=xfs\nUSAGE=filesystem\nBAD LINE', b'X'*4097, b'\xff']:
            with self.assertRaises(ValueError): worker.parse_blkid(raw)

    def test_roles_require_fs_eligibility_and_reprobe_entire_gpt_afterwards(self):
        source = fixture()['snapshot']; device = source['device']
        with mock.patch.object(worker, 'probe_device', return_value=source) as probe, \
             mock.patch.object(worker, 'probe_filesystem', side_effect=['vfat', 'xfs', 'ext4']) as fs:
            result = worker.probe_manual('/dev/vda', device, choices())
            self.assertEqual(result['plan'], gpt.manual_plan(source, choices()))
            self.assertEqual(probe.call_count, 2); self.assertEqual(fs.call_count, 3)
            self.assertEqual([c.args[1]['mountPoint'] for c in fs.call_args_list], ['/boot/efi', '/boot', '/'])
        for types in (['ext4', 'ext4', 'btrfs'], ['vfat', 'vfat', 'btrfs'], ['vfat', 'ext4', 'vfat']):
            with mock.patch.object(worker, 'probe_device', return_value=source), \
                 mock.patch.object(worker, 'probe_filesystem', side_effect=types):
                with self.assertRaises(ValueError): worker.probe_manual('/dev/vda', device, choices())
        changed = copy.deepcopy(source); changed['tableFingerprint'] = 'b'*64
        with mock.patch.object(worker, 'probe_device', side_effect=[source, changed]), \
             mock.patch.object(worker, 'probe_filesystem', side_effect=['vfat', 'ext4', 'xfs']):
            with self.assertRaises(ValueError): worker.probe_manual('/dev/vda', device, choices())

    def test_partition_descriptor_uses_fd_identity_size_sequence_and_kernel_geometry(self):
        s = fixture()['snapshot']; part = gpt.manual_plan(s, choices())['esp']; parent = '/sys/dev/block/252:0'
        files = {parent+'/diskseq': '11', parent+'/size': str(s['device']['size']//512),
                 parent+'/vda1/dev': '252:1', parent+'/vda1/partition': '1',
                 parent+'/vda1/start': str(part['startSector']), parent+'/vda1/size': str(part['endSector']-part['startSector']+1)}
        original_path = Path
        def path(value):
            return SysPath(value, files, []) if str(value).startswith('/sys/') else original_path(value)
        local_os = SimpleNamespace(**vars(os))
        info = SimpleNamespace(st_mode=stat.S_IFBLK, st_rdev=os.makedev(252,1))
        def ioctl(fd, code, raw):
            return struct.pack('=Q', 512*1024*1024 if code == 0x80081272 else 11)
        with mock.patch.object(worker, 'Path', side_effect=path), mock.patch.object(worker, 'os', local_os), \
             mock.patch.object(local_os, 'fstat', return_value=info), mock.patch.object(worker.fcntl, 'ioctl', side_effect=ioctl):
            self.assertEqual(worker.partition_descriptor(s, part, 17), ('/dev/vda1','252:1'))
            info.st_rdev = os.makedev(252,2)
            with self.assertRaises(ValueError): worker.partition_descriptor(s, part, 17)
            info.st_rdev = os.makedev(252,1); info.st_mode = stat.S_IFREG
            with self.assertRaises(ValueError): worker.partition_descriptor(s, part, 17)
            info.st_mode = stat.S_IFBLK
            files[parent+'/vda1/start'] = '4096'
            with self.assertRaises(ValueError): worker.partition_descriptor(s, part, 17)

    def test_4kn_partition_geometry_uses_kernel_512_byte_units(self):
        source = fixture()['snapshot']
        for part in source['partitions']:
            part['startSector'] //= 8; part['endSector'] = (part['endSector']+1)//8-1
        source['logicalSectorBytes']=4096
        source['firstUsableSector']=256
        source['lastUsableSector']=source['device']['size']//4096-6
        source['backupEntriesLba']=source['device']['size']//4096-5
        binding = gpt.manual_plan(source,choices())['esp']
        parent='/sys/dev/block/252:0'
        files={parent+'/diskseq':'11',parent+'/size':str(source['device']['size']//512),
               parent+'/vda1/dev':'252:1',parent+'/vda1/partition':'1',
               parent+'/vda1/start':'2048',parent+'/vda1/size':'1048576'}
        original_path=Path
        def path(value):
            return SysPath(value,files,[]) if str(value).startswith('/sys/') else original_path(value)
        with mock.patch.object(worker,'Path',side_effect=path):
            self.assertEqual(worker.partition_descriptor(source,binding),('/dev/vda1','252:1'))
            files[parent+'/vda1/start']='256'
            with self.assertRaises(ValueError):worker.partition_descriptor(source,binding)

    def test_new_roles_skip_all_existing_filesystem_probes(self):
        source=fixture()['snapshot']
        selected={'esp':{'source':'create','startSector':80*1024**3//512,'endSector':81*1024**3//512-1},
                  'boot':{'source':'create','startSector':90*1024**3//512,'endSector':92*1024**3//512-1},
                  'root':{'source':'create','startSector':100*1024**3//512,'endSector':150*1024**3//512-1}}
        with mock.patch.object(worker,'probe_device',return_value=source),mock.patch.object(worker,'probe_filesystem') as fs:
            self.assertEqual(worker.probe_manual('/dev/vda',source['device'],selected)['plan'],gpt.manual_plan(source,selected))
            fs.assert_not_called()

    def test_real_blkid_uses_only_inherited_readonly_fd_and_never_exports_label(self):
        with tempfile.TemporaryDirectory() as td:
            path = Path(td)/'fat32.img'
            with path.open('wb') as stream: stream.truncate(512*1024*1024)
            subprocess.run(['mkfs.fat','-F32','-n','PRIVATE',str(path)],capture_output=True,check=True,timeout=10)
            seen = []
            def descriptor(snapshot, part, fd=None):
                if fd is not None: seen.append(fd)
                return str(path), '252:1'
            lease = os.open(Path(td)/'lease',os.O_CREAT|os.O_RDWR,0o600)
            local_os = SimpleNamespace(**vars(os))
            real_open = os.open
            opens = []
            def opened(name, flags):
                opens.append((name,flags)); return real_open(name,flags)
            real_popen = subprocess.Popen
            def popen(argv, **kwargs):
                self.assertEqual(argv[:5], ('/usr/sbin/blkid','-p','-o','export','--'))
                self.assertRegex(argv[-1],r'^/proc/self/fd/[0-9]+$')
                self.assertIn(lease, kwargs['pass_fds'])
                return real_popen(argv, **kwargs)
            try:
                with mock.patch.object(worker,'os',local_os), mock.patch.object(local_os,'open',side_effect=opened), \
                     mock.patch.object(worker,'partition_descriptor',side_effect=descriptor), \
                     mock.patch.dict(os.environ,{'RO_INSTALLER_LEASE_FD':str(lease)}), \
                     mock.patch.object(worker.subprocess,'Popen',side_effect=popen):
                    self.assertEqual(worker.probe_filesystem(fixture()['snapshot'],{}),'vfat')
                self.assertEqual(opens,[(str(path),os.O_RDONLY|os.O_CLOEXEC|os.O_NOFOLLOW|os.O_NONBLOCK|os.O_EXCL)])
                self.assertEqual(len(seen),2)
                with self.assertRaises(OSError): os.fstat(seen[0])
            finally: os.close(lease)

    def test_stream_limits_deadline_nonzero_and_fd_cleanup(self):
        with tempfile.TemporaryDirectory() as td:
            path = Path(td)/'regular.img'; path.write_bytes(b'')
            stub = Path(td)/'stub.py'
            real_popen = subprocess.Popen
            for body in ["print('X'*5000)", "import sys;sys.stderr.write('X'*5000)",
                         "import time;time.sleep(60)", "import sys;print('TYPE=ext4\\nUSAGE=filesystem');sys.exit(8)"]:
                stub.write_text(body)
                children, descriptors = [], []
                def descriptor(snapshot, binding, fd=None):
                    if fd is not None: descriptors.append(fd)
                    return str(path), '252:1'
                def popen(argv, **kwargs):
                    child = real_popen((sys.executable,'-I',str(stub)), **kwargs)
                    children.append(child)
                    return child
                with mock.patch.object(worker,'partition_descriptor',side_effect=descriptor), \
                     mock.patch.object(worker,'FILESYSTEM_TIMEOUT',0.15), \
                     mock.patch.object(worker.subprocess,'Popen',side_effect=popen):
                    with self.assertRaises((ValueError,subprocess.TimeoutExpired)):
                        worker.probe_filesystem(fixture()['snapshot'],{})
                self.assertTrue(all(child.poll() is not None for child in children))
                with self.assertRaises(OSError): os.fstat(descriptors[0])

    def test_worker_has_only_fixed_readonly_subprocess_and_no_disk_write_api(self):
        tree = ast.parse((legacy.ROOT/'linux/ro_installer_manual.py').read_text())
        calls = [n for n in ast.walk(tree) if isinstance(n,ast.Call) and isinstance(n.func,ast.Attribute)
                 and isinstance(n.func.value,ast.Name) and n.func.value.id == 'subprocess']
        # Popen runs the read-only probes; run is run_tool: read-only mounts and blkid UUID searches of replace.
        self.assertEqual(sorted(c.func.attr for c in calls),['Popen','run'])
        self.assertEqual(calls[0].args[0].id,'argv')
        self.assertEqual(worker.MOUNT,'/usr/bin/mount'); self.assertEqual(worker.UMOUNT,'/usr/bin/umount')
        self.assertTrue(all(not any(k.arg=='shell' for k in c.keywords) for c in calls))
        programs={n.elts[0].value for n in ast.walk(tree) if isinstance(n,ast.Tuple) and n.elts and isinstance(n.elts[0],ast.Constant) and isinstance(n.elts[0].value,str) and n.elts[0].value.startswith('/usr/')}
        self.assertEqual(programs,{'/usr/sbin/blkid','/usr/sbin/fsck.fat','/usr/bin/btrfs'})
        self.assertFalse(any(k.arg=='shell' for k in calls[0].keywords))
        for n in ast.walk(tree):
            if isinstance(n,ast.Call) and isinstance(n.func,ast.Attribute) and isinstance(n.func.value,ast.Name) and n.func.value.id=='os':
                self.assertNotIn(n.func.attr,{'write','pwrite','truncate','ftruncate','system','unlink','remove'})
        out, err = io.StringIO(), io.StringIO()
        with mock.patch.object(worker.os,'geteuid',return_value=0), \
             mock.patch.object(sys,'argv',['worker','/dev/vda','{}','{}']), \
             mock.patch.object(worker,'probe_manual',side_effect=ValueError('PRIVATE')),redirect_stdout(out),redirect_stderr(err):
            self.assertEqual(worker.main(),2)
        self.assertEqual(out.getvalue()+err.getvalue(),'')


if __name__ == '__main__':
    unittest.main(verbosity=2)
