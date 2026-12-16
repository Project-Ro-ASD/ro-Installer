import 'dart:convert';
import 'dart:io';

import 'package:ro_installer/models/approved_manual_v2_plan.dart';
import 'package:ro_installer/models/gpt_disk_snapshot.dart';
import 'package:ro_installer/models/installer_handoff.dart';
import 'package:ro_installer/models/manual_plan_v2.dart';
import 'package:ro_installer/models/manual_v2_luks.dart';
import 'package:ro_installer/models/manual_v2_mount_layout.dart';
import 'package:ro_installer/models/manual_v2_target.dart';
import 'package:ro_installer/services/command_runner.dart';
import 'package:ro_installer/services/fake_command_runner.dart';
import 'package:ro_installer/services/install_preflight.dart';
import 'package:ro_installer/services/install_service.dart';
import 'package:ro_installer/services/install_stages/bootloader_stage.dart';
import 'package:ro_installer/services/install_stages/file_copy_stage.dart';
import 'package:ro_installer/services/install_stages/fstab_verification.dart';
import 'package:ro_installer/services/install_stages/manual_v2_identities.dart';
import 'package:ro_installer/services/install_stages/post_install_validation_stage.dart';
import 'package:ro_installer/services/install_stages/selinux_relabel.dart';
import 'package:ro_installer/services/install_stages/stage_context.dart';
import 'package:ro_installer/services/install_stages/target_finalization_stage.dart';
import 'package:ro_installer/services/mount_session.dart';
import 'package:test/test.dart';

import '../support/prepared_source.dart';

/// Approvals exactly as the helper builds them (test/scripts/manual_v2_executor_oracle.py).
late final Map<String, dynamic> oracle;
ApprovedManualV2Plan approvalOf(String name) => ApprovedManualV2Plan.fromJson(
  jsonDecode(jsonEncode(oracle[name])) as Map<String, dynamic>,
);

/// Oracle cases whose layout can be mounted (not `belowReadOnly`).
List<String> mountableCases() => [
  for (final name in oracle.keys)
    if ((() {
      try {
        ManualV2MountLayout.fromPlan(approvalOf(name).plan);
        return true;
      } on FormatException {
        return false;
      }
    })())
      name,
];

/// A kept ESP is mounted the protected way; this session says it still is.
class ProtectedSession extends SimulatedMountSession {
  ProtectedSession(super.runner);
  @override
  Future<bool> verifyProtectedEsp() async => true;
}

/// The target as a healthy v2 install leaves it: every row `/dev/vda<n>` with
/// UUID uuid(n); each override breaks one aspect.
class Target extends CommandRunner {
  Target(this.approved) : layout = ManualV2MountLayout.fromPlan(approved.plan);
  final ApprovedManualV2Plan approved;
  final ManualV2MountLayout layout;
  final calls = <(String, List<String>)>[];
  final writes = <String, String>{};
  final files = <String, String>{};

  /// node -> blkid -p export text.
  final probe = <String, String>{};

  /// `UUID=x` / `PARTUUID=x` -> devices blkid finds.
  final devices = <String, List<String>>{};

  /// mount target -> findmnt FSTYPE,UUID,FSROOT,SOURCE line.
  final mounts = <String, String>{};

  /// node -> wipefs TYPE lines.
  final signatures = <String, String>{};

  /// mount target -> `btrfs property get -t inode <target> compression`.
  final properties = <String, String>{};
  final failing = <String>{};

  /// The live system's mounts as stage 5 reads them (findmnt --json).
  String sourceMounts = '{"filesystems":[{"target":"/","fstype":"overlay"}]}';

  /// `chroot /mnt findmnt --verify` output; when set it exits 1 (VM fm9b).
  String? fstabVerifyFailure;
  String rootMount = 'btrfs /root';
  String? rootUuid;

  /// `grub2-probe --target=fs_uuid|fs /boot/grub2` overrides.
  String? grubProbeUuid, grubProbeFs;

  /// Exit code of grub2-probe (its output stays right).
  int grubProbeExit = 0;

  /// `grub2-editenv - list`; by default what Fedora leaves: a /boot inside a
  /// Btrfs root also has 10_linux's blsdir and editenv's raw env_block.
  String? envList;
  String get defaultEnvList =>
      !hasBoot &&
          approved.plan.partitions.any(
            (p) => p.mountPoint == '/' && p.fileSystem == 'btrfs',
          )
      ? 'env_block=512+1\nblsdir=/root/boot/loader/entries\nboot_success=1\n'
      : 'boot_success=1\n';

  String node(int n) => '/dev/vda$n';

  /// Phase 2a / F: an encrypted row's file system is on its mapper.
  String source(int n) => row(n).encrypt ? '/dev/mapper/ro-luks-$n' : node(n);

  /// `cryptsetup luksDump <partition>` overrides (default: LUKS2, luksUuid).
  final dumps = <String, String>{};
  String luksDump(int n) =>
      'LUKS header information\nVersion:       \t2\nEpoch:         \t3\n'
      'UUID:          \t${luksUuid(n)}\nLabel:         \t(no label)\n';
  int numberOf(String device) => int.parse(
    device.startsWith('/dev/mapper/ro-luks-')
        ? device.substring('/dev/mapper/ro-luks-'.length)
        : device.substring('/dev/vda'.length),
  );
  ManualPlanV2Partition row(int n) =>
      approved.plan.partitions.firstWhere((p) => p.number == n);
  String guidOf(int n) =>
      row(n).partitionGuid ??
      ((approved.approval['allocationGuids'] as Map)['partitions'] as Map)['$n']
          as String;

  CommandResult answer(
    String command,
    List<String> args,
    String stdout, [
    int code = 0,
  ]) => CommandResult(
    command: command,
    args: args,
    exitCode: code,
    // Both production runners hand back trimmed output
    // (BoundedCommandOutput.value): `cat` of a file loses its final newline
    // (VM campaigns 1 and 2: stage 8's fstab comparison failed on it).
    stdout: stdout.trim(),
    stderr: '',
    started: true,
  );

  @override
  Future<CommandResult> run(
    String command,
    List<String> args, {
    bool isMock = false,
    CommandLogCallback? onLog,
    Duration? timeout,
    String? stdinText,
  }) async {
    calls.add((command, args));
    final line = '$command ${args.join(' ')}';
    if (failing.any(line.startsWith)) return answer(command, args, '', 1);
    if (fstabVerifyFailure != null &&
        line == 'chroot /mnt findmnt --verify --tab-file /etc/fstab') {
      return answer(command, args, fstabVerifyFailure!, 1);
    }
    if (stdinText != null) {
      writes[args.last] = stdinText;
      return answer(command, args, '');
    }
    final rows = [
      for (final p in approved.plan.partitions)
        if (p.mountPoint != null) p.number,
    ];
    if (command == 'blkid' && args.first == '-c') {
      final token = args.last;
      if (devices.containsKey(token)) {
        return answer(command, args, devices[token]!.join('\n'));
      }
      for (final n in rows) {
        if (token == 'PARTUUID=${guidOf(n)}' ||
            row(n).encrypt && token == 'UUID=${luksUuid(n)}') {
          return answer(command, args, '${node(n)}\n');
        }
        if (token == 'UUID=${uuid(n)}') {
          return answer(command, args, '${source(n)}\n');
        }
      }
      return answer(command, args, '', 2);
    }
    if (command == 'blkid' && args.first == '-p') {
      final n = numberOf(args.last);
      final mapper = args.last.startsWith('/dev/mapper/');
      return answer(
        command,
        args,
        probe[args.last] ??
            (mapper
                ? 'DEVNAME=${args.last}\nUUID=${uuid(n)}\n'
                      'TYPE=${row(n).fileSystem}\n'
                : row(n).encrypt
                ? 'DEVNAME=${args.last}\nUUID=${luksUuid(n)}\nVERSION=2\n'
                      'TYPE=crypto_LUKS\nPART_ENTRY_SCHEME=gpt\n'
                      'PART_ENTRY_UUID=${guidOf(n)}\n'
                : 'DEVNAME=${args.last}\nUUID=${uuid(n)}\n'
                      'TYPE=${row(n).fileSystem}\n'
                      'PART_ENTRY_SCHEME=gpt\nPART_ENTRY_UUID=${guidOf(n)}\n'),
      );
    }
    if (command == 'wipefs') {
      final n = numberOf(args.last);
      return answer(
        command,
        args,
        signatures[args.last] ??
            // Real wipefs lists a FAT file system once per magic offset
            // (0x52, 0x0, 0x1fe); every other type once (VM campaign 1);
            // LUKS2 twice (primary and secondary header).
            (row(n).fileSystem == 'vfat'
                ? 'vfat\nvfat\nvfat\n'
                : row(n).encrypt && !args.last.startsWith('/dev/mapper/')
                ? 'crypto_LUKS\ncrypto_LUKS\n'
                : '${row(n).fileSystem}\n'),
      );
    }
    if (command == '/usr/sbin/cryptsetup' && args.first == 'luksDump') {
      return answer(
        command,
        args,
        dumps[args.last] ?? luksDump(numberOf(args.last)),
      );
    }
    // Review 1: stage 7 writes the console keyboard.
    if (command == 'sh' &&
        args.length == 4 &&
        args[1] == manualV2LuksVconsoleScript) {
      writes['/mnt/etc/vconsole.conf'] = args[3];
      return answer(command, args, '');
    }
    if (command == 'sh' && args.length == 4 && args[1] == exactFileReadScript) {
      // The markers keep the file's own edges through the runner's trim.
      final path = args.last;
      if (!files.containsKey(path) && !writes.containsKey(path)) {
        return answer(command, args, '<', 1);
      }
      return answer(command, args, '<${files[path] ?? writes[path]}>');
    }
    if (command == 'cat') {
      final path = args.single;
      return answer(command, args, files[path] ?? writes[path] ?? '');
    }
    if (command == 'findmnt') {
      if (args.join(' ') == '--json --list --output TARGET,FSTYPE') {
        return answer(command, args, sourceMounts);
      }
      if (args.length == 5 && args[2] == 'FSTYPE,UUID,FSROOT,SOURCE') {
        final target = args.last;
        if (mounts.containsKey(target)) {
          return answer(command, args, mounts[target]!);
        }
        final m = layout.mounts.firstWhere((m) => m.target == target);
        final root = m.subvolume == null ? '/' : '/${m.subvolume}';
        return answer(
          command,
          args,
          '${m.type} ${uuid(m.number)} $root '
          '${m.subvolume == null ? source(m.number) : '${source(m.number)}[$root]'}\n',
        );
      }
      if (args.join(' ') == '-rn -o FSTYPE,FSROOT --mountpoint /mnt') {
        return answer(command, args, rootMount);
      }
      if (args.join(' ') == bootMountQuery.join(' ')) {
        // No separate /boot: /mnt/boot is no mount point (findmnt exits 1).
        if (!hasBoot) return answer(command, args, '', 1);
        return answer(command, args, '${node(bootNumber)} ext4 /');
      }
      if (args.join(' ') == '-rn -o SOURCE /mnt/boot/efi') {
        return answer(command, args, node(espNumber));
      }
      if (args.join(' ') == '-rn -o UUID /mnt') {
        return answer(command, args, rootUuid ?? uuid(rootNumber));
      }
      if (args.join(' ') == '-rn -o UUID --mountpoint /mnt/boot') {
        if (!hasBoot) return answer(command, args, '', 1);
        return answer(command, args, uuid(bootNumber));
      }
    }
    if (command == 'chroot' && args.contains('grub2-probe')) {
      final fs = approved.plan.partitions
          .firstWhere((p) => p.mountPoint == (hasBoot ? '/boot' : '/'))
          .fileSystem;
      return args.contains('--target=fs_uuid')
          ? answer(
              command,
              args,
              '${grubProbeUuid ?? uuid(hasBoot ? bootNumber : rootNumber)}\n',
              grubProbeExit,
            )
          : answer(
              command,
              args,
              '${grubProbeFs ?? (fs == 'ext4' ? 'ext2' : fs)}\n',
              grubProbeExit,
            );
    }
    if (command == 'chroot' && args.contains('list')) {
      return answer(command, args, envList ?? defaultEnvList);
    }
    if (command == 'chroot' && args.contains('-qa')) {
      return answer(command, args, 'bash\n');
    }
    if (command == 'btrfs' && args.take(2).join(' ') == 'property get') {
      final target = args[4];
      if (properties.containsKey(target)) {
        return answer(command, args, properties[target]!);
      }
      final m = layout.mounts.where((m) => m.target == target).firstOrNull;
      final compress = m?.compress;
      return answer(
        command,
        args,
        compress == null ? '' : 'compression=$compress\n',
      );
    }
    if (command == 'stat') return answer(command, args, '755\n');
    return answer(command, args, '');
  }

  int numberAt(String point) =>
      approved.plan.partitions.firstWhere((p) => p.mountPoint == point).number;
  int get rootNumber => numberAt('/');
  int get bootNumber => numberAt('/boot');
  bool get hasBoot =>
      approved.plan.partitions.any((p) => p.mountPoint == '/boot');
  int get espNumber => numberAt('/boot/efi');
}

StageContext contextFor(
  Target target, {
  bool bind = true,
  bool supported = true,
  bool hidden = false,
  List<String>? logs,
}) {
  final approved = target.approved;
  final ctx = StageContext(
    state: {
      'selectedDisk': approved.device.path,
      'partitionMethod': 'manual',
      'fileSystem': 'btrfs',
      'selectedLanguage': 'tr',
      '_approvedManualV2Plan': approved.json,
    },
    log: (line) => logs?.add(line),
    onProgress: (_, _) {},
    commandRunner: target,
    runCmd:
        (
          cmd,
          args,
          log, {
          bool isMock = false,
          List<int> allowedExitCodes = const [0],
        }) async {
          final result = await target.run(cmd, args);
          return result.started && allowedExitCodes.contains(result.exitCode);
        },
    mountSession: ProtectedSession(target),
    approvedManualV2Plan: approved,
    manualV2Supported: supported,
    bootMenuHidden: hidden,
  );
  if (bind) {
    ctx.manualV2Mounts = ManualV2BoundMounts.bind(
      target.layout,
      approved.device.path,
      approved.steps.length,
      {
        'step': approved.steps.length,
        'mounts': [
          for (final n in target.layout.numbers.toList()..sort())
            {'number': n, 'node': '/dev/vda$n', 'majorMinor': '252:$n'},
        ],
      },
      reusesEspFedora: approved.reusesEspFedora,
    );
    // Phase 2a / F: stage 4 mounts each encrypted row's mapper.
    final encrypted = {
      for (final p in approved.plan.partitions)
        if (p.encrypt) p.number: '253:${p.number}',
    };
    if (encrypted.isNotEmpty) {
      ctx.manualV2Mounts = ctx.manualV2Mounts!.withMappers(encrypted);
      // Stage 2 mapped the live layout (review 1); a Turkish Q one here.
      ctx.luksKeyboard = ManualV2Luks.consoleKeyboard('tr', '');
    }
  }
  return ctx;
}

