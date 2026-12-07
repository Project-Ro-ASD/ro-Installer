import 'dart:ui' show Color;

import '../ring/ring.dart';
import 'disk_layout.dart';

/// A highlighted sector range (inclusive) painted over the layout's slices.
final class LayoutMark {
  const LayoutMark({
    required this.startSector,
    required this.endSector,
    required this.color,
    this.emphasized = false,
    this.hatched = false,
  });
  final int startSector;
  final int endSector;
  final Color color;
  final bool emphasized;
  final bool hatched;
}

/// Ring segments for a layout plus the maps between ring fractions, sectors
/// and layout slices. Only drawn slices are on the ring.
final class PaintedLayout {
  PaintedLayout._(this.segments, this.sliceOf, this._pieces, this._total);

  final List<RingSegment> segments;

  /// Segment index -> index into `layout.slices`.
  final List<int?> sliceOf;
  final List<({int start, int end, int bytesBefore, int bytesPerSector})>
  _pieces;
  final double _total;

  double fractionAtSector(int sector) {
    if (_pieces.isEmpty || _total <= 0) return 0;
    if (sector <= _pieces.first.start) return 0;
    for (final p in _pieces) {
      if (sector <= p.end) {
        return (p.bytesBefore + (sector - p.start) * p.bytesPerSector) /
            _total;
      }
    }
    return 1;
  }

  int sectorAtFraction(double f) {
    if (_pieces.isEmpty) return 0;
    final target = f.clamp(0.0, 1.0) * _total;
    for (final p in _pieces) {
      final length = (p.end - p.start + 1) * p.bytesPerSector;
      if (target < p.bytesBefore + length) {
        final into = ((target - p.bytesBefore) / p.bytesPerSector).floor();
        return p.start + into.clamp(0, p.end - p.start);
      }
    }
    return _pieces.last.end;
  }
}

PaintedLayout paintLayout(
  DiskLayout layout, [
  List<LayoutMark> marks = const [],
]) {
  final segments = <RingSegment>[];
  final sliceOf = <int?>[];
  final pieces =
      <({int start, int end, int bytesBefore, int bytesPerSector})>[];
  var before = 0;
  for (var i = 0; i < layout.slices.length; i++) {
    final slice = layout.slices[i];
    final sectors = slice.endSector - slice.startSector + 1;
    if (sectors <= 0) continue;
    final perSector = slice.bytes ~/ sectors;
    // Cut points where a mark starts or stops inside this slice.
    final cuts = <int>{slice.startSector, slice.endSector + 1};
    for (final m in marks) {
      for (final c in [m.startSector, m.endSector + 1]) {
        if (c > slice.startSector && c <= slice.endSector) cuts.add(c);
      }
    }
    final sorted = cuts.toList()..sort();
    for (var k = 0; k + 1 < sorted.length; k++) {
      final a = sorted[k];
      final b = sorted[k + 1] - 1;
      LayoutMark? mark;
      for (final m in marks) {
        if (m.startSector <= a && b <= m.endSector) mark = m;
      }
      final bytes = (b - a + 1) * perSector;
      segments.add(
        mark == null
            ? RingSegment(bytes.toDouble(), layoutColor(slice.kind))
            : RingSegment(
                bytes.toDouble(),
                mark.color,
                emphasized: mark.emphasized,
                hatched: mark.hatched,
              ),
      );
      sliceOf.add(i);
      pieces.add((
        start: a,
        end: b,
        bytesBefore: before,
        bytesPerSector: perSector,
      ));
      before += bytes;
    }
  }
  return PaintedLayout._(
    List.unmodifiable(segments),
    List.unmodifiable(sliceOf),
    pieces,
    before.toDouble(),
  );
}
