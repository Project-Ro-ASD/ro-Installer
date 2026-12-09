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

    LOOP_DRIVER=r"""
import ctypes, importlib.machinery, importlib.util, json, os, sys, time
from types import SimpleNamespace
ctypes.CDLL(None, use_errno=True).prctl(36, 1, 0, 0, 0)
loader = importlib.machinery.SourceFileLoader('session', sys.argv[1])
module = importlib.util.module_from_spec(importlib.util.spec_from_loader(loader.name, loader))
loader.exec_module(module)
fake = SimpleNamespace(lease=os.open('/dev/null', os.O_RDONLY), engine=SimpleNamespace(pid=-1), recorder=None)
codes = []
durations = []
for _ in range(int(sys.argv[4])):
    emitted = []
    started = time.monotonic()
    module.Supervisor.command(fake, {'op': 'command', 'command': sys.argv[2], 'args': ['-c', sys.argv[3]], 'stdin': None, 'timeoutMs': None}, emitted.append)
    durations.append(time.monotonic() - started)
    codes.append([e['exitCode'] for e in emitted if 'exitCode' in e])
time.sleep(.3)
leftover = []
for pid in module.descendants(os.getpid()):
    status = open(f'/proc/{pid}/status').read()
    leftover.append(status.split('State:')[1].split()[0])
print(json.dumps({'codes': codes, 'durations': durations, 'leftover': leftover}))
"""

    def run_loop(self,command,script,count):
        result=subprocess.run([sys.executable,'-I','-c',self.LOOP_DRIVER,str(ROOT/'linux/ro-installer-session'),command,script,str(count)],
            capture_output=True,text=True,timeout=120)
        self.assertEqual(result.returncode,0,result.stderr)
        return json.loads(result.stdout.splitlines()[-1])

    def test_process_substitution_still_exiting_is_no_leak(self):
        # VM run 1208141, stage 8: bash does not wait for `< <(...)`, so the
        # substitution may still be exiting when bash returns. Not a leak.
        report=self.run_loop('bash','while read x; do :; done < <(sleep 0.05; echo hi); exit 0',30)
        self.assertEqual(report['codes'],[[0]]*30)
        self.assertEqual(report['leftover'],[])

    def test_orphan_exiting_within_the_grace_is_no_leak(self):
        # Deterministic: the orphan outlives the command by ~0.15 s.
        report=self.run_loop('sh','sleep 0.15 >/dev/null 2>&1 & exit 0',3)
        self.assertEqual(report['codes'],[[0]]*3)
        self.assertEqual(report['leftover'],[])

    def test_survivor_after_the_grace_is_killed_and_fails(self):
        report=self.run_loop('sh','sleep 30 >/dev/null 2>&1 & exit 0',2)
        self.assertEqual(report['codes'],[[-125]]*2)
        self.assertEqual(set(report['leftover'])-{'Z'},set())
        # Bounded: the grace never turns into waiting for the survivor.
        self.assertTrue(all(d<5 for d in report['durations']),report['durations'])

    def test_plain_command_is_not_delayed_by_the_grace(self):
        report=self.run_loop('sh','exit 0',5)
        self.assertEqual(report['codes'],[[0]]*5)
        self.assertTrue(all(d<session.LEAK_GRACE_SECONDS for d in report['durations']),report['durations'])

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

