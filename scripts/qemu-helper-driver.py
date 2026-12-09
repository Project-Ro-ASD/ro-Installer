#!/usr/bin/python3 -I
"""QEMU acceptance driver: speaks helper protocol v2 like the GUI client.

Runs as root inside the disposable live VM (started through QGA) and talks to
the packaged /usr/libexec/ro-installer-helper exactly as
lib/services/helper_client.dart does: one JSON request line on stdin, closed
input, newline-framed JSON messages on stdout, one final result. It never
writes a disk itself; every mutation goes through the helper's own admission.

Every line is mirrored to the serial console so the host harness can grade the
run from serial.log even when QGA output is lost.
"""
import argparse
import json
import os
import re
import subprocess
import sys

HELPER_ARGV = ('/usr/libexec/ro-installer-helper', '--protocol=2')
# Phase 2a / F (u16, u17): the TEST passphrase of encrypted rows. Lower-case letters without `i` and digits only: the
# same scan codes give the same characters in the US and Turkish Q console keymaps, so test-qemu-boot-menu.sh can type
# it at boot with QMP send-key whatever keymap the installed initramfs has. Never a real secret.
LUKS_TEST_PASSPHRASE = b'rotestluks2026'
PROTOCOL_VERSION = 2
MAX_LINE = 65536
MAX_OUTPUT = 4 * 1024 * 1024
# Manual v2 answers (probe, validate) may carry a 64-entry table or a plan: the helper's V2_MAX_MESSAGE_BYTES.
MAX_LINE_V2 = 131072 + 4096
V2_MANUAL_OPERATIONS = ('probe-manual-v2', 'validate-manual-plan')
MIB = 1048576
ESP_BYTES = 512 * 1024 * 1024
BOOT_BYTES = 2 * 1024 ** 3
MIN_ROOT_BYTES = 40 * 1024 ** 3
LAYOUT_VERSION = 2
UI_LANGUAGES = ('tr', 'en', 'es', 'de', 'fr', 'pt_BR', 'it', 'ru', 'ar', 'fa', 'zh_CN', 'ja')
DISK_PATTERN = re.compile(r'/dev/[A-Za-z0-9_-]{1,128}')
FINGERPRINT = re.compile(r'[0-9a-f]{64}')
SUBVOLUMES = {'root': '/', 'home': '/home', 'var_log': '/var/log',
              'var_cache': '/var/cache', 'var_tmp': '/var/tmp'}


class DriverError(Exception):
    def __init__(self, code, detail=''):
        super().__init__(code)
        self.code = code
        self.detail = detail


def same_value(a, b):
    dump = lambda v: json.dumps(v, sort_keys=True, separators=(',', ':'))
    return dump(a) == dump(b)


def require_disk(disk):
    if not isinstance(disk, str) or not DISK_PATTERN.fullmatch(disk):
        raise DriverError('INVALID_REQUEST', 'disk path')
    return disk


def require_fingerprint(value):
    if not isinstance(value, str) or not FINGERPRINT.fullmatch(value):
        raise DriverError('INVALID_REQUEST', 'systems fingerprint')
    return value


def device_identity(device, disk):
    """The helper's public identity, checked like DeviceIdentity.fromJson."""
    if (not isinstance(device, dict) or set(device) != {'path', 'majorMinor', 'size', 'diskSequence'}
            or device['path'] != disk
            or not isinstance(device['majorMinor'], str)
            or not re.fullmatch(r'(0|[1-9][0-9]*):(0|[1-9][0-9]*)', device['majorMinor'])
            or type(device['size']) is not int or device['size'] <= 0
            or type(device['diskSequence']) is not int or device['diskSequence'] <= 0):
        raise DriverError('PROTOCOL_ERROR', 'device identity')
    return dict(device)


def expected_device(identity):
    return {key: identity[key] for key in ('majorMinor', 'size', 'diskSequence')}


# --- Request builders (pure; unit tested without a VM) ----------------------

def probe_systems_request():
    return {'protocolVersion': PROTOCOL_VERSION, 'operation': 'probe-systems'}


def probe_disk_request(disk):
    return {'protocolVersion': PROTOCOL_VERSION, 'operation': 'probe-disk', 'disk': require_disk(disk)}


def full_disk_plan(identity):
    """Mirror of ApprovedFullDiskPlan.json / the helper's fixed contract."""
    disk = identity['path']
    sep = 'p' if any(word in disk for word in ('nvme', 'loop', 'mmcblk')) else ''
    operations = [{'type': kind, 'target': target, 'destructive': True} for kind, target in (
        ('wipe_disk', disk), ('create_efi', disk), ('create_boot', disk), ('create_btrfs_root', disk),
        ('format_efi', disk + sep + '1'), ('format_boot', disk + sep + '2'),
        ('format_btrfs_root', disk + sep + '3'))]
    return {'schemaVersion': 1, 'layoutVersion': LAYOUT_VERSION, 'device': dict(identity), 'partitionTable': 'gpt',
            'espBytes': ESP_BYTES, 'espFileSystem': 'fat32', 'bootBytes': BOOT_BYTES,
            'bootFileSystem': 'ext4', 'diskSwap': False,
            'subvolumes': dict(SUBVOLUMES),
            'storagePlan': {'planId': 'full-' + re.sub(r'[^A-Za-z0-9._-]', '_', disk),
                            'mode': 'full', 'targetDisk': disk, 'fileSystem': 'btrfs',
                            'operations': operations, 'destructiveOperations': operations}}


def full_install_request(identity, systems_fingerprint, ui_language='en', copy_progress=True):
    """installWithReport(..., confirmedPlan:, systemsFingerprint:) at protocol 2."""
    if ui_language not in UI_LANGUAGES:
        raise DriverError('INVALID_REQUEST', 'ui language')
    request = {
        'protocolVersion': PROTOCOL_VERSION,
        'operation': 'install-full-disk',
        'disk': require_disk(identity['path']),
        'partitionMethod': 'full',
        'fileSystem': 'btrfs',
        'confirmDestructive': True,
        'expectedDevice': expected_device(identity),
        'confirmedSystemsFingerprint': require_fingerprint(systems_fingerprint),
        'uiLanguage': ui_language,
        'confirmedPlan': full_disk_plan(identity),
        'includeFailureTail': True,
    }
    if copy_progress:
        request['includeCopyProgress'] = True
    return request


