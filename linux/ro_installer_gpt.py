#!/usr/bin/python3 -I
"""Bounded read-only GPT worker. Format: UEFI 2.11 chapter 5.

No repair, mount or partition command is available. The helper owns admission.
"""
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import struct
import sys
import uuid
import zlib

MAX_BYTES = 9007199254740991
MAX_PARTITIONS = 32
MAX_JSON = 7168
LAYOUT_VERSION = 2  # 1 was the layout without a separate /boot.
ESP_BYTES = 512 * 1048576
BOOT_BYTES = 2 * 1024**3
MIN_ROOT_BYTES = 40 * 1024**3
ESP_TYPE = 'c12a7328-f81f-11d2-ba4b-00a0c93ec93b'
LINUX_TYPE = '0fc63daf-8483-4772-8e79-3d69d8477de4'
# Slots are always allocated in this order. Roles are told apart by number and
# range, never by type: /boot and / share the plain Linux filesystem type.
ROLES = ('esp', 'boot', 'root')
ROLE_TYPES = {'esp': ESP_TYPE, 'boot': LINUX_TYPE, 'root': LINUX_TYPE}
ROLE_FILESYSTEMS = {'esp': 'fat32', 'boot': 'ext4', 'root': 'btrfs'}
ROLE_MOUNTS = {'esp': '/boot/efi', 'boot': '/boot', 'root': '/'}
ROLE_MINIMUMS = {'esp': ESP_BYTES, 'boot': BOOT_BYTES, 'root': MIN_ROOT_BYTES}
HEADER = struct.Struct('<8sIIIIQQQQ16sQIII')
SNAPSHOT_KEYS = {'schemaVersion','device','logicalSectorBytes','firstUsableSector','lastUsableSector',
                 'entryCount','entryBytes','primaryEntriesLba','backupEntriesLba','diskGuid','tableFingerprint','partitions'}
ROW_KEYS = {'number','startSector','endSector','typeGuid','partitionGuid','attributesHex'}
# v2 snapshots (manual v2 only; v1 replace/shrink/free-space keep the caps above). schemaVersion 2 adds
# partitionTable ('gpt': v1 keys plus each row's lossless GPT name; 'other': no usable GPT, see read_disk).
# Caps are finite and >= the worst case of every bounded field (test/scripts/gpt_proof_v2_test.py proves
# each one); lib/models/manual_plan_v2.dart (ManualPlanV2Rules) holds the same numbers.
V2_MAX_PARTITIONS = 64        # entries of a v2 snapshot and final entries of a v2 plan
V2_MAX_SNAPSHOT_JSON = 32768  # one v2 snapshot (worst case ~28.9 KB: 64 rows, 36-unit names all \u-escaped)
V2_NAME_UNITS = 36            # a GPT name is 72 bytes of UTF-16LE
V2_OTHER_KEYS = {'schemaVersion','partitionTable','device','logicalSectorBytes','tableFingerprint','partitions','reason','kernelPartitions',
                 'signature'}
# Why a disk has no usable GPT. Only 'blank' (first and last MiB all zero, no kernel partition) is empty.
V2_OTHER_REASONS = ('blank', 'mbr', 'hybrid', 'gpt_invalid', 'gpt_too_large', 'unknown')
V2_SIGNATURE = r'[A-Za-z0-9_+.-]{1,20}'
# Refusal codes of the helper's v2 manual admission ("Manual plan refused: <code>[ <number>]"); the Dart
# model (lib/models/manual_v2_validation.dart) has the same list, a test compares them.
V2_ADMISSION_REFUSALS = ('below_keep_floor', 'busy', 'cannot_shrink', 'dirty', 'erase_systems', 'esp_space', 'esp_unusable',
                         'fs_mismatch', 'grow_not_free', 'hibernated', 'kept_features', 'kept_in_use', 'kept_not_empty',
                         'kept_resized', 'kept_uuid_duplicate', 'live', 'lvm_raid', 'nothing_to_erase', 'occupied_esp', 'other_os',
                         'resize_tool', 'shares_boot_dir', 'swap_active', 'unreadable', 'unreadable_esp')
V2_RAW_SPAN = 1048576         # 'other' disks: the first and last MiB are fingerprinted
V2_MAX_OWNED_SLOTS = 128      # owned slots of one proof spec (64 removed + 64 created numbers at most)
V2_MAX_OWNED_JSON = 32768     # one proof spec (worst case ~23.8 KB), passed to the worker in argv
V2_MAX_PROOF_JSON = 40960     # one worker proof answer: v2 snapshot + fingerprint + 128 slot states
V2_MAX_REQUEST_JSON = 65536   # one UI request carrying a v2 manual request (canonical worst case ~42.2 KB)
V2_MAX_PLAN_JSON = 98304      # one resolved v2 plan (worst case ~84.2 KB: 64 rows + 64 removed)
V2_MAX_MESSAGE_BYTES = 131072 # one helper<->UI frame of a v2 manual operation (a snapshot or plan plus envelope)
V2_MAX_BACKEND_BYTES = 262144 # one helper->backend payload of a v2 install (plan, snapshot, spec, GUIDs, systems)
V2_MASKS = {'entry': None, 'end': ((40, 48),), 'type': ((0, 16), (48, 56)), 'type_name': ((0, 16), (48, 128))}


def integer(value, low, high):
    if type(value) is not int or not low <= value <= high:
        raise ValueError('Invalid GPT integer')
    return value


def identity(value):
    if (not isinstance(value,dict) or set(value) != {'path','majorMinor','size','diskSequence'}
            or not isinstance(value['path'],str) or not re.fullmatch(r'/dev/[A-Za-z0-9_-]{1,128}',value['path'])
            or not isinstance(value['majorMinor'],str) or not re.fullmatch(r'(0|[1-9][0-9]*):(0|[1-9][0-9]*)',value['majorMinor'])):
        raise ValueError('Invalid device identity')
    major,minor=map(int,value['majorMinor'].split(':'))
    integer(major,0,4095);integer(minor,0,1048575)
    integer(value['size'],1,MAX_BYTES);integer(value['diskSequence'],1,(1<<63)-1)
    return dict(value)


def guid(value):
    if not isinstance(value,str) or not re.fullmatch(r'[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}',value) or uuid.UUID(value).int == 0:
        raise ValueError('Invalid GPT GUID')
    return value


def gpt_name(value):
    """A v2 row's GPT name: the entry's 36 UTF-16 code units without trailing U+0000, so the
    name bytes are recovered exactly (lone surrogates and inner NULs included)."""
    if not isinstance(value,str) or value.endswith('\x00'):raise ValueError('Invalid GPT name')
    try:units=len(value.encode('utf-16-le','surrogatepass'))//2
    except UnicodeError:raise ValueError('Invalid GPT name') from None
    if units>V2_NAME_UNITS:raise ValueError('Invalid GPT name')
    return value


def _normalize_other(value, expected):
    if set(value)!=V2_OTHER_KEYS or value['partitionTable']!='other':raise ValueError('Invalid disk snapshot')
    device=identity(value['device'])
    if expected is not None and device != identity(expected):raise ValueError('Device changed')
    sector=integer(value['logicalSectorBytes'],512,4096)
    if sector not in (512,4096) or device['size'] % sector:raise ValueError('Unsupported sector geometry')
    if not isinstance(value['tableFingerprint'],str) or not re.fullmatch('[0-9a-f]{64}',value['tableFingerprint']):raise ValueError('Invalid disk fingerprint')
    if not isinstance(value['partitions'],list) or value['partitions']:raise ValueError('Invalid disk snapshot')
    signature=value['signature'];kernel=value['kernelPartitions']
    if (value['reason'] not in V2_OTHER_REASONS or signature is not None and (not isinstance(signature,str) or not re.fullmatch(V2_SIGNATURE,signature))
            or not isinstance(kernel,list) or len(kernel)>V2_MAX_PARTITIONS):raise ValueError('Invalid disk snapshot')
    last=0
    for row in kernel:
        if (not isinstance(row,list) or len(row)!=3 or any(type(v) is not int for v in row) or not last<row[0]<=4096
                or not 0<=row[1]<=MAX_BYTES or not 1<=row[2]<=MAX_BYTES or row[1]+row[2]>device['size']):raise ValueError('Invalid kernel partition')
        last=row[0]
    if value['reason']=='blank' and (signature is not None or kernel):raise ValueError('Invalid disk snapshot')
    return dict(value,device=device,partitions=[],kernelPartitions=[list(row) for row in kernel])


def normalize_snapshot(value, expected=None):
    if not isinstance(value,dict) or type(value.get('schemaVersion')) is not int:raise ValueError('Invalid GPT snapshot')
    version=value['schemaVersion']
    if version==2 and value.get('partitionTable')=='other':return _normalize_other(value,expected)
    if not (version==1 and set(value)==SNAPSHOT_KEYS or version==2 and set(value)==SNAPSHOT_KEYS|{'partitionTable'} and value['partitionTable']=='gpt'):
        raise ValueError('Invalid GPT snapshot')
    device=identity(value['device'])
    if expected is not None and device != identity(expected):
        raise ValueError('Device changed')
    sector=integer(value['logicalSectorBytes'],512,4096)
    if sector not in (512,4096) or device['size'] % sector:
        raise ValueError('Unsupported sector geometry')
    count=integer(value['entryCount'],1,4096);entry=integer(value['entryBytes'],128,1024)
    if entry not in (128,256,512,1024):raise ValueError('Unsupported GPT entry size')
    reserved=(max(16384,count*entry)+sector-1)//sector;total=device['size']//sector
    first=integer(value['firstUsableSector'],2+reserved,total-reserved-2)
    last=integer(value['lastUsableSector'],first,total-reserved-2)
    primary=integer(value['primaryEntriesLba'],2,first)
    backup=integer(value['backupEntriesLba'],last+1,total-2)
    if primary+reserved>first or backup+reserved>total-1:raise ValueError('GPT metadata overlap')
    disk_guid=guid(value['diskGuid']);fingerprint=value['tableFingerprint']
    if not isinstance(fingerprint,str) or not re.fullmatch('[0-9a-f]{64}',fingerprint):raise ValueError('Invalid GPT fingerprint')
    rows=value['partitions'];keys=ROW_KEYS|{'name'} if version==2 else ROW_KEYS
    if not isinstance(rows,list) or len(rows)>min(count,MAX_PARTITIONS if version==1 else V2_MAX_PARTITIONS):raise ValueError('GPT inventory exceeds probe limit')
    numbers=set();guids={disk_guid};parts=[]
    for row in rows:
        if not isinstance(row,dict) or set(row) != keys:raise ValueError('Invalid GPT entry')
        number=integer(row['number'],1,count);start=integer(row['startSector'],first,last);integer(row['endSector'],start,last)
        part_guid=guid(row['partitionGuid']);guid(row['typeGuid'])
        if number in numbers or part_guid in guids:raise ValueError('Duplicate GPT identity')
        if not isinstance(row['attributesHex'],str) or not re.fullmatch('[0-9a-f]{16}',row['attributesHex']):raise ValueError('Invalid GPT attributes')
        if version==2:gpt_name(row['name'])
        numbers.add(number);guids.add(part_guid);parts.append(dict(row))
    parts.sort(key=lambda p:p['startSector'])
    if any(b['startSector']<=a['endSector'] for a,b in zip(parts,parts[1:])):raise ValueError('Overlapping GPT entries')
    result=dict(value,device=device,partitions=parts)
    if len(json.dumps(result,separators=(',',':')).encode())>(MAX_JSON if version==1 else V2_MAX_SNAPSHOT_JSON):raise ValueError('GPT snapshot exceeds output limit')
    return result


