#!/usr/bin/env python3
"""Offline grading of a manual v2 VM run: the disk IMAGE FILE only (no root, no mount, no block device).

  qemu-v2-grade.py table  IMAGE --before before.json --run RUN_DIR [--sector 512] [--no-fsck]
  qemu-v2-grade.py files  IMAGE --list FILES --run RUN_DIR [--sector 512]
  qemu-v2-grade.py unchanged IMAGE --before before.json --numbers 1,2 [--sector 512]
  qemu-v2-grade.py interrupted IMAGE --before before.json --deleted 3 --shrunk 4 --intact 1,2 --run RUN_DIR
  qemu-v2-grade.py plan IMAGE --plan v2-plan.json [--sector 512]   (no VM: the plan against the image, helper planner)

`table` reads the helper's own answer (the last V2_PLAN and V2_SNAPSHOT lines of the driver logs in RUN_DIR) and
checks the disk against it: every created partition is where the plan put it, every kept one is byte-for-byte the
same GPT row, a resized one keeps start/type/GUID/name and ends where planned, formatted ones keep extent and GUID,
deleted ones are gone, nothing untouched moved, nothing overlaps; for each created partition the file system's
signature is there, for each resized or kept one the volume size fits and the file system's own checker is clean
(e2fsck -fn, ntfsfix -n, btrfs check --readonly, xfs_repair -n on a scratch copy of the volume).
`files` hashes files inside ext4 / NTFS / Btrfs volumes (XFS cannot be read offline: the harness mounts it in the guest).
Every verdict is one line "PASS text" or "FAIL text" (the harness turns them into its own result lines).
`before.json` is `sfdisk -J` rows of the original disk saved by the harness (foreign-parts.json)."""
import argparse
import glob
import hashlib
import json
import os
import re
import subprocess
import sys

MIB = 1 << 20
ESP = 'C12A7328-F81F-11D2-BA4B-00A0C93EC93B'


def say(ok, text):
    print(('PASS ' if ok else 'FAIL ') + text)
    return ok


def sfdisk_rows(image, sector):
    run = subprocess.run(['sfdisk', '--sector-size', str(sector), '-J', image], capture_output=True, text=True)
    if run.returncode != 0 or not run.stdout.strip():
        return None
    table = json.loads(run.stdout)['partitiontable']
    return {int(row['node'].rsplit('img', 1)[1]): row for row in table['partitions']}


def row_key(row):
    return (row['start'], row['size'], row['type'].upper(), row['uuid'].upper(), row.get('name', ''), row.get('attrs', ''))


def last_lines(run_dir, tag):
    """The last line starting with RO_DRIVER <tag> across the driver logs (phase 1 serial, phase 2 serial, QGA log)."""
    names = sorted(glob.glob(os.path.join(run_dir, 'driver-serial-*.log'))) + [os.path.join(run_dir, 'driver-qga.log')]
    found = None
    for name in names:
        try:
            for line in open(name, errors='replace'):
                match = re.search(r'RO_DRIVER ' + tag + r' (.*)$', line.rstrip('\r\n'))
                if match:
                    found = match.group(1)
        except OSError:
            pass
    return found


def u(raw, at, size, order='little'):
    return int.from_bytes(raw[at:at + size], order)


def detect(image, base):
    """(file system, volume bytes) of the volume that starts at byte BASE, or (None, None)."""
    with open(image, 'rb') as f:
        f.seek(base)
        head = f.read(512)
        f.seek(base + 1024)
        ext = f.read(1024)
        f.seek(base + 65536)
        btrfs = f.read(4096)
        f.seek(base + 4096 - 10)
        swap = f.read(10)
    if head[3:11] == b'NTFS    ':
        sector = u(head, 11, 2)
        return 'ntfs', (u(head, 0x28, 8) + 1) * sector
    if ext[56:58] == b'\x53\xef':
        block = 1024 << u(ext, 24, 4)
        blocks = u(ext, 4, 4) | ((u(ext, 0x150, 4) << 32) if u(ext, 0x60, 4) & 0x80 else 0)
        return 'ext4', blocks * block
    if btrfs[0x40:0x48] == b'_BHRfS_M':
        return 'btrfs', u(btrfs, 0x70, 8)
    if head[:4] == b'XFSB':
        return 'xfs', u(head, 8, 8, 'big') * u(head, 4, 4, 'big')
    if head[0x52:0x5A] == b'FAT32   ' and head[510:512] == b'\x55\xaa':
        total = u(head, 32, 4) or u(head, 19, 2)
        return 'vfat', total * u(head, 11, 2)
    if swap == b'SWAPSPACE2':
        return 'swap', None
    if head[:6] == b'LUKS\xba\xbe' and u(head, 6, 2, 'big') == 2:  # phase 2a / F: a LUKS2 header (u16, u17)
        return 'crypto_LUKS', None
    return None, None


