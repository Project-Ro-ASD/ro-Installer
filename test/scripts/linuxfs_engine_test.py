#!/usr/bin/env python3
"""ext4 / single-device Btrfs shrink engine: facts, refusals, trial, write,
post-check, resume, rounding and suspend signatures.

Real mkfs.ext4 / mkfs.btrfs images on new sparse regular files only; never
host block devices. Paths that need a mount (Btrfs minimum, Btrfs write) run
only as root on a loop device and are skipped otherwise.
"""
import hashlib
import json
import os
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest
from unittest import mock
import installer_helper_test as legacy

ENGINE = legacy.ROOT/'linux/ro_installer_linuxfs.py'
worker = legacy.load_module('linuxfs_engine', ENGINE)
MIB = 1024**2
GIB = 1024**3
FACT_KEYS = {'fileSystem', 'deviceBytes', 'volumeBytes', 'clusterBytes', 'minimumBytes', 'state', 'inspectionFingerprint'}
ROOT = os.geteuid() == 0


def digest(path):
    with Path(path).open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def sparse(directory, size, name):
    path = Path(directory)/name
    with path.open('xb') as stream:
        stream.truncate(size)
    return path


def ext4_image(directory, size, *, fill=None, name='ext4.img'):
    path = sparse(directory, size, name)
    argv = ['/usr/sbin/mkfs.ext4', '-q', '-F', '-b', '4096']
    if fill is not None:
        argv += ['-d', str(fill)]
    subprocess.run(argv + [str(path)], capture_output=True, check=True, timeout=60)
    return path


def btrfs_image(directory, size, *, name='btrfs.img', extra=()):
    path = sparse(directory, size, name)
    subprocess.run(['/usr/sbin/mkfs.btrfs', '-q', '-f', *extra, str(path)], capture_output=True, check=True, timeout=60)
    return path


def debugfs(path, request):
    subprocess.run(['/usr/sbin/debugfs', '-w', '-R', request, str(path)], capture_output=True, check=True, timeout=30)


def dump_file(path, name):
    return subprocess.run(['/usr/sbin/debugfs', '-R', f'cat {name}', str(path)], capture_output=True,
                          check=True, timeout=60).stdout


def ext4_field(path, name):
    text = subprocess.run(['/usr/sbin/dumpe2fs', '-h', str(path)], capture_output=True, check=True,
                          text=True, timeout=30).stdout
    return int(next(row.split(':')[1] for row in text.splitlines() if row.startswith(name + ':')))


def ext4_blocks(path):
    return ext4_field(path, 'Block count')


def ext4_group_bytes(path):
    return ext4_field(path, 'Blocks per group') * ext4_field(path, 'Block size')


def crc32c(data):
    crc = 0xFFFFFFFF
    for byte in data:
        crc ^= byte
        for _ in range(8):
            crc = (crc >> 1) ^ (0x82F63B78 if crc & 1 else 0)
    return crc ^ 0xFFFFFFFF


def craft_btrfs_super(path, offset, value):
    """Set one u64 of the primary Btrfs super block and keep its crc32c valid."""
    with Path(path).open('r+b') as stream:
        stream.seek(65536); raw = bytearray(stream.read(4096))
        assert struct.unpack_from('<I', raw, 0)[0] == crc32c(raw[32:]), 'not a crc32c super block'
        struct.pack_into('<Q', raw, offset, value)
        struct.pack_into('<I', raw, 0, crc32c(raw[32:]))
        stream.seek(65536); stream.write(raw)


class Log:
    def __init__(self, directory):
        self.path = Path(directory)/'resize.log'
        self.fd = os.open(self.path, os.O_CREAT | os.O_WRONLY | os.O_APPEND | os.O_CLOEXEC, 0o600)

    def text(self):
        return self.path.read_text()

    def close(self):
        os.close(self.fd)


class Base(unittest.TestCase):
    def refusal(self, reason, action, *args, **kwargs):
        with self.assertRaises(worker.LinuxFsRefusal) as raised:
            action(*args, **kwargs)
        self.assertEqual(raised.exception.reason, reason)

    def shrink(self, td, fs, path, target, fingerprint):
        log = Log(td)
        try:
            return worker.shrink(fs, str(path), target, fingerprint, log_fd=log.fd), log.text()
        finally:
            log.close()


