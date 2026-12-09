import 'dart:convert';
import 'dart:io';

import 'package:ro_installer/models/approved_manual_v2_plan.dart';
import 'package:ro_installer/models/manual_v2_mount_layout.dart';
import 'package:ro_installer/services/command_runner.dart';
import 'package:ro_installer/services/fake_command_runner.dart';
import 'package:ro_installer/services/install_stages/install_stages.dart';
import 'package:ro_installer/services/install_stages/manual_v2_execution.dart';
import 'package:ro_installer/services/install_stages/manual_v2_mounting.dart';
import 'package:ro_installer/services/mount_session.dart';
import 'package:test/test.dart';

import '../support/mount_graph.dart';

/// Approvals exactly as the helper builds them (test/scripts/manual_v2_executor_oracle.py).
late final Map<String, dynamic> oracle;
ApprovedManualV2Plan approvalOf(String name) => ApprovedManualV2Plan.fromJson(
  jsonDecode(jsonEncode(oracle[name])) as Map<String, dynamic>,
);

const stage = VerifiedMountSession.espStageTarget;
const base = VerifiedMountSession.espTarget;
const owned = VerifiedMountSession.espOwnedTarget;

/// A kernel mount graph for v2 mounts (`-t fs -o options node target`), the
/// protected ESP binds, the table writer and the ESP budget; no syscall.
class V2Graph extends MountGraph {
  V2Graph(this.approved);
  final ApprovedManualV2Plan approved;

  /// The writer's `--mounts` answer: (exit status, stdout); null = healthy.
  (int, String)? writerAnswer;

  /// Mount points whose walker refuses (a symlink, a non-empty directory).
  final refusedMountPoints = <String>{};

  /// Mount targets whose kept-empty re-check finds content (Görev D review 1).
  final nonEmptyKept = <String>{};

  /// D2: what the kept ESP already holds at EFI/fedora: nothing (null), a
  /// plain directory ('dir') or a symlink ('link').
  String? existingFedora;

  /// node -> MAJ:MIN lsblk reports (default 252:N for /dev/vdaN).
  final lsblk = <String, String>{};

  /// target -> what the kernel reports after the mount (hostile shapes).
  final reportedDevice = <String, String>{};
  final reportedType = <String, String>{};
  final reportedRoot = <String, String>{};
  final reportedSource = <String, String>{};
  final reportedOptions = <String, Set<String>>{};

  int get steps => approved.steps.length;
  String majorMinor(String node) =>
      lsblk[node] ??
      (node.startsWith('/dev/mapper/ro-luks-')
          ? '253:${node.substring('/dev/mapper/ro-luks-'.length)}'
          : '252:${node.substring('/dev/vda'.length)}');

  /// Phase 2a / F: keyed cryptsetup calls failing; `lsblk -nrs` and the
  /// mapper's blkid TYPE overrides (default: a healthy chain, the plan's fs).
  final keyedFailing = <String>{};
  final chains = <String, String>{};
  final mapperTypes = <String, String>{};
  bool forgetFails = false;

  @override
  Future<CommandResult> runKeyed(
    String command,
    List<String> args, {
    CommandLogCallback? onLog,
    Duration? timeout,
  }) async {
    commandLog.add(RecordedCommand(command: 'KEYED $command', args: args));
    return _result(command, args, keyedFailing.contains(args.first) ? 1 : 0);
  }

  @override
  Future<bool> forgetKey() async {
    commandLog.add(RecordedCommand(command: 'FORGET', args: const []));
    return !forgetFails;
  }

  @override
  String text() => rows
      .map(
        (m) =>
            '${m.id} ${m.parent} ${m.device} ${m.root} ${m.target} '
            '${m.options.join(',')} - ${m.type} ${m.source} rw',
      )
      .join('\n');

  void _set(String target, Iterable<String> options) {
    final n = rows.lastIndexWhere((m) => m.target == target);
    final m = rows[n];
    rows[n] = MountRecord(
      m.id,
      m.parent,
      m.device,
      m.root,
      m.target,
      m.type,
      m.source,
      options,
    );
  }

