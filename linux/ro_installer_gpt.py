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


def normalize_snapshot(value, expected=None):
    if not isinstance(value,dict) or set(value) != SNAPSHOT_KEYS or type(value['schemaVersion']) is not int or value['schemaVersion'] != 1:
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
    rows=value['partitions']
    if not isinstance(rows,list) or len(rows)>min(count,MAX_PARTITIONS):raise ValueError('GPT inventory exceeds probe limit')
    numbers=set();guids={disk_guid};parts=[]
    for row in rows:
        if not isinstance(row,dict) or set(row) != {'number','startSector','endSector','typeGuid','partitionGuid','attributesHex'}:raise ValueError('Invalid GPT entry')
        number=integer(row['number'],1,count);start=integer(row['startSector'],first,last);integer(row['endSector'],start,last)
        part_guid=guid(row['partitionGuid']);guid(row['typeGuid'])
        if number in numbers or part_guid in guids:raise ValueError('Duplicate GPT identity')
        if not isinstance(row['attributesHex'],str) or not re.fullmatch('[0-9a-f]{16}',row['attributesHex']):raise ValueError('Invalid GPT attributes')
        numbers.add(number);guids.add(part_guid);parts.append(dict(row))
    parts.sort(key=lambda p:p['startSector'])
    if any(b['startSector']<=a['endSector'] for a,b in zip(parts,parts[1:])):raise ValueError('Overlapping GPT entries')
    result=dict(value,device=device,partitions=parts)
    if len(json.dumps(result,separators=(',',':')).encode())>MAX_JSON:raise ValueError('GPT snapshot exceeds output limit')
    return result


def read_snapshot(read, device, sector, preserve_slots=None, *, shrunk=None):
    """`preserve_slots` entries are masked whole; the `shrunk` one of them
    (shrink mode) only in its endSector, so its start, type, GUID,
    attributes and name stay in the proof."""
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
    parts=[]
    for n in range(count):
        row=p_array[n*entry:(n+1)*entry]
        if not any(row[:16]):continue
        if any(row[128:]):raise ValueError('Unknown GPT entry extension')
        start,end,attrs=struct.unpack_from('<QQQ',row,32)
        parts.append({'number':n+1,'startSector':start,'endSector':end,'typeGuid':str(uuid.UUID(bytes_le=row[:16])),
                      'partitionGuid':str(uuid.UUID(bytes_le=row[16:32])),'attributesHex':f'{attrs:016x}'})
        if len(parts)>MAX_PARTITIONS:raise ValueError('Too many occupied GPT entries')
    digest=hashlib.sha256(b'ro-gpt-snapshot-v1\0'+struct.pack('<QQQQ',device['size'],sector,p_lba,b_lba))
    for raw in (mbr,ph,p_array,b_array,bh):digest.update(struct.pack('<Q',len(raw)));digest.update(raw)
    snapshot=normalize_snapshot({'schemaVersion':1,'device':device,'logicalSectorBytes':sector,'firstUsableSector':first,
        'lastUsableSector':last,'entryCount':count,'entryBytes':entry,'primaryEntriesLba':p_lba,'backupEntriesLba':b_lba,
        'diskGuid':str(uuid.UUID(bytes_le=primary[9])),'tableFingerprint':digest.hexdigest(),'partitions':parts},device)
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


