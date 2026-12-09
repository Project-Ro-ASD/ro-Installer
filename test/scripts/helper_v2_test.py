"""V1 compatibility and V2 report-only response; real pipes, synthetic engine."""
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest import mock
import installer_helper_test as legacy
import observability_test as observed

helper=legacy.helper
V2={**legacy.install_request(),'protocolVersion':2,'confirmedSystemsFingerprint':legacy.EMPTY_SYSTEMS_FINGERPRINT}
class V2Tests(legacy.ErrorAssertions,unittest.TestCase):
    def error(self,code,action,*args,**kwargs):
        with self.assertRaises(helper.HelperError) as raised:action(*args,**kwargs)
        self.assertEqual(raised.exception.code,code)

    def report(self):
        with tempfile.TemporaryDirectory(prefix='p0-04-report-') as td:
            rec=observed.r.Recorder(directory=td+'/records',owner_uid=os.geteuid())
            try:return rec.finish(8)
            finally:rec.close()
    def frame(self,report):return 'print('+repr(json.dumps({'protocolVersion':1,'type':'session-report','report':report}))+',flush=True)\n'
    def run_stub(self,body,version=2,events=None,language=None,copy_progress=False,confirmed_plan=None):
        data=legacy.install_request();data['protocolVersion']=version
        if version==2:data['confirmedSystemsFingerprint']=legacy.EMPTY_SYSTEMS_FINGERPRINT
        if language is not None:data['uiLanguage']=language
        if copy_progress:data['includeCopyProgress']=True
        if confirmed_plan is not None:data['confirmedPlan']=confirmed_plan
        request=helper.parse_request(json.dumps(data).encode(),version=version)
        system=legacy.FakeSystem();confirmed=helper.validate_device(system,request.disk)
        with tempfile.TemporaryDirectory(prefix='p0-04-v2-') as td:
            path=Path(td)/'engine.py';path.write_text(legacy.BackendBridgeTests.prefix+body)
            with mock.patch.object(helper,'BACKEND_ARGV',(sys.executable,'-I',str(path))):
                return helper.run_backend(request,confirmed,system,emit=(events.append if events is not None else lambda _:None))
    def test_confirmed_plan_cross_language_fixture_and_strict_request_scope(self):
        plan=json.loads((legacy.ROOT/'test/fixtures/approved_full_disk_plan_v1.json').read_text())
        self.assertEqual(plan,helper.full_disk_plan({'path':'/dev/vda',**legacy.install_request()['expectedDevice']}))
        data={**V2,'confirmedPlan':plan}
        self.assertEqual(helper.parse_request(json.dumps(data).encode(),2).confirmed_plan,plan)
        for version in [1]:
            self.error('INVALID_REQUEST',helper.parse_request,json.dumps({**data,'protocolVersion':version}).encode(),version=version)
        for wrong in [None,{},True,{**plan,'schemaVersion':1.0},{**plan,'diskSwap':0},{**plan,'espBytes':1},{**plan,'layoutVersion':1},{**plan,'bootBytes':1},{**plan,'bootFileSystem':'btrfs'},{k:v for k,v in plan.items() if k!='bootBytes'},{**plan,'extra':'sh'},
                      {**plan,'device':{**plan['device'],'diskSequence':99}},
                      {**plan,'storagePlan':{**plan['storagePlan'],'operations':plan['storagePlan']['operations'][:-1]}}]:
            self.error('INVALID_REQUEST',helper.parse_request,json.dumps({**data,'confirmedPlan':wrong}).encode(),version=2)
        for op in ['audit-live','probe-disk']:
            data={'protocolVersion':2,'operation':op,'confirmedPlan':plan}
            if op=='probe-disk':data['disk']='/dev/vda'
            self.error('INVALID_REQUEST',helper.parse_request,json.dumps(data).encode(),version=2)

    def test_plan_ready_gate_real_pipe_and_mismatch_rejection(self):
        plan=helper.full_disk_plan({'path':'/dev/vda',**legacy.install_request()['expectedDevice']})
        ready='print(json.dumps({"protocolVersion":1,"type":"ready","confirmedPlan":request["confirmedPlan"]}),flush=True)\ngate=json.loads(sys.stdin.readline())\nassert gate["confirmedPlan"]==request["confirmedPlan"]\n'
        body=ready+legacy.BackendBridgeTests.success
        self.assertEqual(self.run_stub(body,confirmed_plan=plan),{'installed':True})
        for invalid in [None,{**plan,'diskSwap':True}]:
            frame={'protocolVersion':1,'type':'ready','confirmedPlan':invalid}
            wrong='print('+repr(json.dumps(frame))+',flush=True)\n'
            self.error('BACKEND_ERROR',self.run_stub,wrong+legacy.BackendBridgeTests.success,confirmed_plan=plan)
        self.error('BACKEND_ERROR',self.run_stub,legacy.BackendBridgeTests.ready+legacy.BackendBridgeTests.success,confirmed_plan=plan)
        self.error('BACKEND_ERROR',helper.backend_message,json.dumps({'protocolVersion':1,'type':'ready','confirmedPlan':plan}).encode())
    def test_copy_progress_opt_in_is_v2_install_only_and_strict_boolean(self):
        data={**V2,'includeCopyProgress':True}
        self.assertTrue(helper.parse_request(json.dumps(data).encode(),2).include_copy_progress)
        for value in [False,None,1,'true',{},[]]:
            self.error('INVALID_REQUEST',helper.parse_request,json.dumps({**data,'includeCopyProgress':value}).encode(),version=2)
        self.error('INVALID_REQUEST',helper.parse_request,json.dumps({**legacy.install_request(),'includeCopyProgress':True}).encode(),version=1)
        for op in ['audit-live','probe-disk']:
            data={'protocolVersion':2,'operation':op,'includeCopyProgress':True}
            if op=='probe-disk':data['disk']='/dev/vda'
            self.error('INVALID_REQUEST',helper.parse_request,json.dumps(data).encode(),version=2)

    def test_copy_frame_types_limits_and_unknown_fields(self):
        frame={'protocolVersion':1,'type':'copy-progress','phase':'main','bytesProcessed':4096,'bytesPerSecond':1024,'etaSeconds':12}
        self.assertEqual(helper.backend_message(json.dumps(frame).encode(),allow_copy=True),frame)
        self.error('BACKEND_ERROR',helper.backend_message,json.dumps(frame).encode())
        for change in [{'bytesProcessed':True},{'bytesProcessed':-1},{'bytesProcessed':1.0},{'bytesProcessed':9007199254740992},{'bytesPerSecond':-1},{'bytesPerSecond':None},{'etaSeconds':True},{'etaSeconds':86401},{'phase':[]},{'path':'SECRET'}]:
            self.error('BACKEND_ERROR',helper.backend_message,json.dumps({**frame,**change}).encode(),allow_copy=True)

    def test_copy_progress_real_pipe_opt_in_order_and_legacy_rejection(self):
        frame={'protocolVersion':1,'type':'copy-progress','phase':'main','bytesProcessed':4096,'bytesPerSecond':1024,'etaSeconds':12}
        progress='print('+repr(json.dumps({'protocolVersion':1,'type':'progress','stage':5,'progress':0.42,'messageKey':'install_stage_file_copy'}))+',flush=True)\n'
        copy='print('+repr(json.dumps(frame))+',flush=True)\n'
        body=legacy.BackendBridgeTests.ready+progress+copy+legacy.BackendBridgeTests.success
        events=[]
        self.assertEqual(self.run_stub(body,events=events,copy_progress=True),{'installed':True})
        self.assertEqual([event for event in events if event['type']=='copy-progress'],[frame])
        self.error('BACKEND_ERROR',self.run_stub,body)
        self.error('BACKEND_ERROR',self.run_stub,copy+legacy.BackendBridgeTests.ready+legacy.BackendBridgeTests.success,copy_progress=True)
        backward='print('+repr(json.dumps({**frame,'bytesProcessed':1}))+',flush=True)\n'
        self.error('BACKEND_ERROR',self.run_stub,legacy.BackendBridgeTests.ready+progress+copy+backward+legacy.BackendBridgeTests.success,copy_progress=True)
    def test_language_hint_allowlist_and_scope(self):
        catalog=json.loads((legacy.ROOT/'assets/i18n/locales.json').read_text())
        self.assertEqual(helper.INSTALLER_UI_LANGUAGES,{row['code'] for row in catalog})
        for language in helper.INSTALLER_UI_LANGUAGES:
            data={**V2, 'uiLanguage':language}
            self.assertEqual(helper.parse_request(json.dumps(data).encode(),2).ui_language,language)
            data={**legacy.install_request(),'uiLanguage':language}
            self.error('INVALID_REQUEST',helper.parse_request,json.dumps(data).encode(),version=1)
        for language in [None,True,1,[],{},'', 'TR','tr_TR.UTF-8','tr\n','en;id','x'*9000]:
            data={**V2,'uiLanguage':language}
            self.error('INVALID_REQUEST',helper.parse_request,json.dumps(data).encode(),version=2)
        for operation in ['audit-live','probe-disk']:
            data={'protocolVersion':2,'operation':operation,'uiLanguage':'tr'}
            if operation=='probe-disk':data['disk']='/dev/vda'
            self.error('INVALID_REQUEST',helper.parse_request,json.dumps(data).encode(),version=2)

    def test_language_hint_crosses_real_backend_pipe_without_extra_fields(self):
        for language in ['tr','pt_BR','zh_CN']:
            body='assert request=='+repr({'protocolVersion':1,'operation':'install-full-disk','disk':'/dev/vda','expectedDevice':legacy.install_request()['expectedDevice'],'uiLanguage':language})+'\n'
            body+=legacy.BackendBridgeTests.ready+legacy.BackendBridgeTests.success
            self.assertEqual(self.run_stub(body,language=language),{'installed':True})
    def test_closed_gui_pipe_after_authorization_does_not_cancel_backend(self):
        read_fd,write_fd=os.pipe();os.close(read_fd)
        try:
            progress='print(json.dumps({"protocolVersion":1,"type":"progress","stage":5,"progress":0.5,"messageKey":"install_stage_file_copy"}),flush=True)\n'
            body=legacy.BackendBridgeTests.ready+progress+legacy.BackendBridgeTests.success+self.frame(self.report())
            # A closed GUI is represented by the actual EPIPE syscall, handled
            # by the same bounded public emitter used in helper.main.
            data=dict(V2)
            request=helper.parse_request(json.dumps(data).encode(),version=2)
            system=legacy.FakeSystem();device=helper.validate_device(system,request.disk)
            with tempfile.TemporaryDirectory() as td:
                path=Path(td)/'engine.py';path.write_text(legacy.BackendBridgeTests.prefix+body)
                with mock.patch.object(helper,'BACKEND_ARGV',(sys.executable,'-I',str(path))):
                    result=helper.run_backend(request,device,system,emit=lambda message:helper.emit_message(message,2,write_fd))
                self.assertEqual(result,{'installed':True})
        finally:os.close(write_fd)
    def test_saturated_gui_pipe_is_bounded_without_polling(self):
        read_fd,write_fd=os.pipe();os.set_blocking(write_fd,False)
        try:
            try:
                while True:os.write(write_fd,b'x'*4096)
            except BlockingIOError:pass
            self.assertFalse(helper.emit_message({'type':'result'},2,write_fd))
        finally:os.close(read_fd);os.close(write_fd)

    def test_explicit_version_strictness_and_no_new_operations(self):
        for version in [1,2]:
            data=V2 if version==2 else legacy.install_request()
            self.assertEqual(helper.parse_request(json.dumps(data).encode(),version=version).protocol_version,version)
            self.error('INVALID_REQUEST',helper.parse_request,json.dumps(data).encode(),version=3-version)
        for mutation in [{'protocolVersion':True},{'operation':'report-get'},{'operation':'session-list'},{'path':'/root/secret'}]:
            self.error('INVALID_REQUEST',helper.parse_request,json.dumps({**data,**mutation}).encode(),version=2)
    def test_v2_report_delivered_after_real_child_exit(self):
        events=[];report=self.report()
        body=legacy.BackendBridgeTests.ready+legacy.BackendBridgeTests.success+self.frame(report)
        self.assertEqual(self.run_stub(body,events=events),{'installed':True})
        self.assertEqual(events[-1]['status'],'available');self.assertEqual(events[-1]['report'],report)
    def test_v1_stays_strict_and_no_report_response_when_absent(self):
        body=legacy.BackendBridgeTests.ready+legacy.BackendBridgeTests.success
        events=[];self.run_stub(body,version=1,events=events);self.assertEqual(events,[])
        self.error('BACKEND_ERROR',self.run_stub,body+self.frame(self.report()),version=1)
    def test_missing_and_bad_report_body_do_not_flip_success(self):
        base=legacy.BackendBridgeTests.ready+legacy.BackendBridgeTests.success
        for suffix,status in [('', 'unavailable'),(self.frame({'stdout':'SECRET_SENTINEL'}),'invalid')]:
            events=[];self.assertEqual(self.run_stub(base+suffix,events=events),{'installed':True})
            self.assertEqual(events[-1]['status'],status);self.assertIsNone(events[-1]['report'])
            self.assertNotIn('SECRET_SENTINEL',json.dumps(events))
    def test_install_failure_keeps_report_before_terminal_error(self):
        events=[];body=legacy.BackendBridgeTests.ready+'print(json.dumps({"protocolVersion":1,"type":"result","ok":False,"code":"INSTALL_FAILED"}),flush=True)\n'+self.frame(self.report())
        self.error('INSTALL_FAILED',self.run_stub,body,events=events)
        self.assertEqual(events[-1]['status'],'available')
    def test_crash_can_report_but_never_succeed_without_engine_result(self):
        events=[];self.error('BACKEND_ERROR',self.run_stub,self.frame(self.report())+'sys.exit(9)\n',events=events)
        self.assertEqual(events[-1]['status'],'available')
    def test_duplicate_out_of_order_extra_and_oversize_frames_rejected(self):
        ready=legacy.BackendBridgeTests.ready;success=legacy.BackendBridgeTests.success;report=self.frame(self.report())
        cases=[ready+success+report+report,ready+report+success,ready+success+report+success,
            ready+success+'print("x"*9000,flush=True)\n',ready+success+'print("{",end="",flush=True)\n',
            ready+success+'print(json.dumps({"protocolVersion":1,"type":"session-report","report":None,"extra":True}),flush=True)\n']
        for body in cases:
            with self.subTest(body=body[-120:]):self.error('BACKEND_ERROR',self.run_stub,body)
    def test_fragmented_json_frame_is_not_report_loss(self):
        frame=json.dumps({'protocolVersion':1,'type':'session-report','report':self.report()})+'\n'
        body=legacy.BackendBridgeTests.ready+legacy.BackendBridgeTests.success+f'raw={frame!r}\nfor part in raw:sys.stdout.write(part);sys.stdout.flush()\n'
        events=[];self.run_stub(body,events=events);self.assertEqual(events[-1]['status'],'available')


