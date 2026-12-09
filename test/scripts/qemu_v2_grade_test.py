"""scripts/qemu-v2-grade.py: the offline grader of the manual v2 VM scenarios, against small real images.

No VM, no root: sparse image files, sfdisk, mkfs.ext4 at an offset. Every check must pass on a disk that is
what the plan says and fail the moment one thing is off (a moved row, a missing signature, a volume that does
not fill its grown partition, an unclean file system)."""
import importlib.machinery
import importlib.util
import json
import re
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
loader = importlib.machinery.SourceFileLoader('qemu_v2_grade', str(ROOT / 'scripts/qemu-v2-grade.py'))
spec = importlib.util.spec_from_loader('qemu_v2_grade', loader)
grade = importlib.util.module_from_spec(spec)
loader.exec_module(grade)
driver_loader = importlib.machinery.SourceFileLoader('qemu_v2_grade_driver', str(ROOT / 'scripts/qemu-helper-driver.py'))
driver = importlib.util.module_from_spec(importlib.util.spec_from_loader('qemu_v2_grade_driver', driver_loader))
driver_loader.exec_module(driver)

TOOLS = all(shutil.which(tool) for tool in ('sfdisk', 'mkfs.ext4', 'e2fsck', 'debugfs', 'truncate'))
ESP = 'C12A7328-F81F-11D2-BA4B-00A0C93EC93B'
LIN = '0FC63DAF-8483-4772-8E79-3D69D8477DE4'
MIB = 2048  # sectors
GUIDS = ['11111111-2222-4333-8444-555555555551', '11111111-2222-4333-8444-555555555552', '11111111-2222-4333-8444-555555555553']


def table(path, rows):
    """rows: (start MiB, size MiB, type, name) in slot order."""
    script = 'label: gpt\nlabel-id: 6E5AD67B-723A-41DB-BCB7-7A4743A50E17\n' + ''.join(
        'start=%d, size=%d, type=%s, name="%s", uuid=%s\n' % (a * MIB, b * MIB, t, n, GUIDS[i]) for i, (a, b, t, n) in enumerate(rows))
    subprocess.run(['truncate', '-s', '200M', str(path)], check=True)
    subprocess.run(['sfdisk', '--quiet', '--no-reread', '--no-tell-kernel', str(path)], input=script, text=True, check=True)


def ext4(path, start_mib, size_mib, files=None):
    subprocess.run(['mkfs.ext4', '-q', '-F', '-E', 'offset=%d' % (start_mib << 20), str(path), '%dk' % (size_mib * 1024)], check=True)


def rows_json(path):
    out = json.loads(subprocess.run(['sfdisk', '-J', str(path)], capture_output=True, text=True, check=True).stdout)
    return out['partitiontable']['partitions']


