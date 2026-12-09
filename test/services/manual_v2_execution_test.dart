import 'dart:convert';
import 'dart:io';

import 'package:ro_installer/models/approved_full_disk_plan.dart';
import 'package:ro_installer/models/approved_manual_v2_plan.dart';
import 'package:ro_installer/models/manual_plan_v2.dart';
import 'package:ro_installer/models/manual_v2_luks.dart';
import 'package:ro_installer/services/command_runner.dart';
import 'package:ro_installer/services/copy_progress.dart';
import 'package:ro_installer/services/install_localizer.dart';
import 'package:ro_installer/services/install_service.dart';
import 'package:ro_installer/services/install_stages/install_stages.dart';
import 'package:ro_installer/services/install_stages/manual_v2_execution.dart';
import 'package:ro_installer/services/privileged_backend.dart';
import 'package:ro_installer/services/sha256.dart';
import 'package:test/test.dart';

/// Approvals exactly as the helper builds them (test/scripts/manual_v2_executor_oracle.py).
late final Map<String, dynamic> oracle;

Map<String, dynamic> approvalOf(String name) =>
    jsonDecode(jsonEncode(oracle[name])) as Map<String, dynamic>;

/// Answers by a callback; records every call.
class ScriptedRunner extends CommandRunner {
  ScriptedRunner(this.answer);
  final CommandResult? Function(
    String command,
    List<String> args,
    String? stdin,
  )
  answer;
  final calls = <(String, List<String>, String?, Duration?)>[];

  @override
  Future<CommandResult> run(
    String command,
    List<String> args, {
    bool isMock = false,
    CommandLogCallback? onLog,
    Duration? timeout,
    String? stdinText,
  }) async {
    calls.add((command, args, stdinText, timeout));
    return answer(command, args, stdinText) ?? ok(command, args, '');
  }

  /// Phase 2a / F: keyed cryptsetup calls (the session supplies the key);
  /// recorded as `KEYED <command>` with no stdin; `keyedFail` by first arg.
  final keyedFail = <String>{};
  @override
  Future<CommandResult> runKeyed(
    String command,
    List<String> args, {
    CommandLogCallback? onLog,
    Duration? timeout,
  }) async {
    calls.add(('KEYED $command', args, null, timeout));
    return ok(
      'KEYED $command',
      args,
      '',
      keyedFail.contains(args.first) ? 1 : 0,
    );
  }
}

CommandResult ok(
  String command,
  List<String> args,
  String stdout, [
  int code = 0,
]) => CommandResult(
  command: command,
  args: args,
  exitCode: code,
  stdout: stdout,
  stderr: '',
  started: true,
);

/// A disk that answers the writer and the tools as a healthy run would.
class FakeDisk {
  FakeDisk(this.approved, {this.fail = const {}});
  final ApprovedManualV2Plan approved;

  /// '`--table k`' / '`--node k`', a CLI mode or a tool name -> (exit status, stdout).
  final Map<String, (int, String)> fail;

  CommandResult? call(String command, List<String> args, String? stdin) {
    if (command == '/usr/bin/python3' && args[1] == manualV2PartitionWriter) {
      expect(stdin, jsonEncode(approved.json));
      final step = int.parse(args[3]);
      final key = '${args[2]} $step';
      if (fail.containsKey(key)) {
        return ok(command, args, fail[key]!.$2, fail[key]!.$1);
      }
      if (args[2] == '--table') {
        return ok(command, args, '{"step":$step,"state":"after"}\n');
      }
      final number = approved.steps[step].number;
      return ok(command, args, '{"step":$step,"node":"/dev/vda$number"}\n');
    }
    if (command == '/usr/bin/python3' && args[1].endsWith('_gpt.py')) {
      final spec = approved.approval['proofSpec'] as Map<String, dynamic>;
      return ok(
        command,
        args,
        jsonEncode(
          approved.plan.newTable
              ? {'snapshot': {}, 'state': 'before'}
              : {
                  'snapshot': {},
                  'preservationFingerprint':
                      approved.approval['preservationFingerprint'],
                  'slots': [
                    for (final s in spec['slots'] as List)
                      {'number': s['number'], 'state': 'before'},
                  ],
                },
        ),
      );
    }
    if (command == '/usr/bin/python3') {
      final key = args[2];
      if (fail.containsKey(key)) {
        return ok(command, args, fail[key]!.$2, fail[key]!.$1);
      }
      final step = approved.steps.firstWhere(
        (s) => args.contains('/dev/vda${s.number}') && s.kind != 'format',
      );
      final row = approved.row(step.number!);
      final bytes =
          (row.endSector - row.startSector + 1) * approved.logicalSectorBytes;
      return ok(command, args, '{"resized":true,"volumeBytes":$bytes}\n');
    }
    if (fail.containsKey(command)) {
      return ok(command, args, fail[command]!.$2, fail[command]!.$1);
    }
    // Review 1: localed's keyboard file of the live system.
    if (command == 'sh' &&
        args.length == 4 &&
        args[2] == 'ro-installer-keyboard') {
      final conf = keyboard;
      return conf == null
          ? ok(command, args, '', 3)
          : ok(command, args, '<$conf>');
    }
    // Phase 2a / F: the partition's MAJ:MIN and an opened mapper's chain.
    if (command == 'lsblk' && args.first == '-dnro') {
      return ok(command, args, '252:${args.last.substring('/dev/vda'.length)}');
    }
    if (command == 'lsblk' && args.first == '-nrs') {
      final n = args.last.substring('/dev/mapper/ro-luks-'.length);
      return ok(
        command,
        args,
        chains[args.last] ??
            '253:$n crypt\n252:$n part\n${approved.device.majorMinor} disk\n',
      );
    }
    return null;
  }

