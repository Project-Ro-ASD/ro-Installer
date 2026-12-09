import 'dart:convert';
import 'dart:io';

import 'package:ro_installer/models/manual_plan_v2.dart';
import 'package:ro_installer/models/manual_v2_mount_layout.dart';
import 'package:test/test.dart';

/// The Windows fixture disk (ESP 1, MSR 2, NTFS 3, recovery 4, free from
/// 164864 MiB) with the given operations.
ManualPlanV2 plan(
  List<Map<String, dynamic>> ops, {
  bool newTable = false,
  List<Map<String, dynamic>>? subvolumes,
}) {
  final value =
      jsonDecode(
            File(
              'test/fixtures/manual_installation_plan_v2.json',
            ).readAsStringSync(),
          )
          as Map<String, dynamic>;
  value['operations'] = ops;
  value['newTable'] = newTable;
  if (subvolumes != null) value['subvolumes'] = subvolumes;
  return ManualPlanV2.fromJson(value);
}

Map<String, dynamic> create(
  int start,
  int size,
  String fs,
  String? mount, {
  List<String> options = const [],
  List<String> flags = const [],
}) => {
  'kind': 'create',
  'startMiB': start,
  'sizeMiB': size,
  'fileSystem': fs,
  'mountPoint': mount,
  'label': null,
  'mountOptions': options,
  'gptName': null,
  'flags': flags,
  'reservedPercent': fs == 'ext4' ? 5 : null,
};

const espKeep = {
  'kind': 'keep',
  'number': 1,
  'fileSystem': 'vfat',
  'mountPoint': '/boot/efi',
  'mountOptions': <String>[],
};
final boot = create(164864, 1024, 'ext4', '/boot');
final root = create(165888, 40960, 'btrfs', '/', options: ['noatime']);

/// keep ESP, /boot, / (Btrfs) and [more] after them (from 206848 MiB).
ManualPlanV2 withRoot(List<Map<String, dynamic>> more) =>
    plan([espKeep, boot, root, ...more]);

Map<String, Object?> describe(ManualV2Mount m) => {
  'mountPoint': m.mountPoint,
  'number': m.number,
  'type': m.type,
  'subvolume': m.subvolume,
  'options': m.options,
  'kept': m.kept,
  'protectedEsp': m.protectedEsp,
  'directoryMode': m.directoryMode,
  'rootMode': m.rootMode,
};