@unittest.skipUnless(TOOLS, 'sfdisk, mkfs.ext4, e2fsck, debugfs needed')
class TableGrading(unittest.TestCase):
    def setUp(self):
        self.dir = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.dir)
        self.before = self.dir / 'before' / 'disk.img'
        self.after = self.dir / 'after' / 'disk.img'
        for path in (self.before, self.after):
            path.parent.mkdir()
        table(self.before, [(1, 20, ESP, 'esp'), (21, 32, LIN, 'grow')])
        ext4(self.before, 1, 20)
        ext4(self.before, 21, 32)
        (self.dir / 'before.json').write_text(json.dumps(rows_json(self.before)))
        # after: slot 2 grown to 48 MiB (its ext4 fills it), slot 3 created with a fresh ext4
        table(self.after, [(1, 20, ESP, 'esp'), (21, 48, LIN, 'grow'), (69, 40, LIN, 'RoASD_Boot')])
        ext4(self.after, 1, 20)
        ext4(self.after, 21, 48)
        ext4(self.after, 69, 40)
        old_end = 21 * MIB + 32 * MIB - 1
        self.plan = {'newTable': False, 'removed': [], 'partitions': [
            {'operation': 'keep', 'number': 1, 'startSector': 1 * MIB, 'endSector': 21 * MIB - 1, 'typeGuid': ESP.lower(),
             'fileSystem': 'ext4', 'mountPoint': '/data'},
            {'operation': 'resize', 'number': 2, 'startSector': 21 * MIB, 'endSector': 69 * MIB - 1, 'typeGuid': LIN.lower(),
             'fileSystem': 'ext4', 'mountPoint': None, 'oldEndSector': old_end},
            {'operation': 'create', 'number': 3, 'startSector': 69 * MIB, 'endSector': 109 * MIB - 1, 'typeGuid': LIN.lower(),
             'fileSystem': 'ext4', 'mountPoint': '/boot', 'gptName': 'RoASD_Boot'}]}
        self.snapshot = [[1, 1 * MIB, 21 * MIB - 1], [2, 21 * MIB, old_end]]
        self.log()

    def log(self):
        (self.dir / 'driver-qga.log').write_text(
            'RO_DRIVER V2_SNAPSHOT form=gpt sector=512 partitions=%s\n'
            'RO_DRIVER V2_PLAN %s\n' % (json.dumps(self.snapshot), json.dumps(self.plan, sort_keys=True)))

    def grade(self, *extra):
        run = subprocess.run(['python3', str(ROOT / 'scripts/qemu-v2-grade.py'), 'table', str(self.after), '--before',
                              str(self.dir / 'before.json'), '--run', str(self.dir), *extra], capture_output=True, text=True)
        lines = run.stdout.splitlines()
        return run.returncode, [l for l in lines if l.startswith('PASS ')], [l for l in lines if l.startswith('FAIL ')]

    def test_a_disk_that_matches_the_plan_passes_every_check(self):
        rc, passed, failed = self.grade()
        self.assertEqual((rc, failed), (0, []), failed)
        text = '\n'.join(passed)
        for needle in ('every created partition', 'every kept partition row is unchanged', 'every resized partition',
                       'every deleted partition is gone', 'every untouched partition', 'no two partitions overlap',
                       'slot 3 carries a ext4', 'slot 2 ext4 volume', 'slot 2 ext4 is clean'):
            self.assertIn(needle, text)

    def test_every_deviation_fails(self):
        def mutate(name, action, expect):
            with self.subTest(name):
                saved = {p: p.read_bytes() for p in (self.after, self.dir / 'before.json', self.dir / 'driver-qga.log')}
                try:
                    action()
                    rc, passed, failed = self.grade()
                    self.assertEqual(rc, 1, name)
                    self.assertTrue(any(expect in l for l in failed), (name, failed))
                finally:
                    for path, data in saved.items():
                        path.write_bytes(data)
        mutate('created partition moved', lambda: self.edit_plan(2, 'startSector', 70 * MIB), 'created partitions differ')
        mutate('wrong gpt name', lambda: self.edit_plan(2, 'gptName', 'other'), 'created partitions differ')
        mutate('resize end not as planned', lambda: self.edit_plan(1, 'endSector', 60 * MIB - 1), 'resized rows differ')
        mutate('kept row changed', lambda: subprocess.run(
            ['sfdisk', '--quiet', '--no-reread', '--no-tell-kernel', '-N', '1', str(self.after)], input='name="renamed"\n', text=True, check=True),
            'kept rows changed')
        mutate('signature missing', lambda: subprocess.run(['dd', 'if=/dev/zero', 'of=%s' % self.after, 'bs=1k', 'seek=%d' % (69 * 1024 + 1),
                                                           'count=2', 'conv=notrunc', 'status=none'], check=True), 'slot 3 has None')
        mutate('volume does not fill the grown partition', lambda: ext4(self.after, 21, 30), 'does not match its partition')
        mutate('file system not clean', self.corrupt_ext4, 'NOT clean')
        mutate('deleted partition still there', lambda: self.edit_plan_removed(), 'still present')

    def edit_plan(self, index, key, value):
        self.plan['partitions'][index][key] = value
        self.log()
        self.addCleanup(self.restore_plan)

    def restore_plan(self):
        pass

    def edit_plan_removed(self):
        self.plan['removed'] = [{'number': 2}]
        self.plan['partitions'] = [r for r in self.plan['partitions'] if r['number'] != 2]
        self.log()

    def corrupt_ext4(self):
        # wipe the inode bitmap area of slot 2's group 0 (a few KiB behind the superblock + descriptors)
        with open(self.after, 'r+b') as f:
            f.seek(21 * (1 << 20) + 4096 * 3)
            f.write(b'\xff' * 8192)

    def test_new_table_must_hold_exactly_the_plan(self):
        table(self.after, [(1, 20, ESP, 'esp'), (21, 48, LIN, 'extra'), (69, 40, LIN, 'RoASD_Boot')])
        self.plan = {'newTable': True, 'removed': [], 'partitions': [r for r in self.plan['partitions'] if r['number'] in (1, 3)]}
        for row in self.plan['partitions']:
            row['operation'] = 'create'
            row['gptName'] = 'esp' if row['number'] == 1 else 'RoASD_Boot'
        self.log()
        rc, passed, failed = self.grade('--no-fsck')
        self.assertEqual(rc, 1)
        self.assertTrue(any('new table has slots' in l for l in failed), failed)

    def test_interrupted_state(self):
        # slot 2 shrunk to 20 MiB with a matching ext4, slot 3 gone: what a power cut between two table writes leaves
        table(self.after, [(1, 20, ESP, 'esp'), (21, 20, LIN, 'grow')])
        ext4(self.after, 1, 20)
        ext4(self.after, 21, 20)
        run = lambda *a: subprocess.run(['python3', str(ROOT / 'scripts/qemu-v2-grade.py'), 'interrupted', str(self.after),
                                         '--before', str(self.dir / 'before.json'), '--run', str(self.dir), *a],
                                        capture_output=True, text=True)
        out = run('--deleted', '3', '--shrunk', '2', '--intact', '1')
        self.assertEqual(out.returncode, 0, out.stdout)
        self.assertEqual(out.stdout.count('PASS '), 5, out.stdout)
        # a slot that was not shrunk, one that is still there, and an Ro-ASD partition that must not exist yet
        out = run('--deleted', '1', '--shrunk', '1', '--intact', '2')
        self.assertEqual(out.returncode, 1)
        table(self.after, [(1, 20, ESP, 'esp'), (21, 20, LIN, 'RoASD_Boot')])
        out = run('--deleted', '3', '--shrunk', '2', '--intact', '1')
        self.assertIn('FAIL v2 interrupted: no Ro-ASD partition exists yet', out.stdout)