WINDOWS={'kind':'windows','label':'Windows','disk':'/dev/sdb','partitionNumber':1,'partitionGuid':'aaaaaaaa-0000-4000-8000-000000000001',
         'espUuid':'1234-ABCD','loaderPath':'/EFI/Microsoft/Boot/bootmgfw.efi'}
def long_system(index,disk='/dev/nvme15n15'):
    name=('d%02d'%index)+'x'*29
    return {'kind':'linux','label':'Linux (EFI/%s)'%name,'disk':disk,'partitionNumber':4096-index,
            'partitionGuid':'%08x-0000-4000-8000-%012x'%(index,index),'espUuid':'F'*36,'loaderPath':'/EFI/%s/grubx64.efi'%name}


class LsblkDeadlineTests(unittest.TestCase):
    """VM fm7b: lsblk timed out at INSTALL_START right after a systems scan."""
    def run_lsblk(self,body,timeout=0.5):
        with tempfile.TemporaryDirectory() as td:
            script=Path(td)/'lsblk.py';count=Path(td)/'count'
            script.write_text('import json,sys,time\nfrom pathlib import Path\nc=Path(%r)\nn=int(c.read_text()) if c.exists() else 0\nc.write_text(str(n+1))\n'%str(count)+body)
            with mock.patch.object(helper,'LSBLK_ARGV',(sys.executable,'-I',str(script))),mock.patch.object(helper,'LSBLK_TIMEOUT',timeout):
                try:return helper.System().lsblk(),int(count.read_text())
                except helper.HelperError as error:return error,int(count.read_text())
    def test_deadline_and_one_retry(self):
        self.assertEqual((helper.LSBLK_TIMEOUT,helper.LSBLK_ATTEMPTS,helper.TOOL_TIMEOUT),(20,2,5))
    def test_a_timed_out_query_is_retried_once(self):
        value,runs=self.run_lsblk('if n==0:time.sleep(5)\nprint(json.dumps({"blockdevices":[]}))\n')
        self.assertEqual((value,runs),({'blockdevices':[]},2))
    def test_two_timeouts_fail(self):
        error,runs=self.run_lsblk('time.sleep(5)\n',timeout=0.3)
        self.assertIsInstance(error,helper.HelperError)
        self.assertEqual((error.code,error.message,runs),('SYSTEM_ERROR','Block topology query timed out.',2))
    def test_other_failures_are_not_retried(self):
        for body,code in [('sys.exit(2)\n','SYSTEM_ERROR'),('print("{")\n','AMBIGUOUS_TOPOLOGY')]:
            with self.subTest(body=body):
                error,runs=self.run_lsblk(body)
                self.assertIsInstance(error,helper.HelperError)
                self.assertEqual((error.code,runs),(code,1))


