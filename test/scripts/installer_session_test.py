"""Session supervisor boundaries. No real /mnt or physical disk operations."""
import contextlib
import importlib.machinery
import importlib.util
import os
import json
import socket
import threading
import time
from types import SimpleNamespace
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

ROOT=Path(__file__).resolve().parents[2]
loader=importlib.machinery.SourceFileLoader('session',str(ROOT/'linux/ro-installer-session'))
spec=importlib.util.spec_from_loader(loader.name,loader)
session=importlib.util.module_from_spec(spec)
loader.exec_module(session)

class NamespaceTests(unittest.TestCase):
    def setUp(self):
        previous=os.umask(0o077)
        os.umask(previous)
        self.addCleanup(os.umask,previous)
        original_flag=sys.dont_write_bytecode
        self.addCleanup(setattr,sys,"dont_write_bytecode",original_flag)

    def test_unshare_failure_has_no_fallback_or_mount(self):
        with mock.patch.object(session.os,'unshare',side_effect=PermissionError), mock.patch.object(session.ctypes,'CDLL') as libc:
            with self.assertRaises(PermissionError):session.private_namespace()
            libc.assert_not_called()

    def test_private_propagation_failure_prevents_verification_and_engine(self):
        libc=mock.Mock();libc.mount.return_value=-1
        with mock.patch.object(session.os,'unshare'), mock.patch.object(session.ctypes,'CDLL',return_value=libc), mock.patch.object(session,'verify_private') as verify:
            with self.assertRaises(OSError):session.private_namespace()
            verify.assert_not_called()

    def test_same_namespace_is_rejected(self):
        libc=mock.Mock();libc.mount.return_value=0
        with mock.patch.object(session.os,'unshare'),mock.patch.object(session.os,'readlink',return_value='mnt:[1]'),mock.patch.object(session.ctypes,'CDLL',return_value=libc):
            with self.assertRaises(RuntimeError):session.private_namespace()

    def test_shared_or_slave_propagation_is_rejected(self):
        for flags in ['shared:1','master:2','propagate_from:4']:
            with self.subTest(flags=flags),mock.patch.object(session.os,'readlink',return_value='mnt:[2]'),mock.patch.object(session.Path,'read_text',return_value=f'1 0 8:1 / / rw {flags} - ext4 /dev/fixture rw\n'):
                with self.assertRaises(RuntimeError):session.verify_private('mnt:[2]')

    def test_missing_inventory_or_namespace_change_is_rejected(self):
        with mock.patch.object(session.os,'readlink',return_value='mnt:[2]'),mock.patch.object(session.Path,'read_text',return_value=''):
            with self.assertRaises(RuntimeError):session.verify_private('mnt:[2]')
        with mock.patch.object(session.os,'readlink',return_value='mnt:[3]'):
            with self.assertRaises(RuntimeError):session.verify_private('mnt:[2]')

    def test_private_setup_uses_recursive_private_and_subreaper(self):
        libc=mock.Mock();libc.mount.return_value=libc.prctl.return_value=0
        with mock.patch.object(session.os,'unshare') as unshare,mock.patch.object(session.os,'readlink',side_effect=['mnt:[1]','mnt:[2]']),mock.patch.object(session.ctypes,'CDLL',return_value=libc),mock.patch.object(session,'verify_private') as verify:
            self.assertEqual(session.private_namespace(),('mnt:[1]','mnt:[2]'))
            unshare.assert_called_once_with(os.CLONE_NEWNS)
            libc.mount.assert_called_once_with(None,b'/',None,16384|262144,None)
            verify.assert_called_once_with('mnt:[2]')

    def test_gui_protocol_remains_fixed_and_auto_uses_same_lock(self):
        gate=mock.MagicMock();gate.InstallerLock.return_value.__enter__.return_value.fd=41
        with session.session_lock(gate,'--auto') as fd:self.assertEqual(fd,41)
        gate.InstallerLock.assert_called_once_with()
        self.assertIn('with session_lock(gate,mode)',(ROOT/'linux/ro-installer-session').read_text())
        self.assertIn('pass_fds=(self.lease,)',(ROOT/'linux/ro-installer-session').read_text())

    def test_mount_target_rejects_symlink_component_before_command(self):
        with mock.patch.object(session.Path,'lstat',return_value=SimpleNamespace(st_mode=0o40755)):
            session.verify_mount_target('/mnt/boot/efi')
        with mock.patch.object(session.Path,'lstat',side_effect=[SimpleNamespace(st_mode=0o40755),SimpleNamespace(st_mode=0o120777)]):
            with self.assertRaises(RuntimeError):session.verify_mount_target('/mnt/dev')
        for target in ['/outside','/mnt/../etc','/mnt//dev','/mnt/dev/']:
            with self.assertRaises(RuntimeError):session.verify_mount_target(target)

    def test_namespace_initialization_failure_never_starts_engine(self):
        gate=mock.MagicMock()
        with mock.patch.object(session.os,'geteuid',return_value=0),mock.patch.object(session.os,'setsid'),mock.patch.object(session,'records_module',side_effect=RuntimeError('store fixture unavailable')),mock.patch.object(session.sys,'argv',['session','--auto']),mock.patch.dict(session.os.environ,{'RO_INSTALLER_AUTO_PROFILE':'fixture'},clear=True),mock.patch.object(session,'helper_module',return_value=gate),mock.patch.object(session,'private_namespace',side_effect=PermissionError),mock.patch.object(session,'Supervisor') as supervisor,mock.patch.object(session,'power_inhibitor') as inhibitor:
            self.assertEqual(session.main(),9)
            supervisor.assert_not_called()
            inhibitor.assert_not_called()

    def test_root_auto_preserves_profile_options_without_gui_environment_override(self):
        gate=mock.MagicMock()
        with tempfile.TemporaryDirectory() as td:
            gate.LOCK_DIRECTORY=td
            with mock.patch.object(session.os,'geteuid',return_value=0),mock.patch.object(session.os,'setsid'),mock.patch.object(session,'records_module',side_effect=RuntimeError('store fixture unavailable')),mock.patch.object(session.sys,'argv',['session','--auto']),mock.patch.dict(session.os.environ,{'RO_INSTALLER_AUTO_PROFILE':'fixture','RO_INSTALLER_VM_TEST_MODE':'1','LD_PRELOAD':'untrusted','PYTHONPATH':'untrusted','PATH':'untrusted'},clear=True),mock.patch.object(session,'helper_module',return_value=gate),mock.patch.object(session,'private_namespace',return_value=('before','after')),mock.patch.object(session,'power_inhibitor',return_value=contextlib.nullcontext()),mock.patch.object(session,'Supervisor') as supervisor:
                supervisor.return_value.run.return_value=0
                self.assertEqual(session.main(),0)
                argv,env=supervisor.return_value.run.call_args.args
                self.assertEqual(argv,session.AUTO)
                self.assertEqual(env['RO_INSTALLER_AUTO_PROFILE'],'fixture')
                self.assertEqual(env['RO_INSTALLER_VM_TEST_MODE'],'1')
                self.assertEqual(env['PATH'],session.ROOT_ENV['PATH'])
                self.assertNotIn('LD_PRELOAD',env)
                self.assertNotIn('PYTHONPATH',env)

    def test_report_is_finalized_before_root_auto_reboot_with_lease(self):
        order=[];gate=mock.MagicMock();gate.InstallerLock.return_value.__enter__.return_value.fd=41
        record=mock.Mock();record.finish.side_effect=lambda *a,**k:order.append('finish') or {}
        record.close.side_effect=lambda:order.append('close')
        module=SimpleNamespace(Recorder=mock.Mock(return_value=record),valid_report=lambda _:False)
        with tempfile.TemporaryDirectory() as td:
            gate.LOCK_DIRECTORY=td
            with mock.patch.object(session.os,'geteuid',return_value=0),mock.patch.object(session.os,'setsid'),mock.patch.object(session.sys,'argv',['session','--auto']),mock.patch.dict(session.os.environ,{'RO_INSTALLER_AUTO_PROFILE':'fixture','RO_INSTALLER_AUTO_REBOOT':'1','RO_INSTALLER_LOG_DIR':'SECRET_SENTINEL'},clear=True),mock.patch.object(session,'helper_module',return_value=gate),mock.patch.object(session,'private_namespace',return_value=('before','after')),mock.patch.object(session,'power_inhibitor',return_value=contextlib.nullcontext()),mock.patch.object(session,'records_module',return_value=module),mock.patch.object(session,'Supervisor') as supervisor,mock.patch.object(session.subprocess,'run',side_effect=lambda *a,**k:order.append('reboot')) as reboot:
                supervisor.return_value.run.return_value=0
                self.assertEqual(session.main(),0)
                env=supervisor.return_value.run.call_args.args[1]
                self.assertEqual(env['RO_INSTALLER_AUTO_REBOOT'],'0')
                self.assertNotIn('RO_INSTALLER_LOG_DIR',env)
                self.assertEqual(order,['finish','close','reboot'])
                self.assertEqual(reboot.call_args.kwargs['pass_fds'],(41,))
                self.assertEqual(set(module.Recorder.call_args.kwargs),{'started_ns'})

    def test_broken_report_and_warning_channels_cannot_change_success(self):
        gate=mock.MagicMock();record=mock.Mock()
        module=SimpleNamespace(Recorder=mock.Mock(return_value=record),valid_report=lambda _:True)
        with tempfile.TemporaryDirectory() as td:
            gate.LOCK_DIRECTORY=td
            with mock.patch.object(session.os,'geteuid',return_value=0),mock.patch.object(session.os,'setsid'),mock.patch.object(session.sys,'argv',['session','--auto']),mock.patch.dict(session.os.environ,{'RO_INSTALLER_AUTO_PROFILE':'fixture'},clear=True),mock.patch.object(session,'helper_module',return_value=gate),mock.patch.object(session,'private_namespace',return_value=('before','after')),mock.patch.object(session,'power_inhibitor',return_value=contextlib.nullcontext()),mock.patch.object(session,'records_module',return_value=module),mock.patch.object(session,'Supervisor') as supervisor,mock.patch.object(session.sys.stdout,'write',side_effect=BrokenPipeError),mock.patch.object(session.sys.stderr,'write',side_effect=BrokenPipeError):
                supervisor.return_value.run.return_value=0
                self.assertEqual(session.main(),0)
                record.close.assert_called_once()

    def test_real_namespace_capability_is_reported_separately(self):
        # Probe only: do NOT create a namespace here. Dedicated real test does that.
        result=subprocess.run([sys.executable,'-c','import os; print(hasattr(os,"unshare"))'],capture_output=True,text=True)
        self.assertEqual(result.stdout.strip(),'True')