@unittest.skipUnless(TOOLS, 'sfdisk, mkfs.ext4, e2fsck, debugfs needed')
class FilesGrading(unittest.TestCase):
    def test_hashes_inside_an_ext4_at_an_offset(self):
        import hashlib
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            (tmp / 'src').mkdir()
            (tmp / 'src' / 'a.txt').write_bytes(b'hello\n')
            image = tmp / 'disk.img'
            table(image, [(1, 20, ESP, 'esp'), (21, 48, LIN, 'data')])
            subprocess.run(['mkfs.ext4', '-q', '-F', '-d', str(tmp / 'src'), '-E', 'offset=%d' % (21 << 20), str(image), '%dk' % (48 * 1024)], check=True)
            good = hashlib.sha256(b'hello\n').hexdigest()
            (tmp / 'files.txt').write_text('2 ext4 %s /a.txt\n2 xfs %s /skipped.bin\n' % (good, good))
            run = lambda: subprocess.run(['python3', str(ROOT / 'scripts/qemu-v2-grade.py'), 'files', str(image), '--list',
                                          str(tmp / 'files.txt'), '--run', str(tmp)], capture_output=True, text=True)
            out = run()
            self.assertEqual((out.returncode, out.stdout.count('PASS ')), (0, 1), out.stdout)
            (tmp / 'files.txt').write_text('2 ext4 %s /a.txt\n' % ('0' * 64))
            out = run()
            self.assertEqual(out.returncode, 1)
            self.assertIn('FAIL v2 files: slot 2 ext4 /a.txt differs', out.stdout)


