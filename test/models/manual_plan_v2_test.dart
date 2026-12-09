import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:test/test.dart';
import 'package:ro_installer/models/gpt_disk_snapshot.dart';
import 'package:ro_installer/models/manual_installation_plan.dart';
import 'package:ro_installer/models/manual_plan_v2.dart';
import 'package:ro_installer/services/helper_protocol.dart';

Map<String, dynamic> _read(String name) =>
    jsonDecode(File('test/fixtures/$name').readAsStringSync())
        as Map<String, dynamic>;
Map<String, dynamic> fixtureV2() => _read('manual_installation_plan_v2.json');
Map<String, dynamic> resolvedV2() =>
    _read('manual_installation_plan_v2_resolved.json');
T copy<T>(T value) => jsonDecode(jsonEncode(value)) as T;

/// The same disk at another logical sector size (byte offsets unchanged).
Map<String, dynamic> withSector(Map<String, dynamic> value, int sector) {
  final v = copy(value);
  final s = v['snapshot'] as Map<String, dynamic>;
  for (final p in s['partitions'] as List) {
    p['startSector'] = (p['startSector'] as int) * 512 ~/ sector;
    p['endSector'] = ((p['endSector'] as int) + 1) * 512 ~/ sector - 1;
  }
  final total = (s['device']['size'] as int) ~/ sector;
  final reserved =
      (max((s['entryCount'] as int) * (s['entryBytes'] as int), 16384) +
          sector -
          1) ~/
      sector;
  s['logicalSectorBytes'] = sector;
  s['firstUsableSector'] = 1048576 ~/ sector;
  s['lastUsableSector'] = total - reserved - 2;
  s['backupEntriesLba'] = total - reserved - 1;
  return v;
}

Map<String, dynamic> create(
  int start,
  int size, [
  String fs = 'ext4',
  String? mount,
  Map<String, dynamic> extra = const {},
]) => {
  'kind': 'create',
  'startMiB': start,
  'sizeMiB': size,
  'fileSystem': fs,
  'mountPoint': mount,
  'label': null,
  'mountOptions': <String>[],
  'gptName': null,
  'flags': <String>[],
  'reservedPercent': fs == 'ext4' ? 5 : null,
  ...extra,
};

List<Map<String, dynamic>> standardCreates() => [
  create(1, 600, 'vfat', '/boot/efi', {
    'flags': ['esp'],
  }),
  create(601, 1024, 'ext4', '/boot'),
  create(1625, 40 * 1024, 'btrfs', '/'),
];

Map<String, dynamic> op(
  Map<String, dynamic> v, {
  String? kind,
  int? number,
  String? mount,
}) => (v['operations'] as List).cast<Map<String, dynamic>>().firstWhere(
  (o) =>
      (kind == null || o['kind'] == kind) &&
      (number == null || o['number'] == number) &&
      (mount == null || o['mountPoint'] == mount),
);

String? codeOf(Map<String, dynamic> v) {
  try {
    ManualPlanV2.fromJson(v);
    return null;
  } on ManualPlanV2Error catch (error) {
    return error.code;
  }
}

