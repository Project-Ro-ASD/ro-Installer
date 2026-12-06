import 'dart:io';

import 'package:flutter/services.dart';

const _dir = '/usr/share/fonts/rsms-inter-fonts';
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

/// The product uses the system's Inter (it is not bundled), but flutter_test
/// draws everything in the wide Ahem font, which wraps text far more than the
/// real window does. Layout tests that must match a real 1280x720 window load
/// the real font; where it is not installed they skip.
final bool realFontsInstalled = _files.values
    .expand((f) => f)
    .every((f) => File('$_dir/$f.ttf').existsSync());

Future<void> loadRealFonts() async {
  for (final entry in _files.entries) {
    final loader = FontLoader(entry.key);
    for (final file in entry.value) {
      final bytes = File('$_dir/$file.ttf').readAsBytesSync();
      loader.addFont(
        Future.value(ByteData.sublistView(Uint8List.fromList(bytes))),
      );
    }
    await loader.load();
  }
}