def probe_free_space_request(disk):
    return {'protocolVersion': PROTOCOL_VERSION, 'operation': 'probe-free-space', 'disk': require_disk(disk)}


def free_extents(snapshot):
    """GptDiskSnapshot.freeExtents: maximal gaps between sorted partitions."""
    parts = sorted(snapshot['partitions'], key=lambda p: p['startSector'])
    result, cursor = [], snapshot['firstUsableSector']
    for part in parts:
        if cursor < part['startSector']:
            result.append({'startSector': cursor, 'endSector': part['startSector'] - 1})
        cursor = part['endSector'] + 1
    if cursor <= snapshot['lastUsableSector']:
        result.append({'startSector': cursor, 'endSector': snapshot['lastUsableSector']})
    return result


def largest_extent(snapshot):
    extents = free_extents(snapshot)
    if not extents:
        raise DriverError('NO_FREE_SPACE')
    return max(extents, key=lambda e: (e['endSector'] - e['startSector'], -e['startSector']))


def free_space_intent(snapshot, extent):
    """FreeSpaceInstallationPlan.build(...).intentJson."""
    if not any(same_value(extent, e) for e in free_extents(snapshot)):
        raise DriverError('INVALID_REQUEST', 'extent is not a current maximal gap')
    used = {p['number'] for p in snapshot['partitions']}
    slots = [n for n in range(1, snapshot['entryCount'] + 1) if n not in used][:3]
    if len(slots) != 3:
        raise DriverError('INVALID_REQUEST', 'three GPT slots required')
    sector = snapshot['logicalSectorBytes']
    align = 1048576 // sector
    esp_start = (extent['startSector'] + align - 1) // align * align
    esp_end = esp_start + ESP_BYTES // sector - 1
    boot_start = esp_end + 1
    boot_end = boot_start + BOOT_BYTES // sector - 1
    root_start = boot_end + 1
    root_end = (extent['endSector'] + 1) // align * align - 1
    if root_start > root_end or (root_end - root_start + 1) * sector < MIN_ROOT_BYTES:
        raise DriverError('INVALID_REQUEST', 'extent below the aligned safety floor')
    return {'schemaVersion': 1, 'layoutVersion': LAYOUT_VERSION, 'mode': 'free_space', 'device': dict(snapshot['device']),
            'tableFingerprint': snapshot['tableFingerprint'],
            'selectedExtent': {'startSector': extent['startSector'], 'endSector': extent['endSector']},
            'fileSystem': 'btrfs', 'diskSwap': False,
            'esp': {'number': slots[0], 'startSector': esp_start, 'endSector': esp_end},
            'boot': {'number': slots[1], 'startSector': boot_start, 'endSector': boot_end},
            'root': {'number': slots[2], 'startSector': root_start, 'endSector': root_end}}


def validate_free_space_request(snapshot, extent):
    return {'protocolVersion': PROTOCOL_VERSION, 'operation': 'validate-free-space-plan',
            'disk': require_disk(snapshot['device']['path']),
            'expectedDevice': expected_device(snapshot['device']),
            'tableFingerprint': snapshot['tableFingerprint'],
            'selectedExtent': {'startSector': extent['startSector'], 'endSector': extent['endSector']}}


def free_space_install_request(intent, systems_fingerprint, ui_language='en', copy_progress=True):
    if ui_language not in UI_LANGUAGES:
        raise DriverError('INVALID_REQUEST', 'ui language')
    request = {
        'protocolVersion': PROTOCOL_VERSION,
        'operation': 'install-free-space',
        'disk': require_disk(intent['device']['path']),
        'expectedDevice': expected_device(intent['device']),
        'confirmDestructive': True,
        'confirmedPlan': intent,
        'confirmedSystemsFingerprint': require_fingerprint(systems_fingerprint),
        'uiLanguage': ui_language,
        'includeFailureTail': True,
    }
    if copy_progress:
        request['includeCopyProgress'] = True
    return request


def describe_replace_request(snapshot):
    return {'protocolVersion': PROTOCOL_VERSION, 'operation': 'describe-replace-candidates',
            'disk': require_disk(snapshot['device']['path']),
            'expectedDevice': expected_device(snapshot['device']),
            'tableFingerprint': snapshot['tableFingerprint']}


def replace_target(snapshot, candidates, number):
    """(row, identity) of partition NUMBER: the table's GUID, the row's file system UUID."""
    rows = [row for row in candidates if row.get('number') == number]
    parts = [part for part in snapshot['partitions'] if part['number'] == number]
    if len(rows) != 1 or len(parts) != 1:
        raise DriverError('INVALID_REQUEST', 'partition %d is not in the candidate list' % number)
    return rows[0], {'number': number, 'partitionGuid': parts[0]['partitionGuid'], 'fsUuid': rows[0].get('fsUuid')}


def validate_replace_request(snapshot, identity, systems_fingerprint):
    return {'protocolVersion': PROTOCOL_VERSION, 'operation': 'validate-replace-plan',
            'disk': require_disk(snapshot['device']['path']),
            'expectedDevice': expected_device(snapshot['device']),
            'tableFingerprint': snapshot['tableFingerprint'],
            'systemsFingerprint': require_fingerprint(systems_fingerprint),
            'replace': dict(identity)}


def replace_install_request(plan, systems_fingerprint, ui_language='en', copy_progress=True):
    """confirmedPlan is the validated plan exactly as the helper answered it."""
    request = free_space_install_request(plan, systems_fingerprint, ui_language, copy_progress)
    request['operation'] = 'install-replace'
    return request


