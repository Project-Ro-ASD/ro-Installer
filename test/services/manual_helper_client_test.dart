import 'dart:convert';
import 'dart:io';
import 'package:test/test.dart';
import 'package:ro_installer/models/manual_candidate.dart';
import 'package:ro_installer/models/manual_installation_plan.dart';
import 'package:ro_installer/services/helper_client.dart';
import '../models/manual_installation_plan_test.dart' as m;
import 'helper_client_test.dart' as f;

ManualInstallationPlan proposal() =>
    ManualInstallationPlan.fromJson(m.fixture());
Map<String, dynamic> response(Object? plan) => {
  ...f.result('validate-manual-plan', {'plan': plan}),
  'protocolVersion': 2,
};

void main() {
  test(
    'Python and Dart agree on role combinations, sector geometry and invalid choices',
    () async {
      final cases = <Map<String, dynamic>>[];
      for (final sector in [512, 4096]) {
        for (final esp in [false, true]) {
          for (final root in [false, true]) {
            final value = m.fixture(sector: sector);
            if (esp) value['esp'] = m.create(80 * m.gib, 81 * m.gib, sector);
            if (root) {
              value['root'] = m.create(100 * m.gib, 150 * m.gib, sector);
            }
            cases.add(value);
            cases.add({
              ...jsonDecode(jsonEncode(value)) as Map<String, dynamic>,
              'boot': m.create(90 * m.gib, 92 * m.gib, sector),
            });
          }
        }
        for (final mutation in <void Function(Map<String, dynamic>)>[
          (v) => v['root']['formatOnInstall'] = false,
          (v) => v['root']['formatOnInstall'] = 1,
          (v) => v.remove('boot'),
          (v) => v['boot']['formatOnInstall'] = false,
          (v) => v['boot']['number'] = 2,
          (v) => v['boot']['number'] = 1,
          (v) => v['boot']['number'] = 7,
          (v) => v['root']['number'] = 8,
          (v) => v['boot'] = m.create(90 * m.gib, 92 * m.gib - 1048576, sector),
          (v) {
            v['boot'] = m.create(90 * m.gib, 92 * m.gib, sector);
            v['root'] = m.create(80 * m.gib, 150 * m.gib, sector);
          },
          (v) {
            v['boot'] = m.create(90 * m.gib, 92 * m.gib, sector);
            v['esp'] = m.create(91 * m.gib, 93 * m.gib, sector);
          },
          (v) => v['root']['number'] = true,
          (v) => v['esp']['number'] = 2,
          (v) => v['root']['number'] = 7,
          (v) => v['root']['path'] = '/dev/vdb2',
          (v) => v['snapshot']['partitions'][0]['attributesHex'] =
              '1000000000000000',
          (v) => v['root'] = m.create(79 * m.gib, 130 * m.gib, sector),
          (v) => v['root'] = m.create(80 * m.gib, 119 * m.gib, sector),
          (v) {
            v['esp'] = m.create(90 * m.gib, 91 * m.gib, sector);
            v['root'] = m.create(80 * m.gib, 150 * m.gib, sector);
          },
          (v) => v['root'] = {
            'source': 'create',
            'startSector': 80 * m.gib ~/ sector + 1,
            'endSector': 150 * m.gib ~/ sector - 1,
          },
        ]) {
          final value = m.fixture(sector: sector);
          mutation(value);
          cases.add(value);
        }
      }
      final expected = cases.map((v) {
        try {
          return {
            'ok': true,
            'plan': ManualInstallationPlan.fromJson(v).intentJson,
          };
        } on FormatException {
          return {'ok': false};
        }
      }).toList();
      final result = await Process.run('python3', [
        '-I',
        '-B',
        'test/scripts/manual_plan_parity.py',
        jsonEncode(cases),
      ]);
      expect(result.exitCode, 0, reason: result.stderr.toString());
      expect(jsonDecode(result.stdout as String), expected);
    },
  );
  test(
    'v2 sends choices only and requires the exact independently computed intent',
    () async {
      final plan = proposal();
      final process = f.FakeHelperProcess(
        f.messages([response(plan.intentJson)]),
      );
      final client = HelperClient(
        protocolVersion: 2,
        start: (_, args) async {
          expect(args.last, '--protocol=2');
          return process;
        },
      );
      expect(await client.validateManualPlan(plan), same(plan));
      expect(jsonDecode(process.sent), {
        'protocolVersion': 2,
        'operation': 'validate-manual-plan',
        'disk': '/dev/vda',
        'expectedDevice': plan.snapshot.device.expected,
        'tableFingerprint': plan.snapshot.tableFingerprint,
        'esp': plan.esp.choice.json,
        'boot': plan.boot.choice.json,
        'root': plan.root.choice.json,
      });
    },
  );
  group('candidate descriptions', () {
    final snapshot = proposal().snapshot;
    List<Map<String, dynamic>> rows() => [
      for (final p in [
        ...snapshot.partitions,
      ]..sort((a, b) => a.number.compareTo(b.number)))
        if (ManualCandidate.possible(p))
          {
            'number': p.number,
            'state': 'known',
            'fileSystem': p.typeGuid == ManualInstallationPlan.espTypeGuid
                ? 'vfat'
                : 'ext4',
            'label': 'home é',
            'usable': true,
          },
    ];
    Future<Map<int, ManualCandidate>> call(
      Object? candidates, {
      void Function(f.FakeHelperProcess)? sent,
    }) async {
      final process = f.FakeHelperProcess(
        f.messages([
          {
            ...f.result('describe-manual-candidates', {
              'candidates': candidates,
            }),
            'protocolVersion': 2,
          },
        ]),
      );
      final value = await HelperClient(
        protocolVersion: 2,
        start: (_, _) async => process,
      ).describeManualCandidates(snapshot);
      sent?.call(process);
      return value;
    }

    test('the request carries identity only, the answer is typed', () async {
      final value = await call(
        rows(),
        sent: (process) => expect(jsonDecode(process.sent), {
          'protocolVersion': 2,
          'operation': 'describe-manual-candidates',
          'disk': '/dev/vda',
          'expectedDevice': snapshot.device.expected,
          'tableFingerprint': snapshot.tableFingerprint,
        }),
      );
      expect(value.keys, rows().map((r) => r['number']));
      expect(value.length, greaterThan(1));
      expect(value[2]!.fileSystem, 'ext4');
      expect(value[2]!.label, 'home é');
      expect(value[2]!.usable, true);
    });
    test('what is not understood is unknown and blocks nothing', () async {
      List<Map<String, dynamic>> first(Map<String, dynamic> patch) =>
          rows()..first.addAll(patch);
      void isUnknown(ManualCandidate c) {
        expect(c.state, ManualCandidateState.unknown);
        expect([c.fileSystem, c.label, c.usable], [null, null, false]);
      }

      for (final bad in <List<Map<String, dynamic>>>[
        first({'number': 999}),
        first({'number': true}),
        first({'state': 'mounted'}),
        first({'state': 'unrecognized'}),
        first({'state': 'busy'}),
        first({'state': 'unknown'}),
        first({'fileSystem': null}),
        first({'fileSystem': 'ext4'}),
        first({'fileSystem': 'x' * 21}),
        first({'fileSystem': 'a b'}),
        first({'usable': 1}),
        first({'extra': 1}),
        rows()..first.remove('label'),
      ]) {
        final value = await call(bad);
        isUnknown(value.values.first);
        expect(value.values.skip(1).every((c) => c.usable), true);
      }
      for (final bad in <Object?>[
        null,
        {},
        <Object?>[],
        rows()..removeLast(),
        [...rows(), rows().first],
      ]) {
        final value = await call(bad);
        expect(value.keys, rows().map((r) => r['number']));
        value.values.forEach(isUnknown);
      }
    });
    test('an odd label costs only the label', () async {
      for (final label in <Object?>[
        '',
        'x' * 25,
        'a\nb',
        'a\u202eb',
        'a\u200bb',
        'a\u2028b',
        'a\u088fb', // Newer than Dart's Unicode tables.
        'a\u{1f600}',
        1,
      ]) {
        final value = await call(rows()..first['label'] = label);
        expect(value.values.first.label, isNull, reason: '$label');
        expect(value.values.first.usable, true);
      }
      final kept = await call(rows()..first['label'] = 'Ev ğüşİ Дом 家 بيت');
      expect(kept.values.first.label, 'Ev ğüşİ Дом 家 بيت');
    });
    for (final state in ['unrecognized', 'busy']) {
      test('$state is passed through', () async {
        final value = await call(
          rows()
            ..first.addAll({
              'state': state,
              'fileSystem': null,
              'label': null,
              'usable': false,
            }),
        );
        expect(value.values.first.state.name, state);
      });
    }
    test('an envelope with other fields is still refused', () async {
      final process = f.FakeHelperProcess(
        f.messages([
          {
            ...f.result('describe-manual-candidates', {
              'candidates': rows(),
              'snapshot': {},
            }),
            'protocolVersion': 2,
          },
        ]),
      );
      await expectLater(
        HelperClient(
          protocolVersion: 2,
          start: (_, _) async => process,
        ).describeManualCandidates(snapshot),
        throwsA(isA<HelperException>()),
      );
    });
    test('v1 is refused before any process starts', () async {
      var starts = 0;
      await expectLater(
        HelperClient(
          start: (_, _) async {
            starts++;
            return f.FakeHelperProcess(f.messages([]));
          },
        ).describeManualCandidates(snapshot),
        throwsA(isA<HelperException>()),
      );
      expect(starts, 0);
    });
  });
  test('v1 manual validation is rejected before launching pkexec', () async {
    var starts = 0;
    final client = HelperClient(
      start: (_, _) async {
        starts++;
        throw StateError('unexpected');
      },
    );
    await expectLater(
      client.validateManualPlan(proposal()),
      throwsA(f.helperError('INVALID_REQUEST')),
    );
    expect(starts, 0);
  });
  test(
    'changed format decisions, source identity, unexpected fields or success exit mismatch fail',
    () async {
      for (final mutation in <void Function(Map<String, dynamic>)>[
        (v) => v['esp']['formatOnInstall'] = true,
        (v) =>
            v['root']['partitionGuid'] = '55555555-5555-5555-5555-555555555555',
        (v) => v['device']['diskSequence'] = 12,
        (v) => v['tableFingerprint'] = 'b' * 64,
        (v) => v['root']['number'] = 7,
        (v) => v['diskSwap'] = true,
        (v) => v['extra'] = true,
      ]) {
        final value = proposal().intentJson;
        mutation(value);
        final process = f.FakeHelperProcess(f.messages([response(value)]));
        await expectLater(
          HelperClient(
            protocolVersion: 2,
            start: (_, _) async => process,
          ).validateManualPlan(proposal()),
          throwsA(f.helperError('PROTOCOL_ERROR')),
        );
      }
      final process = f.FakeHelperProcess(
        f.messages([response(proposal().intentJson)]),
        status: 1,
      );
      await expectLater(
        HelperClient(
          protocolVersion: 2,
          start: (_, _) async => process,
        ).validateManualPlan(proposal()),
        throwsA(isA<HelperException>()),
      );
    },
  );
}
