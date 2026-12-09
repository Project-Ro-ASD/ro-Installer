"""QEMU helper driver: request building and framing match the helper contract.

No VM: requests are fed to the real helper's parse_request(), and the transport
is exercised against a fake helper process.
"""
import importlib.machinery
import importlib.util
import io
import json
from pathlib import Path
import sys
import types
import unittest

ROOT = Path(__file__).resolve().parents[2]


def load(name, path):
    loader = importlib.machinery.SourceFileLoader(name, str(path))
    spec = importlib.util.spec_from_loader(name, loader)
    module = importlib.util.module_from_spec(spec)
    loader.exec_module(module)
    return module


driver = load('qemu_helper_driver', ROOT / 'scripts/qemu-helper-driver.py')
helper = load('ro_installer_helper_for_driver', ROOT / 'linux/ro-installer-helper')
gpt = load('ro_installer_gpt_for_driver', ROOT / 'linux/ro_installer_gpt.py')

IDENTITY = {'path': '/dev/vda', 'majorMinor': '253:0', 'size': 68719476736, 'diskSequence': 7}
FINGERPRINT = 'a' * 64
TABLE = 'b' * 64


def snapshot(partitions):
    return {'schemaVersion': 1, 'device': dict(IDENTITY), 'logicalSectorBytes': 512,
            'firstUsableSector': 2048, 'lastUsableSector': 134217694, 'entryCount': 128,
            'entryBytes': 128, 'primaryEntriesLba': 2, 'backupEntriesLba': 134217695,
            'diskGuid': '6e5ad67b-723a-41db-bcb7-7a4743a50e17', 'tableFingerprint': TABLE,
            'partitions': partitions}


WINDOWS_ESP = {'number': 1, 'startSector': 2048, 'endSector': 534527,
               'typeGuid': 'c12a7328-f81f-11d2-ba4b-00a0c93ec93b',
               'partitionGuid': '11111111-2222-4333-8444-555555555555',
               'attributesHex': '0000000000000000'}


def parse(request):
    return helper.parse_request(json.dumps(request).encode(), version=2)