/// Mutations with the code both sides must reject them with.
final rejections = <(String, void Function(Map<String, dynamic>))>[
  ('shape', (v) => v['schemaVersion'] = 1),
  ('shape', (v) => v['mode'] = 'replace'),
  ('shape', (v) => v['newTable'] = 0),
  ('shape', (v) => v['extra'] = 1),
  ('shape', (v) => (v['operations'] as List).add(<dynamic>[])),
  ('shape', (v) => op(v, mount: '/')['path'] = '/dev/vda6'),
  ('shape', (v) => op(v, mount: '/').remove('label')),
  (
    'too_many_operations',
    (v) => (v['operations'] as List).addAll(
      List.generate(65, (_) => {'kind': 'delete', 'number': 2}),
    ),
  ),
  ('kind', (v) => op(v, mount: '/')['kind'] = 'move'),
  ('kind', (v) => op(v, mount: '/')['kind'] = ['create']),
  ('number', (v) => op(v, kind: 'keep')['number'] = 0),
  ('number', (v) => op(v, kind: 'keep')['number'] = true),
  ('size', (v) => op(v, mount: '/')['sizeMiB'] = 0),
  ('size', (v) => op(v, mount: '/')['sizeMiB'] = 1.5),
  ('size', (v) => op(v, mount: '/')['startMiB'] = -1),
  ('file_system', (v) => op(v, mount: '/')['fileSystem'] = 'ntfs'),
  ('file_system', (v) => op(v, kind: 'resize')['fileSystem'] = 'vfat'),
  ('file_system', (v) => op(v, kind: 'keep')['fileSystem'] = 'none'),
  ('mount_point', (v) => op(v, mount: '/home')['mountPoint'] = 'home'),
  ('mount_point', (v) => op(v, mount: '/home')['mountPoint'] = '/home/../etc'),
  ('mount_point', (v) => op(v, mount: '/home')['mountPoint'] = '/home/a b'),
  ('mount_point', (v) => op(v, mount: '/home')['mountPoint'] = '/usr'),
  ('mount_point', (v) => op(v, mount: '/home')['mountPoint'] = '/boot/grub'),
  ('mount_point', (v) => op(v, mount: '/home')['mountPoint'] = '/boot/efi/x'),
  ('mount_point', (v) => op(v, mount: '/home')['mountPoint'] = '/proc/x'),
  ('mount_point', (v) => op(v, mount: '/home')['mountPoint'] = '/.hidden'),
  (
    'mount_point',
    (v) => op(v, mount: '/home')['mountPoint'] = '/a/b/c/d/e/f/g/h/i',
  ),
  ('mount_point', (v) => op(v, mount: '/home')['mountPoint'] = '/höme'),
  ('mount_point', (v) => op(v, mount: '/home')['mountPoint'] = 7),
  (
    'mount_fs',
    (v) => op(v, mount: '/boot')
      ..['fileSystem'] = 'btrfs'
      ..['reservedPercent'] = null,
  ),
  (
    'mount_fs',
    (v) => op(v, mount: '/home')
      ..['fileSystem'] = 'swap'
      ..['label'] = null
      ..['mountOptions'] = [],
  ),
  (
    'mount_fs',
    (v) => op(v, mount: 'swap')
      ..['fileSystem'] = 'ext4'
      ..['reservedPercent'] = 5,
  ),
  ('mount_fs', (v) => op(v, kind: 'resize')['mountPoint'] = '/home'),
  (
    'mount_fs',
    (v) => op(v, mount: '/home')
      ..['fileSystem'] = 'none'
      ..['label'] = null
      ..['mountOptions'] = [],
  ),
  ('label', (v) => op(v, mount: '/home')['label'] = 'x' * 13),
  ('label', (v) => op(v, mount: '/home')['label'] = '-home'),
  ('label', (v) => op(v, mount: '/home')['label'] = 'ho me'),
  ('label', (v) => op(v, mount: '/boot')['label'] = 'x' * 17),
  ('label', (v) => op(v, mount: '/')['label'] = 'x' * 65),
  ('label', (v) => op(v, mount: '/')['label'] = 3),
  ('gpt_name', (v) => op(v, mount: '/')['gptName'] = 'x' * 37),
  ('gpt_name', (v) => op(v, mount: '/')['gptName'] = 'ro\troot'),
  ('gpt_name', (v) => op(v, mount: '/')['gptName'] = 'kök'),
  ('flags', (v) => op(v, mount: '/')['flags'] = ['legacy_boot']),
  ('flags', (v) => op(v, mount: '/')['flags'] = 'esp'),
  ('flags', (v) => op(v, mount: '/')['flags'] = ['esp']),
  ('flags', (v) => op(v, mount: '/')['flags'] = ['msftdata']),
  ('flags', (v) => op(v, mount: '/home')['flags'] = ['esp', 'msftdata']),
  ('flags', (v) => op(v, mount: '/home')['flags'] = ['bios_grub']),
  ('reserved_percent', (v) => op(v, mount: '/boot')['reservedPercent'] = 51),
  ('reserved_percent', (v) => op(v, mount: '/boot')['reservedPercent'] = null),
  ('reserved_percent', (v) => op(v, mount: '/')['reservedPercent'] = 5),
  ('mount_options', (v) => op(v, mount: '/')['mountOptions'] = ['subvol=root']),
  (
    'mount_options',
    (v) => op(v, mount: '/')['mountOptions'] = ['compress=zstd:16'],
  ),
  (
    'mount_options',
    (v) =>
        op(v, mount: '/')['mountOptions'] = ['compress=zstd', 'compress=lzo'],
  ),
  (
    'mount_options',
    (v) => op(v, mount: '/')['mountOptions'] = [
      'compress=zstd',
      'compress-force=lzo',
    ],
  ),
  (
    'mount_options',
    (v) => op(v, mount: '/')['mountOptions'] = ['noatime', 'relatime'],
  ),
  ('mount_options', (v) => op(v, mount: '/')['mountOptions'] = ['ro']),
  ('mount_options', (v) => op(v, mount: '/')['mountOptions'] = ['noexec']),
  (
    'mount_options',
    (v) => op(v, mount: '/')['mountOptions'] = ['data=journal'],
  ),
  ('mount_options', (v) => op(v, mount: '/')['mountOptions'] = ['commit=301']),
  ('mount_options', (v) => op(v, mount: '/')['mountOptions'] = [' noatime']),
  ('mount_options', (v) => op(v, mount: '/')['mountOptions'] = 'noatime'),
  ('mount_options', (v) => op(v, mount: 'swap')['mountOptions'] = ['discard']),
  ('mount_options', (v) => op(v, kind: 'resize')['mountOptions'] = ['noatime']),
  ('mount_options', (v) => op(v, mount: '/boot')['mountOptions'] = ['noauto']),
  (
    'mount_options',
    (v) => op(v, mount: '/home')['mountOptions'] = ['uid=65536'],
  ),
  ('noop', (v) => op(v, kind: 'keep')['mountPoint'] = null),
  (
    'duplicate_slot',
    (v) => (v['operations'] as List).add({'kind': 'delete', 'number': 3}),
  ),
  ('overlap', (v) => (v['operations'] as List).add(create(102929, 1, 'none'))),
  (
    'unknown_slot',
    (v) => (v['operations'] as List).add({'kind': 'delete', 'number': 9}),
  ),
  (
    'protected_slot',
    (v) => (v['operations'] as List).add({'kind': 'delete', 'number': 4}),
  ),
  ('esp_type', (v) => op(v, kind: 'keep')['number'] = 2),
  (
    'esp_type',
    (v) => op(v, mount: '/home')
      ..['mountPoint'] = '/boot/efi'
      ..['fileSystem'] = 'vfat'
      ..['label'] = null
      ..['mountOptions'] = [],
  ),
  ('resize_type', (v) => op(v, kind: 'resize')['number'] = 2),
  (
    'noop',
    (v) => op(v, kind: 'resize')['sizeMiB'] = (335544320 - 1083392) ~/ 2048,
  ),
  ('outside_disk', (v) => op(v, mount: 'swap')['sizeMiB'] = 262144),
  ('outside_disk', (v) => op(v, mount: '/boot')['startMiB'] = 0),
  ('below_minimum', (v) => op(v, mount: '/')['sizeMiB'] = 10239),
  ('below_minimum', (v) => op(v, mount: '/boot')['sizeMiB'] = 511),
  ('below_minimum', (v) => op(v, mount: '/home')['sizeMiB'] = 299),
  ('below_minimum', (v) => op(v, mount: 'swap')['sizeMiB'] = 31),
  ('overlap', (v) => op(v, mount: '/')['sizeMiB'] = 70000),
  ('overlap', (v) => op(v, kind: 'resize')['sizeMiB'] = 102401),
  (
    'duplicate_mount',
    (v) => op(v, mount: '/home')
      ..['mountPoint'] = '/'
      ..['mountOptions'] = [],
  ),
  ('no_root', (v) => op(v, mount: '/')['mountPoint'] = '/srv'),
  ('no_esp', (v) => op(v, kind: 'keep')['mountPoint'] = '/srv'),
  ('snapshot', (v) => v['snapshot']['schemaVersion'] = 2),
  ('mount_point', (v) => op(v, mount: '/home')['mountPoint'] = path129),
  ('mount_point', (v) => op(v, mount: '/home')['mountPoint'] = '/${'b' * 65}'),
  ('label', (v) => op(v, mount: 'swap')['label'] = 'x' * 16),
  (
    'flags',
    (v) => op(v, mount: '/home')
      ..['mountPoint'] = '/boot/efi'
      ..['fileSystem'] = 'vfat'
      ..['label'] = null
      ..['mountOptions'] = []
      ..['flags'] = ['msftdata'],
  ),
  (
    'mount_options',
    (v) => op(v, mount: '/home')['mountOptions'] = ['uid=0100'],
  ),
  (
    'mount_options',
    (v) => op(v, mount: '/')['mountOptions'] = ['compress=zstd:0'],
  ),
  ('mount_options', (v) => op(v, mount: '/')['mountOptions'] = ['commit=0']),
  ('mount_options', (v) => op(v, kind: 'keep')['mountOptions'] = ['umask=08']),
  // Final fixes G3/G4 (same cases as manual_plan_v2_test.py).
  (
    'below_kept',
    (v) {
      op(v, kind: 'resize')['mountPoint'] = '/win';
      (v['operations'] as List).add(create(260000, 1024, 'ext4', '/win/linux'));
    },
  ),
  (
    'below_kept',
    (v) {
      op(v, kind: 'resize')['mountPoint'] = '/data';
      op(v, mount: '/home')['mountPoint'] = '/data/home';
    },
  ),
  (
    'esp_mount',
    (v) {
      op(v, kind: 'keep')['mountPoint'] = '/srv/efi';
      (v['operations'] as List).add(secondEsp());
    },
  ),
  (
    'esp_mount',
    (v) {
      op(v, kind: 'keep')['mountPoint'] = '/win';
      (v['operations'] as List).add(secondEsp());
    },
  ),
  (
    'mount_point',
    (v) => op(v, mount: '/home')
      ..['mountPoint'] = '/efi'
      ..['fileSystem'] = 'vfat'
      ..['label'] = null
      ..['mountOptions'] = [],
  ),
  ('mount_point', (v) => op(v, mount: '/home')['mountPoint'] = '/efi/x'),
  // Phase 2a / F: LUKS2 only under a new, mounted Btrfs/ext4/XFS (never /boot);
  // an encrypted / needs a separate /boot.
  ('encrypt', (v) => op(v, mount: '/home')['encrypt'] = 1),
  ('encrypt', (v) => op(v, mount: '/home')['encrypt'] = null),
  ('encrypt', (v) => op(v, mount: 'swap')['encrypt'] = true),
  ('encrypt', (v) => op(v, mount: '/boot')['encrypt'] = true),
  (
    'encrypt',
    (v) => (v['operations'] as List).add(
      create(260000, 64, 'ext4', null, {'encrypt': true}),
    ),
  ),
  (
    'encrypt',
    (v) => (v['operations'] as List)
      ..removeWhere((o) => o['kind'] == 'keep')
      ..add({...secondEsp(), 'encrypt': true}),
  ),
  ('shape', (v) => op(v, kind: 'keep')['encrypt'] = true),
  ('shape', (v) => op(v, kind: 'resize')['encrypt'] = false),
  (
    'encrypt_boot',
    (v) {
      op(v, mount: '/')['encrypt'] = true;
      op(v, mount: '/boot')['mountPoint'] = '/data';
    },
  ),
];