class SystemsBindingTests(unittest.TestCase):
    def error(self,code,action,*args,**kwargs):
        with self.assertRaises(helper.HelperError) as raised:action(*args,**kwargs)
        self.assertEqual(raised.exception.code,code);return raised.exception
    def probe(self,system,version=2,**extra):
        request=helper.parse_request(json.dumps({'protocolVersion':version,'operation':'probe-systems',**extra}).encode(),version)
        with mock.patch.object(helper.os,'geteuid',return_value=0),mock.patch.object(helper,'InstallerLock') as lock,mock.patch.object(helper,'run_backend') as backend:
            lock.return_value.__enter__.return_value.fd=123
            try:return helper.handle(request,system)
            finally:backend.assert_not_called();self.assertFalse(hasattr(system,'lease_fd'))
    def full(self,system,fingerprint=None,version=2):
        data=dict(V2) if version==2 else legacy.install_request()
        if version==2:data['confirmedSystemsFingerprint']=fingerprint or system.systems['systemsFingerprint']
        request=helper.parse_request(json.dumps(data).encode(),version)
        with mock.patch.object(helper.os,'geteuid',return_value=0),mock.patch.object(helper,'InstallerLock') as lock,mock.patch.object(helper,'run_backend',return_value={'installed':True}) as backend:
            lock.return_value.__enter__.return_value.fd=123
            result=helper.handle(request,system)
        self.assertEqual(result,{'installed':True});backend.assert_called_once()
        effective,device=backend.call_args.args[:2]
        return json.loads(helper.backend_payload(effective,device))
    def test_probe_systems_schema(self):
        system=legacy.FakeSystem();system.systems=legacy.systems_output([WINDOWS])
        result=self.probe(system)
        self.assertEqual(result,{'systems':[WINDOWS],'unreadable':[],'systemsFingerprint':system.systems['systemsFingerprint']})
        self.assertEqual(system.system_probes,[({'/dev/sda'},123)])
        self.error('INVALID_REQUEST',helper.parse_request,json.dumps({'protocolVersion':1,'operation':'probe-systems'}).encode(),1)
        with mock.patch.object(helper.os,'geteuid',return_value=0):
            self.error('INVALID_REQUEST',helper.handle,helper.Request('probe-systems'),system)
        system.supported=False
        with mock.patch.object(helper.os,'geteuid',return_value=0):self.error('UNSUPPORTED_PLATFORM',helper.handle,helper.Request('probe-systems',protocol_version=2),system)
    def test_probe_systems_rejects_extra_fields(self):
        for extra in [{'disk':'/dev/vda'},{'expectedDevice':V2['expectedDevice']},{'confirmedSystemsFingerprint':'a'*64},{'liveDisks':[]},{'argv':['sh']}]:
            self.error('INVALID_REQUEST',helper.parse_request,json.dumps({'protocolVersion':2,'operation':'probe-systems',**extra}).encode(),2)
        self.assertEqual(helper.parse_request(b'{"protocolVersion":2,"operation":"probe-systems"}',2),helper.Request('probe-systems',protocol_version=2))
    def test_probe_systems_never_trusts_worker_output(self):
        good=legacy.systems_output([WINDOWS],[{'disk':'/dev/sdc','partitionNumber':2}])
        bad=[dict(good,systemsFingerprint='0'*64),dict(good,extra=1),{k:v for k,v in good.items() if k!='unreadable'},dict(good,schemaVersion=True),
             legacy.systems_output([{**WINDOWS,'partitionNumber':True}]),legacy.systems_output([{**WINDOWS,'kind':'macos'}]),
             legacy.systems_output([{**WINDOWS,'loaderPath':'/EFI/../x.efi'}]),legacy.systems_output([{**WINDOWS,'label':'Win\ndows'}]),
             legacy.systems_output([{**WINDOWS,'extra':1}]),legacy.systems_output([{**WINDOWS,'disk':'/dev/sda'}]),
             legacy.systems_output([WINDOWS,WINDOWS]),legacy.systems_output([WINDOWS],[{'disk':'/dev/sdb','partitionNumber':1}]),
             legacy.systems_output([WINDOWS,{**WINDOWS,'loaderPath':'/EFI/ubuntu/shimx64.efi','espUuid':'9999-9999'}]),
             legacy.systems_output([long_system(i) for i in range(17)]),legacy.systems_output([],[{'disk':'/dev/sdc','partitionNumber':i+1} for i in range(17)]),
             legacy.systems_output([],[{'disk':'/dev/sdc','partitionNumber':1,'x':1}]),[],None]
        for value in bad:
            with self.subTest(value=value):
                system=legacy.FakeSystem();system.systems=value
                self.error('AMBIGUOUS_TOPOLOGY',self.probe,system)
        system=legacy.FakeSystem();system.systems=good;self.assertEqual(self.probe(system)['unreadable'],good['unreadable'])
    def test_real_worker_transport_limits_and_exit_codes(self):
        with tempfile.TemporaryDirectory() as td:
            script=Path(td)/'worker.py'
            def run(body,timeout=None,tool_timeout=None):
                lease=os.open(td,os.O_RDONLY)
                try:
                    script.write_text('import json,os,sys\nLEASE=%d\n'%lease+body)
                    with mock.patch.object(helper,'SYSTEMS_ARGV',(sys.executable,'-I',str(script))),mock.patch.object(helper,'SYSTEMS_TIMEOUT',timeout or helper.SYSTEMS_TIMEOUT), \
                         mock.patch.object(helper,'TOOL_TIMEOUT',tool_timeout or helper.TOOL_TIMEOUT):
                        system=helper.System();system.lease_fd=lease
                        return system.probe_systems({'/dev/sdb','/dev/sda'})
                finally:os.close(lease)
            good=legacy.systems_output([WINDOWS])
            value=run('assert sys.argv[1:]==[\'["/dev/sda","/dev/sdb"]\'],sys.argv\nos.fstat(LEASE)\nassert dict(os.environ)=={"PATH":"/usr/sbin:/usr/bin","LC_ALL":"C","HOME":"/root"},dict(os.environ)\nprint('+repr(json.dumps(good))+')\n')
            self.assertEqual(value,good)
            self.assertEqual(helper.SYSTEMS_ARGV,('/usr/bin/unshare','--mount','--propagation','private','/usr/bin/python3','-I','/usr/libexec/ro_installer_systems.py','--probe'))
            self.error('AMBIGUOUS_TOPOLOGY',run,'sys.exit(3)\n')
            self.error('SYSTEM_ERROR',run,'sys.exit(2)\n')
            self.error('SYSTEM_ERROR',run,'import time;time.sleep(5)\n',timeout=0.3)
            # The worker has its own deadline; the short tool deadline never applies to it.
            self.assertEqual((helper.SYSTEMS_TIMEOUT,helper.TOOL_TIMEOUT),(30,5))
            self.assertEqual(run('import time;time.sleep(0.4)\nprint('+repr(json.dumps(good))+')\n',tool_timeout=0.05),good)
            self.error('AMBIGUOUS_TOPOLOGY',run,'sys.stdout.write("x"*(1024*1024+10))\n')
            self.error('AMBIGUOUS_TOPOLOGY',run,'print("{")\n')
            self.error('AMBIGUOUS_TOPOLOGY',run,'print(\'{"a":1,"a":2}\')\n')
    def test_install_requires_systems_fingerprint(self):
        import free_space_install_test as free,replace_install_test as replace,shrink_install_test as shrink
        for data in [dict(V2),free.public_request(),replace.install_request(replace.System()),shrink.install_request(shrink.System())]:
            data={**data,'confirmedSystemsFingerprint':legacy.EMPTY_SYSTEMS_FINGERPRINT}
            self.assertEqual(helper.parse_request(json.dumps(data).encode(),2).systems_fingerprint,legacy.EMPTY_SYSTEMS_FINGERPRINT)
            missing={k:v for k,v in data.items() if k!='confirmedSystemsFingerprint'}
            self.error('INVALID_REQUEST',helper.parse_request,json.dumps(missing).encode(),2)
            for wrong in ['A'*64,'a'*63,'a'*65,None,1,True,[],{}]:
                self.error('INVALID_REQUEST',helper.parse_request,json.dumps({**data,'confirmedSystemsFingerprint':wrong}).encode(),2)
        self.assertIsNone(helper.parse_request(json.dumps(legacy.install_request()).encode(),1).systems_fingerprint)
        self.error('INVALID_REQUEST',helper.parse_request,json.dumps({**legacy.install_request(),'confirmedSystemsFingerprint':'a'*64}).encode(),1)
        for op in ['probe-disk','probe-free-space']:
            self.error('INVALID_REQUEST',helper.parse_request,json.dumps({'protocolVersion':2,'operation':op,'disk':'/dev/vda','confirmedSystemsFingerprint':'a'*64}).encode(),2)
    def test_install_rejects_changed_systems_fingerprint(self):
        import free_space_install_test as free,replace_install_test as replace,shrink_install_test as shrink
        for data,system in [(dict(V2),legacy.FakeSystem()),(free.public_request(),free.System()),
                            ({**replace.install_request(replace.System()),'confirmedSystemsFingerprint':legacy.EMPTY_SYSTEMS_FINGERPRINT},replace.System()),
                            ({**shrink.install_request(shrink.System()),'confirmedSystemsFingerprint':legacy.EMPTY_SYSTEMS_FINGERPRINT},shrink.System())]:
            with self.subTest(operation=data['operation']):
                system.systems=legacy.systems_output([WINDOWS])
                system.gpt_snapshot=mock.Mock(side_effect=AssertionError('GPT admission before systems binding'))
                request=helper.parse_request(json.dumps(data).encode(),2)
                with mock.patch.object(helper.os,'geteuid',return_value=0),mock.patch.object(helper,'InstallerLock') as lock, \
                     mock.patch.object(helper,'run_backend') as backend,mock.patch.object(helper,'validate_device',side_effect=AssertionError('device admission first')):
                    lock.return_value.__enter__.return_value.fd=123
                    self.error('DEVICE_CHANGED',helper.handle,request,system)
                    backend.assert_not_called();system.gpt_snapshot.assert_not_called()
                self.assertEqual(len(system.system_probes),1);self.assertFalse(hasattr(system,'lease_fd'))
    def test_linux_shrink_binds_the_systems_scan(self):
        import shrink_install_test as shrink
        # An ext4 confirmation is refused before any GPT admission when the scan changed.
        system=shrink.linux_system('ext4');data=shrink.install_request(system,shrink.linux_plan(system,'ext4'))
        self.assertEqual(helper.parse_request(json.dumps(data).encode(),2).shrink_choices['fileSystem'],'ext4')
        system.systems=legacy.systems_output([WINDOWS])
        system.gpt_snapshot=mock.Mock(side_effect=AssertionError('GPT admission before systems binding'))
        with mock.patch.object(helper.os,'geteuid',return_value=0),mock.patch.object(helper,'InstallerLock') as lock, \
             mock.patch.object(helper,'run_backend') as backend:
            lock.return_value.__enter__.return_value.fd=123
            self.error('DEVICE_CHANGED',helper.handle,helper.parse_request(json.dumps(data).encode(),2),system)
            backend.assert_not_called();system.gpt_snapshot.assert_not_called()
        # The old four-key shrink identity (no fileSystem) is not a v2 request any more.
        request=shrink.validate_request(shrink.linux_system('ext4'),fs='ext4');del request['shrink']['fileSystem']
        self.error('INVALID_REQUEST',helper.parse_request,json.dumps(request).encode(),2)
        # describe-shrink-candidates scans systems once, under the lease, without the live medium disks.
        system=shrink.linux_system('btrfs')
        with mock.patch.object(helper.os,'geteuid',return_value=0),mock.patch.object(helper,'InstallerLock') as lock:
            lock.return_value.__enter__.return_value.fd=123
            helper.handle(helper.parse_request(json.dumps(shrink.describe_request(system.snapshot)).encode(),2),system)
        self.assertEqual(system.system_probes,[({'/dev/sda'},123)])
    def test_full_disk_drops_target_disk_systems(self):
        system=legacy.FakeSystem();on_target={**WINDOWS,'disk':'/dev/vda','partitionGuid':'bbbbbbbb-0000-4000-8000-000000000002'}
        system.systems=legacy.systems_output([on_target,WINDOWS])
        payload=self.full(system)
        self.assertEqual(payload['retainedSystems'],[WINDOWS]);self.assertEqual(payload['bootMenu'],'visible')
        self.assertEqual(system.system_probes,[({'/dev/sda'},123)])
        # v1 carries no confirmation but still scans; only menu visibility/retention follows the scan.
        system=legacy.FakeSystem();system.systems=legacy.systems_output([on_target,WINDOWS])
        payload=self.full(system,version=1)
        self.assertEqual((payload['retainedSystems'],payload['bootMenu']),([WINDOWS],'visible'));self.assertEqual(len(system.system_probes),1)
        self.assertEqual(helper.retained_systems(system.systems,'full','/dev/vda'),[WINDOWS])
        self.assertEqual(helper.retained_systems(system.systems,'free_space','/dev/vda'),[on_target,WINDOWS])
        self.assertEqual(helper.retained_systems(system.systems,'manual','/dev/vda'),[on_target,WINDOWS])
        self.assertEqual(helper.retained_systems(system.systems,'shrink','/dev/vda'),[on_target,WINDOWS])
        self.assertRaises(ValueError,helper.retained_systems,system.systems,'other','/dev/vda')
    def test_boot_menu_hidden_only_when_nothing_retained_or_unreadable(self):
        cases=[(legacy.systems_output(),[],'hidden'),
               (legacy.systems_output([{**WINDOWS,'disk':'/dev/vda'}]),[],'hidden'),
               (legacy.systems_output([WINDOWS]),[WINDOWS],'visible'),
               (legacy.systems_output([],[{'disk':'/dev/sdc','partitionNumber':1}]),[],'visible'),
               (legacy.systems_output([],[{'disk':'/dev/vda','partitionNumber':1}]),[],'hidden'),
               (legacy.systems_output([],[{'disk':'/dev/vda','partitionNumber':1},{'disk':'/dev/sdc','partitionNumber':1}]),[],'visible')]
        for scan,retained,menu in cases:
            with self.subTest(menu=menu,scan=scan):
                system=legacy.FakeSystem();system.systems=scan
                payload=self.full(system)
                self.assertEqual((payload['retainedSystems'],payload['bootMenu']),(retained,menu))
    def test_boot_menu_keeps_target_disk_unreadable_outside_full_mode(self):
        scan=legacy.systems_output([],[{'disk':'/dev/vda','partitionNumber':1}])
        request=helper.Request('install-free-space','/dev/vda',protocol_version=2)
        self.assertEqual(helper.bind_retained(request,scan,'free_space').boot_menu,'visible')
        self.assertEqual(helper.bind_retained(request,scan,'manual').boot_menu,'visible')
        self.assertEqual(helper.bind_retained(request,scan,'shrink').boot_menu,'visible')
        self.assertEqual(helper.bind_retained(request,scan,'full').boot_menu,'hidden')
    def test_only_live_medium_disks_are_excluded_from_scan(self):
        system=legacy.FakeSystem()
        system.add_child(system.data['blockdevices'][0],'/dev/vda1','252:1',mount='/mnt/data')
        self.probe(system)
        self.assertEqual(system.system_probes[0][0],{'/dev/sda'})
        self.assertIn('252:0',helper.Topology(system).protected_devices())
        kiwi=legacy.KiwiLiveSystem();self.probe(kiwi)
        self.assertEqual(kiwi.system_probes[0][0],set())  # ISO on sr0; zram swap is not the medium.
        kiwi=legacy.KiwiLiveSystem();kiwi.loop_devices['7:0']='253:0'
        kiwi.mountinfo+='36 31 253:0 / /media/source ro - ext4 /dev/vda ro\n'
        scan=self.probe(kiwi);self.assertEqual(kiwi.system_probes[0][0],set())  # internal: scanned, never trusted as complete
        self.assertEqual(scan['unreadable'],[{'disk':'/dev/vda','partitionNumber':1}])
        kiwi=legacy.KiwiLiveSystem();kiwi.mountinfo+='36 31 253:0 / /mnt/data rw - ext4 /dev/vda rw\n'
        self.probe(kiwi);self.assertEqual(kiwi.system_probes[0][0],set())
    def internal(self,system):
        system.infos['8:0']['path']='/sys/devices/pci0000:00/ata1/block/sda';return system
    def test_live_iso_on_an_internal_disk_keeps_the_menu_visible(self):
        # Ventoy or a loop-mounted ISO on a built-in disk: its own systems are scanned,
        # and the menu stays visible even if nothing is found.
        system=self.internal(legacy.FakeSystem());scan=self.probe(system)
        self.assertEqual(system.system_probes[0][0],set())
        self.assertEqual(scan['unreadable'],[{'disk':'/dev/sda','partitionNumber':1}])
        self.assertEqual(scan['systemsFingerprint'],legacy.systems_worker.fingerprint([],scan['unreadable']))
        for mode in ('full','free_space','manual'):
            request=helper.Request('install-full-disk','/dev/vda',protocol_version=2)
            self.assertEqual(helper.bind_retained(request,scan,mode).boot_menu,'visible')
        payload=self.full(self.internal(legacy.FakeSystem()),fingerprint=scan['systemsFingerprint'])
        self.assertEqual((payload['retainedSystems'],payload['bootMenu']),([],'visible'))
        windows={**WINDOWS,'disk':'/dev/sda'}
        system=self.internal(legacy.FakeSystem());system.systems=legacy.systems_output([windows])
        payload=self.full(system,fingerprint=self.probe(system)['systemsFingerprint'])
        self.assertEqual((payload['retainedSystems'],payload['bootMenu']),([windows],'visible'))
        # Already reported as unreadable: no second row. The confirmation is bound to the row.
        system=self.internal(legacy.FakeSystem());system.systems=legacy.systems_output([],[{'disk':'/dev/sda','partitionNumber':3}])
        self.assertEqual(self.probe(system)['unreadable'],[{'disk':'/dev/sda','partitionNumber':3}])
        system=self.internal(legacy.FakeSystem())
        with self.assertRaises(helper.HelperError) as caught:self.full(system,fingerprint=legacy.systems_output()['systemsFingerprint'])
        self.assertEqual(caught.exception.code,'DEVICE_CHANGED')
        system=self.internal(legacy.FakeSystem())
        system.systems=legacy.systems_output([],[{'disk':'/dev/sdc','partitionNumber':i+1} for i in range(16)])
        self.error('AMBIGUOUS_TOPOLOGY',self.probe,system)
    def test_removable_live_medium_is_neither_scanned_nor_forces_the_menu(self):
        for usb,rm in ((True,False),(False,True),(True,True)):
            system=legacy.FakeSystem()
            system.infos['8:0']['path']='/sys/devices/pci/'+('usb2/2-1/' if usb else 'ata1/')+'block/sda'
            next(d for d in system.data['blockdevices'] if d['name']=='/dev/sda')['rm']=rm
            scan=self.probe(system)
            self.assertEqual((system.system_probes[0][0],scan['unreadable']),({'/dev/sda'},[]))
    def test_oversized_inventory_and_systems_fail_before_backend_start(self):
        import copy,free_space_install_test as free
        f=free.fixture();snapshot=copy.deepcopy(f['snapshot']);row=snapshot['partitions'][0]
        snapshot['partitions']=[dict(row,number=i+1) for i in range(30)]
        request=helper.parse_request(json.dumps(free.public_request()).encode(),2)
        request=helper.dataclasses.replace(request,confirmed_plan=f['approval'],source_snapshot=snapshot)
        system=free.System();device=helper.validate_device(system,'/dev/vda')
        self.assertLessEqual(len(helper.backend_payload(helper.bind_retained(request,legacy.systems_output(),'free_space'),device)),helper.MAX_MESSAGE_BYTES)
        effective=helper.bind_retained(request,legacy.systems_output([long_system(i) for i in range(4)]),'free_space')
        with mock.patch.object(helper.subprocess,'Popen') as spawn:
            error=self.error('INVALID_REQUEST',helper.run_backend,effective,device,system,lambda _:None)
            spawn.assert_not_called()
        self.assertEqual(error.message,'Too many partitions and detected systems for one installation.')
    def test_payload_with_16_systems_fits_message_limit(self):
        import free_space_install_test as free
        systems=[long_system(i) for i in range(16)]
        unreadable=[{'disk':'/dev/nvme14n14','partitionNumber':4096-i} for i in range(16)]
        scan=legacy.systems_output(systems,unreadable)
        sizes={}
        system=legacy.FakeSystem();system.systems=scan
        data={**V2,'confirmedSystemsFingerprint':scan['systemsFingerprint'],'uiLanguage':'pt_BR','includeCopyProgress':True}
        request=helper.parse_request(json.dumps(data).encode(),2)
        with mock.patch.object(helper.os,'geteuid',return_value=0),mock.patch.object(helper,'InstallerLock'),mock.patch.object(helper,'run_backend',return_value={'installed':True}) as backend:
            helper.handle(request,system);sizes['full']=helper.backend_payload(*backend.call_args.args[:2])
        for module,data,system in [(free,free.public_request(),free.System())]:
            system.systems=scan
            data={**data,'confirmedSystemsFingerprint':scan['systemsFingerprint'],'uiLanguage':'pt_BR','includeCopyProgress':True}
            with mock.patch.object(helper.os,'geteuid',return_value=0),mock.patch.object(helper,'InstallerLock'),mock.patch.object(helper,'run_backend',return_value={'installed':True}) as backend, \
                 mock.patch.object(helper.uuid,'uuid4',side_effect=[helper.uuid.UUID(int=n) for n in (1,2,3)]):
                helper.handle(helper.parse_request(json.dumps(data).encode(),2),system)
                sizes[data['operation'],data['confirmedPlan']['boot'].get('source')]=helper.backend_payload(*backend.call_args.args[:2])
        for operation,encoded in sizes.items():
            with self.subTest(operation=operation,size=len(encoded)):
                self.assertLessEqual(len(encoded),helper.MAX_MESSAGE_BYTES)
                value=json.loads(encoded);self.assertEqual(value['retainedSystems'],systems);self.assertEqual(value['bootMenu'],'visible')
        # The public probe response also fits one bounded result frame.
        system=legacy.FakeSystem();system.systems=scan
        response={'protocolVersion':2,'operation':'probe-systems','ok':True,**self.probe(system),'type':'result'}
        self.assertLessEqual(len(json.dumps(response,separators=(',',':')))+1,helper.MAX_MESSAGE_BYTES)


