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
const relabel = [
  '/mnt',
  'setfiles',
  '-F',
  '-T',
  '0',
  ...excludes,
  contexts,
  '/',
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
  '/',
];
const config = '# comment\nSELINUX=enforcing\nSELINUXTYPE=targeted\n\n';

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
  FakeCommandRunner fake,
) async {
  final logs = <String>[];
  final session = RecordingSession(fake);
  final ctx = StageContext(
    state: {},
    log: logs.add,
    onProgress: (_, _) {},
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
