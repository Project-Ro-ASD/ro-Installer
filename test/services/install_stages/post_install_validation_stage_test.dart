import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:ro_installer/models/detected_systems.dart';
import 'package:ro_installer/models/installer_handoff.dart';
import 'package:ro_installer/services/fake_command_runner.dart';
import 'package:ro_installer/services/install_stages/bootloader_stage.dart'
    show
        bootDirectoryInRootCheck,
        grubenvFileCheck,
        grubenvListProblem,
        manualV2XfsDracutConf,
        manualV2XfsDracutLine;
import 'package:ro_installer/services/install_stages/kernel_install_config.dart';
import 'package:ro_installer/services/install_stages/other_systems_menu.dart';
import 'package:ro_installer/services/install_stages/post_install_validation_stage.dart';
import 'package:ro_installer/services/install_stages/stage_context.dart';

const rootUuid = '11111111-2222-3333-4444-555555555555';
const bootUuid = '99999999-2222-3333-4444-555555555555';
const bootSource = '/dev/vda2';
const efiUuid = 'ABCD-1234';
const fedoraBlsVersion = '7.2.8-200.fc44.x86_64';
const fedoraBlsEntry = 'boot/loader/entries/arbitrary-$fedoraBlsVersion.conf';
const cleanupPaths = [
  '/usr/bin/ro-installer',
  '/usr/bin/ro_installer',
  '/usr/libexec/ro-installer-launcher.sh',
  '/usr/libexec/ro-installer-helper',
  '/usr/libexec/ro-installer-backend',
  '/usr/libexec/ro-installer-session',
  '/usr/libexec/ro-installer-export',
  '/usr/libexec/ro_installer_records.py',
  '/usr/libexec/ro-installer-observability.json',
  '/usr/lib64/ro-installer',
  '/usr/lib/ro-installer',
  '/usr/share/applications/ro-installer.desktop',
  '/etc/xdg/autostart/ro-installer-live-icon.desktop',
  '/usr/libexec/ro-installer-live-icon',
  '/usr/share/polkit-1/actions/org.roasd.installer.helper.policy',
  '/usr/share/polkit-1/actions/org.roasd.installer.policy',
  '/etc/polkit-1/rules.d/49-ro-installer-live.rules',
  '/etc/sudoers.d/ro-installer-live',
];
const noLiveUser =
    r'status=0; getent passwd liveuser >/dev/null || status=$?; [ "$status" -eq 2 ]';

StageContext context(
  FakeCommandRunner runner, {
  Map<String, dynamic>? state,
  List<String>? logs,
  List<DetectedSystem> retained = const [],
  bool hidden = false,
}) {
  return StageContext(
    retainedSystems: retained,
    bootMenuHidden: hidden,
    state: {'selectedDisk': '/dev/vda', ...?state},
    commandRunner: runner,
    log: (message) => logs?.add(message),
    onProgress: (_, _) {},
    runCmd:
        (
          cmd,
          args,
          log, {
          bool isMock = false,
          List<int> allowedExitCodes = const [0],
        }) async {
          final result = await runner.run(cmd, args);
          return result.started && allowedExitCodes.contains(result.exitCode);
        },
  );
}

const blsEntriesCheck =
    'for f in /mnt/boot/loader/entries/*.conf; do '
    '[ -f "\$f" ] && [ ! -L "\$f" ] && exit 0; done; exit 1';
const grubenvList = ['/mnt', 'grub2-editenv', '-', 'list'];
const otherScript = '/mnt/etc/grub.d/41_ro_other_systems';
const winGuid = '11111111-2222-3333-4444-555555555555';
const otherGuid = '66666666-7777-8888-9999-aaaaaaaaaaaa';

DetectedSystem system({
  String label = 'Windows',
  String guid = winGuid,
  String esp = 'ABCD-1234',
}) => DetectedSystem.fromJson({
  'kind': 'windows',
  'label': label,
  'disk': '/dev/nvme0n1',
  'partitionNumber': 1,
  'partitionGuid': guid,
  'espUuid': esp,
  'loaderPath': '/EFI/Microsoft/Boot/bootmgfw.efi',
});

/// `grub2-editenv - list` output of a grubenv on an ext4 /boot.
String grubenvText({bool hidden = false, String extra = ''}) =>
    'boot_success=1\n'
    '${hidden ? 'menu_auto_hide=1\n' : ''}$extra';

/// Registers the final boot-menu state of a healthy target. Each override
/// breaks exactly one aspect so every failure kind can be exercised alone.
void bootMenuResponses(
  FakeCommandRunner fake, {
  List<DetectedSystem> retained = const [],
  bool hidden = false,
  bool envIsRegularFile = true,
  bool blsEntryExists = true,
  String? env,
  bool? scriptExists,
  String mode = '755',
  String? script,
  String defaults = 'GRUB_TIMEOUT=5\nGRUB_DISABLE_OS_PROBER=true\n',
  String? cfg,
  bool envReadable = true,
}) {
  fake.addResponse('sh', [
    '-c',
    grubenvFileCheck,
  ], exitCode: envIsRegularFile ? 0 : 1);
  fake.addResponse('sh', [
    '-c',
    blsEntriesCheck,
  ], exitCode: blsEntryExists ? 0 : 1);
  if (retained.isEmpty) {
    fake.addResponse('sh', [
      '-c',
      '[ ! -e $otherScript ] && [ ! -L $otherScript ]',
    ], exitCode: (scriptExists ?? false) ? 1 : 0);
  } else {
    fake.addResponse('test', [
      '-f',
      otherScript,
    ], exitCode: (scriptExists ?? true) ? 0 : 1);
  }
  fake.addResponse(
    'chroot',
    grubenvList,
    stdout: env ?? grubenvText(hidden: hidden),
    exitCode: envReadable ? 0 : 1,
  );
  if (retained.isNotEmpty) {
    fake.addResponse('stat', ['-c', '%a', otherScript], stdout: '$mode\n');
    fake.addResponse('cat', [
      otherScript,
    ], stdout: script ?? renderOtherSystemsScript(retained));
  }
  fake.addResponse('cat', ['/mnt/etc/default/grub'], stdout: defaults);
  fake.addResponse(
    'cat',
    ['/mnt/boot/grub2/grub.cfg'],
    stdout:
        cfg ??
        'insmod blscfg\nblscfg\n'
            '### BEGIN /etc/grub.d/30_os-prober ###\n'
            '### END /etc/grub.d/30_os-prober ###\n'
            '${retained.isEmpty ? '' : renderOtherSystemsScript(retained)}',
  );
}

FakeCommandRunner healthyRunner({
  FakeCommandRunner? runner,
  bool bootMenu = true,
  List<DetectedSystem> retained = const [],
  bool hidden = false,
}) {
  final fake = runner ?? FakeCommandRunner(defaultSuccess: false);
  if (bootMenu) {
    bootMenuResponses(fake, retained: retained, hidden: hidden);
  }
  fake.addResponse('test', ['-f', '/mnt/etc/fstab']);
  fake.addResponse('cat', [
    '/mnt$installerSeedPath',
  ], stdout: jsonEncode(installerSeed('tr')));
  fake.addResponse('cat', [
    '/mnt$installMetadataPath',
  ], stdout: jsonEncode(installMetadata()));
  fake.addResponse('sh', ['-c', postInstallMachineIdentityValidationScript]);
  fake.addResponse('chroot', [
    '/mnt',
    'sh',
    '-c',
    postInstallInstallerRemovalValidationScript,
  ]);
  for (final path in cleanupPaths) {
    fake.addResponse('test', ['!', '-e', '/mnt$path']);
    fake.addResponse('test', ['!', '-L', '/mnt$path']);
  }
  fake.addResponse('chroot', ['/mnt', 'sh', '-c', noLiveUser]);
  fake.addResponse('sh', ['-c', postInstallLiveStateValidationScript]);
  fake.addResponse('sh', ['-c', postInstallNoLiveUserSddmValidationScript]);
  fake.addResponse('chroot', [
    '/mnt',
    'bash',
    '-c',
    postInstallPlasmaLauncherValidationScript,
  ]);
  fake.addResponse('findmnt', ['--verify', '--tab-file', '/mnt/etc/fstab']);
  fake.addResponse('findmnt', [
    '-rn',
    '-o',
    'UUID',
    '--mountpoint',
    '/mnt',
  ], stdout: rootUuid);
  fake.addResponse('findmnt', [
    '-rn',
    '-o',
    'UUID',
    '--mountpoint',
    '/mnt/boot',
  ], stdout: bootUuid);
  fake.addResponse('findmnt', [
    '-rn',
    '-o',
    'UUID',
    '--mountpoint',
    '/mnt/boot/efi',
  ], stdout: efiUuid);
  fake.addResponse('sh', [
    '-c',
    postInstallStandardStorageValidationScript,
    'storage-validation',
    rootUuid,
    bootUuid,
    efiUuid,
    bootSource,
  ]);
  fake.addResponse('chroot', [
    '/mnt',
    'sh',
    '-c',
    postInstallKernelImageValidationScript,
  ]);
  fake.addResponse('chroot', [
    '/mnt',
    'sh',
    '-c',
    postInstallBlsValidationScript,
    'bls-validation',
    rootUuid,
  ]);
  fake.addResponse('chroot', [
    '/mnt',
    'sh',
    '-c',
    postInstallKernelInstallConfigValidationScript,
  ]);
  fake.addResponse('sh', ['-c', postInstallNoGpuDebugArgsValidationScript]);
  for (final binary in ['shimx64.efi', 'grubx64.efi']) {
    fake.addResponse('test', ['-s', '/mnt/boot/efi/EFI/fedora/$binary']);
  }
  fake.addResponse('sh', [
    '-c',
    postInstallGrubStubValidationScript,
    'grub-validation',
    bootUuid,
  ]);
  return fake;
}

