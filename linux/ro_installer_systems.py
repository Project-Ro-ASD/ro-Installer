#!/usr/bin/python3 -I
"""Bounded read-only ESP system detection worker.

Runs inside a private mount namespace (the helper wraps it in unshare). Each
GPT ESP is mounted read-only, its EFI tree is classified without following
symlinks, and the mount is removed again. No file is ever written to an ESP.
"""
import hashlib
import json
import os
from pathlib import Path
import re
import shlex
import stat
import subprocess
import sys
import tempfile

SCHEMA_VERSION = 1
MAX_SYSTEMS = 16
MAX_CANDIDATES = 64
MAX_ENTRIES = 64
MAX_VISITED = 4096
EXPECTED_UID = 0
MOUNT_BASE = '/run/ro-installer-systems'
MAX_OUTPUT = 1024 * 1024
TIMEOUT = 20
ESP_GUID = 'c12a7328-f81f-11d2-ba4b-00a0c93ec93b'
CHILD_ENV = {'PATH': '/usr/sbin:/usr/bin', 'LC_ALL': 'C', 'HOME': '/root'}
LSBLK_ARGV = ('/usr/bin/lsblk', '-J', '-b', '-o',
              'NAME,PATH,TYPE,PKNAME,PTTYPE,PARTTYPE,PARTUUID,PARTN,RM,MOUNTPOINTS')
BLKID = '/usr/sbin/blkid'
MOUNT = '/usr/bin/mount'
UMOUNT = '/usr/bin/umount'
SAFE_DIR = re.compile(r'[A-Za-z0-9._-]{1,32}')
SAFE_UUID = re.compile(r'[A-Za-z0-9-]{1,36}')
SAFE_DISK = re.compile(r'/dev/[A-Za-z0-9._-]{1,128}')
EXCLUDED_DEVICES = ('loop', 'zram', 'sr')
IGNORED_DIRS = {'boot', 'dell', 'hp', 'lenovo', 'asus', 'acer', 'msi', 'tools', 'memtest86', 'memtest'}
LINUX_LOADERS = ('shimx64.efi', 'grubx64.efi')
LINUX_NAMES = {
    'ubuntu': 'Ubuntu', 'debian': 'Debian', 'opensuse': 'openSUSE', 'centos': 'CentOS',
    'rocky': 'Rocky Linux', 'almalinux': 'AlmaLinux', 'redhat': 'Red Hat', 'manjaro': 'Manjaro',
    'arch': 'Arch Linux', 'kali': 'Kali', 'elementary': 'elementary OS', 'zorin': 'Zorin OS',
    'neon': 'KDE neon', 'pop': 'Pop!_OS',
}
# Ro-ASD's own ESP folder (the installer copies shim/GRUB to EFI/fedora; see
# ro_installer_manual.EFI_SOURCE). It, Boot and Microsoft are never leftovers.
RO_ASD_DIR = 'fedora'
PROTECTED_DIRS = frozenset({'microsoft', 'boot', RO_ASD_DIR})
MAX_STUB = 4096
LITERAL_VALUE = re.compile(r'[A-Za-z0-9_.-]{0,64}')
SEARCH_HINT = re.compile(r'[A-Za-z0-9_,]{1,64}')
GRUB_VAR = re.compile(r'[A-Za-z_][A-Za-z0-9_]*')
VAR_REF = re.compile(r'\$\{[A-Za-z_][A-Za-z0-9_]*\}|\$[A-Za-z_][A-Za-z0-9_]*')
VAR_DEVICE = re.compile(r'\((?:\$\{[A-Za-z_][A-Za-z0-9_]*\}|\$[A-Za-z_][A-Za-z0-9_]*)\)')
SEARCH_KINDS = {'--fs-uuid': 'fs', '-u': 'fs', '--part-uuid': 'part',
                'search.fs_uuid': 'fs', 'search.part_uuid': 'part'}


class LimitError(ValueError):
    """More systems or unreadable ESPs than the contract allows (CLI exit 3)."""


