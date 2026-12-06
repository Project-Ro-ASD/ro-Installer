import 'dart:convert';
import 'dart:io';
import 'package:test/test.dart';
import 'package:ro_installer/models/approved_manual_plan.dart';
import 'package:ro_installer/models/gpt_disk_snapshot.dart';
import 'package:ro_installer/models/installer_handoff.dart';
import 'package:ro_installer/models/manual_installation_plan.dart';
import 'package:ro_installer/models/replace_candidate.dart';
import 'package:ro_installer/models/replace_installation_plan.dart';

const msr = 'e3c9e316-0b5c-4db8-817d-f92df00215ae';
const recovery = 'de94bba4-06d1-4d40-a16a-bfd50179d6ac';

/// {snapshot, plan} made by the helper's own gpt.replace_plan for partition 2.
Map<String, dynamic> fixture() =>
    jsonDecode(File('test/fixtures/replace_plan_v1.json').readAsStringSync())
        as Map<String, dynamic>;
Map<String, dynamic> copy(Object? v) =>
    jsonDecode(jsonEncode(v)) as Map<String, dynamic>;
GptDiskSnapshot snapshotOf(Map<String, dynamic> v) =>
    GptDiskSnapshot.fromJson(v['snapshot']);
ReplaceInstallationPlan parse([Map<String, dynamic>? v]) {
  final f = v ?? fixture();
  return ReplaceInstallationPlan.fromHelper(f['plan'], snapshotOf(f));
}

Map<String, dynamic> partition(Map<String, dynamic> v, int number) =>
    (v['snapshot']['partitions'] as List)
        .cast<Map<String, dynamic>>()
        .firstWhere((p) => p['number'] == number);

Map<String, dynamic> row({
  int number = 2,
  Object? reason,
  bool? replaceable,
  String fileSystem = 'ntfs',
}) => {
  'number': number,
  'sizeBytes': 1048576,
  'typeGuid': 'ebd0a0a2-b9e5-4433-87c0-68b6b72699c7',
  'label': 'Windows é',
  'fileSystem': fileSystem,
  'fsUuid': '1a2b3c4d5e6f7a8b',
  'usedBytes': 4096,
  'system': {'kind': 'windows', 'name': 'Windows 11'},
  'replaceable': replaceable ?? reason == null,
  'reason': reason,
  'linkedBoot': null,
};