  /// Phase 2a / F: `lsblk -nrs` overrides per mapper.
  final chains = <String, String>{};

  /// Review 1: the live 00-keyboard.conf (null: none, US).
  String? keyboard;
}

StageContext contextFor(
  ApprovedManualV2Plan approved,
  CommandRunner runner, {
  bool supported = true,
  bool luks = true,
  List<String>? gate,
}) {
  final state = <String, dynamic>{
    'selectedDisk': approved.device.path,
    'partitionMethod': 'manual',
    'fileSystem': 'btrfs',
    '_approvedManualV2Plan': approved.json,
  };
  return StageContext(
    state: state,
    log: (_) {},
    onProgress: (_, _) {},
    commandRunner: runner,
    runCmd: (_, _, _, {isMock = false, allowedExitCodes = const [0]}) async =>
        true,
    approvedManualV2Plan: approved,
    manualV2Supported: supported,
    manualV2LuksSupported: luks,
    beforeFirstMutation: () async => gate?.add('gate'),
  );
}

List<String> describe(ScriptedRunner runner) => [
  for (final (command, args, _, _) in runner.calls)
    if (command == '/usr/bin/python3' && args[1] == manualV2PartitionWriter)
      '${args[2]} ${args[3]}'
    else if (command == '/usr/bin/python3' && args[1].endsWith('_gpt.py'))
      'probe'
    else if (command == '/usr/bin/python3')
      '${args[1].split('/').last} ${args.sublist(2).join(' ')}'
    else
      '$command ${args.join(' ')}',
];