class Unreadable(Exception):
    """The ESP tree could not be listed completely; never reported as 'no systems'."""


def _entries(path):
    """Sorted (name, lstat mode) pairs; symlinks are never followed. Any listing or
    lstat failure, or more than MAX_ENTRIES entries, raises Unreadable."""
    result = []
    try:
        with os.scandir(path) as it:
            for entry in it:
                if len(result) >= MAX_ENTRIES + 1:
                    break
                result.append((entry.name, os.lstat(entry.path).st_mode))
    except OSError:
        raise Unreadable()
    if len(result) > MAX_ENTRIES:
        raise Unreadable()
    return sorted(result)


def _find(path, name, want_dir):
    """Real on-disk spelling of a case-insensitive child that is a plain dir/file.
    Streams the directory (real Windows Boot dirs are large): at most MAX_VISITED
    entries are visited, and two case-insensitive matches are ambiguous."""
    match = None
    try:
        with os.scandir(path) as it:
            for visited, entry in enumerate(it, 1):
                if visited > MAX_VISITED:
                    raise Unreadable()
                if entry.name.lower() != name:
                    continue
                if match is not None:
                    raise Unreadable()
                match = (entry.name, os.lstat(entry.path).st_mode)
    except OSError:
        raise Unreadable()
    if match is None:
        return None
    return match[0] if (stat.S_ISDIR(match[1]) if want_dir else stat.S_ISREG(match[1])) else None


def _loader(efi, directory, relative):
    """Walk case-insensitively below EFI/<directory> to a regular file; None if absent."""
    current = Path(efi, directory)
    parts = relative.lower().split('/')
    names = []
    for part in parts[:-1]:
        found = _find(current, part, True)
        if found is None:
            return None
        names.append(found)
        current = current / found
    found = _find(current, parts[-1], False)
    return None if found is None else '/'.join(names + [found])


def classify_esp_tree(root):
    root = Path(root)
    efi_name = _find(root, 'efi', True)
    if efi_name is None:
        return []
    efi = root / efi_name
    found = []
    for name, mode in _entries(efi):
        if not stat.S_ISDIR(mode) or not SAFE_DIR.fullmatch(name):
            continue
        key = name.lower()
        if key in IGNORED_DIRS:
            continue
        if key == 'microsoft':
            kind, label, candidates = 'windows', 'Windows', ('Boot/bootmgfw.efi',)
        elif key == 'systemd':
            kind, label, candidates = 'linux', 'Linux (systemd-boot)', ('systemd-bootx64.efi',)
        elif key == 'fedora':
            # Ro-ASD keeps the signed shim in EFI/fedora, so this folder can be
            # Ro-ASD as well as Fedora.
            kind, label, candidates = 'linux', 'Ro-ASD / Fedora', ('shimx64.efi',)
        elif key in LINUX_NAMES:
            kind, label, candidates = 'linux', LINUX_NAMES[key], LINUX_LOADERS
        else:
            kind, label, candidates = 'linux', 'Linux (EFI/%s)' % name, LINUX_LOADERS
        for candidate in candidates:
            relative = _loader(efi, name, candidate)
            if relative is not None:
                found.append({'kind': kind, 'label': label,
                              'loaderPath': '/%s/%s/%s' % (efi_name, name, relative)})
                break
    if len(found) > MAX_SYSTEMS:
        raise LimitError('Too many systems')
    return sorted(found, key=lambda item: item['loaderPath'])


def _child_at(dirfd, name):
    """Real spelling of the case-insensitive child `name` of an open directory;
    None if absent. Ambiguity or too many entries raise OSError."""
    match = None
    with os.scandir(dirfd) as it:
        for visited, entry in enumerate(it, 1):
            if visited > MAX_VISITED:
                raise OSError('too many entries')
            if entry.name.lower() == name:
                if match is not None:
                    raise OSError('ambiguous name')
                match = entry.name
    return match


