import 'dart:convert';
import 'dart:io';
import 'package:test/test.dart';
import 'package:ro_installer/models/approved_manual_plan.dart';
import 'package:ro_installer/models/installer_handoff.dart';
import 'package:ro_installer/services/command_runner.dart';
import 'package:ro_installer/services/fake_command_runner.dart';
import 'package:ro_installer/services/install_observation.dart';
import 'package:ro_installer/services/install_service.dart';
import 'package:ro_installer/services/install_stages/manual_partitioning.dart';
import 'package:ro_installer/services/install_stages/other_systems_menu.dart';
import 'package:ro_installer/services/install_stages/stage_context.dart';
import '../support/prepared_source.dart';
import 'install_stages/bootloader_stage_test.dart' as b;
import 'protected_esp_session_test.dart' as e;

const bootGuid = '66666666-6666-6666-6666-666666666666';
const rootGuid = '77777777-7777-7777-7777-777777777777';
final proof = 'c' * 64;
const node = '/dev/vda2';
const shrinkScript = '/usr/libexec/ro_installer_ntfs.py';
const linuxShrinkScript = '/usr/libexec/ro_installer_linuxfs.py';

Map<String, dynamic> copy(Object? v) =>
    jsonDecode(jsonEncode(v)) as Map<String, dynamic>;

/// {snapshot, plan} made by the helper's gpt.shrink_plan for partition 2
/// (existing ESP 1); 'resume' is the same disk with an already shrunk volume.
Map<String, dynamic> fixture() =>
    jsonDecode(File('test/fixtures/shrink_plan_v1.json').readAsStringSync())
        as Map<String, dynamic>;

/// [fs] 'ext4' or 'btrfs': the same disk's plan for an ext4/Btrfs partition 2.
ApprovedManualPlan approval({bool resume = false, String fs = 'ntfs'}) {
  final f = fixture();
  final v = resume
      ? f['resume'] as Map<String, dynamic>
      : fs == 'ntfs'
      ? f
      : {'snapshot': f['snapshot'], 'plan': (f[fs] as Map)['plan']};
  return ApprovedManualPlan.fromJson({
    'snapshot': v['snapshot'],
    'approval': {
      'intent': v['plan'],
      'allocationGuids': {'boot': bootGuid, 'root': rootGuid},
      'preservationFingerprint': proof,
      'shrinkDevice': node,
    },
  });
}

/// The table after sfdisk: N ends at [end], the new slots follow it.
Map<String, dynamic> created(ApprovedManualPlan plan, {int? end}) {
  final snapshot = copy(plan.plan.snapshot.json);
  final parts = (snapshot['partitions'] as List).cast<Map<String, dynamic>>();
  parts.firstWhere(
    (p) => p['number'] == plan.shrink!.shrunkNumber,
  )['endSector'] = end ?? plan.shrink!.shrunk.newEndSector;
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
  snapshot['tableFingerprint'] = 'd' * 64;
  return snapshot;
}

class ShrinkGraph extends e.EspGraph {
  ShrinkGraph({this.resume = false, this.fs = 'ntfs'}) {
    configurePreparedSource(this, disk: '/dev/vda', diskBytes: 274877906944);
    addResponse('uname', ['-m'], stdout: 'x86_64');
  }
  final bool resume;
  final String fs;
  ApprovedManualPlan get approved => approval(resume: resume, fs: fs);

  /// What the shrink CLI prints, its exit code and whether it started.
  String? shrinkOutput;
  int shrinkExit = 0;
  bool shrinkStarts = true;
  bool blockDevice = true;

  /// sfdisk -N "succeeds" but N ends here instead.
  int? wrongEnd;
  final faults = <String>{};
  bool resizedEntry = false, appended = false;
  final writes = <String, String>{};
  final order = <String>[];
  Duration? shrinkTimeout;
  var shrinkCalls = 0;

  String defaultShrinkOutput() => jsonEncode({
    'resized': !approved.shrink!.shrunk.resume,
    'volumeBytes': fs == 'ntfs'
        ? approved.shrink!.shrunk.targetBytes - 4096 + 512
        : approved.shrink!.shrunk.targetBytes ~/ 4096 * 4096,
  });

