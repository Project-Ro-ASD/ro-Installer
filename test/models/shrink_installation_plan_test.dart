import 'dart:convert';
import 'dart:io';
import 'package:test/test.dart';
import 'package:ro_installer/models/approved_manual_plan.dart';
import 'package:ro_installer/models/gpt_disk_snapshot.dart';
import 'package:ro_installer/models/installer_handoff.dart';
import 'package:ro_installer/models/shrink_candidate.dart';
import 'package:ro_installer/models/shrink_installation_plan.dart';

const gib = 1024 * 1024 * 1024;
const mib = 1024 * 1024;

/// Made by the helper's own gpt.shrink_plan for partition 2 of a 128 GiB-style
/// table: with the ESP, without it, and a resumable (already shrunk) volume.
Map<String, dynamic> fixture() =>
    jsonDecode(File('test/fixtures/shrink_plan_v1.json').readAsStringSync())
        as Map<String, dynamic>;
Map<String, dynamic> copy(Object? v) =>
    jsonDecode(jsonEncode(v)) as Map<String, dynamic>;
GptDiskSnapshot snapshotOf(Map<String, dynamic> v) =>
    GptDiskSnapshot.fromJson(v['snapshot']);
ShrinkInstallationPlan parse(Map<String, dynamic> v) =>
    ShrinkInstallationPlan.fromHelper(v['plan'], snapshotOf(v));

/// The ext4 or Btrfs plan for partition 2 of the same table.
Map<String, dynamic> linuxFixture(String fs) => {
  'snapshot': fixture()['snapshot'],
  'plan': (fixture()[fs] as Map<String, dynamic>)['plan'],
};

const linuxTypeGuid = '0fc63daf-8483-4772-8e79-3d69d8477de4';

Map<String, dynamic> row({
  Object? reason,
  bool? shrinkable,
  Object? state = 'clean',
  Map<String, dynamic> changes = const {},
}) {
  final refused = reason != null;
  return {
    'number': 2,
    'sizeBytes': 100 * gib,
    'label': 'Windows é',
    'usedBytes': refused ? null : 30 * gib,
    'system': {'kind': 'windows', 'name': 'Windows 11'},
    'fileSystem': switch (reason) {
      'bitlocker' => null,
      'cannot_shrink' => 'xfs',
      'multi_device' || 'busy_fs' => 'btrfs',
      _ => 'ntfs',
    },
    'shrinkable': shrinkable ?? !refused,
    'reason': reason,
    'state': refused ? null : state,
    'minimumBytes': refused ? null : 35 * gib,
    'keepFloorBytes': refused ? null : 55 * gib,
    'roMinBytes': refused ? null : 42 * gib,
    'roMaxBytes': refused ? null : 45 * gib,
    'roDefaultBytes': refused ? null : 43 * gib,
    'inspectionFingerprint': refused ? null : 'ab' * 32,
    ...changes,
  };
}