  CommandResult _result(String command, List<String> args, [int code = 0]) =>
      CommandResult(
        command: command,
        args: args,
        started: true,
        exitCode: code,
        stdout: '',
        stderr: '',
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
    if (command == '/usr/bin/python3' && args[1] == manualV2PartitionWriter) {
      commandLog.add(RecordedCommand(command: command, args: args));
      if (args[2] == '--mount-point') {
        return _result(
          command,
          args,
          refusedMountPoints.contains(args[3]) ? 2 : 0,
        );
      }
      expect(args[2], '--mounts');
      expect(stdinText, jsonEncode(approved.json));
      final answer =
          writerAnswer ??
          (
            0,
            jsonEncode({
              'step': steps,
              'mounts': [
                for (final p in approved.plan.partitions)
                  if (p.mountPoint != null && p.mountPoint != 'swap')
                    {
                      'number': p.number,
                      'node': '/dev/vda${p.number}',
                      'majorMinor': '252:${p.number}',
                    },
              ],
            }),
          );
      return CommandResult(
        command: command,
        args: args,
        started: true,
        exitCode: answer.$1,
        stdout: '${answer.$2}\n',
        stderr: '',
      );
    }
    if (command == '/usr/bin/python3') {
      // The ESP budget of the protected mount.
      commandLog.add(RecordedCommand(command: command, args: args));
      return CommandResult(
        command: command,
        args: args,
        started: true,
        exitCode: 0,
        stdout: jsonEncode({
          'requiredBytes': 20000000,
          'availableBytes': 100000000,
          'sourceBytes': 1000000,
          'fileCount': 2,
          'clusterBytes': 4096,
          'sufficient': true,
        }),
        stderr: '',
      );
    }
    if (command == 'sh' &&
        args.length == 4 &&
        args[2] == 'ro-installer-kept-empty') {
      commandLog.add(RecordedCommand(command: command, args: args));
      expect(args[1], manualV2KeptEmptyCheckScript);
      return _result(command, args, nonEmptyKept.contains(args[3]) ? 1 : 0);
    }
    if (command == 'test' && args.last.startsWith(stage)) {
      commandLog.add(RecordedCommand(command: command, args: args));
      if (!args.last.endsWith('/fedora')) return _result(command, args);
      final there = switch (args.first) {
        '-L' => existingFedora == 'link',
        '-d' => existingFedora == 'dir',
        _ => existingFedora != null,
      };
      return _result(command, args, there ? 0 : 1);
    }
    if (command == 'lsblk' && args.first == '-nrs') {
      commandLog.add(RecordedCommand(command: command, args: args));
      final n = args.last.substring('/dev/mapper/ro-luks-'.length);
      return CommandResult(
        command: command,
        args: args,
        started: true,
        exitCode: 0,
        stdout:
            chains[args.last] ??
            '253:$n crypt\n252:$n part\n${approved.device.majorMinor} disk\n',
        stderr: '',
      );
    }
    if (command == 'blkid' && args.last.startsWith('/dev/mapper/')) {
      commandLog.add(RecordedCommand(command: command, args: args));
      final n = int.parse(args.last.substring('/dev/mapper/ro-luks-'.length));
      return CommandResult(
        command: command,
        args: args,
        started: true,
        exitCode: 0,
        stdout:
            mapperTypes[args.last] ??
            approved.plan.partitions
                .firstWhere((p) => p.number == n)
                .fileSystem,
        stderr: '',
      );
    }
    if (command == 'lsblk' && args.first == '-dnro') {
      commandLog.add(RecordedCommand(command: command, args: args));
      return CommandResult(
        command: command,
        args: args,
        started: true,
        exitCode: 0,
        stdout: majorMinor(args.last),
        stderr: '',
      );
    }
    if (command == 'mount' &&
        args.length == 6 &&
        args[0] == '-t' &&
        args[2] == '-o') {
      commandLog.add(RecordedCommand(command: command, args: args));
      if (failedMountTargets.contains(args.last)) {
        return _result(command, args, 1);
      }
      final type = args[1] == 'ntfs3' ? 'ntfs3' : args[1];
      final options = args[3].split(',');
      final subvol = options
          .where((o) => o.startsWith('subvol='))
          .map((o) => o.substring(7));
      final target = args.last, node = args[4];
      add(
        target,
        device:
            reportedDevice[target] ??
            (type == 'btrfs' ? btrfsDevice : majorMinor(node)),
        root:
            reportedRoot[target] ??
            (subvol.isEmpty ? '/' : '/${subvol.single}'),
        type: reportedType[target] ?? type,
        source: reportedSource[target] ?? node,
      );
      _set(
        target,
        reportedOptions[target] ??
            {
              options.contains('ro') ? 'ro' : 'rw',
              for (final f in const ['nosuid', 'nodev', 'noexec', 'noatime'])
                if (options.contains(f)) f,
            },
      );
      return _result(command, args);
    }
    if (command == 'mount' &&
        args.contains('remount,bind,ro,nosuid,nodev,noexec')) {
      commandLog.add(RecordedCommand(command: command, args: args));
      _set(base, {'ro', 'nosuid', 'nodev', 'noexec'});
      return _result(command, args);
    }
    if (command == 'mount' &&
        args.first == '--bind' &&
        args[1].startsWith(stage)) {
      commandLog.add(RecordedCommand(command: command, args: args));
      final esp = rows.lastWhere((m) => m.target == stage);
      add(
        args.last,
        device: esp.device,
        root: args.last == owned ? '/EFI/fedora' : '/',
        type: 'vfat',
        source: esp.source,
      );
      _set(args.last, {'rw', 'nosuid', 'nodev', 'noexec'});
      return _result(command, args);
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

Future<VerifiedMountSession> ready(V2Graph g) async {
  final s = g.session();
  await s.initialize();
  await s.validateTarget('/dev/vda');
  return s;
}

ManualV2BoundMounts boundOf(V2Graph g) {
  final layout = ManualV2MountLayout.fromPlan(g.approved.plan);
  return ManualV2BoundMounts.bind(layout, '/dev/vda', g.steps, {
    'step': g.steps,
    'mounts': [
      for (final n in layout.numbers.toList()..sort())
        {'number': n, 'node': '/dev/vda$n', 'majorMinor': '252:$n'},
    ],
  }, reusesEspFedora: g.approved.reusesEspFedora);
}

StageContext contextFor(
  V2Graph g,
  MountSession session, {
  bool supported = true,
  int? nextStep,
}) {
  final approved = g.approved;
  final ctx = StageContext(
    state: <String, dynamic>{
      'selectedDisk': approved.device.path,
      'partitionMethod': 'manual',
      'fileSystem': 'btrfs',
      '_approvedManualV2Plan': approved.json,
    },
    log: (_) {},
    onProgress: (_, _) {},
    commandRunner: g,
    runCmd:
        (
          command,
          args,
          _, {
          isMock = false,
          allowedExitCodes = const [0],
        }) async {
          final r = await g.run(command, args);
          return r.started && allowedExitCodes.contains(r.exitCode);
        },
    mountSession: session,
    approvedManualV2Plan: approved,
    manualV2Supported: supported,
  );
  ctx.manualV2NextStep = nextStep ?? approved.steps.length;
  return ctx;
}

/// Every command after the session started, in a compact form.
List<String> calls(V2Graph g) => [
  for (final c in g.commandLog)
    if (c.command == '/usr/bin/python3' && c.args[1] == manualV2PartitionWriter)
      'writer ${c.args.sublist(2, 4).join(' ')}'
    else if (c.command == '/usr/bin/python3')
      'budget'
    else if (c.command != 'lsblk' && c.command != 'test')
      '${c.command} ${c.args.join(' ')}',
];

List<String> mountTargets(V2Graph g) => [
  for (final m in g.rows)
    if (m.target == '/mnt' || m.target.startsWith('/mnt/')) m.target,
];

void main() {
  setUpAll(() async {
    final result = await Process.run('python3', [
      'test/scripts/manual_v2_executor_oracle.py',
    ]);
    expect(result.exitCode, 0, reason: result.stderr.toString());
    oracle = jsonDecode(result.stdout as String) as Map<String, dynamic>;
  });

  group('LUKS (phase 2a / F)', () {
    test('each encrypted partition is opened, proven and mounted as its '
        'mapper; the key is forgotten before the first mount', () async {
      final g = V2Graph(approvalOf('luks'));
      final s = await ready(g);
      final ctx = contextFor(g, s);
      final result = await const MountingStage().execute(ctx);
      expect(result.success, isTrue, reason: result.message);
      final disk = g.approved.device.majorMinor;
      expect(calls(g).take(9), [
        'writer --mounts ${g.steps}',
        'KEYED /usr/sbin/cryptsetup open --type luks2 --key-file=- /dev/vda6 '
            'ro-luks-6',
        'blkid -p -o value -s TYPE /dev/mapper/ro-luks-6',
        'KEYED /usr/sbin/cryptsetup open --type luks2 --key-file=- /dev/vda7 '
            'ro-luks-7',
        'blkid -p -o value -s TYPE /dev/mapper/ro-luks-7',
        'FORGET ',
        'mkdir -p /mnt',
        'mount -t btrfs -o subvolid=5 /dev/mapper/ro-luks-6 /mnt',
        'btrfs subvolume create /mnt/root',
      ]);
      expect(
        [
          for (final c in g.commandLog)
            if (c.command == 'lsblk' && c.args.first == '-nrs')
              c.args.join(' '),
        ],
        [
          '-nrs -o MAJ:MIN,TYPE /dev/mapper/ro-luks-6',
          '-nrs -o MAJ:MIN,TYPE /dev/mapper/ro-luks-7',
        ],
      );
      expect(disk, isNotEmpty);
      final mounts = calls(g).where((c) => c.startsWith('mount -t'));
      expect(
        mounts,
        contains('mount -t xfs -o rw /dev/mapper/ro-luks-7 /mnt/home'),
      );
      expect(mounts, contains('mount -t ext4 -o rw /dev/vda5 /mnt/boot'));
      expect(mounts.where((c) => c.contains('/dev/vda6')), isEmpty);
      expect(ctx.openLuksMappers, {6, 7});
      final bound = ctx.manualV2Mounts!;
      expect(bound.partitionNode(6), '/dev/vda6');
      expect(
        bound.majorMinor(
          bound.layout.mounts.firstWhere((m) => m.mountPoint == '/home'),
        ),
        '253:7',
      );
      // Stage 9: unmount everything, then close the mappers.
      expect((await s.cleanup()).success, isTrue);
      expect(await closeOpenLuksMappers(ctx), isTrue);
      expect(ctx.openLuksMappers, isEmpty);
      expect(calls(g).where((c) => c.contains('cryptsetup close')), [
        '/usr/sbin/cryptsetup close ro-luks-6',
        '/usr/sbin/cryptsetup close ro-luks-7',
      ]);
    });

    final refusals = <String, void Function(V2Graph)>{
      'open fails': (g) => g.keyedFailing.add('open'),
      'the mapper sits on another partition': (g) =>
          g.chains['/dev/mapper/ro-luks-6'] =
              '253:6 crypt\n252:9 part\n${g.approved.device.majorMinor} disk\n',
      'the mapper sits on another disk': (g) =>
          g.chains['/dev/mapper/ro-luks-7'] =
              '253:7 crypt\n252:7 part\n8:0 disk\n',
      'not a crypt device': (g) => g.chains['/dev/mapper/ro-luks-6'] =
          '253:6 lvm\n252:6 part\n${g.approved.device.majorMinor} disk\n',
      'a stacked device': (g) => g.chains['/dev/mapper/ro-luks-6'] =
          '253:6 crypt\n253:1 crypt\n252:6 part\n${g.approved.device.majorMinor} disk\n',
      'another file system inside': (g) =>
          g.mapperTypes['/dev/mapper/ro-luks-7'] = 'ext4',
      'the session keeps the key': (g) => g.forgetFails = true,
      'the mapper shares the device of a partition': (g) =>
          g.chains['/dev/mapper/ro-luks-6'] =
              '252:5 crypt\n252:6 part\n${g.approved.device.majorMinor} disk\n',
    };
    for (final entry in refusals.entries) {
      test('refused before any mount: ${entry.key}', () async {
        final g = V2Graph(approvalOf('luks'));
        entry.value(g);
        final s = await ready(g);
        final ctx = contextFor(g, s);
        final result = await const MountingStage().execute(ctx);
        expect(result.success, isFalse);
        expect(calls(g).where((c) => c.startsWith('mount ')), isEmpty);
        // Whatever it opened stays listed for the cleanup.
        expect(
          ctx.openLuksMappers,
          entry.key == 'open fails' ? isEmpty : isNotEmpty,
        );
      });
    }

    test('without encrypted rows nothing is opened or forgotten', () async {
      final g = V2Graph(approvalOf('mixed'));
      final s = await ready(g);
      expect(
        (await const MountingStage().execute(contextFor(g, s))).success,
        isTrue,
      );
      expect(
        g.commandLog.where(
          (c) => c.command.startsWith('KEYED') || c.command == 'FORGET',
        ),
        isEmpty,
      );
    });
  });

  group('mounting stage', () {
    test(
      'kept ESP, /boot, Btrfs root, separate /home: exact sequence',
      () async {
        final g = V2Graph(approvalOf('mixed'));
        final s = await ready(g);
        final ctx = contextFor(g, s);
        expect(ctx.reusesEsp, isTrue);
        final result = await const MountingStage().execute(ctx);
        expect(result.success, isTrue, reason: result.message);
        final root = 'compress=zstd:1,noatime,rw';
        expect(calls(g), [
          'writer --mounts 9',
          'mkdir -p /mnt',
          'mount -t btrfs -o subvolid=5 /dev/vda6 /mnt',
          'btrfs subvolume create /mnt/root',
          'btrfs subvolume create /mnt/var_log',
          'btrfs subvolume create /mnt/var_cache',
          'btrfs subvolume create /mnt/var_tmp',
          'umount /mnt',
          'mount -t btrfs -o $root,subvol=root /dev/vda6 /mnt',
          'chmod 0755 /mnt',
          'writer --mount-point /mnt/boot',
          'mount -t ext4 -o rw /dev/vda5 /mnt/boot',
          'chmod 0755 /mnt/boot',
          'writer --mount-point /mnt/home',
          'mount -t xfs -o nodev,nosuid,rw /dev/vda7 /mnt/home',
          'chmod 0755 /mnt/home',
          'writer --mount-point $stage',
          'writer --mount-point $base',
          'mkdir -p $stage $base',
          'mount -t vfat -o rw,nosuid,nodev,noexec,umask=0077 /dev/vda1 $stage',
          'budget',
          'mkdir -p $stage/EFI',
          'mkdir $stage/EFI/fedora',
          'mount --bind $stage $base',
          'mount -o remount,bind,ro,nosuid,nodev,noexec $base',
          'mount --bind $stage/EFI/fedora $owned',
          'umount $stage',
          'writer --mount-point /mnt/var/cache',
          'mount -t btrfs -o $root,subvol=var_cache /dev/vda6 /mnt/var/cache',
          'chmod 0755 /mnt/var/cache',
          'writer --mount-point /mnt/var/log',
          'mount -t btrfs -o $root,subvol=var_log /dev/vda6 /mnt/var/log',
          'chmod 0755 /mnt/var/log',
          'writer --mount-point /mnt/var/tmp',
          'mount -t btrfs -o $root,subvol=var_tmp /dev/vda6 /mnt/var/tmp',
          'chmod 1777 /mnt/var/tmp',
        ]);
        // Mount point modes go to the walker; the ESP's parent dirs are 0700.
        expect(
          [
            for (final c in g.commandLog)
              if (c.args.length > 3 && c.args[2] == '--mount-point')
                '${c.args[3]} ${c.args[4]}',
          ],
          [
            '/mnt/boot 0555',
            '/mnt/home 0755',
            '$stage 0700',
            '$base 0700',
            '/mnt/var/cache 0755',
            '/mnt/var/log 0755',
            '/mnt/var/tmp 1777',
          ],
        );
        expect(await s.verifyProtectedEsp(), isTrue);
        expect(ctx.manualV2Mounts?.layout.mounts.length, 7);
        expect(mountTargets(g), [
          '/mnt',
          '/mnt/boot',
          '/mnt/home',
          base,
          owned,
          '/mnt/var/cache',
          '/mnt/var/log',
          '/mnt/var/tmp',
        ]);
        // The installer's scratch tmpfs is still allowed: the plan has no /tmp.
        expect(await s.mount(['-t', 'tmpfs', 'tmpfs', '/mnt/tmp']), isTrue);
        final report = await s.cleanup();
        expect(report.success, isTrue, reason: report.reason);
        expect(mountTargets(g), isEmpty);
      },
    );

    test('D2: an existing EFI/fedora is rewritten only with the approved '
        'reuse verdict', () async {
      Future<(bool, List<String>)> run(String name, String? existing) async {
        final g = V2Graph(approvalOf(name))..existingFedora = existing;
        final s = await ready(g);
        final result = await const MountingStage().execute(contextFor(g, s));
        final done = result.success && await s.verifyProtectedEsp();
        await s.cleanup();
        return (done, calls(g));
      }

      // Without the helper's proof (every plan before D2): refused as before,
      // nothing of the ESP is bound.
      var (ok, log) = await run('mixed', 'dir');
      expect(ok, isFalse);
      expect(log, isNot(contains('mount --bind $stage $base')));
      // With it: the old folder is reused in place (no mkdir), bound as the
      // only writable part of the ESP.
      (ok, log) = await run('reusesFedora', 'dir');
      expect(ok, isTrue);
      expect(log, isNot(contains('mkdir $stage/EFI/fedora')));
      expect(log, contains('mount --bind $stage/EFI/fedora $owned'));
      // A symlink is never taken over, proof or not.
      (ok, log) = await run('reusesFedora', 'link');
      expect(ok, isFalse);
      expect(log, isNot(contains('mount --bind $stage $base')));
      // No folder at all: made as for every plan.
      (ok, log) = await run('reusesFedora', null);
      expect(ok, isTrue);
      expect(log, contains('mkdir $stage/EFI/fedora'));
    });

    test(
      'a new table: the formatted ESP is a plain allowlisted mount',
      () async {
        final g = V2Graph(approvalOf('newTable'));
        final s = await ready(g);
        final ctx = contextFor(g, s);
        expect(ctx.reusesEsp, isFalse);
        final result = await const MountingStage().execute(ctx);
        expect(result.success, isTrue, reason: result.message);
        expect(calls(g).where((c) => c.startsWith('mount -t vfat')), [
          'mount -t vfat -o rw /dev/vda1 /mnt/boot/efi',
        ]);
        expect(calls(g), isNot(contains('chmod 0755 /mnt/boot/efi')));
        expect(calls(g), contains('btrfs subvolume create /mnt/home'));
        expect((await s.cleanup()).success, isTrue);
      },
    );

    test('an XFS root is mounted whole: no top level, no subvolume', () async {
      final g = V2Graph(approvalOf('xfsRoot'));
      final s = await ready(g);
      final result = await const MountingStage().execute(contextFor(g, s));
      expect(result.success, isTrue, reason: result.message);
      expect(calls(g).take(6), [
        'writer --mounts ${g.steps}',
        'mkdir -p /mnt',
        'mount -t xfs -o rw /dev/vda6 /mnt',
        'chmod 0755 /mnt',
        'writer --mount-point /mnt/boot',
        'mount -t ext4 -o rw /dev/vda5 /mnt/boot',
      ]);
      expect(calls(g).where((c) => c.startsWith('btrfs')), isEmpty);
      expect(calls(g).where((c) => c.contains('subvol')), isEmpty);
      expect((await s.cleanup()).success, isTrue);
    });

    // Phase 2a / C: no /boot row: nothing is mounted at /mnt/boot; the
    // protected ESP's walker makes /mnt/boot inside the root (0755, the copy
    // then gives it the live /boot's mode) and the ESP below it.
    for (final name in ['btrfsNoBoot', 'ext4NoBoot', 'xfsNoBoot']) {
      test(
        '$name: /boot is a directory of the root, the ESP below it',
        () async {
          final g = V2Graph(approvalOf(name));
          final s = await ready(g);
          final result = await const MountingStage().execute(contextFor(g, s));
          expect(result.success, isTrue, reason: result.message);
          final mounts = mountTargets(g);
          expect(mounts.first, '/mnt');
          expect(mounts, isNot(contains('/mnt/boot')));
          expect(mounts, containsAll([base, owned]));
          expect(
            calls(g).where((c) => c == 'writer --mount-point /mnt/boot'),
            isEmpty,
          );
          expect(calls(g), contains('writer --mount-point $base'));
          expect(await s.verifyProtectedEsp(), isTrue);
          expect((await s.cleanup()).success, isTrue);
        },
      );
    }

    test('Phase 2a / E: exactly the edited subvolumes, their compression '
        'property, only the mounted ones mounted', () async {
      final g = V2Graph(approvalOf('subvolumes'));
      final s = await ready(g);
      final result = await const MountingStage().execute(contextFor(g, s));
      expect(result.success, isTrue, reason: result.message);
      expect(calls(g).where((c) => c.startsWith('btrfs ')).toList(), [
        'btrfs subvolume create /mnt/root',
        'btrfs subvolume create /mnt/data',
        'btrfs property set -t inode /mnt/data compression zstd',
        'btrfs subvolume create /mnt/scratch',
        'btrfs property set -t inode /mnt/scratch compression lzo',
        'btrfs subvolume create /mnt/users',
        'btrfs subvolume create /mnt/var_log',
        'btrfs property set -t inode /mnt/var_log compression none',
      ]);
      final root = 'compress=zstd:1,noatime,rw';
      expect(calls(g).where((c) => c.startsWith('mount -t btrfs')), [
        'mount -t btrfs -o subvolid=5 /dev/vda6 /mnt',
        'mount -t btrfs -o $root,subvol=root /dev/vda6 /mnt',
        'mount -t btrfs -o $root,subvol=users /dev/vda6 /mnt/home',
        // G/E review E1: the root row's options, never the subvolume's own.
        'mount -t btrfs -o $root,subvol=data /dev/vda6 /mnt/srv/data',
        'mount -t btrfs -o $root,subvol=var_log /dev/vda6 /mnt/var/log',
      ]);
      expect(mountTargets(g), isNot(contains('/mnt/scratch')));
      expect((await s.cleanup()).success, isTrue);
    });

    test('Phase 2a / D: a kept empty ext4 root and XFS /var are mounted like '
        'new ones (chmod), /boot is created inside the kept root', () async {
      final g = V2Graph(approvalOf('keptRoot'));
      final s = await ready(g);
      final result = await const MountingStage().execute(contextFor(g, s));
      expect(result.success, isTrue, reason: result.message);
      expect(calls(g).where((c) => c.startsWith('mount -t')).take(3), [
        'mount -t ext4 -o noatime,rw /dev/vda2 /mnt',
        'mount -t ext4 -o rw /dev/vda5 /mnt/boot',
        'mount -t xfs -o rw /dev/vda4 /mnt/var',
      ]);
      expect(calls(g), contains('writer --mount-point /mnt/boot'));
      expect(calls(g), contains('writer --mount-point /mnt/var'));
      expect(calls(g), contains('chmod 0755 /mnt'));
      expect(calls(g), contains('chmod 0755 /mnt/var'));
      expect(calls(g).where((c) => c.startsWith('btrfs')), isEmpty);
      // Review 1: each kept mount is re-checked right after its mount, before
      // its chmod and before any mount point is made inside it.
      final list = calls(g);
      int at(String c) => list.indexWhere((l) => l.startsWith(c));
      for (final target in ['/mnt', '/mnt/var']) {
        final check = list.indexOf(
          'sh -c $manualV2KeptEmptyCheckScript ro-installer-kept-empty $target',
        );
        expect(
          check,
          greaterThan(at('mount -t ${target == '/mnt' ? 'ext4' : 'xfs'}')),
        );
        expect(check, lessThan(list.indexOf('chmod 0755 $target')));
      }
      expect(
        list.indexOf(
          'sh -c $manualV2KeptEmptyCheckScript ro-installer-kept-empty /mnt',
        ),
        lessThan(list.indexOf('writer --mount-point /mnt/boot')),
      );
      expect(
        list.where((c) => c.contains('ro-installer-kept-empty /mnt/boot')),
        isEmpty,
        reason: 'the new /boot is not checked',
      );
      expect((await s.cleanup()).success, isTrue);
    });

    for (final target in ['/mnt', '/mnt/var']) {
      test('Phase 2a / D review 1: a kept $target that is no longer empty '
          'stops stage 4 before its chmod and any mount below it', () async {
        final g = V2Graph(approvalOf('keptRoot'))..nonEmptyKept.add(target);
        final s = await ready(g);
        final result = await const MountingStage().execute(contextFor(g, s));
        expect(result.success, isFalse);
        expect(calls(g), isNot(contains('chmod 0755 $target')));
        if (target == '/mnt') {
          expect(
            calls(g).where((c) => c.startsWith('writer --mount-point')),
            isEmpty,
          );
        }
        expect((await s.cleanup()).success, isTrue);
      });
    }

    test('Phase 2a / D review 1: a kept Btrfs root is re-checked before its '
        'subvolumes are created', () async {
      final g = V2Graph(approvalOf('keptBtrfsRoot'));
      final s = await ready(g);
      expect(
        (await const MountingStage().execute(contextFor(g, s))).success,
        isTrue,
      );
      final list = calls(g);
      final check = list.indexOf(
        'sh -c $manualV2KeptEmptyCheckScript ro-installer-kept-empty /mnt',
      );
      expect(
        check,
        greaterThan(
          list.indexOf('mount -t btrfs -o subvolid=5 /dev/vda2 /mnt'),
        ),
      );
      expect(check, lessThan(list.indexOf('btrfs subvolume create /mnt/root')));
      final full = V2Graph(approvalOf('keptBtrfsRoot'))
        ..nonEmptyKept.add('/mnt');
      final fs = await ready(full);
      expect(
        (await const MountingStage().execute(contextFor(full, fs))).success,
        isFalse,
      );
      expect(
        calls(full).where((c) => c.startsWith('btrfs subvolume')),
        isEmpty,
      );
      expect((await fs.cleanup()).success, isTrue);
    });

    test('Phase 2a / D review 1: the re-check script (real shell)', () async {
      Future<int> check(void Function(Directory d) build) async {
        final d = await Directory.systemTemp.createTemp('kept-empty');
        try {
          build(d);
          final r = await Process.run('sh', [
            '-c',
            manualV2KeptEmptyCheckScript,
            'ro-installer-kept-empty',
            d.path,
          ]);
          return r.exitCode;
        } finally {
          await d.delete(recursive: true);
        }
      }

      expect(await check((_) {}), 0);
      expect(
        await check((d) => Directory('${d.path}/lost+found').createSync()),
        0,
      );
      for (final entry in <String, void Function(Directory)>{
        'a file': (d) => File('${d.path}/etc').writeAsStringSync('x'),
        'a hidden file': (d) => File('${d.path}/.x').writeAsStringSync(''),
        'beside lost+found': (d) {
          Directory('${d.path}/lost+found').createSync();
          Directory('${d.path}/boot').createSync();
        },
        'inside lost+found': (d) =>
            File('${d.path}/lost+found/#12').createSync(recursive: true),
        'hidden inside lost+found': (d) =>
            File('${d.path}/lost+found/.x').createSync(recursive: true),
        'lost+found a file': (d) =>
            File('${d.path}/lost+found').writeAsStringSync(''),
        // A link to an empty directory elsewhere: ls would follow it.
        'lost+found a link': (d) => Link('${d.path}/lost+found').createSync(
          Directory.systemTemp.createTempSync('kept-elsewhere').path,
        ),
        'a name with a newline': (d) =>
            File('${d.path}/lost+found\nx').writeAsStringSync(''),
      }.entries) {
        expect(await check(entry.value), isNot(0), reason: entry.key);
      }
      expect(
        (await Process.run('sh', [
          '-c',
          manualV2KeptEmptyCheckScript,
          'ro-installer-kept-empty',
          '/nonexistent-ro-kept',
        ])).exitCode,
        isNot(0),
      );
    });

    test('Phase 2a / D review 1: no other plan runs the re-check', () async {
      for (final name in ['mixed', 'kept', 'ext4Root', 'separate']) {
        final g = V2Graph(approvalOf(name));
        final s = await ready(g);
        await const MountingStage().execute(contextFor(g, s));
        expect(
          calls(g).where((c) => c.contains('ro-installer-kept-empty')),
          isEmpty,
          reason: name,
        );
        await s.cleanup();
      }
    });

    test('Phase 2a / D: a kept empty Btrfs root gets the standard subvolumes '
        'in its top level, /boot inside its root subvolume', () async {
      final g = V2Graph(approvalOf('keptBtrfsRoot'));
      final s = await ready(g);
      final result = await const MountingStage().execute(contextFor(g, s));
      expect(result.success, isTrue, reason: result.message);
      expect(
        calls(g).where((c) => c.startsWith('btrfs subvolume create')).first,
        'btrfs subvolume create /mnt/root',
      );
      expect(calls(g).where((c) => c.startsWith('mount -t btrfs')).take(2), [
        'mount -t btrfs -o subvolid=5 /dev/vda2 /mnt',
        'mount -t btrfs -o rw,subvol=root /dev/vda2 /mnt',
      ]);
      expect((await s.cleanup()).success, isTrue);
    });

    test('an ext4 root beside a Btrfs /home: both plain mounts', () async {
      final g = V2Graph(approvalOf('ext4Root'));
      final s = await ready(g);
      final result = await const MountingStage().execute(contextFor(g, s));
      expect(result.success, isTrue, reason: result.message);
      expect(calls(g).where((c) => c.startsWith('mount -t')).take(3), [
        'mount -t ext4 -o noatime,rw /dev/vda6 /mnt',
        'mount -t ext4 -o rw /dev/vda5 /mnt/boot',
        'mount -t btrfs -o rw /dev/vda7 /mnt/home',
      ]);
      expect(calls(g).where((c) => c.startsWith('btrfs')), isEmpty);
      expect((await s.cleanup()).success, isTrue);
    });

    test(
      'separate /var and /tmp: subvolumes follow, no scratch tmpfs',
      () async {
        final g = V2Graph(approvalOf('separate'));
        final s = await ready(g);
        final result = await const MountingStage().execute(contextFor(g, s));
        expect(result.success, isTrue, reason: result.message);
        expect(calls(g).where((c) => c.startsWith('btrfs subvolume create')), [
          'btrfs subvolume create /mnt/root',
          'btrfs subvolume create /mnt/home',
        ]);
        expect(
          calls(g),
          contains('mount -t ext4 -o noatime,rw /dev/vda7 /mnt/var'),
        );
        expect(
          calls(g),
          contains('mount -t xfs -o nodev,nosuid,rw /dev/vda8 /mnt/tmp'),
        );
        expect(calls(g), contains('chmod 1777 /mnt/tmp'));
        // The plan's /tmp partition is the target's /tmp: the installer's tmpfs
        // never stacks on it (refused without marking the session unsafe).
        final count = g.commandLog.length;
        expect(await s.mount(['-t', 'tmpfs', 'tmpfs', '/mnt/tmp']), isFalse);
        expect(g.commandLog.length, count);
        expect((await s.cleanup()).success, isTrue);
      },
    );

    test('fails closed before any command or mount', () async {
      for (final (name, change) in <(String, void Function(V2Graph))>[
        (
          'writer refused',
          (g) => g.writerAnswer = (3, '{"step":6,"refusal":"unchanged"}'),
        ),
        ('writer lost', (g) => g.writerAnswer = (2, '')),
        (
          'other slots',
          (g) => g.writerAnswer = (
            0,
            jsonEncode({
              'step': 6,
              'mounts': [
                {'number': 1, 'node': '/dev/vda1', 'majorMinor': '252:1'},
              ],
            }),
          ),
        ),
      ]) {
        final g = V2Graph(approvalOf('separate'));
        change(g);
        final s = await ready(g);
        final result = await const MountingStage().execute(contextFor(g, s));
        expect(result.success, isFalse, reason: name);
        expect(calls(g), ['writer --mounts 6'], reason: name);
        expect(mountTargets(g), isEmpty, reason: name);
      }
      // Unsupported (the gate), or stage 3 did not finish: nothing at all.
      for (final (supported, next) in [(false, null), (true, 5)]) {
        final g = V2Graph(approvalOf('separate'));
        final s = await ready(g);
        final result = await const MountingStage().execute(
          contextFor(g, s, supported: supported, nextStep: next),
        );
        expect(result.success, isFalse);
        if (!supported) expect(result.code, 'UNSUPPORTED_MODE');
        expect(g.commandLog, isEmpty);
      }
    });

    test(
      'the first failure stops: a refused mount point is never mounted',
      () async {
        for (final target in ['/mnt/boot', '/mnt/var', '/mnt/tmp']) {
          final g = V2Graph(approvalOf('separate'))
            ..refusedMountPoints.add(target);
          final s = await ready(g);
          final result = await const MountingStage().execute(contextFor(g, s));
          expect(result.success, isFalse, reason: target);
          expect(calls(g).last, startsWith('writer --mount-point $target'));
          expect(mountTargets(g), isNot(contains(target)));
          expect((await s.cleanup()).success, isTrue);
        }
        final g = V2Graph(approvalOf('separate'))
          ..failedMountTargets.add('/mnt/var');
        final s = await ready(g);
        expect(
          (await const MountingStage().execute(contextFor(g, s))).success,
          isFalse,
        );
        expect(calls(g).last, startsWith('mount -t ext4'));
        expect((await s.cleanup()).success, isTrue);
      },
    );

    // Task 7: an ext4 or XFS root is no longer refused; a mount below a
    // read-only mount still is (final fixes G3: below a kept NTFS is now a
    // plan error, so the oracle mounts a new ext4 read-only instead).
    test('an unmountable layout is refused before the first write', () async {
      final approved = approvalOf('belowReadOnly');
      final g = V2Graph(approved);
      final ctx = contextFor(g, await ready(g), nextStep: 0);
      final result = await partitionApprovedManualV2(ctx);
      expect(result.success, isFalse);
      expect(result.code, 'UNSUPPORTED_MODE');
      expect(g.commandLog, isEmpty);
    });
  });

  group('session allowlist', () {
    Future<(V2Graph, VerifiedMountSession, ManualV2BoundMounts)> bound(
      String name,
    ) async {
      final g = V2Graph(approvalOf(name));
      final s = await ready(g);
      final b = boundOf(g);
      s.bindManualV2Layout(b);
      return (g, s, b);
    }

    Future<void> rooted(VerifiedMountSession s, ManualV2BoundMounts b) async {
      expect(await s.mount(b.argv(b.layout.mounts.first)), isTrue);
    }

    test(
      'binding: once, verified target, excludes every other layout',
      () async {
        final g = V2Graph(approvalOf('separate'));
        final s = g.session();
        expect(() => s.bindManualV2Layout(boundOf(g)), throwsStateError);
        await s.initialize();
        expect(() => s.bindManualV2Layout(boundOf(g)), throwsStateError);
        await s.validateTarget('/dev/vda');
        s.bindManualV2Layout(boundOf(g));
        expect(() => s.bindManualV2Layout(boundOf(g)), throwsStateError);
        expect(s.useFullDiskLayout, throwsStateError);
        final other = await ready(V2Graph(approvalOf('separate')));
        other.useFullDiskLayout();
        expect(() => other.bindManualV2Layout(boundOf(g)), throwsStateError);
        final wrongDisk = V2Graph(approvalOf('separate'));
        final w = wrongDisk.session();
        await w.initialize();
        await w.validateTarget('/dev/vdb');
        expect(() => w.bindManualV2Layout(boundOf(g)), throwsStateError);
      },
    );

    test('only the exact argv of the next mount in depth order', () async {
      final (g, s, b) = await bound('separate');
      final mounts = {for (final m in b.layout.mounts) m.mountPoint: m};
      final count = g.commandLog.where((c) => c.command == 'mount').length;
      final refused = <List<String>>[
        // Deeper or later before the root.
        b.argv(mounts['/var']!),
        b.argv(mounts['/home']!),
        // v1 shapes and edits of the allowlisted argv.
        ['-o', 'compress=zstd:1,subvol=root', '/dev/vda6', '/mnt'],
        ['/dev/vda5', '/mnt/boot'],
        ['-t', 'btrfs', '-o', 'noatime,rw,subvol=root', '/dev/vda6', '/mnt'],
        ['-t', 'btrfs', '-o', 'rw,subvol=root', '/dev/vda7', '/mnt'],
        ['-t', 'ext4', '-o', 'rw,subvol=root', '/dev/vda6', '/mnt'],
        ['-t', 'btrfs', '-o', 'rw,subvol=root', '/dev/vda6', '/mnt/'],
        ['-t', 'btrfs', '-o', 'rw,subvol=home', '/dev/vda6', '/mnt'],
        ['-t', 'btrfs', '-o', 'rw,subvol=root', '/dev/vda6', '/mnt', 'x'],
        ['-t', 'btrfs', '-o', 'subvolid=5', '/dev/vda7', '/mnt'],
      ];
      expect(b.argv(b.layout.mounts.first), [
        '-t',
        'btrfs',
        '-o',
        'rw,subvol=root',
        '/dev/vda6',
        '/mnt',
      ]);
      for (final args in refused) {
        expect(await s.mount(args), isFalse, reason: '$args');
      }
      expect(g.commandLog.where((c) => c.command == 'mount'), hasLength(count));
      await rooted(s, b);
      // The top level only while nothing is mounted.
      expect(await s.mount(b.topLevelArgv), isFalse);
      // /var (depth 1, after /boot and /home) cannot jump the queue.
      expect(await s.mount(b.argv(mounts['/var']!)), isFalse);
      for (final m in b.layout.mounts.skip(1)) {
        if (m.protectedEsp) {
          // Its turn, yet a kept ESP is never mounted whole and writable.
          final before = g.commandLog.length;
          expect(await s.mount(b.argv(m)), isFalse);
          expect(g.commandLog.length, before);
          expect(await s.mountProtectedEsp(), isTrue, reason: m.mountPoint);
        } else {
          expect(await s.mount(b.argv(m)), isTrue, reason: m.mountPoint);
        }
      }
      // Nothing twice.
      expect(await s.mount(b.argv(mounts['/home']!)), isFalse);
    });

    test('a non-Btrfs root has no top level to mount', () async {
      final (g, s, b) = await bound('xfsRoot');
      final count = g.commandLog.where((c) => c.command == 'mount').length;
      expect(await s.mount(b.topLevelArgv), isFalse);
      expect(g.commandLog.where((c) => c.command == 'mount'), hasLength(count));
      await rooted(s, b);
      expect((await s.cleanup()).success, isTrue);
    });

    test('the protected ESP waits for every mount before it', () async {
      final (g, s, b) = await bound('mixed');
      await rooted(s, b);
      final count = g.commandLog.length;
      expect(await s.mountProtectedEsp(), isFalse);
      expect(g.commandLog.length, count);
      // A kept ESP is never mounted whole and writable.
      final esp = b.layout.mounts.firstWhere((m) => m.protectedEsp);
      expect(await s.mount(b.argv(esp)), isFalse);
      expect(await s.mount(['/dev/vda1', base]), isFalse);
    });

    test('the device is checked before and after the mount', () async {
      // lsblk disagrees with the writer: refused, nothing mounted.
      var (g, s, b) = await bound('separate');
      g.lsblk['/dev/vda6'] = '252:66';
      final before = g.commandLog.where((c) => c.command == 'mount').length;
      expect(await s.mount(b.argv(b.layout.mounts.first)), isFalse);
      expect(
        g.commandLog.where((c) => c.command == 'mount'),
        hasLength(before),
      );
      expect(mountTargets(g), isEmpty);
      // The kernel reports something else after the mount: unsafe.
      for (final (name, change) in <(String, void Function(V2Graph))>[
        ('btrfs source', (g) => g.reportedSource['/mnt'] = '/dev/vda7'),
        ('btrfs block device', (g) => g.reportedDevice['/mnt'] = '252:6'),
        ('subvolume', (g) => g.reportedRoot['/mnt'] = '/home'),
        ('type', (g) => g.reportedType['/mnt'] = 'ext4'),
        ('read-only', (g) => g.reportedOptions['/mnt'] = {'ro'}),
      ]) {
        (g, s, b) = await bound('separate');
        change(g);
        expect(
          await s.mount(b.argv(b.layout.mounts.first)),
          isFalse,
          reason: name,
        );
        expect((await s.cleanup()).success, isFalse, reason: name);
      }
      for (final (name, change) in <(String, void Function(V2Graph))>[
        ('ext4 device', (g) => g.reportedDevice['/mnt/var'] = '252:9'),
        ('ext4 root', (g) => g.reportedRoot['/mnt/var'] = '/x'),
        ('ext4 type', (g) => g.reportedType['/mnt/var'] = 'xfs'),
        (
          'missing nosuid',
          (g) => g.reportedOptions['/mnt/tmp'] = {'rw', 'nodev'},
        ),
      ]) {
        (g, s, b) = await bound('separate');
        change(g);
        var ok = true;
        for (final m in b.layout.mounts) {
          ok = m.protectedEsp
              ? await s.mountProtectedEsp()
              : await s.mount(b.argv(m));
          if (!ok) break;
        }
        expect(ok, isFalse, reason: name);
      }
    });
  });
}