def scratch_copy(image, base, volume, scratch):
    subprocess.run(['dd', 'if=' + image, 'of=' + scratch, 'bs=4M', 'iflag=skip_bytes,count_bytes', 'skip=%d' % base,
                    'count=%d' % volume, 'conv=sparse', 'status=none'], check=True)


def fsck(image, base, fs, copy_bytes, run_dir):
    """(ok, text) of the file system's own read-only checker. copy_bytes is what goes into the scratch
    copy: the whole partition, because NTFS keeps its backup boot sector in the partition's last sector,
    which lies past the volume size the boot sector records (ntfsresize leaves up to one cluster)."""
    scratch = os.path.join(run_dir, 'u-fsck-volume.img')
    try:
        if fs == 'ext4':
            run = subprocess.run(['e2fsck', '-fn', '%s?offset=%d' % (image, base)], capture_output=True, text=True)
            text = run.stdout + run.stderr
            return run.returncode == 0 and 'Pass 5' in text, 'e2fsck -fn exit %d' % run.returncode
        scratch_copy(image, base, copy_bytes, scratch)
        if fs == 'ntfs':
            with open(scratch, 'rb') as f:
                first = f.read(512)
                f.seek(copy_bytes - 512)
                last = f.read(512)
            if first != last:
                return False, 'ntfs backup boot sector (last sector of the partition) differs from sector 0'
        tool = {'ntfs': ['ntfsfix', '-n', scratch], 'btrfs': ['btrfs', 'check', '--readonly', scratch],
                'xfs': ['xfs_repair', '-n', scratch]}[fs]
        run = subprocess.run(tool, capture_output=True, text=True, stdin=subprocess.DEVNULL)
        return run.returncode == 0, '%s exit %d' % (tool[0], run.returncode)
    finally:
        if os.path.exists(scratch):
            os.unlink(scratch)


