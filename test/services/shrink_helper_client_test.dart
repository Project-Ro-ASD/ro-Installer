import 'dart:convert';
import 'package:test/test.dart';
import 'package:ro_installer/models/gpt_disk_snapshot.dart';
import 'package:ro_installer/models/shrink_candidate.dart';
import 'package:ro_installer/models/shrink_installation_plan.dart';
import 'package:ro_installer/services/helper_client.dart';
import 'package:ro_installer/services/privileged_backend.dart';
import '../models/shrink_installation_plan_test.dart' as s;
import 'helper_client_test.dart' as f;

const gib = 1024 * 1024 * 1024;
final fingerprint = 'ab' * 32;
GptDiskSnapshot snapshot() => s.snapshotOf(s.fixture());

Map<String, dynamic> answer(String operation, Map<String, dynamic> payload) => {
  ...f.result(operation, payload),
  'protocolVersion': 2,
};

HelperClient client(f.FakeHelperProcess process) =>
    HelperClient(protocolVersion: 2, start: (_, _) async => process);

final espInfo = {
  'number': 1,
  'sizeBytes': 512 * 1024 * 1024,
  'budget': {'availableBytes': 400000000, 'requiredBytes': 300000000},
};

/// Partition 2 of the fixture as the helper's row: facts of the fixture plan.
Map<String, dynamic> row({Map<String, dynamic> changes = const {}}) => {
  'number': 2,
  'sizeBytes': 166721536 * 512,
  'label': 'Windows',
  'usedBytes': 20 * gib,
  'system': {'kind': 'windows', 'name': 'Windows 11'},
  'fileSystem': 'ntfs',
  'shrinkable': true,
  'reason': null,
  'state': 'clean',
  'minimumBytes': 10 * gib,
  'keepFloorBytes': 30 * gib,
  'roMinBytes': 42 * gib,
  'roMaxBytes': 49 * gib,
  'roDefaultBytes': 45 * gib,
  'inspectionFingerprint': fingerprint,
  ...changes,
};

Map<String, dynamic> description({
  List<Map<String, dynamic>>? candidates,
  Object? esp = 'default',
  Object? espReason,
}) => {
  'candidates': candidates ?? [row()],
  'esp': esp == 'default' ? espInfo : esp,
  'espReason': espReason,
};

ShrinkCandidate candidate([Map<String, dynamic> changes = const {}]) =>
    ShrinkCandidate.fromJson(row(changes: changes));

