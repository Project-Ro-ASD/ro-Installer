import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:ro_installer/services/command_runner.dart';
import 'package:ro_installer/services/copy_progress.dart';
import 'package:ro_installer/services/fake_command_runner.dart';
import 'package:ro_installer/services/install_service.dart';
import 'package:ro_installer/services/install_stages/file_copy_stage.dart';
import 'package:ro_installer/services/install_stages/stage_context.dart';

const scanArgs = ['--json', '--list', '--output', 'TARGET,FSTYPE'];
const requiredFiles = [
  '/usr/lib/os-release',
  '/usr/lib/systemd/systemd',
  '/boot/efi/EFI/fedora/shimx64.efi',
  '/boot/efi/EFI/fedora/grubx64.efi',
];

String mounts(List<List<String>> rows) => jsonEncode({
  'filesystems': [
    for (final row in rows) {'target': row[0], 'fstype': row[1]},
  ],
});

FakeCommandRunner healthyRunner({List<List<String>> extra = const []}) {
  final fake = FakeCommandRunner();
  fake.addResponse(
    'findmnt',
    scanArgs,
    stdout: mounts([
      ['/', 'overlay'],
      ['/run', 'tmpfs'],
      ...extra,
    ]),
  );
  return fake;
}

StageContext context(
  CommandRunner runner, {
  List<String>? logs,
  void Function(CopyProgress)? onCopyProgress,
}) => StageContext(
  state: {},
  log: (message) => logs?.add(message),
  onProgress: (_, _) {},
  commandRunner: runner,
  onCopyProgress: onCopyProgress,
  runCmd: InstallService(commandRunner: runner).runCmd,
);

