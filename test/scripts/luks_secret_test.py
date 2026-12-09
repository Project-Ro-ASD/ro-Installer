#!/usr/bin/env python3
"""Phase 2a / F (LUKS): the passphrase channel GUI -> helper (stdin frame after 0x1e) -> session (a pipe named by
RO_INSTALLER_KEY_FD) -> cryptsetup's stdin (op keyed-command), the build gate, and that the passphrase never
reaches argv, environment values, frames, payloads, failure tails or records. Fakes only; no block device."""
import json
import os
from pathlib import Path
import pickle
import re
import subprocess
import sys
import tempfile
import unittest
from types import SimpleNamespace
from unittest import mock
import installer_helper_test as legacy
import manual_v2_admission_test as admission
from gpt_proof_v2_test import create

helper = legacy.helper
ROOT = legacy.ROOT
session = legacy.load_module('luks_session', ROOT / 'linux/ro-installer-session')
PASS = b'correct horse 7'
FRAME = b'\x1e' + PASS + b'\n'
OPS = [create(1, 600, 'vfat', '/boot/efi', flags=['esp']), create(601, 2048, 'ext4', '/boot'),
       create(2649, 40960, 'btrfs', '/', encrypt=True), create(43609, 20480, 'xfs', '/home', encrypt=True)]
PLAIN_OPS = [dict(o, encrypt=False) if 'encrypt' in o else o for o in OPS]


def install(ops=OPS):
    return admission.install_request(admission.fixture_disk(), ops, new_table=True,
                                     erased=[{'number': 0, 'kind': 'unknown'}][:0])


def validate(ops=OPS):
    return admission.validate_request(admission.fixture_disk(), ops, new_table=True)


def leaks(value, secret=PASS):
    """True when the passphrase (or its str/JSON form) occurs in value's text."""
    text = value if isinstance(value, (bytes, bytearray)) else json.dumps(value, default=repr).encode()
    return secret in text or secret.decode() in text.decode('utf-8', 'replace')


class Frame(unittest.TestCase):
    def test_without_the_separator_the_request_is_read_exactly_as_before(self):
        for raw in (b'{"a":1}\n', bytearray(b'{"a":1}'), b''):
            self.assertEqual(helper.split_secret(raw), (bytes(raw), None))

    def test_the_frame_is_split_off_and_the_buffer_zeroed(self):
        raw = bytearray(b'{"a":1}\n' + FRAME)
        request, key = helper.split_secret(raw)
        self.assertEqual(request, b'{"a":1}\n')
        self.assertEqual(bytes(key.view()), PASS)
        self.assertEqual(raw, bytearray(len(raw)))
        buffer = key._buffer
        key.clear(); key.clear()
        self.assertEqual(buffer, bytearray(len(PASS)))
        self.assertIsNone(key._buffer)
        with self.assertRaises(ValueError):
            key.view()

    def test_bad_frames_are_refused_and_zeroed(self):
        for frame in (b'\x1e' + PASS, b'\x1e1234567\n', b'\x1e' + b'a' * 513 + b'\n', b'\x1epass\xc3\xa7word1\n',
                      b'\x1epass\tword1\n', b'\x1e\n', b'\x1epassword1\n\n', b'\x1epass\nword1\n', b'\x1e\x1epassword1\n'):
            with self.subTest(frame=frame):
                raw = bytearray(b'{}\n' + frame)
                with self.assertRaises(helper.HelperError) as raised:
                    helper.split_secret(raw)
                self.assertEqual((raised.exception.code, raised.exception.message),
                                 ('INVALID_REQUEST', 'Invalid encryption passphrase frame.'))
                self.assertEqual(raw, bytearray(len(raw)))
        for size in (8, 512):
            self.assertEqual(len(helper.split_secret(bytearray(b'{}' + b'\x1e' + b'~' * size + b'\n'))[1].view()), size)

    def test_read_request_reads_into_one_buffer_and_zeroes_it(self):
        made = []

        class Tracked(bytearray):
            def __init__(self, *args):
                super().__init__(*args); made.append(self)
        read, write = os.pipe()
        os.write(write, b'{"x":1}\n' + FRAME); os.close(write)
        try:
            with mock.patch.object(helper, 'bytearray', Tracked, create=True):
                out = helper.read_request(read)
        finally:
            os.close(read)
        self.assertEqual(bytes(out), b'{"x":1}\n' + FRAME)
        self.assertEqual(len(made), 1)
        self.assertEqual(made[0], bytearray(len(made[0])))

    def test_a_secret_never_prints_or_serialises(self):
        key = helper.Secret(bytearray(PASS))
        request = helper.Request('install-manual', key=key)
        for text in (repr(key), str(key), repr(request), str(request), f'{key}'):
            self.assertFalse(leaks(text.encode()), text)
        with self.assertRaises(TypeError):
            pickle.dumps(key)
        self.assertEqual(request, helper.Request('install-manual'))  # never compared either