class RequestTests(unittest.TestCase):
    def test_probe_systems_is_accepted_by_the_helper(self):
        self.assertEqual(parse(driver.probe_systems_request()).operation, 'probe-systems')

    def test_probe_disk_is_accepted_by_the_helper(self):
        self.assertEqual(parse(driver.probe_disk_request('/dev/vda')).disk, '/dev/vda')

    def test_full_install_binds_fingerprint_and_fixed_plan(self):
        request = driver.full_install_request(IDENTITY, FINGERPRINT, 'tr')
        parsed = parse(request)
        self.assertEqual(parsed.operation, 'install-full-disk')
        self.assertEqual(parsed.systems_fingerprint, FINGERPRINT)
        self.assertTrue(parsed.include_copy_progress)
        self.assertEqual(parsed.ui_language, 'tr')
        # The client plan must equal the helper's fixed full-disk contract.
        self.assertTrue(helper.same_plan_value(request['confirmedPlan'], helper.full_disk_plan(IDENTITY)))

    def test_full_plan_lists_three_partitions_in_order(self):
        plan = driver.full_disk_plan(IDENTITY)
        self.assertEqual([(o['type'], o['target']) for o in plan['storagePlan']['operations']][-3:],
                         [('format_efi', '/dev/vda1'), ('format_boot', '/dev/vda2'), ('format_btrfs_root', '/dev/vda3')])
        with self.assertRaises(helper.HelperError):
            parse({**driver.full_install_request(IDENTITY, FINGERPRINT), 'confirmedPlan': {**plan, 'layoutVersion': 1}})

    def test_full_install_never_sends_boot_policy_fields(self):
        request = driver.full_install_request(IDENTITY, FINGERPRINT)
        for forbidden in ('bootMenu', 'retainedSystems', 'systems'):
            self.assertNotIn(forbidden, request)
            self.assertNotIn(forbidden, request['confirmedPlan'])

    def test_full_install_rejects_bad_fingerprint_and_language(self):
        with self.assertRaises(driver.DriverError):
            driver.full_install_request(IDENTITY, 'A' * 64)
        with self.assertRaises(driver.DriverError):
            driver.full_install_request(IDENTITY, FINGERPRINT, 'xx')
        with self.assertRaises(driver.DriverError):
            driver.probe_disk_request('/dev/../sda')

    def test_largest_extent_and_intent_match_helper_compact_plan(self):
        snap = snapshot([WINDOWS_ESP])
        extent = driver.largest_extent(snap)
        self.assertEqual(extent, {'startSector': 534528, 'endSector': 134217694})
        intent = driver.free_space_intent(snap, extent)
        self.assertEqual(intent, gpt.compact_plan(snap, extent))
        self.assertEqual([intent[role]['number'] for role in ('esp', 'boot', 'root')], [2, 3, 4])
        self.assertEqual((intent['boot']['endSector'] - intent['boot']['startSector'] + 1) * 512, 2 * 1024**3)
        self.assertEqual(intent['layoutVersion'], 2)
        self.assertEqual(intent['esp']['startSector'] % 2048, 0)

    def test_free_space_requests_are_accepted_by_the_helper(self):
        snap = snapshot([WINDOWS_ESP])
        extent = driver.largest_extent(snap)
        validate = parse(driver.validate_free_space_request(snap, extent))
        self.assertEqual(validate.selected_extent, extent)
        intent = driver.free_space_intent(snap, extent)
        install = parse(driver.free_space_install_request(intent, FINGERPRINT))
        self.assertEqual(install.operation, 'install-free-space')
        self.assertEqual(install.systems_fingerprint, FINGERPRINT)
        self.assertEqual(install.confirmed_plan, intent)

    def test_replace_requests_are_accepted_by_the_helper(self):
        ext4 = {'number': 2, 'startSector': 534528, 'endSector': 134217694,
                'typeGuid': '0fc63daf-8483-4772-8e79-3d69d8477de4',
                'partitionGuid': '21111111-2222-4333-8444-555555555555', 'attributesHex': '0000000000000000'}
        snap = snapshot([WINDOWS_ESP, ext4])
        describe = parse(driver.describe_replace_request(snap))
        self.assertEqual(describe.operation, 'describe-replace-candidates')
        rows = [{'number': 2, 'fsUuid': '5f3c1d2e-0a1b-4c3d-8e4f-123456789abc', 'replaceable': True, 'reason': None}]
        row, identity = driver.replace_target(snap, rows, 2)
        self.assertEqual(identity, {'number': 2, 'partitionGuid': ext4['partitionGuid'], 'fsUuid': rows[0]['fsUuid']})
        validate = parse(driver.validate_replace_request(snap, identity, FINGERPRINT))
        self.assertEqual(validate.operation, 'validate-replace-plan')
        self.assertEqual(validate.replace_choices['number'], 2)
        with self.assertRaises(driver.DriverError):
            driver.replace_target(snap, rows, 3)
        with self.assertRaises(driver.DriverError):
            driver.validate_replace_request(snap, identity, 'xyz')

    def test_replace_install_request_keeps_the_plan_and_names_the_operation(self):
        plan = {'device': dict(IDENTITY), 'leftovers': [], 'replacedContent': {}}
        request = driver.replace_install_request(plan, FINGERPRINT)
        self.assertEqual(request['operation'], 'install-replace')
        self.assertIs(request['confirmedPlan'], plan)
        self.assertEqual(request['confirmedSystemsFingerprint'], FINGERPRINT)
        self.assertIs(request['confirmDestructive'], True)

    def shrink_fixture(self):
        ntfs = {'number': 2, 'startSector': 534528, 'endSector': 134217694,
                'typeGuid': 'ebd0a0a2-b9e5-4433-87c0-68b6b72699c7',
                'partitionGuid': '21111111-2222-4333-8444-555555555555', 'attributesHex': '0000000000000000'}
        snap = snapshot([WINDOWS_ESP, ntfs])
        size = (ntfs['endSector'] - ntfs['startSector'] + 1) * 512
        facts = {'deviceBytes': size, 'volumeBytes': ((size - 512) // 4096) * 4096 + 512, 'clusterBytes': 4096,
                 'minimumBytes': 5 * 1024**3, 'state': 'clean', 'inspectionFingerprint': 'c' * 64}
        row = {'number': 2, 'roMinBytes': 43 * 1024**3, 'roMaxBytes': 60 * 1024**3, 'roDefaultBytes': 50 * 1024**3,
               'inspectionFingerprint': 'c' * 64, 'fileSystem': 'ntfs'}
        return snap, ntfs, facts, row

    def test_shrink_requests_are_accepted_by_the_helper(self):
        snap, ntfs, facts, row = self.shrink_fixture()
        self.assertEqual(parse(driver.describe_shrink_request(snap)).operation, 'describe-shrink-candidates')
        found, part = driver.shrink_row(snap, [row], 2)
        self.assertEqual((found, part['partitionGuid']), (row, ntfs['partitionGuid']))
        ro = driver.choose_ro_bytes(row, 'min')
        validate = parse(driver.validate_shrink_request(snap, 2, ntfs['partitionGuid'], ro, row['inspectionFingerprint'],
                                                        FINGERPRINT, row['fileSystem']))
        self.assertEqual(validate.shrink_choices['fileSystem'], 'ntfs')
        for fs in ('ext4', 'btrfs'):
            self.assertEqual(parse(driver.validate_shrink_request(snap, 2, ntfs['partitionGuid'], ro, row['inspectionFingerprint'],
                                                                  FINGERPRINT, fs)).shrink_choices['fileSystem'], fs)
        self.assertEqual(validate.operation, 'validate-shrink-plan')
        self.assertEqual(validate.shrink_choices['roBytes'], 43 * 1024**3)
        plan = gpt.shrink_plan(snap, 2, ro, facts, 6 * 1024**3, {'number': 1}, True)
        install = parse(driver.shrink_install_request(plan, FINGERPRINT))
        self.assertEqual(install.operation, 'install-shrink')
        self.assertEqual(install.systems_fingerprint, FINGERPRINT)
        self.assertEqual(install.shrink_choices['number'], 2)
        self.assertEqual(install.shrink_choices['fileSystem'], 'ntfs')
        with self.assertRaises(driver.DriverError):
            driver.shrink_row(snap, [row], 3)

    def test_ro_size_choices_stay_inside_the_offered_bounds(self):
        row = self.shrink_fixture()[3]
        self.assertEqual([driver.choose_ro_bytes(row, c) for c in ('min', 'max', 'default', '47')],
                         [43 * 1024**3, 60 * 1024**3, 50 * 1024**3, 47 * 1024**3])
        for bad in ('42', '61', '0', 'big', '-1'):
            with self.subTest(bad=bad), self.assertRaises(driver.DriverError):
                driver.choose_ro_bytes(row, bad)
        with self.assertRaises(driver.DriverError):
            driver.choose_ro_bytes(dict(row, roMinBytes=None), 'min')

    def test_expected_leftovers_are_parsed_strictly(self):
        self.assertEqual(driver.parse_expect_leftovers(['ubuntu=delete', 'x=keep']), {'ubuntu': 'delete', 'x': 'keep'})
        for bad in ('ubuntu', 'ubuntu=remove', '=keep'):
            with self.assertRaises(driver.DriverError):
                driver.parse_expect_leftovers([bad])

    def test_too_small_or_stale_extent_is_refused(self):
        small = snapshot([dict(WINDOWS_ESP), dict(WINDOWS_ESP, number=2, startSector=40 * 2048 * 1024,
                                                      endSector=134217694,
                                                      partitionGuid='21111111-2222-4333-8444-555555555555')])
        with self.assertRaises(driver.DriverError):
            driver.free_space_intent(small, driver.largest_extent(small))
        with self.assertRaises(driver.DriverError):
            driver.free_space_intent(snapshot([WINDOWS_ESP]), {'startSector': 534528, 'endSector': 999999})

    def test_systems_expectation_is_checked_before_any_install(self):
        base = {'protocolVersion': 2, 'type': 'result', 'operation': 'probe-systems', 'ok': True,
                'unreadable': [], 'systemsFingerprint': FINGERPRINT}
        windows = dict(base, systems=[{'kind': 'windows', 'label': 'Windows'}])
        self.assertEqual(driver.check_systems(windows, 'windows'), FINGERPRINT)
        self.assertEqual(driver.check_systems(dict(base, systems=[]), 'none'), FINGERPRINT)
        for result, expect in ((windows, 'none'), (dict(base, systems=[]), 'windows'),
                               (dict(base, systems=[], unreadable=[{'disk': '/dev/vdb'}]), 'any'),
                               (dict(base, systems=[], extra=1), 'any')):
            with self.subTest(expect=expect), self.assertRaises(driver.DriverError):
                driver.check_systems(result, expect)
        internal = dict(base, systems=[], unreadable=[{'disk': '/dev/vdb', 'partitionNumber': 1}])
        self.assertEqual(driver.check_systems(internal, 'none', True), FINGERPRINT)
        with self.assertRaises(driver.DriverError):driver.check_systems(windows, 'none', True)

    def test_linux_expectation_is_exactly_one_linux_system(self):
        # VM fm10: u10's disk holds an old Fedora the scan must find (not "no systems").
        base = {'protocolVersion': 2, 'type': 'result', 'operation': 'probe-systems', 'ok': True,
                'unreadable': [], 'systemsFingerprint': FINGERPRINT}
        fedora = {'kind': 'linux', 'label': 'Fedora', 'disk': '/dev/vda', 'partitionNumber': 1}
        self.assertEqual(driver.check_systems(dict(base, systems=[fedora]), 'linux'), FINGERPRINT)
        for systems in ([], [{'kind': 'windows', 'label': 'Windows'}], [fedora, fedora]):
            with self.subTest(systems=systems), self.assertRaises(driver.DriverError):
                driver.check_systems(dict(base, systems=systems), 'linux')
        with self.assertRaises(driver.DriverError):
            driver.check_systems(dict(base, systems=[fedora]), 'none')


class ShrinkFlowTests(unittest.TestCase):
    """run_shrink against a scripted helper: the order of requests and what is graded."""

    def helper_for(self, row, calls):
        snap, ntfs, facts, _ = RequestTests('shrink_fixture').shrink_fixture()
        plan = gpt.shrink_plan(snap, 2, row.get('roMinBytes') or 43 * 1024**3, facts, 6 * 1024**3, {'number': 1}, True)

        def helper(request, out):
            calls.append(request['operation'])
            if request['operation'] == 'probe-free-space':
                return {'snapshot': snap}
            if request['operation'] == 'describe-shrink-candidates':
                return {'candidates': [row], 'esp': {'number': 1}, 'espReason': None}
            if request['operation'] == 'validate-shrink-plan':
                if not row['shrinkable']:
                    raise driver.DriverError('INVALID_REQUEST', 'Partition is not shrinkable.')
                return {'plan': plan}
            return {'installed': True}
        return helper

    def args(self, **kw):
        base = dict(disk='/dev/vda', shrink_number=2, ro_size='min', expect_reason='', expect_state='', ui_language='en')
        return types.SimpleNamespace(**{**base, **kw})

    def row(self, **kw):
        row = {'number': 2, 'shrinkable': True, 'reason': None, 'state': 'clean', 'roMinBytes': 43 * 1024**3,
               'roMaxBytes': 60 * 1024**3, 'roDefaultBytes': 50 * 1024**3, 'inspectionFingerprint': 'c' * 64}
        return {**row, **kw}

    def test_clean_row_is_validated_then_installed(self):
        calls, sink = [], Sink()
        driver.run_shrink(self.args(expect_state='clean'), sink, self.helper_for(self.row(), calls), FINGERPRINT)
        self.assertEqual(calls, ['probe-free-space', 'describe-shrink-candidates', 'validate-shrink-plan', 'install-shrink'])
        self.assertTrue(any(line.startswith('SHRINK_PLAN ') for line in sink.lines))
        self.assertEqual(sink.lines[-1], 'INSTALL_OK operation=install-shrink')

    def test_refusal_is_graded_without_an_install(self):
        calls, sink = [], Sink()
        refused = self.row(shrinkable=False, reason='hibernated', inspectionFingerprint=None)
        driver.run_shrink(self.args(expect_reason='hibernated'), sink, self.helper_for(refused, calls), FINGERPRINT)
        self.assertNotIn('install-shrink', calls)
        self.assertEqual(sink.lines[-1], 'DESCRIBE_OK number=2 reason=hibernated')
        with self.assertRaises(driver.DriverError):
            driver.run_shrink(self.args(expect_reason='dirty'), Sink(), self.helper_for(refused, []), FINGERPRINT)

    def test_unexpected_state_or_shrinkable_refusal_stops_before_any_write(self):
        calls = []
        with self.assertRaises(driver.DriverError):
            driver.run_shrink(self.args(expect_state='resumable'), Sink(), self.helper_for(self.row(), calls), FINGERPRINT)
        refused = self.row(shrinkable=False, reason='dirty')
        with self.assertRaises(driver.DriverError):
            driver.run_shrink(self.args(), Sink(), self.helper_for(refused, calls), FINGERPRINT)
        self.assertNotIn('install-shrink', calls)


V2_DEVICE = dict(IDENTITY, size=64 * 1024 ** 3)


def v2_snapshot(partitions, form='gpt'):
    if form == 'other':
        return {'schemaVersion': 2, 'partitionTable': 'other', 'device': dict(V2_DEVICE), 'logicalSectorBytes': 512,
                'tableFingerprint': TABLE, 'partitions': [], 'reason': 'blank', 'kernelPartitions': [], 'signature': None}
    return {'schemaVersion': 2, 'partitionTable': 'gpt', 'device': dict(V2_DEVICE), 'logicalSectorBytes': 512,
            'firstUsableSector': 2048, 'lastUsableSector': 134217694, 'entryCount': 128, 'entryBytes': 128,
            'primaryEntriesLba': 2, 'backupEntriesLba': 134217695, 'diskGuid': '6e5ad67b-723a-41db-bcb7-7a4743a50e17',
            'tableFingerprint': TABLE, 'partitions': partitions}


def v2_row(number, start_mib, size_mib, name='x', type_guid='0fc63daf-8483-4772-8e79-3d69d8477de4'):
    return {'number': number, 'startSector': start_mib * 2048, 'endSector': (start_mib + size_mib) * 2048 - 1,
            'typeGuid': type_guid, 'partitionGuid': '%08x-2222-4333-8444-555555555555' % number,
            'attributesHex': '0000000000000000', 'name': name}


class ManualV2Tests(unittest.TestCase):
    """The manual v2 driver: the plan language resolves to what the helper's planner accepts; the request order and
    the refusal grading are what the harness depends on. No VM."""

    def plan(self, snapshot, spec, floors=None):
        request = driver.canonical_v2_request(driver.resolve_v2_spec(spec, snapshot, floors))
        return request, gpt.manual_plan_v2(snapshot, request)

    def test_blank_disk_new_table_fill_and_prev(self):
        spec = {'newTable': True, 'operations': [
            {'kind': 'create', 'startMiB': 'prev', 'sizeMiB': 600, 'fileSystem': 'vfat', 'mountPoint': '/boot/efi',
             'label': 'RoASD_EFI', 'gptName': 'RoASD_EFI', 'flags': ['esp']},
            {'kind': 'create', 'startMiB': 'prev', 'sizeMiB': 2048, 'fileSystem': 'ext4', 'mountPoint': '/boot'},
            {'kind': 'create', 'startMiB': 'prev', 'sizeMiB': 'fill', 'fileSystem': 'btrfs', 'mountPoint': '/'}]}
        request, plan = self.plan(v2_snapshot([], 'other'), spec)
        self.assertEqual([op['startMiB'] for op in request['operations']], [1, 601, 2649])
        self.assertLess(plan['lastUsableSector'] - plan['partitions'][-1]['endSector'], 2048)
        self.assertEqual(request['operations'][1]['reservedPercent'], 5)

    def test_neighbour_sizes_and_after(self):
        snap = v2_snapshot([v2_row(1, 1, 600, type_guid='c12a7328-f81f-11d2-ba4b-00a0c93ec93b'), v2_row(2, 601, 4096),
                            v2_row(3, 4697, 3072),
                            v2_row(4, 7769, 4096, type_guid='ebd0a0a2-b9e5-4433-87c0-68b6b72699c7')])
        spec = {'newTable': False, 'operations': [
            {'kind': 'keep', 'number': 1, 'fileSystem': 'vfat', 'mountPoint': '/boot/efi'},
            {'kind': 'resize', 'number': 2, 'sizeMiB': {'through': 3}, 'fileSystem': 'ext4', 'mountPoint': None},
            {'kind': 'delete', 'number': 3},
            {'kind': 'resize', 'number': 4, 'sizeMiB': {'deltaMiB': -1024}, 'fileSystem': 'ntfs', 'mountPoint': None},
            {'kind': 'create', 'startMiB': {'after': 4}, 'sizeMiB': 2048, 'fileSystem': 'ext4', 'mountPoint': '/boot'},
            {'kind': 'create', 'startMiB': 'prev', 'sizeMiB': 'fill', 'fileSystem': 'btrfs', 'mountPoint': '/'}]}
        request, plan = self.plan(snap, spec)
        grown = next(op for op in request['operations'] if op['kind'] == 'resize' and op['number'] == 2)
        self.assertEqual(grown['sizeMiB'], 4096 + 3072)
        shrunk = next(op for op in request['operations'] if op['kind'] == 'resize' and op['number'] == 4)
        self.assertEqual(shrunk['sizeMiB'], 3072)
        self.assertEqual([r['number'] for r in plan['removed']], [3])
        boot = next(op for op in request['operations'] if op.get('mountPoint') == '/boot')
        self.assertEqual(boot['startMiB'], 7769 + 3072)

    def test_keep_floor_plus_and_errors(self):
        snap = v2_snapshot([v2_row(1, 1, 600), v2_row(2, 601, 20000)])
        spec = {'newTable': False, 'operations': [
            {'kind': 'resize', 'number': 2, 'sizeMiB': {'keepFloorPlusMiB': 512}, 'fileSystem': 'ntfs', 'mountPoint': None}]}
        self.assertTrue(driver.v2_needs_floors(spec))
        request = driver.resolve_v2_spec(spec, snap, {2: 10 * 1024 ** 3 + 1})
        self.assertEqual(request['operations'][0]['sizeMiB'], 10240 + 1 + 512)
        with self.assertRaises(driver.DriverError):
            driver.resolve_v2_spec(spec, snap, {})
        with self.assertRaises(driver.DriverError):
            driver.resolve_v2_spec({'operations': [{'kind': 'resize', 'number': 9, 'sizeMiB': {'through': 1}}]}, snap)
        with self.assertRaises(driver.DriverError):
            driver.resolve_v2_spec({'operations': [{'kind': 'frobnicate'}]}, snap)

    def test_4096_byte_sector_disk_uses_one_mib_starts(self):
        snap = dict(v2_snapshot([], 'other'), logicalSectorBytes=4096)
        request = driver.resolve_v2_spec({'newTable': True, 'operations': [
            {'kind': 'create', 'startMiB': 'prev', 'sizeMiB': 600, 'fileSystem': 'vfat', 'mountPoint': '/boot/efi', 'flags': ['esp']},
            {'kind': 'create', 'startMiB': 'prev', 'sizeMiB': 'fill', 'fileSystem': 'btrfs', 'mountPoint': '/'}]}, snap)
        self.assertEqual([op['startMiB'] for op in request['operations']], [1, 601])
        # the usable range ends at total - 16384/4096 - 2 sectors: the fill stops on the last whole MiB inside it
        total = 64 * 1024 ** 3 // 4096
        self.assertEqual(request['operations'][1]['sizeMiB'], (total - 4 - 2 + 1 - 601 * 256) // 256)
        self.assertEqual(gpt.manual_plan_v2(snap, driver.canonical_v2_request(request))['logicalSectorBytes'], 4096)

    def test_requests_are_accepted_by_the_helper(self):
        snap = v2_snapshot([], 'other')
        manual = driver.canonical_v2_request(driver.resolve_v2_spec({'newTable': True, 'operations': [
            {'kind': 'create', 'startMiB': 'prev', 'sizeMiB': 600, 'fileSystem': 'vfat', 'mountPoint': '/boot/efi', 'flags': ['esp']},
            {'kind': 'create', 'startMiB': 'prev', 'sizeMiB': 2048, 'fileSystem': 'ext4', 'mountPoint': '/boot'},
            {'kind': 'create', 'startMiB': 'prev', 'sizeMiB': 'fill', 'fileSystem': 'btrfs', 'mountPoint': '/'}]}, snap))
        self.assertEqual(parse(driver.probe_manual_v2_request('/dev/vda')).operation, 'probe-manual-v2')
        self.assertEqual(parse(driver.validate_manual_v2_request(snap, manual, FINGERPRINT, False)).operation,
                         'validate-manual-plan')
        install = parse(driver.install_manual_v2_request(
            snap, manual, FINGERPRINT, [{'number': 2, 'kind': 'linux'}, {'number': 0, 'kind': 'unknown'}]))
        self.assertEqual(install.operation, 'install-manual')
        self.assertIs(install.confirmed_reuses, False)
        self.assertIs(parse(driver.install_manual_v2_request(snap, manual, FINGERPRINT, [], reuses=True)).confirmed_reuses, True)

    def test_refusal_parsing(self):
        parse_refusal = lambda text, code='INVALID_REQUEST': driver.parse_refusal(driver.DriverError(code, text))
        self.assertEqual(parse_refusal('Manual plan refused: lvm_raid 2'), ('lvm_raid', 2))
        self.assertEqual(parse_refusal('Manual plan refused: erase_systems'), ('erase_systems', None))
        self.assertEqual(parse_refusal('Manual plan invalid: overlap'), ('overlap', None))
        self.assertIsNone(parse_refusal('Device changed', 'DEVICE_CHANGED'))
        self.assertIsNone(parse_refusal('Manual plan refused: dirty 3', 'DEVICE_CHANGED'))
        self.assertEqual(driver.parse_expected_refusal('lvm_raid:2'), ('lvm_raid', 2))
        self.assertEqual(driver.parse_expected_refusal('erase_systems'), ('erase_systems', None))

    def args(self, **kw):
        base = dict(disk='/dev/vda', v2_plan='', ui_language='en', expect_refusal='', confirm_erase=False, expect_erased=None,
                    list_erased=False, expect_install_failure=False, expect_reuses_esp_fedora=False)
        return types.SimpleNamespace(**{**base, **kw})

    def run_flow(self, spec, answers, **kw):
        """answers: operation (validate with eraseSystems: 'validate-manual-plan:erase') -> the answers in the order asked."""
        import os
        import tempfile
        calls, sink = [], Sink()
        with tempfile.NamedTemporaryFile('w', suffix='.json', delete=False) as handle:
            json.dump(spec, handle)
        self.addCleanup(os.unlink, handle.name)
        queue = {key: list(value) for key, value in answers.items()}

        self.sent = []

        def helper(request, out):
            self.sent.append(request)
            key = request['operation']
            if key == 'validate-manual-plan' and request['eraseSystems']:
                key += ':erase'
            calls.append(key)
            value = queue[key].pop(0)
            if isinstance(value, Exception):
                raise value
            return value
        error = None
        try:
            driver.run_manual_v2(self.args(v2_plan=handle.name, **kw), sink, helper, FINGERPRINT)
        except driver.DriverError as caught:
            error = caught
        return calls, sink, error

    SPEC = {'newTable': True, 'operations': [
        {'kind': 'create', 'startMiB': 'prev', 'sizeMiB': 600, 'fileSystem': 'vfat', 'mountPoint': '/boot/efi', 'flags': ['esp']},
        {'kind': 'create', 'startMiB': 'prev', 'sizeMiB': 2048, 'fileSystem': 'ext4', 'mountPoint': '/boot'},
        {'kind': 'create', 'startMiB': 'prev', 'sizeMiB': 'fill', 'fileSystem': 'btrfs', 'mountPoint': '/'}]}
    PLAN = {'mode': 'manual', 'partitions': [], 'removed': [], 'newTable': True}

    def refused(self, text):
        return driver.DriverError('INVALID_REQUEST', text)

    def snap(self):
        return {'snapshot': v2_snapshot([], 'other')}

    def test_plain_install_flow(self):
        calls, sink, error = self.run_flow(self.SPEC, {
            'probe-manual-v2': [self.snap()],
            'validate-manual-plan': [{'plan': self.PLAN, 'erasedSystems': []}],
            'install-manual': [{'installed': True}]}, expect_erased='')
        self.assertIsNone(error)
        self.assertEqual(calls, ['probe-manual-v2', 'validate-manual-plan', 'install-manual'])
        self.assertEqual(sink.lines[-1], 'INSTALL_OK operation=install-manual')

    def test_erase_flow_asks_again_and_installs_the_confirmed_list(self):
        calls, sink, error = self.run_flow(self.SPEC, {
            'probe-manual-v2': [self.snap()],
            'validate-manual-plan': [self.refused('Manual plan refused: erase_systems')],
            'validate-manual-plan:erase': [{'plan': self.PLAN, 'erasedSystems': [{'number': 2, 'kind': 'linux'}]}],
            'install-manual': [{'installed': True}]}, confirm_erase=True, expect_erased='2:linux')
        self.assertIsNone(error)
        self.assertEqual(calls, ['probe-manual-v2', 'validate-manual-plan', 'validate-manual-plan:erase', 'install-manual'])
        # without --confirm-erase the refusal is the end of the run
        calls, sink, error = self.run_flow(self.SPEC, {
            'probe-manual-v2': [self.snap()],
            'validate-manual-plan': [self.refused('Manual plan refused: erase_systems')]})
        self.assertEqual(error.code, 'INVALID_REQUEST')
        self.assertNotIn('install-manual', calls)

    def test_esp_fedora_reuse_is_printed_and_can_be_required(self):
        # D2 (u10): the helper's verdict that the kept ESP's EFI/fedora is the erased old Fedora's.
        answer = lambda reuses: {
            'probe-manual-v2': [self.snap()],
            'validate-manual-plan': [self.refused('Manual plan refused: erase_systems')],
            'validate-manual-plan:erase': [{'plan': self.PLAN, 'erasedSystems': [{'number': 2, 'kind': 'linux'}],
                                            'reusesEspFedora': reuses}],
            'install-manual': [{'installed': True}]}
        calls, sink, error = self.run_flow(self.SPEC, answer(True), confirm_erase=True, expect_erased='2:linux',
                                           expect_reuses_esp_fedora=True)
        self.assertIsNone(error)
        self.assertIn('V2_REUSES_ESP_FEDORA true', sink.lines)
        self.assertIs(self.sent[-1]['confirmedReusesEspFedora'], True)  # the install repeats the verdict
        calls, sink, error = self.run_flow(self.SPEC, answer(False), confirm_erase=True, expect_erased='2:linux',
                                           expect_reuses_esp_fedora=True)
        self.assertEqual(error.code, 'UNEXPECTED_ESP_REUSE')
        self.assertNotIn('install-manual', calls)
        self.assertIn('V2_REUSES_ESP_FEDORA false', sink.lines)

    def test_wrong_erased_list_stops_before_the_install(self):
        calls, sink, error = self.run_flow(self.SPEC, {
            'probe-manual-v2': [self.snap()],
            'validate-manual-plan': [{'plan': self.PLAN, 'erasedSystems': [{'number': 3, 'kind': 'windows'}]}]},
            expect_erased='2:linux')
        self.assertEqual(error.code, 'UNEXPECTED_ERASED')
        self.assertNotIn('install-manual', calls)

    def test_expected_refusal_needs_both_validation_and_install_to_refuse(self):
        calls, sink, error = self.run_flow(self.SPEC, {
            'probe-manual-v2': [self.snap()],
            'validate-manual-plan': [self.refused('Manual plan refused: lvm_raid 2')],
            'install-manual': [self.refused('Manual plan refused: lvm_raid 2')]}, expect_refusal='lvm_raid:2')
        self.assertIsNone(error)
        self.assertEqual(sink.lines[-1], 'REFUSED_INSTALL code=lvm_raid number=2')
        calls, sink, error = self.run_flow(self.SPEC, {
            'probe-manual-v2': [self.snap()], 'validate-manual-plan': [self.refused('Manual plan refused: dirty 2')]},
            expect_refusal='lvm_raid:2')
        self.assertEqual(error.code, 'UNEXPECTED_REFUSAL')
        calls, sink, error = self.run_flow(self.SPEC, {
            'probe-manual-v2': [self.snap()],
            'validate-manual-plan': [{'plan': {'mode': 'manual'}, 'erasedSystems': []}]}, expect_refusal='lvm_raid:2')
        self.assertEqual(error.code, 'UNEXPECTED_ACCEPT')
        self.assertNotIn('install-manual', calls)
        calls, sink, error = self.run_flow(self.SPEC, {
            'probe-manual-v2': [self.snap()], 'validate-manual-plan': [self.refused('Manual plan refused: lvm_raid 2')],
            'install-manual': [{'installed': True}]}, expect_refusal='lvm_raid:2')
        self.assertEqual(error.code, 'UNEXPECTED_ACCEPT')

    def test_list_erased_prints_what_the_confirmation_would_erase(self):
        calls, sink, error = self.run_flow(self.SPEC, {
            'probe-manual-v2': [self.snap()],
            'validate-manual-plan': [self.refused('Manual plan refused: erase_systems')],
            'validate-manual-plan:erase': [{'plan': {}, 'erasedSystems': [{'number': 0, 'kind': 'unknown'}]}],
            'install-manual': [self.refused('Manual plan refused: erase_systems')]},
            expect_refusal='erase_systems', list_erased=True)
        self.assertIsNone(error)
        self.assertIn('V2_ERASED 0:unknown', sink.lines)

    def test_install_failure_before_a_write_is_recorded(self):
        answers = lambda last: {'probe-manual-v2': [self.snap()],
                                'validate-manual-plan': [{'plan': self.PLAN, 'erasedSystems': []}], 'install-manual': [last]}
        calls, sink, error = self.run_flow(self.SPEC, answers(driver.DriverError('INSTALL_FAILED', 'LVM')),
                                           expect_install_failure=True)
        self.assertIsNone(error)
        self.assertTrue(sink.lines[-1].startswith('INSTALL_REFUSED code=INSTALL_FAILED'))
        calls, sink, error = self.run_flow(self.SPEC, answers({'installed': True}), expect_install_failure=True)
        self.assertEqual(error.code, 'UNEXPECTED_ACCEPT')

    def test_large_v2_frames_are_read_but_other_frames_keep_the_limit(self):
        big = json.dumps({'protocolVersion': 2, 'type': 'result', 'operation': 'probe-manual-v2', 'ok': True,
                          'snapshot': {'pad': 'x' * 100000}})
        result = driver.call(driver.probe_manual_v2_request('/dev/vda'), Sink(), spawn=lambda *a, **k: FakeProcess([big]))
        self.assertTrue(result['ok'])
        other = json.dumps({'protocolVersion': 2, 'type': 'result', 'operation': 'probe-systems', 'ok': True,
                            'pad': 'x' * 100000})
        with self.assertRaises(driver.DriverError):
            driver.call(driver.probe_systems_request(), Sink(), spawn=lambda *a, **k: FakeProcess([other]))


class FakeProcess:
    def __init__(self, lines, status=0):
        self.stdin = io.BytesIO()
        self.stdin.close = lambda: None
        self.stdout = [line.encode() + b'\n' for line in lines]
        self.status = status
        self.argv = None

    def wait(self):
        return self.status

    def kill(self):
        pass


class Sink:
    def __init__(self):
        self.lines = []

    def line(self, text):
        self.lines.append(text)


class TransportTests(unittest.TestCase):
    def call(self, request, lines, status=0):
        process = FakeProcess(lines, status)

        def popen(argv, **kwargs):
            process.argv = argv
            self.assertEqual(kwargs['env']['PATH'], '/usr/sbin:/usr/bin')
            return process
        sink = Sink()
        result = driver.call(request, sink, spawn=popen)
        sent = process.stdin.getvalue()
        self.assertTrue(sent.endswith(b'\n'))
        self.assertEqual(json.loads(sent), request)
        self.assertEqual(process.argv, ['/usr/libexec/ro-installer-helper', '--protocol=2'])
        return result, sink

    def test_install_stream_progress_and_result(self):
        request = driver.full_install_request(IDENTITY, FINGERPRINT)
        frames = [json.dumps(f) for f in (
            {'protocolVersion': 2, 'type': 'progress', 'stage': 1, 'progress': 0.1, 'messageKey': 'k'},
            {'protocolVersion': 2, 'type': 'copy-progress', 'phase': 'main', 'bytesProcessed': 5,
             'bytesPerSecond': None, 'etaSeconds': None},
            {'protocolVersion': 2, 'type': 'session-report', 'status': 'available', 'report': {}},
            {'protocolVersion': 2, 'type': 'result', 'operation': 'install-full-disk', 'ok': True,
             'installed': True})]
        result, sink = self.call(request, frames)
        self.assertTrue(result['installed'])
        self.assertTrue(any(line.startswith('progress stage=1') for line in sink.lines))

    def test_helper_error_and_bad_frames_fail(self):
        request = driver.probe_systems_request()
        error = json.dumps({'protocolVersion': 2, 'type': 'result', 'operation': 'probe-systems', 'ok': False,
                            'error': {'code': 'DEVICE_CHANGED', 'message': 'x'}})
        with self.assertRaisesRegex(driver.DriverError, 'DEVICE_CHANGED'):
            self.call(request, [error], status=4)
        for frames in (['{"protocolVersion":1,"type":"result"}'],
                       ['{"protocolVersion":2,"type":"progress","stage":1}'],
                       ['{"protocolVersion":2,"a":1,"a":2}'], []):
            with self.subTest(frames=frames), self.assertRaises((driver.DriverError, ValueError)):
                self.call(request, frames)


class CampaignOneTests(unittest.TestCase):
    """VM campaign 1: the failing stage-8 check never reached the driver output,
    and a parse-time refusal (l3) became PROTOCOL_ERROR."""
    call = TransportTests.call

    def test_every_install_asks_for_the_failure_detail(self):
        snap = {'device': dict(IDENTITY), 'tableFingerprint': TABLE}
        intent = {'device': dict(IDENTITY)}
        for request in (driver.full_install_request(IDENTITY, FINGERPRINT),
                        driver.free_space_install_request(intent, FINGERPRINT),
                        driver.replace_install_request(intent, FINGERPRINT),
                        driver.shrink_install_request(intent, FINGERPRINT),
                        driver.install_manual_v2_request(snap, {}, FINGERPRINT, [])):
            with self.subTest(operation=request['operation']):
                self.assertIs(request['includeFailureTail'], True)
        self.assertNotIn('includeFailureTail', driver.probe_systems_request())

    def test_failure_detail_is_printed_line_by_line(self):
        request = driver.full_install_request(IDENTITY, FINGERPRINT)
        frames = [json.dumps(f) for f in (
            {'protocolVersion': 2, 'type': 'failure-detail', 'untouched': False, 'tool': 'ro-installer', 'stage': 8,
             'lines': ['HATA: /dev/vda1 üzerinde 3 imza bulundu.', 'Yeni bölümlerde eski imza kalmış.']},
            {'protocolVersion': 2, 'type': 'result', 'operation': 'install-full-disk', 'ok': False,
             'error': {'code': 'INSTALL_FAILED', 'message': 'x'}})]
        with self.assertRaisesRegex(driver.DriverError, 'INSTALL_FAILED'):
            self.call(request, frames, status=8)
        process = FakeProcess(frames, 8)
        sink = Sink()
        with self.assertRaises(driver.DriverError):
            driver.call(request, sink, spawn=lambda *a, **k: process)
        self.assertEqual(sink.lines, [
            'DETAIL untouched=False tool=ro-installer stage=8 lines=2',
            'DETAIL_LINE HATA: /dev/vda1 üzerinde 3 imza bulundu.',
            'DETAIL_LINE Yeni bölümlerde eski imza kalmış.'])
        # Only an install may carry one.
        with self.assertRaisesRegex(driver.DriverError, 'PROTOCOL_ERROR'):
            self.call(driver.probe_systems_request(), frames[:1])

    def test_parse_refusal_without_operation_is_the_helpers_error(self):
        request = driver.probe_systems_request()
        refusal = {'protocolVersion': 2, 'type': 'result', 'operation': None, 'ok': False,
                   'error': {'code': 'INVALID_REQUEST', 'message': 'Shrink is not offered: FACT_REFUSALS'}}
        with self.assertRaisesRegex(driver.DriverError, 'INVALID_REQUEST') as raised:
            self.call(request, [json.dumps(refusal)], status=2)
        self.assertEqual(raised.exception.code, 'INVALID_REQUEST')
        # A success always names its operation.
        with self.assertRaisesRegex(driver.DriverError, 'PROTOCOL_ERROR'):
            self.call(request, [json.dumps({**refusal, 'ok': True})])
        with self.assertRaisesRegex(driver.DriverError, 'PROTOCOL_ERROR'):
            self.call(request, [json.dumps({**refusal, 'operation': 'probe-disk'})], status=2)


if __name__ == '__main__':
    sys.dont_write_bytecode = True
    unittest.main(verbosity=2)