class ThrowingRunner extends FakeCommandRunner {
  ThrowingRunner(this.commandToThrow, {this.secondaryOnly = false});
  final String commandToThrow;
  final bool secondaryOnly;
  @override
  Future<CommandResult> run(
    String command,
    List<String> args, {
    bool isMock = false,
    CommandLogCallback? onLog,
    Duration? timeout,
    String? stdinText,
  }) {
    if (command == commandToThrow &&
        (!secondaryOnly || args.contains('/boot/efi/'))) {
      throw const FileSystemException('fixture-secret-do-not-export');
    }
    if (command == 'findmnt') {
      addResponse(
        'findmnt',
        scanArgs,
        stdout: mounts([
          ['/', 'overlay'],
        ]),
      );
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

/// Emits a smaller byte count on the second rsync run, after the parser's one
/// second sampling interval has passed, as a real retry would.
class _SlowSecondRun extends CommandRunner {
  _SlowSecondRun(this.inner, this.retryLine);
  final FakeCommandRunner inner;
  final String retryLine;
  var _runs = 0;
  @override
  Future<CommandResult> run(
    String command,
    List<String> args, {
    bool isMock = false,
    CommandLogCallback? onLog,
    Duration? timeout,
    String? stdinText,
  }) async {
    if (command == 'rsync' && ++_runs == 2) {
      await Future<void>.delayed(const Duration(milliseconds: 1100));
      inner.addResponseForCommand('rsync', stdout: retryLine);
    }
    return inner.run(command, args, isMock: isMock, onLog: onLog);
  }
}

void main() {
  test(
    'measurement callback failure cannot turn rsync23 into success or prevent success',
    () async {
      for (final code in [0, 23]) {
        final runner = healthyRunner()
          ..addResponseForCommand(
            'rsync',
            stdout: '  4096 20% 1.00MB/s 0:00:12 (xfr#1, to-chk=3/10)\r',
            exitCode: code,
          );
        var calls = 0;
        final result = await const FileCopyStage().execute(
          context(
            runner,
            onCopyProgress: (value) {
              calls++;
              throw StateError('telemetry');
            },
          ),
        );
        expect(result.success, code == 0);
        expect(calls, 1);
      }
    },
  );
  const stage = FileCopyStage();
  test(
    'exit 0 preserves existing main flags, exclusions and EFI copy',
    () async {
      final fake = healthyRunner();
      final result = await stage.execute(context(fake));
      expect(result.success, isTrue);
      final copies = fake.commandLog
          .where((c) => c.command == 'rsync')
          .toList();
      expect(copies, hasLength(2));
      final args = copies.first.args;
      for (final flag in [
        '-aAX',
        '--numeric-ids',
        '--info=progress2,stats2',
        '--no-human-readable',
        '--exclude=/etc/kernel/cmdline',
        '--exclude=/etc/machine-id',
        '--exclude=/var/lib/dbus/machine-id',
        '--exclude=/etc/hostname',
        '--exclude=/var/cache/dnf/*',
        '--exclude=/var/tmp/*',
        '--exclude=/home/*/.cache/*',
        '--exclude=/home/liveuser',
        '--exclude=/boot/loader/entries/*',
        '--exclude=/boot/grub2/grubenv',
        '--exclude=/boot/vmlinuz-0-rescue-*',
        '--exclude=/boot/initramfs-0-rescue-*',
        '--exclude=/boot/efi',
        '--exclude=/boot/efi/*',
        '--exclude=/mnt/*',
      ]) {
        expect(args, contains(flag));
      }
      expect(args, isNot(contains('--one-file-system')));
      expect(copies.last.args, [
        '-aA',
        '--numeric-ids',
        '--no-xattrs',
        '--info=progress2,stats2',
        '--no-human-readable',
        '/boot/efi/',
        '/mnt/boot/efi/',
      ]);
    },
  );

  test('XFS kopya: the v1 main copy argv is byte-identical (no xattr '
      'filter) and nothing is chcon\'d', () async {
    final fake = healthyRunner();
    final result = await stage.execute(context(fake));
    expect(result.success, isTrue);
    expect(fake.commandLog.where((c) => c.command == 'rsync').first.args, [
      '-aAX',
      '--numeric-ids',
      '--info=progress2,stats2',
      '--no-human-readable',
      '--exclude=/dev/*',
      '--exclude=/proc/*',
      '--exclude=/sys/*',
      '--exclude=/tmp/*',
      '--exclude=/run/*',
      '--exclude=/mnt/*',
      '--exclude=/media/*',
      '--exclude=/lost+found',
      '--exclude=/.cache/*',
      '--exclude=/etc/machine-id',
      '--exclude=/var/lib/dbus/machine-id',
      '--exclude=/etc/hostname',
      '--exclude=/etc/kernel/cmdline',
      '--exclude=/home/*/.cache/*',
      '--exclude=/home/liveuser',
      '--exclude=/root/.cache/*',
      '--exclude=/var/cache/dnf/*',
      '--exclude=/var/cache/PackageKit/*',
      '--exclude=/var/tmp/*',
      '--exclude=/var/log/audit/*',
      '--exclude=/boot/loader/entries/*',
      '--exclude=/boot/grub2/grubenv',
      '--exclude=/boot/vmlinuz-0-rescue-*',
      '--exclude=/boot/initramfs-0-rescue-*',
      '--exclude=/boot/efi/*',
      '--exclude=/boot/efi',
      '--exclude=/run/*',
      '--exclude=/run',
      '/',
      '/mnt/',
    ]);
    expect(fake.commandLog.where((c) => c.command == 'chcon'), isEmpty);
    for (final dryRun in [false, true]) {
      expect(
        FileCopyStage.mainCopyArguments(const ['--x'], dryRun: dryRun),
        isNot(contains(startsWith('--filter'))),
      );
    }
    expect(FileCopyStage.bootInventoryArguments, isNot(contains('--filter')));
  });

  for (final code in [23, 1, 11, 12, 30]) {
    test('main rsync exit $code fails before secondary writes', () async {
      final fake = healthyRunner()
        ..addResponseForCommand(
          'rsync',
          exitCode: code,
          stderr: 'fixture-secret-do-not-export',
        );
      final logs = <String>[];
      final result = await stage.execute(context(fake, logs: logs));
      expect(result.success, isFalse);
      expect(fake.commandLog.where((c) => c.command == 'rsync'), hasLength(1));
      expect(fake.wasCommandCalled('mkdir'), isFalse);
      expect(
        '${result.message}\n${logs.join('\n')}',
        isNot(contains('fixture-secret')),
      );
    });
  }
  List<RecordedCommand> rsyncs(FakeCommandRunner fake) =>
      fake.commandLog.where((c) => c.command == 'rsync').toList();
  FakeCommandRunner vanishing(int times, {int? then}) {
    final fake = healthyRunner();
    for (var i = 0; i < times; i++) {
      fake.addResponseForCommand('rsync', exitCode: 24, stderr: 'vanished');
    }
    if (then != null) fake.addResponseForCommand('rsync', exitCode: then);
    return fake;
  }

  // VM u3 (XFS root): exit 23 and only the stats tail left the guest.
  group('rsync error lines reach the failure reason, redacted', () {
    const xattr =
        'rsync: [receiver] rsync_xal_set: lsetxattr(""/mnt/usr/lib/secret-name/a"","security.selinux") failed: Operation not supported (95)';
    const acl =
        'rsync: [generator] set_acl: sys_acl_set_file(home/alice/secret-name, ACL_TYPE_ACCESS): Operation not supported (95)';
    const summary =
        'rsync error: some files/attrs were not transferred (see previous errors) (code 23) at main.c(1394) [sender=3.5.0]';
    test('first distinct lines, in order, before the stage summary', () async {
      final fake = healthyRunner()
        ..addResponseForCommand(
          'rsync',
          exitCode: 23,
          stdout: 'Number of files: 3 (reg: 2)\nsent 1 bytes',
          stderr: [xattr, xattr, acl, summary].join('\n'),
        );
      final logs = <String>[];
      final result = await stage.execute(context(fake, logs: logs));
      expect(result.success, isFalse);
      final errors = logs.where((l) => l.startsWith('HATA:')).toList();
      expect(errors, [
        'HATA: rsync: [receiver] rsync_xal_set: lsetxattr(/mnt/usr/lib/…, security.selinux) failed: Operation not supported (95) (×2)',
        'HATA: rsync: [generator] set_acl: sys_acl_set_file(home/…, ACL_TYPE_ACCESS): Operation not supported (95)',
        'HATA: rsync error: some files/attrs were not transferred (see previous errors) (code 23)',
        'HATA: copy.main başarısız; son durum: rsync çıkış kodu 23',
      ]);
      expect(logs.join('\n'), isNot(contains('secret')));
      expect(logs.join('\n'), isNot(contains('alice')));
      expect(logs.join('\n'), isNot(contains('Number of files')));
    });
    test(
      'beyond ${FileCopyStage.rsyncErrorLines} distinct lines: a count',
      () async {
        final fake = healthyRunner()
          ..addResponseForCommand(
            'rsync',
            exitCode: 23,
            stderr: [
              for (var i = 0; i < 12; i++)
                'rsync: [receiver] rsync_xal_set: lsetxattr("/mnt/usr/d$i/x","user.a") failed: Operation not permitted (1)',
            ].join('\n'),
          );
        final logs = <String>[];
        await stage.execute(context(fake, logs: logs));
        final errors = logs.where((l) => l.startsWith('HATA:')).toList();
        expect(errors, hasLength(FileCopyStage.rsyncErrorLines + 2));
        expect(errors.first, contains('/mnt/usr/d0/…'));
        expect(
          errors[FileCopyStage.rsyncErrorLines - 1],
          contains('/mnt/usr/d6/…'),
        );
        expect(
          errors[FileCopyStage.rsyncErrorLines],
          'HATA: rsync: 5 hata satırı daha gösterilmedi',
        );
        // With the stage message the reason is exactly full.
        expect(errors.length + 1, InstallService.failureReasonLines);
      },
    );
    test('an exit 24 attempt that was retried reports nothing', () async {
      final fake = healthyRunner()
        ..addResponseForCommand(
          'rsync',
          exitCode: 24,
          stderr:
              'rsync: [sender] link_stat "/var/tmp/x" failed: No such file or directory (2)',
        )
        ..addResponseForCommand('rsync', exitCode: 23, stderr: acl);
      final logs = <String>[];
      expect((await stage.execute(context(fake, logs: logs))).success, isFalse);
      final errors = logs.where((l) => l.startsWith('HATA:')).toList();
      expect(errors, hasLength(2));
      expect(errors.first, contains('set_acl'));
      expect(logs.join('\n'), isNot(contains('link_stat')));
    });
    test('a successful copy logs no rsync line', () async {
      final fake = healthyRunner()
        ..addResponseForCommand('rsync', exitCode: 0, stderr: xattr);
      final logs = <String>[];
      expect((await stage.execute(context(fake, logs: logs))).success, isTrue);
      expect(logs.where((l) => l.startsWith('HATA:')), isEmpty);
    });
    test('the EFI copy reports its own lines too', () async {
      final fake = healthyRunner()
        ..addResponse(
          'rsync',
          [
            '-aA',
            '--numeric-ids',
            '--no-xattrs',
            '--info=progress2,stats2',
            '--no-human-readable',
            '/boot/efi/',
            '/mnt/boot/efi/',
          ],
          exitCode: 23,
          stderr:
              'rsync: [receiver] mkstemp "/mnt/boot/efi/EFI/fedora/.x.abc" failed: No space left on device (28)',
        );
      final logs = <String>[];
      expect((await stage.execute(context(fake, logs: logs))).success, isFalse);
      expect(
        logs.where((l) => l.startsWith('HATA:')).first,
        'HATA: rsync: [receiver] mkstemp /mnt/boot/efi/… failed: No space left on device (28)',
      );
    });
  });

  for (final times in [1, 2]) {
    test('main rsync exit 24 x$times is re-run until exit 0', () async {
      final fake = vanishing(times);
      expect((await stage.execute(context(fake))).success, isTrue);
      final runs = rsyncs(fake);
      expect(runs, hasLength(times + 2)); // main attempts + EFI copy
      for (final run in runs.take(times + 1)) {
        expect(run.args, runs.first.args);
        expect(run.args.last, '/mnt/');
      }
      expect(runs.last.args.last, '/mnt/boot/efi/');
      for (final path in requiredFiles) {
        expect(fake.wasCalledWith('test', ['-s', '/mnt$path']), isTrue);
      }
    });
  }
  test('main rsync exit 24 after two retries fails', () async {
    final fake = vanishing(3);
    final logs = <String>[];
    final result = await stage.execute(context(fake, logs: logs));
    expect(result.success, isFalse);
    expect(result.message, contains('Ana dosya aktarımı'));
    expect(rsyncs(fake), hasLength(3));
    expect(fake.wasCommandCalled('mkdir'), isFalse);
    expect(logs.join('\n'), isNot(contains('vanished')));
  });
  for (final code in [23, 1, 12]) {
    test('exit $code on a retry after 24 fails without another run', () async {
      final fake = vanishing(1, then: code);
      expect((await stage.execute(context(fake))).success, isFalse);
      expect(rsyncs(fake), hasLength(2));
    });
  }
  test('a retry that cannot start fails even with synthetic exit 24', () async {
    final fake = vanishing(1)
      ..addResponseForCommand('rsync', exitCode: 24, started: false);
    expect((await stage.execute(context(fake))).success, isFalse);
    expect(rsyncs(fake), hasLength(2));
  });
  test(
    'the rsync exit code of every attempt is logged, nothing else',
    () async {
      final fake = healthyRunner();
      for (final code in [24, 23]) {
        fake.addResponseForCommand(
          'rsync',
          exitCode: code,
          stdout: 'home/secret-name-$code',
          stderr: 'rsync: fixture-secret-$code',
        );
      }
      final logs = <String>[];
      final result = await stage.execute(context(fake, logs: logs));
      expect(result.success, isFalse);
      final lines = logs.where((l) => l.contains('rsync çıkış kodu')).toList();
      expect(lines, hasLength(3));
      expect(lines[0], contains('copy.main (deneme 1): rsync çıkış kodu 24'));
      expect(lines[1], contains('copy.main (deneme 2): rsync çıkış kodu 23'));
      expect(lines[2], contains('copy.main başarısız'));
      expect(lines[2], contains('rsync çıkış kodu 23'));
      expect(
        '${result.message}\n${logs.join('\n')}',
        isNot(contains('secret')),
      );
    },
  );
  test('an rsync that cannot start is logged as such', () async {
    final fake = healthyRunner()
      ..addResponseForCommand('rsync', exitCode: 24, started: false);
    final logs = <String>[];
    final result = await stage.execute(context(fake, logs: logs));
    expect(result.success, isFalse);
    expect(
      logs.join('\n'),
      contains('copy.main (deneme 1): rsync başlatılamadı'),
    );
  });
  test('the EFI rsync exit code is logged too', () async {
    final logs = <String>[];
    expect(
      (await stage.execute(context(healthyRunner(), logs: logs))).success,
      isTrue,
    );
    expect(
      logs.join('\n'),
      contains('copy.efi (deneme 1): rsync çıkış kodu 0'),
    );
  });
  test('progress never goes backwards across an exit 24 retry', () async {
    String line(int bytes) =>
        '  $bytes 20% 1.00MB/s 0:00:12 (xfr#1, to-chk=3/10)\r';
    final fake = healthyRunner()
      ..addResponseForCommand('rsync', exitCode: 24, stdout: line(9000000));
    final runner = _SlowSecondRun(fake, line(4096));
    final samples = <CopyProgress>[];
    final result = await stage.execute(
      context(runner, onCopyProgress: samples.add),
    );
    expect(result.success, isTrue);
    expect(rsyncs(fake).length, 3);
    final main = samples.where((s) => s.phase == 'main').toList();
    expect(main.map((s) => s.bytesProcessed), [9000000]);
  });
  test('EFI rsync exit 24 is still a failure', () async {
    final fake = healthyRunner()
      ..addResponse('rsync', [
        '-aA',
        '--numeric-ids',
        '--no-xattrs',
        '--info=progress2,stats2',
        '--no-human-readable',
        '/boot/efi/',
        '/mnt/boot/efi/',
      ], exitCode: 24);
    final result = await stage.execute(context(fake));
    expect(result.success, isFalse);
    expect(result.message, contains('EFI dosya aktarımı'));
  });
  test(
    'main rsync not started is failure even with synthetic exit 0',
    () async {
      final fake = healthyRunner()
        ..addResponseForCommand('rsync', started: false);
      expect((await stage.execute(context(fake))).success, isFalse);
    },
  );
  for (final error in [
    'Permission denied',
    'failed to set permissions',
    'ACL not supported',
    'setxattr failed',
    'No space left on device',
  ]) {
    test('main rsync rejects partial metadata/data transfer: $error', () async {
      final fake = healthyRunner()
        ..addResponseForCommand('rsync', exitCode: 23, stderr: error);
      expect((await stage.execute(context(fake))).success, isFalse);
      expect(fake.wasCommandCalled('mkdir'), isFalse);
    });
  }
  for (final command in ['findmnt', 'rsync', 'mkdir']) {
    test('$command launch exception is a safe stage failure', () async {
      final logs = <String>[];
      final result = await stage.execute(
        context(ThrowingRunner(command), logs: logs),
      );
      expect(result.success, isFalse);
      expect(
        '${result.message}\n${logs.join('\n')}',
        isNot(contains('fixture-secret')),
      );
    });
  }
  test(
    'EFI rsync launch exception identifies only fixed EFI operation',
    () async {
      final result = await stage.execute(
        context(ThrowingRunner('rsync', secondaryOnly: true)),
      );
      expect(result.success, isFalse);
      expect(result.message, contains('EFI dosya aktarımı'));
      expect(result.message, isNot(contains('fixture-secret')));
    },
  );
  for (final started in [true, false]) {
    test('EFI mkdir failure started=$started stops before EFI rsync', () async {
      final fake = healthyRunner()
        ..addResponse(
          'mkdir',
          ['-p', '/mnt/boot/efi'],
          exitCode: 1,
          started: started,
        );
      final result = await stage.execute(context(fake));
      expect(result.success, isFalse);
      expect(result.message, contains('EFI hedef dizini'));
      expect(fake.commandLog.where((c) => c.command == 'rsync'), hasLength(1));
    });
  }
  for (final failure in [(23, true), (11, true), (0, false)]) {
    test(
      'EFI rsync rejects exit/started $failure including full target',
      () async {
        final fake = healthyRunner()
          ..addResponseForCommand('rsync')
          ..addResponseForCommand(
            'rsync',
            exitCode: failure.$1,
            started: failure.$2,
          );
        final result = await stage.execute(context(fake));
        expect(result.success, isFalse);
        expect(result.message, contains('EFI dosya aktarımı'));
      },
    );
  }
  for (final path in requiredFiles) {
    test('missing required source $path fails before main copy', () async {
      final fake = healthyRunner()
        ..addResponse('test', ['-s', path], exitCode: 1);
      final result = await stage.execute(context(fake));
      expect(result.success, isFalse);
      expect(result.message, contains(path));
      expect(fake.wasCommandCalled('rsync'), isFalse);
    });
    test('missing required destination $path cannot report success', () async {
      final fake = healthyRunner()
        ..addResponse('test', ['-s', '/mnt$path'], exitCode: 1);
      final result = await stage.execute(context(fake));
      expect(result.success, isFalse);
      expect(result.message, contains(path));
    });
  }
  for (final failure in [(1, true), (0, false)]) {
    test('findmnt failure $failure stops before any write', () async {
      final fake = FakeCommandRunner()
        ..addResponse(
          'findmnt',
          scanArgs,
          exitCode: failure.$1,
          started: failure.$2,
        );
      expect((await stage.execute(context(fake))).success, isFalse);
      expect(fake.commandNames, ['findmnt']);
    });
  }
  for (final invalid in [
    '',
    'garbage fixture-secret',
    '{}',
    '{"filesystems":[]}',
    '{"filesystems":{}}',
    mounts([
      ['/run', 'tmpfs'],
    ]),
    mounts([
      ['/', 'mystery'],
    ]),
    mounts([
      ['/', 'overlay'],
      ['/', 'overlay'],
    ]),
    mounts([
      ['/', 'overlay'],
      ['/data/../usr', 'ext4'],
    ]),
    mounts([
      ['/', 'overlay'],
      ['/data//other', 'ext4'],
    ]),
    mounts([
      ['/', 'overlay'],
      ['/data\nsecret', 'ext4'],
    ]),
    '{"filesystems":[{"target":"/","fstype":"overlay","children":[]}]}',
  ]) {
    test(
      'invalid/ambiguous mount report fails closed ${invalid.hashCode}',
      () async {
        final fake = FakeCommandRunner()
          ..addResponse('findmnt', scanArgs, stdout: invalid);
        final result = await stage.execute(context(fake));
        expect(result.success, isFalse);
        expect(fake.commandNames, ['findmnt']);
        expect(result.message, isNot(contains('fixture-secret')));
      },
    );
  }
  for (final point in [
    '/boot',
    '/boot/efi',
    '/usr',
    '/etc',
    '/var/lib/prepared',
    '/home',
    '/opt',
  ]) {
    test(
      'unproven system mount $point is not copied or silently omitted',
      () async {
        final fake = healthyRunner(
          extra: [
            [point, 'ext4'],
          ],
        );
        expect((await stage.execute(context(fake))).success, isFalse);
        expect(fake.wasCommandCalled('rsync'), isFalse);
      },
    );
  }
  test(
    'foreign FAT NTFS ext4 and virtual mounts are exclusions, never extra sources',
    () async {
      final fake = healthyRunner(
        extra: [
          ['/data/fat', 'vfat'],
          ['/data/windows', 'ntfs3'],
          ['/srv/foreign', 'ext4'],
          ['/virtual', 'rpc_pipefs'],
          ['/mnt', 'btrfs'],
          ['/mnt/boot/efi', 'vfat'],
          ['/mnt-extra', 'ext4'],
          ['/backup [a]*? space', 'exfat'],
        ],
      );
      expect((await stage.execute(context(fake))).success, isTrue);
      final copies = fake.commandLog
          .where((c) => c.command == 'rsync')
          .toList();
      expect(copies, hasLength(2));
      for (final path in [
        '/data/fat',
        '/data/windows',
        '/srv/foreign',
        '/virtual',
        '/mnt-extra',
      ]) {
        expect(copies.first.args, contains('--exclude=$path'));
      }
      expect(copies.first.args, contains(r'--exclude=/backup \[a\]\*\? space'));
    },
  );
  test(
    'recorded Fedora KIWI overlay/erofs topology remains supported',
    () async {
      final fixture =
          jsonDecode(
                File(
                  'test/fixtures/helper_fedora44_kiwi_live.json',
                ).readAsStringSync(),
              )
              as Map;
      final rows = [
        for (final line in fixture['mountinfo'] as List)
          (line as String).split(' '),
      ];
      final fake = FakeCommandRunner()
        ..addResponse(
          'findmnt',
          scanArgs,
          stdout: mounts([
            for (final row in rows) [row[4], row[row.indexOf('-') + 1]],
            ['/mnt', 'btrfs'],
            ['/mnt/home', 'btrfs'],
            ['/mnt/boot/efi', 'vfat'],
          ]),
        );
      expect((await stage.execute(context(fake))).success, isTrue);
      expect(
        fake.commandLog.firstWhere((c) => c.command == 'rsync').args,
        contains('--exclude=/run/rootfsbase'),
      );
    },
  );
  for (final phase in ['main', 'mkdir', 'efi']) {
    test(
      'orchestrator never enters stages 6-9 after $phase copy failure',
      () async {
        // Every command, including earlier disk stages, is fake. No host disk IO.
        final fake = FakeCommandRunner();
        if (phase == 'main') fake.addResponseForCommand('rsync', exitCode: 23);
        if (phase == 'mkdir') {
          // MountingStage's own mkdir names a mode; this is the copy stage's.
          fake.addResponse('mkdir', ['-p', '/mnt/boot/efi'], exitCode: 1);
        }
        if (phase == 'efi') {
          fake.addResponseForCommand('rsync');
          fake.addResponseForCommand('rsync', exitCode: 23);
        }
        final stages = <int>[];
        final result = await InstallService(commandRunner: fake).runInstall(
          {
            'selectedDisk': '/dev/fixture-only',
            'partitionMethod': 'full',
            'fileSystem': 'btrfs',
          },
          (_, _) {},
          (_) {},
          isMock: true,
          onStage: stages.add,
        );
        expect(
          result,
          isFalse,
          reason: 'stages=$stages calls=${fake.commandLog}',
        );
        expect(stages, [1, 2, 3, 4, 5]);
        // Read-only diagnostics may still use chroot; stage callbacks prove
        // finalization/bootloader/validation/cleanup were never entered.
      },
    );
  }
}