class Gate(unittest.TestCase):
    def test_encrypt_rows_are_refused_while_the_build_gate_is_off(self):
        self.assertIs(helper.MANUAL_V2_LUKS, False)
        for data in (validate(), install()):
            with self.subTest(operation=data['operation']):
                with self.assertRaises(helper.HelperError) as raised:
                    helper.parse_request(json.dumps(data).encode(), 2)
                self.assertEqual((raised.exception.code, raised.exception.message),
                                 ('INVALID_REQUEST', 'Encrypted partitions are not enabled in this build.'))
        for data in (validate(PLAIN_OPS), install(PLAIN_OPS)):  # encrypt:false is the old request
            request = helper.parse_request(json.dumps(data).encode(), 2)
            self.assertFalse(helper.manual_v2_encrypts(request.manual_v2))
            self.assertNotIn('encrypt', json.dumps(request.manual_v2))

    def test_the_gate_on_admits_the_request(self):
        with mock.patch.object(helper, 'MANUAL_V2_LUKS', True):
            request = helper.parse_request(json.dumps(install()).encode(), 2)
        self.assertTrue(helper.manual_v2_encrypts(request.manual_v2))

    def test_only_the_luks_spec_define_flips_exactly_the_gate_line(self):
        spec = (ROOT / 'ro-installer.spec').read_text()
        command = re.search(r"%if 0%\{\?ro_manual_v2_luks\}\n(sed -i '([^']+)' %\{buildroot\}%\{_libexecdir\}/ro-installer-helper)\n"
                            r"grep -qx 'MANUAL_V2_LUKS = True' %\{buildroot\}%\{_libexecdir\}/ro-installer-helper\n%endif", spec)
        self.assertIsNotNone(command, 'spec gate block')
        source = (ROOT / 'linux/ro-installer-helper').read_text()
        with tempfile.TemporaryDirectory() as td:
            path = Path(td) / 'helper'; path.write_text(source)
            subprocess.run(['sed', '-i', command.group(2), str(path)], check=True)
            changed = [(a, b) for a, b in zip(source.splitlines(), path.read_text().splitlines()) if a != b]
        self.assertEqual(changed, [('MANUAL_V2_LUKS = False', 'MANUAL_V2_LUKS = True')])
        self.assertIn('%{?ro_manual_v2_luks:--dart-define=RO_MANUAL_V2_LUKS=true}', spec)
        self.assertIn('%{?ro_manual_v2_luks:-DRO_MANUAL_V2_LUKS=true}', spec)
        build = (ROOT / 'scripts/01-build-rpm.sh').read_text()
        self.assertIn('--define "ro_manual_v2_luks 1"', build)
        self.assertRegex(build, r'RO_INSTALLER_ENABLE_MANUAL_V2_LUKS=1 .*RO_INSTALLER_ENABLE_MANUAL_V2=1|requires RO_INSTALLER_ENABLE_MANUAL_V2=1|ENABLE_MANUAL_V2} -ne 1')