/// Execute the production validators in a temporary filesystem. Target paths
/// are redirected; findmnt and RPM are fixture executables with real exit codes.
class TechnicalTarget {
  final Directory root = Directory.systemTemp.createTempSync('pr07-target-');
  TechnicalTarget() {
    for (final path in [
      'usr/lib/modules',
      'boot/loader/entries',
      'boot/grub2',
      'boot/efi/EFI/fedora',
      'etc/kernel',
      'var/lib/dbus',
      'bin',
    ]) {
      Directory('${root.path}/$path').createSync(recursive: true);
    }
    Link('${root.path}/lib').createSync('usr/lib');
    write('etc/machine-id', '1234567890abcdef1234567890abcdef\n');
    Link('${root.path}/var/lib/dbus/machine-id').createSync('/etc/machine-id');
    write('live-machine-id', 'abcdef1234567890abcdef123456789012\n');
    write(
      'etc/kernel/cmdline',
      'root=UUID=$rootUuid ro rootflags=subvol=root rhgb quiet\n',
    );
    write(
      'etc/fstab',
      [
        for (final entry in layout.entries)
          'UUID=$rootUuid ${entry.value} btrfs defaults,subvol=${entry.key} 0 0',
        'UUID=$bootUuid /boot ext4 defaults 1 2',
        'UUID=$efiUuid /boot/efi vfat defaults 0 2',
        '',
      ].join('\n'),
    );
    write(
      'mounts',
      [
        for (final entry in layout.entries)
          '${root.path}${entry.value == '/' ? '' : entry.value}\tbtrfs\t$rootUuid\t/${entry.key}',
        '${root.path}/boot\text4\t$bootUuid\t/\t$bootSource',
        '${root.path}/boot/efi\tvfat\t$efiUuid\t/',
        '',
      ].join('\n'),
    );
    write('boot/grub2/grub.cfg', 'generated grub config\n');
    write(
      'boot/efi/EFI/fedora/grub.cfg',
      'search --no-floppy --root-dev-only --fs-uuid --set=dev $bootUuid\n'
          r'set prefix=($dev)/grub2'
          '\n\n'
          r'export $prefix'
          '\n'
          r'configfile $prefix/grub.cfg'
          '\n',
    );
    executable('findmnt', r'''
last=""
output=""
while [ "$#" -gt 0 ]; do
  if [ "$1" = -o ]; then shift; output="$1"; fi
  last="$1"
  shift
done
[ "$FINDMNT_ERROR" != 1 ] || exit 2
awk -F '\t' -v point="$last" -v output="$output" '
  $1 == point {
    found=1
    if (output == "FSTYPE,UUID") print $2, $3
    else if (output == "SOURCE,FSTYPE,UUID,FSROOT") print $5, $2, $3, $4
    else print $2, $3, $4
  }
  END { exit !found }
' "$MOUNT_TABLE"
''');
    executable('rpm', r'''
if [ "$1" = -qa ]; then
  [ "$RPM_MODE" != db-error ] || { echo "cannot read RPM DB" >&2; exit 1; }
  [ "$RPM_MODE" != inventory-installed ] || echo ro-installer
  exit 0
fi
case "$RPM_MODE" in
  installed) echo ro-installer-1.0; exit 0 ;;
  query-error) echo "cannot open RPM DB" >&2; exit 1 ;;
  command-error) exit 127 ;;
  empty-error) exit 1 ;;
  *) echo "package ro-installer is not installed"; exit 1 ;;
esac
''');
  }
  static const layout = {
    'root': '/',
    'home': '/home',
    'var_log': '/var/log',
    'var_cache': '/var/cache',
    'var_tmp': '/var/tmp',
  };
  File file(String path) => File('${root.path}/$path');
  void write(String path, String value) => file(path).writeAsStringSync(value);
  void replace(String path, String from, String to) =>
      write(path, file(path).readAsStringSync().replaceAll(from, to));
  void executable(String name, String script) {
    write('bin/$name', '#!/bin/sh\n$script');
    expect(
      Process.runSync('chmod', ['+x', file('bin/$name').path]).exitCode,
      0,
    );
  }

  void kernel(String version) {
    Directory('${root.path}/usr/lib/modules/$version').createSync();
    write('boot/vmlinuz-$version', 'kernel-$version');
    write('boot/initramfs-$version.img', 'initramfs-$version');
    write(
      'boot/loader/entries/arbitrary-$version.conf',
      'title Prepared kernel\nversion $version\nlinux /vmlinuz-$version\n'
          'initrd /initramfs-$version.img\n'
          'options root=UUID=$rootUuid ro rootflags=subvol=root rhgb quiet\n',
    );
  }

  void fedoraBls() {
    kernel(fedoraBlsVersion);
    write(
      fedoraBlsEntry,
      'title Fedora Linux\n'
      'version $fedoraBlsVersion\n'
      'linux /vmlinuz-$fedoraBlsVersion\n'
      'initrd /initramfs-$fedoraBlsVersion.img '
      r'$tuned_initrd'
      '\noptions root=UUID=$rootUuid ro rootflags=subvol=root rhgb quiet\n',
    );
  }

  Future<ProcessResult> run(
    String script, {
    List<String> args = const [],
    Map<String, String> env = const {},
  }) {
    if (script == postInstallMachineIdentityValidationScript) {
      script = script
          .replaceAll(
            'if [ -r /etc/machine-id ]',
            'if [ -r "${root.path}/live-machine-id" ]',
          )
          .replaceAll(
            'cat /etc/machine-id',
            'cat "${root.path}/live-machine-id"',
          );
    }
    // These two awk literals are logical fstab mountpoints, not host paths.
    script = script
        .replaceAll('== "/boot/efi"', '== "__ESP_POINT__"')
        .replaceAll('== "/boot"', '== "__BOOT_POINT__"')
        .replaceAll(' /boot ext4', ' __BOOT_POINT__ ext4')
        .replaceAll('/boot|/boot/*', '__BOOT_POINT__|__BOOT_POINT__/*');
    final redirected = script.replaceAllMapped(
      RegExp(
        r'/mnt(?:/[A-Za-z0-9_./-]+)?|/usr/lib/modules|/lib/modules|(?<![A-Za-z0-9_./-])/boot|/etc/kernel/cmdline',
      ),
      (m) => m[0]!.startsWith('/mnt')
          ? '${root.path}${m[0]!.substring(4)}'
          : '${root.path}${m[0]}',
    );
    return Process.run(
      'sh',
      [
        '-c',
        redirected
            .replaceAll('__ESP_POINT__', '/boot/efi')
            .replaceAll('__BOOT_POINT__', '/boot'),
        'technical-validation',
        ...args,
      ],
      environment: {
        ...env,
        'PATH': '${root.path}/bin:${Platform.environment['PATH']}',
        'MOUNT_TABLE': file('mounts').path,
      },
    );
  }

  void dispose() => root.deleteSync(recursive: true);
}

Future<String?> bootRun({
  List<DetectedSystem> retained = const [],
  bool hidden = false,
  bool bootMenu = true,
  void Function(FakeCommandRunner)? extra,
  bool mock = false,
}) async {
  final fake = healthyRunner(
    bootMenu: false,
    retained: retained,
    hidden: hidden,
  );
  if (bootMenu) extra?.call(fake);
  final logs = <String>[];
  final ctx = context(fake, logs: logs, retained: retained, hidden: hidden);
  final result = await const PostInstallValidationStage().execute(ctx);
  return result.success ? null : result.message;
}