@unittest.skipUnless(all(shutil.which(t) for t in ('mkntfs', 'ntfsresize', 'ntfsfix', 'truncate')), 'ntfs-3g tools needed')
class NtfsFsck(unittest.TestCase):
    """A shrunk NTFS volume is graded on a copy of the whole partition: its backup boot sector is the partition's last sector."""

    def make(self, tmp):
        part = Path(tmp) / 'part.img'
        subprocess.run(['truncate', '-s', '64M', str(part)], check=True)
        subprocess.run(['mkntfs', '-F', '-Q', '-q', str(part)], check=True, capture_output=True)
        # a size that is not a cluster multiple leaves the volume shorter than the partition
        subprocess.run(['ntfsresize', '-P', '-f', '--size', '40000000', str(part)], check=True, capture_output=True, input=b'y\n')
        data = part.read_bytes()
        # ntfsresize puts the backup boot sector in the last sector of the cluster-rounded volume (not at the
        # volume size the boot sector records); the partition is cut right behind it, as after a shrink.
        sectors = max(i // 512 for i in range(0, len(data) - 512, 512) if i and data[i + 3:i + 11] == b'NTFS    ') + 1
        self.size = sectors * 512
        disk = Path(tmp) / 'disk.img'
        subprocess.run(['truncate', '-s', '66M', str(disk)], check=True)
        with open(disk, 'r+b') as d:
            d.seek(1 << 20)
            d.write(data[:self.size])
        return disk, part

    def test_whole_partition_copy_is_clean_and_short_copy_is_not(self):
        with tempfile.TemporaryDirectory() as tmp:
            disk, part = self.make(tmp)
            fs, volume = grade.detect(str(disk), 1 << 20)
            self.assertEqual(fs, 'ntfs')
            self.assertLess(volume, self.size)
            ok, text = grade.fsck(str(disk), 1 << 20, 'ntfs', self.size, tmp)
            self.assertTrue(ok, text)
            ok, text = grade.fsck(str(disk), 1 << 20, 'ntfs', volume, tmp)
            self.assertFalse(ok, text)

    def test_missing_backup_boot_sector_is_reported(self):
        with tempfile.TemporaryDirectory() as tmp:
            disk, part = self.make(tmp)
            with open(disk, 'r+b') as d:
                d.seek((1 << 20) + self.size - 512)
                d.write(bytes(512))
            ok, text = grade.fsck(str(disk), 1 << 20, 'ntfs', self.size, tmp)
            self.assertFalse(ok)
            self.assertIn('backup boot sector', text)


class DetectGrading(unittest.TestCase):
    def test_signatures(self):
        with tempfile.TemporaryDirectory() as tmp:
            image = Path(tmp) / 'v.img'
            data = bytearray(1 << 20)
            data[3:11] = b'NTFS    '
            data[11:13] = (512).to_bytes(2, 'little')
            data[0x28:0x30] = (1999).to_bytes(8, 'little')
            image.write_bytes(bytes(data))
            self.assertEqual(grade.detect(str(image), 0), ('ntfs', 2000 * 512))
            data = bytearray(1 << 20)
            data[0:4] = b'XFSB'
            data[4:8] = (4096).to_bytes(4, 'big')
            data[8:16] = (1000).to_bytes(8, 'big')
            image.write_bytes(bytes(data))
            self.assertEqual(grade.detect(str(image), 0), ('xfs', 4096000))
            data = bytearray(1 << 20)
            data[4096 - 10:4096] = b'SWAPSPACE2'
            image.write_bytes(bytes(data))
            self.assertEqual(grade.detect(str(image), 0), ('swap', None))
            image.write_bytes(bytes(1 << 20))
            self.assertEqual(grade.detect(str(image), 0), (None, None))


class NoBootPlans(unittest.TestCase):
    """u11..u13 (phase 2a / C, campaign m10/m11 and the XFS root): the shell's own plans have no /boot and resolve on a blank disk with
    the driver and the helper's planner (what --prepare-only checks), like u1/u2."""

    def test_u11_u12_u13_plans_resolve_on_a_blank_disk(self):
        script = (ROOT / 'scripts/test-qemu-boot-menu.sh').read_text()
        start = script.index('\nu_plan() {') + 1
        defs = '\n'.join([re.search(r"^U_OP_ESP='.*'$", script, re.M).group(0),
                          re.search(r'^u_op_root\(\) \{.*\}$', script, re.M).group(0),
                          script[start:script.index('\n}\n', start) + 2]])
        for scenario, fs in (('u11', 'btrfs'), ('u12', 'ext4'), ('u13', 'xfs')):
            with self.subTest(scenario=scenario), tempfile.TemporaryDirectory() as tmp:
                line = re.search(r'^ +%s:\*\) (u_plan .*) ;;$' % scenario, script, re.M).group(1)
                plan, image = Path(tmp) / 'v2-plan.json', Path(tmp) / 'disk.img'
                subprocess.run(['bash', '-c', defs + '\nbtrfs_opts=\'["compress=zstd:1","noatime"]\'\nf="$1"\n' + line,
                                'u-plan', str(plan)], check=True)
                ops = json.loads(plan.read_text())['operations']
                self.assertEqual(sorted(o['mountPoint'] for o in ops), ['/', '/boot/efi'])
                self.assertEqual(next(o for o in ops if o['mountPoint'] == '/')['fileSystem'], fs)
                subprocess.run(['truncate', '-s', '64G', str(image)], check=True)
                self.assertEqual(grade.main(['plan', str(image), '--plan', str(plan)]), 0)
        # Phase 2a / E added u14 to both lists (was 'u11|u12|u13) truncate -s' and 'u1[0-3]) u_finish').
        self.assertIn('u11|u12|u13|u14) truncate -s', script)
        self.assertIn('u[1-79]|u1[0-4]) u_finish', script)
        # u11 (Btrfs root without /boot) is the visible-menu lane (decision a); u12/u13 stay hidden.
        self.assertRegex(script, r'(?m)^  u11:\*\) U_NOBOOT=1; U_MENU=visible;')
        self.assertRegex(script, r'(?m)^  u13:\*\) U_NOBOOT=1; U_ROOT=xfs;')


class SubvolumePlan(unittest.TestCase):
    """u14 (phase 2a / E, campaign m13): the shell's plan carries an edited subvolume list; the driver passes it on and
    the helper's planner accepts it on a blank disk (what --prepare-only checks)."""

    def test_u14_plan_carries_its_subvolume_list(self):
        script = (ROOT / 'scripts/test-qemu-boot-menu.sh').read_text()
        start = script.index('\nu_plan() {') + 1
        config = re.search(r"^  u14:\*\) .*?;;$", script, re.M | re.S).group(0)
        subvolumes = re.search(r"U_SUBVOLUMES='(.*)'", config).group(1)
        names = re.search(r"U_SUBVOLUME_NAMES='(.*)'", config).group(1)
        defs = '\n'.join([re.search(r"^U_OP_ESP='.*'$", script, re.M).group(0),
                          re.search(r'^u_op_boot\(\) \{.*\}$', script, re.M).group(0),
                          re.search(r'^u_op_root\(\) \{.*\}$', script, re.M).group(0),
                          script[start:script.index('\n}\n', start) + 2]])
        line = re.search(r'^ +u14:\*\) (u_plan .*) ;;$', script, re.M).group(1)
        with tempfile.TemporaryDirectory() as tmp:
            plan, image = Path(tmp) / 'v2-plan.json', Path(tmp) / 'disk.img'
            subprocess.run(['bash', '-c', defs + "\nU_SUBVOLUMES='%s'\nf=\"$1\"\n" % subvolumes + line, 'u-plan', str(plan)],
                           check=True)
            spec = json.loads(plan.read_text())
            self.assertEqual(spec['subvolumes'], json.loads(subvolumes))
            self.assertEqual(sorted(v['name'] for v in spec['subvolumes']), names.split())
            self.assertNotIn('home', names.split())
            self.assertIn({'name': 'data', 'mountPoint': '/srv/data', 'compress': 'zstd'}, spec['subvolumes'])
            self.assertIn({'name': 'scratch', 'mountPoint': None, 'compress': None}, spec['subvolumes'])
            self.assertIn({'name': 'var_tmp', 'mountPoint': '/var/tmp', 'compress': 'none'}, spec['subvolumes'])
            subprocess.run(['truncate', '-s', '64G', str(image)], check=True)
            self.assertEqual(grade.main(['plan', str(image), '--plan', str(plan)]), 0)
            snapshot = {'schemaVersion': 2, 'partitionTable': 'other', 'logicalSectorBytes': 512, 'partitions': [],
                        'device': {'size': 64 * 1024 ** 3}}
            request = driver.resolve_v2_spec(spec, snapshot)
            self.assertEqual(request['subvolumes'], spec['subvolumes'])
        # Without a list nothing changes for the other scenarios.
        self.assertNotIn('subvolumes', driver.resolve_v2_spec({'newTable': True, 'operations': []}, snapshot))
        self.assertIn("U_SUBVOLUMES=\"\"", script)


class LuksPlans(unittest.TestCase):
    """u16/u17 (phase 2a / F, campaign m14/m15): the shell's plans encrypt exactly the root / exactly /home beside a plain
    /boot and resolve with the driver and the helper's planner; the driver sends the test passphrase as the GUI's frame;
    the shell types the same passphrase at boot."""

    def plan_of(self, scenario, tmp):
        script = (ROOT / 'scripts/test-qemu-boot-menu.sh').read_text()
        start = script.index('\nu_plan() {') + 1
        defs = '\n'.join([re.search(r"^U_OP_ESP='.*'$", script, re.M).group(0),
                          re.search(r'^u_op_boot\(\) \{.*\}$', script, re.M).group(0),
                          re.search(r'^u_op_root\(\) \{.*\}$', script, re.M).group(0),
                          re.search(r'^u_encrypted\(\) \{.*\}$', script, re.M).group(0),
                          script[start:script.index('\n}\n', start) + 2]])
        line = re.search(r'^ +%s:\*\) (u_plan .*?) ;;$' % scenario, script, re.M | re.S).group(1)
        plan = Path(tmp) / 'v2-plan.json'
        subprocess.run(['bash', '-c', defs + '\nU_SUBVOLUMES=\nbtrfs_opts=\'["compress=zstd:1","noatime"]\'\nf="$1"\n' + line,
                        'u-plan', str(plan)], check=True)
        return json.loads(plan.read_text())

    def test_u16_u17_plans_encrypt_root_or_home_and_resolve(self):
        for scenario, mount in (('u16', '/'), ('u17', '/home')):
            with self.subTest(scenario=scenario), tempfile.TemporaryDirectory() as tmp:
                spec = self.plan_of(scenario, tmp)
                self.assertEqual([o['mountPoint'] for o in spec['operations'] if o.get('encrypt')], [mount])
                self.assertIn('/boot', [o['mountPoint'] for o in spec['operations']])
                image = Path(tmp) / 'disk.img'
                subprocess.run(['truncate', '-s', '64G', str(image)], check=True)
                self.assertEqual(grade.main(['plan', str(image), '--plan', str(Path(tmp) / 'v2-plan.json')]), 0)
                snapshot = {'schemaVersion': 2, 'partitionTable': 'other', 'logicalSectorBytes': 512, 'partitions': [],
                            'device': {'size': 64 * 1024 ** 3}}
                request = driver.resolve_v2_spec(spec, snapshot)
                self.assertEqual([o['mountPoint'] for o in request['operations'] if o.get('encrypt')], [mount])
        script = (ROOT / 'scripts/test-qemu-boot-menu.sh').read_text()
        self.assertIn('  u16|u17) truncate -s "${DISK_SIZE}" "${DISK1}" ;;', script)
        self.assertIn('    u16|u17) u_finish_luks ;;', script)
        # The other scenarios' lines are unchanged.
        self.assertIn('u11|u12|u13|u14) truncate -s', script)
        self.assertIn('u[1-79]|u1[0-4]) u_finish', script)

    def test_the_test_passphrase_is_typeable_in_us_and_turkish_q_and_equal_on_both_sides(self):
        script = (ROOT / 'scripts/test-qemu-boot-menu.sh').read_text()
        typed = re.search(r'^LUKS_TEST_PASSPHRASE=(\S+)$', script, re.M).group(1)
        self.assertEqual(typed.encode(), driver.LUKS_TEST_PASSPHRASE)
        self.assertRegex(typed, r'^[a-hj-z0-9]{8,}$')
        self.assertIn('keys --text "${LUKS_TEST_PASSPHRASE}" --enter', script)

    def test_an_encrypting_install_sends_the_frame_and_validation_does_not(self):
        sent = []

        class Process:
            def __init__(self, argv, **kwargs):
                self.stdin = self; self.stdout = iter([b'{"protocolVersion":2,"type":"result","operation":"x","ok":true}\n'])
                self.returncode = 0

            def write(self, data):
                sent.append(data)

            def close(self):
                pass

            def wait(self, timeout=None):
                return 0

            def kill(self):
                pass
        try:
            driver.call({'operation': 'install-manual'}, None, spawn=Process, secret=driver.LUKS_TEST_PASSPHRASE)
        except Exception:  # noqa: BLE001 - only what was written matters here
            pass
        self.assertEqual(sent[1:], [b'\x1e' + driver.LUKS_TEST_PASSPHRASE + b'\n'])
        sent.clear()
        try:
            driver.call({'operation': 'validate-manual-plan'}, None, spawn=Process)
        except Exception:  # noqa: BLE001
            pass
        self.assertEqual(len(sent), 1)
        self.assertNotIn(b'\x1e', sent[0])

    def test_review_9_and_1_the_prompt_is_read_on_serial_and_u16_tr_sets_the_live_layout(self):
        script = (ROOT / 'scripts/test-qemu-boot-menu.sh').read_text()
        self.assertIn("console=tty0 console=ttyS0,115200", script)
        self.assertIn('[[ -z ${U_LUKS} ]] || u_luks_console', script)
        self.assertRegex(script, r'(?m)^  u16:tr\) ;;$')
        self.assertIn('localectl set-x11-keymap tr', script)
        self.assertIn('local keymap=us; [[ ${U_CASE} != tr ]] || keymap=trq', script)
        body = script[script.index('luks_unlock() {'):script.index('\n}\n', script.index('luks_unlock() {'))]
        self.assertIn('LUKS_PROMPT', body)
        self.assertIn('tries < 5', body)

    def test_grader_sees_a_luks2_header(self):
        with tempfile.TemporaryDirectory() as tmp:
            image = Path(tmp) / 'v.img'
            data = bytearray(1 << 20)
            data[0:8] = b'LUKS\xba\xbe\x00\x02'
            image.write_bytes(bytes(data))
            self.assertEqual(grade.detect(str(image), 0), ('crypto_LUKS', None))
            data[6:8] = b'\x00\x01'
            image.write_bytes(bytes(data))
            self.assertEqual(grade.detect(str(image), 0), (None, None))


class KeptEmptyRootPlan(unittest.TestCase):
    """u15 (phase 2a / D): an existing GPT whose only partition is an empty ext4 kept unformatted as /; the shell's plan
    resolves with the helper's planner (what --prepare-only checks); the file variant is graded as a refusal."""

    @unittest.skipUnless(shutil.which('sfdisk'), 'sfdisk missing')
    def test_u15_plans_keep_the_old_file_system(self):
        script = (ROOT / 'scripts/test-qemu-boot-menu.sh').read_text()
        start = script.index('\nu_plan() {') + 1
        defs = '\n'.join([re.search(r'^u_op_boot\(\) \{.*\}$', script, re.M).group(0),
                          re.search(r'^u_op_root\(\) \{.*\}$', script, re.M).group(0),
                          script[start:script.index('\n}\n', start) + 2]])
        for case, fs, at, size in (('u15:\\*', 'ext4', '/', '56G'), ('u15:\\*', 'xfs', '/', '56G'),
                                   ('u15:\\*', 'btrfs', '/', '56G'), ('u15:boot', 'ext4', '/boot', '3G')):
            line = re.search(r'^ +%s\) (u_plan .*?) ;;$' % case, script, re.M | re.S).group(1)
            with self.subTest(fs=fs, at=at), tempfile.TemporaryDirectory() as tmp:
                plan, image = Path(tmp) / 'v2-plan.json', Path(tmp) / 'disk.img'
                subprocess.run(['bash', '-c', defs + '\nU_SUBVOLUMES=\nU15_FS=%s\nbtrfs_opts=\'["noatime"]\'\nf="$1"\n' % fs + line,
                                'u-plan', str(plan)], check=True)
                ops = json.loads(plan.read_text())['operations']
                self.assertEqual(ops[0], {'kind': 'keep', 'number': 1, 'fileSystem': fs, 'mountPoint': at,
                                          'mountOptions': ['noatime'] if at == '/' else []})
                self.assertEqual(sorted(o['mountPoint'] for o in ops), ['/', '/boot', '/boot/efi'])
                subprocess.run(['truncate', '-s', '64G', str(image)], check=True)
                subprocess.run(['sfdisk', '--quiet', '--no-reread', '--no-tell-kernel', str(image)], check=True,
                               input='label: gpt\nstart=2048, size=%s, type=0FC63DAF-8483-4772-8E79-3D69D8477DE4, name="old"\n' % size,
                               text=True)
                self.assertEqual(grade.main(['plan', str(image), '--plan', str(plan)]), 0)
        # Variants: installing ones end in u_finish (old UUID in fstab, owner 0:0 graded); file and dirty are refused
        # (kept_not_empty 1) with the disk unchanged.
        self.assertIn('u15:|u15:empty) U_CASE=empty ;;', script)
        self.assertIn('u15:file|u15:dirty|u15:xfs|u15:btrfs|u15:boot) ;;', script)
        self.assertIn('u15:file|u15:dirty) U_ROOT=ext4; U_DRIVER_EXTRA="--expect-refusal kept_not_empty:1" ;;', script)
        self.assertIn("file|dirty) code='kept_not_empty number=1' ;;", script)
        self.assertIn("debugfs -w -R 'feature needs_recovery'", script[script.index('make_u15_disk() {'):])
        for fs, tail in (('ext4', '1 1'), ('xfs', '0 0')):
            self.assertIn('U_FSTAB_RE=("^UUID=${U15_ROOT_UUID} +/ +%s +defaults,noatime +%s\\$")' % (fs, tail), script)
        self.assertIn('U_FSTAB_RE=("^UUID=${U15_ROOT_UUID} +/ +btrfs +defaults,noatime,subvol=root +0 0\\$")', script)
        self.assertIn('U_FSTAB_RE=("^UUID=${U15_ROOT_UUID} +/boot +ext4 +defaults +1 2\\$")', script)
        self.assertIn("stat -c 'owner %u %g' ${U15_AT}", script)
        self.assertIn('u[1-79]|u1[0-4]) u_finish', script)
        self.assertIn('if [[ ! ${U_CASE} =~ ^(file|dirty)$ ]]; then u_finish', script)


def local_self_references(script):
    """`local a=1 b=$a`: bash expands every word of a `local` before it assigns any, so under `set -u` `$a` is the
    caller's (unbound) variable. Returns (line number, name) of each such reference."""
    found = []
    for number, line in enumerate(script.splitlines(), 1):
        m = re.match(r'\s*local (.*)$', line)
        if not m:
            continue
        seen = []
        for part in re.split(r'\s(?=[A-Za-z_][A-Za-z0-9_]*=)', m.group(1)):
            found += [(number, name) for name in seen if re.search(r'\$\{?%s\b' % name, part)]
            seen.append(part.split('=')[0])
    return found


class ScenarioDispatch(unittest.TestCase):
    """VM fm10: `u?)` matched only u1..u9, so u10.. ran the full-disk driver with "expect no systems"."""
    def setUp(self):
        self.script = (ROOT / 'scripts/test-qemu-boot-menu.sh').read_text()

    def scenarios(self):
        line = next(l for l in self.script.splitlines() if l.lstrip().startswith('t1|t2|'))
        return [name for name in line.strip().rstrip(') ;').split('|')]

    def test_every_u_scenario_runs_the_manual_v2_driver(self):
        line = next(l for l in self.script.splitlines() if 'mode="manual-v2 --v2-plan' in l)
        pattern = line.strip().split(')', 1)[0]
        names = self.scenarios()
        u = [n for n in names if re.fullmatch(r'u\d+', n)]
        self.assertIn('u10', u)
        self.assertIn('u17', u)
        for name in names:
            out = subprocess.run(['bash', '-c', 'case "$1" in %s) echo v2 ;; *) echo other ;; esac' % pattern, '_', name],
                                 capture_output=True, text=True, check=True).stdout.strip()
            self.assertEqual(out, 'v2' if name in u else 'other', name)

    def test_u10_expects_the_old_fedora_and_erases_it(self):
        start = self.script.index('\n  u10:*)')
        block = self.script[start:self.script.index(';;', start)]
        self.assertIn('U_SYSTEMS=linux', block)
        self.assertIn('--confirm-erase --expect-erased 2:linux,3:linux', block)
        self.assertIn("'linux'", (ROOT / 'scripts/qemu-helper-driver.py').read_text().split("'--expect-systems'", 1)[1].split('\n', 1)[0])

    def test_esp_manifest_before_covers_every_after_scenario(self):
        before = re.search(r'\$\{SCENARIO\} =~ \^\(([^)]*)\)\$ && \$\{PHASE\} == 1 \]\]; then\n    esp_manifest before', self.script)
        after = re.search(r'\$\{SCENARIO\} =~ \^\(([^)]*)\)\$ \]\]; then\n    esp_manifest after', self.script)
        self.assertIsNotNone(before)
        self.assertIsNotNone(after)
        for name in self.scenarios():
            if re.fullmatch('(?:%s)' % after.group(1), name):
                self.assertRegex(name, '^(?:%s)$' % before.group(1))


class FailedInstallProbes(unittest.TestCase):
    """Campaign 2 (87d3ddc): after a failed v2 install live_probe_v2 died on `label: unbound variable` (a `local` that
    used its own earlier word), which ended the harness under set -u, so u_failed_target_dump never ran."""

    def test_no_local_uses_its_own_earlier_assignment(self):
        script = (ROOT / 'scripts/test-qemu-boot-menu.sh').read_text()
        self.assertEqual(local_self_references(script), [])
        self.assertEqual(local_self_references('f() {\n  local label="$1" out="x-${label}"\n}\n'), [(2, 'label')])

    def test_failed_install_probes_run_under_set_u(self):
        script = (ROOT / 'scripts/test-qemu-boot-menu.sh').read_text()

        def function(name):
            start = script.index('\n%s() {' % name) + 1
            return script[start:script.index('\n}\n', start) + 2]

        stubs = r'''
guest_to() { printf '### root uuid 1111\n### bootdir directory\nregular file 1024 x\nAUTORELABEL absent\n' > "$1"; }
record() { echo "RECORD $*"; }
parse_env_values() { echo 'boot_success=1'; }
check_plain_env() { :; }
u_boot_prefix() { echo /boot; }
'''
        body = '\n'.join(function(n) for n in ('live_probe_v2_noboot', 'live_probe_v2', 'u_failed_target_dump'))
        for noboot, root in ((0, 'btrfs'), (0, 'ext4'), (1, 'xfs')):
            with self.subTest(noboot=noboot, root=root), tempfile.TemporaryDirectory() as tmp:
                run = subprocess.run(
                    ['bash', '-c', 'set -Eeuo pipefail\n' + stubs + body +
                     '\nRUN_DIR="$1" U_NOBOOT=%d U_ROOT=%s LIVE_TARGET=/dev/vda\n'
                     'live_probe_v2 after-failed-install || true\nu_failed_target_dump || true\necho DONE\n'
                     % (noboot, root), 'probe', tmp], capture_output=True, text=True)
                self.assertEqual(run.returncode, 0, run.stderr)
                self.assertNotIn('unbound', run.stderr)
                self.assertTrue(run.stdout.rstrip().endswith('DONE'), run.stdout)
                self.assertTrue((Path(tmp) / 'grubenv-file-after-failed-install.txt').exists())
                self.assertTrue((Path(tmp) / 'target-after-failed-install.txt').exists())
                self.assertIn('failed install: target boot configuration in', run.stdout)
        self.assertIn('### fstab bytes', function('u_failed_target_dump'))


if __name__ == '__main__':
    unittest.main(verbosity=2)