def _read_stub(esp_root, directory):
    """Bytes of EFI/<directory>/grub.cfg, or None. Every step below esp_root is opened
    with O_NOFOLLOW; only a regular file of at most MAX_STUB bytes is read."""
    dir_flags = os.O_RDONLY | os.O_DIRECTORY | os.O_CLOEXEC
    fds = []
    try:
        fds.append(os.open(str(esp_root), dir_flags))
        for name in ('efi', directory.lower()):
            real = _child_at(fds[-1], name)
            if real is None:
                return None
            fds.append(os.open(real, dir_flags | os.O_NOFOLLOW, dir_fd=fds[-1]))
        real = _child_at(fds[-1], 'grub.cfg')
        if real is None:
            return None
        fds.append(os.open(real, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_NOCTTY
                           | os.O_CLOEXEC, dir_fd=fds[-1]))
        info = os.fstat(fds[-1])
        if not stat.S_ISREG(info.st_mode) or info.st_size > MAX_STUB:
            return None
        data = b''
        while len(data) <= MAX_STUB:
            chunk = os.read(fds[-1], MAX_STUB + 1 - len(data))
            if not chunk:
                break
            data += chunk
        return None if len(data) > MAX_STUB else data
    except OSError:
        return None
    finally:
        for fd in reversed(fds):
            os.close(fd)


def _var_relative(value, trusted):
    """True when a path/device value starts with a GRUB variable and every variable it
    uses holds the searched device (set by the search, or derived from it)."""
    if not value.startswith('$') and not VAR_DEVICE.match(value):
        return False
    if any(ref.strip('${}') not in trusted for ref in VAR_REF.findall(value)):
        return False
    return '(' not in VAR_DEVICE.sub('', value) and ')' not in VAR_DEVICE.sub('', value)


def _search_target(tokens):
    """(kind, uuid, variable set or None) of one search command, or None if it is not a
    plain UUID search. search.fs_uuid/part_uuid take `UUID [VAR [HINT...]]` and set
    `root` without VAR; `search` sets nothing without --set and `root` with a bare --set.
    Hints only order probing; the target is still the UUID."""
    command = tokens[0]
    if command in ('search.fs_uuid', 'search.part_uuid'):
        if len(tokens) < 2 or (len(tokens) >= 3 and not GRUB_VAR.fullmatch(tokens[2])):
            return None
        if any(not SEARCH_HINT.fullmatch(hint) for hint in tokens[3:]):
            return None
        kind, args = SEARCH_KINDS[command], [tokens[1]]
        variable = tokens[2] if len(tokens) >= 3 else 'root'
    else:
        kinds, args, variable = set(), [], None
        for token in tokens[1:]:
            if token in ('--fs-uuid', '-u', '--part-uuid'):
                kinds.add(SEARCH_KINDS[token])
            elif token in ('--no-floppy', '-n', '--root-dev-only', '-r') or token.startswith('--hint'):
                continue
            elif token in ('--set', '-s'):
                variable = 'root'
            elif token.startswith('--set='):
                if not GRUB_VAR.fullmatch(token[6:]):
                    return None
                variable = token[6:]
            elif token.startswith('-'):
                return None
            else:
                args.append(token)
        if len(kinds) != 1:
            return None
        kind = kinds.pop()
    if len(args) != 1 or not SAFE_UUID.fullmatch(args[0]):
        return None
    return kind, args[0].lower(), variable