Map<String, dynamic> secondEsp() => create(260000, 600, 'vfat', '/boot/efi', {
  'flags': ['esp'],
});

/// A 128-character custom path of eight components, and one character more.
final path128 = '/${List.filled(8, 'c' * 15).join('/')}';
final path129 = '${path128}x';

/// Every size, length and value exactly at its limit.
void boundaries(Map<String, dynamic> v) {
  v['newTable'] = true;
  v['operations'] = [
    create(1, 256, 'vfat', '/boot/efi', {
      'flags': ['esp'],
      'label': 'x' * 11,
      'mountOptions': ['uid=65535', 'gid=0', 'umask=0077'],
    }),
    create(257, 512, 'ext4', '/boot', {
      'reservedPercent': 50,
      'label': 'x' * 16,
      'mountOptions': ['commit=300'],
    }),
    create(769, 10240, 'btrfs', '/', {
      'label': 'x' * 64,
      'gptName': 'x' * 36,
      'mountOptions': ['compress=zstd:15', 'commit=1'],
    }),
    create(11009, 32, 'ext4', '/data', {'reservedPercent': 0}),
    create(11041, 300, 'xfs', '/srv', {'label': 'x' * 12}),
    create(11341, 32, 'swap', 'swap', {'label': 'x' * 15}),
    create(11373, 256, 'btrfs', '/var'),
    create(11629, 32, 'ext4', path128),
    create(11661, 32, 'ext4', '/${'b' * 64}'),
  ];
}

/// Accepted variants: canonicalisation, new tables, deletes, shrinks, grows.
final acceptances = <void Function(Map<String, dynamic>)>[
  (_) {},
  boundaries,
  (v) => (v['operations'] as List).setAll(
    0,
    (v['operations'] as List).reversed.toList(),
  ),
  (v) => op(v, mount: '/home')
    ..['mountPoint'] = '//srv//data/'
    ..['label'] = ''
    ..['gptName'] = '  Ro   home  '
    ..['flags'] = ['hidden', 'boot', 'hidden']
    ..['mountOptions'] = ['nosuid', 'noatime', 'nosuid'],
  (v) => (v['operations'] as List)[0] = {
    'kind': 'format',
    'number': 1,
    'fileSystem': 'vfat',
    'mountPoint': '/boot/efi',
    'label': 'efi_1',
    'mountOptions': ['umask=0077', 'shortname=mixed'],
    'gptName': 'EFI',
    'flags': ['esp', 'boot'],
    'reservedPercent': null,
  },
  (v) => (v['operations'] as List).add({'kind': 'delete', 'number': 2}),
  (v) => (v['operations'] as List).addAll([
    {'kind': 'delete', 'number': 2},
    create(513, 16, 'none', null, {
      'flags': ['bios_grub'],
    }),
  ]),
  (v) => (v['operations'] as List).addAll([
    create(260000, 64, 'vfat', '/srv', {
      'flags': ['msftdata'],
      'label': 'shared',
      'mountOptions': ['uid=1000', 'gid=1000', 'umask=022'],
    }),
    create(260064, 64, 'swap', 'swap'),
    create(260128, 300, 'xfs', '/tmp', {
      'mountOptions': ['noexec', 'nodev', 'x-systemd.device-timeout=30s'],
    }),
  ]),
  (v) {
    v['snapshot']['partitions'][3]['typeGuid'] =
        ManualInstallationPlan.rootTypeGuid;
    v['snapshot']['partitions'][3]['attributesHex'] = '0000000000000000';
    (v['operations'] as List).add({
      'kind': 'resize',
      'number': 4,
      'sizeMiB': 512,
      'fileSystem': 'btrfs',
      'mountPoint': '/data',
      'mountOptions': ['compress=zstd:3', 'ssd'],
    });
  },
  (v) {
    v['snapshot']['partitions'][3]['attributesHex'] = '0000000000000000';
    v['operations'] = [
      op(v, kind: 'keep'),
      {
        'kind': 'resize',
        'number': 3,
        'sizeMiB': 163312,
        'fileSystem': 'ntfs',
        'mountPoint': '/win',
        'mountOptions': ['windows_names', 'uid=1000'],
      },
      {'kind': 'delete', 'number': 4},
      create(164864, 1024, 'ext4', '/boot', {
        'mountOptions': ['errors=remount-ro', 'data=ordered', 'commit=60'],
      }),
      create(165888, 40 * 1024, 'xfs', '/'),
    ];
  },
  (v) {
    v['newTable'] = true;
    v['operations'] = standardCreates().reversed.toList();
  },
  (v) {
    v['newTable'] = true;
    v['operations'] = [
      ...standardCreates(),
      create(42585, 1, 'none', null, {
        'flags': ['bios_grub'],
      }),
      create(42586, 20 * 1024, 'ext4', '/home', {
        'reservedPercent': 0,
        'label': 'home',
      }),
    ];
  },
  // Final fixes G3/G4: a path that only shares a prefix with a kept mount is
  // not below it; an ESP that is not kept may be replaced by a new one.
  (v) {
    op(v, kind: 'resize')['mountPoint'] = '/win';
    op(v, mount: '/home')['mountPoint'] = '/window';
    (v['operations'] as List)
      ..removeWhere((o) => o['kind'] == 'keep')
      ..add(secondEsp());
  },
  // Phase 2a / F: encrypted root and /home beside a plain /boot; `false` is
  // canonicalised away; an encrypted data path; a new table.
  (v) {
    op(v, mount: '/')['encrypt'] = true;
    op(v, mount: '/home')['encrypt'] = true;
  },
  (v) => op(v, mount: '/')['encrypt'] = false,
  (v) => (v['operations'] as List).add(
    create(260000, 300, 'xfs', '/srv/data', {'encrypt': true}),
  ),
  (v) {
    v['newTable'] = true;
    v['operations'] = [
      for (final o in standardCreates())
        o['mountPoint'] == '/' ? {...o, 'encrypt': true} : o,
    ];
  },
  // Phase 2a / C: no separate /boot (it lives in the root) for every root
  // file system; an XFS root no longer needs one (boot_required is gone).
  for (final fs in const ['btrfs', 'ext4', 'xfs'])
    (v) {
      op(v, mount: '/')
        ..['fileSystem'] = fs
        ..['label'] = null
        ..['mountOptions'] = []
        ..['reservedPercent'] = fs == 'ext4' ? 1 : null;
      op(v, mount: '/boot')['mountPoint'] = '/data';
    },
];