class RedactionTests(unittest.TestCase):
    """Spec 9a: paths and devices stay; identities, secrets and controls go."""
    TABLE=[
        ('mount: /dev/nvme0n1p3 on /mnt/boot/efi failed','mount: /dev/nvme0n1p3 on /mnt/boot/efi failed'),
        ('UUID="0f3c8a2e-9b1d-4c7e-a5f6-1234567890ab" TYPE="ext4"','UUID="<uuid>" TYPE="ext4"'),
        ('UUID=0F3C8A2E-9B1D-4C7E-A5F6-1234567890AB','UUID=<uuid>'),
        ('Volume Serial Number is 1A2B3C4D5E6F7A8B','Volume Serial Number is <uuid>'),
        ('serial 0x1a2b3c4d5e6f7a8b','serial <uuid>'),
        ('machine-id 0123456789abcdef0123456789abcdef ok','machine-id <uuid> ok'),
        ('/boot/efi/EFI/0123456789abcdef0123456789abcdef/linux','/boot/efi/EFI/<uuid>/linux'),
        ('link/ether 52:54:00:ab:CD:ef brd ff:ff:ff:ff:ff:ff','link/ether <mac> brd <mac>'),
        ('hw 52-54-00-AB-CD-EF','hw <mac>'),
        ('contact ali.veli+x@example.com.tr now','contact <email> now'),
        ('password=hunter2 next','password=<redacted> next'),
        ('PASSWORD: hunter2','PASSWORD: <redacted>'),
        ('user_passwd hunter2','user_passwd <redacted>'),
        ('token:abc.def-ghi','token:<redacted>'),
        ('api_token = "two words" end','api_token = <redacted> end'),
        ("client_secret='s3cr3t'",'client_secret=<redacted>'),
        ('luks key=deadbeef slot','luks key=<redacted> slot'),
        ('recovery_key: 1234-5678','recovery_key: <redacted>'),
        ('cp /home/ayşe/Belgeler/x /mnt/home/ayşe/','cp /home/<user>/Belgeler/x /mnt/home/<user>/'),
        ('/var/home/semih/.config','/var/home/<user>/.config'),
        ('/run/media/semih/USB/file','/run/media/<user>/USB/file'),
        ('\x1b[31merror:\x1b[0m bad \x1b]0;title\x07end','error: bad end'),
        ('a\x00b\x07c\x7fd\x9be\u202ef\u2028g','abcdefg'),
        ('\x1bcreset \x1b(Bplain\x1b7 \x1b[?25lx\x1b','reset plain x'),
        ('col1\tcol2\n','col1 col2'),
        ('10%\r20%\r30% done\r\n','30% done'),
        ('bad \ud800 byte','bad \ufffd byte'),
        ('bad \ufffd from decoder','bad \ufffd from decoder'),
        # Review fixes: FAT/MBR ids, wider secret words, boundaries, formats, URLs.
        ('/dev/sda1: UUID="ABCD-1234" TYPE="vfat" PARTUUID="1234abcd-01"','/dev/sda1: UUID="<uuid>" TYPE="vfat" PARTUUID="<uuid>"'),
        ('UUID=abcd-ef01  /boot/efi  vfat  umask=0077  0 2','UUID=<uuid>  /boot/efi  vfat  umask=0077  0 2'),
        ('Boot0001* Ro HD(1,GPT,0f3c8a2e-9b1d-4c7e-a5f6-1234567890ab,0x800,0x100000)/File(\\EFI\\ro\\shimx64.efi)',
         'Boot0001* Ro HD(1,GPT,<uuid>,0x800,0x100000)/File(\\EFI\\ro\\shimx64.efi)'),
        ('Boot0002* Win HD(1,MBR,0x1234abcd,0x800,0x32000)','Boot0002* Win HD(1,MBR,<uuid>,0x800,0x32000)'),
        ('Passphrase: hunter2','Passphrase: <redacted>'),
        ('Enter passphrase for /dev/sda2: hunter2','Enter passphrase for /dev/sda2: <redacted>'),
        ('Enter passphrase for /dev/sda2:','Enter passphrase for /dev/sda2:'),
        ('Authorization: Bearer eyJhbGciOi.J9x','Authorization: <redacted>'),
        ('Authorization: Basic dXNlcjpwYXNz','Authorization: <redacted>'),
        ('header Bearer abcdefgh1 sent','header Bearer <redacted> sent'),
        ("psk='wifi pass'",'psk=<redacted>'),
        ('wpa_passphrase=abcd','wpa_passphrase=<redacted>'),
        ('PASS: hunter2','PASS: <redacted>'),
        ('pwd=hunter2','pwd=<redacted>'),
        ('credentials: x credential=y auth: z','credentials: <redacted> credential=<redacted> auth: <redacted>'),
        ('bypass=1 compass: north passive: x','bypass=1 compass: north passive: x'),
        ('Pass 1: Checking inodes, blocks, and sizes','Pass 1: Checking inodes, blocks, and sizes'),
        ('Basic configuration done','Basic configuration done'),
        ('keyboard=tr keymap: trq monkey=1','keyboard=tr keymap: trq monkey=1'),
        ('key=abc api_key=def --key xyz apikey: q private_key=r',
         'key=<redacted> api_key=<redacted> --key <redacted> apikey: <redacted> private_key=<redacted>'),
        ('lone \x1b esc','lone  esc'),
        ('a\u061cb\u00adc\u180ed\u034fe\U000e0041f','abcdef'),
        ('ftp://u:p@host/x https://user:pass@example.com/ ssh://user@host',
         'ftp://<redacted>@host/x https://<redacted>@example.com/ ssh://<redacted>@host'),
        ('ali@localhost key comment','<email> key comment'),
        ('partition 2: 2048-4095 overlaps','partition 2: 2048-4095 overlaps'),
        ('UUID=1234-5678 UUID="1234-5678" UUID: 1234-5678 UUID 1234-5678','UUID=<uuid> UUID="<uuid>" UUID: <uuid> UUID <uuid>'),
        ('/dev/disk/by-uuid/1234-5678 ABCD-1234 12ab-3456','/dev/disk/by-uuid/<uuid> <uuid> <uuid>'),
        ("password='a\\'b c' next",'password=<redacted> next'),
        ('password="a\\"b c" next','password=<redacted> next'),
    ]

    def test_redact_line_table(self):
        for raw,expected in self.TABLE:
            with self.subTest(raw=raw):self.assertEqual(session.redact_line(raw),expected)

    def test_clean_path_line_is_unchanged(self):
        line='rsync: write failed on "/mnt/usr/lib/modules/6.12.0/vmlinuz": No space left on device (28)'
        self.assertEqual(session.redact_line(line),line)

    def test_redaction_stays_fast_on_hostile_lines(self):
        hostile=['a'*4096,'a.'*2048,'password'*512,'/home/'*682,'a@'*2048,'0'*4096,'\x1b['*2048]
        started=time.monotonic()
        for line in hostile*3:session.redact_line(line)
        self.assertLess(time.monotonic()-started,2)