def parse_stub(text):
    """The single (kind, uuid) a GRUB stub config searches for, or None when the text
    holds anything beyond search/set/export/insmod/configfile/source lines, names a
    literal device, reaches a device not held by the search's variable, or searches for
    two different targets."""
    targets, trusted = set(), set()
    for line in text.splitlines():
        if any(ch in line for ch in ';|&<>`\0') or any(ch in VAR_REF.sub('', line) for ch in '{}'):
            return None
        try:
            tokens = shlex.split(line, comments=True)
        except ValueError:
            return None
        if not tokens:
            continue
        command = tokens[0]
        if command == 'search' or command in SEARCH_KINDS:
            target = _search_target(tokens)
            if target is None:
                return None
            targets.add(target[:2])
            if target[2] is not None:
                trusted.add(target[2])
        elif command == 'set':
            if len(tokens) != 2 or '=' not in tokens[1]:
                return None
            name, value = tokens[1].split('=', 1)
            if not GRUB_VAR.fullmatch(name):
                return None
            if _var_relative(value, trusted):
                trusted.add(name)
            elif '$' in value or name in ('root', 'prefix') or not LITERAL_VALUE.fullmatch(value):
                # A literal may set an option, never a device or path.
                return None
            else:
                trusted.discard(name)
        elif command in ('export', 'insmod'):
            if len(tokens) < 2 or any(not GRUB_VAR.fullmatch(t.lstrip('$')) for t in tokens[1:]):
                return None
        elif command in ('configfile', 'source'):
            if len(tokens) != 2 or not _var_relative(tokens[1], trusted):
                return None
        else:
            return None
    return targets.pop() if len(targets) == 1 else None


def stub_text(esp_root, directory):
    """EFI/<directory>/grub.cfg on the ESP mounted at esp_root as text, or None. Read-only."""
    if (not isinstance(directory, str) or not SAFE_DIR.fullmatch(directory)
            or directory in ('.', '..')):
        return None
    data = _read_stub(esp_root, directory)
    if data is None:
        return None
    try:
        return data.decode('utf-8')
    except UnicodeDecodeError:
        return None


def stub_target(esp_root, directory):
    """('fs'|'part', lower-case uuid) proven by EFI/<directory>/grub.cfg on the ESP
    mounted at esp_root, or None (no stub, unreadable, unsafe, ambiguous). Read-only."""
    text = stub_text(esp_root, directory)
    return None if text is None else parse_stub(text)


def stub_prefix_is(text, folder):
    """True when a stub parse_stub accepts sets `prefix` to `folder` on the searched file
    system, once, and reads no menu but `folder`/grub.cfg there. Another folder may
    hold another system's menu."""
    if parse_stub(text) is None:
        return False
    paths, menus = {}, []

    def expand(value):
        device = VAR_DEVICE.match(value)
        if device:
            if device[0].strip('(${})') in paths:  # not the searched device itself
                return '?'
            value = value[device.end():]
        match = VAR_REF.match(value)
        if match:
            value = paths.get(match[0].strip('${}'), '?') + value[match.end():]
        return value if '$' not in value else '?'
    for line in text.splitlines():
        tokens = shlex.split(line, comments=True)
        if tokens[:1] == ['set']:
            name, value = tokens[1].split('=', 1)
            if name in paths:
                return False
            paths[name] = expand(value)
        elif tokens[:1] in (['configfile'], ['source']):
            menus.append(expand(tokens[1]))
    return paths.get('prefix') == folder and all(menu == folder + '/grub.cfg' for menu in menus)


def stub_reads(esp_root, directory, folder):
    text = stub_text(esp_root, directory)
    return text is not None and stub_prefix_is(text, folder)


def system_directory(system):
    """EFI/<dir> folder name of a detected system (from its loaderPath)."""
    if not isinstance(system, dict) or system.get('kind') not in ('windows', 'linux'):
        raise ValueError('Invalid system')
    path = system.get('loaderPath')
    parts = path.split('/') if isinstance(path, str) else []
    if (len(parts) < 4 or parts[0] != '' or parts[1].lower() != 'efi'
            or not SAFE_DIR.fullmatch(parts[2]) or parts[2] in ('.', '..')):
        raise ValueError('Invalid loader path')
    return parts[2]


def _same(a, b):
    return isinstance(a, str) and isinstance(b, str) and a.lower() == b.lower()


