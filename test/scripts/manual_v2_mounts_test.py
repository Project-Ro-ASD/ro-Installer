#!/usr/bin/env python3
"""Manual v2 mounting (Task 5), the table writer's side: `--mounts` (the proven kernel node of every slot the
plan mounts, after the whole program) and `--mount-point` (a mount point under /mnt created or found without
ever following a symlink). Synthetic disks, fakes and a temporary directory only: never a device or a mount."""
import copy
import io
import json
import os
import stat
import tempfile
import unittest
from unittest import mock

import manual_v2_executor_test as executor
from manual_v2_executor_test import Case, MIXED_OPS, NEW_TABLE_OPS, MULTI_OPS, multi_disk, fixture_disk
from gpt_proof_v2_test import RawDisk

writer = executor.writer


def final_proof(program):
    """What the disk proof shows once every step ran."""
    if program.spec['newTable']:
        return {'snapshot': {}, 'state': 'after'}
    return {'snapshot': {}, 'preservationFingerprint': program.fingerprint,
            'slots': [{'number': slot['number'], 'state': 'after'} for slot in program.spec['slots']]}


class Descriptor:
    """manual.partition_descriptor stand-in: /dev/vdaN with a fake MAJ:MIN; records every binding it saw."""

    def __init__(self, changed=()):
        self.calls, self.changed = [], set(changed)

    def __call__(self, layout, binding, fd=None):
        n = binding['number']
        self.calls.append((n, binding['startSector'], binding['endSector'], fd))
        if fd is not None and n in self.changed:
            return '/dev/vda%d' % n, '252:99'
        return '/dev/vda%d' % n, '252:%d' % n


def mounted_numbers(plan):
    return sorted(r['number'] for r in plan['partitions'] if r['mountPoint'] not in (None, 'swap'))