def _gpt_table(read, device, sector, names):
    """Parse and verify the GPT (both copies, CRCs, protective MBR). Returns the normalized
    snapshot (v2 with lossless names when `names`), the raw metadata (pmbr, primary header,
    primary array, backup array, backup header) and (count, entry, p_lba, b_lba)."""
    device=identity(device)
    if sector not in (512,4096) or device['size'] % sector:raise ValueError('Unsupported sector geometry')
    total=device['size']//sector
    def exact(offset,length):
        if offset<0 or length<=0 or length>4*1024*1024 or offset+length>device['size']:raise ValueError('GPT read out of bounds')
        raw=read(offset,length)
        if len(raw)!=length:raise ValueError('Short GPT read')
        return raw
    mbr=exact(0,sector)
    records=[mbr[446+n*16:462+n*16] for n in range(4)]
    occupied=[r for r in records if any(r)]
    if (mbr[510:512]!=b'\x55\xaa' or any(mbr[512:]) or len(occupied)!=1
            or occupied[0][4]!=0xee or occupied[0][0] not in (0,0x80)
            # Windows writes 0xffffffff for any disk size; UEFI asks for the disk's.
            or struct.unpack_from('<II',occupied[0],8) not in ((1,min(total-1,0xffffffff)),(1,0xffffffff))):
        raise ValueError('Protective MBR required; hybrid layouts unsupported')
    def header(lba,alternate):
        raw=exact(lba*sector,sector);h=HEADER.unpack_from(raw)
        if (h[0]!=b'EFI PART' or h[1]!=0x10000 or not 92<=h[2]<=sector or h[4]!=0
                or h[5]!=lba or h[6]!=alternate or any(raw[92:])):raise ValueError('Invalid GPT header')
        crc=bytearray(raw[:h[2]]);crc[16:20]=bytes(4)
        if zlib.crc32(crc)!=h[3]:raise ValueError('GPT header CRC mismatch')
        integer(h[11],1,4096)
        if h[12] not in (128,256,512,1024):raise ValueError('Unsupported GPT entry size')
        return h,raw
    primary,ph=header(1,total-1);backup,bh=header(total-1,1)
    if any(primary[i]!=backup[i] for i in (1,2,7,8,9,11,12,13)):raise ValueError('GPT copies disagree')
    count,entry=primary[11:13];reserved=(max(16384,count*entry)+sector-1)//sector
    first,last=primary[7:9];p_lba,b_lba=primary[10],backup[10]
    if not (2+reserved<=first<=last<=total-reserved-2 and 2<=p_lba and p_lba+reserved<=first and last<b_lba and b_lba+reserved<=total-1):
        raise ValueError('GPT metadata geometry invalid')
    p_array=exact(p_lba*sector,reserved*sector);b_array=exact(b_lba*sector,reserved*sector)
    length=count*entry
    if (zlib.crc32(p_array[:length])!=primary[13] or zlib.crc32(b_array[:length])!=backup[13]
            or p_array[:length]!=b_array[:length]):raise ValueError('GPT entry CRC or copies disagree')
    parts=[];limit=V2_MAX_PARTITIONS if names else MAX_PARTITIONS
    for n in range(count):
        row=p_array[n*entry:(n+1)*entry]
        if not any(row[:16]):continue
        if any(row[128:]):raise ValueError('Unknown GPT entry extension')
        start,end,attrs=struct.unpack_from('<QQQ',row,32)
        parts.append({'number':n+1,'startSector':start,'endSector':end,'typeGuid':str(uuid.UUID(bytes_le=row[:16])),
                      'partitionGuid':str(uuid.UUID(bytes_le=row[16:32])),'attributesHex':f'{attrs:016x}'})
        if names:parts[-1]['name']=bytes(row[56:128]).decode('utf-16-le','surrogatepass').rstrip('\x00')
        if len(parts)>limit:raise ValueError('Too many occupied GPT entries')
    # Every metadata byte (names included) is in the fingerprint; v1 and v2 snapshots of one table share it.
    digest=hashlib.sha256(b'ro-gpt-snapshot-v1\0'+struct.pack('<QQQQ',device['size'],sector,p_lba,b_lba))
    for raw in (mbr,ph,p_array,b_array,bh):digest.update(struct.pack('<Q',len(raw)));digest.update(raw)
    snapshot={'schemaVersion':1,'device':device,'logicalSectorBytes':sector,'firstUsableSector':first,
        'lastUsableSector':last,'entryCount':count,'entryBytes':entry,'primaryEntriesLba':p_lba,'backupEntriesLba':b_lba,
        'diskGuid':str(uuid.UUID(bytes_le=primary[9])),'tableFingerprint':digest.hexdigest(),'partitions':parts}
    if names:snapshot=dict(snapshot,schemaVersion=2,partitionTable='gpt')
    return normalize_snapshot(snapshot,device),(mbr,ph,p_array,b_array,bh),(count,entry,p_lba,b_lba)


def read_snapshot(read, device, sector, preserve_slots=None, *, shrunk=None):
    """`preserve_slots` entries are masked whole; the `shrunk` one of them
    (shrink mode) only in its endSector, so its start, type, GUID,
    attributes and name stay in the proof."""
    device=identity(device)
    snapshot,(mbr,ph,p_array,b_array,bh),(count,entry,p_lba,b_lba)=_gpt_table(read,device,sector,False)
    if preserve_slots is None:
        if shrunk is not None:raise ValueError('Invalid preservation slots')
        return snapshot
    if (not isinstance(preserve_slots,list) or len(preserve_slots)>len(ROLES)+(shrunk is not None)
            or any(type(n) is not int or not 1<=n<=count for n in preserve_slots) or len(set(preserve_slots))!=len(preserve_slots)
            or shrunk is not None and (type(shrunk) is not int or shrunk not in preserve_slots)):
        raise ValueError('Invalid preservation slots')
    masked=[]
    for raw in (mbr,ph,p_array,b_array,bh):masked.append(bytearray(raw))
    _canonical_pmbr(masked[0],sector,device['size'])
    for raw in (masked[1],masked[4]):raw[16:20]=bytes(4);raw[88:92]=bytes(4)
    for raw in (masked[2],masked[3]):
        for n in preserve_slots:
            if n==shrunk:raw[(n-1)*entry+40:(n-1)*entry+48]=bytes(8)  # endSector only
            else:raw[(n-1)*entry:n*entry]=bytes(entry)
    domain=b'ro-gpt-preservation-v1\0' if shrunk is None else b'ro-gpt-shrink-preservation-v1\0'+struct.pack('<Q',shrunk)
    proof=hashlib.sha256(domain+struct.pack('<QQQQ',device['size'],sector,p_lba,b_lba))
    for raw in masked:proof.update(struct.pack('<Q',len(raw)));proof.update(raw)
    return {'snapshot':snapshot,'preservationFingerprint':proof.hexdigest()}


