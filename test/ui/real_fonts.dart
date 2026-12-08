import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// The fonts the app bundles (pubspec.yaml `fonts:`); `flutter test` runs
/// from the repo root.
const _dir = 'assets/fonts';
const _files = {
  'Inter': [
    'Inter-Regular',
    'Inter-Medium',
    'Inter-SemiBold',
    'Inter-Bold',
    'Inter-ExtraBold',
  ],
  'Inter Display': ['InterDisplay-ExtraBold'],
};

bool _present(String directory) => _files.values
    .expand((f) => f)
    .every((f) => File('$directory/$f.ttf').existsSync());

/// CI (and `RO_REQUIRE_REAL_FONTS=1`, which scripts/check-stable.sh sets)
/// must run the real-font layout tests: a missing font fails them there.
bool realFontsRequiredBy(Map<String, String> environment) {
  final ci = environment['CI'] ?? '';
  return (ci.isNotEmpty && ci != 'false' && ci != '0') ||
      environment['RO_REQUIRE_REAL_FONTS'] == '1';
}

/// The product bundles Inter, but flutter_test draws everything in the wide
/// Ahem font, which wraps text far more than the real window does. Layout
/// tests that must match a real 1280x720 window load the bundled font. The
/// files live in the repo, so this is normally always true; a checkout
/// missing them skips, except where [realFontsRequiredBy] says they must run,
/// and then [loadRealFonts] fails.
final bool realFontsInstalled =
    _present(_dir) || realFontsRequiredBy(Platform.environment);

Future<void> loadRealFonts({String directory = _dir}) async {
  if (!_present(directory)) {
    throw TestFailure(
      'Inter is missing in $directory (the bundled assets/fonts; the 1280x720 '
      'layout tests need the real font).',
    );
  }
  for (final entry in _files.entries) {
    final loader = FontLoader(entry.key);
    for (final file in entry.value) {
      final bytes = File('$directory/$file.ttf').readAsBytesSync();
      loader.addFont(
        Future.value(ByteData.sublistView(Uint8List.fromList(bytes))),
      );
    }
    await loader.load();
  }
}