def manual_intent_choices(value, expected):
    if (not isinstance(value,dict) or set(value)!={'schemaVersion','layoutVersion','mode','device','tableFingerprint','fileSystem','diskSwap','subvolumes',*ROLES}
            or type(value['schemaVersion']) is not int or value['schemaVersion']!=1
            or type(value['layoutVersion']) is not int or value['layoutVersion']!=LAYOUT_VERSION
            or value['mode']!='manual' or value['fileSystem']!='btrfs' or value['diskSwap'] is not False
            or identity(value['device'])!=identity(expected)
            or not isinstance(value['tableFingerprint'],str) or not re.fullmatch('[0-9a-f]{64}',value['tableFingerprint'])
            or value['subvolumes']!={'root':'/','home':'/home','var_log':'/var/log','var_cache':'/var/cache','var_tmp':'/var/tmp'}):
        raise ValueError('Invalid manual intent')
    choices={}
    for role in ROLES:
        row=value[role]
        fields={'source','number','startSector','endSector','typeGuid','fileSystem','mountPoint','formatOnInstall'}
        if not isinstance(row,dict):raise ValueError('Invalid manual binding')
        if row.get('source')=='existing':fields|={'partitionGuid','attributesHex'}
        if set(row)!=fields or type(row['formatOnInstall']) is not bool:raise ValueError('Invalid manual binding')
        integer(row['number'],1,4096);start=integer(row['startSector'],0,MAX_BYTES);integer(row['endSector'],start,MAX_BYTES)
        if (row['typeGuid']!=ROLE_TYPES[role] or row['fileSystem']!=ROLE_FILESYSTEMS[role] or row['mountPoint']!=ROLE_MOUNTS[role]
                or (role!='esp' or row['source']=='create') and row['formatOnInstall'] is not True):
            raise ValueError('Unsupported manual binding')
        if row['source']=='existing':
            guid(row['partitionGuid'])
            if row['attributesHex']!='0000000000000000':raise ValueError('Unsupported attributes')
            choices[role]=manual_choice({'source':'existing','number':row['number'],'formatOnInstall':row['formatOnInstall']})
        else:
            choices[role]=manual_choice({'source':row['source'],'startSector':row['startSector'],'endSector':row['endSector']})
    return choices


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
V2_RESERVED_PATHS = ('/proc', '/sys', '/dev', '/run', '/usr', '/etc', '/bin', '/sbin', '/lib', '/lib64', '/boot')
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
    if set(op) != V2_KEYS[kind]:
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
    return out


def manual_request_v2(value):
    """Canonical form of a v2 manual request (without its snapshot), or ManualPlanError."""
    if (not isinstance(value, dict) or set(value) != {'schemaVersion', 'mode', 'newTable', 'operations'}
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
    return {'schemaVersion': 2, 'mode': 'manual', 'newTable': value['newTable'], 'operations': ops}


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
    untouched = [] if req['newTable'] else [p for p in s['partitions'] if p['number'] not in touched]
    final = sorted([(r['startSector'], r['endSector']) for r in rows + created]
                   + [(p['startSector'], p['endSector']) for p in untouched])
    if any(b[0] <= a[1] for a, b in zip(final, final[1:])):
        raise ManualPlanError('overlap')
    if len(final) > MAX_PARTITIONS:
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
    if next(r['fileSystem'] for r in rows + created if r['mountPoint'] == '/') == 'xfs' and '/boot' not in mounts:
        raise ManualPlanError('boot_required')
    return {'schemaVersion': 2, 'mode': 'manual', 'device': dict(s['device']), 'tableFingerprint': s['tableFingerprint'],
            'logicalSectorBytes': sector, 'newTable': req['newTable'], 'firstUsableSector': first, 'lastUsableSector': last,
            'partitions': sorted(rows + created, key=lambda r: r['startSector']), 'removed': removed}


def fd_geometry(fd, expected):
    info=os.fstat(fd)
    if not stat.S_ISBLK(info.st_mode) or f'{os.major(info.st_rdev)}:{os.minor(info.st_rdev)}'!=expected['majorMinor']:
        raise ValueError('Opened device identity mismatch')
    size=struct.unpack('=Q',fcntl.ioctl(fd,0x80081272,bytes(8)))[0]  # BLKGETSIZE64
    sector=struct.unpack('=I',fcntl.ioctl(fd,0x1268,bytes(4)))[0]  # BLKSSZGET
    sequence=struct.unpack('=Q',fcntl.ioctl(fd,0x80081280,bytes(8)))[0]  # BLKGETDISKSEQ
    if size!=expected['size'] or sequence!=expected['diskSequence'] or sector not in (512,4096):raise ValueError('Opened device changed')
    return sector


def verify_kernel_layout(snapshot):
    directory=Path('/sys/dev/block',snapshot['device']['majorMinor']).resolve(strict=True)
    if not str(directory).startswith('/sys/devices/') or (directory/'dev').read_text().strip()!=snapshot['device']['majorMinor']:
        raise ValueError('Kernel device changed')
    actual={}
    for child in directory.iterdir():
        if child.is_symlink() or not child.is_dir():continue  # sysfs disk dirs also hold files (uevent, size) and links (bdi, device)
        try:number=int((child/'partition').read_text())
        except FileNotFoundError:continue
        start=int((child/'start').read_text());size=int((child/'size').read_text())
        if number in actual or size<=0 or start<0:raise ValueError('Ambiguous kernel partition')
        actual[number]=(start*512,size*512)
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


def main():
    try:
        if os.geteuid()!=0 or len(sys.argv) not in (4,6) or sys.argv[1]!='--probe':return 2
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
