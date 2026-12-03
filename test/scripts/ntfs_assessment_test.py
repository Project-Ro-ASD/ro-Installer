#!/usr/bin/env python3
"""Read-only NTFS admission and real child transport; never opens block devices."""
import copy
import fcntl
import json
import os
from pathlib import Path
import signal
import struct
import subprocess
import sys
import tempfile
import time
import unittest
from types import SimpleNamespace
from unittest import mock
import installer_helper_test as legacy

helper = legacy.helper


SECTOR = 512
SOURCE_SECTORS = 100 * 2**21  # 100 GiB


def snapshot():
    return {'logicalSectorBytes': SECTOR,
            'partitions': [{'number': 2, 'startSector': 2048, 'endSector': 2048 + SOURCE_SECTORS - 1}]}


def inspection():
    """The --check-fd shrink facts of a clean volume that fills its partition."""
    size = SOURCE_SECTORS * SECTOR
    return dict(deviceBytes=size, volumeBytes=size-4096+SECTOR, clusterBytes=4096, minimumBytes=50*1024**3,
                state='clean', inspectionFingerprint='c'*64)


class AssessmentTests(unittest.TestCase):
    def error(self, code, action, *args, **kwargs):
        with self.assertRaises(helper.HelperError) as raised: action(*args, **kwargs)
        self.assertEqual(raised.exception.code, code)
        self.assertNotIn('SECRET', str(raised.exception))

    def test_source_fd_is_readonly_exclusive_and_closed_after_identity_or_sector_failure(self):
        s=snapshot();source=s['partitions'][0];system=helper.System()
        with tempfile.TemporaryDirectory() as td:
            path=Path(td)/'source.img';path.write_bytes(b'fixture');opened=[]
            def descriptor(snapshot,binding,fd=None):
                if fd is not None:
                    opened.append(fd)
                    flags=fcntl.fcntl(fd,fcntl.F_GETFL)
                    self.assertEqual(flags & os.O_ACCMODE,os.O_RDONLY)
                    self.assertTrue(flags & os.O_NOFOLLOW)
                return str(path),'252:2'
            proxy=SimpleNamespace(**{name:getattr(os,name) for name in dir(os)})
            def open_source(node,flags):
                self.assertEqual(node,str(path))
                self.assertEqual(flags,os.O_RDONLY|os.O_EXCL|os.O_NOFOLLOW|os.O_CLOEXEC|os.O_NONBLOCK)
                return os.open(node,flags)
            proxy.open=open_source
            for sectors in [(512,512),(4096,), (512,4096)]:
                opened.clear()
                with mock.patch.object(helper,'os',proxy), \
                     mock.patch.object(helper,'manual_module',return_value=SimpleNamespace(partition_descriptor=descriptor)), \
                     mock.patch.object(helper,'fcntl',SimpleNamespace(ioctl=mock.Mock(side_effect=[struct.pack('=I',v) for v in sectors]))), \
                     mock.patch.object(system,'ntfs_worker',return_value=inspection()) as reader:
                    if len(sectors)==2 and sectors[-1]==512:self.assertEqual(system.inspect_ntfs(s,source),inspection())
                    else:self.error('AMBIGUOUS_TOPOLOGY',system.inspect_ntfs,s,source)
                    if sectors[0]!=512:reader.assert_not_called()
                for fd in opened:
                    with self.assertRaises(OSError):os.fstat(fd)
            with mock.patch.object(helper,'manual_module',return_value=SimpleNamespace(partition_descriptor=mock.Mock(side_effect=ValueError('SECRET')))):
                self.error('AMBIGUOUS_TOPOLOGY',system.inspect_ntfs,s,source)

    def test_check_fd_answer_is_facts_or_a_known_refusal(self):
        s=snapshot();source=s['partitions'][0];system=helper.System()
        def inspect(value):
            fake=SimpleNamespace(partition_descriptor=lambda snapshot,binding,fd=None:('/dev/null','1:3'))
            with mock.patch.object(helper,'manual_module',return_value=fake), \
                 mock.patch.object(helper,'fcntl',SimpleNamespace(ioctl=mock.Mock(return_value=struct.pack('=I',512)))), \
                 mock.patch.object(system,'ntfs_worker',return_value=value):
                return system.inspect_ntfs(s,source)
        self.assertEqual(inspect(inspection()),inspection())
        resumed=dict(inspection(),volumeBytes=50*1024**3+SECTOR,state='resumable')
        self.assertEqual(inspect(resumed),resumed)
        for reason in ('hibernated','dirty','unreadable'):
            self.assertEqual(inspect({'refusal':reason}),{'refusal':reason})
        for value in [{'refusal':'changed'},{'refusal':'SECRET'},dict(inspection(),schemaVersion=1),dict(inspection(),state='resumable'),
                      dict(inspection(),deviceBytes=1),dict(inspection(),clusterBytes=131072),{**inspection(),'refusal':'dirty'},None]:
            with self.subTest(value=value):self.error('AMBIGUOUS_TOPOLOGY',inspect,value)


