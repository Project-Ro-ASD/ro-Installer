import 'dart:convert';
import 'dart:io';
import 'package:test/test.dart';
import 'package:ro_installer/models/gpt_disk_snapshot.dart';
import 'package:ro_installer/models/manual_plan_v2.dart';
import 'package:ro_installer/models/manual_v2_luks.dart';
import 'package:ro_installer/models/manual_v2_validation.dart';
import 'package:ro_installer/services/helper_client.dart';
import 'package:ro_installer/services/helper_protocol.dart';
import 'helper_client_test.dart' as f;
import 'manual_v2_helper_client_test.dart' as h;

const fingerprint =
    'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';

List<Object?> fixtureOps() =>
    (jsonDecode(
              File(
                'test/fixtures/manual_installation_plan_v2.json',
              ).readAsStringSync(),
            )
            as Map<String, dynamic>)['operations']
        as List<Object?>;

Map<String, dynamic> create(int start, int size, String fs, String? mount) => {
  'kind': 'create',
  'startMiB': start,
  'sizeMiB': size,
  'fileSystem': fs,
  'mountPoint': mount,
  'label': null,
  'mountOptions': <String>[],
  'gptName': null,
  'flags': fs == 'vfat' ? ['esp'] : <String>[],
  'reservedPercent': fs == 'ext4' ? 5 : null,
};

List<Map<String, dynamic>> newTableOps() => [
  create(1, 600, 'vfat', '/boot/efi'),
  create(601, 1024, 'ext4', '/boot'),
  create(1625, 40960, 'btrfs', '/'),
];

ManualPlanV2 plan({bool newTable = false, Object? snapshot}) =>
    ManualPlanV2.build(
      snapshot: snapshot ?? h.v2Snapshot(),
      request: {
        'schemaVersion': 2,
        'mode': 'manual',
        'newTable': newTable,
        'operations': newTable ? newTableOps() : fixtureOps(),
      },
    );

Map<String, dynamic> answer(
  ManualPlanV2 p, [
  List<Object?> erased = const [],
  Object? reusesEspFedora = false,
]) => h.response('validate-manual-plan', {
  'plan': p.intentJson,
  'erasedSystems': erased,
  'reusesEspFedora': reusesEspFedora,
});

Future<ManualV2Validation> validate(
  ManualPlanV2 p,
  Map<String, dynamic> reply, {
  bool erase = false,
  f.FakeHelperProcess? process,
}) => h
    .client(process ?? f.FakeHelperProcess(f.messages([reply])))
    .validateManualPlanV2(
      p,
      systemsFingerprint: fingerprint,
      eraseSystems: erase,
    );