void main() {
  group('describe-shrink-candidates', () {
    Future<ShrinkCandidates> describe(
      Map<String, dynamic> payload, {
      void Function(f.FakeHelperProcess)? sent,
    }) async {
      final process = f.FakeHelperProcess(
        f.messages([answer('describe-shrink-candidates', payload)]),
      );
      final value = await client(process).describeShrinkCandidates(snapshot());
      sent?.call(process);
      return value;
    }

    test('sends identity only and types the answer', () async {
      late f.FakeHelperProcess process;
      final value = await describe(description(), sent: (p) => process = p);
      expect(jsonDecode(process.sent), {
        'protocolVersion': 2,
        'operation': 'describe-shrink-candidates',
        'disk': '/dev/vda',
        'expectedDevice': snapshot().device.expected,
        'tableFingerprint': snapshot().tableFingerprint,
      });
      expect(value.candidates.map((c) => c.number), [2]);
      expect(value.candidate(2)!.selectable, isTrue);
      expect(value.candidate(2)!.roDefaultBytes, 45 * gib);
      expect(value.esp!.number, 1);
      expect(value.espReason, isNull);
    });
    test('a refused row and an empty list are valid answers', () async {
      final refused = await describe(
        description(
          candidates: [
            row(
              changes: {
                'shrinkable': false,
                'reason': 'bitlocker',
                'state': null,
                'usedBytes': null,
                'minimumBytes': null,
                'keepFloorBytes': null,
                'roMinBytes': null,
                'roMaxBytes': null,
                'roDefaultBytes': null,
                'inspectionFingerprint': null,
                'system': null,
                'fileSystem': null,
              },
            ),
          ],
        ),
      );
      expect(refused.candidate(2)!.reason, ShrinkReason.bitlocker);
      expect(refused.candidate(2)!.selectable, isFalse);
      expect((await describe(description(candidates: []))).candidates, isEmpty);
    });
    test('anything off the contract is a protocol error', () async {
      final bad = <String, Map<String, dynamic>>{
        'extra row key': description(
          candidates: [
            {...row(), 'extra': 1},
          ],
        ),
        'unknown reason': description(
          candidates: [
            row(changes: {'shrinkable': false, 'reason': 'x'}),
          ],
        ),
        'unknown state': description(
          candidates: [
            row(changes: {'state': 'done'}),
          ],
        ),
        'row for an ESP': description(
          candidates: [
            row(changes: {'number': 1, 'sizeBytes': 512 * 1024 * 1024}),
          ],
        ),
        'wrong size': description(
          candidates: [
            row(changes: {'sizeBytes': 1}),
          ],
        ),
        'no file system key': description(
          candidates: [(row()..remove('fileSystem'))],
        ),
        'unknown file system': description(
          candidates: [
            row(changes: {'fileSystem': 'vfat'}),
          ],
        ),
        'XFS offered': description(
          candidates: [
            row(changes: {'fileSystem': 'xfs'}),
          ],
        ),
        'ESP missing': description(esp: null),
        'reason without two ESPs': description(espReason: 'two_esps'),
        'not a list': {...description(), 'candidates': 'x'},
        'extra key': {...description(), 'extra': 1},
      };
      for (final entry in bad.entries) {
        await expectLater(
          describe(entry.value),
          throwsA(f.helperError('PROTOCOL_ERROR')),
          reason: entry.key,
        );
      }
    });
    test('v1 starts no process; refusals keep their code', () async {
      var starts = 0;
      await expectLater(
        HelperClient(
          start: (_, _) async {
            starts++;
            return f.FakeHelperProcess(f.messages([]));
          },
        ).describeShrinkCandidates(snapshot()),
        throwsA(f.helperError('INVALID_REQUEST')),
      );
      expect(starts, 0);
      final process = f.FakeHelperProcess(
        f.messages([
          {
            'protocolVersion': 2,
            'type': 'result',
            'operation': 'describe-shrink-candidates',
            'ok': false,
            'error': {'code': 'DEVICE_CHANGED', 'message': 'Changed.'},
          },
        ]),
        status: 1,
      );
      await expectLater(
        client(process).describeShrinkCandidates(snapshot()),
        throwsA(f.helperError('DEVICE_CHANGED')),
      );
    });
  });

  group('validate-shrink-plan', () {
    // The fixture plan: Ro-ASD gets 45 GiB (roBytes 48318382080).
    const ro = 45 * gib;
    Future<ShrinkInstallationPlan> validate(
      Object? plan, {
      void Function(f.FakeHelperProcess)? sent,
      ShrinkCandidate? pick,
      int roBytes = ro,
      Map<String, dynamic>? payload,
      GptDiskSnapshot? on,
    }) async {
      final process = f.FakeHelperProcess(
        f.messages([
          answer('validate-shrink-plan', payload ?? {'plan': plan}),
        ]),
      );
      try {
        return await client(process).validateShrinkPlan(
          on ?? snapshot(),
          pick ?? candidate(),
          roBytes,
          systemsFingerprint: fingerprint,
        );
      } finally {
        sent?.call(process);
      }
    }

    test('sends the identity the user saw and parses the plan', () async {
      late f.FakeHelperProcess process;
      final plan = await validate(
        s.fixture()['plan'],
        sent: (p) => process = p,
      );
      expect(jsonDecode(process.sent), {
        'protocolVersion': 2,
        'operation': 'validate-shrink-plan',
        'disk': '/dev/vda',
        'expectedDevice': snapshot().device.expected,
        'tableFingerprint': snapshot().tableFingerprint,
        'systemsFingerprint': fingerprint,
        'shrink': {
          'number': 2,
          'roBytes': ro,
          'partitionGuid': '33333333-3333-3333-3333-333333333333',
          'inspectionFingerprint': fingerprint,
          'fileSystem': 'ntfs',
        },
      });
      expect(process.sent, isNot(contains('confirmedSystemsFingerprint')));
      expect(plan.shrunkNumber, 2);
      expect(plan.json, s.fixture()['plan']);
    });
    test(
      'an ext4 or Btrfs row sends its file system and gets its plan',
      () async {
        for (final fs in ['ext4', 'btrfs']) {
          late f.FakeHelperProcess process;
          final v = s.fixture()[fs] as Map<String, dynamic>;
          final pick = candidate({
            'fileSystem': fs,
            'inspectionFingerprint': 'cd' * 32,
          });
          final plan = await validate(
            v['plan'],
            pick: pick,
            sent: (p) => process = p,
          );
          expect(jsonDecode(process.sent)['shrink']['fileSystem'], fs);
          expect(plan.shrunk.fileSystem, fs);
          // A plan for another file system is not the one asked for.
          final other = s.copy(v['plan'])
            ..['shrunk']['fileSystem'] = fs == 'ext4' ? 'btrfs' : 'ext4';
          await expectLater(
            validate(other, pick: pick),
            throwsA(f.helperError('PROTOCOL_ERROR')),
            reason: fs,
          );
        }
      },
    );
    test('the describe wait grows with the partitions it may inspect', () {
      // Partitions 2 and 7 of the fixture are basic data: two inspections.
      expect(
        HelperClient.shrinkDescribeTimeout(snapshot()),
        HelperClient.shrinkDescribeBaseTimeout +
            HelperClient.shrinkPerPartitionTimeout * 2,
      );
      final linux = s.copy(s.fixture());
      s.partitionOf(linux, 7)['typeGuid'] = s.linuxTypeGuid;
      expect(
        HelperClient.shrinkDescribeTimeout(s.snapshotOf(linux)),
        HelperClient.shrinkDescribeTimeout(snapshot()),
      );
      s.partitionOf(linux, 7)['attributesHex'] = '0000000000000001';
      expect(
        HelperClient.shrinkDescribeTimeout(s.snapshotOf(linux)),
        HelperClient.shrinkDescribeBaseTimeout +
            HelperClient.shrinkPerPartitionTimeout,
      );
      // One ext4/Btrfs inspection alone may take the helper's 130 s bound,
      // the shrink candidates worker its 75 s hard limit.
      expect(
        HelperClient.shrinkValidationTimeout,
        greaterThanOrEqualTo(const Duration(seconds: 130 + 130 + 75)),
      );
      expect(
        HelperClient.shrinkDescribeBaseTimeout,
        greaterThanOrEqualTo(const Duration(seconds: 170 + 75 - 30)),
      );
    });
    test('the size is clamped before it is asked', () async {
      // Not MiB aligned or outside the row: never sent, never believed.
      for (final value in [ro + 1, 41 * gib, 50 * gib]) {
        await expectLater(
          validate(s.fixture()['plan'], roBytes: value),
          throwsA(f.helperError('INVALID_REQUEST')),
          reason: '$value',
        );
      }
    });
    test('a resumable volume asks for its only size', () async {
      final v = s.fixture()['resume'] as Map<String, dynamic>;
      final plan = v['plan'] as Map<String, dynamic>;
      final tail =
          (plan['shrunk']['oldEndSector'] - plan['shrunk']['newEndSector']) *
          512;
      final sizeBytes = 166721536 * 512;
      final target = plan['shrunk']['targetBytes'] as int;
      final pick = candidate({
        'state': 'resumable',
        'usedBytes': null,
        'system': null,
        'roMinBytes': sizeBytes - target,
        'roMaxBytes': sizeBytes - target,
        'roDefaultBytes': sizeBytes - target,
      });
      expect(tail, isNonZero);
      // The fixture's plan echoes roBytes 1; the client sends the tail.
      final echoed = s.copy(plan)..['shrunk']['roBytes'] = sizeBytes - target;
      late f.FakeHelperProcess process;
      final result = await validate(
        echoed,
        pick: pick,
        roBytes: sizeBytes - target,
        sent: (p) => process = p,
      );
      expect(jsonDecode(process.sent)['shrink']['roBytes'], sizeBytes - target);
      expect(result.shrunk.resume, isTrue);
      // A fresh-shrink plan answering a resumable row is refused.
      await expectLater(
        validate(s.fixture()['plan'], pick: pick, roBytes: sizeBytes - target),
        throwsA(f.helperError('PROTOCOL_ERROR')),
      );
    });
    test(
      'a plan for another volume, size or shape is a protocol error',
      () async {
        final cases = <String, void Function(Map<String, dynamic>)>{
          'other fingerprint': (p) =>
              p['shrunk']['inspectionFingerprint'] = 'cd' * 32,
          'other size': (p) => p['shrunk']['roBytes'] += 4 * 1024 * 1024,
          'other guid': (p) => p['shrunk']['partitionGuid'] =
              '44444444-4444-4444-4444-444444444444',
          'other partition': (p) => p['shrunk']['number'] = 7,
          'resume claimed': (p) => p['shrunk']['resume'] = true,
          'extra key': (p) => p['extra'] = 1,
          'moved root': (p) => p['root']['startSector'] += 2048,
          'replace mode': (p) => p['mode'] = 'replace',
        };
        for (final entry in cases.entries) {
          final plan = s.copy(s.fixture()['plan']);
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
        await expectLater(
          validate(null, payload: {'plan': s.fixture()['plan'], 'extra': 1}),
          throwsA(f.helperError('PROTOCOL_ERROR')),
        );
      },
    );
    test('refuses locally what cannot be asked', () async {
      var starts = 0;
      final guarded = HelperClient(
        protocolVersion: 2,
        start: (_, _) async {
          starts++;
          return f.FakeHelperProcess(f.messages([]));
        },
      );
      final refused = ShrinkCandidate.fromJson(
        row(
          changes: {
            'shrinkable': false,
            'reason': 'dirty',
            'state': null,
            'inspectionFingerprint': null,
          },
        ),
      );
      await expectLater(
        guarded.validateShrinkPlan(
          snapshot(),
          refused,
          ro,
          systemsFingerprint: fingerprint,
        ),
        throwsA(f.helperError('INVALID_REQUEST')),
      );
      await expectLater(
        guarded.validateShrinkPlan(
          snapshot(),
          candidate({'number': 9}),
          ro,
          systemsFingerprint: fingerprint,
        ),
        throwsA(f.helperError('INVALID_REQUEST')),
      );
      for (final bad in ['', 'AB' * 32, 'a' * 63]) {
        await expectLater(
          guarded.validateShrinkPlan(
            snapshot(),
            candidate(),
            ro,
            systemsFingerprint: bad,
          ),
          throwsA(f.helperError('INVALID_REQUEST')),
        );
      }
      await expectLater(
        HelperClient(
          start: (_, _) async => throw StateError('no'),
        ).validateShrinkPlan(
          snapshot(),
          candidate(),
          ro,
          systemsFingerprint: fingerprint,
        ),
        throwsA(f.helperError('INVALID_REQUEST')),
      );
      expect(starts, 0);
    });
  });

  group('install-shrink', () {
    ShrinkInstallationPlan plan() => s.parse(s.fixture());
    test('carries the whole validated plan and the confirmation', () async {
      final process = f.FakeHelperProcess(
        f.messages([
          answer('install-shrink', {'installed': true}),
        ]),
      );
      await client(process).installShrink(
        plan(),
        (_, _) {},
        systemsFingerprint: fingerprint,
        uiLanguage: 'tr',
      );
      expect(jsonDecode(process.sent), {
        'protocolVersion': 2,
        'operation': 'install-shrink',
        'disk': '/dev/vda',
        'expectedDevice': snapshot().device.expected,
        'confirmDestructive': true,
        'confirmedPlan': s.fixture()['plan'],
        'confirmedSystemsFingerprint': fingerprint,
        'uiLanguage': 'tr',
      });
    });
    test('copy progress is requested only when listened to', () async {
      final process = f.FakeHelperProcess(
        f.messages([
          answer('install-shrink', {'installed': true}),
        ]),
      );
      await client(process).installShrink(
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
            guarded.installShrink(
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
          ).installShrink(plan(), (_, _) {}, systemsFingerprint: fingerprint),
          throwsA(f.helperError('INVALID_REQUEST')),
        );
        expect(starts, 0);
        for (final payload in [
          {'installed': false},
          {'installed': true, 'x': 1},
          <String, dynamic>{},
        ]) {
          final process = f.FakeHelperProcess(
            f.messages([answer('install-shrink', payload)]),
          );
          await expectLater(
            client(
              process,
            ).installShrink(plan(), (_, _) {}, systemsFingerprint: fingerprint),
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
            answer('install-shrink', {'installed': true}),
          ]),
        );
        await client(process).installShrink(
          plan(),
          (v, _) => seen.add(v),
          systemsFingerprint: fingerprint,
        );
        expect(seen, isNotEmpty);
      },
    );
  });

  test('the backend waits for a shrink admission with ext4/Btrfs facts', () {
    // Systems 30 + table 30 + facts 130 + rows 30 + ESP 40 + proof 30 s.
    expect(
      backendGateTimeout('install-shrink'),
      greaterThan(const Duration(seconds: 290)),
    );
    expect(
      backendGateTimeout('install-shrink'),
      greaterThan(backendGateTimeout('install-replace')),
    );
  });
}
