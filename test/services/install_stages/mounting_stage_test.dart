import 'dart:io';

import 'package:test/test.dart';
import 'package:ro_installer/services/mount_session.dart';
import 'package:ro_installer/services/fake_command_runner.dart';
import 'package:ro_installer/services/install_stages/mounting_stage.dart';
import 'package:ro_installer/services/install_stages/stage_context.dart';

StageContext makeContext(
  Map<String, dynamic> state,
  FakeCommandRunner runner, {
  bool isMock = false,
}) {
  return StageContext(
    mountSession: SimulatedMountSession(runner),
    state: state,
    log: (msg) {},
    onProgress: (p, s) {},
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
          return allowedExitCodes.contains(result.exitCode);
        },
    isMock: isMock,
  );
}

void main() {
  group('MountingStage - standard full disk', () {
    for (final disk in ['/dev/sda', '/dev/nvme0n1']) {
      test(
        '$disk creates flat rollback-aware subvolumes without swap',
        () async {
          final fake = FakeCommandRunner();
          final root = disk.contains('nvme') ? '${disk}p3' : '${disk}3';
          final boot = disk.contains('nvme') ? '${disk}p2' : '${disk}2';
          final efi = disk.contains('nvme') ? '${disk}p1' : '${disk}1';
          final result = await const MountingStage().execute(
            makeContext({
              'selectedDisk': disk,
              'partitionMethod': 'full',
              'fileSystem': 'btrfs',
            }, fake),
          );
          expect(result.success, isTrue);
          expect(
            fake.wasCalledWith('mount', ['-o', 'subvolid=5', root, '/mnt']),
            isTrue,
          );
          const layout = {
            'root': '/',
            'home': '/home',
            'var_log': '/var/log',
            'var_cache': '/var/cache',
            'var_tmp': '/var/tmp',
          };
          final creates = fake.commandLog
              .where((cmd) => cmd.command == 'btrfs')
              .map((cmd) => cmd.args.last)
              .toList();
          expect(creates, layout.keys.map((name) => '/mnt/$name').toList());
          for (final entry in layout.entries) {
            final target = entry.value == '/' ? '/mnt' : '/mnt${entry.value}';
            expect(
              fake.wasCalledWith('mount', [
                '-o',
                'compress=zstd:1,subvol=${entry.key}',
                root,
                target,
              ]),
              isTrue,
            );
          }
          expect(fake.wasCalledWith('mount', [efi, '/mnt/boot/efi']), isTrue);
          expect(fake.wasCommandCalled('swapon'), isFalse);
          expect(fake.wasCalledWith('mount', [boot, '/mnt/boot']), isTrue);
        },
      );
    }
    const full = {
      'selectedDisk': '/dev/sda',
      'partitionMethod': 'full',
      'fileSystem': 'btrfs',
    };
    test('order is root subvolumes, empty check, /boot, ESP', () async {
      final fake = FakeCommandRunner();
      expect(
        (await const MountingStage().execute(
          makeContext(Map.of(full), fake),
        )).success,
        isTrue,
      );
      final lines = fake.commandLog.map((c) => c.commandLine).toList();
      final order = [
        'mount -o compress=zstd:1,subvol=root /dev/sda3 /mnt',
        'mount -o compress=zstd:1,subvol=var_tmp /dev/sda3 /mnt/var/tmp',
        'sh -c $emptyBootMountpointScript'.trim(),
        'mount /dev/sda2 /mnt/boot',
        'mkdir -p -m 0700 /mnt/boot/efi',
        'mount /dev/sda1 /mnt/boot/efi',
      ].map(lines.indexOf).toList();
      expect(order, isNot(contains(-1)));
      expect(order, List.of(order)..sort());
    });
    test(
      'mount points get the stock Fedora modes despite the 077 umask',
      () async {
        final fake = FakeCommandRunner();
        expect(
          (await const MountingStage().execute(
            makeContext(Map.of(full), fake),
          )).success,
          isTrue,
        );
        final lines = fake.commandLog.map((c) => c.commandLine).toList();
        for (final line in [
          'chmod 0755 /mnt',
          'mkdir -p -m 0755 /mnt/home',
          'mkdir -p -m 0755 /mnt/var/log',
          'mkdir -p -m 0755 /mnt/var/cache',
          'mkdir -p -m 1777 /mnt/var/tmp',
          'chmod 0555 /mnt/boot',
          'mkdir -p -m 0700 /mnt/boot/efi',
        ]) {
          expect(lines, contains(line));
        }
        // The live /mnt that rsync copies is the root mount: fix it before /boot.
        expect(
          lines.indexOf('chmod 0755 /mnt'),
          lessThan(lines.indexOf('mount /dev/sda2 /mnt/boot')),
        );
        expect(
          lines.indexOf('chmod 0555 /mnt/boot'),
          lessThan(lines.indexOf('mount /dev/sda2 /mnt/boot')),
        );
        expect(
          lines.where((l) => l.startsWith('mkdir -p /mnt/')),
          isEmpty,
          reason: 'no mount point is made with the bare umask',
        );
      },
    );
    test('a non-empty /boot directory stops before any /boot mount', () async {
      final fake = FakeCommandRunner()
        ..addResponse('sh', ['-c', emptyBootMountpointScript], exitCode: 1);
      expect(
        (await const MountingStage().execute(
          makeContext(Map.of(full), fake),
        )).success,
        isFalse,
      );
      expect(
        fake.commandLog.any(
          (c) => c.args.lastOrNull?.startsWith('/mnt/boot') ?? false,
        ),
        isFalse,
      );
    });
    test('a failed /boot mount stops before the ESP', () async {
      final fake = FakeCommandRunner()
        ..addResponse('mount', ['/dev/sda2', '/mnt/boot'], exitCode: 1);
      expect(
        (await const MountingStage().execute(
          makeContext(Map.of(full), fake),
        )).success,
        isFalse,
      );
      expect(
        fake.commandLog.any((c) => c.args.lastOrNull == '/mnt/boot/efi'),
        isFalse,
      );
    });
    test('the empty check accepts a new or empty directory only', () async {
      final root = Directory.systemTemp.createTempSync('ro-boot-dir-');
      addTearDown(() => root.deleteSync(recursive: true));
      Future<int> run() async => (await Process.run('sh', [
        '-c',
        emptyBootMountpointScript.replaceAll('/mnt', root.path),
      ])).exitCode;
      expect(await run(), 0);
      expect(await run(), 0);
      final hidden = File('${root.path}/boot/.hidden')..createSync();
      expect(await run(), isNot(0));
      hidden.deleteSync();
      expect(await run(), 0);
      Directory('${root.path}/boot').deleteSync();
      Directory('${root.path}/other').createSync();
      Link('${root.path}/boot').createSync('${root.path}/other');
      expect(await run(), isNot(0));
      Link('${root.path}/boot').deleteSync();
      File('${root.path}/boot').createSync();
      expect(await run(), isNot(0));
    });
    test('top-level unmount failure stops root remount', () async {
      final fake = FakeCommandRunner();
      fake.addResponse('umount', ['/mnt'], exitCode: 1);
      final result = await const MountingStage().execute(
        makeContext({
          'selectedDisk': '/dev/sda',
          'partitionMethod': 'full',
          'fileSystem': 'btrfs',
        }, fake),
      );
      expect(result.success, isFalse);
      expect(
        fake.wasCalledWith('mount', [
          '-o',
          'compress=zstd:1,subvol=root',
          '/dev/sda3',
          '/mnt',
        ]),
        isFalse,
      );
    });
  });

  group('MountingStage - unapproved manual maps', () {
    for (final mount in ['/', '/boot/efi', '/boot', '/home', '[SWAP]']) {
      test('legacy mount selection cannot bind a filesystem: $mount', () async {
        final runner = FakeCommandRunner();
        final ctx = makeContext(
          {
            'selectedDisk': '/dev/sda',
            'partitionMethod': 'manual',
            'fileSystem': 'btrfs',
            'manualPartitions': [
              {
                'name': '/dev/sda2',
                'type': 'btrfs',
                'mount': mount,
                'isPlanned': true,
              },
            ],
          },
          runner,
          isMock: true,
        );
        expect((await const MountingStage().execute(ctx)).success, false);
        expect(runner.commandLog, isEmpty);
      });
    }
  });
}