void main() {
  group('allowlist from the plan', () {
    test('fixture: depth order, separate /home drops the home subvolume', () {
      final value =
          jsonDecode(
                File(
                  'test/fixtures/manual_installation_plan_v2.json',
                ).readAsStringSync(),
              )
              as Map<String, dynamic>;
      final layout = ManualV2MountLayout.fromPlan(ManualPlanV2.fromJson(value));
      expect(layout.mounts.map((m) => m.mountPoint), [
        '/',
        '/boot',
        '/home',
        '/boot/efi',
        '/var/cache',
        '/var/log',
        '/var/tmp',
      ]);
      expect(layout.subvolumes, {
        'root': '/',
        'var_log': '/var/log',
        'var_cache': '/var/cache',
        'var_tmp': '/var/tmp',
      });
      expect(layout.rootNumber, 6);
      expect(layout.numbers, {1, 5, 6, 7});
      expect(layout.reusesEsp, isTrue);
      expect(layout.ownsTmp, isFalse);
      expect(describe(layout.mounts[0]), {
        'mountPoint': '/',
        'number': 6,
        'type': 'btrfs',
        'subvolume': 'root',
        'options': ['compress=zstd:1', 'noatime', 'rw', 'subvol=root'],
        'kept': false,
        'protectedEsp': false,
        'directoryMode': '0755',
        'rootMode': '0755',
      });
      expect(describe(layout.mounts[1]), {
        'mountPoint': '/boot',
        'number': 5,
        'type': 'ext4',
        'subvolume': null,
        'options': ['rw'],
        'kept': false,
        'protectedEsp': false,
        'directoryMode': '0555',
        'rootMode': '0755',
      });
      expect(describe(layout.mounts[2]), {
        'mountPoint': '/home',
        'number': 7,
        'type': 'xfs',
        'subvolume': null,
        'options': ['nodev', 'nosuid', 'rw'],
        'kept': false,
        'protectedEsp': false,
        'directoryMode': '0755',
        'rootMode': '0755',
      });
      // A kept ESP is mounted by the protected-ESP path, never writable whole.
      expect(describe(layout.mounts[3]), {
        'mountPoint': '/boot/efi',
        'number': 1,
        'type': 'vfat',
        'subvolume': null,
        'options': ['rw'],
        'kept': true,
        'protectedEsp': true,
        'directoryMode': '0700',
        'rootMode': null,
      });
      expect(describe(layout.mounts[6]), {
        'mountPoint': '/var/tmp',
        'number': 6,
        'type': 'btrfs',
        'subvolume': 'var_tmp',
        'options': ['compress=zstd:1', 'noatime', 'rw', 'subvol=var_tmp'],
        'kept': false,
        'protectedEsp': false,
        'directoryMode': '1777',
        'rootMode': '1777',
      });
      expect(layout.mounts[2].argv('/dev/vda7'), [
        '-t',
        'xfs',
        '-o',
        'nodev,nosuid,rw',
        '/dev/vda7',
        '/mnt/home',
      ]);
      expect(layout.mounts[0].target, '/mnt');
      expect(layout.mounts[4].target, '/mnt/var/cache');
    });

    test('separate /var, /tmp and custom paths; boot-only options are '
        'never passed at install time', () {
      final layout = ManualV2MountLayout.fromPlan(
        plan([
          espKeep,
          {
            'kind': 'resize',
            'number': 3,
            'sizeMiB': 102400,
            'fileSystem': 'ntfs',
            'mountPoint': '/win',
            'mountOptions': ['uid=1000', 'windows_names'],
          },
          create(102929, 1024, 'ext4', '/boot'),
          create(103953, 40960, 'btrfs', '/'),
          create(
            164864,
            8192,
            'ext4',
            '/var',
            options: ['noatime', 'nofail', 'x-systemd.device-timeout=10s'],
          ),
          create(173056, 2048, 'xfs', '/tmp', options: ['nodev', 'nosuid']),
          create(
            175104,
            4096,
            'btrfs',
            '/data',
            options: ['noauto', 'x-gvfs-show', 'x-systemd.automount'],
          ),
          create(179200, 1024, 'ext4', '/data/media', options: ['ro']),
          create(180224, 2048, 'swap', 'swap'),
        ]),
      );
      expect(layout.mounts.map((m) => m.mountPoint), [
        '/',
        '/boot',
        '/data',
        '/home',
        '/tmp',
        '/var',
        '/win',
        '/boot/efi',
        '/data/media',
      ]);
      // /var on its own partition takes var_log/var_cache/var_tmp with it.
      expect(layout.subvolumes, {'root': '/', 'home': '/home'});
      expect(layout.ownsTmp, isTrue);
      final by = {for (final m in layout.mounts) m.mountPoint: m};
      expect(by['/var']!.options, ['noatime', 'rw']);
      expect(by['/data']!.options, ['rw']);
      expect(by['/data/media']!.options, ['ro']);
      expect(by['/data/media']!.rootMode, isNull);
      expect(describe(by['/tmp']!), {
        'mountPoint': '/tmp',
        'number': 8,
        'type': 'xfs',
        'subvolume': null,
        'options': ['nodev', 'nosuid', 'rw'],
        'kept': false,
        'protectedEsp': false,
        'directoryMode': '1777',
        'rootMode': '1777',
      });
      // A resized (data-keeping) NTFS: ntfs3, read-only during the install
      // whatever the plan says (fstab keeps the plan's options), never chmod.
      expect(describe(by['/win']!), {
        'mountPoint': '/win',
        'number': 3,
        'type': 'ntfs3',
        'subvolume': null,
        'options': ['ro', 'uid=1000', 'windows_names'],
        'kept': true,
        'protectedEsp': false,
        'directoryMode': '0755',
        'rootMode': null,
      });
      expect(by['/home']!.subvolume, 'home');
      expect(layout.numbers, {1, 3, 5, 6, 7, 8, 9, 10});
    });

    test('a custom path equal to a subvolume path replaces only that one; '
        'deeper custom paths stay on their subvolume', () {
      final layout = ManualV2MountLayout.fromPlan(
        withRoot([
          create(206848, 1024, 'ext4', '/var/log'),
          create(207872, 1024, 'xfs', '/home/shared'),
        ]),
      );
      expect(layout.subvolumes, {
        'root': '/',
        'home': '/home',
        'var_cache': '/var/cache',
        'var_tmp': '/var/tmp',
      });
      expect(layout.mounts.map((m) => (m.mountPoint, m.subvolume)), [
        ('/', 'root'),
        ('/boot', null),
        ('/home', 'home'),
        ('/boot/efi', null),
        ('/home/shared', null),
        ('/var/cache', 'var_cache'),
        ('/var/log', null),
        ('/var/tmp', 'var_tmp'),
      ]);
    });

    test('a new table formats its ESP: plain mount, no protection', () {
      final layout = ManualV2MountLayout.fromPlan(
        plan([
          create(1, 600, 'vfat', '/boot/efi', flags: ['esp']),
          create(601, 1024, 'ext4', '/boot'),
          create(1625, 40960, 'btrfs', '/'),
        ], newTable: true),
      );
      final esp = layout.mounts.firstWhere((m) => m.mountPoint == '/boot/efi');
      expect(describe(esp), {
        'mountPoint': '/boot/efi',
        'number': 1,
        'type': 'vfat',
        'subvolume': null,
        'options': ['rw'],
        'kept': false,
        'protectedEsp': false,
        'directoryMode': '0700',
        'rootMode': null,
      });
      expect(layout.reusesEsp, isFalse);
    });

    test('a kept Btrfs root still gets fresh subvolumes', () {
      final layout = ManualV2MountLayout.fromPlan(
        plan([
          espKeep,
          create(164864, 1024, 'ext4', '/boot'),
          {
            'kind': 'keep',
            'number': 3,
            'fileSystem': 'btrfs',
            'mountPoint': '/',
            'mountOptions': <String>[],
          },
        ]),
      );
      expect(layout.mounts.first.subvolume, 'root');
      expect(layout.mounts.first.kept, isFalse);
      expect(layout.rootKept, isTrue);
      expect(layout.subvolumes.keys, [
        'root',
        'home',
        'var_log',
        'var_cache',
        'var_tmp',
      ]);
    });

    // Task 7: an ext4 or XFS root is one plain mount; nothing else changes.
    for (final fs in ['xfs', 'ext4']) {
      test('a $fs root is mounted whole, no subvolumes', () {
        final layout = ManualV2MountLayout.fromPlan(
          plan([
            espKeep,
            boot,
            create(165888, 40960, fs, '/', options: ['noatime']),
            create(206848, 1024, 'btrfs', '/home'),
          ]),
        );
        expect(layout.subvolumes, isEmpty);
        expect(
          [
            for (final m in layout.mounts)
              '${m.mountPoint} ${m.number} ${m.type} ${m.subvolume} '
                  '${m.options.join(',')} ${m.rootMode}',
          ],
          [
            '/ 6 $fs null noatime,rw 0755',
            '/boot 5 ext4 null rw 0755',
            '/home 7 btrfs null rw 0755',
            '/boot/efi 1 vfat null rw null',
          ],
        );
        expect(layout.rootNumber, 6);
        expect(layout.rootKept, isFalse);
      });
    }

    test('fails closed: a mount below a read-only one', () {
      for (final (name, ops) in [
        (
          'below a kept NTFS (read-only; since G3 the plan refuses it first)',
          [
            espKeep,
            boot,
            root,
            {
              'kind': 'keep',
              'number': 3,
              'fileSystem': 'ntfs',
              'mountPoint': '/win',
              'mountOptions': <String>[],
            },
            create(206848, 1024, 'ext4', '/win/linux'),
          ],
        ),
        (
          'below a read-only mount',
          [
            espKeep,
            boot,
            root,
            create(206848, 1024, 'ext4', '/srv', options: ['ro']),
            create(207872, 1024, 'ext4', '/srv/www'),
          ],
        ),
      ]) {
        expect(
          () => ManualV2MountLayout.fromPlan(plan(ops)),
          throwsFormatException,
          reason: name,
        );
      }
    });
  });

  group('binding the writer answer', () {
    final layout = ManualV2MountLayout.fromPlan(
      withRoot([create(206848, 1024, 'xfs', '/home')]),
    );
    Map<String, Object?> answer([int step = 7]) => {
      'step': step,
      'mounts': [
        for (final n in [1, 5, 6, 7])
          {'number': n, 'node': '/dev/vda$n', 'majorMinor': '252:$n'},
      ],
    };

    test('exactly the mounted numbers, each a node of the disk', () {
      final bound = ManualV2BoundMounts.bind(
        layout,
        '/dev/vda',
        7,
        answer(),
        reusesEspFedora: false,
      );
      expect(bound.node(layout.mounts.first), '/dev/vda6');
      expect(bound.majorMinor(layout.mounts.first), '252:6');
      expect(bound.topLevelArgv, [
        '-t',
        'btrfs',
        '-o',
        'subvolid=5',
        '/dev/vda6',
        '/mnt',
      ]);
      expect(bound.argv(layout.mounts[2]), [
        '-t',
        'xfs',
        '-o',
        'rw',
        '/dev/vda7',
        '/mnt/home',
      ]);
      expect(bound.disk, '/dev/vda');
      expect(bound.reusesEspFedora, isFalse);
    });

    test('D2: reusing EFI/fedora needs the protected (kept) ESP', () {
      final bound = ManualV2BoundMounts.bind(
        layout,
        '/dev/vda',
        7,
        answer(),
        reusesEspFedora: true,
      );
      expect(layout.reusesEsp, isTrue);
      expect(bound.reusesEspFedora, isTrue);
      final fresh = ManualV2MountLayout.fromPlan(
        plan([
          create(1, 600, 'vfat', '/boot/efi', flags: ['esp']),
          create(601, 1024, 'ext4', '/boot'),
          create(1625, 40960, 'btrfs', '/'),
        ], newTable: true),
      );
      final nodes = {
        'step': 1,
        'mounts': [
          for (final n in [1, 2, 3])
            {'number': n, 'node': '/dev/vda$n', 'majorMinor': '252:$n'},
        ],
      };
      expect(
        ManualV2BoundMounts.bind(
          fresh,
          '/dev/vda',
          1,
          nodes,
          reusesEspFedora: false,
        ).reusesEspFedora,
        isFalse,
      );
      expect(
        () => ManualV2BoundMounts.bind(
          fresh,
          '/dev/vda',
          1,
          nodes,
          reusesEspFedora: true,
        ),
        throwsFormatException,
      );
    });

    test('anything else is refused', () {
      final changes = <String, void Function(Map<String, dynamic>)>{
        'missing slot': (a) => (a['mounts'] as List).removeAt(1),
        'extra slot': (a) => (a['mounts'] as List).add({
          'number': 8,
          'node': '/dev/vda8',
          'majorMinor': '252:8',
        }),
        'twice': (a) => (a['mounts'] as List).add((a['mounts'] as List)[0]),
        'other disk': (a) => (a['mounts'] as List)[0]['node'] = '/dev/vdb1',
        'the disk': (a) => (a['mounts'] as List)[0]['node'] = '/dev/vda',
        'bad node': (a) => (a['mounts'] as List)[0]['node'] = '/dev/vda1 x',
        'bad maj:min': (a) => (a['mounts'] as List)[0]['majorMinor'] = '8',
        'shared node': (a) => (a['mounts'] as List)[1]['node'] = '/dev/vda1',
        'shared maj:min': (a) =>
            (a['mounts'] as List)[1]['majorMinor'] = '252:1',
        'extra key': (a) => a['extra'] = 1,
        'extra row key': (a) => (a['mounts'] as List)[0]['x'] = 1,
        'unsorted': (a) {
          final m = a['mounts'] as List;
          m.add(m.removeAt(0));
        },
      };
      changes.forEach((name, change) {
        final value = jsonDecode(jsonEncode(answer())) as Map<String, dynamic>;
        change(value);
        expect(
          () => ManualV2BoundMounts.bind(
            layout,
            '/dev/vda',
            7,
            value,
            reusesEspFedora: false,
          ),
          throwsFormatException,
          reason: name,
        );
      });
      expect(
        () => ManualV2BoundMounts.bind(
          layout,
          '/dev/vda',
          6,
          answer(),
          reusesEspFedora: false,
        ),
        throwsFormatException,
      );
      expect(
        () => ManualV2BoundMounts.bind(
          layout,
          '/dev/vda',
          7,
          null,
          reusesEspFedora: false,
        ),
        throwsFormatException,
      );
    });
  });

  group('Phase 2a / E: an edited subvolume list', () {
    Map<String, dynamic> sv(String name, String? mount, [String? c]) => {
      'name': name,
      'mountPoint': mount,
      'compress': c,
    };
    final edited = [
      sv('root', '/'),
      sv('var_log', '/var/log'),
      sv('data', '/srv/data', 'zstd'),
      sv('scratch', null, 'lzo'),
    ];

    test('creates exactly the list, root first, mounts only those with a '
        'mount point', () {
      final layout = ManualV2MountLayout.fromPlan(
        plan([
          espKeep,
          boot,
          create(165888, 40960, 'btrfs', '/', options: ['compress=zstd:1']),
        ], subvolumes: edited),
      );
      expect(layout.subvolumes, {
        'root': '/',
        'data': '/srv/data',
        'scratch': null,
        'var_log': '/var/log',
      });
      expect(layout.compression, {'data': 'zstd', 'scratch': 'lzo'});
      expect([for (final m in layout.mounts) m.mountPoint], [
        '/',
        '/boot',
        '/boot/efi',
        '/srv/data',
        '/var/log',
      ]);
      final data = layout.mounts.firstWhere((m) => m.subvolume == 'data');
      // G/E review E1: the root row's options (Btrfs takes `compress=` per
      // file system); the subvolume's own compression is only its property.
      expect(data.options, ['compress=zstd:1', 'rw', 'subvol=data']);
      expect(data.compress, 'zstd');
      expect(data.rootMode, '0755');
      final log = layout.mounts.firstWhere((m) => m.subvolume == 'var_log');
      expect(log.options, ['compress=zstd:1', 'rw', 'subvol=var_log']);
      expect(log.compress, isNull);
      expect(layout.mounts.first.options, [
        'compress=zstd:1',
        'rw',
        'subvol=root',
      ]);
    });

    test('a removed default stays removed; the default list is unchanged '
        'without one', () {
      final standard = ManualV2MountLayout.fromPlan(withRoot([]));
      expect(standard.subvolumes, {
        'root': '/',
        'home': '/home',
        'var_log': '/var/log',
        'var_cache': '/var/cache',
        'var_tmp': '/var/tmp',
      });
      expect(standard.compression, isEmpty);
      expect(standard.mounts.every((m) => m.compress == null), isTrue);
      final only = ManualV2MountLayout.fromPlan(
        plan([espKeep, boot, root], subvolumes: [sv('root', '/')]),
      );
      expect(only.subvolumes, {'root': '/'});
      expect([for (final m in only.mounts) m.mountPoint], [
        '/',
        '/boot',
        '/boot/efi',
      ]);
    });

    test('G/E review E5: subvolume mount points are re-checked against '
        'partition mount points and each other', () {
      ManualV2Subvolume v(String name, String? mount) =>
          ManualV2Subvolume(name, mount, null);
      const parts = {'/', '/boot', '/boot/efi', '/home', '/srv'};
      ManualV2MountLayout.checkSubvolumeMounts([
        v('root', '/'),
        v('data', '/data'),
        v('x', null),
        v('homes', '/homes'),
      ], parts);
      for (final bad in [
        [v('root', '/'), v('a', '/home')],
        [v('root', '/'), v('a', '/home/x')],
        [v('root', '/'), v('a', '/srv')],
        [v('root', '/'), v('a', '/boot')],
        [v('root', '/'), v('a', '/boot/efi/x')],
        [v('root', '/'), v('a', '/data'), v('b', '/data')],
        [v('root', '/'), v('a', '/')],
        [v('root', null)],
        [v('root', '/x')],
        [v('root', '/'), v('a', 'swap')],
        [v('root', '/'), v('a', '/data/')],
        [v('root', '/'), v('a', '/srv/../etc')],
        [v('root', '/'), v('a', 'data')],
      ]) {
        expect(
          () => ManualV2MountLayout.checkSubvolumeMounts(bad, parts),
          throwsFormatException,
          reason: '${[for (final x in bad) '${x.name}:${x.mountPoint}']}',
        );
      }
    });

    test('a subvolume at /tmp is the target /tmp (no scratch tmpfs)', () {
      final layout = ManualV2MountLayout.fromPlan(
        plan([espKeep, boot, root], subvolumes: [sv('root', '/'), sv('t', '/tmp')]),
      );
      expect(layout.ownsTmp, isTrue);
      expect(
        layout.mounts.firstWhere((m) => m.subvolume == 't').rootMode,
        '1777',
      );
    });
  });

}
