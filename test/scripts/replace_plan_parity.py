"""Pure JSON oracle for the Dart replace-plan parser: plans the helper's own builder
produces for a set of tables. No device probes."""
import copy
import importlib.util
import json
from pathlib import Path

root = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location('parity_gpt', root / 'linux/ro_installer_gpt.py')
gpt = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gpt)
base = json.loads((root / 'test/fixtures/gpt_disk_snapshot_v1.json').read_text())


def sector_size(snapshot, sector):
    s = copy.deepcopy(snapshot)
    for part in s['partitions']:
        part['startSector'] = part['startSector'] * 512 // sector
        part['endSector'] = (part['endSector'] + 1) * 512 // sector - 1
    total = s['device']['size'] // sector
    reserved = (min(max(s['entryCount'] * s['entryBytes'], 16384), 4194304) + sector - 1) // sector
    s['logicalSectorBytes'] = sector
    s['firstUsableSector'] = 1048576 // sector
    s['lastUsableSector'] = total - reserved - 2
    s['backupEntriesLba'] = total - reserved - 1
    return s


def part(s, number):
    return next(p for p in s['partitions'] if p['number'] == number)


def variants():
    for sector in (512, 4096):
        s = sector_size(base, sector)
        yield sector, 'reuse', copy.deepcopy(s), 2
        no_esp = copy.deepcopy(s)
        no_esp['partitions'] = [p for p in no_esp['partitions'] if p['number'] != 1]
        yield sector, 'no_esp', no_esp, 2
        moved = copy.deepcopy(s)
        part(moved, 2)['number'] = 5
        yield sector, 'slot_5', moved, 5
        yield sector, 'too_small', copy.deepcopy(s), 7
        yield sector, 'esp_target', copy.deepcopy(s), 1
        second = copy.deepcopy(s)
        part(second, 7)['typeGuid'] = gpt.ESP_TYPE
        yield sector, 'two_esps', second, 2
        msr = copy.deepcopy(s)
        part(msr, 2)['typeGuid'] = gpt.MSR_TYPE
        yield sector, 'msr', msr, 2
        bit0 = copy.deepcopy(s)
        part(bit0, 2)['attributesHex'] = '0100000000000000'
        yield sector, 'attribute_bit_0_is_not_the_low_bit', bit0, 2
        flagged = copy.deepcopy(s)
        part(flagged, 2)['attributesHex'] = '0000000000000001'
        yield sector, 'attribute_bit_0', flagged, 2


results = []
for sector, name, snapshot, number in variants():
    esps = [p for p in snapshot['partitions'] if p['typeGuid'] == gpt.ESP_TYPE]
    try:
        plan = gpt.replace_plan(snapshot, number, {'number': esps[0]['number']} if esps else None, True)
        plan['replacedContent'] = {'fileSystem': 'ntfs', 'fsUuid': '1a2b3c4d5e6f7a8b'}
        plan['leftovers'] = [{'directory': 'ubuntu', 'kind': 'linux', 'action': 'delete'}]
        plan['leftoverBytes'] = 26214400
    except (ValueError, KeyError, TypeError):
        plan = None
    results.append({'name': f'{name}@{sector}', 'snapshot': snapshot, 'plan': plan})
print(json.dumps(results, separators=(',', ':')))
