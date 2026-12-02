"""Free-space admission/gate and regular-file create-only preservation tests."""
import copy
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
import uuid
from unittest import mock
import installer_helper_test as legacy
from gpt_probe_test import Image,FakeGptSystem,gpt

helper=legacy.helper
IDS={'esp':'55555555-5555-5555-5555-555555555555','boot':'77777777-7777-7777-7777-777777777777','root':'66666666-6666-6666-6666-666666666666'}
def fixture():return json.loads((legacy.ROOT/'test/fixtures/free_space_execution_v1.json').read_text())
def public_request():
    f=fixture();device=f['snapshot']['device']
    return {'protocolVersion':2,'operation':'install-free-space','disk':device['path'],
            'expectedDevice':{k:v for k,v in device.items() if k!='path'},'confirmDestructive':True,'confirmedPlan':f['approval']['intent'],
            'confirmedSystemsFingerprint':legacy.EMPTY_SYSTEMS_FINGERPRINT}


class System(FakeGptSystem):
    def __init__(self):super().__init__();self.probes=0;self.drift=False
    def gpt_snapshot(self,device,preserve_slots=None):
        self.probes+=1;f=fixture()
        if preserve_slots is None:return f['snapshot']
        value={'snapshot':f['snapshot'],'preservationFingerprint':f['approval']['preservationFingerprint']}
        if self.drift and self.probes>=3:value['snapshot']['tableFingerprint']='b'*64
        return value