def _canonical_pmbr(raw, sector, size):
    """Windows writes 0xffffffff as the protective size and its own CHS values;
    sfdisk rewrites both when it adds partitions. They describe the same
    table (GPT ignores CHS), so the proofs see one canonical form."""
    raw[447:450] = bytes(3)  # Start CHS.
    raw[451:454] = bytes(3)  # End CHS.
    if struct.unpack_from('<I', raw, 458)[0] == 0xffffffff:
        struct.pack_into('<I', raw, 458, min(size // sector - 1, 0xffffffff))


def verified_snapshot(read, device, sector, preserve_slots=None, *, shrunk=None):
    first=read_snapshot(read,device,sector,preserve_slots,shrunk=shrunk);second=read_snapshot(read,device,sector,preserve_slots,shrunk=shrunk)
    if first!=second:raise ValueError('GPT changed during probe')
    return second


def compact_plan(snapshot, selected):
    s=normalize_snapshot(snapshot)
    if not isinstance(selected,dict) or set(selected)!={'startSector','endSector'}:raise ValueError('Invalid selected extent')
    start=integer(selected['startSector'],0,MAX_BYTES);end=integer(selected['endSector'],start,MAX_BYTES)
    gaps=[];cursor=s['firstUsableSector']
    for part in s['partitions']:
        if cursor<part['startSector']:gaps.append((cursor,part['startSector']-1))
        cursor=part['endSector']+1
    if cursor<=s['lastUsableSector']:gaps.append((cursor,s['lastUsableSector']))
    if (start,end) not in gaps:raise ValueError('Selected extent is not a current maximal gap')
    used={p['number'] for p in s['partitions']};slots=[n for n in range(1,s['entryCount']+1) if n not in used][:len(ROLES)]
    if len(slots)!=len(ROLES):raise ValueError('Three GPT slots required')
    sector=s['logicalSectorBytes'];align=1048576//sector;esp_start=(start+align-1)//align*align
    esp_end=esp_start+ESP_BYTES//sector-1;boot_start=esp_end+1;boot_end=boot_start+BOOT_BYTES//sector-1
    root_start=boot_end+1;root_end=(end+1)//align*align-1
    if root_start>root_end or (root_end-root_start+1)*sector<MIN_ROOT_BYTES:raise ValueError('Aligned extent below safety floor')
    return {'schemaVersion':1,'layoutVersion':LAYOUT_VERSION,'mode':'free_space','device':dict(s['device']),'tableFingerprint':s['tableFingerprint'],
            'selectedExtent':dict(selected),'fileSystem':'btrfs','diskSwap':False,
            'esp':{'number':slots[0],'startSector':esp_start,'endSector':esp_end},
            'boot':{'number':slots[1],'startSector':boot_start,'endSector':boot_end},
            'root':{'number':slots[2],'startSector':root_start,'endSector':root_end}}


def manual_choice(value):
    if not isinstance(value, dict):
        raise ValueError('Invalid manual selection')
    if value.get('source') == 'existing' and set(value) == {'source', 'number', 'formatOnInstall'}:
        integer(value['number'], 1, 4096)
        if type(value['formatOnInstall']) is not bool:
            raise ValueError('Explicit format decision required')
    elif value.get('source') == 'create' and set(value) == {'source', 'startSector', 'endSector'}:
        start = integer(value['startSector'], 0, MAX_BYTES)
        integer(value['endSector'], start, MAX_BYTES)
    else:
        raise ValueError('Unsupported manual selection')
    return dict(value)


def manual_plan(snapshot, choices, *, esp_floor=True, esp_any_attributes=False):
    s = normalize_snapshot(snapshot)
    if not isinstance(choices, dict) or set(choices) != set(ROLES):
        raise ValueError('Exactly three manual roles required')
    choices = {role: manual_choice(choices[role]) for role in ROLES}
    if any(choices[role].get('formatOnInstall', True) is not True for role in ('boot', 'root')):
        raise ValueError('Boot and root must be formatted')
    additions = sum(c['source'] == 'create' for c in choices.values())
    if len(s['partitions']) + additions > MAX_PARTITIONS:
        raise ValueError('Manual inventory exceeds probe limit')
    used = {p['number'] for p in s['partitions']}
    gaps = []; cursor = s['firstUsableSector']
    for p in s['partitions']:
        if cursor < p['startSector']:
            gaps.append((cursor, p['startSector'] - 1))
        cursor = p['endSector'] + 1
    if cursor <= s['lastUsableSector']:
        gaps.append((cursor, s['lastUsableSector']))
    result = {'schemaVersion': 1, 'layoutVersion': LAYOUT_VERSION, 'mode': 'manual',
              'device': dict(s['device']), 'tableFingerprint': s['tableFingerprint'],
              'fileSystem': 'btrfs', 'diskSwap': False,
              'subvolumes': {'root': '/', 'home': '/home', 'var_log': '/var/log',
                            'var_cache': '/var/cache', 'var_tmp': '/var/tmp'}}
    for role in ROLES:
        choice = choices[role]
        type_guid = ROLE_TYPES[role]
        part = None
        if choice['source'] == 'existing':
            rows = [p for p in s['partitions'] if p['number'] == choice['number']]
            if len(rows) != 1:
                raise ValueError('Missing selected partition')
            part = rows[0]
            any_attributes = esp_any_attributes and role == 'esp'  # never modified, only reused
            if part['typeGuid'] != type_guid or not any_attributes and part['attributesHex'] != '0000000000000000':
                raise ValueError('Unsupported writable type or attributes')
            number, start, end = part['number'], part['startSector'], part['endSector']
        else:
            start = integer(choice['startSector'], s['firstUsableSector'], s['lastUsableSector'])
            end = integer(choice['endSector'], start, s['lastUsableSector'])
            alignment = 1048576 // s['logicalSectorBytes']
            if start % alignment or (end + 1) % alignment or not any(a <= start <= end <= b for a, b in gaps):
                raise ValueError('New role is not aligned in a current free extent')
            number = next((n for n in range(1, s['entryCount'] + 1) if n not in used), None)
            if number is None:
                raise ValueError('No unused GPT slot')
            used.add(number)
        floor = esp_floor or role != 'esp' or choice['source'] != 'existing'
        if floor and (end - start + 1) * s['logicalSectorBytes'] < ROLE_MINIMUMS[role]:
            raise ValueError('Manual role below safety floor')
        binding = {'source': choice['source'], 'number': number, 'startSector': start,
                   'endSector': end, 'typeGuid': type_guid,
                   'fileSystem': ROLE_FILESYSTEMS[role],
                   'mountPoint': ROLE_MOUNTS[role],
                   'formatOnInstall': choice.get('formatOnInstall', True)}
        if part is not None:
            binding.update(partitionGuid=part['partitionGuid'], attributesHex=part['attributesHex'])
        result[role] = binding
    if len({result[role]['number'] for role in ROLES}) != len(ROLES):
        raise ValueError('One partition cannot serve two roles')
    ranges = sorted((result[role]['startSector'], result[role]['endSector']) for role in ROLES)
    if any(b[0] <= a[1] for a, b in zip(ranges, ranges[1:])):
        raise ValueError('Manual roles overlap')
    return result


MSR_TYPE = 'e3c9e316-0b5c-4db8-817d-f92df00215ae'
RECOVERY_TYPE = 'de94bba4-06d1-4d40-a16a-bfd50179d6ac'
NOT_REPLACEABLE_TYPES = (ESP_TYPE, MSR_TYPE, RECOVERY_TYPE)
REPLACED_KEYS = {'number', 'partitionGuid', 'startSector', 'endSector', 'typeGuid'}


def replace_plan(snapshot, number, esp, esp_bytes_ok):
    """Delete partition `number` and lay out [ESP] -> boot -> root inside its range.

    `esp` is {'number': n} to reuse the only ESP of this table, or None when the
    table has no ESP and a new 512 MiB one comes first in the range. The ESP
    budget of a reused ESP is measured by the caller (`esp_bytes_ok`)."""
    s = normalize_snapshot(snapshot)
    integer(number, 1, s['entryCount'])
    if esp is not None and (not isinstance(esp, dict) or set(esp) != {'number'}):
        raise ValueError('Invalid ESP choice')
    if esp is not None:
        integer(esp['number'], 1, s['entryCount'])
    if type(esp_bytes_ok) is not bool:
        raise ValueError('Invalid ESP budget verdict')
    rows = [p for p in s['partitions'] if p['number'] == number]
    if len(rows) != 1:
        raise ValueError('Replaced partition missing')
    target = rows[0]
    if target['typeGuid'] in NOT_REPLACEABLE_TYPES or int(target['attributesHex'], 16) & 1:
        raise ValueError('Not replaceable type')
    esps = [p['number'] for p in s['partitions'] if p['typeGuid'] == ESP_TYPE]
    if esps != ([] if esp is None else [esp['number']]):
        raise ValueError('Ambiguous ESP')
    if esp is not None and not esp_bytes_ok:
        raise ValueError('Insufficient ESP space')
    sector = s['logicalSectorBytes']; align = 1048576 // sector
    start = (target['startSector'] + align - 1) // align * align
    end = (target['endSector'] + 1) // align * align - 1
    need = (BOOT_BYTES + MIN_ROOT_BYTES + (ESP_BYTES if esp is None else 0)) // sector
    if end < start or end - start + 1 < need:
        raise ValueError('Range too small')
    used = {p['number'] for p in s['partitions']}
    created = ['boot'] if esp is not None else ['esp', 'boot']
    slots = [n for n in range(1, s['entryCount'] + 1) if n not in used][:len(created)]
    if len(slots) != len(created):
        raise ValueError('No unused GPT slot')
    cursor = start; choices = {}
    if esp is None:
        choices['esp'] = {'source': 'create', 'startSector': cursor, 'endSector': cursor + ESP_BYTES // sector - 1}
        cursor += ESP_BYTES // sector
    else:
        choices['esp'] = {'source': 'existing', 'number': esp['number'], 'formatOnInstall': False}
    choices['boot'] = {'source': 'create', 'startSector': cursor, 'endSector': cursor + BOOT_BYTES // sector - 1}
    choices['root'] = {'source': 'create', 'startSector': cursor + BOOT_BYTES // sector, 'endSector': end}
    # The fingerprint stays the real table's: the plan is approved against it.
    virtual = dict(s, partitions=[p for p in s['partitions'] if p['number'] != number])
    plan = manual_plan(virtual, choices, esp_floor=False, esp_any_attributes=True)
    for role, slot in zip(created, slots):
        plan[role]['number'] = slot
    plan['root']['number'] = number
    if len({plan[role]['number'] for role in ROLES}) != len(ROLES):
        raise ValueError('One partition cannot serve two roles')
    plan['mode'] = 'replace'
    plan['replaced'] = {key: target[key] for key in ('number', 'partitionGuid', 'startSector', 'endSector', 'typeGuid')}
    return plan


def replace_slots(plan):
    """GPT entries the install may change: N (now root) and the new slots, for read_snapshot."""
    if not isinstance(plan, dict) or plan.get('mode') != 'replace' or not isinstance(plan.get('replaced'), dict):
        raise ValueError('Invalid replace plan')
    number = plan['replaced']['number']
    if type(number) is not int or plan['root']['number'] != number:
        raise ValueError('Invalid replace plan')
    slots = [number] + [plan[role]['number'] for role in ('esp', 'boot') if plan[role]['source'] == 'create']
    if len(set(slots)) != len(slots) or len(slots) > len(ROLES):
        raise ValueError('Invalid replace plan')
    return slots


def replace_intent_choices(value, expected):
    """Strict parse of a confirmed replace plan; returns replace_plan's arguments.

    The caller rebuilds the plan from a fresh snapshot and requires equality."""
    if (not isinstance(value, dict) or set(value) != {'schemaVersion', 'layoutVersion', 'mode', 'device', 'tableFingerprint',
                                                      'fileSystem', 'diskSwap', 'subvolumes', 'replaced', *ROLES}
            or type(value['schemaVersion']) is not int or value['schemaVersion'] != 1
            or type(value['layoutVersion']) is not int or value['layoutVersion'] != LAYOUT_VERSION
            or value['mode'] != 'replace' or value['fileSystem'] != 'btrfs' or value['diskSwap'] is not False
            or identity(value['device']) != identity(expected)
            or not isinstance(value['tableFingerprint'], str) or not re.fullmatch('[0-9a-f]{64}', value['tableFingerprint'])
            or value['subvolumes'] != {'root': '/', 'home': '/home', 'var_log': '/var/log', 'var_cache': '/var/cache', 'var_tmp': '/var/tmp'}):
        raise ValueError('Invalid replace intent')
    replaced = value['replaced']
    if not isinstance(replaced, dict) or set(replaced) != REPLACED_KEYS:
        raise ValueError('Invalid replace intent')
    number = integer(replaced['number'], 1, 4096)
    start = integer(replaced['startSector'], 0, MAX_BYTES); integer(replaced['endSector'], start, MAX_BYTES)
    guid(replaced['partitionGuid']); guid(replaced['typeGuid'])
    esp = None
    for role in ROLES:
        row = value[role]
        fields = {'source', 'number', 'startSector', 'endSector', 'typeGuid', 'fileSystem', 'mountPoint', 'formatOnInstall'}
        if not isinstance(row, dict):
            raise ValueError('Invalid replace binding')
        existing = role == 'esp' and row.get('source') == 'existing'
        if existing:
            fields |= {'partitionGuid', 'attributesHex'}
        elif row.get('source') != 'create':
            raise ValueError('Invalid replace binding')
        if set(row) != fields or type(row['formatOnInstall']) is not bool:
            raise ValueError('Invalid replace binding')
        integer(row['number'], 1, 4096); start = integer(row['startSector'], 0, MAX_BYTES); integer(row['endSector'], start, MAX_BYTES)
        if (row['typeGuid'] != ROLE_TYPES[role] or row['fileSystem'] != ROLE_FILESYSTEMS[role] or row['mountPoint'] != ROLE_MOUNTS[role]
                or row['formatOnInstall'] is not (not existing)):
            raise ValueError('Unsupported replace binding')
        if existing:
            guid(row['partitionGuid'])
            if not isinstance(row['attributesHex'], str) or not re.fullmatch('[0-9a-f]{16}', row['attributesHex']):
                raise ValueError('Unsupported attributes')
            esp = {'number': row['number']}
    if value['root']['number'] != number:
        raise ValueError('Invalid replace binding')
    return {'number': number, 'esp': esp}


BASIC_DATA_TYPE = 'ebd0a0a2-b9e5-4433-87c0-68b6b72699c7'
# Rows the manual candidate probe describes (worker, helper and Dart ManualCandidate.candidateTypes): the role types plus
# Basic data, whose unsigned rows may be plain dm-crypt/VeraCrypt (phase 2a / G).
MANUAL_CANDIDATE_TYPES = (ESP_TYPE, LINUX_TYPE, BASIC_DATA_TYPE)
SHRINK_FACT_KEYS = {'deviceBytes', 'volumeBytes', 'clusterBytes', 'minimumBytes', 'state', 'inspectionFingerprint'}
SHRUNK_KEYS = {'number', 'partitionGuid', 'startSector', 'oldEndSector', 'newEndSector', 'targetBytes', 'resume',
               'roBytes', 'inspectionFingerprint', 'fileSystem'}
SHRINK_FILESYSTEMS = ('ntfs', 'ext4', 'btrfs')
# Partition types a shrink may start from: NTFS only as basic data; ext4/Btrfs
# as Linux filesystem or basic data (some installers tag Linux data that way).
SHRINK_SOURCE_TYPES = {'ntfs': (BASIC_DATA_TYPE,), 'ext4': (LINUX_TYPE, BASIC_DATA_TYPE), 'btrfs': (LINUX_TYPE, BASIC_DATA_TYPE)}
# Rounding unit (facts' clusterBytes) bounds, powers of two: the NTFS cluster
# and Btrfs sectorsize up to 64 KiB; one ext4 block group (blocks per group x
# block size: 8 MiB for 1 KiB blocks, 128 MiB for 4 KiB blocks) up to 1 GiB.
SHRINK_UNIT_BOUNDS = {'ntfs': (512, 65536), 'ext4': (8192, 1073741824), 'btrfs': (4096, 65536)}


def shrink_filesystem(facts):
    """The facts' file system; the NTFS worker's facts carry no fileSystem key and are NTFS."""
    fs = facts.get('fileSystem', 'ntfs') if isinstance(facts, dict) else None
    if fs not in SHRINK_FILESYSTEMS:
        raise ValueError('Unsupported file system')
    return fs


def fs_volume_bytes(fs, target, sector, unit):
    """Volume bytes the file system's resize produces for a partition of `target` bytes
    (same rules as the NTFS and Linux workers): ntfs ((T-sector)//cluster)*cluster+sector;
    ext4 (T//group)*group (whole block groups only); btrfs (T//sectorsize)*sectorsize."""
    if fs == 'ntfs':
        return ((target - sector) // unit) * unit + sector
    if fs in ('ext4', 'btrfs'):
        return (target // unit) * unit
    raise ValueError('Unsupported file system')


def ntfs_volume_bytes(target, sector, cluster):
    """Volume bytes ntfsresize produces for target T (Faz 2 name, kept for its callers)."""
    return fs_volume_bytes('ntfs', target, sector, cluster)


def shrink_facts_for(facts, size, sector):
    """Shape and geometry of a worker's shrink facts for a partition of `size` bytes.

    NTFS facts (no fileSystem key, or 'ntfs'): volume = k*cluster + sector,
    resumable exactly when at least one cluster short. ext4: volume a whole
    number of 1 KiB, resumable exactly when at least one block group (its
    clusterBytes) short. Btrfs: volume a whole number of sectorsize units, resumable exactly when
    at least one unit short."""
    if not isinstance(facts, dict) or set(facts) - {'fileSystem'} != SHRINK_FACT_KEYS:
        raise ValueError('Invalid shrink facts')
    try:
        fs = shrink_filesystem(facts)
    except ValueError:
        raise ValueError('Invalid shrink facts') from None
    device, volume, cluster, minimum = (facts[key] for key in ('deviceBytes', 'volumeBytes', 'clusterBytes', 'minimumBytes'))
    low, high = SHRINK_UNIT_BOUNDS[fs]
    if (any(type(value) is not int for value in (device, volume, cluster, minimum))
            or not max(low, sector if fs == 'ntfs' else 512) <= cluster <= high or cluster & (cluster - 1)
            or device != size or not 0 < minimum <= volume <= device
            or facts['state'] not in ('clean', 'resumable')
            or not isinstance(facts['inspectionFingerprint'], str)
            or not re.fullmatch('[0-9a-f]{64}', facts['inspectionFingerprint'])):
        raise ValueError('Invalid shrink facts')
    resumable = facts['state'] == 'resumable'
    if fs == 'ntfs':
        bad = minimum % sector or (volume - sector) % cluster or (device - volume >= cluster) != resumable
    elif fs == 'ext4':
        bad = volume % 1024 or (device - volume >= cluster) != resumable
    else:
        bad = volume % cluster or (device - volume >= cluster) != resumable
    if bad:
        raise ValueError('Invalid shrink facts')
    return dict(facts)


def shrink_plan(snapshot, number, ro_bytes, facts, keep_floor_bytes, esp, esp_bytes_ok):
    """Shorten an NTFS, ext4 or Btrfs partition `number` (same start, earlier end)
    and lay out [ESP] -> boot -> root in the freed tail [new end + 1, old end],
    aligned inward.

    `facts` is the file system worker's shrink facts for this partition (NTFS
    facts may omit fileSystem); a 'resumable' volume (already shrunk by an
    earlier attempt) fixes the retained size at ceil_MiB(volumeBytes) and
    `ro_bytes` is ignored. The produced volume follows fs_volume_bytes and must
    fit the shortened partition and hold the file system's minimum. ESP rules
    are replace's."""
    s = normalize_snapshot(snapshot)
    integer(number, 1, s['entryCount'])
    integer(ro_bytes, 1, MAX_BYTES)
    if esp is not None and (not isinstance(esp, dict) or set(esp) != {'number'}):
        raise ValueError('Invalid ESP choice')
    if esp is not None:
        integer(esp['number'], 1, s['entryCount'])
    if type(esp_bytes_ok) is not bool:
        raise ValueError('Invalid ESP budget verdict')
    rows = [p for p in s['partitions'] if p['number'] == number]
    if len(rows) != 1:
        raise ValueError('Shrunk partition missing')
    source = rows[0]
    # The file-system signature is the candidate probe's; here: an entry of a
    # type that file system may live in, without the platform-required bit (as
    # WinRE may carry), with that file system's facts.
    fs = shrink_filesystem(facts)
    if source['typeGuid'] not in SHRINK_SOURCE_TYPES[fs] or int(source['attributesHex'], 16) & 1:
        raise ValueError('Unsupported file system')
    sector = s['logicalSectorBytes']; align = 1048576 // sector
    start, old_end = source['startSector'], source['endSector']
    size = (old_end - start + 1) * sector
    f = shrink_facts_for(facts, size, sector)
    integer(keep_floor_bytes, 1, MAX_BYTES)
    if keep_floor_bytes % 1048576 or keep_floor_bytes < f['minimumBytes']:
        raise ValueError('Invalid keep floor')
    esps = [p['number'] for p in s['partitions'] if p['typeGuid'] == ESP_TYPE]
    if len(esps) > 1 or esp is None and esps:
        raise ValueError('Ambiguous ESP')
    if esp is not None and esps != [esp['number']]:
        raise ValueError('ESP not on this disk')
    if esp is not None and not esp_bytes_ok:
        raise ValueError('Insufficient ESP space')
    cluster = f['clusterBytes']
    resume = f['state'] == 'resumable'
    if resume:
        retained = -(-f['volumeBytes'] // 1048576) * 1048576
        # The partition must end exactly where this volume would come from: never inside it.
        if retained >= size or fs_volume_bytes(fs, retained, sector, cluster) != f['volumeBytes']:
            raise ValueError('Resumable volume mismatch')
    else:
        retained = (size - ro_bytes) // 1048576 * 1048576
        if retained < keep_floor_bytes or fs_volume_bytes(fs, retained, sector, cluster) < f['minimumBytes']:
            raise ValueError('Below keep floor')
    produced = fs_volume_bytes(fs, retained, sector, cluster)
    if not f['minimumBytes'] <= produced <= retained or retained % sector:
        raise ValueError('Invalid shrink target')
    if not resume and produced >= f['volumeBytes']:
        # The rounding unit (an ext4 group of 64 KiB blocks: up to 4 GiB) eats the whole cut: nothing to shrink.
        raise ValueError('Range too small')
    new_end = start + retained // sector - 1
    tail_start = (new_end + 1 + align - 1) // align * align
    tail_end = (old_end + 1) // align * align - 1
    need = (BOOT_BYTES + MIN_ROOT_BYTES + (ESP_BYTES if esp is None else 0)) // sector
    if tail_end < tail_start or tail_end - tail_start + 1 < need:
        raise ValueError('Range too small')
    used = {p['number'] for p in s['partitions']}
    created = ['boot', 'root'] if esp is not None else ['esp', 'boot', 'root']
    if len([n for n in range(1, s['entryCount'] + 1) if n not in used]) < len(created):
        raise ValueError('No unused GPT slot')
    cursor = tail_start; choices = {}
    if esp is None:
        choices['esp'] = {'source': 'create', 'startSector': cursor, 'endSector': cursor + ESP_BYTES // sector - 1}
        cursor += ESP_BYTES // sector
    else:
        choices['esp'] = {'source': 'existing', 'number': esp['number'], 'formatOnInstall': False}
    choices['boot'] = {'source': 'create', 'startSector': cursor, 'endSector': cursor + BOOT_BYTES // sector - 1}
    choices['root'] = {'source': 'create', 'startSector': cursor + BOOT_BYTES // sector, 'endSector': tail_end}
    # The fingerprint stays the real table's: the plan is approved against it.
    virtual = dict(s, partitions=[dict(p, endSector=new_end) if p['number'] == number else p for p in s['partitions']])
    plan = manual_plan(virtual, choices, esp_floor=False, esp_any_attributes=True)
    if number in {plan[role]['number'] for role in ROLES}:
        raise ValueError('One partition cannot serve two roles')
    plan['mode'] = 'shrink'
    plan['shrunk'] = {'number': number, 'partitionGuid': source['partitionGuid'], 'startSector': start,
                      'oldEndSector': old_end, 'newEndSector': new_end, 'targetBytes': retained, 'resume': resume,
                      'roBytes': ro_bytes, 'inspectionFingerprint': f['inspectionFingerprint'], 'fileSystem': fs}
    return plan


def shrink_slots(plan):
    """GPT entries the install may change: N (endSector only) and the new slots, for read_snapshot(shrunk=N)."""
    if not isinstance(plan, dict) or plan.get('mode') != 'shrink' or not isinstance(plan.get('shrunk'), dict):
        raise ValueError('Invalid shrink plan')
    number = plan['shrunk'].get('number')
    if type(number) is not int:
        raise ValueError('Invalid shrink plan')
    slots = [number] + [plan[role]['number'] for role in ROLES if plan[role]['source'] == 'create']
    if (len(set(slots)) != len(slots) or len(slots) > len(ROLES) + 1
            or any(type(n) is not int for n in slots)):
        raise ValueError('Invalid shrink plan')
    return slots


def shrink_intent_choices(value, expected):
    """Strict parse of a confirmed shrink plan; returns the request it was built from.

    The caller takes fresh facts (same inspectionFingerprint), rebuilds the plan
    from a fresh snapshot and requires equality."""
    if (not isinstance(value, dict) or set(value) != {'schemaVersion', 'layoutVersion', 'mode', 'device', 'tableFingerprint',
                                                      'fileSystem', 'diskSwap', 'subvolumes', 'shrunk', *ROLES}
            or type(value['schemaVersion']) is not int or value['schemaVersion'] != 1
            or type(value['layoutVersion']) is not int or value['layoutVersion'] != LAYOUT_VERSION
            or value['mode'] != 'shrink' or value['fileSystem'] != 'btrfs' or value['diskSwap'] is not False
            or identity(value['device']) != identity(expected)
            or not isinstance(value['tableFingerprint'], str) or not re.fullmatch('[0-9a-f]{64}', value['tableFingerprint'])
            or value['subvolumes'] != {'root': '/', 'home': '/home', 'var_log': '/var/log', 'var_cache': '/var/cache', 'var_tmp': '/var/tmp'}):
        raise ValueError('Invalid shrink intent')
    shrunk = value['shrunk']
    if not isinstance(shrunk, dict) or set(shrunk) != SHRUNK_KEYS:
        raise ValueError('Invalid shrink intent')
    number = integer(shrunk['number'], 1, 4096)
    start = integer(shrunk['startSector'], 0, MAX_BYTES)
    new_end = integer(shrunk['newEndSector'], start, MAX_BYTES)
    integer(shrunk['oldEndSector'], new_end + 1, MAX_BYTES)
    target = integer(shrunk['targetBytes'], 1048576, MAX_BYTES)
    if target % 1048576 or target % (new_end - start + 1) or target // (new_end - start + 1) not in (512, 4096):
        raise ValueError('Invalid shrink intent')
    if type(shrunk['resume']) is not bool or shrunk['fileSystem'] not in SHRINK_FILESYSTEMS:
        raise ValueError('Invalid shrink intent')
    ro_bytes = integer(shrunk['roBytes'], 1, MAX_BYTES)
    guid(shrunk['partitionGuid'])
    fingerprint = shrunk['inspectionFingerprint']
    if not isinstance(fingerprint, str) or not re.fullmatch('[0-9a-f]{64}', fingerprint):
        raise ValueError('Invalid shrink intent')
    for role in ROLES:
        row = value[role]
        fields = {'source', 'number', 'startSector', 'endSector', 'typeGuid', 'fileSystem', 'mountPoint', 'formatOnInstall'}
        if not isinstance(row, dict):
            raise ValueError('Invalid shrink binding')
        existing = role == 'esp' and row.get('source') == 'existing'
        if existing:
            fields |= {'partitionGuid', 'attributesHex'}
        elif row.get('source') != 'create':
            raise ValueError('Invalid shrink binding')
        if set(row) != fields or type(row['formatOnInstall']) is not bool:
            raise ValueError('Invalid shrink binding')
        integer(row['number'], 1, 4096); begin = integer(row['startSector'], 0, MAX_BYTES); integer(row['endSector'], begin, MAX_BYTES)
        if (row['typeGuid'] != ROLE_TYPES[role] or row['fileSystem'] != ROLE_FILESYSTEMS[role] or row['mountPoint'] != ROLE_MOUNTS[role]
                or row['formatOnInstall'] is not (not existing) or row['number'] == number):
            raise ValueError('Unsupported shrink binding')
        if existing:
            guid(row['partitionGuid'])
            if not isinstance(row['attributesHex'], str) or not re.fullmatch('[0-9a-f]{16}', row['attributesHex']):
                raise ValueError('Unsupported attributes')
    return {'number': number, 'roBytes': ro_bytes, 'partitionGuid': shrunk['partitionGuid'],
            'inspectionFingerprint': fingerprint}


# ---- Manual plan v2 (schemaVersion 2): a user-defined layout. Pure; no probes. ----
# Mirrors lib/models/manual_plan_v2.dart check for check, so both reject with the
# same code (test/scripts/manual_plan_v2_parity.py). The schema is documented in
# outputs/ui-review/manual-v2/progress.md (Task 1).
MIB = 1048576
V2_MAX_MIB = MAX_BYTES // MIB
V2_MAX_OPERATIONS = 64
V2_KEYS = {'delete': {'kind', 'number'},
           'keep': {'kind', 'number', 'fileSystem', 'mountPoint', 'mountOptions'},
           'resize': {'kind', 'number', 'sizeMiB', 'fileSystem', 'mountPoint', 'mountOptions'},
           'format': {'kind', 'number', 'fileSystem', 'mountPoint', 'label', 'mountOptions', 'gptName', 'flags', 'reservedPercent'},
           'create': {'kind', 'startMiB', 'sizeMiB', 'fileSystem', 'mountPoint', 'label', 'mountOptions', 'gptName', 'flags', 'reservedPercent'}}
V2_FILESYSTEMS = {'create': ('btrfs', 'ext4', 'xfs', 'vfat', 'swap', 'none'), 'format': ('btrfs', 'ext4', 'xfs', 'vfat', 'swap', 'none'),
                  'keep': ('btrfs', 'ext4', 'xfs', 'vfat', 'swap', 'ntfs'), 'resize': ('btrfs', 'ext4', 'xfs', 'ntfs')}
V2_MOUNT_FILESYSTEMS = {'/': ('btrfs', 'ext4', 'xfs'), '/home': ('btrfs', 'ext4', 'xfs'), '/var': ('btrfs', 'ext4', 'xfs'),
                        '/tmp': ('btrfs', 'ext4', 'xfs'), '/boot': ('ext4',), '/boot/efi': ('vfat',), 'swap': ('swap',)}
V2_CUSTOM_FILESYSTEMS = ('btrfs', 'ext4', 'xfs', 'vfat', 'ntfs')
# A custom path may not be, or lie under, one of these (/boot and /boot/efi themselves are standard).
V2_RESERVED_PATHS = ('/proc', '/sys', '/dev', '/run', '/usr', '/etc', '/bin', '/sbin', '/lib', '/lib64', '/boot', '/var/run', '/var/lock',
                     '/efi')
V2_PATH_COMPONENT = r'[A-Za-z0-9_][A-Za-z0-9_.-]{0,63}'
V2_LABEL_MAX = {'btrfs': 64, 'ext4': 16, 'xfs': 12, 'vfat': 11, 'swap': 15}
V2_FLAGS = ('bios_grub', 'boot', 'esp', 'hidden', 'msftdata')  # canonical order
V2_TYPE_FLAGS = ('bios_grub', 'esp', 'msftdata')  # at most one: each sets the type GUID
SWAP_TYPE = '0657fd6d-a4ab-43c4-84e5-0933c84b4f4f'
BIOS_BOOT_TYPE = '21686148-6449-6e6f-744e-656564454649'
V2_FS_MIN_MIB = {'btrfs': 256, 'ext4': 32, 'xfs': 300, 'vfat': 64, 'swap': 32, 'none': 1, 'ntfs': 1}
V2_VFAT_4K_MIN_MIB = 288  # FAT32 needs 65525 clusters; a cluster is at least one 4 KiB sector
V2_ROLE_MIN_MIB = {'/': 10240, '/boot': 512, '/boot/efi': 256}
V2_RESIZE_TYPES = {'ntfs': (BASIC_DATA_TYPE,), 'ext4': (LINUX_TYPE, BASIC_DATA_TYPE), 'btrfs': (LINUX_TYPE, BASIC_DATA_TYPE),
                   'xfs': (LINUX_TYPE, BASIC_DATA_TYPE)}
V2_SHRINKABLE = ('ntfs', 'ext4', 'btrfs')
V2_OPTION_FLAGS = {'*': ('lazytime', 'noatime', 'noauto', 'nodev', 'nodiratime', 'noexec', 'nofail', 'nosuid', 'relatime', 'ro',
                         'strictatime', 'x-gvfs-show', 'x-systemd.automount'),
                   'btrfs': ('autodefrag', 'discard', 'noautodefrag', 'nodiscard', 'nossd', 'ssd'),
                   'ext4': ('discard', 'nodiscard'), 'xfs': ('discard', 'nodiscard'), 'vfat': ('flush', 'utf8'),
                   'ntfs': ('discard', 'windows_names')}
_V2_COMPRESS = 'zstd(?::(?:[1-9]|1[0-5]))?|lzo|zlib(?::[1-9])?|no'
_V2_MODE = '[0-7]{3,4}'
_V2_ID = '0|[1-9][0-9]{0,4}'
_V2_SECONDS = '[1-9][0-9]{0,2}'
V2_OPTION_VALUES = {'*': {'x-systemd.device-timeout': '(?:0|[1-9][0-9]{0,3})s'},
                    'btrfs': {'commit': _V2_SECONDS, 'compress': _V2_COMPRESS, 'compress-force': _V2_COMPRESS, 'space_cache': 'v2'},
                    'ext4': {'commit': _V2_SECONDS, 'data': 'ordered|writeback|journal', 'errors': 'continue|remount-ro|panic'},
                    'vfat': {'dmask': _V2_MODE, 'fmask': _V2_MODE, 'gid': _V2_ID, 'shortname': 'lower|win95|winnt|mixed',
                             'uid': _V2_ID, 'umask': _V2_MODE},
                    'ntfs': {'dmask': _V2_MODE, 'fmask': _V2_MODE, 'gid': _V2_ID, 'uid': _V2_ID, 'umask': _V2_MODE}}
V2_OPTION_LIMITS = {'commit': 300, 'gid': 65535, 'uid': 65535}
V2_OPTION_CONFLICTS = (('noatime', 'relatime', 'strictatime'), ('discard', 'nodiscard'), ('nossd', 'ssd'),
                       ('autodefrag', 'noautodefrag'), ('compress', 'compress-force'))
V2_OPTION_FORBIDDEN = {'/': ('noauto', 'nodev', 'noexec', 'nofail', 'nosuid', 'ro', 'x-systemd.automount'),
                       '/boot': ('noauto', 'ro', 'x-systemd.automount'), '/boot/efi': ('noauto', 'ro', 'x-systemd.automount'),
                       '/var': ('noauto', 'ro', 'x-systemd.automount')}
# Phase 2a / E: the optional `subvolumes` list of a new Btrfs root (absent = the standard list). `root` is mounted at /;
# a subvolume may stay unmounted (null). Names and compression are closed sets. Compression is the subvolume root's
# `compression` property (algorithm only; Btrfs has no per-subvolume level; `none` = compression off). The handoff
# carries names only, so a standard name exists only at its standard mount point (G/E review E2, E3).
V2_SUBVOLUME_NAME = r'[A-Za-z0-9_][A-Za-z0-9_.-]{0,31}'
V2_SUBVOLUME_COMPRESS = r'zstd|lzo|zlib|none'
V2_STANDARD_SUBVOLUMES = {'root': '/', 'home': '/home', 'var_log': '/var/log', 'var_cache': '/var/cache', 'var_tmp': '/var/tmp'}
V2_SUBVOLUMES_LIMIT = 16
V2_SUBVOLUME_RESERVED = ('/boot', '/boot/efi')
# Phase 2a / F: `encrypt` (optional, create/format only) = LUKS2 under a new btrfs/ext4/xfs file system that is mounted
# (never /boot, the ESP, swap or an unmounted row); an encrypted / needs a separate (never encrypted) /boot.
V2_OPTIONAL_KEYS = {'encrypt'}
V2_ENCRYPT_FILESYSTEMS = ('btrfs', 'ext4', 'xfs')


class ManualPlanError(ValueError):
    """A v2 rejection; `code` is the same string the Dart model throws."""
    def __init__(self, code):
        super().__init__(code)
        self.code = code


def _v2_int(value, low, high, code):
    if type(value) is not int or not low <= value <= high:
        raise ManualPlanError(code)
    return value


def _v2_mount(value):
    if value is None or value == '':
        return None
    if value == 'swap':
        return value
    if not isinstance(value, str) or not value.startswith('/') or len(value) > 256:
        raise ManualPlanError('mount_point')
    path = re.sub('/+', '/', value)
    if len(path) > 1 and path.endswith('/'):
        path = path[:-1]
    if path != '/':
        parts = path[1:].split('/')
        if (len(path) > 128 or len(parts) > 8 or any(not re.fullmatch(V2_PATH_COMPONENT, p) for p in parts)
                or path not in V2_MOUNT_FILESYSTEMS and any(path == r or path.startswith(r + '/') for r in V2_RESERVED_PATHS)):
            raise ManualPlanError('mount_point')
    return path


def _v2_label(value, fs):
    if value is None or value == '':
        return None
    if not isinstance(value, str) or fs not in V2_LABEL_MAX:
        raise ManualPlanError('label')
    if fs == 'vfat':  # FAT labels are upper case; '.' and most punctuation are not allowed
        if not re.fullmatch('[A-Za-z0-9_][A-Za-z0-9_-]{0,10}', value):
            raise ManualPlanError('label')
        return value.upper()
    if len(value) > V2_LABEL_MAX[fs] or not re.fullmatch('[A-Za-z0-9_.][A-Za-z0-9_.-]*', value):
        raise ManualPlanError('label')
    return value


def _v2_gpt_name(value):
    if value is None:
        return None
    if not isinstance(value, str) or len(value) > 256:
        raise ManualPlanError('gpt_name')
    name = re.sub(' +', ' ', value.strip(' '))
    if name == '':
        return None
    if len(name) > 36 or not re.fullmatch('[A-Za-z0-9_.-]+(?: [A-Za-z0-9_.-]+)*', name):
        raise ManualPlanError('gpt_name')
    return name


def _v2_flags(value, fs, mount):
    if not isinstance(value, list) or len(value) > 8 or any(not isinstance(f, str) or f not in V2_FLAGS for f in value):
        raise ManualPlanError('flags')
    flags = sorted(set(value))
    if (sum(f in V2_TYPE_FLAGS for f in flags) > 1
            or 'esp' in flags and (fs != 'vfat' or mount not in (None, '/boot/efi'))
            or 'bios_grub' in flags and (fs != 'none' or mount is not None)
            or 'msftdata' in flags and (fs == 'swap' or mount in ('/', '/boot', '/boot/efi'))):
        raise ManualPlanError('flags')
    if mount == '/boot/efi' and 'esp' not in flags:
        raise ManualPlanError('esp_type')
    return flags


def _v2_options(value, fs, mount):
    if not isinstance(value, list) or len(value) > 16 or any(not isinstance(t, str) for t in value):
        raise ManualPlanError('mount_options')
    tokens = sorted(set(value))
    if tokens and mount in (None, 'swap'):
        raise ManualPlanError('mount_options')
    flags = V2_OPTION_FLAGS['*'] + V2_OPTION_FLAGS.get(fs, ())
    values = dict(V2_OPTION_VALUES['*'], **V2_OPTION_VALUES.get(fs, {}))
    keys = []
    for token in tokens:
        key, eq, val = token.partition('=')
        if eq:
            if (key not in values or not re.fullmatch(values[key], val)
                    or key in V2_OPTION_LIMITS and int(val) > V2_OPTION_LIMITS[key]):
                raise ManualPlanError('mount_options')
        elif token not in flags:
            raise ManualPlanError('mount_options')
        if key in keys or key in V2_OPTION_FORBIDDEN.get(mount, ()):
            raise ManualPlanError('mount_options')
        keys.append(key)
    if any(sum(k in group for k in keys) > 1 for group in V2_OPTION_CONFLICTS):
        raise ManualPlanError('mount_options')
    return tokens


def _v2_operation(op):
    if not isinstance(op, dict):
        raise ManualPlanError('shape')
    kind = op.get('kind')
    if not isinstance(kind, str) or kind not in V2_KEYS:
        raise ManualPlanError('kind')
    if set(op) - (V2_OPTIONAL_KEYS if kind in ('create', 'format') else set()) != V2_KEYS[kind]:
        raise ManualPlanError('shape')
    out = {'kind': kind}
    if kind == 'create':
        out['startMiB'] = _v2_int(op['startMiB'], 0, V2_MAX_MIB, 'size')
    else:
        out['number'] = _v2_int(op['number'], 1, 4096, 'number')
    if kind in ('create', 'resize'):
        out['sizeMiB'] = _v2_int(op['sizeMiB'], 1, V2_MAX_MIB, 'size')
    if kind == 'delete':
        return out
    fs = op['fileSystem']
    if not isinstance(fs, str) or fs not in V2_FILESYSTEMS[kind]:
        raise ManualPlanError('file_system')
    mount = _v2_mount(op['mountPoint'])
    if mount is not None and fs not in V2_MOUNT_FILESYSTEMS.get(mount, V2_CUSTOM_FILESYSTEMS):
        raise ManualPlanError('mount_fs')
    out.update(fileSystem=fs, mountPoint=mount)
    if kind in ('create', 'format'):
        out['label'] = _v2_label(op['label'], fs)
        out['gptName'] = _v2_gpt_name(op['gptName'])
        out['flags'] = _v2_flags(op['flags'], fs, mount)
        reserved = op['reservedPercent']
        if fs == 'ext4' and (type(reserved) is not int or not 0 <= reserved <= 50) or fs != 'ext4' and reserved is not None:
            raise ManualPlanError('reserved_percent')
        out['reservedPercent'] = reserved
    out['mountOptions'] = _v2_options(op['mountOptions'], fs, mount)
    if kind == 'keep' and mount is None:
        raise ManualPlanError('noop')  # an unmounted, unchanged partition is simply not listed
    if 'encrypt' in op:  # Phase 2a / F: LUKS2 on a new file system; absent = false (canonical form omits false)
        if type(op['encrypt']) is not bool or op['encrypt'] and (fs not in V2_ENCRYPT_FILESYSTEMS or mount in (None, '/boot')):
            raise ManualPlanError('encrypt')
        if op['encrypt']:
            out['encrypt'] = True
    return out


def _v2_subvolumes(value):
    """Canonical subvolume list: `root` first, then by name; ManualPlanError('subvolumes') otherwise."""
    if not isinstance(value, list) or not 1 <= len(value) <= V2_SUBVOLUMES_LIMIT:
        raise ManualPlanError('subvolumes')
    out = []
    for item in value:
        if not isinstance(item, dict) or set(item) != {'name', 'mountPoint', 'compress'}:
            raise ManualPlanError('subvolumes')
        name, compress = item['name'], item['compress']
        if not isinstance(name, str) or not re.fullmatch(V2_SUBVOLUME_NAME, name):
            raise ManualPlanError('subvolumes')
        if compress is not None and (not isinstance(compress, str) or not re.fullmatch(V2_SUBVOLUME_COMPRESS, compress)):
            raise ManualPlanError('subvolumes')
        try:
            mount = _v2_mount(item['mountPoint'])
        except ManualPlanError:
            raise ManualPlanError('subvolumes') from None
        if mount == 'swap' or mount in V2_SUBVOLUME_RESERVED or (mount == '/') != (name == 'root'):
            raise ManualPlanError('subvolumes')
        if name in V2_STANDARD_SUBVOLUMES and mount != V2_STANDARD_SUBVOLUMES[name]:
            raise ManualPlanError('subvolumes')
        out.append({'name': name, 'mountPoint': mount, 'compress': compress})
    names = [v['name'] for v in out]; mounts = [v['mountPoint'] for v in out if v['mountPoint'] is not None]
    if 'root' not in names or len(set(names)) != len(names) or len(set(mounts)) != len(mounts):
        raise ManualPlanError('subvolumes')
    return sorted(out, key=lambda v: (v['name'] != 'root', v['name']))


def manual_request_v2(value):
    """Canonical form of a v2 manual request (without its snapshot), or ManualPlanError."""
    if (not isinstance(value, dict) or set(value) - {'subvolumes'} != {'schemaVersion', 'mode', 'newTable', 'operations'}
            or type(value['schemaVersion']) is not int or value['schemaVersion'] != 2 or value['mode'] != 'manual'
            or type(value['newTable']) is not bool or not isinstance(value['operations'], list)):
        raise ManualPlanError('shape')
    if len(value['operations']) > V2_MAX_OPERATIONS:
        raise ManualPlanError('too_many_operations')
    ops = [_v2_operation(op) for op in value['operations']]
    ops.sort(key=lambda o: (1, o['startMiB']) if o['kind'] == 'create' else (0, o['number']))
    numbers = [o['number'] for o in ops if o['kind'] != 'create']
    starts = [o['startMiB'] for o in ops if o['kind'] == 'create']
    if value['newTable'] and numbers:
        raise ManualPlanError('new_table_ops')
    if len(set(numbers)) != len(numbers):
        raise ManualPlanError('duplicate_slot')
    if len(set(starts)) != len(starts):
        raise ManualPlanError('overlap')
    out = {'schemaVersion': 2, 'mode': 'manual', 'newTable': value['newTable'], 'operations': ops}
    if 'subvolumes' in value:
        out['subvolumes'] = _v2_subvolumes(value['subvolumes'])
    return out


def _v2_type(flags, fs):
    type_guid = (ESP_TYPE if 'esp' in flags else BIOS_BOOT_TYPE if 'bios_grub' in flags else BASIC_DATA_TYPE if 'msftdata' in flags
                 else SWAP_TYPE if fs == 'swap' else LINUX_TYPE)
    return type_guid, f"{(1 << 62 if 'hidden' in flags else 0) | (4 if 'boot' in flags else 0):016x}"


def manual_plan_v2(snapshot, request):
    """Resolve a v2 manual request against a snapshot: sector placement, slot
    numbers, type GUIDs and attributes of every affected slot, or ManualPlanError.

    Shape and layout only. Device probes, admission (other systems, occupied
    ESPs, file-system facts) and the preservation proof are the helper's."""
    req = manual_request_v2(request)
    try:
        s = normalize_snapshot(snapshot)
    except (ValueError, TypeError, KeyError):
        raise ManualPlanError('snapshot') from None
    if s.get('partitionTable') == 'other' and not req['newTable']:  # no GPT to keep: only a new table
        raise ManualPlanError('new_table_required')
    sector = s['logicalSectorBytes']; spm = MIB // sector
    if req['newTable']:  # the fresh table sfdisk/sgdisk write: 128 entries of 128 bytes
        reserved = 16384 // sector
        first, last, entries = 2 + reserved, s['device']['size'] // sector - reserved - 2, 128
    else:
        first, last, entries = s['firstUsableSector'], s['lastUsableSector'], s['entryCount']
    by_number = {p['number']: p for p in s['partitions']}

    def minimum(kind, fs, mount, length):
        need = 0 if kind == 'keep' else V2_VFAT_4K_MIN_MIB if fs == 'vfat' and sector == 4096 else V2_FS_MIN_MIB[fs]
        if mount in V2_ROLE_MIN_MIB and not (kind == 'keep' and mount == '/boot/efi'):  # a kept ESP's budget is measured
            need = max(need, V2_ROLE_MIN_MIB[mount])
        if length * sector < need * MIB:
            raise ManualPlanError('below_minimum')

    rows = []; removed = []; touched = set()
    for op in req['operations']:
        if op['kind'] == 'create':
            continue
        p = by_number.get(op['number'])
        if p is None:
            raise ManualPlanError('unknown_slot')
        touched.add(p['number'])
        if op['kind'] != 'keep' and int(p['attributesHex'], 16) & 1:  # platform required
            raise ManualPlanError('protected_slot')
        if op['kind'] == 'delete':
            removed.append(dict(p))
            continue
        if op['kind'] == 'keep' and op['mountPoint'] == '/boot/efi' and p['typeGuid'] != ESP_TYPE:
            raise ManualPlanError('esp_type')
        start, end = p['startSector'], p['endSector']
        if op['kind'] == 'resize':
            if p['typeGuid'] not in V2_RESIZE_TYPES[op['fileSystem']]:
                raise ManualPlanError('resize_type')
            length = op['sizeMiB'] * spm
            if length == end - start + 1:
                raise ManualPlanError('noop')
            if length < end - start + 1 and op['fileSystem'] not in V2_SHRINKABLE:
                raise ManualPlanError('resize_type')
            end = start + length - 1
            if end > last:
                raise ManualPlanError('outside_disk')
        minimum(op['kind'], op['fileSystem'], op['mountPoint'], end - start + 1)
        row = {'operation': op['kind'], 'number': p['number'], 'startSector': start, 'endSector': end}
        if op['kind'] == 'resize':
            row['oldEndSector'] = p['endSector']
        if op['kind'] == 'format':
            row['typeGuid'], row['attributesHex'] = _v2_type(op['flags'], op['fileSystem'])
        else:
            row['typeGuid'], row['attributesHex'] = p['typeGuid'], p['attributesHex']
        row['partitionGuid'] = p['partitionGuid']
        row.update({key: op[key] for key in ('fileSystem', 'mountPoint', 'mountOptions')})
        if op['kind'] == 'format':
            row.update({key: op[key] for key in ('label', 'gptName', 'flags', 'reservedPercent')})
            if op.get('encrypt'):
                row['encrypt'] = True
        rows.append(row)
    if req['newTable']:
        removed = [dict(p) for p in sorted(s['partitions'], key=lambda p: p['number'])]
    created = []
    for op in req['operations']:
        if op['kind'] != 'create':
            continue
        start = op['startMiB'] * spm; end = start + op['sizeMiB'] * spm - 1
        if start < first or end > last:
            raise ManualPlanError('outside_disk')
        minimum('create', op['fileSystem'], op['mountPoint'], end - start + 1)
        type_guid, attributes = _v2_type(op['flags'], op['fileSystem'])
        created.append({'operation': 'create', 'number': None, 'startSector': start, 'endSector': end, 'typeGuid': type_guid,
                        'attributesHex': attributes, **{key: op[key] for key in ('fileSystem', 'mountPoint', 'mountOptions', 'label',
                                                                                 'gptName', 'flags', 'reservedPercent')}})
        if op.get('encrypt'):
            created[-1]['encrypt'] = True
    untouched = [] if req['newTable'] else [p for p in s['partitions'] if p['number'] not in touched]
    final = sorted([(r['startSector'], r['endSector']) for r in rows + created]
                   + [(p['startSector'], p['endSector']) for p in untouched])
    if any(b[0] <= a[1] for a, b in zip(final, final[1:])):
        raise ManualPlanError('overlap')
    if len(final) > V2_MAX_PARTITIONS:
        raise ManualPlanError('slots')
    used = {r['number'] for r in rows} | {p['number'] for p in untouched}
    free = (n for n in range(1, entries + 1) if n not in used)
    for row in created:  # creates are in start order: new slots follow the disk
        row['number'] = next(free, None)
        if row['number'] is None:
            raise ManualPlanError('slots')
    mounts = [r['mountPoint'] for r in rows + created if r['mountPoint'] not in (None, 'swap')]
    if len(set(mounts)) != len(mounts):
        raise ManualPlanError('duplicate_mount')
    if '/' not in mounts:
        raise ManualPlanError('no_root')
    if '/boot/efi' not in mounts:
        raise ManualPlanError('no_esp')
    # G4: a kept ESP is mounted only as the ESP (another system's loaders never at a writable data path).
    if any(r['operation'] == 'keep' and r['typeGuid'] == ESP_TYPE and r['mountPoint'] not in (None, '/boot/efi') for r in rows):
        raise ManualPlanError('esp_mount')
    # G3: nothing below a kept or resized mount: stage 4 would make (or find non-empty) its mount point dir inside the
    # kept file system after the table writes. A kept / or /boot is Dart's kept_system refusal (phase 1).
    kept = [r['mountPoint'] for r in rows if r['operation'] in ('keep', 'resize') and r['mountPoint'] not in (None, 'swap', '/', '/boot')]
    if any(m.startswith(k + '/') for k in kept for m in mounts):
        raise ManualPlanError('below_kept')
    # Phase 2a / F: GRUB reads the kernels from an unencrypted /boot; an encrypted / never holds them.
    if any(r['mountPoint'] == '/' and r.get('encrypt') for r in rows + created) and '/boot' not in mounts:
        raise ManualPlanError('encrypt_boot')
    result = {'schemaVersion': 2, 'mode': 'manual', 'device': dict(s['device']), 'tableFingerprint': s['tableFingerprint'],
              'logicalSectorBytes': sector, 'newTable': req['newTable'], 'firstUsableSector': first, 'lastUsableSector': last,
              'partitions': sorted(rows + created, key=lambda r: r['startSector']), 'removed': removed}
    if 'subvolumes' in req:  # Phase 2a / E: only a new (created or formatted) Btrfs root; never below a partition's mount
        root = next(r for r in rows + created if r['mountPoint'] == '/')
        if root['fileSystem'] != 'btrfs' or root['operation'] not in ('create', 'format'):
            raise ManualPlanError('subvolumes_root')
        parts = [m for m in mounts if m != '/']
        if any(v['mountPoint'] not in (None, '/') and any(v['mountPoint'] == p or v['mountPoint'].startswith(p + '/') for p in parts)
               for v in req['subvolumes']):
            raise ManualPlanError('subvolume_mount')
        result['subvolumes'] = [dict(v) for v in req['subvolumes']]
    return result


# ---- Manual v2 probe and preservation proof ----
# A v2 plan owns slots: deleted, created, resized (endSector only) and formatted (type and
# attributes, and the name when the plan sets one). Every byte of the table outside the owned
# fields is in the preservation fingerprint, which a later probe must reproduce exactly; each owned
# slot must be in its exact state before or after the plan (or, if masked whole, empty in between).
# Entry states are compared as digests of the lossless v2 rows; an empty slot must be all zero.

def entry_digest(row):
    """Digest of one v2 row (number, extent, GUIDs, attributes and lossless name)."""
    return hashlib.sha256(b'ro-gpt-entry-v2\0'+json.dumps(row,sort_keys=True,separators=(',',':')).encode()).hexdigest()


def layout_digest(snapshot):
    """Digest of a v2 GPT snapshot without its tableFingerprint: the whole decoded table."""
    body={key:value for key,value in snapshot.items() if key!='tableFingerprint'}
    return hashlib.sha256(b'ro-gpt-layout-v2\0'+json.dumps(body,sort_keys=True,separators=(',',':')).encode()).hexdigest()


def _hex64(value):
    return isinstance(value,str) and re.fullmatch('[0-9a-f]{64}',value) is not None


def normalize_owned(value):
    """A proof spec (proof_spec_v2's output, carried in the approval and passed to the worker):
    {"schemaVersion":2,"newTable":false,"slots":[{"number","mask","before","after"}, ...]} with slots
    ascending by number, before/after an entry digest or null (empty entry), or
    {"schemaVersion":2,"newTable":true,"before":<source tableFingerprint>,"after":<layout digest>}."""
    if (not isinstance(value,dict) or type(value.get('schemaVersion')) is not int or value['schemaVersion']!=2
            or type(value.get('newTable')) is not bool or len(json.dumps(value,separators=(',',':')).encode())>V2_MAX_OWNED_JSON):
        raise ValueError('Invalid proof spec')
    if value['newTable']:
        if set(value)!={'schemaVersion','newTable','before','after'} or not _hex64(value['before']) or not _hex64(value['after']):
            raise ValueError('Invalid proof spec')
        return dict(value)
    slots=value.get('slots')
    if set(value)!={'schemaVersion','newTable','slots'} or not isinstance(slots,list) or len(slots)>V2_MAX_OWNED_SLOTS:
        raise ValueError('Invalid proof spec')
    last=0
    for slot in slots:
        if (not isinstance(slot,dict) or set(slot)!={'number','mask','before','after'} or type(slot['number']) is not int
                or not last<slot['number']<=4096 or not isinstance(slot['mask'],str) or slot['mask'] not in V2_MASKS
                or any(slot[k] is not None and not _hex64(slot[k]) for k in ('before','after')) or slot['before']==slot['after']
                or slot['mask']!='entry' and (slot['before'] is None or slot['after'] is None)):
            raise ValueError('Invalid proof spec')
        last=slot['number']
    return {'schemaVersion':2,'newTable':False,'slots':[dict(slot) for slot in slots]}


def _owned_proof(snapshot, raws, geometry, spec):
    count,entry,p_lba,b_lba=geometry;sector=snapshot['logicalSectorBytes'];size=snapshot['device']['size']
    masked=[bytearray(raw) for raw in raws]
    _canonical_pmbr(masked[0],sector,size)
    for raw in (masked[1],masked[4]):raw[16:20]=bytes(4);raw[88:92]=bytes(4)  # header and array CRCs
    rows={p['number']:p for p in snapshot['partitions']};states=[]
    for slot in spec['slots']:
        n=slot['number'];base=(n-1)*entry
        if n>count:raise ValueError('Owned slot outside the GPT entry array')
        if any(raws[2][base:base+entry]):
            if n not in rows:raise ValueError('Owned GPT slot in an unexpected state')  # a zero type with leftover bytes
            now=entry_digest(rows[n])
        else:now=None
        state=('after' if now==slot['after'] else 'before' if now==slot['before']
               else 'empty' if now is None and slot['mask']=='entry' else None)
        if state is None:raise ValueError('Owned GPT slot in an unexpected state')
        states.append({'number':n,'state':state})
        for raw in (masked[2],masked[3]):
            for a,b in V2_MASKS[slot['mask']] or ((0,entry),):raw[base+a:base+b]=bytes(b-a)
    domain=b'ro-gpt-owned-preservation-v2\0'+json.dumps(spec,sort_keys=True,separators=(',',':')).encode()+b'\0'
    proof=hashlib.sha256(domain+struct.pack('<QQQQ',size,sector,p_lba,b_lba))
    for raw in masked:proof.update(struct.pack('<Q',len(raw)));proof.update(raw)
    return {'snapshot':snapshot,'preservationFingerprint':proof.hexdigest(),'slots':states}


def disk_signature(head, tail, size):
    """blkid's name for what a whole disk without a usable GPT holds directly (a file system, a
    container or a RAID/LVM member), from the magic numbers in its first and last MiB, or None.
    Containers first: a LUKS, LVM or RAID member may hold any of the others."""
    def at(raw,offset,magic):return 0<=offset and raw[offset:offset+len(magic)]==magic
    md=struct.pack('<I',0xa92b4efc);base=size-len(tail)
    if at(head,0,b'LUKS\xba\xbe') or at(head,0,b'SKUL\xba\xbe'):return 'crypto_LUKS'
    if at(head,3,b'-FVE-FS-'):return 'BitLocker'
    if any(at(head,512*k,b'LABELONE') and at(head,512*k+24,b'LVM2 001') for k in range(4)):return 'LVM2_member'
    if (at(head,0,md) or at(head,4096,md) or at(tail,((size-8192)&~4095)-base,md)
            or size>=131072 and at(tail,((size&~65535)-65536)-base,md)):return 'linux_raid_member'
    if size>=1024 and at(tail,len(tail)-1024,b'Intel Raid ISM Cfg Sig. '):return 'isw_raid_member'
    # DDF: the anchor header's signature in the last or second-last 512-byte block (either byte order).
    if any(size>=k and at(tail,len(tail)-k,magic) for k in (512,1024) for magic in (b'\xde\x11\xde\x11',b'\x11\xde\x11\xde')):
        return 'ddf_raid_member'
    for offset,magic,name in ((3,b'NTFS    ','ntfs'),(3,b'EXFAT   ','exfat'),(0,b'XFSB','xfs'),(65600,b'_BHRfS_M','btrfs'),
                              (1080,b'\x53\xef','ext4'),(4086,b'SWAPSPACE2','swap'),(4086,b'SWAP-SPACE','swap'),(32769,b'CD001','iso9660'),
                              (82,b'FAT32   ','vfat'),(54,b'FAT16   ','vfat'),(54,b'FAT12   ','vfat')):
        if at(head,offset,magic):return name
    return None


def _other_reason(head, tail, sector, error, signature, kernel):
    """Why `_gpt_table` refused the disk (one of V2_OTHER_REASONS)."""
    mbr=head[:512];occupied=[r for r in (mbr[446+n*16:462+n*16] for n in range(4)) if any(r)]
    signed=mbr[510:512]==b'\x55\xaa';protective=signed and any(r[4]==0xee for r in occupied)
    if protective and len(occupied)>1:return 'hybrid'
    if head[sector:sector+8]==b'EFI PART' or tail[len(tail)-sector:len(tail)-sector+8]==b'EFI PART' or protective:
        return 'gpt_too_large' if str(error) in ('Too many occupied GPT entries','GPT inventory exceeds probe limit','GPT snapshot exceeds output limit') else 'gpt_invalid'
    if not any(head) and not any(tail) and not kernel:return 'blank'
    if signed and occupied and signature is None and all(r[4] for r in occupied):return 'mbr'
    return 'unknown'


def _other_snapshot(read, device, sector, kernel, error=None):
    """A disk without a usable GPT (blank, MBR, hybrid, damaged or beyond the probe's limits):
    identity, sector size, why it has no usable GPT, the kernel's partitions, the whole-disk
    signature and a fingerprint of all of that and of its first and last MiB, so a new-table plan
    is bound to what was seen. `kernel`: {number: (start bytes, size bytes)}."""
    device=identity(device)
    if sector not in (512,4096) or device['size'] % sector:raise ValueError('Unsupported sector geometry')
    if len(kernel)>V2_MAX_PARTITIONS:raise ValueError('Too many kernel partitions')
    span=min(device['size'],V2_RAW_SPAN);digest=hashlib.sha256(b'ro-disk-raw-v1\0'+struct.pack('<QQQ',device['size'],sector,span))
    raws=[]
    for offset in (0,device['size']-span):
        raw=read(offset,span)
        if len(raw)!=span:raise ValueError('Short disk read')
        digest.update(raw);raws.append(raw)
    rows=sorted([n,*kernel[n]] for n in kernel)
    digest.update(json.dumps(rows,separators=(',',':')).encode())
    signature=disk_signature(raws[0],raws[1],device['size'])
    reason=_other_reason(raws[0],raws[1],sector,error,signature,kernel)
    digest.update(b'\0'+json.dumps([reason,signature]).encode())
    return normalize_snapshot({'schemaVersion':2,'partitionTable':'other','device':device,'logicalSectorBytes':sector,
                               'tableFingerprint':digest.hexdigest(),'partitions':[],'reason':reason,'kernelPartitions':rows,
                               'signature':signature},device)


def read_disk(read, device, sector, owned=None, *, kernel=None):
    """The v2 probe. Without `owned`: a v2 snapshot ('gpt' with names, or 'other'). With a proof
    spec (normalize_owned): for owned slots {snapshot, preservationFingerprint, slots: [{number,
    state}]} where state is 'before', 'after' or 'empty' (masked whole and empty in between); for a
    new table {snapshot, state}: 'before' while the table fingerprint is the approved one, 'after'
    once the table is exactly the planned one (layout_digest). Anything else raises."""
    spec=None if owned is None else normalize_owned(owned)
    error=None
    try:table=_gpt_table(read,device,sector,True)
    except ValueError as problem:table=None;error=problem
    if table is None:
        snapshot=_other_snapshot(read,device,sector,{} if kernel is None else kernel,error)
        if spec is None:return snapshot
        if not spec['newTable'] or snapshot['tableFingerprint']!=spec['before']:raise ValueError('Disk changed')
        return {'snapshot':snapshot,'state':'before'}
    snapshot,raws,geometry=table
    if spec is None:return snapshot
    if not spec['newTable']:return _owned_proof(snapshot,raws,geometry,spec)
    if snapshot['tableFingerprint']==spec['before']:return {'snapshot':snapshot,'state':'before'}
    if layout_digest(snapshot)==spec['after']:return {'snapshot':snapshot,'state':'after'}
    raise ValueError('Disk changed')


def verified_disk(read, device, sector, owned=None, *, kernel=None):
    first=read_disk(read,device,sector,owned,kernel=kernel);second=read_disk(read,device,sector,owned,kernel=kernel)
    if first!=second:raise ValueError('Disk changed during probe')
    return second


def normalize_allocation(value, plan, snapshot):
    """Helper-allocated identities of a v2 plan: {"diskGuid": guid for a new table else null,
    "partitions": {"<created number>": guid}}; all distinct and new to the snapshot."""
    created=sorted(str(r['number']) for r in plan['partitions'] if r['operation']=='create')
    if (not isinstance(value,dict) or set(value)!={'diskGuid','partitions'} or not isinstance(value['partitions'],dict)
            or sorted(value['partitions'])!=created or (value['diskGuid'] is None)==plan['newTable']):
        raise ValueError('Invalid allocation')
    ids=[guid(g) for g in value['partitions'].values()]+([guid(value['diskGuid'])] if plan['newTable'] else [])
    used={p['partitionGuid'] for p in snapshot['partitions']}|({snapshot['diskGuid']} if 'diskGuid' in snapshot else set())
    if len(set(ids))!=len(ids) or used & set(ids):raise ValueError('Invalid allocation')
    return {'diskGuid':value['diskGuid'],'partitions':dict(value['partitions'])}


def new_table_layout(plan, allocation):
    """The v2 snapshot (without tableFingerprint) a new-table plan must leave: 128 entries of 128
    bytes at LBA 2 and their backup just past the usable range, the plan's usable range, the
    helper's disk GUID and exactly the planned entries (empty name when the plan sets none)."""
    sector=plan['logicalSectorBytes'];reserved=16384//sector
    rows=[{'number':r['number'],'startSector':r['startSector'],'endSector':r['endSector'],'typeGuid':r['typeGuid'],
           'partitionGuid':allocation['partitions'][str(r['number'])],'attributesHex':r['attributesHex'],'name':r['gptName'] or ''}
          for r in plan['partitions']]
    return {'schemaVersion':2,'partitionTable':'gpt','device':dict(plan['device']),'logicalSectorBytes':sector,
            'firstUsableSector':plan['firstUsableSector'],'lastUsableSector':plan['lastUsableSector'],'entryCount':128,
            'entryBytes':128,'primaryEntriesLba':2,'backupEntriesLba':plan['device']['size']//sector-reserved-1,
            'diskGuid':allocation['diskGuid'],'partitions':sorted(rows,key=lambda r:r['startSector'])}


def request_from_plan_v2(plan):
    """The canonical v2 request a resolved plan was made from: every row carries its operation's
    fields, sizes are whole MiB by construction (TypeError/KeyError/ValueError otherwise)."""
    spm=MIB//plan['logicalSectorBytes'];ops=[]
    if not plan['newTable']:ops=[{'kind':'delete','number':r['number']} for r in plan['removed']]
    for r in plan['partitions']:
        kind=r['operation'];op={'kind':kind};length=r['endSector']-r['startSector']+1
        if kind=='create':
            if r['startSector']%spm or length%spm:raise ValueError('Plan row is not MiB aligned')
            op.update(startMiB=r['startSector']//spm,sizeMiB=length//spm)
        else:op['number']=r['number']
        if kind=='resize':
            if length%spm:raise ValueError('Plan row is not MiB aligned')
            op['sizeMiB']=length//spm
        if kind not in V2_KEYS or kind=='delete':raise ValueError('Unknown plan operation')
        op.update({key:r[key] for key in V2_KEYS[kind]-set(op)})
        if kind in ('create','format') and 'encrypt' in r:op['encrypt']=r['encrypt']
        ops.append(op)
    request={'schemaVersion':2,'mode':'manual','newTable':plan['newTable'],'operations':ops}
    if 'subvolumes' in plan:request['subvolumes']=plan['subvolumes']
    return request


def proof_spec_v2(snapshot, plan, allocation):
    """The proof spec of `plan` with the helper's allocation. The plan must be exactly what
    manual_plan_v2 resolves on this v2 snapshot (its request is rebuilt from the plan); anything
    else, malformed input included, is ValueError('Plan does not belong to this snapshot').
    keep entries are not owned; a format that changes no entry byte is not owned either (its
    mkfs is the executor's)."""
    try:
        s=normalize_snapshot(snapshot)
        if s['schemaVersion']!=2 or manual_plan_v2(s,request_from_plan_v2(plan))!=plan:raise ValueError('Plan is not the resolved one')
        return _proof_spec_v2(s,plan,allocation)
    except (ValueError,TypeError,KeyError,AttributeError,IndexError,RecursionError,OverflowError):
        raise ValueError('Plan does not belong to this snapshot') from None


def _proof_spec_v2(snapshot, plan, allocation):
    """proof_spec_v2 without the resolution check: every row is still compared with the snapshot
    (defence in depth; tested directly)."""
    s=normalize_snapshot(snapshot)
    if (s['schemaVersion']!=2 or not isinstance(plan,dict) or plan.get('schemaVersion')!=2 or plan.get('device')!=s['device']
            or plan.get('tableFingerprint')!=s['tableFingerprint'] or plan.get('logicalSectorBytes')!=s['logicalSectorBytes']
            or type(plan.get('newTable')) is not bool):
        raise ValueError('Plan does not belong to this snapshot')
    allocation=normalize_allocation(allocation,plan,s)
    if plan['newTable']:
        layout=new_table_layout(plan,allocation)
        normalize_snapshot(dict(layout,tableFingerprint='0'*64),s['device'])
        return {'schemaVersion':2,'newTable':True,'before':s['tableFingerprint'],'after':layout_digest(layout)}
    if s['partitionTable']!='gpt':raise ValueError('Plan does not belong to this snapshot')
    by={p['number']:p for p in s['partitions']};removed={}
    for r in plan['removed']:
        if r['number'] in removed or by.get(r['number'])!=r:raise ValueError('Removed entry is not the snapshot\'s')
        removed[r['number']]=r
    slots={}
    for r in plan['partitions']:
        n=r['number']
        if n in slots:raise ValueError('Slot owned twice')
        if r['operation']=='create':
            if n in by and n not in removed:raise ValueError('Created slot is in use')
            after={'number':n,'startSector':r['startSector'],'endSector':r['endSector'],'typeGuid':r['typeGuid'],
                   'partitionGuid':allocation['partitions'][str(n)],'attributesHex':r['attributesHex'],'name':r['gptName'] or ''}
            slots[n]=('entry',by.get(n),after);continue
        p=by.get(n)
        if (p is None or n in removed or p['startSector']!=r['startSector'] or p['partitionGuid']!=r['partitionGuid']
                or r['operation']!='format' and (p['typeGuid'],p['attributesHex'])!=(r['typeGuid'],r['attributesHex'])
                or r['operation']!='resize' and p['endSector']!=r['endSector']):
            raise ValueError('Plan row is not the snapshot\'s')
        if r['operation']=='resize':
            if r['oldEndSector']!=p['endSector']:raise ValueError('Plan row is not the snapshot\'s')
            slots[n]=('end',p,dict(p,endSector=r['endSector']))
        elif r['operation']=='format':
            after=dict(p,typeGuid=r['typeGuid'],attributesHex=r['attributesHex'])
            if r['gptName'] is not None:after['name']=r['gptName']
            if after!=p:slots[n]=('type' if r['gptName'] is None else 'type_name',p,after)
            else:slots[n]=None  # no entry byte changes
        elif r['operation']!='keep':raise ValueError('Unknown plan operation')
    for n,r in removed.items():
        if n not in slots:slots[n]=('entry',r,None)
    digest=lambda row:None if row is None else entry_digest(row)
    return normalize_owned({'schemaVersion':2,'newTable':False,'slots':[
        {'number':n,'mask':slots[n][0],'before':digest(slots[n][1]),'after':digest(slots[n][2])} for n in sorted(slots) if slots[n]]})


def proof_states(result, spec, state):
    """True when a read_disk proof answer has every owned slot (or the new table) in `state`
    ('before' at admission and at the mutation gate, 'after' once the table is written and
    before each mkfs). The caller also compares preservationFingerprint with the approved one."""
    spec=normalize_owned(spec)
    if spec['newTable']:return result.get('state')==state
    slots=result.get('slots')
    return (isinstance(slots,list) and [s['number'] for s in slots]==[s['number'] for s in spec['slots']]
            and all(s['state']==state for s in slots))


# ---- Manual v2 executor program (Task 4) ----
# An approved plan becomes one fixed list of steps (the approval's `steps`, rebuilt and compared at the
# ready gate and by every writer): the deletes (one table write), then each shrink (its file system, then
# its entry), then the table change (format type/attribute/name rewrites and grown entries, one write each),
# then the file-system grows, then the creates (one write), then one mkfs per created or formatted slot. A
# new table is one `table` step and its mkfs steps. Table steps are written by ro_installer_partition.py (a
# sparse-image dry run of the exact sfdisk script, the real write, the proof); the backend runs the file-system
# steps on the node that worker resolved. Every table between two steps is non-overlapping, leaves every
# non-owned entry byte-identical and has each owned slot in a provable state (executor_states_v2).
V2_STEP_KEYS = {'delete': {'kind', 'numbers'}, 'shrink': {'kind', 'number', 'fileSystem', 'targetBytes', 'inspectionFingerprint'},
                'entry': {'kind', 'number'}, 'grow': {'kind', 'number', 'fileSystem', 'oldBytes'}, 'create': {'kind', 'numbers'},
                'table': {'kind'}, 'format': {'kind', 'number', 'fileSystem'}}
V2_TABLE_STEPS = ('delete', 'entry', 'create', 'table')
V2_ATTRIBUTE_NAMES = {0: 'RequiredPartition', 1: 'NoBlockIOProtocol', 2: 'LegacyBIOSBootable'}  # bits 48..63: GUID:<bit>
V2_SFDISK_OPTIONS = ('--no-reread', '--no-tell-kernel', '--wipe', 'never', '--wipe-partitions', 'never')
V2_SFDISK_NAME = r'(?:[A-Za-z0-9_.-]+(?: [A-Za-z0-9_.-]+)*)?'


def executor_steps_v2(snapshot, plan, allocation, shrinks):
    """The executor's program for an approved plan (see above). `shrinks`: {number: {'targetBytes',
    'inspectionFingerprint'}} for exactly the shrinking resize rows, from the admission's facts
    (targetBytes is the new partition size). ValueError when anything does not fit."""
    spec=proof_spec_v2(snapshot,plan,allocation)  # also proves that the plan is the resolved one
    sector=plan['logicalSectorBytes'];rows=plan['partitions']
    resized=sorted((r for r in rows if r['operation']=='resize'),key=lambda r:r['number'])
    shrinking=[r for r in resized if r['endSector']<r['oldEndSector']];growing=[r for r in resized if r['endSector']>r['oldEndSector']]
    if not isinstance(shrinks,dict) or sorted(shrinks)!=[r['number'] for r in shrinking]:raise ValueError('Shrink facts do not match the plan')
    steps=[{'kind':'table'}] if plan['newTable'] else []
    if not plan['newTable']:
        if plan['removed']:steps.append({'kind':'delete','numbers':[r['number'] for r in plan['removed']]})
        for r in shrinking:
            facts=shrinks[r['number']];target=(r['endSector']-r['startSector']+1)*sector
            if (not isinstance(facts,dict) or set(facts)!={'targetBytes','inspectionFingerprint'} or facts['targetBytes']!=target
                    or not _hex64(facts['inspectionFingerprint'])):raise ValueError('Invalid shrink facts')
            steps+=[{'kind':'shrink','number':r['number'],'fileSystem':r['fileSystem'],'targetBytes':target,
                     'inspectionFingerprint':facts['inspectionFingerprint']},{'kind':'entry','number':r['number']}]
        owned={slot['number'] for slot in spec['slots']}
        changed={r['number'] for r in rows if r['operation']=='format' and r['number'] in owned}|{r['number'] for r in growing}
        steps+=[{'kind':'entry','number':n} for n in sorted(changed)]
        steps+=[{'kind':'grow','number':r['number'],'fileSystem':r['fileSystem'],'oldBytes':(r['oldEndSector']-r['startSector']+1)*sector}
                for r in growing]
        created=sorted(r['number'] for r in rows if r['operation']=='create')
        if created:steps.append({'kind':'create','numbers':created})
    steps+=[{'kind':'format','number':r['number'],'fileSystem':r['fileSystem']} for r in rows if r['operation'] in ('create','format')]
    executor_states_v2(snapshot,plan,allocation,steps)
    return steps


def shrinks_of_steps_v2(steps):
    """The `shrinks` argument a program was built with (to rebuild and compare it)."""
    if not isinstance(steps,list):raise ValueError('Invalid executor program')
    return {step['number']:{'targetBytes':step['targetBytes'],'inspectionFingerprint':step['inspectionFingerprint']}
            for step in steps if isinstance(step,dict) and step.get('kind')=='shrink'}


def _planned_entry(snapshot, plan, allocation, number):
    """The v2 row slot `number` holds once its table step is written (proof_spec_v2's 'after' row)."""
    r=next(r for r in plan['partitions'] if r['number']==number)
    if r['operation']=='create':
        return {'number':number,'startSector':r['startSector'],'endSector':r['endSector'],'typeGuid':r['typeGuid'],
                'partitionGuid':allocation['partitions'][str(number)],'attributesHex':r['attributesHex'],'name':r['gptName'] or ''}
    if r['operation'] not in ('resize','format'):raise ValueError('Slot has no planned entry')
    row=dict(next(p for p in snapshot['partitions'] if p['number']==number),endSector=r['endSector'],typeGuid=r['typeGuid'],
             attributesHex=r['attributesHex'])
    if r['operation']=='format' and r['gptName'] is not None:row['name']=r['gptName']
    return row


def executor_tables_v2(snapshot, plan, allocation, steps):
    """The GPT entries ({number: v2 row}) before the first step and after each step: what every table
    step must leave. Raises when a step does not fit the table it is applied to or leaves overlaps."""
    s=normalize_snapshot(snapshot);allocation=normalize_allocation(allocation,plan,s)
    if not isinstance(steps,list) or len(steps)>4*V2_MAX_PARTITIONS:raise ValueError('Invalid executor program')
    table={p['number']:dict(p) for p in s['partitions']};tables=[table]
    for step in steps:
        if not isinstance(step,dict) or step.get('kind') not in V2_STEP_KEYS or set(step)!=V2_STEP_KEYS[step['kind']]:
            raise ValueError('Invalid executor step')
        kind=step['kind'];table=dict(table)
        if kind=='delete':
            if not step['numbers'] or any(table.pop(n,None) is None for n in step['numbers']):raise ValueError('Deleted slot is empty')
        elif kind=='entry':
            if step['number'] not in table:raise ValueError('Rewritten slot is empty')
            table[step['number']]=_planned_entry(s,plan,allocation,step['number'])
        elif kind=='create':
            if not step['numbers'] or any(n in table for n in step['numbers']):raise ValueError('Created slot is in use')
            table.update({n:_planned_entry(s,plan,allocation,n) for n in step['numbers']})
        elif kind=='table':
            if not plan['newTable']:raise ValueError('Table step on an existing table')
            table={r['number']:r for r in new_table_layout(plan,allocation)['partitions']}
        extents=sorted((r['startSector'],r['endSector']) for r in table.values())
        if any(b[0]<=a[1] for a,b in zip(extents,extents[1:])):raise ValueError('Intermediate table overlaps')
        tables.append(table)
    return tables


def executor_states_v2(snapshot, plan, allocation, steps):
    """The proof state the disk is in before each step and after the last one: for owned slots
    {number: 'before'|'after'|'empty'}, for a new table 'before'|'after'. Every intermediate table must
    keep every non-owned entry of the snapshot, put each owned slot in a state the proof can name, and
    the last one must be all 'after'; otherwise ValueError."""
    spec=proof_spec_v2(snapshot,plan,allocation);s=normalize_snapshot(snapshot)
    tables=executor_tables_v2(s,plan,allocation,steps);states=[]
    if spec['newTable']:
        if [k for k,step in enumerate(steps) if step['kind'] in V2_TABLE_STEPS]!=[0] or steps[0]['kind']!='table':
            raise ValueError('A new table is written by one first table step')
        states=['before']+['after']*len(steps)
    else:
        if any(step['kind']=='table' for step in steps):raise ValueError('Table step on an existing table')
        owned={slot['number'] for slot in spec['slots']}
        kept={n:row for n,row in tables[0].items() if n not in owned}
        for table in tables:
            if {n:row for n,row in table.items() if n not in owned}!=kept:raise ValueError('A step touches an entry it does not own')
            state={}
            for slot in spec['slots']:
                row=table.get(slot['number']);now=None if row is None else entry_digest(row)
                state[slot['number']]=('after' if now==slot['after'] else 'before' if now==slot['before']
                                       else 'empty' if now is None and slot['mask']=='entry' else None)
                if state[slot['number']] is None:raise ValueError('Unprovable intermediate table')
            states.append(state)
    if states[-1]!='after' and (not isinstance(states[-1],dict) or set(states[-1].values())-{'after'}):
        raise ValueError('The program does not finish the plan')
    return states


def _sfdisk_attrs(value):
    attrs=int(value,16);names=[]
    for bit in range(64):
        if attrs>>bit&1:
            if bit in V2_ATTRIBUTE_NAMES:names.append(V2_ATTRIBUTE_NAMES[bit])
            elif bit>=48:names.append(f'GUID:{bit}')
            else:raise ValueError('Attribute bit sfdisk cannot write')
    return ' '.join(names)


def _sfdisk_name(value):
    if not isinstance(value,str) or not re.fullmatch(V2_SFDISK_NAME,value) or len(value)>V2_NAME_UNITS:
        raise ValueError('GPT name sfdisk cannot write exactly')
    return value


def _sfdisk_entry(row):
    return (f"start={row['startSector']}, size={row['endSector']-row['startSector']+1}, type={guid(row['typeGuid'])}, "
            f"uuid={guid(row['partitionGuid'])}, name=\"{_sfdisk_name(row['name'])}\", attrs=\"{_sfdisk_attrs(row['attributesHex'])}\"")


def sfdisk_step_v2(snapshot, plan, allocation, steps, k, target):
    """(argv, stdin) of table step k on `target` (the disk or its dry-run image): the same argv on both
    but the target. Fields a step does not set stay as they are (sfdisk -N keeps unspecified values)."""
    tables=executor_tables_v2(snapshot,plan,allocation,steps);step=steps[k];after=tables[k+1]
    sector=plan['logicalSectorBytes'];argv=['sfdisk','--sector-size',str(sector),*V2_SFDISK_OPTIONS]
    if step['kind']=='delete':return argv+['--delete',target,*map(str,step['numbers'])],None
    if step['kind']=='entry':
        n=step['number'];row=after[n];r=next(r for r in plan['partitions'] if r['number']==n)
        fields=[f"start={row['startSector']}",f"size={row['endSector']-row['startSector']+1}"]
        if r['operation']=='format':
            fields+=[f"type={row['typeGuid']}",f"attrs=\"{_sfdisk_attrs(row['attributesHex'])}\""]
            if r['gptName'] is not None:fields.append(f"name=\"{_sfdisk_name(row['name'])}\"")
        return argv+['-N',str(n),target],', '.join(fields)+'\n'
    if step['kind']=='create':
        return argv+['--append',target],''.join(f"{n} : {_sfdisk_entry(after[n])}\n" for n in step['numbers'])
    if step['kind']=='table':
        layout=new_table_layout(plan,allocation)
        head=['label: gpt',f"label-id: {guid(layout['diskGuid'])}",f"first-lba: {layout['firstUsableSector']}",
              f"last-lba: {layout['lastUsableSector']}",f"table-length: {layout['entryCount']}",f'sector-size: {sector}','unit: sectors','']
        return argv+[target],'\n'.join(head)+''.join(f"{n} : {_sfdisk_entry(after[n])}\n" for n in sorted(after))
    raise ValueError('Not a table step')


def fd_geometry(fd, expected):
    info=os.fstat(fd)
    if not stat.S_ISBLK(info.st_mode) or f'{os.major(info.st_rdev)}:{os.minor(info.st_rdev)}'!=expected['majorMinor']:
        raise ValueError('Opened device identity mismatch')
    size=struct.unpack('=Q',fcntl.ioctl(fd,0x80081272,bytes(8)))[0]  # BLKGETSIZE64
    sector=struct.unpack('=I',fcntl.ioctl(fd,0x1268,bytes(4)))[0]  # BLKSSZGET
    sequence=struct.unpack('=Q',fcntl.ioctl(fd,0x80081280,bytes(8)))[0]  # BLKGETDISKSEQ
    if size!=expected['size'] or sequence!=expected['diskSequence'] or sector not in (512,4096):raise ValueError('Opened device changed')
    return sector


def kernel_layout(device):
    """The kernel's partitions of `device`: {number: (start bytes, size bytes)} from sysfs."""
    directory=Path('/sys/dev/block',device['majorMinor']).resolve(strict=True)
    if not str(directory).startswith('/sys/devices/') or (directory/'dev').read_text().strip()!=device['majorMinor']:
        raise ValueError('Kernel device changed')
    actual={}
    for child in directory.iterdir():
        if child.is_symlink() or not child.is_dir():continue  # sysfs disk dirs also hold files (uevent, size) and links (bdi, device)
        try:number=int((child/'partition').read_text())
        except FileNotFoundError:continue
        start=int((child/'start').read_text());size=int((child/'size').read_text())
        if number in actual or size<=0 or start<0:raise ValueError('Ambiguous kernel partition')
        actual[number]=(start*512,size*512)
    return actual


def verify_kernel_layout(snapshot, actual=None):
    actual=kernel_layout(snapshot['device']) if actual is None else actual
    sector=snapshot['logicalSectorBytes']
    expected={p['number']:(p['startSector']*sector,(p['endSector']-p['startSector']+1)*sector) for p in snapshot['partitions']}
    if actual!=expected:raise ValueError('Kernel and GPT partitions disagree')


def probe_device(path, expected, preserve_slots=None, *, shrunk=None):
    expected=identity(expected)
    if path!=expected['path']:raise ValueError('Device path mismatch')
    fd=os.open(path,os.O_RDONLY|os.O_CLOEXEC|os.O_NOFOLLOW|os.O_NONBLOCK|os.O_EXCL)
    try:
        sector=fd_geometry(fd,expected)
        read=lambda offset,length:os.pread(fd,length,offset)
        snapshot=verified_snapshot(read,expected,sector,preserve_slots,shrunk=shrunk)
        verify_kernel_layout(snapshot if preserve_slots is None else snapshot['snapshot'])
        if fd_geometry(fd,expected)!=sector:raise ValueError('Sector geometry changed')
        return snapshot
    finally:os.close(fd)


def probe_device_v2(path, expected, owned=None):
    """read_disk on the exclusively opened device, read twice. A GPT must match the kernel's
    partitions; for an 'other' disk the kernel's partitions are part of its fingerprint."""
    expected=identity(expected)
    if path!=expected['path']:raise ValueError('Device path mismatch')
    fd=os.open(path,os.O_RDONLY|os.O_CLOEXEC|os.O_NOFOLLOW|os.O_NONBLOCK|os.O_EXCL)
    try:
        sector=fd_geometry(fd,expected);kernel=kernel_layout(expected)
        read=lambda offset,length:os.pread(fd,length,offset)
        result=verified_disk(read,expected,sector,owned,kernel=kernel)
        snapshot=result if owned is None else result['snapshot']
        if kernel_layout(expected)!=kernel:raise ValueError('Kernel partitions changed')
        if snapshot['partitionTable']=='gpt':verify_kernel_layout(snapshot,kernel)
        if fd_geometry(fd,expected)!=sector:raise ValueError('Sector geometry changed')
        return result
    finally:os.close(fd)


def main():
    try:
        if os.geteuid()!=0:return 2
        if len(sys.argv) in (4,6) and sys.argv[1]=='--probe-v2':
            owned=None
            if len(sys.argv)==6:
                if sys.argv[4]!='--owned' or len(sys.argv[5].encode())>V2_MAX_OWNED_JSON:return 2
                owned=normalize_owned(json.loads(sys.argv[5]))
            raw=json.dumps(probe_device_v2(sys.argv[2],json.loads(sys.argv[3]),owned),separators=(',',':'))
            if len(raw.encode())>(V2_MAX_SNAPSHOT_JSON if owned is None else V2_MAX_PROOF_JSON):return 2
            sys.stdout.write(raw+'\n');return 0
        if len(sys.argv) not in (4,6) or sys.argv[1]!='--probe':return 2
        slots=None
        if len(sys.argv)==6:
            if sys.argv[4]=='--preserve-slots':
                slots=json.loads(sys.argv[5])
                if not isinstance(slots,list) or len(slots)!=len(ROLES) or any(type(n) is not int or not 1<=n<=4096 for n in slots):return 2
            else:return 2
        snapshot=probe_device(sys.argv[2],json.loads(sys.argv[3]),slots)
        raw=json.dumps(snapshot,separators=(',',':'))
        if len(raw.encode())>(MAX_JSON if slots is None else 8191):return 2
        sys.stdout.write(raw+'\n');return 0
    except Exception:
        return 2  # No raw disk metadata, filenames or exception text on stderr.


if __name__=='__main__':
    sys.dont_write_bytecode=True
    sys.exit(main())
