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
            kind, label, candidates = 'linux', 'Fedora', ('shimx64.efi',)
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
