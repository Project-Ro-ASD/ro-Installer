import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:test/test.dart';
import 'package:ro_installer/models/manual_installation_plan.dart';
import 'package:ro_installer/models/manual_plan_v2.dart';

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
  (
    'boot_required',
    (v) {
      op(v, mount: '/')
        ..['fileSystem'] = 'xfs'
        ..['label'] = null
        ..['mountOptions'] = [];
      op(v, mount: '/boot')['mountPoint'] = '/data';
    },
  ),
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
];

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
];

const _pools = <String, List<Object?>>{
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
        ops.add({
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

void main() {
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
}