class Main(unittest.TestCase):
    def run_main(self, raw, handle, hardened=True):
        frames = []
        record = lambda message, version, fd: frames.append(dict(message, protocolVersion=version)) or True
        with mock.patch.object(helper, 'read_request', return_value=bytearray(raw)), \
                mock.patch.object(helper, 'handle', side_effect=handle), mock.patch.object(helper, 'System', legacy.FakeSystem), \
                mock.patch.object(helper, 'emit_message', side_effect=record), mock.patch.object(helper.signal, 'signal'), \
                mock.patch.object(helper.os, 'chdir'), mock.patch.object(helper.os, 'umask'), mock.patch.dict(helper.os.environ), \
                mock.patch.object(helper, 'MANUAL_V2_LUKS', True), \
                mock.patch.object(helper, 'harden_process', return_value=hardened), \
                mock.patch.object(helper.sys, 'argv', ['ro-installer-helper', '--protocol=2']), \
                mock.patch.object(helper.sys, 'stdout', mock.Mock(fileno=lambda: 1)), \
                mock.patch.object(helper.sys, 'stdin', mock.Mock(fileno=lambda: 0)):
            previous = sys.dont_write_bytecode
            try:
                status = helper.main()
            finally:
                sys.dont_write_bytecode = previous
        return status, frames

    def test_the_install_gets_the_key_and_the_key_is_cleared_after(self):
        seen = {}

        def handle(request, system, emit):
            seen['key'] = request.key; seen['bytes'] = bytes(request.key.view())
            emit({'protocolVersion': 1, 'type': 'progress', 'stage': 1, 'progress': 0.1, 'messageKey': 'x'})
            return {'installed': True}
        status, frames = self.run_main(json.dumps(install()).encode() + b'\n' + FRAME, handle)
        self.assertEqual(status, 0)
        self.assertEqual(seen['bytes'], PASS)
        self.assertIsNone(seen['key']._buffer)
        self.assertFalse(leaks(frames))

    def test_a_failing_install_reports_nothing_of_the_key(self):
        def handle(request, system, emit):
            helper.fail('INSTALL_FAILED', 'Privileged installation failed; inspect the installed-target state before retrying.')
        data = dict(install(), includeFailureTail=True)
        status, frames = self.run_main(json.dumps(data).encode() + FRAME, handle)
        self.assertNotEqual(status, 0)
        self.assertEqual([f['type'] for f in frames], ['failure-detail', 'result'])
        self.assertFalse(leaks(frames))

    def test_the_frame_must_match_the_request(self):
        cases = [(json.dumps(install()).encode(), 'no frame'),
                 (json.dumps(install(PLAIN_OPS)).encode() + FRAME, 'nothing encrypted'),
                 (json.dumps(validate()).encode() + FRAME, 'validation needs no key')]
        for raw, name in cases:
            with self.subTest(name):
                status, frames = self.run_main(raw, mock.Mock(side_effect=AssertionError('handled')))
                self.assertEqual(frames[-1]['error'], {'code': 'INVALID_REQUEST',
                                                        'message': 'Encryption passphrase frame does not match the request.'})
                self.assertFalse(leaks(frames))

    def test_a_bad_frame_still_names_no_key(self):
        status, frames = self.run_main(json.dumps(install()).encode() + b'\x1eshort\n', mock.Mock())
        self.assertEqual(frames[-1]['error']['message'], 'Invalid encryption passphrase frame.')
        self.assertFalse(leaks(frames, b'short'))


class RunBackend(unittest.TestCase):
    def test_the_session_gets_the_key_only_through_its_pipe(self):
        with mock.patch.object(helper, 'MANUAL_V2_LUKS', True):
            request = helper.parse_request(json.dumps(install()).encode(), 2)
        key = helper.Secret(bytearray(PASS)); buffer = key._buffer
        request = helper.dataclasses.replace(request, key=key)
        captured = {}

        def popen(argv, **kwargs):
            captured.update(argv=argv, env=kwargs['env'], fds=kwargs['pass_fds'])
            fd = int(kwargs['env'][helper.KEY_FD_ENV])
            os.set_blocking(fd, False)  # an open write end would raise instead of hanging
            captured['pipe'] = os.read(fd, 4096)
            try:
                captured['eof'] = os.read(fd, 1)
            except BlockingIOError:
                captured['eof'] = None
            captured['fd'] = fd
            raise OSError('stop here')
        confirmed = helper.Device('/dev/vda', '252:0', 1 << 40, 1, '/sys/devices/x')
        with mock.patch.object(helper, 'backend_payload', return_value=b'{"payload":1}\n') as payload, \
                mock.patch.object(helper.subprocess, 'Popen', side_effect=popen):
            with self.assertRaises(helper.HelperError) as raised:
                helper.run_backend(request, confirmed, None, lambda _: None)
        self.assertEqual(raised.exception.code, 'BACKEND_ERROR')
        self.assertEqual(captured['pipe'], PASS)
        self.assertEqual(captured['eof'], b'')  # the write end was closed before the session started
        self.assertEqual(captured['fds'], (captured['fd'],))
        self.assertFalse(leaks(captured['argv']) or leaks(captured['env']))
        self.assertEqual(set(captured['env']) - set(helper.CHILD_ENV), {helper.KEY_FD_ENV, 'RO_INSTALLER_SESSION_REPORT'})
        self.assertEqual(buffer, bytearray(len(PASS)))
        self.assertIsNone(key._buffer)
        with self.assertRaises(OSError):
            os.fstat(captured['fd'])  # closed in the helper too
        payload.assert_called_once()

    def test_no_key_no_pipe(self):
        request = helper.parse_request(json.dumps(install(PLAIN_OPS)).encode(), 2)
        captured = {}

        def popen(argv, **kwargs):
            captured.update(env=kwargs['env'], fds=kwargs['pass_fds']); raise OSError('stop')
        with mock.patch.object(helper, 'backend_payload', return_value=b'{}\n'), \
                mock.patch.object(helper.subprocess, 'Popen', side_effect=popen):
            with self.assertRaises(helper.HelperError):
                helper.run_backend(request, helper.Device('/dev/vda', '252:0', 1, 1, '/x'), None, lambda _: None, lock_fd=7)
        self.assertEqual(captured['fds'], (7,))
        self.assertNotIn(helper.KEY_FD_ENV, captured['env'])