class SubreaperCommandTests(unittest.TestCase):
    DRIVER=r"""
import ctypes, importlib.machinery, importlib.util, json, os, sys, time
from types import SimpleNamespace
ctypes.CDLL(None, use_errno=True).prctl(36, 1, 0, 0, 0)
loader = importlib.machinery.SourceFileLoader('session', sys.argv[1])
module = importlib.util.module_from_spec(importlib.util.spec_from_loader(loader.name, loader))
loader.exec_module(module)
fake = SimpleNamespace(lease=os.open('/dev/null', os.O_RDONLY), engine=SimpleNamespace(pid=-1), recorder=None)
emitted = []
script = sys.argv[2]
module.Supervisor.command(fake, {'op': 'command', 'command': 'sh', 'args': ['-c', script], 'stdin': None, 'timeoutMs': None}, emitted.append)
time.sleep(.3)
leftover = []
for pid in module.descendants(os.getpid()):
    status = open(f'/proc/{pid}/status').read()
    leftover.append(status.split('State:')[1].split()[0])
print(json.dumps({'emitted': emitted, 'leftover': leftover}))
"""

    def run_driver(self,script):
        result=subprocess.run([sys.executable,'-I','-c',self.DRIVER,str(ROOT/'linux/ro-installer-session'),script],
            capture_output=True,text=True,timeout=30)
        self.assertEqual(result.returncode,0,result.stderr)
        return json.loads(result.stdout.splitlines()[-1])

    def test_exited_orphan_zombie_is_reaped_not_a_leak(self):
        # The orphaned sleep exits while the command still runs, so it is a
        # zombie child of the subreaper when the command returns (dracut's cat).
        report=self.run_driver('(sleep 0.1 >/dev/null 2>&1 & exit 0); sleep 0.6; exit 0')
        self.assertIn({'started':True,'exitCode':0},report['emitted'])
        self.assertEqual(report['leftover'],[])

    def test_running_orphan_is_killed_and_reported_as_leak(self):
        report=self.run_driver('sleep 30 >/dev/null 2>&1 & exit 0')
        self.assertIn({'started':True,'exitCode':-125},report['emitted'])
        # Killed, so at most an unreaped zombie remains; nothing is running.
        self.assertEqual(set(report['leftover'])-{'Z'},set())

    HELPER_DRIVER=r"""
import ctypes, importlib.machinery, importlib.util, json, os, subprocess, sys, threading, time
ctypes.CDLL(None, use_errno=True).prctl(36, 1, 0, 0, 0)
loader = importlib.machinery.SourceFileLoader('session', sys.argv[1])
module = importlib.util.module_from_spec(importlib.util.spec_from_loader(loader.name, loader))
loader.exec_module(module)
def state(pid):
    try:return open(f'/proc/{pid}/stat').read().rpartition(')')[2].split()[0]
    except OSError:return None
def orphan_zombie():
    # The middle shell exits at once, leaving a short-lived orphan of ours.
    middle = subprocess.Popen(['sh', '-c', 'sleep 0.1 & echo $!'], stdout=subprocess.PIPE, text=True)
    pid = int(middle.stdout.readline()); middle.wait(); middle.stdout.close()
    deadline = time.monotonic() + 5
    while state(pid) != 'Z' and time.monotonic() < deadline:time.sleep(.02)
    return pid
out = {}
if sys.argv[2] == 'tracked':
    child = module.track(subprocess.Popen(['true']))
    deadline = time.monotonic() + 5
    while state(child.pid) != 'Z' and time.monotonic() < deadline:time.sleep(.02)
    module.reap_exited_orphans()
    out['tracked_state'] = state(child.pid)
    out['wait'] = child.wait()
    module.untrack(child)
else:
    engine = module.track(subprocess.Popen(['sleep', '30']))
    pid = orphan_zombie()
    out['before'] = state(pid)
    # idle op check: with the exited orphan reaped only the engine remains.
    module.reap_exited_orphans((engine.pid,))
    out['idle'] = module.descendants(os.getpid()) == {engine.pid}
    pid = orphan_zombie()
    # end-of-session check: no live descendants besides the engine.
    out['live'] = sorted(module.live_descendants(threading.Lock(), (engine.pid,)))
    out['orphan_gone'] = state(pid) is None
    engine.kill(); engine.wait()
print(json.dumps(out))
"""

    def run_helper(self,mode):
        result=subprocess.run([sys.executable,'-I','-c',self.HELPER_DRIVER,str(ROOT/'linux/ro-installer-session'),mode],
            capture_output=True,text=True,timeout=30)
        self.assertEqual(result.returncode,0,result.stderr)
        return json.loads(result.stdout.splitlines()[-1])

    def test_zombie_under_live_foreign_parent_is_still_a_leak(self):
        report=self.run_driver('(sleep 0.1 & exec sleep 30) >/dev/null 2>&1 & sleep 0.6; exit 0')
        self.assertIn({'started':True,'exitCode':-125},report['emitted'])
        self.assertEqual(set(report['leftover'])-{'Z'},set())

    def test_tracked_popen_zombie_is_never_reaped(self):
        report=self.run_helper('tracked')
        self.assertEqual(report['tracked_state'],'Z')
        self.assertEqual(report['wait'],0)

    def test_idle_and_final_leak_checks_ignore_exited_orphans(self):
        report=self.run_helper('idle')
        self.assertEqual(report['before'],'Z')
        self.assertTrue(report['idle'])
        self.assertEqual(report['live'],[])
        self.assertTrue(report['orphan_gone'])