void main() {
  group('ShrinkCandidate', () {
    test('a clean row is selectable and typed', () {
      final c = ShrinkCandidate.fromJson(row());
      expect(c.selectable, isTrue);
      expect(c.resumable, isFalse);
      expect(c.state, ShrinkState.clean);
      expect(c.number, 2);
      expect(c.label, 'Windows é');
      expect(c.system!.kind, 'windows');
      expect(c.usedBytes, 30 * gib);
      expect(c.minimumBytes, 35 * gib);
      expect(c.keepFloorBytes, 55 * gib);
      expect(
        [c.roMinBytes, c.roMaxBytes, c.roDefaultBytes],
        [42 * gib, 45 * gib, 43 * gib],
      );
      expect(c.inspectionFingerprint, 'ab' * 32);
      expect(c.fileSystem, 'ntfs');
      expect(c.isNtfs, isTrue);
    });
    test('ext4 and Btrfs rows are offered like NTFS ones', () {
      for (final fs in ['ext4', 'btrfs']) {
        final c = ShrinkCandidate.fromJson(
          row(
            changes: {
              'fileSystem': fs,
              'system': {'kind': 'linux', 'name': 'Ubuntu 24.04'},
            },
          ),
        );
        expect(c.selectable, isTrue);
        expect(c.fileSystem, fs);
        expect(c.isNtfs, isFalse);
      }
      // A busy partition has no signature and no facts.
      final busy = ShrinkCandidate.fromJson(
        row(reason: 'busy', changes: {'fileSystem': null}),
      );
      expect(busy.fileSystem, isNull);
      expect(busy.selectable, isFalse);
    });
    test('the file system must fit the verdict', () {
      for (final bad in <Map<String, dynamic>>[
        (row()..remove('fileSystem')),
        row(changes: {'fileSystem': 'vfat'}),
        row(changes: {'fileSystem': 'NTFS'}),
        row(changes: {'fileSystem': 7}),
        // Only NTFS, ext4 and Btrfs are offered; XFS is exactly cannot_shrink.
        row(changes: {'fileSystem': 'xfs'}),
        row(changes: {'fileSystem': null}),
        row(reason: 'dirty', changes: {'fileSystem': 'xfs'}),
        row(reason: 'cannot_shrink', changes: {'fileSystem': 'ntfs'}),
        row(reason: 'cannot_shrink', changes: {'fileSystem': 'ext4'}),
        // Multi-device and balance refusals belong to Linux file systems.
        row(reason: 'multi_device', changes: {'fileSystem': 'ntfs'}),
        row(reason: 'busy_fs', changes: {'fileSystem': null}),
        row(reason: 'shares_boot_dir', changes: {'fileSystem': null}),
        row(reason: 'shares_boot_dir', changes: {'fileSystem': 'xfs'}),
        // BitLocker hides the file system.
        row(reason: 'bitlocker', changes: {'fileSystem': 'ntfs'}),
      ]) {
        expect(
          () => ShrinkCandidate.fromJson(bad),
          throwsFormatException,
          reason: '$bad',
        );
      }
      // The ESP rule turns any offered file system into shares_boot_dir.
      for (final fs in ['ntfs', 'ext4', 'btrfs']) {
        expect(
          ShrinkCandidate.fromJson(
            row(reason: 'shares_boot_dir', changes: {'fileSystem': fs}),
          ).reason,
          ShrinkReason.sharesBootDir,
        );
      }
    });
    test('a resumable row has one size and may lack usage and system', () {
      final c = ShrinkCandidate.fromJson(
        row(
          state: 'resumable',
          changes: {
            'usedBytes': null,
            'system': null,
            'roMinBytes': 47 * gib,
            'roMaxBytes': 47 * gib,
            'roDefaultBytes': 47 * gib,
          },
        ),
      );
      expect(c.selectable, isTrue);
      expect(c.resumable, isTrue);
    });
    test('every reason of the helper is understood and blocks selection', () {
      const wire = [
        'bitlocker',
        'hibernated',
        'dirty',
        'unreadable',
        'busy',
        'live',
        'too_small',
        'no_slot',
        'two_esps',
        'cannot_shrink',
        'multi_device',
        'busy_fs',
        'shares_boot_dir',
      ];
      expect(ShrinkReason.values.map((r) => r.wire), wire);
      for (final reason in wire) {
        final c = ShrinkCandidate.fromJson(row(reason: reason));
        expect(c.selectable, isFalse, reason: reason);
        expect(c.reason!.wire, reason);
        expect(c.state, isNull);
      }
      // A refusal after the volume was measured keeps what was measured.
      final late = ShrinkCandidate.fromJson(
        row(changes: {'reason': 'too_small', 'shrinkable': false}),
      );
      expect(late.selectable, isFalse);
      expect(late.state, ShrinkState.clean);
    });
    test('unknown reason or state, bad verdicts and bad shapes fail', () {
      for (final bad in <Map<String, dynamic>>[
        row(reason: 'encrypted'),
        row(reason: 'Busy'),
        row(reason: 'busy', shrinkable: true),
        row(shrinkable: false),
        row(state: 'dirty'),
        row(state: 'Clean'),
        {...row(), 'extra': 1},
        (row()..remove('state')),
        {...row(), 'number': 0},
        {...row(), 'sizeBytes': '1'},
        {...row(), 'usedBytes': -1},
        {...row(), 'label': 'a' * 25},
        {...row(), 'label': 'tab\t'},
        {...row(), 'inspectionFingerprint': 'AB' * 32},
        {...row(), 'inspectionFingerprint': 'ab' * 31},
        {
          ...row(),
          'system': {'kind': 'mac', 'name': 'x'},
        },
        {
          ...row(),
          'system': {'kind': 'linux'},
        },
        // An offered row must be complete and consistent.
        row(changes: {'state': null}),
        row(changes: {'inspectionFingerprint': null}),
        row(changes: {'roDefaultBytes': null}),
        row(changes: {'usedBytes': null}),
        row(changes: {'roMinBytes': 46 * gib}),
        row(changes: {'roDefaultBytes': 46 * gib}),
        row(changes: {'roDefaultBytes': 43 * gib + 1}),
        row(changes: {'keepFloorBytes': 55 * gib + 1}),
        row(changes: {'keepFloorBytes': 30 * gib}),
        row(changes: {'roMaxBytes': 100 * gib}),
        row(
          state: 'resumable',
          changes: {'roMinBytes': 42 * gib, 'roMaxBytes': 45 * gib},
        ),
      ]) {
        expect(
          () => ShrinkCandidate.fromJson(bad),
          throwsFormatException,
          reason: '$bad',
        );
      }
    });
    test('clampRoBytes aligns to 1 MiB and stays in bounds', () {
      final c = ShrinkCandidate.fromJson(row());
      expect(clampRoBytes(c, 43 * gib + 5), 43 * gib);
      expect(clampRoBytes(c, 43 * gib + mib + 1), 43 * gib + mib);
      expect(clampRoBytes(c, 0), 42 * gib);
      expect(clampRoBytes(c, -5), 42 * gib);
      expect(clampRoBytes(c, 42 * gib - 1), 42 * gib);
      expect(clampRoBytes(c, 45 * gib), 45 * gib);
      expect(clampRoBytes(c, 900 * gib), 45 * gib);
      final resumed = ShrinkCandidate.fromJson(
        row(
          state: 'resumable',
          changes: {
            'roMinBytes': 47 * gib + 512,
            'roMaxBytes': 47 * gib + 512,
            'roDefaultBytes': 47 * gib + 512,
          },
        ),
      );
      expect(clampRoBytes(resumed, 1), 47 * gib + 512);
      expect(clampRoBytes(resumed, 90 * gib), 47 * gib + 512);
      final refused = ShrinkCandidate.fromJson(row(reason: 'dirty'));
      expect(() => clampRoBytes(refused, gib), throwsArgumentError);
    });
  });

  group('ShrinkCandidates', () {
    final snapshot = snapshotOf(fixture());
    Map<String, dynamic> r2({Map<String, dynamic> changes = const {}}) => row(
      changes: {
        'sizeBytes': 166721536 * 512,
        'minimumBytes': 10 * gib,
        'keepFloorBytes': 30 * gib,
        'roMinBytes': 42 * gib,
        'roMaxBytes': 49 * gib,
        'roDefaultBytes': 45 * gib,
        ...changes,
      },
    );
    final esp = {
      'number': 1,
      'sizeBytes': 512 * mib,
      'budget': {'availableBytes': 400000000, 'requiredBytes': 300000000},
    };
    test('lists a subset of the basic-data entries in slot order', () {
      final v = ShrinkCandidates.fromJson([r2()], esp, null, snapshot);
      expect(v.candidates.map((c) => c.number), [2]);
      expect(v.candidate(2)!.selectable, isTrue);
      expect(v.candidate(7), isNull);
      expect(v.esp!.number, 1);
      expect(v.espReason, isNull);
      expect(
        ShrinkCandidates.fromJson(const [], esp, null, snapshot).candidates,
        isEmpty,
      );
    });
    test(
      'rows that are not NTFS-capable entries, or are out of order, fail',
      () {
        for (final bad in <List<Object?>>[
          [
            r2(changes: {'number': 1}),
          ],
          [
            r2(changes: {'number': 9}),
          ],
          [
            r2(changes: {'sizeBytes': 5 * gib}),
          ],
          [r2(), r2()],
          [
            r2(changes: {'number': 7, 'sizeBytes': 21471232 * 512}),
            r2(),
          ],
        ]) {
          expect(
            () => ShrinkCandidates.fromJson(bad, esp, null, snapshot),
            throwsFormatException,
            reason: '$bad',
          );
        }
        expect(
          () => ShrinkCandidates.fromJson('x', esp, null, snapshot),
          throwsFormatException,
        );
      },
    );
    test('Linux file system entries hold ext4 and Btrfs rows only', () {
      final linux = copy(fixture());
      partitionOf(linux, 7)['typeGuid'] = linuxTypeGuid;
      final table = snapshotOf(linux);
      Map<String, dynamic> r7(String? fs, {String? reason}) => row(
        reason: reason,
        changes: {
          'number': 7,
          'sizeBytes': (356515839 - 335544320 + 1) * 512,
          'fileSystem': fs,
          'system': null,
        },
      );
      for (final fs in ['ext4', 'btrfs']) {
        final v = ShrinkCandidates.fromJson(
          [r2(), r7(fs, reason: 'too_small')],
          esp,
          null,
          table,
        );
        expect(v.candidate(7)!.fileSystem, fs);
      }
      expect(
        ShrinkCandidates.fromJson(
          [r7('xfs', reason: 'cannot_shrink')],
          esp,
          null,
          table,
        ).candidate(7)!.reason,
        ShrinkReason.cannotShrink,
      );
      expect(
        ShrinkCandidates.fromJson(
          [r7(null, reason: 'busy')],
          esp,
          null,
          table,
        ).candidate(7)!.fileSystem,
        isNull,
      );
      // NTFS and BitLocker live in basic data entries only.
      for (final bad in [
        r7('ntfs', reason: 'too_small'),
        r7(null, reason: 'bitlocker'),
      ]) {
        expect(
          () => ShrinkCandidates.fromJson([bad], esp, null, table),
          throwsFormatException,
          reason: '$bad',
        );
      }
    });
    test('the ESP description follows the table', () {
      expect(
        () => ShrinkCandidates.fromJson([r2()], null, null, snapshot),
        throwsFormatException,
      );
      expect(
        () => ShrinkCandidates.fromJson([r2()], esp, 'two_esps', snapshot),
        throwsFormatException,
      );
      expect(
        () => ShrinkCandidates.fromJson(
          [r2()],
          {...esp, 'number': 7},
          null,
          snapshot,
        ),
        throwsFormatException,
      );
    });
  });

  group('ShrinkInstallationPlan', () {
    test('parses the helper plan with an existing ESP', () {
      final plan = parse(fixture());
      expect(plan.shrunk.number, 2);
      expect(plan.shrunk.resume, isFalse);
      expect(plan.shrunk.newEndSector, 73400319);
      expect(plan.shrunk.oldEndSector, 167772159);
      expect(plan.shrunk.targetBytes, 37043044352);
      expect(plan.manual.shrunk, same(plan.shrunk));
      expect(plan.manual.esp.isNew, isFalse);
      expect(plan.manual.esp.number, 1);
      expect(plan.manual.boot.number, 3);
      expect(plan.manual.root.number, 4);
      expect(plan.manual.root.endSector, 167772159);
      expect(plan.manual.untouchedPartitions.map((p) => p.number), [7]);
      expect(plan.json, fixture()['plan']);
    });
    test('without an ESP the freed tail starts with a new one', () {
      final v = fixture()['noEsp'] as Map<String, dynamic>;
      final plan = parse(v);
      expect(plan.manual.esp.isNew, isTrue);
      expect(
        plan.manual.esp.endSector - plan.manual.esp.startSector + 1,
        512 * mib ~/ 512,
      );
      expect(
        plan.manual.esp.startSector,
        greaterThan(plan.shrunk.newEndSector),
      );
      expect(plan.json, v['plan']);
    });
    test('ext4 and Btrfs plans carry their file system', () {
      expect(parse(fixture()).shrunk.fileSystem, 'ntfs');
      expect(parse(fixture()).shrunk.isNtfs, isTrue);
      for (final fs in ['ext4', 'btrfs']) {
        final v = linuxFixture(fs);
        final plan = parse(v);
        expect(plan.shrunk.fileSystem, fs);
        expect(plan.shrunk.isNtfs, isFalse);
        expect(plan.json, v['plan']);
        // A Linux file system entry may be shrunk too.
        final typed = copy(v);
        partitionOf(typed, 2)['typeGuid'] = linuxTypeGuid;
        expect(parse(typed).shrunk.fileSystem, fs);
      }
    });
    test('a resumable volume is accepted with its fixed size', () {
      final plan = parse(fixture()['resume'] as Map<String, dynamic>);
      expect(plan.shrunk.resume, isTrue);
      expect(plan.shrunk.targetBytes % mib, 0);
    });
    test('any deviation from the canonical plan is refused', () {
      for (final key in ['noEsp', 'resume', null]) {
        final base = key == null
            ? fixture()
            : fixture()[key] as Map<String, dynamic>;
        final mutations = <String, void Function(Map<String, dynamic>)>{
          'extra key': (p) => p['extra'] = 1,
          'missing shrunk': (p) => p.remove('shrunk'),
          'replace mode': (p) => p['mode'] = 'replace',
          'manual mode': (p) => p['mode'] = 'manual',
          'replaced key': (p) => p['replaced'] = {'number': 2},
          'layout version': (p) => p['layoutVersion'] = 3,
          'fingerprint': (p) => p['tableFingerprint'] = 'b' * 64,
          'shrunk extra': (p) => p['shrunk']['extra'] = 1,
          'shrunk number': (p) => p['shrunk']['number'] = 7,
          'shrunk guid': (p) => p['shrunk']['partitionGuid'] =
              '44444444-4444-4444-4444-444444444444',
          'shrunk start': (p) => p['shrunk']['startSector'] += 2048,
          'old end': (p) => p['shrunk']['oldEndSector'] -= 2048,
          'new end moves': (p) => p['shrunk']['newEndSector'] -= 2048,
          'target moves': (p) => p['shrunk']['targetBytes'] += mib,
          'target odd': (p) => p['shrunk']['targetBytes'] += 512,
          'resume flips': (p) => p['shrunk']['resume'] = !p['shrunk']['resume'],
          'resume text': (p) => p['shrunk']['resume'] = 'false',
          'ro bytes': (p) => p['shrunk']['roBytes'] += 4 * mib,
          'fingerprint short': (p) =>
              p['shrunk']['inspectionFingerprint'] = 'ab' * 31,
          'root starts early': (p) => p['root']['startSector'] -= 2048,
          'root ends late': (p) => p['root']['endSector'] += 2048,
          'boot moves': (p) {
            p['boot']['startSector'] += 2048;
            p['boot']['endSector'] += 2048;
          },
          'root reuses N': (p) => p['root']['number'] = 2,
          'boot formatless': (p) => p['boot']['formatOnInstall'] = false,
          'diskSwap': (p) => p['diskSwap'] = true,
          'no file system': (p) => p['shrunk'].remove('fileSystem'),
          'xfs': (p) => p['shrunk']['fileSystem'] = 'xfs',
          'file system case': (p) => p['shrunk']['fileSystem'] = 'NTFS',
          'file system null': (p) => p['shrunk']['fileSystem'] = null,
        };
        for (final entry in mutations.entries) {
          final v = copy(base);
          // A resume claim cannot be judged from the table alone: the helper
          // compares it, and the client checks it against the row.
          if (key != 'resume' && entry.key == 'resume flips') continue;
          if (key == 'resume' && entry.key == 'ro bytes') continue;
          entry.value(v['plan']);
          expect(
            () => ShrinkInstallationPlan.fromHelper(v['plan'], snapshotOf(v)),
            throwsFormatException,
            reason: '$key ${entry.key}',
          );
        }
      }
    });
    test('a plan outside the freed tail, or in a stale table, is refused', () {
      final v = copy(fixture());
      // The old end must be the snapshot's.
      final stale = copy(v);
      partitionOf(stale, 2)['endSector'] -= 2048;
      expect(
        () => ShrinkInstallationPlan.fromHelper(v['plan'], snapshotOf(stale)),
        throwsFormatException,
      );
      // NTFS N that is not basic data cannot be shrunk.
      final typed = copy(v);
      partitionOf(typed, 2)['typeGuid'] = linuxTypeGuid;
      expect(
        () => ShrinkInstallationPlan.fromHelper(v['plan'], snapshotOf(typed)),
        throwsFormatException,
      );
      // Platform-required entries are never shrunk.
      final required = copy(v);
      partitionOf(required, 2)['attributesHex'] = '0000000000000001';
      expect(
        () =>
            ShrinkInstallationPlan.fromHelper(v['plan'], snapshotOf(required)),
        throwsFormatException,
      );
      // Two ESPs are never resolved here.
      final two = copy(v);
      partitionOf(two, 7)['typeGuid'] = 'c12a7328-f81f-11d2-ba4b-00a0c93ec93b';
      expect(
        () => ShrinkInstallationPlan.fromHelper(v['plan'], snapshotOf(two)),
        throwsFormatException,
      );
    });
  });

  group('ApprovedManualPlan for shrink', () {
    Map<String, dynamic> approval(Map<String, dynamic> v) => {
      'snapshot': v['snapshot'],
      'approval': {
        'intent': v['plan'],
        'allocationGuids': {
          'boot': '66666666-6666-6666-6666-666666666666',
          'root': '77777777-7777-7777-7777-777777777777',
        },
        'preservationFingerprint': 'c' * 64,
        'shrinkDevice': '/dev/vda2',
      },
    };
    test(
      'carries the shrunk partition and its node through the round trip',
      () {
        final plan = ApprovedManualPlan.fromJson(approval(fixture()));
        expect(plan.shrink, isNotNull);
        expect(plan.replace, isNull);
        expect(plan.shrinkDevice, '/dev/vda2');
        expect(plan.newSlots, [3, 4]);
        expect(plan.allocationGuids.keys, ['boot', 'root']);
        expect(plan.approval['intent'], fixture()['plan']);
        expect(plan.approval['shrinkDevice'], '/dev/vda2');
        expect(ApprovedManualPlan.fromJson(plan.json).approval, plan.approval);
      },
    );
    test('an ext4 or Btrfs approval keeps its file system', () {
      for (final fs in ['ext4', 'btrfs']) {
        final plan = ApprovedManualPlan.fromJson(approval(linuxFixture(fs)));
        expect(plan.shrink!.shrunk.fileSystem, fs);
        expect(plan.approval['intent'], linuxFixture(fs)['plan']);
      }
    });
    test('no ESP: three new slots, three allocated identities', () {
      final v = fixture()['noEsp'] as Map<String, dynamic>;
      final a = approval(v);
      (a['approval']['allocationGuids'] as Map)['esp'] =
          '55555555-5555-5555-5555-555555555555';
      final plan = ApprovedManualPlan.fromJson(a);
      expect(plan.newSlots, hasLength(3));
    });
    test('matches only the shrink state', () {
      final plan = ApprovedManualPlan.fromJson(approval(fixture()));
      Map<String, dynamic> state(String method) => {
        'selectedDisk': '/dev/vda',
        'partitionMethod': method,
        'fileSystem': 'btrfs',
        '_approvedManualPlan': plan.json,
      };
      expect(plan.matchesState(state('shrink')), isTrue);
      expect(plan.matchesState(state('replace')), isFalse);
      expect(plan.matchesState(state('manual')), isFalse);
    });
    test('refuses altered ownership and a missing or foreign node', () {
      for (final mutate in <void Function(Map<String, dynamic>)>[
        (a) => a['approval'].remove('shrinkDevice'),
        (a) => a['approval']['shrinkDevice'] = '/dev/vda3',
        (a) => a['approval']['shrinkDevice'] = '/dev/vdb2',
        (a) => a['approval']['shrinkDevice'] = '/dev/vda',
        (a) => a['approval']['shrinkDevice'] = '/dev/disk/by-id/x',
        (a) => a['approval']['shrinkDevice'] = 7,
        (a) => a['approval']['extra'] = 1,
        (a) => a['approval']['allocationGuids']['esp'] =
            '88888888-8888-8888-8888-888888888888',
        (a) => a['approval']['allocationGuids'].remove('root'),
        (a) => a['approval']['allocationGuids']['root'] =
            '33333333-3333-3333-3333-333333333333',
        (a) => a['approval']['preservationFingerprint'] = 'C' * 64,
        (a) => a['approval']['intent']['shrunk']['number'] = 7,
        (a) => a['approval']['intent']['mode'] = 'manual',
        (a) => a['approval']['intent']['shrunk']['fileSystem'] = 'xfs',
        (a) => a['approval']['intent']['shrunk'].remove('fileSystem'),
      ]) {
        final a = approval(copy(fixture()));
        mutate(a);
        expect(() => ApprovedManualPlan.fromJson(a), throwsFormatException);
      }
      // Another mode never takes a shrinkDevice.
      final replace = copy(
        jsonDecode(
          File('test/fixtures/replace_plan_v1.json').readAsStringSync(),
        ),
      );
      final a = {
        'snapshot': replace['snapshot'],
        'approval': {
          'intent': replace['plan'],
          'allocationGuids': {
            'boot': '66666666-6666-6666-6666-666666666666',
            'root': '77777777-7777-7777-7777-777777777777',
          },
          'preservationFingerprint': 'c' * 64,
          'shrinkDevice': '/dev/vda2',
        },
      };
      expect(() => ApprovedManualPlan.fromJson(a), throwsFormatException);
    });
    test('verifies the created layout and N ending where it was told to', () {
      final plan = ApprovedManualPlan.fromJson(approval(fixture()));
      final created = copy(fixture()['snapshot']);
      final parts = (created['partitions'] as List)
          .cast<Map<String, dynamic>>();
      parts.firstWhere((p) => p['number'] == 2)['endSector'] =
          plan.shrink!.shrunk.newEndSector;
      for (final b in [plan.plan.boot, plan.plan.root]) {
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
        (a, b) => (a['startSector'] as int).compareTo(b['startSector'] as int),
      );
      created['tableFingerprint'] = 'd' * 64;
      final layout = plan.verifyCreated(
        GptDiskSnapshot.fromJson(created),
        'c' * 64,
      );
      expect(layout.rootPath, '/dev/vda4');
      expect(layout.bootPath, '/dev/vda3');
      expect(layout.espPath, '/dev/vda1');
      expect(layout.reusesEsp, isTrue);
      // N still at its old size, or ending elsewhere, is not the result.
      for (final end in [plan.shrink!.shrunk.oldEndSector, 73400000]) {
        final bad = copy(created);
        (bad['partitions'] as List).firstWhere(
          (p) => p['number'] == 2,
        )['endSector'] = end;
        expect(
          () => plan.verifyCreated(GptDiskSnapshot.fromJson(bad), 'c' * 64),
          throwsFormatException,
        );
      }
      // N's identity may not change either.
      final guid = copy(created);
      (guid['partitions'] as List).firstWhere(
        (p) => p['number'] == 2,
      )['partitionGuid'] = '99999999-9999-9999-9999-999999999999';
      expect(
        () => plan.verifyCreated(GptDiskSnapshot.fromJson(guid), 'c' * 64),
        throwsFormatException,
      );
      expect(
        () => plan.verifyCreated(GptDiskSnapshot.fromJson(created), 'e' * 64),
        throwsFormatException,
      );
    });
  });

  test('the handoff accepts shrink and still rejects unknown modes', () {
    final seed = installerSeed('tr');
    expect(
      isValidInstallerHandoff(
        seed,
        installMetadata(mode: 'shrink'),
        expectedMode: 'shrink',
      ),
      isTrue,
    );
    expect(
      isValidInstallerHandoff(
        seed,
        installMetadata(mode: 'shrink'),
        expectedMode: 'replace',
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

Map<String, dynamic> partitionOf(Map<String, dynamic> v, int number) =>
    (v['snapshot']['partitions'] as List)
        .cast<Map<String, dynamic>>()
        .firstWhere((p) => p['number'] == number);