void main() {
  setUpAll(() async {
    final result = await Process.run('python3', [
      'test/scripts/manual_v2_executor_oracle.py',
    ]);
    expect(result.exitCode, 0, reason: result.stderr.toString());
    oracle = jsonDecode(result.stdout as String) as Map<String, dynamic>;
  });

  test('sha256 matches FIPS 180-4 / hashlib', () {
    final vectors = {
      '': 'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
      'abc': 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad',
      'a' * 55:
          '9f4390f8d30c2dd92ec9f095b65e2b9ae9b0a925a5258e241c9f1e910f734318',
      'a' * 56:
          'b35439a4ac6f0948b6d6f9e3c6af0f5f590ce20f1bde7090ef7970686ec6738a',
      'a' * 64:
          'ffe054fe7ae0cb6dc65c3af9b61d5209f439851db43d0ba5997337df154668eb',
      'a' * 119:
          '31eba51c313a5c08226adf18d4a359cfdfd8d2e816b13f4af952f7ea6584dcfb',
      'a' * 1000:
          '41edece42d63e8d9bf515a9ba6932e1c20cbc9f5a5d134645adb5db1b9737ea3',
    };
    vectors.forEach((text, digest) {
      expect(sha256Hex(utf8.encode(text)), digest, reason: '${text.length}');
    });
    expect(
      sha256Hex([for (var i = 0; i < 3; i++) ...List.generate(256, (n) => n)]),
      'f3a25aa93aa2fbba28d79260535bbd6a5eb0fc1c24a8b0f04e12b484c1dfe363',
    );
  });

  group('approval', () {
    test('every helper approval parses and its program follows the plan', () {
      for (final name in oracle.keys) {
        final approved = ApprovedManualV2Plan.fromJson(approvalOf(name));
        expect(
          samePlanValue(
            approved.plan.intentJson,
            oracle[name]['approval']['intent'],
          ),
          isTrue,
          reason: name,
        );
        expect(
          approved.steps.where((s) => s.kind == 'format').length,
          approved.plan.partitions
              .where(
                (p) =>
                    p.operation == ManualV2Kind.create ||
                    p.operation == ManualV2Kind.format,
              )
              .length,
        );
      }
      expect(
        ApprovedManualV2Plan.fromJson(
          approvalOf('multi'),
        ).steps.map((s) => s.kind),
        [
          'shrink',
          'entry',
          'shrink',
          'entry',
          'entry',
          'grow',
          'create',
          'format',
          'format',
        ],
      );
      expect(
        ApprovedManualV2Plan.fromJson(approvalOf('multi')).inspectedResizes,
        2,
      );
    });

    test('D2: the EFI/fedora reuse verdict is an approval key', () async {
      final python = await Process.run('python3', [
        '-I',
        '-c',
        'import importlib.util, json, sys\n'
            'spec = importlib.util.spec_from_file_location("w", "linux/ro_installer_partition.py")\n'
            'w = importlib.util.module_from_spec(spec); spec.loader.exec_module(w)\n'
            'print(json.dumps(sorted(w.APPROVAL_KEYS)))',
      ]);
      expect(python.exitCode, 0, reason: python.stderr.toString());
      final keys = (jsonDecode(python.stdout as String) as List).toSet();
      expect(ApprovedManualV2Plan.approvalKeys, keys);
      expect(
        ApprovedManualV2Plan.approvalKeys,
        (oracle['mixed']['approval'] as Map).keys.toSet(),
      );
      expect(ApprovedManualV2Plan.approvalKeys, contains('reusesEspFedora'));
      expect(
        ApprovedManualV2Plan.fromJson(
          approvalOf('reusesFedora'),
        ).reusesEspFedora,
        isTrue,
      );
      expect(
        ApprovedManualV2Plan.fromJson(approvalOf('mixed')).reusesEspFedora,
        isFalse,
      );
      final cases = <String, Map<String, dynamic> Function()>{
        'missing': () =>
            approvalOf('mixed')..['approval'].remove('reusesEspFedora'),
        'not a bool': () =>
            approvalOf('mixed')..['approval']['reusesEspFedora'] = 1,
        'null': () =>
            approvalOf('mixed')..['approval']['reusesEspFedora'] = null,
        'new table': () =>
            approvalOf('newTable')..['approval']['reusesEspFedora'] = true,
        'blank disk': () =>
            approvalOf('blank')..['approval']['reusesEspFedora'] = true,
      };
      cases.forEach((name, value) {
        expect(
          () => ApprovedManualV2Plan.fromJson(value()),
          throwsFormatException,
          reason: name,
        );
      });
    });

    test('a tampered approval is refused', () {
      final cases = <String, void Function(Map<String, dynamic>)>{
        'extra key': (a) => a['extra'] = 1,
        'intent row': (a) =>
            ((a['intent']['partitions'] as List).last as Map)['typeGuid'] =
                'c12a7328-f81f-11d2-ba4b-00a0c93ec93b',
        'format order': (a) {
          final steps = a['steps'] as List;
          final last = steps.removeLast();
          steps.insert(steps.length - 1, last);
        },
        'missing format': (a) => (a['steps'] as List).removeLast(),
        'format before create': (a) {
          final steps = a['steps'] as List;
          final create = steps.indexWhere(
            (s) => (s as Map)['kind'] == 'create',
          );
          steps.add(steps.removeAt(create));
        },
        'shrink size': (a) =>
            ((a['steps'] as List).first as Map)['targetBytes'] += 1048576,
        'shrink fingerprint': (a) =>
            ((a['steps'] as List).first as Map)['inspectionFingerprint'] = 'x',
        'unknown kind': (a) =>
            ((a['steps'] as List).first as Map)['kind'] = 'move',
        'table step': (a) => (a['steps'] as List).insert(0, {'kind': 'table'}),
        'no fingerprint': (a) => a['preservationFingerprint'] = null,
      };
      cases.forEach((name, change) {
        final value = approvalOf('mixed');
        change(value['approval'] as Map<String, dynamic>);
        expect(
          () => ApprovedManualV2Plan.fromJson(value),
          throwsFormatException,
          reason: name,
        );
      });
      final blank = approvalOf('blank');
      (blank['approval'] as Map)['preservationFingerprint'] = 'a' * 64;
      expect(() => ApprovedManualV2Plan.fromJson(blank), throwsFormatException);
      final reuse = approvalOf('reuse');
      ((reuse['approval']['steps'] as List).first as Map)['numbers'] = [2];
      expect(() => ApprovedManualV2Plan.fromJson(reuse), throwsFormatException);
    });
  });

  group('mkfs whitelist', () {
    ManualPlanV2Partition row(String name, int number) =>
        ApprovedManualV2Plan.fromJson(approvalOf(name)).row(number);

    test('one fixed argv per file system; labels as their own argument', () {
      expect(manualV2MkfsCommand(row('mixed', 5), '/dev/vda5'), [
        'mkfs.ext4',
        '-F',
        '-m',
        '5',
        '-L',
        'boot',
        '/dev/vda5',
      ]);
      expect(manualV2MkfsCommand(row('mixed', 6), '/dev/vda6'), [
        'mkfs.btrfs',
        '-f',
        '-L',
        'RoASD',
        '/dev/vda6',
      ]);
      expect(manualV2MkfsCommand(row('mixed', 7), '/dev/vda7'), [
        'mkfs.xfs',
        '-f',
        '-L',
        'home',
        '/dev/vda7',
      ]);
      expect(manualV2MkfsCommand(row('mixed', 8), '/dev/vda8'), [
        'mkswap',
        '-L',
        'swap',
        '/dev/vda8',
      ]);
      expect(manualV2MkfsCommand(row('mixed', 2), '/dev/vda2'), isNull);
      expect(manualV2MkfsCommand(row('newTable', 1), '/dev/vda1'), [
        'mkfs.fat',
        '-F',
        '32',
        '/dev/vda1',
      ]);
      expect(
        () => manualV2MkfsCommand(row('mixed', 5), '/dev/vda5; rm'),
        throwsFormatException,
      );
      expect(
        () => manualV2MkfsCommand(row('mixed', 3), '/dev/vda3'),
        throwsFormatException,
      );
    });

    test('a label that is not canonical never reaches mkfs', () {
      final value = approvalOf('mixed');
      final rows = value['approval']['intent']['partitions'] as List;
      // Re-resolving refuses the plan before any command is built.
      (rows.firstWhere((r) => r['number'] == 6) as Map)['label'] = '-o x';
      expect(() => ApprovedManualV2Plan.fromJson(value), throwsFormatException);
    });
  });

  group('executor', () {
    test('runs every step in order and stops before mkfs', () async {
      final approved = ApprovedManualV2Plan.fromJson(approvalOf('multi'));
      final runner = ScriptedRunner(FakeDisk(approved).call);
      final gate = <String>[];
      final ctx = contextFor(approved, runner, gate: gate);
      final result = await partitionApprovedManualV2(ctx);
      expect(result.success, isTrue, reason: result.message);
      expect(gate, ['gate']);
      final calls = describe(runner);
      expect(calls.first, startsWith('sh -c'));
      expect(calls.sublist(1), [
        'lsblk -J -o NAME,TYPE,FSTYPE /dev/vda',
        'probe',
        '--node 0',
        'ro_installer_linuxfs.py --shrink ext4 /dev/vda2 ${20 << 30} '
            '${'a' * 64}',
        '--table 1',
        '--node 2',
        'ro_installer_ntfs.py --shrink /dev/vda3 ${30 << 30} ${'a' * 64}',
        '--table 3',
        '--table 4',
        '--node 5',
        'ro_installer_linuxfs.py --grow xfs /dev/vda4 ${20 << 30}',
        '--table 6',
      ]);
      expect(ctx.manualV2NextStep, 7);
      // Resizes and (Task 4b F4) table steps run without a timeout: the
      // session never kills them half way; node proofs keep theirs.
      for (final (command, args, _, timeout) in runner.calls) {
        if (command == '/usr/bin/python3' &&
            (args.contains('--shrink') || args.contains('--grow'))) {
          expect(timeout, isNull);
        }
        if (args.contains('--table')) expect(timeout, isNull);
        if (args.contains('--node')) expect(timeout, manualV2NodeTimeout);
      }
      final formatted = await formatApprovedManualV2(ctx);
      expect(formatted.success, isTrue, reason: formatted.message);
      // Task 4b F5: the node is proven again right before its mkfs.
      expect(describe(runner).sublist(calls.length), [
        '--node 7',
        'wipefs -a /dev/vda5',
        '--node 7',
        'mkfs.btrfs -f /dev/vda5',
        '--node 8',
        'wipefs -a /dev/vda6',
        '--node 8',
        'mkfs.ext4 -F -m 5 /dev/vda6',
      ]);
    });

    test('new table and none: one table step, wipefs without mkfs', () async {
      final approved = ApprovedManualV2Plan.fromJson(approvalOf('blank'));
      final runner = ScriptedRunner(FakeDisk(approved).call);
      final ctx = contextFor(approved, runner);
      expect((await partitionApprovedManualV2(ctx)).success, isTrue);
      expect((await formatApprovedManualV2(ctx)).success, isTrue);
      expect(describe(runner).sublist(1).where((c) => !c.startsWith('mkfs')), [
        'lsblk -J -o NAME,TYPE,FSTYPE /dev/vda',
        'probe',
        '--table 0',
        '--node 1',
        'wipefs -a /dev/vda1',
        '--node 1',
        '--node 2',
        'wipefs -a /dev/vda2',
        '--node 2',
        '--node 3',
        'wipefs -a /dev/vda3',
        '--node 3',
      ]);
      final mixed = ApprovedManualV2Plan.fromJson(approvalOf('mixed'));
      final mixedRunner = ScriptedRunner(FakeDisk(mixed).call);
      final mixedCtx = contextFor(mixed, mixedRunner);
      expect((await partitionApprovedManualV2(mixedCtx)).success, isTrue);
      final before = mixedRunner.calls.length;
      expect((await formatApprovedManualV2(mixedCtx)).success, isTrue);
      // Slot 2 is formatted to `none`: its signatures go, no mkfs runs.
      expect(describe(mixedRunner).sublist(before, before + 2), [
        '--node 4',
        'wipefs -a /dev/vda2',
      ]);
      expect(describe(mixedRunner)[before + 2], '--node 5');
    });

    test(
      'LVM, RAID, LUKS or multipath on the disk stops before the gate',
      () async {
        // Task 4b F1: the same lsblk topology guard as the full-disk and free-space paths.
        final approved = ApprovedManualV2Plan.fromJson(approvalOf('multi'));
        String tree(String type, String fs) => jsonEncode({
          'blockdevices': [
            {
              'name': 'vda',
              'type': 'disk',
              'fstype': null,
              'children': [
                {'name': 'vda2', 'type': 'part', 'fstype': fs},
                if (type.isNotEmpty)
                  {
                    'name': 'vda3',
                    'type': 'part',
                    'fstype': fs,
                    'children': [
                      {'name': 'md0', 'type': type, 'fstype': null},
                    ],
                  },
              ],
            },
          ],
        });
        final cases =
            <
              String,
              (
                CommandResult Function(String, List<String>),
                Map<String, dynamic>,
              )
            >{
              'lvm member': ((c, a) => ok(c, a, tree('', 'LVM2_member')), {}),
              'md array': (
                (c, a) => ok(c, a, tree('raid1', 'linux_raid_member')),
                {},
              ),
              'imsm member': (
                (c, a) => ok(c, a, tree('', 'isw_raid_member')),
                {},
              ),
              'luks': ((c, a) => ok(c, a, tree('crypt', 'crypto_LUKS')), {}),
              'lsblk failed': ((c, a) => ok(c, a, '', 1), {}),
              'lsblk garbage': ((c, a) => ok(c, a, '{'), {}),
              'known from discovery': (
                (c, a) => ok(c, a, ''),
                {
                  'unsupportedStorageBlockers': ['unsupported_lvm'],
                },
              ),
            };
        for (final MapEntry(key: name, value: (lsblk, extra))
            in cases.entries) {
          final disk = FakeDisk(approved);
          final runner = ScriptedRunner(
            (command, args, stdin) => command == 'lsblk'
                ? lsblk(command, args)
                : disk.call(command, args, stdin),
          );
          final gate = <String>[];
          final ctx = contextFor(approved, runner, gate: gate);
          ctx.state.addAll(extra);
          final result = await partitionApprovedManualV2(ctx);
          expect(result.success, isFalse, reason: name);
          expect(gate, isEmpty, reason: name);
          expect(
            describe(runner).where((c) => c == 'probe'),
            isEmpty,
            reason: name,
          );
          expect(
            describe(runner).where((c) => c.startsWith('--')),
            isEmpty,
            reason: name,
          );
        }
        // A plain disk passes.
        final runner = ScriptedRunner(
          (command, args, stdin) => command == 'lsblk'
              ? ok(command, args, tree('', 'ntfs'))
              : FakeDisk(approved).call(command, args, stdin),
        );
        expect(
          (await partitionApprovedManualV2(
            contextFor(approved, runner),
          )).success,
          isTrue,
        );
      },
    );

    test('Phase 2a / F: an encrypted row is wiped, luksFormatted and opened '
        '(keyed, each on a freshly proven node), mkfs on its mapper, then '
        'closed', () async {
      final approved = ApprovedManualV2Plan.fromJson(approvalOf('luks'));
      final runner = ScriptedRunner(FakeDisk(approved).call);
      final ctx = contextFor(approved, runner);
      expect((await partitionApprovedManualV2(ctx)).success, isTrue);
      expect(
        runner.calls.first.$2.join(' '),
        contains(
          'ro-installer-tools /usr/lib/systemd/systemd-cryptsetup '
          '/usr/sbin/cryptsetup mkfs.btrfs',
        ),
        reason: 'the tools check names cryptsetup and systemd-cryptsetup',
      );
      final before = runner.calls.length;
      expect((await formatApprovedManualV2(ctx)).success, isTrue);
      expect(describe(runner).sublist(before), [
        '--node 1',
        'wipefs -a /dev/vda5',
        '--node 1',
        'mkfs.ext4 -F -m 5 /dev/vda5',
        '--node 2',
        'wipefs -a /dev/vda6',
        '--node 2',
        'KEYED /usr/sbin/cryptsetup luksFormat --type luks2 --batch-mode '
            '--key-file=- /dev/vda6',
        '--node 2',
        'lsblk -dnro MAJ:MIN /dev/vda6',
        'KEYED /usr/sbin/cryptsetup open --type luks2 --key-file=- /dev/vda6 '
            'ro-luks-6',
        'lsblk -nrs -o MAJ:MIN,TYPE /dev/mapper/ro-luks-6',
        'mkfs.btrfs -f /dev/mapper/ro-luks-6',
        'test -e /dev/mapper/ro-luks-6',
        '/usr/sbin/cryptsetup close ro-luks-6',
        '--node 3',
        'wipefs -a /dev/vda7',
        '--node 3',
        'KEYED /usr/sbin/cryptsetup luksFormat --type luks2 --batch-mode '
            '--key-file=- /dev/vda7',
        '--node 3',
        'lsblk -dnro MAJ:MIN /dev/vda7',
        'KEYED /usr/sbin/cryptsetup open --type luks2 --key-file=- /dev/vda7 '
            'ro-luks-7',
        'lsblk -nrs -o MAJ:MIN,TYPE /dev/mapper/ro-luks-7',
        'mkfs.xfs -f /dev/mapper/ro-luks-7',
        'test -e /dev/mapper/ro-luks-7',
        '/usr/sbin/cryptsetup close ro-luks-7',
        '--node 4',
        'wipefs -a /dev/vda8',
        '--node 4',
        'mkswap /dev/vda8',
      ]);
      expect(ctx.openLuksMappers, isEmpty);
      // No command of the engine carries anything on stdin for cryptsetup.
      expect(
        runner.calls.where((c) => c.$1.contains('cryptsetup') && c.$3 != null),
        isEmpty,
      );
    });

    test(
      'Phase 2a / F: a failing LUKS step stops before the next write',
      () async {
        for (final (fail, last) in [
          ('luksFormat', 'luksFormat'),
          ('open', 'open'),
        ]) {
          final approved = ApprovedManualV2Plan.fromJson(approvalOf('luks'));
          final runner = ScriptedRunner(FakeDisk(approved).call)
            ..keyedFail.add(fail);
          final ctx = contextFor(approved, runner);
          expect((await partitionApprovedManualV2(ctx)).success, isTrue);
          expect((await formatApprovedManualV2(ctx)).success, isFalse);
          final tail = describe(runner).lastWhere((c) => c.contains('KEYED'));
          expect(tail, contains(last), reason: fail);
          expect(
            describe(
              runner,
            ).where((c) => c.contains('ro-luks-6') && c.startsWith('mkfs')),
            isEmpty,
          );
          // Review 4: a failed open stays listed (it may have made the
          // mapper); the cleanup closes it or finds it absent.
          expect(ctx.openLuksMappers, fail == 'open' ? {6} : isEmpty);
          expect(await closeOpenLuksMappers(ctx), isTrue);
          expect(ctx.openLuksMappers, isEmpty);
        }
        // Review 5: a mapper on another partition never gets mkfs.
        {
          final approved = ApprovedManualV2Plan.fromJson(approvalOf('luks'));
          final disk = FakeDisk(approved)
            ..chains['/dev/mapper/ro-luks-6'] =
                '253:6 crypt\n252:9 part\n${approved.device.majorMinor} disk\n';
          final runner = ScriptedRunner(disk.call);
          final ctx = contextFor(approved, runner);
          expect((await partitionApprovedManualV2(ctx)).success, isTrue);
          expect((await formatApprovedManualV2(ctx)).success, isFalse);
          expect(
            describe(runner).where((c) => c.startsWith('mkfs.btrfs')),
            isEmpty,
          );
        }
        // An absent mapper counts as closed (no cryptsetup close).
        {
          final approved = ApprovedManualV2Plan.fromJson(approvalOf('luks'));
          final runner = ScriptedRunner(
            FakeDisk(approved, fail: {'test': (1, '')}).call,
          );
          final ctx = contextFor(approved, runner)..openLuksMappers.add(7);
          expect(await closeOpenLuksMappers(ctx), isTrue);
          expect(describe(runner).where((c) => c.contains('close')), isEmpty);
        }
        // mkfs on the opened mapper fails: the mapper stays listed for cleanup.
        final approved = ApprovedManualV2Plan.fromJson(approvalOf('luks'));
        final runner = ScriptedRunner(
          FakeDisk(approved, fail: {'mkfs.btrfs': (1, '')}).call,
        );
        final ctx = contextFor(approved, runner);
        expect((await partitionApprovedManualV2(ctx)).success, isTrue);
        expect((await formatApprovedManualV2(ctx)).success, isFalse);
        expect(ctx.openLuksMappers, {6});
        expect(await closeOpenLuksMappers(ctx), isTrue);
        expect(ctx.openLuksMappers, isEmpty);
      },
    );

    test('Phase 2a / F review 1: the live layout becomes the console keymap; '
        'an unmappable one refuses encryption before any write', () async {
      final approved = ApprovedManualV2Plan.fromJson(approvalOf('luks'));
      final disk = FakeDisk(approved)
        ..keyboard =
            'Section "InputClass"\n  Option "XkbLayout" "tr"\nEndSection\n';
      final ctx = contextFor(approved, ScriptedRunner(disk.call));
      expect((await partitionApprovedManualV2(ctx)).success, isTrue);
      expect(ctx.luksKeyboard!.consoleKeymap, 'trq');
      for (final layout in ['us,tr', 'cn']) {
        final bad = FakeDisk(approved)
          ..keyboard = 'Option "XkbLayout" "$layout"\n';
        final runner = ScriptedRunner(bad.call);
        final gate = <String>[];
        final result = await partitionApprovedManualV2(
          contextFor(approved, runner, gate: gate),
        );
        expect(result.code, 'UNSUPPORTED_MODE', reason: layout);
        expect(gate, isEmpty);
        expect(describe(runner).where((c) => c.startsWith('--table')), isEmpty);
      }
      // A plan without encrypted rows never reads it.
      final plain = ApprovedManualV2Plan.fromJson(approvalOf('mixed'));
      final runner = ScriptedRunner(FakeDisk(plain).call);
      await partitionApprovedManualV2(contextFor(plain, runner));
      expect(
        describe(runner).where((c) => c.contains('ro-installer-keyboard')),
        isEmpty,
      );
    });

    test('Phase 2a / F: mkfs only on its own mapper for an encrypted row, '
        'never on a mapper for a plain one', () {
      final approved = ApprovedManualV2Plan.fromJson(approvalOf('luks'));
      final root = approved.row(6),
          home = approved.row(7),
          boot = approved.row(5);
      expect(manualV2MkfsCommand(root, '/dev/mapper/ro-luks-6'), [
        'mkfs.btrfs',
        '-f',
        '/dev/mapper/ro-luks-6',
      ]);
      for (final (row, node) in [
        (root, '/dev/vda6'),
        (root, '/dev/mapper/ro-luks-7'),
        (home, '/dev/mapper/ro-luks-6'),
        (boot, '/dev/mapper/ro-luks-5'),
      ]) {
        expect(
          () => manualV2MkfsCommand(row, node),
          throwsFormatException,
          reason: '${row.number} $node',
        );
      }
    });

    test('Phase 2a / F: encrypted rows need the LUKS build gate: nothing runs '
        'without it', () async {
      final approved = ApprovedManualV2Plan.fromJson(approvalOf('luksHome'));
      final runner = ScriptedRunner(FakeDisk(approved).call);
      final gate = <String>[];
      final result = await partitionApprovedManualV2(
        contextFor(approved, runner, luks: false, gate: gate),
      );
      expect(result.code, 'UNSUPPORTED_MODE');
      expect(runner.calls, isEmpty);
      expect(gate, isEmpty);
      expect(manualV2LuksImplemented, isFalse);
      expect(
        File('lib/models/manual_v2_luks.dart').readAsStringSync(),
        contains(
          "const manualV2LuksImplemented = bool.fromEnvironment('RO_MANUAL_V2_LUKS');",
        ),
      );
      // A plain plan is unaffected by the LUKS gate.
      final plain = ApprovedManualV2Plan.fromJson(approvalOf('mixed'));
      final plainRunner = ScriptedRunner(FakeDisk(plain).call);
      expect(
        (await partitionApprovedManualV2(
          contextFor(plain, plainRunner, luks: false),
        )).success,
        isTrue,
      );
    });

    test('Phase 2a / F: the install service refuses encrypted rows before any '
        'command unless the LUKS gate is on', () async {
      for (final luks in [false, true]) {
        final runner = ScriptedRunner((command, args, stdin) => null);
        final service = InstallService(
          commandRunner: runner,
          manualV2Supported: true,
          manualV2LuksSupported: luks,
          sessionFactory: (_) async => throw StateError('no session here'),
        );
        await service.runInstall(
          {
            'selectedDisk': '/dev/vda',
            'partitionMethod': 'manual',
            'fileSystem': 'btrfs',
            '_approvedManualV2Plan': approvalOf('luks'),
          },
          (_, _) {},
          (_) {},
          isMock: true,
        );
        if (!luks) {
          expect(service.lastOutcome?.primaryFailure, 'UNSUPPORTED_MODE');
          expect(runner.calls, isEmpty);
        } else {
          expect(
            service.lastOutcome?.primaryFailure,
            isNot('UNSUPPORTED_MODE'),
          );
        }
      }
    });

    test('unsupported until mounting exists: nothing runs at all', () async {
      final approved = ApprovedManualV2Plan.fromJson(approvalOf('multi'));
      final runner = ScriptedRunner(FakeDisk(approved).call);
      final gate = <String>[];
      final result = await partitionApprovedManualV2(
        contextFor(approved, runner, supported: false, gate: gate),
      );
      expect(result.success, isFalse);
      expect(result.code, 'UNSUPPORTED_MODE');
      expect(runner.calls, isEmpty);
      expect(gate, isEmpty);
      expect(manualV2MountingImplemented, isFalse);
    });

    test('G7: the v2 install switch is the RO_MANUAL_V2 build define, off '
        'unless a VM test build passes it', () {
      // `flutter test` runs without --dart-define: the default build is off.
      expect(const bool.fromEnvironment('RO_MANUAL_V2'), isFalse);
      expect(
        manualV2MountingImplemented,
        const bool.fromEnvironment('RO_MANUAL_V2'),
      );
      final source = File(
        'lib/services/install_stages/manual_v2_execution.dart',
      ).readAsStringSync();
      expect(
        source,
        contains(
          "const manualV2MountingImplemented = bool.fromEnvironment('RO_MANUAL_V2');",
        ),
      );
      final spec = File('ro-installer.spec').readAsStringSync();
      expect(
        spec,
        contains(
          'flutter build linux --release '
          '%{?ro_manual_v2:--dart-define=RO_MANUAL_V2=true}',
        ),
      );
      expect(
        spec,
        contains(
          'dart compile exe %{?ro_manual_v2:-DRO_MANUAL_V2=true} '
          'bin/privileged_backend.dart',
        ),
      );
      final build = File('scripts/01-build-rpm.sh').readAsStringSync();
      expect(build, contains('RO_INSTALLER_ENABLE_MANUAL_V2:-0'));
      expect(build, contains('"ro_manual_v2 1"'));
    });

    test('each failure stops the program before the next write', () async {
      final approved = ApprovedManualV2Plan.fromJson(approvalOf('multi'));
      final failures = <String, (Map<String, (int, String)>, String, String?)>{
        // A read-only drift: refused before the gate.
        'drifted': ({'probe': (2, '')}, 'probe', null),
        'tool missing': ({'sh': (1, '')}, 'sh', null),
        'node refused': (
          {'--node 0': (3, '{"step":0,"refusal":"unchanged"}')},
          '--node 0',
          'SHRINK_REFUSED',
        ),
        'shrink refused': (
          {'--shrink': (0, '{"refusal":"trial_failed"}')},
          'ro_installer_linuxfs.py --shrink',
          'SHRINK_REFUSED',
        ),
        'shrink failed': (
          {'--shrink': (0, '{"refusal":"resize_failed"}')},
          'ro_installer_linuxfs.py --shrink',
          'SHRINK_INCOMPLETE',
        ),
        'shrink lost': (
          {'--shrink': (2, '')},
          'ro_installer_linuxfs.py --shrink',
          'SHRINK_INCOMPLETE',
        ),
        'table unchanged': (
          {'--table 1': (3, '{"step":1,"refusal":"unchanged"}')},
          '--table 1',
          null,
        ),
        'table unknown': ({'--table 3': (2, '')}, '--table 3', null),
        'table wrong step': (
          {'--table 3': (0, '{"step":4,"state":"after"}')},
          '--table 3',
          null,
        ),
        'grow refused': (
          {'--grow': (0, '{"refusal":"dirty"}')},
          'ro_installer_linuxfs.py --grow',
          null,
        ),
        'grow too big': (
          {'--grow': (0, '{"resized":true,"volumeBytes":${41 << 30}}')},
          'ro_installer_linuxfs.py --grow',
          null,
        ),
      };
      for (final MapEntry(key: name, value: (fail, last, code))
          in failures.entries) {
        final disk = FakeDisk(
          approved,
          fail: {
            for (final MapEntry(:key, :value) in fail.entries)
              key == 'probe' ? 'unused' : key: value,
          },
        );
        final runner = ScriptedRunner(
          (command, args, stdin) =>
              name == 'drifted' &&
                  args.length > 1 &&
                  args[1].endsWith('_gpt.py')
              ? ok(command, args, '', 2)
              : disk.call(command, args, stdin),
        );
        final ctx = contextFor(approved, runner);
        final result = await partitionApprovedManualV2(ctx);
        expect(result.success, isFalse, reason: name);
        expect(result.code, code, reason: name);
        // Phase 2a / u5: the reason names the cause by a fixed token.
        final cause = {
          'node refused': 'küçültülmedi (node)',
          'shrink refused': 'küçültülmedi (trial_failed)',
          'shrink failed': 'küçültülmüş olabilir (resize_failed)',
          'shrink lost': 'küçültülmüş olabilir (no_answer)',
          'grow refused': 'büyütülmedi (dirty)',
          'grow too big': 'yarım kalmış olabilir (unexpected)',
        }[name];
        if (cause != null) {
          expect(result.message, contains(cause), reason: name);
        }
        expect(describe(runner).last, startsWith(last), reason: name);
        expect(ctx.manualV2NextStep, isNull, reason: name);
        expect(
          (await formatApprovedManualV2(ctx)).success,
          isFalse,
          reason: name,
        );
      }
      // A mkfs never runs on a node the writer did not prove, nor after a failed wipefs.
      for (final fail in [
        {'--node 7': (2, '')},
        {'wipefs': (1, '')},
      ]) {
        final runner = ScriptedRunner(FakeDisk(approved, fail: fail).call);
        final ctx = contextFor(approved, runner);
        expect((await partitionApprovedManualV2(ctx)).success, isTrue);
        expect((await formatApprovedManualV2(ctx)).success, isFalse);
        expect(describe(runner).where((c) => c.startsWith('mkfs')), isEmpty);
      }
      // Task 4b F5: nor when the proof right before it fails or names another node.
      for (final second in [
        ok('/usr/bin/python3', [], '', 2),
        ok('/usr/bin/python3', [], '{"step":7,"node":"/dev/vda9"}\n'),
      ]) {
        final disk = FakeDisk(approved);
        var nodes7 = 0;
        final runner = ScriptedRunner((command, args, stdin) {
          if (args.length > 3 && args[2] == '--node' && args[3] == '7') {
            if (++nodes7 == 2) return second;
          }
          return disk.call(command, args, stdin);
        });
        final ctx = contextFor(approved, runner);
        expect((await partitionApprovedManualV2(ctx)).success, isTrue);
        expect((await formatApprovedManualV2(ctx)).success, isFalse);
        expect(nodes7, 2);
        expect(describe(runner).where((c) => c.startsWith('mkfs')), isEmpty);
        expect(describe(runner).last, '--node 7');
      }
    });
  });

  group('backend', () {
    test('v2 payload: digest echo, caps and the gate budget', () async {
      final value = approvalOf('multi');
      final approved = ApprovedManualV2Plan.fromJson(value);
      final payload = {
        'protocolVersion': 1,
        'operation': 'install-manual',
        'disk': approved.device.path,
        'expectedDevice': approved.device.expected,
        'retainedSystems': <Object?>[],
        'bootMenu': 'hidden',
        'confirmedPlan': value['approval'],
        'sourceSnapshot': value['snapshot'],
      };
      final line = jsonEncode(payload);
      final digest = sha256Hex(utf8.encode(line));
      for (final echo in [digest, 'b' * 64]) {
        final frames = <Map<String, dynamic>>[];
        final engine = _Engine();
        final code = await runPrivilegedBackend(
          Stream.value(
            utf8.encode(
              '$line\n${jsonEncode({'protocolVersion': 1, 'type': 'continue', 'device': approved.device.json, 'payloadDigest': echo})}\n',
            ),
          ),
          frames.add,
          service: engine,
          rootCheck: () async => true,
        );
        expect(frames.firstWhere((f) => f['type'] == 'ready'), {
          'protocolVersion': 1,
          'type': 'ready',
          'payloadDigest': digest,
        });
        expect(code, echo == digest ? 0 : 9);
        expect(engine.state?['_approvedManualV2Plan'], isNotNull);
      }
      // A non-v2 line keeps the old 32768-byte cap.
      final frames = <Map<String, dynamic>>[];
      final big = jsonEncode({
        ...payload,
        'operation': 'install-full-disk',
        'pad': 'x' * 40000,
      });
      expect(
        await runPrivilegedBackend(
          Stream.value(utf8.encode('$big\n')),
          frames.add,
          service: _Engine(),
          rootCheck: () async => true,
        ),
        9,
      );
      expect(
        backendGateTimeout('install-manual', manualV2Resizes: 2),
        const Duration(seconds: 560),
      );
      expect(backendGateTimeout('install-manual'), const Duration(seconds: 45));
      expect(
        backendV2InputLimit,
        greaterThan(ManualPlanV2Rules.maxBackendBytes),
      );
    });

    test('install service refuses a v2 layout before any command', () async {
      final value = approvalOf('mixed');
      final runner = ScriptedRunner((command, args, stdin) => null);
      final service = InstallService(commandRunner: runner);
      final ok = await service.runInstall(
        {
          'selectedDisk': '/dev/vda',
          'partitionMethod': 'manual',
          'fileSystem': 'btrfs',
          '_approvedManualV2Plan': value,
        },
        (_, _) {},
        (_) {},
        isMock: true,
      );
      expect(ok, isFalse);
      expect(service.lastOutcome?.primaryFailure, 'UNSUPPORTED_MODE');
      expect(runner.calls, isEmpty);
    });
  });
}

class _Engine extends InstallService {
  Map<String, dynamic>? state;
  @override
  Future<bool> runInstall(
    Map<String, dynamic> state,
    void Function(double, String) onProgress,
    void Function(String) onTechnicalLog, {
    bool isMock = false,
    InstallTranslator? translate,
    Future<void> Function()? beforeFirstMutation,
    void Function(int)? onStage,
    void Function(CopyProgress)? onCopyProgress,
  }) async {
    this.state = Map.of(state);
    await beforeFirstMutation!();
    return true;
  }
}
