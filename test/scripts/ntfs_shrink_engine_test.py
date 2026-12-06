#!/usr/bin/env python3
"""NTFS shrink engine: facts, resume detection, trial, write and floors.

Real mkntfs images on new sparse regular files only; never block devices.
"""
import hashlib
import io
import json
import os
from pathlib import Path
import re
import signal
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

worker = legacy.load_module('ntfs_shrink_engine', legacy.ROOT/'linux/ro_installer_ntfs.py')
MIB = 1024**2
GIB = 1024**3
FACT_KEYS = {'deviceBytes', 'volumeBytes', 'clusterBytes', 'minimumBytes', 'state', 'inspectionFingerprint'}


def digest(path):
    with path.open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def image(directory, size, sector=512, cluster=4096, name='ntfs.img'):
    path = Path(directory)/name
    with path.open('xb') as stream:
        stream.truncate(size)
    subprocess.run(['/usr/bin/mkntfs', '-F', '-Q', '-s', str(sector), '-c', str(cluster), str(path)],
                   capture_output=True, check=True, timeout=30)
    return path


def put(directory, path, name, payload):
    source = Path(directory)/(name.strip('/').replace('/', '_') + '.src')
    source.write_bytes(payload)
    subprocess.run(['/usr/bin/ntfscp', '-f', str(path), str(source), name], capture_output=True, check=True, timeout=60)


def facts(path, size, sector=512):
    fd = os.open(path, os.O_RDONLY | os.O_CLOEXEC)
    try:
        return worker.shrink_facts(fd, size, sector)
    finally:
        os.close(fd)