const _pools = <String, List<Object?>>{
  'encrypt': [true, false, 1, 'yes'],
  'kind': ['create', 'delete', 'format', 'keep', 'resize', 'move', null],
  'number': [1, 2, 3, 4, 5, 9, 0, true, '3'],
  'startMiB': [0, 1, 513, 102929, 164864, 260000, -1, 1.5],
  'sizeMiB': [1, 16, 64, 300, 1024, 10239, 10240, 102400, 163311, 262144, 0],
  'fileSystem': [
    'btrfs',
    'ext4',
    'xfs',
    'vfat',
    'swap',
    'none',
    'ntfs',
    'fat32',
    null,
  ],
  'mountPoint': [
    '/',
    '/home',
    '/home/',
    '//srv//x/',
    '/boot',
    '/boot/efi',
    '/var',
    '/tmp',
    'swap',
    null,
    '',
    '/usr',
    '/usr/local',
    '/boot/x',
    '/.x',
    '/a b',
    '/höme',
    'home',
    5,
  ],
  'label': [
    null,
    '',
    'RoASD',
    'efi',
    'xxxxxxxxxxxx',
    'xxxxxxxxxxxxx',
    'xxxxxxxxxxxxxxxxx',
    '-a',
    'a.b',
    'ä',
    3,
  ],
  'gptName': [
    null,
    '',
    '  a  b ',
    'xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx',
    'xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx',
    'a\tb',
    'Ro ASD',
    'é',
  ],
  'flags': [
    <String>[],
    ['esp'],
    ['boot', 'hidden'],
    ['hidden', 'hidden'],
    ['msftdata'],
    ['bios_grub'],
    ['esp', 'msftdata'],
    ['x'],
    'esp',
  ],
  'mountOptions': [
    <String>[],
    ['noatime'],
    ['noatime', 'compress=zstd:3'],
    ['compress=zstd:16'],
    ['ro'],
    ['nodev', 'nosuid'],
    ['umask=0077'],
    ['uid=65536'],
    ['uid=1000', 'gid=1000'],
    ['discard', 'nodiscard'],
    ['data=journal'],
    ['commit=300'],
    ['commit=301'],
    ['x-systemd.device-timeout=30s'],
    ['noauto', 'x-systemd.automount'],
    'noatime',
    [' noatime'],
    ['ü'],
    ['uid=0100'],
    ['compress=zstd:0'],
    ['commit=0'],
  ],
  'reservedPercent': [null, 0, 5, 50, 51, -1, true],
};

/// Deterministic random mutations of the fixture, valid and invalid.
List<Map<String, dynamic>> fuzzCases(int count) {
  final random = Random(20261208);
  T pick<T>(List<T> list) => list[random.nextInt(list.length)];
  final cases = <Map<String, dynamic>>[];
  for (var i = 0; i < count; i++) {
    final v = withSector(fixtureV2(), pick([512, 512, 4096]));
    final ops = v['operations'] as List;
    for (var n = 1 + random.nextInt(3); n > 0; n--) {
      final choice = random.nextInt(10);
      if (choice == 0) {
        ops.add(<String, dynamic>{
          'kind': 'delete',
          'number': pick([2, 3, 4, 9]),
        });
      } else if (choice == 1) {
        ops.add(create(pick([513, 260000, 102929]), pick([16, 64, 1024])));
      } else if (choice == 2 && ops.isNotEmpty) {
        ops.removeAt(random.nextInt(ops.length));
      } else if (choice == 3) {
        v['newTable'] = !(v['newTable'] as bool);
      } else if (ops.isNotEmpty) {
        final target = ops[random.nextInt(ops.length)] as Map<String, dynamic>;
        final key = pick(_pools.keys.toList());
        target[key] = copy(pick(_pools[key]!));
      }
    }
    cases.add(v);
  }
  return cases;
}

Map<String, dynamic> dartResult(Map<String, dynamic> v) {
  Map<String, dynamic> run(Map<String, dynamic> Function() f) {
    try {
      return {'ok': f()};
    } on ManualPlanV2Error catch (error) {
      return {'error': error.code};
    }
  }

  final request = {
    for (final e in v.entries)
      if (e.key != 'snapshot') e.key: e.value,
  };
  return {
    'request': run(() => ManualPlanV2Request.fromJson(copy(request)).json),
    'plan': run(() => ManualPlanV2.fromJson(copy(v)).intentJson),
  };
}

Future<List<dynamic>> pythonResults(List<Map<String, dynamic>> cases) async {
  final process = await Process.start('python3', [
    '-I',
    '-B',
    'test/scripts/manual_plan_v2_parity.py',
  ]);
  process.stdin.add(
    utf8.encode(
      jsonEncode([
        for (final v in cases)
          {
            'snapshot': v['snapshot'],
            'request': {
              for (final e in v.entries)
                if (e.key != 'snapshot') e.key: e.value,
            },
          },
      ]),
    ),
  );
  await process.stdin.close();
  final out = await process.stdout.transform(utf8.decoder).join();
  final err = await process.stderr.transform(utf8.decoder).join();
  expect(await process.exitCode, 0, reason: err);
  return jsonDecode(out) as List;
}

/// The fixture's snapshot as the v2 probe reports it (partitionTable, names).
Map<String, dynamic> withNames(Map<String, dynamic> value) {
  final v = copy(value);
  final s = v['snapshot'] as Map<String, dynamic>;
  s['schemaVersion'] = 2;
  s['partitionTable'] = 'gpt';
  const names = [
    'EFI system partition',
    'Microsoft reserved',
    'Türkçe ğ 😀',
    '',
  ];
  var i = 0;
  for (final p in s['partitions'] as List) {
    p['name'] = names[i++ % names.length];
  }
  return v;
}

/// The same disk without a usable GPT (blank or MBR): new table only.
Map<String, dynamic> otherDisk(Map<String, dynamic> value) {
  final v = copy(value);
  final s = v['snapshot'] as Map<String, dynamic>;
  v['snapshot'] = {
    'schemaVersion': 2,
    'partitionTable': 'other',
    'device': s['device'],
    'logicalSectorBytes': s['logicalSectorBytes'],
    'tableFingerprint': 'c' * 64,
    'partitions': <Object>[],
    'reason': 'blank',
    'kernelPartitions': <Object>[],
    'signature': null,
  };
  return v;
}

Map<String, dynamic> snap(Map<String, dynamic> v) =>
    v['snapshot'] as Map<String, dynamic>;
Map<String, dynamic> row0(Map<String, dynamic> v) =>
    (snap(v)['partitions'] as List).first as Map<String, dynamic>;