def classify_leftovers(systems, stubs, replaced, linked_boot, replaced_is_windows,
                       other_windows_on_disk):
    """One {'directory','kind','action'} row per system folder, sorted by directory.
    'delete': the stub proves the folder belongs to the replaced partition.
    'hide': the system is tied to the replaced partition but not provably only to it
    (stub on its separate /boot, or the replaced Windows with no other Windows left).
    'keep': no evidence; the system stays visible. Protected folders never 'delete'."""
    if not isinstance(replaced, dict) or not isinstance(stubs, dict):
        raise ValueError('Invalid leftover input')
    kinds = {}
    for item in systems:
        directory = system_directory(item)
        if kinds.setdefault(directory, item['kind']) != item['kind']:
            raise ValueError('Conflicting system kinds')
    rows = []
    for directory in sorted(kinds):
        kind = kinds[directory]
        stub = stubs.get(directory)
        if stub is not None and (not isinstance(stub, tuple) or len(stub) != 2
                                 or stub[0] not in ('fs', 'part') or not isinstance(stub[1], str)):
            raise ValueError('Invalid stub target')
        proven = stub is not None and (
            (stub[0] == 'fs' and _same(stub[1], replaced.get('fsUuid')))
            or (stub[0] == 'part' and _same(stub[1], replaced.get('partitionGuid'))))
        if proven and directory.lower() not in PROTECTED_DIRS:
            action = 'delete'
        elif (proven or (stub is not None and stub[0] == 'fs' and _same(stub[1], linked_boot))
              or (kind == 'windows' and replaced_is_windows and not other_windows_on_disk)):
            action = 'hide'
        else:
            action = 'keep'
        rows.append({'directory': directory, 'kind': kind, 'action': action})
    return rows


def _walk(node, disk, out):
    for child in node.get('children') or []:
        out.append((disk, child))
        _walk(child, disk, out)


def select_candidates(lsblk, mountinfo, live_disks):
    """GPT ESP partitions on non-live, non-virtual disks. mountinfo is unused on
    purpose: an ESP mounted elsewhere is still readable from the private namespace."""
    if not isinstance(lsblk, dict) or not isinstance(lsblk.get('blockdevices'), list):
        raise ValueError('Invalid lsblk output')
    rows = []
    for disk in lsblk['blockdevices']:
        if isinstance(disk, dict):
            _walk(disk, disk, rows)
    result = []
    for disk, part in rows:
        name, path = disk.get('name'), disk.get('path')
        if (disk.get('type') != 'disk' or not isinstance(name, str) or not isinstance(path, str)
                or name.startswith(EXCLUDED_DEVICES) or path in live_disks
                or not SAFE_DISK.fullmatch(path) or disk.get('pttype') != 'gpt'):
            continue
        parttype, number, device = part.get('parttype'), part.get('partn'), part.get('path')
        guid = part.get('partuuid')
        if (part.get('type') != 'part' or not isinstance(parttype, str) or parttype.lower() != ESP_GUID
                or isinstance(number, bool) or not isinstance(number, int) or number < 1
                or not isinstance(device, str) or not SAFE_DISK.fullmatch(device)
                or not isinstance(guid, str) or not guid):
            continue
        result.append({'disk': path, 'partitionNumber': number,
                       'partitionGuid': guid.lower(), 'device': device})
    result.sort(key=lambda c: (c['disk'], c['partitionNumber']))
    if len(result) > MAX_CANDIDATES:
        raise ValueError('Too many ESP candidates')
    return result


def _canonical(items):
    return sorted(items, key=lambda item: json.dumps(item, sort_keys=True, separators=(',', ':')))


def fingerprint(systems, unreadable):
    raw = json.dumps({'schemaVersion': SCHEMA_VERSION, 'systems': _canonical(systems),
                      'unreadable': _canonical(unreadable)}, sort_keys=True, separators=(',', ':'))
    return hashlib.sha256(raw.encode()).hexdigest()


def real_runner(argv):
    """Fixed argv, minimal env, bounded output. Returns (returncode, stdout text)."""
    try:
        done = subprocess.run(list(argv), env=CHILD_ENV, stdin=subprocess.DEVNULL,
                              stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                              timeout=TIMEOUT, close_fds=True, check=False)
    except (OSError, subprocess.SubprocessError):
        return 1, ''
    if len(done.stdout) > MAX_OUTPUT:
        return 1, ''
    return done.returncode, done.stdout.decode('utf-8', 'replace')