Map<int, ManualV2Identity> expectedIds(Target t) => {
  for (final row in t.approved.plan.partitions)
    if (row.mountPoint != null)
      row.number: ManualV2Identity(
        t.source(row.number),
        uuid(row.number),
        t.guidOf(row.number),
        luksUuid: row.encrypt ? luksUuid(row.number) : null,
      ),
};

/// Stage 6 then 7 on a healthy target; returns the context for stage 8.
Future<StageContext> finished(
  Target t, {
  bool hidden = false,
  List<String>? logs,
}) async {
  final ctx = contextFor(t, hidden: hidden, logs: logs);
  final finalization = await const TargetFinalizationStage().execute(ctx);
  expect(finalization.success, true, reason: finalization.message);
  t.files['/mnt/etc/default/grub'] = 'GRUB_DISABLE_OS_PROBER=true\n';
  t.files['/mnt/boot/grub2/grub.cfg'] = 'blscfg\n';
  final boot = await const BootloaderStage().execute(ctx);
  expect(boot.success, true, reason: boot.message);
  for (final path in [installerSeedPath, installMetadataPath]) {
    t.files['/mnt$path'] = t.writes['/mnt$path']!;
  }
  return ctx;
}

String uuid(int n) =>
    '${n.toString().padLeft(8, '0')}-1111-2222-3333-444444444444';

/// Phase 2a / F: the LUKS header UUID of encrypted slot [n].
String luksUuid(int n) =>
    '${n.toString().padLeft(8, '0')}-5555-4666-8777-888888888888';