class FailureTailTests(unittest.TestCase):
    def test_tail_keeps_last_20_lines_200_chars_each(self):
        tail=session.Tail()
        tail.add('stdout','x'*10000+'\n')
        for index in range(500):tail.add('stderr' if index%2 else 'stdout',f'line {index} password=p{index}\n')
        lines=tail.lines()
        self.assertEqual(len(lines),20)
        self.assertEqual(lines[0],'line 480 password=<redacted>')
        self.assertEqual(lines[-1],'line 499 password=<redacted>')
        tail=session.Tail()
        for index in range(30):tail.add('stdout',f'{index}\n')
        tail.add('stdout','y'*10000+'\n')
        lines=tail.lines()
        self.assertEqual(len(lines),20)
        self.assertEqual(lines[-1],'y'*200)
        self.assertTrue(all(len(line)<=200 for line in lines))

    def test_continuation_of_an_overlong_line_is_dropped_per_stream(self):
        tail=session.Tail()
        tail.add('stdout','a'*16384)          # head of one long line
        tail.add('stderr','err\n')            # other stream is independent
        tail.add('stdout','ord=hunter2 more\n')  # its continuation: never stored
        tail.add('stdout','next\n')
        self.assertEqual(tail.lines(),['a'*200,'err','next'])

    def test_id_cut_at_the_raw_edge_never_leaks_in_part(self):
        uuid='0f3c8a2e-9b1d-4c7e-a5f6-1234567890ab'
        # A plain line keeps its head: the id cut at 4096 is far past the
        # 200 chars ever shown.
        plain='x'*4080+' '+uuid+' tail\n'
        tail=session.Tail();tail.add('stdout',plain)
        self.assertEqual(tail.lines(),['x'*200])
        # A progress line keeps its newest end; an id cut in half at that
        # edge is dropped, never shown in part.
        for offset in range(1,len(uuid)):
            progress='old\r'+'y'*100+' '+uuid+' '+'z'*(4096-len(uuid)-1+offset)+'\n'
            kept=session.cut_raw(progress)
            self.assertLessEqual(len(kept),4096)
            line=session.redact_line(kept)
            self.assertNotIn(uuid[offset:offset+8],line[:200])
            self.assertTrue(line.startswith(' ')or line.startswith('z'),line[:40])

    def test_progress_continuation_replaces_the_line_with_its_newest_redraw(self):
        tail=session.Tail()
        tail.add('stdout','10%'+' '*16381)            # head piece, no newline
        tail.add('stdout','ord=hunter2 \r 55% \r 98% token=abc')  # redraws
        tail.add('stdout','\n')
        tail.add('stdout','after\n')
        self.assertEqual(tail.lines(),[' 98% token=<redacted>','after'])

    def test_blank_lines_never_evict_real_ones(self):
        tail=session.Tail()
        tail.add('stdout','real\n')
        for _ in range(50):tail.add('stdout','  \n')
        self.assertEqual(tail.lines(),['real'])

    def test_tool_name_is_basename_or_generic(self):
        record=session.FailureRecord()
        record.note('/usr/sbin/mkfs.ext4',None,session.Tail())
        self.assertEqual(record.result(),{'tool':'mkfs.ext4','stage':None,'lines':[]})
        for command in ('bad name','x;rm','a'*65,'/usr/bin/','..ç'):
            record.note(command,3,None)
            self.assertEqual(record.result()['tool'],'tool',command)
        for stage,expected in ((7,7),(True,None),('7',None),(0,None),(100,None)):
            record.note('sh',stage,None)
            self.assertEqual(record.result()['stage'],expected)

    def frame_lines(self,char):
        tail={'tool':'sh','stage':4,'lines':[f'{i:02d}'+char*198 for i in range(20)]}
        encoded=session.failure_tail_frame(tail)
        self.assertTrue(encoded.endswith('\n'))
        self.assertLessEqual(len(encoded.encode()),7000)
        helper_limit=int(__import__('re').search(r'^MAX_MESSAGE_BYTES = (\d+)$',(ROOT/'linux/ro-installer-helper').read_text(),__import__('re').M).group(1))
        self.assertLess(len(encoded.encode()),helper_limit)
        frame=json.loads(encoded)
        self.assertEqual(set(frame),{'protocolVersion','type','tool','stage','lines'})
        self.assertEqual((frame['protocolVersion'],frame['type'],frame['tool'],frame['stage']),(1,'failure-tail','sh',4))
        self.assertGreater(len(frame['lines']),0)
        # Oldest lines are dropped first: whatever is kept ends with the newest.
        self.assertEqual(frame['lines'][-1],'19'+char*198)
        self.assertEqual(frame['lines'],tail['lines'][-len(frame['lines']):])
        return frame

    def test_frame_size_stays_under_helper_line_limit(self):
        self.assertEqual(len(self.frame_lines('a')['lines']),20)
        self.assertLess(len(self.frame_lines('\U0001F600')['lines']),20)
        self.assertLess(len(self.frame_lines('"')['lines']),20)
        self.assertLess(len(self.frame_lines('\\')['lines']),20)
        self.assertIsNone(session.failure_tail_frame(None))