class NtfsWriteGuardTests(unittest.TestCase):
    """A fake CLI stands in for the --shrink command; its child plays
    ntfsresize: own session, TERM/HUP/INT/PIPE ignored, ~1.5 s of output."""
    KIND='ntfs'
    DRIVER=r"""
import ctypes, importlib.machinery, importlib.util, json, os, subprocess, sys, threading, time
from types import SimpleNamespace
ctypes.CDLL(None, use_errno=True).prctl(36, 1, 0, 0, 0)
loader = importlib.machinery.SourceFileLoader('session', sys.argv[1])
module = importlib.util.module_from_spec(importlib.util.spec_from_loader(loader.name, loader))
loader.exec_module(module)
mode, done, kind = sys.argv[2], sys.argv[3], sys.argv[4]
# The ext4/Btrfs CLI takes the file system first: the done path is then $2.
arg = '"$1"' if kind == 'ntfs' else '"$2"'
resize = ('setsid sh -c \'trap "" TERM HUP INT PIPE; i=0; while [ $i -lt 6 ]; do echo tick >&2; sleep 0.25; i=$((i+1)); done; touch "$1"\' resize ' + arg + ' & ')
script = resize + ('sleep 0.2; kill -9 $$' if mode == 'cli-killed' else 'wait $!; echo done')
if kind == 'ntfs':
    module.NTFS_WRITE = ('sh', '-c', script, 'cli')
    args = ['-c', script, 'cli', done, 'x', 'y']
else:
    # The NTFS form no longer matches: only the linuxfs rule can protect this write.
    module.LINUXFS_WRITE = ('sh', '-c', script, 'cli')
    args = ['-c', script, 'cli', kind, done, 'x', 'y']
request = {'op': 'command', 'command': 'sh', 'args': args, 'stdin': None, 'timeoutMs': None}
fake = SimpleNamespace(lease=os.open('/dev/null', os.O_RDONLY), engine=SimpleNamespace(pid=-1), recorder=None)
out = {}
def state(pid):
    try:return open(f'/proc/{pid}/stat').read().rpartition(')')[2].split()[0]
    except OSError:return None
if mode in ('engine-lost', 'cli-killed'):
    emitted = []
    def emit(value):
        emitted.append(value)
        if mode == 'engine-lost' and 'stream' in value:raise OSError('engine socket gone')
    try:module.Supervisor.command(fake, request, emit)
    except RuntimeError as error:out['error'] = str(error)
    out['done_at_return'] = os.path.exists(done)
    out['emitted'] = [e for e in emitted if 'stream' not in e]
elif mode == 'timeout-arg':
    try:module.Supervisor.command(fake, dict(request, timeoutMs=1000), lambda _:None)
    except RuntimeError as error:out['error'] = str(error)
    time.sleep(.3)
    out['launched'] = bool(module.descendants(os.getpid()))
else:
    engine = module.track(subprocess.Popen(['sleep', '30']))
    sup = SimpleNamespace(gate=SimpleNamespace(BACKEND_TIMEOUT=0.3), engine=engine)
    fake.engine = engine  # the command's own sweep spares the engine
    worker = threading.Thread(target=module.Supervisor.command, args=(fake, request, lambda _:None))
    worker.start()
    while not module.WRITES.running():time.sleep(.01)
    terminate = threading.Event()
    if mode == 'terminate':terminate.set()
    started = time.monotonic()
    out['status'] = module.Supervisor.wait_engine(sup, terminate)
    out['waited'] = time.monotonic() - started
    out['done_at_watchdog'] = os.path.exists(done)
    # run()'s finally: the write ends by itself, then everything else goes.
    module.WRITES.wait()
    out['done_before_sweep'] = os.path.exists(done)
    out['engine_alive_before_sweep'] = engine.poll() is None
    module.kill_owned_children(exclude=())
    engine.wait()
    worker.join()
    module.untrack(engine)
time.sleep(.2)
out['live'] = [p for p in module.descendants(os.getpid()) if state(p) not in (None, 'Z')]
out['done'] = os.path.exists(done)
print(json.dumps(out))
"""

    def run_driver(self,mode):
        with tempfile.TemporaryDirectory() as td:
            done=str(Path(td)/'resized')
            result=subprocess.run([sys.executable,'-I','-c',self.DRIVER,str(ROOT/'linux/ro-installer-session'),mode,done,self.KIND],
                capture_output=True,text=True,timeout=60)
            self.assertEqual(result.returncode,0,result.stderr)
            return json.loads(result.stdout.splitlines()[-1])

    def test_engine_socket_loss_never_kills_the_write(self):
        report=self.run_driver('engine-lost')
        # The command only returns after the resize finished on its own.
        self.assertTrue(report['done_at_return'])
        self.assertEqual(report['error'],'command transport lost')
        self.assertEqual(report['live'],[])

    def test_cli_death_leaves_the_resize_running_until_it_ends(self):
        report=self.run_driver('cli-killed')
        self.assertTrue(report['done_at_return'])
        self.assertEqual(report['emitted'],[{'started':True,'exitCode':-125}])
        self.assertEqual(report['live'],[])

    def test_watchdog_pauses_during_the_write_then_sweeps(self):
        report=self.run_driver('watchdog')
        self.assertIsNone(report['status'])
        # 0.3 s watchdog, ~1.5 s write: it fired only after the write ended.
        self.assertTrue(report['done_at_watchdog'])
        self.assertGreater(report['waited'],1.2)
        self.assertTrue(report['engine_alive_before_sweep'])
        self.assertEqual(report['live'],[])

    def test_helper_stop_waits_for_the_write_before_the_sweep(self):
        report=self.run_driver('terminate')
        self.assertIsNone(report['status'])
        self.assertLess(report['waited'],.5)
        self.assertFalse(report['done_at_watchdog'])
        self.assertTrue(report['done_before_sweep'])
        self.assertTrue(report['done'])
        self.assertEqual(report['live'],[])

    def test_write_with_a_timeout_is_refused_before_launch(self):
        report=self.run_driver('timeout-arg')
        self.assertEqual(report['error'],'File system write must run without timeout')
        self.assertFalse(report['launched'])
        self.assertFalse(report['done'])

    def test_only_the_exact_shrink_cli_is_the_write(self):
        args=['-I','/usr/libexec/ro_installer_ntfs.py','--shrink','/dev/vda2','1048576','a'*64]
        self.assertTrue(session.shrink_write('/usr/bin/python3',args))
        self.assertFalse(session.shrink_write('python3',args))
        self.assertFalse(session.shrink_write('/usr/bin/python3',args[:-1]))
        self.assertFalse(session.shrink_write('/usr/bin/python3',args+['x']))
        self.assertFalse(session.shrink_write('/usr/bin/python3',['-I','/usr/libexec/ro_installer_ntfs.py','--check-fd','3','4','5']))
        self.assertFalse(session.shrink_write('/usr/sbin/ntfsresize',['-P','--size','1','/dev/vda2']))
        # The NTFS CLI with a file system argument is not the NTFS write.
        self.assertFalse(session.shrink_write('/usr/bin/python3',['-I','/usr/libexec/ro_installer_ntfs.py','--shrink','ntfs','/dev/vda2','1048576','a'*64]))

    def test_only_the_exact_linuxfs_shrink_cli_is_the_write(self):
        for fs in ('ext4','btrfs'):
            args=['-I','/usr/libexec/ro_installer_linuxfs.py','--shrink',fs,'/dev/vda2','1048576','a'*64]
            self.assertTrue(session.shrink_write('/usr/bin/python3',args),fs)
            self.assertFalse(session.shrink_write('python3',args))
            self.assertFalse(session.shrink_write('/usr/bin/python3',args[:-1]))
            self.assertFalse(session.shrink_write('/usr/bin/python3',args+['x']))
            self.assertFalse(session.shrink_write('/usr/bin/python3',args[1:]))
            self.assertFalse(session.shrink_write('/usr/bin/python3',['-I','/usr/libexec/ro_installer_linuxfs.py','--check-dev',fs,'/dev/vda2']))
        for near in (
                ['-I','/usr/libexec/ro_installer_linuxfs.py','--shrink','xfs','/dev/vda2','1048576','a'*64],
                ['-I','/usr/libexec/ro_installer_linuxfs.py','--shrink','ntfs','/dev/vda2','1048576','a'*64],
                ['-I','/usr/libexec/ro_installer_linuxfs.py','--shrink','EXT4','/dev/vda2','1048576','a'*64],
                ['-I','/usr/libexec/ro_installer_linuxfs.py','--shrink','/dev/vda2','1048576','a'*64],
                ['/usr/libexec/ro_installer_linuxfs.py','--shrink','ext4','/dev/vda2','1048576','a'*64,'x'],
                ['-I','/usr/libexec/ro_installer_ntfs.py','--shrink','ext4','/dev/vda2','1048576','a'*64],
                ['-I','/tmp/ro_installer_linuxfs.py','--shrink','ext4','/dev/vda2','1048576','a'*64]):
            self.assertFalse(session.shrink_write('/usr/bin/python3',near),near)
        self.assertFalse(session.shrink_write('/usr/sbin/resize2fs',['/dev/vda2','2048s']))
        self.assertFalse(session.shrink_write('/usr/sbin/btrfs',['filesystem','resize','1:1048576','/mnt']))