def _blkid(runner, device):
    rc, out = runner((BLKID, '-p', '-o', 'export', '--', device))
    if rc != 0 or len(out) > 4096:
        return None
    values = dict(line.split('=', 1) for line in out.splitlines() if '=' in line)
    if values.get('TYPE') != 'vfat' or not SAFE_UUID.fullmatch(values.get('UUID', '')):
        return None
    return values['UUID']


def _read_esp(runner, candidate, base):
    """Return (uuid, systems) or None when the ESP cannot be read safely."""
    uuid = _blkid(runner, candidate['device'])
    if uuid is None:
        return None
    target = tempfile.mkdtemp(prefix='ro-esp-', dir=base)
    mounted = False
    try:
        rc, _ = runner((MOUNT, '-t', 'vfat', '-o', 'ro,nosuid,nodev,noexec,noatime,umask=077', '--',
                        candidate['device'], target))
        if rc != 0:
            return None
        mounted = True
        try:
            found = classify_esp_tree(Path(target))
        except Unreadable:
            found = None
    finally:
        if mounted:
            rc, _ = runner((UMOUNT, target))
            if rc != 0:
                raise SystemExit(2)
        try:
            os.rmdir(target)
        except OSError:
            pass
    return None if found is None else (uuid, found)


def probe(runner, live_disks, mount_base):
    rc, raw = runner(LSBLK_ARGV)
    if rc != 0 or len(raw) > MAX_OUTPUT:
        raise ValueError('lsblk failed')
    candidates = select_candidates(json.loads(raw), '', set(live_disks))
    systems, unreadable = [], []
    for candidate in candidates:
        result = _read_esp(runner, candidate, mount_base)
        if result is None:
            unreadable.append({'disk': candidate['disk'], 'partitionNumber': candidate['partitionNumber']})
            continue
        uuid, found = result
        for item in found:
            systems.append({'kind': item['kind'], 'label': item['label'], 'disk': candidate['disk'],
                            'partitionNumber': candidate['partitionNumber'],
                            'partitionGuid': candidate['partitionGuid'], 'espUuid': uuid,
                            'loaderPath': item['loaderPath']})
    if len(systems) > MAX_SYSTEMS or len(unreadable) > MAX_SYSTEMS:
        raise LimitError('Too many systems')
    return {'schemaVersion': SCHEMA_VERSION, 'systems': systems, 'unreadable': unreadable,
            'systemsFingerprint': fingerprint(systems, unreadable)}


def main(argv=None, runner=None, mount_base=None):
    argv = sys.argv if argv is None else argv
    try:
        if runner is None:
            if os.geteuid() != 0:
                return 2
            runner = real_runner
        if len(argv) != 3 or argv[1] != '--probe':
            return 2
        live = json.loads(argv[2])
        if (not isinstance(live, list) or len(live) > 64
                or any(not isinstance(d, str) or not SAFE_DISK.fullmatch(d) for d in live)):
            return 2
        if mount_base is None:
            mount_base = MOUNT_BASE
            os.makedirs(mount_base, mode=0o700, exist_ok=True)
            os.chmod(mount_base, 0o700)
            if os.lstat(mount_base).st_uid != EXPECTED_UID:
                return 2
        info = os.lstat(mount_base)
        if not stat.S_ISDIR(info.st_mode) or info.st_mode & 0o077:
            return 2
        raw = json.dumps(probe(runner, set(live), str(mount_base)), separators=(',', ':'))
        if len(raw.encode()) > MAX_OUTPUT:
            return 2
        sys.stdout.write(raw + '\n')
        return 0
    except SystemExit:
        raise
    except LimitError:
        return 3
    except Exception:
        return 2  # No filenames, device data or exception text leave the worker.


if __name__ == '__main__':
    sys.dont_write_bytecode = True
    sys.exit(main())