class Ext4Tests(Base):
    def test_ext4_clean_facts(self):
        with tempfile.TemporaryDirectory() as td:
            size = 512*MIB; path = ext4_image(td, size); before = digest(path)
            value = worker.shrink_facts('ext4', str(path), size)
            self.assertEqual(set(value), FACT_KEYS)
            self.assertEqual(value['fileSystem'], 'ext4')
            self.assertEqual(value['state'], 'clean')
            self.assertEqual(value['deviceBytes'], size)
            self.assertEqual(value['volumeBytes'], size)
            # The ext4 rounding unit is one whole block group.
            self.assertEqual(value['clusterBytes'], ext4_group_bytes(path))
            self.assertEqual(value['clusterBytes'], 32768 * 4096)
            self.assertTrue(0 < value['minimumBytes'] < value['volumeBytes'])
            self.assertEqual(value['minimumBytes'] % 4096, 0)
            self.assertRegex(value['inspectionFingerprint'], '^[0-9a-f]{64}$')
            self.assertEqual(value, worker.shrink_facts('ext4', str(path), size))
            self.assertEqual(digest(path), before)
            # The wrong file system name is never a guess.
            self.refusal('unreadable', worker.shrink_facts, 'btrfs', str(path), size)
            with self.assertRaises(ValueError):
                worker.shrink_facts('ext4', str(path), size + MIB)
            with self.assertRaises(ValueError):
                worker.shrink_facts('xfs', str(path), size)
            self.assertEqual(digest(path), before)

    def test_ext4_needs_recovery_dirty(self):
        for request in ('feature needs_recovery', 'ssv state 0', 'feature orphan_present'):
            with tempfile.TemporaryDirectory() as td:
                size = 256*MIB; path = ext4_image(td, size)
                debugfs(path, request)
                before = digest(path)
                self.refusal('dirty', worker.shrink_facts, 'ext4', str(path), size)
                fingerprint = '0' * 64
                self.refusal('dirty', self.shrink, td, 'ext4', path, 128*MIB, fingerprint)
                self.assertEqual(digest(path), before)

    def test_ext4_shrink_then_postcheck(self):
        with tempfile.TemporaryDirectory() as td:
            source = Path(td)/'src'; source.mkdir()
            payload = {f'f{n}': os.urandom(2*MIB + n) for n in range(24)}
            for name, data in payload.items():
                (source/name).write_bytes(data)
            size = 512*MIB; path = ext4_image(td, size, fill=source)
            value = worker.shrink_facts('ext4', str(path), size)
            target = 200*MIB + 3*MIB
            result, log = self.shrink(td, 'ext4', path, target, value['inspectionFingerprint'])
            volume = worker.volume_bytes('ext4', target, value['clusterBytes'])
            self.assertEqual(result, {'resized': True, 'volumeBytes': volume})
            self.assertEqual(ext4_blocks(path) * 4096, volume)
            # resize2fs truncates a regular-file image to the new volume; a
            # partition keeps its length until the helper writes the table.
            self.assertEqual(path.stat().st_size, volume)
            os.truncate(path, size)
            self.assertIn('resize2fs', log)
            checked = subprocess.run(['/usr/sbin/e2fsck', '-fn', str(path)], capture_output=True, timeout=60)
            self.assertEqual(checked.returncode, 0, checked.stdout)
            for name, data in payload.items():
                self.assertEqual(dump_file(path, '/' + name), data)
            # The engine reports the result as resumable, without writing again.
            after = worker.shrink_facts('ext4', str(path), size)
            self.assertEqual(after['state'], 'resumable')
            self.assertEqual(after['volumeBytes'], volume)

    def test_ext4_resumable_after_own_resize(self):
        with tempfile.TemporaryDirectory() as td:
            size = 512*MIB; target = 256*MIB; path = ext4_image(td, size)
            subprocess.run(['/usr/sbin/e2fsck', '-f', '-p', str(path)], capture_output=True, check=True, timeout=60)
            subprocess.run(['/usr/sbin/resize2fs', str(path), f'{target // 512}s'], capture_output=True, check=True, timeout=60)
            os.truncate(path, size)  # the partition keeps its length
            before = digest(path)
            value = worker.shrink_facts('ext4', str(path), size)
            self.assertEqual(value['state'], 'resumable')
            self.assertEqual(value['volumeBytes'], target)
            self.assertEqual(value['deviceBytes'], size)
            self.assertGreaterEqual(size - value['volumeBytes'], value['clusterBytes'])
            result, log = self.shrink(td, 'ext4', path, target, value['inspectionFingerprint'])
            self.assertEqual(result, {'resized': False, 'volumeBytes': target})
            self.assertEqual(log, '')
            self.assertEqual(digest(path), before)
            # A plan for another size than the one already written is stale.
            self.refusal('changed', self.shrink, td, 'ext4', path, target - MIB, value['inspectionFingerprint'])
            self.assertEqual(digest(path), before)

    def test_ext4_partial_last_group_target_succeeds(self):
        # Regression: 1025 MiB asked 262400 blocks; resize2fs drops a short
        # last group and made 262144. Whole-group rounding asks for 262144.
        with tempfile.TemporaryDirectory() as td:
            size = 2*GIB; path = ext4_image(td, size)
            value = worker.shrink_facts('ext4', str(path), size)
            target = 1025*MIB
            volume = worker.volume_bytes('ext4', target, value['clusterBytes'])
            self.assertEqual(volume, 1024*MIB)
            result, _ = self.shrink(td, 'ext4', path, target, value['inspectionFingerprint'])
            self.assertEqual(result, {'resized': True, 'volumeBytes': volume})
            self.assertEqual(ext4_blocks(path) * 4096, volume)
            os.truncate(path, size)
            again = worker.shrink_facts('ext4', str(path), size)
            self.assertEqual((again['state'], again['volumeBytes']), ('resumable', volume))
            log = Log(td)
            try:
                self.assertEqual(worker.shrink('ext4', str(path), target, again['inspectionFingerprint'], log_fd=log.fd),
                                 {'resized': False, 'volumeBytes': volume})
            finally:
                log.close()

    def test_ext4_short_last_group_from_mkfs_is_clean_and_shrinkable(self):
        # mke2fs drops a short last group: a 10241 MiB partition holds a 10240 MiB
        # volume. That 1 MiB gap is less than one group: clean, not resumable.
        with tempfile.TemporaryDirectory() as td:
            size = 10241*MIB; path = ext4_image(td, size)
            value = worker.shrink_facts('ext4', str(path), size)
            self.assertEqual((value['state'], value['volumeBytes']), ('clean', 10240*MIB))
            self.assertLess(size - value['volumeBytes'], value['clusterBytes'])
            # The plan's own facts check agrees (clean exactly when < one group short).
            self.assertEqual(legacy.load_module('gpt_for_engine', legacy.ROOT/'linux/ro_installer_gpt.py')
                             .shrink_facts_for(value, size, 512)['state'], 'clean')
            target = 4*GIB + 7*MIB
            result, _ = self.shrink(td, 'ext4', path, target, value['inspectionFingerprint'])
            self.assertEqual(result, {'resized': True, 'volumeBytes': 4*GIB})

    def test_ext4_after_own_shrink_is_clean_and_shrinkable_again(self):
        # After our shrink the partition is T and the volume (T//group)*group:
        # the gap is under one group, so the next shrink treats it as clean.
        with tempfile.TemporaryDirectory() as td:
            size = GIB; path = ext4_image(td, size)
            value = worker.shrink_facts('ext4', str(path), size)
            target = 705*MIB
            result, _ = self.shrink(td, 'ext4', path, target, value['inspectionFingerprint'])
            self.assertEqual(result, {'resized': True, 'volumeBytes': 640*MIB})
            os.truncate(path, target)  # the helper ended the partition at T
            again = worker.shrink_facts('ext4', str(path), target)
            self.assertEqual((again['state'], again['volumeBytes']), ('clean', 640*MIB))
            result, _ = self.shrink(td, 'ext4', path, 300*MIB, again['inspectionFingerprint'])
            self.assertEqual(result, {'resized': True, 'volumeBytes': 256*MIB})
            # A half-done shrink (partition still long, volume >= one group short) is resumable.
            os.truncate(path, target)
            half = worker.shrink_facts('ext4', str(path), target)
            self.assertEqual((half['state'], half['volumeBytes']), ('resumable', 256*MIB))
            self.assertGreaterEqual(target - half['volumeBytes'], half['clusterBytes'])

    def test_ext4_state_threshold_is_one_group(self):
        group = 128*MIB
        self.assertEqual(worker._state(10241*MIB, 10240*MIB, 4096, group), 'clean')
        self.assertEqual(worker._state(705*MIB, 640*MIB, 4096, group), 'clean')
        self.assertEqual(worker._state(640*MIB + group - 4096, 640*MIB, 4096, group), 'clean')
        self.assertEqual(worker._state(640*MIB + group, 640*MIB, 4096, group), 'resumable')
        self.assertEqual(worker._state(640*MIB + 4096, 640*MIB, 4096), 'resumable')  # Btrfs: one unit
        with self.assertRaises(ValueError):
            worker._state(705*MIB, 640*MIB + 1024, 4096, group)  # not whole blocks

    def test_read_only_check_bounds_scale_with_the_file_system(self):
        self.assertEqual(worker.check_timeout(worker.TRIAL_TIMEOUT, 0), 300)
        self.assertEqual(worker.check_timeout(worker.CHECK_TIMEOUT, 0), 600)
        self.assertEqual(worker.check_timeout(worker.CHECK_TIMEOUT, 1), 660)
        self.assertEqual(worker.check_timeout(worker.CHECK_TIMEOUT, 20*GIB), 600 + 20*60)
        self.assertEqual(worker.check_timeout(worker.TRIAL_TIMEOUT, 20*GIB + 1), 300 + 21*60)
        self.assertEqual(worker.check_timeout(worker.CHECK_TIMEOUT, 400*GIB), 600 + 400*60)
        self.assertEqual(worker.check_timeout(worker.CHECK_TIMEOUT, 1024*GIB), worker.CHECK_TIMEOUT_CAP)
        self.assertEqual(worker.CHECK_TIMEOUT_CAP, 8*60*60)
        for bad in (-1, worker.MAX_BYTES + 1, 1.0, None):
            with self.assertRaises(ValueError):
                worker.check_timeout(600, bad)

    def test_checks_use_the_scaled_bounds(self):
        with tempfile.TemporaryDirectory() as td:
            size = 512*MIB; path = ext4_image(td, size)
            value = worker.shrink_facts('ext4', str(path), size)
            seen = []
            def clean(fd, timeout):
                seen.append(timeout); return 'clean', ''
            with mock.patch.object(worker, 'ext4_clean', side_effect=clean):
                result, _ = self.shrink(td, 'ext4', path, 256*MIB, value['inspectionFingerprint'])
            self.assertEqual(result['resized'], True)
            volume = value['volumeBytes']  # the volume as inspected, not the data
            self.assertEqual(seen, [worker.check_timeout(worker.TRIAL_TIMEOUT, volume),
                                    worker.check_timeout(worker.CHECK_TIMEOUT, volume)])
            os.truncate(path, size)
            again = worker.shrink_facts('ext4', str(path), size)
            seen.clear()
            with mock.patch.object(worker, 'ext4_clean', side_effect=clean):
                self.assertEqual(self.shrink(td, 'ext4', path, 256*MIB, again['inspectionFingerprint'])[0]['resized'], False)
            self.assertEqual(seen, [worker.check_timeout(worker.CHECK_TIMEOUT, again['volumeBytes'])])

    def test_ext4_trial_failure_no_write(self):
        with tempfile.TemporaryDirectory() as td:
            source = Path(td)/'src'; source.mkdir(); (source/'a').write_bytes(os.urandom(3*MIB))
            size = 512*MIB; path = ext4_image(td, size, fill=source)
            debugfs(path, 'clri /a')  # e2fsck -n finds it; the super block still says clean
            value = worker.shrink_facts('ext4', str(path), size)
            self.assertEqual(value['state'], 'clean')
            before = digest(path)
            log = Log(td)
            try:
                with mock.patch.object(worker, 'run_write', wraps=worker.run_write) as write:
                    self.refusal('trial_failed', worker.shrink, 'ext4', str(path), 256*MIB,
                                 value['inspectionFingerprint'], log_fd=log.fd)
                    write.assert_not_called()
                self.assertRegex(log.text(), r'trial: e2fsck -fn exit 4: .+; nothing written')
            finally:
                log.close()
            self.assertEqual(digest(path), before)

    def test_read_only_check_reports_timeout_and_tail(self):
        fd = os.open('/', os.O_RDONLY)
        try:
            verdict, detail = worker.read_only_check('probe', ('/bin/sh', '-c', 'sleep 5'), fd, 0.3)
            self.assertEqual((verdict, detail), ('timeout', 'probe timeout after 0.3 s'))
            verdict, detail = worker.read_only_check('probe', ('/bin/sh', '-c', 'echo bad inode >&2; exit 4'), fd, 5)
            self.assertEqual((verdict, detail), ('unclean', 'probe exit 4: bad inode'))
            self.assertEqual(worker.read_only_check('probe', ('/bin/sh', '-c', 'exit 0'), fd, 5), ('clean', ''))
        finally:
            os.close(fd)

    def test_ext4_resume_check_timeout_is_unreadable_not_dirty(self):
        with tempfile.TemporaryDirectory() as td:
            size = 512*MIB; target = 256*MIB; path = ext4_image(td, size)
            subprocess.run(['/usr/sbin/e2fsck', '-f', '-p', str(path)], capture_output=True, check=True, timeout=60)
            subprocess.run(['/usr/sbin/resize2fs', str(path), f'{target // 512}s'], capture_output=True, check=True, timeout=60)
            os.truncate(path, size)
            value = worker.shrink_facts('ext4', str(path), size)
            for verdict, reason in (('timeout', 'unreadable'), ('error', 'unreadable'), ('unclean', 'dirty')):
                log = Log(td)
                try:
                    with mock.patch.object(worker, 'ext4_clean', return_value=(verdict, f'e2fsck {verdict}')):
                        self.refusal(reason, worker.shrink, 'ext4', str(path), target,
                                     value['inspectionFingerprint'], log_fd=log.fd)
                    self.assertIn(f'resume check: e2fsck {verdict}', log.text())
                finally:
                    log.close()

    def test_ext4_fingerprint_and_target_guards(self):
        with tempfile.TemporaryDirectory() as td:
            size = 512*MIB; path = ext4_image(td, size)
            value = worker.shrink_facts('ext4', str(path), size)
            before = digest(path)
            self.refusal('changed', self.shrink, td, 'ext4', path, 256*MIB, 'f' * 64)
            # Below the measured minimum: refused before anything is written.
            with mock.patch.object(worker, 'run_write') as write:
                self.refusal('trial_failed', self.shrink, td, 'ext4', path, MIB, value['inspectionFingerprint'])
                write.assert_not_called()
            for bad in (256*MIB + 1, 0, size, size + MIB):
                with self.assertRaises(ValueError):
                    self.shrink(td, 'ext4', path, bad, value['inspectionFingerprint'])
            with self.assertRaises(ValueError):
                self.shrink(td, 'ext4', path, 256*MIB, 'not-a-fingerprint')
            self.assertEqual(digest(path), before)

    def test_ext4_fsck_preen_failure_stops_before_resize(self):
        with tempfile.TemporaryDirectory() as td:
            size = 512*MIB; path = ext4_image(td, size)
            value = worker.shrink_facts('ext4', str(path), size)
            calls = []
            def fake(argv, fd, *, log_fd):
                calls.append(argv)
                return 4
            with mock.patch.object(worker, 'run_write', side_effect=fake):
                self.refusal('trial_failed', self.shrink, td, 'ext4', path, 256*MIB, value['inspectionFingerprint'])
            self.assertEqual(len(calls), 1)
            self.assertEqual(calls[0][:3], (worker.E2FSCK, '-f', '-p'))

    def test_ext4_failed_resize_is_resize_failed(self):
        with tempfile.TemporaryDirectory() as td:
            size = 512*MIB; path = ext4_image(td, size)
            value = worker.shrink_facts('ext4', str(path), size)
            with mock.patch.object(worker, 'run_write', side_effect=[0, 1]):
                self.refusal('resize_failed', self.shrink, td, 'ext4', path, 256*MIB, value['inspectionFingerprint'])
            # A "successful" write that did not shrink fails the post-check.
            log = Log(td)
            try:
                with mock.patch.object(worker, 'run_write', side_effect=[0, 0]):
                    self.refusal('resize_failed', worker.shrink, 'ext4', str(path), 256*MIB,
                                 value['inspectionFingerprint'], log_fd=log.fd)
                self.assertIn(f'post-check: extent mismatch, volumeBytes {size} != target {256*MIB}', log.text())
            finally:
                log.close()

    def test_ext4_unreadable(self):
        with tempfile.TemporaryDirectory() as td:
            size = 256*MIB; zero = sparse(td, size, 'zero.img')
            self.refusal('unreadable', worker.shrink_facts, 'ext4', str(zero), size)
            path = ext4_image(td, size)
            with path.open('r+b') as stream:
                stream.seek(1024 + 4); stream.write(struct.pack('<I', 999999999))  # block count beyond the device
            self.refusal('unreadable', worker.shrink_facts, 'ext4', str(path), size)


