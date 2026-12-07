import 'package:flutter_test/flutter_test.dart';
import 'package:ro_installer/models/shrink_candidate.dart';
import 'package:ro_installer/ui/methods/shrink_questions.dart';

import '../services/shrink_helper_client_test.dart' as h;

const gib = 1024 * 1024 * 1024;
const mib = ShrinkCandidate.mebibyte;

void main() {
  // The bounds are MiB-aligned but not whole GiB, as the helper sends them.
  final min = 41267 * mib; // 40.3 GiB
  final max = 63180 * mib; // 61.7 GiB
  final c = h.candidate({
    'roMinBytes': min,
    'roMaxBytes': max,
    'roDefaultBytes': 50 * gib,
  });

  test('snap and step never leave the bounds', () {
    expect(stepRoBytes(c, min, 1), 41 * gib);
    expect(stepRoBytes(c, max, -1), 61 * gib);
    expect(stepRoBytes(c, max, 1), max);
    expect(stepRoBytes(c, min, -10), min);
    expect(stepRoBytes(c, min, -1), min);
    expect(stepRoBytes(c, 41 * gib, -1), min);
    expect(stepRoBytes(c, 41 * gib, 1), 42 * gib);
    expect(stepRoBytes(c, 41 * gib, 10), 51 * gib);
    expect(stepRoBytes(c, 55 * gib, -10), 45 * gib);
    expect(stepRoBytes(c, 55 * gib, 10), max);
    expect(snapRoBytes(c, 0), min);
    expect(snapRoBytes(c, -5 * gib), min);
    expect(snapRoBytes(c, 1 << 50), max);
    expect(snapRoBytes(c, 50 * gib + 400 * mib), 50 * gib);
    expect(snapRoBytes(c, 50 * gib + 600 * mib), 51 * gib);
    // Nearest whole GiB, then the bounds: 40.6 GiB is 41, 40.2 is under min.
    expect(snapRoBytes(c, 41576 * mib), 41 * gib);
    expect(snapRoBytes(c, 40 * gib + 200 * mib), min);
    for (final v in [
      stepRoBytes(c, min, 1),
      stepRoBytes(c, max, -1),
      stepRoBytes(c, max, 1),
      stepRoBytes(c, min, -10),
      snapRoBytes(c, 0),
      snapRoBytes(c, 1 << 50),
      snapRoBytes(c, 50 * gib + 600 * mib),
    ]) {
      expect(v % mib, 0);
      expect(v, inInclusiveRange(min, max));
    }
  });

  test('keyboard steps walk every whole GiB from min to max and back', () {
    var v = min;
    final up = [v];
    while (true) {
      final next = stepRoBytes(c, v, 1);
      if (next == v) break;
      up.add(next);
      v = next;
    }
    expect(up.first, min);
    expect(up.last, max);
    expect(up[1], 41 * gib);
    expect(up[up.length - 2], 61 * gib);
    for (var i = 1; i < up.length - 1; i++) {
      expect(up[i] % gib, 0);
      expect(up[i] - up[i - 1], i == 1 ? 41 * gib - min : gib);
    }
    v = max;
    var down = 0;
    while (true) {
      final next = stepRoBytes(c, v, -1);
      if (next == v) break;
      v = next;
      down++;
    }
    expect(v, min);
    expect(down, up.length - 1);
  });

  test('a resumable candidate has one size', () {
    final r = h.candidate({
      'state': 'resumable',
      'roMinBytes': 47 * gib,
      'roMaxBytes': 47 * gib,
      'roDefaultBytes': 47 * gib,
    });
    for (final d in [-10, -1, 0, 1, 10]) {
      expect(stepRoBytes(r, 47 * gib, d), 47 * gib);
    }
    for (final b in [0, 1, 46 * gib, 47 * gib, 1 << 50]) {
      expect(snapRoBytes(r, b), 47 * gib);
    }
  });
}