class MountNodes(unittest.TestCase):
    def nodes(self, case, *, proofs=None, descriptor=None, opener=None, k=None, signature=None):
        program = case.program()
        disk = mock.Mock(path='/dev/vda')
        disk.proof.side_effect = proofs or [final_proof(program)] * 2
        descriptor = descriptor or Descriptor()
        rows = {r['number']: r for r in case.plan['partitions']}
        self.probed = []
        def planned(fd):
            self.probed.append(fd)
            n = int(descriptor.calls[-1][0])
            return rows[n]['fileSystem']
        with mock.patch.object(writer.os, 'close'):
            return writer.mount_nodes(program, len(case.steps) if k is None else k, disk, descriptor=descriptor,
                                      opener=opener or (lambda *a: 41), signature=signature or planned)

    def test_every_mounted_row_gets_its_proven_node(self):
        for name, case in {'mixed': Case(fixture_disk(), MIXED_OPS), 'multi': Case(multi_disk(), MULTI_OPS),
                           'blank': Case(RawDisk(), NEW_TABLE_OPS, True)}.items():
            with self.subTest(name):
                descriptor = Descriptor(); opened = []
                answer = self.nodes(case, descriptor=descriptor, opener=lambda *a: opened.append(a) or 41)
                numbers = mounted_numbers(case.plan)
                self.assertEqual(answer, {'step': len(case.steps), 'mounts': [
                    {'number': n, 'node': '/dev/vda%d' % n, 'majorMinor': '252:%d' % n} for n in numbers]})
                # Swap, `none` and unmounted resizes are never resolved; each node bound to the plan row's extent,
                # opened exclusively without following a link and re-bound on that descriptor.
                rows = {r['number']: r for r in case.plan['partitions']}
                self.assertEqual(descriptor.calls, [c for n in numbers for c in (
                    (n, rows[n]['startSector'], rows[n]['endSector'], None),
                    (n, rows[n]['startSector'], rows[n]['endSector'], 41),
                    (n, rows[n]['startSector'], rows[n]['endSector'], 41))])
                # The file system is re-read on the exclusive descriptor of every mounted slot.
                self.assertEqual(self.probed, [41] * len(numbers))
                for path, flags in opened:
                    self.assertTrue(flags & os.O_EXCL and flags & os.O_NOFOLLOW and not flags & (os.O_RDWR | os.O_WRONLY))
        self.assertEqual(mounted_numbers(Case(fixture_disk(), MIXED_OPS).plan), [1, 5, 6, 7])

    def test_an_encrypted_row_carries_only_its_luks_header(self):
        # Phase 2a / F: the partition of an encrypted row shows crypto_LUKS (its file system is inside, on the mapper
        # stage 4 opens afterwards); the plain file system there, or LUKS on a plain row, is refused.
        ops = [dict(o, encrypt=True) if o.get('mountPoint') == '/' else o for o in NEW_TABLE_OPS]
        case = Case(RawDisk(), ops, True)
        rows = {r['number']: r for r in case.plan['partitions']}
        root = next(n for n, r in rows.items() if r['mountPoint'] == '/')
        self.assertIs(rows[root]['encrypt'], True)
        descriptor = Descriptor()

        def luks(fd):
            n = int(descriptor.calls[-1][0])
            return 'crypto_LUKS' if n == root else rows[n]['fileSystem']
        answer = self.nodes(case, descriptor=descriptor, signature=luks)
        self.assertEqual([m['number'] for m in answer['mounts']], mounted_numbers(case.plan))
        with self.assertRaisesRegex(ValueError, 'not the planned one'):
            self.nodes(case)  # the plain file system on the encrypted partition
        plain = Case(RawDisk(), NEW_TABLE_OPS, True)
        with self.assertRaisesRegex(ValueError, 'not the planned one'):
            self.nodes(plain, signature=lambda fd: 'crypto_LUKS')

    def test_refusals(self):
        case = Case(fixture_disk(), MIXED_OPS); program = case.program()
        before = case.disk.v2(case.spec)
        cases = {
            'not after the last step': dict(k=len(case.steps) - 1),
            'past the program': dict(k=len(case.steps) + 1),
            'disk still before': dict(proofs=[before, before]),
            'another fingerprint': dict(proofs=[dict(final_proof(program), preservationFingerprint='0' * 64)] * 2),
            'changed while resolving': dict(proofs=[final_proof(program), before]),
            'node rebound to another device': dict(descriptor=Descriptor(changed={6})),
            'busy node': dict(opener=mock.Mock(side_effect=OSError(16, 'busy'))),
            'foreign node': dict(descriptor=lambda layout, binding, fd=None: ('/dev/vdb%d' % binding['number'], '1:1')),
            'disk itself': dict(descriptor=lambda layout, binding, fd=None: ('/dev/vda', '1:1')),
            'another file system': dict(signature=lambda fd: 'ext4'),
            'no or ambiguous signature': dict(signature=mock.Mock(side_effect=ValueError('ambivalent'))),
        }
        for name, kwargs in cases.items():
            with self.subTest(name), self.assertRaises((ValueError, OSError)):
                self.nodes(case, **kwargs)
        # Belt and braces: the final table row of a mounted slot must be the plan row itself.
        for change in ({'endSector': -1}, {'startSector': 1}):
            program = case.program(); disk = mock.Mock(path='/dev/vda')
            disk.proof.return_value = final_proof(program)
            row = program.tables[-1][6] = dict(program.tables[-1][6])
            for key, delta in change.items():
                row[key] += delta
            with self.subTest(change), mock.patch.object(writer.os, 'close'), \
                    self.assertRaisesRegex(ValueError, 'not the planned one'):
                writer.mount_nodes(program, len(case.steps), disk, descriptor=Descriptor(), opener=lambda *a: 41,
                                   signature=lambda fd: 'btrfs')

    def test_cli(self):
        case = Case(fixture_disk(), MIXED_OPS)
        payload = json.dumps({'snapshot': case.snapshot, 'approval': case.approval()}).encode()
        device = json.dumps(case.snapshot['device']); k = str(len(case.steps))
        def main(args, uid=0):
            out = io.StringIO()
            with mock.patch.object(writer.os, 'geteuid', return_value=uid):
                code = writer.main(args, io.BytesIO(payload), out)
            return code, out.getvalue()
        answer = {'step': len(case.steps), 'mounts': [{'number': 6, 'node': '/dev/vda6', 'majorMinor': '252:6'}]}
        with mock.patch.object(writer, 'mount_nodes', return_value=answer) as nodes:
            self.assertEqual(main(['--mounts', k, '/dev/vda', device]), (0, json.dumps(answer, separators=(',', ':')) + '\n'))
            self.assertEqual(nodes.call_args.args[1], len(case.steps))
        refused = (3, '{"step":%s,"refusal":"unchanged"}\n' % k)
        with mock.patch.object(writer, 'mount_nodes', side_effect=ValueError('x')):
            self.assertEqual(main(['--mounts', k, '/dev/vda', device]), refused)
        self.assertEqual(main(['--mounts', k, '/dev/vda', device], uid=1000), refused)
        # The writer never runs a table step for --mounts.
        with mock.patch.object(writer, 'mount_nodes', side_effect=ValueError('x')), \
                mock.patch.object(writer, 'table_step') as table:
            main(['--mounts', k, '/dev/vda', device])
            table.assert_not_called()


    def test_default_signature_reads_blkid_on_the_descriptor(self):
        manual = mock.Mock(); manual.probe_fds.return_value = (41,)
        manual.run_probe.return_value = b'TYPE=ntfs'; manual.blkid_fields.side_effect = lambda raw: {'TYPE': 'ntfs'}
        with mock.patch.object(writer, 'manual_module', return_value=manual):
            self.assertEqual(writer.file_system_type(41), 'ntfs')
        manual.run_probe.assert_called_once_with('signature', 41, (41,))