class LinuxFsWriteGuardTests(NtfsWriteGuardTests):
    """The same never-kill guarantees for the ext4/Btrfs --shrink CLI."""
    KIND='btrfs'


class Ext4WriteGuardTests(NtfsWriteGuardTests):
    KIND='ext4'

class WriteGuardRaceTests(unittest.TestCase):
    """The main thread's wait_engine prunes (running()) every <=1 s while the
    command thread waits in wait_processes(): one closing a pidfd must never
    break the other's select, and the session must keep supervising."""

    def setUp(self):
        self.guard=session.WriteGuard()
        self.children=[]

    def tearDown(self):
        for child in self.children:
            if child.poll() is None:child.kill()
            child.wait()

    def spawn(self,seconds):
        child=subprocess.Popen(['sleep',str(seconds)])
        self.children.append(child)
        self.guard._add(child.pid)
        return child

    def test_prune_closing_a_pidfd_mid_select_keeps_waiting(self):
        short,long=self.spawn(.1),self.spawn(1.0)
        real=session.select.select
        raced=[]
        def racing_select(r,w,x,timeout=None):
            if timeout and not raced:
                # Between wait_processes' copy and its select, the short write
                # ends and the other thread's running() prunes its pidfd.
                raced.append(True)
                short.wait()
                other=threading.Thread(target=self.guard.running)
                other.start();other.join()
                self.assertNotIn(short.pid,self.guard.fds)
            return real(r,w,x,timeout)
        with mock.patch.object(session.select,'select',racing_select):
            self.guard.wait_processes()
        self.assertTrue(raced)
        self.assertIsNotNone(long.poll())  # returned only after the last write ended
        self.assertEqual(self.guard.fds,{})

    def test_select_errors_never_end_the_final_wait_early(self):
        child=self.spawn(.6)
        real=session.select.select
        failures=[0]
        def failing_select(*args):
            if failures[0]<6:
                failures[0]+=1
                raise OSError(9,'Bad file descriptor')
            return real(*args)
        with mock.patch.object(session.select,'select',failing_select):
            self.guard.wait()
        self.assertEqual(failures[0],6)
        self.assertIsNotNone(child.poll())

    def test_concurrent_prune_and_wait_under_load(self):
        # Many writes ending at staggered times; one thread polls running()
        # in a tight loop like wait_engine, another waits like the command.
        children=[self.spawn(.02*i) for i in range(1,40)]
        errors=[]
        stop=threading.Event()
        def poller():
            while not stop.is_set():
                try:self.guard.running()
                except Exception as error:errors.append(error)
        threads=[threading.Thread(target=poller) for _ in range(3)]
        for thread in threads:thread.start()
        try:self.guard.wait_processes()
        except Exception as error:errors.append(error)
        stop.set()
        for thread in threads:thread.join()
        self.assertEqual(errors,[])
        self.assertTrue(all(child.poll() is not None for child in children))

    def test_watchdog_never_fires_while_the_write_state_is_unreadable(self):
        engine=subprocess.Popen(['sleep','30'])
        self.children.append(engine)
        started=time.monotonic()
        def running():
            if time.monotonic()-started<.8:raise OSError(9,'Bad file descriptor')
            return False
        sup=SimpleNamespace(gate=SimpleNamespace(BACKEND_TIMEOUT=.3),engine=engine)
        with mock.patch.object(session.WRITES,'running',running):
            status=session.Supervisor.wait_engine(sup,threading.Event())
        self.assertIsNone(status)
        self.assertGreater(time.monotonic()-started,.8)


class TransportLeaseTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temp=tempfile.TemporaryDirectory(prefix='session-native-')
        cls.binary=str(Path(cls.temp.name)/'engine')
        result=subprocess.run(['dart','compile','exe',str(ROOT/'test/fixtures/session_transport.dart'),'-o',cls.binary],capture_output=True,text=True)
        if result.returncode:raise AssertionError(result.stdout+result.stderr)
        helper_loader=importlib.machinery.SourceFileLoader('session_test_helper',str(ROOT/'linux/ro-installer-helper'))
        helper_spec=importlib.util.spec_from_loader(helper_loader.name,helper_loader)
        cls.gate=importlib.util.module_from_spec(helper_spec)
        sys.modules[helper_loader.name]=cls.gate
        helper_loader.exec_module(cls.gate)
    @classmethod
    def tearDownClass(cls):cls.temp.cleanup()

    def test_validate_target_tells_unreadable_from_changed(self):
        device=SimpleNamespace(public=lambda:{'path':'/dev/vda'});other=SimpleNamespace(public=lambda:{'path':'/dev/vda'})
        error=lambda code:self.gate.HelperError(code,'private detail')
        def ask(outcome,expected=device,request=None):
            def validate(system,disk):
                if isinstance(outcome,Exception):raise outcome
                return outcome
            supervisor=session.Supervisor.__new__(session.Supervisor)
            supervisor.gate=SimpleNamespace(validate_device=validate);supervisor.system=None;supervisor.expected=expected
            supervisor.namespace='x';supervisor.serial=threading.Lock();supervisor.engine=SimpleNamespace(pid=os.getpid())
            ours,theirs=socket.socketpair(socket.AF_UNIX)
            with ours,mock.patch.object(session,'verify_private'):
                ours.sendall(json.dumps(request or {'op':'validate-target','disk':'/dev/vda','commit':True}).encode()+b'\n')
                supervisor.client(theirs)
                return json.loads(ours.makefile('rb').readline())
        self.assertEqual(ask(device),{'device':{'path':'/dev/vda'}})
        for code in ('SYSTEM_ERROR','AMBIGUOUS_TOPOLOGY','DEVICE_NOT_FOUND'):
            self.assertEqual(ask(error(code)),{'error':'TARGET_UNREADABLE'})
        for outcome in (error('UNSAFE_DEVICE'),error('DEVICE_CHANGED'),error('NOT_BLOCK_DEVICE'),RuntimeError('x'),ValueError('x'),other):
            self.assertEqual(ask(outcome),{'error':'SESSION_ERROR'})
        # Only this operation may be retried, and never its first, uncommitted form.
        for request in ({'op':'validate-target','disk':'/dev/vda','commit':False},{'op':'validate-target','disk':'/dev/vda'},{'op':'nonsense'}):
            self.assertEqual(ask(error('SYSTEM_ERROR'),request=request),{'error':'SESSION_ERROR'})

    def run_fixture(self,crash=False):
        with tempfile.TemporaryDirectory(prefix='session-ipc-') as td:
            directory=str(Path(td)/'runtime')
            result_file=str(Path(td)/'result.json')
            command_pid=str(Path(td)/'command.pid')
            with self.gate.InstallerLock(directory,os.geteuid()) as lock:
                recorder=session.records_module().Recorder(directory=td+'/records',owner_uid=os.geteuid())
                self.addCleanup(recorder.close)
                supervisor=session.Supervisor(self.gate,lock.fd,'synthetic-before','synthetic-test',td,recorder=recorder)
                env={**session.ROOT_ENV,'FIXTURE_SOCKET':supervisor.path,'LOCK_FILE':directory+'/install.lock','RESULT_FILE':result_file}
                if crash:env['COMMAND_PID']=command_pid
                statuses=[]
                with mock.patch.object(session,'verify_private'):
                    thread=threading.Thread(target=lambda:statuses.append(supervisor.run((self.binary,),env)))
                    thread.start()
                    try:
                        deadline=time.monotonic()+15
                        if crash:
                            while not Path(command_pid).exists() and time.monotonic()<deadline:time.sleep(.02)
                            self.assertTrue(Path(command_pid).exists())
                            with self.assertRaises(self.gate.HelperError):
                                with self.gate.InstallerLock(directory,os.geteuid()):pass
                            auto_gate=SimpleNamespace(InstallerLock=lambda:self.gate.InstallerLock(directory,os.geteuid()))
                            with self.assertRaises(self.gate.HelperError):
                                with session.session_lock(auto_gate,'--auto'):pass
                            intruder=socket.socket(socket.AF_UNIX)
                            try:
                                intruder.connect(supervisor.path)
                                intruder.sendall(b'{"op":"describe"}\n')
                                self.assertEqual(json.loads(intruder.makefile('rb').readline()),{'error':'SESSION_ERROR'})
                            finally:intruder.close()
                            supervisor.engine.kill()
                        thread.join(20)
                        self.assertFalse(thread.is_alive(),'session did not drain children')
                    finally:
                        if thread.is_alive():
                            if supervisor.engine:supervisor.engine.kill()
                            session.kill_owned_children()
                            thread.join(5)
                self.assertEqual(statuses,[9] if crash else [0])
                report=recorder.finish(statuses[0],remaining=0)
                self.assertEqual(next(s for s in report['spans'] if s['operationId']=='engine')['status'],'interrupted')
                if crash:
                    self.assertEqual(report['terminalStatus'],'incomplete')
                    self.assertEqual(report['primaryError'],'ENGINE_CRASH')
                    self.assertEqual(report['cleanupStatus'],'unknown')
                    self.assertNotIn('stdin-private-test',json.dumps(report))
                if not crash:
                    report=json.loads(Path(result_file).read_text())
                    self.assertEqual(report['stdout'],'lease-held:18')
                    self.assertEqual(report['exit'],0)
                    self.assertNotIn('stdin-private-test',str(report['logs']))
                    self.assertFalse(report['namespace_test'])
            with self.gate.InstallerLock(directory,os.geteuid()):pass

    def test_native_dart_commands_inherit_original_kernel_lease(self):self.run_fixture()
    def test_engine_crash_kills_owned_command_before_releasing_lock(self):self.run_fixture(crash=True)

if __name__=='__main__':unittest.main(verbosity=2)
