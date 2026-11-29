import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:ro_installer/services/command_runner.dart';
import 'package:ro_installer/services/fake_command_runner.dart';
import 'package:ro_installer/services/install_stages/cleanup_stage.dart';
import 'package:ro_installer/services/install_stages/selinux_relabel.dart';
import 'package:ro_installer/services/install_stages/stage_context.dart';
import 'package:ro_installer/services/mount_session.dart';

const contexts = '/etc/selinux/targeted/contexts/files/file_contexts';
const excludes = [
  '-e',
  '/proc',
  '-e',
  '/sys',
  '-e',
  '/dev',
  '-e',
  '/run',
  '-e',
  '/tmp',
  '-e',
  '/boot/efi',
];
// setfiles does not descend into other mounts: each one is named.
const targetMounts = [
  '/',
  '/boot',
  '/home',
  '/var/cache',
  '/var/log',
  '/var/tmp',
];
const relabel = [
  '/mnt',
  'setfiles',
  '-F',
  '-T',
  '0',
  ...excludes,
  contexts,
  ...targetMounts,
];
const dryRun = [
  '/mnt',
  'setfiles',
  '-n',
  '-v',
  '-F',
  '-T',
  '0',
  ...excludes,
  contexts,
  ...targetMounts,
];
const config = '# comment\nSELINUX=enforcing\nSELINUXTYPE=targeted\n\n';

const mountArgs = ['/mnt', 'cat', '/proc/mounts'];
const btrfs = 'rw,seclabel,relatime,compress=zstd:1,subvol=/x';

/// What setfiles sees inside the target, ESP and kernel views included.
String mountTable({
  Map<String, String> options = const {},
  List<String> without = const [],
  List<String> extra = const [],
}) {
  final rows = {
    '/': 'btrfs $btrfs',
    '/home': 'btrfs $btrfs',
    '/var/log': 'btrfs $btrfs',
    '/var/cache': 'btrfs $btrfs',
    '/var/tmp': 'btrfs $btrfs',
    '/boot': 'ext4 rw,seclabel,relatime',
    '/boot/efi': 'vfat rw,relatime,fmask=0077',
    '/boot/efi/EFI/fedora': 'vfat rw,relatime,fmask=0077',
    '/proc': 'proc rw,nosuid',
    '/sys': 'sysfs rw,seclabel,nosuid',
    '/sys/firmware/efi/efivars': 'efivarfs rw,nosuid',
    '/dev': 'devtmpfs rw,seclabel,nosuid',
    '/run': 'tmpfs rw,nosuid',
    '/tmp': 'tmpfs rw,nosuid',
  };
  return [
    for (final row in rows.entries)
      if (!without.contains(row.key))
        '/dev/x ${row.key} ${options[row.key] ?? row.value} 0 0',
    ...extra,
    '',
  ].join('\n');
}

class RecordingSession extends SimulatedMountSession {
  RecordingSession(this.fake) : super(fake);
  final FakeCommandRunner fake;
  int? cleanedAfter;
  @override
  Future<CleanupReport> cleanup() async {
    cleanedAfter = fake.commandLog.length;
    return const CleanupReport(true);
  }
}

FakeCommandRunner healthy({
  String selinuxConfig = config,
  int configExit = 0,
  int contextsExit = 0,
  int relabelExit = 0,
  bool relabelStarted = true,
  int dryExit = 0,
  String dryOut = '',
  String dryErr = '',
  String? mounts,
  int mountsExit = 0,
}) => FakeCommandRunner(defaultSuccess: false)
  ..addResponse(
    'cat',
    ['/mnt/etc/selinux/config'],
    stdout: selinuxConfig,
    exitCode: configExit,
  )
  ..addResponse('test', ['-s', '/mnt$contexts'], exitCode: contextsExit)
  ..addResponse(
    'chroot',
    mountArgs,
    stdout: mounts ?? mountTable(),
    exitCode: mountsExit,
  )
  ..addResponse(
    'chroot',
    relabel,
    exitCode: relabelExit,
    started: relabelStarted,
    stdout: 'Relabeled /home/secret-name from a to b',
  )
  ..addResponse(
    'chroot',
    dryRun,
    exitCode: dryExit,
    stdout: dryOut,
    stderr: dryErr,
  )
  ..addResponse('rm', ['-f', '/mnt/.autorelabel'])
  ..addResponse('sh', ['-c', noAutorelabelCheck])
  ..addResponse('touch', ['/mnt/.autorelabel']);

