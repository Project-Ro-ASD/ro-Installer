import 'dart:io';

import 'package:test/test.dart';
import 'package:ro_installer/models/detected_systems.dart';
import 'package:ro_installer/services/fake_command_runner.dart';
import 'package:ro_installer/services/install_stages/bootloader_stage.dart';
import 'package:ro_installer/services/install_stages/firmware_boot_entry.dart';
import 'package:ro_installer/services/install_stages/kernel_install_config.dart';
import 'package:ro_installer/services/install_stages/leftover_cleanup.dart';
import 'package:ro_installer/services/install_stages/other_systems_menu.dart';
import 'package:ro_installer/services/install_stages/post_install_validation_stage.dart';
import 'package:ro_installer/services/install_stages/stage_context.dart';
import 'package:ro_installer/services/mount_session.dart';

StageContext makeContext(
  Map<String, dynamic> state,
  FakeCommandRunner runner, {
  List<DetectedSystem> retainedSystems = const [],
  bool bootMenuHidden = false,
}) {
  return StageContext(
    state: {'selectedDisk': '/dev/sda', ...state},
    retainedSystems: retainedSystems,
    bootMenuHidden: bootMenuHidden,
    log: (_) {},
    onProgress: (_, _) {},
    commandRunner: runner,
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

/// Protected ESP reuse whose protection is lost at verification [failAt].
class ProtectedSession extends SimulatedMountSession {
  ProtectedSession(super.runner, this.failAt);
  final int failAt;
  int calls = 0;
  @override
  Future<bool> verifyProtectedEsp() async => ++calls != failAt;
}

class ReusedEspContext extends StageContext {
  ReusedEspContext(FakeCommandRunner runner, MountSession session)
    : super(
        state: {'selectedDisk': '/dev/sda'},
        mountSession: session,
        log: (_) {},
        onProgress: (_, _) {},
        commandRunner: runner,
        runCmd:
            (
              cmd,
              args,
              onLog, {
              bool isMock = false,
              List<int> allowedExitCodes = const [0],
            }) async {
              final result = await runner.run(cmd, args);
              return result.started &&
                  allowedExitCodes.contains(result.exitCode);
            },
      );
  @override
  bool get reusesEsp => true;
}

void mountResponses(
  FakeCommandRunner fake, {
  String esp = '/dev/sda1',
  String root = 'btrfs   /root',
  String boot = '/dev/sda2 ext4   /',
  int bootExit = 0,
  String grubenv = 'boot_success=1\n',
  String grubCfg = '',
}) {
  fake.addResponse('findmnt', [
    '-rn',
    '-o',
    'FSTYPE,FSROOT',
    '--mountpoint',
    '/mnt',
  ], stdout: root);
  fake.addResponse('findmnt', bootMountArgs, stdout: boot, exitCode: bootExit);
  fake.addResponse('findmnt', bootUuidArgs, stdout: bootUuid);
  fake.addResponse('findmnt', [
    '-rn',
    '-o',
    'SOURCE',
    '/mnt/boot/efi',
  ], stdout: esp);
  fake.addResponse('findmnt', [
    '-rn',
    '-o',
    'UUID',
    '/mnt',
  ], stdout: 'root-uuid-1234');
  fake.addResponse('chroot', grubenvListArgs, stdout: grubenv);
  fake.addResponse('cat', ['/mnt/boot/grub2/grub.cfg'], stdout: grubCfg);
}

const bootUuid = '0a1b2c3d-1111-2222-3333-444455556666';
const bootMountArgs = [
  '-rn',
  '-o',
  'SOURCE,FSTYPE,FSROOT',
  '--mountpoint',
  '/mnt/boot',
];
const bootUuidArgs = ['-rn', '-o', 'UUID', '--mountpoint', '/mnt/boot'];
const editenv = 'chroot /mnt grub2-editenv -';
const grubenvListArgs = ['/mnt', 'grub2-editenv', '-', 'list'];
const grubenvCheck = grubenvFileCheck;

const createArgs = [
  '-c',
  '-d',
  '/dev/sda',
  '-p',
  '1',
  '-L',
  'Ro-ASD',
  '-l',
  r'\EFI\fedora\shimx64.efi',
];

const winGuid = '11111111-2222-3333-4444-555555555555';

DetectedSystem windows() => DetectedSystem.fromJson({
  'kind': 'windows',
  'label': 'Windows',
  'disk': '/dev/nvme0n1',
  'partitionNumber': 1,
  'partitionGuid': winGuid,
  'espUuid': 'ABCD-1234',
  'loaderPath': '/EFI/Microsoft/Boot/bootmgfw.efi',
});

String grubCfgFor(List<DetectedSystem> systems) =>
    '### BEGIN /etc/grub.d/30_os-prober ###\n'
    '### END /etc/grub.d/30_os-prober ###\n'
    '### BEGIN /etc/grub.d/41_ro_other_systems ###\n'
    '${renderOtherSystemsScript(systems).split('\n').skip(2).join('\n')}'
    '### END /etc/grub.d/41_ro_other_systems ###\n';

List<String> commandLines(FakeCommandRunner fake) =>
    fake.commandLog.map((c) => c.commandLine).toList();

/// Runs production shell scripts against an isolated prepared-target fixture.
/// Only target paths are redirected; discovery and loops are executed by sh.
class KernelFixture {
  final Directory root = Directory.systemTemp.createTempSync('pr06-kernels-');
  KernelFixture({bool mergedUsr = true}) {
    Directory('${root.path}/usr/lib/modules').createSync(recursive: true);
    Directory('${root.path}/boot').createSync();
    Directory('${root.path}/bin').createSync();
    if (mergedUsr) {
      Link('${root.path}/lib').createSync('usr/lib');
    } else {
      Directory('${root.path}/lib/modules').createSync(recursive: true);
    }
    for (final tool in ['dracut', 'kernel-install', 'rpm', 'dnf', 'grubby']) {
      final file = File('${root.path}/bin/$tool');
      final body = tool == 'dracut'
          ? r'''
[ "$FAIL_TOOL" != dracut ] || exit 13
printf initramfs > "$2"
'''
          : tool == 'kernel-install'
          ? r'''
[ "$FAIL_TOOL" != kernel-install ] || exit 17
printf '%s\n' "${BOOT_ROOT-unset}" >> "$CALL_LOG.boot-root"
'''
          : 'exit 99\n';
      file.writeAsStringSync('''#!/bin/sh
printf '%s' '$tool' >> "\$CALL_LOG"
printf '\\t%s' "\$@" >> "\$CALL_LOG"
printf '\\n' >> "\$CALL_LOG"
$body
''');
      final chmod = Process.runSync('chmod', ['+x', file.path]);
      if (chmod.exitCode != 0) throw StateError('fixture chmod failed');
    }
    // These discovery/order tests must never run depmod against the host.
    final depmod = File('${root.path}/bin/depmod');
    depmod.writeAsStringSync('#!/bin/sh\nexit 0\n');
    if (Process.runSync('chmod', ['+x', depmod.path]).exitCode != 0) {
      throw StateError('fixture depmod chmod failed');
    }
  }
  void candidate(
    String version, {
    String? imageLocation = 'boot',
    String tree = 'usr/lib',
  }) {
    Directory(
      '${root.path}/$tree/modules/$version',
    ).createSync(recursive: true);
    if (imageLocation != null) {
      final path = imageLocation == 'boot'
          ? 'boot/vmlinuz-$version'
          : '$tree/modules/$version/vmlinuz';
      File('${root.path}/$path').writeAsStringSync('kernel');
    }
  }

  Future<ProcessResult> run(
    String script, {
    String failTool = '',
    Map<String, String> environment = const {},
  }) {
    final redirected = script.replaceAllMapped(
      RegExp(r'/usr/lib/modules|/lib/modules|/boot'),
      (match) => '${root.path}${match[0]}',
    );
    return Process.run(
      'sh',
      ['-c', redirected],
      environment: {
        'PATH': '${root.path}/bin:${Platform.environment['PATH']}',
        'CALL_LOG': '${root.path}/calls',
        'FAIL_TOOL': failTool,
        ...environment,
      },
    );
  }

  /// What each kernel-install process really received as BOOT_ROOT.
  List<String> get bootRoots {
    final log = File('${root.path}/calls.boot-root');
    return log.existsSync() ? log.readAsLinesSync() : [];
  }

  List<String> get calls => File('${root.path}/calls').existsSync()
      ? File('${root.path}/calls').readAsLinesSync()
      : [];
  void dispose() => root.deleteSync(recursive: true);
}

void main() {
  group('prepared kernel shell fixtures', () {
    for (final version in [
      '6.x.y-custom',
      '6.17.1-300.fc43.x86_64',
      '6.17.1-ro_stable',
    ]) {
      test('$version uses the same artifact path', () async {
        final fixture = KernelFixture();
        addTearDown(fixture.dispose);
        fixture.candidate(version);
        expect((await fixture.run(bootloaderDracutScript)).exitCode, 0);
        expect((await fixture.run(bootloaderKernelInstallScript)).exitCode, 0);
        expect(fixture.calls, [
          'dracut\t-f\t${fixture.root.path}/boot/initramfs-$version.img\t$version',
          'kernel-install\tadd\t$version\t${fixture.root.path}/boot/vmlinuz-$version\t${fixture.root.path}/boot/initramfs-$version.img',
        ]);
        expect(
          (await fixture.run(postInstallKernelImageValidationScript)).exitCode,
          0,
        );
        File('${fixture.root.path}/boot/initramfs-$version.img').deleteSync();
        expect(
          (await fixture.run(postInstallKernelImageValidationScript)).exitCode,
          isNot(0),
        );
      });
    }
    for (final inherited in <String, String>{
      'none': '',
      'ESP': '/boot/efi',
    }.entries) {
      test('every kernel-install gets BOOT_ROOT=/boot and no --boot-path '
          '(inherited: ${inherited.key})', () async {
        final fixture = KernelFixture();
        addTearDown(fixture.dispose);
        fixture.candidate('6.1-custom');
        fixture.candidate('6.2-custom');
        expect((await fixture.run(bootloaderDracutScript)).exitCode, 0);
        final result = await fixture.run(
          bootloaderKernelInstallScript,
          environment: {
            if (inherited.value.isNotEmpty) 'BOOT_ROOT': inherited.value,
          },
        );
        expect(result.exitCode, 0);
        expect(fixture.bootRoots, [
          '${fixture.root.path}/boot',
          '${fixture.root.path}/boot',
        ]);
        expect(
          fixture.calls.where((line) => line.contains('--boot-path')),
          isEmpty,
        );
      });
    }
    test(
      'multiple versions are prepared once despite merged /lib; stray tree skipped',
      () async {
        final fixture = KernelFixture();
        addTearDown(fixture.dispose);
        fixture.candidate('6.1-ro_experimental');
        fixture.candidate('6.2-custom', imageLocation: 'modules');
        fixture.candidate('6.3-incomplete', imageLocation: null);
        final dracut = await fixture.run(bootloaderDracutScript);
        expect(dracut.exitCode, 0);
        expect(
          dracut.stderr,
          contains('Skipping incomplete prepared kernel: 6.3-incomplete'),
        );
        expect((await fixture.run(bootloaderKernelInstallScript)).exitCode, 0);
        expect(fixture.calls.length, 4);
        for (final version in ['6.1-ro_experimental', '6.2-custom']) {
          expect(
            fixture.calls
                .where(
                  (line) =>
                      line.startsWith('dracut\t') &&
                      line.endsWith('\t$version'),
                )
                .length,
            1,
          );
          expect(
            fixture.calls
                .where(
                  (line) => line.startsWith('kernel-install\tadd\t$version\t'),
                )
                .length,
            1,
          );
        }
        expect(
          fixture.calls.any(
            (line) => RegExp(r'^(rpm|dnf|grubby)\b').hasMatch(line),
          ),
          false,
        );
      },
    );
    test('independent /lib module image is supported', () async {
      final fixture = KernelFixture(mergedUsr: false);
      addTearDown(fixture.dispose);
      fixture.candidate('6.4-other', tree: 'lib', imageLocation: 'modules');
      expect((await fixture.run(bootloaderDracutScript)).exitCode, 0);
      expect((await fixture.run(bootloaderKernelInstallScript)).exitCode, 0);
      expect(fixture.calls.last.split('\t').sublist(3), [
        '${fixture.root.path}/lib/modules/6.4-other/vmlinuz',
        '${fixture.root.path}/boot/initramfs-6.4-other.img',
      ]);
    });
    for (final kind in ['missing', 'empty', 'symlink']) {
      test(
        'kernel-install refuses $kind generated initrd before invoking plugins',
        () async {
          final fixture = KernelFixture();
          addTearDown(fixture.dispose);
          fixture.candidate('6.1-custom');
          final initrd = '${fixture.root.path}/boot/initramfs-6.1-custom.img';
          if (kind == 'empty') File(initrd).writeAsStringSync('');
          if (kind == 'symlink') Link(initrd).createSync('vmlinuz-6.1-custom');
          final result = await fixture.run(bootloaderKernelInstallScript);
          expect(result.exitCode, isNot(0));
          expect(fixture.calls, isEmpty);
        },
      );
    }
    for (final incomplete in [false, true]) {
      test('no complete candidate fails closed (stray=$incomplete)', () async {
        final fixture = KernelFixture();
        addTearDown(fixture.dispose);
        if (incomplete) fixture.candidate('6.1-stray', imageLocation: null);
        for (final script in [
          bootloaderDracutScript,
          bootloaderKernelInstallScript,
          postInstallKernelImageValidationScript,
        ]) {
          final result = await fixture.run(script);
          expect(result.exitCode, isNot(0));
          expect(
            result.stderr,
            contains('No complete prepared kernel candidate'),
          );
        }
        expect(fixture.calls, isEmpty);
      });
    }
    for (final tool in ['dracut', 'kernel-install']) {
      test('$tool failure stops processing', () async {
        final fixture = KernelFixture();
        addTearDown(fixture.dispose);
        fixture.candidate('6.1-custom');
        fixture.candidate('6.2-custom');
        if (tool == 'kernel-install') {
          for (final version in ['6.1-custom', '6.2-custom']) {
            File(
              '${fixture.root.path}/boot/initramfs-$version.img',
            ).writeAsStringSync('prepared initramfs');
          }
        }
        final script = tool == 'dracut'
            ? bootloaderDracutScript
            : bootloaderKernelInstallScript;
        expect((await fixture.run(script, failTool: tool)).exitCode, isNot(0));
        expect(fixture.calls.length, 1);
      });
    }
  });

  group('BootloaderStage', () {
    for (final esp in ['/dev/sda2', '/dev/sdb1', '/dev/sda10', 'tmpfs']) {
      test('full mode refuses an ESP mounted from $esp', () async {
        final fake = FakeCommandRunner();
        mountResponses(fake, esp: esp);
        final result = await const BootloaderStage().execute(
          makeContext({'partitionMethod': 'full', 'fileSystem': 'btrfs'}, fake),
        );
        expect(result.success, false);
        expect(fake.wasCommandCalled('efibootmgr'), false);
        expect(fake.wasCommandCalled('chroot'), false);
      });
    }
    test('standard cmdline, /boot GRUB prefix and boot ordering', () async {
      final fake = FakeCommandRunner();
      mountResponses(fake);
      final result = await const BootloaderStage().execute(
        makeContext({
          'partitionMethod': 'full',
          'fileSystem': 'btrfs',
          'resolvedSwapDevice': '/dev/sda3',
        }, fake),
      );
      expect(result.success, true);
      final commands = fake.commandLog.map((c) => c.commandLine).toList();
      int index(String value) =>
          commands.indexWhere((c) => c.contains(value.trim()));
      expect(
        commands[index('/mnt/etc/kernel/cmdline')],
        contains(
          'root=UUID=root-uuid-1234 ro rootflags=subvol=root rhgb quiet',
        ),
      );
      final stub = commands[index('/mnt/boot/efi/EFI/fedora/grub.cfg')];
      expect(
        stub,
        contains(
          'search --no-floppy --root-dev-only --fs-uuid --set=dev $bootUuid',
        ),
      );
      expect(stub, contains(r'set prefix=($dev)/grub2'));
      expect(stub, contains(r'configfile $prefix/grub.cfg'));
      expect(
        index(bootloaderDracutScript),
        greaterThan(index('/mnt/etc/kernel/cmdline')),
      );
      expect(
        index(bootloaderKernelInstallScript),
        greaterThan(index(bootloaderDracutScript)),
      );
      expect(
        index('grub2-mkconfig'),
        greaterThan(index(bootloaderKernelInstallScript)),
      );
      expect(index('efibootmgr'), greaterThan(index('grub2-mkconfig')));
      expect(commands.join('\n'), contains('GRUB_ENABLE_BLSCFG=true'));
      for (final forbidden in [
        '/@/boot/grub2',
        '/root/boot',
        'env_block',
        'blsdir',
        'ro_root',
        'EFI/fedora/grubenv',
        'ln ',
        'subvol=@',
        'resume=',
        'rpm ',
        'dnf ',
        'copr',
        'ro-kernel',
        'grubby',
        'grub2-install',
      ]) {
        expect(commands.join('\n'), isNot(contains(forbidden)));
      }
    });
    for (final entry in {
      '/dev/sda1': ['/dev/sda', '1'],
      '/dev/nvme0n1p1': ['/dev/nvme0n1', '1'],
      '/dev/mmcblk0p1': ['/dev/mmcblk0', '1'],
    }.entries) {
      test('UEFI parsing ${entry.key}', () async {
        final fake = FakeCommandRunner();
        mountResponses(
          fake,
          esp: entry.key,
          boot: '${entry.key.replaceFirst(RegExp(r'1$'), '2')} ext4 /',
        );
        expect(
          (await const BootloaderStage().execute(
            makeContext({'selectedDisk': entry.value[0]}, fake),
          )).success,
          true,
        );
        expect(
          fake.wasCalledWith('efibootmgr', [
            '-c',
            '-d',
            entry.value[0],
            '-p',
            entry.value[1],
            '-L',
            'Ro-ASD',
            '-l',
            r'\EFI\fedora\shimx64.efi',
          ]),
          true,
        );
      });
    }
    for (final state in [
      {'partitionMethod': 'manual', 'fileSystem': 'btrfs'},
      {'partitionMethod': 'full', 'fileSystem': 'ext4'},
    ]) {
      test('unsupported state $state rejected before commands', () async {
        final fake = FakeCommandRunner();
        expect(
          (await const BootloaderStage().execute(
            makeContext(state, fake),
          )).success,
          false,
        );
        expect(fake.commandLog, isEmpty);
      });
    }
    for (final root in ['btrfs /@', 'ext4 /', '']) {
      test('unexpected mounted root $root rejected', () async {
        final fake = FakeCommandRunner();
        mountResponses(fake, root: root);
        expect(
          (await const BootloaderStage().execute(
            makeContext({}, fake),
          )).success,
          false,
        );
        expect(fake.wasCommandCalled('chroot'), false);
      });
    }
    for (final (boot, exit) in [
      ('', 1), // not a mount
      ('', 0),
      ('/dev/sda3 ext4 /', 0), // another partition of this disk
      ('/dev/sdb2 ext4 /', 0),
      ('/dev/sda2 btrfs /', 0),
      ('/dev/sda2 vfat /', 0),
      ('/dev/sda2[/boot] ext4 /boot', 0),
      ('/dev/sda2 ext4 /boot', 0),
      ('/dev/sda2 ext4', 0),
      ('/dev/sda2 ext4 /', 32),
    ]) {
      test(
        '/boot that is not the approved ext4 fails: "$boot" $exit',
        () async {
          final fake = FakeCommandRunner();
          mountResponses(fake, boot: boot, bootExit: exit);
          expect(
            (await const BootloaderStage().execute(
              makeContext({}, fake),
            )).success,
            false,
          );
          expect(fake.wasCommandCalled('sh'), false);
          expect(fake.wasCommandCalled('chroot'), false);
        },
      );
    }
    for (final uuid in [
      '',
      'ABCD-1234',
      bootUuid.toUpperCase(),
      '$bootUuid x',
    ]) {
      test('invalid /boot UUID "$uuid" fails before writes', () async {
        final fake = FakeCommandRunner()
          ..addResponse('findmnt', bootUuidArgs, stdout: uuid);
        mountResponses(fake);
        expect(
          (await const BootloaderStage().execute(
            makeContext({}, fake),
          )).success,
          false,
        );
        expect(fake.wasCommandCalled('sh'), false);
      });
    }
    for (final path in ['shimx64.efi', 'grubx64.efi']) {
      test('missing EFI $path fails', () async {
        final fake = FakeCommandRunner();
        mountResponses(fake);
        fake.addResponse('test', [
          '-f',
          '/mnt/boot/efi/EFI/fedora/$path',
        ], exitCode: 1);
        expect(
          (await const BootloaderStage().execute(
            makeContext({}, fake),
          )).success,
          false,
        );
        expect(fake.wasCommandCalled('efibootmgr'), false);
      });
    }
    for (final args in [
      ['/mnt', 'sh', '-c', bootloaderDracutScript],
      ['/mnt', 'sh', '-c', bootloaderKernelInstallScript],
      ['/mnt', 'grub2-mkconfig', '-o', '/boot/grub2/grub.cfg'],
    ]) {
      test('failed boot command ${args[1]} aborts stage', () async {
        final fake = FakeCommandRunner();
        mountResponses(fake);
        fake.addResponse('chroot', args, exitCode: 1);
        expect(
          (await const BootloaderStage().execute(
            makeContext({}, fake),
          )).success,
          false,
        );
        expect(fake.wasCommandCalled('efibootmgr'), false);
      });
    }
    test('firmware command failure propagates', () async {
      final fake = FakeCommandRunner();
      mountResponses(fake);
      fake.addResponse('efibootmgr', createArgs, exitCode: 1);
      expect(
        (await const BootloaderStage().execute(makeContext({}, fake))).success,
        false,
      );
    });
    for (final args in [
      ['-rn', '-o', 'FSTYPE,FSROOT', '--mountpoint', '/mnt'],
      bootMountArgs,
      bootUuidArgs,
      ['-rn', '-o', 'SOURCE', '/mnt/boot/efi'],
      ['-rn', '-o', 'UUID', '/mnt'],
    ]) {
      test('failed mount/UUID probe $args prevents target writes', () async {
        final fake = FakeCommandRunner();
        // Override probes before the normal queued successful responses.
        fake.addResponse('findmnt', args, exitCode: 127, started: false);
        mountResponses(fake);
        expect(
          (await const BootloaderStage().execute(
            makeContext({}, fake),
          )).success,
          false,
        );
        expect(fake.wasCommandCalled('sh'), false);
        expect(fake.wasCommandCalled('chroot'), false);
      });
    }
    test('invalid EFI device rejected', () async {
      final fake = FakeCommandRunner();
      mountResponses(fake, esp: 'invalid');
      expect(
        (await const BootloaderStage().execute(makeContext({}, fake))).success,
        false,
      );
      expect(fake.wasCommandCalled('efibootmgr'), false);
    });
  });

  group('BootloaderStage other systems and menu', () {
    Future<bool> run(
      FakeCommandRunner fake, {
      Map<String, dynamic> state = const {},
      List<DetectedSystem> systems = const [],
      bool hidden = false,
    }) async => (await const BootloaderStage().execute(
      makeContext(
        Map.of(state),
        fake,
        retainedSystems: systems,
        bootMenuHidden: hidden,
      ),
    )).success;

    for (final state in [
      <String, dynamic>{},
      {'partitionMethod': 'full', 'fileSystem': 'btrfs'},
    ]) {
      test('writes OS_PROBER=true in every mode ($state)', () async {
        final fake = FakeCommandRunner();
        mountResponses(fake);
        expect(await run(fake, state: state), true);
        final defaults = commandLines(
          fake,
        ).singleWhere((c) => c.contains('/mnt/etc/default/grub'));
        expect(defaults, contains('GRUB_DISABLE_OS_PROBER=true\n'));
        expect(defaults, isNot(contains('GRUB_DISABLE_OS_PROBER=false')));
        expect(defaults, contains('GRUB_TIMEOUT=5\n'));
        expect(defaults, isNot(contains('GRUB_TIMEOUT_STYLE')));
      });
    }

    test('bootloader source has no mode-dependent os-prober value', () {
      final source = File(
        'lib/services/install_stages/bootloader_stage.dart',
      ).readAsStringSync();
      expect(source, contains('GRUB_DISABLE_OS_PROBER=true\n'));
      expect(source, isNot(contains("'false'")));
    });

    test('hidden menu sets menu_auto_hide', () async {
      final fake = FakeCommandRunner();
      mountResponses(fake, grubenv: 'menu_auto_hide=1\nboot_success=1\n');
      expect(await run(fake, hidden: true), true);
      final lines = commandLines(fake);
      final check = lines.indexOf('sh -c $grubenvCheck');
      final success = lines.indexOf('$editenv set boot_success=1');
      final hide = lines.indexOf('$editenv set menu_auto_hide=1');
      final list = lines.indexOf('$editenv list');
      expect(lines.contains('$editenv unset menu_auto_hide'), false);
      final mkconfig = lines.indexWhere((c) => c.contains('grub2-mkconfig'));
      expect(mkconfig, greaterThanOrEqualTo(0));
      expect(success, greaterThan(mkconfig));
      expect(hide, greaterThan(success));
      expect(check, greaterThan(hide));
      expect(list, greaterThan(check));
      expect(
        lines.indexWhere((c) => c.startsWith('efibootmgr')),
        greaterThan(list),
      );
    });

    test('visible menu omits menu_auto_hide', () async {
      final fake = FakeCommandRunner();
      mountResponses(fake);
      expect(await run(fake), true);
      final joined = commandLines(fake).join('\n');
      expect(joined, contains('$editenv set boot_success=1'));
      expect(joined, isNot(contains('menu_auto_hide=')));
      expect(commandLines(fake), contains('$editenv unset menu_auto_hide'));
    });

    test('the Ro GRUB theme is written after the defaults, before '
        'grub2-mkconfig, and leaves the hidden menu alone', () async {
      final fake = FakeCommandRunner();
      mountResponses(fake, grubenv: 'menu_auto_hide=1\nboot_success=1\n');
      expect(await run(fake, hidden: true), true);
      final lines = commandLines(fake);
      final defaults = lines.indexWhere(
        (c) => c.contains('cat > /mnt/etc/default/grub'),
      );
      final theme = lines.indexWhere((c) => c.contains('themes/ro'));
      final mkconfig = lines.indexWhere((c) => c.contains('grub2-mkconfig'));
      expect(defaults, greaterThanOrEqualTo(0));
      expect(theme, greaterThan(defaults));
      expect(mkconfig, greaterThan(theme));
      expect(lines[theme], endsWith('/mnt $roGrubThemeBegin $roGrubThemeEnd'));
      final joined = lines.join('\n');
      expect(joined, isNot(contains('GRUB_TIMEOUT_STYLE')));
      expect(joined, contains('$editenv set menu_auto_hide=1'));
    });

    test('an invalid grubenv file fails with specific message', () async {
      final fake = FakeCommandRunner();
      fake.addResponse('sh', ['-c', grubenvCheck], exitCode: 1);
      mountResponses(fake);
      final logs = <String>[];
      final ctx = StageContext(
        state: {'selectedDisk': '/dev/sda'},
        log: logs.add,
        onProgress: (_, _) {},
        commandRunner: fake,
        runCmd:
            (
              cmd,
              args,
              onLog, {
              bool isMock = false,
              List<int> allowedExitCodes = const [0],
            }) async {
              final r = await fake.run(cmd, args);
              return r.started && allowedExitCodes.contains(r.exitCode);
            },
      );
      final result = await const BootloaderStage().execute(ctx);
      expect(result.success, false);
      expect(result.message, contains('/boot/grub2/grubenv'));
      expect(fake.wasCommandCalled('efibootmgr'), false);
    });

    for (final entry in {
      'visible env carries menu_auto_hide': (
        false,
        'menu_auto_hide=1\nboot_success=1\n',
      ),
      'hidden env lacks menu_auto_hide': (true, 'boot_success=1\n'),
      'missing boot_success': (false, ''),
      'unsafe saved_entry': (false, 'boot_success=1\nsaved_entry=a b\n'),
      'boot_success wrong value': (false, 'boot_success=0\n'),
      'env_block present': (false, 'env_block=512+1\nboot_success=1\n'),
      'env_block file path': (
        false,
        'env_block=/EFI/fedora/grubenv\nboot_success=1\n',
      ),
      'empty env_block': (false, 'boot_success=1\nenv_block=\n'),
      'blsdir present': (
        false,
        'blsdir=/root/boot/loader/entries\nboot_success=1\n',
      ),
      'blsdir of a plain /boot': (
        false,
        'blsdir=/loader/entries\nboot_success=1\n',
      ),
      'unknown key': (false, 'boot_success=1\nfoo=bar\n'),
      'menu_auto_hide not 1 in hidden mode': (
        true,
        'boot_success=1\nmenu_auto_hide=0\n',
      ),
      'duplicate key': (false, 'boot_success=1\nboot_success=1\n'),
    }.entries) {
      test('grubenv list mismatch fails: ${entry.key}', () async {
        final fake = FakeCommandRunner();
        mountResponses(fake, grubenv: entry.value.$2);
        expect(await run(fake, hidden: entry.value.$1), false);
        expect(fake.wasCommandCalled('efibootmgr'), false);
      });
    }

    test('grubenv with an env_block key fails with specific message', () async {
      final fake = FakeCommandRunner();
      mountResponses(
        fake,
        grubenv:
            'env_block=512+1\n'
            'boot_success=1\n',
      );
      final logs = <String>[];
      final ctx = StageContext(
        state: {'selectedDisk': '/dev/sda'},
        log: logs.add,
        onProgress: (_, _) {},
        commandRunner: fake,
        runCmd:
            (
              cmd,
              args,
              onLog, {
              bool isMock = false,
              List<int> allowedExitCodes = const [0],
            }) async {
              final r = await fake.run(cmd, args);
              return r.started && allowedExitCodes.contains(r.exitCode);
            },
      );
      final result = await const BootloaderStage().execute(ctx);
      expect(result.success, false);
      expect(result.message, contains('env_block'));
      expect(fake.wasCommandCalled('efibootmgr'), false);
    });

    test('grubenv list command failure fails', () async {
      final fake = FakeCommandRunner();
      fake.addResponse('chroot', grubenvListArgs, exitCode: 1);
      mountResponses(fake);
      expect(await run(fake), false);
    });

    for (final path in [
      '/mnt/etc/grub.d/12_menu_auto_hide',
      '/mnt/etc/grub.d/10_reset_boot_success',
      '/mnt/usr/bin/grub2-editenv',
      '/mnt/usr/lib/systemd/user/grub-boot-success.timer',
    ]) {
      test('fails when ${path.split('/').last} missing', () async {
        final fake = FakeCommandRunner();
        mountResponses(fake);
        fake.addResponse('test', ['-f', path], exitCode: 1);
        expect(await run(fake), false);
        expect(fake.wasCalledWith('test', ['-f', path]), true);
        expect(fake.wasCommandCalled('efibootmgr'), false);
        expect(
          commandLines(fake).any((c) => c.contains('grub2-mkconfig')),
          false,
        );
      });
    }

    test("the stub is exactly Fedora's four lines for /boot", () async {
      final fake = FakeCommandRunner();
      mountResponses(fake);
      expect(await run(fake), true);
      final command = fake.commandLog.singleWhere(
        (c) => c.commandLine.contains('> /mnt/boot/efi/EFI/fedora/grub.cfg'),
      );
      final dir = Directory.systemTemp.createTempSync('ro-stub-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final script = command.args[1].replaceAll(
        '/mnt/boot/efi/EFI/fedora/grub.cfg',
        '${dir.path}/grub.cfg',
      );
      expect((await Process.run('sh', ['-c', script])).exitCode, 0);
      expect(
        File('${dir.path}/grub.cfg').readAsStringSync(),
        'search --no-floppy --root-dev-only --fs-uuid --set=dev $bootUuid\n'
        'set prefix=(\$dev)/grub2\n'
        'export \$prefix\n'
        'configfile \$prefix/grub.cfg\n',
      );
    });

    test('grubenv is created before kernel-install, keys set last', () async {
      final fake = FakeCommandRunner();
      mountResponses(fake);
      expect(await run(fake), true);
      final lines = commandLines(fake);
      int at(String line) {
        final index = lines.indexWhere((c) => c.contains(line.trim()));
        expect(index, greaterThanOrEqualTo(0), reason: line);
        return index;
      }

      final order = [
        at(grubenvCreateScript),
        at(kernelInstallConfigScript),
        at(bootloaderKernelInstallScript),
        at('chroot /mnt grub2-mkconfig -o /boot/grub2/grub.cfg'),
        at('$editenv set boot_success=1'),
        at('$editenv unset menu_auto_hide'),
        at('sh -c $grubenvCheck'),
        at('$editenv list'),
        at('efibootmgr'),
      ];
      expect(order, List.of(order)..sort());
      expect(order.toSet(), hasLength(order.length));
      expect(lines.where((c) => c.contains(' create')), hasLength(1));
    });

    test('a grubenv that cannot be created aborts before mkconfig', () async {
      final fake = FakeCommandRunner();
      mountResponses(fake);
      fake.addResponse('chroot', [
        '/mnt',
        'sh',
        '-c',
        grubenvCreateScript,
      ], exitCode: 1);
      expect(await run(fake), false);
      expect(
        commandLines(fake).any((c) => c.contains('grub2-mkconfig')),
        false,
      );
    });

    test('without install.conf no kernel is installed', () async {
      final fake = FakeCommandRunner();
      mountResponses(fake);
      fake.addResponse('chroot', [
        '/mnt',
        'sh',
        '-c',
        kernelInstallConfigScript,
      ], exitCode: 1);
      expect(await run(fake), false);
      expect(
        commandLines(fake).any((c) => c.contains('kernel-install add')),
        false,
      );
    });

    test('grubenv create script keeps a real file, replaces a link', () async {
      final root = Directory.systemTemp.createTempSync('ro-grubenv-').path;
      addTearDown(() => Directory(root).deleteSync(recursive: true));
      Directory('$root/boot/grub2').createSync(recursive: true);
      Directory('$root/bin').createSync();
      File('$root/bin/grub2-editenv').writeAsStringSync(
        '#!/bin/sh\n[ "\$2" = create ] && printf created > "\$1"\n',
      );
      Process.runSync('chmod', ['+x', '$root/bin/grub2-editenv']);
      Future<int> create() async => (await Process.run(
        'sh',
        [
          '-c',
          grubenvCreateScript.replaceAll('/boot/grub2', '$root/boot/grub2'),
        ],
        environment: {'PATH': '$root/bin:${Platform.environment['PATH']}'},
      )).exitCode;
      final env = File('$root/boot/grub2/grubenv');
      expect(await create(), 0);
      expect(env.readAsStringSync(), 'created');
      env.writeAsStringSync('kept');
      expect(await create(), 0);
      expect(env.readAsStringSync(), 'kept');
      env.deleteSync();
      File('$root/outside').writeAsStringSync('outside');
      Link(env.path).createSync('$root/outside');
      expect(await create(), 0);
      expect(FileSystemEntity.isLinkSync(env.path), false);
      expect(env.readAsStringSync(), 'created');
      expect(File('$root/outside').readAsStringSync(), 'outside');
      env.deleteSync();
      Directory(env.path).createSync();
      expect(await create(), isNot(0));
      Directory(env.path).deleteSync();
      File('$root/bin/grub2-editenv').writeAsStringSync('#!/bin/sh\nexit 1\n');
      expect(await create(), isNot(0));
    });

    test('grubenv file check: regular, 1024 bytes, GRUB header', () async {
      final root = Directory.systemTemp.createTempSync('ro-grubenv-').path;
      addTearDown(() => Directory(root).deleteSync(recursive: true));
      final env = File('$root/boot/grub2/grubenv');
      env.parent.createSync(recursive: true);
      Future<bool> valid() async =>
          (await Process.run('sh', [
            '-c',
            grubenvFileCheck.replaceAll('/mnt', root),
          ])).exitCode ==
          0;
      final good = '# GRUB Environment Block\nboot_success=1\n'.padRight(
        1024,
        '#',
      );
      env.writeAsStringSync(good);
      expect(await valid(), true);
      for (final bad in [
        '',
        good.substring(1),
        '$good#',
        '#${good.substring(0, 1023)}',
        '\x00' * 1024,
      ]) {
        env.writeAsStringSync(bad);
        expect(await valid(), false);
      }
      env.deleteSync();
      expect(await valid(), false);
      File('$root/real').writeAsStringSync(good);
      Link(env.path).createSync('$root/real');
      expect(await valid(), false);
    });

    test('lost ESP protection is noticed before the stub write', () async {
      Future<(bool, List<String>)> attempt(int failAt) async {
        final fake = FakeCommandRunner();
        mountResponses(fake);
        final result = await const BootloaderStage().execute(
          ReusedEspContext(fake, ProtectedSession(fake, failAt)),
        );
        return (result.success, commandLines(fake));
      }

      expect((await attempt(0)).$1, true);
      expect((await attempt(1)).$2, isEmpty);
      final (written, lines) = await attempt(2);
      expect(written, false);
      expect(
        lines.any((c) => c.contains('> /mnt/boot/efi/EFI/fedora/grub.cfg')),
        false,
      );
    });

    test('writes chainload script for retained systems', () async {
      final fake = FakeCommandRunner();
      mountResponses(fake, grubCfg: grubCfgFor([windows()]));
      expect(await run(fake, systems: [windows()]), true);
      final lines = commandLines(fake);
      final write = lines.indexWhere(
        (c) => c.contains('> /mnt/etc/grub.d/41_ro_other_systems'),
      );
      expect(write, greaterThanOrEqualTo(0));
      expect(lines[write], contains(renderOtherSystemsScript([windows()])));
      // The production heredoc, run by a real sh, writes the script verbatim.
      final dir = Directory.systemTemp.createTempSync('ro-41-write-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final command =
          fake.commandLog[fake.commandLog.indexWhere(
            (c) =>
                c.commandLine.contains('> /mnt/etc/grub.d/41_ro_other_systems'),
          )];
      final redirected = command.args[1].replaceAll(
        otherSystemsScriptPath,
        '${dir.path}/41',
      );
      expect((await Process.run('sh', ['-c', redirected])).exitCode, 0);
      expect(
        File('${dir.path}/41').readAsStringSync(),
        renderOtherSystemsScript([windows()]),
      );
      final chmod = lines.indexOf(
        'chmod 0755 /mnt/etc/grub.d/41_ro_other_systems',
      );
      expect(chmod, greaterThan(write));
      expect(
        lines.indexWhere((c) => c.contains('grub2-mkconfig')),
        greaterThan(chmod),
      );
      expect(
        lines.indexOf('cat /mnt/boot/grub2/grub.cfg'),
        greaterThan(lines.indexWhere((c) => c.contains('grub2-mkconfig'))),
      );
    });

    test('fails when grub.cfg lacks ro-os entry', () async {
      final fake = FakeCommandRunner();
      mountResponses(fake, grubCfg: grubCfgFor([]));
      expect(await run(fake, systems: [windows()]), false);
      expect(fake.wasCommandCalled('efibootmgr'), false);
    });

    test('fails when grub.cfg contains an os-prober entry', () async {
      final fake = FakeCommandRunner();
      mountResponses(
        fake,
        grubCfg:
            '### BEGIN /etc/grub.d/30_os-prober ###\n'
            "menuentry 'Windows Boot Manager' {\n}\n"
            '### END /etc/grub.d/30_os-prober ###\n',
      );
      expect(await run(fake), false);
      expect(fake.wasCommandCalled('efibootmgr'), false);
    });

    test('grub.cfg read failure fails', () async {
      final fake = FakeCommandRunner();
      fake.addResponse('cat', ['/mnt/boot/grub2/grub.cfg'], exitCode: 1);
      mountResponses(fake);
      expect(await run(fake), false);
    });

    test(
      'no retained systems removes stale script and verifies absence',
      () async {
        final fake = FakeCommandRunner();
        mountResponses(fake);
        expect(await run(fake), true);
        final lines = commandLines(fake);
        final rm = lines.indexOf('rm -f /mnt/etc/grub.d/41_ro_other_systems');
        expect(rm, greaterThanOrEqualTo(0));
        final absent = lines.indexWhere(
          (c) =>
              c.startsWith('sh -c') &&
              c.contains('! -e /mnt/etc/grub.d/41_ro_other_systems') &&
              c.contains('! -L /mnt/etc/grub.d/41_ro_other_systems'),
        );
        expect(absent, greaterThan(rm));
        expect(
          lines.any((c) => c.contains('> /mnt/etc/grub.d/41_ro_other_systems')),
          false,
        );
      },
    );

    test('stale script that cannot be removed fails', () async {
      final fake = FakeCommandRunner();
      mountResponses(fake);
      fake.addResponse('sh', [
        '-c',
        '[ ! -e /mnt/etc/grub.d/41_ro_other_systems ] && '
            '[ ! -L /mnt/etc/grub.d/41_ro_other_systems ]',
      ], exitCode: 1);
      expect(await run(fake), false);
      expect(
        commandLines(fake).any((c) => c.contains('grub2-mkconfig')),
        false,
      );
    });

    test('hidden menu with retained systems is refused', () async {
      final fake = FakeCommandRunner();
      mountResponses(fake);
      expect(await run(fake, systems: [windows()], hidden: true), false);
      expect(fake.wasCommandCalled('chroot'), false);
    });
  });

  group('leftover firmware entries', () {
    const guid = '22222222-2222-2222-2222-222222222222';
    List<String> entries(String text, {List<String> dirs = const ['ubuntu']}) =>
        leftoverBootEntries(
          text,
          espNumber: 1,
          espPartitionGuid: guid,
          directories: dirs,
        );
    String line(String number, String path) =>
        'Boot$number* entry $number\t$path\n';
    const hd = 'HD(1,GPT,$guid,0x800,0x100000)';

    test('both efibootmgr path styles and any letter case match', () {
      expect(
        entries(
          'BootOrder: 0003,0005\n'
          '${line('0003', '$hd/File(\\EFI\\ubuntu\\shimx64.efi)')}'
          '${line('0005', 'HD(1,GPT,${guid.toUpperCase()},0x800,0x100000)/\\EFI\\UBUNTU\\grubx64.efi')}'
          '${line('000A', 'PciRoot(0x0)/Pci(0x1d,0x0)/NVMe(0x1,00-00)/$hd/File(\\EFI\\Ubuntu\\shimx64.efi)')}',
        ),
        ['0003', '0005', '000A'],
      );
    });

    test('nothing else is ever selected', () {
      final text = [
        // Same folder on another ESP (GUID) or partition number.
        line(
          '0001',
          'HD(1,GPT,99999999-2222-2222-2222-222222222222,0x800,0x100000)'
              '/File(\\EFI\\ubuntu\\shimx64.efi)',
        ),
        line(
          '0002',
          'HD(2,GPT,$guid,0x800,0x100000)/File(\\EFI\\ubuntu\\x.efi)',
        ),
        // Other folders on this ESP, a prefix, a nested match, no EFI root.
        line('0004', '$hd/File(\\EFI\\Microsoft\\Boot\\bootmgfw.efi)'),
        line('0006', '$hd/File(\\EFI\\ubuntu2\\shimx64.efi)'),
        line('0007', '$hd/File(\\EFI\\debian\\ubuntu\\shimx64.efi)'),
        line('0008', '$hd/File(\\ubuntu\\shimx64.efi)'),
        // No file below the folder, no disk node, two disk nodes, no tab.
        line('0009', '$hd/File(\\EFI\\ubuntu)'),
        line('000B', 'PciRoot(0x0)/Pci(0x2,0x0)/MAC(525400123456,1)'),
        line('000C', '$hd/$hd/File(\\EFI\\ubuntu\\shimx64.efi)'),
        'Boot000D* ubuntu $hd/File(\\EFI\\ubuntu\\shimx64.efi)\n',
        // A matching path in the entry name only; not a Boot line at all.
        'Boot000E* $hd/File(\\EFI\\ubuntu\\x.efi)\tVenHw(1234)\n',
        'BootCurrent: $hd/File(\\EFI\\ubuntu\\shimx64.efi)\n',
      ].join();
      expect(entries(text), isEmpty);
      expect(
        entries(
          line('0003', '$hd/File(\\EFI\\ubuntu\\shimx64.efi)'),
          dirs: const [],
        ),
        isEmpty,
      );
    });
  });

  group('Ro-ASD firmware entry', () {
    const guid = '33333333-4444-4555-8666-777777777777';
    const hd = 'HD(1,GPT,$guid,0x800,0x12c000)';
    String entry(String number, String label, String path) =>
        'Boot$number* $label\t$path\n      dp: 04 01 2a 00 / 7f ff 04 00\n';
    final shim = '$hd/\\EFI\\fedora\\shimx64.efi';
    final before = [
      'BootCurrent: 0001\nTimeout: 0 seconds\nBootOrder: 0003,0004,0001\n',
      entry('0001', 'UEFI QEMU DVD-ROM QM00001 ', 'PciRoot(0x0)/Pci(0x1,0x1)'),
      entry('0003', 'Fedora', shim),
      entry(
        '0004',
        'Windows Boot Manager',
        '$hd/\\EFI\\Microsoft\\Boot\\bootmgfw.efi57494e444f5753000100',
      ),
    ].join();
    final after =
        '$before${entry('0005', 'Ro-ASD', shim)}'
        'BootOrder: 0005,0003,0004,0001\n';

    test('the entry efibootmgr -c created is found', () {
      expect(createdRoAsdEntry(before, after, espNumber: 1), '0005');
      // File() path style, lower-case number and GUID case do not matter.
      expect(
        createdRoAsdEntry(
          '',
          entry(
            '000a',
            'Ro-ASD',
            'HD(1,GPT,${guid.toUpperCase()},0x800,0x1)'
                '/File(\\EFI\\FEDORA\\SHIMX64.EFI)',
          ),
          espNumber: 1,
        ),
        '000A',
      );
    });

    test('no created entry unless exactly one new Ro-ASD on this ESP', () {
      for (final text in [
        before, // nothing new
        '$before${entry('0005', 'Fedora', shim)}', // other label
        '$before${entry('0005', 'Ro-ASD ', shim)}', // not exactly the label
        '$before${entry('0005', 'Ro-ASD', shim.replaceFirst('HD(1', 'HD(2'))}',
        '$before${entry('0005', 'Ro-ASD', '$shim 00')}', // load options
        '$before${entry('0005', 'Ro-ASD', shim.replaceFirst('shimx64', 'grubx64'))}',
        '$before${entry('0005', 'Ro-ASD', shim)}${entry('0006', 'Ro-ASD', shim)}',
      ]) {
        expect(createdRoAsdEntry(before, text, espNumber: 1), isNull);
      }
    });

    test('older Fedora and Ro-ASD entries of the same shim are superseded', () {
      final text = [
        after,
        entry('0007', 'Ro-ASD', shim), // an earlier install
        entry('0008', 'fedora linux', '$hd/File(\\EFI\\Fedora\\shimx64.EFI)'),
        'Boot0009  Fedora\t$shim\n', // inactive
        // The same disk reached through a full device path.
        entry('000A', 'Fedora', 'PciRoot(0x0)/Pci(0x4,0x0)/$shim'),
      ].join();
      expect(supersededBootEntries(text, created: '0005'), [
        '0003',
        '0007',
        '0008',
        '0009',
        '000A',
      ]);
    });

    test('nothing else is ever superseded', () {
      const otherGuid = '99999999-4444-4555-8666-777777777777';
      final text = [
        entry('0005', 'Ro-ASD', shim),
        // Another ESP (GUID, partition), another file or folder.
        entry('0010', 'Fedora', shim.replaceFirst(guid, otherGuid)),
        entry('0011', 'Fedora', shim.replaceFirst('HD(1', 'HD(2')),
        // The same GUID with another start or size (a cloned disk), and a
        // label holding a tab, so where it ends is unclear.
        entry('001D', 'Fedora', shim.replaceFirst('0x800,', '0x1000,')),
        entry('001E', 'Fedora', shim.replaceFirst('0x12c000', '0x12d000')),
        entry('001F', 'Fedora', 'x\tPciRoot(0x0)/Pci(0x4,0x0)/$shim'),
        entry('0012', 'Fedora', '$hd/\\EFI\\fedora\\grubx64.efi'),
        entry('0013', 'Fedora', '$hd/\\EFI\\fedora2\\shimx64.efi'),
        entry('0014', 'Fedora', '$hd/\\EFI\\BOOT\\BOOTX64.EFI'),
        // Other labels on the very same loader, load options, two disks.
        entry('0015', 'Ubuntu', shim),
        entry('0016', 'Fedora (rescue)', shim),
        entry('0017', 'Fedora', '${shim}2d0076'),
        entry('0018', 'Fedora', '$hd/$shim'),
        // No tab, no disk node, the path only in the label.
        'Boot0019* Fedora $shim\n',
        entry('001A', 'Fedora', 'PciRoot(0x0)/Pci(0x2,0x0)/MAC(5254,1)'),
        'Boot001B* $shim\tVenHw(1234)\n',
        'BootCurrent: 0005\n',
        entry('001C', 'Windows Boot Manager', '$hd/\\EFI\\Microsoft\\x.efi'),
      ].join();
      expect(supersededBootEntries(text, created: '0005'), isEmpty);
      // The reference itself must be one well-formed Ro-ASD shim entry.
      expect(supersededBootEntries(after, created: '0009'), isEmpty);
      expect(
        supersededBootEntries(
          '$after${entry('0005', 'Ro-ASD', shim)}',
          created: '0005',
        ),
        isEmpty, // listed twice: unclear, so nothing
      );
      expect(
        supersededBootEntries(
          entry('0005', 'Ro-ASD', 'VenHw(1)') + entry('0003', 'Fedora', shim),
          created: '0005',
        ),
        isEmpty,
      );
    });

    StageContext context(FakeCommandRunner fake, List<String> logs) =>
        StageContext(
          state: {'selectedDisk': '/dev/sda'},
          log: logs.add,
          onProgress: (_, _) {},
          commandRunner: fake,
          runCmd:
              (
                cmd,
                args,
                onLog, {
                bool isMock = false,
                List<int> allowedExitCodes = const [0],
              }) async {
                final result = await fake.run(cmd, args);
                return result.started &&
                    allowedExitCodes.contains(result.exitCode);
              },
        );

    test(
      'stage deletes the superseded entry only after creating its own',
      () async {
        final fake = FakeCommandRunner();
        mountResponses(fake);
        fake.addResponse('efibootmgr', ['-v'], stdout: before);
        fake.addResponse('efibootmgr', ['-v'], stdout: after);
        final logs = <String>[];
        final result = await const BootloaderStage().execute(
          context(fake, logs),
        );
        expect(result.success, true, reason: logs.join('\n'));
        final lines = fake.commandLog
            .where((c) => c.command == 'efibootmgr')
            .map((c) => c.args.join(' '))
            .toList();
        expect(lines, ['-v', createArgs.join(' '), '-v', '-b 0003 -B']);
      },
    );

    for (final fault in ['before', 'after', 'unchanged', 'delete']) {
      test('$fault: never fatal, deletes nothing unproven', () async {
        final fake = FakeCommandRunner();
        mountResponses(fake);
        fake.addResponse(
          'efibootmgr',
          ['-v'],
          stdout: before,
          exitCode: fault == 'before' ? 1 : 0,
        );
        fake.addResponse(
          'efibootmgr',
          ['-v'],
          stdout: fault == 'unchanged' ? before : after,
          exitCode: fault == 'after' ? 1 : 0,
        );
        if (fault == 'delete') {
          fake.addResponse('efibootmgr', ['-b', '0003', '-B'], exitCode: 1);
        }
        final logs = <String>[];
        final result = await const BootloaderStage().execute(
          context(fake, logs),
        );
        expect(result.success, true);
        expect(fake.wasCalledWith('efibootmgr', createArgs), true);
        expect(
          fake.commandLog.where(
            (c) => c.command == 'efibootmgr' && c.args.contains('-B'),
          ),
          hasLength(fault == 'delete' ? 1 : 0),
        );
        expect(logs.join('\n'), contains('UYARI'));
      });
    }

    test(
      'the fallback CSV is rewritten after the stub, before NVRAM',
      () async {
        final fake = FakeCommandRunner();
        mountResponses(fake);
        expect(
          (await const BootloaderStage().execute(
            makeContext({}, fake),
          )).success,
          true,
        );
        final lines = fake.commandLog.map((c) => c.commandLine).toList();
        final csv = fake.commandLog.indexWhere(
          (c) => c.args.contains(fallbackCsvScript('/mnt/boot/efi/EFI/fedora')),
        );
        expect(
          csv,
          greaterThan(
            lines.indexWhere((c) => c.contains('EFI/fedora/grub.cfg <<')),
          ),
        );
        expect(
          csv,
          lessThan(lines.indexWhere((c) => c.startsWith('efibootmgr'))),
        );
      },
    );

    test(
      'a CSV that cannot be written is a warning, the entry is still made',
      () async {
        final fake = FakeCommandRunner();
        mountResponses(fake);
        fake.addResponse('sh', [
          '-c',
          fallbackCsvScript('/mnt/boot/efi/EFI/fedora'),
        ], exitCode: 1);
        final logs = <String>[];
        final ctx = makeContext({}, fake);
        final result = await const BootloaderStage().execute(
          StageContext(
            state: ctx.state,
            log: logs.add,
            onProgress: (_, _) {},
            commandRunner: fake,
            runCmd: ctx.runCmd,
          ),
        );
        expect(result.success, true);
        expect(logs.join('\n'), contains('UYARI: EFI BOOTX64.CSV'));
        expect(fake.wasCalledWith('efibootmgr', createArgs), true);
      },
    );

    test('CSV script writes UCS-2 LE with BOM, replacing the stock file', () {
      final dir = Directory.systemTemp.createTempSync('ro-csv-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final target = File('${dir.path}/BOOTX64.CSV')
        ..writeAsBytesSync([0xFF, 0xFE, 0x46, 0x00]);
      final run = Process.runSync('sh', ['-c', fallbackCsvScript(dir.path)]);
      expect(run.exitCode, 0, reason: '${run.stderr}');
      final bytes = target.readAsBytesSync();
      expect(bytes, fallbackCsvBytes());
      expect(bytes.take(2), [0xFF, 0xFE]);
      final units = [
        for (var i = 2; i < bytes.length; i += 2) bytes[i] | bytes[i + 1] << 8,
      ];
      expect(
        String.fromCharCodes(units),
        'shimx64.efi,Ro-ASD,,This is the boot entry for Ro-ASD\n',
      );
      expect(dir.listSync().map((e) => e.path.split('/').last), [
        'BOOTX64.CSV',
      ]);
    });
  });

  group('Ro GRUB theme script (issue #97)', () {
    late String root;
    setUp(() {
      root = Directory.systemTemp.createTempSync('ro-grub-theme-').path;
      Directory('$root/etc/default').createSync(recursive: true);
      Directory('$root/boot/grub2').createSync(recursive: true);
      File(
        '$root/etc/default/grub',
      ).writeAsStringSync('GRUB_TIMEOUT=5\nGRUB_TERMINAL_OUTPUT="console"\n');
    });
    tearDown(() => Directory(root).deleteSync(recursive: true));

    Future<ProcessResult> apply() => Process.run('sh', [
      '-c',
      grubThemeScript,
      'sh',
      root,
      roGrubThemeBegin,
      roGrubThemeEnd,
    ]);

    // What grub2-mkconfig reads: /etc/default/grub is sourced by sh.
    String sourced(String name) =>
        (Process.runSync('sh', [
              '-c',
              '. "\$1"; printf %s "\$$name"',
              'sh',
              '$root/etc/default/grub',
            ]).stdout
            as String);

    void addTheme() {
      final dir = Directory('$root/usr/share/grub/themes/ro/icons')
        ..createSync(recursive: true);
      File(
        '${dir.parent.path}/theme.txt',
      ).writeAsStringSync('title-text: ""\n');
      File('${dir.path}/ro.png').writeAsStringSync('png');
    }

    test('without the theme the menu stays plain', () async {
      final result = await apply();
      expect(result.exitCode, 0);
      expect(Directory('$root/boot/grub2/themes/ro').existsSync(), false);
      expect(sourced('GRUB_TERMINAL_OUTPUT'), 'console');
      expect(sourced('GRUB_THEME'), '');
    });

    test('the theme is copied to /boot and selected in a ro-grub-theme '
        'block, without touching the menu hiding', () async {
      addTheme();
      final result = await apply();
      expect(result.exitCode, 0);
      expect(File('$root/boot/grub2/themes/ro/theme.txt').existsSync(), true);
      expect(
        File('$root/boot/grub2/themes/ro/icons/ro.png').existsSync(),
        true,
      );
      expect(sourced('GRUB_TERMINAL_OUTPUT'), 'gfxterm');
      expect(sourced('GRUB_THEME'), '/boot/grub2/themes/ro/theme.txt');
      final text = File('$root/etc/default/grub').readAsStringSync();
      // ro-grub-theme finds (status) and removes (disable) exactly this block.
      expect(
        text.split('\n'),
        containsAllInOrder([
          roGrubThemeBegin,
          'GRUB_THEME="/boot/grub2/themes/ro/theme.txt"',
          'GRUB_TERMINAL_OUTPUT="gfxterm"',
          roGrubThemeEnd,
        ]),
      );
      expect(text, isNot(contains('GRUB_TIMEOUT_STYLE')));
      expect(text, isNot(contains('menu_auto_hide')));
    });

    test('a stale copy is replaced', () async {
      addTheme();
      Directory('$root/boot/grub2/themes/ro').createSync(recursive: true);
      File('$root/boot/grub2/themes/ro/old.png').writeAsStringSync('old');
      expect((await apply()).exitCode, 0);
      expect(File('$root/boot/grub2/themes/ro/old.png').existsSync(), false);
      expect(File('$root/boot/grub2/themes/ro/theme.txt').existsSync(), true);
    });

    test(
      'a copy that fails leaves the plain menu and no partial copy',
      () async {
        addTheme();
        // /boot/grub2/themes is a file: the copy cannot happen.
        File('$root/boot/grub2/themes').writeAsStringSync('not a directory');
        final result = await apply();
        expect(result.exitCode, 0);
        expect(result.stdout, contains('UYARI'));
        expect(sourced('GRUB_TERMINAL_OUTPUT'), 'console');
        expect(sourced('GRUB_THEME'), '');
      },
    );

    test('the markers are ro-grub-theme\'s', () {
      expect(
        roGrubThemeBegin,
        '# BEGIN ro-theme (ro-grub-theme tarafından yönetilir; '
        'kaldırmak için: ro-grub-theme disable)',
      );
      expect(roGrubThemeEnd, '# END ro-theme');
    });
  });
}