class FailureTailCommandTests(unittest.TestCase):
    """Real commands through Supervisor.command, in a subreaper driver."""
    DRIVER=r"""
import ctypes, importlib.machinery, importlib.util, json, os, sys
from types import SimpleNamespace
ctypes.CDLL(None, use_errno=True).prctl(36, 1, 0, 0, 0)
loader = importlib.machinery.SourceFileLoader('session', sys.argv[1])
module = importlib.util.module_from_spec(importlib.util.spec_from_loader(loader.name, loader))
loader.exec_module(module)
recorder = SimpleNamespace(current_stage=None, current_operation='x', observe=lambda *a, **k: True)
sup = module.Supervisor.__new__(module.Supervisor)
sup.lease = os.open('/dev/null', os.O_RDONLY); sup.engine = SimpleNamespace(pid=-1); sup.recorder = recorder
sup.failures = module.FailureRecord()
out = {'emitted': [], 'tails': []}
def run(command, args, stage, timeout=None):
    recorder.current_stage = stage
    emitted = []
    module.Supervisor.command(sup, {'op': 'command', 'command': command, 'args': args, 'stdin': None, 'timeoutMs': timeout}, emitted.append)
    out['emitted'].append([e for e in emitted if 'stream' not in e])
    out['streamed'] = sum(1 for e in emitted if 'stream' in e)
    out['tails'].append(sup.failed_tail)
for step in json.loads(sys.argv[2]):run(*step)
print(json.dumps(out))
"""
    NOISY=("i=0; while [ $i -lt 500 ]; do echo \"line $i token=t$i\"; i=$((i+1)); done; "
           "head -c 10000 /dev/zero | tr '\\0' z; echo; printf 'bad \\377\\376 \\033[1mbold\\033[0m\\n' >&2; "
           "echo 'UUID=0f3c8a2e-9b1d-4c7e-a5f6-1234567890ab in /home/semih' >&2; exit 3")

    def run_driver(self,steps):
        result=subprocess.run([sys.executable,'-I','-c',self.DRIVER,str(ROOT/'linux/ro-installer-session'),json.dumps(steps)],
            capture_output=True,text=True,timeout=60)
        self.assertEqual(result.returncode,0,result.stderr)
        return json.loads(result.stdout.splitlines()[-1])

    def test_failed_command_tail_is_bounded_and_redacted(self):
        out=self.run_driver([['sh',['-c',self.NOISY],5]])
        self.assertEqual(out['emitted'],[[{'started':True,'exitCode':3}]])
        # The engine still receives every line, unredacted, exactly as before.
        self.assertEqual(out['streamed'],503)
        tail=out['tails'][0]
        self.assertEqual((tail['tool'],tail['stage']),('sh',5))
        self.assertEqual(len(tail['lines']),20)
        self.assertTrue(all(len(line)<=200 for line in tail['lines']))
        self.assertIn('z'*200,tail['lines'])
        self.assertIn('bad \ufffd\ufffd bold',tail['lines'])
        self.assertIn('UUID=<uuid> in /home/<user>',tail['lines'])
        self.assertIn('line 499 token=<redacted>',tail['lines'])
        self.assertNotIn('t499',json.dumps(tail))

    def test_successful_later_command_does_not_replace_the_failed_tail(self):
        out=self.run_driver([['true',[],1],['sh',['-c','echo first; exit 2'],2],['sh',['-c','echo fine'],3],['true',[],4]])
        self.assertEqual(out['tails'][0],None)
        expected={'tool':'sh','stage':2,'lines':['first']}
        self.assertEqual(out['tails'][1:],[expected]*3)

    def test_unstarted_and_timed_out_commands_count_as_failed(self):
        out=self.run_driver([['/nonexistent/ro-missing',[],1],['sleep',['5'],6,200]])
        self.assertEqual(out['emitted'],[[{'started':False,'exitCode':-1}],[{'started':True,'exitCode':-124}]])
        self.assertEqual(out['tails'],[{'tool':'ro-missing','stage':1,'lines':[]},{'tool':'sleep','stage':6,'lines':[]}])


