import 'dart:io';

import 'package:test/test.dart';
import 'package:ro_installer/models/detected_systems.dart';
import 'package:ro_installer/services/fake_command_runner.dart';
import 'package:ro_installer/services/install_stages/bootloader_stage.dart';
import 'package:ro_installer/services/install_stages/other_systems_menu.dart';
import 'package:ro_installer/services/install_stages/post_install_validation_stage.dart';
import 'package:ro_installer/services/install_stages/stage_context.dart';

StageContext makeContext(
  Map<String, dynamic> state,
  FakeCommandRunner runner, {
  List<DetectedSystem> retainedSystems = const [],
  bool bootMenuHidden = false,
}) {
  return StageContext(
    state: state,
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

void mountResponses(
  FakeCommandRunner fake, {
  String esp = '/dev/sda1',
  String root = 'btrfs   /root',
  int bootExit = 1,
  String grubenv =
      'env_block=512+1\nblsdir=/root/boot/loader/entries\nboot_success=1\n',
  String grubCfg = '',
}) {
  fake.addResponse('findmnt', [
    '-rn',
    '-o',
    'FSTYPE,FSROOT',
    '--mountpoint',
    '/mnt',
  ], stdout: root);
  fake.addResponse('findmnt', [
    '-rn',
    '--mountpoint',
    '/mnt/boot',
  ], exitCode: bootExit);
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

const grubenvListArgs = [
  '/mnt',
  'grub2-editenv',
  '/boot/grub2/grubenv',
  'list',
];
const grubenvRegularFileCheck =
    '[ -f /mnt/boot/grub2/grubenv ] && [ ! -L /mnt/boot/grub2/grubenv ]';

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

  Future<ProcessResult> run(String script, {String failTool = ''}) {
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
      },
    );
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
    test('standard cmdline, root GRUB prefix and boot ordering', () async {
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
        contains('search --no-floppy --fs-uuid --set=dev root-uuid-1234'),
      );
      expect(stub, contains(r'set prefix=($dev)/root/boot/grub2'));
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
      '/dev/nvme0n1p2': ['/dev/nvme0n1', '2'],
      '/dev/mmcblk0p3': ['/dev/mmcblk0', '3'],
    }.entries) {
      test('UEFI parsing ${entry.key}', () async {
        final fake = FakeCommandRunner();
        mountResponses(fake, esp: entry.key);
        expect(
          (await const BootloaderStage().execute(
            makeContext({}, fake),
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
    test('separate boot fails closed', () async {
      final fake = FakeCommandRunner();
      mountResponses(fake, bootExit: 0);
      expect(
        (await const BootloaderStage().execute(makeContext({}, fake))).success,
        false,
      );
      expect(fake.wasCommandCalled('chroot'), false);
    });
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
      fake.addResponseForCommand('efibootmgr', exitCode: 1);
      expect(
        (await const BootloaderStage().execute(makeContext({}, fake))).success,
        false,
      );
    });
    for (final args in [
      ['-rn', '-o', 'FSTYPE,FSROOT', '--mountpoint', '/mnt'],
      ['-rn', '--mountpoint', '/mnt/boot'],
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
      mountResponses(
        fake,
        grubenv:
            'env_block=512+1\nblsdir=/root/boot/loader/entries\nmenu_auto_hide=1\nboot_success=1\n',
      );
      expect(await run(fake, hidden: true), true);
      final lines = commandLines(fake);
      const env = 'chroot /mnt grub2-editenv /boot/grub2/grubenv';
      final check = lines.indexOf('sh -c $grubenvRegularFileCheck');
      final success = lines.indexOf('$env set boot_success=1');
      final hide = lines.indexOf('$env set menu_auto_hide=1');
      final list = lines.indexOf('$env list');
      expect(
        lines.any((c) => c.contains('grub2-editenv') && c.endsWith(' create')),
        false,
      );
      expect(lines.contains('$env unset menu_auto_hide'), false);
      expect(check, greaterThanOrEqualTo(0));
      expect(success, greaterThan(check));
      expect(hide, greaterThan(check));
      expect(list, greaterThan(hide));
      expect(list, greaterThan(success));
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
      expect(
        joined,
        contains('grub2-editenv /boot/grub2/grubenv set boot_success=1'),
      );
      expect(joined, isNot(contains('menu_auto_hide=')));
      expect(
        commandLines(fake),
        contains(
          'chroot /mnt grub2-editenv /boot/grub2/grubenv unset menu_auto_hide',
        ),
      );
    });

    test(
      'grubenv missing after mkconfig fails with specific message',
      () async {
        final fake = FakeCommandRunner();
        fake.addResponse('sh', ['-c', grubenvRegularFileCheck], exitCode: 1);
        mountResponses(fake);
        final logs = <String>[];
        final ctx = StageContext(
          state: {},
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
        expect(result.message, contains('grub2-mkconfig'));
        expect(result.message, contains('grubenv'));
        expect(
          commandLines(
            fake,
          ).any((c) => c.startsWith('chroot /mnt grub2-editenv')),
          false,
        );
        expect(fake.wasCommandCalled('efibootmgr'), false);
      },
    );

    for (final entry in {
      'visible env carries menu_auto_hide': (
        false,
        'env_block=512+1\nblsdir=/root/boot/loader/entries\nmenu_auto_hide=1\nboot_success=1\n',
      ),
      'hidden env lacks menu_auto_hide': (
        true,
        'env_block=512+1\nblsdir=/root/boot/loader/entries\nboot_success=1\n',
      ),
      'missing boot_success': (
        false,
        'env_block=512+1\nblsdir=/root/boot/loader/entries\n',
      ),
      'unsafe saved_entry': (
        false,
        'env_block=512+1\nblsdir=/root/boot/loader/entries\nboot_success=1\nsaved_entry=a b\n',
      ),
      'boot_success wrong value': (
        false,
        'env_block=512+1\nblsdir=/root/boot/loader/entries\nboot_success=0\n',
      ),
      'env_block without count': (
        false,
        'env_block=512\nblsdir=/root/boot/loader/entries\nboot_success=1\n',
      ),
      'env_block non-numeric': (
        false,
        'env_block=a+1\nblsdir=/root/boot/loader/entries\nboot_success=1\n',
      ),
      'env_block zero count': (
        false,
        'env_block=512+0\nblsdir=/root/boot/loader/entries\nboot_success=1\n',
      ),
      'missing blsdir': (false, 'env_block=512+1\nboot_success=1\n'),
      'wrong blsdir': (
        false,
        'env_block=512+1\nblsdir=/boot/loader/entries\nboot_success=1\n',
      ),
      'unknown key': (
        false,
        'env_block=512+1\nblsdir=/root/boot/loader/entries\nboot_success=1\nfoo=bar\n',
      ),
      'env_block twice': (
        false,
        'env_block=512+1\nblsdir=/root/boot/loader/entries\nenv_block=1024+1\nboot_success=1\n',
      ),
      'env_block trailing junk': (false, 'env_block=512+1 x\nboot_success=1\n'),
    }.entries) {
      test('grubenv list mismatch fails: ${entry.key}', () async {
        final fake = FakeCommandRunner();
        mountResponses(fake, grubenv: entry.value.$2);
        expect(await run(fake, hidden: entry.value.$1), false);
        expect(fake.wasCommandCalled('efibootmgr'), false);
      });
    }

    test(
      'grubenv without btrfs env_block fails with specific message',
      () async {
        final fake = FakeCommandRunner();
        mountResponses(fake, grubenv: 'boot_success=1\n');
        final logs = <String>[];
        final ctx = StageContext(
          state: {},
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
        expect(result.message, grubenvNoEnvBlockMessage);
        expect(
          grubenvNoEnvBlockMessage,
          'grubenv has no btrfs env_block; GRUB could not persist boot state',
        );
        expect(fake.wasCommandCalled('efibootmgr'), false);
      },
    );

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

    test('stub prefix points to the btrfs root subvolume', () async {
      final fake = FakeCommandRunner();
      mountResponses(fake);
      expect(await run(fake), true);
      final stub = commandLines(
        fake,
      ).singleWhere((c) => c.contains('> /mnt/boot/efi/EFI/fedora/grub.cfg'));
      expect(
        stub,
        contains(
          "cat > /mnt/boot/efi/EFI/fedora/grub.cfg << 'EOF'\n"
          'search --no-floppy --fs-uuid --set=dev root-uuid-1234\n'
          r'set prefix=($dev)/root/boot/grub2'
          '\n\n'
          'export prefix\n'
          r'configfile $prefix/grub.cfg'
          '\nEOF',
        ),
      );
      expect(stub, isNot(contains('EFI/fedora\n')));
      expect(stub.split('\n').where((l) => l.isNotEmpty).length, 6);
    });

    test('grubenv is a real file on btrfs, never on the ESP', () async {
      final fake = FakeCommandRunner();
      mountResponses(fake);
      expect(await run(fake), true);
      final lines = commandLines(fake);
      final joined = lines.join('\n');
      expect(joined, isNot(contains('EFI/fedora/grubenv')));
      expect(lines.any((c) => c.startsWith('ln ')), false);
      expect(lines.any((c) => c.startsWith('readlink ')), false);
      expect(joined, isNot(contains('rm -f /mnt/boot/grub2/grubenv')));
      final check = lines.indexOf('sh -c $grubenvRegularFileCheck');
      expect(
        check,
        greaterThan(lines.indexWhere((c) => c.contains('grub2-mkconfig'))),
      );
      expect(
        lines.indexOf(
          'chroot /mnt grub2-editenv /boot/grub2/grubenv set boot_success=1',
        ),
        greaterThan(check),
      );
      expect(
        lines.indexOf('chroot /mnt grub2-editenv /boot/grub2/grubenv list'),
        greaterThan(check),
      );
    });

    test('grubenv that is not a regular file fails', () async {
      final fake = FakeCommandRunner();
      fake.addResponse('sh', ['-c', grubenvRegularFileCheck], exitCode: 1);
      mountResponses(fake);
      expect(await run(fake), false);
      expect(fake.wasCommandCalled('efibootmgr'), false);
    });

    test('grubenv is written after grub2-mkconfig', () async {
      final fake = FakeCommandRunner();
      mountResponses(fake);
      expect(await run(fake), true);
      final lines = commandLines(fake);
      expect(
        lines.any(
          (c) => c.endsWith('grub2-editenv /boot/grub2/grubenv create'),
        ),
        false,
      );
      expect(
        lines.indexOf(
          'chroot /mnt grub2-editenv /boot/grub2/grubenv set boot_success=1',
        ),
        greaterThan(lines.indexWhere((c) => c.contains('grub2-mkconfig'))),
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
}
