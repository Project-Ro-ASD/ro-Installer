import 'dart:io';

import 'package:flutter/animation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ro_installer/ui/tokens.dart';

void main() {
  test('the curves are the prototype\'s', () {
    expect(RoMotion.out, const Cubic(.22, 1, .36, 1));
    expect(RoMotion.inOut, const Cubic(.65, 0, .35, 1));
    expect(RoMotion.overshoot, const Cubic(.34, 1.56, .64, 1));
    expect(RoMotion.overshoot.transform(.5), greaterThan(1));
  });

  test('lib/ui and the shell take easing from RoMotion, not Curves.ease*', () {
    final offenders = <String>[];
    for (final dir in ['lib/ui', 'lib/widgets']) {
      for (final f in Directory(dir).listSync(recursive: true)) {
        if (f is! File || !f.path.endsWith('.dart')) continue;
        // The finish screen's approved animation is left alone.
        if (f.path.endsWith('done_step.dart')) continue;
        if (RegExp(r'Curves\.ease|Cubic\(').hasMatch(f.readAsStringSync()) &&
            !f.path.endsWith('tokens.dart')) {
          offenders.add(f.path);
        }
      }
    }
    expect(offenders, isEmpty);
  });
}