class FreeSpaceTests(unittest.TestCase):
    def error(self,code,action,*args,**kwargs):
        with self.assertRaises(helper.HelperError) as caught:action(*args,**kwargs)
        self.assertEqual(caught.exception.code,code)
    def parse(self,data=None):return helper.parse_request(json.dumps(data or public_request()).encode(),2)
    def test_explicit_v2_confirmation_has_no_public_inventory_or_guid_override(self):
        self.assertEqual(self.parse().operation,'install-free-space')
        for change in [{'confirmDestructive':False},{'confirmDestructive':1},{'sourceSnapshot':fixture()['snapshot']},
                       {'allocationGuids':IDS},{'confirmedPlan':fixture()['approval']},{'partitionMethod':'free_space'},{'fileSystem':'btrfs'}]:
            self.error('INVALID_REQUEST',self.parse,{**public_request(),**change})
        self.error('INVALID_REQUEST',helper.parse_request,json.dumps({**public_request(),'protocolVersion':1}).encode(),version=1)
    def run_child(self,system=None,body=None):
        system=system or System()
        body=body or '''assert request['operation']=='install-free-space'
assert request['confirmedPlan']['allocationGuids']=={'esp':'55555555-5555-5555-5555-555555555555','boot':'77777777-7777-7777-7777-777777777777','root':'66666666-6666-6666-6666-666666666666'}
assert 'sourceSnapshot' in request
print(json.dumps({'protocolVersion':1,'type':'ready','confirmedPlan':request['confirmedPlan']}),flush=True)
gate=json.loads(sys.stdin.readline())
assert gate['confirmedPlan']==request['confirmedPlan']
print(json.dumps({'protocolVersion':1,'type':'result','ok':True,'code':'OK'}),flush=True)
'''
        with tempfile.TemporaryDirectory() as td:
            script=Path(td)/'backend.py';script.write_text(legacy.BackendBridgeTests.prefix+body)
            with mock.patch.object(helper.os,'geteuid',return_value=0),mock.patch.object(helper,'InstallerLock') as lock,\
                 mock.patch.object(helper,'BACKEND_ARGV',(sys.executable,'-I',str(script))),mock.patch.object(helper.uuid,'uuid4',side_effect=[uuid.UUID(IDS[role]) for role in ('esp','boot','root')]):
                lock.return_value.__enter__.return_value.fd=None
                return helper.handle(self.parse(),system)
    def test_helper_assigns_ownership_and_revalidates_gpt_at_real_pipe_gate(self):
        system=System();self.assertEqual(self.run_child(system),{'installed':True});self.assertEqual(system.probes,3)
        self.assertFalse(hasattr(system,'lease_fd'))
    def test_table_drift_at_mutation_gate_never_sends_continue(self):
        system=System();system.drift=True
        self.error('DEVICE_CHANGED',self.run_child,system)
        self.assertFalse(hasattr(system,'lease_fd'))
    def test_changed_proposal_fails_before_backend_start(self):
        data=public_request();data['confirmedPlan']['tableFingerprint']='b'*64
        with mock.patch.object(helper.os,'geteuid',return_value=0),mock.patch.object(helper,'InstallerLock'),mock.patch.object(helper,'run_backend') as run:
            self.error('DEVICE_CHANGED',helper.handle,self.parse(data),System());run.assert_not_called()
    def test_private_backend_message_overflow_is_rejected_before_spawn(self):
        system=System();request=self.parse();device=helper.validate_device(system,'/dev/vda')
        request=helper.dataclasses.replace(request,source_snapshot={'padding':'x'*9000})
        with mock.patch.object(helper.subprocess,'Popen') as spawn:
            self.error('INVALID_REQUEST',helper.run_backend,request,device,system,lambda _:None)
            spawn.assert_not_called()
    def test_layout_version_1_two_roles_and_wrong_members_are_rejected(self):
        for mutate in [lambda p:p.update(layoutVersion=1),lambda p:p.update(layoutVersion=True),lambda p:p.update(layoutVersion=2.0),
                       lambda p:p.pop('layoutVersion'),lambda p:p.pop('boot'),lambda p:p['boot'].update(fileSystem='ext4'),
                       lambda p:p['boot'].update(number=0),lambda p:p['boot'].update(startSector=True)]:
            data=public_request();mutate(data['confirmedPlan']);self.error('INVALID_REQUEST',self.parse,data)
    def test_swapped_or_resized_roles_are_rejected_by_the_recomputed_plan(self):
        def swap(p):p['boot'],p['root']=p['root'],p['boot']
        def small(p):p['boot']['endSector']-=2048;p['root']['startSector']-=2048
        for mutate in (swap,small):
            data=public_request();mutate(data['confirmedPlan'])
            with mock.patch.object(helper.os,'geteuid',return_value=0),mock.patch.object(helper,'InstallerLock'),mock.patch.object(helper,'run_backend') as run:
                self.error('DEVICE_CHANGED',helper.handle,self.parse(data),System());run.assert_not_called()
    def test_three_free_slots_are_required(self):
        snapshot=copy.deepcopy(fixture()['snapshot']);extent=fixture()['approval']['intent']['selectedExtent']
        plan=gpt.compact_plan(snapshot,extent)
        self.assertEqual([plan[role]['number'] for role in gpt.ROLES],[3,4,5])
        self.assertEqual((plan['boot']['endSector']-plan['boot']['startSector']+1)*512,2*1024**3)
        self.assertEqual(plan['boot']['startSector'],plan['esp']['endSector']+1)
        self.assertEqual(plan['root']['startSector'],plan['boot']['endSector']+1)
        for count in (7,8):  # used 1, 2, 7: slots 3-6 (and 8) are free
            gpt.compact_plan({**snapshot,'entryCount':count},extent)
        low=copy.deepcopy(snapshot);low['partitions'][2]['number']=3
        for count,ok in ((5,False),(6,True)):
            candidate={**low,'entryCount':count}
            if ok:self.assertEqual([gpt.compact_plan(candidate,extent)[r]['number'] for r in gpt.ROLES],[4,5,6])
            else:
                with self.assertRaises(ValueError):gpt.compact_plan(candidate,extent)
    def test_extent_floor_is_esp_plus_boot_plus_root(self):
        snapshot=fixture()['snapshot'];mib=2048;start=fixture()['approval']['intent']['selectedExtent']['startSector']
        for spare,ok in ((0,True),(-mib,False)):
            end=start+(512+2048+40*1024)*mib+spare-1
            s=copy.deepcopy(snapshot);s['partitions'][2]['startSector']=end+1
            if ok:gpt.compact_plan(s,{'startSector':start,'endSector':end})
            else:
                with self.assertRaises(ValueError):gpt.compact_plan(s,{'startSector':start,'endSector':end})
    def test_inventory_limit_leaves_room_for_three_partitions(self):
        for count,ok in ((29,True),(30,False)):
            system=System();snapshot=copy.deepcopy(fixture()['snapshot'])
            for n in range(8,8+count-3):
                start=356515840+2048*(n-8)
                snapshot['partitions'].append({'number':n,'startSector':start,'endSector':start+2047,'typeGuid':gpt.LINUX_TYPE,
                    'partitionGuid':f'{n:08d}-0000-4000-8000-000000000000','attributesHex':'0'*16})
            system.gpt_snapshot=lambda device,preserve_slots=None:snapshot if preserve_slots is None else {'snapshot':snapshot,'preservationFingerprint':'a'*64}
            with mock.patch.object(helper.os,'geteuid',return_value=0),mock.patch.object(helper,'InstallerLock') as lock,mock.patch.object(helper,'run_backend',return_value={'installed':True}) as run:
                lock.return_value.__enter__.return_value.fd=None
                if ok:self.assertEqual(helper.handle(self.parse(),system),{'installed':True})
                else:
                    self.error('INVALID_REQUEST',helper.handle,self.parse(),system);run.assert_not_called()
    def test_public_probe_worker_takes_exactly_three_owned_slots(self):
        device=fixture()['snapshot']['device']
        for slots in ([3,4],[3,4,5,6],[3,4,True]):
            with mock.patch.object(gpt.os,'geteuid',return_value=0),mock.patch.object(sys,'argv',
                    ['worker','--probe','/dev/vda',json.dumps(device),'--preserve-slots',json.dumps(slots)]),mock.patch.object(gpt,'probe_device') as probe:
                self.assertEqual(gpt.main(),2);probe.assert_not_called()
        with mock.patch.object(gpt.os,'geteuid',return_value=0),mock.patch.object(sys,'argv',
                ['worker','--probe','/dev/vda',json.dumps(device),'--preserve-slots','[3,4,5]']),mock.patch.object(gpt,'probe_device',return_value=fixture()['created']) as probe,mock.patch('sys.stdout'):
            self.assertEqual(gpt.main(),0);self.assertEqual(probe.call_args.args[2],[3,4,5])
    def test_owned_slots_only_are_excluded_from_preservation_proof(self):
        f=fixture();image=Image();slots=[3,4,5]
        before=gpt.verified_snapshot(image.read,f['snapshot']['device'],512,slots)
        self.assertEqual(before['preservationFingerprint'],f['approval']['preservationFingerprint'])
        data=copy.deepcopy(f['created']['snapshot']);after=Image(data=data)
        verified=gpt.verified_snapshot(after.read,data['device'],512,slots)
        self.assertEqual(verified['preservationFingerprint'],before['preservationFingerprint'])
        renamed=Image(name='DIFFERENT_EXISTING_NAME',data=data)
        self.assertNotEqual(gpt.verified_snapshot(renamed.read,data['device'],512,slots)['preservationFingerprint'],before['preservationFingerprint'])
        # The new /boot slot is owned: leaving it unmasked changes the proof.
        self.assertNotEqual(gpt.verified_snapshot(after.read,data['device'],512,[3,5])['preservationFingerprint'],
                            gpt.verified_snapshot(image.read,data['device'],512,[3,5])['preservationFingerprint'])
        for bad in ([3,3],[True,4],[0,4],[3,129],[[],4],[3,4,5,6]):
            with self.assertRaises(ValueError):gpt.verified_snapshot(image.read,data['device'],512,bad)
    def test_independent_sfdisk_append_preserves_every_unowned_metadata_byte(self):
        size=64*1024**3
        with tempfile.TemporaryDirectory() as td:
            path=Path(td)/'regular-file.img'
            with path.open('wb') as stream:stream.truncate(size)
            subprocess.run(['sfdisk','--no-reread','--no-tell-kernel','--wipe','never',str(path)],
                input='label: gpt\nunit: sectors\n\nstart=2048,size=1048576,type=U,name="Old EFI"\nstart=1050624,size=16777216,type=L,name="Old root"\n7 : start=18874368,size=2097152,type=L,name="Old data"\n',text=True,capture_output=True,timeout=10,check=True)
            device={'path':'/dev/vda','majorMinor':'252:0','size':size,'diskSequence':11}
            def read(slots=None):
                fd=os.open(path,os.O_RDONLY)
                try:return gpt.verified_snapshot(lambda off,n:os.pread(fd,n,off),device,512,slots)
                finally:os.close(fd)
            source=read();intent=gpt.compact_plan(source,{'startSector':source['partitions'][-1]['endSector']+1,'endSector':source['lastUsableSector']});slots=[intent[role]['number'] for role in gpt.ROLES]
            sentinels={}
            with path.open('r+b') as stream:
                for part in source['partitions']:
                    for sector in (part['startSector'], (part['startSector']+part['endSector'])//2, part['endSector']):
                        payload=bytes([part['number']])*512
                        sentinels[sector*512]=payload
                        stream.seek(sector*512);stream.write(payload)
            before=read(slots);lines=[]
            for role,type_guid in gpt.ROLE_TYPES.items():
                part=intent[role];lines.append(f'{part["number"]} : start={part["startSector"]}, size={part["endSector"]-part["startSector"]+1}, type={type_guid}, uuid={IDS[role]}, name="RoASD_{role}"')
            subprocess.run(['sfdisk','--append','--no-reread','--no-tell-kernel','--wipe','never','--wipe-partitions','never',str(path)],input='\n'.join(lines)+'\n',text=True,capture_output=True,timeout=10,check=True)
            after=read(slots)
            with path.open('rb') as stream:
                for offset,payload in sentinels.items():
                    stream.seek(offset);self.assertEqual(stream.read(len(payload)),payload)
            self.assertEqual(before['preservationFingerprint'],after['preservationFingerprint'])
            self.assertEqual(after['snapshot']['partitions'][:3],source['partitions'])
            self.assertEqual(len(after['snapshot']['partitions']),6)
            for role in gpt.ROLES:
                actual=next(p for p in after['snapshot']['partitions'] if p['number']==intent[role]['number'])
                self.assertEqual(actual['partitionGuid'],IDS[role]);self.assertEqual(actual['startSector'],intent[role]['startSector']);self.assertEqual(actual['endSector'],intent[role]['endSector'])


if __name__=='__main__':unittest.main(verbosity=2)