void main() {
  group('Stage 8 boot menu policy', () {
    final one = [system()];
    final two = [system(), system(label: 'Windows 2', guid: otherGuid)];
    Future<String?> run({
      List<DetectedSystem> retained = const [],
      bool hidden = false,
      bool envIsRegularFile = true,
      bool blsEntryExists = true,
      String? env,
      bool? scriptExists,
      String mode = '755',
      String? script,
      String defaults = 'GRUB_DISABLE_OS_PROBER=true\n',
      String? cfg,
      bool envReadable = true,
    }) => bootRun(
      retained: retained,
      hidden: hidden,
      extra: (fake) => bootMenuResponses(
        fake,
        retained: retained,
        hidden: hidden,
        envIsRegularFile: envIsRegularFile,
        blsEntryExists: blsEntryExists,
        env: env,
        scriptExists: scriptExists,
        mode: mode,
        script: script,
        defaults: defaults,
        cfg: cfg,
        envReadable: envReadable,
      ),
    );

    test('visible menu without other systems passes', () async {
      expect(await run(), isNull);
    });
    test('hidden menu passes', () async {
      expect(await run(hidden: true), isNull);
    });
    test('two retained systems pass', () async {
      expect(await run(retained: two, hidden: false), isNull);
    });
    test('grubenv that is not a valid regular file fails', () async {
      expect(
        await run(envIsRegularFile: false),
        contains('GRUB ortam dosyası'),
      );
    });
    for (final value in [
      '512+1',
      '(hd0,gpt2)512+1',
      '/EFI/fedora/grubenv',
      '',
    ]) {
      test('any env_block key fails: "$value"', () async {
        expect(
          await run(env: grubenvText(extra: 'env_block=$value\n')),
          contains('env_block'),
        );
      });
    }
    for (final value in ['/loader/entries', '/root/boot/loader/entries', '']) {
      test('any blsdir key fails: "$value"', () async {
        expect(
          await run(env: grubenvText(extra: 'blsdir=$value\n')),
          contains('blsdir'),
        );
      });
    }
    test('missing BLS entry fails', () async {
      expect(await run(blsEntryExists: false), contains('BLS'));
    });
    test('grub.cfg without blscfg fails', () async {
      expect(
        await run(
          cfg:
              '### BEGIN /etc/grub.d/30_os-prober ###\n'
              '### END /etc/grub.d/30_os-prober ###\n',
        ),
        contains('blscfg'),
      );
    });
    test('hidden mode without menu_auto_hide=1 fails', () async {
      expect(
        await run(hidden: true, env: grubenvText(hidden: false)),
        contains('menu_auto_hide=1 eksik'),
      );
    });
    test('visible mode with menu_auto_hide=1 fails', () async {
      expect(
        await run(env: grubenvText(hidden: true)),
        contains('menu_auto_hide içermemeli'),
      );
    });
    test('menu_auto_hide=0 does not satisfy hidden mode', () async {
      expect(
        await run(
          hidden: true,
          env:
              ''
              'boot_success=1\nmenu_auto_hide=0\n',
        ),
        contains('menu_auto_hide=1 eksik'),
      );
    });
    test('missing boot_success fails', () async {
      expect(await run(env: 'saved_entry=x\n'), contains('boot_success'));
    });
    test('extra grubenv key fails', () async {
      expect(
        await run(env: grubenvText(extra: 'foo=x\n')),
        contains('beklenmeyen anahtar'),
      );
    });
    test('control disk key set passes (visible and hidden)', () async {
      const control =
          ''
          'saved_entry=0123abcd-6.19.4-300.fc44.x86_64\n'
          'boot_indeterminate=1\nboot_success=1\n';
      expect(await run(env: control), isNull);
      expect(
        await run(hidden: true, env: '${control}menu_auto_hide=1\n'),
        isNull,
      );
      expect(await run(env: '${control}kernelopts=root=UUID=x ro\n'), isNull);
    });
    test('unsafe saved_entry fails', () async {
      expect(
        await run(env: grubenvText(extra: 'saved_entry=a b;rm\n')),
        contains('saved_entry'),
      );
    });
    test('boot_indeterminate=3 fails', () async {
      expect(
        await run(env: grubenvText(extra: 'boot_indeterminate=3\n')),
        contains('boot_indeterminate'),
      );
    });
    test('script present without retained systems fails', () async {
      expect(await run(scriptExists: true), contains('mevcut'));
    });
    test('script missing with retained systems fails', () async {
      expect(await run(retained: one, scriptExists: false), contains('eksik'));
    });
    test('script mode other than 0755 fails', () async {
      expect(await run(retained: one, mode: '644'), contains('0755'));
    });
    test('script with fewer entries than systems fails', () async {
      expect(
        await run(retained: two, script: renderOtherSystemsScript(one)),
        contains('tutarsız'),
      );
    });
    test('script with extra entry fails', () async {
      expect(
        await run(retained: one, script: renderOtherSystemsScript(two)),
        contains('tutarsız'),
      );
    });
    test('script with duplicated entry fails', () async {
      final body = renderOtherSystemsScript(one);
      expect(
        await run(
          retained: one,
          script: body + body.split('\n').skip(2).join('\n'),
        ),
        contains('tutarsız'),
      );
    });
    test('OS prober not disabled fails', () async {
      expect(
        await run(defaults: 'GRUB_DISABLE_OS_PROBER=false\n'),
        contains('OS prober'),
      );
      expect(await run(defaults: '#GRUB_DISABLE_OS_PROBER=true\n'), isNotNull);
    });
    test('grub.cfg missing a retained entry fails', () async {
      expect(
        await run(retained: one, cfg: 'set timeout=5\n'),
        contains('grub.cfg'),
      );
    });
    test('grub.cfg with an unexpected ro-os entry fails', () async {
      expect(
        await run(cfg: renderOtherSystemsScript(one)),
        contains('grub.cfg'),
      );
    });
    test('grub.cfg with os-prober menuentry fails', () async {
      expect(
        await run(
          cfg:
              '### BEGIN /etc/grub.d/30_os-prober ###\n'
              "menuentry 'x' {\n}\n"
              '### END /etc/grub.d/30_os-prober ###\n',
        ),
        contains('grub.cfg'),
      );
    });
    test('unreadable grubenv fails closed', () async {
      expect(await run(env: ''), contains('boot_success'));
      expect(await run(envReadable: false), contains('okunamadı'));
    });
    test('mock mode skips only stdout-dependent checks', () async {
      final fake = FakeCommandRunner(defaultSuccess: true);
      final ctx = StageContext(
        state: {'selectedDisk': '/dev/vda'},
        log: (_) {},
        onProgress: (_, _) {},
        commandRunner: fake,
        isMock: true,
        retainedSystems: one,
        runCmd:
            (
              cmd,
              args,
              log, {
              bool isMock = false,
              List<int> allowedExitCodes = const [0],
            }) async {
              final r = await fake.run(cmd, args);
              return r.started && allowedExitCodes.contains(r.exitCode);
            },
      );
      expect(
        (await const PostInstallValidationStage().execute(ctx)).success,
        true,
      );
      expect(fake.wasCalledWith('test', ['-f', otherScript]), true);
    });
  });
  group('Stage 8 technical orchestration', () {
    test('healthy target needs no Compose product policy', () async {
      final fake = healthyRunner();
      expect(
        (await const PostInstallValidationStage().execute(
          context(fake),
        )).success,
        true,
      );
      final commands = fake.commandLog.map((c) => c.commandLine).join('\n');
      for (final forbidden in [
        'ro-theme',
        'ro-assist',
        'ro-control',
        'ro-repo',
        'ro-kernel-stable',
        'ro-kernel-experimental',
        'https://',
        'RoDark',
        'os-release',
        'PRETTY_NAME',
        'dracut\ngrub2-efi',
        'subvol=@',
      ]) {
        expect(commands, isNot(contains(forbidden)));
      }
      expect(
        fake.commandNames.every(
          (name) => [
            'test',
            'cat',
            'sh',
            'chroot',
            'findmnt',
            'readlink',
            'stat',
          ].contains(name),
        ),
        true,
      );
    });
    for (final state in [
      {'partitionMethod': 'manual'},
      {'partitionMethod': 'alongside'},
      {'partitionMethod': 'free_space'},
      {'fileSystem': 'ext4'},
      {'fileSystem': 'xfs'},
    ]) {
      test('unsupported $state fails before commands', () async {
        final fake = FakeCommandRunner(defaultSuccess: false);
        expect(
          (await const PostInstallValidationStage().execute(
            context(fake, state: state),
          )).success,
          false,
        );
        expect(fake.commandLog, isEmpty);
      });
    }
    for (final path in cleanupPaths) {
      test('cleanup residue $path fails', () async {
        final fake = FakeCommandRunner();
        fake.addResponse('test', ['!', '-e', '/mnt$path'], exitCode: 1);
        fake.addResponse('cat', [
          '/mnt$installerSeedPath',
        ], stdout: jsonEncode(installerSeed('tr')));
        fake.addResponse('cat', [
          '/mnt$installMetadataPath',
        ], stdout: jsonEncode(installMetadata()));
        expect(
          (await const PostInstallValidationStage().execute(
            context(fake),
          )).success,
          false,
        );
        expect(fake.wasCommandCalled('findmnt'), false);
      });
    }
    for (final path in cleanupPaths) {
      test('dangling installer symlink $path fails validation', () async {
        final fake = FakeCommandRunner();
        fake.addResponse('test', ['!', '-L', '/mnt$path'], exitCode: 1);
        fake.addResponse('cat', [
          '/mnt$installerSeedPath',
        ], stdout: jsonEncode(installerSeed('tr')));
        fake.addResponse('cat', [
          '/mnt$installMetadataPath',
        ], stdout: jsonEncode(installMetadata()));
        expect(
          (await const PostInstallValidationStage().execute(
            context(fake),
          )).success,
          false,
        );
        expect(fake.wasCommandCalled('findmnt'), false);
      });
    }
    for (final entry in [
      ['chroot', '/mnt', 'sh', '-c', noLiveUser],
      ['sh', '-c', postInstallLiveStateValidationScript],
      ['sh', '-c', postInstallNoLiveUserSddmValidationScript],
      [
        'chroot',
        '/mnt',
        'bash',
        '-c',
        postInstallPlasmaLauncherValidationScript,
      ],
    ]) {
      test('live account/session/launcher failure stops validation', () async {
        final fake = FakeCommandRunner();
        fake.addResponse(entry.first, entry.skip(1).toList(), exitCode: 1);
        fake.addResponse('cat', [
          '/mnt$installerSeedPath',
        ], stdout: jsonEncode(installerSeed('tr')));
        fake.addResponse('cat', [
          '/mnt$installMetadataPath',
        ], stdout: jsonEncode(installMetadata()));
        expect(
          (await const PostInstallValidationStage().execute(
            context(fake),
          )).success,
          false,
        );
        expect(fake.wasCommandCalled('findmnt'), false);
      });
    }
    for (final path in [installerSeedPath, installMetadataPath]) {
      for (final missing in [true, false]) {
        test(
          'handoff $path missing=$missing fails without logging JSON',
          () async {
            final fake = FakeCommandRunner();
            const secret = '{"password":"private-example",broken';
            fake.addResponse(
              'cat',
              ['/mnt$installerSeedPath'],
              stdout: path == installerSeedPath
                  ? secret
                  : jsonEncode(installerSeed('tr')),
              exitCode: path == installerSeedPath && missing ? 1 : 0,
            );
            fake.addResponse(
              'cat',
              ['/mnt$installMetadataPath'],
              stdout: path == installMetadataPath
                  ? secret
                  : jsonEncode(installMetadata()),
              exitCode: path == installMetadataPath && missing ? 1 : 0,
            );
            final logs = <String>[];
            expect(
              (await const PostInstallValidationStage().execute(
                context(fake, logs: logs),
              )).success,
              false,
            );
            expect(logs.join(), isNot(contains('private-example')));
          },
        );
      }
    }
    for (final bad in [
      {'schema_version': 2, 'installer_ui_language_hint': 'tr'},
      {...installerSeed('tr'), 'password': 'private-example'},
      {...installerSeed('tr'), 'username': 'identity-example'},
    ]) {
      test('seed allowlist/schema rejects $bad', () async {
        final fake = FakeCommandRunner();
        fake.addResponse('cat', [
          '/mnt$installerSeedPath',
        ], stdout: jsonEncode(bad));
        fake.addResponse('cat', [
          '/mnt$installMetadataPath',
        ], stdout: jsonEncode(installMetadata()));
        expect(
          (await const PostInstallValidationStage().execute(
            context(fake),
          )).success,
          false,
        );
      });
    }
    for (final bad in [
      {...installMetadata(), 'layout_schema_version': 2},
      {...installMetadata(), 'hostname': 'identity-example'},
      {
        ...installMetadata(),
        'subvolumes': ['root', 'home'],
      },
    ]) {
      test('metadata allowlist/layout rejects $bad', () async {
        final fake = FakeCommandRunner();
        fake.addResponse('cat', [
          '/mnt$installerSeedPath',
        ], stdout: jsonEncode(installerSeed('tr')));
        fake.addResponse('cat', [
          '/mnt$installMetadataPath',
        ], stdout: jsonEncode(bad));
        expect(
          (await const PostInstallValidationStage().execute(
            context(fake),
          )).success,
          false,
        );
      });
    }
    for (final (point, name) in [
      ('/mnt', 'Root UUID'),
      ('/mnt/boot', '/boot UUID'),
      ('/mnt/boot/efi', 'EFI UUID'),
    ]) {
      test('UUID query failure $point fails closed', () async {
        final fake = FakeCommandRunner(defaultSuccess: false);
        fake.addResponse(
          'findmnt',
          ['-rn', '-o', 'UUID', '--mountpoint', point],
          exitCode: 127,
          started: false,
        );
        healthyRunner(runner: fake);
        final result = await const PostInstallValidationStage().execute(
          context(fake),
        );
        expect(result.success, false);
        expect(result.message, contains(name));
      });
    }
    for (final entry in [
      ['sh', '-c', postInstallMachineIdentityValidationScript],
      [
        'chroot',
        '/mnt',
        'sh',
        '-c',
        postInstallInstallerRemovalValidationScript,
      ],
      ['findmnt', '--verify', '--tab-file', '/mnt/etc/fstab'],
      [
        'sh',
        '-c',
        postInstallStandardStorageValidationScript,
        'storage-validation',
        rootUuid,
        bootUuid,
        efiUuid,
        bootSource,
      ],
      ['chroot', '/mnt', 'sh', '-c', postInstallKernelImageValidationScript],
      [
        'chroot',
        '/mnt',
        'sh',
        '-c',
        postInstallBlsValidationScript,
        'bls-validation',
        rootUuid,
      ],
      [
        'chroot',
        '/mnt',
        'sh',
        '-c',
        postInstallKernelInstallConfigValidationScript,
      ],
      ['sh', '-c', postInstallNoGpuDebugArgsValidationScript],
      ['test', '-s', '/mnt/boot/efi/EFI/fedora/shimx64.efi'],
      ['test', '-s', '/mnt/boot/efi/EFI/fedora/grubx64.efi'],
      [
        'sh',
        '-c',
        postInstallGrubStubValidationScript,
        'grub-validation',
        bootUuid,
      ],
      ['test', '!', '-L', '/mnt/usr/bin/ro-installer'],
    ].asMap().entries) {
      test(
        'technical failure ${entry.key} stops at first inconsistency',
        () async {
          final args = entry.value;
          final fake = FakeCommandRunner(defaultSuccess: false);
          fake.addResponse(args.first, args.skip(1).toList(), exitCode: 1);
          healthyRunner(runner: fake);
          expect(
            (await const PostInstallValidationStage().execute(
              context(fake),
            )).success,
            false,
          );
          expect(fake.commandLog.last.command, args.first);
          expect(fake.commandLog.last.args, args.skip(1).toList());
        },
      );
    }
  });

  group('filesystem technical validators', () {
    late TechnicalTarget target;
    setUp(() => target = TechnicalTarget());
    tearDown(() => target.dispose());
    test(
      'valid machine identity accepts absolute symlink, relative symlink and matching file',
      () async {
        expect(
          (await target.run(
            postInstallMachineIdentityValidationScript,
          )).exitCode,
          0,
        );
        final dbus = Link('${target.root.path}/var/lib/dbus/machine-id');
        dbus.deleteSync();
        dbus.createSync('../../../etc/machine-id');
        expect(
          (await target.run(
            postInstallMachineIdentityValidationScript,
          )).exitCode,
          0,
        );
        dbus.deleteSync();
        target.write(
          'var/lib/dbus/machine-id',
          target.file('etc/machine-id').readAsStringSync(),
        );
        expect(
          (await target.run(
            postInstallMachineIdentityValidationScript,
          )).exitCode,
          0,
        );
      },
    );
    for (final bad in [
      '',
      'uninitialized\n',
      '123abc\n',
      'z' * 32,
      '0' * 32,
      '1234567890abcdef1234567890abcdef\nextra',
    ]) {
      test(
        'invalid machine ID rejected without output: length ${bad.length}',
        () async {
          target.write('etc/machine-id', bad);
          final result = await target.run(
            postInstallMachineIdentityValidationScript,
          );
          expect(result.exitCode, isNot(0));
          expect(result.stdout, isEmpty);
        },
      );
    }
    test('missing machine-id rejected', () async {
      target.file('etc/machine-id').deleteSync();
      expect(
        (await target.run(postInstallMachineIdentityValidationScript)).exitCode,
        isNot(0),
      );
    });
    test('copied live ID rejected', () async {
      target.write(
        'etc/machine-id',
        target.file('live-machine-id').readAsStringSync(),
      );
      expect(
        (await target.run(postInstallMachineIdentityValidationScript)).exitCode,
        isNot(0),
      );
    });
    test('incoherent or missing D-Bus ID rejected', () async {
      Link('${target.root.path}/var/lib/dbus/machine-id').deleteSync();
      expect(
        (await target.run(postInstallMachineIdentityValidationScript)).exitCode,
        isNot(0),
      );
      target.write('var/lib/dbus/machine-id', 'different');
      expect(
        (await target.run(postInstallMachineIdentityValidationScript)).exitCode,
        isNot(0),
      );
    });
    test('wrong D-Bus symlink rejected', () async {
      final link = Link('${target.root.path}/var/lib/dbus/machine-id');
      link.deleteSync();
      link.createSync('/wrong/machine-id');
      expect(
        (await target.run(postInstallMachineIdentityValidationScript)).exitCode,
        isNot(0),
      );
    });
    group('live session state', () {
      const locked = 'root:!:20000:0:99999:7:::\nbin:*:20000:0:99999:7:::\n';
      setUp(() {
        target.write('etc/shadow', locked);
        for (final path in ['etc/fstab', 'etc/kernel/cmdline']) {
          Process.runSync('chmod', ['0644', target.file(path).path]);
        }
      });
      Future<int> check() async =>
          (await target.run(postInstallLiveStateValidationScript)).exitCode;

      test('a locked root, no leftovers and 0644 files pass', () async {
        expect(await check(), 0);
        target.write('etc/shadow', locked.replaceFirst('!', r'!$y$hash'));
        expect(await check(), 0);
      });
      final cases = <String, void Function()>{
        'empty root password': () =>
            target.write('etc/shadow', locked.replaceFirst('!', '')),
        'usable root password': () =>
            target.write('etc/shadow', locked.replaceFirst('!', r'$y$hash')),
        'no root row': () => target.write('etc/shadow', 'bin:*:1::::::\n'),
        'two root rows': () =>
            target.write('etc/shadow', '${locked}root::1::::::\n'),
        'no shadow file': () => target.file('etc/shadow').deleteSync(),
        'Ro-Store first-boot state': () => Directory(
          '${target.root.path}/var/lib/ro-store/firstboot',
        ).createSync(recursive: true),
        'livesys marker': () => target.write('.liveimg-configured', ''),
        'fstab at the umask': () =>
            Process.runSync('chmod', ['0600', target.file('etc/fstab').path]),
        'cmdline at the umask': () => Process.runSync('chmod', [
          '0600',
          target.file('etc/kernel/cmdline').path,
        ]),
      };
      for (final entry in cases.entries) {
        test('${entry.key} fails', () async {
          entry.value();
          expect(await check(), isNot(0));
        });
      }
    });
    test('normal RPM absence status 1 passes', () async {
      expect(
        (await target.run(
          postInstallInstallerRemovalValidationScript,
        )).exitCode,
        0,
      );
    });
    for (final mode in [
      'installed',
      'inventory-installed',
      'db-error',
      'query-error',
      'command-error',
      'empty-error',
    ]) {
      test('RPM $mode fails closed', () async {
        expect(
          (await target.run(
            postInstallInstallerRemovalValidationScript,
            env: {'RPM_MODE': mode},
          )).exitCode,
          isNot(0),
        );
      });
    }
    test('five mounts, /boot and ESP validate', () async {
      expect(
        (await target.run(
          postInstallStandardStorageValidationScript,
          args: [rootUuid, bootUuid, efiUuid, bootSource],
        )).exitCode,
        0,
      );
    });
    final storageCases = <String, void Function(TechnicalTarget)>{
      'wrong subvolume': (t) => t.replace('mounts', '/var_log', '/wrong'),
      'wrong root UUID': (t) => t.replace('mounts', rootUuid, 'wrong-uuid'),
      'wrong root filesystem': (t) => t.replace('mounts', 'btrfs', 'xfs'),
      'wrong root FSROOT': (t) => t.replace('mounts', '/root', '/wrong'),
      'wrong fstab UUID': (t) => t.replace('etc/fstab', rootUuid, 'wrong-uuid'),
      'wrong fstab subvolume': (t) =>
          t.replace('etc/fstab', 'subvol=var_cache', 'subvol=wrong'),
      'disk swap': (t) => t.write(
        'etc/fstab',
        '${t.file('etc/fstab').readAsStringSync()}UUID=swap none swap defaults 0 0\n',
      ),
      'no /boot mount': (t) => t.write(
        'mounts',
        t
            .file('mounts')
            .readAsLinesSync()
            .where((l) => !l.contains('/boot\t'))
            .join('\n'),
      ),
      'wrong /boot UUID': (t) => t.replace('mounts', bootUuid, 'wrong-boot'),
      'wrong /boot filesystem': (t) => t.replace('mounts', 'ext4', 'btrfs'),
      'wrong /boot source': (t) => t.replace('mounts', bootSource, '/dev/vda3'),
      'bind-mounted /boot': (t) =>
          t.replace('mounts', '$bootUuid\t/\t', '$bootUuid\t/sub\t'),
      'no /boot fstab row': (t) => t.replace(
        'etc/fstab',
        'UUID=$bootUuid /boot ext4 defaults 1 2\n',
        '',
      ),
      'wrong /boot fstab UUID': (t) =>
          t.replace('etc/fstab', bootUuid, 'wrong-boot'),
      'wrong /boot fstab type': (t) =>
          t.replace('etc/fstab', '/boot ext4', '/boot btrfs'),
      'wrong /boot fstab options': (t) =>
          t.replace('etc/fstab', 'ext4 defaults', 'ext4 defaults,noauto'),
      'wrong /boot fsck order': (t) =>
          t.replace('etc/fstab', 'defaults 1 2', 'defaults 0 0'),
      'duplicate /boot fstab row': (t) => t.write(
        'etc/fstab',
        '${t.file('etc/fstab').readAsStringSync()}UUID=$bootUuid /boot ext4 defaults 1 2\n',
      ),
      '/boot after /boot/efi in fstab': (t) {
        const row = 'UUID=$bootUuid /boot ext4 defaults 1 2\n';
        t.replace('etc/fstab', row, '');
        t.write('etc/fstab', '${t.file('etc/fstab').readAsStringSync()}$row');
      },
      'missing ESP': (t) => t.write(
        'mounts',
        t
            .file('mounts')
            .readAsLinesSync()
            .where((l) => !l.contains('/boot/efi'))
            .join('\n'),
      ),
      'wrong ESP UUID': (t) => t.replace('mounts', efiUuid, 'wrong-efi'),
      'wrong ESP type': (t) => t.replace('mounts', 'vfat', 'ext4'),
      'wrong ESP fstab UUID': (t) =>
          t.replace('etc/fstab', efiUuid, 'wrong-efi'),
    };
    for (final entry in storageCases.entries) {
      test('storage rejects ${entry.key}', () async {
        entry.value(target);
        expect(
          (await target.run(
            postInstallStandardStorageValidationScript,
            args: [rootUuid, bootUuid, efiUuid, bootSource],
          )).exitCode,
          isNot(0),
        );
      });
    }
    test('mount tool error fails closed', () async {
      expect(
        (await target.run(
          postInstallStandardStorageValidationScript,
          args: [rootUuid, bootUuid, efiUuid, bootSource],
          env: {'FINDMNT_ERROR': '1'},
        )).exitCode,
        isNot(0),
      );
    });
    for (final version in [
      '6.x.y-custom',
      '6.17.1-300.fc43.x86_64',
      '6.17.1-ro_stable',
    ]) {
      test('kernel/BLS package-neutral acceptance $version', () async {
        target.kernel(version);
        expect(
          (await target.run(postInstallKernelImageValidationScript)).exitCode,
          0,
        );
        expect(
          (await target.run(
            postInstallBlsValidationScript,
            args: [rootUuid],
          )).exitCode,
          0,
        );
      });
    }
    test(
      'Fedora 44 ext4 /boot BLS with optional tuned initrd passes',
      () async {
        target.fedoraBls();
        final result = await target.run(
          postInstallBlsValidationScript,
          args: [rootUuid],
        );
        expect(result.exitCode, 0, reason: result.stderr.toString());
      },
    );
    test('Fedora BLS concrete initramfs without tuned token passes', () async {
      target.fedoraBls();
      target.replace(fedoraBlsEntry, r' $tuned_initrd', '');
      expect(
        (await target.run(
          postInstallBlsValidationScript,
          args: [rootUuid],
        )).exitCode,
        0,
      );
    });
    for (final prefix in ['/boot', '/root/boot', '/root']) {
      for (final (key, name) in [
        ('linux', 'vmlinuz-$fedoraBlsVersion'),
        ('initrd', 'initramfs-$fedoraBlsVersion.img'),
      ]) {
        test('BLS rejects the $prefix prefix on $key', () async {
          target.fedoraBls();
          // Even if such a path happens to exist below /boot.
          final copy = File('${target.root.path}/boot$prefix/$name');
          copy.createSync(recursive: true);
          target.file('boot/$name').copySync(copy.path);
          target.replace(fedoraBlsEntry, '$key /$name', '$key $prefix/$name');
          expect(
            (await target.run(
              postInstallBlsValidationScript,
              args: [rootUuid],
            )).exitCode,
            isNot(0),
          );
        });
      }
    }
    for (final (missing, valid) in [
      (null, true),
      ('vmlinuz-0-rescue', false),
      ('initramfs-0-rescue.img', false),
    ]) {
      test('rescue entry files are required too: missing=$missing', () async {
        target.fedoraBls();
        for (final name in ['vmlinuz-0-rescue', 'initramfs-0-rescue.img']) {
          target.write('boot/$name', 'rescue');
        }
        target.write(
          'boot/loader/entries/rescue.conf',
          'title Rescue\nversion 0-rescue\nlinux /vmlinuz-0-rescue\n'
              'initrd /initramfs-0-rescue.img\n'
              'options root=UUID=$rootUuid ro rootflags=subvol=root\n',
        );
        if (missing != null) target.file('boot/$missing').deleteSync();
        final result = await target.run(
          postInstallBlsValidationScript,
          args: [rootUuid],
        );
        expect(result.exitCode == 0, valid, reason: '${result.stderr}');
      });
    }
    for (final change in {
      'wrong version': ['version $fedoraBlsVersion', 'version wrong-version'],
      'kernel file mismatch': ['/vmlinuz-$fedoraBlsVersion', '/wrong-kernel'],
      'wrong concrete initramfs': [
        '/initramfs-$fedoraBlsVersion.img',
        '/initramfs-wrong.img',
      ],
      'missing BLS initrd': [
        'initrd /initramfs-$fedoraBlsVersion.img '
            r'$tuned_initrd',
        '',
      ],
      'only tuned token': ['/initramfs-$fedoraBlsVersion.img ', ''],
      'unknown symbolic token': [r'$tuned_initrd', r'$anything'],
      'unknown braced symbolic token': [r'$tuned_initrd', r'${tuned_initrd}'],
      'unresolved additional concrete initrd': [
        r'$tuned_initrd',
        '/missing-initrd',
      ],
      'wrong root UUID': ['root=UUID=$rootUuid', 'root=UUID=wrong'],
      'missing rootflags': ['rootflags=subvol=root', ''],
      'live image': ['rhgb quiet', 'rhgb quiet rd.live.image'],
      'live installer stage': ['rhgb quiet', 'rhgb quiet inst.stage2=live'],
      'live CD label': ['rhgb quiet', 'rhgb quiet CDLABEL=live'],
    }.entries) {
      test('real Fedora BLS rejects ${change.key}', () async {
        target.fedoraBls();
        target.write('boot/wrong-kernel', 'wrong kernel bytes');
        target.write('boot/initramfs-wrong.img', 'wrong initramfs bytes');
        target.replace(fedoraBlsEntry, change.value[0], change.value[1]);
        expect(
          (await target.run(
            postInstallBlsValidationScript,
            args: [rootUuid],
          )).exitCode,
          isNot(0),
        );
      });
    }
    test('real Fedora BLS missing concrete initramfs file fails', () async {
      target.fedoraBls();
      target.file('boot/initramfs-$fedoraBlsVersion.img').deleteSync();
      expect(
        (await target.run(
          postInstallBlsValidationScript,
          args: [rootUuid],
        )).exitCode,
        isNot(0),
      );
    });
    for (final name in [
      'vmlinuz-$fedoraBlsVersion',
      'initramfs-$fedoraBlsVersion.img',
    ]) {
      for (final prefix in ['/./', '/../boot/', '//']) {
        test('real Fedora BLS rejects unsafe path $prefix$name', () async {
          target.fedoraBls();
          target.replace(fedoraBlsEntry, '/$name', '$prefix$name');
          expect(
            (await target.run(
              postInstallBlsValidationScript,
              args: [rootUuid],
            )).exitCode,
            isNot(0),
          );
        });
      }
      test(
        'real Fedora BLS rejects unsupported /root prefix for $name',
        () async {
          target.fedoraBls();
          Directory('${target.root.path}/boot/token').createSync();
          target
              .file('boot/$name')
              .copySync('${target.root.path}/boot/token/$name');
          target.replace(fedoraBlsEntry, '/$name', '/root/token/$name');
          expect(
            (await target.run(
              postInstallBlsValidationScript,
              args: [rootUuid],
            )).exitCode,
            isNot(0),
          );
        },
      );
    }
    test(
      'BLS filename and copied artifact names are package-neutral',
      () async {
        target.kernel('6.1-custom');
        Directory(
          '${target.root.path}/boot/token/6.1-custom',
        ).createSync(recursive: true);
        target
            .file('boot/vmlinuz-6.1-custom')
            .copySync('${target.root.path}/boot/token/6.1-custom/linux');
        target
            .file('boot/initramfs-6.1-custom.img')
            .copySync('${target.root.path}/boot/token/6.1-custom/initrd');
        target.replace(
          'boot/loader/entries/arbitrary-6.1-custom.conf',
          '/vmlinuz-6.1-custom',
          '/token/6.1-custom/linux',
        );
        target.replace(
          'boot/loader/entries/arbitrary-6.1-custom.conf',
          '/initramfs-6.1-custom.img',
          '/token/6.1-custom/initrd',
        );
        target
            .file('boot/loader/entries/arbitrary-6.1-custom.conf')
            .renameSync(
              '${target.root.path}/boot/loader/entries/opaque-entry.conf',
            );
        expect(
          (await target.run(
            postInstallBlsValidationScript,
            args: [rootUuid],
          )).exitCode,
          0,
        );
        target.write('boot/token/6.1-custom/linux', 'different kernel');
        expect(
          (await target.run(
            postInstallBlsValidationScript,
            args: [rootUuid],
          )).exitCode,
          isNot(0),
        );
      },
    );
    test('additional conflicting GRUB prefix rejected', () async {
      target.write(
        'boot/efi/EFI/fedora/grub.cfg',
        '${target.file('boot/efi/EFI/fedora/grub.cfg').readAsStringSync()}set prefix=(\$dev)/wrong\n',
      );
      expect(
        (await target.run(
          postInstallGrubStubValidationScript,
          args: [bootUuid],
        )).exitCode,
        isNot(0),
      );
    });
    test('no kernel candidate fails', () async {
      expect(
        (await target.run(postInstallKernelImageValidationScript)).exitCode,
        isNot(0),
      );
      expect(
        (await target.run(
          postInstallBlsValidationScript,
          args: [rootUuid],
        )).exitCode,
        isNot(0),
      );
    });
    test('missing/empty matching initramfs fails', () async {
      target.kernel('6.1-custom');
      target.file('boot/initramfs-6.1-custom.img').deleteSync();
      expect(
        (await target.run(postInstallKernelImageValidationScript)).exitCode,
        isNot(0),
      );
      target.write('boot/initramfs-6.1-custom.img', '');
      expect(
        (await target.run(postInstallKernelImageValidationScript)).exitCode,
        isNot(0),
      );
    });
    test('every kernel requires its own BLS entry', () async {
      target.kernel('6.1-custom');
      target.kernel('6.2-custom');
      expect(
        (await target.run(
          postInstallBlsValidationScript,
          args: [rootUuid],
        )).exitCode,
        0,
      );
      target.file('boot/loader/entries/arbitrary-6.2-custom.conf').deleteSync();
      expect(
        (await target.run(
          postInstallBlsValidationScript,
          args: [rootUuid],
        )).exitCode,
        isNot(0),
      );
    });
    for (final change in {
      'wrong UUID': ['root=UUID=$rootUuid', 'root=UUID=wrong'],
      'missing rootflags': ['rootflags=subvol=root', ''],
      'old rootflags': ['rootflags=subvol=root', 'rootflags=subvol=@'],
      'wrong initramfs': ['/initramfs-6.1-custom.img', '/initramfs-wrong.img'],
      'missing initramfs': ['initrd /initramfs-6.1-custom.img', ''],
      'wrong version': ['version 6.1-custom', 'version 6.2-wrong'],
      'missing linux': ['linux /vmlinuz-6.1-custom', ''],
      'resume': ['rhgb quiet', 'rhgb quiet resume=UUID=swap'],
      'live': ['rhgb quiet', 'rhgb quiet rd.live.image'],
    }.entries) {
      test('BLS rejects ${change.key}', () async {
        target.kernel('6.1-custom');
        target.replace(
          'boot/loader/entries/arbitrary-6.1-custom.conf',
          change.value[0],
          change.value[1],
        );
        expect(
          (await target.run(
            postInstallBlsValidationScript,
            args: [rootUuid],
          )).exitCode,
          isNot(0),
        );
      });
    }
    for (final arg in [
      'resume=UUID=swap',
      'rootflags=subvol=@',
      'rd.live.image',
      'inst.stage2=x',
      'CDLABEL=x',
      'root=live:x',
    ]) {
      test('cmdline rejects $arg', () async {
        target.kernel('6.1-custom');
        target.write(
          'etc/kernel/cmdline',
          '${target.file('etc/kernel/cmdline').readAsStringSync().trim()} $arg\n',
        );
        expect(
          (await target.run(
            postInstallBlsValidationScript,
            args: [rootUuid],
          )).exitCode,
          isNot(0),
        );
      });
    }
    test('BLS entry presence needs a regular .conf file', () async {
      target.write('boot/loader/entries/presence-check.conf', 'title x\n');
      expect((await target.run(postInstallBlsEntryPresenceCheck)).exitCode, 0);
      final entries = Directory('${target.root.path}/boot/loader/entries');
      final saved = Directory('${target.root.path}/saved-entries')
        ..createSync();
      for (final f in entries.listSync()) {
        f.renameSync('${saved.path}/${f.uri.pathSegments.last}');
      }
      expect(
        (await target.run(postInstallBlsEntryPresenceCheck)).exitCode,
        isNot(0),
      );
      Link('${entries.path}/link.conf').createSync(
        '${saved.path}/${saved.listSync().first.uri.pathSegments.last}',
      );
      Directory('${entries.path}/dir.conf').createSync();
      expect(
        (await target.run(postInstallBlsEntryPresenceCheck)).exitCode,
        isNot(0),
      );
    });
    Future<int> stub() async => (await target.run(
      postInstallGrubStubValidationScript,
      args: [bootUuid],
    )).exitCode;
    test('the stock four-line stub passes, blank lines ignored', () async {
      expect(await stub(), 0);
      target.replace('boot/efi/EFI/fedora/grub.cfg', 'export ', '\nexport ');
      expect(await stub(), 0);
      target.file('boot/grub2/grub.cfg').deleteSync();
      expect(await stub(), isNot(0));
    });
    for (final (name, text) in [
      (
        'R21 Btrfs prefix',
        'search --no-floppy --fs-uuid --set=dev $rootUuid\n'
            'set prefix=(\$dev)/root/boot/grub2\nexport prefix\n'
            'configfile \$prefix/grub.cfg\n',
      ),
      (
        'R24 ESP env_block',
        'search --no-floppy --fs-uuid --set=ro_root $rootUuid\n'
            'set prefix=(\$ro_root)/root/boot/grub2\nexport prefix\n'
            'set env_block=/EFI/fedora/grubenv\nexport env_block\n'
            'configfile \$prefix/grub.cfg\n',
      ),
    ]) {
      test('the superseded stub is rejected: $name', () async {
        target.write('boot/efi/EFI/fedora/grub.cfg', text);
        expect(await stub(), isNot(0));
      });
    }
    for (final change in {
      'root UUID instead of /boot UUID': [bootUuid, rootUuid],
      'wrong UUID': [bootUuid, 'wrong-uuid'],
      'missing root-dev-only': ['--root-dev-only ', ''],
      'ESP prefix': [r'($dev)/grub2', r'($root)/EFI/fedora'],
      'boot directory prefix': [r'($dev)/grub2', r'($dev)/boot/grub2'],
      'absolute redirect': [
        r'configfile $prefix/grub.cfg',
        r'configfile ($dev)/grub2/grub.cfg',
      ],
      'missing redirect': [r'configfile $prefix/grub.cfg', ''],
      'missing export': ['export \$prefix\n', ''],
      'missing search': ['search --no-floppy', '#search --no-floppy'],
      'duplicated export': ['export \$prefix\n', 'export \$prefix\n' * 2],
      'set=root search': ['--set=dev', '--set=root'],
      'added env_block': ['export ', 'set env_block=512+1\nexport '],
      'added blsdir': ['export ', 'set blsdir=/loader/entries\nexport '],
      'trailing space': ['export \$prefix\n', 'export \$prefix \n'],
      'extra command': ['export \$prefix\n', 'export \$prefix\nload_env\n'],
    }.entries) {
      test('GRUB rejects ${change.key}', () async {
        target.replace(
          'boot/efi/EFI/fedora/grub.cfg',
          change.value[0],
          change.value[1],
        );
        expect(await stub(), isNot(0));
      });
    }
    test(
      'missing optional SDDM state passes, liveuser residue fails',
      () async {
        expect(
          (await target.run(
            postInstallNoLiveUserSddmValidationScript,
          )).exitCode,
          0,
        );
        target.write('etc/sddm.conf', '[Autologin]\nUser=liveuser\n');
        expect(
          (await target.run(
            postInstallNoLiveUserSddmValidationScript,
          )).exitCode,
          isNot(0),
        );
      },
    );
    test('unreadable GPU scan inputs fail closed', () async {
      target.file('etc/kernel/cmdline').deleteSync();
      expect(
        (await target.run(postInstallNoGpuDebugArgsValidationScript)).exitCode,
        isNot(0),
      );
    });
    test('live/debug GPU arguments still rejected', () async {
      target.kernel('6.1-custom');
      target.replace('etc/kernel/cmdline', 'quiet', 'quiet nomodeset');
      expect(
        (await target.run(postInstallNoGpuDebugArgsValidationScript)).exitCode,
        isNot(0),
      );
    });
  });

  group('new file system signatures', signatureTests);

  group('manual v2 BLS options', () {
    late TechnicalTarget target;
    setUp(() {
      target = TechnicalTarget();
      target.kernel('6.17.1-300.fc43.x86_64');
    });
    tearDown(() => target.dispose());
    const btrfs = [
      'root=UUID=$rootUuid',
      'rootflags=subvol=root',
      'systemd.gpt_auto=0',
    ];
    void options(String value) {
      for (final path in [
        'etc/kernel/cmdline',
        'boot/loader/entries/arbitrary-6.17.1-300.fc43.x86_64.conf',
      ]) {
        target.replace(
          path,
          'root=UUID=$rootUuid ro rootflags=subvol=root rhgb quiet',
          value,
        );
      }
    }

    Future<int> run(List<String> args) async => (await target.run(
      postInstallBlsValidationScriptV2,
      args: args,
    )).exitCode;

    test('v2 shares v1 except the option check', () {
      expect(
        postInstallBlsValidationScriptV2,
        isNot(postInstallBlsValidationScript),
      );
      expect(
        postInstallBlsValidationScriptV2.split('resolve_boot_path() {').last,
        postInstallBlsValidationScript.split('resolve_boot_path() {').last,
      );
      expect(
        postInstallBlsValidationScriptV2.split('root_arg="\$1"').first,
        postInstallBlsValidationScript.split('root_uuid="\$1"').first,
      );
    });
    test('Btrfs root with gpt-auto off passes', () async {
      options(
        'root=UUID=$rootUuid ro rootflags=subvol=root systemd.gpt_auto=0 rhgb quiet',
      );
      expect(await run(btrfs), 0);
    });
    test('PARTUUID root passes when that is the expected token', () async {
      options(
        'root=PARTUUID=abc ro rootflags=subvol=root systemd.gpt_auto=0 rhgb quiet',
      );
      expect(await run(['root=PARTUUID=abc', ...btrfs.skip(1)]), 0);
      expect(await run(btrfs), isNot(0));
    });
    for (final bad in {
      'missing gpt-auto':
          'root=UUID=$rootUuid ro rootflags=subvol=root rhgb quiet',
      'gpt-auto twice':
          'root=UUID=$rootUuid ro rootflags=subvol=root systemd.gpt_auto=0 systemd.gpt_auto=0 quiet',
      'resume':
          'root=UUID=$rootUuid ro rootflags=subvol=root systemd.gpt_auto=0 resume=UUID=x quiet',
      'second root':
          'root=UUID=$rootUuid root=UUID=x ro rootflags=subvol=root systemd.gpt_auto=0',
      'other rootflags':
          'root=UUID=$rootUuid ro rootflags=subvol=home systemd.gpt_auto=0',
      'no rootflags': 'root=UUID=$rootUuid ro systemd.gpt_auto=0 rhgb quiet',
    }.entries) {
      test('Btrfs root rejects ${bad.key}', () async {
        options(bad.value);
        expect(await run(btrfs), isNot(0));
      });
    }
    test(
      'without expected flags (non-Btrfs root) no rootflags passes',
      () async {
        options('root=UUID=$rootUuid ro systemd.gpt_auto=0 rhgb quiet');
        expect(await run(['root=UUID=$rootUuid', '', 'systemd.gpt_auto=0']), 0);
      },
    );
    test('without expected flags any rootflags fails', () async {
      options(
        'root=UUID=$rootUuid ro rootflags=subvol=root systemd.gpt_auto=0 rhgb quiet',
      );
      expect(
        await run(['root=UUID=$rootUuid', '', 'systemd.gpt_auto=0']),
        isNot(0),
      );
    });
  });

  // Phase 2a / C: /boot is a directory of the root. What Fedora's tools
  // write there: kernel-install (20-grub.install) puts `grub2-mkrelpath
  // /boot<path>` into the BLS entries (/root/boot/... on a Btrfs root with
  // the `root` subvolume, /boot/... on ext4 or XFS), gen_grub_cfgstub names
  // the root's UUID and `grub2-mkrelpath /boot/grub2`, grub2-mkconfig sets
  // blsdir on Btrfs (read from Fedora 44's live image, 2026-12-09).
  group('manual v2 /boot inside the root', () {
    late TechnicalTarget target;
    const version = '6.17.1-300.fc43.x86_64';
    const entry = 'boot/loader/entries/arbitrary-$version.conf';
    setUp(() {
      target = TechnicalTarget();
      target.kernel(version);
    });
    tearDown(() => target.dispose());
    void layout(String prefix, {bool btrfs = true}) {
      final options = btrfs
          ? 'root=UUID=$rootUuid ro rootflags=subvol=root systemd.gpt_auto=0 rhgb quiet'
          : 'root=UUID=$rootUuid ro systemd.gpt_auto=0 rhgb quiet';
      target.write('etc/kernel/cmdline', '$options\n');
      target.write(
        entry,
        'title Prepared kernel\nversion $version\n'
        'linux $prefix/vmlinuz-$version\n'
        'initrd $prefix/initramfs-$version.img \$tuned_initrd\n'
        'options $options\n',
      );
    }

    Future<int> bls(String prefix, {bool btrfs = true}) async =>
        (await target.run(
          postInstallBlsValidationScriptV2InRoot,
          args: [
            'root=UUID=$rootUuid',
            btrfs ? 'rootflags=subvol=root' : '',
            'systemd.gpt_auto=0',
            prefix,
          ],
        )).exitCode;

    test('the in-root script differs from v2 only in the path rule', () {
      expect(
        postInstallBlsValidationScriptV2InRoot
            .split('resolve_boot_path() {')
            .first,
        postInstallBlsValidationScriptV2
            .split('resolve_boot_path() {')
            .first
            .replaceFirst(
              'required_arg="\$3"\n',
              'required_arg="\$3"\nboot_prefix="\$4"\n',
            ),
      );
      expect(
        postInstallBlsValidationScriptV2InRoot.split('  printf ').last,
        postInstallBlsValidationScriptV2.split('  printf ').last,
      );
    });
    test('Btrfs root: /root/boot paths pass', () async {
      layout('/root/boot');
      expect(await bls('/root/boot'), 0);
    });
    test('ext4/XFS root: /boot paths pass', () async {
      layout('/boot', btrfs: false);
      expect(await bls('/boot', btrfs: false), 0);
    });
    test(
      'the rescue entry (a copy of a kernel entry) is checked too',
      () async {
        layout('/root/boot');
        target.write('boot/vmlinuz-0-rescue-abc', 'rescue');
        target.write('boot/initramfs-0-rescue-abc.img', 'rescue');
        target.write(
          'boot/loader/entries/abc-0-rescue.conf',
          'title Rescue\nversion $version\n'
              'linux /root/boot/vmlinuz-0-rescue-abc\n'
              'initrd /root/boot/initramfs-0-rescue-abc.img\n'
              'options root=UUID=$rootUuid ro rootflags=subvol=root '
              'systemd.gpt_auto=0 rhgb quiet\n',
        );
        expect(await bls('/root/boot'), 0);
        target.file('boot/initramfs-0-rescue-abc.img').deleteSync();
        expect(await bls('/root/boot'), isNot(0));
      },
    );
    for (final (written, expected, why) in [
      ('', '/root/boot', 'paths relative to a separate /boot'),
      ('/boot', '/root/boot', 'the ext4 prefix on a Btrfs root'),
      ('/root/boot', '/boot', 'the Btrfs prefix on an ext4 root'),
      ('/root/boot/boot', '/root/boot', 'a doubled /boot'),
      ('/root/boot/root', '/root/boot', 'a doubled subvolume'),
      ('/root/boot', '', 'no expected prefix'),
      ('', '', 'no prefix at all'),
      ('/root/bootx', '/root/boot', 'a prefix that is no directory boundary'),
    ]) {
      test('rejects $why', () async {
        // The files exist below /boot whatever the entry says.
        for (final dir in ['boot/boot', 'boot/root', 'bootx']) {
          final d = Directory('${target.root.path}/$dir')
            ..createSync(recursive: true);
          target
              .file('boot/vmlinuz-$version')
              .copySync('${d.path}/vmlinuz-$version');
          target
              .file('boot/initramfs-$version.img')
              .copySync('${d.path}/initramfs-$version.img');
        }
        layout(written, btrfs: expected != '/boot');
        expect(await bls(expected, btrfs: expected != '/boot'), isNot(0));
      });
    }

    Future<int> stub(List<String> args) async => (await target.run(
      postInstallGrubStubValidationScriptInRoot,
      args: args,
    )).exitCode;
    void writeStub(String uuid, String dir) => target.write(
      'boot/efi/EFI/fedora/grub.cfg',
      'search --no-floppy --root-dev-only --fs-uuid --set=dev $uuid\n'
          'set prefix=(\$dev)$dir\n'
          'export \$prefix\n'
          'configfile \$prefix/grub.cfg\n',
    );
    test("Fedora's stub for /boot inside the root passes", () async {
      writeStub(rootUuid, '/root/boot/grub2');
      expect(await stub([rootUuid, '/root/boot/grub2']), 0);
      writeStub(rootUuid, '/boot/grub2');
      expect(await stub([rootUuid, '/boot/grub2']), 0);
    });
    for (final (uuid, dir, args, why) in [
      (
        bootUuid,
        '/root/boot/grub2',
        [rootUuid, '/root/boot/grub2'],
        'another UUID',
      ),
      (
        rootUuid,
        '/grub2',
        [rootUuid, '/root/boot/grub2'],
        'the separate /boot prefix',
      ),
      (
        rootUuid,
        '/boot/grub2',
        [rootUuid, '/root/boot/grub2'],
        'the ext4 prefix on Btrfs',
      ),
      (rootUuid, '/root/boot/grub2', [rootUuid, ''], 'no expected prefix'),
      (rootUuid, '', [rootUuid, ''], 'an empty prefix'),
    ]) {
      test('the in-root stub rejects $why', () async {
        writeStub(uuid, dir);
        expect(await stub(args), isNot(0));
      });
    }
    test('the separate /boot stub script is unchanged', () {
      expect(
        postInstallGrubStubValidationScript,
        contains('want[2] = "set prefix=(\$dev)/grub2"'),
      );
      expect(
        postInstallGrubStubValidationScriptInRoot,
        isNot(contains('want[2] = "set prefix=(\$dev)/grub2"')),
      );
    });

    group('/mnt/boot is a directory of the root', () {
      Future<int> check() async =>
          (await target.run(bootDirectoryInRootCheck)).exitCode;
      void noBootMount() => target.write(
        'mounts',
        '${target.root.path}\tbtrfs\t$rootUuid\t/root\n',
      );
      test('a plain directory passes', () async {
        noBootMount();
        expect(await check(), 0);
      });
      test('a mount point fails', () async {
        expect(await check(), isNot(0)); // the default table mounts /boot
      });
      test('a link fails', () async {
        noBootMount();
        final boot = Directory('${target.root.path}/boot');
        boot.renameSync('${target.root.path}/realboot');
        Link(boot.path).createSync('realboot');
        expect(await check(), isNot(0));
      });
      // Review fix 4: the `stat -c %d` half (a nested Btrfs subvolume or any
      // other device at /boot), with a fake stat earlier on PATH.
      test('/boot on another device fails', () async {
        noBootMount();
        target.executable('stat', r'''
case "$3" in */boot) echo 2 ;; *) echo 1 ;; esac
''');
        expect(await check(), isNot(0));
        target.executable('stat', 'echo 1');
        expect(await check(), 0);
      });
      test('a missing /boot fails', () async {
        noBootMount();
        Directory('${target.root.path}/boot').deleteSync(recursive: true);
        expect(await check(), isNot(0));
      });
    });

    group('grubenv list for a Btrfs /boot', () {
      const dir = '/root/boot/loader/entries';
      test("Fedora's keys pass", () {
        expect(
          grubenvListProblem(
            'env_block=512+1\nblsdir=$dir\nboot_success=1\nmenu_auto_hide=1\n',
            hidden: true,
            btrfsBlsDir: dir,
          ),
          isNull,
        );
        expect(
          grubenvListProblem(
            'blsdir=$dir\nboot_success=1\n',
            hidden: false,
            btrfsBlsDir: dir,
          ),
          isNull,
        );
      });
      for (final (env, why) in [
        ('boot_success=1\n', 'no blsdir'),
        ('blsdir=/boot/loader/entries\nboot_success=1\n', 'another blsdir'),
        ('blsdir=$dir\nblsdir=$dir\nboot_success=1\n', 'blsdir twice'),
        (
          'env_block=(hd0,gpt2)512+1\nblsdir=$dir\nboot_success=1\n',
          'a device in env_block',
        ),
        ('env_block=\nblsdir=$dir\nboot_success=1\n', 'an empty env_block'),
        ('blsdir=$dir\n', 'no boot_success'),
        ('blsdir=$dir\nboot_success=1\nfoo=1\n', 'another key'),
      ]) {
        test('fails: $why', () {
          expect(
            grubenvListProblem(env, hidden: false, btrfsBlsDir: dir),
            isNotNull,
          );
        });
      }
      test('without a Btrfs /boot both keys still fail', () {
        for (final env in [
          'env_block=512+1\nboot_success=1\n',
          'blsdir=$dir\nboot_success=1\n',
        ]) {
          expect(grubenvListProblem(env, hidden: false), isNotNull);
        }
      });
    });
  });

  group('manual v2 XFS root initramfs', () {
    late TechnicalTarget target;
    const version = '6.17.1-300.fc43.x86_64';
    setUp(() {
      target = TechnicalTarget();
      target.kernel(version);
      Directory(
        '${target.root.path}/etc/dracut.conf.d',
      ).createSync(recursive: true);
      target.write(
        manualV2XfsDracutConf.substring(1),
        '$manualV2XfsDracutLine\n',
      );
    });
    tearDown(() => target.dispose());

    void lsinitrd(String module) => target.executable(
      'lsinitrd',
      'echo "-rw-r--r-- 1 root root 1 Jan 1 00:00 usr/lib/modules/$version/$module"',
    );
    Future<int> run() async => (await target.run(
      postInstallXfsInitramfsValidationScript.replaceAll(
        manualV2XfsDracutConf,
        '${target.root.path}$manualV2XfsDracutConf',
      ),
    )).exitCode;

    for (final module in [
      'kernel/fs/xfs/xfs.ko.xz',
      'kernel/fs/xfs/xfs.ko.zst',
      'kernel/fs/xfs/xfs.ko',
    ]) {
      test('xfs module $module passes', () async {
        lsinitrd(module);
        expect(await run(), 0);
      });
    }
    test('no xfs module fails', () async {
      lsinitrd('kernel/fs/ext4/ext4.ko.xz');
      expect(await run(), isNot(0));
    });
    test('a missing dracut drop-in fails', () async {
      lsinitrd('kernel/fs/xfs/xfs.ko.xz');
      target.file(manualV2XfsDracutConf.substring(1)).deleteSync();
      expect(await run(), isNot(0));
    });
  });
}

