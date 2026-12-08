import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// The old disk page (lib/screens, test/screens) is gone. Every one of its
/// `testWidgets` has a twin with the same name under test/ui/methods, driven
/// through the new questions (plain `test(` cases too; their twins may live
/// anywhere under test/); `old_screen_tests.txt` is the frozen list of the old
/// names (`file<TAB>name`), so a twin can never be dropped quietly.
final _name = RegExp(r"\b(?:testWidgets|test)\(\s*'([^']*)'");

Set<String> _names(File file) => {
  for (final m in _name.allMatches(file.readAsStringSync())) m.group(1)!,
};

void main() {
  test('every old disk page test still has a twin in test/ui/methods', () {
    final ported = <String>{
      for (final f in Directory('test').listSync(recursive: true))
        if (f is File &&
            f.path.endsWith('_test.dart') &&
            !f.path.endsWith('port_coverage_test.dart'))
          ..._names(f),
    };
    final old = File('test/ui/methods/old_screen_tests.txt')
        .readAsLinesSync()
        .where((l) => l.trim().isNotEmpty)
        .toList();
    expect(old.length, 86, reason: 'the frozen list is not edited');
    final missing = <String>[
      for (final line in old)
        if (!ported.contains(line.split('\t')[1])) line,
    ];
    expect(missing, isEmpty, reason: 'no twin for:\n${missing.join('\n')}');
  });
}
