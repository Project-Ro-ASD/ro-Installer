import 'dart:convert';
import 'dart:io';
import 'package:test/test.dart';
import 'package:ro_installer/services/helper_client.dart';
import 'package:ro_installer/services/helper_protocol.dart';
import 'package:ro_installer/models/approved_full_disk_plan.dart';
import 'package:ro_installer/services/session_report.dart';
import 'package:ro_installer/models/detected_systems.dart';
import 'helper_client_test.dart' as f;

Map<String, dynamic> fixture() =>
    jsonDecode(File('test/fixtures/session_report.json').readAsStringSync())
        as Map<String, dynamic>;
Map<String, dynamic> terminal({bool ok = true}) => {
  'protocolVersion': 2,
  'type': 'result',
  'operation': 'install-full-disk',
  'ok': ok,
  if (ok)
    'installed': true
  else
    'error': {'code': 'INSTALL_FAILED', 'message': 'failure'},
};
Map<String, dynamic> report(dynamic value) => {
  'protocolVersion': 2,
  'type': 'session-report',
  'status': 'available',
  'report': value,
};
final fp = 'ab' * 32;
Map<String, dynamic> systemsResult([Map<String, dynamic> extra = const {}]) => {
  'protocolVersion': 2,
  'type': 'result',
  'operation': 'probe-systems',
  'ok': true,
  'systems': [
    {
      'kind': 'windows',
      'label': 'Windows Boot Manager',
      'disk': '/dev/nvme0n1',
      'partitionNumber': 1,
      'partitionGuid': '8a1b2c3d-0000-4000-8000-0123456789ab',
      'espUuid': 'ABCD-1234',
      'loaderPath': '/EFI/Microsoft/Boot/bootmgfw.efi',
    },
  ],
  'unreadable': [
    {'disk': '/dev/sda', 'partitionNumber': 2},
  ],
  'systemsFingerprint': fp,
  ...extra,
};
void main() {
  test('probeSystems sends the fixed v2 request and parses strictly', () async {
    final process = f.FakeHelperProcess(f.messages([systemsResult()]));
    final value = await HelperClient(
      protocolVersion: 2,
      start: (_, args) async {
        expect(args.last, '--protocol=2');
        return process;
      },
    ).probeSystems();
    expect(jsonDecode(process.sent), {
      'protocolVersion': 2,
      'operation': 'probe-systems',
    });
    expect(value, isA<DetectedSystems>());
    expect(value.fingerprint, fp);
    expect(value.systems.single.espUuid, 'ABCD-1234');
    expect(value.unreadable.single.partitionNumber, 2);
  });
  test('probeSystems refuses v1 and malformed results', () async {
    await expectLater(
      HelperClient(
        start: (_, _) async => throw StateError('must not start'),
      ).probeSystems(),
      throwsA(f.helperError('INVALID_REQUEST')),
    );
    for (final bad in <Map<String, dynamic>>[
      systemsResult({'extra': 1}),
      systemsResult({'systemsFingerprint': 'AB' * 32}),
      systemsResult({'systems': 'x'}),
      (systemsResult()..remove('unreadable')),
    ]) {
      await expectLater(
        HelperClient(
          protocolVersion: 2,
          start: (_, _) async => f.FakeHelperProcess(f.messages([bad])),
        ).probeSystems(),
        throwsA(f.helperError('PROTOCOL_ERROR')),
      );
    }
  });
  test(
    'v2 full-disk install carries the confirmed systems fingerprint',
    () async {
      final process = f.FakeHelperProcess(f.messages([terminal()]));
      await HelperClient(
        protocolVersion: 2,
        start: (_, _) async => process,
      ).installWithReport(f.identity, (_, _) {}, systemsFingerprint: fp);
      expect(jsonDecode(process.sent)['confirmedSystemsFingerprint'], fp);
      for (final bad in <String?>[null, '', 'AB' * 32, 'a' * 63, 'a' * 65]) {
        await expectLater(
          HelperClient(
            protocolVersion: 2,
            start: (_, _) async => throw StateError('must not start'),
          ).installWithReport(f.identity, (_, _) {}, systemsFingerprint: bad),
          throwsA(f.helperError('INVALID_REQUEST')),
        );
      }
      await expectLater(
        HelperClient(
          start: (_, _) async => throw StateError('must not start'),
        ).installWithReport(f.identity, (_, _) {}, systemsFingerprint: fp),
        throwsA(f.helperError('INVALID_REQUEST')),
      );
    },
  );
  test(
    'v2 sends immutable approval; v1 or mismatching disk never launches helper',
    () async {
      final plan = ApprovedFullDiskPlan(f.identity);
      final process = f.FakeHelperProcess(f.messages([terminal()]));
      await HelperClient(
        protocolVersion: 2,
        start: (_, _) async => process,
      ).installWithReport(
        f.identity,
        (_, _) {},
        confirmedPlan: plan,
        systemsFingerprint: fp,
      );
      expect(jsonDecode(process.sent)['confirmedPlan'], plan.json);
      for (final version in [1, 2]) {
        final wrong = DeviceIdentity(
          path: '/dev/vdb',
          majorMinor: '252:16',
          size: f.identity.size,
          diskSequence: 99,
        );
        var starts = 0;
        final client = HelperClient(
          protocolVersion: version,
          start: (_, _) async {
            starts++;
            return process;
          },
        );
        await expectLater(
          client.installWithReport(
            version == 1 ? f.identity : wrong,
            (_, _) {},
            confirmedPlan: plan,
          ),
          throwsA(f.helperError('INVALID_REQUEST')),
        );
        expect(starts, 0);
      }
    },
  );
  test('language allowlist matches the shipped UI catalog', () {
    final catalog =
        jsonDecode(File('assets/i18n/locales.json').readAsStringSync()) as List;
    expect(installerUiLanguages, catalog.map((row) => row['code']).toSet());
  });
  test(
    'v2 sends selected canonical hint and legacy omission stays unchanged',
    () async {
      for (final language in <String?>[null, ...installerUiLanguages]) {
        final process = f.FakeHelperProcess(f.messages([terminal()]));
        final client = HelperClient(
          protocolVersion: 2,
          start: (_, _) async => process,
        );
        await client.installWithReport(
          f.identity,
          (_, _) {},
          uiLanguage: language,
          systemsFingerprint: fp,
        );
        expect(jsonDecode(process.sent), {
          ...f.identity.installRequest,
          'protocolVersion': 2,
          'confirmedSystemsFingerprint': fp,
          'uiLanguage': ?language,
        });
      }
    },
  );
  test('invalid or v1 language hint fails before launching pkexec', () async {
    for (final version in [1, 2]) {
      for (final language in [
        '',
        'TR',
        'en_US.UTF-8',
        'tr;id',
        'tr\n',
        'x' * 9000,
        if (version == 1) 'tr',
      ]) {
        final client = HelperClient(
          protocolVersion: version,
          start: (_, _) async => throw StateError('must not launch'),
        );
        await expectLater(
          client.installWithReport(f.identity, (_, _) {}, uiLanguage: language),
          throwsA(f.helperError('INVALID_REQUEST')),
        );
      }
    }
  });
  test(
    'central report schema rejects secrets wrong types impossible success and oversized values',
    () {
      final valid = fixture();
      expect(SessionReport.parse(valid), isNotNull);
      expect(SessionReport.parse({...valid, 'boot': null}), isNotNull);
      expect(SessionReport.parse(valid)!.json['boot'], {
        'menu': 'hidden',
        'otherSystems': 0,
        'selinuxRelabel': 'done',
        'leftoverCleanup': null,
      });
      for (final invalid in [
        {...valid, 'stdout': 'SECRET_SENTINEL'},
        {...valid, 'remainingResources': true},
        {...valid, 'sessionId': 'SECRET_SENTINEL'},
        {...valid, 'cleanupStatus': 'failed'},
        {...valid, 'primaryError': 'SECRET_SENTINEL'},
        {
          ...valid,
          'boot': {
            'menu': 'auto',
            'otherSystems': 0,
            'selinuxRelabel': null,
            'leftoverCleanup': null,
          },
        },
        {
          ...valid,
          'boot': {'menu': 'hidden', 'otherSystems': 0, 'selinuxRelabel': null},
        },
        {
          ...valid,
          'boot': {
            'menu': 'hidden',
            'otherSystems': 0,
            'selinuxRelabel': null,
            'leftoverCleanup': 'partial',
          },
        },
        {
          ...valid,
          'boot': {
            'menu': 'hidden',
            'otherSystems': 0,
            'selinuxRelabel': 'yes',
            'leftoverCleanup': null,
          },
        },
        {
          ...valid,
          'boot': {
            'menu': 'hidden',
            'otherSystems': '1',
            'selinuxRelabel': null,
            'leftoverCleanup': null,
          },
        },
        {
          ...valid,
          'boot': {
            'menu': 'hidden',
            'otherSystems': 1,
            'selinuxRelabel': null,
            'leftoverCleanup': null,
            'extra': 1,
          },
        },
      ]) {
        expect(SessionReport.parse(invalid), isNull);
      }
    },
  );
  for (final ok in [true, false]) {
    test('v2 safe report is delivered for terminal ok=$ok', () async {
      final process = f.FakeHelperProcess(
        f.messages([report(fixture()), terminal(ok: ok)]),
        status: ok ? 0 : 8,
      );
      final client = HelperClient(
        protocolVersion: 2,
        start: (exe, args) async {
          expect(args.last, '--protocol=2');
          return process;
        },
      );
      final statuses = <String>[];
      final future = client.installWithReport(
        f.identity,
        (_, _) {},
        systemsFingerprint: fp,
        onReport: (r, status) {
          statuses.add(status);
          expect(r, isNotNull);
        },
      );
      if (ok) {
        await future;
      } else {
        await expectLater(future, throwsA(f.helperError('INSTALL_FAILED')));
      }
      expect(statuses, ['available']);
      expect(jsonDecode(process.sent)['protocolVersion'], 2);
    });
  }
  for (final mode in [
    'missing',
    'invalid',
    'duplicate',
    'after-result',
    'progress-after-report',
    'partial',
    'oversized',
    'eof',
    'nonzero',
  ]) {
    test('v2 report/protocol distinction $mode', () async {
      final values = <Map<String, dynamic>>[
        if (mode != 'missing' && mode != 'eof')
          report(
            mode == 'invalid' ? {'password': 'SECRET_SENTINEL'} : fixture(),
          ),
        if (mode == 'duplicate') report(fixture()),
        if (mode == 'progress-after-report')
          {
            'protocolVersion': 2,
            'type': 'progress',
            'stage': 9,
            'progress': 1,
            'messageKey': 'install_stage_cleanup',
          },
        if (mode != 'eof') terminal(),
        if (mode == 'after-result') report(fixture()),
      ];
      Stream<List<int>> stream = f.messages(values);
      if (mode == 'partial') {
        stream = Stream.value(utf8.encode('{"protocolVersion":2'));
      }
      if (mode == 'oversized') stream = Stream.value(List.filled(9000, 120));
      final process = f.FakeHelperProcess(
        stream,
        status: mode == 'nonzero' ? 9 : 0,
      );
      final client = HelperClient(
        protocolVersion: 2,
        start: (_, _) async => process,
      );
      final statuses = <String>[];
      final future = client.installWithReport(
        f.identity,
        (_, _) {},
        systemsFingerprint: fp,
        onReport: (r, status) => statuses.add(status),
      );
      if (const ['missing', 'invalid'].contains(mode)) {
        await future;
        expect(statuses, [mode == 'missing' ? 'unavailable' : 'invalid']);
      } else {
        await expectLater(future, throwsA(isA<HelperException>()));
      }
    });
  }
  test('fragmented v2 JSON and progress validated without downgrade', () async {
    final text =
        '${[
          {'protocolVersion': 2, 'type': 'progress', 'stage': 5, 'progress': 0.5, 'messageKey': 'install_stage_file_copy'},
          report(fixture()),
          terminal(),
        ].map(jsonEncode).join('\n')}\n';
    final client = HelperClient(
      protocolVersion: 2,
      start: (_, _) async => f.FakeHelperProcess(
        Stream.fromIterable(utf8.encode(text).map((b) => [b])),
      ),
    );
    final progress = <double>[];
    await client.installWithReport(
      f.identity,
      (p, _) => progress.add(p),
      systemsFingerprint: fp,
    );
    expect(progress, [0.5]);
  });
  test(
    'v1 still rejects session-report and unknown versions never start helper',
    () async {
      final client = HelperClient(
        start: (_, _) async =>
            f.FakeHelperProcess(f.messages([report(fixture()), terminal()])),
      );
      await expectLater(
        client.install(f.identity, (_, _) {}),
        throwsA(f.helperError('PROTOCOL_ERROR')),
      );
      final unknown = HelperClient(
        protocolVersion: 3,
        start: (_, _) async => throw StateError('must not start'),
      );
      await expectLater(
        unknown.install(f.identity, (_, _) {}),
        throwsA(f.helperError('INVALID_REQUEST')),
      );
    },
  );
}
