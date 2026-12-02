import 'package:test/test.dart';
import 'package:ro_installer/services/mount_session.dart';

import '../support/mount_graph.dart';

Future<VerifiedMountSession> ready(MountGraph graph) async {
  final session = graph.session();
  await session.initialize();
  await session.validateTarget('/dev/fixture');
  session.useFullDiskLayout();
  return session;
}

Future<bool> root(VerifiedMountSession s) =>
    s.mount(['-o', 'compress=zstd:1,subvol=root', '/dev/fixture3', '/mnt']);
Future<bool> boot(VerifiedMountSession s) =>
    s.mount(['/dev/fixture2', '/mnt/boot']);
void main() {
  group('btrfs mounts bind by source with anonymous 0:N device', () {
    test(
      'root and subvolume mounts succeed with real-shaped mountinfo',
      () async {
        final g = MountGraph();
        final s = await ready(g);
        expect(await root(s), isTrue);
        expect(
          await s.mount([
            '-o',
            'compress=zstd:1,subvol=home',
            '/dev/fixture3',
            '/mnt/home',
          ]),
          isTrue,
        );
        final btrfs = g.rows.where((r) => r.type == 'btrfs').toList();
        expect(btrfs.map((r) => r.device).toSet(), {'0:38'});
        expect(btrfs.map((r) => r.source).toSet(), {'/dev/fixture3'});
        expect((await s.cleanup()).success, isTrue);
      },
    );
    test('btrfs mount from a different partition fails closed', () async {
      final g = MountGraph()..btrfsSourceOverride = '/dev/fixture9';
      final s = await ready(g);
      expect(await root(s), isFalse);
      expect(await s.mount(['/dev/fixture1', '/mnt/boot/efi']), isFalse);
    });
    test('btrfs mount reporting a block MAJ:MIN fails closed', () async {
      final g = MountGraph()..btrfsDevice = '8:2';
      final s = await ready(g);
      expect(await root(s), isFalse);
    });
    test('vfat ESP mount still requires the real partition MAJ:MIN', () async {
      final g = MountGraph();
      final s = await ready(g);
      expect(await root(s), isTrue);
      expect(await boot(s), isTrue);
      expect(await s.mount(['/dev/fixture1', '/mnt/boot/efi']), isTrue);
      final bad = MountGraph();
      final s2 = await ready(bad);
      expect(await root(s2), isTrue);
      expect(await boot(s2), isTrue);
      bad.rows.removeWhere((r) => r.target == '/mnt/boot/efi');
      // Wrong-device vfat: emulate by making lsblk disagree with mountinfo.
      bad.espDeviceOverride = '8:77';
      expect(await s2.mount(['/dev/fixture1', '/mnt/boot/efi']), isFalse);
    });
  });
  test(
    'inherited foreign target mount is preserved before any command',
    () async {
      final graph = MountGraph()..add('/mnt', device: '8:99');
      final s = graph.session();
      await expectLater(s.initialize(), throwsStateError);
      expect(graph.commandLog, isEmpty);
      expect((await s.cleanup()).success, isFalse);
      expect(graph.unmounts, 0);
    },
  );
  for (final field in ['lease', 'target', 'namespace']) {
    test('unverified session $field cannot start', () async {
      final g = MountGraph();
      if (field == 'lease') g.lease = false;
      if (field == 'target') g.targetSafe = false;
      if (field == 'namespace') g.ns = 'mnt:[1]';
      await expectLater(g.session().initialize(), throwsStateError);
      expect(g.commandLog, isEmpty);
    });
  }
  group('a session without a bound layout', () {
    test('mounts no target partition and runs no command', () async {
      final g = MountGraph();
      final s = g.session();
      await s.initialize();
      await s.validateTarget('/dev/fixture');
      for (final args in [
        ['-o', 'subvolid=5', '/dev/fixture3', '/mnt'],
        ['-o', 'compress=zstd:1,subvol=root', '/dev/fixture3', '/mnt'],
        ['/dev/fixture2', '/mnt/boot'],
        ['/dev/fixture1', '/mnt/boot/efi'],
      ]) {
        expect(await s.mount(args), isFalse, reason: '$args');
      }
      expect(g.commandLog, isEmpty);
      expect((await s.cleanup()).success, isTrue);
    });
    test('full disk numbers need a verified target, once', () async {
      final s = MountGraph().session();
      expect(s.useFullDiskLayout, throwsStateError);
      await s.initialize();
      expect(s.useFullDiskLayout, throwsStateError);
      await s.validateTarget('/dev/fixture');
      s.useFullDiskLayout();
      expect(s.useFullDiskLayout, throwsStateError);
      expect(await root(s), isTrue);
    });
    test('full disk cannot be chosen after the first mount', () async {
      final g = MountGraph();
      final s = g.session();
      await s.initialize();
      await s.validateTarget('/dev/fixture');
      expect(await s.mount(['-t', 'tmpfs', 'tmpfs', '/mnt/tmp']), isTrue);
      expect(s.useFullDiskLayout, throwsStateError);
    });
  });
  group('separate /boot', () {
    test(
      'order is root, /boot, ESP; anything else is refused unmounted',
      () async {
        for (final steps in <List<Future<bool> Function(VerifiedMountSession)>>[
          [boot],
          [
            (s) => s.mount(['/dev/fixture1', '/mnt/boot/efi']),
          ],
          [
            root,
            (s) => s.mount(['/dev/fixture1', '/mnt/boot/efi']),
          ],
          [
            // The temporary top-level mount is not the root subvolume.
            (s) => s.mount(['-o', 'subvolid=5', '/dev/fixture3', '/mnt']),
            boot,
          ],
        ]) {
          final g = MountGraph();
          final s = await ready(g);
          for (final step in steps.take(steps.length - 1)) {
            expect(await step(s), isTrue);
          }
          final before = g.text();
          final mounts = g.commandLog.where((c) => c.command == 'mount').length;
          expect(await steps.last(s), isFalse);
          expect(g.text(), before);
          expect(
            g.commandLog.where((c) => c.command == 'mount'),
            hasLength(mounts),
          );
          expect((await s.cleanup()).success, isTrue);
        }
      },
    );
    test('only exactly "<boot partition> /mnt/boot" is accepted', () async {
      for (final args in [
        ['/dev/fixture3', '/mnt/boot'],
        ['/dev/fixture1', '/mnt/boot'],
        ['/dev/fixture4', '/mnt/boot'],
        ['/dev/fixture2', '/mnt/boot/'],
        ['/dev/fixture2', '/mnt/srv'],
        ['-o', 'rw', '/dev/fixture2', '/mnt/boot'],
        ['-t', 'ext4', '/dev/fixture2', '/mnt/boot'],
        ['--bind', '/dev/fixture2', '/mnt/boot'],
      ]) {
        final g = MountGraph();
        final s = await ready(g);
        expect(await root(s), isTrue);
        expect(await s.mount(args), isFalse, reason: '$args');
        expect(g.rows.any((r) => r.target.startsWith('/mnt/')), isFalse);
      }
    });
    test('roles cannot be swapped', () async {
      final g = MountGraph();
      final s = await ready(g);
      expect(
        await s.mount([
          '-o',
          'compress=zstd:1,subvol=root',
          '/dev/fixture2',
          '/mnt',
        ]),
        isFalse,
      );
      expect(await root(s), isTrue);
      expect(await boot(s), isTrue);
      expect(await s.mount(['/dev/fixture2', '/mnt/boot/efi']), isFalse);
    });
    for (final type in ['vfat', 'btrfs', 'xfs']) {
      test('a $type filesystem on /boot is unsafe', () async {
        final g = MountGraph()..bootType = type;
        final s = await ready(g);
        expect(await root(s), isTrue);
        expect(await boot(s), isFalse);
        expect(await s.mount(['/dev/fixture1', '/mnt/boot/efi']), isFalse);
      });
    }
    test('a different device under /boot is unsafe', () async {
      final g = MountGraph()..bootDeviceOverride = '8:9';
      final s = await ready(g);
      expect(await root(s), isTrue);
      expect(await boot(s), isFalse);
      expect((await s.cleanup()).success, isFalse);
    });
    test('/boot is mounted once', () async {
      final g = MountGraph();
      final s = await ready(g);
      expect(await root(s), isTrue);
      expect(await boot(s), isTrue);
      expect(await boot(s), isFalse);
    });
  });
  test('root, /boot and EFI are tracked and removed deepest first', () async {
    final g = MountGraph();
    final s = await ready(g);
    expect(await root(s), isTrue);
    expect(await boot(s), isTrue);
    expect(await s.mount(['/dev/fixture1', '/mnt/boot/efi']), isTrue);
    expect((await s.cleanup()).success, isTrue);
    expect(
      g.commandLog
          .where((c) => c.command == 'umount')
          .map((c) => c.args.single),
      ['/mnt/boot/efi', '/mnt/boot', '/mnt'],
    );
    expect(g.rows.where((r) => r.target.startsWith('/mnt')), isEmpty);
  });
  test(
    'temporary top-level mount can be retired before standard root mount',
    () async {
      final g = MountGraph();
      final s = await ready(g);
      expect(
        await s.mount(['-o', 'subvolid=5', '/dev/fixture3', '/mnt']),
        isTrue,
      );
      expect(await s.unmount('/mnt'), isTrue);
      expect(await root(s), isTrue);
      expect((await s.cleanup()).success, isTrue);
    },
  );
  test(
    'partial rbind failure records every created child for cleanup',
    () async {
      final g = MountGraph()..partialBind = true;
      final s = await ready(g);
      await root(s);
      expect(await s.mount(['--rbind', '/dev', '/mnt/dev']), isFalse);
      expect((await s.cleanup()).success, isTrue);
      expect(
        g.commandLog
            .where((c) => c.command == 'umount')
            .map((c) => c.args.single),
        ['/mnt/dev/pts', '/mnt/dev', '/mnt'],
      );
    },
  );
  for (final source in ['/dev', '/proc', '/sys']) {
    test(
      '$source must be bound recursively; plain --bind is rejected',
      () async {
        final g = MountGraph();
        final s = await ready(g);
        await root(s);
        expect(await s.mount(['--bind', source, '/mnt$source']), isFalse);
        expect(g.rows.any((r) => r.target == '/mnt$source'), isFalse);
        expect(
          g.commandLog.any(
            (c) => c.command == 'mount' && c.args.contains('--bind'),
          ),
          isFalse,
        );
      },
    );
  }
  test(
    '/run is bound non-recursively so live per-user fuse mounts are not owned',
    () async {
      final g = MountGraph();
      g.add(
        '/run/user/1000/doc',
        device: '0:50',
        root: '/',
        type: 'fuse.portal',
        source: 'portal',
      );
      final s = await ready(g);
      await root(s);
      expect(await s.mount(['--rbind', '/run', '/mnt/run']), isFalse);
      final g2 = MountGraph();
      g2.add(
        '/run/user/1000/doc',
        device: '0:50',
        root: '/',
        type: 'fuse.portal',
        source: 'portal',
      );
      final s2 = await ready(g2);
      await root(s2);
      expect(await s2.mount(['--bind', '/run', '/mnt/run']), isTrue);
      expect(await s2.mount(['--make-rprivate', '/mnt/run']), isTrue);
      expect(
        g2.rows
            .where((r) => r.target.startsWith('/mnt/run'))
            .map((r) => r.target),
        ['/mnt/run'],
      );
      expect(await s2.mount(['--bind', '/home', '/mnt/home']), isFalse);
      expect((await s2.cleanup()).success, isTrue);
      expect(g2.rows.any((r) => r.target.startsWith('/mnt')), isFalse);
    },
  );
  test(
    'mount throws after creating resource: snapshot still permits safe cleanup',
    () async {
      final g = MountGraph();
      final s = await ready(g);
      g.throwAfterMount = true;
      expect(await root(s), isFalse);
      expect((await s.cleanup()).success, isTrue);
      expect(g.unmounts, 1);
    },
  );
  test(
    'busy unmount fails, keeps original failure and is not retried into success',
    () async {
      final g = MountGraph()..busy.add('/mnt');
      final s = await ready(g);
      await root(s);
      final first = await s.cleanup();
      expect(first.success, isFalse);
      expect(first.remaining, ['/mnt']);
      g.busy.clear();
      expect((await s.cleanup()).success, isFalse);
      expect(g.unmounts, 1);
    },
  );
  test(
    'cleanup repeated after success never removes a new foreign mount',
    () async {
      final g = MountGraph();
      final s = await ready(g);
      await root(s);
      expect((await s.cleanup()).success, isTrue);
      g.add('/mnt', device: '8:99');
      expect((await s.cleanup()).success, isFalse);
      expect(g.unmounts, 1);
    },
  );
  for (final reuse in [false, true]) {
    test(
      'overmount or changed/reused ID never authorizes path unmount: reuse=$reuse',
      () async {
        final g = MountGraph();
        final s = await ready(g);
        await root(s);
        if (reuse) {
          final old = g.rows.removeLast();
          g.rows.add(
            MountRecord(
              old.id,
              old.parent,
              '8:99',
              '/',
              old.target,
              'ext4',
              '/dev/foreign',
            ),
          );
        } else {
          g.add('/mnt', device: '8:99');
        }
        expect((await s.cleanup()).success, isFalse);
        expect(g.unmounts, 0);
      },
    );
  }
  test('inventory or namespace failure refuses unsafe cleanup', () async {
    final g = MountGraph();
    final s = await ready(g);
    await root(s);
    g.failInventory = true;
    expect((await s.cleanup()).success, isFalse);
    expect(g.unmounts, 0);
    g.failInventory = false;
    g.ns = 'mnt:[3]';
    expect((await s.cleanup()).success, isFalse);
    expect(g.unmounts, 0);
  });
  test(
    'live children block cleanup before an unmount check/call race',
    () async {
      final g = MountGraph();
      final s = await ready(g);
      await root(s);
      g.idle = false;
      expect((await s.cleanup()).success, isFalse);
      expect(g.unmounts, 0);
    },
  );
  test('invalid or stacked inventory cannot create an ownership baseline', () {
    expect(() => MountRecord.parse('garbage'), throwsA(isA<Exception>()));
    expect(
      () => MountRecord.parse('1 0 0:1 / / rw shared:1 - overlay live rw'),
      throwsFormatException,
    );
    expect(
      () => MountRecord.parse(
        '1 0 0:1 / / rw - overlay live rw\n1 0 0:1 / /mnt rw - ext4 d rw',
      ),
      throwsFormatException,
    );
  });
  test(
    'mount path/source options outside the fixed layout are refused',
    () async {
      final g = MountGraph();
      final s = await ready(g);
      for (final args in [
        ['/dev/foreign', '/mnt'],
        ['--rbind', '/home', '/mnt/home'],
        ['-t', 'tmpfs', 'tmpfs', '/tmp/foreign'],
      ]) {
        expect(await s.mount(args), isFalse);
      }
      expect(g.commandLog, isEmpty);
    },
  );
}
