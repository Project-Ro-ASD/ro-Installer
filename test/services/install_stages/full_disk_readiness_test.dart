import 'dart:convert';
import 'dart:io';
import 'package:test/test.dart';
import 'package:flutter_test/flutter_test.dart' show testWidgets;
import 'package:ro_installer/models/approved_full_disk_plan.dart';
import 'package:ro_installer/models/gpt_disk_snapshot.dart';
import 'package:ro_installer/services/fake_command_runner.dart';
import 'package:ro_installer/services/mount_session.dart';
import 'package:ro_installer/services/session_command_runner.dart';
import 'package:ro_installer/services/helper_protocol.dart';
import 'package:ro_installer/services/install_stages/stage_context.dart';
import 'package:ro_installer/services/install_stages/full_disk_readiness.dart';
import 'package:ro_installer/services/install_stages/layout_readiness_bounds.dart';
import 'package:ro_installer/services/install_stages/formatting_stage.dart';
import 'package:ro_installer/services/install_stages/partitioning_stage.dart';

Map<String, dynamic> snapshot([int index = 0]) =>
    (jsonDecode(
          File('test/fixtures/full_disk_ready_v1.json').readAsStringSync(),
        )
        as List)[index];
ApprovedFullDiskPlan approval([int index = 0]) =>
    ApprovedFullDiskPlan(DeviceIdentity.fromJson(snapshot(index)['device']));

class IdentitySession extends SimulatedMountSession {
  IdentitySession(super.runner);
  int calls = 0;
  int? failAt;
  final unreadableAt = <int>{};
  void Function(int)? onValidate;
  @override
  Future<void> validateTarget(String disk, {bool commit = false}) async {
    expect(disk, '/dev/vda');
    expect(commit, true);
    calls++;
    onValidate?.call(calls);
    if (unreadableAt.contains(calls)) throw const TargetUnreadable();
    if (calls == failAt) throw StateError('Device changed');
  }
}

StageContext context(
  FakeCommandRunner runner,
  IdentitySession session, {
  Map<String, dynamic>? state,
}) {
  final plan = approval();
  return StageContext(
    state: state ?? {...plan.state, '_approvedFullDiskPlan': plan.json},
    log: (_) {},
    onProgress: (_, _) {},
    commandRunner: runner,
    mountSession: session,
    approvedPlan: plan,
    runCmd:
        (
          cmd,
          args,
          onLog, {
          bool isMock = false,
          List<int> allowedExitCodes = const [0],
        }) async {
          final result = await runner.run(cmd, args);
          return result.started && allowedExitCodes.contains(result.exitCode);
        },
  );
}