READY=legacy.BackendBridgeTests.ready
FAILED='print(json.dumps({"protocolVersion":1,"type":"result","ok":False,"code":"INSTALL_FAILED"}),flush=True)\n'
STAGE3='print(json.dumps({"protocolVersion":1,"type":"progress","stage":3,"progress":0.3,"messageKey":"install_stage_formatting"}),flush=True)\n'
def tail_frame(tool='mkfs.btrfs',stage=3,lines=('ERROR: device busy',),**extra):
    return {'protocolVersion':1,'type':'failure-tail','tool':tool,'stage':stage,'lines':list(lines),**extra}
def emit_line(frame):return 'print('+repr(json.dumps(frame))+',flush=True)\n'
def detail(untouched,tool=None,stage=None,lines=()):
    return {'protocolVersion':1,'type':'failure-detail','untouched':untouched,'tool':tool,'stage':stage,'lines':list(lines)}


class FailureDetailTests(legacy.ErrorAssertions,unittest.TestCase):
    """Task 6: opt-in failure tail relayed as one failure-detail frame."""
    error=V2Tests.error;report=V2Tests.report;frame=V2Tests.frame
    def run_tail(self,body,flag=True,events=None,copy_progress=False):
        data={**V2}
        if flag:data['includeFailureTail']=True
        if copy_progress:data['includeCopyProgress']=True
        request=helper.parse_request(json.dumps(data).encode(),version=2)
        system=legacy.FakeSystem();confirmed=helper.validate_device(system,request.disk)
        with tempfile.TemporaryDirectory(prefix='p4-06-') as td:
            path=Path(td)/'engine.py';path.write_text(legacy.BackendBridgeTests.prefix+'import os\n'+body)
            with mock.patch.object(helper,'BACKEND_ARGV',(sys.executable,'-I',str(path))):
                return helper.run_backend(request,confirmed,system,emit=(events.append if events is not None else lambda _:None))
    def details(self,events):return [e for e in events if e['type']=='failure-detail']

    def test_opt_in_is_v2_install_only_and_strictly_true(self):
        self.assertTrue(helper.parse_request(json.dumps({**V2,'includeFailureTail':True}).encode(),2).include_failure_tail)
        self.assertFalse(helper.parse_request(json.dumps(V2).encode(),2).include_failure_tail)
        for value in [False,None,1,'true',{},[]]:
            self.error('INVALID_REQUEST',helper.parse_request,json.dumps({**V2,'includeFailureTail':value}).encode(),version=2)
        self.error('INVALID_REQUEST',helper.parse_request,json.dumps({**legacy.install_request(),'includeFailureTail':True}).encode(),version=1)
        for op in ['audit-live','probe-disk','probe-systems']:
            data={'protocolVersion':2,'operation':op,'includeFailureTail':True}
            if op=='probe-disk':data['disk']='/dev/vda'
            self.error('INVALID_REQUEST',helper.parse_request,json.dumps(data).encode(),version=2)

    def test_child_env_carries_the_flag_only_when_opted_in(self):
        for flag in [True,False]:
            with self.subTest(flag=flag):
                body='assert os.environ.get("RO_INSTALLER_FAILURE_TAIL")=='+repr('1' if flag else None)+'\nassert os.environ.get("RO_INSTALLER_SESSION_REPORT")=="2"\n'
                self.assertEqual(self.run_tail(body+READY+legacy.BackendBridgeTests.success,flag=flag),{'installed':True})

    def test_backend_failure_tail_validation_is_strict_and_opt_in(self):
        frame=tail_frame()
        self.assertEqual(helper.backend_message(json.dumps(frame).encode(),allow_report=True,allow_tail=True),frame)
        self.assertEqual(helper.backend_message(json.dumps(tail_frame(tool='tool',stage=None,lines=[])).encode(),allow_tail=True)['stage'],None)
        self.error('BACKEND_ERROR',helper.backend_message,json.dumps(frame).encode(),allow_report=True)
        bad=[{'tool':None},{'tool':''},{'tool':'a'*65},{'tool':'mkfs btrfs'},{'tool':'../sh'},{'tool':1},
             {'stage':10},{'stage':-1},{'stage':True},{'stage':3.0},{'stage':'3'},
             {'lines':None},{'lines':'x'},{'lines':['x']*21},{'lines':['x'*201]},{'lines':[1]},{'lines':[None]},{'extra':1}]
        for change in bad:
            with self.subTest(change=change):
                self.error('BACKEND_ERROR',helper.backend_message,json.dumps({**frame,**change}).encode(),allow_tail=True)
        for missing in ['tool','stage','lines']:
            self.error('BACKEND_ERROR',helper.backend_message,json.dumps({k:v for k,v in frame.items() if k!=missing}).encode(),allow_tail=True)
        self.error('BACKEND_ERROR',helper.backend_message,json.dumps({**frame,'protocolVersion':2}).encode(),allow_tail=True)

    def test_no_flag_never_yields_failure_detail_even_on_failure(self):
        for body in [READY+STAGE3+FAILED+self.frame(self.report()),'sys.exit(1)\n',READY+'sys.exit(3)\n']:
            with self.subTest(body=body[-60:]):
                events=[]
                with self.assertRaises(helper.HelperError):self.run_tail(body,flag=False,events=events)
                self.assertEqual(self.details(events),[])
        # An unrequested failure-tail from the backend is a protocol error.
        events=[];self.error('BACKEND_ERROR',self.run_tail,READY+FAILED+emit_line(tail_frame())+self.frame(self.report()),flag=False,events=events)
        self.assertEqual(self.details(events),[])

    def test_failure_after_gate_relays_tail_before_session_report(self):
        events=[]
        body=READY+STAGE3+FAILED+emit_line(tail_frame(lines=['wipe 0f3c8a2e-9b1d-4c7e-a5f6-1234567890ab','password=hunter2','ERROR: device busy']))+self.frame(self.report())
        self.error('INSTALL_FAILED',self.run_tail,body,events=events)
        self.assertEqual([e['type'] for e in events],['progress','failure-detail','session-report'])
        self.assertEqual(events[1],detail(False,'mkfs.btrfs',3,['wipe <uuid>','password=<redacted>','ERROR: device busy']))

    def test_failure_after_gate_without_tail_is_not_untouched(self):
        for body in [READY+STAGE3+FAILED+self.frame(self.report()),READY+'sys.exit(5)\n',READY+'print("{",flush=True)\n']:
            with self.subTest(body=body[-50:]):
                events=[]
                with self.assertRaises(helper.HelperError):self.run_tail(body,events=events)
                self.assertEqual(self.details(events),[detail(False)])
                self.assertEqual(events[-1]['type'],'session-report')

    def test_failure_before_gate_is_untouched(self):
        events=[];body=emit_line(tail_frame(tool='lsblk',stage=1,lines=['lsblk: bad']))+'sys.exit(1)\n'
        self.error('BACKEND_ERROR',self.run_tail,body,events=events)
        self.assertEqual(self.details(events),[detail(True,'lsblk',1,['lsblk: bad'])])
        self.assertEqual([e['type'] for e in events],['failure-detail','session-report'])
        # A protocol error before the gate stops the backend at once.
        events=[];self.error('BACKEND_ERROR',self.run_tail,'print("nope",flush=True)\nimport time\ntime.sleep(30)\n',events=events)
        self.assertEqual(self.details(events),[detail(True)])

    def test_success_emits_no_failure_detail(self):
        events=[];report=self.report()
        body=READY+STAGE3+legacy.BackendBridgeTests.success+self.frame(report)
        self.assertEqual(self.run_tail(body,events=events),{'installed':True})
        self.assertEqual(self.details(events),[])

    def test_duplicate_late_and_oversize_tails_are_backend_errors(self):
        tail=emit_line(tail_frame());report=self.frame(self.report())
        for body in [READY+FAILED+tail+tail+report,READY+FAILED+report+tail,
                     READY+FAILED+emit_line(tail_frame(lines=['x'*201]))+report,
                     READY+FAILED+emit_line(tail_frame(lines=['x']*21))+report]:
            with self.subTest(body=body[-80:]):
                events=[]
                self.error('BACKEND_ERROR',self.run_tail,body,events=events)
                self.assertEqual(len(self.details(events)),1)
                self.assertFalse(self.details(events)[0]['untouched'])

    def test_relayed_frame_stays_under_the_public_line_limit(self):
        lines=['password '+'\U0001F600'*150]*20
        frame=tail_frame(lines=[l[:200] for l in lines])
        while len(json.dumps(frame))>7000:frame['lines']=frame['lines'][1:]
        events=[];self.error('INSTALL_FAILED',self.run_tail,READY+FAILED+emit_line(frame),events=events)
        relayed=self.details(events)[0]
        self.assertLessEqual(len(json.dumps(dict(relayed,protocolVersion=2),separators=(',',':')))+1,helper.MAX_MESSAGE_BYTES)
        self.assertTrue(all(len(l)<=200 for l in relayed['lines']))

    # main(): the single place an install operation's error result is written.
    def run_main(self,data,handle):
        frames=[];previous=sys.dont_write_bytecode
        self.addCleanup(setattr,sys,'dont_write_bytecode',previous)
        record=lambda message,version,fd:frames.append(dict(message,protocolVersion=version)) or True
        with mock.patch.object(helper,'read_request',return_value=json.dumps(data).encode()), \
             mock.patch.object(helper,'handle',side_effect=handle),mock.patch.object(helper,'System',legacy.FakeSystem), \
             mock.patch.object(helper,'emit_message',side_effect=record),mock.patch.object(helper.signal,'signal'), \
             mock.patch.object(helper.os,'chdir'),mock.patch.object(helper.os,'umask'),mock.patch.dict(helper.os.environ), \
             mock.patch.object(helper.sys,'argv',['ro-installer-helper','--protocol=2']), \
             mock.patch.object(helper.sys,'stdout',mock.Mock(fileno=lambda:1)),mock.patch.object(helper.sys,'stdin',mock.Mock(fileno=lambda:0)):
            status=helper.main()
        return status,frames
    def backend_handle(self,body):
        def handle(request,system,emit):
            confirmed=helper.validate_device(system,request.disk)
            with tempfile.TemporaryDirectory(prefix='p4-06-main-') as td:
                path=Path(td)/'engine.py';path.write_text(legacy.BackendBridgeTests.prefix+body)
                with mock.patch.object(helper,'BACKEND_ARGV',(sys.executable,'-I',str(path))):
                    return helper.run_backend(request,confirmed,system,emit)
        return handle

    def test_admission_failure_emits_untouched_detail_before_error_result(self):
        for code in ['DEVICE_CHANGED','UNSAFE_DEVICE','INVALID_REQUEST','BUSY']:
            with self.subTest(code=code):
                status,frames=self.run_main({**V2,'includeFailureTail':True},lambda *a:helper.fail(code,'x'))
                self.assertEqual([f['type'] for f in frames],['failure-detail','result'])
                self.assertEqual(frames[0],{**detail(True),'protocolVersion':2})
                self.assertEqual(frames[1]['error']['code'],code);self.assertEqual(status,helper.EXIT_CODES[code])
        def crash(*_):raise RuntimeError('boom')
        status,frames=self.run_main({**V2,'includeFailureTail':True},crash)
        self.assertEqual([f['type'] for f in frames],['failure-detail','result']);self.assertTrue(frames[0]['untouched'])

    def test_admission_failure_without_flag_or_on_read_operations_has_no_detail(self):
        status,frames=self.run_main(dict(V2),lambda *a:helper.fail('DEVICE_CHANGED','x'))
        self.assertEqual([f['type'] for f in frames],['result'])
        status,frames=self.run_main({'protocolVersion':2,'operation':'probe-systems'},lambda *a:helper.fail('SYSTEM_ERROR','x'))
        self.assertEqual([f['type'] for f in frames],['result'])
        status,frames=self.run_main({'protocolVersion':2,'operation':'probe-systems','includeFailureTail':True},lambda *a:{})
        self.assertEqual([f['type'] for f in frames],['result']);self.assertEqual(frames[0]['error']['code'],'INVALID_REQUEST')

    def test_main_backend_failure_emits_exactly_one_detail_before_report_and_result(self):
        body=READY+STAGE3+FAILED+emit_line(tail_frame())+self.frame(self.report())
        status,frames=self.run_main({**V2,'includeFailureTail':True},self.backend_handle(body))
        self.assertEqual([f['type'] for f in frames],['progress','failure-detail','session-report','result'])
        self.assertFalse(frames[1]['untouched']);self.assertEqual(frames[1]['tool'],'mkfs.btrfs')
        self.assertEqual(frames[-1]['error']['code'],'INSTALL_FAILED');self.assertEqual(status,8)
        # Before the gate the backend's own finally already said untouched.
        status,frames=self.run_main({**V2,'includeFailureTail':True},self.backend_handle('sys.exit(1)\n'))
        self.assertEqual([f['type'] for f in frames],['failure-detail','session-report','result']);self.assertTrue(frames[0]['untouched'])

    # VM campaign 1 (l3): a request refused while it was parsed answered with
    # operation null; the client could not match it and said PROTOCOL_ERROR.
    def test_parse_refusal_names_the_requested_operation_when_it_is_one(self):
        cases=[({**V2,'includeFailureTail':'yes'},V2['operation']),
               ({'protocolVersion':2,'operation':'validate-shrink-plan','x':1},'validate-shrink-plan'),
               ({'protocolVersion':2,'operation':'exec'},None),
               ({'protocolVersion':2,'operation':['install-manual']},None),
               ({'protocolVersion':1,'operation':'install-manual'},None),   # another protocol version's request
               ({'protocolVersion':2},None)]
        for data,operation in cases:
            with self.subTest(data=data):
                status,frames=self.run_main(data,lambda *a:self.fail('parsed'))
                self.assertEqual(frames[-1]['type'],'result');self.assertIs(frames[-1]['ok'],False)
                self.assertEqual(frames[-1]['error']['code'],'INVALID_REQUEST')
                self.assertEqual(frames[-1]['operation'],operation)
        for raw in (b'\xff',b'[]',b'{"operation":"install-manual",'):
            self.assertIsNone(helper.requested_operation(raw,2))

    def test_main_success_has_no_detail(self):
        body=READY+legacy.BackendBridgeTests.success+self.frame(self.report())
        status,frames=self.run_main({**V2,'includeFailureTail':True},self.backend_handle(body))
        self.assertEqual([f['type'] for f in frames],['session-report','result']);self.assertTrue(frames[-1]['ok']);self.assertEqual(status,0)

    # Review fixes: untouched only when no backend ever started; never a detail after an ok result.
    def test_cleanup_raising_after_ok_result_never_claims_untouched(self):
        body=READY+legacy.BackendBridgeTests.success+self.frame(self.report())
        real_wait=helper.subprocess.Popen.wait
        def wait(process,*args,**kwargs):
            real_wait(process,*args,**kwargs)
            if not args and not kwargs:raise OSError('wait failed after success')
            return process.returncode
        with mock.patch.object(helper.subprocess.Popen,'wait',wait):
            status,frames=self.run_main({**V2,'includeFailureTail':True},self.backend_handle(body))
        self.assertNotEqual(status,0)
        self.assertEqual([f['type'] for f in frames],['result'])
        self.assertFalse(frames[-1]['ok'])
    def test_lock_close_raising_after_ok_result_never_claims_untouched(self):
        body=READY+legacy.BackendBridgeTests.success+self.frame(self.report())
        inner=self.backend_handle(body)
        def handle(request,system,emit):
            inner(request,system,emit)
            raise OSError('lock close failed')
        status,frames=self.run_main({**V2,'includeFailureTail':True},handle)
        self.assertEqual([f['type'] for f in frames],['session-report','result']);self.assertFalse(frames[-1]['ok'])
    def test_started_backend_without_detail_is_never_untouched(self):
        # The backend ran and failed, but its own detail was lost (emit raised once):
        # the main() fallback may then only say untouched False.
        inner=self.backend_handle(READY+FAILED)
        def handle(request,system,emit):
            def flaky(message):
                if message['type']=='failure-detail':raise RuntimeError('lost')
                emit(message)
            inner(request,system,flaky)
        status,frames=self.run_main({**V2,'includeFailureTail':True},handle)
        self.assertEqual([f['type'] for f in frames],['failure-detail','result'])
        self.assertFalse(frames[0]['untouched'])
    def test_identifier_shaped_tool_is_generic(self):
        for tool in ['0123456789abcdef0123456789abcdef','1A2B3C4D5E6F7A8B']:
            events=[];self.error('INSTALL_FAILED',self.run_tail,READY+FAILED+emit_line(tail_frame(tool=tool)),events=events)
            self.assertEqual(self.details(events)[0]['tool'],'tool')
            import installer_session_test as sessiontests
            record=sessiontests.session.FailureRecord();record.note('/usr/bin/'+tool,3,None)
            self.assertEqual(record.result()['tool'],'tool')
    def test_stage_bounds_are_shared_with_the_session(self):
        import installer_session_test as sessiontests
        session=sessiontests.session
        self.assertEqual((helper.FAILURE_STAGE_MIN,helper.FAILURE_STAGE_MAX),(session.FAILURE_STAGE_MIN,session.FAILURE_STAGE_MAX))
        self.assertEqual((helper.FAILURE_STAGE_MIN,helper.FAILURE_STAGE_MAX),(1,len(helper.STAGE_KEYS)-1))
        record=session.FailureRecord()
        for stage in range(-1,12):
            record.note('sh',stage,None)
            accepted=record.result()['stage']==stage
            raw=json.dumps(tail_frame(stage=stage)).encode()
            if accepted:self.assertEqual(helper.backend_message(raw,allow_tail=True)['stage'],stage)
            else:self.error('BACKEND_ERROR',helper.backend_message,raw,allow_tail=True)