void main() {
  test(
    'validate-manual-plan v2 sends the canonical request and reads the plan',
    () async {
      final p = plan();
      final process = f.FakeHelperProcess(f.messages([answer(p)]));
      final result = await validate(p, answer(p), process: process);
      expect(result.plan, same(p));
      expect(result.erasedSystems, isEmpty);
      expect(jsonDecode(process.sent), {
        'protocolVersion': 2,
        'operation': 'validate-manual-plan',
        'disk': '/dev/vda',
        'expectedDevice': p.snapshot.device.expected,
        'tableFingerprint': p.snapshot.tableFingerprint,
        'systemsFingerprint': fingerprint,
        'manual': p.request.json,
        'eraseSystems': false,
      });
    },
  );

  test('a plan frame above the v1 line limit is read', () async {
    final big = ManualPlanV2.build(
      snapshot: h.v2Snapshot(extra: 50),
      request: {
        'schemaVersion': 2,
        'mode': 'manual',
        'newTable': true,
        'operations': [
          ...newTableOps(),
          for (var i = 0; i < 40; i++)
            {
              ...create(50000 + i * 700, 600, 'ext4', '/data$i'),
              'gptName': 'n' * 36,
              'label': 'l' * 16,
            },
        ],
      },
    );
    final frame = jsonEncode(
      answer(big, [
        for (final p in big.removed) {'number': p.number, 'kind': 'unknown'},
      ]),
    );
    expect(utf8.encode(frame).length, greaterThan(helperLineLimit));
    final result = await validate(
      big,
      answer(big, [
        for (final p in big.removed) {'number': p.number, 'kind': 'unknown'},
      ]),
      erase: true,
    );
    expect(result.erasedSystems, hasLength(big.removed.length));
  });

  test(
    'erased systems only under a confirmed new table, sorted, known slots',
    () async {
      final wipe = plan(newTable: true);
      // Task 4b F1: LUKS / BitLocker come back as 'encrypted'.
      final erased = [
        {'number': 1, 'kind': 'windows'},
        {'number': 2, 'kind': 'encrypted'},
        {'number': 3, 'kind': 'unknown'},
        {'number': 3, 'kind': 'windows'},
      ];
      final result = await validate(wipe, answer(wipe, erased), erase: true);
      expect([for (final e in result.erasedSystems) e.json], erased);
      for (final (bad, erase) in [
        (erased, false),
        (erased.reversed.toList(), true),
        ([erased[0], erased[0]], true),
        (
          [
            {'number': 9, 'kind': 'windows'},
          ],
          true,
        ),
        (
          [
            {'number': 0, 'kind': 'unknown'},
          ],
          true,
        ),
        (
          [
            {'number': 1, 'kind': 'mac'},
          ],
          true,
        ),
        (
          [
            {'number': 1, 'kind': 'windows', 'x': 1},
          ],
          true,
        ),
      ]) {
        await expectLater(
          validate(wipe, answer(wipe, bad), erase: erase),
          throwsA(f.helperError('PROTOCOL_ERROR')),
          reason: jsonEncode(bad),
        );
      }
      // Without a GPT: the whole disk (0, when not blank) and the kernel's partitions.
      final other = {
        'schemaVersion': 2,
        'partitionTable': 'other',
        'device': h.v2Snapshot()['device'],
        'logicalSectorBytes': 512,
        'tableFingerprint': 'c' * 64,
        'partitions': <Object>[],
        'reason': 'mbr',
        'kernelPartitions': [
          [1, 1048576, 104857600],
        ],
        'signature': null,
      };
      final mbr = plan(newTable: true, snapshot: other);
      expect(mbr.snapshot, isA<OtherDiskSnapshot>());
      final both = [
        {'number': 0, 'kind': 'unknown'},
        {'number': 1, 'kind': 'windows'},
      ];
      expect(
        (await validate(mbr, answer(mbr, both), erase: true)).erasedSystems,
        hasLength(2),
      );
    },
  );

  test(
    'an existing table erases the OS partitions it deletes or formats, once confirmed',
    () async {
      // Task 3b: the old-Linux root / Windows C: rows the confirmation dialog lists.
      ManualPlanV2 existing(List<Object?> ops) => ManualPlanV2.build(
        snapshot: h.v2Snapshot(),
        request: {
          'schemaVersion': 2,
          'mode': 'manual',
          'newTable': false,
          'operations': ops,
        },
      );
      final ops = fixtureOps();
      final deleted = existing([
        ops[0],
        {'kind': 'delete', 'number': 3},
        ...ops.skip(2),
      ]);
      final formatted = existing([
        ops[0],
        {...create(0, 1, 'btrfs', '/'), 'kind': 'format', 'number': 3}
          ..remove('startMiB')
          ..remove('sizeMiB'),
      ]);
      for (final p in [deleted, formatted]) {
        final erased = [
          {'number': 3, 'kind': 'windows'},
        ];
        final process = f.FakeHelperProcess(f.messages([answer(p, erased)]));
        final result = await validate(
          p,
          answer(p, erased),
          erase: true,
          process: process,
        );
        expect([for (final e in result.erasedSystems) e.number], [3]);
        expect(result.erasedSystems.single.kind, 'windows');
        expect(jsonDecode(process.sent)['eraseSystems'], isTrue);
        for (final (bad, erase) in [
          (erased, false),
          (<Object?>[], true),
          (
            [
              {'number': 1, 'kind': 'windows'},
            ],
            true,
          ),
          (
            [
              {'number': 2, 'kind': 'windows'},
            ],
            true,
          ),
        ]) {
          await expectLater(
            validate(p, answer(p, bad), erase: erase),
            throwsA(f.helperError('PROTOCOL_ERROR')),
            reason: jsonEncode(bad),
          );
        }
      }
      // A confirmation with nothing erased is never answered (nothing_to_erase).
      final wipe = plan(newTable: true);
      await expectLater(
        validate(wipe, answer(wipe), erase: true),
        throwsA(f.helperError('PROTOCOL_ERROR')),
      );
    },
  );

  test('D2: the kept ESP\'s EFI/fedora reuse verdict is read', () async {
    final ops = fixtureOps();
    final formatted = ManualPlanV2.build(
      snapshot: h.v2Snapshot(),
      request: {
        'schemaVersion': 2,
        'mode': 'manual',
        'newTable': false,
        'operations': [
          ops[0],
          {...create(0, 1, 'btrfs', '/'), 'kind': 'format', 'number': 3}
            ..remove('startMiB')
            ..remove('sizeMiB'),
        ],
      },
    );
    final erased = [
      {'number': 3, 'kind': 'linux'},
    ];
    final yes = await validate(
      formatted,
      answer(formatted, erased, true),
      erase: true,
    );
    expect(yes.reusesEspFedora, isTrue);
    expect(
      (await validate(
        formatted,
        answer(formatted, erased),
        erase: true,
      )).reusesEspFedora,
      isFalse,
    );
    final wipe = plan(newTable: true);
    final freshEsp = ManualPlanV2.build(
      snapshot: h.v2Snapshot(),
      request: {
        'schemaVersion': 2,
        'mode': 'manual',
        'newTable': false,
        'operations': [
          {...create(0, 1, 'vfat', '/boot/efi'), 'kind': 'format', 'number': 1}
            ..remove('startMiB')
            ..remove('sizeMiB'),
          {...create(0, 1, 'btrfs', '/'), 'kind': 'format', 'number': 3}
            ..remove('startMiB')
            ..remove('sizeMiB'),
        ],
      },
    );
    for (final (p, bad, erase, reason) in [
      (freshEsp, answer(freshEsp, erased, true), true, 'formatted ESP'),
      (formatted, answer(formatted, erased, 1), true, 'not a bool'),
      (formatted, answer(formatted, erased, null), true, 'null'),
      (
        formatted,
        answer(formatted, erased)..remove('reusesEspFedora'),
        true,
        'missing',
      ),
      // Only for a system the plan erases, on an existing table, with a kept ESP.
      (plan(), answer(plan(), const [], true), false, 'nothing erased'),
      (
        wipe,
        answer(wipe, [
          {'number': 1, 'kind': 'linux'},
        ], true),
        true,
        'new table',
      ),
    ]) {
      await expectLater(
        validate(p, bad, erase: erase),
        throwsA(f.helperError('PROTOCOL_ERROR')),
        reason: reason,
      );
    }
  });

  test('a plan other than the proposed one is a protocol error', () async {
    final p = plan();
    final wrong = Map<String, dynamic>.of(p.intentJson)
      ..['tableFingerprint'] = 'b' * 64;
    for (final reply in [
      h.response('validate-manual-plan', {'plan': wrong, 'erasedSystems': []}),
      h.response('validate-manual-plan', {'plan': p.intentJson}),
      h.response('validate-manual-plan', {
        'plan': p.intentJson,
        'erasedSystems': [],
        'extra': 1,
      }),
    ]) {
      await expectLater(
        validate(p, reply),
        throwsA(f.helperError('PROTOCOL_ERROR')),
      );
    }
  });

  test('requests that are never sent', () async {
    final noStart = HelperClient(
      protocolVersion: 2,
      start: (_, _) async => throw StateError('must not start'),
    );
    await expectLater(
      noStart.validateManualPlanV2(plan(), systemsFingerprint: 'x'),
      throwsA(f.helperError('INVALID_REQUEST')),
    );
    await expectLater(
      HelperClient(
        protocolVersion: 1,
        start: (_, _) async => throw StateError('must not start'),
      ).validateManualPlanV2(plan(), systemsFingerprint: fingerprint),
      throwsA(f.helperError('INVALID_REQUEST')),
    );
  });

  test('refusals carry their rule and partition', () async {
    final reply = {
      ...f.result('validate-manual-plan'),
      'protocolVersion': 2,
      'ok': false,
      'error': {
        'code': 'INVALID_REQUEST',
        'message': 'Manual plan refused: other_os 3',
      },
    }..remove('type');
    reply['type'] = 'result';
    try {
      await validate(plan(), reply);
      fail('refusal expected');
    } on HelperException catch (error) {
      final refusal = ManualV2Refusal.parse(error.code, error.message)!;
      expect(
        (refusal.code, refusal.number, refusal.planError),
        ('other_os', 3, false),
      );
    }
    final whole = ManualV2Refusal.parse(
      'INVALID_REQUEST',
      'Manual plan refused: erase_systems',
    )!;
    expect((whole.code, whole.number), ('erase_systems', null));
    final invalid = ManualV2Refusal.parse(
      'INVALID_REQUEST',
      'Manual plan invalid: overlap',
    )!;
    expect((invalid.code, invalid.planError), ('overlap', true));
    for (final (code, message) in [
      ('DEVICE_CHANGED', 'Manual plan refused: busy 2'),
      ('INVALID_REQUEST', 'Manual plan refused: unheard_of 2'),
      ('INVALID_REQUEST', 'Manual plan refused: busy 9999'),
      ('INVALID_REQUEST', 'Manual plan refused: busy 02'),
      ('INVALID_REQUEST', 'Manual v2 installation is not yet supported.'),
      ('INVALID_REQUEST', null),
    ]) {
      expect(ManualV2Refusal.parse(code, message), isNull, reason: message);
    }
  });

  test(
    'Python and Dart share the refusal codes and other-disk reasons',
    () async {
      final process = await Process.run('python3', [
        '-I',
        '-B',
        'test/scripts/manual_plan_v2_parity.py',
        '--refusals',
      ]);
      expect(process.exitCode, 0, reason: '${process.stderr}');
      expect(jsonDecode(process.stdout as String), {
        'refusals': manualV2Refusals,
        'otherReasons': OtherDiskSnapshot.reasons,
      });
    },
  );

  test('Phase 2a / F: the passphrase follows the request as its own frame '
      'and never appears in the request; the frame is zeroed', () async {
    const secret = 'Correct-Horse 42';
    ManualPlanV2 encrypted() => ManualPlanV2.build(
      snapshot: h.v2Snapshot(),
      request: {
        'schemaVersion': 2,
        'mode': 'manual',
        'newTable': true,
        'operations': [
          for (final o in newTableOps())
            o['mountPoint'] == '/' ? {...o, 'encrypt': true} : o,
        ],
      },
    );
    final p = encrypted();
    final process = f.FakeHelperProcess(
      f.messages([
        h.response('install-manual', {'installed': true}),
      ]),
    );
    final passphrase = LuksPassphrase.fromText(secret);
    final frames = <List<int>>[];
    await h
        .client(process)
        .installManualV2(
          p,
          (_, _) {},
          systemsFingerprint: fingerprint,
          confirmedErasedSystems: const [],
          confirmedReusesEspFedora: false,
          passphrase: passphrase,
        );
    frames.addAll(process.sentBytes);
    expect(frames, [
      [0x1e, ...secret.codeUnits, 0x0a],
    ]);
    expect(process.bytesAfterClose, isFalse);
    expect(process.sentBuffers.single.every((b) => b == 0), isTrue);
    // Review 3: the selection's own buffer is zeroed before the helper runs.
    expect(passphrase.disposed, isTrue);
    expect(process.sent, isNot(contains(secret)));
    expect(jsonDecode(process.sent)['manual'], p.request.json);
    expect(passphrase.toString(), isNot(contains(secret)));
    // Refused before any process: no passphrase for an encrypted plan, a
    // passphrase for a plain one, a disposed one.
    final disposed = LuksPassphrase.fromText(secret)..dispose();
    for (final (plan, key) in [
      (encrypted(), null),
      (plan(newTable: true), LuksPassphrase.fromText(secret)),
      (encrypted(), disposed),
    ]) {
      var started = false;
      await expectLater(
        HelperClient(
          protocolVersion: 2,
          start: (_, _) async {
            started = true;
            throw StateError('never');
          },
        ).installManualV2(
          plan,
          (_, _) {},
          systemsFingerprint: fingerprint,
          confirmedErasedSystems: const [],
          confirmedReusesEspFedora: false,
          passphrase: key,
        ),
        throwsA(
          isA<HelperException>().having(
            (e) => e.code,
            'code',
            'INVALID_REQUEST',
          ),
        ),
      );
      expect(started, isFalse);
    }
    expect(() => LuksPassphrase.fromText('short'), throwsFormatException);
    expect(() => LuksPassphrase.fromText('şifreşifre'), throwsFormatException);
    expect(() => LuksPassphrase.fromText('tab\there12'), throwsFormatException);
    final frame = LuksPassphrase.fromText(secret).frame();
    expect(frame.first, 0x1e);
  });

  test(
    'install-manual v2 sends the canonical request (Task 8 entry)',
    () async {
      // Task 4b F2: the install confirms the exact erasedSystems list the
      // dialog showed (was: eraseSystems true/false).
      final p = plan(newTable: true);
      const shown = [
        ManualV2ErasedSystem(1, 'windows'),
        ManualV2ErasedSystem(2, 'encrypted'),
        ManualV2ErasedSystem(3, 'windows'),
      ];
      final process = f.FakeHelperProcess(
        f.messages([
          h.response('install-manual', {'installed': true}),
        ]),
      );
      await h
          .client(process)
          .installManualV2(
            p,
            (_, _) {},
            systemsFingerprint: fingerprint,
            confirmedErasedSystems: shown,
            confirmedReusesEspFedora: false,
            uiLanguage: 'tr',
          );
      expect(jsonDecode(process.sent), {
        'protocolVersion': 2,
        'operation': 'install-manual',
        'disk': p.snapshot.device.path,
        'expectedDevice': p.snapshot.device.expected,
        'confirmDestructive': true,
        'confirmedSystemsFingerprint': fingerprint,
        'tableFingerprint': p.snapshot.tableFingerprint,
        'manual': p.request.json,
        'confirmedErasedSystems': [
          {'number': 1, 'kind': 'windows'},
          {'number': 2, 'kind': 'encrypted'},
          {'number': 3, 'kind': 'windows'},
        ],
        'confirmedReusesEspFedora': false,
        'uiLanguage': 'tr',
      });
      final empty = f.FakeHelperProcess(
        f.messages([
          h.response('install-manual', {'installed': true}),
        ]),
      );
      await h
          .client(empty)
          .installManualV2(
            plan(),
            (_, _) {},
            systemsFingerprint: fingerprint,
            confirmedErasedSystems: const [],
            confirmedReusesEspFedora: false,
          );
      expect(jsonDecode(empty.sent)['confirmedErasedSystems'], isEmpty);
      // D2 review: the EFI/fedora verdict the Summary showed travels too.
      final reused = f.FakeHelperProcess(
        f.messages([
          h.response('install-manual', {'installed': true}),
        ]),
      );
      await h
          .client(reused)
          .installManualV2(
            plan(),
            (_, _) {},
            systemsFingerprint: fingerprint,
            confirmedErasedSystems: const [ManualV2ErasedSystem(3, 'linux')],
            confirmedReusesEspFedora: true,
          );
      expect(jsonDecode(reused.sent)['confirmedReusesEspFedora'], isTrue);
      // Never sent: the verdict without an erased system, or on a new table.
      for (final (p, erased) in [
        (plan(), const <ManualV2ErasedSystem>[]),
        (p, shown),
      ]) {
        final idle = f.FakeHelperProcess(f.messages([]));
        await expectLater(
          h
              .client(idle)
              .installManualV2(
                p,
                (_, _) {},
                systemsFingerprint: fingerprint,
                confirmedErasedSystems: erased,
                confirmedReusesEspFedora: true,
              ),
          throwsA(f.helperError('INVALID_REQUEST')),
        );
        expect(idle.sent, isEmpty);
      }
      // Never sent: a bad fingerprint, or a list the helper could not have
      // answered (unsorted, repeated, unknown kind, out of range, too long).
      for (final (systems, erased) in [
        ('x', const <ManualV2ErasedSystem>[]),
        (fingerprint, [shown[1], shown[0]]),
        (fingerprint, [shown[0], shown[0]]),
        (fingerprint, const [ManualV2ErasedSystem(1, 'mac')]),
        (fingerprint, const [ManualV2ErasedSystem(-1, 'linux')]),
        (fingerprint, const [ManualV2ErasedSystem(4097, 'linux')]),
        (
          fingerprint,
          [for (var n = 0; n < 130; n++) ManualV2ErasedSystem(n, 'linux')],
        ),
      ]) {
        final idle = f.FakeHelperProcess(f.messages([]));
        await expectLater(
          h
              .client(idle)
              .installManualV2(
                p,
                (_, _) {},
                systemsFingerprint: systems,
                confirmedErasedSystems: erased,
                confirmedReusesEspFedora: false,
              ),
          throwsA(f.helperError('INVALID_REQUEST')),
          reason: '$systems ${[for (final e in erased) e.json]}',
        );
        expect(idle.sent, isEmpty);
      }
    },
  );

  test('the validation wait grows with every resized partition', () {
    expect(
      HelperClient.manualV2ValidationTimeout(plan()),
      HelperClient.manualV2ValidationBaseTimeout +
          HelperClient.shrinkPerPartitionTimeout,
    );
    expect(
      HelperClient.manualV2ValidationTimeout(plan(newTable: true)),
      HelperClient.manualV2ValidationBaseTimeout,
    );
  });
}