class MountPoint(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(); self.addCleanup(self.tmp.cleanup)
        self.root = self.tmp.name; os.mkdir(os.path.join(self.root, 'mnt'), 0o755)
        self.outside = os.path.join(self.root, 'outside'); os.mkdir(self.outside, 0o755)

    def path(self, target):
        return os.path.join(self.root, target.lstrip('/'))

    def make(self, target, mode='0755'):
        return writer.mount_point(target, mode, root=self.root)

    def mode(self, target):
        return stat.S_IMODE(os.lstat(self.path(target)).st_mode)

    def test_creates_every_missing_component_with_fixed_modes(self):
        self.assertEqual(self.make('/mnt/var/tmp', '1777'), {'created': True})
        self.assertEqual((self.mode('/mnt/var'), self.mode('/mnt/var/tmp')), (0o755, 0o1777))
        self.assertEqual(self.make('/mnt/boot', '0555'), {'created': True})
        self.assertEqual(self.mode('/mnt/boot'), 0o555)
        # An existing empty directory is used as is (its mode is not ours to change).
        os.chmod(self.path('/mnt/var/tmp'), 0o700)
        self.assertEqual(self.make('/mnt/var/tmp', '1777'), {'created': False})
        self.assertEqual(self.mode('/mnt/var/tmp'), 0o700)
        self.assertEqual(self.make('/mnt/.ro-installer-esp-stage', '0700'), {'created': True})
        self.assertEqual(self.make('/mnt/data/a.b_c-d/e', '0755'), {'created': True})

    def test_never_follows_a_symlink_or_hides_data(self):
        os.mkdir(self.path('/mnt/var'))
        os.symlink(self.outside, self.path('/mnt/var/log'))                      # absolute, to the live tree
        os.symlink('../../outside', self.path('/mnt/home'))                       # relative, out of the target
        os.symlink('/nonexistent-ro-target', self.path('/mnt/srv'))               # dangling
        os.mkdir(self.path('/mnt/opt')); open(self.path('/mnt/opt/kept-file'), 'w').close()
        open(self.path('/mnt/file'), 'w').close()
        for target in ('/mnt/var/log', '/mnt/var/log/audit', '/mnt/home', '/mnt/home/data', '/mnt/srv', '/mnt/srv/x',
                       '/mnt/opt', '/mnt/file', '/mnt/file/x'):
            with self.subTest(target), self.assertRaises((OSError, ValueError)):
                self.make(target)
        self.assertEqual(os.listdir(self.outside), [])
        self.assertFalse(os.path.lexists('/nonexistent-ro-target'))
        # /mnt itself is never created and must not be a link either.
        os.rename(self.path('/mnt'), self.path('/real')); os.symlink('real', self.path('/mnt'))
        with self.assertRaises(OSError):
            self.make('/mnt/x')
        self.assertFalse(os.path.lexists(self.path('/real/x')))

    def test_nested_mount_points_inside_a_kept_empty_root_or_boot(self):
        # Phase 2a / D (G3 note): a kept /, /boot or /var holds nothing but an empty lost+found (the helper's empty
        # proof), so every nested mount point is created inside it like in a new file system; lost+found is untouched.
        os.mkdir(self.path('/mnt/lost+found'), 0o700)
        # (0755: the kept /boot's own root once mounted there; the walker's 0555 would keep this test, not root, out.)
        self.assertEqual(self.make('/mnt/boot', '0755'), {'created': True})
        os.mkdir(self.path('/mnt/boot/lost+found'), 0o700)   # the kept /boot mounted there
        self.assertEqual(self.make('/mnt/boot/efi', '0700'), {'created': True})
        self.assertEqual(self.make('/mnt/var', '0755'), {'created': True})
        self.assertEqual(sorted(os.listdir(self.path('/mnt'))), ['boot', 'lost+found', 'var'])
        self.assertEqual(os.listdir(self.path('/mnt/lost+found')), [])
        self.assertEqual(self.mode('/mnt/boot/efi'), 0o700)
        # Had the proof been wrong (an old /boot/efi with content), the walker still refuses: nothing is hidden.
        os.rmdir(self.path('/mnt/boot/efi')); os.mkdir(self.path('/mnt/boot/efi')); open(self.path('/mnt/boot/efi/x'), 'w').close()
        with self.assertRaises(ValueError):
            self.make('/mnt/boot/efi', '0700')

    def test_only_canonical_targets_under_mnt_and_fixed_modes(self):
        for target in ('/mnt', '/mnt/', '/etc/x', 'mnt/x', '/mnt/../etc', '/mnt/a/../b', '/mnt/./a', '/mnt/a//b', '/mnt/a/',
                       '/mnt/..', '/mnt/.', '/mnt/a b', '/mnt/-a', '/mnt/' + 'a' * 65, '/mnt/a\0b', '/mnt/ä'):
            with self.subTest(target), self.assertRaises(ValueError):
                self.make(target)
        for mode in ('0777', '755', '0750', '01777', ''):
            with self.subTest(mode), self.assertRaises(ValueError):
                self.make('/mnt/x', mode)
        self.assertEqual(os.listdir(self.path('/mnt')), [])

    def test_cli(self):
        def main(args, uid=0):
            out = io.StringIO()
            with mock.patch.object(writer.os, 'geteuid', return_value=uid):
                code = writer.main(args, io.BytesIO(b''), out)
            return code, out.getvalue()
        with mock.patch.object(writer, 'mount_point', return_value={'created': True}) as made:
            self.assertEqual(main(['--mount-point', '/mnt/home', '0755']), (0, '{"created":true}\n'))
            self.assertEqual(made.call_args.args, ('/mnt/home', '0755'))
            self.assertEqual(main(['--mount-point', '/mnt/home', '0755'], uid=1000), (2, ''))
            self.assertEqual(main(['--mount-point', '/mnt/home']), (2, ''))
        with mock.patch.object(writer, 'mount_point', side_effect=OSError(40, 'loop')):
            self.assertEqual(main(['--mount-point', '/mnt/home', '0755']), (2, ''))


if __name__ == '__main__':
    unittest.main(verbosity=2)