  @override
  Future<CommandResult> run(
    String command,
    List<String> args, {
    bool isMock = false,
    CommandLogCallback? onLog,
    Duration? timeout,
    String? stdinText,
  }) async {
    CommandResult result([
      String data = '',
      int code = 0,
      bool started = true,
    ]) {
      commandLog.add(
        RecordedCommand(
          command: command,
          args: args,
          timeout: timeout,
          stdinTextProvided: stdinText != null,
        ),
      );
      return CommandResult(
        command: command,
        args: args,
        started: started,
        exitCode: code,
        stdout: data,
        stderr: '',
      );
    }

    order.add('$command ${args.join(' ')}');
    if (stdinText != null && args.isNotEmpty) {
      writes[args.last] = stdinText;
      writes['$command ${args.first}'] = stdinText;
    }
    if (command == 'lsblk' && args.first == '-dnro') {
      return result(
        args.last == approved.plan.esp.target
            ? '8:1'
            : '8:${args.last[args.last.length - 1]}',
      );
    }
    if (command == '/usr/bin/python3' && args.contains('--layout')) {
      final done = resizedEntry && appended;
      return result(
        jsonEncode({
          'snapshot': done
              ? created(approved, end: wrongEnd)
              : approved.plan.snapshot.json,
          'preservationFingerprint': proof,
        }),
      );
    }
    if (command == '/usr/bin/python3' && args.contains('--shrink')) {
      shrinkCalls++;
      shrinkTimeout = timeout;
      return result(
        shrinkOutput ?? defaultShrinkOutput(),
        shrinkExit,
        shrinkStarts,
      );
    }
    if (command == 'test' && args.length == 2 && args.first == '-b') {
      return result('', blockDevice && args.last == node ? 0 : 1);
    }
    if (command == 'wipefs' && args.first == '-a') {
      return result('', faults.contains('wipefs') ? 1 : 0);
    }
    if (command == 'wipefs' && args.first == '--noheadings') {
      final root = args.last == approved.plan.root.target;
      return result(
        root
            ? (faults.contains('signature') ? 'btrfs\nntfs\n' : 'btrfs\n')
            : 'ext4\n',
      );
    }
    if (command == 'sfdisk' && args.contains('-N')) {
      if (faults.contains('resize')) return result('', 1);
      resizedEntry = true;
      return result();
    }
    if (command == 'sfdisk' && args.contains('--append')) {
      if (faults.contains('append')) return result('', 1);
      appended = true;
      return result();
    }
    return super.run(
      command,
      args,
      isMock: isMock,
      onLog: onLog,
      timeout: timeout,
      stdinText: stdinText,
    );
  }
}

Map<String, dynamic> state(ShrinkGraph g) => {
  'selectedDisk': '/dev/vda',
  'partitionMethod': 'shrink',
  'fileSystem': 'btrfs',
  '_approvedManualPlan': g.approved.json,
};

InstallService service(
  ShrinkGraph graph, {
  void Function(StageContext)? observe,
}) => InstallService(
  commandRunner: graph,
  sessionFactory: (_) async => graph.session(),
  contextObserver: observe,
);

void empty(ShrinkGraph graph) => expect(
  graph.rows.where((m) => m.target == '/mnt' || m.target.startsWith('/mnt/')),
  isEmpty,
);

int at(ShrinkGraph g, String prefix) =>
    g.order.indexWhere((c) => c.startsWith(prefix));

List<String> shrinkArgs(ApprovedManualPlan plan) => [
  '-I',
  if (plan.shrink!.shrunk.isNtfs) ...[
    shrinkScript,
    '--shrink',
  ] else ...[
    linuxShrinkScript,
    '--shrink',
    plan.shrink!.shrunk.fileSystem,
  ],
  node,
  '${plan.shrink!.shrunk.targetBytes}',
  plan.shrink!.shrunk.inspectionFingerprint,
];

const sfdiskResize = [
  '-N',
  '2',
  '--no-reread',
  '--no-tell-kernel',
  '--wipe',
  'never',
  '--wipe-partitions',
  'never',
  '/dev/vda',
];

