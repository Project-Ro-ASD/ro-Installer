import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ro_installer/models/gpt_disk_snapshot.dart';
import 'package:ro_installer/ui/disk/disk_layout.dart';
import 'package:ro_installer/ui/format.dart';

Map<String, dynamic> snapshotJson() =>
    jsonDecode(
          File('test/fixtures/gpt_probe_snapshot_v1.json').readAsStringSync(),
        )
        as Map<String, dynamic>;

void main() {
  test('slices follow the disk order', () {
    final layout = DiskLayout.fromSnapshot(
      GptDiskSnapshot.fromJson(snapshotJson()),
    );
    expect(layout.sizeBytes, 274877906944);
    expect(layout.hasPartitions, isTrue);
    expect(layout.slices.map((s) => s.kind), [
      LayoutKind.efi,
      LayoutKind.windows,
      LayoutKind.free,
      LayoutKind.windows,
      LayoutKind.free,
    ]);
    expect(layout.slices.map((s) => s.bytes), [
      536870912,
      85361426432,
      85899345920,
      10737418240,
      92341779968,
    ]);
    expect(layout.slices.map((s) => s.partitionNumber), [1, 2, null, 7, null]);
  });

  test('slices carry their sector range', () {
    final layout = DiskLayout.fromSnapshot(
      GptDiskSnapshot.fromJson(snapshotJson()),
    );
    var last = -1;
    for (final s in layout.slices) {
      expect((s.endSector - s.startSector + 1) * layout.sectorBytes, s.bytes);
      expect(s.startSector, greaterThan(last));
      last = s.startSector;
    }
  });

  test('totals group by kind', () {
    final layout = DiskLayout.fromSnapshot(
      GptDiskSnapshot.fromJson(snapshotJson()),
    );
    expect(layout.totals, {
      LayoutKind.efi: 536870912,
      LayoutKind.windows: 96098844672,
      LayoutKind.free: 178241125888,
    });
    expect(layout.totals.keys.toList(), [
      LayoutKind.efi,
      LayoutKind.windows,
      LayoutKind.free,
    ]);
  });

  test('tiny gaps are dropped', () {
    final json = snapshotJson();
    final parts = (json['partitions'] as List).cast<Map<String, dynamic>>();
    const eightMiB = 8 * 1024 * 1024 ~/ 512;
    parts[2]['startSector'] = parts[1]['endSector'] + 1 + eightMiB;
    parts[2]['endSector'] = parts[2]['startSector'] + 20971519;
    final layout = DiskLayout.fromSnapshot(GptDiskSnapshot.fromJson(json));
    expect(layout.slices.map((s) => s.kind), [
      LayoutKind.efi,
      LayoutKind.windows,
      LayoutKind.windows,
      LayoutKind.free,
    ]);
  });

  test('layoutKindFor maps the known GUIDs', () {
    const cases = {
      'c12a7328-f81f-11d2-ba4b-00a0c93ec93b': LayoutKind.efi,
      'ebd0a0a2-b9e5-4433-87c0-68b6b72699c7': LayoutKind.windows,
      'e3c9e316-0b5c-4db8-817d-f92df00215ae': LayoutKind.windowsSystem,
      'de94bba4-06d1-4d40-a16a-bfd50179d6ac': LayoutKind.windowsSystem,
      '0fc63daf-8483-4772-8e79-3d69d8477de4': LayoutKind.linux,
      '4f68bce3-e8cd-4db1-96e7-fbcaf984b709': LayoutKind.linux,
      '933ac7e1-2eb4-4f13-b844-0e14e2aef915': LayoutKind.linux,
      'bc13c2ff-59e6-4262-a352-b275fd6f7172': LayoutKind.linux,
      '0657fd6d-a4ab-43c4-84e5-0933c84b4f4f': LayoutKind.linux,
      '21686148-6449-6e6f-744e-656564454649': LayoutKind.other,
    };
    cases.forEach((guid, kind) {
      expect(layoutKindFor(guid), kind, reason: guid);
    });
    expect(
      layoutKindFor('C12A7328-F81F-11D2-BA4B-00A0C93EC93B'),
      LayoutKind.efi,
    );
  });

  test('formatGb', () {
    expect(formatGb(536870912), '0.5 GB');
    expect(formatGb(85361426432), '79.5 GB');
    expect(formatGb(274877906944), '256 GB');
  });
}
