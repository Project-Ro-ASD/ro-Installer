import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Every `testWidgets` of the old disk page's tests (test/screens) has a twin
/// with the same name under test/ui/methods, driven through the new
/// questions, until the old page is deleted.
///
/// Old test files whose twins are not written yet. Task 8 empties this.
const pending = <String>{
  'replace_screen_test.dart',
  'shrink_screen_test.dart',
  'manual_screen_test.dart',
};

/// Old tests that are only about the old page's own layout, with the reason.
const exempt = <String, String>{};

final _name = RegExp(r"testWidgets\(\s*'([^']*)'");

Set<String> _names(File file) => {
  for (final m in _name.allMatches(file.readAsStringSync())) m.group(1)!,
};

void main() {
  test('every old disk page test has a twin in test/ui/methods', () {
    final ported = <String>{
      for (final f in Directory('test/ui/methods').listSync())
        if (f is File &&
            f.path.endsWith('_test.dart') &&
            !f.path.endsWith('port_coverage_test.dart'))
          ..._names(f),
    };
    final missing = <String>[];
    for (final f in Directory('test/screens').listSync()) {
      if (f is! File || !f.path.endsWith('.dart')) continue;
      final base = f.path.split('/').last;
      if (pending.contains(base)) continue;
      for (final name in _names(f)) {
        if (!ported.contains(name) && !exempt.containsKey(name)) {
          missing.add('$base: $name');
        }
      }
    }
    expect(missing, isEmpty, reason: 'no twin for:\n${missing.join('\n')}');
  });
}