/// v2 snapshot shapes the helper rejects ('snapshot') or plans it refuses.
final snapshotV2Cases = <(String, Map<String, dynamic> Function())>[
  ('ok', () => withNames(fixtureV2())),
  ('ok', () => withSector(withNames(fixtureV2()), 4096)),
  ('ok', () => withNames(fixtureV2())..['newTable'] = false),
  (
    'ok',
    () => otherDisk(fixtureV2())
      ..['newTable'] = true
      ..['operations'] = standardCreates(),
  ),
  (
    'ok',
    () => withNames(fixtureV2())
      ..['newTable'] = true
      ..['operations'] = standardCreates(),
  ),
  ('new_table_required', () => otherDisk(fixtureV2())),
  ('ok', () => withNames(fixtureV2()).also((v) => row0(v)['name'] = 'x' * 36)),
  ('ok', () => withNames(fixtureV2()).also((v) => row0(v)['name'] = '😀' * 18)),
  (
    'ok',
    () => withNames(fixtureV2()).also((v) => row0(v)['name'] = 'a\u0000b'),
  ),
  (
    'snapshot',
    () => withNames(fixtureV2()).also((v) => row0(v)['name'] = 'x' * 37),
  ),
  (
    'snapshot',
    () => withNames(fixtureV2()).also((v) => row0(v)['name'] = '😀' * 18 + 'x'),
  ),
  (
    'snapshot',
    () => withNames(fixtureV2()).also((v) => row0(v)['name'] = 'x\u0000'),
  ),
  (
    'snapshot',
    () => withNames(fixtureV2()).also((v) => row0(v)['name'] = null),
  ),
  ('snapshot', () => withNames(fixtureV2()).also((v) => row0(v)['name'] = 7)),
  (
    'snapshot',
    () => withNames(fixtureV2()).also((v) => row0(v).remove('name')),
  ),
  ('snapshot', () => fixtureV2().also((v) => row0(v)['name'] = '')),
  (
    'snapshot',
    () => withNames(fixtureV2()).also((v) => snap(v).remove('partitionTable')),
  ),
  (
    'snapshot',
    () => withNames(fixtureV2()).also((v) => snap(v)['partitionTable'] = 'mbr'),
  ),
  (
    'snapshot',
    () => withNames(fixtureV2()).also((v) => snap(v)['schemaVersion'] = 3),
  ),
  (
    'snapshot',
    () => withNames(
      fixtureV2(),
    ).also((v) => row0(v)['typeGuid'] = 'C12A7328-F81F-11D2-BA4B-00A0C93EC93B'),
  ),
  (
    'snapshot',
    () => withNames(
      fixtureV2(),
    ).also((v) => snap(v)['diskGuid'] = '1111111A-1111-1111-1111-111111111111'),
  ),
  (
    'snapshot',
    () => otherDisk(fixtureV2()).also((v) => snap(v)['partitions'] = [{}]),
  ),
  (
    'snapshot',
    () => otherDisk(
      fixtureV2(),
    ).also((v) => snap(v)['tableFingerprint'] = 'C' * 64),
  ),
  (
    'snapshot',
    () => otherDisk(
      fixtureV2(),
    ).also((v) => snap(v)['logicalSectorBytes'] = 1024),
  ),
  (
    'snapshot',
    () => otherDisk(fixtureV2()).also((v) => snap(v)['schemaVersion'] = 1),
  ),
  ('snapshot', () => otherDisk(fixtureV2()).also((v) => snap(v)['extra'] = 1)),
  // 64 entries are a v2 snapshot's cap (32 for v1).
  ('slots', () => manyEntries(withNames(fixtureV2()), 64)),
  ('snapshot', () => manyEntries(withNames(fixtureV2()), 65)),
  ('snapshot', () => manyEntries(fixtureV2(), 33)),
  ('ok', () => manyEntries(fixtureV2(), 32)),
];

/// The fixture's disk with `count` small extra entries behind its own (the
/// plan then exceeds 64 final entries or not; the snapshot cap is the point).
Map<String, dynamic> manyEntries(Map<String, dynamic> value, int count) {
  final v = copy(value);
  final rows = snap(v)['partitions'] as List;
  final named = snap(v)['schemaVersion'] == 2;
  for (var n = rows.length + 1; n <= count; n++) {
    rows.add({
      'number': n + 4,
      'startSector': 340000000 + n * 4096,
      'endSector': 340000000 + n * 4096 + 2047,
      'typeGuid': '0fc63daf-8483-4772-8e79-3d69d8477de4',
      'partitionGuid':
          '00000000-0000-0000-0000-${(n + 4096).toRadixString(16).padLeft(12, '0')}',
      'attributesHex': '0000000000000000',
      if (named) 'name': 'p$n',
    });
  }
  // Creates fill the rest of the disk: 64 final entries is 'slots' only above it.
  v['operations'] = [
    ...(v['operations'] as List).where((o) => o['kind'] != 'create'),
    ...(v['operations'] as List).where((o) => o['kind'] == 'create').take(2),
  ];
  return v;
}

extension<T> on T {
  T also(void Function(T) f) {
    f(this);
    return this;
  }
}

/// Phase 2a / E: a subvolume list entry.
Map<String, dynamic> subvolume(
  Object? name, [
  Object? mount,
  Object? compress,
]) => {'name': name, 'mountPoint': mount, 'compress': compress};

List<Map<String, dynamic>> subvolumeList() => [
  subvolume('var_log', '/var/log'),
  subvolume('root', '/'),
  subvolume('data', '/srv/data/', 'zstd'),
  subvolume('scratch', null, 'lzo'),
];

Map<String, dynamic> withSubvolumes([List<Map<String, dynamic>>? list]) =>
    fixtureV2()..['subvolumes'] = copy<List<dynamic>>(list ?? subvolumeList());

/// The root as an existing slot (3, the NTFS one): formatted or kept.
void rootOnSlot3(Map<String, dynamic> v, String kind) {
  final ops = v['operations'] as List;
  ops.removeWhere(
    (o) =>
        o['mountPoint'] == '/' ||
        o['mountPoint'] == '/boot' ||
        o['number'] == 3,
  );
  ops.add(
    kind == 'keep'
        ? {
            'kind': 'keep',
            'number': 3,
            'fileSystem': 'btrfs',
            'mountPoint': '/',
            'mountOptions': <String>[],
          }
        : {
            'kind': 'format',
            'number': 3,
            'fileSystem': 'btrfs',
            'mountPoint': '/',
            'label': null,
            'mountOptions': <String>[],
            'gptName': null,
            'flags': <String>[],
            'reservedPercent': null,
          },
  );
}

