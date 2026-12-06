import 'dart:convert';
import 'package:test/test.dart';
import 'package:ro_installer/models/gpt_disk_snapshot.dart';
import 'package:ro_installer/models/manual_installation_plan.dart';
import 'package:ro_installer/models/replace_candidate.dart';
import 'package:ro_installer/models/replace_installation_plan.dart';
import 'package:ro_installer/services/helper_client.dart';
import 'package:ro_installer/services/privileged_backend.dart';
import '../models/replace_installation_plan_test.dart' as r;
import 'helper_client_test.dart' as f;

final fingerprint = 'ab' * 32;
GptDiskSnapshot snapshot() => r.snapshotOf(r.fixture());

Map<String, dynamic> answer(String operation, Map<String, dynamic> payload) => {
  ...f.result(operation, payload),
  'protocolVersion': 2,
};

HelperClient client(f.FakeHelperProcess process) =>
    HelperClient(protocolVersion: 2, start: (_, _) async => process);

/// One row per GPT entry of the fixture table (1, 2, 7), in slot order.
List<Map<String, dynamic>> rows({
  Map<int, Map<String, dynamic>> changes = const {},
}) {
  final s = snapshot();
  final parts = [...s.partitions]..sort((a, b) => a.number.compareTo(b.number));
  return [
    for (final p in parts)
      {
        'number': p.number,
        'sizeBytes': (p.endSector - p.startSector + 1) * s.logicalSectorBytes,
        'typeGuid': p.typeGuid,
        'label': p.number == 1 ? 'SYSTEM' : null,
        'fileSystem': p.number == 1 ? 'vfat' : 'ntfs',
        'fsUuid': p.number == 1 ? 'abcd-1234' : '1a2b3c4d5e6f7a8b',
        'usedBytes': null,
        'system': p.number == 2
            ? {'kind': 'windows', 'name': 'Windows 11'}
            : null,
        'replaceable': p.number != 1,
        'reason': p.number == 1 ? 'esp' : null,
        'linkedBoot': null,
        ...?changes[p.number],
      },
  ];
}

Map<String, dynamic> description({
  List<Map<String, dynamic>>? candidates,
  Object? esp = 'default',
  Object? espReason,
}) => {
  'candidates': candidates ?? rows(),
  'esp': esp == 'default'
      ? {
          'number': 1,
          'sizeBytes': 512 * 1024 * 1024,
          'budget': {'availableBytes': 400000000, 'requiredBytes': 300000000},
        }
      : esp,
  'espReason': espReason,
};

Future<ReplaceCandidates> describe(
  Map<String, dynamic> payload, {
  GptDiskSnapshot? on,
  void Function(f.FakeHelperProcess)? sent,
}) async {
  final process = f.FakeHelperProcess(
    f.messages([answer('describe-replace-candidates', payload)]),
  );
  final value = await client(
    process,
  ).describeReplaceCandidates(on ?? snapshot());
  sent?.call(process);
  return value;
}