void main() {
  setUpAll(() async {
    final result = await Process.run('python3', [
      'test/scripts/manual_v2_executor_oracle.py',
    ]);
    expect(result.exitCode, 0, reason: result.stderr.toString());
    oracle = jsonDecode(result.stdout as String) as Map<String, dynamic>;
  });

  group('identities after mkfs', () {
    test(
      'mounted rows by their proven node, swap by its unique PARTUUID',
      () async {
        final t = Target(approvalOf('mixed'));
        final ids = await readManualV2Identities(contextFor(t));
        expect(ids, expectedIds(t));
        // The swap row's node came from its PARTUUID on the target disk.
        expect(
          t.calls,
          contains(
            isA<(String, List<String>)>().having(
              (c) => c.$2.join(' '),
              'args',
              '-c /dev/null -o device -t PARTUUID=${t.guidOf(8)}',
            ),
          ),
        );
      },
    );

    test('a cloned kept file system is named by its unique PARTUUID', () async {
      final t = Target(approvalOf('kept'));
      t.devices['UUID=${uuid(2)}'] = ['/dev/vda2', '/dev/sdb1'];
      final ids = await readManualV2Identities(contextFor(t));
      expect(ids![2]!.byPartition, true);
      expect(ids[2]!.spec, 'PARTUUID=${t.guidOf(2)}');
      expect(ids[6]!.byPartition, false);
    });

    test('without a separate /boot GRUB finds the root by its UUID: a cloned '
        'ext4 or XFS root UUID is refused', () async {
      for (final name in ['ext4NoBoot', 'xfsNoBoot']) {
        final t = Target(approvalOf(name));
        final root = t.rootNumber;
        t.devices['UUID=${uuid(root)}'] = ['/dev/vda$root', '/dev/sdb2'];
        expect(
          await readManualV2Identities(contextFor(t)),
          isNull,
          reason: name,
        );
      }
      // With a separate /boot such a root is still named by its PARTUUID.
      final t = Target(approvalOf('ext4Root'));
      t.devices['UUID=${uuid(6)}'] = ['/dev/vda6', '/dev/sdb2'];
      final ids = await readManualV2Identities(contextFor(t));
      expect(ids![6]!.byPartition, true);
    });

    final refusals = <String, void Function(Target)>{
      'duplicate Btrfs UUID': (t) =>
          t.devices['UUID=${uuid(6)}'] = ['/dev/vda6', '/dev/sdb2'],
      'duplicate /boot UUID': (t) =>
          t.devices['UUID=${uuid(5)}'] = ['/dev/vda5', '/dev/sdb2'],
      'duplicate UUID and PARTUUID': (t) {
        t.devices['UUID=${uuid(2)}'] = ['/dev/vda2', '/dev/sdb1'];
        t.devices['PARTUUID=${t.guidOf(2)}'] = ['/dev/vda2', '/dev/sdb1'];
      },
      'UUID not on the node': (t) =>
          t.devices['UUID=${uuid(2)}'] = ['/dev/sdb1'],
      'wrong file-system type': (t) => t.probe['/dev/vda2'] =
          'UUID=${uuid(2)}\nTYPE=xfs\nPART_ENTRY_UUID=${t.guidOf(2)}\n',
      'wrong partition GUID': (t) => t.probe['/dev/vda2'] =
          'UUID=${uuid(2)}\nTYPE=ext4\nPART_ENTRY_UUID=${t.guidOf(3)}\n',
      'no UUID': (t) =>
          t.probe['/dev/vda2'] = 'TYPE=ext4\nPART_ENTRY_UUID=${t.guidOf(2)}\n',
      'repeated key': (t) => t.probe['/dev/vda2'] =
          'UUID=${uuid(2)}\nUUID=${uuid(9)}\nTYPE=ext4\nPART_ENTRY_UUID=${t.guidOf(2)}\n',
      'swap on another disk': (t) {
        t.devices['PARTUUID=${t.guidOf(7)}'] = ['/dev/sdb7'];
        t.devices['UUID=${uuid(7)}'] = ['/dev/sdb7'];
      },
      'swap PARTUUID twice': (t) =>
          t.devices['PARTUUID=${t.guidOf(7)}'] = ['/dev/vda7', '/dev/sdb7'],
      'blkid fails': (t) => t.failing.add('blkid -p'),
    };
    for (final entry in refusals.entries) {
      test('refused: ${entry.key}', () async {
        final t = Target(approvalOf('kept'));
        entry.value(t);
        expect(await readManualV2Identities(contextFor(t)), isNull);
      });
    }
  });

  group('stage 5', () {
    test('the copy never enters kept data mounts', () async {
      for (final (name, excluded) in [
        ('kept', ['/srv', '/win']),
        ('mixed', <String>[]),
      ]) {
        final t = Target(approvalOf(name));
        final result = await const FileCopyStage().execute(contextFor(t));
        expect(result.success, true, reason: result.message);
        final main = t.calls.firstWhere(
          (c) => c.$1 == 'rsync' && c.$2.last == '/mnt/',
        );
        final mine = [
          for (final path in excluded) ...[
            '--exclude=$path/*',
            '--exclude=$path',
          ],
        ];
        final index = main.$2.indexOf('/');
        expect(main.$2.sublist(index - mine.length, index), mine, reason: name);
        expect(
          main.$2.where((a) => a.startsWith('--exclude=/srv')).length,
          mine.isEmpty ? 0 : 2,
        );
      }
    });

    group('XFS kopya: security.selinux', () {
      test('the v2 copy never copies or removes security.selinux; the '
          'directories the relabel cannot reach get the live label', () async {
        for (final name in mountableCases()) {
          final t = Target(approvalOf(name));
          final result = await const FileCopyStage().execute(contextFor(t));
          expect(result.success, true, reason: '$name: ${result.message}');
          final rsyncs = [
            for (final (i, c) in t.calls.indexed)
              if (c.$1 == 'rsync') i,
          ];
          final main = t.calls[rsyncs.first].$2;
          expect(main.last, '/mnt/');
          final at = main.indexOf('--no-human-readable');
          expect(
            main.sublist(at + 1, at + 3),
            FileCopyStage.selinuxLabelFilters,
            reason: name,
          );
          expect(main.where((a) => a.startsWith('--filter')), hasLength(2));
          // Exactly the v1 argv plus the two rules.
          final v1 = [...main]
            ..removeWhere(FileCopyStage.selinuxLabelFilters.contains);
          final extra = v1.sublist(
            FileCopyStage.mainCopyArguments(const []).length - 2,
            v1.length - 2,
          );
          expect(v1, FileCopyStage.mainCopyArguments(extra), reason: name);
          expect(
            main,
            FileCopyStage.mainCopyArguments(extra, skipSelinuxLabels: true),
          );
          // The live root here has no kernel-view mounts: rsync wrote all five
          // directories, so all five take the live label, between the main
          // copy and the EFI copy.
          final chcon = [
            for (final (i, c) in t.calls.indexed)
              if (c.$1 == 'chcon') (i, c.$2),
          ];
          expect(chcon.map((c) => c.$2), [
            for (final dir in ['/proc', '/sys', '/dev', '/run', '/tmp'])
              ['--reference=$dir', '/mnt$dir'],
          ], reason: name);
          expect(
            chcon.every((c) => c.$1 > rsyncs.first && c.$1 < rsyncs.last),
            true,
          );
        }
      });

      test('live kernel-view mounts are not copied, so nothing is chcon\'d; a '
          'failed chcon stops the stage', () async {
        final t = Target(approvalOf('xfsRoot'))
          ..sourceMounts = jsonEncode({
            'filesystems': [
              {'target': '/', 'fstype': 'overlay'},
              for (final (dir, type) in [
                ('/dev', 'devtmpfs'),
                ('/proc', 'proc'),
                ('/sys', 'sysfs'),
                ('/run', 'tmpfs'),
              ])
                {'target': dir, 'fstype': type},
            ],
          });
        final result = await const FileCopyStage().execute(contextFor(t));
        expect(result.success, true, reason: result.message);
        expect(t.calls.where((c) => c.$1 == 'chcon').map((c) => c.$2), [
          ['--reference=/tmp', '/mnt/tmp'],
        ]);
        final failing = Target(approvalOf('xfsRoot'))
          ..failing.add('chcon --reference=/sys');
        final failed = await const FileCopyStage().execute(contextFor(failing));
        expect(failed.success, false);
        expect(failed.message, contains('/sys'));
        expect(
          failing.calls.where((c) => c.$1 == 'rsync'),
          hasLength(1),
          reason: 'no EFI copy after a failed label',
        );
      });
    });
  });

  group('stage 6', () {
    test(
      'fstab and metadata come from the plan and the read identities',
      () async {
        final t = Target(approvalOf('mixed'));
        final ctx = contextFor(t);
        final result = await const TargetFinalizationStage().execute(ctx);
        expect(result.success, true, reason: result.message);
        final target = ctx.manualV2Target!;
        expect(ctx.manualV2Identities, expectedIds(t));
        expect(t.writes['/mnt/etc/fstab'], target.fstab(expectedIds(t)));
        expect(
          t.writes['/mnt$installMetadataPath'],
          '${jsonEncode(target.metadata())}\n',
        );
        expect(
          t.calls.any((c) => c.$1 == 'mount' && c.$2.contains('tmpfs')),
          true,
        );
      },
    );

    test(
      'a separate /boot is hidden by its UUID; none inside the root',
      () async {
        for (final name in ['mixed', 'ext4Root', 'ext4NoBoot']) {
          final t = Target(approvalOf(name));
          final ctx = contextFor(t);
          final result = await const TargetFinalizationStage().execute(ctx);
          expect(result.success, true, reason: '$name: ${result.message}');
          final target = ctx.manualV2Target!;
          expect(
            t.writes['/mnt$bootHideRulePath'],
            target.separateBoot
                ? bootHideRule(expectedIds(t)[target.boot.number]!.uuid)
                : null,
            reason: name,
          );
        }
      },
    );

    test('fstab is verified inside the target, not against the live root '
        '(VM fm9b: /data exists only under /mnt)', () async {
      final t = Target(approvalOf('mixed'));
      final result = await const TargetFinalizationStage().execute(
        contextFor(t),
      );
      expect(result.success, true, reason: result.message);
      final verify = t.calls.where((c) => c.$2.contains('--verify')).toList();
      expect(verify, hasLength(1));
      expect(
        [verify.single.$1, ...verify.single.$2],
        ['chroot', '/mnt', 'findmnt', '--verify', '--tab-file', '/etc/fstab'],
      );
      expect(fstabVerifyCommand(v2: true), [
        'chroot',
        '/mnt',
        'findmnt',
        '--verify',
        '--tab-file',
        '/etc/fstab',
      ]);
      // v1 keeps its argv byte for byte.
      expect(fstabVerifyCommand(v2: false), [
        'findmnt',
        '--verify',
        '--tab-file',
        '/mnt/etc/fstab',
      ]);
    });

    test('a failed verification names findmnt\'s own [E] lines', () async {
      final t = Target(approvalOf('mixed'))
        ..fstabVerifyFailure =
            '/data\n'
            '   [E] unreachable on boot required target: No such file or directory\n'
            '   [ ] userspace options: nofail\n'
            '   [E] unreachable on boot required source: LABEL=geheim\n'
            '/\n'
            '   [W] recommended root FS passno is 1 (current is 0)\n';
      final logs = <String>[];
      final result = await const TargetFinalizationStage().execute(
        contextFor(t, logs: logs),
      );
      expect(result.success, false);
      expect(result.message, '/etc/fstab doğrulanamadı.');
      expect(logs.where((l) => l.startsWith('HATA:')), [
        'HATA: findmnt: /data: [E] unreachable on boot required target: '
            'No such file or directory',
        'HATA: findmnt: /data: [E] unreachable on boot required source: LABEL=…',
        'HATA: findmnt --verify çıkış kodu 1',
        'HATA: /etc/fstab doğrulanamadı.',
      ]);
      expect(logs.join('\n'), isNot(contains('geheim')));
      expect(t.writes.containsKey('/mnt$installMetadataPath'), false);
    });

    test('a plan with its own /tmp gets no scratch tmpfs', () async {
      final t = Target(approvalOf('separate'));
      final result = await const TargetFinalizationStage().execute(
        contextFor(t),
      );
      expect(result.success, true, reason: result.message);
      expect(t.calls.any((c) => c.$2.contains('tmpfs')), false);
    });

    test('unreadable identities stop before fstab is written', () async {
      final t = Target(approvalOf('mixed'));
      t.devices['UUID=${uuid(6)}'] = ['/dev/vda6', '/dev/sdb2'];
      final result = await const TargetFinalizationStage().execute(
        contextFor(t),
      );
      expect(result.success, false);
      expect(t.writes.containsKey('/mnt/etc/fstab'), false);
    });

    for (final (name, bind, supported) in [
      ('without mounts', false, true),
      ('while unsupported', true, false),
    ]) {
      test('a v2 layout $name is refused before any command', () async {
        final t = Target(approvalOf('mixed'));
        final result = await const TargetFinalizationStage().execute(
          contextFor(t, bind: bind, supported: supported),
        );
        expect(result.success, false);
        expect(t.calls, isEmpty);
      });
    }
  });

  group('kept mounts (final fixes G1)', () {
    List<String> launcherCall(Target t, String script) => t.calls
        .singleWhere(
          (c) => c.$1 == 'chroot' && c.$2.length > 3 && c.$2[3] == script,
        )
        .$2;

    test(
      'stage 6 cleans Plasma launchers everywhere but kept mounts',
      () async {
        for (final (name, kept) in [
          ('kept', ['/srv', '/win']),
          ('mixed', <String>[]),
        ]) {
          final t = Target(approvalOf(name));
          final result = await const TargetFinalizationStage().execute(
            contextFor(t),
          );
          expect(result.success, true, reason: result.message);
          expect(launcherCall(t, plasmaLauncherCleanupScriptV2), [
            '/mnt',
            'bash',
            '-c',
            plasmaLauncherCleanupScriptV2,
            'ro-installer-launchers',
            ...kept,
          ]);
        }
      },
    );

    test('stage 8 checks launchers everywhere but kept mounts', () async {
      final t = Target(approvalOf('kept'));
      final ctx = await finished(t);
      final result = await const PostInstallValidationStage().execute(ctx);
      expect(result.success, true, reason: result.message);
      expect(launcherCall(t, postInstallPlasmaLauncherValidationScriptV2), [
        '/mnt',
        'bash',
        '-c',
        postInstallPlasmaLauncherValidationScriptV2,
        'ro-installer-launchers',
        '/srv',
        '/win',
      ]);
      expect(
        t.calls.any(
          (c) => c.$2.contains(postInstallPlasmaLauncherValidationScript),
        ),
        false,
      );
    });

    test('the v2 scripts skip kept trees (real shell)', () async {
      final dir = Directory.systemTemp.createTempSync('ro-launchers');
      addTearDown(() => dir.deleteSync(recursive: true));
      String local(String script) => script
          .replaceAll('/etc/xdg', '${dir.path}/etc/xdg')
          .replaceAll('/etc/skel', '${dir.path}/etc/skel')
          .replaceAll('/home', '${dir.path}/home')
          .replaceAll('/root', '${dir.path}/root');
      const stale =
          'launchers=applications:ro-installer-missing-test.desktop\n';
      const config = '.config/plasma-org.kde.plasma.desktop-appletsrc';
      final kept = File('${dir.path}/home/old/$config')
        ..createSync(recursive: true)
        ..writeAsStringSync(stale);
      final fresh = File('${dir.path}/root/$config')
        ..createSync(recursive: true)
        ..writeAsStringSync(stale);
      final cache = File('${dir.path}/home/old/.cache/icon-cache.kcache')
        ..createSync(recursive: true);
      Future<int> run(String script, List<String> keptPaths) async =>
          (await Process.run('bash', [
            '-c',
            local(script),
            'ro-installer-launchers',
            ...keptPaths,
          ])).exitCode;
      final keptHome = ['${dir.path}/home'];
      expect(
        await run(postInstallPlasmaLauncherValidationScriptV2, keptHome),
        1,
        reason: 'the new /root still has a dead launcher',
      );
      expect(await run(plasmaLauncherCleanupScriptV2, keptHome), 0);
      expect(kept.readAsStringSync(), stale);
      expect(cache.existsSync(), isTrue);
      expect(fresh.readAsStringSync(), 'launchers=\n');
      expect(
        await run(postInstallPlasmaLauncherValidationScriptV2, keptHome),
        0,
      );
      // A kept path that only shares a prefix is not a parent.
      expect(
        await run(postInstallPlasmaLauncherValidationScriptV2, [
          '${dir.path}/hom',
        ]),
        1,
      );
      // Without kept paths it is the v1 cleanup.
      expect(await run(plasmaLauncherCleanupScriptV2, const []), 0);
      expect(kept.readAsStringSync(), 'launchers=\n');
      expect(cache.existsSync(), isFalse);
      expect(
        await run(postInstallPlasmaLauncherValidationScriptV2, const []),
        0,
      );
    });
  });

  group('stage 7', () {
    test(
      'cmdline from the root identity; firmware entry on the plan ESP',
      () async {
        final t = Target(approvalOf('mixed'));
        await finished(t);
        expect(
          t.calls.map((c) => '${c.$1} ${c.$2.join(' ')}'),
          containsAll([
            'sh -c echo "root=UUID=${uuid(6)} ro rootflags=subvol=root '
                'systemd.gpt_auto=0 rhgb quiet" > /mnt/etc/kernel/cmdline',
            r'efibootmgr -c -d /dev/vda -p 1 -L Ro-ASD -l \EFI\fedora\shimx64.efi',
          ]),
        );
      },
    );

    // Fedora's grub2-mkconfig (/etc/grub.d/10_linux, update_bls_cmdline, run
    // on every call since GRUB_GRUBENV_UPDATE=yes) rewrites every BLS options
    // line, and /etc/kernel/cmdline when it is older than /etc/default/grub,
    // to `root=<UUID> ro [rootflags=subvol=<root subvolume>] $GRUB_CMDLINE_LINUX
    // $GRUB_CMDLINE_LINUX_DEFAULT`. VM campaign 1: the v1 defaults dropped
    // systemd.gpt_auto=0 and stage 8 failed every v2 install.
    for (final (name, fs) in [
      ('mixed', 'btrfs'),
      ('newTable', 'btrfs'),
      ('ext4Root', 'ext4'),
      ('xfsRoot', 'xfs'),
      ('luks', 'btrfs'),
    ]) {
      test('grub2-mkconfig regenerates the same cmdline ($name)', () async {
        final t = Target(approvalOf(name))
          ..rootMount = fs == 'btrfs' ? 'btrfs /root' : '$fs /';
        await finished(t);
        final scripts = [
          for (final c in t.calls)
            if (c.$1 == 'sh' && c.$2.length == 2) c.$2[1],
        ];
        final defaults = scripts.singleWhere(
          (s) => s.contains('/mnt/etc/default/grub'),
        );
        final written = RegExp(
          r'^echo "(.*)" > /mnt/etc/kernel/cmdline$',
        ).firstMatch(scripts.singleWhere((s) => s.contains('kernel/cmdline')))!;
        final dir = Directory.systemTemp.createTempSync('ro-grub-defaults-');
        addTearDown(() => dir.deleteSync(recursive: true));
        final file = '${dir.path}/grub';
        final write = await Process.run('sh', [
          '-c',
          defaults.replaceAll('/mnt/etc/default/grub', file),
        ]);
        expect(write.exitCode, 0, reason: write.stderr.toString());
        final regenerated = await Process.run('sh', [
          '-c',
          // 10_linux, verbatim apart from the inputs.
          r'''
. "$1" 2>/dev/null
LINUX_ROOT_DEVICE=UUID=$2
if [ "$3" = btrfs ]; then
  GRUB_CMDLINE_LINUX="rootflags=subvol=root ${GRUB_CMDLINE_LINUX}"
fi
cmdline="root=${LINUX_ROOT_DEVICE} ro ${GRUB_CMDLINE_LINUX} ${GRUB_CMDLINE_LINUX_DEFAULT}"
echo "$cmdline"
''',
          'sh',
          file,
          uuid(t.rootNumber),
          fs,
        ]);
        expect(regenerated.exitCode, 0);
        expect(
          (regenerated.stdout as String).trim().split(RegExp(r'\s+')),
          written.group(1)!.split(' '),
        );
      });
    }

    test('a root whose UUID changed since stage 6 is refused', () async {
      final t = Target(approvalOf('mixed'));
      final ctx = contextFor(t);
      expect(
        (await const TargetFinalizationStage().execute(ctx)).success,
        true,
      );
      t.rootUuid = uuid(9);
      expect((await const BootloaderStage().execute(ctx)).success, false);
      expect(t.calls.any((c) => c.$1 == 'efibootmgr'), false);
    });

    test('a root not mounted as the root subvolume is refused', () async {
      final t = Target(approvalOf('mixed'));
      final ctx = contextFor(t);
      expect(
        (await const TargetFinalizationStage().execute(ctx)).success,
        true,
      );
      t.rootMount = 'btrfs /';
      expect((await const BootloaderStage().execute(ctx)).success, false);
    });

    test('without stage 6 identities nothing is written', () async {
      final t = Target(approvalOf('mixed'));
      expect(
        (await const BootloaderStage().execute(contextFor(t))).success,
        false,
      );
      expect(t.calls.any((c) => c.$1 == 'sh'), false);
    });
  });

  group('stage 8', () {
    // newTable: a formatted ESP, as every VM campaign 1 install had.
    for (final name in [
      'mixed',
      'kept',
      'separate',
      'newTable',
      'subvolumes',
    ]) {
      test('a healthy $name target validates', () async {
        final t = Target(approvalOf(name));
        final ctx = await finished(t);
        final result = await const PostInstallValidationStage().execute(ctx);
        expect(result.success, true, reason: result.message);
        final target = ctx.manualV2Target!;
        final bls = t.calls.singleWhere(
          (c) => c.$1 == 'chroot' && c.$2.contains('bls-validation'),
        );
        expect(bls.$2, [
          '/mnt',
          'sh',
          '-c',
          postInstallBlsValidationScriptV2,
          'bls-validation',
          'root=UUID=${uuid(target.root.number)}',
          'rootflags=subvol=root',
          'systemd.gpt_auto=0',
        ]);
        // Every file system this install made has exactly its own signature.
        expect(
          [
            for (final c in t.calls)
              if (c.$1 == 'wipefs') c.$2.last,
          ],
          [
            for (final r in target.rows)
              if (r.formatted) '/dev/vda${r.number}',
          ],
        );
        expect(
          t.calls.any(
            (c) => c.$2.contains(postInstallStandardStorageValidationScript),
          ),
          false,
        );
      });
    }

    final failures = <String, void Function(Target, StageContext)>{
      'fstab edited': (t, _) => t.files['/mnt/etc/fstab'] =
          '${t.writes['/mnt/etc/fstab']}UUID=X /x ext4 defaults 0 0\n',
      'identity changed since stage 6': (t, _) => t.probe['/dev/vda7'] =
          'UUID=${uuid(77)}\nTYPE=xfs\nPART_ENTRY_UUID=${t.guidOf(7)}\n',
      'wrong subvolume': (t, _) => t.mounts['/mnt/var/log'] =
          'btrfs ${uuid(6)} /var_cache /dev/vda6[/var_cache]',
      'wrong file system': (t, _) =>
          t.mounts['/mnt/home'] = 'ext4 ${uuid(7)} / /dev/vda7',
      'bind-mounted subdirectory': (t, _) =>
          t.mounts['/mnt/home'] = 'xfs ${uuid(7)} /sub /dev/vda7',
      'swap read from another node than in stage 6': (t, _) {
        t.devices['PARTUUID=${t.guidOf(8)}'] = ['/dev/vda88'];
        t.devices['UUID=${uuid(8)}'] = ['/dev/vda88'];
        t.probe['/dev/vda88'] =
            'UUID=${uuid(8)}\nTYPE=swap\nPART_ENTRY_UUID=${t.guidOf(8)}\n';
      },
      'wrong source': (t, _) =>
          t.mounts['/mnt/home'] = 'xfs ${uuid(7)} / /dev/vda9',
      'wrong UUID': (t, _) =>
          t.mounts['/mnt/boot'] = 'ext4 ${uuid(9)} / /dev/vda5',
      'two mounts on one point': (t, _) => t.mounts['/mnt/boot'] =
          'ext4 ${uuid(5)} / /dev/vda5\next4 ${uuid(5)} / /dev/vda5',
      'old signature left': (t, _) =>
          t.signatures['/dev/vda6'] = 'btrfs\nntfs\n',
      'two signatures of one non-FAT file system': (t, _) =>
          t.signatures['/dev/vda6'] = 'btrfs\nbtrfs\n',
      'metadata v1': (t, _) => t.files['/mnt$installMetadataPath'] = jsonEncode(
        installMetadata(mode: 'manual'),
      ),
    };
    // A new table formats the ESP: its FAT signature is checked too.
    for (final entry in <String, String>{
      'old signature beside the new FAT': 'vfat\next4\nvfat\n',
      'FAT signature more often than FAT has magics': 'vfat\n' * 4,
      'no signature on the new FAT': '',
      'another type on the ESP': 'ntfs\n',
    }.entries) {
      test('refused (new table): ${entry.key}', () async {
        final t = Target(approvalOf('newTable'));
        final ctx = await finished(t);
        t.signatures['/dev/vda1'] = entry.value;
        expect(
          (await const PostInstallValidationStage().execute(ctx)).success,
          false,
        );
      });
    }
    // Phase 2a / E: a subvolume's own compression is its root's property.
    test('fstab is verified inside the target; a failure names it', () async {
      final t = Target(approvalOf('mixed'));
      final ctx = await finished(t);
      t.calls.clear();
      expect(
        (await const PostInstallValidationStage().execute(ctx)).success,
        true,
      );
      final verify = t.calls.where((c) => c.$2.contains('--verify')).toList();
      expect(verify.map((c) => [c.$1, ...c.$2]), [
        fstabVerifyCommand(v2: true),
      ]);
      final logs = <String>[];
      final failing = Target(approvalOf('mixed'));
      final failingCtx = await finished(failing, logs: logs);
      failing.fstabVerifyFailure =
          '/windata\n   [E] unreachable on boot required target: '
          'No such file or directory\n';
      final result = await const PostInstallValidationStage().execute(
        failingCtx,
      );
      expect(result.success, false);
      expect(result.message, '/etc/fstab doğrulaması başarısız.');
      expect(
        logs,
        contains(
          'HATA: findmnt: /windata: [E] unreachable on boot required target: '
          'No such file or directory',
        ),
      );
    });

    test('an edited subvolume list: findmnt per mounted subvolume and the '
        'compression property', () async {
      final t = Target(approvalOf('subvolumes'));
      final ctx = await finished(t);
      expect(
        (await const PostInstallValidationStage().execute(ctx)).success,
        true,
      );
      expect(
        [
          for (final c in t.calls)
            if (c.$1 == 'btrfs' && c.$2.first == 'property') c.$2.join(' '),
        ],
        [
          'property get -t inode /mnt/srv/data compression',
          'property get -t inode /mnt/var/log compression',
        ],
      );
      expect(
        [
          for (final c in t.calls)
            if (c.$1 == 'findmnt' && c.$2.contains('FSTYPE,UUID,FSROOT,SOURCE'))
              c.$2.last,
        ],
        [
          '/mnt',
          '/mnt/boot',
          '/mnt/home',
          '/mnt/boot/efi',
          '/mnt/srv/data',
          '/mnt/var/log',
        ],
      );
    });
    for (final entry in {
      'no compression property': ('/mnt/srv/data', ''),
      'another algorithm': ('/mnt/srv/data', 'compression=lzo\n'),
      'two lines': ('/mnt/srv/data', 'compression=zstd\ncompression=zstd\n'),
      'compression not off': ('/mnt/var/log', ''),
      'compression off as no': ('/mnt/var/log', 'compression=no\n'),
    }.entries) {
      test('refused (subvolumes): ${entry.key}', () async {
        final t = Target(approvalOf('subvolumes'));
        final ctx = await finished(t);
        t.properties[entry.value.$1] = entry.value.$2;
        expect(
          (await const PostInstallValidationStage().execute(ctx)).success,
          false,
        );
      });
    }
    test('refused (subvolumes): the unmounted one shows up mounted', () async {
      final t = Target(approvalOf('subvolumes'));
      final ctx = await finished(t);
      t.mounts['/mnt/srv/data'] =
          'btrfs ${uuid(6)} /scratch /dev/vda6[/scratch]';
      expect(
        (await const PostInstallValidationStage().execute(ctx)).success,
        false,
      );
    });
    // VM campaigns 1 and 2 (u1, u2): stage 8 ended with only "bağlama/fstab
    // sözleşmesi tutarsız". Every mismatch now names itself in a HATA line,
    // which InstallService sends out as the failure reason.
    group('names the mismatch', () {
      Future<List<String>> errors(
        String name,
        void Function(Target, StageContext) breakIt,
      ) async {
        final t = Target(approvalOf(name));
        final logs = <String>[];
        final ctx = await finished(t, logs: logs);
        logs.clear();
        breakIt(t, ctx);
        final result = await const PostInstallValidationStage().execute(ctx);
        expect(result.success, false);
        return [
          for (final l in logs)
            if (l.startsWith('HATA:')) l,
        ];
      }

      test('fstab without its final newline', () async {
        final lines = await errors(
          'mixed',
          (t, _) => t.files['/mnt/etc/fstab'] = t.writes['/mnt/etc/fstab']!
              .trimRight(),
        );
        expect(lines, [contains('fstab yalnızca sonundaki')]);
      });
      test('fstab options of one line', () async {
        final lines = await errors('mixed', (t, _) {
          t.files['/mnt/etc/fstab'] = t.writes['/mnt/etc/fstab']!.replaceFirst(
            ' /boot ext4 defaults ',
            ' /boot ext4 defaults,noatime ',
          );
        });
        expect(lines.first, contains('(/boot) seçenekler farklı'));
        expect(lines.first, contains('okunan defaults,noatime'));
      });
      test('fstab source by PARTUUID instead of UUID', () async {
        final lines = await errors('mixed', (t, _) {
          final text = t.writes['/mnt/etc/fstab']!;
          t.files['/mnt/etc/fstab'] = text.replaceFirst(
            'UUID=${uuid(5)} ',
            'PARTUUID=${t.guidOf(5)} ',
          );
        });
        expect(lines.first, contains('(/boot) kaynak farklı'));
        expect(lines.first, contains('beklenen UUID=…'));
        expect(lines.first, contains('okunan PARTUUID=…'));
        expect(lines.first, isNot(contains(uuid(5))));
      });
      test('an identity that cannot be read again', () async {
        final lines = await errors(
          'mixed',
          (t, _) => t.probe['/dev/vda7'] =
              'UUID=${uuid(7)}\nTYPE=ext4\nPART_ENTRY_UUID=${t.guidOf(7)}\n',
        );
        expect(lines.first, contains('/home kimliği okunamadı'));
        expect(lines.first, contains('TYPE ext4, beklenen xfs'));
      });
      test('an identity that changed since stage 6', () async {
        final lines = await errors('mixed', (t, ctx) {
          final written = ctx.manualV2Identities!;
          ctx.manualV2Identities = {
            ...written,
            5: ManualV2Identity('/dev/vda5', 'OLD-UUID', t.guidOf(5)),
          };
        });
        expect(lines, [contains('/boot kimliği aşama 6')]);
        expect(lines.single, contains('UUID'));
      });
      test('findmnt: wrong UUID, subvolume, source, two rows', () async {
        expect(
          (await errors(
            'mixed',
            (t, _) => t.mounts['/mnt/boot'] = 'ext4 ${uuid(9)} / /dev/vda5',
          )).single,
          allOf(contains('/boot bağlaması'), contains('UUID farklı')),
        );
        expect(
          (await errors(
            'mixed',
            (t, _) => t.mounts['/mnt/var/log'] =
                'btrfs ${uuid(6)} /var_cache /dev/vda6[/var_cache]',
          )).single,
          contains('FSROOT beklenen /var_log, okunan /var_cache'),
        );
        expect(
          (await errors(
            'mixed',
            (t, _) => t.mounts['/mnt/home'] = 'xfs ${uuid(7)} / /dev/vda9',
          )).single,
          contains(
            'SOURCE beklenen /dev/vda7 veya /dev/vda7[/], okunan /dev/vda9',
          ),
        );
        expect(
          (await errors(
            'mixed',
            (t, _) => t.mounts['/mnt/boot'] =
                'ext4 ${uuid(5)} / /dev/vda5\next4 ${uuid(5)} / /dev/vda5',
          )).single,
          contains('2 satır'),
        );
      });
      test('compression property', () async {
        final lines = await errors(
          'subvolumes',
          (t, _) => t.properties['/mnt/srv/data'] = 'compression=lzo\n',
        );
        expect(
          lines.single,
          contains('beklenen compression=zstd, okunan compression=lzo'),
        );
      });
      test('install metadata', () async {
        final lines = await errors(
          'mixed',
          (t, _) => t.files['/mnt$installMetadataPath'] = jsonEncode(
            installMetadata(mode: 'manual'),
          ),
        );
        expect(lines.single, contains('metadata v2 alanları farklı'));
        expect(lines.single, contains('layout_schema_version'));
      });
      test('an old signature', () async {
        final lines = await errors(
          'mixed',
          (t, _) => t.signatures['/dev/vda6'] = 'btrfs\nntfs\n',
        );
        expect(lines.single, contains('(btrfs ntfs; beklenen yalnızca btrfs'));
      });
    });
    test('fstabDifferences: equal, a missing and an extra line', () {
      const fstab =
          '# h\nUUID=a / ext4 defaults 1 1\nUUID=b /boot ext4 defaults 1 2\n';
      expect(fstabDifferences(fstab, fstab), isEmpty);
      expect(fstabDifferences(fstab, null), [
        'HATA: /mnt/etc/fstab okunamadı.',
      ]);
      expect(fstabDifferences(fstab, '# h\nUUID=a / ext4 defaults 1 1\n'), [
        contains('satır sayısı farklı: beklenen 4, okunan 3'),
        contains('satır 3 (/boot) eksik: /boot ext4 defaults 1 2'),
      ]);
      expect(fstabDifferences(fstab, '${fstab}UUID=c /x xfs defaults 0 0\n'), [
        contains('satır sayısı'),
        contains('satır 4 (/x) fazla'),
      ]);
      expect(
        fstabDifferences(fstab, fstab.replaceFirst(' / ext4', '  / ext4')),
        [contains('satır 2 (/) yalnızca boşluklarda farklı')],
      );
    });
    test(
      'the exact read keeps the file\'s edges through a real runner',
      () async {
        final dir = await Directory.systemTemp.createTemp('ro-exact-read');
        try {
          final file = File('${dir.path}/fstab');
          const content = '  # leading blanks\nUUID=x / ext4 defaults 1 1\n\n';
          await file.writeAsString(content);
          final runner = RealCommandRunner();
          final plain = await runner.run('cat', [file.path]);
          // What stage 8 compared before: the runner trims.
          expect(plain.stdout, isNot(content));
          final exact = await runner.run('sh', [
            '-c',
            exactFileReadScript,
            'exact-read',
            file.path,
          ]);
          expect(exact.exitCode, 0);
          expect(exactFileContent(exact.stdout), content);
          final missing = await runner.run('sh', [
            '-c',
            exactFileReadScript,
            'exact-read',
            '${dir.path}/none',
          ]);
          expect(missing.exitCode, isNot(0));
          expect(exactFileContent(missing.stdout), isNull);
        } finally {
          await dir.delete(recursive: true);
        }
      },
    );
    for (final entry in failures.entries) {
      test('refused: ${entry.key}', () async {
        final t = Target(approvalOf('mixed'));
        final ctx = await finished(t);
        entry.value(t, ctx);
        expect(
          (await const PostInstallValidationStage().execute(ctx)).success,
          false,
        );
      });
    }
  });

  group('non-Btrfs root (Task 7)', () {
    for (final (name, fs) in [('xfsRoot', 'xfs'), ('ext4Root', 'ext4')]) {
      test('$fs root: no rootflags, root mounted whole, validates', () async {
        final t = Target(approvalOf(name))..rootMount = '$fs /';
        final ctx = await finished(t);
        final lines = t.calls.map((c) => '${c.$1} ${c.$2.join(' ')}').toList();
        expect(
          lines,
          contains(
            'sh -c echo "root=UUID=${uuid(6)} ro systemd.gpt_auto=0 rhgb '
            'quiet" > /mnt/etc/kernel/cmdline',
          ),
        );
        final dropIn = [
          'sh',
          '-c',
          manualV2XfsDracutScript,
          'ro-installer-write',
          manualV2XfsDracutConf,
          manualV2XfsDracutLine,
        ].join(' ');
        expect(lines.contains(dropIn), fs == 'xfs');
        // Written before the initramfs is generated.
        if (fs == 'xfs') {
          expect(
            lines.indexOf(dropIn),
            lessThan(
              lines.indexWhere((l) => l.contains(bootloaderDracutScript)),
            ),
          );
        }
        final result = await const PostInstallValidationStage().execute(ctx);
        expect(result.success, true, reason: result.message);
        final bls = t.calls.singleWhere(
          (c) => c.$1 == 'chroot' && c.$2.contains('bls-validation'),
        );
        expect(bls.$2.sublist(5), [
          'root=UUID=${uuid(6)}',
          '',
          'systemd.gpt_auto=0',
        ]);
        expect(
          t.calls.any(
            (c) => c.$2.contains(postInstallXfsInitramfsValidationScript),
          ),
          fs == 'xfs',
        );
      });
    }

    test('an XFS root mounted as anything else is refused', () async {
      final t = Target(approvalOf('xfsRoot'))..rootMount = 'btrfs /root';
      final ctx = contextFor(t);
      expect(
        (await const TargetFinalizationStage().execute(ctx)).success,
        true,
      );
      expect((await const BootloaderStage().execute(ctx)).success, false);
    });

    test('an initramfs without xfs fails stage 8', () async {
      final t = Target(approvalOf('xfsRoot'))..rootMount = 'xfs /';
      final ctx = await finished(t);
      t.failing.add(
        'chroot /mnt sh -c ${postInstallXfsInitramfsValidationScript.substring(0, 20)}',
      );
      expect(
        (await const PostInstallValidationStage().execute(ctx)).success,
        false,
      );
    });
  });

  group('no separate /boot (phase 2a / C)', () {
    String line((String, List<String>) c) => '${c.$1} ${c.$2.join(' ')}';
    for (final (name, fs, prefix) in [
      ('btrfsNoBoot', 'btrfs', '/root/boot'),
      ('ext4NoBoot', 'ext4', '/boot'),
      ('xfsNoBoot', 'xfs', '/boot'),
    ]) {
      test('$name: GRUB is pointed at $prefix on the root; stage 8 '
          'validates', () async {
        final t = Target(approvalOf(name))
          ..rootMount = fs == 'btrfs' ? 'btrfs /root' : '$fs /';
        final ctx = await finished(t);
        final root = t.rootNumber;
        final lines = t.calls.map(line).toList();
        // /mnt/boot is a directory of the root, never a mount.
        expect(lines, contains('sh -c $bootDirectoryInRootCheck'));
        expect(lines, isNot(contains('findmnt ${bootMountQuery.join(' ')}')));
        expect(
          lines,
          isNot(contains('findmnt -rn -o UUID --mountpoint /mnt/boot')),
        );
        // Fedora's stub: the root's UUID, prefix = grub2-mkrelpath /boot/grub2.
        final stub = lines.singleWhere(
          (l) => l.contains('EFI/fedora/grub.cfg'),
        );
        expect(
          stub,
          contains(
            'search --no-floppy --root-dev-only --fs-uuid --set=dev '
            '${uuid(root)}\nset prefix=(\$dev)$prefix/grub2\n',
          ),
        );
        final result = await const PostInstallValidationStage().execute(ctx);
        expect(result.success, true, reason: result.message);
        final bls = t.calls.singleWhere(
          (c) => c.$1 == 'chroot' && c.$2.contains('bls-validation'),
        );
        expect(bls.$2, [
          '/mnt',
          'sh',
          '-c',
          postInstallBlsValidationScriptV2InRoot,
          'bls-validation',
          'root=UUID=${uuid(root)}',
          fs == 'btrfs' ? 'rootflags=subvol=root' : '',
          'systemd.gpt_auto=0',
          prefix,
        ]);
        final grub = t.calls.singleWhere(
          (c) => c.$2.contains('grub-validation'),
        );
        expect(grub.$2, [
          '-c',
          postInstallGrubStubValidationScriptInRoot,
          'grub-validation',
          uuid(root),
          '$prefix/grub2',
        ]);
        expect(
          t.calls.where((c) => line(c) == 'sh -c $bootDirectoryInRootCheck'),
          hasLength(2),
          reason: 'stage 7 and stage 8',
        );
        // Review fix 1: GRUB's own reader sees the root at /boot/grub2, in
        // stage 7 (before the stub) and stage 8.
        for (final probe in ['fs_uuid', 'fs']) {
          expect(
            lines.where(
              (l) => l == 'chroot /mnt grub2-probe --target=$probe /boot/grub2',
            ),
            hasLength(1),
            reason: 'stage 7',
          );
          expect(
            t.calls
                .map(line)
                .where(
                  (l) =>
                      l ==
                      'chroot /mnt grub2-probe --target=$probe /boot/grub2',
                ),
            hasLength(2),
            reason: 'stage 7 and stage 8',
          );
        }
        expect(
          lines.indexWhere((l) => l.contains('--target=fs /boot/grub2')),
          lessThan(lines.indexWhere((l) => l.contains('EFI/fedora/grub.cfg'))),
        );
        expect(t.writes['/mnt/etc/fstab'], isNot(contains(' /boot ')));
      });
    }

    test('/mnt/boot that is not a plain directory of the root stops stage 7 '
        'before anything is written', () async {
      final t = Target(approvalOf('ext4NoBoot'))..rootMount = 'ext4 /';
      final ctx = contextFor(t);
      expect(
        (await const TargetFinalizationStage().execute(ctx)).success,
        true,
      );
      t.failing.add('sh -c $bootDirectoryInRootCheck');
      expect((await const BootloaderStage().execute(ctx)).success, false);
      expect(t.calls.any((c) => c.$1 == 'efibootmgr'), false);
      expect(t.calls.any((c) => line(c).contains('kernel/cmdline')), false);
    });

    test(
      'stage 8 refuses /boot that is no longer a directory of the root',
      () async {
        final t = Target(approvalOf('btrfsNoBoot'));
        final ctx = await finished(t);
        t.failing.add('sh -c $bootDirectoryInRootCheck');
        expect(
          (await const PostInstallValidationStage().execute(ctx)).success,
          false,
        );
      },
    );

    for (final entry in <String, String>{
      'no blsdir': 'env_block=512+1\nboot_success=1\n',
      'blsdir of the top level':
          'blsdir=/boot/loader/entries\nboot_success=1\n',
      'env_block not a sector range':
          'env_block=/x\nblsdir=/root/boot/loader/entries\nboot_success=1\n',
    }.entries) {
      test('Btrfs root: grubenv with ${entry.key} fails stage 7', () async {
        final t = Target(approvalOf('btrfsNoBoot'))..envList = entry.value;
        final ctx = contextFor(t);
        expect(
          (await const TargetFinalizationStage().execute(ctx)).success,
          true,
        );
        t.files['/mnt/etc/default/grub'] = 'GRUB_DISABLE_OS_PROBER=true\n';
        t.files['/mnt/boot/grub2/grub.cfg'] = 'blscfg\n';
        expect((await const BootloaderStage().execute(ctx)).success, false);
      });
    }

    test('ext4 root: a blsdir or env_block in grubenv fails stage 7', () async {
      for (final env in [
        'blsdir=/boot/loader/entries\nboot_success=1\n',
        'env_block=512+1\nboot_success=1\n',
      ]) {
        final t = Target(approvalOf('ext4NoBoot'))
          ..rootMount = 'ext4 /'
          ..envList = env;
        final ctx = contextFor(t);
        expect(
          (await const TargetFinalizationStage().execute(ctx)).success,
          true,
        );
        expect((await const BootloaderStage().execute(ctx)).success, false);
      }
    });

    for (final (name, fs) in [
      ('btrfsNoBoot', 'btrfs'),
      ('ext4NoBoot', 'ext4'),
      ('xfsNoBoot', 'xfs'),
    ]) {
      for (final entry in <String, void Function(Target)>{
        'grub2-probe cannot read it': (t) =>
            t.failing.add('chroot /mnt grub2-probe --target=fs '),
        'grub2-probe exits non-zero': (t) => t.grubProbeExit = 1,
        'grub2-probe sees another UUID': (t) => t.grubProbeUuid = uuid(42),
        'grub2-probe names another file system': (t) =>
            t.grubProbeFs = fs == 'btrfs' ? 'ext2' : 'btrfs',
      }.entries) {
        test('$name: ${entry.key}: stage 7 stops before the stub, stage 8 '
            'fails too', () async {
          final t = Target(approvalOf(name))
            ..rootMount = fs == 'btrfs' ? 'btrfs /root' : '$fs /';
          final ctx = contextFor(t);
          expect(
            (await const TargetFinalizationStage().execute(ctx)).success,
            true,
          );
          t.files['/mnt/etc/default/grub'] = 'GRUB_DISABLE_OS_PROBER=true\n';
          t.files['/mnt/boot/grub2/grub.cfg'] = 'blscfg\n';
          entry.value(t);
          final boot = await const BootloaderStage().execute(ctx);
          expect(boot.success, false);
          expect(boot.message, contains('GRUB'));
          expect(
            t.calls.map(line).where((l) => l.contains('EFI/fedora/grub.cfg')),
            isEmpty,
          );
          expect(t.calls.any((c) => c.$1 == 'efibootmgr'), false);
          // Stage 8 checks it on its own.
          final u = Target(approvalOf(name))
            ..rootMount = fs == 'btrfs' ? 'btrfs /root' : '$fs /';
          final ctx8 = await finished(u);
          entry.value(u);
          expect(
            (await const PostInstallValidationStage().execute(ctx8)).success,
            false,
          );
        });
      }
    }

    // Review decision (a): a Btrfs root without /boot always gets a visible
    // menu; ext4/XFS roots without /boot keep the hidden one.
    for (final (name, fs, hidden) in [
      ('btrfsNoBoot', 'btrfs', false),
      ('ext4NoBoot', 'ext4', true),
      ('xfsNoBoot', 'xfs', true),
      ('mixed', 'btrfs', true),
    ]) {
      test(
        '$name: a hidden menu request ends ${hidden ? 'hidden' : 'visible'}',
        () async {
          final t = Target(approvalOf(name))
            ..rootMount = fs == 'btrfs' ? 'btrfs /root' : '$fs /'
            ..envList = name == 'btrfsNoBoot'
                ? 'env_block=512+1\nblsdir=/root/boot/loader/entries\n'
                      'boot_success=1\n'
                : 'boot_success=1\nmenu_auto_hide=1\n';
          final ctx = await finished(t, hidden: true);
          expect(ctx.bootMenuHiddenApplied, hidden);
          final lines = t.calls.map(line).toList();
          expect(
            lines.contains('chroot /mnt grub2-editenv - set menu_auto_hide=1'),
            hidden,
          );
          expect(
            lines.contains('chroot /mnt grub2-editenv - unset menu_auto_hide'),
            !hidden,
          );
          final result = await const PostInstallValidationStage().execute(ctx);
          expect(result.success, true, reason: result.message);
        },
      );
    }

    test('a separate /boot keeps its stub, mount check and scripts', () async {
      final t = Target(approvalOf('mixed'));
      final ctx = await finished(t);
      final lines = t.calls.map(line).toList();
      expect(lines, contains('findmnt ${bootMountQuery.join(' ')}'));
      expect(lines, isNot(contains('sh -c $bootDirectoryInRootCheck')));
      expect(lines.where((l) => l.contains('grub2-probe')), isEmpty);
      final stub = lines.singleWhere((l) => l.contains('EFI/fedora/grub.cfg'));
      expect(
        stub,
        contains('--set=dev ${uuid(t.bootNumber)}\nset prefix=(\$dev)/grub2\n'),
      );
      expect(
        (await const PostInstallValidationStage().execute(ctx)).success,
        true,
      );
      final grub = t.calls.singleWhere((c) => c.$2.contains('grub-validation'));
      expect(grub.$2, [
        '-c',
        postInstallGrubStubValidationScript,
        'grub-validation',
        uuid(t.bootNumber),
      ]);
    });
  });

  group('preflight (Task 7)', () {
    StageContext preflightContext(
      FakeCommandRunner f,
      ApprovedManualV2Plan approved,
    ) => StageContext(
      state: {
        'selectedDisk': '/dev/vda',
        'partitionMethod': 'manual',
        // The legacy key never decides a v2 root.
        'fileSystem': 'btrfs',
        '_approvedManualV2Plan': approved.json,
      },
      commandRunner: f,
      mountSession: SimulatedMountSession(f),
      log: (_) {},
      onProgress: (_, _) {},
      runCmd: (_, _, _, {isMock = false, allowedExitCodes = const [0]}) =>
          throw StateError('Preflight must never run mutations'),
      approvedManualV2Plan: approved,
      manualV2Supported: true,
    );
    // The oracle plans have a 1 GiB /boot; a small /boot payload fits it.
    const smallBoot =
        'Number of files: 4 (reg: 3, dir: 1)\n'
        'Total file size: 1048576 bytes\nTotal transferred file size: 0 bytes\n';
    FakeCommandRunner source({String? bootStats = smallBoot}) {
      final f = FakeCommandRunner();
      configurePreparedSource(
        f,
        disk: '/dev/vda',
        diskBytes: 256 << 30,
        bootStats: bootStats,
      );
      return f;
    }

    // Final fixes G2: every new separate mount the copy writes into is
    // measured on its own; [stats] by mount point, default an empty tree.
    const emptyTree =
        'Number of files: 1 (dir: 1)\n'
        'Total file size: 0 bytes\nTotal transferred file size: 0 bytes\n';
    FakeCommandRunner withMounts(
      FakeCommandRunner f,
      ApprovedManualV2Plan approved, [
      Map<String, String> stats = const {},
    ]) {
      final layout = ManualV2MountLayout.fromPlan(approved.plan);
      for (final mount in InstallPreflight.manualV2CopiedMountPoints(layout)) {
        f.addResponse(
          'rsync',
          InstallPreflight.manualV2MountInventoryArguments(
            const ['--exclude=/boot/efi/*', '--exclude=/boot/efi'],
            layout,
            mount,
          ),
          stdout: stats[mount] ?? emptyTree,
        );
      }
      return f;
    }

    List<String> fsChecks(FakeCommandRunner f) => [
      for (final c in f.commandLog)
        if (c.command == 'sh' &&
            c.args.length == 4 &&
            c.args[2] == 'ro-installer-filesystem')
          c.args[3],
    ];

    for (final (name, types) in [
      ('xfsRoot', ['ext4', 'vfat', 'xfs']),
      ('ext4Root', ['ext4', 'vfat']),
      ('kept', ['ext4', 'ntfs3', 'vfat']),
    ]) {
      test(
        '$name: root and /boot rows are budgeted, every type checked',
        () async {
          final f = withMounts(source(), approvalOf(name));
          expect(
            await const InstallPreflight().check(
              preflightContext(f, approvalOf(name)),
            ),
            isTrue,
          );
          expect(fsChecks(f), types);
        },
      );
    }

    test('G2: a new separate mount must hold what the copy puts there', () async {
      final approved = approvalOf('separate'); // new ext4 /var 8 GiB, xfs /tmp
      final layout = ManualV2MountLayout.fromPlan(approved.plan);
      expect(InstallPreflight.manualV2CopiedMountPoints(layout), [
        '/tmp',
        '/var',
      ]);
      // Only the /var subtree, after every exclude of the real copy.
      expect(
        InstallPreflight.manualV2MountInventoryArguments(
          const ['--exclude=/x/*'],
          layout,
          '/var',
        ),
        FileCopyStage.mainCopyArguments(const [
          '--exclude=/x/*',
          '--include=/var/',
          '--include=/var/**',
          '--exclude=*',
        ], dryRun: true),
      );
      String stats(int bytes) =>
          'Number of files: 1001 (reg: 1000, dir: 1)\n'
          'Total file size: $bytes bytes\nTotal transferred file size: 0 bytes\n';
      // 8 GiB holds 6 GiB + 20 % + 1001 x 16 KiB + 64 MiB, not 7 GiB.
      final fits = withMounts(source(), approved, {'/var': stats(6 << 30)});
      expect(
        await const InstallPreflight().check(preflightContext(fits, approved)),
        isTrue,
      );
      expect(
        fits.commandLog.where((c) => c.command == 'rsync').length,
        4,
        reason: 'root, /boot, /var, /tmp',
      );
      final full = withMounts(source(), approved, {'/var': stats(7 << 30)});
      expect(
        await const InstallPreflight().check(preflightContext(full, approved)),
        isFalse,
      );
      expect(
        await const InstallPreflight().inspect(
          preflightContext(
            withMounts(source(), approved, {'/var': stats(7 << 30)}),
            approved,
          ),
        ),
        matches(RegExp(r'^mount_too_small /var need=\d+\.\dGiB have=8\.0GiB$')),
      );
      // An unreadable inventory fails closed.
      final broken = withMounts(source(), approved, {'/tmp': 'garbage'});
      expect(
        await const InstallPreflight().check(
          preflightContext(broken, approved),
        ),
        isFalse,
      );
      expect(
        await const InstallPreflight().inspect(
          preflightContext(
            withMounts(source(), approved, {'/tmp': 'garbage'}),
            approved,
          ),
        ),
        'mount_measure_failed /tmp',
      );
    });

    test('G2: kept mounts are not measured; nested new mounts are cut out', () {
      final kept = ManualV2MountLayout.fromPlan(approvalOf('kept').plan);
      expect(InstallPreflight.manualV2CopiedMountPoints(kept), isEmpty);
      final approved = approvalOf('separate');
      final request = requestFromIntent(
        jsonDecode(jsonEncode(approved.approval['intent']))
            as Map<String, dynamic>,
      );
      for (final op in request['operations'] as List) {
        if (op['mountPoint'] == '/tmp') op['mountPoint'] = '/var/log';
      }
      final layout = ManualV2MountLayout.fromPlan(
        ManualPlanV2.build(
          snapshot: approved.plan.snapshot.json,
          request: request,
        ),
      );
      expect(InstallPreflight.manualV2CopiedMountPoints(layout), [
        '/var',
        '/var/log',
      ]);
      expect(
        InstallPreflight.manualV2MountInventoryArguments(
          const [],
          layout,
          '/var',
        ),
        FileCopyStage.mainCopyArguments(const [
          '--exclude=/var/log/*',
          '--include=/var/',
          '--include=/var/**',
          '--exclude=*',
        ], dryRun: true),
      );
      expect(
        InstallPreflight.manualV2MountInventoryArguments(
          const [],
          layout,
          '/var/log',
        ),
        FileCopyStage.mainCopyArguments(const [
          '--include=/var/',
          '--include=/var/log/',
          '--include=/var/log/**',
          '--exclude=*',
        ], dryRun: true),
      );
    });

    test('a kernel without the root file system fails', () async {
      final f = source()
        ..addResponse('sh', [
          '-c',
          r'grep -qw "$1" /proc/filesystems || modprobe -n -q "$1"',
          'ro-installer-filesystem',
          'xfs',
        ], exitCode: 1);
      expect(
        await const InstallPreflight().check(
          preflightContext(f, approvalOf('xfsRoot')),
        ),
        isFalse,
      );
    });

    test('a root below the measured budget (15 GiB floor) fails', () async {
      final approved = approvalOf('xfsRoot');
      final request = requestFromIntent(
        jsonDecode(jsonEncode(approved.approval['intent']))
            as Map<String, dynamic>,
      );
      for (final op in request['operations'] as List) {
        if (op['mountPoint'] == '/') op['sizeMiB'] = 14 * 1024;
      }
      final plan = ManualPlanV2.build(
        snapshot: approved.plan.snapshot.json,
        request: request,
      );
      final small = ApprovedManualV2Plan.fromJson({
        'snapshot': approved.json['snapshot'],
        'approval': {...approved.approval, 'intent': plan.intentJson},
      });
      expect(
        await const InstallPreflight().check(preflightContext(source(), small)),
        isFalse,
      );
    });

    test(
      'a 1 GiB /boot fails the measured /boot budget (300 MB payload)',
      () async {
        // PreparedBootCapacity: payload + (kernels + 1) x 192 MiB + 448 MiB
        // rescue + 64 MiB must fit 90% of the partition: about 2 GiB is needed.
        expect(
          await const InstallPreflight().check(
            preflightContext(source(bootStats: null), approvalOf('xfsRoot')),
          ),
          isFalse,
        );
      },
    );

    // Phase 2a / C: without a separate /boot the root holds the measured
    // payload (15 GiB floor, Phase 2a / H) and the whole /boot budget (payload, kernels,
    // rescue, reserve): the two budgets are added.
    ApprovedManualV2Plan withRootMiB(String name, int mib) {
      final approved = approvalOf(name);
      final request = requestFromIntent(
        jsonDecode(jsonEncode(approved.approval['intent']))
            as Map<String, dynamic>,
      );
      for (final op in request['operations'] as List) {
        if (op['mountPoint'] == '/') op['sizeMiB'] = mib;
      }
      final plan = ManualPlanV2.build(
        snapshot: approved.plan.snapshot.json,
        request: request,
      );
      return ApprovedManualV2Plan.fromJson({
        'snapshot': approved.json['snapshot'],
        'approval': {...approved.approval, 'intent': plan.intentJson},
      });
    }

    for (final name in ['btrfsNoBoot', 'ext4NoBoot', 'xfsNoBoot']) {
      test('$name: the root holds the payload and the /boot budget', () async {
        // 15 GiB + about 1.2 GiB of /boot (300 MB payload) fit.
        final f = withMounts(source(bootStats: null), approvalOf(name));
        expect(
          await const InstallPreflight().check(
            preflightContext(f, approvalOf(name)),
          ),
          isTrue,
        );
        expect(
          f.commandLog.where(
            (c) =>
                c.command == 'rsync' &&
                c.args.join(' ') ==
                    FileCopyStage.bootInventoryArguments.join(' '),
          ),
          hasLength(1),
          reason: 'the /boot payload is still measured',
        );
        // 15.5 GiB holds the 15 GiB root budget alone, not both.
        final small = withRootMiB(name, 15 * 1024 + 512);
        expect(
          await const InstallPreflight().check(
            preflightContext(withMounts(source(bootStats: null), small), small),
          ),
          isFalse,
        );
      });
    }

    test(
      'with a separate /boot a 16 GiB root is enough (budgets apart)',
      () async {
        final ok = withRootMiB('xfsRoot', 16 * 1024);
        expect(
          await const InstallPreflight().check(
            preflightContext(withMounts(source(), ok), ok),
          ),
          isTrue,
        );
      },
    );

    test('a layout phase 1 cannot finish fails', () async {
      // Phase 2a / C: growIntoDeleted (no /boot) is no longer refused for the
      // missing /boot; it still fails, now because its 20 GiB root is below
      // the 15 GiB floor plus the /boot budget (its fixture root is 20 GiB,
      // which now passes: Phase 2a / H lowered the floor from 40 GiB, so the
      // too-small root is built at exactly 15 GiB, below 15 GiB + the /boot budget).
      final tiny = withRootMiB('growIntoDeleted', 15 * 1024);
      expect(
        await const InstallPreflight().check(
          preflightContext(withMounts(source(), tiny), tiny),
        ),
        isFalse,
      );
      expect(
        await const InstallPreflight().inspect(
          preflightContext(withMounts(source(), tiny), tiny),
        ),
        matches(RegExp(r'^root_too_small need=\d+\.\dGiB have=15\.0GiB$')),
      );
      // The resized ext4 /srv as the root: refused (kept_system). Phase 2a /
      // D: was the kept 40 GiB /srv, which is no longer kept_system (an
      // empty proof in the approval admits it).
      final approved = approvalOf('multi');
      final request = requestFromIntent(
        jsonDecode(jsonEncode(approved.approval['intent']))
            as Map<String, dynamic>,
      );
      for (final op in request['operations'] as List) {
        if (op['mountPoint'] == '/') op['mountPoint'] = '/fresh';
      }
      for (final op in request['operations'] as List) {
        if (op['mountPoint'] == '/srv') op['mountPoint'] = '/';
      }
      final plan = ManualPlanV2.build(
        snapshot: approved.plan.snapshot.json,
        request: request,
      );
      expect(manualV2TargetProblem(plan), 'kept_system');
      final keptRoot = ApprovedManualV2Plan.fromJson({
        'snapshot': approved.json['snapshot'],
        'approval': {...approved.approval, 'intent': plan.intentJson},
      });
      expect(
        await const InstallPreflight().check(
          preflightContext(source(), keptRoot),
        ),
        isFalse,
      );
      expect(
        await const InstallPreflight().inspect(
          preflightContext(source(), keptRoot),
        ),
        'target_problem kept_system',
      );
    });
  });

  group('SELinux relabel', () {
    /// The 'kept' oracle plan with its kept ext4 at [mount] instead of /srv.
    ApprovedManualV2Plan keptAt(String mount, {List<String>? options}) {
      final approved = approvalOf('kept');
      final request = requestFromIntent(
        jsonDecode(jsonEncode(approved.approval['intent']))
            as Map<String, dynamic>,
      );
      for (final op in request['operations'] as List) {
        if (op['mountPoint'] == '/srv') {
          op['mountPoint'] = mount;
          if (options != null) op['mountOptions'] = options;
        }
      }
      final plan = ManualPlanV2.build(
        snapshot: approved.plan.snapshot.json,
        request: request,
      );
      return ApprovedManualV2Plan.fromJson({
        'snapshot': approved.json['snapshot'],
        'approval': {...approved.approval, 'intent': plan.intentJson},
      });
    }

    Future<(SelinuxRelabel?, _Relabel)> relabel(Target t, String table) async {
      final ctx = contextFor(t);
      final runner = _Relabel(t, table);
      final result = await relabelTarget(
        StageContext(
          state: ctx.state,
          log: (_) {},
          onProgress: (_, _) {},
          commandRunner: runner,
          runCmd: ctx.runCmd,
          approvedManualV2Plan: t.approved,
          manualV2Supported: true,
        )..manualV2Mounts = ctx.manualV2Mounts,
      );
      return (result, runner);
    }

    String labelled(Target t) => [
      for (final m in t.layout.mounts)
        '/dev/vda${m.number} ${m.mountPoint} ${m.type} '
            '${m.type == 'vfat' || m.type == 'ntfs3' ? 'ro' : 'rw,seclabel'} 0 0',
      'proc /proc proc rw 0 0',
    ].join('\n');

    test(
      'G1: a kept /home keeps its customised labels: restorecon-like pass '
      'without -F, after the forced pass over the new file systems',
      () async {
        final t = Target(keptAt('/home'));
        final (result, runner) = await relabel(t, labelled(t));
        expect(result, SelinuxRelabel.done);
        // Forced write, plain write, then both dry runs.
        expect(runner.setfiles, hasLength(4));
        final forced = runner.setfiles[0], plain = runner.setfiles[1];
        expect(forced, contains('-F'));
        expect(forced.sublist(forced.length - 5), [
          '/',
          '/boot',
          '/var/cache',
          '/var/log',
          '/var/tmp',
        ]);
        expect(forced.join(' '), contains('-e /home '));
        expect(plain, isNot(contains('-F')));
        expect(plain.last, '/home');
        expect(plain[plain.length - 2], endsWith('/file_contexts'));
        expect(plain.join(' '), isNot(contains('-e /home')));
        expect(plain.join(' '), contains('-e /win'));
        expect(runner.setfiles[2], [
          ...forced.take(2),
          '-n',
          '-v',
          ...forced.skip(2),
        ]);
        expect(runner.setfiles[3], [
          ...plain.take(2),
          '-n',
          '-v',
          ...plain.skip(2),
        ]);
        // A kept /home without labels cannot be relabelled here either.
        final table = labelled(
          t,
        ).replaceFirst(RegExp(r' /home (\S+) rw,seclabel'), ' /home \$1 rw');
        expect(table, isNot(labelled(t)));
        expect((await relabel(t, table)).$1, SelinuxRelabel.firstBoot);
        // A kept /home mounted read-only is never written: excluded entirely.
        final ro = Target(keptAt('/home', options: ['ro']));
        final (roResult, roRunner) = await relabel(ro, labelled(ro));
        expect(roResult, SelinuxRelabel.done);
        expect(roRunner.setfiles, hasLength(2));
        expect(roRunner.setfiles.first.join(' '), contains('-e /home '));
        expect(
          roRunner.setfiles.first.where((a) => a == '/home'),
          hasLength(1),
          reason: 'only as an exclude, never as a root',
        );
      },
    );

    test('every mounted Linux file system of the plan is relabelled; FAT and '
        'NTFS are excluded', () async {
      final t = Target(approvalOf('kept'));
      final ctx = contextFor(t);
      t.files['/mnt/etc/selinux/config'] = 'SELINUXTYPE=targeted\n';
      final table = [
        for (final m in t.layout.mounts)
          '/dev/vda${m.number} ${m.mountPoint} ${m.type} '
              '${m.type == 'vfat' || m.type == 'ntfs3' ? 'ro' : 'rw,seclabel'} 0 0',
        'proc /proc proc rw 0 0',
      ].join('\n');
      final runner = _Relabel(t, table);
      final relabel = await relabelTarget(
        StageContext(
          state: ctx.state,
          log: (_) {},
          onProgress: (_, _) {},
          commandRunner: runner,
          runCmd: ctx.runCmd,
          approvedManualV2Plan: t.approved,
          manualV2Supported: true,
        )..manualV2Mounts = ctx.manualV2Mounts,
      );
      expect(relabel, SelinuxRelabel.done);
      final setfiles = runner.setfiles.first;
      // Final fixes G1: a kept data mount (/srv) is never relabelled.
      expect(setfiles.sublist(setfiles.length - 6), [
        '/',
        '/boot',
        '/home',
        '/var/cache',
        '/var/log',
        '/var/tmp',
      ]);
      expect(setfiles.join(' '), contains('-e /win'));
      expect(setfiles.join(' '), contains('-e /srv'));
      expect(setfiles.join(' '), contains('-e /boot/efi'));
      expect(runner.setfiles, hasLength(2), reason: 'no kept home: one pass');
    });

    test(
      'XFS kopya: everything the v2 copy writes (labels skipped) is '
      'relabelled by the forced pass or took the live label in stage 5',
      () async {
        for (final name in mountableCases()) {
          final t = Target(approvalOf(name));
          final copied = await const FileCopyStage().execute(contextFor(t));
          expect(copied.success, true, reason: '$name: ${copied.message}');
          final main = t.calls
              .firstWhere((c) => c.$1 == 'rsync' && c.$2.last == '/mnt/')
              .$2;
          expect(main, containsAllInOrder(FileCopyStage.selinuxLabelFilters));
          final chconed = {
            for (final c in t.calls)
              if (c.$1 == 'chcon') c.$2.first.substring('--reference='.length),
          };
          bool written(String path) =>
              !main.contains('--exclude=$path') &&
              !t.layout.mounts.any(
                (m) =>
                    main.contains('--exclude=${m.mountPoint}') &&
                    VerifiedMountSession.below(path, m.mountPoint),
              );
          final (result, runner) = await relabel(t, labelled(t));
          expect(result, SelinuxRelabel.done, reason: name);
          final forced = runner.setfiles.first;
          expect(forced, contains('-F'));
          expect(forced, isNot(contains('-n')));
          final contexts = forced.indexWhere(
            (a) => a.endsWith('/file_contexts'),
          );
          final roots = forced.sublist(contexts + 1);
          final excludes = [
            for (var i = 0; i < contexts; i++)
              if (forced[i] == '-e') forced[i + 1],
          ];
          expect(roots, contains('/'), reason: name);
          for (final m in t.layout.mounts) {
            final path = m.mountPoint;
            if (!written(path)) {
              // Not written by the copy: kept data (and the ESP).
              expect(
                ManualV2Target.keptDataMountPoints(t.layout).contains(path) ||
                    path == '/boot/efi',
                true,
                reason: '$name $path',
              );
              continue;
            }
            if (m.type == 'vfat' || m.type == 'ntfs3') {
              continue; // No SELinux labels on FAT/NTFS at all.
            }
            final hidden = excludes.where(
              (e) => VerifiedMountSession.below(path, e),
            );
            if (hidden.isEmpty) {
              // setfiles does not cross mounts: each one is a root of its own.
              expect(roots, contains(path), reason: '$name $path');
            } else {
              expect(
                hidden.every(FileCopyStage.relabelUnreachable.contains) &&
                    chconed.contains(path),
                true,
                reason:
                    '$name $path is copied, but neither relabelled nor '
                    'labelled in stage 5',
              );
            }
          }
          // Every relabel exclude the copy writes into is labelled in stage 5.
          for (final dir in relabelExcluded) {
            if (written(dir)) {
              expect(chconed, contains(dir), reason: '$name $dir');
            }
          }
        }
      },
    );

    test('a plan mount without labels falls back to the first boot', () async {
      final t = Target(approvalOf('kept'));
      final ctx = contextFor(t);
      final table = [
        for (final m in t.layout.mounts)
          '/dev/vda${m.number} ${m.mountPoint} ${m.type} '
              '${m.mountPoint == '/boot' ? 'rw' : 'rw,seclabel'} 0 0',
      ].join('\n');
      final runner = _Relabel(t, table);
      final relabel = await relabelTarget(
        StageContext(
          state: ctx.state,
          log: (_) {},
          onProgress: (_, _) {},
          commandRunner: runner,
          runCmd: ctx.runCmd,
          approvedManualV2Plan: t.approved,
          manualV2Supported: true,
        )..manualV2Mounts = ctx.manualV2Mounts,
      );
      expect(relabel, SelinuxRelabel.firstBoot);
      expect(runner.setfiles, isEmpty);
    });
  });

  group('kept empty /, /boot, /var (phase 2a / D)', () {
    const gib = 1 << 30;
    Map<String, dynamic> raw(String name) =>
        jsonDecode(jsonEncode(oracle[name])) as Map<String, dynamic>;

    /// The 'keptRoot' oracle (kept ext4 / 2 and kept XFS /var 4, new /boot,
    /// swap) with other free bytes.
    ApprovedManualV2Plan keptRoot({Map<String, Object?>? kept}) {
      final value = raw('keptRoot');
      if (kept != null) value['approval']['keptFreeBytes'] = kept;
      return ApprovedManualV2Plan.fromJson(value);
    }

    /// [name]'s plan with its row at [from] moved to [to] (another row at
    /// [to] moves to /fresh), approval otherwise unchanged.
    Map<String, dynamic> moved(String name, String from, String to) {
      final approved = raw(name);
      final plan = approvalOf(name).plan;
      final request = requestFromIntent(
        jsonDecode(jsonEncode(approved['approval']['intent']))
            as Map<String, dynamic>,
      );
      for (final op in request['operations'] as List) {
        if (op['mountPoint'] == to) op['mountPoint'] = '/fresh';
      }
      for (final op in request['operations'] as List) {
        if (op['mountPoint'] == from) op['mountPoint'] = to;
      }
      approved['approval']['intent'] = ManualPlanV2.build(
        snapshot: plan.snapshot.json,
        request: request,
      ).intentJson;
      return approved;
    }

    test('the approval carries exactly the kept /, /boot, /var free bytes', () {
      expect(keptRoot().keptFreeBytes, {2: 38 * gib, 4: 19 * gib});
      expect(raw('kept')['approval']['keptFreeBytes'], isEmpty);
      for (final kept in <Map<String, Object?>>[
        {},
        {'2': 38 * gib},
        {'2': 38 * gib, '4': 19 * gib, '1': 1},
        {'2': -1, '4': 1},
        {'2': 1.5, '4': 1},
        {'2': '1', '4': 1},
        {'2': null, '4': 1},
        {'2': maximumSnapshotBytes + 1, '4': 1},
      ]) {
        expect(
          () => keptRoot(kept: kept),
          throwsFormatException,
          reason: '$kept',
        );
      }
      final missing = raw('keptRoot');
      (missing['approval'] as Map).remove('keptFreeBytes');
      expect(
        () => ApprovedManualV2Plan.fromJson(missing),
        throwsFormatException,
      );
      // A kept data mount never carries a proof.
      final data = raw('kept');
      data['approval']['keptFreeBytes'] = {'2': gib};
      expect(() => ApprovedManualV2Plan.fromJson(data), throwsFormatException);
      // The kept /srv of 'kept' moved to /, /boot or /var needs one.
      for (final point in ['/', '/var']) {
        final value = moved('kept', '/srv', point);
        expect(
          () => ApprovedManualV2Plan.fromJson(value),
          throwsFormatException,
          reason: point,
        );
        value['approval']['keptFreeBytes'] = {'2': 39 * gib};
        expect(
          manualV2TargetProblem(ApprovedManualV2Plan.fromJson(value).plan),
          isNull,
          reason: point,
        );
      }
    });

    test('kept: no target problem; resized: still kept_system', () {
      expect(manualV2TargetProblem(keptRoot().plan), isNull);
      expect(manualV2TargetProblem(approvalOf('keptBtrfsRoot').plan), isNull);
      // multi resizes ext4 2 at /srv: moved to /, /boot or /var it stays
      // refused (its free space is only known after the resize).
      for (final point in ['/', '/boot', '/var']) {
        final value = moved('multi', '/srv', point);
        expect(
          manualV2TargetProblem(ApprovedManualV2Plan.fromJson(value).plan),
          'kept_system',
          reason: point,
        );
      }
    });

    test('mounts: the kept / and /var get the mode of a new file system', () {
      final layout = ManualV2MountLayout.fromPlan(keptRoot().plan);
      final byPoint = {for (final m in layout.mounts) m.mountPoint: m};
      expect(byPoint['/']!.kept, isTrue);
      expect(byPoint['/']!.rootMode, '0755');
      expect(byPoint['/var']!.rootMode, '0755');
      expect(byPoint['/boot']!.rootMode, '0755');
      expect(layout.rootKept, isTrue);
      // A kept data mount stays as it is.
      final kept = ManualV2MountLayout.fromPlan(approvalOf('kept').plan);
      expect(
        kept.mounts.singleWhere((m) => m.mountPoint == '/srv').rootMode,
        isNull,
      );
      // A kept Btrfs root gets the standard subvolumes inside it.
      final btrfs = ManualV2MountLayout.fromPlan(
        approvalOf('keptBtrfsRoot').plan,
      );
      expect(btrfs.subvolumes.keys.first, 'root');
      expect(btrfs.rootKept, isTrue);
    });

    test('target: the copy writes / and /var, fstab without nofail', () {
      final t = Target(keptRoot());
      final target = ManualV2Target(
        t.approved.plan,
        t.layout,
        t.approved.approval['allocationGuids']['partitions']
            as Map<String, dynamic>,
      );
      expect(target.copyExcludedMountPoints, isEmpty);
      final fstab = target.fstab(expectedIds(t));
      expect(fstab, contains('UUID=${uuid(2)} / ext4 defaults,noatime 1 1\n'));
      expect(fstab, contains('UUID=${uuid(4)} /var xfs defaults 0 0\n'));
      expect(fstab, isNot(contains('nofail')));
    });

    test('identities: a kept / or /var UUID found twice is refused', () async {
      final t = Target(keptRoot());
      expect(await readManualV2Identities(contextFor(t)), expectedIds(t));
      for (final n in [2, 4]) {
        final cloned = Target(keptRoot());
        cloned.devices['UUID=${uuid(n)}'] = ['/dev/vda$n', '/dev/sdb1'];
        expect(
          await readManualV2Identities(contextFor(cloned)),
          isNull,
          reason: '$n',
        );
      }
      // A kept data mount is still named by its PARTUUID (unchanged).
      final data = Target(approvalOf('kept'));
      data.devices['UUID=${uuid(2)}'] = ['/dev/vda2', '/dev/sdb1'];
      expect(
        (await readManualV2Identities(contextFor(data)))![2]!.byPartition,
        isTrue,
      );
    });

    test('stages 6-8: a healthy kept-root target validates; only formatted '
        'rows are signature-checked', () async {
      final t = Target(keptRoot())..rootMount = 'ext4 /';
      final ctx = await finished(t);
      final result = await const PostInstallValidationStage().execute(ctx);
      expect(result.success, true, reason: result.message);
      expect(
        [
          for (final c in t.calls)
            if (c.$1 == 'wipefs') c.$2.last,
        ],
        ['/dev/vda5', '/dev/vda6'],
      );
      final bls = t.calls.singleWhere(
        (c) => c.$1 == 'chroot' && c.$2.contains('bls-validation'),
      );
      expect(bls.$2.sublist(5), [
        'root=UUID=${uuid(2)}',
        '',
        'systemd.gpt_auto=0',
      ]);
    });

    test('a kept /boot must be readable by GRUB (grub2-probe in stages 7 and '
        '8); a new /boot is not probed', () async {
      final value = moved('kept', '/srv', '/boot');
      value['approval']['keptFreeBytes'] = {'2': 30 * gib};
      List<String> probes(Target t) => [
        for (final c in t.calls)
          if (c.$1 == 'chroot' && c.$2.contains('grub2-probe')) c.$2.join(' '),
      ];
      final t = Target(ApprovedManualV2Plan.fromJson(value));
      final ctx = await finished(t);
      expect(probes(t), [
        '/mnt grub2-probe --target=fs_uuid /boot/grub2',
        '/mnt grub2-probe --target=fs /boot/grub2',
      ]);
      final result = await const PostInstallValidationStage().execute(ctx);
      expect(result.success, true, reason: result.message);
      expect(probes(t), hasLength(4));
      // GRUB cannot read it: stage 7 stops.
      final unreadable = Target(ApprovedManualV2Plan.fromJson(value))
        ..grubProbeExit = 1;
      expect(
        (await const BootloaderStage().execute(contextFor(unreadable))).success,
        isFalse,
      );
      // A new /boot (every plan before) is never probed.
      final fresh = Target(approvalOf('kept'));
      await finished(fresh);
      expect(probes(fresh), isEmpty);
    });

    test('SELinux: the kept / and /var are relabelled like new ones', () async {
      final t = Target(keptRoot());
      final ctx = contextFor(t);
      t.files['/mnt/etc/selinux/config'] = 'SELINUXTYPE=targeted\n';
      final table = [
        for (final m in t.layout.mounts)
          '/dev/vda${m.number} ${m.mountPoint} ${m.type} '
              '${m.type == 'vfat' ? 'ro' : 'rw,seclabel'} 0 0',
      ].join('\n');
      final runner = _Relabel(t, table);
      final relabel = await relabelTarget(
        StageContext(
          state: ctx.state,
          log: (_) {},
          onProgress: (_, _) {},
          commandRunner: runner,
          runCmd: ctx.runCmd,
          approvedManualV2Plan: t.approved,
          manualV2Supported: true,
        )..manualV2Mounts = ctx.manualV2Mounts,
      );
      expect(relabel, SelinuxRelabel.done);
      expect(runner.setfiles, hasLength(2), reason: 'one forced pass');
      final setfiles = runner.setfiles.first;
      expect(setfiles, contains('-F'));
      expect(setfiles.sublist(setfiles.length - 3), ['/', '/boot', '/var']);
      expect(setfiles.join(' '), isNot(contains('-e / ')));
      expect(setfiles.join(' '), isNot(contains('-e /var')));
      expect(setfiles.join(' '), contains('-e /boot/efi'));
    });

    group('preflight', () {
      StageContext preflight(FakeCommandRunner f, ApprovedManualV2Plan a) =>
          StageContext(
            state: {
              'selectedDisk': '/dev/vda',
              'partitionMethod': 'manual',
              'fileSystem': 'btrfs',
              '_approvedManualV2Plan': a.json,
            },
            commandRunner: f,
            mountSession: SimulatedMountSession(f),
            log: (_) {},
            onProgress: (_, _) {},
            runCmd: (_, _, _, {isMock = false, allowedExitCodes = const [0]}) =>
                throw StateError('Preflight must never run mutations'),
            approvedManualV2Plan: a,
            manualV2Supported: true,
          );
      String stats(int bytes) =>
          'Number of files: 1001 (reg: 1000, dir: 1)\n'
          'Total file size: $bytes bytes\nTotal transferred file size: 0 bytes\n';
      FakeCommandRunner source(ApprovedManualV2Plan a, {int varBytes = 0}) {
        final f = FakeCommandRunner();
        configurePreparedSource(
          f,
          disk: '/dev/vda',
          diskBytes: 256 << 30,
          bootStats:
              'Number of files: 4 (reg: 3, dir: 1)\n'
              'Total file size: 1048576 bytes\nTotal transferred file size: 0 bytes\n',
        );
        final layout = ManualV2MountLayout.fromPlan(a.plan);
        for (final mount in InstallPreflight.manualV2CopiedMountPoints(
          layout,
        )) {
          f.addResponse(
            'rsync',
            InstallPreflight.manualV2MountInventoryArguments(
              const ['--exclude=/boot/efi/*', '--exclude=/boot/efi'],
              layout,
              mount,
            ),
            stdout: stats(varBytes),
          );
        }
        return f;
      }

      test('the kept /var is measured like a new mount', () {
        final layout = ManualV2MountLayout.fromPlan(keptRoot().plan);
        expect(InstallPreflight.manualV2CopiedMountPoints(layout), ['/var']);
      });

      test(
        'the budget is the measured free space, not the partition',
        () async {
          // The kept root partition is 40 GiB: as a new one it would hold the
          // 15 GiB floor with room to spare; the kept file system's 14 GiB
          // free (the measured space, not the partition) do not.
          final fits = keptRoot(kept: {'2': 41 * gib, '4': 19 * gib});
          expect(
            await const InstallPreflight().check(preflight(source(fits), fits)),
            isTrue,
          );
          final small = keptRoot(kept: {'2': 14 * gib, '4': 19 * gib});
          expect(
            await const InstallPreflight().check(
              preflight(source(small), small),
            ),
            isFalse,
          );
          // /var: 6 GiB of payload in 19 GiB free fits, in 7 GiB free not.
          expect(
            await const InstallPreflight().check(
              preflight(source(fits, varBytes: 6 * gib), fits),
            ),
            isTrue,
          );
          final tight = keptRoot(kept: {'2': 41 * gib, '4': 7 * gib});
          expect(
            await const InstallPreflight().check(
              preflight(source(tight, varBytes: 6 * gib), tight),
            ),
            isFalse,
          );
        },
      );
    });

    test('the install gate lets a kept empty root through, never a resized '
        'one', () async {
      Future<InstallService> run(Object approval) async {
        final service = InstallService(
          commandRunner: _Recorder(),
          manualV2Supported: true,
        );
        await service.runInstall(
          {
            'selectedDisk': '/dev/vda',
            'partitionMethod': 'manual',
            'fileSystem': 'btrfs',
            '_approvedManualV2Plan': jsonDecode(jsonEncode(approval)),
          },
          (_, _) {},
          (_) {},
          isMock: true,
        );
        return service;
      }

      expect(
        (await run(raw('keptRoot'))).lastOutcome?.primaryFailure,
        isNot(anyOf('UNSUPPORTED_MODE', 'PREFLIGHT_FAILED')),
      );
      expect(
        (await run(moved('multi', '/srv', '/'))).lastOutcome?.primaryFailure,
        'UNSUPPORTED_MODE',
      );
      final unproven = raw('keptRoot');
      unproven['approval']['keptFreeBytes'] = <String, Object?>{};
      expect(
        (await run(unproven)).lastOutcome?.primaryFailure,
        'PREFLIGHT_FAILED',
      );
    });
  });

  group('LUKS (phase 2a / F)', () {
    String line(String command, List<String> args) =>
        '$command ${args.join(' ')}';

    test('identities: the LUKS header on the partition, the file system on '
        'its mapper', () async {
      final t = Target(approvalOf('luks'));
      final ids = await readManualV2Identities(contextFor(t));
      expect(ids, expectedIds(t));
      expect(ids![6]!.node, '/dev/mapper/ro-luks-6');
      expect(ids[6]!.luksUuid, luksUuid(6));
      expect(ids[5]!.luksUuid, isNull);
      final calls = t.calls.map((c) => line(c.$1, c.$2)).toList();
      for (final n in [6, 7]) {
        expect(calls, contains('blkid -p -o export /dev/vda$n'));
        expect(calls, contains('blkid -p -o export /dev/mapper/ro-luks-$n'));
        expect(
          calls,
          contains('blkid -c /dev/null -o device -t UUID=${luksUuid(n)}'),
        );
      }
    });

    final identityRefusals = <String, void Function(Target)>{
      'a plain file system on the partition': (t) => t.probe['/dev/vda6'] =
          'UUID=${uuid(6)}\nTYPE=btrfs\nPART_ENTRY_UUID=${t.guidOf(6)}\n',
      'LUKS1': (t) => t.probe['/dev/vda6'] =
          'UUID=${luksUuid(6)}\nVERSION=1\nTYPE=crypto_LUKS\n'
          'PART_ENTRY_UUID=${t.guidOf(6)}\n',
      'another GPT entry': (t) => t.probe['/dev/vda7'] =
          'UUID=${luksUuid(7)}\nVERSION=2\nTYPE=crypto_LUKS\n'
          'PART_ENTRY_UUID=${t.guidOf(5)}\n',
      'the LUKS UUID on a second device': (t) =>
          t.devices['UUID=${luksUuid(7)}'] = ['/dev/vda7', '/dev/sdb1'],
      'a cloned file system UUID (never PARTUUID for a mapper)': (t) =>
          t.devices['UUID=${uuid(7)}'] = ['/dev/mapper/ro-luks-7', '/dev/sdb3'],
      'another file system on the mapper': (t) =>
          t.probe['/dev/mapper/ro-luks-7'] = 'UUID=${uuid(7)}\nTYPE=ext4\n',
    };
    for (final entry in identityRefusals.entries) {
      test('identities refused: ${entry.key}', () async {
        final t = Target(approvalOf('luks'));
        entry.value(t);
        expect(await readManualV2Identities(contextFor(t)), isNull);
      });
    }

    test('stages 6-8: crypttab, rd.luks.uuid in GRUB_CMDLINE_LINUX, the crypt '
        'drop-in, and every check of stage 8', () async {
      final t = Target(approvalOf('luks'));
      final ctx = await finished(t);
      expect(
        t.writes['/mnt/etc/crypttab'],
        '# /etc/crypttab generated by ro-Installer\n'
        'luks-${luksUuid(6)} UUID=${luksUuid(6)} none discard\n'
        'luks-${luksUuid(7)} UUID=${luksUuid(7)} none discard\n',
      );
      final token = 'rd.luks.uuid=${luksUuid(6)}';
      final calls = t.calls.map((c) => line(c.$1, c.$2)).toList();
      expect(
        calls,
        contains(
          'sh -c echo "root=UUID=${uuid(6)} ro rootflags=subvol=root $token '
          'systemd.gpt_auto=0 rhgb quiet" > /mnt/etc/kernel/cmdline',
        ),
      );
      expect(
        calls.singleWhere((c) => c.contains('/mnt/etc/default/grub')),
        contains('GRUB_CMDLINE_LINUX="$token systemd.gpt_auto=0 rhgb quiet"'),
      );
      expect(
        calls,
        contains(
          'sh -c $manualV2XfsDracutScript ro-installer-write '
          '${ManualV2Luks.dracutConf} ${ManualV2Luks.dracutLine}',
        ),
      );
      final dracutAt = calls.indexWhere(
        (c) => c.contains(bootloaderDracutScript),
      );
      expect(
        calls.indexWhere((c) => c.contains(ManualV2Luks.dracutConf)),
        lessThan(dracutAt),
      );
      t.calls.clear();
      final result = await const PostInstallValidationStage().execute(ctx);
      expect(result.success, true, reason: result.message);
      final stage8 = t.calls.map((c) => line(c.$1, c.$2)).toList();
      expect(
        [
          for (final c in t.calls)
            if (c.$1 == 'wipefs') c.$2.last,
        ],
        [
          '/dev/vda5',
          '/dev/mapper/ro-luks-6',
          '/dev/mapper/ro-luks-7',
          '/dev/vda8',
          '/dev/vda6',
          '/dev/vda7',
        ],
      );
      expect(stage8, contains('/usr/sbin/cryptsetup luksDump /dev/vda6'));
      expect(stage8, contains('/usr/sbin/cryptsetup luksDump /dev/vda7'));
      expect(t.calls.singleWhere((c) => c.$2.contains('luks-cmdline')).$2, [
        '/mnt',
        'sh',
        '-c',
        postInstallLuksCmdlineValidationScript,
        'luks-cmdline',
        token,
        '$token systemd.gpt_auto=0 rhgb quiet',
      ]);
      expect(
        stage8,
        contains(
          'chroot /mnt sh -c $postInstallLuksInitramfsValidationScript '
          'luks-initramfs trq',
        ),
      );
      // Review 1: the console keymap the passphrase was typed in, before dracut.
      expect(t.writes['/mnt/etc/vconsole.conf'], 'KEYMAP=trq\nXKBLAYOUT=tr\n');
      expect(
        calls.indexWhere((c) => c.contains(manualV2LuksVconsoleScript)),
        allOf(greaterThan(-1), lessThan(dracutAt)),
      );
      // The mapper is the mounted source of / and /home.
      expect(
        stage8.where((c) => c.startsWith('findmnt -rn -o FSTYPE,UUID')),
        isNotEmpty,
      );
    });

    test('review 8: an encrypted non-root mount waits for its passphrase '
        'without a device timeout; the root and plain rows are unchanged', () {
      final t = Target(approvalOf('luks'));
      final target = contextFor(t).manualV2Target!;
      final fstab = target.fstab(expectedIds(t)).split('\n');
      expect(
        fstab.singleWhere((l) => l.contains(' /home ')),
        'UUID=${uuid(7)} /home xfs defaults,x-systemd.device-timeout=0 0 0',
      );
      expect(
        fstab.singleWhere((l) => l.contains(' / btrfs ')),
        isNot(contains('device-timeout')),
      );
      expect(
        fstab.singleWhere((l) => l.contains(' /boot ')),
        isNot(contains('device-timeout')),
      );
      final plain = Target(approvalOf('mixed'));
      expect(
        contextFor(plain).manualV2Target!.fstab(expectedIds(plain)),
        isNot(contains('device-timeout')),
      );
    });

    test('review 1: stage 7 stops before dracut when the console keyboard '
        'cannot be written or is unknown', () async {
      for (final unknown in [false, true]) {
        final t = Target(approvalOf('luks'));
        final ctx = contextFor(t);
        if (unknown) {
          ctx.luksKeyboard = null;
        } else {
          t.failing.add('sh -c $manualV2LuksVconsoleScript');
        }
        final finalization = await const TargetFinalizationStage().execute(ctx);
        expect(finalization.success, true);
        t.files['/mnt/etc/default/grub'] = 'GRUB_DISABLE_OS_PROBER=true\n';
        final boot = await const BootloaderStage().execute(ctx);
        expect(boot.success, false, reason: 'unknown: $unknown');
        expect(
          t.calls.where((c) => c.$2.contains(bootloaderDracutScript)),
          isEmpty,
        );
      }
    });

    test('an encrypted /home alone: crypttab, no rd.luks.uuid, no crypt '
        'drop-in', () async {
      final t = Target(approvalOf('luksHome'))..rootMount = 'btrfs /root';
      final ctx = await finished(t);
      expect(
        t.writes['/mnt/etc/crypttab'],
        '# /etc/crypttab generated by ro-Installer\n'
        'luks-${luksUuid(6)} UUID=${luksUuid(6)} none discard\n',
      );
      final calls = t.calls.map((c) => line(c.$1, c.$2)).toList();
      expect(calls.where((c) => c.contains('rd.luks.uuid')), isEmpty);
      expect(calls.where((c) => c.contains(ManualV2Luks.dracutConf)), isEmpty);
      t.calls.clear();
      final result = await const PostInstallValidationStage().execute(ctx);
      expect(result.success, true, reason: result.message);
      final stage8 = t.calls.map((c) => line(c.$1, c.$2)).toList();
      expect(stage8, contains('/usr/sbin/cryptsetup luksDump /dev/vda6'));
      expect(stage8.where((c) => c.contains('luks-cmdline')), isEmpty);
    });

    test(
      'a plan without encrypted rows writes and checks no crypttab',
      () async {
        final t = Target(approvalOf('mixed'));
        final ctx = await finished(t);
        t.calls.clear();
        expect(
          (await const PostInstallValidationStage().execute(ctx)).success,
          true,
        );
        expect(t.writes.containsKey('/mnt/etc/crypttab'), false);
        expect(
          t.calls.where(
            (c) =>
                c.$1 == '/usr/sbin/cryptsetup' ||
                c.$2.any((a) => a.contains('crypttab')),
          ),
          isEmpty,
        );
      },
    );

    final stage8Refusals = <String, void Function(Target)>{
      'crypttab edited': (t) => t.files['/mnt/etc/crypttab'] =
          '${t.writes['/mnt/etc/crypttab']}luks-x UUID=x none\n',
      'crypttab gone': (t) {
        t.writes.remove('/mnt/etc/crypttab');
      },
      'LUKS1 header': (t) => t.dumps['/dev/vda7'] = t
          .luksDump(7)
          .replaceFirst('Version:       \t2', 'Version:       \t1'),
      'another LUKS UUID in the header': (t) => t.dumps['/dev/vda6'] = t
          .luksDump(6)
          .replaceFirst(luksUuid(6), luksUuid(9)),
      'two UUID lines in the header': (t) =>
          t.dumps['/dev/vda6'] = '${t.luksDump(6)}UUID: ${luksUuid(6)}\n',
      'luksDump failed': (t) =>
          t.failing.add('/usr/sbin/cryptsetup luksDump /dev/vda6'),
      'an old signature beside LUKS': (t) =>
          t.signatures['/dev/vda6'] = 'crypto_LUKS\next4\n',
      'three LUKS headers': (t) =>
          t.signatures['/dev/vda7'] = 'crypto_LUKS\n' * 3,
      'the plain file system on the partition too': (t) =>
          t.signatures['/dev/vda7'] = 'xfs\n',
      'vconsole.conf not written in stage 7': (t) =>
          t.writes.remove('/mnt/etc/vconsole.conf'),
      'vconsole.conf edited after stage 7': (t) =>
          t.files['/mnt/etc/vconsole.conf'] = 'KEYMAP=us\n',
      'kernel command line without the root': (t) => t.failing.add(
        'chroot /mnt sh -c $postInstallLuksCmdlineValidationScript',
      ),
      'initramfs without crypt': (t) => t.failing.add(
        'chroot /mnt sh -c $postInstallLuksInitramfsValidationScript',
      ),
      'a partition mounted instead of its mapper': (t) =>
          t.mounts['/mnt/home'] = 'xfs ${uuid(7)} / /dev/vda7',
    };
    for (final entry in stage8Refusals.entries) {
      test('stage 8 refused: ${entry.key}', () async {
        final t = Target(approvalOf('luks'));
        final ctx = await finished(t);
        entry.value(t);
        expect(
          (await const PostInstallValidationStage().execute(ctx)).success,
          false,
        );
      });
    }

    group('kernel command line check (real shell)', () {
      Future<int> run(String grub, String cmdline, List<String> entries) async {
        final dir = Directory.systemTemp.createTempSync('ro-luks-cmdline-');
        addTearDown(() => dir.deleteSync(recursive: true));
        File('${dir.path}/grub').writeAsStringSync(grub);
        File('${dir.path}/cmdline').writeAsStringSync(cmdline);
        Directory('${dir.path}/entries').createSync();
        for (final (i, options) in entries.indexed) {
          File('${dir.path}/entries/e$i.conf').writeAsStringSync(
            'title x\nversion 6.1\noptions $options\nlinux /vmlinuz\n',
          );
        }
        final script = postInstallLuksCmdlineValidationScript
            .replaceAll('/etc/default/grub', '${dir.path}/grub')
            .replaceAll('/etc/kernel/cmdline', '${dir.path}/cmdline')
            .replaceAll('/boot/loader/entries', '${dir.path}/entries');
        final result = await Process.run('sh', [
          '-c',
          script,
          'luks-cmdline',
          'rd.luks.uuid=U1',
          'rd.luks.uuid=U1 systemd.gpt_auto=0 rhgb quiet',
        ]);
        return result.exitCode;
      }

      const grub =
          'GRUB_TIMEOUT=5\n'
          'GRUB_CMDLINE_LINUX="rd.luks.uuid=U1 systemd.gpt_auto=0 rhgb quiet"\n';
      const good =
          'root=UUID=R ro rd.luks.uuid=U1 systemd.gpt_auto=0 rhgb quiet';

      test('accepts the token once everywhere', () async {
        expect(await run(grub, '$good\n', [good, '$good x']), 0);
      });
      final bad = <String, (String, String, List<String>)>{
        'GRUB_CMDLINE_LINUX without it': (
          grub.replaceFirst('rd.luks.uuid=U1 ', ''),
          good,
          [good],
        ),
        'cmdline without it': (
          grub,
          good.replaceFirst('rd.luks.uuid=U1 ', ''),
          [good],
        ),
        'one entry without it': (
          grub,
          good,
          [good, good.replaceFirst('rd.luks.uuid=U1', '')],
        ),
        'twice': (grub, '$good rd.luks.uuid=U1', [good]),
        'another LUKS device too': (grub, '$good rd.luks.uuid=U2', [good]),
        'no entry at all': (grub, good, []),
      };
      for (final entry in bad.entries) {
        test('refuses: ${entry.key}', () async {
          final (g, c, e) = entry.value;
          expect(await run(g, c, e), isNot(0));
        });
      }
    });
  });

  group('install service', () {
    test(
      // Phase 2a / C: the gate now refuses kept_system only; a plan without
      // a separate /boot (growIntoDeleted) passes it (it said 'boot' before).
      'a layout the install cannot finish is refused before any command',
      () async {
        Future<(bool, InstallService, _Recorder)> run(Object approval) async {
          final runner = _Recorder();
          final service = InstallService(
            commandRunner: runner,
            manualV2Supported: true,
          );
          final ok = await service.runInstall(
            {
              'selectedDisk': '/dev/vda',
              'partitionMethod': 'manual',
              'fileSystem': 'btrfs',
              '_approvedManualV2Plan': jsonDecode(jsonEncode(approval)),
            },
            (_, _) {},
            (_) {},
            isMock: true,
          );
          return (ok, service, runner);
        }

        // Phase 2a / D: the resized /srv of 'multi' moved to / (was the kept
        // /srv of 'kept', which an empty proof now admits).
        final approved = approvalOf('multi');
        final request = requestFromIntent(
          jsonDecode(jsonEncode(approved.approval['intent']))
              as Map<String, dynamic>,
        );
        for (final op in request['operations'] as List) {
          if (op['mountPoint'] == '/') op['mountPoint'] = '/fresh';
        }
        for (final op in request['operations'] as List) {
          if (op['mountPoint'] == '/srv') op['mountPoint'] = '/';
        }
        final plan = ManualPlanV2.build(
          snapshot: approved.plan.snapshot.json,
          request: request,
        );
        expect(manualV2TargetProblem(plan), 'kept_system');
        final (ok, service, runner) = await run({
          'snapshot': approved.json['snapshot'],
          'approval': {...approved.approval, 'intent': plan.intentJson},
        });
        expect(ok, isFalse);
        expect(service.lastOutcome?.primaryFailure, 'UNSUPPORTED_MODE');
        expect(runner.calls, isEmpty);
        final (_, noBoot, _) = await run(oracle['growIntoDeleted']);
        expect(noBoot.lastOutcome?.primaryFailure, isNot('UNSUPPORTED_MODE'));
      },
    );
  });
}

class _Recorder extends CommandRunner {
  final calls = <String>[];
  @override
  Future<CommandResult> run(
    String command,
    List<String> args, {
    bool isMock = false,
    CommandLogCallback? onLog,
    Duration? timeout,
    String? stdinText,
  }) async {
    calls.add(command);
    return CommandResult(
      command: command,
      args: args,
      exitCode: 0,
      stdout: '',
      stderr: '',
      started: true,
    );
  }
}

class _Relabel extends CommandRunner {
  _Relabel(this.target, this.table);
  final Target target;
  final String table;
  final setfiles = <List<String>>[];
  @override
  Future<CommandResult> run(
    String command,
    List<String> args, {
    bool isMock = false,
    CommandLogCallback? onLog,
    Duration? timeout,
    String? stdinText,
  }) async {
    var stdout = '';
    if (command == 'cat') stdout = 'SELINUXTYPE=targeted\n';
    if (command == 'chroot' && args.contains('/proc/mounts')) stdout = table;
    if (command == 'chroot' && args.contains('setfiles')) setfiles.add(args);
    return CommandResult(
      command: command,
      args: args,
      exitCode: 0,
      stdout: stdout,
      stderr: '',
      started: true,
    );
  }
}