def describe_shrink_request(snapshot):
    return {'protocolVersion': PROTOCOL_VERSION, 'operation': 'describe-shrink-candidates',
            'disk': require_disk(snapshot['device']['path']),
            'expectedDevice': expected_device(snapshot['device']),
            'tableFingerprint': snapshot['tableFingerprint']}


def shrink_row(snapshot, candidates, number):
    """The candidate row of partition NUMBER; it must be in the snapshot as well."""
    rows = [row for row in candidates or () if isinstance(row, dict) and row.get('number') == number]
    parts = [part for part in snapshot['partitions'] if part['number'] == number]
    if len(rows) != 1 or len(parts) != 1:
        raise DriverError('INVALID_REQUEST', 'partition %d is not in the shrink candidate list' % number)
    return rows[0], parts[0]


def choose_ro_bytes(row, choice):
    """The Ro-ASD share: the row's own min / max / default, or a whole number of GiB inside the bounds."""
    bounds = {key: row.get(key) for key in ('roMinBytes', 'roMaxBytes', 'roDefaultBytes')}
    if any(type(value) is not int for value in bounds.values()):
        raise DriverError('NOT_SHRINKABLE', 'row has no size bounds')
    named = {'min': 'roMinBytes', 'max': 'roMaxBytes', 'default': 'roDefaultBytes'}
    if choice in named:
        return bounds[named[choice]]
    if not re.fullmatch(r'[1-9][0-9]{0,5}', str(choice)):
        raise DriverError('INVALID_REQUEST', '--ro-size min|max|default|GiB')
    size = int(choice) * 1024 ** 3
    if not bounds['roMinBytes'] <= size <= bounds['roMaxBytes']:
        raise DriverError('INVALID_REQUEST', 'ro size outside the offered range')
    return size


def validate_shrink_request(snapshot, number, partition_guid, ro_bytes, inspection_fingerprint, systems_fingerprint,
                            file_system):
    """file_system is the candidate row's own (ntfs, ext4 or btrfs); the helper refuses any other."""
    return {'protocolVersion': PROTOCOL_VERSION, 'operation': 'validate-shrink-plan',
            'disk': require_disk(snapshot['device']['path']),
            'expectedDevice': expected_device(snapshot['device']),
            'tableFingerprint': snapshot['tableFingerprint'],
            'systemsFingerprint': require_fingerprint(systems_fingerprint),
            'shrink': {'number': number, 'roBytes': ro_bytes, 'partitionGuid': partition_guid,
                       'inspectionFingerprint': require_fingerprint(inspection_fingerprint), 'fileSystem': file_system}}


def shrink_install_request(plan, systems_fingerprint, ui_language='en', copy_progress=True):
    """confirmedPlan is the validated plan exactly as the helper answered it."""
    request = free_space_install_request(plan, systems_fingerprint, ui_language, copy_progress)
    request['operation'] = 'install-shrink'
    return request


def parse_expect_leftovers(items):
    result = {}
    for item in items or ():
        name, _, action = item.partition('=')
        if not name or action not in ('delete', 'hide', 'keep'):
            raise DriverError('INVALID_REQUEST', 'expect-leftover NAME=delete|hide|keep')
        result[name] = action
    return result


def check_systems(result, expect, allow_unreadable=False):
    """Result fields of HelperClient.probeSystems plus the scenario expectation."""
    if set(result) != {'protocolVersion', 'type', 'operation', 'ok', 'systems', 'unreadable', 'systemsFingerprint'}:
        raise DriverError('PROTOCOL_ERROR', 'probe-systems fields')
    systems, unreadable = result['systems'], result['unreadable']
    if not isinstance(systems, list) or not isinstance(unreadable, list):
        raise DriverError('PROTOCOL_ERROR', 'probe-systems lists')
    require_fingerprint(result['systemsFingerprint'])
    if unreadable and not allow_unreadable:
        raise DriverError('UNEXPECTED_SYSTEMS', 'unreadable ESPs present')
    kinds = sorted(s.get('kind') for s in systems)
    if expect == 'none' and kinds:
        raise DriverError('UNEXPECTED_SYSTEMS', 'expected no systems')
    if expect == 'windows' and kinds != ['windows']:
        raise DriverError('UNEXPECTED_SYSTEMS', 'expected exactly one Windows system')
    if expect == 'linux' and kinds != ['linux']:
        raise DriverError('UNEXPECTED_SYSTEMS', 'expected exactly one Linux system')
    return result['systemsFingerprint']



# --- Manual v2 (the plan format of ro_installer_gpt.manual_plan_v2) -------------

def probe_manual_v2_request(disk):
    return {'protocolVersion': PROTOCOL_VERSION, 'operation': 'probe-manual-v2', 'disk': require_disk(disk)}


def validate_manual_v2_request(snapshot, manual, systems_fingerprint, erase_systems=False):
    """HelperClient.validateManualPlanV2: the canonical request plus the table it was made on."""
    return {'protocolVersion': PROTOCOL_VERSION, 'operation': 'validate-manual-plan',
            'disk': require_disk(snapshot['device']['path']),
            'expectedDevice': expected_device(snapshot['device']),
            'tableFingerprint': snapshot['tableFingerprint'],
            'systemsFingerprint': require_fingerprint(systems_fingerprint),
            'manual': manual, 'eraseSystems': bool(erase_systems)}