class RedactionCopyTests(unittest.TestCase):
    """The helper re-redacts relayed lines with an identical copy of the session's function."""
    BLOCK=__import__('re').compile(r'^_SURROGATE = .*?^    return text\.rstrip\(\)\n',__import__('re').M|__import__('re').S)
    def test_redaction_source_is_identical(self):
        session=(legacy.ROOT/'linux/ro-installer-session').read_text()
        copy=(legacy.ROOT/'linux/ro-installer-helper').read_text()
        self.assertEqual(self.BLOCK.search(copy).group(0),self.BLOCK.search(session).group(0))
        self.assertIn('\nimport unicodedata\n',copy)
    def test_redaction_behaviour_is_identical(self):
        import installer_session_test as sessiontests
        import random
        session=sessiontests.session
        samples=[raw for raw,_ in sessiontests.RedactionTests.TABLE]
        rng=random.Random(6)
        alphabet='abcdefABCDEF0123456789:-=_ /@."\'\\\r\t\x1b[]()‎ \ud800\U0001F600keytokenpasswordhomeUUIDMBR,0x'
        samples+=[''.join(rng.choice(alphabet) for _ in range(rng.randrange(0,300))) for _ in range(2000)]
        for raw in samples:
            self.assertEqual(helper.redact_line(raw),session.redact_line(raw),repr(raw))

