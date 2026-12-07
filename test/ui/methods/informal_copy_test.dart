import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

Map<String, dynamic> _strings(String locale) =>
    jsonDecode(File('assets/i18n/$locale.json').readAsStringSync())
        as Map<String, dynamic>;

void main() {
  // Texts shown on the Rehber screens address the user informally (the
  // approval dialogs follow in Phase 4).
  test('Rehber texts use the informal address', () {
    final formal = <(String, String, Pattern)>[
      ('de', 'disk_tone_host_subtitle', RegExp(r'\bSie\b')),
      ('tr', 'disk_tone_host_subtitle', RegExp(r'(ın|in|un|ün)\.?$')),
      ('es', 'shrink_chkdsk_note', RegExp(r'\bsu disco\b')),
    ];
    for (final (locale, key, pattern) in formal) {
      final text = _strings(locale)[key] as String;
      expect(text, isNot(contains(pattern)), reason: '$locale $key: $text');
    }
  });
}