class BtrfsTests(Base):
    def test_btrfs_facts_single_device(self):
        with tempfile.TemporaryDirectory() as td:
            size = GIB; path = btrfs_image(td, size); before = digest(path)
            with mock.patch.object(worker, 'btrfs_mounted_facts', return_value=200*MIB) as mounted:
                value = worker.shrink_facts('btrfs', str(path), size)
                again = worker.shrink_facts('btrfs', str(path), size)
            self.assertEqual(mounted.call_count, 2)
            self.assertEqual(set(value), FACT_KEYS)
            self.assertEqual(value, again)
            self.assertEqual(value['fileSystem'], 'btrfs')
            self.assertEqual(value['state'], 'clean')
            self.assertEqual(value['deviceBytes'], size)
            self.assertEqual(value['volumeBytes'], size)
            self.assertEqual(value['clusterBytes'], 4096)
            self.assertEqual(value['minimumBytes'], 200*MIB)
            self.assertRegex(value['inspectionFingerprint'], '^[0-9a-f]{64}$')
            self.assertEqual(digest(path), before)
            # Without the injected minimum a regular file is never mounted.
            if not ROOT:
                self.refusal('unreadable', worker.shrink_facts, 'btrfs', str(path), size)
            # A Btrfs whose device item already ended early is resumable.
            craft_btrfs_super(path, 0x70, 768*MIB)  # total_bytes
            craft_btrfs_super(path, 0xC9 + 8, 768*MIB)  # dev_item.total_bytes
            with mock.patch.object(worker, 'btrfs_mounted_facts', return_value=200*MIB):
                value = worker.shrink_facts('btrfs', str(path), size)
            self.assertEqual(value['state'], 'resumable')
            self.assertEqual(value['volumeBytes'], 768*MIB)

    def test_btrfs_multi_device_refused(self):
        with tempfile.TemporaryDirectory() as td:
            size = GIB
            first = sparse(td, size, 'a.img'); second = sparse(td, size, 'b.img')
            subprocess.run(['/usr/sbin/mkfs.btrfs', '-q', '-f', '-d', 'single', '-m', 'single', str(first), str(second)],
                           capture_output=True, check=True, timeout=60)
            before = digest(first)
            with mock.patch.object(worker, 'btrfs_mounted_facts') as mounted:
                self.refusal('multi_device', worker.shrink_facts, 'btrfs', str(first), size)
                self.refusal('multi_device', self.shrink, td, 'btrfs', first, 512*MIB, '0' * 64)
                mounted.assert_not_called()
            self.assertEqual(digest(first), before)

    def test_btrfs_log_root_dirty(self):
        with tempfile.TemporaryDirectory() as td:
            size = GIB; path = btrfs_image(td, size)
            craft_btrfs_super(path, 96, 30654464)  # log_root
            before = digest(path)
            with mock.patch.object(worker, 'btrfs_mounted_facts') as mounted:
                self.refusal('dirty', worker.shrink_facts, 'btrfs', str(path), size)
                self.refusal('dirty', self.shrink, td, 'btrfs', path, 512*MIB, '0' * 64)
                mounted.assert_not_called()
            self.assertEqual(digest(path), before)
            # A broken checksum is unreadable, never "dirty" or clean.
            with path.open('r+b') as stream:
                stream.seek(65536 + 96); stream.write(struct.pack('<Q', 0))
            self.refusal('unreadable', worker.shrink_facts, 'btrfs', str(path), size)

    def test_btrfs_trial_needs_headroom(self):
        with tempfile.TemporaryDirectory() as td:
            size = 4*GIB; path = btrfs_image(td, size); before = digest(path)
            with mock.patch.object(worker, 'btrfs_mounted_facts', return_value=2*GIB), \
                    mock.patch.object(worker, 'run_write') as write:
                value = worker.shrink_facts('btrfs', str(path), size)
                self.refusal('trial_failed', self.shrink, td, 'btrfs', path, 3*GIB - MIB, value['inspectionFingerprint'])
                write.assert_not_called()
                self.refusal('changed', self.shrink, td, 'btrfs', path, 3*GIB, 'a' * 64)
            self.assertEqual(digest(path), before)

    def test_btrfs_busy_balance_refused(self):
        with tempfile.TemporaryDirectory() as td:
            size = GIB; path = btrfs_image(td, size)
            with mock.patch.object(worker, 'btrfs_mounted_facts',
                                   side_effect=worker.LinuxFsRefusal('busy_fs')):
                self.refusal('busy_fs', worker.shrink_facts, 'btrfs', str(path), size)

    def test_btrfs_status_parsers(self):
        self.assertEqual(worker.parse_min_dev_size(b'1234567168 bytes (1.15GiB)\n'), 1234567168)
        for raw in (b'', b'12 bytes\n13 bytes\n', b'x bytes\n'):
            with self.assertRaises(ValueError):
                worker.parse_min_dev_size(raw)
        for raw in (b'Never started\n', b'Started on 6.Dec 10:00:00, finished on 6.Dec 10:05:00, 0 write errs, 0 uncorr. read errs\n',
                    b'Started on 6.Dec 10:00:00, canceled on 6.Dec 10:01:00 at 12.0%\n'):
            worker.replace_idle(raw)
        for raw in (b'12.0% done, 0 write errs, 0 uncorr. read errs\n', b'Started on 6.Dec, suspended on 6.Dec at 1.0%\n', b''):
            with self.assertRaises(worker.LinuxFsRefusal) as raised:
                worker.replace_idle(raw)
            self.assertEqual(raised.exception.reason, 'busy_fs')

    def test_device_mounts_counts_only_that_block_device(self):
        with open('/proc/self/mountinfo') as info:
            sources = [line.partition(' - ')[2].split()[1] for line in info if ' - ' in line]
        devices = [path for path in sources if path.startswith('/dev/') and os.path.exists(path)
                   and os.stat(path).st_rdev and __import__('stat').S_ISBLK(os.stat(path).st_mode)]
        if not devices:
            self.skipTest('no block-device mount visible')
        rdev = os.stat(devices[0]).st_rdev
        with tempfile.TemporaryDirectory() as td:
            info = Path(td)/'mountinfo'
            info.write_text(f'36 25 0:32 / /a rw,relatime shared:1 - btrfs {devices[0]} rw\n'
                            f'37 25 0:33 / /b rw - tmpfs tmpfs rw\n'
                            f'38 25 0:34 / /c rw - ext4 /dev/null rw\n'
                            f'39 25 0:35 / /d rw master:2 - btrfs {devices[0]} rw\n')
            self.assertEqual(worker.device_mounts(str(info), rdev), 2)
            self.assertEqual(worker.device_mounts(str(info), rdev + 1), 0)

    def test_btrfs_mounted_elsewhere_refused_without_resize(self):
        with tempfile.TemporaryDirectory() as td:
            size = 4*GIB; path = btrfs_image(td, size)
            with mock.patch.object(worker, 'btrfs_mounted_facts', return_value=GIB):
                value = worker.shrink_facts('btrfs', str(path), size)
            log = Log(td)
            try:
                with mock.patch.object(worker, 'btrfs_mounted_facts', return_value=GIB), \
                        mock.patch.object(worker, 'require_private_namespace'), \
                        mock.patch.object(worker, 'require_block'), \
                        mock.patch.object(worker, 'mount_base', return_value=td), \
                        mock.patch.object(worker, 'device_mounts', return_value=1), \
                        mock.patch.object(worker, 'run_write') as write:
                    self.refusal('trial_failed', worker.shrink, 'btrfs', str(path), 3*GIB,
                                 value['inspectionFingerprint'], log_fd=log.fd)
                    write.assert_not_called()
                self.assertIn('no resize: Device is mounted elsewhere', log.text())
            finally:
                log.close()
            # Only our own mount, and none outside, passes after mounting.
            fd = os.open(path, os.O_RDONLY)
            try:
                with mock.patch.object(worker, 'device_mounts', side_effect=[0, 1]):
                    worker.require_only_ours(fd)
                for counts in ([1, 1], [0, 2], [0, 0]):
                    with mock.patch.object(worker, 'device_mounts', side_effect=counts):
                        with self.assertRaises(ValueError):
                            worker.require_only_ours(fd)
            finally:
                os.close(fd)

    @unittest.skipUnless(ROOT and shutil.which('losetup'), 'root-only: needs a loop device and a mount')
    def test_btrfs_shrink_real(self):
        with tempfile.TemporaryDirectory() as td:
            size = 4*GIB; path = btrfs_image(td, size)
            attached = subprocess.run(['/usr/sbin/losetup', '--find', '--show', str(path)], capture_output=True,
                                      text=True, timeout=30)
            if attached.returncode != 0:
                # Root inside a container (RPM %check in CI) often has no loop devices.
                self.skipTest('no loop device available: ' + attached.stderr.strip()[:200])
            loop = attached.stdout.strip()
            try:
                def cli(*args):
                    done = subprocess.run([sys.executable, '-I', str(ENGINE), *args], capture_output=True, text=True, timeout=600)
                    self.assertEqual(done.returncode, 0, done.stderr)
                    return json.loads(done.stdout)
                value = cli('--check-dev', 'btrfs', loop)
                self.assertEqual(value['state'], 'clean')
                target = 2*GIB
                self.assertEqual(cli('--shrink', 'btrfs', loop, str(target), value['inspectionFingerprint']),
                                 {'resized': True, 'volumeBytes': target})
                resumed = cli('--check-dev', 'btrfs', loop)
                self.assertEqual((resumed['state'], resumed['volumeBytes']), ('resumable', target))
                self.assertEqual(cli('--shrink', 'btrfs', loop, str(target), resumed['inspectionFingerprint']),
                                 {'resized': False, 'volumeBytes': target})
            finally:
                subprocess.run(['/usr/sbin/losetup', '-d', loop], capture_output=True, timeout=30)
            text = subprocess.run(['/usr/sbin/btrfs', 'inspect-internal', 'dump-super', str(path)], capture_output=True,
                                  check=True, text=True, timeout=30).stdout
            self.assertIn('dev_item.total_bytes\t2147483648', text)
            checked = subprocess.run(['/usr/sbin/btrfs', 'check', '--readonly', str(path)], capture_output=True, timeout=120)
            self.assertEqual(checked.returncode, 0)