class InstallOnlyFlagTests(legacy.ErrorAssertions,unittest.TestCase):
    """Final review M3: the install opt-ins are refused on every other operation."""
    error=V2Tests.error
    def test_opt_in_flags_are_refused_on_every_read_operation(self):
        baseline={'audit-live':{},'probe-systems':{},'probe-disk':{'disk':'/dev/vda'},'probe-free-space':{'disk':'/dev/vda'}}
        for op,extra in baseline.items():
            data={'protocolVersion':2,'operation':op,**extra}
            self.assertEqual(helper.parse_request(json.dumps(data).encode(),2).operation,op)
            for flag in ['includeFailureTail','includeCopyProgress']:
                with self.subTest(op=op,flag=flag):
                    self.error('INVALID_REQUEST',helper.parse_request,json.dumps({**data,flag:True}).encode(),version=2)
        for op in sorted(helper.V2_READ_OPERATIONS-set(baseline)):
            for flag in ['includeFailureTail','includeCopyProgress']:
                with self.subTest(op=op,flag=flag):
                    self.error('INVALID_REQUEST',helper.parse_request,json.dumps({'protocolVersion':2,'operation':op,'disk':'/dev/vda',flag:True}).encode(),version=2)


if __name__=='__main__':unittest.main(verbosity=2)