class SessionKey(unittest.TestCase):
    def pipe(self, data):
        read, write = os.pipe()
        os.write(write, data); os.close(write)
        return read

    def test_read_key_takes_the_pipe_and_closes_it(self):
        fd = self.pipe(PASS)
        self.assertEqual(session.read_key(str(fd)), bytearray(PASS))
        with self.assertRaises(OSError):
            os.fstat(fd)

    def test_bad_keys_and_descriptors_are_refused_and_closed(self):
        for data in (b'1234567', b'a' * 513, b'pass\nword1', b'p\xc3\xa7ssword1', b''):
            with self.subTest(data=data):
                fd = self.pipe(data)
                with self.assertRaises(ValueError):
                    session.read_key(str(fd))
                with self.assertRaises(OSError):
                    os.fstat(fd)
        for value in ('0', '1', '2', '-3', '3 ', 'x', '', '03', '99999'):
            with self.subTest(value=value):
                with self.assertRaises(ValueError):
                    session.read_key(value)

    def test_only_the_two_cryptsetup_shapes_are_keyed(self):
        fmt = ['luksFormat', '--type', 'luks2', '--batch-mode', '--key-file=-', '/dev/vda3']
        opn = ['open', '--type', 'luks2', '--key-file=-', '/dev/nvme0n1p3', 'ro-luks-3']
        self.assertEqual(session.keyed_node('/usr/sbin/cryptsetup', fmt), '/dev/vda3')
        self.assertEqual(session.keyed_node('/usr/sbin/cryptsetup', opn), '/dev/nvme0n1p3')
        bad = [('/usr/bin/cryptsetup', fmt), ('cryptsetup', fmt), ('/usr/sbin/cryptsetup', fmt[:-1]),
               ('/usr/sbin/cryptsetup', fmt + ['x']), ('/usr/sbin/cryptsetup', [*fmt[:4], '--key-file=/tmp/k', fmt[5]]),
               ('/usr/sbin/cryptsetup', [*fmt[:5], '/dev/../vda3']), ('/usr/sbin/cryptsetup', [*fmt[:5], 'vda3']),
               ('/usr/sbin/cryptsetup', [*opn[:5], 'luks-x']), ('/usr/sbin/cryptsetup', [*opn[:5], 'ro-luks-0']),
               ('/usr/sbin/cryptsetup', [*opn[:5], 'ro-luks-3 ']), ('/usr/sbin/cryptsetup', ['luksOpen', *opn[1:]]),
               ('/usr/sbin/cryptsetup', [*fmt[:2], 'luks1', *fmt[3:]]), ('/usr/sbin/cryptsetup', 'luksFormat')]
        for command, args in bad:
            with self.subTest(args=args):
                self.assertIsNone(session.keyed_node(command, args))

    DRIVER = r"""
import ctypes, importlib.machinery, importlib.util, json, os, sys
from types import SimpleNamespace
ctypes.CDLL(None, use_errno=True).prctl(36, 1, 0, 0, 0)
loader = importlib.machinery.SourceFileLoader('session', sys.argv[1])
module = importlib.util.module_from_spec(importlib.util.spec_from_loader(loader.name, loader))
loader.exec_module(module)
module.CRYPTSETUP = sys.argv[2]
module.partition_of = lambda node, disk: node == '/dev/vda3' and disk == '/dev/vda'
recorded = []
recorder = SimpleNamespace(current_stage=3, current_operation='x', observe=lambda *a, **k: True)
module.record_event = lambda *a, **k: recorded.append([repr(a), repr(k)])
sup = module.Supervisor.__new__(module.Supervisor)
sup.lease = os.open('/dev/null', os.O_RDONLY); sup.engine = SimpleNamespace(pid=-1); sup.recorder = recorder
sup.failures = module.FailureRecord(); sup.expected = SimpleNamespace(path='/dev/vda')
key = bytearray(sys.argv[3].encode()); sup.key = key
out = {'emitted': [], 'refused': []}
def keyed(args, extra=None):
    request = {'op': 'keyed-command', 'command': sys.argv[2], 'args': args, 'timeoutMs': 60000, **(extra or {})}
    try:
        module.Supervisor.keyed_command(sup, request, out['emitted'].append)
    except RuntimeError as error:
        out['refused'].append(str(error))
fmt = ['luksFormat', '--type', 'luks2', '--batch-mode', '--key-file=-']
keyed(fmt + ['/dev/vda3'])
keyed(['open', '--type', 'luks2', '--key-file=-', '/dev/vda3', 'ro-luks-3'])
keyed(fmt + ['/dev/vdb1'])
keyed(fmt + ['/dev/vda3'], {'stdin': 'x'})
try:
    module.Supervisor.command(sup, {'op': 'command', 'command': sys.argv[2], 'args': fmt + ['/dev/vda3'], 'stdin': 'guess',
                                    'timeoutMs': None}, out['emitted'].append)
except RuntimeError as error:
    out['refused'].append(str(error))
out['tail'] = sup.failed_tail
out['records'] = recorded
module.Supervisor.forget_key(sup)
out['zeroed'] = key == bytearray(len(key)) and sup.key is None
keyed(fmt + ['/dev/vda3'])
print(json.dumps(out))
"""

    def test_keyed_commands_get_exactly_the_key_on_stdin_and_nothing_else_sees_it(self):
        with tempfile.TemporaryDirectory() as td:
            sink = Path(td) / 'stdin'
            fake = Path(td) / 'cryptsetup'
            fake.write_text('#!/bin/sh\ncat >> %s\nprintf "|" >> %s\necho "done $1 $6"\necho "warn" >&2\nexit 1\n' % (sink, sink))
            fake.chmod(0o755)
            result = subprocess.run([sys.executable, '-I', '-c', self.DRIVER, str(ROOT / 'linux/ro-installer-session'), str(fake),
                                     PASS.decode()], capture_output=True, text=True, timeout=60)
            self.assertEqual(result.returncode, 0, result.stderr)
            out = json.loads(result.stdout.splitlines()[-1])
            self.assertEqual(sink.read_bytes(), PASS + b'|' + PASS + b'|')
        self.assertEqual(out['refused'], ['invalid keyed command', 'invalid keyed command', 'keyed command without its channel',
                                          'invalid keyed command'])
        self.assertTrue(out['zeroed'])
        self.assertEqual([e for e in out['emitted'] if 'exitCode' in e], [{'started': True, 'exitCode': 1}] * 2)
        self.assertFalse(leaks(out['emitted']) or leaks(out['tail']) or leaks(out['records']), out)
        self.assertIsNotNone(out['tail'])

    def test_keyed_and_forget_ops_need_exact_fields(self):
        sup = session.Supervisor.__new__(session.Supervisor)
        sup.key = None; sup.expected = SimpleNamespace(path='/dev/vda')
        with self.assertRaises(RuntimeError):  # no key held
            session.Supervisor.keyed_command(sup, {'op': 'keyed-command', 'command': '/usr/sbin/cryptsetup',
                                                   'args': ['luksFormat', '--type', 'luks2', '--batch-mode', '--key-file=-',
                                                            '/dev/vda3'], 'timeoutMs': None}, print)
        sup.key = bytearray(PASS); sup.expected = None
        with self.assertRaises(RuntimeError):  # no validated target yet
            session.Supervisor.keyed_command(sup, {'op': 'keyed-command', 'command': '/usr/sbin/cryptsetup',
                                                   'args': ['luksFormat', '--type', 'luks2', '--batch-mode', '--key-file=-',
                                                            '/dev/vda3'], 'timeoutMs': None}, print)

    def test_partition_of_reads_sysfs(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            (root / 'devices/vda/vda3').mkdir(parents=True); (root / 'devices/vda/vda3/partition').write_text('3\n')
            (root / 'devices/vdb/vdb1').mkdir(parents=True); (root / 'devices/vdb/vdb1/partition').write_text('1\n')
            (root / 'class').mkdir()
            for name, target in (('vda', 'devices/vda'), ('vda3', 'devices/vda/vda3'), ('vdb1', 'devices/vdb/vdb1')):
                os.symlink(root / target, root / 'class' / name)
            real = os.path.realpath

            def realpath(path):
                return real(path.replace('/sys/class/block/', str(root / 'class') + '/'))
            with mock.patch.object(session.os.path, 'realpath', side_effect=realpath):
                self.assertTrue(session.partition_of('/dev/vda3', '/dev/vda'))
                self.assertFalse(session.partition_of('/dev/vdb1', '/dev/vda'))
                self.assertFalse(session.partition_of('/dev/vda', '/dev/vda'))


class Hardening(unittest.TestCase):
    """Review 2: no core dumps, not dumpable, in a child process (it changes the calling process)."""
    DRIVER = r"""
import importlib.machinery, importlib.util, json, resource, sys
loader = importlib.machinery.SourceFileLoader('m', sys.argv[1])
module = importlib.util.module_from_spec(importlib.util.spec_from_loader(loader.name, loader))
loader.exec_module(module)
ok = module.harden_process()
dumpable = [l for l in open('/proc/self/status') if False]
import ctypes
print(json.dumps({'ok': ok, 'core': list(resource.getrlimit(resource.RLIMIT_CORE)),
                  'dumpable': ctypes.CDLL(None).prctl(3, 0, 0, 0, 0)}))
"""

    def test_helper_and_session_drop_core_dumps_and_dumpability(self):
        for path in (ROOT / 'linux/ro-installer-helper', ROOT / 'linux/ro-installer-session'):
            with self.subTest(path=path.name):
                result = subprocess.run([sys.executable, '-I', '-c', self.DRIVER, str(path)], capture_output=True,
                                        text=True, timeout=30)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(json.loads(result.stdout), {'ok': True, 'core': [0, 0], 'dumpable': 0})

    def test_a_key_needs_the_hardening(self):
        handle = mock.Mock(return_value={'installed': True})
        status, frames = Main.run_main(self, json.dumps(install()).encode() + b'\n' + FRAME, handle, hardened=False)
        self.assertEqual(frames[-1]['error']['code'], 'SYSTEM_ERROR')
        handle.assert_not_called()
        self.assertFalse(leaks(frames))
        with mock.patch.object(session, 'harden_process', return_value=False), \
                mock.patch.object(session.os, 'geteuid', return_value=0), \
                mock.patch.object(session.sys, 'argv', ['ro-installer-session', '--backend']), \
                mock.patch.dict(session.os.environ, {session.KEY_FD_ENV: '5'}), \
                mock.patch.object(session, 'read_key', side_effect=AssertionError('read')):
            self.assertEqual(session.main(), 9)


class LeftoverMappers(unittest.TestCase):
    """Review 4: the session closes this installer's mappers the engine left open, nothing else."""

    def sysfs(self, root):
        rows = {'dm-0': ('ro-luks-6', '253:0', ['vda6'], []), 'dm-1': ('ro-luks-7', '253:1', ['vda7'], []),
                'dm-2': ('luks-1234', '253:2', ['vda8'], []), 'dm-3': ('ro-luks-9', '253:3', ['vda9'], ['dm-5']),
                'dm-4': ('ro-luks-2', '253:4', ['vdb2'], []), 'dm-6': ('ro-luks-3', '253:6', ['vda3', 'vda4'], [])}
        for entry, (name, dev, slaves, holders) in rows.items():
            base = Path(root) / entry
            (base / 'dm').mkdir(parents=True)
            (base / 'dm' / 'name').write_text(name + '\n')
            (base / 'dev').write_text(dev + '\n')
            for sub, items in (('slaves', slaves), ('holders', holders)):
                (base / sub).mkdir()
                for item in items:
                    (base / sub / item).write_text('')
        (Path(root) / 'loop0').mkdir()
        info = Path(root) / 'mountinfo'
        info.write_text('36 25 253:1 / /mnt/home rw - xfs /dev/mapper/ro-luks-7 rw\n')
        return str(info)

    def test_only_unmounted_unheld_own_mappers_on_the_target_disk(self):
        with tempfile.TemporaryDirectory() as td:
            info = self.sysfs(td)
            names = session.leftover_mappers('/dev/vda', sysfs=td, mountinfo=info,
                                             part_of=lambda node, disk: node.startswith('/dev/vda'))
        self.assertEqual(names, ['ro-luks-6'])

    def test_close_uses_the_fixed_argv_and_never_raises(self):
        calls = []
        with mock.patch.object(session, 'leftover_mappers', return_value=['ro-luks-6', 'ro-luks-8']):
            session.close_leftover_mappers('/dev/vda', runner=lambda argv, **kw: calls.append(argv) or
                                           SimpleNamespace(returncode=1 if argv[-1] == 'ro-luks-8' else 0))
        self.assertEqual(calls, [['/usr/sbin/cryptsetup', 'close', 'ro-luks-6'], ['/usr/sbin/cryptsetup', 'close', 'ro-luks-8']])
        with mock.patch.object(session, 'leftover_mappers', return_value=['ro-luks-6']):
            session.close_leftover_mappers('/dev/vda', runner=mock.Mock(side_effect=subprocess.TimeoutExpired('x', 1)))

    def test_run_closes_them_after_the_engine_and_the_key_are_gone(self):
        text = (ROOT / 'linux/ro-installer-session').read_text()
        run = text[text.index('    def run(self, argv, env):'):text.index('def leftover_mappers') if False else None]
        body = run[:run.index('\ndef ')]
        self.assertLess(body.index('self.forget_key()'), body.index('close_leftover_mappers(self.expected.path)'))
        self.assertLess(body.index('kill_owned_children(reap=False)'), body.index('close_leftover_mappers('))


class UdisksRule(unittest.TestCase):
    def test_the_package_ships_the_udisks_ignore_rule(self):
        package = legacy.load_module('luks_package', ROOT / 'scripts/check-helper-package.py')
        rule = (ROOT / 'linux/90-ro-installer-luks.rules').read_bytes()
        self.assertIn(package.UDEV_RULE, rule.splitlines(keepends=True))
        self.assertEqual(package.UDEV, '/usr/lib/udev/rules.d/90-ro-installer-luks.rules')
        spec = (ROOT / 'ro-installer.spec').read_text()
        self.assertIn('%{buildroot}%{_prefix}/lib/udev/rules.d/90-ro-installer-luks.rules', spec)
        self.assertIn('%attr(0644,root,root) %{_prefix}/lib/udev/rules.d/90-ro-installer-luks.rules', spec)
        # The mapper names the rule matches are exactly the ones the session allows.
        self.assertTrue(session.KEY_MAPPER.fullmatch('ro-luks-6'))
        self.assertIn(b'"ro-luks-*"', rule)


class SessionMain(unittest.TestCase):
    def test_the_backend_session_reads_the_key_before_anything_else_and_never_passes_it_on(self):
        text = (ROOT / 'linux/ro-installer-session').read_text()
        main = text[text.index('def main():'):]
        self.assertLess(main.index('read_key(os.environ[KEY_FD_ENV])'), main.index('gate=helper_module()'))
        self.assertIn("if mode=='--backend' and KEY_FD_ENV in os.environ", main)
        self.assertNotIn('KEY_FD_ENV', text[text.index('    def run(self, argv, env):'):text.index('def main():')])

    def test_a_refused_key_stops_the_session_before_the_engine(self):
        with mock.patch.object(session.os, 'geteuid', return_value=0), \
                mock.patch.object(session.sys, 'argv', ['ro-installer-session', '--backend']), \
                mock.patch.dict(session.os.environ, {session.KEY_FD_ENV: 'nope'}), \
                mock.patch.object(session, 'helper_module', side_effect=AssertionError('started')):
            self.assertEqual(session.main(), 9)


if __name__ == '__main__':
    unittest.main()