Future<(bool, StageContext, RecordingSession, String)> run(
  FakeCommandRunner fake, {
  void Function(String)? onProgress,
}) async {
  final logs = <String>[];
  final session = RecordingSession(fake);
  final ctx = StageContext(
    state: {},
    log: logs.add,
    onProgress: (_, text) => onProgress?.call(text),
    commandRunner: fake,
    mountSession: session,
    runCmd:
        (
          cmd,
          args,
          onLog, {
          bool isMock = false,
          List<int> allowedExitCodes = const [0],
        }) async {
          final CommandResult result = await fake.run(cmd, args);
          return result.started && allowedExitCodes.contains(result.exitCode);
        },
  );
  final result = await const CleanupStage().execute(ctx);
  return (result.success, ctx, session, logs.join('\n'));
}

void main() {
  test('relabel, empty dry run and no /.autorelabel, then unmount', () async {
    final fake = healthy();
    final (ok, ctx, session, logs) = await run(fake);
    expect(ok, true);
    expect(ctx.selinuxRelabel, SelinuxRelabel.done);
    final lines = fake.commandLog.map((c) => c.commandLine).toList();
    expect(lines, [
      'cat /mnt/etc/selinux/config',
      'test -s /mnt$contexts',
      'chroot ${mountArgs.join(' ')}',
      'chroot ${relabel.join(' ')}',
      'chroot ${dryRun.join(' ')}',
      'rm -f /mnt/.autorelabel',
      'sh -c $noAutorelabelCheck',
    ]);
    expect(session.cleanedAfter, lines.length);
    expect(logs, contains('SELinux'));
    expect(logs, isNot(contains('secret-name')));
    for (final command in fake.commandLog.where((c) => c.command == 'chroot')) {
      expect(command.timeout, isNotNull);
    }
  });

  for (final (name, fake) in [
    ('config unreadable', healthy(configExit: 1)),
    ('label files missing', healthy(contextsExit: 1)),
    ('setfiles fails', healthy(relabelExit: 255)),
    ('setfiles missing', healthy(relabelExit: 127)),
    ('setfiles times out', healthy(relabelExit: -124)),
    ('setfiles cannot start', healthy(relabelStarted: false)),
    ('dry run fails', healthy(dryExit: 1)),
    ('dry run not empty', healthy(dryOut: 'Would relabel /home/secret-name')),
    ('dry run warns', healthy(dryErr: 'setfiles: warning /secret-name')),
  ]) {
    test('falls back to the first-boot relabel: $name', () async {
      final (ok, ctx, session, logs) = await run(fake);
      expect(ok, true);
      expect(ctx.selinuxRelabel, SelinuxRelabel.firstBoot);
      expect(fake.commandLog.last.commandLine, 'touch /mnt/.autorelabel');
      expect(fake.wasCommandCalled('rm'), false);
      expect(session.cleanedAfter, fake.commandLog.length);
      expect(logs, contains('UYARI'));
      expect(logs, isNot(contains('secret-name')));
    });
  }

  test('a further labelled mount is relabelled and checked too', () async {
    final fake = healthy(
      mounts: mountTable(extra: ['/dev/x /srv ext4 rw,seclabel 0 0']),
    );
    for (final args in [relabel, dryRun]) {
      final at = args.indexOf('/home') + 1;
      fake.addResponse('chroot', [...args.take(at), '/srv', ...args.skip(at)]);
    }
    final (ok, ctx, _, _) = await run(fake);
    expect(ok, true);
    expect(ctx.selinuxRelabel, SelinuxRelabel.done);
  });

  // setfiles skips such a mount without a word and still exits 0.
  for (final (name, fake) in [
    ('unreadable', healthy(mountsExit: 1)),
    ('empty', healthy(mounts: '')),
    ('malformed', healthy(mounts: '${mountTable()}/dev/x /srv ext4\n')),
    for (final target in [
      '/',
      '/boot',
      '/home',
      '/var/log',
      '/var/cache',
      '/var/tmp',
    ]) ...[
      (
        '$target without seclabel',
        healthy(mounts: mountTable(options: {target: 'ext4 rw,relatime'})),
      ),
      ('$target not mounted', healthy(mounts: mountTable(without: [target]))),
    ],
    (
      'seclabel only as part of another option',
      healthy(
        mounts: mountTable(options: {'/boot': 'ext4 rw,noseclabel,x=seclabel'}),
      ),
    ),
    (
      'another mount without seclabel',
      healthy(mounts: mountTable(extra: ['/dev/x /srv xfs rw,relatime 0 0'])),
    ),
    (
      'a name that only starts like an excluded path',
      healthy(
        mounts: mountTable(extra: ['/dev/x /boot/efi2 ext4 rw,relatime 0 0']),
      ),
    ),
    for (final name in [r'/srv\040data', r'/srv\134x'])
      (
        'a mount name that is not plain: $name',
        healthy(
          mounts: mountTable(
            extra: ['/dev/x $name ext4 rw,seclabel,relatime 0 0'],
          ),
        ),
      ),
    (
      'stacked mount without seclabel',
      healthy(mounts: mountTable(extra: ['/dev/x /boot ext4 rw,relatime 0 0'])),
    ),
  ]) {
    test('no relabel unless every target mount has labels: $name', () async {
      final (ok, ctx, session, logs) = await run(fake);
      expect(ok, true);
      expect(ctx.selinuxRelabel, SelinuxRelabel.firstBoot);
      expect(fake.commandLog.any((c) => c.args.contains('setfiles')), false);
      expect(fake.wasCommandCalled('rm'), false);
      expect(fake.commandLog.last.commandLine, 'touch /mnt/.autorelabel');
      expect(session.cleanedAfter, fake.commandLog.length);
      expect(logs, contains('UYARI'));
    });
  }

  test('the relabel has its own progress text, before the unmount', () async {
    final fake = healthy();
    final seen = <String>[];
    await run(
      fake,
      onProgress: (text) => seen.add('$text@${fake.commandLog.length}'),
    );
    expect(seen, [
      'SELinux etiketleri yazılıyor; bu birkaç dakika sürebilir...@0',
      'Sistem dosyaları korunuyor ve unmount işlemi başlatılıyor...'
          '@${fake.commandLog.length}',
    ]);
    for (final code in [
      for (final locale
          in jsonDecode(File('assets/i18n/locales.json').readAsStringSync())
              as List)
        locale['code'] as String,
    ]) {
      final texts =
          jsonDecode(File('assets/i18n/$code.json').readAsStringSync()) as Map;
      expect(texts['stage_progress_cleanup_relabel'], contains('SELinux'));
      if (code == 'tr') {
        expect(seen.first, startsWith(texts['stage_progress_cleanup_relabel']));
      }
    }
  });

  for (final value in [
    '',
    'SELINUX=enforcing\n',
    'SELINUXTYPE=\n',
    'SELINUXTYPE=targeted\nSELINUXTYPE=mls\n',
    'SELINUXTYPE=../targeted\n',
    'SELINUXTYPE=targeted/x\n',
    'SELINUXTYPE=-e\n',
    'SELINUXTYPE=tar geted\n',
    'SELINUXTYPE="targeted"\n',
    'SELINUXTYPE=Targeted\n',
    'SELINUXTYPE=${'a' * 33}\n',
    '#SELINUXTYPE=targeted\n',
  ]) {
    test('SELINUXTYPE is validated strictly: ${value.trim()}', () async {
      final fake = healthy(selinuxConfig: value);
      final (ok, ctx, _, _) = await run(fake);
      expect(ok, true);
      expect(ctx.selinuxRelabel, SelinuxRelabel.firstBoot);
      expect(fake.wasCommandCalled('chroot'), false);
    });
  }

  test(
    'a leftover /.autorelabel is reported as a first-boot relabel',
    () async {
      final fake = FakeCommandRunner(defaultSuccess: false)
        ..addResponse('cat', ['/mnt/etc/selinux/config'], stdout: config)
        ..addResponse('test', ['-s', '/mnt$contexts'])
        ..addResponse('chroot', mountArgs, stdout: mountTable())
        ..addResponse('chroot', relabel)
        ..addResponse('chroot', dryRun)
        ..addResponse('rm', ['-f', '/mnt/.autorelabel'], exitCode: 1)
        ..addResponse('touch', ['/mnt/.autorelabel']);
      final (ok, ctx, _, _) = await run(fake);
      expect(ok, true);
      expect(ctx.selinuxRelabel, SelinuxRelabel.firstBoot);
    },
  );

  test('no relabel and no marker fails the stage, still cleaning up', () async {
    final fake = FakeCommandRunner(defaultSuccess: false)
      ..addResponse('cat', ['/mnt/etc/selinux/config'], exitCode: 1)
      ..addResponse('touch', ['/mnt/.autorelabel'], exitCode: 1);
    final (ok, ctx, session, _) = await run(fake);
    expect(ok, false);
    expect(ctx.selinuxRelabel, isNull);
    expect(session.cleanedAfter, isNotNull);
  });
}
