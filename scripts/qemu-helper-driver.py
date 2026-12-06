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
PROTOCOL_VERSION = 2
MAX_LINE = 65536
MAX_OUTPUT = 4 * 1024 * 1024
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
    }
    if copy_progress:
        request['includeCopyProgress'] = True
    return request


def manual_choices(snapshot, extent, existing_esp, format_esp=False):
    """Campaign extension: new /boot and root (and ESP unless reused) in one gap."""
    sector = snapshot['logicalSectorBytes']
    align = 1048576 // sector
    cursor = (extent['startSector'] + align - 1) // align * align
    choices = {}
    if existing_esp:
        choices['esp'] = {'source': 'existing', 'number': existing_esp, 'formatOnInstall': format_esp}
    else:
        choices['esp'] = {'source': 'create', 'startSector': cursor, 'endSector': cursor + ESP_BYTES // sector - 1}
        cursor += ESP_BYTES // sector
    choices['boot'] = {'source': 'create', 'startSector': cursor, 'endSector': cursor + BOOT_BYTES // sector - 1}
    cursor += BOOT_BYTES // sector
    choices['root'] = {'source': 'create', 'startSector': cursor,
                       'endSector': (extent['endSector'] + 1) // align * align - 1}
    return choices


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
    return result['systemsFingerprint']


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


def call(request, out, argv=HELPER_ARGV, spawn=subprocess.Popen):
    """One helper process per request, as HelperClient._call."""
    installing = request['operation'] in ('install-full-disk', 'install-free-space', 'install-manual', 'install-replace',
                                      'install-shrink')
    process = spawn(list(argv), stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                    env={'PATH': '/usr/sbin:/usr/bin', 'LC_ALL': 'C'}, close_fds=True)
    process.stdin.write((json.dumps(request, separators=(',', ':')) + '\n').encode())
    process.stdin.close()
    result, total, last_stage, last_copy = None, 0, -1, None
    for raw in process.stdout:
        total += len(raw)
        if total > MAX_OUTPUT or len(raw) > MAX_LINE or not raw.endswith(b'\n'):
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
        elif kind == 'result' and message.get('operation') == request['operation']:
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
    if args.mode == 'full':
        probed = helper(probe_disk_request(args.disk), out)
        identity = device_identity(probed.get('device'), args.disk)
        out.line('DEVICE %s' % json.dumps(identity, sort_keys=True))
        request = full_install_request(identity, fingerprint, args.ui_language)
    elif args.mode == 'manual':
        snapshot = helper(probe_free_space_request(args.disk), out).get('snapshot')
        device_identity(snapshot.get('device'), args.disk)
        choices = manual_choices(snapshot, largest_extent(snapshot), args.existing_esp, args.format_esp)
        validated = helper({'protocolVersion': PROTOCOL_VERSION, 'operation': 'validate-manual-plan',
                            'disk': args.disk, 'expectedDevice': expected_device(snapshot['device']),
                            'tableFingerprint': snapshot['tableFingerprint'], **choices}, out)
        plan = validated['plan']
        for role, choice in choices.items():
            for key, value in choice.items():
                if plan[role][key] != value:
                    raise DriverError('PROTOCOL_ERROR', 'manual plan differs: ' + role + ' ' + key)
        out.line('MANUAL_PLAN %s' % json.dumps({r: plan[r] for r in choices}, sort_keys=True))
        request = free_space_install_request(plan, fingerprint, args.ui_language)
        request['operation'] = 'install-manual'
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


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument('--mode', choices=('full', 'free-space', 'manual', 'replace', 'shrink'), required=True)
    parser.add_argument('--replace-number', type=int, default=0, help='replace mode: GPT slot of the partition')
    parser.add_argument('--expect-reason', default='', help='replace/shrink mode: expect this refusal, write nothing')
    parser.add_argument('--shrink-number', type=int, default=0, help='shrink mode: GPT slot of the NTFS partition')
    parser.add_argument('--ro-size', default='default', help='shrink mode: min, max, default or whole GiB for Ro-ASD')
    parser.add_argument('--expect-state', choices=('clean', 'resumable'), default='',
                        help='shrink mode: the offered row must be in this state')
    parser.add_argument('--expect-leftover', action='append', default=[], metavar='NAME=ACTION',
                        help='replace mode: exact leftover folder actions the helper must plan')
    parser.add_argument('--existing-esp', type=int, default=0)
    parser.add_argument('--format-esp', action='store_true')
    parser.add_argument('--disk', required=True)
    parser.add_argument('--expect-systems', choices=('none', 'windows', 'any'), default='any')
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