class ChildTests(unittest.TestCase):
    error = AssessmentTests.error

    def run_child(self, body, timeout=2, after=None):
        with tempfile.TemporaryDirectory() as td:
            path=Path(td);(path/'source').write_bytes(b'fixture')
            script=path/'worker.py'
            script.write_text("import os,sys,json,fcntl,subprocess,time\n"
                "fd=int(sys.argv[2]);lease=int(os.environ['RO_INSTALLER_LEASE_FD'])\n"
                "assert os.getpid()==os.getpgrp() and fcntl.fcntl(fd,fcntl.F_GETFL)&os.O_ACCMODE==os.O_RDONLY\n"
                "assert set(os.environ)-{'LC_CTYPE'}=={'PATH','LC_ALL','HOME','RO_INSTALLER_LEASE_FD'}\n" + body)
            fd=os.open(path/'source',os.O_RDONLY);lease=os.open(path/'lease',os.O_CREAT|os.O_RDWR,0o600)
            fcntl.flock(lease,fcntl.LOCK_EX|fcntl.LOCK_NB)
            system=helper.System();system.lease_fd=lease
            try:
                with mock.patch.object(helper,'NTFS_ARGV',(sys.executable,'-I',str(script),'--check-fd')), \
                     mock.patch.object(helper,'NTFS_TIMEOUT',timeout):
                    result=system.ntfs_worker(fd,inspection()['deviceBytes'],512)
                if after:after(path)
                return result
            finally:
                os.close(fd);os.close(lease)
                # Children cannot retain the lease after normal/error cleanup.
                check=os.open(path/'lease',os.O_RDWR)
                try:
                    deadline=time.monotonic()+2
                    while True:
                        try:
                            fcntl.flock(check,fcntl.LOCK_EX|fcntl.LOCK_NB)
                            break
                        except BlockingIOError:
                            if time.monotonic()>=deadline:raise
                            time.sleep(0.01)
                finally:os.close(check)

    def test_real_pipes_fixed_environment_inherited_readonly_fd_and_lease(self):
        body='print('+repr(json.dumps(inspection()))+',flush=True)\n'
        self.assertEqual(self.run_child(body),inspection())

    def test_transport_refuses_nonzero_malformed_duplicate_overflow_and_timeout(self):
        for code,body in [('AMBIGUOUS_TOPOLOGY',"print('SECRET',file=sys.stderr);sys.exit(2)\n"),
                          ('AMBIGUOUS_TOPOLOGY',"print('SECRET')\n"),
                          ('AMBIGUOUS_TOPOLOGY',"print('{\"x\":1,\"x\":2}')\n"),
                          ('AMBIGUOUS_TOPOLOGY',"print('x'*4096)\n"),
                          ('SYSTEM_ERROR',"time.sleep(5)\n"),
                          ('SYSTEM_ERROR',"sys.stdout.close();sys.stderr.close();os.close(1);os.close(2);time.sleep(5)\n")]:
            self.error(code,self.run_child,body,0.1 if code=='SYSTEM_ERROR' else 2)

    def test_exited_leader_is_not_reaped_before_group_and_inherited_lease_cleanup(self):
        body = ("child=subprocess.Popen([sys.executable,'-I','-c','import time;time.sleep(20)'],"
                "stdin=subprocess.DEVNULL,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,pass_fds=(lease,))\n"
                "print("+repr(json.dumps(inspection()))+",flush=True)\n")
        events=[];real_killpg=os.killpg
        def killpg(pid,sig):
            events.append('group');return real_killpg(pid,sig)
        def spawn(*args,**kwargs):
            process=subprocess.Popen(*args,**kwargs)
            real_wait=process.wait
            def wait(*a,**kw):
                events.append('reap');return real_wait(*a,**kw)
            process.wait=wait
            return process
        proxy=SimpleNamespace(**{name:getattr(os,name) for name in dir(os)})
        proxy.killpg=killpg
        subprocess_proxy=SimpleNamespace(**{name:getattr(subprocess,name) for name in dir(subprocess)})
        subprocess_proxy.Popen=spawn
        with mock.patch.object(helper,'os',proxy),mock.patch.object(helper,'subprocess',subprocess_proxy):
            self.assertEqual(self.run_child(body),inspection())
        self.assertIn('group',events);self.assertIn('reap',events)
        self.assertLess(events.index('group'),events.index('reap'))

    def test_invalid_lease_is_refused_without_spawning(self):
        system=helper.System()
        with mock.patch.object(helper.subprocess,'Popen') as spawn:
            self.error('UNSAFE_LOCK',system.ntfs_worker,3,4096,512)
            spawn.assert_not_called()


if __name__ == '__main__':
    unittest.main()