def rounded(target, sector, cluster):
    return ((target - sector) // cluster) * cluster + sector


def own_resize(path, target):
    subprocess.run(['/usr/bin/ntfsresize', '-P', '--size', str(target), str(path)],
                   input=b'y\n', capture_output=True, check=True, timeout=120)


class Log:
    """A regular file that receives the child resize output."""
    def __init__(self, directory):
        self.path = Path(directory)/'resize.log'
        self.fd = os.open(self.path, os.O_CREAT | os.O_WRONLY | os.O_APPEND | os.O_CLOEXEC, 0o600)

    def text(self):
        return self.path.read_text()

    def close(self):
        os.close(self.fd)


def shrink(path, size, sector, target, fingerprint, log):
    fd = os.open(path, os.O_RDONLY | os.O_CLOEXEC)
    try:
        return worker.shrink_fd(fd, size, sector, target, fingerprint, log_fd=log.fd)
    finally:
        os.close(fd)


class FactsTests(unittest.TestCase):
    def refusal(self, reason, action, *args, **kwargs):
        with self.assertRaises(worker.NtfsRefusal) as raised:
            action(*args, **kwargs)
        self.assertEqual(raised.exception.reason, reason)

    def test_clean_facts_real_image(self):
        for sector in (512, 4096):
            with tempfile.TemporaryDirectory() as td:
                size = 256*MIB; path = image(td, size, sector); before = digest(path)
                value = facts(path, size, sector)
                self.assertEqual(set(value), FACT_KEYS)
                self.assertEqual(value['state'], 'clean')
                self.assertEqual(value['deviceBytes'], size)
                self.assertEqual(value['clusterBytes'], 4096)
                self.assertLess(size - value['volumeBytes'], 4096)
                self.assertTrue(0 < value['minimumBytes'] < value['volumeBytes'])
                self.assertRegex(value['inspectionFingerprint'], '^[0-9a-f]{64}$')
                self.assertEqual(value, facts(path, size, sector))
                self.assertEqual(digest(path), before)

    def test_resumable_after_own_resize(self):
        for sector in (512, 4096):
            with tempfile.TemporaryDirectory() as td:
                size = 512*MIB; target = 256*MIB; path = image(td, size, sector)
                own_resize(path, target)
                self.assertEqual(path.stat().st_size, size)
                before = digest(path)
                value = facts(path, size, sector)
                self.assertEqual(value['state'], 'resumable')
                self.assertEqual(value['deviceBytes'], size)
                self.assertEqual(value['volumeBytes'], rounded(target, sector, 4096))
                self.assertGreaterEqual(size - value['volumeBytes'], value['clusterBytes'])
                self.assertTrue(0 < value['minimumBytes'] <= value['volumeBytes'])
                self.assertEqual(digest(path), before)
                # Resume: no write, same volume reported.
                log = Log(td)
                try:
                    result = shrink(path, size, sector, target, value['inspectionFingerprint'], log)
                finally:
                    log.close()
                self.assertEqual(result, {'resized': False, 'volumeBytes': value['volumeBytes']})
                self.assertEqual(log.text(), '')
                self.assertEqual(digest(path), before)

    def test_resumable_requires_the_original_backup_and_resized_geometry(self):
        with tempfile.TemporaryDirectory() as td:
            size = 512*MIB; target = 256*MIB; path = image(td, size)
            own_resize(path, target)
            with path.open('r+b') as stream:
                stream.seek(size - 512); stream.write(bytes(512))
            before = digest(path)
            self.refusal('unreadable', facts, path, size)
            self.assertEqual(digest(path), before)
        with tempfile.TemporaryDirectory() as td:
            size = 512*MIB; target = 256*MIB; path = image(td, size)
            own_resize(path, target)
            with path.open('r+b') as stream:
                stream.seek(target - 512); stream.write(bytes(512))
            self.refusal('unreadable', facts, path, size)

    def test_dirty_full_size_refused(self):
        with tempfile.TemporaryDirectory() as td:
            size = 256*MIB; path = image(td, size)
            subprocess.run(['/usr/bin/ntfsfix', str(path)], capture_output=True, check=True, timeout=20)
            before = digest(path)
            self.refusal('dirty', facts, path, size)
            self.assertEqual(digest(path), before)

    def test_hibernated_refused(self):
        for header in (b'HIBR' + bytes(4092), b'hibr' + bytes(4092), b'wake' + bytes(4092)):
            with tempfile.TemporaryDirectory() as td:
                size = 256*MIB; path = image(td, size)
                put(td, path, '/hiberfil.sys', header)
                before = digest(path)
                self.refusal('hibernated', facts, path, size)
                self.assertEqual(digest(path), before)

    def test_hibernated_wins_over_dirty_flag(self):
        with tempfile.TemporaryDirectory() as td:
            size = 256*MIB; path = image(td, size)
            subprocess.run(['/usr/bin/ntfsfix', str(path)], capture_output=True, check=True, timeout=20)
            self.refusal('dirty', facts, path, size)
            put(td, path, '/hiberfil.sys', b'HIBR' + bytes(4092))
            self.refusal('hibernated', facts, path, size)

    def test_unreadable_for_corrupt_or_foreign_bytes(self):
        with tempfile.TemporaryDirectory() as td:
            size = 256*MIB; path = image(td, size)
            with path.open('r+b') as stream:
                boot = stream.read(512); offset = int.from_bytes(boot[48:56], 'little')*boot[13]*512
                stream.seek(offset); stream.write(bytes(4096))
            self.refusal('unreadable', facts, path, size)
            other = Path(td)/'zero.img'
            with other.open('xb') as stream:
                stream.truncate(size)
            self.refusal('unreadable', facts, other, size)

    def test_writable_descriptor_is_not_a_refusal_and_runs_no_tool(self):
        with tempfile.TemporaryDirectory() as td:
            size = 256*MIB; path = image(td, size); fd = os.open(path, os.O_RDWR)
            try:
                with mock.patch.object(worker, 'run_tool') as tool:
                    with self.assertRaises(ValueError) as raised:
                        worker.shrink_facts(fd, size, 512)
                    self.assertNotIsInstance(raised.exception, worker.NtfsRefusal)
                    tool.assert_not_called()
            finally:
                os.close(fd)

    def test_fingerprint_changes_with_volume_size(self):
        with tempfile.TemporaryDirectory() as td:
            size = 512*MIB; path = image(td, size)
            clean = facts(path, size)
            own_resize(path, 256*MIB)
            resumed = facts(path, size)
            self.assertEqual(clean['deviceBytes'], resumed['deviceBytes'])
            self.assertNotEqual(clean['volumeBytes'], resumed['volumeBytes'])
            self.assertNotEqual(clean['inspectionFingerprint'], resumed['inspectionFingerprint'])
        # The digest binds deviceBytes and volumeBytes as separate fields.
        base = {'deviceBytes': 10*GIB, 'volumeBytes': 5*GIB + 512, 'clusterBytes': 4096,
                'minimumBytes': GIB, 'state': 'resumable'}
        one = worker.facts_fingerprint(b'boot', b'meta', base)
        for key, value in (('deviceBytes', 10*GIB + MIB), ('volumeBytes', 5*GIB + 4096 + 512),
                           ('state', 'clean'), ('minimumBytes', GIB + 512)):
            self.assertNotEqual(one, worker.facts_fingerprint(b'boot', b'meta', {**base, key: value}))
        self.assertNotEqual(one, worker.facts_fingerprint(b'boot2', b'meta', base))
        self.assertNotEqual(one, worker.facts_fingerprint(b'boot', b'meta2', base))

    def test_parse_minimum_smaller_volume_only_when_allowed(self):
        size = 512*MIB; volume = rounded(256*MIB, 512, 4096)
        raw = (f'Current volume size: {volume} bytes (269 MB)\nCurrent device size: {size} bytes (537 MB)\n'
               f'Cluster size: 4096 bytes\nYou might resize at 1810432 bytes or 2 MB (freeing 267 MB).\n').encode()
        with self.assertRaises(ValueError):
            worker.parse_minimum(raw, size, 512, 4096)
        self.assertEqual(worker.parse_minimum(raw, size, 512, 4096, allow_smaller_volume=True)['volumeBytes'], volume)
        full = raw.replace(str(volume).encode(), str(size - 3584).encode())
        self.assertEqual(worker.parse_minimum(full, size, 512, 4096)['volumeBytes'], size - 3584)
        with self.assertRaises(ValueError):  # the resumable path requires a smaller volume
            worker.parse_minimum(full, size, 512, 4096, allow_smaller_volume=True)


class TrialTests(unittest.TestCase):
    def test_trial_real_image_and_target_test_validation(self):
        for sector in (512, 4096):
            with tempfile.TemporaryDirectory() as td:
                size = 256*MIB; target = 128*MIB; path = image(td, size, sector); before = digest(path)
                fd = os.open(path, os.O_RDONLY | os.O_CLOEXEC)
                try:
                    value = worker.shrink_facts(fd, size, sector)
                    raw = worker.run_tool('trial', fd, target_bytes=target)
                finally:
                    os.close(fd)
                self.assertEqual(digest(path), before)
                worker.validate_resize_target_test(raw, value, target, sector)
                new = rounded(target, sector, 4096)
                for bad in [raw + raw, raw + b'\0', raw.replace(b'Cluster size       : 4096', b'Cluster size       : 8192'),
                            raw.replace(f'{new} bytes'.encode(), f'{new + 4096} bytes'.encode()),
                            raw.replace(f'{size} bytes'.encode(), f'{size - 512} bytes'.encode()),
                            raw.replace(b'The read-only test run ended successfully.', b'')]:
                    with self.assertRaises(ValueError):
                        worker.validate_resize_target_test(bad, value, target, sector)
                for wrong in (target + MIB, target - MIB):
                    with self.assertRaises(ValueError):
                        worker.validate_resize_target_test(raw, value, wrong, sector)
                with self.assertRaises(ValueError):
                    worker.validate_resize_target_test(raw, {**value, 'volumeBytes': value['volumeBytes'] - 4096}, target, sector)

    def test_trial_argv_has_no_force_and_invalid_targets_never_spawn(self):
        with tempfile.TemporaryFile() as source:
            for target in (True, 0, MIB + 1, 'x', 9*1024**4, float(MIB)):
                proxy = SimpleNamespace(Popen=mock.Mock(), DEVNULL=subprocess.DEVNULL, PIPE=subprocess.PIPE)
                with mock.patch.object(worker, 'subprocess', proxy):
                    with self.assertRaises(ValueError):
                        worker.run_tool('trial', source.fileno(), target_bytes=target)
                proxy.Popen.assert_not_called()
            calls = []; real = subprocess.Popen
            def spawn(argv, **kwargs):
                calls.append(argv)
                return real([sys.executable, '-I', '-c', 'print("ok")'], **kwargs)
            proxy = SimpleNamespace(Popen=spawn, DEVNULL=subprocess.DEVNULL, PIPE=subprocess.PIPE)
            # A trial may take longer than the 90 s inspection bound but not 300 s.
            ticks = iter([0]); clock = SimpleNamespace(monotonic=lambda: next(ticks, 200))
            with mock.patch.object(worker, 'subprocess', proxy), mock.patch.object(worker, 'time', clock):
                self.assertEqual(worker.run_tool('trial', source.fileno(), target_bytes=64*MIB), b'ok\n')
            self.assertEqual(calls, [('/usr/bin/ntfsresize', '--no-action', '-P', '--size', str(64*MIB),
                                      f'/proc/self/fd/{source.fileno()}')])
            self.assertNotIn('--force', calls[0])
            ticks = iter([0]); clock = SimpleNamespace(monotonic=lambda: next(ticks, 301))
            proxy = SimpleNamespace(Popen=lambda argv, **kw: real([sys.executable, '-I', '-c', 'import time;time.sleep(30)'], **kw),
                                    DEVNULL=subprocess.DEVNULL, PIPE=subprocess.PIPE)
            with mock.patch.object(worker, 'subprocess', proxy), mock.patch.object(worker, 'time', clock):
                with self.assertRaises(ValueError):
                    worker.run_tool('trial', source.fileno(), target_bytes=64*MIB)


class ShrinkTests(unittest.TestCase):
    refusal = FactsTests.refusal

    def test_shrink_then_postcheck_real_image(self):
        with tempfile.TemporaryDirectory() as td:
            size = 1536*MIB; target = size - GIB; path = image(td, size)
            payload = os.urandom(96*MIB); put(td, path, '/data.bin', payload)
            put(td, path, '/small.txt', b'keep me\n')
            fd = os.open(path, os.O_RDONLY)
            try:
                boot = os.pread(fd, 512, 0)
            finally:
                os.close(fd)
            # Relocation case: the MFT mirror sits beyond the new end.
            self.assertGreaterEqual(struct.unpack_from('<Q', boot, 56)[0]*4096, target)
            value = facts(path, size)
            log = Log(td)
            try:
                result = shrink(path, size, 512, target, value['inspectionFingerprint'], log)
            finally:
                log.close()
            self.assertEqual(result, {'resized': True, 'volumeBytes': rounded(target, 512, 4096)})
            self.assertEqual(path.stat().st_size, size)
            text = log.text()
            self.assertIn('Relocating needed data', text)
            self.assertRegex(text, r'Needed relocations : [1-9][0-9]*')
            self.assertIn('Successfully resized NTFS', text)
            self.assertNotIn('--force', text)
            after = facts(path, size)
            self.assertEqual(after['state'], 'resumable')
            self.assertEqual(after['volumeBytes'], result['volumeBytes'])
            for name, expected in (('/data.bin', payload), ('/small.txt', b'keep me\n')):
                read = subprocess.run(['/usr/bin/ntfscat', '-f', str(path), name], capture_output=True, check=True, timeout=60)
                self.assertEqual(read.stdout, expected)
            # The shrunk file system alone (partition truncated) is consistent.
            with path.open('r+b') as stream:
                stream.truncate(target)
            subprocess.run(['/usr/bin/ntfsfix', '-n', str(path)], capture_output=True, check=True, timeout=60)

    def test_shrink_changed_fingerprint_no_write(self):
        with tempfile.TemporaryDirectory() as td:
            size = 256*MIB; path = image(td, size); before = digest(path)
            log = Log(td)
            try:
                with mock.patch.object(worker, 'run_resize') as write:
                    self.refusal('changed', shrink, path, size, 512, 128*MIB, 'f'*64, log)
                    write.assert_not_called()
                self.refusal('changed', shrink, path, size, 512, 128*MIB, 'f'*64, log)
            finally:
                log.close()
            self.assertEqual(digest(path), before)
            self.assertEqual(log.text(), '')

    def test_trial_failure_no_write(self):
        with tempfile.TemporaryDirectory() as td:
            size = 256*MIB; path = image(td, size)
            put(td, path, '/data.bin', os.urandom(48*MIB))
            value = facts(path, size); before = digest(path)
            self.assertGreater(value['minimumBytes'], 16*MIB)
            log = Log(td)
            try:
                with mock.patch.object(worker, 'run_resize', wraps=worker.run_resize) as write:
                    self.refusal('trial_failed', shrink, path, size, 512, 16*MIB, value['inspectionFingerprint'], log)
                    write.assert_not_called()
                # A trial whose report does not match the facts also refuses.
                with mock.patch.object(worker, 'run_tool', wraps=worker.run_tool) as tool, \
                     mock.patch.object(worker, 'validate_resize_target_test', side_effect=ValueError('mismatch')), \
                     mock.patch.object(worker, 'run_resize') as write:
                    self.refusal('trial_failed', shrink, path, size, 512, 128*MIB, value['inspectionFingerprint'], log)
                    write.assert_not_called()
                    self.assertIn('trial', [call.args[0] for call in tool.call_args_list])
            finally:
                log.close()
            self.assertEqual(digest(path), before)

    def test_failed_write_or_postcheck_is_resize_failed(self):
        with tempfile.TemporaryDirectory() as td:
            size = 256*MIB; path = image(td, size); value = facts(path, size)
            log = Log(td)
            try:
                with mock.patch.object(worker, 'run_resize', return_value=1):
                    self.refusal('resize_failed', shrink, path, size, 512, 128*MIB, value['inspectionFingerprint'], log)
                with mock.patch.object(worker, 'run_resize', return_value=0):
                    # Nothing was resized, so the post-check cannot pass.
                    self.refusal('resize_failed', shrink, path, size, 512, 128*MIB, value['inspectionFingerprint'], log)
            finally:
                log.close()

    def test_invalid_targets_are_errors_not_refusals(self):
        with tempfile.TemporaryDirectory() as td:
            size = 256*MIB; path = image(td, size); value = facts(path, size); before = digest(path)
            log = Log(td)
            try:
                for target in (True, 128*MIB + 1, size, size + MIB, 0, '134217728', float(128*MIB)):
                    with mock.patch.object(worker, 'run_tool') as tool:
                        with self.assertRaises(ValueError) as raised:
                            shrink(path, size, 512, target, value['inspectionFingerprint'], log)
                        self.assertNotIsInstance(raised.exception, worker.NtfsRefusal)
                        tool.assert_not_called()
                for fingerprint in ('F'*64, 'f'*63, None, b'f'*64):
                    with self.assertRaises(ValueError):
                        shrink(path, size, 512, 128*MIB, fingerprint, log)
            finally:
                log.close()
            self.assertEqual(digest(path), before)

    def test_cluster_64k_4kn_target_rounding(self):
        with tempfile.TemporaryDirectory() as td:
            size = GIB; sector = 4096; cluster = 65536; target = 512*MIB
            path = image(td, size, sector, cluster)
            value = facts(path, size, sector)
            self.assertEqual(value['clusterBytes'], cluster)
            log = Log(td)
            try:
                result = shrink(path, size, sector, target, value['inspectionFingerprint'], log)
                volume = rounded(target, sector, cluster)
                self.assertEqual(volume, target - cluster + sector)
                self.assertEqual(result, {'resized': True, 'volumeBytes': volume})
                resumed = facts(path, size, sector)
                self.assertEqual((resumed['state'], resumed['volumeBytes']), ('resumable', volume))
                before = digest(path)
                # Resume accepts only the target whose rounding gives this volume.
                for wrong in (target + MIB, target - MIB):
                    self.refusal('changed', shrink, path, size, sector, wrong, resumed['inspectionFingerprint'], log)
                self.assertEqual(shrink(path, size, sector, target, resumed['inspectionFingerprint'], log),
                                 {'resized': False, 'volumeBytes': volume})
                self.assertEqual(digest(path), before)
            finally:
                log.close()

    def test_write_child_is_detached_unkillable_by_session_signals_and_gets_yes(self):
        with tempfile.TemporaryDirectory() as td:
            script = Path(td)/'fake-ntfsresize'
            script.write_text(
                '#!' + sys.executable + ' -I\n'
                'import json,os,signal,sys\n'
                'answer=sys.stdin.readline()\n'
                'names=("SIGPIPE","SIGHUP","SIGINT","SIGTERM")\n'
                'print(json.dumps({"argv":sys.argv[1:],"answer":answer,"env":dict(os.environ),'
                '"session":os.getsid(0)==os.getpid(),'
                '"ignored":[signal.getsignal(getattr(signal,n))==signal.SIG_IGN for n in names]}),flush=True)\n')
            script.chmod(0o700)
            source = Path(td)/'source'; source.write_bytes(b'x')
            log = Log(td); fd = os.open(source, os.O_RDONLY)
            try:
                with mock.patch.object(worker, 'NTFSRESIZE', str(script)):
                    self.assertEqual(worker.run_resize(fd, 64*MIB, log_fd=log.fd), 0)
            finally:
                os.close(fd); log.close()
            report = json.loads(log.text())
            self.assertEqual(report['argv'], ['-P', '--size', str(64*MIB), f'/proc/self/fd/{fd}'])
            self.assertEqual(report['answer'], 'y\n')
            self.assertEqual(set(report['env']) - {'LC_CTYPE'}, {'PATH', 'LC_ALL'})
            self.assertTrue(report['session'])
            self.assertEqual(report['ignored'], [True]*4)
        with mock.patch.object(worker, 'subprocess') as proxy:
            with self.assertRaises(ValueError):
                worker.run_resize(3, MIB + 1)
            proxy.Popen.assert_not_called()

    def test_shrink_entry_refuses_regular_files(self):
        with tempfile.TemporaryDirectory() as td:
            size = 256*MIB; path = image(td, size); before = digest(path)
            with mock.patch.object(worker, 'shrink_fd') as core:
                with self.assertRaises(ValueError):
                    worker.shrink(str(path), 128*MIB, 'f'*64)
                core.assert_not_called()
            self.assertEqual(digest(path), before)


class FloorTests(unittest.TestCase):
    def test_keep_floor_and_default_values(self):
        self.assertEqual(worker.keep_floor(11520200704, True), 32995540992)
        self.assertEqual(worker.keep_floor(11520200704, False), 12594446336)
        self.assertEqual(worker.keep_floor(10*GIB, True), 30*GIB)
        self.assertEqual(worker.keep_floor(10*GIB, False), 11*GIB)
        for value in (32995540992, 12594446336):
            self.assertEqual(value % MIB, 0)
        ro_min = 42*GIB; ro_max = 200*GIB
        # Half of the free space, rounded down to 1 MiB.
        self.assertEqual(worker.ro_default(400*GIB, 100*GIB + 3, ro_min, ro_max), 150*GIB - MIB)
        self.assertEqual(worker.ro_default(400*GIB, 100*GIB, ro_min, ro_max), 150*GIB)
        self.assertEqual(worker.ro_default(400*GIB, 380*GIB, ro_min, ro_max), ro_min)
        self.assertEqual(worker.ro_default(1000*GIB, 0, ro_min, ro_max), ro_max)
        self.assertEqual(worker.ro_default(100*GIB, 0, ro_min, ro_min), ro_min)
        for args in ((100*GIB, 0, ro_max, ro_min), (100*GIB, 101*GIB, ro_min, ro_max), (True, 0, ro_min, ro_max),
                     (100*GIB, -1, ro_min, ro_max), (100*GIB, 0, ro_min + 1, ro_max)):
            with self.assertRaises(ValueError):
                worker.ro_default(*args)
        for args in ((-1, True), (True, True), (GIB, 'yes'), (0, False)):
            with self.assertRaises(ValueError):
                worker.keep_floor(*args)


class CliTests(unittest.TestCase):
    def run_main(self, args, uid=0, **patches):
        proxy = SimpleNamespace(**{name: getattr(os, name) for name in dir(os)}); proxy.geteuid = lambda: uid
        out, err = io.StringIO(), io.StringIO()
        with mock.patch.object(worker, 'os', proxy), mock.patch.object(worker.sys, 'argv', ['worker', *args]), \
             redirect_stdout(out), redirect_stderr(err):
            if patches:
                with mock.patch.multiple(worker, **patches):
                    code = worker.main()
            else:
                code = worker.main()
        return code, out.getvalue(), err.getvalue()

    def test_shrink_cli_guards_are_silent(self):
        fp = 'a'*64
        for uid, args in [(1000, ['--shrink', '/dev/sda3', str(128*MIB), fp]),
                          (0, ['--shrink', '/dev/sda3', '0x10', fp]),
                          (0, ['--shrink', '/dev/sda3', str(128*MIB), 'A'*64]),
                          (0, ['--shrink', '/dev/sda3', str(128*MIB)]),
                          (0, ['--shrink', '/dev/sda3', '+1', fp]),
                          (0, ['--shrink', 'sda3', str(128*MIB), fp])]:
            shrink = mock.Mock()
            self.assertEqual(self.run_main(args, uid, shrink=shrink), (2, '', ''))
            shrink.assert_not_called()
        with tempfile.TemporaryDirectory() as td:
            path = Path(td)/'file'; path.write_bytes(b'x')
            self.assertEqual(self.run_main(['--shrink', str(path), str(128*MIB), fp]), (2, '', ''))

    def test_shrink_cli_prints_one_line_for_result_and_refusal(self):
        fp = 'a'*64
        result = {'resized': True, 'volumeBytes': 128*MIB - 3584}
        code, out, err = self.run_main(['--shrink', '/dev/sda3', str(128*MIB), fp], shrink=mock.Mock(return_value=result))
        self.assertEqual((code, err), (0, '')); self.assertEqual(json.loads(out), result); self.assertEqual(out.count('\n'), 1)
        for reason in ('changed', 'trial_failed', 'resize_failed', 'hibernated'):
            code, out, _ = self.run_main(['--shrink', '/dev/sda3', str(128*MIB), fp],
                                         shrink=mock.Mock(side_effect=worker.NtfsRefusal(reason)))
            self.assertEqual((code, json.loads(out)), (0, {'refusal': reason}))
        self.assertEqual(self.run_main(['--shrink', '/dev/sda3', str(128*MIB), fp],
                                       shrink=mock.Mock(side_effect=OSError('SECRET'))), (2, '', ''))

    def test_shrink_cli_sets_no_alarm_and_no_cpu_limit(self):
        script = """
import importlib.util,os,resource,signal,sys
spec=importlib.util.spec_from_file_location('worker',sys.argv[1])
w=importlib.util.module_from_spec(spec);spec.loader.exec_module(w)
before=resource.getrlimit(resource.RLIMIT_CPU),resource.getrlimit(resource.RLIMIT_AS)
def fake(device,target,fingerprint):
    assert signal.alarm(0)==0
    assert (resource.getrlimit(resource.RLIMIT_CPU),resource.getrlimit(resource.RLIMIT_AS))==before
    assert resource.getrlimit(resource.RLIMIT_CORE)==(0,0)
    return {'resized':True,'volumeBytes':1}
w.shrink=fake;w.os.geteuid=lambda:0
sys.argv=['worker','--shrink','/dev/sda3','134217728','a'*64]
raise SystemExit(w.main())
"""
        result = subprocess.run([sys.executable, '-I', '-c', script, str(legacy.ROOT/'linux/ro_installer_ntfs.py')],
                                capture_output=True, timeout=20)
        self.assertEqual((result.returncode, result.stderr), (0, b''))
        self.assertEqual(json.loads(result.stdout), {'resized': True, 'volumeBytes': 1})

    def test_check_fd_prints_facts_or_refusal(self):
        script = """
import importlib.util,os,stat,sys
from types import SimpleNamespace
module,fd,size=sys.argv[1],int(sys.argv[2]),int(sys.argv[3])
spec=importlib.util.spec_from_file_location('worker',module)
w=importlib.util.module_from_spec(spec);spec.loader.exec_module(w)
proxy=SimpleNamespace(**vars(os));proxy.geteuid=lambda:0
proxy.fstat=lambda n:SimpleNamespace(st_mode=stat.S_IFBLK) if n==fd else os.fstat(n)
w.os=proxy;sys.argv=['worker','--check-fd',str(fd),str(size),'512']
raise SystemExit(w.main())
"""
        with tempfile.TemporaryDirectory() as td:
            size = 256*MIB; path = image(td, size)
            for case in ('clean', 'dirty'):
                if case == 'dirty':
                    subprocess.run(['/usr/bin/ntfsfix', str(path)], capture_output=True, check=True, timeout=20)
                before = digest(path); fd = os.open(path, os.O_RDONLY)
                try:
                    result = subprocess.run([sys.executable, '-I', '-c', script, str(legacy.ROOT/'linux/ro_installer_ntfs.py'),
                                             str(fd), str(size)], pass_fds=(fd,), capture_output=True, timeout=30)
                finally:
                    os.close(fd)
                self.assertEqual((result.returncode, result.stderr), (0, b''))
                value = json.loads(result.stdout)
                if case == 'clean':
                    self.assertEqual(set(value), FACT_KEYS); self.assertEqual(value['state'], 'clean')
                else:
                    self.assertEqual(value, {'refusal': 'dirty'})
                self.assertEqual(digest(path), before)


if __name__ == '__main__':
    unittest.main(verbosity=2)