class FailureTailFrameTests(unittest.TestCase):
    TAIL={'tool':'mkfs.ext4','stage':4,'lines':['mkfs.ext4: Device size reported to be zero.']}

    def run_main(self,result,env,failed_tail=TAIL,mode='--backend'):
        gate=mock.MagicMock();record=mock.Mock();record.finish.return_value={'r':1}
        module=SimpleNamespace(Recorder=mock.Mock(return_value=record),valid_report=lambda _:True)
        out=__import__('io').StringIO()
        with tempfile.TemporaryDirectory() as td:
            gate.LOCK_DIRECTORY=td
            base={'RO_INSTALLER_SESSION_REPORT':'2'} if mode=='--backend' else {'RO_INSTALLER_AUTO_PROFILE':'fixture'}
            with mock.patch.object(session.os,'geteuid',return_value=0),mock.patch.object(session.os,'setsid'),mock.patch.object(session.sys,'argv',['session',mode]),mock.patch.dict(session.os.environ,{**base,**env},clear=True),mock.patch.object(session,'helper_module',return_value=gate),mock.patch.object(session,'private_namespace',return_value=('before','after')),mock.patch.object(session,'power_inhibitor',return_value=contextlib.nullcontext()),mock.patch.object(session,'records_module',return_value=module),mock.patch.object(session,'session_lock',return_value=contextlib.nullcontext(41)),mock.patch.object(session,'Supervisor') as supervisor,mock.patch.object(session.sys,'stdout',out):
                supervisor.return_value.run.return_value=result
                if isinstance(failed_tail,Exception):
                    type(supervisor.return_value).failed_tail=mock.PropertyMock(side_effect=failed_tail)
                else:
                    supervisor.return_value.failed_tail=failed_tail
                self.assertEqual(session.main(),result)
                env_seen=supervisor.return_value.run.call_args.args[1]
                self.assertNotIn('RO_INSTALLER_FAILURE_TAIL',env_seen)
        text=out.getvalue()
        if mode=='--auto':text=text.replace('RO_INSTALLER_SESSION_REPORT ','')
        return [json.loads(line) for line in text.splitlines()]

    def test_frame_written_before_session_report(self):
        frames=self.run_main(1,{'RO_INSTALLER_FAILURE_TAIL':'1'})
        self.assertEqual([frame['type'] for frame in frames],['failure-tail','session-report'])
        self.assertEqual(frames[0],{'protocolVersion':1,'type':'failure-tail',**self.TAIL})

    def test_frame_only_with_env_and_non_zero_result(self):
        for result,env in ((0,{'RO_INSTALLER_FAILURE_TAIL':'1'}),(1,{}),(9,{'RO_INSTALLER_FAILURE_TAIL':'true'}),(1,{'RO_INSTALLER_FAILURE_TAIL':'0'})):
            with self.subTest(result=result,env=env):
                self.assertEqual([frame['type'] for frame in self.run_main(result,env)],['session-report'])
        self.assertEqual([frame['type'] for frame in self.run_main(1,{'RO_INSTALLER_FAILURE_TAIL':'1'},mode='--auto')],['session-report'])
        self.assertEqual([frame['type'] for frame in self.run_main(9,{'RO_INSTALLER_FAILURE_TAIL':'1'},failed_tail=None)],['session-report'])

    def test_broken_tail_never_changes_the_result_or_report(self):
        frames=self.run_main(1,{'RO_INSTALLER_FAILURE_TAIL':'1'},failed_tail=RuntimeError('boom'))
        self.assertEqual([frame['type'] for frame in frames],['session-report'])

    def test_pump_survives_a_broken_tail(self):
        source=(ROOT/'linux/ro-installer-session').read_text()
        # Collection is guarded inside the pump loop; nothing it raises escapes.
        self.assertRegex(source,r'try:tail\.add\(name,data\)\n\s+except Exception:pass')



