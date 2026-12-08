import 'dart:convert';
import 'dart:io';

import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ro_installer/models/gpt_disk_snapshot.dart';
import 'package:ro_installer/ui/disk/disk_layout.dart';
import 'package:ro_installer/ui/disk/layout_marks.dart';

const _accent = Color(0xFF123456);

void main() {
  test('a mark splits the slice it covers', () {
    final layout = DiskLayout(
      sizeBytes: 2000 * 512,
      sectorBytes: 512,
      slices: const [
        LayoutSlice(
          LayoutKind.other,
          1000 * 512,
          partitionNumber: 1,
          startSector: 0,
          endSector: 999,
        ),
        LayoutSlice(
          LayoutKind.free,
          1000 * 512,
          startSector: 1000,
          endSector: 1999,
        ),
      ],
    );
    final painted = paintLayout(layout, const [
      LayoutMark(
        startSector: 1500,
        endSector: 1999,
        color: _accent,
        emphasized: true,
      ),
    ]);
    expect(painted.segments.map((s) => s.value), [
      1000 * 512,
      500 * 512,
      500 * 512,
    ]);
    expect(painted.segments.last.emphasized, isTrue);
    expect(painted.segments.last.color, _accent);
    expect(painted.segments[1].color, layoutColor(LayoutKind.free));
    expect(painted.sliceOf, [0, 1, 1]);
  });

  test('filtered gaps are not on the ring', () {
    final json =
        jsonDecode(
              File(
                'test/fixtures/gpt_probe_snapshot_v1.json',
              ).readAsStringSync(),
            )
            as Map<String, dynamic>;
    final parts = (json['partitions'] as List).cast<Map<String, dynamic>>();
    const oneMiB = 1024 * 1024 ~/ 512;
    // Partition 7 starts 1 MiB after partition 2 ends; the 82 GiB free gap
    // between them is closed, leaving only a dropped sliver.
    parts[2]['startSector'] = parts[1]['endSector'] + 1 + oneMiB;
    parts[2]['endSector'] = parts[2]['startSector'] + 20971519;
    final snap = GptDiskSnapshot.fromJson(json);
    final layout = DiskLayout.fromSnapshot(snap);
    final painted = paintLayout(layout);
    final first = layout.slices[1];
    final second = layout.slices[2];
    expect(second.kind, LayoutKind.windows);
    final before = layout.slices[0].bytes + first.bytes;
    final total = layout.slices.fold<int>(0, (a, s) => a + s.bytes);
    expect(
      painted.fractionAtSector(second.startSector),
      closeTo(before / total, 1e-9),
    );
  });

  test('sectorAtFraction inverts fractionAtSector', () {
    final layout = DiskLayout.fromSnapshot(
      GptDiskSnapshot.fromJson(
        jsonDecode(
              File(
                'test/fixtures/gpt_probe_snapshot_v1.json',
              ).readAsStringSync(),
            )
            as Map<String, dynamic>,
      ),
    );
    final painted = paintLayout(layout);
    final total = layout.slices.fold<int>(0, (a, s) => a + s.bytes);
    final oneSector = layout.sectorBytes / total;
    for (final f in [0.0, .25, .5, .999]) {
      final sector = painted.sectorAtFraction(f);
      expect(painted.fractionAtSector(sector), closeTo(f, oneSector + 1e-12));
    }
  });
}