/// Mutations of [withSubvolumes] with the code both sides reject them with.
final subvolumeRejections = <(String, void Function(Map<String, dynamic>))>[
  ('subvolumes', (v) => v['subvolumes'] = null),
  ('subvolumes', (v) => v['subvolumes'] = 'root'),
  ('subvolumes', (v) => v['subvolumes'] = []),
  (
    'subvolumes',
    (v) => v['subvolumes'] = [
      subvolume('root', '/'),
      for (var n = 0; n < 16; n++) subvolume('s$n'),
    ],
  ),
  ('subvolumes', (v) => (v['subvolumes'] as List).add(['x'])),
  ('subvolumes', (v) => (v['subvolumes'] as List)[0]['extra'] = 1),
  ('subvolumes', (v) => (v['subvolumes'] as List)[0].remove('compress')),
  for (final name in <Object?>[
    '',
    '.',
    '..',
    '.hidden',
    '-x',
    'a b',
    'a/b',
    'ü',
    'a' * 33,
    5,
    null,
    'x\n',
  ])
    ('subvolumes', (v) => (v['subvolumes'] as List)[2]['name'] = name),
  for (final compress in <Object?>[
    '',
    'zstd:0',
    'zstd:1',
    'zstd:3',
    'zstd:15',
    'zstd:16',
    'zstd:01',
    'zlib:3',
    'lzo:1',
    'no',
    'None',
    'off',
    'ZSTD',
    'zstd ',
    5,
    true,
  ])
    ('subvolumes', (v) => (v['subvolumes'] as List)[2]['compress'] = compress),
  // G/E review E3: a standard name lives only at its standard mount point.
  for (final (name, mount) in const [
    ('home', '/srv/home'),
    ('home', null),
    ('var_cache', '/var/cache2'),
    ('var_cache', null),
    ('var_tmp', '/tmp'),
    ('var_tmp', '/var/tmp/x'),
  ])
    (
      'subvolumes',
      (v) => (v['subvolumes'] as List).add(subvolume(name, mount)),
    ),
  (
    'subvolumes',
    (v) => (v['subvolumes'] as List)[0]['mountPoint'] = '/var/logs',
  ),
  ('subvolumes', (v) => (v['subvolumes'] as List)[0]['mountPoint'] = null),
  for (final mount in <Object?>[
    'swap',
    'srv',
    '/usr',
    '/usr/x',
    '/boot',
    '/boot/efi',
    '/',
    '/srv/../etc',
    '/.x',
    5,
    false,
  ])
    ('subvolumes', (v) => (v['subvolumes'] as List)[2]['mountPoint'] = mount),
  ('subvolumes', (v) => (v['subvolumes'] as List).removeAt(1)),
  ('subvolumes', (v) => (v['subvolumes'] as List)[1]['mountPoint'] = '/root'),
  ('subvolumes', (v) => (v['subvolumes'] as List)[1]['mountPoint'] = null),
  ('subvolumes', (v) => (v['subvolumes'] as List)[1]['name'] = 'rootfs'),
  (
    'subvolumes',
    (v) => (v['subvolumes'] as List).add(subvolume('data', '/srv/other')),
  ),
  (
    'subvolumes',
    (v) => (v['subvolumes'] as List).add(subvolume('other', '/srv//data')),
  ),
  (
    'subvolume_mount',
    (v) => (v['subvolumes'] as List)[2]['mountPoint'] = '/home',
  ),
  (
    'subvolume_mount',
    (v) => (v['subvolumes'] as List)[2]['mountPoint'] = '/home/data',
  ),
  (
    'subvolumes_root',
    (v) => op(v, mount: '/')
      ..['fileSystem'] = 'xfs'
      ..['label'] = null
      ..['mountOptions'] = <String>[],
  ),
  (
    'subvolumes_root',
    (v) => op(v, mount: '/')
      ..['fileSystem'] = 'ext4'
      ..['label'] = null
      ..['mountOptions'] = <String>[]
      ..['reservedPercent'] = 5,
  ),
  ('subvolumes_root', (v) => rootOnSlot3(v, 'keep')),
];

/// Accepted subvolume variants (each on [withSubvolumes]).
final subvolumeAcceptances = <void Function(Map<String, dynamic>)>[
  (_) {},
  (v) => rootOnSlot3(v, 'format'),
  (v) => v['subvolumes'] = [subvolume('root', '/')],
  for (final compress in [null, 'zstd', 'lzo', 'zlib', 'none'])
    (v) => v['subvolumes'] = [
      subvolume('root', '/', compress),
      subvolume('x', '', compress),
    ],
  (v) => v['subvolumes'] = [
    subvolume('root', '/'),
    for (var n = 0; n < 15; n++) subvolume('s_$n.${'a' * 20}', '/srv/s$n'),
  ],
  (v) => (v['subvolumes'] as List)[2]['mountPoint'] = '/homes',
  (v) => (v['subvolumes'] as List).add(subvolume('tmp', '/tmp', 'none')),
  (v) => (v['subvolumes'] as List).add(subvolume('var_cache', '/var/cache')),
];

/// Seeded random edits of [subvolumeList] (valid and invalid).
List<Map<String, dynamic>> subvolumeFuzz(int count) {
  final random = Random(20261209);
  T pick<T>(List<T> list) => list[random.nextInt(list.length)];
  const names = [
    'root',
    'home',
    'var_log',
    'var_tmp',
    'data',
    '.x',
    'a b',
    'Z9_.-',
    '',
  ];
  const mounts = [
    '/',
    '/home',
    '/home/x',
    '/srv/data',
    '/var/log',
    '/var/tmp',
    '/boot',
    '/tmp',
    null,
    '',
    'swap',
    '/srv/data/',
  ];
  const compress = [
    null,
    'zstd',
    'zstd:9',
    'zstd:16',
    'lzo',
    'zlib',
    'no',
    'none',
  ];
  final cases = <Map<String, dynamic>>[];
  for (var i = 0; i < count; i++) {
    final list = subvolumeList();
    for (var n = 1 + random.nextInt(3); n > 0; n--) {
      final choice = random.nextInt(4);
      if (choice == 0) {
        list.add(subvolume(pick(names), pick(mounts), pick(compress)));
      } else if (choice == 1 && list.isNotEmpty) {
        list.removeAt(random.nextInt(list.length));
      } else if (list.isNotEmpty) {
        final entry = list[random.nextInt(list.length)];
        final key = pick(['name', 'mountPoint', 'compress']);
        entry[key] = key == 'name'
            ? pick(names)
            : key == 'mountPoint'
            ? pick(mounts)
            : pick(compress);
      }
    }
    cases.add(withSubvolumes(list));
  }
  return cases;
}