void main() {
  for (final resume in [false, true]) {
    test('${resume ? 'resume' : 'fresh'}: shrink CLI, then N, then the slots, '
        'then all nine stages', () async {
      final g = ShrinkGraph(resume: resume);
      final plan = g.approved;
      final stages = <int>[], logs = <String>[];
      StageContext? ctx;
      final runner = service(g, observe: (c) => ctx = c);
      expect(
        await runner.runInstall(
          state(g),
          (_, _) {},
          logs.add,
          isMock: true,
          onStage: stages.add,
          beforeFirstMutation: () async => g.order.add('GATE'),
        ),
        true,
        reason: logs.join('\n'),
      );
      expect(stages, List.generate(9, (i) => i + 1));
      expect(ctx!.usesManualLayout, isTrue);
      // The CLI runs once, on N's kernel node, with no timeout at all.
      expect(g.shrinkCalls, 1);
      expect(g.wasCalledWith('/usr/bin/python3', shrinkArgs(plan)), true);
      expect(g.shrinkTimeout, isNull);
      expect(g.wasCalledWith('sfdisk', sfdiskResize), true);
      final shrunk = plan.shrink!.shrunk;
      expect(
        g.writes['sfdisk -N'],
        '${shrunk.startSector},'
        '${shrunk.newEndSector - shrunk.startSector + 1}\n',
      );
      final gate = at(g, 'GATE'),
          isBlock = at(g, 'test -b $node'),
          cli = at(g, '/usr/bin/python3 -I $shrinkScript --shrink'),
          resize = at(g, 'sfdisk -N'),
          append = at(g, 'sfdisk --append'),
          partprobe = at(g, 'partprobe'),
          settle = at(g, 'udevadm settle');
      expect(
        at(
          g,
          '/usr/bin/python3 -I /usr/libexec/ro_installer_manual.py'
          ' --layout',
        ),
        lessThan(gate),
      );
      expect(gate, lessThan(isBlock));
      expect(isBlock, lessThan(cli));
      expect(cli, lessThan(resize));
      expect(resize, lessThan(append));
      expect(append, lessThan(partprobe));
      expect(partprobe, lessThan(settle));
      // N's file system is never wiped; the new slots are, before mkfs.
      expect(g.wasCalledWith('wipefs', ['-a', node]), false);
      for (final dev in ['/dev/vda3', '/dev/vda4']) {
        expect(g.wasCalledWith('wipefs', ['-a', dev]), true, reason: dev);
        expect(
          at(g, 'wipefs -a $dev'),
          lessThan(at(g, dev == '/dev/vda3' ? 'mkfs.ext4' : 'mkfs.btrfs')),
        );
        expect(at(g, 'wipefs -a $dev'), greaterThan(settle));
      }
      expect(g.writes['sfdisk --append'], contains('name="RoASD_Boot"'));
      expect(g.writes['sfdisk --append'], contains('uuid=$rootGuid'));
      // Every layout probe masks N's end only and owns the new slots.
      final probes = g.commandLog.where(
        (c) => c.command == '/usr/bin/python3' && c.args.contains('--layout'),
      );
      expect(probes, isNotEmpty);
      for (final p in probes) {
        expect(p.args.sublist(p.args.length - 2), ['[2,3,4]', '2']);
      }
      expect(g.wasCommandCalled('mkfs.fat'), false);
      expect(
        g.wasCalledWith('mkfs.ext4', ['-F', '-L', 'RoASD_Boot', '/dev/vda3']),
        true,
      );
      expect(
        g.wasCalledWith('mkfs.btrfs', ['-f', '-L', 'Ro-ASD', '/dev/vda4']),
        true,
      );
      // Each new file system is the only signature on its partition.
      for (final dev in ['/dev/vda3', '/dev/vda4']) {
        expect(
          g.wasCalledWith('wipefs', ['--noheadings', '--output', 'TYPE', dev]),
          true,
        );
      }
      final metadata = jsonDecode(g.writes['/mnt$installMetadataPath']!);
      expect(metadata['install_mode'], 'shrink');
      expect(runner.lastOutcome!.success, true);
      empty(g);
    });
  }

  // Each failure path and what it may honestly claim: SHRINK_REFUSED only
  // when nothing was written (no CLI started, or a refusal the CLI raises
  // before ntfsresize), SHRINK_INCOMPLETE whenever a resize may have run.
  const refused = 'SHRINK_REFUSED', incomplete = 'SHRINK_INCOMPLETE';
  const refusedCases = {
    'refusal changed',
    'refusal hibernated',
    'refusal dirty',
    'refusal unreadable',
    'refusal trial_failed',
    'not started',
    'not a block device',
  };
  final refusals = <String, void Function(ShrinkGraph)>{
    for (final reason in ['hibernated', 'dirty', 'unreadable', 'trial_failed'])
      'refusal $reason': (g) =>
          g.shrinkOutput = jsonEncode({'refusal': reason}),
    'unknown refusal': (g) => g.shrinkOutput = '{"refusal":"surprise"}',
    'exit 2': (g) => g
      ..shrinkExit = 2
      ..shrinkOutput = '',
    'refusal changed': (g) => g.shrinkOutput = '{"refusal":"changed"}',
    'refusal resize_failed': (g) =>
        g.shrinkOutput = '{"refusal":"resize_failed"}',
    'not started': (g) => g
      ..shrinkStarts = false
      ..shrinkExit = -1
      ..shrinkOutput = '',
    'killed': (g) => g
      ..shrinkExit = -9
      ..shrinkOutput = '',
    'output limit': (g) => g
      ..shrinkExit = -126
      ..shrinkOutput = '',
    'success JSON with a failing exit': (g) => g.shrinkExit = 1,
    'malformed JSON': (g) => g.shrinkOutput = '{"resized":',
    'extra key': (g) => g.shrinkOutput = jsonEncode({
      ...jsonDecode(g.defaultShrinkOutput()) as Map,
      'extra': 1,
    }),
    'two lines': (g) => g.shrinkOutput =
        '${g.defaultShrinkOutput()}\n${g.defaultShrinkOutput()}',
    'not resized on a fresh plan': (g) => g.shrinkOutput = jsonEncode({
      'resized': false,
      'volumeBytes': g.approved.shrink!.shrunk.targetBytes,
    }),
    'string flag': (g) => g.shrinkOutput = jsonEncode({
      'resized': 'true',
      'volumeBytes': g.approved.shrink!.shrunk.targetBytes,
    }),
    'volume larger than the new partition': (g) => g.shrinkOutput = jsonEncode({
      'resized': true,
      'volumeBytes': g.approved.shrink!.shrunk.targetBytes + 512,
    }),
    'zero volume': (g) =>
        g.shrinkOutput = jsonEncode({'resized': true, 'volumeBytes': 0}),
    'fractional volume': (g) =>
        g.shrinkOutput = jsonEncode({'resized': true, 'volumeBytes': 1.5}),
    'not a block device': (g) => g.blockDevice = false,
  };
  for (final entry in refusals.entries) {
    test('${entry.key}: the install fails, no table write', () async {
      final code = refusedCases.contains(entry.key) ? refused : incomplete;
      final g = ShrinkGraph();
      entry.value(g);
      final logs = <String>[];
      final runner = service(g);
      expect(
        await runner.runInstall(state(g), (_, _) {}, logs.add, isMock: true),
        false,
      );
      expect(runner.lastOutcome!.primaryFailure, code);
      expect(g.wasCommandCalled('sfdisk'), false);
      expect(g.wasCommandCalled('partprobe'), false);
      expect(g.commandLog.where((c) => c.command.startsWith('mkfs.')), isEmpty);
      expect(g.commandLog.where((c) => c.command == 'wipefs'), isEmpty);
      // Nothing reads N or the table after the CLI is gone: a resize may
      // still be running in its own session.
      final cli = at(g, '/usr/bin/python3 -I $shrinkScript --shrink');
      if (cli >= 0) {
        expect(
          g.order
              .skip(cli + 1)
              .where(
                (c) =>
                    c.contains('--layout') ||
                    c.contains(node) ||
                    c.startsWith('sfdisk'),
              ),
          isEmpty,
        );
      }
      expect(
        logs.join('\n'),
        contains(
          code == refused
              ? 'Windows küçültme adımı reddedildi'
              : 'Windows küçültmesi tamamlanmadı',
        ),
        reason: logs.join('\n'),
      );
      expect(g.shrinkCalls, entry.key == 'not a block device' ? 0 : 1);
      empty(g);
    });
  }

  for (final fs in ['ext4', 'btrfs']) {
    test(
      '$fs: the Linux CLI with its file system, no timeout, then N',
      () async {
        final g = ShrinkGraph(fs: fs);
        final plan = g.approved;
        final logs = <String>[];
        final runner = service(g);
        expect(
          await runner.runInstall(state(g), (_, _) {}, logs.add, isMock: true),
          true,
          reason: logs.join('\n'),
        );
        expect(g.shrinkCalls, 1);
        expect(
          g.wasCalledWith('/usr/bin/python3', [
            '-I',
            linuxShrinkScript,
            '--shrink',
            fs,
            node,
            '${plan.shrink!.shrunk.targetBytes}',
            plan.shrink!.shrunk.inspectionFingerprint,
          ]),
          true,
        );
        expect(g.shrinkTimeout, isNull);
        expect(at(g, '/usr/bin/python3 -I $shrinkScript'), -1);
        final cli = at(
          g,
          '/usr/bin/python3 -I $linuxShrinkScript --shrink $fs',
        );
        expect(at(g, 'test -b $node'), lessThan(cli));
        expect(cli, lessThan(at(g, 'sfdisk -N')));
        expect(at(g, 'sfdisk -N'), lessThan(at(g, 'sfdisk --append')));
        expect(g.wasCalledWith('wipefs', ['-a', node]), false);
        expect(logs.join('\n'), contains('$fs birimi küçültüldü'));
        expect(runner.lastOutcome!.success, true);
        empty(g);
      },
    );

    // The Linux CLI's own before-write refusals; hibernated is NTFS only.
    const linuxRefused = {
      'refusal dirty',
      'refusal unreadable',
      'refusal multi_device',
      'refusal busy_fs',
      'refusal changed',
      'refusal trial_failed',
      'not started',
      'not a block device',
    };
    final linuxCases = <String, void Function(ShrinkGraph)>{
      for (final reason in [
        'dirty',
        'unreadable',
        'multi_device',
        'busy_fs',
        'changed',
        'trial_failed',
        'resize_failed',
        'hibernated',
        'surprise',
      ])
        'refusal $reason': (g) =>
            g.shrinkOutput = jsonEncode({'refusal': reason}),
      'exit 2': (g) => g
        ..shrinkExit = 2
        ..shrinkOutput = '',
      'not started': (g) => g
        ..shrinkStarts = false
        ..shrinkExit = -1
        ..shrinkOutput = '',
      'killed': (g) => g
        ..shrinkExit = -9
        ..shrinkOutput = '',
      'malformed JSON': (g) => g.shrinkOutput = '{"resized":',
      'not resized on a fresh plan': (g) => g.shrinkOutput = jsonEncode({
        'resized': false,
        'volumeBytes': g.approved.shrink!.shrunk.targetBytes,
      }),
      'volume larger than the new partition': (g) =>
          g.shrinkOutput = jsonEncode({
            'resized': true,
            'volumeBytes': g.approved.shrink!.shrunk.targetBytes + 4096,
          }),
      'not a block device': (g) => g.blockDevice = false,
    };
    for (final entry in linuxCases.entries) {
      test(
        '$fs ${entry.key}: honest code, no table write, no Windows',
        () async {
          final code = linuxRefused.contains(entry.key) ? refused : incomplete;
          final g = ShrinkGraph(fs: fs);
          entry.value(g);
          final logs = <String>[];
          final runner = service(g);
          expect(
            await runner.runInstall(
              state(g),
              (_, _) {},
              logs.add,
              isMock: true,
            ),
            false,
          );
          expect(runner.lastOutcome!.primaryFailure, code, reason: entry.key);
          expect(g.wasCommandCalled('sfdisk'), false);
          expect(g.commandLog.where((c) => c.command == 'wipefs'), isEmpty);
          final text = logs.join('\n');
          expect(
            text,
            contains(
              code == refused
                  ? '$fs küçültme adımı reddedildi'
                  : '$fs küçültmesi tamamlanmadı',
            ),
            reason: text,
          );
          expect(text, isNot(contains('Windows')), reason: text);
          expect(g.shrinkCalls, entry.key == 'not a block device' ? 0 : 1);
          empty(g);
        },
      );
    }

    test(
      '$fs: sfdisk failing on N says the file system, not Windows',
      () async {
        final g = ShrinkGraph(fs: fs)..faults.add('resize');
        final logs = <String>[];
        final runner = service(g);
        expect(
          await runner.runInstall(state(g), (_, _) {}, logs.add, isMock: true),
          false,
        );
        expect(runner.lastOutcome!.primaryFailure, 'SHRINK_TABLE_FAILED');
        expect(g.order.where((c) => c.startsWith('sfdisk --append')), isEmpty);
        expect(logs.join('\n'), isNot(contains('Windows')));
      },
    );
  }

  test('the stage texts name Windows only for NTFS', () async {
    Future<String> failWith(String fs, void Function(ShrinkGraph) setup) async {
      final g = ShrinkGraph(fs: fs);
      setup(g);
      final ctx = StageContext(
        state: state(g),
        log: (_) {},
        onProgress: (_, _) {},
        commandRunner: g,
        approvedManualPlan: g.approved,
        runCmd:
            (
              cmd,
              args,
              log, {
              bool isMock = false,
              List<int> allowedExitCodes = const [0],
            }) async => true,
      );
      final result = await partitionApprovedManual(ctx);
      expect(result.success, false);
      return result.message;
    }

    final setups = <void Function(ShrinkGraph)>[
      (g) => g.shrinkOutput = '{"refusal":"dirty"}',
      (g) => g.shrinkOutput = '{"refusal":"resize_failed"}',
      (g) => g.faults.add('resize'),
    ];
    for (final setup in setups) {
      expect(await failWith('ntfs', setup), contains('Windows'));
      for (final fs in ['ext4', 'btrfs']) {
        final text = await failWith(fs, setup);
        expect(text, isNot(contains('Windows')), reason: text);
        expect(text, contains('bölüm'), reason: text);
      }
    }
  });

  test('the Windows entry of the pre-install scan stays in the menu', () async {
    final g = ShrinkGraph();
    g.addResponse('cat', [
      '/mnt/boot/grub2/grub.cfg',
    ], stdout: b.grubCfgFor([b.windows()]));
    final logs = <String>[];
    final runner = service(g);
    expect(
      await runner.runInstall(
        state(g)
          ..['_retainedSystems'] = [b.windows()]
          ..['_bootMenuHidden'] = false,
        (_, _) {},
        logs.add,
        isMock: true,
      ),
      true,
      reason: logs.join('\n'),
    );
    expect(
      g.commandLog.any(
        (c) =>
            c.commandLine.contains('> /mnt/etc/grub.d/41_ro_other_systems') &&
            c.commandLine.contains(renderOtherSystemsScript([b.windows()])),
      ),
      true,
    );
  });

  test('a resumed plan expects no resize', () async {
    final g = ShrinkGraph(resume: true)
      ..shrinkOutput = jsonEncode({
        'resized': true,
        'volumeBytes': approval(resume: true).shrink!.shrunk.targetBytes,
      });
    final runner = service(g);
    expect(
      await runner.runInstall(state(g), (_, _) {}, (_) {}, isMock: true),
      false,
    );
    // An earlier run already shrank this volume: never "Windows unchanged".
    expect(runner.lastOutcome!.primaryFailure, 'SHRINK_INCOMPLETE');
    expect(g.wasCommandCalled('sfdisk'), false);
  });

  test('a refused resumed plan still says the volume may be smaller', () async {
    final g = ShrinkGraph(resume: true)..shrinkOutput = '{"refusal":"changed"}';
    final runner = service(g);
    expect(
      await runner.runInstall(state(g), (_, _) {}, (_) {}, isMock: true),
      false,
    );
    expect(runner.lastOutcome!.primaryFailure, 'SHRINK_INCOMPLETE');
    expect(g.wasCommandCalled('sfdisk'), false);
  });

  test('a stale shrink approval never runs the CLI', () async {
    final g = ShrinkGraph();
    final data = state(g);
    final runner = service(g);
    expect(
      await runner.runInstall(
        data,
        (_, _) {},
        (_) {},
        isMock: true,
        beforeFirstMutation: () async => data['partitionMethod'] = 'replace',
      ),
      false,
    );
    expect(g.shrinkCalls, 0);
    expect(g.wasCommandCalled('sfdisk'), false);
    empty(g);
  });

  for (final method in ['manual', 'replace']) {
    test('a shrink approval is refused under the $method method', () async {
      final g = ShrinkGraph();
      final runner = service(g);
      expect(
        await runner.runInstall(
          state(g)..['partitionMethod'] = method,
          (_, _) {},
          (_) {},
          isMock: true,
        ),
        false,
      );
      expect(runner.lastOutcome!.primaryFailure, 'PREFLIGHT_FAILED');
      expect(g.shrinkCalls, 0);
      expect(g.wasCommandCalled('sfdisk'), false);
    });
  }

  test('sfdisk failing on N stops before the slots are appended', () async {
    final g = ShrinkGraph()..faults.add('resize');
    final runner = service(g);
    expect(
      await runner.runInstall(state(g), (_, _) {}, (_) {}, isMock: true),
      false,
    );
    // Only N's end may have moved; the text says so.
    expect(runner.lastOutcome!.primaryFailure, 'SHRINK_TABLE_FAILED');
    expect(g.order.where((c) => c.startsWith('sfdisk --append')), isEmpty);
    expect(g.commandLog.where((c) => c.command.startsWith('mkfs.')), isEmpty);
  });

  for (final end in [167772159, 73400000, 73400320]) {
    test('N ending at $end after sfdisk fails verification', () async {
      final g = ShrinkGraph()..wrongEnd = end;
      final runner = service(g);
      expect(
        await runner.runInstall(state(g), (_, _) {}, (_) {}, isMock: true),
        false,
      );
      expect(runner.lastOutcome!.primaryFailure, 'STAGE_2_FAILED');
      expect(g.commandLog.where((c) => c.command.startsWith('mkfs.')), isEmpty);
      expect(g.commandLog.where((c) => c.command == 'wipefs'), isEmpty);
    });
  }

  test('an old signature left on the new root fails validation', () async {
    final g = ShrinkGraph()..faults.add('signature');
    final runner = service(g);
    expect(
      await runner.runInstall(state(g), (_, _) {}, (_) {}, isMock: true),
      false,
    );
    expect(runner.lastOutcome!.primaryFailure, 'STAGE_8_FAILED');
    empty(g);
  });

  for (final fs in ['ntfs', 'ext4', 'btrfs']) {
    test('the resize runs inside its file system span ($fs)', () async {
      final g = ShrinkGraph(fs: fs);
      final span = fs == 'ntfs'
          ? 'partition.ntfsShrink'
          : 'partition.linuxShrink';
      final script = fs == 'ntfs' ? shrinkScript : linuxShrinkScript;
      final events = <String>[];
      final ctx = StageContext(
        state: state(g),
        log: (_) {},
        onProgress: (_, _) {},
        commandRunner: g,
        approvedManualPlan: g.approved,
        observation: InstallObservation(
          sink: (request) async {
            final event = request['event'] as Map<String, dynamic>? ?? request;
            if (event['operationId'] == span) {
              events.add('${event['eventType']} ${event['status']}');
              g.order.add('SPAN ${event['eventType']}');
            }
          },
        ),
        runCmd:
            (
              cmd,
              args,
              log, {
              bool isMock = false,
              List<int> allowedExitCodes = const [0],
            }) async => true,
      );
      final result = await partitionApprovedManual(ctx);
      expect(result.success, true, reason: result.message);
      expect(events, ['span.start running', 'span.end success']);
      final cli = at(g, '/usr/bin/python3 -I $script --shrink');
      expect(at(g, 'SPAN span.start'), lessThan(cli));
      expect(g.order.lastIndexOf('SPAN span.end'), greaterThan(cli));
      expect(
        g.order.lastIndexOf('SPAN span.end'),
        lessThan(at(g, 'sfdisk -N')),
      );
    });
  }

  test('a missing sfdisk is named before any mutation', () async {
    final g = ShrinkGraph();
    g.addResponse('sh', [
      '-c',
      'command -v sfdisk >/dev/null 2>&1 && command -v wipefs >/dev/null 2>&1',
    ], exitCode: 1);
    var gate = 0;
    final ctx = StageContext(
      state: state(g),
      log: (_) {},
      onProgress: (_, _) {},
      commandRunner: g,
      approvedManualPlan: g.approved,
      beforeFirstMutation: () async => gate++,
      runCmd:
          (
            cmd,
            args,
            log, {
            bool isMock = false,
            List<int> allowedExitCodes = const [0],
          }) async => false,
    );
    final result = await partitionApprovedManual(ctx);
    expect(result.success, false);
    expect(gate, 0);
    expect(g.shrinkCalls, 0);
  });
}