class FailingProgramTests(unittest.TestCase):
    """Final review I2: the failing program is the last failed command of the
    stage the engine was in when it failed; probes and later cleanup never are."""
    def recorder(self,td):
        import observability_test as observed
        rec=observed.r.Recorder(directory=td+'/records',owner_uid=os.geteuid())
        self.addCleanup(rec.close)
        return rec
    def stage(self,rec,kind,stage,status='running'):
        self.assertTrue(rec.observe({'eventType':kind,'stageId':stage,'operationId':'stage.command','status':status,
                                     'durationMs':0,'exitCode':None,'errorCode':None}))
    def tail(self,*lines):
        tail=session.Tail()
        for line in lines:tail.add('stderr',line+'\n')
        return tail
    def supervisor(self,rec):
        sup=session.Supervisor.__new__(session.Supervisor)
        sup.recorder=rec;sup.failures=session.FailureRecord()
        return sup
    def note(self,sup,command,tail=None,status=1):
        session.note_failure(sup,command,status,tail)

    def test_cleanup_and_probes_after_a_failed_stage_are_not_the_cause(self):
        with tempfile.TemporaryDirectory(prefix='p4-final-i2-') as td:
            rec=self.recorder(td);sup=self.supervisor(rec)
            self.stage(rec,'stage.start',1);self.note(sup,'/usr/bin/blkid');self.stage(rec,'stage.end',1,'success')
            self.stage(rec,'stage.start',3)
            self.note(sup,'/usr/sbin/mkfs.btrfs',self.tail('ERROR: device busy'))
            self.note(sup,'/usr/bin/findmnt');self.note(sup,'test')
            self.stage(rec,'stage.end',3,'failed')
            self.note(sup,'/usr/bin/umount',self.tail('umount: target is busy'))   # engine finally, outside a stage
            self.assertEqual(sup.failed_tail,{'tool':'mkfs.btrfs','stage':3,'lines':['ERROR: device busy']})

    def test_engine_dying_inside_a_stage_uses_that_open_stage(self):
        with tempfile.TemporaryDirectory(prefix='p4-final-i2-') as td:
            rec=self.recorder(td);sup=self.supervisor(rec)
            self.stage(rec,'stage.start',4);self.note(sup,'mount',self.tail('mount: bad'))
            self.note(sup,'findmnt')
            self.assertEqual(sup.failed_tail['tool'],'mount');self.assertEqual(sup.failed_tail['stage'],4)

    def test_failure_that_was_not_a_command_has_no_program(self):
        with tempfile.TemporaryDirectory(prefix='p4-final-i2-') as td:
            rec=self.recorder(td);sup=self.supervisor(rec)
            self.stage(rec,'stage.start',2);self.note(sup,'sgdisk');self.stage(rec,'stage.end',2,'success')
            self.stage(rec,'stage.start',3);self.stage(rec,'stage.end',3,'failed')   # a verification, not a command
            self.note(sup,'umount')
            self.assertIsNone(sup.failed_tail)

    def test_last_started_stage_when_none_failed_or_is_open(self):
        with tempfile.TemporaryDirectory(prefix='p4-final-i2-') as td:
            rec=self.recorder(td);sup=self.supervisor(rec)
            self.stage(rec,'stage.start',5);self.note(sup,'rsync',self.tail('rsync: error'));self.stage(rec,'stage.end',5,'success')
            self.note(sup,'umount')
            self.assertEqual(sup.failed_tail['tool'],'rsync')

    def test_before_the_first_stage_the_last_failed_command_counts(self):
        with tempfile.TemporaryDirectory(prefix='p4-final-i2-') as td:
            rec=self.recorder(td);sup=self.supervisor(rec)
            self.note(sup,'/usr/bin/lsblk',self.tail('lsblk: bad'));self.note(sup,'findmnt')
            self.assertEqual(sup.failed_tail,{'tool':'lsblk','stage':None,'lines':['lsblk: bad']})

    # VM campaign 1: stage 8 failed on a check, not a command; the reason
    # never left the guest. The engine now reports it (op 'reason').
    def test_verification_failure_reports_the_engines_reason(self):
        with tempfile.TemporaryDirectory(prefix='kampanya1-') as td:
            rec=self.recorder(td);sup=self.supervisor(rec)
            self.stage(rec,'stage.start',7);self.note(sup,'efibootmgr',self.tail('warn'));self.stage(rec,'stage.end',7,'success')
            self.stage(rec,'stage.start',8)
            sup.failures.explain(8,['HATA: /dev/vda1 üzerinde 3 imza bulundu.','Yeni bölümlerde eski dosya sistemi imzası kalmış.'])
            self.stage(rec,'stage.end',8,'failed')
            self.note(sup,'umount',self.tail('umount: busy'))
            self.assertEqual(sup.failed_tail,{'tool':'ro-installer','stage':8,'lines':[
                'HATA: /dev/vda1 üzerinde 3 imza bulundu.','Yeni bölümlerde eski dosya sistemi imzası kalmış.']})

    def test_reason_follows_the_failed_commands_lines(self):
        with tempfile.TemporaryDirectory(prefix='kampanya1-') as td:
            rec=self.recorder(td);sup=self.supervisor(rec)
            self.stage(rec,'stage.start',8)
            self.note(sup,'chroot',self.tail(*[f'out {i}' for i in range(20)]))
            sup.failures.explain(8,['HATA: Kernel cmdline tutarsız.'])
            self.stage(rec,'stage.end',8,'failed')
            tail=sup.failed_tail
            self.assertEqual((tail['tool'],tail['stage'],len(tail['lines'])),('chroot',8,20))
            self.assertEqual(tail['lines'][-2:],['out 19','HATA: Kernel cmdline tutarsız.'])

    def test_reason_of_another_stage_is_not_the_cause(self):
        with tempfile.TemporaryDirectory(prefix='kampanya1-') as td:
            rec=self.recorder(td);sup=self.supervisor(rec)
            self.stage(rec,'stage.start',3);sup.failures.explain(3,['HATA: old']);self.stage(rec,'stage.end',3,'success')
            self.stage(rec,'stage.start',4);self.note(sup,'mount',self.tail('mount: bad'));self.stage(rec,'stage.end',4,'failed')
            self.assertEqual(sup.failed_tail,{'tool':'mount','stage':4,'lines':['mount: bad']})

    def test_without_a_stage_record_the_latest_reason_still_counts(self):
        record=session.FailureRecord()
        record.note('/usr/bin/umount',None,self.tail('umount: busy'))
        record.explain(8,['HATA: x'])
        self.assertEqual(record.result(),{'tool':'umount','stage':None,'lines':['umount: busy','HATA: x']})
        record.note('rsync',5,self.tail('rsync: e'))
        self.assertEqual(record.result(),{'tool':'ro-installer','stage':8,'lines':['HATA: x']})

    def test_reason_is_bounded_and_redacted(self):
        record=session.FailureRecord()
        for stage,lines in ((0,[]),(10,[]),(True,[]),('8',[]),(8,'x'),(8,['a']*11),(8,[1]),(8,None)):
            with self.assertRaises(RuntimeError):record.explain(stage,lines)
        self.assertIsNone(record.result())
        record.explain(8,['password=hunter2 x','a\nb','','y'*5000,'UUID=0f3c8a2e-9b1d-4c7e-a5f6-1234567890ab'])
        lines=record.result()['lines']
        self.assertEqual(lines[:3],['password=<redacted> x','a b','y'*200])
        self.assertNotIn('0f3c8a2e-9b1d',lines[3])

    def test_benign_probes_are_one_named_constant_and_never_recorded(self):
        self.assertEqual(session.BENIGN_FAILURE_TOOLS,frozenset(('test','findmnt')))
        record=session.FailureRecord()
        for command in ('test','/usr/bin/test','/usr/bin/findmnt'):record.note(command,3,None)
        self.assertIsNone(record.result())
        self.assertIsNone(record.result(3,True))