class SharedTests(Base):
    def test_rounding_values(self):
        # ext4: whole block groups (blocks per group x block size).
        self.assertEqual(worker.volume_bytes('ext4', 256*MIB, 128*MIB), 256*MIB)
        self.assertEqual(worker.volume_bytes('ext4', 1025*MIB, 128*MIB), 1024*MIB)
        self.assertEqual(worker.volume_bytes('ext4', 1025*MIB, 8*MIB), 1024*MIB)
        self.assertEqual(worker.volume_bytes('ext4', 100*MIB, 128*MIB), 0)
        for unit in (4096, 8*MIB + 512, 64*GIB):
            with self.assertRaises(ValueError):
                worker.volume_bytes('ext4', 256*MIB, unit)
        self.assertEqual(worker.volume_bytes('btrfs', 1025*MIB, 4096), 1025*MIB)
        self.assertEqual(worker.volume_bytes('btrfs', 1025*MIB, 65536), 1025*MIB)
        # Non power-of-two-aligned units still round down, never up.
        self.assertEqual(worker.volume_bytes('ntfs', 256*MIB, 4096, sector=512), 256*MIB - 4096 + 512)
        self.assertEqual(worker.volume_bytes('ntfs', 256*MIB, 4096, sector=4096), 256*MIB)
        for target in (256*MIB + 512, 0, -MIB, 1.0 * MIB):
            with self.assertRaises(ValueError):
                worker.volume_bytes('ext4', target, 128*MIB)
        for unit in (0, 3000, 131072, 256):
            with self.assertRaises(ValueError):
                worker.volume_bytes('btrfs', 256*MIB, unit)
        with self.assertRaises(ValueError):
            worker.volume_bytes('ntfs', 256*MIB, 4096)
        with self.assertRaises(ValueError):
            worker.volume_bytes('xfs', 256*MIB, 4096)

    def test_suspend_signature(self):
        with tempfile.TemporaryDirectory() as td:
            def swap(signature, page=4096, size=MIB):
                path = sparse(td, size, f'swap-{len(os.listdir(td))}.img')
                with path.open('r+b') as stream:
                    stream.seek(page - 10); stream.write(signature)
                return path
            self.assertFalse(worker.suspend_signature(str(swap(b'SWAPSPACE2'))))
            self.assertFalse(worker.suspend_signature(str(swap(b'SWAPSPACE2', page=65536))))
            self.assertFalse(worker.suspend_signature(str(sparse(td, MIB, 'zero.img'))))
            for signature in (b'S1SUSPEND\0', b'S2SUSPEND\0', b'ULSUSPEND\0', b'LINHIB0001'):
                for page in (4096, 65536):
                    path = swap(signature, page)
                    self.assertTrue(worker.suspend_signature(str(path)))
                    fd = os.open(path, os.O_RDONLY)
                    try:
                        self.assertTrue(worker.suspend_signature(fd))
                    finally:
                        os.close(fd)
            # A 4 KiB-page swap smaller than 64 KiB is still read.
            self.assertTrue(worker.suspend_signature(str(swap(b'S1SUSPEND\0', size=8192))))
            short = Path(td)/'short.img'; short.write_bytes(bytes(100))
            with self.assertRaises(ValueError):
                worker.suspend_signature(str(short))

    def test_write_runs_in_its_own_session_and_ignores_signals(self):
        with tempfile.TemporaryDirectory() as td:
            script = Path(td)/'probe.sh'; out = Path(td)/'probe.out'
            script.write_text('#!/bin/sh\n'
                              f'ps -o sid= -p $$ > {out}\n'
                              f'grep -E "^SigIgn" /proc/$$/status >> {out}\n'
                              'echo on-stdout\n')
            script.chmod(0o700)
            fd = os.open(td, os.O_RDONLY)
            log = Log(td)
            try:
                self.assertEqual(worker.run_write((str(script),), fd, log_fd=log.fd), 0)
                self.assertEqual(log.text(), 'on-stdout\n')
            finally:
                log.close(); os.close(fd)
            sid_line, ignored = out.read_text().splitlines()
            self.assertNotEqual(int(sid_line), os.getsid(0))
            mask = int(ignored.split()[1], 16)
            for number in (1, 2, 13, 15):  # HUP INT PIPE TERM
                self.assertTrue(mask & (1 << (number - 1)), number)

    def test_cli_requires_root_and_valid_arguments(self):
        done = subprocess.run([sys.executable, '-I', str(ENGINE), '--check-dev', 'ext4', '/dev/null'],
                              capture_output=True, timeout=30)
        self.assertEqual(done.returncode, 2)
        self.assertEqual(done.stdout, b'')
        with mock.patch.object(worker.os, 'geteuid', return_value=0):
            for args in (['--check-dev', 'xfs', '/dev/sda1'], ['--check-dev', 'ext4', '/tmp/x'],
                         ['--check-dev', 'ext4', '/dev/../etc/passwd'], ['--shrink', 'ext4', '/dev/sda1', '1x', '0' * 64],
                         ['--shrink', 'btrfs', '/dev/sda1', '1048576', 'X' * 64], ['--bogus']):
                with mock.patch.object(worker.sys, 'argv', ['engine', *args]), \
                        mock.patch.object(worker, 'shrink_facts') as facts, mock.patch.object(worker, 'shrink') as shrink:
                    self.assertEqual(worker.main(), 2)
                    facts.assert_not_called(); shrink.assert_not_called()


if __name__ == '__main__':
    unittest.main()