/// VM campaign 1: every manual v2 install with a new ESP failed stage 8 because
/// real wipefs lists a FAT file system three times. Real mkfs and wipefs on
/// image files (never a device); skipped where the tools are missing.
void signatureTests() {
  String? tool(String name) => [
    '/usr/sbin/$name',
    '/sbin/$name',
    '/usr/bin/$name',
  ].where((p) => File(p).existsSync()).firstOrNull;
  final wipefs = tool('wipefs');
  for (final (type, mkfs, args, mib) in [
    ('vfat', 'mkfs.vfat', ['-F', '32'], 600),
    ('ext4', 'mkfs.ext4', ['-q', '-F'], 64),
    ('btrfs', 'mkfs.btrfs', ['-q', '-f'], 256),
    ('xfs', 'mkfs.xfs', ['-q', '-f'], 320),
    ('swap', 'mkswap', <String>[], 64),
  ]) {
    final maker = tool(mkfs);
    test(
      'a fresh $type shows only its own signature (real wipefs)',
      () async {
        final dir = Directory.systemTemp.createTempSync('ro-signature-');
        addTearDown(() => dir.deleteSync(recursive: true));
        final image = File('${dir.path}/image');
        image.openSync(mode: FileMode.write)
          ..truncateSync(mib << 20)
          ..closeSync();
        final made = await Process.run(maker!, [...args, image.path]);
        expect(made.exitCode, 0, reason: made.stderr.toString());
        final listed = await Process.run(wipefs!, [
          '--noheadings',
          '--output',
          'TYPE',
          image.path,
        ]);
        expect(listed.exitCode, 0, reason: listed.stderr.toString());
        final types = (listed.stdout as String)
            .split('\n')
            .map((l) => l.trim())
            .where((l) => l.isNotEmpty)
            .toList();
        expect(showsOnlyOwnSignature(types, type), true, reason: '$types');
        expect(showsOnlyOwnSignature([...types, 'ntfs'], type), false);
      },
      skip: maker == null || wipefs == null ? '$mkfs or wipefs missing' : false,
    );
  }
}
