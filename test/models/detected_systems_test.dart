import 'package:ro_installer/models/detected_systems.dart';
import 'package:test/test.dart';

Map<String, dynamic> system([Map<String, dynamic> override = const {}]) => {
  'kind': 'windows',
  'label': 'Windows Boot Manager',
  'disk': '/dev/nvme0n1',
  'partitionNumber': 1,
  'partitionGuid': '8a1b2c3d-0000-4000-8000-0123456789ab',
  'espUuid': 'ABCD-1234',
  'loaderPath': '/EFI/Microsoft/Boot/bootmgfw.efi',
  ...override,
};
final fingerprint = 'a' * 64;
Map<String, dynamic> scan({
  List<Object?>? systems,
  List<Object?>? unreadable,
  Object? fp,
}) => {
  'systems': systems ?? [system()],
  'unreadable': unreadable ?? [],
  'systemsFingerprint': fp ?? fingerprint,
};

void main() {
  test('parses a valid scan and keeps the helper fingerprint', () {
    final value = DetectedSystems.fromJson(
      scan(
        systems: [
          system(),
          system({
            'kind': 'linux',
            'label': 'Ubuntu',
            'loaderPath': '/EFI/ubuntu/shimx64.EFI',
          }),
        ],
        unreadable: [
          {'disk': '/dev/sda', 'partitionNumber': 2},
        ],
      ),
    );
    expect(value.systems, hasLength(2));
    expect(value.systems.first.toJson(), system());
    expect(value.unreadable.single, (disk: '/dev/sda', partitionNumber: 2));
    expect(value.fingerprint, fingerprint);
    expect(DetectedSystems.empty.systems, isEmpty);
  });
  test('rejects structural problems', () {
    for (final bad in <Object?>[
      null,
      <String, dynamic>{...scan(), 'extra': 1},
      {'systems': [], 'unreadable': []},
      scan(fp: 'A' * 64),
      scan(fp: 'a' * 63),
      scan(fp: 5),
      scan(
        systems: [
          system({'extra': 1}),
        ],
      ),
      scan(systems: [Map.of(system())..remove('label')]),
      scan(
        unreadable: [
          {'disk': '/dev/sda', 'partitionNumber': 2, 'x': 1},
        ],
      ),
      scan(
        unreadable: [
          {'disk': 'sda', 'partitionNumber': 2},
        ],
      ),
      scan(
        unreadable: [
          {'disk': '/dev/sda', 'partitionNumber': 0},
        ],
      ),
    ]) {
      expect(
        () => DetectedSystems.fromJson(bad),
        throwsFormatException,
        reason: '$bad',
      );
    }
  });
  test('rejects invalid item fields', () {
    for (final bad in <Map<String, dynamic>>[
      {'kind': 'macos'},
      {'kind': 'Windows'},
      {'label': ''},
      {'label': 'x' * 65},
      {'label': "Bob's"},
      {'label': 'a\nb'},
      {'label': 'a\u0000b'},
      {'label': 5},
      {'disk': '/dev/../sda'},
      {'disk': 'nvme0n1'},
      {'partitionNumber': 0},
      {'partitionNumber': 129},
      {'partitionNumber': true},
      {'partitionNumber': 1.0},
      {'partitionGuid': '8A1B2C3D-0000-4000-8000-0123456789AB'},
      {'partitionGuid': 'nope'},
      {'espUuid': 'abcd-1234'},
      {'espUuid': 'ABCD1234'},
      {'loaderPath': '/EFI/../x.efi'},
      {'loaderPath': '/EFI/a/../x.efi'},
      {'loaderPath': '/EFI//x.efi'},
      {'loaderPath': '/EFI/a//x.efi'},
      {'loaderPath': 'EFI/x.efi'},
      {'loaderPath': '/EFI/x.txt'},
      {'loaderPath': '/EFI/x y.efi'},
      {'loaderPath': "/EFI/x'.efi"},
      {'loaderPath': '/EFI/${'a' * 201}.efi'},
      {'loaderPath': '/boot/x.efi'},
    ]) {
      expect(
        () => DetectedSystem.fromJson(system(bad)),
        throwsFormatException,
        reason: '$bad',
      );
    }
  });
  test('accepts boundary values', () {
    expect(
      DetectedSystem.fromJson(
        system({'label': 'x' * 64, 'partitionNumber': 128}),
      ).partitionNumber,
      128,
    );
    expect(
      DetectedSystem.fromJson(
        system({'loaderPath': '/EFI/a/b.c/x-y_z.efi'}),
      ).kind,
      'windows',
    );
  });
  test('limits entries to sixteen', () {
    expect(
      DetectedSystems.fromJson(
        scan(systems: List.filled(16, system())),
      ).systems,
      hasLength(16),
    );
    expect(
      () => DetectedSystems.fromJson(scan(systems: List.filled(17, system()))),
      throwsFormatException,
    );
    expect(
      () => DetectedSystems.fromJson(
        scan(
          unreadable: List.filled(17, {
            'disk': '/dev/sda',
            'partitionNumber': 1,
          }),
        ),
      ),
      throwsFormatException,
    );
  });

  test('a loader path keeps the case of the FAT names', () {
    for (final path in [
      '/efi/Microsoft/Boot/bootmgfw.efi',
      '/EFI/ubuntu/shimx64.EFI',
      '/Efi/fedora/shimx64.Efi',
    ]) {
      expect(DetectedSystem.validLoaderPath(path), isTrue, reason: path);
    }
    for (final path in ['/boot/x.efi', '/efi/../x.efi', '/efi/x.exe']) {
      expect(DetectedSystem.validLoaderPath(path), isFalse, reason: path);
    }
  });
}