void main() {
  group('ReplaceCandidate', () {
    test('a clean row is selectable and typed', () {
      final c = ReplaceCandidate.fromJson(row());
      expect(c.selectable, isTrue);
      expect(c.replaceable, isTrue);
      expect(c.reason, isNull);
      expect(c.number, 2);
      expect(c.fileSystem, 'ntfs');
      expect(c.fsUuid, '1a2b3c4d5e6f7a8b');
      expect(c.label, 'Windows é');
      expect(c.system!.kind, 'windows');
      expect(c.usedBytes, 4096);
    });
    test('every reason of the helper is understood and blocks selection', () {
      const wire = [
        'esp',
        'msr',
        'recovery',
        'required',
        'busy',
        'live',
        'encrypted',
        'lvm',
        'raid',
        'multi_device',
        'unreadable',
        'hibernated',
        'too_small',
        'swap_active',
        'no_slot',
      ];
      expect(ReplaceReason.values.map((r) => r.wire), wire);
      for (final reason in wire) {
        final c = ReplaceCandidate.fromJson(row(reason: reason));
        expect(c.selectable, isFalse, reason: reason);
        expect(c.reason!.wire, reason);
      }
    });
    test('an unknown reason, a contradicting verdict or extra keys fail', () {
      for (final bad in <Map<String, dynamic>>[
        row(reason: 'bitlocker'),
        row(reason: 'Busy'),
        row(reason: 'busy', replaceable: true),
        row(reason: null, replaceable: false),
        {...row(), 'extra': 1},
        (row()..remove('linkedBoot')),
        row(fileSystem: 'crypto_LUKS'),
        {...row(), 'fsUuid': '1A2B3C4D5E6F7A8B'},
        {...row(), 'fsUuid': 'not-a-uuid'},
        {...row(), 'number': 0},
        {...row(), 'sizeBytes': '1'},
        {...row(), 'usedBytes': -1},
        {
          ...row(),
          'system': {'kind': 'mac', 'name': 'x'},
        },
        {
          ...row(),
          'system': {'kind': 'linux'},
        },
        {...row(), 'label': 'a' * 25},
        {...row(), 'label': 'tab\t'},
        {...row(), 'typeGuid': 'EBD0A0A2-B9E5-4433-87C0-68B6B72699C7'},
      ]) {
        expect(
          () => ReplaceCandidate.fromJson(bad),
          throwsFormatException,
          reason: '$bad',
        );
      }
      expect(() => ReplaceCandidate.fromJson([row()]), throwsFormatException);
      // A refused row may carry any file system text (the reason says why).
      expect(
        ReplaceCandidate.fromJson(
          row(reason: 'encrypted', fileSystem: 'crypto_LUKS'),
        ).selectable,
        isFalse,
      );
    });
  });

  group('ReplaceInstallationPlan.fromHelper', () {
    test('parses the helper plan and keeps every field', () {
      final plan = parse();
      expect(plan.replacedNumber, 2);
      expect(plan.manual.root.number, 2);
      expect(plan.manual.boot.number, 3);
      expect(plan.manual.esp.number, 1);
      expect(plan.manual.esp.formatOnInstall, isFalse);
      expect(plan.manual.root.formatOnInstall, isTrue);
      expect(plan.content.fileSystem, 'ntfs');
      expect(plan.content.fsUuid, '1a2b3c4d5e6f7a8b');
      expect(plan.leftovers.single.directory, 'ubuntu');
      expect(plan.leftovers.single.kind, ReplaceLeftoverKind.linux);
      expect(plan.leftovers.single.action, ReplaceLeftoverAction.delete);
      expect(plan.leftoverBytes, 26214400);
      expect(plan.json, fixture()['plan']);
      // The reused ESP is selected (in use); N is replaced, never untouched.
      expect(plan.manual.untouchedPartitions.map((p) => p.number), [7]);
    });
    test('every leftover action and kind is accepted, null uuid too', () {
      for (final action in ['delete', 'hide', 'keep']) {
        for (final kind in ['windows', 'linux']) {
          final v = fixture();
          v['plan']['leftovers'] = [
            {'directory': 'Boot-1.x', 'kind': kind, 'action': action},
          ];
          v['plan']['replacedContent']['fsUuid'] = null;
          v['plan']['leftoverBytes'] = action == 'delete' ? 4096 : 0;
          expect(parse(v).leftovers.single.action.name, action);
        }
      }
      final none = fixture();
      none['plan']['leftovers'] = [];
      none['plan']['leftoverBytes'] = 0;
      expect(parse(none).leftovers, isEmpty);
      expect(parse(none).leftoverBytes, 0);
    });
    test('rejects any change of keys, layout, identity or content', () {
      final mutations = <String, void Function(Map<String, dynamic>)>{
        'extra key': (p) => p['extra'] = 1,
        'missing leftovers': (p) => p.remove('leftovers'),
        'missing content': (p) => p.remove('replacedContent'),
        'missing credit': (p) => p.remove('leftoverBytes'),
        'negative credit': (p) => p['leftoverBytes'] = -1,
        'credit not int': (p) => p['leftoverBytes'] = 1.5,
        'credit text': (p) => p['leftoverBytes'] = '1',
        'credit too big': (p) => p['leftoverBytes'] = 9007199254740992,
        'credit without a deleted folder': (p) =>
            p['leftovers'][0]['action'] = 'hide',
        'missing replaced': (p) => p.remove('replaced'),
        'manual mode': (p) => p['mode'] = 'manual',
        'layout version 1': (p) => p['layoutVersion'] = 1,
        'schema version': (p) => p['schemaVersion'] = 2,
        'swap': (p) => p['diskSwap'] = true,
        'file system': (p) => p['fileSystem'] = 'ext4',
        'subvolumes': (p) => p['subvolumes'] = {'root': '/'},
        'device': (p) => p['device']['diskSequence'] = 12,
        'fingerprint': (p) => p['tableFingerprint'] = 'b' * 64,
        'replaced guid': (p) => p['replaced']['partitionGuid'] =
            '55555555-5555-5555-5555-555555555555',
        'replaced end': (p) => p['replaced']['endSector'] -= 1,
        'replaced type': (p) => p['replaced']['typeGuid'] = recovery,
        'replaced number': (p) => p['replaced']['number'] = 7,
        'boot one sector later': (p) {
          p['boot']['startSector'] += 1;
        },
        'boot too small': (p) => p['boot']['endSector'] -= 2048,
        'root short of the end': (p) => p['root']['endSector'] -= 2048,
        'root not N': (p) => p['root']['number'] = 4,
        'boot is N': (p) => p['boot']['number'] = 2,
        'boot slot 4': (p) => p['boot']['number'] = 4,
        'boot reformat off': (p) => p['boot']['formatOnInstall'] = false,
        'root type': (p) => p['root']['typeGuid'] = recovery,
        'esp reformatted': (p) => p['esp']['formatOnInstall'] = true,
        'esp guid': (p) =>
            p['esp']['partitionGuid'] = '55555555-5555-5555-5555-555555555555',
        'esp attributes': (p) => p['esp']['attributesHex'] = '0000000000000000',
        'esp is a new one': (p) {
          p['esp'] = {
            'source': 'create',
            'number': 1,
            'startSector': 1050624,
            'endSector': 2099199,
            'typeGuid': ManualInstallationPlan.espTypeGuid,
            'fileSystem': 'fat32',
            'mountPoint': '/boot/efi',
            'formatOnInstall': true,
          };
        },
        'fs not allowed': (p) =>
            p['replacedContent']['fileSystem'] = 'crypto_LUKS',
        'fs missing': (p) => p['replacedContent'].remove('fileSystem'),
        'content extra': (p) => p['replacedContent']['label'] = 'x',
        'uuid upper case': (p) =>
            p['replacedContent']['fsUuid'] = '1A2B3C4D5E6F7A8B',
        'uuid shape': (p) => p['replacedContent']['fsUuid'] = 'xyz',
        'uuid type': (p) => p['replacedContent']['fsUuid'] = 5,
        'leftovers not a list': (p) => p['leftovers'] = {},
        'unknown action': (p) => p['leftovers'][0]['action'] = 'wipe',
        'unknown kind': (p) => p['leftovers'][0]['kind'] = 'mac',
        'dot dot': (p) => p['leftovers'][0]['directory'] = '..',
        'dot': (p) => p['leftovers'][0]['directory'] = '.',
        'slash': (p) => p['leftovers'][0]['directory'] = 'a/b',
        'long name': (p) => p['leftovers'][0]['directory'] = 'a' * 33,
        'empty name': (p) => p['leftovers'][0]['directory'] = '',
        'leftover extra key': (p) => p['leftovers'][0]['bytes'] = 1,
        'leftover missing key': (p) => p['leftovers'][0].remove('kind'),
        'duplicates': (p) => p['leftovers'] = [
          p['leftovers'][0],
          <String, dynamic>{...p['leftovers'][0]},
        ],
        'unsorted': (p) => p['leftovers'] = [
          {'directory': 'b', 'kind': 'linux', 'action': 'keep'},
          {'directory': 'a', 'kind': 'linux', 'action': 'keep'},
        ],
        '17 leftovers': (p) => p['leftovers'] = [
          for (var i = 0; i < 17; i++)
            {
              'directory': 'd${i.toString().padLeft(2, '0')}',
              'kind': 'linux',
              'action': 'keep',
            },
        ],
      };
      for (final entry in mutations.entries) {
        final v = fixture();
        entry.value(v['plan']);
        expect(() => parse(v), throwsFormatException, reason: entry.key);
      }
      expect(
        () => ReplaceInstallationPlan.fromHelper('x', snapshotOf(fixture())),
        throwsFormatException,
      );
      expect(
        () => ReplaceInstallationPlan.fromHelper(null, snapshotOf(fixture())),
        throwsFormatException,
      );
    });
    test('rejects a table that cannot be replaced in', () {
      final cases = <String, void Function(Map<String, dynamic>)>{
        'N is an MSR': (v) => partition(v, 2)['typeGuid'] = msr,
        'N is a recovery partition': (v) =>
            partition(v, 2)['typeGuid'] = recovery,
        'N is an ESP': (v) =>
            partition(v, 2)['typeGuid'] = ManualInstallationPlan.espTypeGuid,
        'N is platform required': (v) =>
            partition(v, 2)['attributesHex'] = '0000000000000001',
        'a second ESP': (v) =>
            partition(v, 7)['typeGuid'] = ManualInstallationPlan.espTypeGuid,
        'the ESP is gone': (v) => (v['snapshot']['partitions'] as List)
            .removeWhere((p) => p['number'] == 1),
        'N is gone': (v) => (v['snapshot']['partitions'] as List).removeWhere(
          (p) => p['number'] == 2,
        ),
        'N moved': (v) => partition(v, 2)['endSector'] -= 1,
        'N recreated': (v) => partition(v, 2)['partitionGuid'] =
            '55555555-5555-5555-5555-555555555555',
      };
      for (final entry in cases.entries) {
        final v = fixture();
        entry.value(v);
        expect(() => parse(v), throwsFormatException, reason: entry.key);
      }
    });
    test('a bit above bit 0 does not make N unreplaceable', () {
      final v = fixture();
      partition(v, 2)['attributesHex'] = '0100000000000000';
      expect(parse(v).replacedNumber, 2);
    });
    test('a replace plan has no manual wire form', () {
      expect(() => parse().manual.json, throwsStateError);
      expect(parse().manual.intentJson['mode'], 'replace');
    });
    test('Python builds, Dart parses: same plans for every table', () async {
      final result = await Process.run('python3', [
        '-I',
        '-B',
        'test/scripts/replace_plan_parity.py',
      ]);
      expect(result.exitCode, 0, reason: result.stderr.toString());
      final cases = (jsonDecode(result.stdout as String) as List)
          .cast<Map<String, dynamic>>();
      final accepted = cases.where((c) => c['plan'] != null).toList();
      expect(accepted.length, greaterThanOrEqualTo(6));
      for (final c in accepted) {
        final snapshot = GptDiskSnapshot.fromJson(c['snapshot']);
        final plan = ReplaceInstallationPlan.fromHelper(c['plan'], snapshot);
        expect(plan.json, c['plan'], reason: c['name'] as String);
      }
      // A table the helper refuses never accepts the plan of a similar table.
      final refusedReason = {
        for (final c in cases)
          if (c['plan'] == null) c['name'] as String: c,
      };
      for (final c in cases) {
        final name = c['name'] as String;
        if (c['plan'] != null ||
            name.startsWith('too_small') ||
            name.startsWith('esp_target')) {
          continue;
        }
        final sibling = cases.firstWhere(
          (o) => o['name'] == 'reuse@${name.split('@').last}',
        );
        expect(
          () => ReplaceInstallationPlan.fromHelper(
            sibling['plan'],
            GptDiskSnapshot.fromJson(refusedReason[name]!['snapshot']),
          ),
          throwsFormatException,
          reason: name,
        );
      }
    });
  });

  group('ApprovedManualPlan for replace', () {
    Map<String, dynamic> approval(Map<String, dynamic> v) => {
      'snapshot': v['snapshot'],
      'approval': {
        'intent': v['plan'],
        'allocationGuids': {
          'boot': '66666666-6666-6666-6666-666666666666',
          'root': '77777777-7777-7777-7777-777777777777',
        },
        'preservationFingerprint': 'c' * 64,
      },
    };
    test('carries replaced, content and leftovers through the round trip', () {
      final plan = ApprovedManualPlan.fromJson(approval(fixture()));
      expect(plan.replace, isNotNull);
      expect(plan.plan.replaced!.number, 2);
      expect(plan.newSlots, [3, 2]);
      expect(plan.allocationGuids.keys, ['boot', 'root']);
      expect(plan.approval['intent'], fixture()['plan']);
      expect(ApprovedManualPlan.fromJson(plan.json).approval, plan.approval);
    });
    test('matches only the replace state', () {
      final plan = ApprovedManualPlan.fromJson(approval(fixture()));
      Map<String, dynamic> state(String method) => {
        'selectedDisk': '/dev/vda',
        'partitionMethod': method,
        'fileSystem': 'btrfs',
        '_approvedManualPlan': plan.json,
      };
      expect(plan.matchesState(state('replace')), isTrue);
      expect(plan.matchesState(state('manual')), isFalse);
    });
    test('refuses altered ownership', () {
      for (final mutate in <void Function(Map<String, dynamic>)>[
        (a) => a['approval']['allocationGuids']['esp'] =
            '88888888-8888-8888-8888-888888888888',
        (a) => a['approval']['allocationGuids'].remove('root'),
        (a) => a['approval']['allocationGuids']['root'] =
            '33333333-3333-3333-3333-333333333333',
        (a) => a['approval']['allocationGuids']['boot'] =
            a['approval']['allocationGuids']['root'],
        (a) => a['approval']['preservationFingerprint'] = 'C' * 64,
        (a) => a['approval']['intent']['leftovers'][0]['action'] = 'wipe',
        (a) => a['approval']['intent'].remove('replacedContent'),
        (a) => a['approval']['intent']['replaced']['number'] = 7,
        (a) => a['approval']['intent']['mode'] = 'manual',
      ]) {
        final a = approval(copy(fixture()));
        mutate(a);
        expect(() => ApprovedManualPlan.fromJson(a), throwsFormatException);
      }
    });
    test(
      'verifies the created layout and the entry N turned into the root',
      () {
        final plan = ApprovedManualPlan.fromJson(approval(fixture()));
        final created = copy(fixture()['snapshot']);
        final parts = (created['partitions'] as List)
            .cast<Map<String, dynamic>>();
        final binding = plan.plan;
        parts.removeWhere((p) => p['number'] == 2);
        for (final b in [binding.boot, binding.root]) {
          parts.add({
            'number': b.number,
            'startSector': b.startSector,
            'endSector': b.endSector,
            'typeGuid': b.typeGuid,
            'partitionGuid': plan.allocationGuids[b.role.name],
            'attributesHex': '0000000000000000',
          });
        }
        parts.sort(
          (a, b) =>
              (a['startSector'] as int).compareTo(b['startSector'] as int),
        );
        created['tableFingerprint'] = 'd' * 64;
        final layout = plan.verifyCreated(
          GptDiskSnapshot.fromJson(created),
          'c' * 64,
        );
        expect(layout.rootPath, '/dev/vda2');
        expect(layout.bootPath, '/dev/vda3');
        expect(layout.espPath, '/dev/vda1');
        expect(layout.reusesEsp, isTrue);
        // The old partition surviving under the root's slot is refused.
        final stale = copy(created);
        final root = (stale['partitions'] as List).firstWhere(
          (p) => p['number'] == 2,
        );
        root['partitionGuid'] = '33333333-3333-3333-3333-333333333333';
        expect(
          () => plan.verifyCreated(GptDiskSnapshot.fromJson(stale), 'c' * 64),
          throwsFormatException,
        );
        expect(
          () => plan.verifyCreated(GptDiskSnapshot.fromJson(created), 'e' * 64),
          throwsFormatException,
        );
      },
    );
  });

  test('the handoff accepts replace and still rejects unknown modes', () {
    final seed = installerSeed('tr');
    expect(
      isValidInstallerHandoff(
        seed,
        installMetadata(mode: 'replace'),
        expectedMode: 'replace',
      ),
      isTrue,
    );
    expect(
      isValidInstallerHandoff(
        seed,
        installMetadata(mode: 'replace'),
        expectedMode: 'manual',
      ),
      isFalse,
    );
    expect(
      isValidInstallerHandoff(
        seed,
        installMetadata(mode: 'swap'),
        expectedMode: 'swap',
      ),
      isFalse,
    );
  });
}