class RedactionScopeTests(unittest.TestCase):
    """Final review M4: disk serials, IP addresses and the host name are masked too."""
    TABLE=[
        ('/dev/disk/by-id/ata-Samsung_SSD_860_EVO_500GB_S3Z1NB0K123456A-part2 busy','/dev/disk/by-id/ata-Samsung_SSD_860_EVO_500GB_<serial>-part2 busy'),
        ('ls /dev/disk/by-id/nvme-WDC_WDS500G2B0C-00PXH0_1234567890AB','ls /dev/disk/by-id/nvme-WDC_WDS500G2B0C-00PXH0_<serial>'),
        ('/dev/disk/by-id/usb-SanDisk_Cruzer_Blade_4C530001234567-0:0-part1','/dev/disk/by-id/usb-SanDisk_Cruzer_Blade_<serial>-0:0-part1'),
        ('/dev/disk/by-id/wwn-0x5002538e40a1b2c3','/dev/disk/by-id/wwn-<uuid>'),
        ('E: ID_SERIAL=Samsung_SSD_S3Z1 ID_SERIAL_SHORT=S3Z1NB0K SERIAL="abc12"','E: ID_SERIAL=<serial> ID_SERIAL_SHORT=<serial> SERIAL="<serial>"'),
        ('Serial Number:    S3Z1NB0K123456A','Serial Number:    <serial>'),
        ('inet 192.168.1.23/24 brd 192.168.1.255','inet <ip>/24 brd <ip>'),
        ('ping 10.0.0.1.','ping <ip>.'),
        ('inet6 fe80::a00:27ff:fe4e:66a1%enp0s3/64','inet6 <ip>/64'),
        ('2001:0db8:0000:0000:0000:ff00:0042:8329 up','<ip> up'),
        ('2001:db8::8a2e:370:7334 and ::1','<ip> and <ip>'),
        ('hostname=myhost HOSTNAME: box1','hostname=<host> HOSTNAME: <host>'),
        ('Static hostname: myhost','Static hostname: <host>'),
        ('myhost login: x, myhost.lan, MYHOST','<host> login: x, <host>.lan, <host>'),
        # Negatives: versions, ranges, file systems, devices, times, paths.
        ('kernel 6.12.0 grub 2.0.1 v10.0.0.1 1.2.3.4.5 256.1.1.1','kernel 6.12.0 grub 2.0.1 v10.0.0.1 1.2.3.4.5 256.1.1.1'),
        ('partition 2: 2048-4095 overlaps','partition 2: 2048-4095 overlaps'),
        ('mkfs.ext4 /dev/sda2 at 12:34:56','mkfs.ext4 /dev/sda2 at 12:34:56'),
        ('std::string Pass 1: ok','std::string Pass 1: ok'),
        ('/boot/efi/EFI/myhost/grub.cfg /home2/myhost-data','/boot/efi/EFI/myhost/grub.cfg /home2/myhost-data'),
        ('myhostname is not myhost-2','myhostname is not myhost-2'),
    ]
    def test_table(self):
        import helper_v2_test
        helper=helper_v2_test.helper
        for raw,expected in self.TABLE:
            with self.subTest(raw=raw):
                self.assertEqual(session.redact_line(raw,host='myhost'),expected)
                self.assertEqual(helper.redact_line(raw,host='myhost'),expected)

    def test_host_name_rules(self):
        for name in ('','  ','ab','localhost','LOCALHOST.localdomain',None):
            self.assertIsNone(session.host_pattern(name),name)
        self.assertEqual(session.redact_line('box login',host='box'),'<host> login')
        self.assertEqual(session.redact_line('myhost login',host=''),'myhost login')
        # Read once at start, from the same source in both processes.
        import helper_v2_test
        self.assertEqual(session.own_host_name(),helper_v2_test.helper.own_host_name())
        with mock.patch.object(session.socket,'gethostname',return_value=''):
            with mock.patch.object(session.Path,'read_text',return_value='from-file\n'):
                self.assertEqual(session.own_host_name(),'from-file')
        with mock.patch.object(session.socket,'gethostname',side_effect=OSError):
            with mock.patch.object(session.Path,'read_text',side_effect=OSError):
                self.assertEqual(session.own_host_name(),'')

    def test_default_uses_the_name_read_at_start(self):
        with mock.patch.object(session,'_HOST',session.host_pattern('Box-7')):
            self.assertEqual(session.redact_line('box-7 says hi'),'<host> says hi')
        with mock.patch.object(session,'_HOST',None):
            self.assertEqual(session.redact_line('box-7 says hi'),'box-7 says hi')

    def test_new_patterns_stay_fast(self):
        hostile=['1.'*2048,':'*4096,'a:'*2048,'ab::'*1024,'/by-id/'+'a_'*2040,'1:'*2048,'SERIAL='*585,'hostname '*455,'fe80::'*682,'/by-id/x_'+'a.'*2000]
        started=time.monotonic()
        for line in hostile*3:session.redact_line(line,host='myhost')
        self.assertLess(time.monotonic()-started,2)


class FailureTailCodePointTests(unittest.TestCase):
    """Final review I1: lines are cut to 200 code points (not UTF-16 units)."""
    def test_astral_line_is_cut_to_200_code_points(self):
        tail=session.Tail();tail.add('stderr','rsync: '+'\U0001F600'*300+'\n')
        line=tail.lines()[0]
        self.assertEqual(len(line),200)
        self.assertGreater(len(line.encode('utf-16-le'))//2,200)


if __name__=='__main__':unittest.main(verbosity=2)