void main() {
  test('v2 snapshots: names, the other form and the 64-entry cap', () async {
    final v2 = withNames(fixtureV2());
    final s = DiskTableSnapshot.fromJson(snap(v2)) as GptDiskSnapshot;
    expect(s.schemaVersion, 2);
    expect(s.json, snap(v2));
    expect(s.partitions.map((p) => p.name), [
      'EFI system partition',
      'Microsoft reserved',
      'Türkçe ğ 😀',
      '',
    ]);
    final v1 = GptDiskSnapshot.fromJson(snap(fixtureV2()));
    expect(v1.schemaVersion, 1);
    expect(v1.json, snap(fixtureV2()));
    expect(v1.partitions.every((p) => p.name == null), isTrue);
    final other = DiskTableSnapshot.fromJson(snap(otherDisk(fixtureV2())));
    expect(other, isA<OtherDiskSnapshot>());
    expect(other.json, snap(otherDisk(fixtureV2())));
    expect(other.partitions, isEmpty);
    final plan = ManualPlanV2.fromJson(
      otherDisk(fixtureV2())
        ..['newTable'] = true
        ..['operations'] = standardCreates(),
    );
    expect(plan.removed, isEmpty);
    expect(plan.firstUsableSector, 34);
    // The removed rows keep their names (the proof spec digests them).
    final wiped = ManualPlanV2.fromJson(
      withNames(fixtureV2())
        ..['newTable'] = true
        ..['operations'] = standardCreates(),
    );
    expect(wiped.intentJson['removed'], snap(v2)['partitions']);
    for (final (expected, build) in snapshotV2Cases) {
      expect(codeOf(build()) ?? 'ok', expected);
    }
  });

  test('Python and Dart agree on v2 snapshots and the v2 caps', () async {
    final cases = [for (final (_, build) in snapshotV2Cases) build()];
    for (final mutate in acceptances) {
      cases.add(withNames(fixtureV2()).also(mutate));
    }
    final expected = cases.map(dartResult).toList();
    final actual = await pythonResults(cases);
    for (var i = 0; i < cases.length; i++) {
      expect(actual[i], expected[i], reason: jsonEncode(cases[i]));
    }
    final process = await Process.run('python3', [
      '-I',
      '-B',
      'test/scripts/manual_plan_v2_parity.py',
      '--caps',
    ]);
    expect(process.exitCode, 0, reason: '${process.stderr}');
    expect(jsonDecode(process.stdout as String), {
      'V2_MAX_BACKEND_BYTES': ManualPlanV2Rules.maxBackendBytes,
      'V2_MAX_MESSAGE_BYTES': ManualPlanV2Rules.maxMessageBytes,
      'V2_MAX_MIB': ManualPlanV2Rules.maxMib,
      'V2_MAX_OPERATIONS': ManualPlanV2Rules.maxOperations,
      'V2_MAX_OWNED_JSON': ManualPlanV2Rules.maxOwnedJson,
      'V2_MAX_OWNED_SLOTS': ManualPlanV2Rules.maxOwnedSlots,
      'V2_MAX_PARTITIONS': ManualPlanV2Rules.maxPartitions,
      'V2_MAX_PLAN_JSON': ManualPlanV2Rules.maxPlanJson,
      'V2_MAX_PROOF_JSON': ManualPlanV2Rules.maxProofJson,
      'V2_MAX_REQUEST_JSON': ManualPlanV2Rules.maxRequestJson,
      'V2_MAX_SNAPSHOT_JSON': ManualPlanV2Rules.maxSnapshotJson,
    });
    expect(helperV2ManualLineLimit, ManualPlanV2Rules.maxMessageBytes);
  });

  test('the fixture resolves to the hand-computed plan', () {
    final plan = ManualPlanV2.fromJson(fixtureV2());
    expect(plan.intentJson, resolvedV2());
    expect(
      plan.json,
      fixtureV2()..['operations'] = plan.request.json['operations'],
    );
    expect(ManualPlanV2.fromJson(plan.json).intentJson, resolvedV2());
  });

  test('canonical requests are idempotent and ordered by slot then start', () {
    final v = fixtureV2()..remove('snapshot');
    final once = ManualPlanV2Request.fromJson(v).json;
    expect(ManualPlanV2Request.fromJson(copy(once)).json, once);
    expect(
      [
        for (final o in once['operations'] as List)
          o['number'] ?? o['startMiB'],
      ],
      [1, 3, 102929, 103953, 164864, 246784],
    );
  });

  test('4096-byte sectors place the same bytes', () {
    final small = ManualPlanV2.fromJson(fixtureV2()).partitions;
    final big = ManualPlanV2.fromJson(withSector(fixtureV2(), 4096)).partitions;
    for (var i = 0; i < small.length; i++) {
      expect(small[i].startSector * 512, big[i].startSector * 4096);
      expect((small[i].endSector + 1) * 512, (big[i].endSector + 1) * 4096);
      expect(small[i].number, big[i].number);
    }
  });

  test('free text normalises and flags map to type and attribute bits', () {
    final v = fixtureV2();
    acceptances[3](v);
    final home = ManualPlanV2.fromJson(
      v,
    ).partitions.firstWhere((p) => p.number == 7);
    expect(home.mountPoint, '/srv/data');
    expect(home.json['label'], isNull);
    expect(home.json['gptName'], 'Ro home');
    expect(home.json['flags'], ['boot', 'hidden']);
    expect(home.attributesHex, '4000000000000004');
    expect(home.json['mountOptions'], ['noatime', 'nosuid']);
  });

  test('new table wipes everything and numbers in disk order', () {
    for (final sector in [512, 4096]) {
      final v = withSector(fixtureV2(), sector);
      acceptances[10](v);
      final plan = ManualPlanV2.fromJson(v);
      final reserved = 16384 ~/ sector;
      expect(plan.firstUsableSector, 2 + reserved);
      expect(
        plan.lastUsableSector,
        (v['snapshot']['device']['size'] as int) ~/ sector - reserved - 2,
      );
      expect([for (final p in plan.partitions) p.number], [1, 2, 3]);
      expect([for (final p in plan.removed) p.number], [1, 2, 3, 4]);
    }
  });

  test('values exactly at their limits are accepted', () {
    var v = fixtureV2();
    boundaries(v);
    expect(ManualPlanV2.fromJson(v).partitions, hasLength(9));
    boundaries(v = withSector(fixtureV2(), 4096));
    expect(codeOf(v), 'below_minimum'); // FAT32 on 4 KiB sectors needs 288 MiB
  });

  test('every rejection carries its code', () {
    for (final (expected, mutate) in rejections) {
      final v = fixtureV2();
      mutate(v);
      expect(codeOf(v), expected, reason: jsonEncode(v['operations']));
    }
  });

  test('no separate /boot is accepted for Btrfs, ext4 and XFS roots', () {
    // Phase 2a / C: the last three acceptances (boot_required is gone).
    for (final mutate in acceptances.sublist(acceptances.length - 3)) {
      final v = fixtureV2();
      mutate(v);
      expect(codeOf(v), isNull, reason: jsonEncode(v['operations']));
      final plan = ManualPlanV2.fromJson(v);
      expect(plan.partitions.where((p) => p.mountPoint == '/boot'), isEmpty);
    }
    expect(
      {
        for (final mutate in acceptances.sublist(acceptances.length - 3))
          (fixtureV2().also(mutate)['operations'] as List).firstWhere(
            (o) => o['mountPoint'] == '/',
          )['fileSystem'],
      },
      {'btrfs', 'ext4', 'xfs'},
    );
  });

  test('Phase 2a / F: encrypt travels only as true, per create/format row', () {
    final v = fixtureV2();
    op(v, mount: '/')['encrypt'] = true;
    op(v, mount: '/home')['encrypt'] = false;
    final plan = ManualPlanV2.fromJson(v);
    expect(
      [
        for (final p in plan.partitions)
          if (p.encrypt) p.mountPoint,
      ],
      ['/'],
    );
    final rows = (plan.intentJson['partitions'] as List)
        .cast<Map<String, dynamic>>();
    expect(rows.where((r) => r.containsKey('encrypt')).single, {
      ...rows.firstWhere((r) => r['mountPoint'] == '/'),
      'encrypt': true,
    });
    final ops = (plan.request.json['operations'] as List)
        .cast<Map<String, dynamic>>();
    expect(ops.where((o) => o.containsKey('encrypt')), hasLength(1));
    // A plan without encrypted rows is byte-identical to before.
    expect(
      jsonEncode(ManualPlanV2.fromJson(fixtureV2()).intentJson),
      isNot(contains('encrypt')),
    );
  });

  test('errors stay FormatExceptions for existing callers', () {
    expect(
      () => ManualPlanV2.fromJson(fixtureV2()..['mode'] = 'x'),
      throwsFormatException,
    );
  });

  test('UI option text splits on commas', () {
    expect(mountOptionsFromText(' noatime, ,compress=zstd:1 ,'), [
      'noatime',
      'compress=zstd:1',
    ]);
  });

  test(
    'Python and Dart agree byte for byte on canonical requests, plans and rejection codes',
    () async {
      final cases = <Map<String, dynamic>>[];
      for (final sector in [512, 4096]) {
        for (final mutate in acceptances) {
          final v = withSector(fixtureV2(), sector);
          mutate(v);
          cases.add(v);
        }
        for (final (_, mutate) in rejections) {
          final v = withSector(fixtureV2(), sector);
          mutate(v);
          cases.add(v);
        }
      }
      cases.addAll(fuzzCases(600));
      final expected = cases.map(dartResult).toList();
      final actual = await pythonResults(cases);
      expect(actual.length, expected.length);
      var accepted = 0;
      final codes = <String>{};
      for (var i = 0; i < cases.length; i++) {
        expect(
          actual[i],
          expected[i],
          reason: jsonEncode(cases[i]['operations']),
        );
        if (expected[i]['plan'].containsKey('ok')) accepted++;
        codes.add('${expected[i]['plan']['error']}');
      }
      // The corpus must exercise both outcomes and nearly every code.
      expect(accepted, greaterThan(40));
      expect(codes.length, greaterThan(25));
    },
  );

  test(
    'Task 3 (R6): /var/run and /var/lock are reserved on both sides',
    () async {
      Map<String, dynamic> withMount(String path) => otherDisk(fixtureV2())
        ..['newTable'] = true
        ..['operations'] = [
          ...standardCreates(),
          create(43000, 1024, 'ext4', path),
        ];
      final cases = [
        for (final path in [
          '/var/run',
          '/var/lock',
          '/var/run/x',
          '/var/runner',
        ])
          withMount(path),
      ];
      expect(
        [for (final c in cases) codeOf(c)],
        ['mount_point', 'mount_point', 'mount_point', null],
      );
      expect(await pythonResults(cases), [
        for (final c in cases) dartResult(c),
      ]);
    },
  );

  test(
    'Task 3 (R1): the other form says why, lists kernel partitions and the signature',
    () async {
      final base = snap(otherDisk(fixtureV2()));
      final size = (base['device'] as Map<String, dynamic>)['size'] as int;
      final mbr = {
        ...base,
        'reason': 'mbr',
        'kernelPartitions': [
          [1, 1048576, 104857600],
          [5, 209715200, 4096],
        ],
        'signature': null,
      };
      final s = DiskTableSnapshot.fromJson(mbr) as OtherDiskSnapshot;
      expect(s.json, mbr);
      expect(s.blank, isFalse);
      expect(s.kernelPartitions.last, [5, 209715200, 4096]);
      expect(
        (DiskTableSnapshot.fromJson(base) as OtherDiskSnapshot).blank,
        isTrue,
      );
      final luks = {...base, 'reason': 'unknown', 'signature': 'crypto_LUKS'};
      expect(DiskTableSnapshot.fromJson(luks).json, luks);
      final bad = <Map<String, dynamic>>[
        {...mbr, 'reason': 'weird'},
        {...mbr, 'signature': 'bad name'},
        {
          ...mbr,
          'kernelPartitions': [
            [5, 0, 1],
            [1, 0, 1],
          ],
        },
        {
          ...mbr,
          'kernelPartitions': [
            [1, 0, 0],
          ],
        },
        {
          ...mbr,
          'kernelPartitions': [
            [1, size, 1],
          ],
        },
        {
          ...mbr,
          'kernelPartitions': [
            [1, 0, true],
          ],
        },
        {...base, 'signature': 'ext4'},
        {...mbr}..remove('signature'),
        {
          ...mbr,
          'kernelPartitions': [
            for (var n = 1; n <= 65; n++) [n, 0, 1],
          ],
        },
      ];
      for (final value in bad) {
        expect(
          () => DiskTableSnapshot.fromJson(value),
          throwsFormatException,
          reason: jsonEncode(value),
        );
      }
      // The helper's normalize_snapshot agrees: a plan on each form.
      Map<String, dynamic> planOn(Map<String, dynamic> snapshot) => {
        ...otherDisk(fixtureV2()),
        'snapshot': snapshot,
        'newTable': true,
        'operations': standardCreates(),
      };
      final cases = [
        planOn(mbr),
        planOn(luks),
        for (final value in bad) planOn(value),
      ];
      expect(await pythonResults(cases), [
        for (final c in cases) dartResult(c),
      ]);
      expect(dartResult(cases.last)['plan'], {'error': 'snapshot'});
    },
  );

  test('Task 3 (R4): v1 paths take only a v1 snapshot', () {
    expect(GptDiskSnapshot.fromV1Json(snap(fixtureV2())).schemaVersion, 1);
    expect(
      () => GptDiskSnapshot.fromV1Json(snap(withNames(fixtureV2()))),
      throwsFormatException,
    );
    expect(
      () => GptDiskSnapshot.fromV1Json(snap(otherDisk(fixtureV2()))),
      throwsFormatException,
    );
  });

  group('Phase 2a / E: subvolume lists', () {
    test('an absent list keeps requests and plans byte-identical', () {
      final plan = ManualPlanV2.fromJson(fixtureV2());
      expect(plan.intentJson, resolvedV2());
      expect(plan.intentJson.containsKey('subvolumes'), isFalse);
      expect(plan.request.json.containsKey('subvolumes'), isFalse);
      expect(plan.subvolumes, isNull);
    });

    test('a list is canonical: root first, then by name', () {
      final expected = [
        subvolume('root', '/'),
        subvolume('data', '/srv/data', 'zstd'),
        subvolume('scratch', null, 'lzo'),
        subvolume('var_log', '/var/log'),
      ];
      final plan = ManualPlanV2.fromJson(withSubvolumes());
      expect(plan.request.json['subvolumes'], expected);
      expect(plan.intentJson['subvolumes'], expected);
      expect(Map.of(plan.intentJson)..remove('subvolumes'), resolvedV2());
      expect(
        [for (final s in plan.subvolumes!) s.name],
        ['root', 'data', 'scratch', 'var_log'],
      );
      expect(
        ManualPlanV2.fromJson(withSubvolumes(expected)).intentJson,
        plan.intentJson,
      );
      expect(ManualPlanV2.fromJson(plan.json).intentJson, plan.intentJson);
    });

    test('every rejection carries its code', () {
      for (final (expected, mutate) in subvolumeRejections) {
        final v = withSubvolumes();
        mutate(v);
        expect(codeOf(v), expected, reason: jsonEncode(v['subvolumes']));
      }
      for (final mutate in subvolumeAcceptances) {
        final v = withSubvolumes();
        mutate(v);
        expect(codeOf(v), isNull, reason: jsonEncode(v['subvolumes']));
      }
    });

    test('Python and Dart agree on subvolume lists', () async {
      final cases = <Map<String, dynamic>>[
        for (final sector in [512, 4096]) ...[
          for (final mutate in subvolumeAcceptances)
            withSector(withSubvolumes(), sector)..also(mutate),
          for (final (_, mutate) in subvolumeRejections)
            withSector(withSubvolumes(), sector)..also(mutate),
        ],
        ...subvolumeFuzz(300),
      ];
      final expected = cases.map(dartResult).toList();
      final actual = await pythonResults(cases);
      var accepted = 0;
      final codes = <String>{};
      for (var i = 0; i < cases.length; i++) {
        expect(
          actual[i],
          expected[i],
          reason: jsonEncode(cases[i]['subvolumes']),
        );
        if (expected[i]['plan'].containsKey('ok')) accepted++;
        codes.add('${expected[i]['plan']['error']}');
      }
      expect(accepted, greaterThan(40));
      expect(
        codes,
        containsAll(['subvolumes', 'subvolume_mount', 'subvolumes_root']),
      );
    });
  });
}