def install_manual_v2_request(snapshot, manual, systems_fingerprint, erased, ui_language='en', copy_progress=True, reuses=False):
    """HelperClient.installManualV2: erased is exactly the list the (simulated) user confirmed, reuses the EFI/fedora
    verdict the validation answered (the Summary line)."""
    if ui_language not in UI_LANGUAGES:
        raise DriverError('INVALID_REQUEST', 'ui language')
    request = {'protocolVersion': PROTOCOL_VERSION, 'operation': 'install-manual',
               'disk': require_disk(snapshot['device']['path']),
               'expectedDevice': expected_device(snapshot['device']),
               'confirmDestructive': True,
               'confirmedSystemsFingerprint': require_fingerprint(systems_fingerprint),
               'tableFingerprint': snapshot['tableFingerprint'],
               'manual': manual,
               'confirmedErasedSystems': sorted(({'number': row['number'], 'kind': row['kind']} for row in erased),
                                                key=lambda row: (row['number'], row['kind'])),
               'confirmedReusesEspFedora': reuses is True,
               'uiLanguage': ui_language,
               # The failing program's last lines, or the engine's own reason
               # for a failed check, as one failure-detail frame.
               'includeFailureTail': True}
    if copy_progress:
        request['includeCopyProgress'] = True
    return request


def v2_geometry(snapshot, new_table):
    """(sector, sectors per MiB, first usable, last usable) as the plan will use them."""
    sector = snapshot['logicalSectorBytes']
    if new_table:
        total = snapshot['device']['size'] // sector
        return sector, MIB // sector, 2 + 16384 // sector, total - 16384 // sector - 2
    return sector, MIB // sector, snapshot['firstUsableSector'], snapshot['lastUsableSector']


V2_DEFAULTS = {'label': None, 'mountOptions': [], 'gptName': None, 'flags': [], 'reservedPercent': None}
V2_KEYS = {'delete': ('number',),
           'keep': ('number', 'fileSystem', 'mountPoint', 'mountOptions'),
           'resize': ('number', 'sizeMiB', 'fileSystem', 'mountPoint', 'mountOptions'),
           'format': ('number', 'fileSystem', 'mountPoint', 'label', 'mountOptions', 'gptName', 'flags',
                      'reservedPercent'),
           'create': ('startMiB', 'sizeMiB', 'fileSystem', 'mountPoint', 'label', 'mountOptions', 'gptName', 'flags',
                      'reservedPercent')}


def v2_needs_floors(spec):
    return any(isinstance(op.get('sizeMiB'), dict) and 'keepFloorPlusMiB' in op['sizeMiB']
               for op in spec['operations'])