void main() {
  group('describe-replace-candidates', () {
    test('sends identity only and types the answer', () async {
      late f.FakeHelperProcess process;
      final value = await describe(description(), sent: (p) => process = p);
      expect(jsonDecode(process.sent), {
        'protocolVersion': 2,
        'operation': 'describe-replace-candidates',
        'disk': '/dev/vda',
        'expectedDevice': snapshot().device.expected,
        'tableFingerprint': snapshot().tableFingerprint,
      });
      expect(value.candidates.map((c) => c.number), [1, 2, 7]);
      expect(value.candidates.first.selectable, isFalse);
      expect(value.candidates.first.reason, ReplaceReason.esp);
      expect(value.candidate(2)!.selectable, isTrue);
      expect(value.candidate(2)!.system!.name, 'Windows 11');
      expect(value.esp!.number, 1);
      expect(value.esp!.availableBytes, 400000000);
      expect(value.esp!.requiredBytes, 300000000);
      expect(value.espReason, isNull);
    });
    test('an unmeasured ESP has no budget; no ESP is null', () async {
      final unmeasured = await describe(
        description(
          esp: {'number': 1, 'sizeBytes': 512 * 1024 * 1024, 'budget': null},
        ),
      );
      expect(unmeasured.esp!.measured, isFalse);
      final v = r.fixture();
      (v['snapshot']['partitions'] as List).removeWhere(
        (p) => p['number'] == 1,
      );
      final bare = r.snapshotOf(v);
      final parts = [...bare.partitions]
        ..sort((a, b) => a.number.compareTo(b.number));
      final none = await describe(
        description(
          candidates: [
            for (final row in rows())
              if (row['number'] != 1) row,
          ],
          esp: null,
        ),
        on: bare,
      );
      expect(none.esp, isNull);
      expect(none.espReason, isNull);
      expect(parts.length, 2);
    });
    test('two ESPs: reason, no ESP', () async {
      final v = r.fixture();
      r.partition(v, 7)['typeGuid'] = ManualInstallationPlan.espTypeGuid;
      final two = r.snapshotOf(v);
      final parts = [...two.partitions]
        ..sort((a, b) => a.number.compareTo(b.number));
      final candidates = [
        for (final p in parts)
          {
            ...rows()[parts.indexOf(p)],
            'typeGuid': p.typeGuid,
            'sizeBytes':
                (p.endSector - p.startSector + 1) * two.logicalSectorBytes,
            'replaceable': false,
            'reason': 'esp',
          },
      ];
      final value = await describe(
        description(candidates: candidates, esp: null, espReason: 'two_esps'),
        on: two,
      );
      expect(value.espReason, 'two_esps');
      expect(value.candidates.any((c) => c.selectable), isFalse);
    });
    test('anything off is a protocol error', () async {
      final v = r.fixture();
      (v['snapshot']['partitions'] as List).removeWhere(
        (p) => p['number'] == 1,
      );
      final bare = r.snapshotOf(v);
      final bad = <String, (Map<String, dynamic>, GptDiskSnapshot?)>{
        'missing esp key': (description()..remove('esp'), null),
        'extra key': ({...description(), 'x': 1}, null),
        'rows not a list': ({...description(), 'candidates': {}}, null),
        'one row short': (description(candidates: rows().sublist(1)), null),
        'rows out of order': (
          description(candidates: rows().reversed.toList()),
          null,
        ),
        'wrong size': (
          description(
            candidates: rows(
              changes: {
                2: {'sizeBytes': 1},
              },
            ),
          ),
          null,
        ),
        'wrong type': (
          description(
            candidates: rows(
              changes: {
                2: {'typeGuid': ManualInstallationPlan.msrTypeGuid},
              },
            ),
          ),
          null,
        ),
        'unknown reason': (
          description(
            candidates: rows(
              changes: {
                2: {'replaceable': false, 'reason': 'bitlocker'},
              },
            ),
          ),
          null,
        ),
        'verdict contradicts reason': (
          description(
            candidates: rows(
              changes: {
                2: {'replaceable': true, 'reason': 'busy'},
              },
            ),
          ),
          null,
        ),
        'ESP offered as replaceable': (
          description(
            candidates: rows(
              changes: {
                1: {'replaceable': true, 'reason': null},
              },
            ),
          ),
          null,
        ),
        'file system not replaceable': (
          description(
            candidates: rows(
              changes: {
                2: {'fileSystem': 'crypto_LUKS'},
              },
            ),
          ),
          null,
        ),
        'reason without two ESPs': (description(espReason: 'two_esps'), null),
        'unknown ESP reason': (description(espReason: 'other_disk'), null),
        'ESP missing though the table has one': (description(esp: null), null),
        'ESP number': (
          description(
            esp: {'number': 2, 'sizeBytes': 512 * 1024 * 1024, 'budget': null},
          ),
          null,
        ),
        'ESP size': (
          description(esp: {'number': 1, 'sizeBytes': 1, 'budget': null}),
          null,
        ),
        'ESP budget shape': (
          description(
            esp: {
              'number': 1,
              'sizeBytes': 512 * 1024 * 1024,
              'budget': {'availableBytes': 1},
            },
          ),
          null,
        ),
        'ESP budget negative': (
          description(
            esp: {
              'number': 1,
              'sizeBytes': 512 * 1024 * 1024,
              'budget': {'availableBytes': -1, 'requiredBytes': 1},
            },
          ),
          null,
        ),
        'ESP reported for a table without one': (
          description(
            candidates: [
              for (final row in rows())
                if (row['number'] != 1) row,
            ],
          ),
          bare,
        ),
      };
      for (final entry in bad.entries) {
        await expectLater(
          describe(entry.value.$1, on: entry.value.$2),
          throwsA(f.helperError('PROTOCOL_ERROR')),
          reason: entry.key,
        );
      }
    });
    test('v1 starts no process', () async {
      var starts = 0;
      await expectLater(
        HelperClient(
          start: (_, _) async {
            starts++;
            return f.FakeHelperProcess(f.messages([]));
          },
        ).describeReplaceCandidates(snapshot()),
        throwsA(f.helperError('INVALID_REQUEST')),
      );
      expect(starts, 0);
    });
    test('helper refusals keep their code', () async {
      final process = f.FakeHelperProcess(
        f.messages([
          {
            'protocolVersion': 2,
            'type': 'result',
            'operation': 'describe-replace-candidates',
            'ok': false,
            'error': {
              'code': 'DEVICE_CHANGED',
              'message': 'Partition table changed.',
            },
          },
        ]),
        status: 1,
      );
      await expectLater(
        client(process).describeReplaceCandidates(snapshot()),
        throwsA(f.helperError('DEVICE_CHANGED')),
      );
    });
  });

  group('validate-replace-plan', () {
    ReplaceCandidate candidate([int number = 2]) => ReplaceCandidates.fromJson(
      rows(),
      description()['esp'],
      null,
      snapshot(),
    ).candidate(number)!;
    Future<ReplaceInstallationPlan> validate(
      Object? plan, {
      void Function(f.FakeHelperProcess)? sent,
      ReplaceCandidate? pick,
    }) async {
      final process = f.FakeHelperProcess(
        f.messages([
          answer('validate-replace-plan', {'plan': plan}),
        ]),
      );
      try {
        return await client(process).validateReplacePlan(
          snapshot(),
          pick ?? candidate(),
          systemsFingerprint: fingerprint,
        );
      } finally {
        sent?.call(process);
      }
    }

    test('sends the identity the user saw and parses the plan', () async {
      late f.FakeHelperProcess process;
      final plan = await validate(
        r.fixture()['plan'],
        sent: (p) => process = p,
      );
      expect(jsonDecode(process.sent), {
        'protocolVersion': 2,
        'operation': 'validate-replace-plan',
        'disk': '/dev/vda',
        'expectedDevice': snapshot().device.expected,
        'tableFingerprint': snapshot().tableFingerprint,
        'systemsFingerprint': fingerprint,
        'replace': {
          'number': 2,
          'partitionGuid': '33333333-3333-3333-3333-333333333333',
          'fsUuid': '1a2b3c4d5e6f7a8b',
        },
      });
      expect(process.sent, isNot(contains('confirmedSystemsFingerprint')));
      expect(plan.replacedNumber, 2);
      expect(plan.json, r.fixture()['plan']);
    });
    test(
      'a plan for another partition or content is a protocol error',
      () async {
        final cases = <String, void Function(Map<String, dynamic>)>{
          'other file system': (p) =>
              p['replacedContent']['fileSystem'] = 'ext4',
          'other fs uuid': (p) =>
              p['replacedContent']['fsUuid'] = 'ffffffffffffffff',
          'no fs uuid': (p) => p['replacedContent']['fsUuid'] = null,
          'extra key': (p) => p['extra'] = 1,
          'bad action': (p) => p['leftovers'][0]['action'] = 'wipe',
          'moved boot': (p) => p['boot']['startSector'] += 2048,
        };
        for (final entry in cases.entries) {
          final plan = r.copy(r.fixture()['plan']);
          entry.value(plan);
          await expectLater(
            validate(plan),
            throwsA(f.helperError('PROTOCOL_ERROR')),
            reason: entry.key,
          );
        }
        await expectLater(
          validate('plan'),
          throwsA(f.helperError('PROTOCOL_ERROR')),
        );
        final process = f.FakeHelperProcess(
          f.messages([
            answer('validate-replace-plan', {
              'plan': r.fixture()['plan'],
              'extra': 1,
            }),
          ]),
        );
        await expectLater(
          client(process).validateReplacePlan(
            snapshot(),
            candidate(),
            systemsFingerprint: fingerprint,
          ),
          throwsA(f.helperError('PROTOCOL_ERROR')),
        );
      },
    );
    test('a plan for partition 7 never answers a request for 2', () async {
      final v = r.fixture();
      final plan = v['plan'] as Map<String, dynamic>;
      expect(
        () => validate(plan, pick: candidate(7)),
        throwsA(f.helperError('PROTOCOL_ERROR')),
      );
    });
    test('refuses locally what cannot be asked', () async {
      var starts = 0;
      final guarded = HelperClient(
        protocolVersion: 2,
        start: (_, _) async {
          starts++;
          return f.FakeHelperProcess(f.messages([]));
        },
      );
      await expectLater(
        guarded.validateReplacePlan(
          snapshot(),
          candidate(1),
          systemsFingerprint: fingerprint,
        ),
        throwsA(f.helperError('INVALID_REQUEST')),
      );
      for (final bad in ['', 'AB' * 32, 'a' * 63]) {
        await expectLater(
          guarded.validateReplacePlan(
            snapshot(),
            candidate(),
            systemsFingerprint: bad,
          ),
          throwsA(f.helperError('INVALID_REQUEST')),
        );
      }
      await expectLater(
        HelperClient(
          start: (_, _) async => throw StateError('no'),
        ).validateReplacePlan(
          snapshot(),
          candidate(),
          systemsFingerprint: fingerprint,
        ),
        throwsA(f.helperError('INVALID_REQUEST')),
      );
      expect(starts, 0);
    });
  });

  group('install-replace', () {
    ReplaceInstallationPlan plan() => r.parse();
    test('carries the whole validated plan and the confirmation', () async {
      final process = f.FakeHelperProcess(
        f.messages([
          answer('install-replace', {'installed': true}),
        ]),
      );
      await client(process).installReplace(
        plan(),
        (_, _) {},
        systemsFingerprint: fingerprint,
        uiLanguage: 'tr',
      );
      expect(jsonDecode(process.sent), {
        'protocolVersion': 2,
        'operation': 'install-replace',
        'disk': '/dev/vda',
        'expectedDevice': snapshot().device.expected,
        'confirmDestructive': true,
        'confirmedPlan': r.fixture()['plan'],
        'confirmedSystemsFingerprint': fingerprint,
        'uiLanguage': 'tr',
      });
    });
    test('copy progress is requested only when listened to', () async {
      final process = f.FakeHelperProcess(
        f.messages([
          answer('install-replace', {'installed': true}),
        ]),
      );
      await client(process).installReplace(
        plan(),
        (_, _) {},
        systemsFingerprint: fingerprint,
        onCopyProgress: (_) {},
      );
      expect(jsonDecode(process.sent)['includeCopyProgress'], isTrue);
    });
    test(
      'bad input starts nothing; a wrong answer is a protocol error',
      () async {
        var starts = 0;
        final guarded = HelperClient(
          protocolVersion: 2,
          start: (_, _) async {
            starts++;
            return f.FakeHelperProcess(f.messages([]));
          },
        );
        for (final args in [
          ('xx', null),
          (fingerprint, 'xx'),
          ('AB' * 32, null),
        ]) {
          await expectLater(
            guarded.installReplace(
              plan(),
              (_, _) {},
              systemsFingerprint: args.$1,
              uiLanguage: args.$2,
            ),
            throwsA(f.helperError('INVALID_REQUEST')),
          );
        }
        await expectLater(
          HelperClient(
            start: (_, _) async => throw StateError('no'),
          ).installReplace(plan(), (_, _) {}, systemsFingerprint: fingerprint),
          throwsA(f.helperError('INVALID_REQUEST')),
        );
        expect(starts, 0);
        for (final payload in [
          {'installed': false},
          {'installed': true, 'x': 1},
          <String, dynamic>{},
        ]) {
          final process = f.FakeHelperProcess(
            f.messages([answer('install-replace', payload)]),
          );
          await expectLater(
            client(process).installReplace(
              plan(),
              (_, _) {},
              systemsFingerprint: fingerprint,
            ),
            throwsA(f.helperError('PROTOCOL_ERROR')),
          );
        }
      },
    );
    test(
      'progress and report messages are accepted like other installs',
      () async {
        final seen = <double>[];
        final process = f.FakeHelperProcess(
          f.messages([
            {
              'protocolVersion': 2,
              'type': 'progress',
              'stage': 3,
              'progress': 0.5,
              'messageKey': 'install_stage_formatting',
            },
            answer('install-replace', {'installed': true}),
          ]),
        );
        await client(process).installReplace(
          plan(),
          (v, _) => seen.add(v),
          systemsFingerprint: fingerprint,
        );
        expect(seen, isNotEmpty);
      },
    );
  });

  test('the backend waits for the helper longer for replace only', () {
    expect(backendGateTimeout('install-replace'), const Duration(seconds: 200));
    expect(
      backendGateTimeout('install-replace') >= const Duration(seconds: 200),
      isTrue,
    );
    expect(backendGateTimeout('install-manual'), const Duration(seconds: 45));
    expect(
      backendGateTimeout('install-free-space'),
      const Duration(seconds: 15),
    );
    expect(
      backendGateTimeout('install-full-disk'),
      const Duration(seconds: 15),
    );
  });
}