void response(
  FakeCommandRunner runner, {
  Map<String, dynamic>? value,
  String? raw,
  int code = 0,
  bool started = true,
}) => runner.addResponseForCommand(
  '/usr/bin/python3',
  stdout: raw ?? jsonEncode(value ?? snapshot()),
  exitCode: code,
  started: started,
);
void main() {
  for (var index = 0; index < 2; index++) {
    test(
      'accepts canonical ${index == 0 ? 512 : 4096}-byte sector full layout',
      () {
        expect(
          matchesFullDiskLayout(
            approval(index),
            GptDiskSnapshot.fromJson(snapshot(index)),
          ),
          true,
        );
      },
    );
  }
  testWidgets('ready immediately does not introduce an unconditional sleep', (
    tester,
  ) async {
    final runner = FakeCommandRunner(defaultSuccess: false);
    response(runner);
    final session = IdentitySession(runner);
    bool? ready;
    waitForFullDiskLayout(
      context(runner, session),
    ).then((value) => ready = value);
    // Flush only microtasks; no time elapses for a retry/sleep timer.
    await tester.pump();
    expect(ready, true);
    expect(session.calls, 2);
    expect(runner.commandLog.single.args.take(4), [
      '-I',
      '/usr/libexec/ro_installer_gpt.py',
      '--probe',
      '/dev/vda',
    ]);
  });
  test('a hung last probe cannot outlive the readiness window', () async {
    // Each probe uses up exactly the timeout it was given, like a hung one.
    final runner = FakeCommandRunner(defaultSuccess: false);
    for (var n = 0; n < 20; n++) {
      response(runner, code: -124, raw: '');
    }
    Duration spent() => runner.commandLog.fold(
      Duration.zero,
      (sum, command) => sum + command.timeout!,
    );
    expect(
      await waitForFullDiskLayout(
        context(runner, IdentitySession(runner)),
        monotonicElapsed: spent,
      ),
      false,
    );
    expect(runner.commandLog.length, greaterThan(1));
    expect(spent(), layoutReadinessWindow);
  });
  test('no probe starts with less than a millisecond left', () async {
    final runner = FakeCommandRunner(defaultSuccess: false);
    var elapsed = Duration.zero;
    final session = IdentitySession(runner)
      ..onValidate = (_) =>
          elapsed = layoutReadinessWindow - const Duration(microseconds: 1);
    expect(
      await waitForFullDiskLayout(
        context(runner, session),
        monotonicElapsed: () => elapsed,
      ),
      false,
    );
    expect(runner.commandLog, isEmpty);
  });
  test('time spent in an identity check shortens the probe', () async {
    final runner = FakeCommandRunner(defaultSuccess: false);
    response(runner, code: -124, raw: '');
    var elapsed = Duration.zero;
    final session = IdentitySession(runner)
      ..onValidate = (_) =>
          elapsed += layoutReadinessWindow - const Duration(seconds: 2);
    expect(
      await waitForFullDiskLayout(
        context(runner, session),
        monotonicElapsed: () => elapsed,
      ),
      false,
    );
    expect(runner.commandLog.single.timeout, const Duration(seconds: 2));
  });
  test(
    'the GPT probe tolerates a slow loaded disk but stays bounded',
    () async {
      final runner = FakeCommandRunner(defaultSuccess: false);
      response(runner);
      expect(
        await waitForFullDiskLayout(context(runner, IdentitySession(runner))),
        true,
      );
      expect(runner.commandLog.single.timeout, const Duration(seconds: 30));
    },
  );
  test('a probe that hangs once is retried and can still succeed', () async {
    final runner = FakeCommandRunner(defaultSuccess: false);
    response(runner, code: -124, raw: '');
    response(runner);
    expect(
      await waitForFullDiskLayout(
        context(runner, IdentitySession(runner)),
        monotonicElapsed: () => layoutProbeTimeout * runner.commandLog.length,
      ),
      true,
    );
    expect(runner.commandLog, hasLength(2));
  });
  test('a probe that always hangs ends without readiness', () async {
    final runner = FakeCommandRunner(defaultSuccess: false);
    for (var n = 0; n < 20; n++) {
      response(runner, code: -124, raw: '');
    }
    expect(
      await waitForFullDiskLayout(
        context(runner, IdentitySession(runner)),
        monotonicElapsed: () => layoutProbeTimeout * runner.commandLog.length,
      ),
      false,
    );
    expect(runner.commandLog, hasLength(3));
  });
  test(
    'a transient kernel/GPT probe failure is retried before formatting',
    () async {
      final runner = FakeCommandRunner(defaultSuccess: false);
      response(runner, code: 2, raw: '');
      response(runner);
      final session = IdentitySession(runner);
      expect(await waitForFullDiskLayout(context(runner, session)), true);
      expect(runner.commandLog, hasLength(2));
      expect(session.calls, 3);
    },
  );
  for (final failAt in [1, 2]) {
    test('device change at identity check $failAt refuses readiness', () async {
      final runner = FakeCommandRunner(defaultSuccess: false);
      response(runner);
      final session = IdentitySession(runner)..failAt = failAt;
      expect(await waitForFullDiskLayout(context(runner, session)), false);
      expect(session.calls, failAt);
    });
  }
  test(
    'a readable wrong layout is rejected without retry or formatting',
    () async {
      for (final mutate in <void Function(Map<String, dynamic>)>[
        (s) => s['device']['diskSequence'] = 12,
        (s) => s['device']['majorMinor'] = '252:16',
        (s) => s['device']['size'] += 1048576,
        (s) => s['partitions'][0]['number'] = 3,
        (s) => s['partitions'][0]['startSector'] += 2048,
        (s) => s['partitions'][0]['endSector'] -= 2048,
        (s) => s['partitions'][1]['startSector'] += 2048,
        (s) => s['partitions'][1]['endSector'] -= 2048,
        (s) => s['partitions'][1]['typeGuid'] =
            'ebd0a0a2-b9e5-4433-87c0-68b6b72699c7',
        (s) => s['partitions'][0]['attributesHex'] = '8000000000000000',
        (s) => s['partitions'].removeLast(),
        (s) => s['partitions'].removeAt(1), // the old two-partition layout
        (s) => s['partitions'][2]['startSector'] += 2048,
        (s) => s['partitions'][2]['endSector'] -= 2048,
        (s) => s['partitions'][2]['typeGuid'] =
            'bc13c2ff-59e6-4262-a352-b275fd6f7172',
        (s) => s['partitions'][1]['attributesHex'] = '0000000000000001',
        (s) {
          // /boot one MiB larger than 2 GiB, root moved accordingly.
          s['partitions'][1]['endSector'] += 2048;
          s['partitions'][2]['startSector'] += 2048;
        },
        (s) {
          // Same ranges, boot and root numbers swapped.
          s['partitions'][1]['number'] = 3;
          s['partitions'][2]['number'] = 2;
        },
      ]) {
        final s = snapshot();
        mutate(s);
        final runner = FakeCommandRunner(defaultSuccess: false);
        response(runner, value: s);
        expect(
          await waitForFullDiskLayout(context(runner, IdentitySession(runner))),
          false,
        );
        expect(runner.commandLog, hasLength(1));
      }
    },
  );
  test('missing worker, malformed and oversized output fail closed', () async {
    for (final raw in ['', '{', '{}', 'x' * 4097]) {
      final runner = FakeCommandRunner(defaultSuccess: false);
      response(runner, raw: raw);
      expect(
        await waitForFullDiskLayout(context(runner, IdentitySession(runner))),
        false,
      );
      expect(runner.commandLog, hasLength(1));
    }
    final runner = FakeCommandRunner(defaultSuccess: false);
    response(runner, started: false);
    expect(
      await waitForFullDiskLayout(context(runner, IdentitySession(runner))),
      false,
    );
    expect(runner.commandLog, hasLength(1));
  });
  test('unready metadata exhausts only bounded retries', () async {
    final runner = FakeCommandRunner(defaultSuccess: false);
    for (var n = 0; n < 20; n++) {
      response(runner, code: 2, raw: '');
    }
    expect(
      await waitForFullDiskLayout(context(runner, IdentitySession(runner))),
      false,
    );
    expect(runner.commandLog, hasLength(20));
  });
  test('deleted approval is never reinterpreted as legacy readiness', () async {
    final runner = FakeCommandRunner(defaultSuccess: false),
        state = {...approval().state};
    expect(
      await waitForFullDiskLayout(
        context(runner, IdentitySession(runner), state: state),
      ),
      false,
    );
    expect(runner.commandLog, isEmpty);
  });
  test(
    'full partition stage cannot succeed after a valid but wrong layout',
    () async {
      final runner = FakeCommandRunner();
      runner.addResponse('blockdev', [
        '--getsize64',
        '/dev/vda',
      ], stdout: '${80 * 1024 * 1024 * 1024}');
      final s = snapshot();
      s['partitions'][0]['number'] = 3;
      response(runner, value: s);
      final session = IdentitySession(runner);
      final ctx = context(runner, session);
      final result = await const PartitioningStage().execute(ctx);
      expect(result.success, false);
      expect(runner.wasCommandCalled('partprobe'), true);
      expect(runner.wasCommandCalled('udevadm'), true);
      expect(
        runner.commandLog.where((c) => c.command.startsWith('mkfs.')),
        isEmpty,
      );
    },
  );
  test(
    'real parted fallback on a sparse regular file matches readiness geometry',
    () async {
      final directory = Directory.systemTemp.createTempSync(
        'ro-full-readiness-',
      );
      try {
        final file = File('${directory.path}/disk.img');
        final handle = file.openSync(mode: FileMode.write);
        handle.truncateSync(80 * 1024 * 1024 * 1024);
        handle.closeSync();
        expect(file.statSync().type, FileSystemEntityType.file);
        for (final args in [
          ['-s', file.path, 'mklabel', 'gpt'],
          ['-s', file.path, 'mkpart', 'RoASD_EFI', 'fat32', '1MiB', '513MiB'],
          ['-s', file.path, 'set', '1', 'esp', 'on'],
          [
            '-s',
            file.path,
            'mkpart',
            'RoASD_Boot',
            'ext4',
            '513MiB',
            '2561MiB',
          ],
          ['-s', file.path, 'mkpart', 'RoASD_Root', 'btrfs', '2561MiB', '100%'],
        ]) {
          final process = await Process.run('parted', args);
          expect(process.exitCode, 0, reason: '${process.stderr}');
        }
        const readRegularFile = r"""
import importlib.util,json,os,sys
spec=importlib.util.spec_from_file_location('gpt_fixture',sys.argv[1])
gpt=importlib.util.module_from_spec(spec);spec.loader.exec_module(gpt)
with open(sys.argv[2],'rb') as image:
    print(json.dumps(gpt.verified_snapshot(lambda offset,length:os.pread(image.fileno(),length,offset),json.loads(sys.argv[3]),512)))
""";
        final probe = await Process.run('python3', [
          '-I',
          '-c',
          readRegularFile,
          File('linux/ro_installer_gpt.py').absolute.path,
          file.path,
          jsonEncode(approval().device.json),
        ]);
        expect(probe.exitCode, 0, reason: '${probe.stderr}');
        final value = GptDiskSnapshot.fromJson(
          jsonDecode(probe.stdout as String),
        );
        expect(
          matchesFullDiskLayout(
            approval(),
            value,
            writer: FullDiskPartitionWriter.parted,
          ),
          true,
          reason: jsonEncode(value.json),
        );
        final runner = FakeCommandRunner(defaultSuccess: false);
        response(runner, value: value.json);
        expect(
          await waitForFullDiskLayout(
            context(runner, IdentitySession(runner)),
            writer: FullDiskPartitionWriter.parted,
          ),
          true,
        );
      } finally {
        directory.deleteSync(recursive: true);
      }
    },
  );
  test(
    'writer-specific end alignment is exact and cannot hide extra unused space',
    () {
      final s = snapshot(), sector = s['logicalSectorBytes'] as int;
      final align = 1048576 ~/ sector;
      s['partitions'][2]['endSector'] =
          (s['lastUsableSector'] + 1) ~/ align * align - 1;
      final value = GptDiskSnapshot.fromJson(s);
      expect(matchesFullDiskLayout(approval(), value), false);
      expect(
        matchesFullDiskLayout(
          approval(),
          value,
          writer: FullDiskPartitionWriter.parted,
        ),
        true,
      );
      s['partitions'][2]['endSector'] -= align;
      expect(
        matchesFullDiskLayout(
          approval(),
          GptDiskSnapshot.fromJson(s),
          writer: FullDiskPartitionWriter.parted,
        ),
        false,
      );
    },
  );
  test(
    'late identity success or an approval change cannot grant readiness',
    () async {
      for (final late in [true, false]) {
        final runner = FakeCommandRunner(defaultSuccess: false);
        response(runner);
        final session = IdentitySession(runner),
            ctx = context(runner, IdentitySession(runner));
        var elapsed = Duration.zero;
        session.onValidate = (call) {
          if (call == 2) {
            if (late) {
              elapsed = layoutReadinessWindow;
            } else {
              ctx.state.remove('_approvedFullDiskPlan');
            }
          }
        };
        final actual = StageContext(
          state: ctx.state,
          log: ctx.log,
          onProgress: ctx.onProgress,
          commandRunner: runner,
          runCmd: ctx.runCmd,
          mountSession: session,
          approvedPlan: ctx.approvedPlan,
        );
        expect(
          await waitForFullDiskLayout(actual, monotonicElapsed: () => elapsed),
          false,
        );
        expect(session.calls, 2);
      }
    },
  );
  test(
    'a mode downgrade during rescan cannot use the legacy success path',
    () async {
      final runner = FakeCommandRunner();
      runner.addResponse('blockdev', [
        '--getsize64',
        '/dev/vda',
      ], stdout: '${80 * 1024 * 1024 * 1024}');
      final session = IdentitySession(runner),
          base = context(runner, IdentitySession(runner));
      final ctx = StageContext(
        state: base.state,
        log: base.log,
        onProgress: base.onProgress,
        commandRunner: runner,
        mountSession: session,
        approvedPlan: base.approvedPlan,
        runCmd:
            (
              cmd,
              args,
              onLog, {
              bool isMock = false,
              List<int> allowedExitCodes = const [0],
            }) async {
              final ok = await base.runCmd(
                cmd,
                args,
                onLog,
                isMock: isMock,
                allowedExitCodes: allowedExitCodes,
              );
              if (cmd == 'partprobe') {
                base.state['partitionMethod'] = 'free_space';
              }
              return ok;
            },
      );
      expect((await const PartitioningStage().execute(ctx)).success, false);
      expect(session.calls, 0);
      expect(
        runner.commandLog.where((c) => c.command == '/usr/bin/python3'),
        isEmpty,
      );
    },
  );

  group('full-disk formatting rechecks the created layout', () {
    final formats = [
      'mkfs.fat -F32 /dev/vda1',
      'mkfs.ext4 -F -L RoASD_Boot /dev/vda2',
      'mkfs.btrfs -f -L Ro-ASD /dev/vda3',
    ];
    Future<(FakeCommandRunner, IdentitySession, StageContext)> created() async {
      final runner = FakeCommandRunner();
      final session = IdentitySession(runner);
      final ctx = context(runner, session);
      response(runner);
      expect(await waitForFullDiskLayout(ctx), true);
      return (runner, session, ctx);
    }

    List<String> made(FakeCommandRunner runner) => [
      for (final c in runner.commandLog)
        if (c.command.startsWith('mkfs.')) c.commandLine,
    ];
    test('identity and GPT are read before each of the three', () async {
      final (runner, session, ctx) = await created();
      for (var n = 0; n < 3; n++) {
        response(runner);
      }
      final calls = session.calls;
      expect((await const FormattingStage().execute(ctx)).success, true);
      expect(made(runner), formats);
      expect(session.calls, calls + 6);
      final order = [
        for (final c in runner.commandLog)
          if (c.command == '/usr/bin/python3')
            'probe'
          else if (c.command.startsWith('mkfs.'))
            c.command,
      ];
      expect(order, [
        'probe', // readiness
        for (final tool in ['mkfs.fat', 'mkfs.ext4', 'mkfs.btrfs']) ...[
          'probe',
          tool,
        ],
      ]);
    });
    for (var step = 0; step < 3; step++) {
      test('a changed table or device before format $step stops it', () async {
        for (final mutate in <void Function(Map<String, dynamic>)>[
          // Same geometry, other partition: only the identity differs.
          (v) => v['partitions'][step]['partitionGuid'] =
              '99999999-8888-7777-6666-555555555555',
          (v) => v['diskGuid'] = '99999999-8888-7777-6666-555555555555',
          (v) => v['device']['diskSequence'] += 1,
          (v) => (v['partitions'] as List).removeLast(),
        ]) {
          final (runner, _, ctx) = await created();
          for (var n = 0; n < step; n++) {
            response(runner);
          }
          final value = snapshot();
          mutate(value);
          response(runner, value: value);
          expect((await const FormattingStage().execute(ctx)).success, false);
          expect(made(runner), formats.take(step));
        }
        final (runner, session, ctx) = await created();
        session.failAt = session.calls + 2 * step + 1;
        for (var n = 0; n < 3; n++) {
          response(runner);
        }
        expect((await const FormattingStage().execute(ctx)).success, false);
        expect(made(runner), formats.take(step));
      });
    }
    test('an unreadable probe never becomes permission', () async {
      final (runner, _, ctx) = await created();
      response(runner, raw: 'x');
      expect((await const FormattingStage().execute(ctx)).success, false);
      response(runner, started: false);
      expect((await const FormattingStage().execute(ctx)).success, false);
      expect(made(runner), isEmpty);
    });
    test('an unreadable target is retried', () async {
      final (runner, session, ctx) = await created();
      // Before and after the probe of the first format.
      session.unreadableAt.addAll([session.calls + 1, session.calls + 3]);
      response(runner);
      for (var n = 0; n < 3; n++) {
        response(runner);
      }
      expect((await const FormattingStage().execute(ctx)).success, true);
      expect(made(runner), formats);
    });
    test('a target that stays unreadable formats nothing', () async {
      final (runner, session, ctx) = await created();
      session.unreadableAt.addAll([for (var n = 1; n < 100; n++) 2 + n]);
      for (var n = 0; n < 40; n++) {
        response(runner);
      }
      expect((await const FormattingStage().execute(ctx)).success, false);
      expect(made(runner), isEmpty);
      expect(session.calls, lessThanOrEqualTo(22));
    });
    test('a mismatch after an unreadable moment is final', () async {
      for (final identity in [true, false]) {
        final (runner, session, ctx) = await created();
        session.unreadableAt.add(session.calls + 1);
        final value = snapshot();
        if (identity) {
          session.failAt = session.calls + 2;
        } else {
          value['diskGuid'] = '99999999-8888-7777-6666-555555555555';
        }
        response(runner, value: value);
        for (var n = 0; n < 5; n++) {
          response(runner);
        }
        final calls = session.calls;
        expect((await const FormattingStage().execute(ctx)).success, false);
        expect(made(runner), isEmpty);
        expect(session.calls, calls + 2);
      }
    });
    test('a transient probe failure is retried', () async {
      final (runner, _, ctx) = await created();
      response(runner, code: 2, raw: '');
      for (var n = 0; n < 3; n++) {
        response(runner);
      }
      expect((await const FormattingStage().execute(ctx)).success, true);
      expect(made(runner), formats);
    });
    test(
      'an approved plan without a verified layout formats nothing',
      () async {
        final runner = FakeCommandRunner();
        for (var n = 0; n < 3; n++) {
          response(runner);
        }
        final ctx = context(runner, IdentitySession(runner));
        expect((await const FormattingStage().execute(ctx)).success, false);
        expect(made(runner), isEmpty);
      },
    );
  });
}