def resolve_v2_spec(spec, snapshot, keep_floors=None):
    """A scenario's plan, which may name sizes and starts by neighbours, as the exact v2 request (before canonicalising).

    sizeMiB (resize): int | {"keepFloorPlusMiB": k} (the shrink candidate's keep floor) | {"deltaMiB": d} |
                      {"through": N} (grow to the end of partition N) | {"untilStartOf": N}
    startMiB (create): int | "prev" (right after the previous create, or the first usable MiB) | {"after": N}
                       (first MiB after partition N's final end)
    sizeMiB (create):  int | "fill" (up to the next partition or the end of the usable range; must come last).
    subvolumes (optional, phase 2a / E): passed on unchanged."""
    new_table = bool(spec.get('newTable'))
    sector, spm, first, last = v2_geometry(snapshot, new_table)
    parts = {} if new_table else {p['number']: p for p in snapshot.get('partitions', [])}
    ops = [dict(op) for op in spec['operations']]
    unknown = [op.get('kind') for op in ops if op.get('kind') not in V2_KEYS]
    if unknown:
        raise DriverError('INVALID_REQUEST', 'v2 plan kind %s' % unknown[0])
    ceil_div = lambda a, b: -(-a // b)

    def part(n):
        if n not in parts:
            raise DriverError('INVALID_REQUEST', 'v2 plan names slot %s that the table does not have' % n)
        return parts[n]

    final_end = {n: p['endSector'] for n, p in parts.items()}
    for op in ops:
        number = op.get('number')
        if op['kind'] == 'delete':
            final_end.pop(number, None)
        if op['kind'] != 'resize':
            continue
        p, size = part(number), op['sizeMiB']
        if isinstance(size, dict):
            ((how, value),) = size.items()
            if how == 'keepFloorPlusMiB':
                floor = (keep_floors or {}).get(number)
                if type(floor) is not int:
                    raise DriverError('NOT_SHRINKABLE', 'no keep floor for slot %s' % number)
                size = ceil_div(floor, MIB) + value
            elif how == 'deltaMiB':
                span = (p['endSector'] - p['startSector'] + 1) * sector
                size = ceil_div(span, MIB) + value
            elif how in ('through', 'untilStartOf'):
                target = part(value)
                stop = target['endSector'] + 1 if how == 'through' else target['startSector']
                if (stop - p['startSector']) % spm:
                    raise DriverError('INVALID_REQUEST', 'slot %s does not reach a MiB boundary' % value)
                size = (stop - p['startSector']) // spm
            else:
                raise DriverError('INVALID_REQUEST', 'resize size %s' % how)
            op['sizeMiB'] = size
        final_end[number] = p['startSector'] + size * spm - 1
    cursor = None
    creates = [op for op in ops if op['kind'] == 'create']
    for index, op in enumerate(creates):
        start = op['startMiB']
        if start == 'prev':
            start = ceil_div(first if cursor is None else cursor, spm)
        elif isinstance(start, dict):
            ((how, value),) = start.items()
            if how != 'after' or value not in final_end:
                raise DriverError('INVALID_REQUEST', 'create start %s' % how)
            start = ceil_div(final_end[value] + 1, spm)
        op['startMiB'] = start
        begin = start * spm
        if op['sizeMiB'] == 'fill':
            if index != len(creates) - 1:
                raise DriverError('INVALID_REQUEST', 'fill must be the last create')
            stops = [p['startSector'] for n, p in parts.items() if n in final_end and p['startSector'] > begin]
            limit = min(stops) if stops else last + 1
            op['sizeMiB'] = (limit - begin) // spm
            if op['sizeMiB'] < 1:
                raise DriverError('INVALID_REQUEST', 'no room to fill at %d MiB' % start)
        cursor = begin + op['sizeMiB'] * spm
    resolved = []
    for op in ops:
        row = {'kind': op['kind']}
        for key in V2_KEYS[op['kind']]:
            row[key] = op[key] if key in op else V2_DEFAULTS.get(key)
            if key == 'reservedPercent' and key not in op and row['fileSystem'] == 'ext4':
                row[key] = 5
        if op['kind'] in ('create', 'format') and 'encrypt' in op:  # phase 2a / F (u16, u17)
            row['encrypt'] = op['encrypt']
        extra = set(op) - set(row)
        if extra:
            raise DriverError('INVALID_REQUEST', 'v2 plan keys %s' % ','.join(sorted(extra)))
        resolved.append(row)
    request = {'schemaVersion': 2, 'mode': 'manual', 'newTable': new_table, 'operations': resolved}
    if 'subvolumes' in spec:  # phase 2a / E (u14): the root's own subvolume list, passed on as the GUI sends it
        request['subvolumes'] = spec['subvolumes']
    return request


def canonical_v2_request(request):
    """The helper's own canonical form when its module is reachable (the live system has it); else as is."""
    here = os.path.dirname(os.path.abspath(__file__))
    for path in ('/usr/libexec', os.path.join(here, '..', 'linux')):
        module = os.path.join(path, 'ro_installer_gpt.py')
        if os.path.exists(module):
            import importlib.machinery
            import importlib.util
            loader = importlib.machinery.SourceFileLoader('ro_installer_gpt_driver', module)
            spec = importlib.util.spec_from_loader(loader.name, loader)
            loaded = importlib.util.module_from_spec(spec)
            loader.exec_module(loaded)
            return loaded.manual_request_v2(request)
    return request


REFUSAL = re.compile(r'Manual plan (refused|invalid): ([a-z_]+)(?: ([0-9]+))?')


def parse_refusal(error):
    """(code, number or None) of a helper refusal 'Manual plan refused: <code>[ <number>]', else None."""
    match = REFUSAL.search(error.detail or '')
    if error.code != 'INVALID_REQUEST' or not match:
        return None
    return match.group(2), (int(match.group(3)) if match.group(3) else None)


def parse_expected_refusal(text):
    code, _, number = text.partition(':')
    return code, (int(number) if number else None)


def erased_label(rows):
    return ','.join('%s:%s' % (row['number'], row['kind'])
                    for row in sorted(rows, key=lambda r: (r['number'], r['kind']))) or '-'


# --- Transport ----------------------------------------------------------------

class Output:
    def __init__(self, serial, log):
        self.sinks = []
        for path in (serial, log):
            if not path:
                continue
            try:
                self.sinks.append(open(path, 'a', buffering=1, encoding='utf-8'))
            except OSError:
                pass

    def line(self, text):
        text = 'RO_DRIVER ' + text
        print(text, flush=True)
        for sink in self.sinks:
            try:
                sink.write(text + '\n')
            except OSError:
                pass


def decode_line(raw):
    def unique(pairs):
        result = {}
        for key, value in pairs:
            if key in result:
                raise ValueError('duplicate key')
            result[key] = value
        return result
    message = json.loads(raw.decode('utf-8'), object_pairs_hook=unique)
    if not isinstance(message, dict) or message.get('protocolVersion') != PROTOCOL_VERSION:
        raise ValueError('bad frame')
    return message


def call(request, out, argv=HELPER_ARGV, spawn=subprocess.Popen, secret=None):
    """One helper process per request, as HelperClient._call. secret (phase 2a / F): the passphrase frame after the
    request line, as the GUI sends it (0x1e, passphrase, newline)."""
    installing = request['operation'] in ('install-full-disk', 'install-free-space', 'install-manual', 'install-replace',
                                      'install-shrink')
    max_line = MAX_LINE_V2 if request['operation'] in V2_MANUAL_OPERATIONS else MAX_LINE
    process = spawn(list(argv), stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                    env={'PATH': '/usr/sbin:/usr/bin', 'LC_ALL': 'C'}, close_fds=True)
    process.stdin.write((json.dumps(request, separators=(',', ':')) + '\n').encode())
    if secret is not None:
        process.stdin.write(b'\x1e' + secret + b'\n')
    process.stdin.close()
    result, total, last_stage, last_copy = None, 0, -1, None
    for raw in process.stdout:
        total += len(raw)
        if total > MAX_OUTPUT or len(raw) > max_line or not raw.endswith(b'\n'):
            process.kill()
            raise DriverError('PROTOCOL_ERROR', 'output limit or unframed line')
        message = decode_line(raw[:-1])
        kind = message.get('type')
        if kind == 'progress' and installing:
            if message['stage'] != last_stage:
                out.line('progress stage=%s progress=%s key=%s' % (
                    message['stage'], message['progress'], message['messageKey']))
                last_stage = message['stage']
        elif kind == 'copy-progress' and installing:
            done = message.get('bytesProcessed')
            # One serial line per phase and GiB keeps the console readable.
            bucket = (message.get('phase'), done // 1024 ** 3 if type(done) is int else None)
            if bucket != last_copy:
                out.line('copy phase=%s bytes=%s eta=%s' % (message.get('phase'), done, message.get('etaSeconds')))
                last_copy = bucket
        elif kind == 'session-report' and installing:
            out.line('session-report status=%s' % message.get('status'))
        elif kind == 'failure-detail' and installing:
            lines = message.get('lines') if isinstance(message.get('lines'), list) else []
            out.line('DETAIL untouched=%s tool=%s stage=%s lines=%d' % (
                message.get('untouched'), message.get('tool'), message.get('stage'), len(lines)))
            for text in lines:
                out.line('DETAIL_LINE %s' % str(text)[:400])
        elif kind == 'result' and (message.get('operation') == request['operation']
                                   # Refused while it was parsed: an older helper names no operation.
                                   or message.get('operation') is None and message.get('ok') is False):
            result = message
        else:
            process.kill()
            raise DriverError('PROTOCOL_ERROR', 'unexpected frame type %r' % kind)
    status = process.wait()
    if result is None:
        raise DriverError('HELPER_FAILED', 'exit status %d without result' % status)
    if result.get('ok') is not True:
        error = result.get('error') or {}
        raise DriverError(str(error.get('code')), str(error.get('message'))[:512])
    if status != 0:
        raise DriverError('HELPER_FAILED', 'exit status %d' % status)
    return result


def run(args, out, helper=call):
    systems = helper(probe_systems_request(), out)
    out.line('SYSTEMS %s' % json.dumps({'systems': systems.get('systems'),
                                         'unreadable': systems.get('unreadable')},
                                        sort_keys=True, separators=(',', ':')))
    fingerprint = check_systems(systems, args.expect_systems, args.allow_unreadable)
    labels = ','.join(s['label'] for s in systems['systems']) or '-'
    out.line('SYSTEMS_OK count=%d labels=%s fingerprint=%s' % (len(systems['systems']), labels, fingerprint))
    if args.mode == 'replace':
        return run_replace(args, out, helper, fingerprint)
    if args.mode == 'shrink':
        return run_shrink(args, out, helper, fingerprint)
    if args.mode == 'manual-v2':
        return run_manual_v2(args, out, helper, fingerprint)
    if args.mode == 'full':
        probed = helper(probe_disk_request(args.disk), out)
        identity = device_identity(probed.get('device'), args.disk)
        out.line('DEVICE %s' % json.dumps(identity, sort_keys=True))
        request = full_install_request(identity, fingerprint, args.ui_language)
    else:
        probed = helper(probe_free_space_request(args.disk), out)
        snapshot = probed.get('snapshot')
        if not isinstance(snapshot, dict):
            raise DriverError('PROTOCOL_ERROR', 'snapshot')
        device_identity(snapshot.get('device'), args.disk)
        extent = largest_extent(snapshot)
        intent = free_space_intent(snapshot, extent)
        out.line('FREE_EXTENT start=%d end=%d esp=%d boot=%d root=%d' % (
            extent['startSector'], extent['endSector'], intent['esp']['number'], intent['boot']['number'],
            intent['root']['number']))
        validated = helper(validate_free_space_request(snapshot, extent), out)
        if not same_value(validated.get('plan'), intent):
            raise DriverError('PROTOCOL_ERROR', 'helper plan differs from the client plan')
        request = free_space_install_request(intent, fingerprint, args.ui_language)
    out.line('INSTALL_START operation=%s disk=%s' % (request['operation'], args.disk))
    result = helper(request, out)
    if result.get('installed') is not True:
        raise DriverError('PROTOCOL_ERROR', 'installed flag')
    out.line('INSTALL_OK operation=%s' % request['operation'])


def run_replace(args, out, helper, fingerprint):
    if args.replace_number < 1:
        raise DriverError('INVALID_REQUEST', '--replace-number')
    snapshot = helper(probe_free_space_request(args.disk), out).get('snapshot')
    if not isinstance(snapshot, dict):
        raise DriverError('PROTOCOL_ERROR', 'snapshot')
    device_identity(snapshot.get('device'), args.disk)
    described = helper(describe_replace_request(snapshot), out)
    row, identity = replace_target(snapshot, described.get('candidates'), args.replace_number)
    out.line('CANDIDATES %s' % json.dumps({'candidates': described.get('candidates'), 'esp': described.get('esp'),
                                           'espReason': described.get('espReason')},
                                          sort_keys=True, separators=(',', ':')))
    if args.expect_reason:
        # A refusal is graded without any write: the row says why and validation agrees.
        if row.get('replaceable') is not False or row.get('reason') != args.expect_reason:
            raise DriverError('UNEXPECTED_CANDIDATE', 'partition %d replaceable=%s reason=%s' % (
                args.replace_number, row.get('replaceable'), row.get('reason')))
        try:
            helper(validate_replace_request(snapshot, identity, fingerprint), out)
        except DriverError as error:
            if error.code != 'INVALID_REQUEST':
                raise
        else:
            raise DriverError('UNEXPECTED_CANDIDATE', 'validation accepted a refused partition')
        out.line('DESCRIBE_OK number=%d reason=%s' % (args.replace_number, args.expect_reason))
        return
    if row.get('replaceable') is not True:
        raise DriverError('NOT_REPLACEABLE', 'partition %d reason=%s' % (args.replace_number, row.get('reason')))
    validated = helper(validate_replace_request(snapshot, identity, fingerprint), out)
    plan = validated.get('plan')
    if not isinstance(plan, dict) or not isinstance(plan.get('leftovers'), list):
        raise DriverError('PROTOCOL_ERROR', 'replace plan')
    # One row per system folder on the ESP; folder names compare without case (FAT).
    got = {str(item.get('directory')).lower(): item.get('action') for item in plan['leftovers']}
    out.line('REPLACE_PLAN %s' % json.dumps({'esp': plan.get('esp'), 'boot': plan.get('boot'), 'root': plan.get('root'),
                                              'replacedContent': plan.get('replacedContent'),
                                              'leftovers': plan['leftovers']}, sort_keys=True, separators=(',', ':')))
    want = {name.lower(): action for name, action in parse_expect_leftovers(args.expect_leftover).items()}
    if got != want:
        raise DriverError('UNEXPECTED_LEFTOVERS', 'got %s want %s' % (json.dumps(got, sort_keys=True),
                                                                    json.dumps(want, sort_keys=True)))
    request = replace_install_request(plan, fingerprint, args.ui_language)
    out.line('INSTALL_START operation=%s disk=%s' % (request['operation'], args.disk))
    result = helper(request, out)
    if result.get('installed') is not True:
        raise DriverError('PROTOCOL_ERROR', 'installed flag')
    out.line('INSTALL_OK operation=%s' % request['operation'])


def run_shrink(args, out, helper, fingerprint):
    """Shrink one NTFS partition the way the GUI does: describe, choose a size, validate, install.

    --expect-reason R grades a refusal without any write (row says R, validation refuses).
    --expect-state S requires the offered row to be clean / resumable."""
    if args.shrink_number < 1:
        raise DriverError('INVALID_REQUEST', '--shrink-number')
    snapshot = helper(probe_free_space_request(args.disk), out).get('snapshot')
    if not isinstance(snapshot, dict):
        raise DriverError('PROTOCOL_ERROR', 'snapshot')
    device_identity(snapshot.get('device'), args.disk)
    described = helper(describe_shrink_request(snapshot), out)
    row, part = shrink_row(snapshot, described.get('candidates'), args.shrink_number)
    out.line('SHRINK_CANDIDATES %s' % json.dumps({'candidates': described.get('candidates'), 'esp': described.get('esp'),
                                                  'espReason': described.get('espReason')},
                                                 sort_keys=True, separators=(',', ':')))
    if args.expect_reason:
        if row.get('shrinkable') is not False or row.get('reason') != args.expect_reason:
            raise DriverError('UNEXPECTED_CANDIDATE', 'partition %d shrinkable=%s reason=%s' % (
                args.shrink_number, row.get('shrinkable'), row.get('reason')))
        try:
            helper(validate_shrink_request(snapshot, args.shrink_number, part['partitionGuid'], 1048576,
                                           row.get('inspectionFingerprint') or '0' * 64, fingerprint,
                                           row.get('fileSystem')), out)
        except DriverError as error:
            if error.code != 'INVALID_REQUEST':
                raise
        else:
            raise DriverError('UNEXPECTED_CANDIDATE', 'validation accepted a refused partition')
        out.line('DESCRIBE_OK number=%d reason=%s' % (args.shrink_number, args.expect_reason))
        return
    if row.get('shrinkable') is not True:
        raise DriverError('NOT_SHRINKABLE', 'partition %d reason=%s' % (args.shrink_number, row.get('reason')))
    if args.expect_state and row.get('state') != args.expect_state:
        raise DriverError('UNEXPECTED_CANDIDATE', 'state %s, expected %s' % (row.get('state'), args.expect_state))
    ro_bytes = choose_ro_bytes(row, args.ro_size)
    validated = helper(validate_shrink_request(snapshot, args.shrink_number, part['partitionGuid'], ro_bytes,
                                               row.get('inspectionFingerprint'), fingerprint, row.get('fileSystem')), out)
    plan = validated.get('plan')
    shrunk = plan.get('shrunk') if isinstance(plan, dict) else None
    if not isinstance(shrunk, dict) or plan.get('mode') != 'shrink' or shrunk.get('number') != args.shrink_number:
        raise DriverError('PROTOCOL_ERROR', 'shrink plan')
    out.line('SHRINK_PLAN %s' % json.dumps({'shrunk': shrunk, 'esp': plan.get('esp'), 'boot': plan.get('boot'),
                                            'root': plan.get('root'), 'row': {k: row.get(k) for k in (
                                                'sizeBytes', 'usedBytes', 'minimumBytes', 'keepFloorBytes',
                                                'roMinBytes', 'roMaxBytes', 'roDefaultBytes', 'state')}},
                                           sort_keys=True, separators=(',', ':')))
    request = shrink_install_request(plan, fingerprint, args.ui_language)
    out.line('INSTALL_START operation=%s disk=%s' % (request['operation'], args.disk))
    result = helper(request, out)
    if result.get('installed') is not True:
        raise DriverError('PROTOCOL_ERROR', 'installed flag')
    out.line('INSTALL_OK operation=%s' % request['operation'])


def run_manual_v2(args, out, helper, fingerprint):
    """Manual partitioning v2 the way the GUI does it: probe, resolve the plan, validate (asking again with
    eraseSystems when the helper says erase_systems and --confirm-erase is given), then install with exactly the list
    that was confirmed. --expect-refusal CODE[:N] grades a refusal without any write (validation AND install refuse);
    --expect-install-failure lets the install itself fail (before its first write) and records how."""
    with open(args.v2_plan, encoding='utf-8') as handle:
        spec = json.load(handle)
    snapshot = helper(probe_manual_v2_request(args.disk), out).get('snapshot')
    if not isinstance(snapshot, dict):
        raise DriverError('PROTOCOL_ERROR', 'snapshot')
    device_identity(snapshot.get('device'), args.disk)
    out.line('V2_SNAPSHOT form=%s sector=%s partitions=%s' % (
        snapshot.get('partitionTable'), snapshot.get('logicalSectorBytes'),
        json.dumps([[p['number'], p['startSector'], p['endSector']] for p in snapshot.get('partitions', [])],
                   separators=(',', ':'))))
    floors = {}
    if v2_needs_floors(spec):
        described = helper(describe_shrink_request(snapshot), out)
        floors = {row['number']: row.get('keepFloorBytes') for row in described.get('candidates') or ()
                  if isinstance(row, dict)}
        out.line('V2_KEEP_FLOORS %s' % json.dumps(floors, sort_keys=True))
    manual = canonical_v2_request(resolve_v2_spec(spec, snapshot, floors))
    out.line('V2_REQUEST %s' % json.dumps(manual, sort_keys=True, separators=(',', ':')))

    def validate(erase):
        return helper(validate_manual_v2_request(snapshot, manual, fingerprint, erase), out)

    # Phase 2a / F: an encrypting install carries the test passphrase frame (validation never does).
    encrypts = any(op.get('encrypt') is True for op in manual['operations'])

    def install(erased, reuses=False):
        request = install_manual_v2_request(snapshot, manual, fingerprint, erased, args.ui_language, reuses=reuses)
        return helper(request, out, secret=LUKS_TEST_PASSPHRASE) if encrypts else helper(request, out)

    expected = parse_expected_refusal(args.expect_refusal) if args.expect_refusal else None
    try:
        validated = validate(False)
    except DriverError as error:
        refusal = parse_refusal(error)
        if refusal and refusal[0] == 'erase_systems' and args.confirm_erase and not expected:
            validated = validate(True)
        elif expected:
            if refusal is None or refusal[0] != expected[0] or (expected[1] is not None and refusal[1] != expected[1]):
                raise DriverError('UNEXPECTED_REFUSAL', 'got %s (%s), expected %s' % (
                    refusal, error.detail, args.expect_refusal))
            number = refusal[1] if refusal[1] is not None else '-'
            out.line('REFUSED code=%s number=%s' % (refusal[0], number))
            if args.list_erased:
                listed = validate(True)
                out.line('V2_ERASED %s' % erased_label(listed.get('erasedSystems') or []))
            try:
                install([])
            except DriverError as again:
                if parse_refusal(again) != refusal:
                    raise DriverError('UNEXPECTED_REFUSAL', 'install refused differently: %s %s' % (
                        again.code, again.detail))
                out.line('REFUSED_INSTALL code=%s number=%s' % (refusal[0], number))
                return
            raise DriverError('UNEXPECTED_ACCEPT', 'install accepted a plan that validation refused')
        else:
            raise
    else:
        if expected:
            raise DriverError('UNEXPECTED_ACCEPT', 'validation accepted a plan that must be refused (%s)' %
                              args.expect_refusal)
    plan = validated.get('plan')
    erased = validated.get('erasedSystems') or []
    if not isinstance(plan, dict) or plan.get('mode') != 'manual':
        raise DriverError('PROTOCOL_ERROR', 'manual v2 plan')
    shown = {'partitions': plan.get('partitions'), 'removed': plan.get('removed'), 'newTable': plan.get('newTable')}
    if 'subvolumes' in plan:
        shown['subvolumes'] = plan['subvolumes']
    out.line('V2_PLAN %s' % json.dumps(shown, sort_keys=True, separators=(',', ':')))
    out.line('V2_ERASED %s' % erased_label(erased))
    if args.expect_erased is not None:
        want = ','.join(sorted(item for item in args.expect_erased.split(',') if item)) or '-'
        got = ','.join(sorted(erased_label(erased).split(','))) if erased else '-'
        if want != got:
            raise DriverError('UNEXPECTED_ERASED', 'got %s want %s' % (got, want))
    reuses = validated.get('reusesEspFedora') is True
    out.line('V2_REUSES_ESP_FEDORA %s' % ('true' if reuses else 'false'))
    if args.expect_reuses_esp_fedora and not reuses:
        raise DriverError('UNEXPECTED_ESP_REUSE', 'the helper did not prove the kept EFI/fedora (D2)')
    out.line('INSTALL_START operation=install-manual disk=%s' % args.disk)
    try:
        result = install(erased, reuses)
    except DriverError as error:
        if not args.expect_install_failure:
            raise
        out.line('INSTALL_REFUSED code=%s detail=%s' % (error.code, error.detail.replace('\n', ' ')[:200]))
        return
    if args.expect_install_failure:
        raise DriverError('UNEXPECTED_ACCEPT', 'the install ran although it had to fail before its first write')
    if result.get('installed') is not True:
        raise DriverError('PROTOCOL_ERROR', 'installed flag')
    out.line('INSTALL_OK operation=install-manual')


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument('--mode', choices=('full', 'free-space', 'replace', 'shrink', 'manual-v2'), required=True)
    parser.add_argument('--replace-number', type=int, default=0, help='replace mode: GPT slot of the partition')
    parser.add_argument('--expect-reason', default='', help='replace/shrink mode: expect this refusal, write nothing')
    parser.add_argument('--expect-refusal', default='', metavar='CODE[:N]',
                        help='manual-v2 mode: expect this refusal, write nothing')
    parser.add_argument('--shrink-number', type=int, default=0, help='shrink mode: GPT slot of the NTFS partition')
    parser.add_argument('--ro-size', default='default', help='shrink mode: min, max, default or whole GiB for Ro-ASD')
    parser.add_argument('--expect-state', choices=('clean', 'resumable'), default='',
                        help='shrink mode: the offered row must be in this state')
    parser.add_argument('--expect-leftover', action='append', default=[], metavar='NAME=ACTION',
                        help='replace mode: exact leftover folder actions the helper must plan')
    parser.add_argument('--v2-plan', default='', help='manual-v2 mode: JSON plan file (see resolve_v2_spec)')
    parser.add_argument('--confirm-erase', action='store_true',
                        help='manual-v2 mode: confirm the erased systems the helper lists (the GUI tick)')
    parser.add_argument('--expect-erased', default=None, metavar='N:KIND,..',
                        help='manual-v2 mode: the validated erased-systems list must be exactly this ("" = none)')
    parser.add_argument('--list-erased', action='store_true',
                        help='manual-v2 mode: after an expected refusal ask again with eraseSystems and print the list')
    parser.add_argument('--expect-reuses-esp-fedora', action='store_true',
                        help='manual-v2 mode: the helper must reuse the kept ESP\'s EFI/fedora (D2, the erased old Fedora\'s)')
    parser.add_argument('--expect-install-failure', action='store_true',
                        help='manual-v2 mode: the install must fail before its first write (recorded, exit 0)')
    parser.add_argument('--disk', required=True)
    parser.add_argument('--expect-systems', choices=('none', 'windows', 'linux', 'any'), default='any')
    parser.add_argument('--allow-unreadable', action='store_true',
                        help='live ISO on an internal disk: that disk counts as not fully read')
    parser.add_argument('--ui-language', default='en', choices=UI_LANGUAGES)
    parser.add_argument('--serial', default='/dev/ttyS0')
    parser.add_argument('--log', default='')
    args = parser.parse_args(argv)
    out = Output(args.serial, args.log)
    try:
        require_disk(args.disk)
        if os.geteuid() != 0:
            raise DriverError('ROOT_REQUIRED')
        run(args, out)
        return 0
    except DriverError as error:
        out.line('FAIL code=%s detail=%s' % (error.code, error.detail))
        return 1
    except (OSError, ValueError, KeyError, TypeError) as error:
        out.line('FAIL code=DRIVER_ERROR detail=%s' % type(error).__name__)
        return 1


if __name__ == '__main__':
    sys.exit(main())