def check_table(args):
    now = sfdisk_rows(args.image, args.sector)
    before = {int(p['node'].rsplit('img', 1)[1]): p for p in json.load(open(args.before))}
    plan_text, snap_text = last_lines(args.run, 'V2_PLAN'), last_lines(args.run, 'V2_SNAPSHOT')
    if plan_text is None or now is None:
        return say(False, 'v2 table: no V2_PLAN line in the driver logs or the disk has no readable table')
    plan = json.loads(plan_text)
    rows = plan.get('partitions') or []
    sector = args.sector
    ok = True
    present = set()
    if snap_text:
        listed = re.search(r'partitions=(\[.*\])\s*$', snap_text)
        present = {item[0] for item in json.loads(listed.group(1))} if listed else set(before)
    else:
        present = set(before)
    new_table = bool(plan.get('newTable'))
    by_op = {}
    for row in rows:
        by_op.setdefault(row['operation'], []).append(row)
    planned = {row['number'] for row in rows}
    removed = {row['number'] for row in plan.get('removed') or []}
    bad = []
    for row in by_op.get('create', []):
        got = now.get(row['number'])
        want_name = row.get('gptName') or ''
        if (not got or got['start'] != row['startSector'] or got['start'] + got['size'] - 1 != row['endSector']
                or got['type'].upper() != row['typeGuid'].upper() or got.get('name', '') != want_name
                or row['startSector'] % (MIB // sector)):
            bad.append('create %s' % row['number'])
    ok &= say(not bad, 'v2 table: every created partition is where the plan put it (start, end, type, name)'
              if not bad else 'v2 table: created partitions differ from the plan: ' + ', '.join(bad))
    bad = [r['number'] for r in by_op.get('keep', [])
           if r['number'] not in now or r['number'] not in before or row_key(now[r['number']]) != row_key(before[r['number']])]
    ok &= say(not bad, 'v2 table: every kept partition row is unchanged' if not bad else 'v2 table: kept rows changed: %s' % bad)
    bad = []
    for r in by_op.get('resize', []):
        g, o = now.get(r['number']), before.get(r['number'])
        if (not g or not o or g['start'] != o['start'] or g['start'] + g['size'] - 1 != r['endSector']
                or any(g.get(k) != o.get(k) for k in ('type', 'uuid', 'name', 'attrs'))):
            bad.append(r['number'])
    ok &= say(not bad, 'v2 table: every resized partition keeps start/type/GUID/name and ends where planned'
              if not bad else 'v2 table: resized rows differ from the plan: %s' % bad)
    bad = []
    for r in by_op.get('format', []):
        g, o = now.get(r['number']), before.get(r['number'])
        if (not g or not o or g['start'] != r['startSector'] or g['start'] + g['size'] - 1 != r['endSector']
                or g['uuid'].upper() != o['uuid'].upper() or g['type'].upper() != r['typeGuid'].upper()):
            bad.append(r['number'])
    ok &= say(not bad, 'v2 table: every formatted partition keeps extent and GUID and has the planned type'
              if not bad else 'v2 table: formatted rows differ from the plan: %s' % bad)
    gone = sorted(n for n in removed if n in now and n not in planned)
    ok &= say(not gone, 'v2 table: every deleted partition is gone' if not gone else 'v2 table: still present: %s' % gone)
    if new_table:
        ok &= say(set(now) == planned and len(now) == len(rows), 'v2 table: the new table holds exactly the planned partitions'
                  if set(now) == planned else 'v2 table: new table has slots %s, plan %s' % (sorted(now), sorted(planned)))
    else:
        touched = planned | removed
        moved = [n for n in sorted(present - touched) if n not in now or n not in before or row_key(now[n]) != row_key(before[n])]
        ok &= say(not moved, 'v2 table: every untouched partition row is unchanged'
                  if not moved else 'v2 table: untouched rows changed: %s' % moved)
        extra = sorted(set(now) - planned - (present - removed))
        ok &= say(not extra, 'v2 table: no partition appeared that the plan does not know'
                  if not extra else 'v2 table: unexpected extra partitions %s' % extra)
    spans = sorted((r['start'], r['start'] + r['size'] - 1, n) for n, r in now.items())
    overlap = [(a[2], b[2]) for a, b in zip(spans, spans[1:]) if b[0] <= a[1]]
    ok &= say(not overlap, 'v2 table: no two partitions overlap' if not overlap else 'v2 table: overlap %s' % overlap)
    # File systems: created ones carry their signature; kept and resized ones fit their partition and are clean.
    for r in by_op.get('create', []) + by_op.get('format', []):
        # Phase 2a / F: an encrypted row's partition carries only its LUKS2 header (the file system is inside).
        want = 'crypto_LUKS' if r.get('encrypt') is True else r.get('fileSystem')
        if want in (None, 'none'):
            continue
        fs, volume = detect(args.image, r['startSector'] * sector)
        ok &= say(fs == want, 'v2 fs: slot %s carries a %s signature' % (r['number'], want)
                  if fs == want else 'v2 fs: slot %s has %s, plan says %s' % (r['number'], fs, want))
    for r in by_op.get('resize', []) + by_op.get('keep', []):
        got = now.get(r['number'])
        if not got:
            continue
        fs, volume = detect(args.image, got['start'] * sector)
        want = r.get('fileSystem')
        if fs != want or not volume:
            ok &= say(False, 'v2 fs: slot %s has %s, plan says %s' % (r['number'], fs, want))
            continue
        part = got['size'] * sector
        if r['operation'] == 'resize':
            old = (r['oldEndSector'] - got['start'] + 1) * sector
            grew = part > old
            fits = volume <= part and (part - volume <= 8 * MIB if grew else part - volume <= 256 * MIB)
            ok &= say(fits, 'v2 fs: slot %s %s volume %d bytes %s its partition of %d (%s)' % (
                r['number'], fs, volume, 'fills' if grew else 'fits inside', part, 'grown' if grew else 'shrunk')
                if fits else 'v2 fs: slot %s %s volume %d does not match its partition %d (%s)' % (
                    r['number'], fs, volume, part, 'grown' if grew else 'shrunk'))
        if args.no_fsck or fs not in ('ext4', 'ntfs', 'btrfs', 'xfs'):
            continue
        clean, how = fsck(args.image, got['start'] * sector, fs, got['size'] * sector, args.run)
        ok &= say(clean, 'v2 fsck: slot %s %s is clean (%s)' % (r['number'], fs, how)
                  if clean else 'v2 fsck: slot %s %s is NOT clean (%s)' % (r['number'], fs, how))
    return ok


def check_files(args):
    ok = True
    rows = sfdisk_rows(args.image, args.sector) or {}
    for line in open(args.list):
        if not line.strip():
            continue
        slot, fs, want, path = line.split(None, 3)
        path = path.strip()
        if fs == 'xfs':
            continue
        row = rows.get(int(slot))
        if not row:
            ok &= say(False, 'v2 files: slot %s is missing' % slot)
            continue
        base = row['start'] * args.sector
        found, volume = detect(args.image, base)
        scratch = os.path.join(args.run, 'u-files-volume.img')
        try:
            if fs == 'ext4':
                data = subprocess.run(['debugfs', '-R', 'cat ' + path, '%s?offset=%d' % (args.image, base)],
                                      capture_output=True).stdout
                got = hashlib.sha256(data).hexdigest()
            elif fs == 'ntfs' and volume:
                scratch_copy(args.image, base, volume, scratch)
                data = subprocess.run(['ntfscat', '-f', scratch, path], capture_output=True).stdout
                got = hashlib.sha256(data).hexdigest()
            elif fs == 'btrfs' and volume:
                scratch_copy(args.image, base, volume, scratch)
                out = os.path.join(args.run, 'u-btrfs-restore')
                subprocess.run(['rm', '-rf', out])
                os.makedirs(out)
                subprocess.run(['btrfs', 'restore', scratch, out], capture_output=True)
                target = os.path.join(out, path.lstrip('/'))
                got = hashlib.sha256(open(target, 'rb').read()).hexdigest() if os.path.isfile(target) else None
                subprocess.run(['rm', '-rf', out])
            else:
                got = None
        finally:
            if os.path.exists(scratch):
                os.unlink(scratch)
        ok &= say(got == want, 'v2 files: slot %s %s %s is unchanged' % (slot, fs, path)
                  if got == want else 'v2 files: slot %s %s %s differs or is unreadable (found %s)' % (slot, fs, path, found))
    return ok


def check_unchanged(args):
    now = sfdisk_rows(args.image, args.sector)
    before = {int(p['node'].rsplit('img', 1)[1]): p for p in json.load(open(args.before))}
    ok = True
    for n in (int(x) for x in args.numbers.split(',') if x):
        ok &= say(bool(now) and n in now and n in before and row_key(now[n]) == row_key(before[n]),
                  'v2 table: slot %d row is unchanged' % n)
    return ok


def check_interrupted(args):
    """The disk after a power-off between two table writes: the deleted slots are gone, the shrunk ones are
    smaller and still hold a clean file system, the intact ones are byte-for-byte the same rows, no Ro-ASD slot yet."""
    now = sfdisk_rows(args.image, args.sector)
    before = {int(p['node'].rsplit('img', 1)[1]): p for p in json.load(open(args.before))}
    if now is None:
        return say(False, 'v2 interrupted: the disk has no readable table')
    nums = lambda text: [int(x) for x in text.split(',') if x]
    ok = say(all(n not in now for n in nums(args.deleted)), 'v2 interrupted: the deleted slots are gone')
    ok &= say(all(n in now and row_key(now[n]) == row_key(before[n]) for n in nums(args.intact)),
              'v2 interrupted: the intact slots are unchanged')
    ok &= say(not any(r.get('name', '').startswith('RoASD_') for r in now.values()),
              'v2 interrupted: no Ro-ASD partition exists yet')
    for n in nums(args.shrunk):
        got, old = now.get(n), before.get(n)
        smaller = bool(got and old and got['start'] == old['start'] and got['size'] < old['size']
                       and all(got.get(k) == old.get(k) for k in ('type', 'uuid', 'name')))
        ok &= say(smaller, 'v2 interrupted: slot %d is smaller and keeps start, type, GUID and name' % n)
        if got:
            fs, volume = detect(args.image, got['start'] * args.sector)
            clean = bool(volume) and volume <= got['size'] * args.sector and fsck(
                args.image, got['start'] * args.sector, fs, volume, args.run)[0]
            ok &= say(clean, 'v2 interrupted: the %s volume of slot %d fits its partition and is clean' % (fs, n))
    return ok


def load_module(name, path):
    import importlib.machinery
    import importlib.util
    loader = importlib.machinery.SourceFileLoader(name, path)
    spec = importlib.util.spec_from_loader(name, loader)
    module = importlib.util.module_from_spec(spec)
    loader.exec_module(module)
    return module


def check_plan(args):
    """No VM: read the image like the helper's probe, resolve the scenario plan with the driver and run the
    helper's own manual_plan_v2 on it. A plan that fails here would fail in the VM for the same reason."""
    here = os.path.dirname(os.path.abspath(__file__))
    gpt = load_module('qgrade_gpt', os.path.join(here, '..', 'linux', 'ro_installer_gpt.py'))
    driver = load_module('qgrade_driver', os.path.join(here, 'qemu-helper-driver.py'))
    size = os.path.getsize(args.image)
    device = {'path': '/dev/vda', 'majorMinor': '253:0', 'size': size, 'diskSequence': 1}
    with open(args.image, 'rb') as f:
        def read(offset, length):
            f.seek(offset)
            return f.read(length)
        snapshot = gpt.read_disk(read, device, args.sector)
    spec = json.load(open(args.plan))
    floors = {op['number']: 10 * 1024 ** 3 for op in spec['operations']
              if op.get('kind') == 'resize' and isinstance(op.get('sizeMiB'), dict)}
    try:
        request = driver.canonical_v2_request(driver.resolve_v2_spec(spec, snapshot, floors))
        plan = gpt.manual_plan_v2(snapshot, request)
    except (driver.DriverError, gpt.ManualPlanError, ValueError) as error:
        return say(False, 'v2 plan: %s: %s' % (type(error).__name__, getattr(error, 'detail', '') or error))
    if 'subvolumes' in spec and plan.get('subvolumes') is None:
        return say(False, 'v2 plan: the subvolume list was lost on the way to the planner')
    return say(True, 'v2 plan: %s table, %d affected partitions, %d removed%s; the helper planner accepts it' % (
        snapshot.get('partitionTable'), len(plan['partitions']), len(plan['removed']),
        '' if 'subvolumes' not in plan else ', %d subvolumes' % len(plan['subvolumes'])))


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = parser.add_subparsers(dest='command', required=True)
    for name in ('table', 'files', 'unchanged', 'interrupted', 'plan'):
        p = sub.add_parser(name)
        p.add_argument('image')
        p.add_argument('--sector', type=int, default=512)
        p.add_argument('--run', default='.')
        p.add_argument('--before', default='')
        p.add_argument('--list', default='')
        p.add_argument('--numbers', default='')
        p.add_argument('--no-fsck', action='store_true')
        p.add_argument('--deleted', default='')
        p.add_argument('--shrunk', default='')
        p.add_argument('--intact', default='')
        p.add_argument('--plan', default='')
    args = parser.parse_args(argv)
    ok = {'table': check_table, 'files': check_files, 'unchanged': check_unchanged,
          'interrupted': check_interrupted, 'plan': check_plan}[args.command](args)
    return 0 if ok else 1


if __name__ == '__main__':
    sys.exit(main())
